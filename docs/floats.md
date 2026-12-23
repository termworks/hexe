# Floats

A float is a pane that is not in the split tree. It has a border, a title, a size in percent, an
anchor, and — this is the part that matters — a set of attributes describing what it is *for*: one
per project directory, kept alive when the terminal restarts, killed the moment it is hidden,
sandboxed, or carrying an environment of its own.

```lua
hexe.float("git", {
  key     = "1",
  title   = "git",
  command = "lazygit",
  attrs   = { per_cwd = true, sticky = true, global = true, exclusive = true },
  size    = { width = 80, height = 60 },
}),
```

```lua
hexe.key({ hexe.key.alt, hexe.key["1"] }, hexe.action.float.toggle("1")),
```

`toggle` flips whatever it finds. `show` and `hide` state where the float should
end up instead, so running them again changes nothing — which is what a script
deciding several floats at once wants:

```lua
hexe.key({ hexe.key.alt, hexe.key["a"] }, function(ctx)
  for _, f in ipairs(ctx.config().floats) do
    if f.per_cwd then ctx.act(hexe.action.float.hide(f.key_name))
    else ctx.act(hexe.action.float.show(f.key_name)) end
  end
end),
```

`show` opens a float that was never opened, not only one that is hidden.
`hide` on a float that does not exist does nothing rather than creating one.

`ctx.config().floats` is the declared list, so it includes floats that have
never been opened; each entry carries the `name` the config gave it and
`key_name`, the key as a string. (`key` is the same key as a character code,
which is not what the action constructors take.)

<!-- demo:begin -->
[![floats demo](https://asciinema.org/a/1263028.svg)](https://asciinema.org/a/1263028)
<!-- demo:end -->

## How it works

A float is toggled by the `key` string it declares — the binding names it, so one key per float and
the two halves stay together. What toggling does depends on the attributes, and there are three
questions being answered:

```
                     ┌ which instance is this?          per_cwd
toggle key ────────> ├ is it allowed on this tab?       global
                     └ what happens when it hides?      destroy · sticky · exclusive
```

**Which instance.** A plain float has one process. A `per_cwd` float has one process *per working
directory*: toggling the key in `~/work/a` opens that directory's instance, toggling it in
`~/work/b` opens another, and coming back to `a` finds the first exactly as you left it, scrollback
and all. This is the attribute that makes a `lazygit` or a REPL key useful — it is bound once and
means "the one for here". It depends on the pane's cwd being known, which is OSC 7, which is what
`hexe shell init <shell>` emits.

**`per_git` is the same idea keyed on the repository.** A `per_cwd` float in `~/work/proj` and one
in `~/work/proj/src` are two processes, which is right for a scratch shell and wrong for anything
belonging to the project — you walk into a subdirectory and your editor, your REPL or your agent is
suddenly a different one. `per_git` resolves the working tree containing the pane's cwd and keys on
that, so every path inside one checkout shares a float:

```lua
hexe.float("agent", { key = "a", command = "claude", attrs = { per_git = true } })
```

The **nearest** `.git` wins, so a submodule or a nested checkout is its own workspace — the same
answer `git` itself gives. A linked worktree counts: its `.git` is a file rather than a directory,
and treating that as "no repository" would hand every worktree a separate float while claiming to
give one per repository. Outside any repository the directory stands as its own key, so a stray
path gets its own float instead of joining whichever repo happens to sit above it.

Resolved by walking up for `.git` rather than by running `git rev-parse`: this happens on the
frontend's thread every time you press the key, and a process spawn there stalls every pane in the
session for as long as it takes.

**Directional navigation skips floats**, because they have dedicated toggle keys: with a float
focused, left/right switches tabs and up/down does nothing. `navigatable = true` opts a float back
in — `focus.move` then treats it like any other pane, moving to whatever is actually beside it and
only falling back to a tab switch at the edge. Useful for a float you live in, like a file
explorer pinned to one side.

**Which tab.** A `global` float belongs to no tab; its visibility is tracked per tab with a
bitmask, so the same instance can be shown on one tab and hidden on another. A tab-bound float
(the default) dies with its tab, and pressing its key on a *different* tab creates a second
instance rather than moving the first — there is no way to move a tab-bound float between tabs.
`per_cwd` and `per_git` imply global regardless of what you wrote.

That bitmask is a `u64` (`state.zig:2539`), so a global float's visibility can only be tracked for
the first 64 tabs: on tab 65 and beyond it can never be shown.

**What hiding means.** Hiding is just hiding: the process keeps running, and toggling back is
instant. (`destroy` is *supposed* to kill it instead and does not — see below.) `sticky` goes the
other way —
ses keeps the pod alive in a half-attached state when the frontend detaches or exits, and a new
frontend reclaims it on reattach, so a float survives the terminal that opened it. `exclusive`
hides every other float on the tab when this one is shown, which is what you want for something
you look *at* rather than beside.

### Environment

A float can depart from the session's environment in three ways, and they compose:

```lua
hexe.float("claude", {
  key      = "2",
  command  = "claude",
  attrs    = { per_cwd = true, inherit_env = true },
  add_env  = { ANTHROPIC_MODEL = "opus", NO_COLOR = "1" },
  add_path = { "/opt/toolchain/bin" },
})
```

`inherit_env` imports the *currently focused pane's* environment at creation, which is how a float
picks up a direnv or nix profile you activated in the pane you launched it from. `add_env` sets
variables for this float only, and wins over anything inherited. `add_path` prepends directories:
an entry already on `PATH` is *moved* to the front rather than duplicated, because asking for a
path you already have is a request to raise its priority.

All three apply when the process is **spawned**. Toggling an existing float back reuses its
process, so a change takes effect on the next creation — a new `per_cwd` directory, a fresh
session, or after a `destroy`.

### Visuals

Structure and behaviour come from the layout; appearance comes from `mux.floats`, in three layers:

```
defaults ──> (named floats)          size, colours, border, title, padding, shadow
adhoc    ──> (CLI floats)
match["^git$"] ──> applied on top, in declaration order, by TITLE
```

Later matches win. The border can carry a title module built from the same segment machinery the
status bar uses, so a float's border can show anything a status segment can.

### Ad-hoc floats

A float does not have to be declared. This is a one-off, and it is how hexe is used as a picker
from inside a script:

```sh
dir=$(hexe terminal float --title picker --size 60,40 \
        --result-file /tmp/pick --command 'bash -c "ls | fzf > /tmp/pick"')
```

| | |
|---|---|
| `--command` | what to run (required) |
| `--title` | border title, and the key `match[…]` rules are tested against |
| `--cwd` | working directory |
| `--size w,h,x,y` | percentages: width, height, and an optional shift on each axis |
| `--isolation <profile>` \| `--isolated` | run it sandboxed ([isolation](isolation.md)) |
| `--key <key>` | key sent to the pane when the float is dismissed |
| `--result-file <path>` | where the float's result is written |
| `--pass-env` \| `--extra-env K=V` | environment for this float |

The command blocks until the float closes, then prints what the float wrote to `--result-file` on
stdout and exits with the float's exit code — which is what makes the command substitution above
work. The wait is deliberately unbounded: it was once capped at the ten-second wire default, so any
interactive float open longer than that returned nothing.

### Sub-floats

A float can own floats. `--sub` opens one as a member of the caller's family:

```sh
# from inside a float — open a shell sub-float and run a command inside it (unfocused)
hexe terminal float --sub --title logs -c "git log --oneline -40"

# drop straight into an interactive shell in the parent's directory
hexe terminal float --sub --title shell

# run directly without launching a shell (closes when the command exits)
hexe terminal float --sub --title logs -n -c "git log --oneline -40; sleep 8"

# focus the new sub-float immediately (only when the parent float is visible here)
hexe terminal float --sub --title logs --focus -c "git log --oneline -40"
```

By default, `--sub` starts the default shell in the parent's directory, leaves focus on the parent
chip, and (when `-c` is given) sends the command + Enter once the shell prompt is ready so the shell
stays open afterwards. Pass `-n` / `--no-shell` to execute `-c` directly without a shell, or
`--focus` to switch to the new chip when the parent family is currently visible and focused.

A family is **one rectangle, one toggle key, one title, one member on screen at a time**. The border
always keeps the parent's title; chip `0` is the initial float, children count up from `1`, and the
selected chip is highlighted in the float's active color:

```
   ╔══════ claude ══ 0 | 1 | 2 ══╗
   ║   whichever member is shown ║
   ╚═════════════════════════════╝
```

| | |
|---|---|
| `alt+<key>` | toggles the **whole family**, parent and children together |
| `ctrl+alt+down` / `up` | steps to the next/previous chip, **wrapping** |
| geometry | inherited from the parent; a child never resizes or offsets |
| lifetime | **a child cannot outlive its parent** — closing the parent closes every child |

A child shares the parent's `float_key`, which is what makes one key reach the family: the key has
always selected a float *definition*, and `per_cwd` already mapped one key to several panes.

Chip numbers are **stable**. Closing `<2>` leaves that number empty and never renumbers `<3>` under
your fingers; the next child fills the gap at 2 rather than becoming 4.

A family member is addressable by its chip number, which is the point of the
numbers being stable:

```sh
hexe terminal send --chip 1 --enter "make test"   # my first sub-float
hexe terminal read --chip 1 -c 1                  # what that command printed
hexe terminal info --chip 0                       # the parent
```

The family is the one holding the calling pane, so a sub-float can address its
siblings the same way. `hexe api floats` lists a family with its `parent_float`
and `family_index` for anything that wants the whole picture.

`--sub` does not block, unlike a plain `hexe terminal float` — a family member is something you go
on using, not a question you wait on. It prints the new float's uuid instead, so the caller can
address it afterwards. Asked for from outside a float, it is refused rather than quietly making a
top-level float.

`ctrl+alt+up/down` is the default because with a float focused those keys did nothing at all:
left/right already switches tabs there, and directional pane movement skips floats. The binds
decline the key when the focused float has no family, so on a split pane they still move focus.

**The chips are not drawn by hexe.** The family is published to whoever paints the title — the
`family` list and `family_index` arrive beside `decor_edge` and `decor_slot` — because the title can
sit on a top or bottom row or a left/right strip, and only the painter knows which. See
[regions.md](regions.md).

Children die with their parent by hexe's own bookkeeping, not `PR_SET_PDEATHSIG`: every pane's
process is forked by the session daemon, so a child float's process is its parent's *sibling*, and a
parent-death signal would fire when the daemon exited rather than when the parent float closed. The
cascade lives in the daemon's single pane-destruction path, so every route to closing a float —
the close action, `terminal kill`, orphan cleanup, a session being killed — takes the children too.

## What makes it different

tmux popups (`display-popup`) are the nearest thing, and they are transient by design: a popup is a
window that exists while its command runs. Everything in this document is about the opposite —
floats that *persist*, and persist with a scope you choose:

- **Per-directory instances** have no tmux equivalent; you would keep separate sessions or windows
  per project and switch between them.
- **`sticky` outlives the frontend**, which a popup cannot: a popup dies with the client that
  opened it.
- **Floats have a lifecycle of their own** — shown, hidden, destroyed — rather than being tied to a
  command's exit.
- What tmux popups do better: they are one command with no declaration, which is why hexe also has
  `hexe terminal float`.

## Glass Layer Stacking (OSC 44200 Stacking Contexts)

When running inside `term` with `iso-stack` support (`OSC 44200;have;...;iso-stack`), each visible
glass float gets its own isolated stacking context root in MRU order (`z = 20, 21, 22, ...` up to `37`,
strictly below `hexe.status` at `38` / `40`):

- `hexe.float.<id>` (`z = 20 + stack_idx; isolate=1`) — frosted glass card root
  - `hexe.blk.<id>.*` / `hexe.prompt.<id>` (`parent=hexe.float.<id>; z=1`) — command blocks & modern prompt glass
  - `hexe.fcells.<id>` (`parent=hexe.float.<id>; z=2; isolate=1`) — float cell content & cursor
    - Inner TUI layers (`magi`, `oslo`, `trek`, etc.) are automatically proxied with `parent=hexe.fcells.<id>` so they stack cleanly inside their host float without bleeding into sibling floats, `hexe.ftitle`, or `hexe.status`
  - `hexe.sticky.<id>` (`parent=hexe.float.<id>; z=3`) — scrolled sticky block header
  - `hexe.ftitle.<id>` (`parent=hexe.float.<id>; z=10`) — border-aligned title/chip pill

Overlays emitted from tiled split panes are similarly parented to a lazy clipped `hexe.pane.<id>` (`z=0; isolate=1`)
container so split overlays stay clipped to their pane and below every `hexe.float`.

## Configuration

### Attributes

| | |
|---|---|
| `per_cwd` | one instance per working directory; implies `global` |
| `per_git` | one instance per git repository — a workspace float; implies `global` |
| `navigatable` | join directional navigation instead of being skipped by it |
| `sticky` | ses keeps the pod alive across frontend exits; reclaimed on reattach |
| `global` | not owned by a tab; visibility tracked per tab |
| `exclusive` | hides the other floats on the tab when shown (one-way: they are not restored) |
| `destroy` | **accepted and inert.** Parsed and merged into the float's attributes, then never read: nothing kills a float's process on hide, in the frontend or in SES |
| `isolated` | run the command in a sandboxed pod |
| `navigatable` | **accepted and inert.** Stored on the float's view state and never consulted by focus movement; with a float focused, left/right still switch tabs and up/down still do nothing |
| `inherit_env` | import the focused pane's environment at creation |

The first float entry with no `key` supplies defaults for the rest. Defaults are additive: they can
turn an attribute on, not force it off for a float that asked for it.

### Size, position, movement

```lua
size     = { width = 80, height = 60 },   -- percent of the terminal, 10–100
position = { x = 100, y = 50 },           -- 0 = left/top, 50 = centre, 100 = right/bottom
```

```lua
hexe.key({ hexe.key.alt, hexe.key.shift, hexe.key.left }, hexe.action.float.nudge("left")),
```

### Visual rules

```lua
mux = {
  floats = {
    defaults = { size = { width = 80, height = 65 }, color = { active = 5, passive = 237 } },
    adhoc    = { size = { width = 70, height = 55 }, color = { active = 4, passive = 237 } },
    match = {
      ["^git$"] = {
        padding = { x = 2, y = 1 },
        style = { border = { chars = { top_left = "╭", top_right = "╮" } } },
      },
    },
  },
},
```

## What it cannot do

- **`exclusive` is one-way.** The floats it hides stay hidden; nothing restores them when it is
  dismissed.
- **`destroy` does nothing at all.** It is accepted by the config, merged into the float's
  attributes at `state.zig:443`, and then never read by any code path: hiding a `destroy` float
  leaves its process running exactly like any other. The same is true of `navigatable`. Both are
  config that parses and lies.
- **A float whose command exits closes.** `git log` flashes and is gone unless the command keeps a
  process alive — `…; exec $SHELL` is the usual fix.
- **`add_path` does not expand `~`.** Use an absolute path, or set the whole `PATH` via `add_env`.
- **Environment changes need a new process.** Editing `add_env` and toggling an existing float
  changes nothing.
- **`per_cwd` needs OSC 7.** With a shell that does not report its directory, every instance
  collapses into one.
- **Floats do not tile.** They overlap in focus order — the focused one is drawn last — and there
  is no arrangement to configure beyond size, anchor and nudging.
- **A global float cannot be shown past tab 64.** Its per-tab visibility lives in a `u64`.
- **A tab-bound float cannot move tabs.** Its key on another tab makes another instance.

## Where it lives

| | |
|---|---|
| `src/core/config.zig` | `FloatAttributes`, `FloatDef` — the authoritative attribute list |
| `src/frontends/terminal/loop_actions.zig` | toggle, create, per-cwd resolution, exclusivity |
| `src/frontends/terminal/float_util.zig`, `float_title.zig`, `float_completion.zig` | geometry, border titles, result files |
| `src/frontends/terminal/overlay_render.zig`, `borders.zig` | drawing floats and their borders |
| `src/core/api_bridge_float.zig` | the Lua side of a float definition |
| `src/modules/session/sticky_panes.zig` | keeping sticky floats alive between frontends |
| `src/cli/commands/mux_float.zig` | `hexe terminal float` |
