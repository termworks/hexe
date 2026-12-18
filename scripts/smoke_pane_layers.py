#!/usr/bin/env python3
"""Smoke test for Phase 5: pixy --layer-meta + oslo/hexe pane layer contract."""

import json
import os
import subprocess
import tempfile

PIXY_BIN = os.environ.get(
    "PIXY_BIN", "/home/bresilla/data/code/tools/pixy/build/pixy"
)

PROMPT_CONFIG = """
local pixy = require("pixy")

pixy.zone("prompt.left", {
  pixy.segment("branch", function()
    return pixy.pill(pixy.text(" main ", { fg = "#cdd6f4" }), {
      fill = "#313244",
      a = 85,
      r = 6,
      pad_x = 4,
    })
  end),
  pixy.segment("cwd", function()
    return pixy.text(" ~/code > ")
  end),
}, {
  layer = {
    panel_bg = "#1e1e2e",
    panel_a = 72,
    backdrop_blur = 18,
    border = "#89b4fa",
    border_a = 40,
    border_w = 1,
    radius = 10,
    pad_x = 8,
    pad_y = 3,
  },
})
"""


def main():
    with tempfile.NamedTemporaryFile("w", suffix=".lua", delete=False) as tf:
        tf.write(PROMPT_CONFIG)
        cfg = tf.name
    try:
        env_on = dict(os.environ)
        env_on["TERM_EXT_OSC"] = "44000:1,44200:1,44300:1"
        res_on = subprocess.run(
            [PIXY_BIN, "render", "prompt.left", "--config", cfg, "--target=ansi", "--layer-meta"],
            capture_output=True,
            text=True,
            env=env_on,
            check=True,
        )
        data_on = json.loads(res_on.stdout)
        assert data_on["mode"] == "line"
        assert "layer" in data_on and data_on["layer"]["backdrop_blur"] == 18
        assert "pills" in data_on and len(data_on["pills"]) == 1
        assert data_on["pills"][0]["fill"] == "#313244"
        assert "\x1b[48;" not in data_on["text"], f"layer mode should leave pill bg transparent: {data_on['text']!r}"

        env_off = dict(os.environ)
        env_off["TERM_EXT_OSC"] = ""
        res_off = subprocess.run(
            [PIXY_BIN, "render", "prompt.left", "--config", cfg, "--target=ansi", "--layer-meta"],
            capture_output=True,
            text=True,
            env=env_off,
            check=True,
        )
        data_off = json.loads(res_off.stdout)
        assert "layer" not in data_off
        assert "pills" not in data_off
        assert "48;2;49;50;68" in data_off["text"], f"fallback should emit SGR bg: {data_off['text']!r}"
        print("smoke_pane_layers: PASS (prompt --layer-meta + SGR fallback verified)")
    finally:
        os.unlink(cfg)


if __name__ == "__main__":
    main()
