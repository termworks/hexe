# Command blocks

Every shell command that emits standard `OSC 133` marks is rendered as a clean tinted card with
zero right-side clutter when idle, a thin horizontal divider between the header and output (omitted
on 1-row no-output or folded commands), and generous left/right internal padding. Hovering anywhere
over a block reveals three minimal controls (`󰆍  󰆏  ▾`) on the right of its header — copy command,
copy full output, and fold/unfold. Folding a block collapses its body out of the viewport so earlier
scrollback pulls down to fill the freed rows while showing a compact `▸ <N>L` badge on the 1-row
header (and copying a folded block via `󰆏` still copies all hidden output lines). When a long
command scrolls past the top of the pane, row 0 pins a matching sticky header (`▴ <cmd>`) so you
can still see and copy it.

Blocks render in two tiers automatically:

- **`OSC 44200` / `44600` glass mode** (when the outer terminal advertises `ext_layers_44200` and
  `hexe` layers are enabled): each command block is staged as a borderless tinted surface
  (`hexe.blk.*`, `role=prompt`, `decor=none`, `border_w=0`) using theme palette tokens (`p1`–`p6`)
  at low alpha (`7–10%`) by command category and exit status:
  - Normal / read-only commands: neutral prompt/statusbar wash (`panel_a=46`)
  - VCS (`git`, `gh`, `jj`, ...): subtle purple (`p5`, `panel_a=8`)
  - Build / test / package (`cargo`, `zig`, `nix`, `oslo make`, `npm`, `pytest`, ...): subtle blue (`p4`, `panel_a=8`)
  - Remote / containers / network (`ssh`, `docker`, `kubectl`, `curl`, ...): subtle cyan (`p6`, `panel_a=8`)
  - Privileged / destructive (`sudo`, `rm`, `dd`, `chmod`, `kill`, `systemctl`, ...): subtle amber (`p3`, `panel_a=9`)
  - Running commands: subtle amber (`p3`, `panel_a=7`)
  - Cancelled (`exit 130` / `143`) and not-found (`exit 126` / `127`): muted amber (`p3`, `panel_a=8` / `10`)
  - Failed (`exit != 0`): soft theme red (`p1`, `panel_a=8`)
  - Inline-buffer CLIs (`agy`, `gemini`, `aider`, `goose`, `amp`, `pi`, `psql`, `sqlite3`, `duckdb`, `mysql`, `redis-cli`, `mongosh`, `gdb`, `lldb`, `dlv`): no background fill (`no_bg`), keeping the `[ cmd ]` header, divider, and copy buttons
  - Custom overrides via `mux.blocks` in `init.lua` (`defaults`, `no_bg`, `normal`, `running`, `failed`,
    `cancelled`, `not_found`, and ordered `rules` matching `command`, `prefix`, `contains`, `exit`).
  Active `modern` prompts (`OSC 133;A;...;frame=1`) get a matching frosted prompt box
  (`hexe.prompt.*`); scrolled blocks pin a frosted sticky header (`hexe.sticky.*`, `role=header`);
  and copy confirmations show as frosted toasts (`role=toast`). Inside floats (`hexe.float.*`),
  nested block surfaces attach via `parent=` and composite directly inside the float.
- **Plain-ANSI fallback** (any other terminal, or `layer = "off"`): renders matching semantic tinted
  cards with half-block top/bottom caps (`▄▄▄` / `▀▀▀`), a thin centered divider under headers with
  output, hover-reveal `󰆍  󰆏` buttons, and full left/right card extension into exterior pane
  margins (`hexe.mux.margin.x`).

## How it works

Responsibilities are split cleanly along process boundaries:

```
pixy ──(ANSI + region JSON)──► oslo ──(standard OSC 133 A/B/C/D)──► hexe ──(boxes + copy clicks)──► term
```

- **The shell** (`oslo`, `zsh`, `fish`, `bash`) emits standard `OSC 133` lifecycle boundaries:
  `A` (prompt start), `B` (input start), `C` (output start, optionally with `cmdline_url=...`),
  and `D;<exit>` (command end).
- **`hexe`'s embedded VT** (`src/core/vt.zig` → `src/core/blocks.zig`) records each `A → B → C → D`
  cycle into a 256-entry ring buffer per pane (`BlockTracker`). If `OSC 133;C` carries `cmdline_url`,
  that exact command string is stored (up to 1024 bytes); otherwise `extractCommandFromScreen`
  recovers the `.input` cells from the VT and unwraps any leading `---[ <cmd> ]---` transcript rule.
- **Buffer-anchored tracking & `DisplayMap` projection** (`src/core/blocks.zig`, `src/core/display_map.zig`):
  each `BlockRecord` anchors to its exact header row in `ghostty-vt` via a `PageList.TrackedPin`
  (surviving scrollback pushes, reflow, and LZ4 page compression) and tracks its folded state and
  `output_lines` count. When no blocks are folded and visual scroll is at 0, `DisplayView` is a
  1:1 fast pass-through; when any block is folded or visually scrolled, `buildDisplayView` walks the
  Ghostty `PageList` bottom-up, skips hidden body rows of folded blocks in `O(1)` via `prompt_pin`,
  pulls earlier scrollback down, inserts clean virtual inter-block gaps (`mux.blocks.gap`), and maps
  rendering, glass cards, Kitty placements, hit-testing, selection, and cursor position through the
  same projection.
- **App fold hints (`OSC 133;A;...;fold=1` / `OSC 133;C;...;fold=1`):** CLI tools (such as `magi`
  in main-screen mode) can include `fold=1` on `OSC 133;A` or `OSC 133;C` so a block starts folded
  by default (when `mux.blocks.fold.respect_hint = true`), showing only its header and `▸ <N>L`
  badge until unfolded.
- **Mouse hover, click-to-copy, and folding** (`src/frontends/terminal/loop_mouse.zig`):
  - Hovering any header chip switches the cursor to `.pointer` and brightens that icon in the accent
    colour (`index 1` for ok, rose for failed).
  - Left-clicking `󰆍` copies the stored command; left-clicking `󰆏` extracts the block's full output
    (including scrolled or hidden folded lines) via `prompt_pin` + Ghostty's `selectOutput` /
    pin-walk fallback. Both write to the host clipboard via flushed `OSC 52`, flash the clicked icon
    to `✓` for 1.2 s, and show a `"Copied command"` / `"Copied output"` notification.
  - Left-clicking `▾` / `▸` (or clicking anywhere on a block header when `fold.click_header = true`)
    toggles that block's folded state.
  - Keybind actions: `block.fold_toggle` (toggles the hovered or newest foldable block),
    `block.fold_all`, and `block.unfold_all` (available in Lua as `hexe.action.block.fold_toggle`,
    `fold_all`, `unfold_all`, and via `hexe api act`).

## What makes it different

Unlike terminal-native block UIs (such as Warp), command blocks here live in the multiplexer rather
than the outer terminal or the shell. They therefore work over SSH, inside floats, and across any
outer terminal that can display Unicode box drawing and `OSC 52` — without locking you into one
terminal emulator or requiring custom prompt protocols.

## Configuration (`mux.blocks`)

Built-in category and exit-code tints are enabled by default in `OSC 44200`/`44600` glass mode.
Override any tint or add ordered match rules in `init.lua`:

```lua
local hexe = require("hexe")

hexe.mux = {
  blocks = {
    defaults = true,
    failed = { bg = "p1", alpha = 8 },
    cancelled = { bg = "p3", alpha = 8 },
    running = { bg = "p3", alpha = 7 },
    normal = { bg = "", alpha = 46 },
    gap = 1, -- virtual rows between adjacent folded blocks (0..2)
    fold = {
      enabled = true,        -- show fold chip & allow folding
      click_header = false,  -- toggle fold when clicking anywhere on header row
      respect_hint = true,   -- honor OSC 133;A/C fold=1 hints
      auto_fold_lines = 0,   -- auto-fold finished blocks with >= N output lines (0 = off)
    },
    no_bg = { "agy", "psql" },
    rules = {
      { command = "git,gh", bg = "p5", alpha = 9 },
      { prefix = "oslo make", bg = "p4", alpha = 9 },
      { contains = "prod", bg = "#c85a6a", alpha = 10 },
      { exit = 127, bg = "p3", alpha = 10 },
      { command = "mycli", bg = "none", alpha = 0 },
    },
  },
}
```

Each `bg` accepts any `term` palette token (`p0`–`p15`, `fg`, `bg`, `bg+N`, `idx:N`), `#rrggbb`, or `"none"` (disables background fill while keeping the block header and copy buttons).

## Appearance

Block borders follow the live 256-colour terminal palette (e.g. `lule` / `pywal`):

| state | border & resting icons | hovered / copied icon |
|---|---|---|
| ok (`exit == 0`) | palette index `238` | palette index `1` (`✓` on copy) |
| failed (`exit != 0`) | muted rose `rgb(148, 68, 86)` | bright rose `rgb(243, 139, 168)` |
| running | muted amber `rgb(160, 142, 98)` | palette index `1` |

When `hexe.mux.margin.x >= 2`, tiled panes get 1 full cell of inner horizontal padding between the
vertical box walls and pane text (`╭─` / `│ ` / `╰─`). When `margin.x == 1` (or inside floats with
`pad_x = 1`), the walls hug the inner margin cleanly without overwriting float borders.

## What it cannot do

- **Work without `OSC 133`.** Shells that never emit `OSC 133;A/C/D` leave `semantic_prompt.seen`
  false and render as plain panes with no boxes.
- **Draw in the alternate screen.** Full-screen TUIs (`nvim`, `less`, `htop`) bypass block analysis
  completely.
- **Draw exterior vertical walls on zero-margin edges.** Against an internal split divider or a
  zero-margin edge (`margin.x == 0`), only the top rule, `[ 󰆍 | 󰆏 ]` buttons, and bottom border are
  drawn so split borders and cell text are never overwritten.
- **Keep commands longer than 1024 bytes in `BlockRecord`.** Longer commands are truncated at 1024
  bytes when copied via `󰆍` (output copy via `󰆏` has no fixed cap and reads directly from the VT
  scrollback).
- **Render Nerd Font icons in fonts without them.** `󰆍` (`U+F018D`) and `󰆏` (`U+F018F`) require a
  Nerd Font (v3) glyph set in the outer terminal.

## Where it lives

| path | what |
|---|---|
| `src/core/blocks.zig` | `BlockRecord`, `BlockTracker`, `TrackedPin` lifecycle, `OSC 133` `fold=1` scanner, `analyzeViewport` |
| `src/core/display_map.zig` | `DisplayView`, `snapshotRow`, bottom-anchored fold projection and visual scroll |
| `src/core/vt.zig` | `onSemanticPrompt` feeding `OSC 133;A/B/C/D` into `BlockTracker` |
| `src/frontends/terminal/block_render.zig` | ANSI box walls & glass card staging, faded `[ 󰆍 \| 󰆏 ]`, sticky header, hit-testing, command/output extraction |
| `src/frontends/terminal/status_layers.zig` | `hexe.blk.*` (`role=card`) and `hexe.sticky.*` (`role=header`) `OSC 44200`/`44600` layer staging |
| `src/frontends/terminal/vt_bridge.zig` | per-row block rendering in vaxis panes and glass float layers |
| `src/frontends/terminal/loop_render.zig` | exterior margin frame drawing for splits and floats, hover/flash cache invalidation |
| `src/frontends/terminal/loop_mouse.zig` | `.pointer` cursor shape, hover tracking, click-to-copy + flushed `OSC 52` |
