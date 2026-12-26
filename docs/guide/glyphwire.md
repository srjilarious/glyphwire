<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# The window: glyphwire

`glyphwire` is the program that opens the window. It draws the grid,
reads the keyboard and mouse, and runs the display server every other
program talks to. On its own it starts [`gw-shell`](gw-shell.md), and
everything else is launched from there. This page covers what belongs to
the window rather than to any one program: switching between programs,
themes, selection and the clipboard, fonts, and the two config files
that shape it all.

This page covers `glyphwire` 0.41.0.

![gw-demo: truecolor runs, swatches, an icon panel and multi-script text](../images/demo.png)

## Starting it

| Command | What it does |
|---|---|
| `glyphwire` | A window running [gmux](gmux.md), with `gw-shell` in its first pane |
| `glyphwire zoe notes.md` | A window running that program instead; it closes when the program exits |
| `glyphwire --ssh host` | A shell on `host`, with every remote glyphwire program drawing in this window (see [gw-agent](tools.md#gw-agent)) |
| `glyphwire --grid-cols 160 --grid-rows 45` | A different starting size |

### Starting in gmux (or anything else)

`default_program` in `host.conf.lua` names what every new window runs.
It is gmux unless you say otherwise, so the window opens straight into
[gmux](gmux.md), which starts its own `gw-shell` in the first pane. You
get a shell prompt with pane management available from the first
keystroke: Ctrl+B % splits right, Ctrl+B " splits below, and Ctrl+B P
lists everything else.

It takes a program name or an argv list (`{ "zoe", "notes.md" }`), and
the window closes when that program exits. `false` gives you the bare
shell prompt instead:

```lua
config = { default_program = false }
```

A command on the command line (`glyphwire zoe`) wins over it, and `--ssh`
ignores it.

## Contexts and the context switcher

A *context* is a full-window surface owned by one program, a generalised
version of a terminal's alternate screen. When you start zoe from the
shell, zoe opens a context of its own over the shell's; quit it and the
shell's scrollback is exactly as you left it.

**Super+Tab** opens the context switcher: a list of the programs the
focused pane is holding, most recent first. It opens with the *second*
row selected, so Super+Tab then Enter flips between the two most recent
programs, like Alt+Tab. Pressing Super+Tab again while it is open moves
down the list, and Super+Shift+Tab moves up.

| Key | In the switcher |
|---|---|
| Up / Down, `j` / `k` | Move (held keys repeat) |
| `1`..`9`, then `a`..`z` | Jump straight to that row (letters skip `h`, `j`, `k`, `m`, `n`, `v` and `x`) |
| Enter | Switch to it |
| `n`, or the `+ new shell` row | A fresh shell in a context of its own |
| `v` / `h` | Split the selected program out into a pane of its own, to the right (`v`) or below (`h`). Only with a window manager running ([gmux](gmux.md)) |
| `m` | Move the selected program into another pane you already have open, picked next with an arrow or a click. Also only with gmux |
| `x` | Kill the selected program: a hangup first, so it can clean up (zoe keeps its backups), then a forced kill if it is still there two seconds later. Killing a pane's last program closes the pane, and a window's last pane closes the window |
| Escape | Close |

Switching away from a program leaves it running. The shell's `jobs` and
`fg` builtins see those programs too, so a program you switched away from
can be brought back from the prompt.

## The command palette

**Super+Shift+P** opens the window's command palette, over whatever
program is in front. Type to search, Enter runs the selected command, and
Escape or the chord again closes. Recently run commands come first.

| Command | What it does |
|---|---|
| Toggle Pane Dimming | Turns [pane dimming](#hostconflua) off for now, and back on as configured. With dimming off in `host.conf.lua`, it dims the panes you aren't typing in |
| Change Theme | Opens the [theme switcher](#themes) (Super+F10) |
| Switch Context | Opens the context switcher (Super+Tab) |
| Toggle Fullscreen | The same as Super+F11 |
| Increase, Decrease and Reset Font Size | The same as Ctrl+=, Ctrl+- and Ctrl+0 |
| Toggle Profiler HUD, Toggle Forced Redraw | Listed only with `profile = true` |

Nothing it changes is written to a config file. zoe, salacommander and
gmux have palettes of their own for their own commands; this one is the
window's. `command_palette_key` moves it.

## Themes

The window's colours come from `theme.lua`. Nineteen themes are built in:

`default`, `xterm`, `one-dark`, `vscode-light`, `github-dark`,
`github-light`, `catppuccin-mocha`, `catppuccin-macchiato`,
`catppuccin-frappe`, `catppuccin-latte`, `tokyo-night`, `solarized-dark`,
`solarized-light`, `darcula`, `cobalt2`, `dracula`, `nord`,
`gruvbox-dark` and `monokai`.

**Super+F10** opens the theme switcher. Moving the selection previews
each theme on the whole window; Enter keeps it for this session and
Escape puts the old one back. To make a choice stick, put it in
`theme.lua`:

```lua
config = { theme = "tokyo-night" }
```

A theme can also be built from another and adjusted. Programs paint
*roles* (`keyword`, `dir`, `heading1`, `table_header_bg`, ...), roles
resolve to 24 colour *slots* (the eight ANSI hues at dim, normal and
bright), and the slots are derived from a 15-colour palette, so changing
one palette colour carries through everything blended from it:

```lua
config = {
    theme = "mine",
    themes = {
        mine = {
            base = "github-dark",
            palette = { bg = "#060606" },
            slots = { red = "#ff5555" },
            roles = { heading1 = "bright_blue", table_header_bg = "#202830" },
        },
    },
}
```

zoe, salacommander, gw-read and gw-shell can each override the window's
theme for themselves, by name or with a table of the same shape, and any
of them can name a theme defined in `theme.lua`. The full list of roles
is in [`host/theme.template.lua`](../../host/theme.template.lua).

## Selection and the clipboard

| Action | How |
|---|---|
| Select | Drag; double-click selects a word and triple-click a line, and dragging after either grows by whole words or lines |
| Select in a program that takes the mouse | Shift+drag |
| Select from the keyboard | Ctrl+Shift+Space starts it; arrows, Home and End move the end; Enter copies, Escape cancels |
| Copy | Ctrl+Shift+C |
| Paste | Ctrl+Shift+V |
| Drag a file out | Alt+drag a file name (from `gw-ls`, salacommander, even scrollback) into another Wayland app |

One selection exists for the whole window at a time, and copies go to the
desktop clipboard. Programs running in the window can also set the
clipboard (OSC 52 from ordinary terminal programs works too).

## Fonts, scrolling and the mouse wheel

- **Super+F11** toggles the window between fullscreen and windowed. The
  grid grows to fill the screen and shrinks back after, like any resize.
  Move it with `fullscreen_key`, or start fullscreen with
  `fullscreen = true`.
- **Ctrl+-** and **Ctrl+=** (or Ctrl++) shrink and grow the font by two
  pixels; **Ctrl+0** goes back to `font_size`. The window keeps its size,
  and the grid gains or loses cells to match.
- The wheel scrolls whatever is under the pointer, a shell's scrollback or
  a program's own list. Alt+wheel takes a long step (0.8 of a page by default)
  and Shift+wheel scrolls sideways. Over a program that handles the wheel
  itself, such as Claude Code, vim with `mouse=a` or htop, Alt+wheel
  scrolls 5 times as fast instead (`terminal_alt_wheel_multiplier`).
- Colour emoji are drawn from a colour emoji font; CJK and other scripts
  come from the fallback fonts. A character none of them has is looked up
  through fontconfig, so any installed font that has it can draw it.
- Narrowing the window (or a gmux pane) rewraps the shell's text instead
  of cutting off the right-hand side, scrollback included, and widening
  it joins wrapped lines back up. Copying a wrapped line gives one line.

## Panes, memory and closing

On a desktop with systemd, each program the window runs in a pane (the
shell, every gmux pane, each switcher shell) gets its own systemd user
scope. A build that runs the machine out of memory then loses only the
process the kernel picks, not the whole window, and
`systemctl --user status` shows each pane's memory on its own.

- If a pane's program is killed by a signal nobody asked for (SIGKILL
  from the out-of-memory killer, a crash), the pane stays open and says
  why. **Enter** closes it.
- Closing the window stops every pane scope, including anything left
  running in the background, and shows what it is waiting for while it
  does. Programs get a moment to save first; anything that ignores
  SIGTERM is killed after 5 seconds.
- `pane_scopes = false` turns all of this off.

### Closing windows

With gmux you can have several windows (Ctrl+B ! breaks a pane out into
one). A window's close button does what `window_close` says, the same
for every window:

| `window_close` | Closing a window |
|---|---|
| `"ask"` (default) | Asks: **`m`** moves its panes into another window, **`c`** closes them and stops their programs, Escape keeps it open. The last window, with nowhere to move them, asks y/n instead, and only when something is running |
| `"confirm"` | Asks y/n only when something more than an idle shell is running in its panes (a program, or a shell with a command still going); otherwise closes at once |
| `"close"` | Closes at once |

Closing the main window doesn't take the others with it: the next window
becomes the main one, staying where it is. Closing the last window quits.

## host.conf.lua

Template: [`host/host.conf.template.lua`](../../host/host.conf.template.lua).
A working example: [`assets/host.conf.example.lua`](../../assets/host.conf.example.lua).

```lua
config = {
    -- A bundled font, a path, or a system family looked up with fc-match.
    font_face = "DejaVuSansM Nerd Font Mono",
    font_fallback = { "NotoSansCJK-Regular.ttc", "Adwaita Mono" },
    font_size = 22.0,

    cursor_shape = "underline",   -- "line", "block", "box", "underline"
    cursor_blink = true,

    grid_cols = 150,
    grid_rows = 40,
    scrollback_rows = 2000,

    wheel_lines = 5,
    alt_wheel_lines = "0.8 pages",

    -- What every window runs: gmux by default; false for the bare shell.
    default_program = "gmux",

    -- What a window's close button does with its panes.
    window_close = "ask",           -- "confirm", "close"

    -- The two switchers' chords; false turns one off.
    context_switcher_key = "super+tab",
    theme_switcher_key = "super+f10",

    -- The window's command palette; false turns it off.
    command_palette_key = "super+shift+p",

    -- Fullscreen toggle, and whether to start fullscreen.
    fullscreen_key = "super+f11",
    fullscreen = false,

    -- How pane dividers look, and the focused pane's highlight.
    pane_divider_style = "line",    -- "single", "heavy", "double", "block"
    pane_focus_highlight = "pulse", -- "solid", "none"

    icon_theme = "oxygen",          -- "material", "papirus"
}
```

Every option, grouped:

| Option | Default | What it sets |
|---|---|---|
| `font_face`, `font_face_name` | bundled Noto Sans Mono CJK | The primary font: a bundled name, a path, or a system family (`fc-match`); `font_face_name` picks a face in a `.ttc` |
| `font_fallback` | bundled JetBrains Mono | Fonts tried for characters the primary lacks; one or a list |
| `font_emoji` | `true` | Colour emoji from a colour emoji font |
| `font_system_fallback` | `true` | Ask fontconfig for a font when no configured one has a character |
| `font_size` | `20.0` | Starting cell size in pixels (Ctrl+0 returns to it) |
| `cursor_shape`, `cursor_blink`, `cursor_blink_ms` | `"underline"`, `true`, `530` | The caret: `"line"`, `"block"`, `"box"` or `"underline"` |
| `key_repeat_delay_ms`, `key_repeat_interval_ms` | `500`, `40` | Held-key repeat; programs like zoe ask for their own while focused |
| `context_switcher_key`, `theme_switcher_key` | `"super+tab"`, `"super+f10"` | The switchers' chords; `false` turns one off |
| `command_palette_key` | `"super+shift+p"` | Opens [the command palette](#the-command-palette); `false` turns it off |
| `fullscreen_key` | `"super+f11"` | Toggles the window between fullscreen and windowed; `false` turns it off |
| `fullscreen` | `false` | Open the window fullscreen |
| `pane_divider_style`, `pane_divider_chars` | `"line"` | How lines between panes are drawn. `"line"` draws thin pixel lines (pane bands only; bands inside programs use `"single"`); `"single"`, `"heavy"`, `"double"`, `"block"` or your own glyphs draw box-drawing characters instead |
| `pane_divider_line_px` | `2` | Thickness of `"line"` dividers in pixels (1 to 8) |
| `pane_focus_highlight`, `pane_focus_color`, `pane_focus_pulse_color`, `pane_focus_pulse_seconds` | `"pulse"`, `#006600`, `#228822`, `2` | The focused pane's highlight on its dividers: `"none"`, `"solid"` or `"pulse"`. The colours come from the theme's `pane_focus` and `pane_focus_pulse` roles, a green pair in every built-in theme |
| `pane_focus_glow`, `pane_focus_glow_px`, `pane_focus_glow_alpha` | `"inward"`, `9`, `0.55` | A soft glow in the highlight colour along the focused pane's divider sides: starting against the line and fading `"outward"` (away from the pane) or `"inward"` (over the pane's edge), with its reach in pixels (1 to 128) and its opacity against the line (0.05 to 1) |
| `pane_dim_inactive`, `pane_dim_unfocused_window`, `pane_dim_percent`, `pane_dim_toward` | `true`, `true`, `20`, `"background"` | Fade panes toward their theme's background (or `"black"`) by this percent (0 to 90): every pane but the focused one, and/or every pane while the window doesn't have the keyboard. Both `false` (or `0`) turns dimming off. The command palette's Toggle Pane Dimming switches it for the session |
| `drop_target_opacity` | `0.25` | How strongly a drag's drop target is washed |
| `grid_cols`, `grid_rows` | `120`, `50` | Starting size in cells |
| `scrollback_rows` | `2000` | The shell's scrollback depth |
| `wheel_lines`, `alt_wheel_lines` | `3`, `"0.8 page"` | One wheel tick, and one with Alt held: lines, or `"page"` / `"0.5 page"` |
| `terminal_alt_wheel_multiplier` | `5` | Alt+wheel over a terminal program that takes the wheel itself (Claude Code, vim with `mouse=a`, htop) sends this many plain wheel notches per notch, so it scrolls that much faster. `1` turns it off and passes Alt+wheel through unchanged. 1 to 20 |
| `default_program` | `"gmux"` | What a new window runs; `false` for the bare shell. See [above](#starting-in-gmux-or-anything-else) |
| `window_close` | `"ask"` | What a window's close button does when it has panes, the same for every window: `"ask"` offers to move them to another window or close them, `"confirm"` asks y/n only when something more than an idle shell is running, `"close"` closes at once. See [Closing windows](#closing-windows) |
| `pane_scopes` | `true` | Run each pane's program in its own systemd user scope; see [above](#panes-memory-and-closing) |
| `name_ellipsis` | `"middle"` | Where programs cut a file name or path too long for its place: `"middle"` keeps the start and the extension, `"end"` only the start. gw-ls, zoe, salacommander, gwmd and gw-view take the same key in their own config, which wins; the others follow this one |
| `remote_clipboard_read` | `true` | Let programs in a remote session (`gwssh`, `glyphwire --ssh`) read this machine's clipboard; see [gw-shell's Remote shells](gw-shell.md#remote-shells) |
| `max_image_side`, `max_image_pixels` | `16384`, `67108864` | The largest image a program may send (a side, and in all); a larger one gets an error rather than being decoded. At most `32768` and `268435456` |
| `icon_theme` | `"oxygen"` | File-type icons: `"oxygen"`, `"material"`, `"papirus"` |
| `profile`, `profile_hud`, ... | `false` | A frame-timing profiler for measuring the renderer (Ctrl+Alt+Shift+P shows its HUD) |

**Custom icons.** Put `.png` files under `icons/` in the config directory.
`icons/mine/logo.png` becomes the icon `mine/logo` (usable in the shell
prompt as `{icon:mine/logo}`), and a file at a bundled icon's path
replaces it.

## Not there yet

- Some desktops grab Super chords for themselves. If Super+Tab,
  Super+F10, Super+Shift+P or Super+F11 never arrives, move them with
  `context_switcher_key`, `theme_switcher_key`, `command_palette_key` and
  `fullscreen_key`.
- Release binaries need glibc 2.39 or newer and working OpenGL.
- On the protocol side, server-driven animation, action maps, capability
  negotiation and wheel and gamepad streams are planned but not built.
