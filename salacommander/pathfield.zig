// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Completion in the Alt+D path field: the dim hint drawn after the
//! caret, and what Tab completes.
//!
//! The whole field is one path (spaces and all, as `resolve`
//! reads it), so the segment being completed is everything after the
//! last `/` before the caret. Only directories are offered: the field
//! changes the pane's directory, so a file would only be a dead end.
//!
//! The hint works the way gw-shell's does. A directory the pane has
//! been to (its `DirHistory.recent`, newest first) that starts with what
//! is typed wins, written the way it was typed -- absolute, or `~/...`
//! when the field starts with `~`; otherwise the first directory on disk
//! whose name starts with the last segment, with its `/`. No disk hint
//! is given for an empty segment (every directory would match) or when
//! the segment already names a directory exactly, so a bare path never
//! grows a guess it didn't ask for. Right or End at the end of the field
//! takes the hint whole; Tab completes from disk
//! (`applib/pathcomplete.Completer`).
//!
//! `Field` is the field itself: the text, the hint and the dropdown, and
//! what a key does to them. `ui.zig` opens and closes it, says where the
//! dropdown hangs, and goes where it says on Enter.
//!
//! Pure: `Ui` does the reads and checks that a history entry still
//! exists before showing it, as gw-shell skips gone paths.

const std = @import("std");
const glyphwire = @import("glyphwire");
const pathcomplete = @import("applib").pathcomplete;
const lineedit = @import("applib").lineedit;
const style = @import("style.zig");

const Batch = glyphwire.Client.Batch;
const LineEdit = lineedit.LineEdit;

/// Where the segment Tab completes sits in the field.
pub const Target = struct {
    /// Byte offset of the start of the last segment -- the text a pick
    /// replaces, up to the caret.
    seg_start: usize,
    /// The directory part as typed (`/usr/`, `~/code/`, empty for the
    /// pane's own directory), with `~` still unexpanded.
    dir: []const u8,
    /// The typed start of the last segment, what entries must begin with.
    prefix: []const u8,
};

/// What Tab at byte `caret` of the field's `text` completes. Leading
/// blanks are skipped, as `resolve` trims them.
pub fn target(text: []const u8, caret: usize) Target {
    std.debug.assert(caret <= text.len);
    const start = @min(caret, std.mem.indexOfNone(u8, text, " ") orelse text.len);
    const dp = pathcomplete.dirPrefix(text[start..caret]);
    return .{ .seg_start = start + dp.dir.len, .dir = dp.dir, .prefix = dp.prefix };
}

/// The rest of `dir` (absolute, a history entry) after `typed`, when
/// `dir` is a longer path that starts with it -- matched as written, or
/// in its `~/` form when `typed` starts with `~` and `home` is known.
/// Borrows `dir` or `buf`; null when it doesn't extend `typed`.
pub fn historyTail(typed: []const u8, dir: []const u8, home: ?[]const u8, buf: []u8) ?[]const u8 {
    if (typed.len == 0) return null;
    const shown: []const u8 = if (typed[0] == '~') blk: {
        const h = home orelse return null;
        if (!std.mem.startsWith(u8, dir, h)) return null;
        const rest = dir[h.len..];
        if (rest.len > 0 and rest[0] != '/') return null;
        break :blk std.fmt.bufPrint(buf, "~{s}", .{rest}) catch return null;
    } else dir;
    if (shown.len <= typed.len or !std.mem.startsWith(u8, shown, typed)) return null;
    return shown[typed.len..];
}

/// The disk hint for `prefix` among `matches` (directories, sorted by
/// name): the first one's rest after `prefix`, plus `/`. Null for an
/// empty prefix, or when one of them is `prefix` itself. Caller owns it.
pub fn diskTail(alloc: std.mem.Allocator, prefix: []const u8, matches: []const pathcomplete.Match) !?[]u8 {
    if (prefix.len == 0) return null;
    var first: ?[]const u8 = null;
    for (matches) |m| {
        if (!m.is_dir or !std.mem.startsWith(u8, m.name, prefix)) continue;
        if (m.name.len == prefix.len) return null;
        if (first == null) first = m.name;
    }
    const name = first orelse return null;
    return try std.mem.concat(alloc, u8, &.{ name[prefix.len..], "/" });
}

// ── The field ────────────────────────────────────────────────────────

/// The most rows and columns Tab's dropdown under the field takes.
pub const menu_max_rows = 10;
pub const menu_max_cols = 48;

/// What the field reads from the rest of the program, gathered by the
/// caller for each call: it owns none of it.
pub const Env = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    /// The field's pane's directory. A relative path resolves against it.
    base: []const u8,
    /// Directories visited, newest first: the field's own pane's, then
    /// the other's. The hint offers the first that extends what's typed.
    histories: [2][]const []u8,
    /// How many rows the dropdown has room for, for moving its pick.
    menu_rows: usize,
};

/// What a key did to the field, for the caller to act on.
pub const Outcome = enum {
    /// Nothing the caller needs to know about.
    none,
    /// The text, caret or hint changed: the pane's title row repaints.
    changed,
    /// Escape: close the field, keeping nothing.
    cancel,
    /// Enter: go where `text()` says.
    submit,
    /// A chord the field doesn't take (Alt or Super), for the keymap.
    ignored,
};

/// Alt+D: a pane's title row turned into a text field holding its
/// directory. The text, where it was last drawn from, the dim hint, and
/// Tab's dropdown. Drawing it is `fieldview.writeField` on the title
/// row, and the dropdown is `paintDropdown` on a layer of the caller's.
pub const Field = struct {
    /// The side it is on.
    pane: usize,
    line: LineEdit,
    /// The byte the field was last drawn from -- it scrolls with the
    /// caret on a path wider than the pane -- so a click in the row can
    /// be turned back into an offset in the text.
    view_start: usize = 0,
    /// The dim text after the caret that Right or End takes, while the
    /// caret is at the end and no dropdown is open. Owned.
    hint: ?[]u8 = null,
    /// Tab's dropdown, and what it does to `line`. `completer.changed`
    /// says the dropdown needs repainting.
    completer: pathcomplete.Completer = .{},

    pub fn init(env: Env, pane: usize) !Field {
        var f: Field = .{ .pane = pane, .line = try LineEdit.init(env.alloc, env.base) };
        try f.refreshHint(env);
        return f;
    }

    pub fn deinit(self: *Field, alloc: std.mem.Allocator) void {
        self.line.deinit(alloc);
        if (self.hint) |h| alloc.free(h);
        self.completer.deinit();
    }

    /// The typed path, blanks trimmed.
    pub fn typed(self: *const Field) []const u8 {
        return std.mem.trim(u8, self.line.text(), " ");
    }

    /// Puts the caret `cells` cells into the drawn text: a click.
    pub fn clickAt(self: *Field, cells: usize) void {
        self.line.caret = lineedit.offsetAtCol(self.line.text(), self.view_start, cells);
    }

    /// Typed text at the caret.
    pub fn insert(self: *Field, env: Env, text: []const u8) !void {
        _ = try self.line.insert(env.alloc, text);
        try self.changed(env);
    }

    /// A key. The shared `LineEdit`'s -- Home/Ctrl+A, End/Ctrl+E,
    /// Ctrl+Left/Right word jumps over the path segments, Ctrl+Backspace
    /// to drop one -- with completion's first: Right or End at the end
    /// takes the dim hint, Tab completes, and while Tab's dropdown is open
    /// Tab / Shift+Tab / Up / Down move its pick, Enter puts the pick in
    /// the field (without going there, so Tab can go on into it) and
    /// Escape closes only the dropdown.
    pub fn key(self: *Field, env: Env, k: glyphwire.KeyEvent) !Outcome {
        const plain = !k.mods.ctrl and !k.mods.alt and !k.mods.super;
        if (self.completer.menu) |*m| {
            switch (k.key) {
                .tab, .down, .up => {
                    m.move(if (k.key == .up or (k.key == .tab and k.mods.shift)) -1 else 1, env.menu_rows);
                    self.completer.changed = true;
                    return .none;
                },
                .enter, .kp_enter => {
                    _ = try self.completer.accept(env.alloc, &self.line);
                    try self.refreshHint(env);
                    return .changed;
                },
                .escape => {
                    self.completer.close();
                    return .none;
                },
                else => {},
            }
        } else if (k.key == .tab and plain) {
            var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            _ = try self.completer.complete(env.alloc, env.io, &self.line, segment(env, self.line.text(), self.line.caret, &dir_buf));
            try self.refreshHint(env);
            return .changed;
        } else if ((k.key == .right or k.key == .end) and plain and !k.mods.shift) {
            if (self.hint) |h| {
                const len = self.line.text().len;
                if (self.line.caret == len) {
                    try pathcomplete.replaceRange(env.alloc, &self.line, len, len, h);
                    try self.changed(env);
                    return .changed;
                }
            }
        }
        return switch (self.line.handleKey(k.key, k.mods)) {
            .moved, .edited => {
                try self.changed(env);
                return .changed;
            },
            .cancel => .cancel,
            .submit => .submit,
            .ignored => if (k.mods.alt or k.mods.super) .ignored else .none,
        };
    }

    /// After the text or caret changed: an open dropdown re-listed
    /// against what the caret is now on, and a new hint.
    fn changed(self: *Field, env: Env) !void {
        if (self.completer.isOpen()) {
            var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try self.completer.resync(env.alloc, env.io, segment(env, self.line.text(), self.line.caret, &dir_buf));
        }
        try self.refreshHint(env);
    }

    /// Recomputes the dim hint: none unless the caret is at the end and
    /// no dropdown is open.
    fn refreshHint(self: *Field, env: Env) !void {
        if (self.hint) |h| env.alloc.free(h);
        self.hint = null;
        const text = self.line.text();
        if (self.completer.isOpen() or self.line.caret != text.len) return;
        self.hint = try hintFor(env, text);
    }

    /// The rows the dropdown shows: as many matches as fit in `avail`,
    /// up to `menu_max_rows`. 0 while it is closed.
    pub fn dropdownRows(self: *const Field, avail: usize) usize {
        const m = if (self.completer.menu) |*mm| mm else return 0;
        return @min(@min(m.count(), menu_max_rows), avail);
    }

    /// Where the dropdown goes in a pane `pane_w` wide: its width, and
    /// its column relative to the pane, lined up under the segment it
    /// would replace. The field starts one cell into the pane and is
    /// drawn from `view_start`; the names start one cell into the
    /// dropdown. Null while it is closed or there's no room.
    pub fn dropdownPlace(self: *const Field, rows: usize, pane_w: usize) ?struct { col: usize, cols: usize } {
        const m = if (self.completer.menu) |*mm| mm else return null;
        if (rows == 0 or pane_w < 8) return null;
        const cols = pathcomplete.menuCols(m, rows, @min(menu_max_cols, pane_w));
        const text = self.line.text();
        const seg_col = 1 + if (m.seg_start > self.view_start) lineedit.cellWidth(text[self.view_start..m.seg_start]) else 0;
        return .{ .col = @min(seg_col -| 1, pane_w - cols), .cols = cols };
    }

    /// Writes the dropdown's rows into `layer`, already placed: one
    /// directory per row with its `/`.
    pub fn paintDropdown(self: *Field, b: *Batch, layer: glyphwire.LayerHandle, rows: usize, cols: usize) !void {
        const m = if (self.completer.menu) |*mm| mm else return;
        m.list.follow(rows);
        try pathcomplete.paintMenu(b, layer, m, rows, cols, .{
            .file = style.fg_menu,
            .dir = style.fg_menu_dir,
            .bg = style.bg_menu,
            .selected_bg = style.bg_menu_selected,
        });
    }
};

/// What Tab completes in `text` with the caret at `caret`: the segment,
/// its directory resolved the way Enter would resolve it (`~`, relative
/// to the pane). `dir` borrows `env.base` or `dir_buf`.
fn segment(env: Env, text: []const u8, caret: usize, dir_buf: []u8) pathcomplete.Segment {
    const t = target(text, caret);
    var fba: std.heap.FixedBufferAllocator = .init(dir_buf);
    const dir = if (t.dir.len == 0) env.base else resolve(fba.allocator(), env.home, env.base, t.dir) catch env.base;
    return .{ .seg_start = t.seg_start, .dir = dir, .prefix = t.prefix, .dirs_only = true };
}

/// The hint for `text`: a directory either pane has been to that
/// extends it (the field's own pane's first), skipping any that have
/// since gone, else the first directory on disk that completes its last
/// segment. Caller owns it.
fn hintFor(env: Env, text: []const u8) !?[]u8 {
    const typed_text = text[std.mem.indexOfNone(u8, text, " ") orelse text.len ..];
    var buf: [std.Io.Dir.max_path_bytes + 2]u8 = undefined;
    for (env.histories) |recent| {
        for (recent) |dir| {
            const tail = historyTail(typed_text, dir, env.home, &buf) orelse continue;
            if (!dirExists(env.io, dir)) continue;
            return try env.alloc.dupe(u8, tail);
        }
    }
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const seg = segment(env, text, text.len, &dir_buf);
    const matches = try pathcomplete.keepDirs(env.alloc, try pathcomplete.scanDir(env.alloc, env.io, seg.dir, seg.prefix));
    defer pathcomplete.freeMatches(env.alloc, matches);
    return diskTail(env.alloc, seg.prefix, matches);
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

/// A path typed into a field or a dialog, made absolute: `~` is the home
/// directory and a relative path is taken from `base` (the pane's
/// directory, where the user is looking). Caller owns the result.
pub fn resolve(alloc: std.mem.Allocator, home: ?[]const u8, base: []const u8, typed_path: []const u8) ![]u8 {
    const t = std.mem.trim(u8, typed_path, " ");
    if (home) |h| {
        if (std.mem.eql(u8, t, "~")) return std.fs.path.resolve(alloc, &.{h});
        if (std.mem.startsWith(u8, t, "~/")) return std.fs.path.resolve(alloc, &.{ h, t[2..] });
    }
    if (std.fs.path.isAbsolute(t)) return std.fs.path.resolve(alloc, &.{t});
    return std.fs.path.resolve(alloc, &.{ base, t });
}
