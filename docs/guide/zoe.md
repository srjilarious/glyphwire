<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# zoe

zoe is a text editor with vim's modal grammar and VS Code's keys side by
side: counts, operators like `dd` and `yy`, and `:s` for people with vim
in their fingers, and Ctrl+S, Ctrl+P, Ctrl+Shift+P and Shift+arrow selection for
everyone else. Around the text it has what a project needs: a file tree,
tabs, split editor groups, multi-folder workspaces, tree-sitter
highlighting, language servers, a drop-down shell, and unsaved changes
that survive quitting.

This page covers `zoe` 0.40.0. Every key is in the
[zoe key reference](../zoe-keys.md).

![zoe with the file tree and two editor groups side by side](../images/zoe-split.png)

## Starting it

| Command | What it opens |
|---|---|
| `zoe file.zig` | That file |
| `zoe --line 120 file.zig` | That file at line 120 |
| `zoe src/` | The tree on `src/`, with an empty buffer |
| `zoe api/ web/` | A workspace: both folders, each its own section of the tree |
| `zoe project.zoe-workspace` | A saved workspace: folders, splits, tabs and theme. A VS Code `.code-workspace` opens too (its folder list) |

Typed in zoe's own shell panel (Ctrl+\`), `zoe file` opens the file in
*that* zoe, like `code` from VS Code's terminal, and `zoe dir` adds the
folder to its tree. `--wait` returns once the tab is closed, so
`EDITOR='zoe --wait'` works for git; `--new` forces a separate zoe.

## The screen

- **The file tree** on the left. Ctrl+B (or Ctrl+N, which also works
  under gmux) shows, hides and focuses it.
- **Editor groups**, each a tab strip over a buffer. `:vsplit` / `:split`
  (or Ctrl+W v / s) split the focused group; drag the divider to resize.
  A split starts as a second view of the same file, with its own cursor
  and scroll over the one text.
- **The status line** at the bottom: mode, file, position, diagnostics
  and messages. The `:` command line opens there.
- **The shell panel**, Ctrl+\`: a `gw-shell` docked over the bottom (or
  any edge, or floating; `:shell float`). Drag its edge to resize it.
  Clicking the tree or a buffer takes the keyboard back with the panel
  still up.

Click a tab to show it, middle-click or its × to close it, drag it to
reorder or onto another group to move it (Ctrl+drag copies it there).
Resting the pointer on a tab shows the file's full path.

## Modes

zoe starts in **normal** mode, as vim does. Set `start_mode = "insert"`
in `zoe.conf.lua` to have every buffer open ready to type instead.

| Mode | Enter it with | What keys do |
|---|---|---|
| Normal | Escape | Motions, operators and commands: `hjkl`, `w`, `dd`, `yy`, `p`, `u`, `gg`, `G` |
| Insert | `i`, `a`, `o`, `O`, `A`, `I` | Type text. Arrows, Ctrl+arrows and Shift+arrows move and select as in VS Code |
| Visual | `v` (characters), `V` (lines) | Select, then `d`, `y`, `c`, `>` / `<` |
| Command | `:` | An ex command line with history and Tab path completion |

If you never want modes: Ctrl+S saves, Ctrl+Z / Ctrl+Shift+Z undo and
redo, Ctrl+C / Ctrl+X / Ctrl+V copy, cut and paste, Ctrl+A selects all,
Ctrl+G goes to a line, Ctrl+/ comments, Ctrl+F finds and Shift+arrows
select, in any mode. With `start_mode = "insert"` insert mode is then an
ordinary editor and Escape is only needed for vim's keys.

## Finding every command: the palette

**Ctrl+Shift+P** opens the command palette. It lists every action that
isn't a plain motion or typing key, every `:` command, and every
`:set` option, each with its `:` form and the key that runs it in the
current mode:

```
Close Tab                 :bd          Ctrl+F4
Split Group Right         :vsplit
Toggle Word Wrap                       Alt+Z
```

Type to filter: by name, or by the `:` form (`bd` finds Close Tab).
Enter runs it; a command that needs an argument (`:theme`) puts the `:`
line up for you to finish, and one that needs a file or folder (Open
File..., Save As..., Add Folder to Workspace...) puts up the file dialog. Recently used commands list
first, and commands added by extensions show here too.

That makes the palette the way to discover zoe: open it, type a word,
and read the key off the right-hand column.

## Everyday keys

| Key | Action |
|---|---|
| Ctrl+P | Fuzzy-find a file in the workspace |
| Alt+P | Fuzzy-find among the focused group's open files, most recent first |
| Ctrl+Shift+P | Command palette |
| Ctrl+S | Save (a new buffer asks where) |
| Ctrl+Alt+O | Open a file by browsing folders (`:open`) |
| Ctrl+Shift+S | Save as, browsing for the folder (`:saveas`) |
| Ctrl+C / Ctrl+X / Ctrl+V | Copy, cut, paste; with no selection copy and cut take the line |
| Ctrl+A | Select all |
| Ctrl+G | Go to line: `N` or `N:col`, previewed as you type, Escape goes back |
| Ctrl+Tab / Ctrl+Shift+Tab | Next / previous tab |
| Ctrl+F4 or Ctrl+W x | Close the tab |
| Ctrl+Shift+N | New scratch buffer |
| Ctrl+F / Ctrl+H | Find / find and replace widget |
| `/` and `?`, then `n` / `N` | Search forward / back in normal mode |
| Shift+Enter | Jump: label every visible word with two letters, type one to go there |
| Ctrl+arrows | Move by word part (camelCase, snake_case); also between groups in normal mode |
| Alt+Up / Alt+Down | Move the line (Shift+Alt copies it) |
| `za`, `zM`, `zR` | Toggle a fold, close all, open all |
| `gd`, `K` | Go to definition, hover documentation (with a language server) |
| Ctrl+O / Ctrl+I | Back / forward through jumps |
| Ctrl+W | Window prefix: `v` / `s` split, `w` next group, `z` zoom, `q` close the group |
| Alt+H | Show dotfiles and `.gitignore`d files in the tree |
| Ctrl+Shift+E | Find the current file in the tree |

### In the file tree

| Key | Action |
|---|---|
| `j` / `k`, arrows, `g` / `G` | Move |
| Enter, Space, `l` | Open the file or folder |
| Alt+Enter, Ctrl+click, Alt+click | Open in the associated program: images in `gw-view`, Markdown in `gwmd` |
| Super+Enter, Ctrl+Alt+click, Super+click | Open with the desktop's application (`xdg-open`); not in a remote session |
| `a` (or Shift+F4) | New file; a name ending in `/` makes a folder, and `sub/new.zig` makes `sub` too |
| F7 | New folder |
| `r` (or F2) | Rename in place |
| `d` / `D` | To the trash / delete for good, after a `y` |
| `c`, `x`, `p` | Copy, cut, paste; a paste never overwrites, it offers a free name |
| `f` | Jump by name prefix |
| `/` | Search the whole tree, opening folders as needed |
| Ctrl+C or Ctrl+Shift+C | Copy the entry's absolute path |
| `q`, Escape | Back to the buffer |

## Workspaces

A workspace is several folders open as one session, each a section of
the tree, with Ctrl+P and the tree's search covering all of them.
`:addfolder dir` and `:rmfolder` change the folders (a bare
`:addfolder` lets you browse for one), `:wssave file`
writes everything (folders, the split layout, every group's tabs, the
focus, the sidebar's width and whether it is shown, and the theme) to a
`.zoe-workspace`, and `:wsopen file` (or a bare `:wsopen`, to browse)
switches to one. A workspace you
opened is saved again when you quit.

A session without a `.zoe-workspace` remembers the same things (minus
folders and theme) on its own: quit a plain `zoe` and the next one opens
with the same splits, tabs and sidebar. `zoe file` still opens just that
file, keeping only the sidebar. By default there is one memory for every
plain session; `session_memory = "folders"` in `zoe.conf.lua` keeps one
per set of folders instead, and `"off"` turns it off.

A workspace keeps a theme picked by name. To drop it without editing the
file, run `:theme window` to follow the window's theme, or `:theme config`
to go back to `zoe.conf.lua`'s. Both are also the first rows of `:themes`
and are listed in the palette ("Follow the Window's Theme", "Use
zoe.conf.lua's Theme"). The next save leaves the theme out of the
workspace file. `:theme` alone shows the current theme and where it
comes from.

## Unsaved changes and hot exit

Every modified buffer is copied to `$XDG_STATE_HOME/glyphwire/zoe/backups`
about a second behind your typing, never next to the file. So `:q` quits
even with unsaved changes, and reopening the file brings them back as
one undoable step, as VS Code's hot exit does. `:q!` throws them away and
`:recover` opens every backup no tab has.

`:wa` writes every modified buffer at once, and `:wqa` (or `:xa`) writes
them and quits. `:qa` is `:q` under the name used with several files
open: zoe quits as a whole either way.

## Find in files

Ctrl+Shift+F (or `:grep pattern`) searches every folder in the sidebar
with ripgrep, as you type. Matching lines are listed on the left as
`path:line`, and the file around the selected one is shown on the right,
highlighted, with the match marked. Up and Down move through the hits and
Enter opens one at the match; Ctrl+O goes back. Alt+R switches between a
regular expression and literal text, and Alt+C steps through smart case,
match case and ignore case. The pattern and its results are still there
the next time you open it. ripgrep (`rg`) has to be installed, and
`.gitignore`d files are skipped the way it skips them.

## Line endings, whitespace and read-only files

A CRLF file stays CRLF. zoe notices the line ending as it reads a file,
shows `CRLF` on the status line, and writes every line back that way,
including the ones you add. A file that mixes the two is saved with
`line_ending` from `zoe.conf.lua` (LF unless set), and the open says so.
`:set ff=crlf` or `:set ff=lf` converts a file on purpose.

Saving trims spaces and tabs from the ends of lines, except in Markdown,
where two trailing spaces are a line break. While you're typing, the line
the cursor is on is left alone. `insert_final_newline` (off by default)
ends a file that doesn't with a newline. Both are one undo step, so `u`
after a save puts the whitespace back. `:set trim=off` or
`:set finalnewline=on` overrides them for one buffer.

`zoe -R file`, `:view file` and `:set ro` open or make a buffer read-only:
`RO` on the status line, no edits, and `:w` refused unless it is `:w!`.
A file you can't write opens read-only by itself. `:set noro` makes it
editable again.

## Saving safely

A save writes a new file next to the old one and renames it into place,
so a crash or a full disk mid-save leaves the old file whole. The file
keeps its mode and owner, and a symlink stays a symlink. A file with more
than one hard link, or one in a directory you can't create files in, is
written in place as before.

If something else changed the file since zoe read it, `:w` and Ctrl+S
stop and ask `changed on disk since it was read: overwrite? (y/n)`. `n`
(or Escape) keeps the other version on disk; `:e!` then loads it. `:w!`
writes without asking. `:wa` writes the rest first and asks about each
changed file in turn, and `:wq` / `:wqa` quit once every answer was `y`.

## Language servers

zoe starts a language server for a file when one is configured and its
binary is on `$PATH`. `zls` (Zig), `basedpyright` and `ruff` (Python) are
set up already. You get diagnostics (underlined, with a gutter sign and
the message in the status line; `]d` / `[d` step through them), `K`
hover, `gd` goto-definition and completion as you type (Ctrl+Space asks).
`:lsp` lists what is attached and what was looked for and not found.

Highlighting is tree-sitter: Zig, C, Python, Lua, Bash, JSON, TOML and
Markdown are bundled, with embedded languages (code blocks in Markdown)
highlighted too.

A file's language comes from its name: a `filenames` glob in the config
(`PKGBUILD`, `.bashrc` and the other shell dotfiles are built in), else its
extension. When neither says, `:syntax` picks one from a list, previewing
each, or `:setsyntax bash` names it. The pick drives highlighting, Ctrl+/,
indentation and the language servers alike, shows at the right of the
statusline, and is remembered for that file; `:setsyntax` alone goes back
to detecting it.

## zoe.conf.lua

Template: [`zoe/zoe.conf.template.lua`](../../zoe/zoe.conf.template.lua).
A working example: [`assets/zoe.conf.example.lua`](../../assets/zoe.conf.example.lua).

### Editor settings

```lua
config = {
    line_numbers = "relative",   -- false, "absolute", "relative"
    tab_width = 4,
    expand_tab = true,
    wrap = false,
    show_whitespace = true,
    auto_indent = true,
    auto_close = true,
    page_lines = 35,
    shell_position = "bottom",   -- "top", "left", "right", "float"
    backups = true,
    file_watch = "auto",         -- "inotify", "poll", "off"
    name_ellipsis = "middle",    -- or "end"; unset follows the window
    theme = "tokyo-night",       -- zoe's own theme (`:theme config`); absent follows the window
    line_ending = "lf",          -- "crlf": for new files, and mixed ones on save
    trim_trailing_whitespace = true,
    insert_final_newline = false,
    language_settings = {        -- the two above, per language
        markdown = { trim_trailing_whitespace = false },  -- built in
    },
}
```

Most of these can also be changed for the session with `:set`
(`:set wrap`, `:set lineno=relative`, `:set tabwidth=2`), which the
palette lists one by one.

### Key bindings

Every chord and named key (arrows, Home, Tab, F-keys) runs a *named
action*, and `keys` rebinds them by name. There are four tables: a key is
looked up first in the current mode's (`normal`, `visual`, `insert`) and
then in `global`. List only what you change; `false` takes a key away.

```lua
config = {
    keys = {
        global = {
            ["ctrl+h"] = "toggleHidden",   -- hidden files back on Ctrl+H
            ["alt+h"]  = "replace",
            ["ctrl+g"] = false,
        },
        insert = {
            -- Ctrl+arrows by whole word instead of word part.
            ["ctrl+left"]  = "wordLeft",
            ["ctrl+right"] = "wordRight",
            ["ctrl+d"]     = "deleteWordForward",
        },
        normal = {
            ["ctrl+t"] = "taskToggle",     -- an extension's command
        },
    },
}
```

To find an action's name, look it up in the palette (the names are in
[zoe-keys.md](../zoe-keys.md), which lists every action with its default
keys). Unmodified letters in normal and visual mode (`dd`, `gg`) are vim's
grammar and are not rebindable, nor are Escape, the `:` line's editing
keys, the tree's keys and the key after Ctrl+W.

### Opening files in other programs

```lua
config = {
    -- What Ctrl+click in the tree runs, by extension. {sel} is the
    -- file's path. Anything without an entry goes to xdg-open.
    open_actions = {
        pdf = "zathura",         -- path appended
        png = false,             -- xdg-open instead of gw-view
        log = { "less +F {sel}", terminal = true },
    },
    -- The modified clicks themselves; false makes one a plain click.
    tree_clicks = {
        ["alt+click"] = false,
        ["ctrl+shift+click"] = "openSystem",
    },
}
```

KDE and some other desktops use Super+click to move the window, so zoe
never sees it there. Ctrl+Alt+click does the same.

### Languages and language servers

```lua
config = {
    -- More extensions for a bundled grammar, or a new grammar from
    -- grammar_dirs (a directory holding parser.so and highlights.scm).
    languages = {
        { name = "c", extensions = { ".c", ".h", ".ino" } },
        { name = "bash", extensions = { ".envrc" }, comment = "#" },
        -- File-name globs, for files an extension can't name.
        { name = "bash", filenames = { "*.conf", "**/profile.d/*" } },
    },
    grammar_dirs = { "~/src/tree-sitter-grammars" },

    lsp = {
        servers = {
            { name = "zls", cmd = { "/opt/zls/zls" } },     -- a different binary
            { name = "ruff", enabled = false },             -- turn one off
            { name = "ty", languages = { "python" }, cmd = { "ty", "server" } },
        },
    },
}
```

### Extensions

Extensions are Lua scripts that add commands to the palette and the key
tables. zoe ships one, `task_journal`, a Markdown todo list and dated
journal compatible with VS Code's Task Journal extension. It is on by
default; name it to give it options, or set it to `false` to turn it off:

```lua
config = { extensions = { task_journal = { tags = { "MGMT", "BUG" } } } }
config = { extensions = { task_journal = false } }
```

Your own go in `~/.config/glyphwire/zoe/extensions/<name>.lua`.
`:extensions` lists what zoe found and whether each loaded, and
[zoe-extensions.md](../zoe-extensions.md) covers writing one.

## Not there yet

For a vim user:

- Text objects (`iw`, `i(`, `ap`), so no `ciw` or `di(`; and `c` as an
  operator (`cw`, `cc`), though `C`, `s` and visual `c` exist.
- `.` repeat, `f` / `t` / `;` in-line find, `%`, `{` / `}`, `H` / `M` / `L`,
  `zz` / `zt` / `zb`.
- Marks, macros and named registers.
- Regular expressions: `/` and `:s` match literal text. No `:g`.
- `gu` / `gU`, and manual folds (`zf`).

For a VS Code user:

- Replace across files (Ctrl+Shift+H); finding across them is
  Ctrl+Shift+F.
- F12 for definition, Ctrl+Shift+K delete line.
- Multiple cursors.

The pane layout itself is not configurable from `zoe.conf.lua` yet,
beyond what a saved workspace restores.
