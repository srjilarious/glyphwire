// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's modal editing state machine: the buffer, the cursor, the mode,
//! and the pending-command state that turns a stream of keystrokes into
//! edits.
//!
//! **Input arrives the way glyphwire delivers it**, as two streams rather
//! than one: `feedText` takes committed text (post-layout, post-dead-key,
//! post-IME -- glyphwire's `text` notification) and `feedKey` takes named
//! physical keys (`"escape"`, `"backspace"`, `"left"`, ... -- the
//! `key_down` notification). That split is not an accident of the
//! protocol; it is exactly what a modal editor wants. Normal-mode
//! commands *are* characters, so dispatching them off `text` makes `j`
//! mean "down" on Dvorak and AZERTY too, while Escape and the arrows have
//! no character to carry them and come through as keys.
//!
//! **This module does no IO.** `:w` doesn't write a file; it returns an
//! `Outcome.write` and the host does the writing, then calls `markSaved`.
//! That keeps the whole state machine testable with nothing but an
//! allocator, and keeps the eventual Lua command layer honest -- a script
//! that runs `:w` goes through the same outcome the keystroke does.

const std = @import("std");
const glyphwire = @import("glyphwire");
const buffer = @import("buffer.zig");
const motion = @import("motion.zig");
const display = @import("display.zig");
const wrap_mod = @import("wrap.zig");
const search = @import("search.zig");
const cmdhistory = @import("cmdhistory.zig");
const actions = @import("actions.zig");
const fold = @import("fold.zig");
const substitute = @import("substitute.zig");
const tabs = @import("tabs.zig");
const fileformat = @import("fileformat.zig");

const Buffer = buffer.Buffer;
const Pos = buffer.Pos;

/// The modes this cut implements. vim's "command mode" is what everyone
/// calls normal mode; `command` here is the `:` command *line*, which is
/// its own mode in vim too (cmdline-mode). `visual` and `visual_line` are
/// vim's charwise and linewise visual selection modes.
///
/// Replace mode and operator-pending-as-a-mode are not modelled:
/// operator-pending is a field on `Editor` rather than a mode because
/// nothing outside the state machine needs to see it. Block/column visual
/// mode is deliberately left out -- it doubles every yank/cut/paste case
/// for a rare need, the same reason the wire's selection is linear-only.
/// `search` is the `/` and `?` prompt. It is a separate mode from
/// `command` rather than a flag on it because the two do opposite things
/// with what you type: a `:` line is inert until Enter, while a `/` line
/// moves the cursor on every keystroke (vim's `incsearch`) and Escape has
/// to put it back.
/// `select` is a selection made with Shift+arrows from insert mode --
/// VSCode's kind, and vim's select mode: it covers `[anchor, cursor)`
/// rather than the cell under the cursor, typing replaces it, and an
/// unshifted motion drops it back into insert mode.
/// `find` is the Ctrl+F / Ctrl+H widget: the `/` line's incremental
/// search with VS Code's keys, a replace field, and toggles. Its own mode
/// because it outlives a single search -- Enter steps to the next match
/// and stays open -- and because its keys are a field's, not the buffer's.
/// `goto_line` is Ctrl+G's `Go to line:` prompt: a field like the `/`
/// line's, previewing the line as it is typed and putting the cursor back
/// on Escape -- which a `:N` can't do, and which works from insert mode
/// without leaving it.
pub const Mode = enum { normal, insert, command, visual, visual_line, search, select, find, goto_line };

/// What Ctrl+G's prompt asks for: a 1-based line, and optionally a
/// 1-based column.
pub const GotoLine = struct { line: usize, col: ?usize = null };

/// `N` or `N:col` (VS Code's form), spaces around either allowed; null
/// for anything else, an empty string included. A trailing `:` with no
/// column yet is just the line, so the preview doesn't jump back while
/// the column is being typed.
pub fn parseGotoLine(text: []const u8) ?GotoLine {
    var parts = std.mem.splitScalar(u8, text, ':');
    const line_text = std.mem.trim(u8, parts.first(), " ");
    const line = std.fmt.parseInt(usize, line_text, 10) catch return null;
    const col_text = std.mem.trim(u8, parts.next() orelse return .{ .line = line }, " ");
    if (parts.next() != null) return null;
    if (col_text.len == 0) return .{ .line = line };
    const col = std.fmt.parseInt(usize, col_text, 10) catch return null;
    return .{ .line = line, .col = col };
}

/// Which of the find widget's two fields has the keyboard.
pub const FindField = enum { find, replace };

/// The find widget's controls, for a click on one (`Editor.findCommand`).
pub const FindCommand = enum {
    focus_find,
    focus_replace,
    toggle_case,
    toggle_word,
    toggle_selection,
    prev,
    next,
    close,
    replace_one,
    replace_all,
};

/// A byte range of the buffer, `[lo, hi)`.
pub const Span = struct { lo: usize, hi: usize };

/// Ceiling on `tab_width`, so an expanding Tab can build its run of
/// spaces on the stack and a nonsense `:set tabwidth=9999` can't make one
/// keystroke insert a screenful.
pub const max_tab_width: usize = 16;

/// The buffer-pane line-number gutter. `zoe/ui.zig` draws it; the core
/// only carries the setting so `:set lineno=…` can change it at runtime.
/// `off` hides the gutter, `absolute` numbers every line from 1,
/// `relative` shows each line's distance from the caret with the caret's
/// own line still absolute. Defaults to `absolute`; `zoe.conf.lua`'s
/// `line_numbers` overrides it after `init`, the way `page_lines` does.
pub const LineNumbers = enum { off, absolute, relative };

/// Which way a search runs. `/` and `*` are forward, `?` and `#` back;
/// `n` repeats the stored direction and `N` inverts it.
pub const SearchDir = enum {
    forward,
    backward,

    pub fn flipped(self: SearchDir) SearchDir {
        return if (self == .forward) .backward else .forward;
    }
};

/// Modifier state accompanying a `feedKey` call -- glyphwire's own, so
/// it can be handed straight to the shared `LineEdit` the `:` line is.
pub const Mods = glyphwire.Mods;

/// What the host must do on zoe's behalf, since the editor itself does no
/// IO. Returned by every `feed*` call; `.none` for the overwhelming
/// majority of keystrokes.
/// What `Outcome.write` and `Outcome.write_quit` ask for.
pub const Write = struct {
    /// Null means "the file it was opened from" (`Editor.path`). A
    /// non-null path borrows `Editor.cmd_arg` and stays valid until the
    /// next input is fed.
    path: ?[]const u8,
    /// The `!` form. The read-only check has already been made here
    /// (E45); what is left for the host is the other thing `!` skips,
    /// the "changed on disk: overwrite?" question.
    force: bool,
};

pub const Outcome = union(enum) {
    none,
    /// `:w [path]` -- write the buffer out (see `Write`).
    write: Write,
    /// The editor yanked or deleted text and it should go on the system
    /// clipboard -- an explicit `y` (visual mode, or the `y` operator), a
    /// visual-mode `d`/`x`/`c`, or any normal-mode delete (`x`, `dd`,
    /// `dw`, `D`, `C`, `s`), matching vim's unnamed register so `dd` then
    /// `p` works. Borrows `Editor.yank` and stays valid until the next
    /// input is fed. The editor does no IO; `zoe/ui.zig` makes the wire
    /// `set_clipboard` call.
    set_clipboard: []const u8,
    /// `p` / `P` (and the Ctrl+Shift+P chord) -- paste the system
    /// clipboard. The editor can't read the clipboard itself (that is a
    /// wire round-trip), so the host fetches it and hands the text back
    /// via `Editor.putText`. `after` is `p` (below the line / after the
    /// cursor) vs `P` (above / at the cursor).
    paste: struct { after: bool },
    /// `:q` / `:q!`. `force` is the `!` form, which abandons unsaved
    /// changes; a plain `:q` on a modified buffer never gets this far
    /// (the editor reports E37 and returns `.none` instead).
    quit: struct { force: bool },
    /// `:wq` / `:x` -- write, then quit if the write succeeded.
    write_quit: Write,
    /// `:wa` -- write every modified buffer that has a file name. The
    /// buffers are `zoe/ui.zig`'s, like `buffer_step`'s.
    write_all,
    /// `:qa` / `:qa!` -- quit with every buffer, not just this one,
    /// checked for unsaved changes. `force` abandons them.
    quit_all: struct { force: bool },
    /// `:wqa` / `:xa` -- `write_all`, then quit if every write landed.
    write_quit_all,
    /// `:view <path>` -- `:e <path>`, the buffer read-only. Borrows
    /// `Editor.cmd_arg`.
    view: []const u8,
    /// `:grep [pattern]` -- find in files, searching `pattern` at once
    /// or (null) opening on the last one. Borrows `Editor.cmd_arg`.
    grep: ?[]const u8,
    /// `:e <path>` -- replace the buffer with that file. Borrows
    /// `Editor.cmd_arg` like `write` does. A bare `:e` (reload the
    /// current file) carries null.
    edit: ?[]const u8,
    /// `:cd [dir]` -- change the working directory. `null` means
    /// `$HOME`, `"-"` the previous directory, anything else the target
    /// path (borrows `Editor.cmd_arg`, valid until the next input). The
    /// host does the `chdir` and re-roots the file tree; the editor
    /// core has no cwd of its own.
    chdir: ?[]const u8,
    /// `:pwd` -- show the working directory on the status line. The
    /// editor doesn't know it, so the host fills the message in.
    pwd,
    /// `:addfolder <dir>` -- add a folder to the sidebar's workspace.
    /// Borrows `Editor.cmd_arg`. A bare `:addfolder` is `file_dialog`.
    add_folder: ?[]const u8,
    /// A file dialog to pick the argument a command was given without
    /// (`zoe/filedialogglue.zig`): `:open`, `:saveas`, and a bare
    /// `:addfolder` or `:wsopen[!]`. `force` is `:wsopen!`'s.
    file_dialog: struct { kind: FileDialog, force: bool = false },
    /// `:rmfolder [dir]` -- drop a workspace folder: the named one, or
    /// with null the one the tree's cursor is in. Borrows `cmd_arg`.
    remove_folder: ?[]const u8,
    /// `:wssave [file]` -- write the sidebar's folders (and the theme,
    /// when it isn't the one `zoe.conf.lua` would pick) to a
    /// `.zoe-workspace`. Null means the
    /// workspace file this session was opened from or last saved to.
    /// Borrows `cmd_arg`.
    ws_save: ?[]const u8,
    /// `:wsopen[!] <file>` -- replace the sidebar's folders, the editor
    /// groups and their tabs, and the theme with a workspace file's.
    /// Every open tab closes, so a modified buffer refuses it unless
    /// `force` (the `!` form) -- the UI checks, since only it sees every
    /// buffer. `path` borrows `cmd_arg`; a bare `:wsopen` is
    /// `file_dialog`.
    ws_open: struct { path: []const u8, force: bool },
    /// `:bn` / `:bp` -- move to the next / previous open buffer. An
    /// `Editor` *is* one buffer and knows nothing about the others, so
    /// the list lives in `zoe/ui.zig` and these just name the direction.
    buffer_step: struct { forward: bool },
    /// `:bd` / `:bd!` -- close this buffer. `force` is the `!` form; a
    /// plain `:bd` on a modified buffer never gets this far (E37, the
    /// same guard `:q` uses).
    buffer_close: struct { force: bool },
    /// `:enew` -- a new empty `[No Name]` tab beside this one.
    buffer_new,
    /// `:tabcloseleft` / `:tabcloseright` / `:tabonly`, each with a `!`
    /// form -- close the tabs on one side of this one, or all the others.
    /// Only the UI sees the other buffers, so it does the E37 check: a
    /// modified tab is left open unless `force`.
    tabs_close: TabsClose,
    /// `:vsplit [path]` / `:split [path]` -- a new editor group beside
    /// (`vertical`) or under this one. `path` borrows `Editor.cmd_arg`
    /// like `edit` does; null moves the current buffer into the new
    /// group. Groups are a `zoe/ui.zig` thing, the same way the buffer
    /// list is.
    split: struct { vertical: bool, path: ?[]const u8 },
    /// `:close` -- close this editor group, its tabs moving to the
    /// neighbour that takes its space.
    close_group,
    /// `:zoom` -- this editor group full-window, or back again. A
    /// `zoe/ui.zig` thing, like the groups themselves.
    zoom_group,
    /// `K` -- ask a language server what is under the cursor. The editor
    /// has no idea; `zoe/ui.zig` owns the servers and puts the answer in a
    /// popup when it arrives. Named for what was asked, not for what will
    /// happen, because the request may well come back empty.
    lsp_hover,
    /// `gd` -- jump to the definition of whatever is under the cursor.
    /// Same division of labour as `lsp_hover`: the request and the jump
    /// (and pushing the jumplist entry to come back to) are the host's.
    lsp_definition,
    /// `]d` / `[d` -- move the cursor to the next / previous diagnostic in
    /// this buffer. The diagnostics live in `zoe/diag.zig`, which the
    /// editor core can't see, so it only names the direction -- exactly
    /// the arrangement `buffer_step` already has with the buffer list.
    diag_step: struct { forward: bool },
    /// `:lsp [restart]` -- report (or restart) the language servers.
    lsp_status: ?[]const u8,
    /// `:diag` -- list this buffer's diagnostics.
    diag_list,
    /// `:extensions` -- the extension list popup. The extensions are
    /// `zoe/ui.zig`'s, like the language servers.
    extensions_list,
    /// `:themes` -- the theme picker. The themes are `zoe/ui.zig`'s, like
    /// `theme`'s.
    theme_picker,
    /// `:syntax` (bare) -- the language picker. The languages are
    /// `zoe/ui.zig`'s, like the themes.
    syntax_picker,
    /// `:setsyntax [name]`, `:syntax <name>`, `:set syntax=[name]` --
    /// this buffer's language set by hand; null (or `auto`) goes back to
    /// what the file's name says. Borrows `Editor.cmd_arg`.
    set_syntax: ?[]const u8,
    /// `:recover` -- open every unsaved-change backup no buffer has.
    /// The backups are `zoe/ui.zig`'s (`zoe/backup.zig`).
    recover,
    /// `:theme [name]` -- switch the colour theme, or (bare) report the
    /// current one. Themes are `zoe/ui.zig`'s, like the language servers:
    /// the editor core paints nothing. Borrows `Editor.cmd_arg`.
    theme: ?[]const u8,
    /// `:shell [position]` -- move the Ctrl+` shell panel, or (bare)
    /// report where it is. The panel is `zoe/ui.zig`'s. Borrows
    /// `Editor.cmd_arg`.
    shell_position: ?[]const u8,

    pub const TabsClose = struct { which: tabs.CloseSet, force: bool };

    /// What a `file_dialog` is for.
    pub const FileDialog = enum { open_file, save_as, add_folder, open_workspace };
};

/// The closer auto-close types after opener `c`, or null when `c` opens
/// nothing. Quotes are their own closers.
pub fn pairCloser(c: u8) ?u8 {
    return switch (c) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '"', '\'', '`' => c,
        else => null,
    };
}

/// The opening bracket closing bracket `c` matches, or null.
pub fn pairOpener(c: u8) ?u8 {
    return switch (c) {
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => null,
    };
}

fn isQuote(c: u8) bool {
    return c == '"' or c == '\'' or c == '`';
}

pub const Editor = struct {
    alloc: std.mem.Allocator,
    /// The text this editor edits: its own (`init`, `initFromText`), or
    /// a document's that other tabs show too (`initView`), each with an
    /// `Editor` -- cursor, mode, selection, search -- of its own. A
    /// pointer either way, so the two cases read the same.
    buf: *Buffer,
    /// Whether `deinit` frees `buf`. False for a borrowed one.
    owns_buf: bool = true,
    /// Stamped on every edit this editor makes (`Buffer.author`), so the
    /// other views of a shared buffer can tell them from their own. Each
    /// tab's is distinct (`Ui.newView`); 0 for an editor nothing shares.
    author: u64 = 0,
    /// Byte offset into the buffer. Normal mode keeps this on a
    /// character; insert mode may sit one past the line's last one.
    cursor: usize = 0,
    /// The byte column `j`/`k` try to return to, so walking down through
    /// a short line and out the other side lands back where it started.
    /// Updated by every horizontal motion, left alone by vertical ones.
    sticky_col: usize = 0,
    mode: Mode = .normal,

    /// Count typed so far in normal mode (`3` in `3dd`). 0 means none.
    count: usize = 0,
    /// A pending operator waiting for its motion -- only `d` today.
    operator: ?u8 = null,
    /// The count that was typed *before* the operator; multiplied with
    /// the motion's own count the way vim does (`2d3w` deletes 6 words).
    operator_count: usize = 0,
    /// A pending single-character prefix -- only `g` today (`gg`).
    prefix: ?u8 = null,

    /// The fixed end of a visual-mode selection, as a byte offset. Set
    /// when `v` / `V` (or a mouse drag) starts a selection, null the rest
    /// of the time. The moving end is always `cursor`, so the selection is
    /// `[min, max]` of the two -- see `selectionSpan`.
    select_anchor: ?usize = null,

    /// The selection the last visual mode ended with, so `gv` can put it
    /// back. Recorded by `exitVisual`, which every way out of visual mode
    /// goes through -- including the operators, so a `gv` right after a
    /// `d` reselects a range whose text has changed. vim's `gv` is no
    /// better behaved there; both ends are clamped on the way back in.
    last_visual: ?struct { anchor: usize, cursor: usize, mode: Mode } = null,

    /// Lines a PageDown / PageUp (or Ctrl-D / Ctrl-U) moves the cursor.
    /// vim scrolls close to a full screen, but the editor core has no
    /// viewport to measure, so this is a fixed count -- overridable from
    /// `zoe.conf.lua`'s `page_lines`, which the host writes here after
    /// `init`.
    page_lines: usize = 35,

    /// The buffer-pane line-number gutter -- see `LineNumbers`. Set from
    /// `zoe.conf.lua`'s `line_numbers` after `init`, changed live by
    /// `:set lineno=…`.
    line_numbers: LineNumbers = .absolute,

    /// Cells between tab stops: how wide a `\t` already in the file
    /// renders, and the grid an expanding Tab key indents onto. vim's
    /// `tabstop`, `zoe.conf`'s `tab_width`, `:set tabwidth=…`.
    tab_width: usize = 4,
    /// Whether the Tab key inserts spaces out to the next tab stop
    /// rather than a literal `\t`. vim's `expandtab`, and on by default
    /// here because every file in this tree is space-indented.
    /// `zoe.conf`'s `expand_tab`, `:set expandtab=…`.
    expand_tab: bool = true,
    /// Whether the buffer pane marks whitespace -- a faint dot on each
    /// space, a faint arrow on each tab. On by default. `zoe.conf`'s
    /// `show_whitespace`, `:set whitespace=…`. Like `line_numbers` this
    /// is pure display -- the core only carries it so `:set` has
    /// somewhere to put it.
    show_whitespace: bool = true,
    /// Soft-wrap lines wider than the buffer pane onto the rows below
    /// (`zoe/wrap.zig`). Off by default. `zoe.conf`'s `wrap`,
    /// `:set wrap=…`. Pushed to every open buffer like the others.
    wrap: bool = false,
    /// The buffer pane's text width in columns, kept current by
    /// `zoe/ui.zig` before each keystroke. The editor has no pane of its
    /// own, but with `wrap` on an unprefixed `j`/`k` and Up/Down move by
    /// screen row, and where a row breaks depends on it.
    wrap_cols: usize = 0,
    /// The column *within its screen row* a row move keeps aiming for --
    /// the wrapped counterpart of `sticky_col`. Only honoured while the
    /// cursor is still at `wrap_want_at`, the offset the last row move
    /// left it on: any other move, or an edit, makes it stale.
    wrap_want: usize = 0,
    wrap_want_at: ?usize = null,

    /// Enter, `o` and `O` start the new line at the current one's indent,
    /// a level deeper after an opening bracket, and a closing bracket
    /// typed on a blank line goes back to its opener's indent. vim's
    /// `autoindent` plus the bracket half of `smartindent`. `zoe.conf`'s
    /// `auto_indent`, `:set autoindent=…`.
    auto_indent: bool = true,
    /// Typing `(`, `[`, `{` or a quote also types its partner after the
    /// cursor; typing that partner then steps over it, Backspace between
    /// the two removes both, and over a select-mode selection the pair
    /// goes round it. VS Code's auto-closing. `zoe.conf`'s `auto_close`,
    /// `:set autoclose=…`.
    auto_close: bool = true,
    /// Whether the buffer pane has a fold column -- ▾ beside each line
    /// that can fold, ▸ beside each closed one. Pure display, like
    /// `line_numbers`. `zoe.conf`'s `fold_column`, `:set foldcolumn=…`.
    fold_column: bool = true,
    /// The line ending `loadText` gives a file with no line break or a
    /// mixed one (`zoe/fileformat.zig`). `zoe.conf`'s `line_ending`.
    default_line_ending: fileformat.LineEnding = .lf,
    /// The mode a buffer opens in, and goes back to when `:e` or the
    /// tree loads another file into it: `.normal` or `.insert`.
    /// `zoe.conf`'s `start_mode`. Escape still leaves insert mode.
    start_mode: Mode = .normal,
    /// A line ending in `:` opens a block, so Enter after it indents --
    /// Python's rule. Set by the host from the file's language.
    colon_block: bool = false,

    /// The closing brackets and quotes auto-close typed, as byte
    /// offsets, so typing one of them steps over it and Backspace takes
    /// both halves. Only these: a `)` the user typed is never stepped
    /// over. Kept current by the insert-mode edits (`insertText`,
    /// `deleteTracked`); any other edit leaves `pair_edits` behind
    /// `Buffer.edits`, which makes the list stale and it is dropped.
    pair_closers: std.ArrayList(usize) = .empty,
    pair_edits: u64 = 0,
    /// The line Enter / `o` / `O` just indented, as its start offset, and
    /// `Buffer.edits` at the time. Escape with nothing typed since takes
    /// the indent back off, so an abandoned line isn't left as trailing
    /// whitespace -- vim does the same.
    autoindent_at: ?usize = null,
    autoindent_edits: u64 = 0,

    /// The lines the closed folds hide (`fold.hiddenRanges`), cached:
    /// rebuilt only when `hidden_key` -- the buffer's edit count, its
    /// fold generation and the tab width -- has moved.
    hidden: std.ArrayList(fold.Range) = .empty,
    hidden_key: ?[3]u64 = null,

    /// The `:` line being typed, without the leading colon -- the same
    /// one-line field gw-shell's prompt and salacommander's path row use,
    /// so a long `:e some/deep/path` is editable rather than
    /// backspace-only. `.drop` (the default) because a `:` line is one
    /// command: a pasted newline is a mistake, not a separator.
    cmdline: @import("applib").LineEdit = .{},
    /// The argument of the command just run, kept alive so an `Outcome`
    /// can borrow it (see `Outcome.write`).
    cmd_arg: std.ArrayList(u8) = .empty,
    /// The message shown on the status line -- errors, `:w` confirmation.
    status: std.ArrayList(u8) = .empty,
    /// The text of the last yank or delete, kept alive so an
    /// `Outcome.set_clipboard` can borrow it (see that variant). vim's
    /// unnamed register, except the real register is the system clipboard
    /// and `zoe/ui.zig` puts it there.
    yank: std.ArrayList(u8) = .empty,
    /// A command in the current input filled `self.yank` and it should
    /// reach the clipboard. Consumed at the end of `feedText` / `feedKey`
    /// (as one `Outcome.set_clipboard`) rather than returned mid-command,
    /// so a change command like `s` / `c` doesn't abort the "type the
    /// rest of the chunk" loop.
    yank_pending: bool = false,
    /// The file this buffer came from, owned. Null for a scratch buffer.
    path: ?[]u8 = null,
    /// `:q` on a modified buffer quits anyway, leaving the unsaved edits
    /// to the host's backups (`zoe/backup.zig`) to bring back next time.
    /// Set by `zoe/ui.zig` while backups are on; the E37 refusal without.
    hot_exit: bool = false,

    /// The pattern of the most recent search, owned. Kept after the
    /// prompt closes so `n` / `N` have something to repeat, and cleared
    /// by nothing -- vim's search register survives everything short of
    /// a new search.
    search_pat: std.ArrayList(u8) = .empty,
    /// Which way the last `/` / `?` (or `*` / `#`) went. `n` repeats it,
    /// `N` reverses it.
    search_dir: SearchDir = .forward,
    /// The last search asked for whole-word matches -- set by `*` / `#`,
    /// cleared by a typed `/` or `?`. See `search.zig`'s `whole_word`.
    search_word: bool = false,
    /// Whether matches are highlighted. On from the moment a search runs,
    /// off again at `:noh`. vim's `hlsearch`, except it is a state rather
    /// than an option because zoe has no `:set hlsearch` to turn off.
    search_hl: bool = false,
    /// Where the cursor was when the `/` prompt opened, so Escape can put
    /// it back after incremental search has been dragging it around.
    search_origin: usize = 0,
    /// The mode to return to when the prompt closes. `/` from visual mode
    /// keeps the selection and extends it to the match, which is why this
    /// is a mode rather than a bool.
    search_return: Mode = .normal,
    /// Where the current match starts, when there is one. `ui.zig` paints
    /// it in a stronger colour than the other matches, the way vim does.
    search_match: ?usize = null,
    /// The pattern on the open `/` line matches nothing, so the prompt
    /// draws in the error colour while you keep typing.
    search_failed: bool = false,
    /// Where the cursor was when Ctrl+G's prompt opened, and the mode it
    /// returns to -- `search_origin` / `search_return`'s twins, so a
    /// Ctrl+G from visual mode extends the selection to the line.
    goto_origin: usize = 0,
    goto_return: Mode = .normal,
    /// The `Go to line:` prompt holds something that isn't `N` or
    /// `N:col`, so it draws in the error colour.
    goto_failed: bool = false,
    /// The stored pattern is case-sensitive whatever smartcase would
    /// say -- set when the find widget's Match Case was on as it closed,
    /// cleared by a `/`, `?`, `*` or `#`.
    search_exact: bool = false,

    /// The last `:s`, for a bare `:s` to repeat. Its pattern is the one
    /// actually used (an empty `:s//x/` stores the search pattern it
    /// borrowed). Owned.
    last_sub: ?substitute.Command = null,

    /// The find widget (`Mode.find`). Its find field is `cmdline`, which
    /// the `:` and `/` lines can't be using while it is open; the replace
    /// field is its own, and like the toggles it is kept from one opening
    /// to the next, as VS Code does.
    find_replace: @import("applib").LineEdit = .{},
    find_field: FindField = .find,
    /// The replace row is showing: Ctrl+H opens the widget with it,
    /// Ctrl+F without.
    find_show_replace: bool = false,
    /// Alt+C: match case exactly instead of smartcase.
    find_case: bool = false,
    /// Alt+W: whole words only.
    find_word: bool = false,
    /// The selection the widget was opened over, kept as it changes size
    /// under replacements. Alt+L limits finding and replacing to it.
    find_scope: ?Span = null,
    find_in_selection: bool = false,
    /// The find field holds text the widget put there (the last pattern,
    /// or the selection), drawn selected: the first typed character
    /// replaces it, as typing into VS Code's prefilled field does.
    find_fresh: bool = false,
    /// The letter of the Alt chord just taken as a toggle. The host may
    /// send the same keystroke as text too, and that text must not land
    /// in the field.
    find_swallow: ?u8 = null,

    /// `r` was typed and is waiting for the character to replace with.
    /// The count came with it (`3rx`), so it is stashed here too.
    pending_replace: ?usize = null,

    /// The command just run is only half of one edit and the host is
    /// about to finish it (a visual-mode `p`: the selection has gone, the
    /// clipboard text has not arrived yet). Keeps the undo group open
    /// across the round trip so `u` puts both halves back at once.
    undo_join_next: bool = false,

    /// The key bindings `feedKey` looks named keys up in -- the session's,
    /// set by `zoe/ui.zig` with `zoe.conf.lua`'s `keys` applied. Null in a
    /// bare editor (the tests), which builds `own_keymaps` from the
    /// defaults on its first key instead.
    keymaps: ?*const actions.Keymaps = null,
    own_keymaps: ?actions.Keymaps = null,

    /// What Up/Down walk on the `:` and `/` lines (`zoe/cmdhistory.zig`).
    /// Owned by `zoe/ui.zig` and shared by every buffer, so a command
    /// typed in one tab comes back in another. Null in a bare editor,
    /// which then has no history and leaves Up/Down to the line.
    cmd_history: ?*cmdhistory.History = null,
    search_history: ?*cmdhistory.History = null,

    /// The language's line-comment marker (`//`, `#`), for Ctrl+/. Set by
    /// the host from the file's extension; null where the language has
    /// none, or for a file no language claims. Borrowed.
    line_comment: ?[]const u8 = null,

    pub fn init(alloc: std.mem.Allocator) !Editor {
        const buf = try alloc.create(Buffer);
        errdefer alloc.destroy(buf);
        buf.* = try Buffer.init(alloc);
        return .{ .alloc = alloc, .buf = buf };
    }

    /// `text` is copied into the buffer; `path` (if given) is duped.
    pub fn initFromText(alloc: std.mem.Allocator, text: []const u8, path: ?[]const u8) !Editor {
        const buf = try alloc.create(Buffer);
        errdefer alloc.destroy(buf);
        buf.* = try Buffer.initFromText(alloc, text);
        errdefer buf.deinit();
        var self: Editor = .{ .alloc = alloc, .buf = buf };
        if (path) |p| self.path = try alloc.dupe(u8, p);
        return self;
    }

    /// An editor over `buf`, which it borrows: the caller keeps it alive
    /// for as long as this editor is, and frees it. `path` is duped.
    pub fn initView(alloc: std.mem.Allocator, buf: *Buffer, path: ?[]const u8) !Editor {
        var self: Editor = .{ .alloc = alloc, .buf = buf, .owns_buf = false };
        if (path) |p| self.path = try alloc.dupe(u8, p);
        return self;
    }

    pub fn deinit(self: *Editor) void {
        if (self.owns_buf) {
            self.buf.deinit();
            self.alloc.destroy(self.buf);
        }
        self.cmdline.deinit(self.alloc);
        self.cmd_arg.deinit(self.alloc);
        self.status.deinit(self.alloc);
        self.yank.deinit(self.alloc);
        self.search_pat.deinit(self.alloc);
        if (self.last_sub) |*s| s.deinit(self.alloc);
        self.find_replace.deinit(self.alloc);
        self.pair_closers.deinit(self.alloc);
        self.hidden.deinit(self.alloc);
        if (self.path) |p| self.alloc.free(p);
        if (self.own_keymaps) |*k| k.deinit(self.alloc);
        self.* = undefined;
    }

    /// `buf`, signed as this editor's for the edit about to be made. Every
    /// mutation here goes through it.
    fn mutBuf(self: *Editor) *Buffer {
        self.buf.author = self.author;
        return self.buf;
    }

    /// Follows an edit another view of the buffer made: the cursor and
    /// the selection's anchor move with the text around them, and the
    /// state that only means something where it was set (a pending
    /// count, a vertical-motion column cache, the tracked auto-close
    /// pairs, an auto-indent waiting to be undone) is dropped. The search
    /// highlight is kept, its match moved along.
    pub fn followEdit(self: *Editor, e: buffer.Edit) void {
        self.cursor = e.mapByte(self.cursor);
        if (self.select_anchor) |a| self.select_anchor = e.mapByte(a);
        if (self.search_match) |m| self.search_match = e.mapByte(m);
        self.search_origin = e.mapByte(self.search_origin);
        self.wrap_want_at = null;
        self.autoindent_at = null;
        self.pending_replace = null;
        self.find_scope = null;
        self.pair_closers.clearRetainingCapacity();
    }

    /// Puts the cursor (and the anchor) back inside the text after edits
    /// a view couldn't follow one by one (`Buffer.editsSince` came back
    /// null), on a character in normal mode.
    pub fn clampToText(self: *Editor) void {
        const n = self.buf.len();
        if (self.select_anchor) |a| self.select_anchor = @min(a, n);
        self.search_match = null;
        self.find_scope = null;
        self.pair_closers.clearRetainingCapacity();
        self.moveCursorTo(@min(self.cursor, n));
    }

    /// The cursor as a line/column pair -- what a status line shows and
    /// what the renderer will place the caret from.
    pub fn pos(self: *const Editor) Pos {
        return self.buf.posOf(self.cursor);
    }

    /// Called by the host after an `Outcome.write` actually landed on
    /// disk, so `:q` stops complaining.
    pub fn markSaved(self: *Editor) void {
        self.buf.markClean();
    }

    pub fn setStatus(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        self.status.clearRetainingCapacity();
        // A status line that can't allocate is not worth failing an edit
        // over -- the message is dropped and the edit stands.
        const msg = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        defer self.alloc.free(msg);
        self.status.appendSlice(self.alloc, msg) catch {};
    }

    /// Replaces the buffer's contents and its path, resetting the cursor
    /// and the modified flag -- `:e`, and opening a file from the tree.
    /// The caller has already read the bytes; this does no IO, same as
    /// everything else here. They are the file's bytes: a CRLF file's
    /// `\r`s are stripped and its line ending remembered
    /// (`Buffer.initFromFile`).
    pub fn loadText(self: *Editor, text: []const u8, path: ?[]const u8) !void {
        var fresh = try Buffer.initFromFile(self.alloc, text, self.default_line_ending);
        errdefer fresh.deinit();
        // What the bytes say is new; what the user chose for this buffer
        // (read-only, the save overrides) survives a re-read.
        const kept = self.buf.format;
        fresh.format.read_only = kept.read_only;
        fresh.format.trim_trailing_whitespace = kept.trim_trailing_whitespace;
        fresh.format.insert_final_newline = kept.insert_final_newline;
        if (path) |p| try self.setPath(p);

        // In place: a borrowed buffer is shared, and the other editors
        // over it keep pointing here. The journal numbering and the edit
        // count carry on past the old text's, so everything following
        // either sees a change it can't replay and starts over.
        fresh.track_edits = self.buf.track_edits;
        fresh.edit_seq = self.buf.edit_seq + 1;
        fresh.edits = self.buf.edits +% 1;
        self.buf.deinit();
        self.buf.* = fresh;
        self.cursor = 0;
        self.sticky_col = 0;
        self.mode = self.start_mode;
        self.resetPending();
        // The pattern survives -- it is session state, like vim's search
        // register -- but everything that points *into* the old text does
        // not, and neither does the undo history for a file that is gone.
        self.search_match = null;
        self.search_hl = false;
        self.search_origin = 0;
        self.find_scope = null;
        self.find_in_selection = false;
        self.pair_closers.clearRetainingCapacity();
        self.autoindent_at = null;
        self.hidden_key = null;
    }

    /// What a save does to the text before writing it, resolved by
    /// `zoe/ui.zig` from `Buffer.format`'s overrides, the language's
    /// settings and the global ones.
    pub const SaveFixups = struct {
        /// Spaces and tabs at the end of every line go.
        trim_trailing_whitespace: bool = false,
        /// A file not ending in a newline gets one. An empty file stays
        /// empty.
        insert_final_newline: bool = false,
    };

    /// Applies `fx` to the buffer itself, as one undoable step, so what
    /// is on screen is what was written and `u` brings the whitespace
    /// back. In insert mode the cursor's own line is left alone: a save
    /// mid-typing (Ctrl+S) must not eat the space just typed before the
    /// next word. Runs on a read-only buffer too -- only a `:w!` gets
    /// that far. True when the text changed.
    pub fn applySaveFixups(self: *Editor, fx: SaveFixups) !bool {
        if (!fx.trim_trailing_whitespace and !fx.insert_final_newline) return false;
        const ro = self.buf.format.read_only;
        self.buf.format.read_only = false;
        defer self.buf.format.read_only = ro;

        const keep_line: ?usize = if (self.mode == .insert) self.buf.lineAt(self.cursor) else null;
        var opened = false;
        defer if (opened) self.buf.closeUndoGroup();

        if (fx.trim_trailing_whitespace) {
            // Last line first, so each cut leaves the offsets of the lines
            // still to do where they were.
            var line = self.buf.lineCount();
            while (line > 0) {
                line -= 1;
                if (keep_line == line) continue;
                const start = self.buf.lineStart(line);
                const end = self.buf.lineEnd(line);
                var cut = end;
                while (cut > start and fileformat.isTrailingSpace(self.buf.byteAt(cut - 1))) cut -= 1;
                if (cut == end) continue;
                if (!opened) {
                    self.buf.undoCheckpoint(self.cursor);
                    opened = true;
                }
                try self.mutBuf().delete(cut, end - cut);
                if (self.cursor >= end) {
                    self.cursor -= end - cut;
                } else if (self.cursor > cut) {
                    self.cursor = cut;
                }
            }
        }
        if (fx.insert_final_newline) {
            const n = self.buf.len();
            if (n > 0 and self.buf.byteAt(n - 1) != '\n') {
                if (!opened) {
                    self.buf.undoCheckpoint(self.cursor);
                    opened = true;
                }
                try self.mutBuf().insert(n, "\n");
            }
        }
        if (opened and self.mode != .insert) self.cursor = motion.clampNormal(self.buf, self.cursor);
        return opened;
    }

    /// Turns the buffer's text into `text` as one undoable change, the
    /// way a backup's unsaved edits are put back (`zoe/backup.zig`): one
    /// `u` returns to what was there, which for a file just read is what
    /// is on disk, so the buffer is clean again. Only the span between
    /// the common prefix and suffix is replaced -- folds and the parse
    /// tree outside it survive -- and the cursor lands at its start.
    pub fn replaceAllText(self: *Editor, text: []const u8) !void {
        const old = try self.buf.text(self.alloc);
        defer self.alloc.free(old);
        const common = @min(old.len, text.len);
        var pre: usize = 0;
        while (pre < common and old[pre] == text[pre]) pre += 1;
        var suf: usize = 0;
        while (suf < common - pre and old[old.len - 1 - suf] == text[text.len - 1 - suf]) suf += 1;
        if (pre == old.len and pre == text.len) return;

        // Back to the mode a fresh buffer opens in: this runs as a file
        // is opened, and `start_mode = "insert"` should survive it.
        self.mode = self.start_mode;
        self.resetPending();
        self.buf.undoCheckpoint(self.cursor);
        try self.mutBuf().delete(pre, old.len - pre - suf);
        try self.mutBuf().insert(pre, text[pre .. text.len - suf]);
        self.buf.closeUndoGroup();
        self.moveCursorTo(pre);
    }

    /// Replaces `path` with a copy of `new_path` -- what `:w <name>` does
    /// once the host has written it.
    pub fn setPath(self: *Editor, new_path: []const u8) !void {
        const owned = try self.alloc.dupe(u8, new_path);
        if (self.path) |p| self.alloc.free(p);
        self.path = owned;
    }

    // ── Input ───────────────────────────────────────────────────────────

    /// Committed text (glyphwire's `text` notification). In insert and
    /// command mode the whole chunk is taken at once, which is what makes
    /// a paste one edit; in normal mode it is dispatched one codepoint at
    /// a time, since each is its own command.
    pub fn feedText(self: *Editor, text: []const u8) !Outcome {
        const out = self.feedTextInner(text) catch |err| switch (err) {
            error.ReadOnly => return self.refuseReadOnly(),
            else => |e| return e,
        };
        return self.checkReadOnly(out);
    }

    fn feedTextInner(self: *Editor, text: []const u8) !Outcome {
        self.yank_pending = false;
        defer self.settleUndo();
        var rest = text;
        while (rest.len > 0) {
            switch (self.mode) {
                // One typed character may close a pair, step over one or
                // dedent a closing bracket (`typeChar`); a longer chunk
                // (an IME commit) goes in as it is.
                .insert => {
                    if (rest.len == 1) try self.typeChar(rest[0]) else try self.insertText(rest);
                    return self.takeYankPending();
                },
                // Typing over a selection replaces it, except that an
                // opening bracket or quote goes round it.
                .select => {
                    if (rest.len == 1 and self.auto_close and pairCloser(rest[0]) != null) {
                        try self.wrapSelection(rest[0]);
                        return self.takeYankPending();
                    }
                    try self.dropSelectSpan();
                    try self.insertText(rest);
                    return self.takeYankPending();
                },
                .command => {
                    _ = try self.cmdline.insert(self.alloc, rest);
                    if (self.cmd_history) |h| h.endBrowse();
                    return self.takeYankPending();
                },
                // The `/` line moves the cursor on every keystroke, so
                // the whole chunk goes in and the search is re-run once.
                .search => {
                    _ = try self.cmdline.insert(self.alloc, rest);
                    if (self.search_history) |h| h.endBrowse();
                    self.incrementalSearch();
                    return self.takeYankPending();
                },
                .find => {
                    try self.findText(rest);
                    return self.takeYankPending();
                },
                .goto_line => {
                    _ = try self.cmdline.insert(self.alloc, rest);
                    self.previewGotoLine();
                    return self.takeYankPending();
                },
                .normal, .visual, .visual_line => {
                    // One codepoint at a time, re-checking the mode each
                    // round: a command in the middle of a chunk can switch
                    // modes (`ihello` is `i` plus five characters of text),
                    // and the remainder must then be typed, not obeyed.
                    // Visual mode dispatches the same way -- `vjjd` is four
                    // separate commands.
                    const view = std.unicode.Utf8View.init(rest) catch return self.takeYankPending();
                    var it = view.iterator();
                    const cp = it.nextCodepointSlice() orelse return self.takeYankPending();
                    const outcome = if (self.mode == .normal)
                        try self.normalChar(cp)
                    else
                        try self.visualChar(cp);
                    switch (outcome) {
                        .none => {},
                        // A real outcome (`.paste`) ends the chunk; a
                        // pending yank on the same chunk is dropped, which
                        // only a `y`/`d` immediately followed by `p` in one
                        // burst could hit.
                        else => |o| return o,
                    }
                    rest = rest[cp.len..];
                },
            }
        }
        return self.takeYankPending();
    }

    /// The clipboard outcome for a yank/delete deferred during this
    /// input, consumed once. `.none` when nothing was yanked.
    fn takeYankPending(self: *Editor) Outcome {
        if (!self.yank_pending) return .none;
        self.yank_pending = false;
        if (self.yank.items.len == 0) return .none;
        return .{ .set_clipboard = self.yank.items };
    }

    /// A named physical key (glyphwire's `key_down` notification). Only
    /// the keys with no character to carry them are handled here --
    /// everything printable arrives through `feedText`.
    pub fn feedKey(self: *Editor, key: glyphwire.Key, mods: Mods) !Outcome {
        const out = self.feedKeyInner(key, mods) catch |err| switch (err) {
            error.ReadOnly => return self.refuseReadOnly(),
            else => |e| return e,
        };
        return self.checkReadOnly(out);
    }

    // ── Read-only buffers ───────────────────────────────────────────────
    //
    // The refusal itself is `Buffer`'s: `insert`, `delete`, `undo` and
    // `redo` return `error.ReadOnly` while `format.read_only` is set, so
    // no path into the text can miss it. What is here is the editor's
    // half -- an edit that hit it ends with a status line instead of an
    // error, and insert mode isn't entered at all, since every key typed
    // in it would only be refused one by one.

    pub const read_only_msg = "E21: Cannot make changes, buffer is read-only (:set noro)";

    /// After an edit was refused: back to normal mode, the selection or
    /// insert session dropped, and the reason on the status line.
    pub fn refuseReadOnly(self: *Editor) Outcome {
        self.buf.closeUndoGroup();
        switch (self.mode) {
            .insert, .select, .visual, .visual_line => self.escape(),
            else => {},
        }
        self.setStatus(read_only_msg, .{});
        return .none;
    }

    pub const read_only_write_msg = "E45: 'readonly' option is set (add ! to override)";

    /// A plain `:w` on a read-only buffer: refused with E45. True when
    /// it was.
    fn refuseReadOnlyWrite(self: *Editor) bool {
        if (!self.buf.format.read_only) return false;
        self.setStatus(read_only_write_msg, .{});
        return true;
    }

    /// `out` unless the key just entered insert mode on a read-only
    /// buffer, which is turned back.
    fn checkReadOnly(self: *Editor, out: Outcome) Outcome {
        if (!self.buf.format.read_only or self.mode != .insert) return out;
        // Nothing was typed, so unlike Escape the cursor stays put.
        self.pair_closers.clearRetainingCapacity();
        self.mode = .normal;
        self.moveTo(motion.clampNormal(self.buf, self.cursor), true);
        self.setStatus(read_only_msg, .{});
        return .none;
    }

    fn feedKeyInner(self: *Editor, key: glyphwire.Key, mods: Mods) !Outcome {
        self.yank_pending = false;
        defer self.settleUndo();
        if (key == .escape) {
            self.escape();
            return .none;
        }

        switch (self.mode) {
            // Everything else is a binding: looked up in the mode's table
            // and then the global one (see `actions.zig`), and run by
            // `perform`. A key nothing binds does nothing.
            .normal, .visual, .visual_line, .insert, .select => {
                const action = self.lookupKey(key, mods) orelse return .none;
                return self.perform(action);
            },
            .command => {
                // Backspacing over the `:` itself leaves the mode, same
                // as vim -- tested before the field sees the key, since
                // to the field an empty line is simply nothing to delete.
                if (key == .backspace and self.cmdline.isEmpty()) {
                    self.mode = .normal;
                    return .none;
                }
                if (try self.browseHistory(self.cmd_history, key, mods)) return .none;
                // Everything else the shared field knows is the field's:
                // Home/Ctrl+A, End/Ctrl+E, Ctrl+Left/Right over the path
                // segments of a `:e`, Ctrl+Backspace, Ctrl+U, Ctrl+K.
                switch (self.cmdline.handleKey(key, mods)) {
                    .submit => return self.runCommand(),
                    .edited => {
                        if (self.cmd_history) |h| h.endBrowse();
                        return .none;
                    },
                    .moved, .ignored => return .none,
                    // Escape is `escape`'s below, which also clears the
                    // line; it never reaches here.
                    .cancel => return .none,
                }
            },
            .search => {
                // Backspacing the `/` away leaves the prompt, same rule
                // the `:` line has -- and the cursor goes back where it
                // started, since incremental search has been moving it.
                if (key == .backspace and self.cmdline.isEmpty()) {
                    self.leaveSearch(.restore);
                    return .none;
                }
                // A pattern recalled from history previews like a typed
                // one.
                if (try self.browseHistory(self.search_history, key, mods)) {
                    self.incrementalSearch();
                    return .none;
                }
                switch (self.cmdline.handleKey(key, mods)) {
                    .submit => {
                        try self.commitSearch();
                        return .none;
                    },
                    // Any edit re-runs the search from the origin: the
                    // `incsearch` preview must not walk forward one match
                    // per keystroke.
                    .edited => {
                        if (self.search_history) |h| h.endBrowse();
                        self.incrementalSearch();
                        return .none;
                    },
                    .moved, .ignored, .cancel => return .none,
                }
            },
            .find => {
                try self.findKey(key, mods);
                return .none;
            },
            .goto_line => {
                // Backspacing an empty prompt closes it, as on the `/`
                // line.
                if (key == .backspace and self.cmdline.isEmpty()) {
                    self.leaveGotoLine(.restore);
                    return .none;
                }
                switch (self.cmdline.handleKey(key, mods)) {
                    .submit => self.commitGotoLine(),
                    .edited => self.previewGotoLine(),
                    .moved, .ignored, .cancel => {},
                }
                return .none;
            },
        }
    }

    /// The bindings `feedKey` reads: the session's, or the defaults when
    /// the host never set any.
    fn lookupKey(self: *Editor, key: glyphwire.Key, mods: Mods) ?actions.Action {
        const km: *const actions.Keymaps = self.keymaps orelse blk: {
            if (self.own_keymaps == null) {
                self.own_keymaps = actions.Keymaps.initDefaults(self.alloc, actions.defaults) catch return null;
            }
            break :blk &self.own_keymaps.?;
        };
        return km.lookup(self.keyScope(), key, mods);
    }

    /// The keymap table a key is looked up in for the current mode.
    pub fn keyScope(self: *const Editor) actions.Scope {
        return switch (self.mode) {
            .normal => .normal,
            .visual, .visual_line => .visual,
            .insert, .select => .insert,
            .command, .search, .find, .goto_line => .global,
        };
    }

    /// Runs `action` the way a key bound to it would, outside `feedKey`:
    /// the command palette's pick. Only the binding modes run actions --
    /// in the `:` or `/` line a key goes to the line, so this does nothing
    /// there either.
    pub fn runAction(self: *Editor, action: actions.Action) !Outcome {
        switch (self.mode) {
            .normal, .visual, .visual_line, .insert, .select => {},
            .command, .search, .find, .goto_line => return .none,
        }
        self.yank_pending = false;
        defer self.settleUndo();
        return self.perform(action);
    }

    /// A field has the keyboard: the `:` or `/` line, the find widget or
    /// Ctrl+G's prompt. Keys there edit the field, not the buffer.
    pub fn inPrompt(self: *const Editor) bool {
        return switch (self.mode) {
            .command, .search, .find, .goto_line => true,
            .normal, .insert, .visual, .visual_line, .select => false,
        };
    }

    /// Visual, visual-line or select mode: a selection is up.
    pub fn hasSelection(self: *const Editor) bool {
        return self.mode == .visual or self.mode == .visual_line or self.mode == .select;
    }

    /// Runs one named action in the current mode -- what a key bound to it
    /// does. The window-level actions (`Action.isUi`) are `zoe/ui.zig`'s
    /// and do nothing here.
    pub fn perform(self: *Editor, action: actions.Action) !Outcome {
        const typing = self.mode == .insert or self.mode == .select;
        switch (action) {
            .none,
            .save,
            .findFile,
            .commandPalette,
            .listExtensions,
            .selectTheme,
            .selectSyntax,
            .findInGroup,
            .findInFiles,
            .openFile,
            .saveAs,
            .addFolder,
            .openWorkspace,
            .toggleTree,
            .toggleHidden,
            .revealInTree,
            .toggleShell,
            .nextTab,
            .prevTab,
            .closeTab,
            .closeTabsLeft,
            .closeTabsRight,
            .closeOtherTabs,
            .newBuffer,
            .windowPrefix,
            .focusLeft,
            .focusRight,
            .focusUp,
            .focusDown,
            .moveTabLeft,
            .moveTabRight,
            .moveTabUp,
            .moveTabDown,
            .zoomGroup,
            .jumpBack,
            .jumpForward,
            .jump,
            .copy,
            .cut,
            .paste,
            .gotoDefinition,
            .showHover,
            .complete,
            => {},

            .left => self.plainMove(.left),
            .right => self.plainMove(.right),
            .up => self.plainMove(.up),
            .down => self.plainMove(.down),
            .lineStart => self.plainMove(.line_start),
            .lineEnd => self.plainMove(.line_end),
            .wordLeft => self.plainMove(.word_left),
            .wordRight => self.plainMove(.word_right),
            .subwordLeft => self.plainMove(.subword_left),
            .subwordRight => self.plainMove(.subword_right),
            .fileStart => self.plainMove(.file_start),
            .fileEnd => self.plainMove(.file_end),
            .pageUp => self.plainMove(.page_up),
            .pageDown => self.plainMove(.page_down),

            .selectLeft => self.selectMove(.left),
            .selectRight => self.selectMove(.right),
            .selectUp => self.selectMove(.up),
            .selectDown => self.selectMove(.down),
            .selectLineStart => self.selectMove(.line_start),
            .selectLineEnd => self.selectMove(.line_end),
            .selectWordLeft => self.selectMove(.word_left),
            .selectWordRight => self.selectMove(.word_right),
            .selectSubwordLeft => self.selectMove(.subword_left),
            .selectSubwordRight => self.selectMove(.subword_right),
            .selectFileStart => self.selectMove(.file_start),
            .selectFileEnd => self.selectMove(.file_end),
            .selectAll => self.selectAll(),
            .gotoLine => self.startGotoLine(),

            .undo => return self.undoAction(false),
            .redo => return self.undoAction(true),

            .indent, .dedent => {
                const right = action == .indent;
                const n = self.takeCount();
                self.resetPending();
                switch (self.mode) {
                    // A count is lines here (`3>>`) and levels on a
                    // selection (`3>`), the same as the vim keys.
                    .normal => {
                        const line = self.buf.lineAt(self.cursor);
                        try self.shiftLines(line, self.rowsDownLast(line, n - 1), right, 1);
                    },
                    .visual, .visual_line, .select => try self.visualShift(right, n),
                    .insert => try self.shiftCaretLine(right),
                    .command, .search, .find, .goto_line => {},
                }
            },

            // Alt+Up / Alt+Down move the cursor line, or every line the
            // selection touches, past its neighbour; with Shift they copy
            // them above / below instead (a count is copies). In insert
            // mode each is its own undo step, not part of the typing's:
            // `u` after typing then moving a line puts the line back and
            // keeps the typing.
            .moveLinesUp, .moveLinesDown, .copyLinesUp, .copyLinesDown => {
                const n = self.takeCount();
                self.resetPending();
                const down = action == .moveLinesDown or action == .copyLinesDown;
                if (action == .moveLinesUp or action == .moveLinesDown) {
                    try self.moveLines(down, n);
                } else {
                    try self.copyLines(down, n);
                }
                if (typing) self.buf.closeUndoGroup();
            },

            .toggleComment => {
                self.resetPending();
                try self.toggleComment();
                if (typing) self.buf.closeUndoGroup();
            },

            // Folding never edits, so it needs nothing from the undo
            // log. A selection is dropped first: one spanning a fold
            // that closes would cover lines nobody can see.
            .fold, .unfold, .toggleFold, .foldAll, .unfoldAll => {
                self.resetPending();
                if (self.mode == .visual or self.mode == .visual_line) self.exitVisual();
                switch (action) {
                    .fold => try self.closeFold(),
                    .unfold => self.openFold(),
                    .toggleFold => try self.toggleFold(),
                    .foldAll => try self.closeAllFolds(),
                    .unfoldAll => self.openAllFolds(),
                    else => unreachable,
                }
            },

            .find, .replace => {
                self.resetPending();
                try self.openFind(action == .replace);
            },

            // The typing keys only type in insert mode; over a select-mode
            // selection they replace it (or, for the deletes, just remove
            // it), and in normal / visual mode they do nothing.
            .newline => if (typing) {
                if (self.mode == .select) try self.dropSelectSpan();
                try self.newline();
            },
            // Tab over a selection indents it, as every editor's Tab does.
            .insertTab => switch (self.mode) {
                .insert => try self.insertTab(),
                .select => try self.visualShift(true, 1),
                else => {},
            },
            .backspace, .deleteForward, .deleteWordBack, .deleteWordForward, .deleteSubwordBack, .deleteSubwordForward => switch (self.mode) {
                .select => try self.dropSelectSpan(),
                .insert => switch (action) {
                    .backspace => try self.backspace(),
                    .deleteForward => try self.deleteForward(),
                    .deleteWordBack => try self.deleteWordBack(false),
                    .deleteWordForward => try self.deleteWordForward(false),
                    .deleteSubwordBack => try self.deleteWordBack(true),
                    .deleteSubwordForward => try self.deleteWordForward(true),
                    else => unreachable,
                },
                else => {},
            },

            // `:set wrap` is session-wide, and so is this: `zoe/ui.zig`
            // pushes the change to every buffer.
            .toggleWordWrap => {
                self.wrap = !self.wrap;
                self.setStatus("Word wrap {s}", .{if (self.wrap) "on" else "off"});
            },
        }
        return .none;
    }

    /// The motions a named key makes. Each follows the mode's rule for the
    /// line's end: insert and select mode may sit past the last character.
    const Move = enum {
        left,
        right,
        up,
        down,
        line_start,
        line_end,
        word_left,
        word_right,
        subword_left,
        subword_right,
        file_start,
        file_end,
        page_up,
        page_down,
    };

    fn moveBy(self: *Editor, m: Move) void {
        const eol = self.mode == .insert or self.mode == .select;
        const buf = self.buf;
        switch (m) {
            .left => self.moveTo(motion.left(buf, self.cursor, 1), true),
            .right => self.moveTo(motion.right(buf, self.cursor, 1, eol), true),
            .up => if (!self.rowMove(.up, eol)) self.moveTo(self.lineUp(1, eol), false),
            .down => if (!self.rowMove(.down, eol)) self.moveTo(self.lineDown(1, eol), false),
            .line_start => self.moveTo(motion.lineStart(buf, self.cursor), true),
            .line_end => self.moveTo(motion.lineEnd(buf, self.cursor, eol), true),
            // vim's insert-mode <C-Left>/<C-Right>: the `b` / `w` motions,
            // crossing lines like they do.
            .word_left => self.moveTo(motion.wordBackward(buf, self.cursor, 1, false), true),
            .word_right => self.moveTo(motion.wordForward(buf, self.cursor, 1, false), true),
            .subword_left => self.moveTo(motion.subwordBackward(buf, self.cursor), true),
            .subword_right => self.moveTo(motion.subwordForward(buf, self.cursor), true),
            .file_start => self.moveTo(0, true),
            // Past the last character in insert mode, so typing appends.
            .file_end => self.moveTo(if (eol) buf.len() else motion.clampNormal(buf, buf.len()), true),
            .page_up => self.pageMove(.up, eol),
            .page_down => self.pageMove(.down, eol),
        }
    }

    /// An unshifted motion. Visual mode extends its selection with it, as
    /// vim's does; a select-mode selection is dropped first, back into
    /// insert mode, with Left / Right landing on the selection's start /
    /// end rather than stepping past it.
    fn plainMove(self: *Editor, m: Move) void {
        if (self.mode == .select) {
            const span = self.selectionSpan();
            self.select_anchor = null;
            self.mode = .insert;
            if (span) |sp| switch (m) {
                .left => return self.moveTo(sp.lo, true),
                .right => return self.moveTo(sp.hi, true),
                else => {},
            };
        }
        self.moveBy(m);
    }

    /// A Shift+motion: start a selection if there isn't one -- visual
    /// mode from normal, select mode from insert -- and move its free end.
    /// A select-mode selection shrunk back to nothing is dropped.
    fn selectMove(self: *Editor, m: Move) void {
        switch (self.mode) {
            .normal => self.enterVisual(.visual),
            .insert => {
                self.mode = .select;
                self.select_anchor = self.cursor;
            },
            else => {},
        }
        self.moveBy(m);
        if (self.mode == .select and self.select_anchor == self.cursor) {
            self.select_anchor = null;
            self.mode = .insert;
        }
    }

    /// Ctrl+A: the whole buffer, anchored at its start with the cursor at
    /// its end. The mode follows `selectMove`'s rule -- visual from
    /// normal, select from insert -- and a selection already up just
    /// grows to everything.
    fn selectAll(self: *Editor) void {
        switch (self.mode) {
            .normal => self.enterVisual(.visual),
            .insert => self.mode = .select,
            else => {},
        }
        // An empty buffer has nothing to select.
        if (self.mode == .select and self.buf.len() == 0) {
            self.mode = .insert;
            return;
        }
        self.select_anchor = 0;
        // Select mode covers `[anchor, cursor)`, so its cursor goes past
        // the last character; visual mode's sits on it.
        const end = if (self.mode == .select) self.buf.len() else motion.clampNormal(self.buf, self.buf.len());
        self.moveTo(end, true);
    }

    /// Removes a select-mode selection's text, without touching the
    /// clipboard, and returns to insert mode with the caret where it was.
    fn dropSelectSpan(self: *Editor) !void {
        if (self.selectionSpan()) |span| try self.removeSpan(span);
        self.select_anchor = null;
        self.mode = .insert;
    }

    /// Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y: `u` / Ctrl+R from any mode. Insert
    /// mode stays in insert mode, with the caret where the change was
    /// (past a line's end if that is where it was); a selection is
    /// dropped first.
    fn undoAction(self: *Editor, redo_it: bool) !Outcome {
        const typing = self.mode == .insert or self.mode == .select;
        if (self.hasSelection()) self.exitVisual();
        if (!typing) return if (redo_it) self.redo() else self.undo(self.takeCount());

        const at = (if (redo_it) try self.mutBuf().redo() else try self.mutBuf().undo()) orelse {
            self.setStatus("Already at {s} change", .{if (redo_it) "newest" else "oldest"});
            return .none;
        };
        self.moveTo(@min(at, self.buf.len()), true);
        return .none;
    }

    /// Shift+Tab in insert mode: dedent (or indent) the caret's line with
    /// the caret staying on the character it was on.
    fn shiftCaretLine(self: *Editor, right: bool) !void {
        const c = SelEnd.of(self.buf, self.cursor);
        try self.shiftLines(c.line, c.line, right, 1);
        self.moveTo(c.restore(self.buf), true);
    }

    /// Ctrl+Backspace: delete back to the start of the word (the word
    /// part, with `sub`), stopping at the line's start; at the start,
    /// join the line onto the one above like Backspace does.
    fn deleteWordBack(self: *Editor, sub: bool) !void {
        const start = self.buf.lineStart(self.buf.lineAt(self.cursor));
        if (self.cursor == start) return self.backspace();
        const back = if (sub)
            motion.subwordBackward(self.buf, self.cursor)
        else
            motion.wordBackward(self.buf, self.cursor, 1, false);
        const target = @max(back, start);
        try self.mutBuf().delete(target, self.cursor - target);
        self.cursor = target;
        self.syncSticky();
    }

    /// Ctrl+Delete: delete to the start of the next word (`dw`), or of the
    /// next word part with `sub`, stopping at the line's end; at the end,
    /// join the next line on like Delete.
    fn deleteWordForward(self: *Editor, sub: bool) !void {
        const end = self.buf.lineEnd(self.buf.lineAt(self.cursor));
        if (self.cursor >= end) return self.deleteForward();
        const ahead = if (sub)
            motion.subwordForward(self.buf, self.cursor)
        else
            wordTargetForDelete(self.buf, self.cursor, 1);
        const target = @min(ahead, end);
        try self.mutBuf().delete(self.cursor, target - self.cursor);
        self.syncSticky();
    }

    /// Closes the open undo group unless the command in progress means to
    /// keep collecting into it: an insert-mode session is one `u`, and so
    /// is the delete-then-paste pair a visual-mode `p` turns into.
    fn settleUndo(self: *Editor) void {
        if (self.mode == .insert or self.undo_join_next) return;
        self.buf.closeUndoGroup();
    }

    /// Escape: leave insert or command mode. In insert mode the cursor
    /// steps back onto the character it was after, which is vim's
    /// behavior and the reason `A<esc>` leaves you on the last character
    /// rather than past it.
    fn escape(self: *Editor) void {
        switch (self.mode) {
            .normal => self.resetPending(),
            .insert => {
                self.dropUnusedIndent();
                self.pair_closers.clearRetainingCapacity();
                self.mode = .normal;
                self.moveTo(motion.clampNormal(self.buf, motion.left(self.buf, self.cursor, 1)), true);
            },
            .command => {
                self.mode = .normal;
                self.cmdline.clear();
            },
            .search => self.leaveSearch(.restore),
            .find => self.leaveFind(),
            .goto_line => self.leaveGotoLine(.restore),
            .visual, .visual_line => self.exitVisual(),
            // Straight to normal mode, the way Escape leaves insert mode.
            .select => {
                self.select_anchor = null;
                self.mode = .normal;
                self.moveTo(motion.clampNormal(self.buf, self.cursor), true);
            },
        }
    }

    fn resetPending(self: *Editor) void {
        self.count = 0;
        self.operator = null;
        self.operator_count = 0;
        self.prefix = null;
        self.pending_replace = null;
    }

    /// Puts the cursor at a byte offset, clamped into the buffer and onto a
    /// character boundary in normal mode -- for a jump decided outside the
    /// editor core: a language server's `gd` target, a diagnostic's position,
    /// a jumplist entry (see `zoe/ui.zig`).
    pub fn setCursor(self: *Editor, offset: usize) void {
        self.moveTo(motion.clampNormal(self.buf, @min(offset, self.buf.len())), true);
    }

    /// A picked jump label (`zoe/jump.zig`): the cursor to `offset` the
    /// way a motion takes it, so a selection up (visual or select mode)
    /// is extended there rather than dropped. A count or operator typed
    /// before Shift+Enter is dropped. False in the `:` / `/` lines and
    /// the find widget, which have no cursor in the buffer to move.
    pub fn jumpTo(self: *Editor, offset: usize) bool {
        const at = @min(offset, self.buf.len());
        switch (self.mode) {
            .command, .search, .find, .goto_line => return false,
            .insert, .select => self.moveTo(at, true),
            .normal, .visual, .visual_line => {
                self.resetPending();
                self.moveTo(motion.clampNormal(self.buf, at), true);
            },
        }
        return true;
    }

    /// `zoe --line N`: the cursor onto 1-based line `line`'s first
    /// non-blank, clamped to the last line -- where `:N` lands.
    pub fn gotoStartLine(self: *Editor, line: usize) void {
        self.setCursor(motion.gotoLine(self.buf, line -| 1));
    }

    /// Accepting a completion: replaces `[start, cursor)` with `text` and
    /// leaves the cursor after it. Insert mode only, and part of the insert
    /// session's undo group -- the word typed and the completion that
    /// finished it are one `u`, the same as if it had all been typed.
    pub fn replaceBeforeCursor(self: *Editor, start: usize, text: []const u8) !void {
        if (self.mode != .insert) return;
        const lo = @min(start, self.cursor);
        if (self.cursor > lo) try self.mutBuf().delete(lo, self.cursor - lo);
        self.cursor = lo;
        try self.insertText(text);
    }

    /// Starts the undo step a Lua extension command's edits go into
    /// (`zoe/ext.zig`), however many lines it touches. In insert mode
    /// this ends the typing session so far, the way Ctrl+/ does.
    pub fn beginScriptEdit(self: *Editor) void {
        self.buf.undoCheckpoint(self.cursor);
    }

    /// Ends what `beginScriptEdit` started. In insert mode the typing that
    /// follows opens a step of its own rather than joining the command's.
    pub fn endScriptEdit(self: *Editor) void {
        if (self.mode == .insert) self.buf.undoCheckpoint(self.cursor) else self.buf.closeUndoGroup();
    }

    /// Replaces 0-based `line`'s text (its newline excluded) with `text`
    /// -- an extension's `zoe.set_line`. Only the bytes between the common
    /// prefix and suffix are rewritten, cut on codepoint boundaries, so
    /// the cursor (and a selection's anchor) stays on the same character
    /// when the change is elsewhere on the line: cycling `- [ ]` to
    /// `- [◔]` leaves it on the task's text. One inside the rewritten
    /// span moves to its end. Undo grouping is the caller's
    /// (`beginScriptEdit`).
    pub fn setLineText(self: *Editor, line: usize, text: []const u8) !void {
        const start = self.buf.lineStart(line);
        const old = try self.buf.read(self.alloc, start, self.buf.lineEnd(line));
        defer self.alloc.free(old);

        const common = @min(old.len, text.len);
        var pre: usize = 0;
        while (pre < common and old[pre] == text[pre]) pre += 1;
        while (pre > 0 and (midCodepoint(old, pre) or midCodepoint(text, pre))) pre -= 1;
        var suf: usize = 0;
        while (suf < common - pre and old[old.len - 1 - suf] == text[text.len - 1 - suf]) suf += 1;
        while (suf > 0 and (midCodepoint(old, old.len - suf) or midCodepoint(text, text.len - suf))) suf -= 1;

        const at = start + pre;
        const removed = old.len - pre - suf;
        const added = text[pre .. text.len - suf];
        if (removed == 0 and added.len == 0) return;
        if (removed > 0) try self.mutBuf().delete(at, removed);
        if (added.len > 0) try self.mutBuf().insert(at, added);

        const shift = struct {
            fn f(off: usize, span_at: usize, gone: usize, new_len: usize) usize {
                if (off >= span_at + gone) return off - gone + new_len;
                if (off > span_at) return span_at + new_len;
                return off;
            }
        }.f;
        if (self.select_anchor) |a| self.select_anchor = shift(a, at, removed, added.len);
        const c = shift(self.cursor, at, removed, added.len);
        self.moveTo(if (self.mode == .normal) motion.clampNormal(self.buf, c) else c, true);
    }

    /// Whether byte `i` of `s` is inside a UTF-8 sequence rather than at
    /// the start of one (or the end of `s`).
    fn midCodepoint(s: []const u8, i: usize) bool {
        return i < s.len and s[i] & 0xC0 == 0x80;
    }

    /// Moves the cursor, refreshing the sticky column for a horizontal
    /// move and preserving it for a vertical one.
    fn moveTo(self: *Editor, offset: usize, horizontal: bool) void {
        self.cursor = offset;
        if (horizontal) self.syncSticky();
    }

    fn syncSticky(self: *Editor) void {
        self.sticky_col = self.buf.posOf(self.cursor).col;
    }

    const VDir = enum { up, down };

    /// One screen row up or down through soft-wrapped text: within the
    /// cursor's line while it has rows left that way, else onto the
    /// nearest row of the neighbouring line. Keeps the column within the
    /// row the way `j`/`k` keep `sticky_col`. Returns false, having done
    /// nothing, when wrapping is off -- the caller then moves by line.
    fn rowMove(self: *Editor, dir: VDir, allow_eol: bool) bool {
        if (!self.wrap or self.wrap_cols == 0) return false;
        const opts: display.Opts = .{ .tab_width = self.tab_width, .show_whitespace = self.show_whitespace };
        const width = self.wrap_cols;
        const line = self.buf.lineAt(self.cursor);
        const text = self.buf.lineText(self.alloc, line) catch return false;
        defer self.alloc.free(text);

        const col = display.colOfByte(text, self.cursor - self.buf.lineStart(line), opts);
        const here = wrap_mod.rowOfCol(text, opts, width, col);
        const want = if (self.wrap_want_at == self.cursor) self.wrap_want else col - here.row.start_col;

        // The target row: `index` of `target_line`, where `maxInt` means
        // that line's last row.
        var target_line = line;
        var index: usize = undefined;
        switch (dir) {
            .down => {
                if (here.index + 1 < wrap_mod.rowCount(text, opts, width)) {
                    index = here.index + 1;
                } else if (self.rowLast(line) + 1 < self.buf.lineCount()) {
                    // Past a closed fold, not into it.
                    target_line = self.rowLast(line) + 1;
                    index = 0;
                } else return true;
            },
            .up => {
                if (here.index > 0) {
                    index = here.index - 1;
                } else if (line > 0) {
                    target_line = fold.visibleAtOrAbove(self.hiddenLines(), line - 1);
                    index = std.math.maxInt(usize);
                } else return true;
            },
        }

        const ttext = if (target_line == line) text else self.buf.lineText(self.alloc, target_line) catch return false;
        defer if (target_line != line) self.alloc.free(ttext);
        const place = wrap_mod.rowAt(ttext, opts, width, index);
        var b = display.byteAtCol(ttext, place.row.start_col + want, opts);
        // A row that isn't its line's last stops short of the next row's
        // first character: past its end, land on its own last one.
        if (place.row.end_byte < ttext.len and b >= place.row.end_byte) {
            b = place.row.end_byte - 1;
            while (b > place.row.start_byte and ttext[b] & 0xC0 == 0x80) b -= 1;
        }
        self.moveTo(motion.atColumn(self.buf, target_line, b, allow_eol), true);
        self.wrap_want = want;
        self.wrap_want_at = self.cursor;
        return true;
    }

    /// PageDown / PageUp: a vertical jump of `page_lines`, keeping the
    /// sticky column just like `j` / `k`. `allow_eol` follows the mode,
    /// the same as the arrow keys.
    fn pageMove(self: *Editor, dir: VDir, allow_eol: bool) void {
        const n = self.page_lines;
        const target = switch (dir) {
            .down => self.lineDown(n, allow_eol),
            .up => self.lineUp(n, allow_eol),
        };
        self.moveTo(target, false);
    }

    /// The count typed so far, defaulting to 1, consumed in the process.
    fn takeCount(self: *Editor) usize {
        const n = if (self.count == 0) 1 else self.count;
        self.count = 0;
        return n;
    }

    // ── Normal mode ─────────────────────────────────────────────────────

    fn normalChar(self: *Editor, s: []const u8) !Outcome {
        // Every normal-mode command is its own undo step, so each one
        // opens a group. An empty group (a motion, a count digit) is
        // thrown away when it closes, so this costs nothing but the call.
        self.buf.undoCheckpoint(self.cursor);
        self.undo_join_next = false;

        // `r` swallows the very next character, whatever it is -- a
        // digit, an operator, or something outside ASCII. Checked before
        // the single-byte guard below for exactly that last reason.
        if (self.pending_replace) |n| {
            self.pending_replace = null;
            try self.replaceChar(s, n);
            return .none;
        }

        // Nothing multi-byte is a command; it can only be a stray
        // keystroke, so drop it and reset rather than half-applying an
        // operator.
        if (s.len != 1) {
            self.resetPending();
            return .none;
        }
        const c = s[0];

        if (self.prefix) |p| {
            self.prefix = null;
            return self.prefixedCommand(p, c);
        }

        // A digit is a count, except `0` with no count already going --
        // that's the line-start motion.
        if (c >= '1' and c <= '9' or (c == '0' and self.count > 0)) {
            self.count = self.count * 10 + (c - '0');
            return .none;
        }

        if (self.operator != null) {
            return self.operatorMotion(c);
        }

        return self.command(c);
    }

    /// Runs `c` as a bare cursor motion with count `n` if it is one,
    /// returning true when it handled the key. Shared by normal and visual
    /// mode -- in visual mode only the moving end (`cursor`) shifts, and
    /// the selection is recomputed from anchor + cursor (`selectionSpan`).
    /// `had_count` distinguishes `G` (last line) from `{n}G` (line n).
    fn applyMotion(self: *Editor, c: u8, n: usize, had_count: bool) bool {
        switch (c) {
            'h' => self.moveTo(motion.left(self.buf, self.cursor, n), true),
            'l' => self.moveTo(motion.right(self.buf, self.cursor, n, false), true),
            // Wrapped, a bare `j`/`k` steps a screen row; with a count it
            // still counts buffer lines, which is what relative line
            // numbers and `5j` mean.
            'j' => if (had_count or !self.rowMove(.down, false))
                self.moveTo(self.lineDown(n, false), false),
            'k' => if (had_count or !self.rowMove(.up, false))
                self.moveTo(self.lineUp(n, false), false),
            'w' => self.moveTo(motion.wordForward(self.buf, self.cursor, n, false), true),
            'W' => self.moveTo(motion.wordForward(self.buf, self.cursor, n, true), true),
            'b' => self.moveTo(motion.wordBackward(self.buf, self.cursor, n, false), true),
            'B' => self.moveTo(motion.wordBackward(self.buf, self.cursor, n, true), true),
            'e' => self.moveTo(motion.wordEnd(self.buf, self.cursor, n, false), true),
            'E' => self.moveTo(motion.wordEnd(self.buf, self.cursor, n, true), true),
            '0' => self.moveTo(motion.lineStart(self.buf, self.cursor), true),
            '^' => self.moveTo(motion.firstNonBlank(self.buf, self.cursor), true),
            '$' => self.moveTo(motion.lineEnd(self.buf, self.cursor, false), true),
            // `G` with a count is "go to that line", without one "go to
            // the last line" -- vim's one asymmetric motion.
            'G' => self.moveTo(motion.gotoLine(self.buf, if (had_count) n - 1 else self.buf.lineCount() - 1), true),
            else => return false,
        }
        return true;
    }

    fn command(self: *Editor, c: u8) !Outcome {
        // `g` is a prefix, not a command: it leaves any count pending for
        // the character that completes it (`3gg` is "line 3").
        if (c == 'g' or c == 'z') {
            self.prefix = c;
            return .none;
        }
        const had_count = self.count != 0;
        const n = self.takeCount();
        if (self.applyMotion(c, n, had_count)) return .none;
        switch (c) {
            // Entering insert mode.
            'i' => self.mode = .insert,
            'a' => {
                self.moveTo(motion.right(self.buf, self.cursor, 1, true), true);
                self.mode = .insert;
            },
            'I' => {
                self.moveTo(motion.firstNonBlank(self.buf, self.cursor), true);
                self.mode = .insert;
            },
            'A' => {
                self.moveTo(motion.lineEnd(self.buf, self.cursor, true), true);
                self.mode = .insert;
            },
            'o' => try self.openLine(.below),
            'O' => try self.openLine(.above),

            // Entering visual mode.
            'v' => self.enterVisual(.visual),
            'V' => self.enterVisual(.visual_line),

            // Edits. Every delete also fills `self.yank` (see
            // `deleteRange` / `changeRange`) so it lands on the system
            // clipboard, matching vim's unnamed register.
            'x' => {
                try self.deleteRange(self.cursor, motion.right(self.buf, self.cursor, n, true));
                self.yank_pending = true;
            },
            'X' => {
                try self.deleteRange(motion.left(self.buf, self.cursor, n), self.cursor);
                self.yank_pending = true;
            },
            'D' => {
                try self.deleteRange(self.cursor, motion.lineEnd(self.buf, self.cursor, true));
                self.yank_pending = true;
            },
            'C' => {
                try self.changeRange(self.cursor, motion.lineEnd(self.buf, self.cursor, true));
                self.yank_pending = true;
            },
            's' => {
                try self.changeRange(self.cursor, motion.right(self.buf, self.cursor, n, true));
                self.yank_pending = true;
            },
            'd' => {
                self.operator = 'd';
                self.operator_count = n;
            },
            'y' => {
                self.operator = 'y';
                self.operator_count = n;
            },
            // `r{char}` -- the character comes on the next input, so all
            // this does is arm it.
            'r' => self.pending_replace = n,
            'J' => try self.joinLines(n),
            '~' => try self.toggleCase(n),
            // `>`/`<` are operators like `d`/`y`; `>>` is the doubled
            // form, resolved in `operatorMotion`.
            '>', '<' => {
                self.operator = c;
                self.operator_count = n;
            },

            // Undo and redo. `u` is vim's; the redo chord Ctrl+R has no
            // character, so it is caught in `feedKey`.
            'u' => return self.undo(n),

            // Paste. The editor can't read the clipboard itself, so the
            // host fetches it and calls `putText`.
            'p', 'P' => return Outcome{ .paste = .{ .after = c == 'p' } },

            // Search.
            '/' => self.startSearch(.forward),
            '?' => self.startSearch(.backward),
            'n' => self.repeatSearch(self.search_dir, n),
            'N' => self.repeatSearch(self.search_dir.flipped(), n),
            '*' => try self.searchWord(.forward, n),
            '#' => try self.searchWord(.backward, n),

            ':' => self.startCommandLine(),

            // `K` -- what is this? Nothing the editor core can answer; see
            // `Outcome.lsp_hover`.
            'K' => return .lsp_hover,

            // `]` and `[` are prefixes, like `g`. Only `]d` / `[d` exist so
            // far; vim's other bracket pairs (`]]`, `]}`, `]c`) would land
            // here too.
            ']', '[' => self.prefix = c,

            else => {},
        }
        return .none;
    }

    fn prefixedCommand(self: *Editor, prefix: u8, c: u8) !Outcome {
        switch (prefix) {
            'g' => {},
            'z' => {
                // Only from normal mode: a fold changing under a visual
                // selection would leave it covering hidden lines.
                if (self.mode == .normal) try self.foldCommand(c);
                self.resetPending();
                return .none;
            },
            ']', '[' => {
                // `]d` / `[d` -- step through this buffer's diagnostics.
                _ = self.takeCount();
                if (c != 'd') return .none;
                return Outcome{ .diag_step = .{ .forward = prefix == ']' } };
            },
            else => return .none,
        }
        const n = self.takeCount();
        switch (c) {
            // `gg`: the first line, or the count'th if one was typed.
            'g' => {
                if (self.operator) |op| {
                    // `dgg` / `ygg` / `>gg` -- linewise from the target
                    // line to the cursor's.
                    self.operator = null;
                    self.operator_count = 0;
                    const first = n - 1;
                    const last = self.rowLast(self.buf.lineAt(self.cursor));
                    switch (op) {
                        'd' => try self.deleteLines(first, last),
                        'y' => try self.yankLines(first, last),
                        // No yank and no `yank_pending` -- a shift moves
                        // text, it doesn't take a copy of it.
                        '>', '<' => {
                            try self.shiftLines(first, last, op == '>', 1);
                            return .none;
                        },
                        else => return .none,
                    }
                    self.yank_pending = true;
                    return .none;
                }
                self.moveTo(motion.gotoLine(self.buf, n - 1), true);
            },
            // `gv`: the selection the last visual mode ended with. From
            // visual mode it swaps this selection for that one, which is
            // what vim does too.
            'v' => {
                const last = self.last_visual orelse return .none;
                self.mode = last.mode;
                self.select_anchor = motion.clampNormal(self.buf, last.anchor);
                self.moveTo(motion.clampNormal(self.buf, last.cursor), true);
            },
            // `gd` -- go to the definition. See `Outcome.lsp_definition`.
            'd' => return .lsp_definition,
            else => self.resetPending(),
        }
        return .none;
    }

    // ── Operator-pending ────────────────────────────────────────────────

    /// Resolves `d` / `y` + a motion. Linewise motions (`dd`/`yy`, `dj`,
    /// `dk`, `dG`, `dgg`) take whole lines; everything else takes the
    /// character range between where the cursor is and where the motion
    /// would have gone. Both operators fill `self.yank`; `d` also removes
    /// the range.
    fn operatorMotion(self: *Editor, c: u8) !Outcome {
        const motion_count = self.takeCount();
        const n = self.operator_count * motion_count;
        const op = self.operator.?;
        // `g` needs a second character, so hold the operator and wait.
        if (c == 'g') {
            self.prefix = 'g';
            self.count = n;
            return .none;
        }
        self.operator = null;
        self.operator_count = 0;

        // `>` / `<` are always linewise, so they take the vertical
        // motions and the doubled form and nothing else.
        // A closed fold counts as the one line it shows, here and for
        // `d` / `y` below: `dd` on one takes the whole fold, and `3j`
        // steps over it as one line.
        if (op == '>' or op == '<') {
            const line = self.buf.lineAt(self.cursor);
            const right = op == '>';
            switch (c) {
                '>', '<' => if (c == op) try self.shiftLines(line, self.rowsDownLast(line, n - 1), right, 1),
                'j' => try self.shiftLines(line, self.rowsDownLast(line, n), right, 1),
                'k' => try self.shiftLines(fold.visibleUp(self.hiddenLines(), line, n), self.rowLast(line), right, 1),
                'G' => try self.shiftLines(line, self.buf.lineCount() - 1, right, 1),
                else => {},
            }
            return .none;
        }

        if (op != 'd' and op != 'y') return .none;
        const del = op == 'd';

        const line = self.buf.lineAt(self.cursor);
        switch (c) {
            // Linewise. `dd` / `yy` need the doubled operator char; the
            // vertical motions don't.
            'd', 'y' => {
                if (c != op) return .none;
                const last = self.rowsDownLast(line, n - 1);
                if (del) try self.deleteLines(line, last) else try self.yankLines(line, last);
            },
            'j' => {
                const last = self.rowsDownLast(line, n);
                if (del) try self.deleteLines(line, last) else try self.yankLines(line, last);
            },
            'k' => {
                const first = fold.visibleUp(self.hiddenLines(), line, n);
                if (del) try self.deleteLines(first, self.rowLast(line)) else try self.yankLines(first, self.rowLast(line));
            },
            'G' => if (del) try self.deleteLines(line, self.buf.lineCount() - 1) else try self.yankLines(line, self.buf.lineCount() - 1),

            // Charwise, forward.
            'w' => try self.opCharwise(del, self.cursor, wordTargetForDelete(self.buf, self.cursor, n)),
            'e' => try self.opCharwise(del, self.cursor, motion.nextCodepoint(self.buf, motion.wordEnd(self.buf, self.cursor, n, false))),
            'l' => try self.opCharwise(del, self.cursor, motion.right(self.buf, self.cursor, n, true)),
            '$' => try self.opCharwise(del, self.cursor, motion.lineEnd(self.buf, self.cursor, true)),

            // Charwise, backward.
            'b' => try self.opCharwise(del, motion.wordBackward(self.buf, self.cursor, n, false), self.cursor),
            'h' => try self.opCharwise(del, motion.left(self.buf, self.cursor, n), self.cursor),
            '0' => try self.opCharwise(del, motion.lineStart(self.buf, self.cursor), self.cursor),
            '^' => {
                const target = motion.firstNonBlank(self.buf, self.cursor);
                try self.opCharwise(del, @min(target, self.cursor), @max(target, self.cursor));
            },
            else => return .none,
        }
        self.yank_pending = true;
        return .none;
    }

    /// One charwise operator span: `d` deletes `[lo, hi)`, `y` copies it
    /// and drops the cursor at its start. Both fill `self.yank`.
    fn opCharwise(self: *Editor, del: bool, lo: usize, hi: usize) !void {
        if (del) try self.deleteRange(lo, hi) else try self.yankRange(lo, hi);
    }

    // ── Edits ───────────────────────────────────────────────────────────

    fn insertText(self: *Editor, text: []const u8) !void {
        const tracked = self.pairsCurrent();
        try self.mutBuf().insert(self.cursor, text);
        if (tracked) {
            for (self.pair_closers.items) |*off| {
                if (off.* >= self.cursor) off.* += text.len;
            }
            self.pair_edits = self.buf.edits;
        }
        self.cursor += text.len;
        self.syncSticky();
    }

    /// The Tab key in insert mode. With `expand_tab` off it is a literal
    /// `\t`; with it on it is however many spaces reach the next
    /// `tab_width` stop -- so Tab in column 2 of a 4-wide grid inserts
    /// two spaces, not four, and the indentation lines up whatever
    /// column it was typed in.
    ///
    /// The stop is measured in *display* columns, which is why this asks
    /// `display.zig` rather than counting bytes: a line that already
    /// holds a tab, or anything double-width, puts the next stop
    /// somewhere the byte count would get wrong.
    fn insertTab(self: *Editor) !void {
        if (!self.expand_tab) return self.insertText("\t");

        const line_start = self.buf.lineStart(self.buf.posOf(self.cursor).line);
        const prefix = try self.buf.gap.read(self.alloc, line_start, self.cursor);
        defer self.alloc.free(prefix);
        const col = display.width(prefix, .{ .tab_width = self.tab_width });

        var spaces: [max_tab_width]u8 = @splat(' ');
        const n = @min(display.tabStop(col, self.tab_width), max_tab_width);
        try self.insertText(spaces[0..n]);
    }

    fn backspace(self: *Editor) !void {
        if (self.cursor == 0) return;
        // Between a pair auto-close typed (`(|)`): both halves go.
        if (self.cursor < self.buf.len() and self.isTrackedCloser(self.cursor) and
            pairCloser(self.buf.byteAt(self.cursor - 1)) == self.buf.byteAt(self.cursor))
        {
            try self.deleteTracked(self.cursor - 1, 2);
            self.cursor -= 1;
            self.syncSticky();
            return;
        }
        const target = if (self.buf.byteAt(self.cursor - 1) == '\n')
            self.cursor - 1
        else
            motion.prevCodepoint(self.buf, self.cursor);
        try self.deleteTracked(target, self.cursor - target);
        self.cursor = target;
        self.syncSticky();
    }

    fn deleteForward(self: *Editor) !void {
        if (self.cursor >= self.buf.len()) return;
        const end = if (self.buf.byteAt(self.cursor) == '\n')
            self.cursor + 1
        else
            motion.nextCodepoint(self.buf, self.cursor);
        try self.deleteTracked(self.cursor, end - self.cursor);
        self.syncSticky();
    }

    /// Deletes `[lo, hi)` and leaves the cursor at a legal normal-mode
    /// position at `lo`. Stashes the removed text in `self.yank` so a
    /// caller can put it on the clipboard.
    fn deleteRange(self: *Editor, lo: usize, hi: usize) !void {
        if (hi <= lo) return;
        try self.stashYankRange(lo, hi, false);
        try self.mutBuf().delete(lo, hi - lo);
        self.cursor = motion.clampNormal(self.buf, lo);
        self.syncSticky();
    }

    /// Like `deleteRange`, but leaves the cursor exactly where the
    /// deletion started instead of pulling it back onto a character: the
    /// caller is entering insert mode, where sitting past the line's last
    /// character is legal. `C` at the end of a line would otherwise type
    /// one column left of where it deleted. Also stashes the removed text.
    fn changeRange(self: *Editor, lo: usize, hi: usize) !void {
        if (hi > lo) {
            try self.stashYankRange(lo, hi, false);
            try self.mutBuf().delete(lo, hi - lo);
        }
        self.cursor = @min(lo, self.buf.len());
        self.syncSticky();
        self.mode = .insert;
    }

    /// Copies `[lo, hi)` into `self.yank` (charwise) and drops the cursor
    /// at `lo` -- the `y` operator's charwise path (`yw`, `y$`, ...).
    fn yankRange(self: *Editor, lo: usize, hi: usize) !void {
        try self.stashYankRange(lo, hi, false);
        self.moveTo(motion.clampNormal(self.buf, lo), true);
    }

    /// Copies lines `[first, last]` into `self.yank` (linewise, so the
    /// text ends with a newline) and lands the cursor on the first --
    /// `yy`, `yj`, `yG`, `ygg`.
    fn yankLines(self: *Editor, first: usize, last: usize) !void {
        const lc = self.buf.lineCount();
        const f = @min(first, lc - 1);
        const l = @min(@max(first, last), lc - 1);
        try self.stashYankRange(self.buf.lineStart(f), self.buf.lineEnd(l), true);
        self.moveTo(motion.gotoLine(self.buf, f), true);
    }

    /// Copies `[lo, hi)` into `self.yank`. `linewise` guarantees a
    /// trailing newline (adding one for a last-line yank that has none),
    /// so a later `putText` can tell a linewise paste from a charwise one
    /// from the clipboard text alone.
    fn stashYankRange(self: *Editor, lo: usize, hi: usize, linewise: bool) !void {
        self.yank.clearRetainingCapacity();
        if (hi > lo) {
            const s = try self.buf.read(self.alloc, lo, hi);
            defer self.alloc.free(s);
            try self.yank.appendSlice(self.alloc, s);
        }
        if (linewise and (self.yank.items.len == 0 or
            self.yank.items[self.yank.items.len - 1] != '\n'))
        {
            try self.yank.append(self.alloc, '\n');
        }
    }

    /// The outcome for a command that just filled `self.yank`: a
    /// `set_clipboard` borrowing it, or `.none` when nothing was actually
    /// yanked (an `x` at the end of the buffer, a `dw` on empty text).
    fn clipboardYankOutcome(self: *Editor) Outcome {
        if (self.yank.items.len == 0) return .none;
        return .{ .set_clipboard = self.yank.items };
    }

    /// Linewise delete of `[first, last]`, inclusive. The trailing
    /// newline goes with the lines, except when they run to the end of
    /// the buffer -- there the *leading* newline goes instead, or the
    /// previous line would be left with a phantom blank one after it.
    /// Stashes the removed lines in `self.yank` (linewise).
    fn deleteLines(self: *Editor, first: usize, last: usize) !void {
        const line_count = self.buf.lineCount();
        const f = @min(first, line_count - 1);
        const l = @min(last, line_count - 1);
        const start = self.buf.lineStart(f);
        const end = self.buf.lineEnd(l);
        try self.stashYankRange(start, end, true);

        if (end < self.buf.len()) {
            try self.mutBuf().delete(start, end + 1 - start);
        } else if (f > 0) {
            const prev_end = self.buf.lineEnd(f - 1);
            try self.mutBuf().delete(prev_end, end - prev_end);
        } else {
            try self.mutBuf().delete(start, end - start);
        }

        // vim lands on the first non-blank of whatever line took their
        // place (or the last line, if they were the last).
        const landed = @min(f, self.buf.lineCount() - 1);
        self.moveTo(motion.gotoLine(self.buf, landed), true);
    }

    /// `r{char}`: overwrite `count` characters with `count` copies of
    /// `s`. All or nothing, like vim -- `5rx` on a three-character line
    /// does nothing rather than replacing what fits.
    ///
    /// `r` followed by a *named* key other than Escape leaves the replace
    /// armed rather than cancelling it; only a character (or Escape,
    /// through `resetPending`) resolves it.
    fn replaceChar(self: *Editor, s: []const u8, count: usize) !void {
        const line = self.buf.lineAt(self.cursor);
        const limit = self.buf.lineEnd(line);
        var end = self.cursor;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (end >= limit) return;
            end = motion.nextCodepoint(self.buf, end);
        }

        var rep: std.ArrayList(u8) = .empty;
        defer rep.deinit(self.alloc);
        var k: usize = 0;
        while (k < count) : (k += 1) try rep.appendSlice(self.alloc, s);

        try self.mutBuf().delete(self.cursor, end - self.cursor);
        try self.mutBuf().insert(self.cursor, rep.items);
        // On the last replaced character, which is where vim leaves it.
        self.moveTo(motion.clampNormal(self.buf, self.cursor + rep.items.len - s.len), true);
    }

    /// `J`: pull the next line onto this one, `count - 1` times (a bare
    /// `J` joins one line, `3J` joins three lines into one).
    ///
    /// The next line's indent goes with the newline and a single space
    /// takes their place -- unless this line is empty, already ends in
    /// whitespace, or the next line starts with `)`, which are vim's
    /// three exceptions. The cursor lands on the join.
    fn joinLines(self: *Editor, count: usize) !void {
        const joins = if (count > 1) count - 1 else 1;
        var i: usize = 0;
        while (i < joins) : (i += 1) {
            const line = self.buf.lineAt(self.cursor);
            if (line + 1 >= self.buf.lineCount()) break;

            const end = self.buf.lineEnd(line); // the newline itself
            const next_end = self.buf.lineEnd(line + 1);
            var cut = self.buf.lineStart(line + 1);
            while (cut < next_end and isBlank(self.buf.byteAt(cut))) cut += 1;

            const here_empty = end == self.buf.lineStart(line);
            const ends_blank = !here_empty and isBlank(self.buf.byteAt(end - 1));
            const next_empty = cut >= next_end;
            const next_closes = !next_empty and self.buf.byteAt(cut) == ')';

            try self.mutBuf().delete(end, cut - end);
            if (!(here_empty or ends_blank or next_empty or next_closes)) {
                try self.mutBuf().insert(end, " ");
            }
            self.moveTo(motion.clampNormal(self.buf, end), true);
        }
    }

    /// `~`: flip the case of `count` characters and step past them.
    ///
    /// ASCII only. Flipping case beyond ASCII needs a Unicode case table,
    /// and a byte-wise flip of a UTF-8 sequence would corrupt it, so
    /// anything multi-byte is stepped over untouched.
    fn toggleCase(self: *Editor, count: usize) !void {
        const line = self.buf.lineAt(self.cursor);
        const limit = self.buf.lineEnd(line);
        var at = self.cursor;
        var i: usize = 0;
        while (i < count and at < limit) : (i += 1) {
            const b = self.buf.byteAt(at);
            const next = motion.nextCodepoint(self.buf, at);
            if (next == at + 1 and std.ascii.isAlphabetic(b)) {
                const flipped: u8 = if (std.ascii.isLower(b))
                    std.ascii.toUpper(b)
                else
                    std.ascii.toLower(b);
                try self.mutBuf().delete(at, 1);
                try self.mutBuf().insert(at, &[_]u8{flipped});
            }
            at = next;
        }
        self.moveTo(motion.clampNormal(self.buf, at), true);
    }

    /// `>>` / `<<` and their operator forms: shift lines `[first, last]`
    /// by `times` `tab_width`s. vim's `shiftwidth` is a separate option;
    /// zoe has one indent size, so the Tab key and `>>` agree by
    /// construction.
    ///
    /// A normal-mode count is a number of *lines* (`3>>` shifts three
    /// lines one level), so `times` is 1 there; it is the visual-mode
    /// `3>` that means three levels.
    fn shiftLines(self: *Editor, first: usize, last: usize, right: bool, times: usize) !void {
        const lc = self.buf.lineCount();
        const f = @min(first, lc - 1);
        const l = @min(@max(first, last), lc - 1);

        var pass: usize = 0;
        while (pass < times) : (pass += 1) {
            // Bottom-up: indenting a line moves every line after it, so a
            // top-down walk would be reading stale offsets by the second.
            var line = l + 1;
            while (line > f) {
                line -= 1;
                if (right) try self.indentLine(line) else try self.dedentLine(line);
            }
        }
        self.moveTo(motion.firstNonBlank(self.buf, self.buf.lineStart(f)), true);
    }

    /// Visual `>` / `<`: shift every line the selection touches, `times`
    /// levels, and **keep the selection** so pressing `>` again shifts it
    /// further and Escape is what leaves.
    ///
    /// vim exits visual mode here and makes you `gv` to get the selection
    /// back, which is why `vnoremap > >gv` is in so many vimrcs; zoe just
    /// does the useful thing. `gv` exists too, for everything else it is
    /// good for.
    ///
    /// Both ends are carried across by line, with their column moved by
    /// however much that line's indent grew or shrank, so the selection
    /// stays on the same characters instead of sliding along the indent.
    fn visualShift(self: *Editor, right: bool, times: usize) !void {
        const span = self.selectionSpan() orelse {
            self.exitVisual();
            return;
        };
        const anchor = self.select_anchor orelse self.cursor;

        const a = SelEnd.of(self.buf, anchor);
        const c = SelEnd.of(self.buf, self.cursor);
        const first = self.buf.lineAt(span.lo);
        const last = self.buf.lineAt(if (span.hi > span.lo) span.hi - 1 else span.hi);

        try self.shiftLines(first, last, right, times);

        self.select_anchor = a.restore(self.buf);
        self.moveTo(c.restore(self.buf), true);
    }

    /// Alt+Up / Alt+Down: move the cursor line, or every line a visual
    /// selection touches, `n` lines up or down, as one undo step. The
    /// lines keep their indent; Tab / Shift+Tab is how to fix it.
    ///
    /// The block itself is never rewritten: the `n` lines it passes over
    /// are cut from one side and put back on the other, so the edit (and
    /// the reparse it costs) is the size of what moved past, and the
    /// cursor and selection anchor just slide by that much. Stops at the
    /// buffer's ends; already there, it does nothing.
    fn moveLines(self: *Editor, down: bool, n: usize) !void {
        var first = self.buf.lineAt(self.cursor);
        var last = first;
        if (self.hasSelection()) {
            if (self.selectionSpan()) |span| {
                first = self.buf.lineAt(span.lo);
                last = self.buf.lineAt(if (span.hi > span.lo) span.hi - 1 else span.hi);
            }
        }
        const lc = self.buf.lineCount();
        const steps = if (down) @min(n, lc - 1 - last) else @min(n, first);
        if (steps == 0) return;

        self.buf.undoCheckpoint(self.cursor);
        // Down: the lines below the block, `[lineEnd(last), lineEnd(last
        // + steps))`, are "\n" + text; they go back in front of the block
        // as text + "\n". Up: the lines above, `[lineStart(first - steps),
        // lineStart(first))`, are text + "\n"; they go after it as "\n" +
        // text. Either form survives a block on the unterminated last line.
        const cut_lo = if (down) self.buf.lineEnd(last) else self.buf.lineStart(first - steps);
        const cut_hi = if (down) self.buf.lineEnd(last + steps) else self.buf.lineStart(first);
        const moved = try self.buf.read(self.alloc, cut_lo, cut_hi);
        defer self.alloc.free(moved);
        const text = if (down) moved[1..] else moved[0 .. moved.len - 1];

        const paste = try self.alloc.alloc(u8, moved.len);
        defer self.alloc.free(paste);
        if (down) {
            @memcpy(paste[0..text.len], text);
            paste[text.len] = '\n';
        } else {
            paste[0] = '\n';
            @memcpy(paste[1..], text);
        }

        try self.mutBuf().delete(cut_lo, moved.len);
        // After the cut, the block has (going up) moved up by `steps`
        // lines, so its end is `lineEnd(last - steps)`.
        const at = if (down) self.buf.lineStart(first) else self.buf.lineEnd(last - steps);
        try self.mutBuf().insert(at, paste);

        const shift = moved.len;
        if (self.select_anchor) |a| {
            self.select_anchor = if (down) a + shift else a - shift;
        }
        self.moveTo(if (down) self.cursor + shift else self.cursor - shift, false);
    }

    /// Shift+Alt+Up / Shift+Alt+Down: copy the cursor line, or every line
    /// a visual selection touches, `n` times above or below itself, as one
    /// undo step -- VSCode's Copy Line Up/Down. The cursor and selection
    /// end up on the copy furthest in that direction: going up that is the
    /// top copy, which now sits where the original was, so nothing moves;
    /// going down they slide past the copies. Doesn't touch the clipboard.
    fn copyLines(self: *Editor, down: bool, n: usize) !void {
        var first = self.buf.lineAt(self.cursor);
        var last = first;
        if (self.hasSelection()) {
            if (self.selectionSpan()) |span| {
                first = self.buf.lineAt(span.lo);
                last = self.buf.lineAt(if (span.hi > span.lo) span.hi - 1 else span.hi);
            }
        }
        const block = try self.buf.read(self.alloc, self.buf.lineStart(first), self.buf.lineEnd(last));
        defer self.alloc.free(block);

        // Each copy is the block plus one "\n": in front of it going down
        // (so a block on the unterminated last line still gets a line of
        // its own), after it going up.
        const stride = block.len + 1;
        const paste = try self.alloc.alloc(u8, stride * n);
        defer self.alloc.free(paste);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const at = i * stride;
            if (down) {
                paste[at] = '\n';
                @memcpy(paste[at + 1 .. at + stride], block);
            } else {
                @memcpy(paste[at .. at + block.len], block);
                paste[at + block.len] = '\n';
            }
        }

        self.buf.undoCheckpoint(self.cursor);
        if (down) {
            try self.mutBuf().insert(self.buf.lineEnd(last), paste);
            if (self.select_anchor) |a| self.select_anchor = a + paste.len;
            self.moveTo(self.cursor + paste.len, false);
        } else {
            try self.mutBuf().insert(self.buf.lineStart(first), paste);
        }
    }

    /// Ctrl+/: line comments on or off for the cursor line, or every line
    /// a selection touches, as one undo step -- VSCode's rule. When every
    /// non-blank line already starts (after its indent) with the marker,
    /// the marker and one space after it come off; otherwise each
    /// non-blank line gets `marker ` at the block's smallest indent, so
    /// the markers line up down the block. Blank lines are skipped, unless
    /// the block is nothing but, when they get the marker at their end so
    /// a comment can be started on an empty line.
    fn toggleComment(self: *Editor) !void {
        const marker = self.line_comment orelse {
            self.setStatus("No line comment for this file type", .{});
            return;
        };
        var first = self.buf.lineAt(self.cursor);
        var last = first;
        if (self.selectionSpan()) |span| {
            first = self.buf.lineAt(span.lo);
            last = self.buf.lineAt(if (span.hi > span.lo) span.hi - 1 else span.hi);
        }

        var any_text = false;
        var all_commented = true;
        var min_indent: usize = std.math.maxInt(usize);
        for (first..last + 1) |line| {
            const indent = self.indentLen(line);
            if (indent == self.buf.lineLen(line)) continue;
            any_text = true;
            min_indent = @min(min_indent, indent);
            if (!self.startsWithAt(self.buf.lineStart(line) + indent, marker)) all_commented = false;
        }

        self.buf.undoCheckpoint(self.cursor);
        const a: ?SelEnd = if (self.select_anchor) |anchor| SelEnd.of(self.buf, anchor) else null;
        const c = SelEnd.of(self.buf, self.cursor);

        // Bottom-up, so an edit never moves a line still to be visited.
        var line = last + 1;
        while (line > first) {
            line -= 1;
            const start = self.buf.lineStart(line);
            const indent = self.indentLen(line);
            const blank = indent == self.buf.lineLen(line);
            if (!any_text) {
                try self.insertMarker(start + indent, marker);
            } else if (blank) {
                continue;
            } else if (all_commented) {
                const at = start + indent;
                var n = marker.len;
                if (at + n < self.buf.len() and self.buf.byteAt(at + n) == ' ') n += 1;
                try self.mutBuf().delete(at, n);
            } else {
                try self.insertMarker(start + min_indent, marker);
            }
        }

        if (a) |end| self.select_anchor = end.restore(self.buf);
        const at = c.restore(self.buf);
        self.moveTo(if (self.mode == .normal) motion.clampNormal(self.buf, at) else at, true);
    }

    /// `marker` plus one space, at `at`.
    fn insertMarker(self: *Editor, at: usize, marker: []const u8) !void {
        try self.mutBuf().insert(at, " ");
        try self.mutBuf().insert(at, marker);
    }

    /// Bytes of leading spaces and tabs on `line`.
    fn indentLen(self: *const Editor, line: usize) usize {
        const start = self.buf.lineStart(line);
        const end = self.buf.lineEnd(line);
        var at = start;
        while (at < end) : (at += 1) {
            const b = self.buf.byteAt(at);
            if (b != ' ' and b != '\t') break;
        }
        return at - start;
    }

    fn startsWithAt(self: *const Editor, at: usize, text: []const u8) bool {
        if (at + text.len > self.buf.len()) return false;
        for (text, 0..) |ch, i| {
            if (self.buf.byteAt(at + i) != ch) return false;
        }
        return true;
    }

    /// One end of a visual selection, remembered across an edit that
    /// changes its line's indent. See `visualShift`.
    const SelEnd = struct {
        line: usize,
        col: usize,
        /// The line's length before the shift, so the difference gives
        /// how far the text on it moved.
        was: usize,

        fn of(buf: *const Buffer, at: usize) SelEnd {
            const line = buf.lineAt(at);
            return .{ .line = line, .col = at - buf.lineStart(line), .was = buf.lineLen(line) };
        }

        fn restore(self: SelEnd, buf: *const Buffer) usize {
            const line = @min(self.line, buf.lineCount() - 1);
            const now = buf.lineLen(line);
            const col = if (now >= self.was)
                self.col + (now - self.was)
            else
                self.col -| (self.was - now);
            return buf.lineStart(line) + @min(col, now);
        }
    };

    fn indentLine(self: *Editor, line: usize) !void {
        // An empty line stays empty -- vim doesn't leave trailing
        // whitespace behind on one.
        if (self.buf.lineLen(line) == 0) return;
        const start = self.buf.lineStart(line);
        if (!self.expand_tab) return self.mutBuf().insert(start, "\t");
        const spaces: [max_tab_width]u8 = @splat(' ');
        try self.mutBuf().insert(start, spaces[0..self.tab_width]);
    }

    fn dedentLine(self: *Editor, line: usize) !void {
        const start = self.buf.lineStart(line);
        const end = self.buf.lineEnd(line);
        // Up to one shift width of leading whitespace, measured in
        // display columns so a single leading tab comes off in one go
        // however wide it renders.
        var at = start;
        var cols: usize = 0;
        while (at < end and cols < self.tab_width) : (at += 1) {
            const b = self.buf.byteAt(at);
            if (b == ' ') {
                cols += 1;
            } else if (b == '\t') {
                cols += display.tabStop(cols, self.tab_width);
            } else break;
        }
        if (at > start) try self.mutBuf().delete(start, at - start);
    }

    // ── Undo ────────────────────────────────────────────────────────────

    /// `u`. The steps themselves are `buffer.zig`'s; this walks `count`
    /// of them and puts the cursor where each one says.
    fn undo(self: *Editor, count: usize) !Outcome {
        var did = false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const at = (try self.mutBuf().undo()) orelse break;
            self.moveTo(motion.clampNormal(self.buf, at), true);
            did = true;
        }
        if (!did) self.setStatus("Already at oldest change", .{});
        return .none;
    }

    /// Ctrl+R, the counterpart to `u`. Takes the pending count the same
    /// way, since it arrives through `feedKey` with one possibly typed.
    fn redo(self: *Editor) !Outcome {
        const count = self.takeCount();
        var did = false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const at = (try self.mutBuf().redo()) orelse break;
            self.moveTo(motion.clampNormal(self.buf, at), true);
            did = true;
        }
        if (!did) self.setStatus("Already at newest change", .{});
        return .none;
    }

    const OpenWhere = enum { above, below };

    /// `o` / `O`: a new line and insert mode on it.
    fn openLine(self: *Editor, where: OpenWhere) !void {
        const line = self.buf.lineAt(self.cursor);
        var indent: std.ArrayList(u8) = .empty;
        defer indent.deinit(self.alloc);
        if (self.auto_indent) {
            try self.appendIndentOf(&indent, line);
            // `o` under an opening line goes a level in; `O` over a
            // closing one does too, since it lands inside the block.
            const deeper = switch (where) {
                .below => self.opensBlock(line),
                .above => self.closesBlock(line),
            };
            if (deeper) try self.appendIndentUnit(&indent);
        }
        switch (where) {
            .below => {
                // Below a closed fold, not inside it.
                const at = self.buf.lineEnd(self.rowLast(line));
                try self.mutBuf().insert(at, "\n");
                try self.mutBuf().insert(at + 1, indent.items);
                self.cursor = at + 1 + indent.items.len;
            },
            .above => {
                const at = self.buf.lineStart(line);
                try self.mutBuf().insert(at, "\n");
                try self.mutBuf().insert(at, indent.items);
                self.cursor = at + indent.items.len;
            },
        }
        self.noteAutoIndent(indent.items.len);
        self.syncSticky();
        self.mode = .insert;
    }

    // ── Auto-indent and auto-close ──────────────────────────────────────
    //
    // Both work on what is on the line, not on a grammar: the indent is
    // copied from the line above and one level is added after an opening
    // bracket (or a `:` in Python), the same for every language. That is
    // VS Code's behaviour without a language's indentation rules, and
    // vim's `autoindent` with the bracket part of `smartindent`.

    /// Enter in insert mode. With `auto_indent` off it is a bare newline.
    /// With it on, the new line takes the current line's indent, one
    /// level more after an opener, and Enter between a pair (`{|}`) puts
    /// the closer on a line of its own below an indented blank one.
    /// Whitespace either side of the break is dropped, so neither line
    /// keeps a trailing run.
    fn newline(self: *Editor) !void {
        if (!self.auto_indent) return self.insertText("\n");
        const line = self.buf.lineAt(self.cursor);
        const ls = self.buf.lineStart(line);
        const le = self.buf.lineEnd(line);

        // Only blanks before the caret: the line keeps nothing, and the
        // blanks move down in front of what follows -- the line's text
        // keeps its indent, one line lower.
        var lead = ls;
        while (lead < self.cursor and isBlank(self.buf.byteAt(lead))) lead += 1;
        if (lead == self.cursor) {
            const blanks = try self.buf.read(self.alloc, ls, self.cursor);
            defer self.alloc.free(blanks);
            try self.deleteTracked(ls, self.cursor - ls);
            self.cursor = ls;
            try self.insertText("\n");
            try self.insertText(blanks);
            if (self.cursor == self.buf.lineEnd(line + 1)) self.noteAutoIndent(blanks.len);
            return;
        }

        var indent: std.ArrayList(u8) = .empty;
        defer indent.deinit(self.alloc);
        try self.appendIndentOf(&indent, line);
        const outer_len = indent.items.len;

        // Trailing blanks before the caret, and leading ones after it.
        var cut_lo = self.cursor;
        while (cut_lo > ls and isBlank(self.buf.byteAt(cut_lo - 1))) cut_lo -= 1;
        var cut_hi = self.cursor;
        while (cut_hi < le and isBlank(self.buf.byteAt(cut_hi))) cut_hi += 1;

        const before = self.buf.byteAt(cut_lo - 1);
        const opener = (pairOpener(before) == null and pairCloser(before) != null and !isQuote(before)) or
            (self.colon_block and before == ':');
        const split_pair = opener and cut_hi < le and pairCloser(before) == self.buf.byteAt(cut_hi);
        if (opener) try self.appendIndentUnit(&indent);

        try self.deleteTracked(cut_lo, cut_hi - cut_lo);
        self.cursor = cut_lo;
        try self.insertText("\n");
        try self.insertText(indent.items);
        if (split_pair) {
            const caret = self.cursor;
            try self.insertText("\n");
            try self.insertText(indent.items[0..outer_len]);
            self.cursor = caret;
            self.syncSticky();
        }
        if (self.cursor == self.buf.lineEnd(self.buf.lineAt(self.cursor))) self.noteAutoIndent(indent.items.len);
    }

    /// Remembers that the caret's line was just given an indent and
    /// nothing else, for `dropUnusedIndent`.
    fn noteAutoIndent(self: *Editor, len: usize) void {
        if (len == 0) {
            self.autoindent_at = null;
            return;
        }
        self.autoindent_at = self.buf.lineStart(self.buf.lineAt(self.cursor));
        self.autoindent_edits = self.buf.edits;
    }

    /// Escape out of insert mode on a line auto-indent made, with nothing
    /// typed on it since: the indent comes off again.
    fn dropUnusedIndent(self: *Editor) void {
        const at = self.autoindent_at orelse return;
        self.autoindent_at = null;
        if (self.buf.edits != self.autoindent_edits) return;
        const line = self.buf.lineAt(self.cursor);
        if (self.buf.lineStart(line) != at) return;
        const le = self.buf.lineEnd(line);
        var i = at;
        while (i < le) : (i += 1) if (!isBlank(self.buf.byteAt(i))) return;
        self.mutBuf().delete(at, le - at) catch return;
        self.cursor = at;
    }

    /// Appends `line`'s leading blanks to `out`.
    fn appendIndentOf(self: *Editor, out: *std.ArrayList(u8), line: usize) !void {
        const ls = self.buf.lineStart(line);
        const le = self.buf.lineEnd(line);
        var i = ls;
        while (i < le and isBlank(self.buf.byteAt(i))) : (i += 1) try out.append(self.alloc, self.buf.byteAt(i));
    }

    /// One level of indent: a tab, or `tab_width` spaces with `expand_tab`.
    fn appendIndentUnit(self: *Editor, out: *std.ArrayList(u8)) !void {
        if (self.expand_tab) {
            try out.appendNTimes(self.alloc, ' ', @min(self.tab_width, max_tab_width));
        } else {
            try out.append(self.alloc, '\t');
        }
    }

    /// Whether `line`'s last non-blank character opens a block: a `(`,
    /// `[` or `{`, or a `:` where `colon_block` says so.
    fn opensBlock(self: *const Editor, line: usize) bool {
        const ls = self.buf.lineStart(line);
        var i = self.buf.lineEnd(line);
        while (i > ls and isBlank(self.buf.byteAt(i - 1))) i -= 1;
        if (i == ls) return false;
        const c = self.buf.byteAt(i - 1);
        return (pairCloser(c) != null and !isQuote(c)) or (self.colon_block and c == ':');
    }

    /// Whether `line`'s first non-blank character is a closing bracket.
    fn closesBlock(self: *const Editor, line: usize) bool {
        const le = self.buf.lineEnd(line);
        var i = self.buf.lineStart(line);
        while (i < le and isBlank(self.buf.byteAt(i))) i += 1;
        return i < le and pairOpener(self.buf.byteAt(i)) != null;
    }

    /// One character typed in insert mode. Steps over a closer
    /// auto-close put there, closes an opener, or takes a closing
    /// bracket typed on a blank line back to its opener's indent;
    /// anything else is just typed.
    fn typeChar(self: *Editor, c: u8) !void {
        if (self.auto_close and self.cursor < self.buf.len() and
            self.buf.byteAt(self.cursor) == c and self.isTrackedCloser(self.cursor))
        {
            self.untrackCloser(self.cursor);
            self.moveTo(self.cursor + 1, true);
            return;
        }
        if (self.auto_indent and pairOpener(c) != null) try self.dedentForCloser(c);
        if (self.auto_close and self.shouldClose(c)) {
            const closer = pairCloser(c).?;
            try self.insertText(&.{ c, closer });
            self.cursor -= 1;
            self.syncSticky();
            try self.trackCloser(self.cursor);
            return;
        }
        try self.insertText(&.{c});
    }

    /// Whether typing opener `c` here should also type its closer. Only
    /// before a blank, the line's end or punctuation that ends an
    /// expression -- VS Code's `autoCloseBefore` -- so typing `(` in
    /// front of a word doesn't wrap nothing in brackets. A quote has two
    /// more conditions: not straight after a word character (`don't`),
    /// and not when the line already has an odd number of them before
    /// the caret, which is the caret sitting inside a string, about to
    /// close it.
    fn shouldClose(self: *const Editor, c: u8) bool {
        if (pairCloser(c) == null) return false;
        if (self.cursor < self.buf.len()) {
            const next = self.buf.byteAt(self.cursor);
            if (!isBlank(next) and next != '\n' and std.mem.indexOfScalar(u8, ";:.,=}])>", next) == null) return false;
        }
        if (!isQuote(c)) return true;

        const ls = self.buf.lineStart(self.buf.lineAt(self.cursor));
        if (self.cursor > ls) {
            const prev = self.buf.byteAt(self.cursor - 1);
            if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == c or prev >= 0x80) return false;
        }
        var quotes: usize = 0;
        var i = ls;
        while (i < self.cursor) : (i += 1) {
            const b = self.buf.byteAt(i);
            if (b == '\\') {
                i += 1;
            } else if (b == c) quotes += 1;
        }
        return quotes % 2 == 0;
    }

    /// Closing bracket `c` typed with only blanks before it on the line:
    /// the blanks become the indent of the line holding its opener, so
    /// the bracket lines up with the line that opened the block. Found by
    /// walking back counting brackets of the same kind; strings and
    /// comments aren't recognised, so an unmatched one in a string can
    /// throw it, and then the line keeps its indent.
    fn dedentForCloser(self: *Editor, c: u8) !void {
        const line = self.buf.lineAt(self.cursor);
        const ls = self.buf.lineStart(line);
        var i = ls;
        while (i < self.cursor) : (i += 1) if (!isBlank(self.buf.byteAt(i))) return;
        const open = pairOpener(c).?;
        var depth: usize = 0;
        var at = ls;
        const found = while (at > 0) {
            at -= 1;
            const b = self.buf.byteAt(at);
            if (b == c) {
                depth += 1;
            } else if (b == open) {
                if (depth == 0) break at;
                depth -= 1;
            }
        } else return;

        var indent: std.ArrayList(u8) = .empty;
        defer indent.deinit(self.alloc);
        try self.appendIndentOf(&indent, self.buf.lineAt(found));
        try self.deleteTracked(ls, self.cursor - ls);
        self.cursor = ls;
        try self.insertText(indent.items);
    }

    /// An opener typed over a select-mode selection: the pair goes round
    /// it, and the selection stays on the text inside.
    fn wrapSelection(self: *Editor, c: u8) !void {
        const span = self.selectionSpan() orelse {
            self.select_anchor = null;
            self.mode = .insert;
            return self.typeChar(c);
        };
        const anchor_low = self.select_anchor.? <= self.cursor;
        try self.mutBuf().insert(span.hi, &.{pairCloser(c).?});
        try self.mutBuf().insert(span.lo, &.{c});
        self.select_anchor = if (anchor_low) span.lo + 1 else span.hi + 1;
        self.moveTo(if (anchor_low) span.hi + 1 else span.lo + 1, true);
    }

    /// Deletes `[at, at + n)` keeping the auto-closed pairs current.
    fn deleteTracked(self: *Editor, at: usize, n: usize) !void {
        if (n == 0) return;
        const tracked = self.pairsCurrent();
        try self.mutBuf().delete(at, n);
        if (!tracked) return;
        var i: usize = 0;
        while (i < self.pair_closers.items.len) {
            const off = &self.pair_closers.items[i];
            if (off.* >= at + n) {
                off.* -= n;
            } else if (off.* >= at) {
                _ = self.pair_closers.orderedRemove(i);
                continue;
            }
            i += 1;
        }
        self.pair_edits = self.buf.edits;
    }

    /// Whether `pair_closers` still describes the text. An edit made by
    /// anything but the insert-mode paths above (a paste, an undo, a
    /// Lua command) leaves it behind, and then it is dropped here.
    fn pairsCurrent(self: *Editor) bool {
        if (self.pair_closers.items.len == 0) return false;
        if (self.pair_edits == self.buf.edits) return true;
        self.pair_closers.clearRetainingCapacity();
        return false;
    }

    fn isTrackedCloser(self: *Editor, off: usize) bool {
        if (!self.pairsCurrent()) return false;
        return std.mem.indexOfScalar(usize, self.pair_closers.items, off) != null;
    }

    fn trackCloser(self: *Editor, off: usize) !void {
        _ = self.pairsCurrent();
        try self.pair_closers.append(self.alloc, off);
        self.pair_edits = self.buf.edits;
    }

    fn untrackCloser(self: *Editor, off: usize) void {
        const i = std.mem.indexOfScalar(usize, self.pair_closers.items, off) orelse return;
        _ = self.pair_closers.orderedRemove(i);
    }

    // ── Folding (`fold.zig`) ────────────────────────────────────────────

    /// The lines the closed folds hide, sorted and disjoint. Rebuilt only
    /// when the text, the folds or the tab width changed since the last
    /// call. Empty if it can't be built: folds stop hiding anything
    /// rather than half-hiding it.
    pub fn hiddenLines(self: *Editor) []const fold.Range {
        const key: [3]u64 = .{ self.buf.edits, self.buf.folds_gen, self.tab_width };
        if (self.hidden_key) |k| {
            if (std.mem.eql(u64, &k, &key)) return self.hidden.items;
        }
        fold.hiddenRanges(self.alloc, self.buf, &self.buf.closed_folds, self.tab_width, &self.hidden) catch {
            self.hidden.clearRetainingCapacity();
        };
        self.hidden_key = key;
        return self.hidden.items;
    }

    /// Whether any fold is closed -- the cheap test the renderer makes
    /// before taking the folds into account at all.
    pub fn hasClosedFolds(self: *const Editor) bool {
        return self.buf.closed_folds.items.len > 0;
    }

    /// The last line of the closed fold `line` heads, or `line` itself:
    /// how far a linewise command reaches when it lands on `line`.
    pub fn rowLast(self: *const Editor, line: usize) usize {
        if (!fold.isClosed(self.buf.closed_folds.items, line)) return line;
        return fold.foldEnd(self.buf, line, self.tab_width) orelse line;
    }

    /// The last buffer line of the `n` on-screen lines below `line`,
    /// counting a closed fold as one -- the bottom of `{n+1}dd`.
    fn rowsDownLast(self: *Editor, line: usize, n: usize) usize {
        return self.rowLast(fold.visibleDown(self.hiddenLines(), line, n, self.buf.lineCount()));
    }

    /// `j` / Down by `n` on-screen lines, keeping the sticky column.
    fn lineDown(self: *Editor, n: usize, allow_eol: bool) usize {
        const line = fold.visibleDown(self.hiddenLines(), self.buf.lineAt(self.cursor), n, self.buf.lineCount());
        return motion.atColumn(self.buf, line, self.sticky_col, allow_eol);
    }

    /// `k` / Up by `n` on-screen lines.
    fn lineUp(self: *Editor, n: usize, allow_eol: bool) usize {
        const line = fold.visibleUp(self.hiddenLines(), self.buf.lineAt(self.cursor), n);
        return motion.atColumn(self.buf, line, self.sticky_col, allow_eol);
    }

    fn foldsChanged(self: *Editor) void {
        self.buf.folds_gen += 1;
    }

    /// Opens whatever closed folds hide the cursor's line -- a search
    /// match, a `gd` target, an undo or a `:123` inside one shows it.
    /// The host calls this before each frame; the editor's own up/down
    /// motions step over folds and never land inside one.
    pub fn revealCursor(self: *Editor) void {
        if (!self.hasClosedFolds()) return;
        const line = self.buf.lineAt(self.cursor);
        while (fold.rangeOf(self.hiddenLines(), line)) |r| {
            if (!fold.removeClosed(&self.buf.closed_folds, r.first - 1)) return;
            self.foldsChanged();
        }
    }

    /// `zc` / Ctrl+Shift+[: closes the innermost open fold the cursor is
    /// in. On a closed fold already, that is the one around it, so
    /// repeating it folds outward. The cursor moves onto the fold's line.
    pub fn closeFold(self: *Editor) !void {
        const line = self.buf.lineAt(self.cursor);
        var start = fold.foldAt(self.buf, line, self.tab_width) orelse return;
        while (fold.isClosed(self.buf.closed_folds.items, start)) {
            start = fold.enclosingFold(self.buf, start, self.tab_width) orelse return;
        }
        try fold.addClosed(self.alloc, &self.buf.closed_folds, start);
        self.foldsChanged();
        if (start != line) self.moveTo(motion.atColumn(self.buf, start, self.sticky_col, false), false);
    }

    /// `zo` / Ctrl+Shift+]: opens the closed fold on the cursor's line.
    pub fn openFold(self: *Editor) void {
        const line = self.buf.lineAt(self.cursor);
        if (fold.removeClosed(&self.buf.closed_folds, line)) self.foldsChanged();
    }

    /// `za`: opens the fold on the cursor's line if it is closed, else
    /// closes the one the cursor is in.
    pub fn toggleFold(self: *Editor) !void {
        if (fold.isClosed(self.buf.closed_folds.items, self.buf.lineAt(self.cursor))) {
            self.openFold();
        } else try self.closeFold();
    }

    /// A click on `line`'s fold-column marker: open it if closed, close
    /// it if it can fold, nothing otherwise.
    pub fn toggleFoldAt(self: *Editor, line: usize) !void {
        if (fold.removeClosed(&self.buf.closed_folds, line)) {
            self.foldsChanged();
            return;
        }
        if (!fold.isFoldStart(self.buf, line, self.tab_width)) return;
        try fold.addClosed(self.alloc, &self.buf.closed_folds, line);
        self.foldsChanged();
        // A caret inside the fold just closed comes out onto its line.
        const cur = self.buf.lineAt(self.cursor);
        if (cur > line and cur <= self.rowLast(line)) {
            self.moveTo(motion.atColumn(self.buf, line, self.sticky_col, false), false);
        }
    }

    /// `zM`: every fold closed, nested ones included, so opening an
    /// outer one shows the inner ones still folded.
    pub fn closeAllFolds(self: *Editor) !void {
        try fold.allStarts(self.alloc, self.buf, self.tab_width, &self.buf.closed_folds);
        self.foldsChanged();
        const line = self.buf.lineAt(self.cursor);
        const shown = fold.visibleAtOrAbove(self.hiddenLines(), line);
        if (shown != line) self.moveTo(motion.atColumn(self.buf, shown, self.sticky_col, false), false);
    }

    /// `zR`: every fold open.
    pub fn openAllFolds(self: *Editor) void {
        if (self.buf.closed_folds.items.len == 0) return;
        self.buf.closed_folds.clearRetainingCapacity();
        self.foldsChanged();
    }

    /// `zj` / `zk`: the next / previous on-screen line that starts a fold.
    fn jumpToFold(self: *Editor, forward: bool, n: usize) void {
        const hidden = self.hiddenLines();
        var line = self.buf.lineAt(self.cursor);
        var target: ?usize = null;
        var left = n;
        while (left > 0) {
            const next = if (forward)
                fold.visibleDown(hidden, line, 1, self.buf.lineCount())
            else
                fold.visibleUp(hidden, line, 1);
            if (next == line) break;
            line = next;
            if (fold.isFoldStart(self.buf, line, self.tab_width)) {
                target = line;
                left -= 1;
            }
        }
        if (target) |t| self.moveTo(motion.firstNonBlank(self.buf, self.buf.lineStart(t)), true);
    }

    /// The `z` commands: `za` `zo` `zc` `zR` `zM` `zj` `zk`.
    fn foldCommand(self: *Editor, c: u8) !void {
        const n = self.takeCount();
        switch (c) {
            'a' => try self.toggleFold(),
            'o' => self.openFold(),
            'c' => try self.closeFold(),
            'R' => self.openAllFolds(),
            'M' => try self.closeAllFolds(),
            'j' => self.jumpToFold(true, n),
            'k' => self.jumpToFold(false, n),
            else => {},
        }
    }

    // ── Visual mode & clipboard ────────────────────────────────────────

    /// The current visual selection as a byte range, or null when not in
    /// a visual mode. Charwise (`v`) is inclusive of the cursor cell, the
    /// way vim highlights it; linewise (`V`) covers whole lines including
    /// the trailing newline. `zoe/ui.zig` reads this to paint the
    /// highlight and to know what `y` / `d` act on.
    pub const SelSpan = struct { lo: usize, hi: usize, linewise: bool };

    pub fn selectionSpan(self: *const Editor) ?SelSpan {
        const a = self.select_anchor orelse return null;
        const lo = @min(a, self.cursor);
        const hi = @max(a, self.cursor);
        // A `/` started from visual mode keeps the selection and extends
        // it to the match as you type, so the prompt reports the mode it
        // will return to rather than `.search`.
        const m = if (self.mode == .search) self.search_return else self.mode;
        switch (m) {
            .visual => return .{
                .lo = @min(lo, self.buf.len()),
                .hi = motion.nextCodepoint(self.buf, hi),
                .linewise = false,
            },
            .select => {
                if (hi == lo) return null;
                return .{ .lo = lo, .hi = hi, .linewise = false };
            },
            .visual_line => {
                // A closed fold at the bottom end is selected whole.
                const first = self.buf.lineStart(self.buf.lineAt(lo));
                const text_end = self.buf.lineEnd(self.rowLast(self.buf.lineAt(hi)));
                return .{
                    .lo = first,
                    .hi = @min(text_end + 1, self.buf.len()),
                    .linewise = true,
                };
            },
            else => return null,
        }
    }

    /// `v` / `V` from normal mode: start a selection anchored at the
    /// cursor. `kind` is `.visual` or `.visual_line`.
    fn enterVisual(self: *Editor, kind: Mode) void {
        self.resetPending();
        self.mode = kind;
        self.select_anchor = self.cursor;
    }

    /// Back to normal mode, selection dropped. Also the target of
    /// `<esc>` in a visual mode.
    pub fn exitVisual(self: *Editor) void {
        if (self.select_anchor) |a| {
            if (self.mode == .visual or self.mode == .visual_line) {
                self.last_visual = .{ .anchor = a, .cursor = self.cursor, .mode = self.mode };
            }
        }
        self.resetPending();
        // A select-mode selection came from insert mode and goes back there.
        self.mode = if (self.mode == .select) .insert else .normal;
        self.select_anchor = null;
    }

    /// Puts the cursor at byte offset `byte`, clamped onto a legal
    /// normal-mode position -- a mouse press with no drag yet.
    pub fn moveCursorTo(self: *Editor, byte: usize) void {
        self.moveTo(motion.clampNormal(self.buf, byte), true);
    }

    /// A charwise visual selection between two byte offsets -- a mouse
    /// drag. Both ends are clamped onto legal positions.
    pub fn setVisualSelection(self: *Editor, anchor: usize, cursor: usize) void {
        self.mode = .visual;
        self.select_anchor = motion.clampNormal(self.buf, anchor);
        self.moveTo(motion.clampNormal(self.buf, cursor), true);
    }

    /// `setVisualSelection` in `V` mode: whole lines from `anchor`'s to
    /// `cursor`'s -- a triple-click, and the drag that follows one.
    pub fn setVisualLineSelection(self: *Editor, anchor: usize, cursor: usize) void {
        self.setVisualSelection(anchor, cursor);
        self.mode = .visual_line;
    }

    /// One visual-mode command character (dispatched off `feedText` like
    /// normal mode). Motions move the cursor end; `y` / `d` / `x` / `c` /
    /// `p` act on the selection and leave visual mode.
    fn visualChar(self: *Editor, s: []const u8) !Outcome {
        self.buf.undoCheckpoint(self.cursor);
        self.undo_join_next = false;

        if (s.len != 1) {
            self.resetPending();
            return .none;
        }
        const c = s[0];

        if (self.prefix) |p| {
            self.prefix = null;
            return self.prefixedCommand(p, c);
        }
        if (c >= '1' and c <= '9' or (c == '0' and self.count > 0)) {
            self.count = self.count * 10 + (c - '0');
            return .none;
        }

        // `g` is a prefix -- leave any count pending for the char that
        // completes it (`3gg`), the same as `command` does.
        if (c == 'g') {
            self.prefix = 'g';
            return .none;
        }

        const had_count = self.count != 0;
        const n = self.takeCount();
        if (self.applyMotion(c, n, had_count)) return .none;

        switch (c) {
            // Leave the submode, or switch between charwise and linewise.
            'v' => if (self.mode == .visual) self.exitVisual() else {
                self.mode = .visual;
            },
            'V' => if (self.mode == .visual_line) self.exitVisual() else {
                self.mode = .visual_line;
            },
            // Move the cursor to the other end of the selection.
            'o' => if (self.select_anchor) |a| {
                self.select_anchor = self.cursor;
                self.moveTo(a, true);
            },
            // Yank / delete / change the selection, then leave visual mode.
            'y' => return self.visualOperate(.yank),
            'd', 'x' => return self.visualOperate(.delete),
            'c', 's' => return self.visualOperate(.change),
            // Shift every line the selection touches, `n` levels, and
            // stay in visual mode -- see `visualShift`.
            '>', '<' => try self.visualShift(c == '>', n),
            // Search from a selection extends it: the anchor stays put
            // and the match becomes the moving end.
            '/' => self.startSearch(.forward),
            '?' => self.startSearch(.backward),
            'n' => self.repeatSearch(self.search_dir, n),
            'N' => self.repeatSearch(self.search_dir.flipped(), n),
            '*' => try self.searchWord(.forward, n),
            '#' => try self.searchWord(.backward, n),
            // Replace the selection with the clipboard: drop the selected
            // text (without touching the clipboard) and let the host
            // splice its contents in at the gap.
            'p', 'P' => {
                const span = self.selectionSpan() orelse {
                    self.exitVisual();
                    return .none;
                };
                try self.removeSpan(span);
                self.exitVisual();
                // The host fetches the clipboard and calls `putText`;
                // hold the undo group open across that round trip so the
                // replacement is one step.
                self.undo_join_next = true;
                return Outcome{ .paste = .{ .after = false } };
            },
            // `:` from visual mode starts the line with the selection's
            // range, so `:s` acts on the selected lines.
            ':' => {
                self.exitVisual();
                self.startCommandLine();
                try self.cmdline.setText(self.alloc, "'<,'>");
            },
            else => {},
        }
        return .none;
    }

    const VisualOp = enum { yank, delete, change };

    /// Shared tail of visual `y` / `d` / `c`: stash the selection, act on
    /// it, and leave visual mode. Marks the yank pending so `feedText`
    /// emits one `set_clipboard` once the input is fully processed.
    fn visualOperate(self: *Editor, op: VisualOp) !Outcome {
        const span = self.selectionSpan() orelse {
            self.exitVisual();
            return .none;
        };
        try self.stashYankRange(span.lo, span.hi, span.linewise);
        switch (op) {
            .yank => {
                self.exitVisual();
                self.moveTo(motion.clampNormal(self.buf, span.lo), true);
            },
            .delete => {
                try self.removeSpan(span);
                self.exitVisual();
            },
            .change => {
                try self.removeSpan(span);
                self.select_anchor = null;
                self.mode = .insert;
            },
        }
        self.yank_pending = true;
        return .none;
    }

    /// Deletes a selection span, landing the cursor at a legal position
    /// at its start. Does *not* fill `self.yank` -- the caller decides
    /// whether the removed text should reach the clipboard.
    fn removeSpan(self: *Editor, span: SelSpan) !void {
        if (span.hi <= span.lo) return;
        try self.mutBuf().delete(span.lo, span.hi - span.lo);
        // Select mode returns to insert, where the caret may sit past the
        // line's last character.
        self.cursor = if (self.mode == .select) span.lo else motion.clampNormal(self.buf, span.lo);
        self.syncSticky();
    }

    /// Drops the visual selection's text without touching the clipboard
    /// and returns to normal mode -- the host calls this before splicing
    /// in a `paste` notification (Ctrl+Shift+V over a selection). A no-op
    /// outside visual mode.
    pub fn dropSelection(self: *Editor) !void {
        if (self.selectionSpan()) |span| {
            self.buf.undoCheckpoint(self.cursor);
            try self.removeSpan(span);
            // Its only caller pastes over the gap next, so the group
            // stays open and the pair is one `u`. `putText` closes it.
            self.undo_join_next = true;
        }
        self.exitVisual();
    }

    /// Inserts clipboard `text` at the cursor the way `p` / `P` do.
    /// `after` is `p` (below the line / after the cursor) vs `P` (above /
    /// at the cursor). Text ending in a newline is pasted linewise --
    /// whole lines above or below the current one, like vim's linewise
    /// register; anything else is spliced in charwise. Called by the host
    /// once it has fetched the clipboard for an `Outcome.paste`.
    pub fn putText(self: *Editor, text: []const u8, after: bool) !void {
        if (text.len == 0) return;
        // A visual-mode `p` already removed the selection and asked for
        // its group to be held open (`undo_join_next`), so the splice
        // joins it and one `u` puts the original text back. Every other
        // paste -- `p` from normal mode, the Ctrl+Shift+P chord, a
        // bracketed paste -- is a step of its own.
        if (self.undo_join_next) {
            self.undo_join_next = false;
        } else {
            self.buf.undoCheckpoint(self.cursor);
        }
        defer self.buf.closeUndoGroup();

        // Over a select-mode selection a paste is typing: it replaces the
        // selection and leaves the caret after it, in insert mode.
        if (self.mode == .select) {
            try self.dropSelectSpan();
            try self.insertText(text);
            return;
        }

        const linewise = text[text.len - 1] == '\n';
        if (linewise) {
            const line = self.buf.lineAt(self.cursor);
            const at = if (after) blk: {
                if (line + 1 < self.buf.lineCount()) break :blk self.buf.lineStart(line + 1);
                // Pasting below the last line: it has no trailing newline
                // to insert after, so add one first.
                try self.mutBuf().insert(self.buf.len(), "\n");
                break :blk self.buf.len();
            } else self.buf.lineStart(line);
            try self.mutBuf().insert(at, text);
            self.moveTo(motion.firstNonBlank(self.buf, at), true);
        } else {
            const at = if (after) motion.right(self.buf, self.cursor, 1, true) else self.cursor;
            try self.mutBuf().insert(at, text);
            // vim leaves the cursor on the last pasted character.
            self.moveTo(motion.clampNormal(self.buf, at + text.len - 1), true);
        }
    }

    /// Ctrl+Shift+C / the host's `copy_request`: put the visual selection
    /// on the clipboard, or -- with no selection -- the current line
    /// (linewise, like `yy`). Leaves visual mode; the cursor stays put.
    pub fn clipboardCopy(self: *Editor) !Outcome {
        if (self.selectionSpan()) |span| {
            try self.stashYankRange(span.lo, span.hi, span.linewise);
            // A select-mode selection stays up, the way a copy leaves it
            // in any other editor; vim's visual `y` is what ends one.
            if (self.mode != .select) self.exitVisual();
        } else {
            const line = self.buf.lineAt(self.cursor);
            try self.stashYankRange(self.buf.lineStart(line), self.buf.lineEnd(line), true);
        }
        return self.clipboardYankOutcome();
    }

    /// Ctrl+Shift+X: like `clipboardCopy`, but also remove what it
    /// copied -- the visual selection, or the current line.
    pub fn clipboardCut(self: *Editor) !Outcome {
        // Called straight from `ui.zig` (the Ctrl+Shift+X chord), so it
        // opens and closes its own undo step rather than riding one a
        // `feed*` call set up.
        self.buf.undoCheckpoint(self.cursor);
        defer self.buf.closeUndoGroup();
        if (self.selectionSpan()) |span| {
            try self.stashYankRange(span.lo, span.hi, span.linewise);
            try self.removeSpan(span);
            self.exitVisual();
        } else {
            const line = self.buf.lineAt(self.cursor);
            try self.deleteLines(line, line);
        }
        return self.clipboardYankOutcome();
    }

    // ── Search ──────────────────────────────────────────────────────────
    //
    // `/` and `?` open a prompt that is the same `LineEdit` the `:` line
    // is, but every keystroke re-runs the search **from where the cursor
    // was when the prompt opened** rather than from where the last
    // preview landed. That is what makes `incsearch` stable: deleting a
    // character has to walk the preview backwards, and it can only do
    // that if the origin never moved.
    //
    // Matching itself is `search.zig` -- literal text, smartcase. The
    // state here is vim's search register (`search_pat`), the direction
    // `n` repeats, and whether the highlight is showing.

    /// `/` and `?`. Remembers where the cursor was and which mode to
    /// return to, so Escape can undo the whole preview.
    fn startSearch(self: *Editor, dir: SearchDir) void {
        self.search_return = self.mode;
        self.search_origin = self.cursor;
        self.search_dir = dir;
        self.search_failed = false;
        self.search_match = null;
        self.mode = .search;
        self.cmdline.clear();
        if (self.search_history) |h| h.endBrowse();
    }

    const SearchExit = enum {
        /// Escape: put the cursor back where the prompt found it.
        restore,
        /// Enter: the preview is the answer, leave the cursor on it.
        keep,
    };

    fn leaveSearch(self: *Editor, how: SearchExit) void {
        self.mode = self.search_return;
        self.cmdline.clear();
        self.search_failed = false;
        if (how == .restore) {
            self.moveTo(self.search_origin, true);
            self.search_match = null;
        }
    }

    /// Re-runs the search for whatever is on the prompt, moving the
    /// cursor onto the match. Called on every edit of the `/` line.
    fn incrementalSearch(self: *Editor) void {
        const pat = self.cmdline.text();
        if (pat.len == 0) {
            self.moveTo(self.search_origin, true);
            self.search_match = null;
            self.search_failed = false;
            return;
        }
        // A typed pattern is never whole-word -- that is `*`'s doing --
        // so the options come from the pattern alone.
        const opts = search.optsFor(pat, false);
        const hit = self.findFrom(pat, opts, self.search_origin, self.search_dir, 1);
        if (hit) |h| {
            self.search_failed = false;
            self.search_match = h.at;
            self.moveTo(h.at, true);
        } else {
            self.search_failed = true;
            self.search_match = null;
            self.moveTo(self.search_origin, true);
        }
    }

    /// Enter on the `/` line: adopt the pattern as the one `n` repeats,
    /// turn the highlight on, and stay on the match. An empty line
    /// repeats the previous pattern, the way a bare `/` does in vim.
    fn commitSearch(self: *Editor) !void {
        const typed = self.cmdline.text();
        if (self.search_history) |h| try h.record(typed);
        if (typed.len > 0) {
            self.search_pat.clearRetainingCapacity();
            try self.search_pat.appendSlice(self.alloc, typed);
            self.search_word = false;
            self.search_exact = false;
        }
        const dir = self.search_dir;
        const origin = self.search_origin;
        self.leaveSearch(.keep);

        if (self.search_pat.items.len == 0) {
            self.setStatus("E35: No previous regular expression", .{});
            return;
        }
        self.search_hl = true;
        // From the origin, not from the preview: the preview already sits
        // on the first match, and searching on from it would skip one.
        self.moveTo(origin, true);
        self.jump(dir, 1);
    }

    /// `n` / `N`: the stored pattern again, `count` matches on.
    fn repeatSearch(self: *Editor, dir: SearchDir, count: usize) void {
        if (self.search_pat.items.len == 0) {
            self.setStatus("E35: No previous regular expression", .{});
            return;
        }
        self.search_hl = true;
        self.jump(dir, count);
    }

    /// `*` / `#`: search for the word under the cursor, whole-word, from
    /// here. vim leaves the cursor on the *next* such word, which is what
    /// the jump below does since it never matches at the cursor itself.
    fn searchWord(self: *Editor, dir: SearchDir, count: usize) !void {
        const word = search.wordAt(self.buf, self.cursor) orelse {
            self.setStatus("E348: No string under cursor", .{});
            return;
        };
        const text = try self.buf.read(self.alloc, word.lo, word.hi);
        defer self.alloc.free(text);

        self.search_pat.clearRetainingCapacity();
        try self.search_pat.appendSlice(self.alloc, text);
        self.search_word = true;
        self.search_exact = false;
        self.search_hl = true;
        // From the start of the word, so `*` on the middle of one doesn't
        // find the same occurrence it is standing on.
        self.moveTo(word.lo, true);
        self.jump(dir, count);
    }

    /// Moves to the `count`th match of the stored pattern in `dir`,
    /// reporting a wrap or a miss the way vim does. Also records the
    /// direction, so a later `n` repeats *this*.
    fn jump(self: *Editor, dir: SearchDir, count: usize) void {
        self.search_dir = dir;
        const pat = self.search_pat.items;
        const opts = self.searchOpts();
        const hit = self.findFrom(pat, opts, self.cursor, dir, count) orelse {
            self.search_match = null;
            self.setStatus("E486: Pattern not found: {s}", .{pat});
            return;
        };
        self.search_match = hit.at;
        self.moveTo(hit.at, true);
        if (hit.wrapped) {
            // vim's own wording, and its own two messages -- `setStatus`
            // wants a comptime format, so they can't be one expression.
            if (dir == .forward)
                self.setStatus("search hit BOTTOM, continuing at TOP", .{})
            else
                self.setStatus("search hit TOP, continuing at BOTTOM", .{});
        }
    }

    /// `count` steps of `search.forward` / `search.backward` from `from`.
    /// Wrapping is on, so only a pattern that appears nowhere misses.
    fn findFrom(
        self: *const Editor,
        pat: []const u8,
        opts: search.Opts,
        from: usize,
        dir: SearchDir,
        count: usize,
    ) ?search.Hit {
        var at = from;
        var wrapped = false;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const step = switch (dir) {
                .forward => search.forward(self.buf, pat, opts, at, true),
                .backward => search.backward(self.buf, pat, opts, at, true),
            } orelse return null;
            at = step.at;
            wrapped = wrapped or step.wrapped;
        }
        return .{ .at = at, .wrapped = wrapped };
    }

    /// How the stored pattern is compared -- smartcase, plus whole-word
    /// when `*` / `#` set it. `ui.zig` needs this to paint the same
    /// matches the cursor jumps between.
    pub fn searchOpts(self: *const Editor) search.Opts {
        var o = search.optsFor(self.search_pat.items, self.search_word);
        if (self.search_exact) o.ignore_case = false;
        return o;
    }

    /// The pattern `ui.zig` should highlight, or null when there is
    /// nothing to show: no search yet, or `:noh` since the last one.
    /// While the prompt or the find widget is open it is the half-typed
    /// line, so the highlight grows as you type.
    pub fn highlightPattern(self: *const Editor) ?[]const u8 {
        if (self.mode == .search or self.mode == .find) {
            const typed = self.cmdline.text();
            return if (typed.len == 0) null else typed;
        }
        if (!self.search_hl or self.search_pat.items.len == 0) return null;
        return self.search_pat.items;
    }

    /// `searchOpts` for whatever `highlightPattern` returned -- the
    /// half-typed `/` line is never whole-word; the find widget's
    /// toggles say for its own.
    pub fn highlightOpts(self: *const Editor) search.Opts {
        if (self.mode == .search) return search.optsFor(self.cmdline.text(), false);
        if (self.mode == .find) return self.findOpts();
        return self.searchOpts();
    }

    /// Where matches may be highlighted: the find widget's selection
    /// while Alt+L is on, else anywhere (null).
    pub fn highlightScope(self: *const Editor) ?Span {
        if (self.mode != .find) return null;
        if (!self.find_in_selection) return null;
        return self.find_scope;
    }

    /// The character the `/` prompt is drawn with, for the status line.
    pub fn searchPrompt(self: *const Editor) u8 {
        return if (self.search_dir == .forward) '/' else '?';
    }

    // ── Go to line ──────────────────────────────────────────────────────
    //
    // Ctrl+G's prompt. Like the `/` line it previews on every keystroke
    // from where it opened, so Escape (or emptying it) puts the cursor
    // back, and Enter leaves it where the preview is.

    /// The prompt's label, drawn before what is typed.
    pub const goto_prompt = "Go to line: ";

    fn startGotoLine(self: *Editor) void {
        self.resetPending();
        self.goto_return = self.mode;
        self.goto_origin = self.cursor;
        self.goto_failed = false;
        self.mode = .goto_line;
        self.cmdline.clear();
    }

    fn leaveGotoLine(self: *Editor, how: SearchExit) void {
        self.mode = self.goto_return;
        self.cmdline.clear();
        self.goto_failed = false;
        if (how == .restore) self.moveTo(self.goto_origin, true);
    }

    /// Enter: the preview stands. Something unparsable leaves the cursor
    /// where the prompt found it and says why.
    fn commitGotoLine(self: *Editor) void {
        const typed = self.cmdline.text();
        if (typed.len > 0 and parseGotoLine(typed) == null) {
            self.setStatus("E: not a line number: {s}", .{typed});
            self.leaveGotoLine(.restore);
            return;
        }
        self.leaveGotoLine(.keep);
    }

    /// Moves the cursor to what the prompt says, or back to where it
    /// opened while it says nothing usable.
    fn previewGotoLine(self: *Editor) void {
        const typed = self.cmdline.text();
        const target = parseGotoLine(typed) orelse {
            self.goto_failed = typed.len > 0;
            self.moveTo(self.goto_origin, true);
            return;
        };
        self.goto_failed = false;
        self.moveTo(self.gotoTarget(target), true);
    }

    /// The byte offset for a parsed `N` / `N:col`, clamped into the
    /// buffer: a bare line lands on its first non-blank, the way `:N`
    /// does; a column is the one the statusline shows, from 1. The mode
    /// the prompt returns to decides whether the line's end is a place
    /// to stand.
    fn gotoTarget(self: *const Editor, t: GotoLine) usize {
        const line = @min(t.line -| 1, self.buf.lineCount() - 1);
        const col = t.col orelse return motion.gotoLine(self.buf, line);
        const allow_eol = self.goto_return == .insert or self.goto_return == .select;
        return motion.atColumn(self.buf, line, col -| 1, allow_eol);
    }

    // ── Command line ────────────────────────────────────────────────────

    /// `:` -- an empty command line, and a fresh start for Up's filter.
    fn startCommandLine(self: *Editor) void {
        self.mode = .command;
        self.cmdline.clear();
        if (self.cmd_history) |h| h.endBrowse();
    }

    /// The `:` line put up holding `text`, the caret at its end, for the
    /// command palette: whatever mode the editor was in is left first,
    /// the way Escape leaves it.
    pub fn openCommandLine(self: *Editor, text: []const u8) !void {
        if (self.mode != .normal) self.escape();
        self.resetPending();
        self.settleUndo();
        self.startCommandLine();
        try self.cmdline.setText(self.alloc, text);
    }

    /// `openCommandLine`, then run, as if Enter followed.
    pub fn runCommandLine(self: *Editor, text: []const u8) !Outcome {
        try self.openCommandLine(text);
        return self.runCommand();
    }

    /// Up and Down on the `:` or `/` line: walk `hist` and put the entry
    /// on the line. Returns whether the key was one of the two (true even
    /// when there was nothing further to go to, so the line's own
    /// handling never sees them). Up/Down with a modifier, or with no
    /// history at all, are left to the line.
    fn browseHistory(self: *Editor, hist: ?*cmdhistory.History, key: glyphwire.Key, mods: Mods) !bool {
        const h = hist orelse return false;
        if (mods.ctrl or mods.alt or mods.shift or mods.super) return false;
        const entry = if (key == .up)
            try h.older(self.cmdline.text())
        else if (key == .down)
            h.newer()
        else
            return false;
        if (entry) |e| try self.cmdline.setText(self.alloc, e);
        return true;
    }

    /// Runs whatever is on the `:` line and returns to normal mode.
    /// Everything that touches the filesystem leaves as an `Outcome` for
    /// the host to carry out.
    fn runCommand(self: *Editor) !Outcome {
        self.mode = .normal;
        const line = std.mem.trim(u8, self.cmdline.text(), " \t");
        defer self.cmdline.clear();
        if (line.len == 0) return .none;
        // Recorded before it runs, so a command that fails (a typo, a
        // `:w` to a bad path) is still there to fix with Up -- vim does
        // the same.
        if (self.cmd_history) |h| try h.record(line);

        // A line range in front of `:s` (`:%s`, `:'<,'>s`, `:5,$s`), or
        // standing alone as a jump to its last line (`:'<,'>`). A range
        // in front of anything else is left to the forms below, which
        // read `:42` and `:+3` their own way.
        const parsed = substitute.parseRange(line, self.rangeContext());
        const sub_arg = substitute.commandArg(parsed.rest);
        if (sub_arg != null or (parsed.explicit and parsed.rest.len == 0)) {
            if (parsed.err) |e| {
                switch (e) {
                    .invalid_range => self.setStatus("E16: Invalid range", .{}),
                    .mark_not_set => self.setStatus("E20: Mark not set", .{}),
                }
                return .none;
            }
            if (sub_arg) |arg| {
                try self.substituteCommand(parsed.range, arg);
            } else {
                self.moveTo(motion.gotoLine(self.buf, parsed.range.?.last), true);
            }
            return .none;
        }

        // `:42` -- jump to a line.
        if (allDigits(line)) {
            const n = std.fmt.parseInt(usize, line, 10) catch return .none;
            self.moveTo(motion.gotoLine(self.buf, if (n == 0) 0 else n - 1), true);
            return .none;
        }

        // `:$`, `:.`, `:+N`, `:-N`, and `:{count}{motion}` (`:23k`) --
        // a line address or a normal-mode motion typed on the `:` line.
        if (self.commandLineJump(line)) return .none;

        const name_end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        const name = line[0..name_end];
        const arg = std.mem.trim(u8, line[name_end..], " \t");

        self.cmd_arg.clearRetainingCapacity();
        try self.cmd_arg.appendSlice(self.alloc, arg);
        const arg_opt: ?[]const u8 = if (self.cmd_arg.items.len == 0) null else self.cmd_arg.items;

        const eq = std.mem.eql;
        // `:noh` -- drop the search highlight, keeping the pattern so `n`
        // still works. vim spells it `:nohlsearch`; both are here because
        // nobody types the long one.
        if (eq(u8, name, "noh") or eq(u8, name, "nohl") or eq(u8, name, "nohlsearch")) {
            self.search_hl = false;
            self.search_match = null;
            return .none;
        }
        if (eq(u8, name, "cd") or eq(u8, name, "chdir")) return .{ .chdir = arg_opt };
        if (eq(u8, name, "pwd")) return .pwd;
        // The bare forms of these, and `:open` / `:saveas`, put up the
        // file dialog to pick what was left out.
        if (eq(u8, name, "addfolder")) {
            return if (arg_opt) |a| .{ .add_folder = a } else .{ .file_dialog = .{ .kind = .add_folder } };
        }
        if (eq(u8, name, "rmfolder")) return .{ .remove_folder = arg_opt };
        if (eq(u8, name, "wssave")) return .{ .ws_save = arg_opt };
        if (eq(u8, name, "wsopen") or eq(u8, name, "wsopen!")) {
            const force = name.len == "wsopen!".len;
            return if (arg_opt) |a| .{ .ws_open = .{ .path = a, .force = force } } else .{ .file_dialog = .{ .kind = .open_workspace, .force = force } };
        }
        // `:open <path>` is `:e <path>`; bare, it asks which.
        if (eq(u8, name, "open") or eq(u8, name, "o")) {
            return if (arg_opt) |a| .{ .edit = a } else .{ .file_dialog = .{ .kind = .open_file } };
        }
        // `:saveas <path>` is `:w <path>`; bare, it asks where.
        if (eq(u8, name, "saveas") or eq(u8, name, "sav")) {
            return if (arg_opt) |a| .{ .write = .{ .path = a, .force = false } } else .{ .file_dialog = .{ .kind = .save_as } };
        }
        if (eq(u8, name, "set")) {
            // The one option that is the host's: which language the
            // buffer is in. Empty after the `=` goes back to auto.
            if (setSyntaxValue(arg_opt)) |val| return .{ .set_syntax = if (val.len == 0) null else val };
            self.applySet(arg_opt);
            return .none;
        }
        // `:syntax` alone is the picker, `:syntax <name>` sets it, and
        // `:setsyntax` is the same set with a bare form for auto.
        if (eq(u8, name, "syntax") or eq(u8, name, "syn")) {
            return if (arg_opt) |a| .{ .set_syntax = a } else .syntax_picker;
        }
        if (eq(u8, name, "setsyntax")) return .{ .set_syntax = arg_opt };
        // A read-only buffer is only written with the `!` form -- vim's
        // E45 -- and then only if the file itself is writable. A `:w
        // <other name>` is a copy, not a change to this file, and is let
        // through.
        if (eq(u8, name, "w") or eq(u8, name, "write")) {
            if (arg_opt == null and self.refuseReadOnlyWrite()) return .none;
            return .{ .write = .{ .path = arg_opt, .force = false } };
        }
        if (eq(u8, name, "w!") or eq(u8, name, "write!")) return .{ .write = .{ .path = arg_opt, .force = true } };
        // The all-buffer forms. Only the UI sees every buffer, so these
        // just name what was asked; the E37 / E45 checks are its.
        if (eq(u8, name, "wa") or eq(u8, name, "wall")) return .write_all;
        if (eq(u8, name, "qa") or eq(u8, name, "qall") or eq(u8, name, "quitall"))
            return .{ .quit_all = .{ .force = false } };
        if (eq(u8, name, "qa!") or eq(u8, name, "qall!") or eq(u8, name, "quitall!"))
            return .{ .quit_all = .{ .force = true } };
        if (eq(u8, name, "wqa") or eq(u8, name, "wqall") or eq(u8, name, "xa") or eq(u8, name, "xall"))
            return .write_quit_all;
        if (eq(u8, name, "grep") or eq(u8, name, "gr")) return .{ .grep = arg_opt };
        // `:view <path>` is `:e <path>` opening the file read-only; a
        // bare `:view` makes this buffer read-only.
        if (eq(u8, name, "view") or eq(u8, name, "vie")) {
            if (arg_opt == null) {
                self.buf.format.read_only = true;
                self.setStatus("read-only", .{});
                return .none;
            }
            return .{ .view = arg_opt.? };
        }
        if (eq(u8, name, "e") or eq(u8, name, "edit")) {
            // A *bare* `:e` re-reads this buffer from disk and throws
            // away unsaved changes, so it needs the same guard `:q` has.
            // `:e <path>` opens another buffer in another tab and
            // abandons nothing.
            if (arg_opt == null and self.buf.dirty) {
                self.setStatus("E37: No write since last change (add ! to override)", .{});
                return .none;
            }
            return .{ .edit = arg_opt };
        }
        if (eq(u8, name, "e!") or eq(u8, name, "edit!")) return .{ .edit = arg_opt };
        if (eq(u8, name, "bn") or eq(u8, name, "bnext")) return .{ .buffer_step = .{ .forward = true } };
        if (eq(u8, name, "bp") or eq(u8, name, "bprev") or eq(u8, name, "bprevious"))
            return .{ .buffer_step = .{ .forward = false } };
        if (eq(u8, name, "ene") or eq(u8, name, "enew")) return .buffer_new;
        if (eq(u8, name, "bd!") or eq(u8, name, "bdelete!")) return .{ .buffer_close = .{ .force = true } };
        if (tabCloseCommand(name)) |tc| return .{ .tabs_close = tc };
        if (eq(u8, name, "bd") or eq(u8, name, "bdelete")) {
            if (self.buf.dirty) {
                self.setStatus("E37: No write since last change (add ! to override)", .{});
                return .none;
            }
            return .{ .buffer_close = .{ .force = false } };
        }
        if (eq(u8, name, "vs") or eq(u8, name, "vsp") or eq(u8, name, "vsplit"))
            return .{ .split = .{ .vertical = true, .path = arg_opt } };
        if (eq(u8, name, "sp") or eq(u8, name, "split"))
            return .{ .split = .{ .vertical = false, .path = arg_opt } };
        if (eq(u8, name, "clo") or eq(u8, name, "close")) return .close_group;
        if (eq(u8, name, "zoom")) return .zoom_group;
        // `:lsp` reports which language servers are attached; `:lsp restart`
        // brings back one that crashed. The editor core knows about neither,
        // so both are just relayed (see `Outcome.lsp_status`).
        if (eq(u8, name, "lsp")) return .{ .lsp_status = arg_opt };
        if (eq(u8, name, "diag") or eq(u8, name, "diagnostics")) return .diag_list;
        if (eq(u8, name, "extensions")) return .extensions_list;
        if (eq(u8, name, "themes")) return .theme_picker;
        if (eq(u8, name, "recover")) return .recover;
        if (eq(u8, name, "theme") or eq(u8, name, "colo") or eq(u8, name, "colorscheme")) return .{ .theme = arg_opt };
        if (eq(u8, name, "shell")) return .{ .shell_position = arg_opt };
        if (eq(u8, name, "wq") or eq(u8, name, "x")) {
            // Nothing to write in an untouched read-only buffer: it is a
            // plain `:q`.
            if (arg_opt == null and self.buf.format.read_only and !self.buf.dirty) return .{ .quit = .{ .force = false } };
            if (arg_opt == null and self.refuseReadOnlyWrite()) return .none;
            return .{ .write_quit = .{ .path = arg_opt, .force = false } };
        }
        if (eq(u8, name, "q!") or eq(u8, name, "quit!")) return .{ .quit = .{ .force = true } };
        if (eq(u8, name, "wq!") or eq(u8, name, "x!")) return .{ .write_quit = .{ .path = arg_opt, .force = true } };
        if (eq(u8, name, "q") or eq(u8, name, "quit")) {
            if (self.buf.dirty and !self.hot_exit) {
                self.setStatus("E37: No write since last change (add ! to override)", .{});
                return .none;
            }
            return .{ .quit = .{ .force = false } };
        }

        self.setStatus("E492: Not an editor command: {s}", .{name});
        return .none;
    }

    /// The value of a `:set syntax=<name>` argument (vim's `filetype=`
    /// and `ft=` too), possibly empty; null for any other option.
    fn setSyntaxValue(arg: ?[]const u8) ?[]const u8 {
        const a = arg orelse return null;
        const eq_at = std.mem.indexOfScalar(u8, a, '=') orelse return null;
        const opt = std.mem.trim(u8, a[0..eq_at], " \t");
        for ([_][]const u8{ "syntax", "filetype", "ft" }) |n| {
            if (std.mem.eql(u8, opt, n)) return std.mem.trim(u8, a[eq_at + 1 ..], " \t");
        }
        return null;
    }

    /// The options `:set` understands, all of them `name=value` with
    /// spaces around the `=` tolerated (`:set lineno = relative`):
    ///
    ///  - `lineno=off|absolute|relative` -- the line-number gutter
    ///  - `tabwidth=N`                   -- cells between tab stops
    ///  - `expandtab=on|off`             -- Tab inserts spaces
    ///  - `whitespace=on|off`            -- mark spaces and tabs
    ///  - `wrap=on|off`                  -- soft-wrap long lines (vim's
    ///                                      bare `wrap` / `nowrap` too)
    ///  - `autoindent=on|off`            -- indent new lines
    ///  - `autoclose=on|off`             -- close brackets and quotes
    ///  - `foldcolumn=on|off`            -- the fold markers' column
    ///
    /// An unknown option name or value leaves the setting as it was and
    /// reports the matching vim error. `zoe/ui.zig` pushes whatever
    /// changed to every open buffer, so `:set` reads as session-wide.
    ///
    /// `syntax=<name>` is the exception: it is this buffer's alone, and
    /// handed to `zoe/ui.zig` as `Outcome.set_syntax` (`setSyntaxValue`).
    fn applySet(self: *Editor, arg: ?[]const u8) void {
        const a = arg orelse {
            self.setStatus("E518: Unknown option: {s}", .{""});
            return;
        };
        // vim's own spelling of the one boolean people reach for most.
        const bare = std.mem.trim(u8, a, " \t");
        if (std.mem.eql(u8, bare, "wrap") or std.mem.eql(u8, bare, "nowrap")) {
            self.wrap = std.mem.eql(u8, bare, "wrap");
            return;
        }
        // The same for read-only, and a bare option name asking what
        // this buffer's file format is.
        if (std.mem.eql(u8, bare, "ro") or std.mem.eql(u8, bare, "readonly")) {
            self.buf.format.read_only = true;
            return;
        }
        if (std.mem.eql(u8, bare, "noro") or std.mem.eql(u8, bare, "noreadonly")) {
            self.buf.format.read_only = false;
            return;
        }
        if (std.mem.eql(u8, bare, "ff") or std.mem.eql(u8, bare, "fileformat")) {
            self.reportFormat();
            return;
        }
        const eq_at = std.mem.indexOfScalar(u8, a, '=') orelse {
            self.setStatus("E518: Unknown option: {s}", .{a});
            return;
        };
        const opt = std.mem.trim(u8, a[0..eq_at], " \t");
        const val = std.mem.trim(u8, a[eq_at + 1 ..], " \t");

        if (std.mem.eql(u8, opt, "lineno")) {
            self.line_numbers = if (std.mem.eql(u8, val, "off"))
                .off
            else if (std.mem.eql(u8, val, "absolute"))
                .absolute
            else if (std.mem.eql(u8, val, "relative"))
                .relative
            else {
                self.setStatus("E474: Invalid argument: lineno={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "tabwidth")) {
            const n = std.fmt.parseInt(usize, val, 10) catch 0;
            if (n < 1 or n > max_tab_width) {
                self.setStatus("E474: Invalid argument: tabwidth={s}", .{val});
                return;
            }
            self.tab_width = n;
            return;
        }
        if (std.mem.eql(u8, opt, "expandtab")) {
            self.expand_tab = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: expandtab={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "wrap")) {
            self.wrap = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: wrap={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "whitespace")) {
            self.show_whitespace = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: whitespace={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "autoindent")) {
            self.auto_indent = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: autoindent={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "autoclose")) {
            self.auto_close = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: autoclose={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "foldcolumn")) {
            self.fold_column = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: foldcolumn={s}", .{val});
                return;
            };
            return;
        }
        // The file-format options belong to this buffer's file, not the
        // session: they live on `Buffer.format` and are not pushed to the
        // other buffers.
        if (std.mem.eql(u8, opt, "ff") or std.mem.eql(u8, opt, "fileformat")) {
            const ending = fileformat.LineEnding.parse(val) orelse {
                self.setStatus("E474: Invalid argument: ff={s}", .{val});
                return;
            };
            self.buf.setLineEnding(ending);
            self.reportFormat();
            return;
        }
        if (std.mem.eql(u8, opt, "ro") or std.mem.eql(u8, opt, "readonly")) {
            self.buf.format.read_only = parseFlag(val) orelse {
                self.setStatus("E474: Invalid argument: readonly={s}", .{val});
                return;
            };
            return;
        }
        // `default` hands the choice back to the language's and the
        // global setting.
        if (std.mem.eql(u8, opt, "trim")) {
            self.buf.format.trim_trailing_whitespace = parseOverride(val) orelse {
                self.setStatus("E474: Invalid argument: trim={s}", .{val});
                return;
            };
            return;
        }
        if (std.mem.eql(u8, opt, "finalnewline") or std.mem.eql(u8, opt, "fixeol")) {
            self.buf.format.insert_final_newline = parseOverride(val) orelse {
                self.setStatus("E474: Invalid argument: finalnewline={s}", .{val});
                return;
            };
            return;
        }
        self.setStatus("E518: Unknown option: {s}", .{opt});
    }

    /// `on` / `off` as a per-buffer override, `default` as none. The
    /// outer null is a value that is none of those.
    fn parseOverride(val: []const u8) ??bool {
        if (std.mem.eql(u8, val, "default")) return @as(?bool, null);
        const f = parseFlag(val) orelse return null;
        return @as(?bool, f);
    }

    /// `fileformat=crlf` on the status line, `[RO]` after it when the
    /// buffer is read-only.
    fn reportFormat(self: *Editor) void {
        self.setStatus("fileformat={s}{s}", .{
            self.buf.format.line_ending.name(),
            if (self.buf.format.read_only) " [RO]" else "",
        });
    }

    /// The `:` forms that move the cursor rather than run a command:
    ///
    ///  - `$` / `.`            -- the last / current line
    ///  - `+N` / `-N`          -- N lines down / up (N defaults to 1)
    ///  - `{count}{motion}`    -- a normal-mode motion with a count, so
    ///                            `:23k` moves up 23 lines and `:10l`
    ///                            right 10 characters
    ///
    /// A leading digit is what distinguishes the motion form from a
    /// command, so `:w` / `:q` / `:e` still dispatch normally. Returns
    /// true when `line` was one of these and the cursor has been moved.
    fn commandLineJump(self: *Editor, line: []const u8) bool {
        if (line.len == 0) return false;

        if (std.mem.eql(u8, line, "$")) {
            self.moveTo(motion.gotoLine(self.buf, self.buf.lineCount() - 1), true);
            return true;
        }
        if (std.mem.eql(u8, line, ".")) {
            self.moveTo(motion.gotoLine(self.buf, self.buf.lineAt(self.cursor)), true);
            return true;
        }
        if (line[0] == '+' or line[0] == '-') {
            const digits = line[1..];
            const n: usize = if (digits.len == 0)
                1
            else
                std.fmt.parseInt(usize, digits, 10) catch return false;
            const here = self.buf.lineAt(self.cursor);
            const target = if (line[0] == '+') here + n else here -| n;
            self.moveTo(motion.gotoLine(self.buf, target), true);
            return true;
        }

        var i: usize = 0;
        while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        if (i == 0 or i == line.len) return false;
        const count = std.fmt.parseInt(usize, line[0..i], 10) catch return false;
        return self.commandLineMotion(line[i..], count);
    }

    /// Runs motion string `m` with `count`, the same motions `command`
    /// dispatches from a bare keystroke. Vertical motions keep the
    /// sticky column. Returns false for an unrecognized motion, so the
    /// caller can fall through to reporting an unknown command.
    fn commandLineMotion(self: *Editor, m: []const u8, count: usize) bool {
        const buf = self.buf;
        const c = self.cursor;
        const eq = std.mem.eql;
        if (eq(u8, m, "j")) {
            self.moveTo(self.lineDown(count, false), false);
        } else if (eq(u8, m, "k")) {
            self.moveTo(self.lineUp(count, false), false);
        } else if (eq(u8, m, "h")) {
            self.moveTo(motion.left(buf, c, count), true);
        } else if (eq(u8, m, "l")) {
            self.moveTo(motion.right(buf, c, count, false), true);
        } else if (eq(u8, m, "w")) {
            self.moveTo(motion.wordForward(buf, c, count, false), true);
        } else if (eq(u8, m, "W")) {
            self.moveTo(motion.wordForward(buf, c, count, true), true);
        } else if (eq(u8, m, "b")) {
            self.moveTo(motion.wordBackward(buf, c, count, false), true);
        } else if (eq(u8, m, "B")) {
            self.moveTo(motion.wordBackward(buf, c, count, true), true);
        } else if (eq(u8, m, "e")) {
            self.moveTo(motion.wordEnd(buf, c, count, false), true);
        } else if (eq(u8, m, "E")) {
            self.moveTo(motion.wordEnd(buf, c, count, true), true);
        } else if (eq(u8, m, "G") or eq(u8, m, "gg")) {
            self.moveTo(motion.gotoLine(buf, count -| 1), true);
        } else {
            return false;
        }
        return true;
    }

    // ── :s ──────────────────────────────────────────────────────────────

    /// What a `:` range's addresses mean right now: the cursor's line,
    /// the last line, and the last visual selection's lines for `'<` and
    /// `'>`. That selection's ends are clamped, since the text may have
    /// shrunk under them since.
    fn rangeContext(self: *const Editor) substitute.Context {
        const visual: ?substitute.LineRange = if (self.last_visual) |v| blk: {
            const end = self.buf.len();
            break :blk .{
                .first = self.buf.lineAt(@min(@min(v.anchor, v.cursor), end)),
                .last = self.buf.lineAt(@min(@max(v.anchor, v.cursor), end)),
            };
        } else null;
        return .{
            .current = self.buf.lineAt(self.cursor),
            .last = self.buf.lineCount() - 1,
            .visual = visual,
        };
    }

    /// `:[range]s/pat/rep/[flags]`, and a bare `:[range]s` repeating the
    /// last one. No range is the cursor's line. The whole command is one
    /// undo step, and the cursor ends on the last line it changed, as in
    /// vim. See `substitute.zig` for what the pattern and replacement
    /// mean.
    fn substituteCommand(self: *Editor, range: ?substitute.LineRange, arg: []const u8) !void {
        var cmd: substitute.Command = if (arg.len == 0) blk: {
            // A bare `:s` keeps the pattern and replacement but, as in
            // vim, not the flags.
            const last = self.last_sub orelse {
                self.setStatus("E35: No previous regular expression", .{});
                return;
            };
            break :blk .{
                .pat = try self.alloc.dupe(u8, last.pat),
                .rep = try self.alloc.dupe(u8, last.rep),
                .delim = last.delim,
            };
        } else substitute.parse(self.alloc, arg) catch |err| switch (err) {
            error.BadDelimiter => {
                self.setStatus("E146: Regular expressions can't be delimited by letters", .{});
                return;
            },
            error.TrailingCharacters => {
                self.setStatus("E488: Trailing characters: {s}", .{arg});
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        var cmd_owned = true;
        defer if (cmd_owned) cmd.deinit(self.alloc);

        // An empty pattern is the last search's, whole-word if that was
        // a `*`.
        var whole_word = false;
        if (cmd.pat.len == 0) {
            if (self.search_pat.items.len == 0) {
                self.setStatus("E35: No previous regular expression", .{});
                return;
            }
            self.alloc.free(cmd.pat);
            // Emptied first, so a failed dupe leaves `deinit` nothing
            // to free twice.
            cmd.pat = &.{};
            cmd.pat = try self.alloc.dupe(u8, self.search_pat.items);
            whole_word = self.search_word;
        }

        const r = range orelse blk: {
            const here = self.buf.lineAt(self.cursor);
            break :blk substitute.LineRange{ .first = here, .last = here };
        };
        const opts = cmd.opts(cmd.pat, whole_word);
        const matches = try substitute.collect(self.alloc, self.buf, cmd.pat, opts, r, cmd.global);
        defer self.alloc.free(matches);

        // The pattern is the one `n` repeats from now on, found or not,
        // as vim's `:s` leaves it in the search register.
        self.search_pat.clearRetainingCapacity();
        try self.search_pat.appendSlice(self.alloc, cmd.pat);
        self.search_word = whole_word;
        self.search_exact = cmd.case == .exact;
        self.search_hl = true;

        if (matches.len == 0) {
            self.setStatus("E486: Pattern not found: {s}", .{cmd.pat});
        } else {
            var lines: usize = 0;
            var prev_line: ?usize = null;
            for (matches) |m| {
                const l = self.buf.lineAt(m.at);
                if (prev_line != l) lines += 1;
                prev_line = l;
            }

            self.resetPending();
            self.buf.undoCheckpoint(self.cursor);
            const last_at = try self.replaceMatches(matches, .{ .template = .{ .rep = cmd.rep, .delim = cmd.delim } });
            self.search_match = null;
            self.moveTo(motion.gotoLine(self.buf, self.buf.lineAt(last_at)), true);
            self.setStatus("{d} substitution{s} on {d} line{s}", .{
                matches.len, if (matches.len == 1) "" else "s",
                lines,       if (lines == 1) "" else "s",
            });
        }

        if (self.last_sub) |*s| s.deinit(self.alloc);
        self.last_sub = cmd;
        cmd_owned = false;
    }

    /// What `replaceMatches` puts in place of each match.
    const Replacement = union(enum) {
        /// The same text every time -- the find widget's.
        literal: []const u8,
        /// A `:s` replacement, `&` and all (`substitute.expand`).
        template: struct { rep: []const u8, delim: u8 },
    };

    /// Replaces each of `matches` (in buffer order, non-overlapping) and
    /// returns where the last one's replacement now starts. They are
    /// applied bottom-up, so each match's offset is still good when its
    /// turn comes. The cursor, the selection anchor and the find
    /// widget's scope follow the text around them. Undo grouping is the
    /// caller's.
    fn replaceMatches(self: *Editor, matches: []const substitute.Match, with: Replacement) !usize {
        var piece: std.ArrayList(u8) = .empty;
        defer piece.deinit(self.alloc);
        // The total growth before the last match, to find where it ends
        // up once everything above it has changed too.
        var growth_before_last: i64 = 0;

        var i = matches.len;
        while (i > 0) {
            i -= 1;
            const m = matches[i];
            const text: []const u8 = switch (with) {
                .literal => |l| l,
                .template => |t| blk: {
                    piece.clearRetainingCapacity();
                    const matched = try self.buf.read(self.alloc, m.at, m.at + m.len);
                    defer self.alloc.free(matched);
                    try substitute.expand(self.alloc, &piece, t.rep, t.delim, matched);
                    break :blk piece.items;
                },
            };
            try self.mutBuf().delete(m.at, m.len);
            try self.mutBuf().insert(m.at, text);

            if (i + 1 < matches.len) growth_before_last += @as(i64, @intCast(text.len)) - @as(i64, @intCast(m.len));
            self.cursor = shiftPast(self.cursor, m.at, m.len, text.len);
            if (self.select_anchor) |a| self.select_anchor = shiftPast(a, m.at, m.len, text.len);
            if (self.find_scope) |*s| {
                s.lo = shiftPast(s.lo, m.at, m.len, text.len);
                // The scope's end grows with a replacement that ends on it.
                s.hi = if (s.hi >= m.at + m.len) s.hi - m.len + text.len else shiftPast(s.hi, m.at, m.len, text.len);
            }
        }
        const last = matches[matches.len - 1].at;
        return @intCast(@as(i64, @intCast(last)) + growth_before_last);
    }

    /// Where offset `off` lands once the `gone` bytes at `at` are
    /// replaced by `added`: after the span it moves by the difference,
    /// inside it to the span's start.
    fn shiftPast(off: usize, at: usize, gone: usize, added: usize) usize {
        if (off >= at + gone) return off - gone + added;
        if (off > at) return at;
        return off;
    }

    // ── Find widget ─────────────────────────────────────────────────────
    //
    // Ctrl+F / Ctrl+H. The find field is `cmdline`, and finding is the
    // `/` line's: incremental from where the widget opened, literal, the
    // same highlight. What differs is that it stays open -- Enter and
    // Shift+Enter step through the matches -- and that it can replace.
    // `zoe/ui.zig` draws it in a box over the buffer's top-right corner;
    // everything it shows comes from here (`findCount` for the "3 of 12").
    //
    // Closing it (Escape) leaves the cursor on the match and the pattern
    // as the one `n` / `N` repeat, with the widget's toggles.

    /// Ctrl+F (`replace` false) / Ctrl+H. Opened over a selection on
    /// one line, the selection is what to find; over a longer one it is
    /// where to find (Alt+L, on). Otherwise the field starts with the
    /// last search pattern. Either way the text starts out selected.
    fn openFind(self: *Editor, replace: bool) !void {
        if (self.mode == .find) {
            // Already open: the chord moves to its field.
            if (replace) {
                self.find_show_replace = true;
                self.find_field = .replace;
            } else {
                self.find_field = .find;
                self.find_fresh = !self.cmdline.isEmpty();
            }
            return;
        }

        var seed: ?[]u8 = null;
        defer if (seed) |s| self.alloc.free(s);
        self.find_scope = null;
        self.find_in_selection = false;
        var origin = self.cursor;
        if (self.selectionSpan()) |span| {
            const one_line = !span.linewise and self.buf.lineAt(span.lo) == self.buf.lineAt(span.hi -| 1);
            if (one_line) {
                seed = try self.buf.read(self.alloc, span.lo, span.hi);
                origin = span.lo;
            } else {
                self.find_scope = .{ .lo = span.lo, .hi = span.hi };
                self.find_in_selection = true;
            }
        }
        if (self.hasSelection()) self.exitVisual();

        self.search_return = self.mode;
        self.search_origin = origin;
        self.search_match = null;
        self.search_failed = false;
        self.mode = .find;
        self.find_field = if (replace) .replace else .find;
        self.find_show_replace = replace;
        self.find_swallow = null;
        try self.cmdline.setText(self.alloc, seed orelse self.search_pat.items);
        self.find_fresh = !self.cmdline.isEmpty();
        if (self.search_history) |h| h.endBrowse();
        self.findIncremental();
    }

    /// Escape: back to the mode the widget was opened from, on the
    /// current match, with the pattern kept for `n` and the highlight.
    fn leaveFind(self: *Editor) void {
        self.commitFind() catch {};
        self.mode = self.search_return;
        self.find_fresh = false;
        self.find_swallow = null;
        self.cmdline.clear();
        if (self.mode == .normal) self.moveTo(motion.clampNormal(self.buf, self.cursor), true);
    }

    /// The field as the stored search, so `n`, `N` and the highlight
    /// carry on from it once the widget closes. Recorded in the `/`
    /// history too: it is a search.
    fn commitFind(self: *Editor) !void {
        const pat = self.cmdline.text();
        if (pat.len == 0) return;
        if (self.search_history) |h| try h.record(pat);
        self.search_pat.clearRetainingCapacity();
        try self.search_pat.appendSlice(self.alloc, pat);
        self.search_word = self.find_word;
        self.search_exact = self.find_case;
        self.search_dir = .forward;
        self.search_hl = true;
    }

    /// How the find field is compared: smartcase, or exact with Alt+C;
    /// whole words with Alt+W.
    pub fn findOpts(self: *const Editor) search.Opts {
        var o = search.optsFor(self.cmdline.text(), self.find_word);
        if (self.find_case) o.ignore_case = false;
        return o;
    }

    /// Where the widget looks: the selection with Alt+L, else the buffer.
    fn findSpan(self: *const Editor) Span {
        const end = self.buf.len();
        if (self.find_in_selection) {
            if (self.find_scope) |s| return .{ .lo = @min(s.lo, end), .hi = @min(s.hi, end) };
        }
        return .{ .lo = 0, .hi = end };
    }

    /// The match nearest `from` in `dir` inside the widget's span,
    /// wrapping round it. `inclusive` lets a match starting at `from`
    /// count, which typing wants (the match under the cursor stays put)
    /// and Enter doesn't (it moves on).
    fn findNear(self: *const Editor, from: usize, dir: SearchDir, inclusive: bool) ?search.Hit {
        const pat = self.cmdline.text();
        if (pat.len == 0) return null;
        const opts = self.findOpts();
        const span = self.findSpan();
        if (span.hi < span.lo + pat.len) return null;
        // Matches must fit, so they can only start this far in.
        const starts_end = span.hi - pat.len + 1;
        const buf = self.buf;
        switch (dir) {
            .forward => {
                const start = std.math.clamp(if (inclusive) from else from + 1, span.lo, starts_end);
                if (search.firstIn(buf, pat, opts, start, starts_end)) |at| return .{ .at = at };
                if (search.firstIn(buf, pat, opts, span.lo, start)) |at| return .{ .at = at, .wrapped = true };
            },
            .backward => {
                const stop = std.math.clamp(if (inclusive) from + 1 else from, span.lo, starts_end);
                if (search.lastIn(buf, pat, opts, span.lo, stop)) |at| return .{ .at = at };
                if (search.lastIn(buf, pat, opts, stop, starts_end)) |at| return .{ .at = at, .wrapped = true };
            },
        }
        return null;
    }

    /// Re-runs the find from where the widget opened, after the field
    /// changed or a toggle flipped.
    fn findIncremental(self: *Editor) void {
        if (self.cmdline.isEmpty()) {
            self.search_match = null;
            self.search_failed = false;
            self.moveTo(self.search_origin, true);
            return;
        }
        if (self.findNear(self.search_origin, .forward, true)) |h| {
            self.search_failed = false;
            self.search_match = h.at;
            self.moveTo(h.at, true);
        } else {
            self.search_failed = true;
            self.search_match = null;
            self.moveTo(self.search_origin, true);
        }
    }

    /// Enter / Shift+Enter in the find field: the next or previous match.
    fn findStep(self: *Editor, dir: SearchDir) void {
        const from = self.search_match orelse self.cursor;
        const hit = self.findNear(from, dir, false) orelse {
            self.search_failed = !self.cmdline.isEmpty();
            return;
        };
        self.search_failed = false;
        self.search_match = hit.at;
        self.moveTo(hit.at, true);
        // The origin follows, so editing the field after stepping keeps
        // the match it is on rather than going back to where it began.
        self.search_origin = hit.at;
    }

    /// Enter in the replace field: the match the cursor is on becomes
    /// the replacement and the next match is found. Off a match it only
    /// finds one, so a first press shows what the next would replace,
    /// as VS Code does.
    fn findReplaceOne(self: *Editor) !void {
        const pat = self.cmdline.text();
        if (pat.len == 0) return;
        const span = self.findSpan();
        if (self.search_match) |at| {
            if (at >= span.lo and at + pat.len <= span.hi and search.matchAt(self.buf, pat, self.findOpts(), at)) {
                self.buf.undoCheckpoint(self.cursor);
                const rep = self.find_replace.text();
                _ = try self.replaceMatches(&.{.{ .at = at, .len = pat.len }}, .{ .literal = rep });
                // On from the end of the replacement, never inside it:
                // replacing `a` with `aa` must not find its own `a`.
                const after = at + rep.len;
                self.search_match = null;
                self.moveTo(after, true);
                if (self.findNear(after, .forward, true)) |h| {
                    self.search_match = h.at;
                    self.search_origin = h.at;
                    self.moveTo(h.at, true);
                } else {
                    self.search_failed = true;
                    self.search_origin = after;
                }
                return;
            }
        }
        self.findStep(.forward);
    }

    /// Ctrl+Alt+Enter: every match in the widget's span, as one undo
    /// step.
    fn findReplaceAll(self: *Editor) !void {
        const pat = self.cmdline.text();
        if (pat.len == 0) return;
        const span = self.findSpan();
        const matches = try substitute.collectSpan(self.alloc, self.buf, pat, self.findOpts(), span.lo, span.hi);
        defer self.alloc.free(matches);
        if (matches.len == 0) {
            self.setStatus("No results", .{});
            return;
        }
        self.buf.undoCheckpoint(self.cursor);
        _ = try self.replaceMatches(matches, .{ .literal = self.find_replace.text() });
        self.search_match = null;
        self.search_failed = true;
        self.search_origin = self.cursor;
        self.setStatus("Replaced {d} occurrence{s}", .{ matches.len, if (matches.len == 1) "" else "s" });
    }

    /// The current match's place among all of them in the span (1-based;
    /// 0 when the cursor isn't on one) and how many there are, counting
    /// no further than `cap`. What the widget's "3 of 12" shows.
    pub fn findCount(self: *const Editor, cap: usize) struct { index: usize, total: usize } {
        const pat = self.cmdline.text();
        if (pat.len == 0) return .{ .index = 0, .total = 0 };
        const opts = self.findOpts();
        const span = self.findSpan();
        if (span.hi < span.lo + pat.len) return .{ .index = 0, .total = 0 };
        const starts_end = span.hi - pat.len + 1;
        var total: usize = 0;
        var index: usize = 0;
        var from = span.lo;
        while (total < cap) {
            const at = search.firstIn(self.buf, pat, opts, from, starts_end) orelse break;
            total += 1;
            if (self.search_match == at) index = total;
            from = at + pat.len;
        }
        return .{ .index = index, .total = total };
    }

    /// Closes the find widget, as Escape does. A no-op when it isn't
    /// open -- for the host, which closes it on a click in the buffer.
    pub fn closeFind(self: *Editor) void {
        if (self.mode != .find) return;
        self.leaveFind();
        self.buf.closeUndoGroup();
    }

    /// One of the widget's controls, run the way its key would. The
    /// host calls this for a click on it (`zoe/findbar.zig`).
    pub fn findCommand(self: *Editor, cmd: FindCommand) !void {
        if (self.mode != .find) return;
        defer self.settleUndo();
        self.find_swallow = null;
        switch (cmd) {
            .focus_find => {
                self.find_field = .find;
                self.find_fresh = false;
            },
            .focus_replace => {
                self.find_field = .replace;
                self.find_fresh = false;
            },
            .toggle_case => {
                self.find_case = !self.find_case;
                self.findIncremental();
            },
            .toggle_word => {
                self.find_word = !self.find_word;
                self.findIncremental();
            },
            .toggle_selection => {
                if (self.find_scope == null) {
                    self.setStatus("No selection to find in", .{});
                    return;
                }
                self.find_in_selection = !self.find_in_selection;
                self.findIncremental();
            },
            .prev => self.findStep(.backward),
            .next => self.findStep(.forward),
            .close => self.leaveFind(),
            .replace_one => try self.findReplaceOne(),
            .replace_all => try self.findReplaceAll(),
        }
    }

    /// The field with the keyboard.
    pub fn findLine(self: *Editor) *@import("applib").LineEdit {
        return if (self.find_field == .find) &self.cmdline else &self.find_replace;
    }

    /// Typed text in the widget: into the field with the keyboard, over
    /// its prefilled text if that hasn't been touched yet.
    fn findText(self: *Editor, text: []const u8) !void {
        if (self.find_swallow) |c| {
            self.find_swallow = null;
            if (text.len == 1 and std.ascii.toLower(text[0]) == c) return;
        }
        const line = self.findLine();
        if (self.find_fresh and self.find_field == .find) line.clear();
        self.find_fresh = false;
        _ = try line.insert(self.alloc, text);
        if (self.find_field == .find) {
            if (self.search_history) |h| h.endBrowse();
            self.findIncremental();
        }
    }

    /// A named key in the widget. The fields' editing keys are
    /// `LineEdit`'s; these are the widget's own:
    ///
    ///  - Enter / Shift+Enter       next / previous match (find field),
    ///                              replace this one (replace field)
    ///  - Ctrl+Alt+Enter            replace all
    ///  - F3 / Shift+F3             next / previous, from either field
    ///  - Tab / Shift+Tab           the other field, with replace showing
    ///  - Alt+C / Alt+W / Alt+L     match case, whole word, in selection
    ///  - Up / Down                 the `/` history (find field)
    ///  - Ctrl+F / Ctrl+H           whatever `find` / `replace` are bound to
    fn findKey(self: *Editor, key: glyphwire.Key, mods: Mods) !void {
        self.find_swallow = null;

        if (self.lookupKey(key, mods)) |a| switch (a) {
            .find, .replace => return self.openFind(a == .replace),
            else => {},
        };

        if (mods.alt and !mods.ctrl and key.isLetter()) {
            const c = key.letter().?;
            const toggle: ?FindCommand = switch (c) {
                'c' => .toggle_case,
                'w' => .toggle_word,
                'l' => .toggle_selection,
                else => null,
            };
            if (toggle) |t| {
                try self.findCommand(t);
                self.find_swallow = c;
                return;
            }
        }

        if (key == .enter or key == .kp_enter) {
            if (mods.ctrl and mods.alt) return self.findReplaceAll();
            if (self.find_field == .replace and !mods.shift) return self.findReplaceOne();
            self.findStep(if (mods.shift) .backward else .forward);
            return;
        }
        if (key == .F3) {
            self.findStep(if (mods.shift) .backward else .forward);
            return;
        }
        if (key == .tab and !mods.ctrl and !mods.alt) {
            if (self.find_show_replace) {
                self.find_field = if (self.find_field == .find) .replace else .find;
                self.find_fresh = false;
            }
            return;
        }
        if (self.find_field == .find) {
            if (try self.browseHistory(self.search_history, key, mods)) {
                self.find_fresh = false;
                self.findIncremental();
                return;
            }
        }

        const line = self.findLine();
        // A key that edits the prefilled text replaces it, the way a
        // typed character does; one that moves the caret keeps it.
        if (self.find_fresh and self.find_field == .find and
            (key == .backspace or key == .delete))
        {
            line.clear();
            self.find_fresh = false;
            self.findIncremental();
            return;
        }
        switch (line.handleKey(key, mods)) {
            .edited => {
                self.find_fresh = false;
                if (self.find_field == .find) {
                    if (self.search_history) |h| h.endBrowse();
                    self.findIncremental();
                }
            },
            .moved => self.find_fresh = false,
            .submit, .ignored, .cancel => {},
        }
    }
};

/// A boolean `:set` value. vim writes these as `:set expandtab` /
/// `:set noexpandtab`, but every option here takes `name=value`, so the
/// spellings are the ones a config file would use. Null is "not a
/// boolean", which the caller turns into E474.
/// The bulk tab close a `:` command name asks for, if it is one:
/// `:tabcloseleft` / `:tabcloseright` / `:tabonly` (vim's `:tabo` too),
/// each forced by a trailing `!`.
pub fn tabCloseCommand(name: []const u8) ?Outcome.TabsClose {
    const force = std.mem.endsWith(u8, name, "!");
    const bare = if (force) name[0 .. name.len - 1] else name;
    const eq = std.mem.eql;
    const which: tabs.CloseSet = if (eq(u8, bare, "tabcloseleft"))
        .left
    else if (eq(u8, bare, "tabcloseright"))
        .right
    else if (eq(u8, bare, "tabo") or eq(u8, bare, "tabonly"))
        .others
    else
        return null;
    return .{ .which = which, .force = force };
}

fn parseFlag(val: []const u8) ?bool {
    const yes = [_][]const u8{ "on", "true", "yes", "1" };
    const no = [_][]const u8{ "off", "false", "no", "0" };
    for (yes) |v| if (std.ascii.eqlIgnoreCase(val, v)) return true;
    for (no) |v| if (std.ascii.eqlIgnoreCase(val, v)) return false;
    return null;
}

/// A space or a tab -- the whitespace `J` eats and `<<` gives back.
fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t';
}

fn allDigits(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return s.len > 0;
}

/// `dw`'s one special case: where a bare `w` would jump to the next line,
/// `dw` stops at the end of the current one, so deleting the last word of
/// a line doesn't pull the next line up onto it.
fn wordTargetForDelete(buf: *const Buffer, cursor: usize, count: usize) usize {
    const target = motion.wordForward(buf, cursor, count, false);
    const line = buf.lineAt(cursor);
    const end = buf.lineEnd(line);
    if (target > end and cursor < end) return end;
    return target;
}
