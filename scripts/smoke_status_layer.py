#!/usr/bin/env python3
"""Smoke test for Phase 3: pixy serve --stdio layer/pill metadata + fallback."""

import json
import os
import struct
import subprocess
import tempfile

PIXY_BIN = os.environ.get(
    "PIXY_BIN", "/home/bresilla/data/code/tools/pixy/build/pixy"
)

SAMPLE_CONFIG = """
local pixy = require("pixy")

pixy.zone("status.left", {
  pixy.segment("branch", function()
    return pixy.pill(pixy.text(" main ", { fg = "#1e1e2e", bold = true }), {
      fill = "#89b4fa",
      a = 92,
      r = 6,
      pad_x = 4,
    })
  end),
  pixy.segment("label", function()
    return pixy.text(" hexe ")
  end),
}, {
  layer = {
    panel_bg = "#1e1e2e",
    panel_bg2 = "#181825",
    panel_grad = "v",
    panel_a = 72,
    backdrop_blur = 20,
    border = "#89b4fa",
    border_a = 42,
    border_w = 1,
    radius = 10,
    pad_x = 8,
    pad_y = 2,
  },
})
"""


def frame(payload: dict) -> bytes:
    raw = json.dumps(payload).encode("utf-8")
    return struct.pack(">I", len(raw)) + raw


def run_serve_probe(env, layer_flag):
    with tempfile.NamedTemporaryFile("w", suffix=".lua", delete=False) as tf:
        tf.write(SAMPLE_CONFIG)
        cfg = tf.name
    try:
        proc = subprocess.Popen(
            [PIXY_BIN, "serve", "--stdio", "--config", cfg],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        req = frame({"select": ["status.left"], "mode": "run", "layer": layer_flag, "width": 60})
        out, err = proc.communicate(req, timeout=10)
        assert proc.returncode == 0, f"pixy serve failed: {err.decode()}"
        assert len(out) >= 4, f"short serve response: {out!r}"
        n = struct.unpack(">I", out[:4])[0]
        return json.loads(out[4 : 4 + n].decode("utf-8"))
    finally:
        os.unlink(cfg)


def main():
    env_term = dict(os.environ)
    env_term["TERM_EXT_OSC"] = "44000:1,44200:1,44205:1,44300:1"
    resp_on = run_serve_probe(env_term, True)["output"]
    assert "layer" in resp_on, f"expected layer chrome: {resp_on}"
    assert resp_on["layer"]["panel_bg"] == "#1e1e2e"
    assert resp_on["layer"]["panel_grad"] == "v"
    assert resp_on["layer"]["backdrop_blur"] == 20
    assert "pills" in resp_on and len(resp_on["pills"]) == 1, f"expected 1 pill: {resp_on}"
    assert resp_on["pills"][0]["fill"] == "#89b4fa"

    env_plain = dict(os.environ)
    env_plain["TERM_EXT_OSC"] = ""
    resp_off = run_serve_probe(env_plain, False)["output"]
    assert "layer" not in resp_off, f"unexpected layer when off: {resp_off}"
    assert "pills" not in resp_off, f"unexpected pills when off: {resp_off}"
    runs = resp_off.get("runs", [])
    assert any("bg:" in r.get("style", "") for r in runs), f"expected fallback bg in runs: {runs}"

    print("smoke_status_layer: PASS (layers on with 44200:1, clean fallback without)")


if __name__ == "__main__":
    main()
