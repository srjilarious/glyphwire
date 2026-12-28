<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# The bundled applications

Every program here is an ordinary glyphwire client: it finds the session
through `GLYPHWIRE_SOCK` and speaks the protocol in
[`protocol.md`](protocol.md) like any third-party program would. None of
them reaches into the host's internals. The README has the one-line
summary of each; this page has the detail. The [guides](guide/index.md)
walk through using each one, with their keys and config files.

Versions are the `.version` of each program's row in `build.zig`'s
`apps` table, and every program prints its own with `--version`.

## gw-shell

The shell `glyphwire` spawns.

- **Language.** Pipelines, bash-style quoting and `$VAR` expansion, and
  commands that span several lines (an open quote or a trailing `\`
  continues onto the next). Lua config and scripting in `shell.conf.lua`.
- **History.** Fish-style autosuggestions as you type, which skip entries
  naming paths that are gone. Ctrl+R opens `gw-hist` over the history,
  seeded with whatever is already typed; Alt+C opens it on frecent
  directories (Tab flips between the two), and Alt+Up goes up a
  directory.
- **Completion.** Tab completes `$PATH` commands, and arguments through
  fish's completions or Lua `defcomplete` functions, falling back to file
  names when neither has an answer. Tab takes a showing hint whole, or a
  path hint a segment at a time.
- **Prompt.** Powerline segments, configurable from Lua.
- **Remote.** `gwssh` opens a remote session in a pane, the far side run by
  `gw-agent`.
- **Embedding.** `--embed` runs the same prompt inside another client's
  layer (zoe's and salacommander's Ctrl+` panel), and `--context` on a
  context the host made for it (the context switcher's new shell).
  `gw-shell --run <command>` runs one plain terminal program on a screen
  of its own, with no prompt, and exits with its status: how
  salacommander opens a file in vim or less.
- **Jobs.** `exit` leaves background programs with a screen of their own
  running. Super+Delete stops a foreground program that ignores Ctrl+C:
  SIGTERM to its process group, then SIGKILL after three seconds
  (`keys{ kill_job }`). A program that exits while something it started
  still holds its terminal or pipes no longer keeps the prompt waiting.

## zoe

A modal text editor: vim's grammar with VS Code's keys alongside it.

### Layout

- File tree, tab strips and buffers in a host-side split tree.
  `:vsplit` / `:split` (or Ctrl+W v / s) split the editor into groups side
  by side or stacked, each with its own tab strip, resized by dragging the
  divider between them. A file can be open in several groups at once, each
  view with its own cursor and scroll over the one text: a split starts as
  a second view of the current file, and opening a file another group has
  open gives this group a view of it, as does Ctrl+dragging its tab onto
  another group. Edits, undo and saves are shared.
- Resting the pointer on a tab shows the file's full path. A strip with
  more tabs than fit scrolls sideways with the wheel or the `‹` / `›`
  arrows at its ends, and Ctrl+Shift+E finds the current file in the tree.
- The tree manages files in place, nvim-tree style: `a` new, `r` rename,
  `d` to the trash (`D` for good) after a `y`/`n`, `c` / `x` / `p` copy,
  cut and paste, Ctrl+Shift+C the entry's path. Ctrl+click opens a file in
  its associated program (images in `gw-view`, Markdown in `gwmd`;
  `open_actions`), Ctrl+Alt+click or Super+click with `xdg-open`.
- Ctrl+` drops a `gw-shell` into a panel over the bottom of the window for
  builds and tests. Drag its top edge to resize it; clicking the tree or a
  buffer takes the keyboard back with the panel still up.
- `zoe <file>` typed in that panel opens the file in the same zoe, the way
  `code` does from VS Code's terminal, and `zoe <dir>` adds the folder to
  the sidebar. `--wait` returns only once the tab is closed, for
  `EDITOR='zoe --wait'`; `--new` starts a separate zoe. A bare `zoe`, a
  workspace or several folders always start a new one.
- **Workspaces.** Several directories, a `.zoe-workspace` or a VS Code
  `.code-workspace` open as one session with a sidebar section per folder.
  `:wssave` / `:wsopen` keep the folders, split tree, tabs, focus,
  sidebar and theme. A session without a workspace file remembers its
  split tree, tabs and sidebar too (`session_memory`: one shared memory,
  per folder set, or off).

### Finding things

- Ctrl+P fuzzy-finds files over the working directory; Alt+P over the
  focused group's open files, most recently shown first.
- A file dialog for browsing instead: Ctrl+Alt+O opens a file, Ctrl+Shift+S
  saves as, and a bare `:addfolder` / `:wsopen` picks a folder or a
  workspace file. Places (home, the workspace folders), type filters,
  clickable path, type-to-narrow or type a path.
- In the tree, `f` jumps by name prefix and `/` searches the whole tree,
  opening whatever folders that takes.
- Dotfiles and `.gitignore`d paths stay out of the tree and every search
  until Alt+H. In a search it reveals dotfiles only, so `.zig-cache/` and
  `.venv/` stay out; git worktrees inside the folder are searched anyway.
- In a buffer, `/` and `?` search incrementally (literal, smartcase), with
  `n` / `N` / `*` / `#` to step and `:noh` to clear.
- Ctrl+F / Ctrl+H open a VS Code style find and replace box (match count,
  case / whole word / in-selection toggles, replace one or all).
  `:s/pat/rep/g` substitutes over a range (`%`, `5,$`, `.,+3`, `'<,'>`).

### Editing

- `u` / Ctrl+R undo and redo a whole command or insert session at a time.
  Undoing back to the last save clears the modified mark.
- Visual `>` / `<` keep the selection so a block can be indented again;
  Tab / Shift+Tab do the same, and `gv` reselects the last range.
- Alt+Up/Down move lines past their neighbour, Shift+Alt+Up/Down copy
  them.
- VS Code keys alongside the vim ones: Ctrl+S, Ctrl+Z / Ctrl+Shift+Z,
  Ctrl+/ for line comments, Shift+arrows to select.
- Ctrl+Left/Right (and Ctrl+Backspace/Delete) move by word part, stopping
  at camelCase, acronym, digit and underscore boundaries; Alt+Left/Right
  move by whole word.
- Shift+Enter labels every visible word with two letters; typing a label
  jumps there. Alt+Z toggles word wrap.
- Enter, `o` and `O` keep the indent (a level deeper after an opening
  bracket), and brackets and quotes close themselves.
- Indented blocks fold with `za` / `zc` / `zo` / `zM` / `zR`,
  Ctrl+Shift+[ and ], or a click on the fold column.
- **Backups and hot exit.** Modified buffers are copied to
  `$XDG_STATE_HOME/glyphwire/zoe/backups` a second behind your typing, so
  `:q` quits with unsaved changes and reopening brings them back as one
  undoable step.

### Language support

- Incremental tree-sitter highlighting, with embedded languages.
- A file's language from config globs or its extension, or picked by hand
  with `:syntax` (previewed, remembered per file) when neither says.
- Language servers: diagnostics (curly underline, gutter sign, message in
  the statusline), `K` hover with highlighted code, `gd` goto-definition
  with Ctrl+O / Ctrl+I back, and completion that opens as you type.
  `]d` / `[d` step through diagnostics and `:lsp` lists attached servers.
- `zls`, `basedpyright` and `ruff server` are configured out of the box and
  start only when their binary is on `$PATH`. Two servers on one file keep
  their diagnostics apart.

### Customising

- Every chord is a named action `zoe.conf.lua` can rebind;
  [zoe-keys.md](zoe-keys.md) lists them all.
- Lua extensions add commands to the palette and the key tables
  ([zoe-extensions.md](zoe-extensions.md)). The bundled `task_journal`
  keeps a todo list and dated journal in Markdown, compatible with the
  Task Journal VS Code extension. A new entry carries forward the last
  one's unfinished tasks and its tracking section, and a monthly backlog
  does the same from the month before.
- Draws in the window's theme, or its own, switched live with `:theme` or picked from `:themes`; `:theme window` and `:theme config` go back to the window's or `zoe.conf.lua`'s theme.

## gmux

A terminal multiplexer that is a window manager: it never touches a
program's I/O. It claims the window-manager role, asks the server for
panes and places them. The one thing it draws is on a pane of its own,
raised over the window only while the palette or layout mode is open.

- Keys follow `Ctrl-B`: `"` / `%` split, arrows move focus, `x` closes,
  `z` zooms, `H` / `J` / `K` / `L` resize, `{` / `}` rotate, `q` quits,
  and `Ctrl-B` again sends one `Ctrl-B` through.
- `Ctrl-B P` opens the command palette: every gmux command, searchable,
  with the keys that run it.
- `Ctrl-B m` is layout mode: drag a pane onto another pane's edge to
  move it there, onto its middle to swap the two, or onto a window edge
  for a full-height column or full-width row. The drop target is
  highlighted and the pane you picked up darkened as you drag. Panes in
  the row or column a pane lands in (or leaves) are evened out; every
  other ratio is kept. `Esc` or `Enter` finishes.
- Dividers are host-drawn and draggable, and keep their ratios when panes
  split or close. The host highlights the dividers around the focused
  pane, solid or slowly pulsing (`pane_focus_highlight` in
  `host.conf.lua`). By default they are thin pixel lines
  (`pane_divider_style = "line"`) with a soft green glow fading into the
  focused pane (`pane_focus_glow = "inward"`); a glyph style
  (`"single"`, `"heavy"`, ...) draws box-drawing characters instead, and
  `pane_focus_glow = "none"` drops the glow.
- Panes can fade toward the theme background when you aren't typing in
  them: by default every pane but the focused one dims 20%, and the
  focused one too while the window has lost focus;
  `pane_dim_inactive`, `pane_dim_unfocused_window`, `pane_dim_percent`
  and `pane_dim_toward` (`"background"` or `"black"`) in `host.conf.lua`
  choose which panes, how far and toward what. Toggle Pane Dimming in the
  host's command palette (Super+Shift+P) turns it off and on for the
  session.
- The first pane starts where gmux was started, and a split starts in
  the directory of the shell in the pane it was split from.
- A starting layout (`layout` in `gmux.conf.lua`, or `gmux --layout
  <name|file>`) opens the window already split, with any number of panes
  per row or column, relative sizes, a directory and a command typed
  into each pane's shell, and the pane to focus. `Ctrl-B w` opens one of
  the named `layouts` in a new window.
- Every window opens in gmux by default (`default_program`);
  `default_program = false` in `host.conf.lua` gives the bare shell.

## salacommander

A two-pane file manager in the Norton / Midnight Commander tradition.

- File-type icons, modal dialogs on their own layer, host scrollbars, and
  only the visible rows sent.
- F3 searches below the pane with zoe's fuzzy finder; F4 opens a file in
  zoe, Shift+F4 a new one. Launches don't block the file manager.
- F8 moves to the freedesktop.org trash, Shift+F8 deletes outright.
- Copy, move, trash and delete run in a background queue, one at a time.
  Ctrl+J shows every job with its progress and pauses, resumes, cancels
  or answers it. A cancelled copy leaves no half-written file, and a
  job's question waits there (or pops up at once, if configured).
- An open action or the editor marked `terminal = true` (vim, less)
  gets a terminal screen of its own through `gw-shell --run`.
- F1 changes permissions (twelve toggles kept in step with the octal
  value) or owner and group, recursively if asked.
- Super on the same function keys does it as root through sudo, with a
  masked password dialog and `sudoedit` for editing.
- Drag files onto a folder or the other pane to move them, Ctrl+drag to
  copy. On Wayland, Alt+drag carries a file or the marked set into another
  program. Alt+double-click (`openSystem`, `alt_double_click`) hands an
  entry to `xdg-open`, past `open_actions`. In a remote session
  salacommander, zoe and gwmd say `xdg-open` doesn't work there instead
  of running it on the far machine.
- Alt+Left/Right walk the directories a pane has shown; Alt+Down lists
  them. Alt+D edits the path with a dim hint (visited directories, then
  disk) and Tab completion with a dropdown, directories only.
- Each pane follows its folder on disk (inotify, or a once-a-second
  stat on network and FUSE mounts): outside changes appear without
  Ctrl+R, and a deleted folder sends the pane up to its nearest parent.
- Tabs per pane (Ctrl+T, Ctrl+Tab, Ctrl+W), a Ctrl+` shell panel that
  follows the active pane, and a key bar that shows what each F-key does
  under the held modifier (or "Focus: terminal" while the panel has the
  keyboard). Every key is a rebindable action.
- Quitting remembers every tab and its history; the next launch reopens
  them (`restore_session = false` turns it off). The directory it's
  started in, or given, is then shown in the tab already open on it, or
  in a new tab.

## gwmd

A Markdown reader. Scaled headings from re-rasterized font atlases, GFM
tables as native server-side tables, inline images, fenced code blocks, and
links that Tab steps through and Enter follows. The document is one tall layer the host
scrolls. Drag, double- or triple-click to select and Ctrl+Shift+C to copy:
a wrapped paragraph copies as one line, without the margin, rules or
quote bars. Double-clicking the filename in the statusline copies the
file's absolute path. `/` or Ctrl+F opens a find bar over its own layer:
literal or fuzzy, smart case by default, each hit lit by rewriting its
line with the theme's `match_bg`, and `n` / Shift+N stepping on after
the bar closes. A paragraph is searched whole, so word wrap never hides
a phrase; a hit in a table header lights the header cell
(`column_header_bg`), and one in an inline picture's alt text scrolls
to it. Draws in the window's theme or its own (`--theme`, `md.conf.lua`'s
`theme`, or `t` to pick one live, sharing zoe's picker rows from
`applib/themepicker.zig`). `md.conf.lua` holds `max_width`,
`search_case`, `search_fuzzy`, `theme` / `themes`, `keys` and
`find_keys`.

## gw-read

A comic and manga reader. Pages are bitmaps with zoom and pan. Mokuro OCR
text overlays, Yomitan dictionary lookup (through the gw-yomi library), AI
bubble translation and Anki card mining.

## gw-ls

An `ls` replacement. An icon grid, or `-l` for a long listing in a
server-side table that stays sortable by clicking a header after `gw-ls`
has exited. On Wayland any entry, even from scrollback, can be Alt+dragged
into another program. Clicking a directory in its output `cd`s there and
lists it with the same flags (`gw-ls -aS` stays `-aS`). Inside a git
working tree, ignored entries are dimmed and changed ones carry a mark
after the name, from one time-boxed `git status` per listed directory.
`--tree` draws directories, or the files a wildcard matched, as a
collapsible outline with the same clickable entries. `-G` hides what git
ignores and `-g` shows it.

## gw-grep

A ripgrep front end that draws its hits as a collapsible outline in the
shell's scrollback, syntax-highlighted with zoe's grammars, then exits.
The outline is server-side state, so clicking a ▸ still expands a hit
after the process is gone.

## gw-hist

Ctrl+R fuzzy history search for `gw-shell` (and `--dirs` for frecent
directories), in a context of its own with a host-drawn scrollbar and every
redraw sent as one `batch` frame.

## gw-view

An image viewer: draws an image into the grid inline, or `--interactive`
for a context of its own with zoom, pan and rotation. It reads a file's
EXIF orientation itself and passes it to `draw_image`'s `orientation`, so
the renderer turns the stored pixels; nothing is decoded client-side.
`view.conf.lua` holds `auto_orient`, `pan_step` and `keys`.

## gw-agent

The remote half of `glyphwire --ssh <dest>` and `gwssh`. It opens a normal
`GLYPHWIRE_SOCK` on the far machine and multiplexes every client that
dials it onto one ssh trunk back to the local host. The agent never parses
the protocol; it shuttles bytes, so remote `zoe` or `gw-view` draw exactly
as local ones do, images included.

## Developer tools

- `gw-probe` drives and inspects a live session from the command
  line (`zig build probe`).
- `gw-demo` shows truecolor runs, swatches, an icon panel and
  multi-script text.
- `gw-table-demo` exercises the table widget.
- `gw-notify` slides a nine-patch notification box in over whatever
  is on screen, on a layer of its own.
