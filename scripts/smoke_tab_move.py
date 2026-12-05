#!/usr/bin/env python3
"""Live check: Shift+Ctrl+Alt+Left/Right reorders tabs and persists across reattach."""
import atexit
import fcntl
import json
import os
import pty
import signal
import struct
import subprocess
import sys
import termios
import threading
import time

REPO = os.environ.get("HEXE_REPO", os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HEXE = os.path.join(REPO, "zig-out/bin/hexe")
SCRATCH = os.environ.get("HEXE_SMOKE_TMP", "/tmp/hexe-smoke")
os.makedirs(SCRATCH, exist_ok=True)
INST = f"smk{os.getpid()}"

env = os.environ.copy()
env.update({
    "HEXE_INSTANCE": INST,
    "XDG_STATE_HOME": os.path.join(SCRATCH, "smoke-state"),
    "TERM": "xterm-256color",
    "SHELL": "/bin/sh",
})
for k in (
    "HEXE_SESSION", "HEXE_PANE_UUID", "HEXE_MUX_SOCKET", "HEXE_POD_SOCKET",
    "HEXE_POD_NAME", "HEXE_FLOAT", "HEXE_FLOAT_NAME",
):
    env.pop(k, None)
os.makedirs(env["XDG_STATE_HOME"], exist_ok=True)
procs = []


def cleanup():
    for p in procs:
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=3)
            except subprocess.TimeoutExpired:
                p.kill()
    r = subprocess.run(["pgrep", "-f", f"instance {INST}"], capture_output=True, text=True)
    if r.returncode == 0:
        for pid in r.stdout.split():
            try:
                os.kill(int(pid), signal.SIGKILL)
            except (ProcessLookupError, ValueError):
                pass


atexit.register(cleanup)
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))


def fail(msg):
    print(f"FAIL: {msg}")
    cleanup()
    sys.exit(1)


def drain_pty(fd):
    while True:
        try:
            if not os.read(fd, 65536):
                return
        except OSError:
            return


def api_tabs():
    r = subprocess.run([HEXE, "api", "tabs"], capture_output=True, text=True, env=env, timeout=15)
    if r.returncode != 0:
        fail(f"hexe api tabs failed rc={r.returncode}: {r.stdout} {r.stderr}")
    data = json.loads(r.stdout)
    if not data.get("ok"):
        fail(f"hexe api tabs not ok: {data}")
    return data["result"]


def start_frontend(cmd):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 120, 0, 0))
    p = subprocess.Popen(
        cmd, stdin=slave, stdout=slave, stderr=slave,
        env=env, cwd=SCRATCH, start_new_session=True,
    )
    os.close(slave)
    procs.append(p)
    threading.Thread(target=drain_pty, args=(master,), daemon=True).start()
    return master, p


master, fe = start_frontend([HEXE, "mux", "new", "-n", "tabmove"])
time.sleep(3.5)
if fe.poll() is not None:
    fail(f"frontend exited early rc={fe.returncode}")

# Create two more tabs using Ctrl+Alt+t (ESC + Ctrl-t = \x1b\x14).
os.write(master, b"\x1b\x14")
time.sleep(1.2)
os.write(master, b"\x1b\x14")
time.sleep(1.2)

tabs0 = api_tabs()
if len(tabs0) != 3:
    fail(f"expected 3 tabs, got {len(tabs0)}: {tabs0}")
uuids0 = [t["focused_uuid"] for t in tabs0]
active0 = [i for i, t in enumerate(tabs0) if t.get("active")]
if active0 != [2]:
    fail(f"expected active tab at index 2, got {active0}")
print(f"initial order: {[u[:6] for u in uuids0]} active={active0[0]}")

# Shift+Ctrl+Alt+Left (CSI 1;8 D): move tab 2 -> index 1.
os.write(master, b"\x1b[1;8D")
time.sleep(0.8)
tabs1 = api_tabs()
uuids1 = [t["focused_uuid"] for t in tabs1]
active1 = [i for i, t in enumerate(tabs1) if t.get("active")]
if uuids1 != [uuids0[0], uuids0[2], uuids0[1]] or active1 != [1]:
    fail(f"after move left #1: got {[u[:6] for u in uuids1]} active={active1}")

# Shift+Ctrl+Alt+Left again: move tab 1 -> index 0.
os.write(master, b"\x1b[1;8D")
time.sleep(0.8)
tabs2 = api_tabs()
uuids2 = [t["focused_uuid"] for t in tabs2]
active2 = [i for i, t in enumerate(tabs2) if t.get("active")]
if uuids2 != [uuids0[2], uuids0[0], uuids0[1]] or active2 != [0]:
    fail(f"after move left #2: got {[u[:6] for u in uuids2]} active={active2}")

# Clamping at index 0: another Shift+Ctrl+Alt+Left is a no-op.
os.write(master, b"\x1b[1;8D")
time.sleep(0.6)
tabs3 = api_tabs()
if [t["focused_uuid"] for t in tabs3] != uuids2:
    fail("moving left at index 0 should clamp cleanly")

# Shift+Ctrl+Alt+Right (CSI 1;8 C): move tab 0 -> index 1.
os.write(master, b"\x1b[1;8C")
time.sleep(0.8)
tabs4 = api_tabs()
uuids4 = [t["focused_uuid"] for t in tabs4]
active4 = [i for i, t in enumerate(tabs4) if t.get("active")]
expected = [uuids0[0], uuids0[2], uuids0[1]]
if uuids4 != expected or active4 != [1]:
    fail(f"after move right: got {[u[:6] for u in uuids4]} active={active4}")
print(f"reordered:     {[u[:6] for u in uuids4]} active={active4[0]}")

# Detach and reattach to verify SES persisted the new tab order.
r = subprocess.run([HEXE, "terminal", "detach"], capture_output=True, text=True, env=env, timeout=15)
if r.returncode != 0:
    fail(f"detach failed: {r.stdout} {r.stderr}")
try:
    fe.wait(timeout=5)
except subprocess.TimeoutExpired:
    fe.terminate()

master2, fe2 = start_frontend([HEXE, "terminal", "attach", "tabmove"])
time.sleep(3.0)
if fe2.poll() is not None:
    fail(f"reattach exited early rc={fe2.returncode}")

tabs_after = api_tabs()
uuids_after = [t["focused_uuid"] for t in tabs_after]
active_after = [i for i, t in enumerate(tabs_after) if t.get("active")]
if uuids_after != expected or active_after != [1]:
    fail(f"order did not persist across reattach: got {[u[:6] for u in uuids_after]} active={active_after}")
print(f"reattached:    {[u[:6] for u in uuids_after]} active={active_after[0]}")

cleanup()
print("SMOKE PASS: Shift+Ctrl+Alt+Left/Right reorders tabs and persists across reattach")
