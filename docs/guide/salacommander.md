<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# salacommander

A two-pane file manager in the Norton Commander and Midnight Commander
tradition: two directory listings side by side, the function keys along
the bottom, and every operation working from the active pane to the
other one. On glyphwire it also has file-type icons, tabs, real
scrollbars, drag and drop (including out of the window into other
programs), and root operations behind a password dialog.

This page covers `salacommander` 0.24.0.

![salacommander with the repository on the left and docs/ on the right](../images/salacommander.png)

## Starting it

| Command | What it opens |
|---|---|
| `salacommander` | The last session's tabs, or the current directory |
| `salacommander ~/src ~/Downloads` | Those directories, left and right |
| `salacommander -L` / `-S` | Both panes in the large or small icon view |
| `salacommander -a` | With hidden files shown |

Quitting saves every tab with its directory, cursor, view, sort and
history, and the next start reopens them. A directory you name on the
command line is then shown in the tab already open on it, or a new one.

## The screen

Each pane is a tab strip (shown once a pane has two tabs), its path, a
listing with name, size and modified columns, and a status line with the
item count and total size. Across the bottom, the **key bar** shows what
each F-key does. Hold Shift, Ctrl or Super and it changes to show what
the keys do *with* that modifier, so the bar is the reference for every
function key.

The **active pane** is the one with the cursor. Copy, move and similar
operations act on its marked entries (or the one under the cursor) and
use the other pane's directory as the destination.

Each pane follows its folder on disk: a file another program adds,
deletes, renames or writes shows up on its own, with the cursor and the
marks left where they were. A folder that's deleted out from under a
pane takes it up to the nearest one still there. On network and FUSE
mounts (NFS, SMB, sshfs) the pane checks once a second instead, and
sees files come and go but not change in place; `dir_watch` picks
another way, or turns it off.

**Git status.** Inside a git repository each name carries the mark gw-ls
shows: ✖ conflict, ● modified, ✚ staged, » renamed, ? untracked.
Ignored names are dimmed, and a folder shows the worst state inside it.
The listing never waits for git: the marks fill in a moment after it,
and follow the repository, so a `git add` or a commit in a terminal
updates them. `git_status = false` turns them off, the palette's
"Toggle Git Status" switches them for the session (bind
`toggleGitStatus` to a key if you use it often), and
`git_mark_position` lines them up in a column (the default) or puts
each right after its name.

Tracked files that were deleted, and folders that are gone entirely,
stay in the listing, struck through with ✗ (yellow when the deletion
isn't staged, green after `git rm`). Ctrl+Shift+C copies their full
paths. Nothing else acts on them: copy, move, rename, edit and the rest
skip them, and the bar says why.

## Moving around

| Key | Action |
|---|---|
| Up / Down, PageUp / PageDown, Home / End | Move the cursor |
| Typing letters | Jump to the first entry starting with what you type |
| Enter | Open a directory, or run the file's open action |
| Alt+Up | Up to the parent directory |
| Alt+Left / Alt+Right | Back / forward through the directories this pane has shown |
| Alt+Down | Pick from that history |
| Alt+D | Edit the path in place (see below) |
| Tab | Switch to the other pane |
| Alt+O | Show this directory in the other pane too |
| Ctrl+U | Swap the panes, tabs and all |
| Ctrl+T, Ctrl+W | New tab on this directory, close the tab |
| Ctrl+Tab / Ctrl+Shift+Tab | Next / previous tab |

**Typing a path.** Alt+D (or a click on the path) turns it into a field,
and Enter goes there. As you type, a dimmed hint shows how the path
could continue, as in gw-shell: a directory either pane has visited, or
else the first folder on disk that matches. Right or End takes the hint.
Tab completes the last part of the path from the folders on disk; when
several match, it fills in what they share and opens a list under the
field. Tab, Shift+Tab, Up and Down move through the list, Enter puts the
choice in the field (a second Enter goes there), and Escape closes the
list. Only folders are offered.

## Marking and file operations

Space or Insert marks entries; Ctrl+A (or keypad +) marks all and Ctrl+D
(or keypad −) clears. Then:

| Key | Action |
|---|---|
| F1 | File menu: change permissions (twelve toggles kept in step with the octal value) or owner and group, recursively if asked |
| F2 | Rename in place |
| F3 | Find files below this directory (fuzzy) |
| F4 | Edit the file in zoe; Shift+F4 a new file |
| F5 | Copy to the other pane |
| F6 | Move to the other pane |
| F7 | New directory |
| F8, Delete | To the desktop trash |
| Shift+F8, Shift+Delete | Delete for good |
| Ctrl+F3..Ctrl+F6 | Sort by name, extension, size, time |
| Ctrl+C, Ctrl+X | Copy or cut the selection to the clipboard as files |
| Ctrl+V | Paste the clipboard's files here (moves them after a cut) |
| Ctrl+Shift+Z | Zoom: this pane takes the whole width (again to put both back) |
| Ctrl+1 / Ctrl+2 | Small / large icon view |
| Ctrl+H | Show hidden files |
| Ctrl+R | Reread both panes (they also follow the disk on their own) |
| Ctrl+J | Background operations pane |
| F10, Ctrl+Q | Quit |

**The clipboard.** Ctrl+C and Ctrl+X put the marked entries (or the
one under the cursor) on the desktop clipboard as files, and Ctrl+V
pastes into the active pane's folder, in any pane or tab. The clipboard is
the desktop's, so files copied here paste into Dolphin or Nautilus and
theirs paste here. A paste runs in the background like F5. A cut pasted
once is used up. Ctrl+Shift+C still copies the paths as text, for a command
line. Over `--ssh` the file clipboard is off, since the paths would name
files on the other machine; F5 and F6 still work there.

**Zoom.** Ctrl+Shift+Z hides the other pane so the active one takes the
whole width; Tab swaps which pane fills it, and Ctrl+Shift+Z again puts
both back where the band was.

**As root.** The same function keys with **Super** held do the operation
through sudo: Super+F5 copies as root, Super+F8 deletes, Super+F4 edits
with `sudoedit`. A masked password dialog asks once, and the password is
never passed down a pipe.

## Background operations

Copy, move, trash and delete run in the background once you confirm them,
so the panes stay usable while a big copy runs. Jobs run one at a time in
the order you gave them, and the panes reread when each one finishes.
While any are unfinished, the right end of the key bar shows the one
running and how many wait.

**Ctrl+J** opens the operations pane: every job, queued, running or
recently done, with a state icon, a progress bar (bytes for a copy,
entries otherwise), the rate and the file it's on.

| Key | In the operations pane |
|---|---|
| Up / Down | Pick a job |
| Space | Pause or resume it (a queued job is held back instead) |
| Delete | Cancel it. A copy cancelled partway leaves no half-written file |
| Enter | Answer its question, or start a queued job now |
| r | Start a queued job now, beside the one running |
| x | Clear finished jobs from the list |
| Escape, Ctrl+J | Close |

When a job hits a question ("target exists", "this failed, carry on?"),
it waits. The key bar shows a warning icon and how many need an answer,
and Enter on the job in the pane brings up the usual dialog. Set
`operation_questions = "dialog"` to have the dialog come up as soon as
the question does. A job waiting on an answer keeps its turn; Enter or
**r** on a later one starts it anyway.

Root jobs (Super+F5, Super+F6, Super+F8) are queued too. The password is
asked when you confirm, and pause and cancel work on them the same way.

Quitting with jobs unfinished asks: **Wait** (quit when they're done),
**Stop and quit**, or **Cancel**.

**With the mouse.** Click to move the cursor, double-click to open, drag
the divider to resize the panes. Ctrl+click or right-click marks an
entry, and Shift+click marks every entry from the cursor to the one you
click, adding to what's already marked. Drag files onto a folder or the other
pane to move them, Ctrl+drag to copy, and on Wayland Alt+drag carries a
file (or the marked set) out into another program. Alt+double-click opens
an entry with the desktop's own application (`xdg-open`), whatever
`open_actions` says; `alt_double_click` in the config picks another action
for it. In a remote session nothing goes to `xdg-open`, which would run on
the far machine; the bar says so instead.

Launches never block the file manager: a file opened in zoe or gwmd
comes up over it, and salacommander comes back (and rereads both panes)
when it exits. An open action marked `terminal = true` (see below) runs
on a terminal screen of its own in the same way, and that screen goes
away when the program exits.

## Finding every command: the palette

**Ctrl+Shift+P** lists every action by name with its key. Together with
the key bar, that covers everything salacommander can do.

## The shell panel

**Ctrl+\`** drops a `gw-shell` over the window. It follows the active
pane: change directory or switch sides and the panel's shell is already
there by its next prompt. Ctrl+\` again hides it with its history and
half-typed line intact; `exit` in it closes it. While it has the
keyboard, the key bar shows "Focus: terminal" and the key that brings
you back to the files, and holding a modifier doesn't change it.

## salacommander.conf.lua

Template: [`salacommander/salacommander.conf.template.lua`](../../salacommander/salacommander.conf.template.lua).

```lua
config = {
    view = "large",              -- or "small"
    show_hidden = false,
    restore_session = true,      -- reopen last run's tabs
    dir_watch = "auto",          -- or "inotify", "poll", "off"
    git_status = true,           -- git marks by the names
    git_mark_position = "column", -- or "after_name"
    name_ellipsis = "middle",    -- or "end"; unset follows the window
    page_lines = 6,

    -- What Enter runs, by extension. {sel} is the file's path.
    -- Anything without an entry goes to xdg-open.
    open_actions = {
        pdf  = "zathura",        -- path appended
        md   = "gwmd {sel}",
        png  = false,            -- back to xdg-open
        -- A terminal program gets a screen of its own (gw-shell --run).
        log  = { "less +F {sel}", terminal = true },
    },

    -- What F4 runs. A terminal editor needs the table form.
    editor = "zoe",
    -- editor = { "vim {sel}", terminal = true },

    -- A background job's question: "pane" waits for Ctrl+J,
    -- "dialog" asks at once.
    operation_questions = "pane",

    shell_position = "bottom",   -- "top", "left", "right", "float"

    -- Rebind actions by name; false unbinds a chord.
    keys = {
        ["ctrl+up"] = "upToParentDir",
        ["delete"] = false,
    },

    -- If your desktop takes Super, move the root actions in the F1 menu.
    menu_keys = {
        ["alt+shift+m"] = "sudoChmod", ["super+m"] = false,
    },

    theme = "nord",              -- salacommander's own theme
}
```

The template lists every action name with its default chord
(`cursorUp`, `historyBack`, `swapPanes`, `sudoCopy`, `sortBySize`, ...).
Default open actions already send `.md` to gwmd, `.cbz` / `.cbr` to
gw-read and images to gw-view.

## Not there yet

- Whether a program needs a terminal can't be told before it runs, so
  a terminal editor or viewer has to be marked `terminal = true`; left
  unmarked, it gets no screen.
- chmod/chown (F1), F7 and F2 still run in the foreground.
- Open actions are single commands: quotes keep a word whole, as in
  gw-shell, but there are no pipes, `$VARS` or globs. The editor run as
  root (Super+F4) is still split on plain spaces, since sudo splits it
  that way itself.
- With two salacommanders open, the last one to quit decides the saved
  session.
- Some desktops (KWin among them) grab Super chords; rebind the root
  actions in `keys` and `menu_keys` if Super+F-keys never arrive.
