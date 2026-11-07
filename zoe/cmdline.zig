// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! What the `:` line has beyond the `LineEdit` the editor types into:
//! filename completion and its popup (the segment from `pathmenu.zig`,
//! the completing from `applib/pathcomplete.Completer`), and the `:` and
//! `/` lines' histories, loaded at startup and flushed after every key
//! (`cmdhistory.zig`).
//!
//! `CmdLine` owns all of it. The editor's `Editor.cmd_history` and
//! `Editor.search_history` point into it, which is safe because `Ui`
//! lives on the heap and outlives every editor. `ui.zig` hands it the
//! focused buffer's `:` line for each key and change, and draws the
//! popup with `renderMenu` while `completer.changed` says so.

const std = @import("std");
const glyphwire = @import("glyphwire");
const display = @import("display.zig");
const homepath = @import("applib").homepath;
const cmdhistory = @import("cmdhistory.zig");
const pathmenu = @import("pathmenu.zig");
const pathcomplete = @import("applib").pathcomplete;
const lineedit = @import("applib").lineedit;
const popup_mod = @import("popup.zig");

const LineEdit = lineedit.LineEdit;
const role = glyphwire.Color.role;

/// The popup's size limits: the completion popup's.
pub const max_cols: usize = 60;
pub const max_rows: usize = 10;

/// The statusline's rect, which the popup stands on.
pub const Bounds = struct { row: usize, col: usize, cols: usize };

pub const CmdLine = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// `$HOME`, for a `~` in a typed path. Borrowed.
    home: ?[]const u8,
    /// Tab's filename popup over the statusline, while it is up. A
    /// layer of its own rather than the completion popup's: it hangs over
    /// the statusline, not under a word in the buffer.
    completer: pathcomplete.Completer = .{},
    /// The `:` and `/` lines' histories, shared by every buffer.
    cmd_history: cmdhistory.History,
    search_history: cmdhistory.History,
    /// Where each is persisted (`zoe_history`, `zoe_search_history` in
    /// the config directory). Owned; null when there is no config
    /// directory or `GLYPHWIRE_NO_HISTORY` is set, and history is then
    /// this session's only.
    cmd_history_file: ?[]u8 = null,
    search_history_file: ?[]u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, home: ?[]const u8) CmdLine {
        return .{
            .alloc = alloc,
            .io = io,
            .home = home,
            .cmd_history = .init(alloc),
            .search_history = .init(alloc),
        };
    }

    pub fn deinit(self: *CmdLine) void {
        self.completer.deinit();
        self.cmd_history.deinit();
        self.search_history.deinit();
        if (self.cmd_history_file) |p| self.alloc.free(p);
        if (self.search_history_file) |p| self.alloc.free(p);
    }

    // ── Filename completion ─────────────────────────────────────────────

    /// The `:` line's keys that are completion's rather than the line's:
    /// Tab always, and with the popup up the keys that drive it. Returns
    /// whether the key was taken. `menu_rows` is `menuRows`'s answer.
    pub fn key(self: *CmdLine, line: *LineEdit, k: glyphwire.KeyEvent, menu_rows: usize) !bool {
        const kk = k.key;
        if (self.completer.menu) |*m| {
            if ((kk == .tab and !k.mods.shift) or kk == .down) {
                m.move(1, menu_rows);
                self.completer.changed = true;
                return true;
            }
            if ((kk == .tab and k.mods.shift) or kk == .up) {
                m.move(-1, menu_rows);
                self.completer.changed = true;
                return true;
            }
            // Enter takes the pick into the line; it never runs the
            // command, so a pick can still be edited or Tab'd further. A
            // directory goes straight on to listing its own entries, the
            // way picking a folder in a file dialog opens it.
            if (kk == .enter) {
                const is_dir = try self.completer.accept(self.alloc, line) orelse return true;
                if (is_dir) try self.complete(line);
                return true;
            }
            // Escape closes the popup and leaves the `:` line as it is.
            if (kk == .escape) {
                self.completer.close();
                return true;
            }
            return false;
        }
        if (kk == .tab and !k.mods.ctrl and !k.mods.alt) {
            try self.complete(line);
            return true;
        }
        return false;
    }

    /// Tab with no popup up. Nothing happens off a path argument.
    fn complete(self: *CmdLine, line: *LineEdit) !void {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const seg = self.segment(line, &dir_buf) orelse return;
        _ = try self.completer.complete(self.alloc, self.io, line, seg);
    }

    /// After the `:` line changed under an open popup (typing, Backspace,
    /// a caret move): re-list against what the caret is now on, closing
    /// the popup once there is nothing to list. `line` is null when the
    /// `:` line isn't up any more, which closes it too.
    pub fn sync(self: *CmdLine, line: ?*const LineEdit) !void {
        if (!self.completer.isOpen()) return;
        const l = line orelse return self.completer.close();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        try self.completer.resync(self.alloc, self.io, self.segment(l, &dir_buf));
    }

    /// What Tab completes on `line`, with `~` expanded into `dir_buf`.
    fn segment(self: *const CmdLine, line: *const LineEdit, dir_buf: []u8) ?pathcomplete.Segment {
        const t = pathmenu.target(line.text(), line.caret) orelse return null;
        return .{
            .seg_start = t.seg_start,
            .dir = homepath.expandHome(t.dir, self.home, dir_buf),
            .prefix = t.prefix,
            .dirs_only = t.dirs_only,
        };
    }

    /// Rows the popup shows: as many matches as fit in the `above` rows
    /// over the statusline, up to `max_rows`.
    pub fn menuRows(self: *const CmdLine, above: usize) usize {
        const m = self.completer.menu orelse return 0;
        return @min(@min(m.count(), max_rows), above);
    }

    /// Draws the popup on `popup`, or hides it: one name per row, a
    /// directory with its `/`, standing on the statusline (`sb`) with its
    /// names lined up over the segment they would replace. `line` is the
    /// `:` line's text.
    pub fn renderMenu(self: *CmdLine, batch: *glyphwire.client.Client.Batch, popup: *popup_mod.Popup, sb: Bounds, line: []const u8) !void {
        self.completer.changed = false;
        const m = if (self.completer.menu) |*x| x else return popup.hide(batch);
        const rows = self.menuRows(sb.row);
        if (rows == 0 or sb.cols < 8) return popup.hide(batch);
        m.list.follow(rows);

        var want: usize = 12;
        for (0..rows) |r| {
            const it = m.visible(r) orelse break;
            want = @max(want, 1 + display.width(it.name, .{}) + 2);
        }
        const cols = @min(@min(want, max_cols), sb.cols);

        // The names start one cell in, so that cell sits under the `:`
        // line's segment start (itself one past the `:`).
        const seg_col = sb.col + 1 + lineedit.displayCol(line, m.seg_start);
        const col = @max(sb.col, @min(seg_col -| 1, sb.col + (sb.cols - cols)));
        try popup.place(batch, .{ .row = sb.row - rows, .col = col, .rows = rows, .cols = cols });
        try pathcomplete.paintMenu(batch, popup.layer, m, rows, cols, .{
            .file = role(.popup_label),
            .dir = role(.popup_kind),
            .bg = role(.popup_bg),
            .selected_bg = role(.popup_selected_bg),
        });
        try popup.show(batch);
    }

    // ── Histories ───────────────────────────────────────────────────────

    /// Reads `zoe_history` and `zoe_search_history` from the config
    /// directory. Anything going wrong leaves that history empty and
    /// unpersisted rather than failing startup; `GLYPHWIRE_NO_HISTORY`
    /// (what the tests set, as for gw-shell) turns persistence off.
    pub fn loadHistories(self: *CmdLine, environ: *const std.process.Environ.Map) void {
        if (environ.get("GLYPHWIRE_NO_HISTORY")) |v| {
            if (v.len > 0) return;
        }
        const dir = glyphwire.configDirPath(self.alloc, environ) catch return;
        defer self.alloc.free(dir);
        self.cmd_history_file = self.loadHistory(&self.cmd_history, dir, "zoe_history");
        self.search_history_file = self.loadHistory(&self.search_history, dir, "zoe_search_history");
    }

    /// Loads one history file into `hist`, returning its path (owned) for
    /// later writes, or null when it can't be used. A missing file is a
    /// first run: empty, but still written to.
    fn loadHistory(self: *CmdLine, hist: *cmdhistory.History, dir: []const u8, name: []const u8) ?[]u8 {
        const path = std.fs.path.join(self.alloc, &.{ dir, name }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(8 << 20))) |bytes| {
            defer self.alloc.free(bytes);
            hist.load(bytes) catch |err| {
                std.log.warn("zoe: could not load {s}: {t}", .{ path, err });
                self.alloc.free(path);
                return null;
            };
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                std.log.warn("zoe: could not read {s}: {t}", .{ path, err });
                self.alloc.free(path);
                return null;
            },
        }
        return path;
    }

    /// Writes whichever history has lines the file hasn't seen. Run after
    /// every key, so it is a no-op almost always; a submitted `:` or `/`
    /// line is on disk before the next keystroke, which is what lets
    /// another zoe window's Up find it.
    pub fn flushHistories(self: *CmdLine) void {
        self.flushHistory(&self.cmd_history, self.cmd_history_file);
        self.flushHistory(&self.search_history, self.search_history_file);
    }

    /// Re-reads the file and merges this session's pending lines onto it
    /// (`history.mergeSerialize`), so two zoes add to the file instead of
    /// the last one to write reverting the other's.
    fn flushHistory(self: *CmdLine, hist: *cmdhistory.History, file: ?[]const u8) void {
        if (!hist.hasPending()) return;
        // Unpersisted, the pending list is only ever cleared here.
        const path = file orelse return hist.markWritten();
        const cwd = std.Io.Dir.cwd();
        const disk = cwd.readFileAlloc(self.io, path, self.alloc, .limited(8 << 20)) catch |err| switch (err) {
            error.FileNotFound => self.alloc.dupe(u8, "") catch return,
            else => {
                std.log.warn("zoe: could not read {s}: {t}", .{ path, err });
                return;
            },
        };
        defer self.alloc.free(disk);
        const bytes = hist.serializeOnto(disk) catch return;
        defer self.alloc.free(bytes);
        if (std.fs.path.dirname(path)) |d| cwd.createDirPath(self.io, d) catch {};
        cwd.writeFile(self.io, .{ .sub_path = path, .data = bytes }) catch |err| {
            std.log.warn("zoe: could not write {s}: {t}", .{ path, err });
            return;
        };
        hist.markWritten();
    }
};
