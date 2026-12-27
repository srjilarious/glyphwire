<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Small tools

Five smaller programs that mostly work from the shell: two that draw
interactive output into the scrollback, the history picker behind
Ctrl+R, an image viewer, and the remote end of an ssh session.

This page covers `gw-ls` 0.13.1, `gw-grep` 0.11.0, `gw-hist` 0.10.0,
`gw-view` 0.13.0 and `gw-agent` 0.10.0.

## gw-ls

`ls` with file-type icons, or with `-l` a long listing drawn as a real
table. The table is kept by the window, not the program, so long after
`gw-ls` has exited you can click a column header to re-sort it.

![gw-ls -l -S: a long listing as a table](../images/ls-table.png)

| Option | Effect |
|---|---|
| `-l`, `--long` | Long listing: permissions, size, owner, group, modified time |
| `-a`, `--hidden` | Include dotfiles |
| `-L`, `--large` / `-S`, `--small` | Large icons (the default) or small, compact rows |
| `--bytes` | Sizes as a byte count instead of KB / MB / GB |
| `--git` / `--no-git` | Show or hide git status (shown by default) |
| `--tree` | A tree of everything below each directory |
| `-g`, `--ignored` / `-G`, `--no-ignored` | Show or hide what git ignores (shown by default, hidden with `--tree`) |
| `--depth n` | With `--tree`, show only `n` levels below each directory |

Inside a git working tree, files git ignores are dimmed and changed ones
get a mark after the name: ✖ conflict, ● modified, ✚ staged, » renamed,
? untracked. A directory shows the worst mark of anything inside it. The
status comes from `git status`, and if that takes longer than
`git_timeout_ms` (250 ms) the listing is drawn without marks rather than
late.

`-G` leaves ignored entries out, which suits a wildcard
(`gw-ls -G **/*.md`): a dim line at the end says how many there were.
`-g` shows them, and so does `-a`. The last of `-g` and `-G` wins, so
one can go in an alias and the other undo it for a run; `show_ignored`
and `tree_show_ignored` in `ls.conf.lua` set the defaults. A single path
is always shown, so `gw-ls -G zig-out` still lists an ignored directory.

A name too long for its column loses its middle (`Some Show…E07.mkv`),
so the extension stays readable. `name_ellipsis = "end"` in
[`host.conf.lua`](glyphwire.md#hostconflua) cuts the end instead, for
every program, or in `ls.conf.lua` for gw-ls alone.

![gw-ls -S and gw-ls -l -S in a git working tree](../images/ls-git.png)

Tracked files that were deleted, and folders that are gone entirely,
are still listed: struck through, with ✗ (yellow when the deletion
isn't staged, green after `git rm`). They have no size or owner in
`-l`, and clicking one opens nothing, but Ctrl+click marks it like any
other entry, so Ctrl+Shift+C copies its full path. gw-shell's
`open_actions` can give them an action under the key `deleted`, such as
`git restore {sel}`.

Clicking an entry in the output runs its open action: a directory `cd`s
there and lists it again with the same flags (`gw-ls -aS` stays `-aS`),
and files open by type (text in zoe, images in gw-view). Ctrl+click marks
several, and Alt+drag carries an entry into another Wayland program,
even from far back in the scrollback. What each type opens with is
gw-shell's `open_actions` (see [gw-shell](gw-shell.md#shellconflua)).

**Trees.** `gw-ls --tree` lists a directory with everything below it, as
an outline kept by the window: click ▾ to fold a directory, also after
`gw-ls` has exited. Each entry works as in the other listings (click,
Ctrl+click and Ctrl+Shift+C for full paths, Alt+drag), and a directory
picked in a tree is listed as a tree again. Given files instead, it shows
just those under their directories, which suits a wildcard that gw-shell
expands:

```
gw-ls --tree **/*.mkv
```

What git ignores is left out, including files a wildcard matched, and a
dim line at the end says how many entries that was. `-g` shows
them. A single path is always shown, so `gw-ls --tree zig-out` works on
an ignored directory. Symlinks aren't followed, and deleted files aren't
in a tree. With `-l`, size and modified time follow the name; `-L`
and `-S` change nothing. A tree in a window stops at 20,000 entries and
says so; outside glyphwire it is printed with `├──` lines and no limit.

`gw-ls` is not `ls`: alias it if you want it to be
(`alias("ls", "gw-ls -S")` in `shell.conf.lua`).

**ls.conf.lua** ([template](../../ls/ls.conf.template.lua)) sets the
icon sizes and the git status:

```lua
config = { small_icon_px = 16, large_icon_px = 32, git = true, git_timeout_ms = 250 }
```

Which icon set is drawn (Oxygen, Material, Papirus) is `icon_theme` in
`host.conf.lua`.

## gw-grep

ripgrep, with the hits drawn as a collapsible outline in the scrollback:
one branch per file, one per hit, with syntax-highlighted context lines.
The outline is kept by the window, so ▸ still expands a hit after
`gw-grep` has exited, and clicking a line opens the file at that line.

![gw-grep hits as an outline](../images/grep.png)

```
gw-grep [options] <pattern> [path...]
```

| Option | Effect |
|---|---|
| `-i`, `-w`, `-F` | Ignore case, whole words, literal pattern |
| `--hidden` | Search hidden files too |
| `-A n`, `-B n`, `-C n` | Context lines after, before, or both (default 10 after, 3 before) |
| `--expand` / `--collapse` | Start with every hit expanded / every file collapsed |
| `--no-syntax` | Skip highlighting |
| `-m n` | Stop after `n` hits (default 1000, `0` for all) |

Needs `rg` on `$PATH`. Highlighting uses zoe's grammars. No config file.

## gw-hist

The fuzzy picker gw-shell opens on **Ctrl+R** (history) and **Alt+C**
(frecent directories). Type to filter; the list re-ranks as you type.

| Key | Action |
|---|---|
| Up / Down, PageUp / PageDown | Move |
| Ctrl+R | Next match down, wrapping, like a shell's reverse search |
| Tab | Switch between history and directories |
| Enter | Put the history line at the prompt, or `cd` to the directory |
| Ctrl+U | Clear the query |
| Escape, Ctrl+C | Close |

It has no config file and its keys aren't rebindable yet.

## gw-view

An image viewer for PNG, JPEG, BMP and GIF.

![gw-view drawing the glyphwire logo inline in the shell](../images/view.png)

| Command | What it does |
|---|---|
| `gw-view photo.png` | Draw it into the scrollback at the cursor and exit, shrunk to the window's width if wider |
| `gw-view -s full photo.png` | Draw it at its natural size |
| `gw-view -i photo.png` | Open it on a screen of its own with zoom and pan |

In the interactive view: `hjkl` or arrows pan, Space / Shift+Space move
a screenful, Home / End go to the top and bottom, `f` / `w` / `t` /
`1` fit the image, its width, its height, or show it at natural size,
`+` / `-` zoom, `r` / Shift+R turn it a quarter clockwise or
counter-clockwise, and `q` or Escape quit.

Photos come up the right way round: gw-view reads the EXIF orientation
a camera or phone records (JPEG, and PNG's `eXIf` chunk) and turns the
image to match, both inline and in the interactive view. `r` turns it
from there. A turn is remembered with the image's zoom and position
while the viewer is open; the file itself is never changed.

PageDown / PageUp show the next or previous image in the same folder
(names in natural order, so `img2` comes before `img10`) and stop at
the first and last. `]` / `n` and `[` / `p` do the same but wrap around
the folder. Each image keeps its zoom and position while the viewer is
open, so going back to one puts you where you left it; one you haven't
seen yet opens at the starting size. The status row shows where you are
in the folder (`3/17`).

**view.conf.lua** ([template](../../view/view.conf.template.lua)) turns
off the EXIF rotation, sets the pan step, and rebinds keys by action
name:

```lua
config = {
    auto_orient = true,
    pan_step = 3,
    keys = { ["e"] = "rotateClockwise", ["shift+e"] = "rotateCounterClockwise" },
}
```

## gw-agent

The far end of a remote session. `glyphwire --ssh host` (or `gwssh host`
from the shell) runs `gw-agent` on `host` over ssh. It opens a normal
glyphwire socket there and carries every program that connects to it
back over the one ssh connection, so a remote zoe, gw-ls or gw-view
draws in your window exactly like a local one, images included. It
never reads the protocol, only forwards bytes.

You don't run it yourself. It does need to be installed on the remote
machine: the release packages install it, and `provision_remote` puts
one in `~/.local/share/glyphwire/bin`, which is tried first.
`glyphwire --ssh host --remote-command /path/to/gw-agent` points at a
copy elsewhere.
