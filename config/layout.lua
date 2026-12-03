local hexe = require("hexe")

-- add_env/add_path below take effect when a float's process is SPAWNED, so an
-- already-running float keeps its old environment until it is recreated.

-- Common env for the AI floats; env(extra) returns it plus that float's own
-- keys (extra wins, so a float can override a common value too).
-- OSLO_ALLHIST is off: an agent's `sh -c` string is its own wrapper, not a command
-- anybody typed, so recording it fills the history with unrecallable lines.
local float_env = { HEXE_FLOAT = 1  }

local function env(extra)
  local t = {}
  for k, v in pairs(float_env) do t[k] = v end
  for k, v in pairs(extra or {}) do t[k] = v end
  return t
end

-- Prepended to PATH, in order, ahead of whatever the float inherits.
--
-- No "~" expansion: hexe passes these through as written, so they have to be absolute by the time
-- they arrive. Built from $HOME rather than spelled out, because a config that ships is read on
-- machines with a different one.
local home = os.getenv("HOME") or ""
local float_path = {
  home .. "/.local/bin",
  home .. "/.local/share/shell",
}

hexe.layout("default", {
  enabled = true,
  tabs = {
    hexe.tab("main", {
      enabled = true,
      root = hexe.pane({ cwd = "." }),
    }),
  },
  floats = {
    hexe.float("oslo_1", {
      key = "1",
      enabled = true,
      title = "oslo",
      attrs = { per_cwd = true, inherit_env = true, exclusive = true },
      command = "oslo",
      add_env = env({ HEXE_FLOAT_NAME = "oslo" }),
      add_path = float_path,
    }),
    hexe.float("oslo_2", {
      key = "2",
      enabled = true,
      title = "oslo",
      attrs = { per_cwd = true, inherit_env = true, exclusive = true },
      command = "oslo",
      add_env = env({ HEXE_FLOAT_NAME = "oslo" }),
      add_path = float_path,
    }),
    hexe.float("sandbox", {
      key = "0",
      enabled = true,
      title = "sandbox",
      add_env = env({ OSLO_PROFILE = "isolated", HEXE_FLOAT_NAME = "isolated" }),
      isolation = {
        profile = "sandbox",
        memory = "512M",
        pids = 100,
        cpu = "50000 100000",
      },
    }),
  },
})

hexe.key({ hexe.key.ctrl, hexe.key.alt, hexe.key.s }, hexe.action.layout.save())
hexe.key({ hexe.key.ctrl, hexe.key.alt, hexe.key.l }, hexe.action.layout.load())

hexe.key({ hexe.key.alt, hexe.key["1"] }, hexe.action.float.toggle("1"))
hexe.key({ hexe.key.alt, hexe.key["2"] }, hexe.action.float.toggle("2"))

hexe.key({ hexe.key.ctrl, hexe.key.alt, hexe.key["0"] }, hexe.action.float.toggle("0"))
hexe.key({ hexe.key.alt, hexe.key["0"] }, hexe.action.float.toggle("0"))
