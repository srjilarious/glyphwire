// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! `applib` -- application-level helpers shared by at least two of the
//! glyphwire programs, gathered as one build module so each program (and
//! the test runner) can import them. A Zig module can't reach across
//! directories with a relative `@import`, which is why these don't just
//! sit in whichever program wrote them first.
//!
//! The bar for living here is "two or more applications use it". Code
//! only one program needs stays in that program's own directory, and
//! the wire protocol, server and client stay in the `glyphwire` library
//! (`src/`) -- `applib` builds on that library's public API and never
//! reaches into its internals.
//!
//! Licensed MPL-2.0 like `src/`, so it may import `glyphwire` but must
//! never import one of the GPL program modules (`shell_support`,
//! `zoe_support`, ...); see CONTRIBUTING.md.
//!
//! What's here, and who shares it:
//!
//!   `lineedit`   the one-line text field (gw-shell, salacommander, zoe)
//!   `keybind`    named actions bound to key chords and typed characters
//!                (salacommander, zoe, gw-read, gwmd, gw-hist, gmux; the
//!                host's chords, as its own module)
//!   `shellpanel` an embedded `gw-shell` panel (salacommander, zoe)
//!   `wordsplit`  shell-style word splitting and quoting (gw-shell,
//!                salacommander)
//!   `history`    the command history file format (gw-shell, gw-hist,
//!                zoe's `:` and `/` lines)
//!   `pathcomplete` filename completion of a typed word (gw-shell's
//!                Tab), and a field's Tab completer and its dropdown
//!                (zoe's `:` line, salacommander's Alt+D field)
//!   `fsops`      make a directory / file, rename in place
//!                (salacommander, zoe's sidebar)
//!   `tabstrip`   a tab strip's scroll arrows, window and scroll state
//!                (zoe, salacommander)
//!   `fileops`    copy / move / trash / delete over absolute paths, with
//!                the questions going out through hooks (salacommander's
//!                F5/F6/F8, zoe's sidebar `p`)
//!   `trash`      the freedesktop.org trash: move an entry to it
//!                (`fileops`, salacommander's F8, zoe's sidebar `d`)
//!   `names`      file names cut to fit, by the window's setting
//!   `homepath`   `~` <-> `$HOME` (gw-shell, zoe, salacommander's
//!                titles), and a typed path
//!                made absolute (gw-ls, gw-grep, gw-read, gwmd,
//!                salacommander, zoe)
//!   `fullscreen` opening a program's own context: title, caret, theme,
//!                size (gwmd, gw-read, salacommander, zoe, gw-hist), and
//!                keeping its title current (zoe, salacommander)
//!   `statusmessage` a one-line status message in a fixed buffer
//!                (gwmd, gw-read, salacommander, the file picker)
//!   `cli`        exit with a message, connect client + listener
//!                (gwmd, gw-read, gw-grep, gw-hist, gmux, salacommander,
//!                zoe, gw-probe)
//!   `splittree`  the binary split tree mirroring a host split tree, and
//!                directional focus between its leaves (gmux, zoe)
//!   `zjump`      the `zj` frecency directory database (gw-shell,
//!                gw-hist --dirs)
//!   `fuzzy`      the subsequence matcher (gw-hist, zoe, salacommander)
//!   `gitignore`  `.gitignore` matching + hidden-file rule (zoe,
//!                salacommander)
//!   `listcursor` a list's pick + scroll (zoe's menus, gw-shell's Tab
//!                picker, gw-hist, `finder`, salacommander's panes; also
//!                glyphwire-host, as its own module)
//!   `walk`       the recursive `.gitignore`-aware directory walk
//!                (`finder`, zoe's `/` tree search)
//!   `finder`     the fuzzy file finder model (zoe, salacommander)
//!   `finderpopup` the framed popup drawn around a `finder` (zoe's
//!                Ctrl+P, salacommander's F3)
//!   `palette`    the Ctrl+Shift+P command palette over a program's
//!                named actions (zoe, salacommander)
//!   `popupframe` the framed, shadowed chrome both popups above are
//!                drawn in
//!   `filepicker` the file dialog's model: a folder's listing, places,
//!                type filters and the name field (zoe; written to be
//!                salacommander's too)
//!   `filedialog` the file dialog drawn around a `filepicker` (zoe's
//!                Open File..., Save As..., Add Folder..., Open
//!                Workspace...)
//!   `filetype`   "is this text?" (zoe, salacommander)
//!   `entries`    directory scanning and per-entry classification
//!                (gw-ls, salacommander)
//!   `format`     ls-style size / permission / date formatting (gw-ls,
//!                salacommander)
//!   `gridlayout` column-major grid packing (gw-ls, salacommander)
//!   `icons`      file name -> icon name (gw-ls, salacommander, zoe)
//!   `inotify`    waking a run loop when watched directories change
//!                (zoe's `file_watch`, gwmd's reload)
//!   `gitstatus`  the git state of a directory's entries, from a
//!                time-boxed `git status` (gw-ls, salacommander)
//!   `openexternal` handing a link or path to `xdg-open`, behind one
//!                scheme policy (gwmd's links, salacommander's
//!                Alt+double-click, zoe's sidebar)
//!   `openaction` which program opens a file, by extension
//!                (salacommander, zoe's sidebar); the Lua half is the
//!                separate `openactionconf` module
//!   `childexit`  noticing a started program's exit without waiting for
//!                it (salacommander, zoe)
//!   `interrupt`  keeping Ctrl+C from killing an interactive program
//!                (zoe, gw-hist, salacommander, gmux)
//!   `rg`         parsing `rg --json` output into per-file hits
//!                (gw-grep, zoe's find in files)
//!   `syntax`     tree-sitter highlighting: grammar registry, theme,
//!                per-line colour spans (zoe, gw-grep)
//!   `theme`      the built-in colour themes and resolving a config's
//!                own (zoe, gw-grep); the Lua half is the separate
//!                `themeconf` module, see applib/themeconf.zig
//!
//! Four Lua-dependent pieces sit in this directory but are separate
//! build modules, so a program without Lua doesn't link it: `luaconf`
//! (reading and running a `*.conf.lua`, typed field readers; every
//! program with a config), `themeconf`, `dividerconf` and
//! `openactionconf`.

pub const lineedit = @import("lineedit.zig");
pub const interrupt = @import("interrupt.zig");
pub const openexternal = @import("openexternal.zig");
pub const openaction = @import("openaction.zig");
pub const childexit = @import("childexit.zig");
pub const inotify = @import("inotify.zig");
pub const gitstatus = @import("gitstatus.zig");
pub const keybind = @import("keybind");
pub const shellpanel = @import("shellpanel.zig");
pub const wordsplit = @import("wordsplit.zig");
pub const history = @import("history.zig");
pub const zjump = @import("zjump.zig");
pub const fuzzy = @import("fuzzy.zig");
pub const gitignore = @import("gitignore.zig");
pub const finder = @import("finder.zig");
pub const popupframe = @import("popupframe.zig");
pub const finderpopup = @import("finderpopup.zig");
pub const filepicker = @import("filepicker.zig");
pub const filedialog = @import("filedialog.zig");
pub const palette = @import("palette.zig");
pub const themepicker = @import("themepicker.zig");
pub const filetype = @import("filetype.zig");
pub const entries = @import("entries.zig");
pub const format = @import("format.zig");
pub const gridlayout = @import("gridlayout.zig");
pub const icons = @import("icons.zig");
pub const homepath = @import("homepath.zig");
pub const names = @import("names.zig");
pub const cli = @import("cli.zig");
pub const fullscreen = @import("fullscreen.zig");
pub const splittree = @import("splittree.zig");
pub const walk = @import("walk.zig");
pub const imagefolder = @import("imagefolder.zig");
pub const listcursor = @import("listcursor");
pub const fsops = @import("fsops.zig");
pub const fileops = @import("fileops.zig");
pub const trash = @import("trash.zig");
pub const pathcomplete = @import("pathcomplete.zig");
pub const tabstrip = @import("tabstrip.zig");
pub const statusmessage = @import("statusmessage.zig");
pub const StatusMessage = statusmessage.StatusMessage;
pub const rg = @import("rg.zig");
pub const syntax = @import("syntax.zig");
pub const theme = @import("glyphwire").theme;

pub const LineEdit = lineedit.LineEdit;
