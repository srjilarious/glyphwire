<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# gmux

gmux splits the window into panes, each running its own program, the way
tmux does. The difference is in how: tmux sits between every program and
the terminal and re-draws their output through one stream, while gmux
never touches a program's input or output at all. It claims the window
manager role, asks the glyphwire host for panes and arranges them. The
host draws the dividers and gives each pane a real terminal of exactly
its size, so a program in a pane (zoe, gw-view, plain vim) draws exactly
as it would full-window, images included.

This page covers `gmux` 0.18.0.

## Starting it

Run `gmux` from the shell. Its first pane starts a fresh shell in the
same directory.

Every glyphwire window starts in gmux by default (the host's
`default_program`), with its own `gw-shell` in the first pane: a shell
prompt with splitting and pane management ready from the first
keystroke. To get the bare shell instead, set in `host.conf.lua`:

```lua
config = { default_program = false }
```

Closing the last pane (or Ctrl+B q) closes the window. See
[The window](glyphwire.md#starting-in-gmux-or-anything-else).

## The prefix key

Every gmux command is the prefix, **Ctrl+B**, then a key:

| After Ctrl+B | Action |
|---|---|
| `%` | Split the focused pane, new pane to the right |
| `"` | Split it, new pane below |
| Arrows | Move focus that way |
| `x` | Close the focused pane |
| `z` | Zoom it to fill the window, and back |
| `H` / `L` | Shrink / grow it along a row |
| `K` / `J` | Shrink / grow it along a column |
| `}` / `{` | Rotate every pane one slot forward / back |
| `P` | The command palette |
| `m` | Layout mode |
| `j` | Move the program on screen into another pane |
| `!` | Move the focused pane to a new window of its own |
| `M` | Move the focused pane to the next window |
| `w` | Open one of your named layouts in a new window |
| `q` | Quit gmux |
| Ctrl+B | Send one Ctrl+B to the program in the pane |

A new pane starts in the directory of the shell in the pane it was split
from. Dividers can be dragged with the mouse, and keep their ratios as
panes split and close. The host highlights the dividers around the
focused pane (a slow pulse by default; `pane_focus_highlight` in
`host.conf.lua`).

Programs that want Ctrl+B themselves still get it with Ctrl+B Ctrl+B.
zoe's tree toggle has Ctrl+N as a second key for exactly this reason.

## Finding every command: the palette

**Ctrl+B P** opens the palette: every gmux command, searchable by name,
with the keys that run it. Type to filter, Enter to run, Escape to
close. It is drawn on a pane of gmux's own, raised over the window only
while it is open.

## Layout mode

**Ctrl+B m** picks panes up and puts them down with the mouse:

- Drag a pane onto **another pane's edge** to move it there.
- Onto **another pane's middle** to swap the two.
- Onto **a window edge** for a full-height column or full-width row.

The drop target is highlighted and the pane you are carrying darkened
while you drag. Panes in the row or column a pane lands in (or leaves)
are evened out, and every other ratio is kept. Escape or Enter finishes.

## More than one window

**Ctrl+B !** takes the focused pane out of its window into a new window
of its own, the size the pane was, which you can then put on another
monitor. Its program carries on as if nothing happened: it only sees its
terminal change size. The new window is a gmux window like the first:
split it, zoom in it, use layout mode in it. Commands act on the window
the focused pane is in, and the arrows move focus within one window.

**Ctrl+B M** moves the focused pane into the next window, in the order
they opened (the main window first, wrapping back to it), beside the
pane that last had focus there. A window left with no panes closes.

Clicking into a window, or switching to it with the window manager,
puts focus back on the pane it last had focused there.

Closing a window asks what to do with its panes: **`m`** moves them into
another window, **`c`** closes them (stopping their programs), Escape
keeps the window open. Every window works this way, the main one
included: closing the main window leaves the others open, and the next
one becomes the main window where it stands. Only closing the last
window quits. `window_close` in `host.conf.lua` can make it ask only
when something is running (`"confirm"`) or not ask at all (`"close"`);
see [glyphwire's Closing windows](glyphwire.md#closing-windows). When
the main window's last pane closes, the next window's panes move into
it.

## Starting layouts

gmux can open with a set of panes already split and running, instead of
one shell. Describe it as `layout` in `gmux.conf.lua`:

```lua
config = {
    layout = {
        split = "row",                                   -- side by side
        { run = "zoe .", size = 3, focus = true },
        { split = "column",                              -- stacked
            "gw-ls -l",                                  -- same as { run = "gw-ls -l" }
            { run = "gwmd README.md", cwd = "~/notes" },
            {},                                          -- just a shell
        },
    },
}
```

A table with `split` is a split: `"row"` puts its children side by
side, `"column"` stacks them, and it can have any number of children,
each taking a share of the space by its `size` (1 if not given), so the
layout above gives zoe three quarters of the width. Anything else is a
pane:

| Key | What it does |
|---|---|
| `run` | A command line typed into the pane's shell as it starts. The shell keeps its prompt after, so quitting zoe leaves a shell in the pane, and `gw-ls` output stays above a prompt |
| `cwd` | Where the pane's shell starts: an absolute path, `~/...`, or relative to where gmux was started. One that doesn't exist is logged, and the shell starts where gmux did |
| `focus` | `true` on the pane that should have the keyboard |
| `size` | Its share of the split against its siblings |

A bare string is a pane with that `run`, and `{}` is a plain shell. With
a `shell` other than gw-shell, `run` is passed to it with `-c`, so the
pane closes when the command ends.

**Named layouts** go under `layouts`, and `gmux --layout <name>` starts
from one of them. `gmux --layout <file>` takes a Lua file instead, one
that assigns a global `layout` table in the same form:

```lua
config = {
    layouts = {
        notes = { split = "row", { run = "zoe todo.md", cwd = "~/notes" }, "gwmd ~/notes/index.md" },
        review = { split = "column", { run = "gw-grep TODO src", size = 2 }, "git status" },
    },
}
```

To have every window open in one, give the host's `default_program` the
argument: `default_program = { "gmux", "--layout", "notes" }` in
`host.conf.lua`.

**Ctrl+B w** lists your named layouts while gmux runs, and opens the one
you pick in a new window, the same size as the main one. Nothing already
running is touched; Ctrl+B M or the close prompt's `m` brings panes back
together afterwards.

## Each pane

Each pane keeps its own scrollback, scrolled with the wheel over that
pane. Selection, copy and paste are the window's (Ctrl+Shift+C / V), and
the context switcher (Super+Tab) lists the programs the focused pane
holds.

## Moving programs between panes

A pane can hold several programs at once, one on screen and the rest
behind it: open a Markdown file from zoe's sidebar and gwmd comes up over
zoe in the same pane. Any of them can go to a pane of its own, or to
another pane you already have, while the others stay where they are.

**Into a new pane.** In the context switcher (Super+Tab), **`v`** on a
program gives it a pane of its own to the right of the one it was in,
and **`h`** one below.

**Into a pane that is already there.** Press **`m`** on the program in
the context switcher, or **Ctrl+B j** for the one on screen. The pane it
is leaving darkens, and you pick where it goes:

| Key | Where the program goes |
|---|---|
| An arrow | The pane that way |
| A click | The pane clicked |
| `M` | The next window, on the pane that last had focus there |
| Escape, or a click on the pane it is in | Nowhere |

It comes up on top of whatever that pane was showing, and focus goes
with it. After Ctrl+B j, holding **Shift** with the arrow or the click
moves every program in the pane instead of just the one on screen.

A pane's own shell always stays in its pane. A shell that was waiting on
a program that left gets its prompt back, with the program as a
background job. A pane made with `v` or `h` runs nothing else, so it
closes when the last program in it exits or moves on.

## gmux.conf.lua

Template: [`gmux/gmux.conf.template.lua`](../../gmux/gmux.conf.template.lua).
A working example: [`assets/gmux.conf.example.lua`](../../assets/gmux.conf.example.lua).

```lua
config = {
    -- Ctrl+A, screen style, instead of Ctrl+B.
    prefix_key = "a",

    -- What a new pane runs. Any shell works: a pane is a real terminal.
    shell = "/bin/bash",

    scrollback_rows = 5000,

    -- Rebind the keys after the prefix, by command name; false removes one.
    keys = {
        ["-"] = "splitBelow",
        ["|"] = "splitRight",
        ["%"] = false,
    },
}
```

The command names for `keys` are `focusLeft`, `focusRight`, `focusUp`,
`focusDown`, `splitBelow`, `splitRight`, `killPane`, `zoom`,
`resizeLeft`, `resizeRight`, `resizeUp`, `resizeDown`, `rotateForward`,
`rotateBackward`, `quit`, `commandPalette`, `layoutMode`, `joinPane`,
`breakPane`, `movePaneToWindow`, `openLayoutWindow` and `sendPrefix`.
`layout` and `layouts` are described in
[Starting layouts](#starting-layouts).
A punctuation character or uppercase letter means that character as your
keyboard layout types it; anything else is a chord (`"left"`,
`"ctrl+x"`).

How the dividers look (single, heavy, double or solid lines) and the
focused-pane highlight are the host's to draw, so they are set in
`host.conf.lua`: `pane_divider_style` (including `"line"` for thin
pixel lines), `pane_divider_chars`, `pane_focus_highlight` and
`pane_focus_glow`.

## Not there yet

- A layout describes one window; it can't open several windows at once,
  and Ctrl+B w can't put a layout into the window you are in.
- There is no command to save the current panes as a layout.
- The scrollback's style is not configurable.
- gmux has no detach and reattach; its panes live as long as the window.
- A pane can't be dragged from one window to another yet, and
  Ctrl+B M always picks the next window rather than offering a list.
- Every window uses the same font size, so a window on a monitor with a
  different scale looks bigger or smaller there.
