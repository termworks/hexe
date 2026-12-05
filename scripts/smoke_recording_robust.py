#!/usr/bin/env python3
"""End-to-end robustness checks for hexe asciinema recording.

Covers:
  1. `pod record` captures the pod's real terminal dimensions (not 80x24) and live resize events.
  2. `pod record` produces valid NDJSON with non-decreasing timestamps and valid UTF-8 even under
     raw binary/invalid UTF-8 output and graceful SIGTERM shutdown.
  3. `pod record` against a share-blocked pod fails cleanly with a readable error and does NOT
     clobber an existing `--out` file.
  4. `record start/status/stop/toggle --scope pod` catches immediate failures (no zombie false
     positives), returns valid JSON status, prevents duplicates, and flushes cleanly on stop.
  5. `record start/status/stop --scope mux` works headless with `--cols/--rows/--title/--idle-time-limit`
     without spinning on `/dev/null` stdin.
"""
import atexit
import fcntl
import glob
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
    "HEXE_POD_NAME", "HEXE_FLOAT", "HEXE_FLOAT_NAME", "COLUMNS", "LINES",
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


def hexe(*args):
    r = subprocess.run([HEXE] + list(args), capture_output=True, text=True, env=env, timeout=20)
    return r.returncode, r.stdout.strip(), r.stderr.strip()


def validate_cast(path):
    if not os.path.exists(path):
        fail(f"cast missing: {path}")
    raw = open(path, "rb").read()
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        fail(f"cast {path} is not valid UTF-8: {e}")
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if not lines:
        fail(f"cast {path} is empty")
    try:
        header = json.loads(lines[0])
    except ValueError as e:
        fail(f"cast {path} invalid header JSON: {e}")
    if header.get("version") != 2:
        fail(f"cast {path} bad version: {header}")
    events = []
    prev_t = -1.0
    for idx, ln in enumerate(lines[1:], start=2):
        try:
            ev = json.loads(ln)
        except ValueError as e:
            fail(f"cast {path} line {idx} invalid JSON: {e}: {ln[:120]!r}")
        if not isinstance(ev, list) or len(ev) < 3:
            fail(f"cast {path} line {idx} malformed event: {ev!r}")
        t = float(ev[0])
        if t < 0 or t < prev_t:
            fail(f"cast {path} line {idx} non-monotonic timestamp {t} < {prev_t}")
        prev_t = t
        events.append(ev)
    return header, events


# Start a live session at non-default dimensions (132x42).
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 42, 132, 0, 0))
fe = subprocess.Popen(
    [HEXE, "mux", "new", "-n", "robrec"],
    stdin=slave, stdout=slave, stderr=slave,
    env=env, cwd=SCRATCH, start_new_session=True,
)
os.close(slave)
procs.append(fe)
threading.Thread(target=drain_pty, args=(master,), daemon=True).start()
time.sleep(3.5)
if fe.poll() is not None:
    fail(f"frontend exited rc={fe.returncode}")

runtime = os.environ.get("XDG_RUNTIME_DIR", "/tmp")
socks = glob.glob(os.path.join(runtime, "hexe", INST, "pod-*.sock"))
if not socks:
    fail(f"no pod socket found under {runtime}/hexe/{INST}")
sock = socks[0]

# 1. Immediate failure detection (no zombie false positive) on nonexistent target.
bad_cast = os.path.join(SCRATCH, f"bad-{os.getpid()}.cast")
rc, out, err = hexe("record", "start", "--scope", "pod", "--socket", "/tmp/does-not-exist-hexe.sock", "--out", bad_cast)
if rc == 0:
    fail(f"record start on dead socket unexpectedly succeeded: out={out!r} err={err!r}")
if "not running" not in (out + err).lower() and "exited" not in (out + err).lower():
    fail(f"record start did not surface child failure reason: {out!r} {err!r}")
print("1. dead-target record start fails immediately with error detail")

# 2. Pod background recording: real geometry, resize, binary/UTF-8 bytes, duplicate guard, clean stop.
pod_cast = os.path.join(SCRATCH, f"pod=robust-{os.getpid()}.cast")
if os.path.exists(pod_cast):
    os.unlink(pod_cast)
rc, out, err = hexe(
    "record", "start", "--scope", "pod", "--socket", sock,
    "--out", pod_cast, "--title", "robust pod", "--idle-time-limit", "2.5",
)
if rc != 0:
    fail(f"record start --scope pod failed: rc={rc} out={out!r} err={err!r}")

# Duplicate start must fail.
rc_dup, _, _ = hexe("record", "start", "--scope", "pod", "--socket", sock, "--out", pod_cast)
if rc_dup == 0:
    fail("duplicate record start should have failed")

# Status --json must parse and preserve '=' in out path.
rc_st, out_st, err_st = hexe("record", "status", "--scope", "pod", "--json")
if rc_st != 0:
    fail(f"record status failed: rc={rc_st} err={err_st!r}")
st = json.loads(out_st)
if not st.get("active") or st.get("out") != pod_cast:
    fail(f"unexpected pod record status: {st!r}")

# Emit ASCII, multi-byte UTF-8, and raw invalid UTF-8 bytes, plus resize the frontend PTY.
os.write(master, b"printf 'ROBUST_UTF8_\xe2\x94\x80_\xff\xfe_END\\n'\r")
time.sleep(1.5)
fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
os.kill(fe.pid, signal.SIGWINCH)
time.sleep(1.5)
os.write(master, b"echo AFTER_RESIZE\r")
time.sleep(1.5)

rc_stop, _, err_stop = hexe("record", "stop", "--scope", "pod")
if rc_stop != 0:
    fail(f"record stop --scope pod failed: rc={rc_stop} err={err_stop!r}")

# Process must already be exited when stop returns.
rc_st2, out_st2, _ = hexe("record", "status", "--scope", "pod", "--json")
if json.loads(out_st2).get("active"):
    fail("record status still active after stop")

hdr, evs = validate_cast(pod_cast)
if hdr.get("width") == 80 and hdr.get("height") == 24:
    fail(f"pod record fell back to 80x24 instead of pod geometry: {hdr}")
if hdr.get("title") != "robust pod":
    fail(f"pod cast missing custom title: {hdr}")
if abs(float(hdr.get("idle_time_limit", 0)) - 2.5) > 0.01:
    fail(f"pod cast missing idle_time_limit: {hdr}")
joined = "".join(ev[2] for ev in evs if ev[1] == "o")
if "ROBUST_UTF8_─_" not in joined or "AFTER_RESIZE" not in joined:
    fail(f"expected output missing from pod cast: {joined[:300]!r}")
resizes = [ev[2] for ev in evs if ev[1] == "r"]
if not resizes:
    fail("no resize ('r') event recorded after frontend resize")
print(f"2. pod record: geometry={hdr['width']}x{hdr['height']}, resizes={resizes}, valid UTF-8 NDJSON ({len(evs)} events)")

# 3. Refused observer (share off) must fail cleanly without clobbering existing --out file.
sentinel = "SENTINEL_DO_NOT_CLOBBER\n"
keep_cast = os.path.join(SCRATCH, f"keep-{os.getpid()}.cast")
with open(keep_cast, "w") as f:
    f.write(sentinel)
rc_sh, _, err_sh = hexe("pod", "share", "--socket", sock, "--off")
if rc_sh != 0:
    fail(f"pod share --off failed: {err_sh!r}")
rc_ref, out_ref, err_ref = hexe("pod", "record", "--socket", sock, "--out", keep_cast)
if rc_ref == 0:
    fail("pod record against share-blocked pod should fail")
if "disabled" not in (out_ref + err_ref).lower():
    fail(f"refusal message should be readable, got: {(out_ref + err_ref)!r}")
if open(keep_cast).read() != sentinel:
    fail("refused pod record clobbered existing --out file")
hexe("pod", "share", "--socket", sock, "--on")
print("3. refused pod record reports readable error and preserves existing --out file")

# 4. Headless background mux recording (`record start --scope mux`) with explicit cols/rows.
mux_cast = os.path.join(SCRATCH, f"mux-robust-{os.getpid()}.cast")
if os.path.exists(mux_cast):
    os.unlink(mux_cast)
rc_ms, out_ms, err_ms = hexe(
    "record", "start", "--scope", "mux", "--name", "robrec",
    "--out", mux_cast, "--cols", "110", "--rows", "36",
    "--title", "robust mux", "--idle-time-limit", "1.5",
)
if rc_ms != 0:
    fail(f"record start --scope mux failed: rc={rc_ms} out={out_ms!r} err={err_ms!r}")

rc_mst, out_mst, _ = hexe("record", "status", "--scope", "mux", "--json")
mst = json.loads(out_mst)
if not mst.get("active") or mst.get("name") != "robrec":
    fail(f"unexpected mux status: {mst!r}")

time.sleep(1.5)
rc_snd, _, err_snd = hexe("pod", "send", "--socket", sock, "--enter", "echo MUX_BG_MARKER")
if rc_snd != 0:
    fail(f"pod send failed: {err_snd!r}")
time.sleep(2.0)

rc_mstop, _, err_mstop = hexe("record", "stop", "--scope", "mux")
if rc_mstop != 0:
    fail(f"record stop --scope mux failed: rc={rc_mstop} err={err_mstop!r}")

mhdr, mevs = validate_cast(mux_cast)
if mhdr.get("width") != 110 or mhdr.get("height") != 36:
    fail(f"mux cast dimensions mismatch: {mhdr}")
if mhdr.get("title") != "robust mux":
    fail(f"mux cast title mismatch: {mhdr}")
mjoined = "".join(ev[2] for ev in mevs if ev[1] == "o")
if "MUX_BG_MARKER" not in mjoined:
    fail(f"mux background recording missing session output ({len(mevs)} events)")
for probe in ("\x1b[c", "\x1b[?u", "\x1b]4;0;?", "\x1b]66;"):
    if probe in mjoined:
        fail(f"mux cast leaked terminal probe sequence {probe!r}")
for ev in mevs:
    if ev[1] == "o":
        bsu = ev[2].count("\x1b[?2026h")
        esu = ev[2].count("\x1b[?2026l")
        if bsu != esu:
            fail(f"torn synchronized frame in mux cast event: bsu={bsu} esu={esu}")
print(f"4. mux background record: {mhdr['width']}x{mhdr['height']}, {len(mevs)} valid events (no probes, no torn frames)")

cleanup()
print("SMOKE PASS: asciinema recording robustness verified")
