// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's side of following the disk: when to look (`file_watch`: a
//! once-a-second poll, or inotify), stat'ing every open file and the
//! sidebar's folders when it does, and acting on what `diskwatch.zig`
//! decides -- a reload in place, the W11 warning, a tab marked gone. A
//! bare `:e` (`reloadCurrent`) is here too: the same reload, asked for.

const std = @import("std");
const filetype = @import("applib").filetype;
const inotify_mod = @import("applib").inotify;
const diskwatch = @import("diskwatch.zig");
const fileformat = @import("fileformat.zig");
const formatNote = fileformat.note;
const saveglue = @import("saveglue.zig");
const syntaxglue = @import("syntaxglue.zig");
const lspglue = @import("lspglue.zig");

const completionui = @import("completionui.zig");
const hoverui = @import("hoverui.zig");
const motion = @import("motion.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const workspaceglue = @import("workspaceglue.zig");
const Slot = ui.Slot;
const Group = ui.Group;
const max_file_bytes = ui.max_file_bytes;

/// How the disk is being followed.
pub const Watch = struct {
    /// `config.file_watch`, after any fallback (`startFileWatch`).
    mode: inotify_mod.Mode = .auto,
    /// The inotify watcher, under `file_watch = .auto` or `.inotify`.
    inotify: ?*inotify_mod.Watcher = null,
    /// Under `.auto`: some directory the check looks at is on a network
    /// or FUSE mount, so the check also runs on the poller's beat
    /// (`syncWatches`).
    some_polled: bool = false,
    /// The last check had to skip the tree (`checkTreeDisk`), so under
    /// inotify the next one is armed without waiting for an event.
    check_retry: bool = false,
};

/// A bare `:e` -- re-reads the current buffer from disk, in place.
/// The tab stays where it is and keeps its position in the strip;
/// only the text and the cursor reset. `:e <path>` is the other
/// thing entirely, a tab of its own.
pub fn reloadCurrent(self: *Ui) !void {
    const path = self.buf.ed.path orelse {
        self.buf.ed.setStatus("E32: No file name", .{});
        return;
    };
    const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(max_file_bytes)) catch {
        self.buf.ed.setStatus("E484: Can't open file {s}", .{path});
        return;
    };
    defer self.alloc.free(bytes);
    if (filetype.looksBinary(bytes)) {
        self.buf.ed.setStatus("E484: \"{s}\" is not a text file", .{path});
        self.status_dirty = true;
        return;
    }

    // `loadText` re-owns the path, freeing the string `path` points
    // at, so everything below reads it back off the editor.
    self.buf.ed.default_line_ending = saveglue.defaultLineEnding(self);
    try self.buf.ed.loadText(bytes, path);
    self.buf.doc.disk = diskStamp(self, self.buf.ed.path.?);
    self.buf.doc.disk_warned = null;
    self.buf.doc.gone = false;
    syntaxglue.selectHighlightLanguage(self, self.buf);
    // Wholly different contents: the servers' copy is stale in a way the
    // edit watermark can't express, so force the next flush to send.
    self.buf.doc.lsp_sent_edits = self.buf.ed.buf.edits -% 1;
    self.buf.top_line = 0;
    self.buf.top_sub = 0;
    self.buf.left_col = 0;
    // Fresh contents -- nothing on screen carries over.
    self.buf.full_redraw = true;
    var note_buf: [64]u8 = undefined;
    self.buf.ed.setStatus("\"{s}\" {d}L{s}", .{ self.buf.ed.path.?, self.buf.ed.buf.lineCount(), formatNote(&note_buf, self.buf.ed.buf.format) });
    self.grp.buffer_dirty = true;
    self.grp.tabs_dirty = true;
    self.status_dirty = true;
}

/// `path`'s current size and mtime, or null when it can't be stat'ed
/// (gone, or never written).
pub fn diskStamp(self: *Ui, path: []const u8) ?diskwatch.Stamp {
    const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
    return .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds };
}

/// Starts the inotify watcher when `file_watch` asks for one. One
/// that can't start (not Linux, out of instances) falls back to
/// polling and says so, rather than leaving zoe blind to the disk.
pub fn startFileWatch(self: *Ui) void {
    if (!inotify_mod.wantsWatcher(self.disk.mode)) return;
    self.disk.inotify = inotify_mod.Watcher.start(self.alloc, self.listener) catch |err| {
        self.disk.mode = .poll;
        self.buf.ed.setStatus("file_watch: inotify unavailable ({s}), polling", .{@errorName(err)});
        self.status_dirty = true;
        return;
    };
}

/// Arms the disk check for whatever `file_watch` says wakes it. A
/// check already armed is left alone, which under inotify also leaves
/// the watcher's flag set: it stops waking the loop until this turn
/// comes round again after the check (see `Watcher.takeChanged`).
pub fn armDiskCheck(self: *Ui) void {
    if (self.timers.armed(.disk_check)) return;
    const ms: i64 = switch (self.disk.mode) {
        .off => return,
        .poll => diskwatch.poll_ms,
        .inotify, .auto => blk: {
            const w = self.disk.inotify orelse return;
            syncWatches(self, w);
            if (w.takeChanged()) break :blk diskwatch.settle_ms;
            // A tree re-read skipped for an open search or name field
            // retries on the poller's beat: no event may come to
            // prompt it otherwise. So does a directory on a network
            // mount, which no event will ever come for.
            if (self.disk.check_retry or self.disk.some_polled) break :blk diskwatch.poll_ms;
            return;
        },
    };
    self.timers.armIn(self.io, .disk_check, ms);
}

/// Points the inotify watches at the directories the disk check
/// stats: every open buffer's, and the tree's roots and expanded
/// folders. Run every loop turn, which costs a map lookup per
/// directory -- cheaper than hooking every place a buffer opens,
/// closes or is renamed. `Watcher.follow` decides each directory by
/// `file_watch`; one it polls (a network mount under `.auto`, or one
/// inotify can't watch) sets `some_polled`, which keeps the check on
/// the poller's beat as well.
pub fn syncWatches(self: *Ui, w: *inotify_mod.Watcher) void {
    const mode = self.disk.mode;
    var polled = false;
    w.begin();
    for (self.group_list.items) |g| {
        for (g.buffers.items) |slot| {
            const abs = lspglue.slotAbs(self, slot) orelse continue;
            const dir = std.fs.path.dirname(abs) orelse continue;
            polled = (w.follow(dir, mode) catch .poll) == .poll or polled;
        }
    }
    for (self.tree.roots.items) |r| polled = (w.follow(r.path, mode) catch .poll) == .poll or polled;
    for (self.tree.entries.items) |e| {
        if (e.is_dir and e.expanded) polled = (w.follow(e.path, mode) catch .poll) == .poll or polled;
    }
    w.sweep() catch {};
    self.disk.some_polled = polled;
}

/// Stats every open buffer's file and follows the ones that changed
/// outside zoe: a clean buffer reloads in place, a modified one gets
/// one W11 warning per change and is otherwise left alone, and one
/// whose file is gone marks its tab. See `zoe/diskwatch.zig` for the
/// rules.
pub fn checkDisk(self: *Ui) void {
    for (self.group_list.items) |g| {
        for (g.buffers.items) |slot| {
            const path = slot.ed.path orelse continue;
            const current = diskStamp(self, path);
            const gone = diskwatch.gone(slot.doc.disk, current);
            if (gone != slot.doc.gone) {
                slot.doc.gone = gone;
                g.tabs_dirty = true;
            }
            switch (diskwatch.decide(slot.doc.disk, slot.doc.disk_warned, current, slot.ed.buf.dirty)) {
                .none => {},
                .reload => reloadFromDisk(self, g, slot, current.?),
                .warn => {
                    slot.doc.disk_warned = current;
                    // On whichever buffer is showing: the status
                    // line is the active buffer's, and this is news
                    // the user needs before their next `:w`
                    // overwrites someone else's change.
                    self.buf.ed.setStatus("W11: \"{s}\" changed on disk since editing started", .{path});
                    self.status_dirty = true;
                },
            }
        }
    }
}

/// The sidebar's half of the disk check: a folder on screen that
/// gained, lost or renamed an entry is re-read, keeping what was open
/// and the cursor's entry (`Tree.changedOnDisk`, `Tree.reload`).
/// Skipped while a tree search or a name field is up -- both hold row
/// indices a re-read would shift -- and caught on the next beat once
/// they close (`disk.check_retry` makes sure there is one).
pub fn checkTreeDisk(self: *Ui) !void {
    self.disk.check_retry = self.side.find != null or self.side.edit != null;
    if (self.disk.check_retry) return;
    if (!self.tree.changedOnDisk(self.io)) return;
    try refreshTree(self, null);
}

/// Re-reads the tree and repaints it, with the cursor on `onto` (an
/// absolute path) when given -- the entry a create or rename just
/// made -- or else on the entry it was on.
pub fn refreshTree(self: *Ui, onto: ?[]const u8) !void {
    if (onto) |p| try self.tree.reloadOnto(self.io, p) else try self.tree.reload(self.io);
    try workspaceglue.treeChanged(self);
}

/// Re-reads `slot`'s file after an outside change, keeping the view:
/// the cursor stays on the same line and column and the pane on the
/// same scroll position, clamped to the new text. Unlike a bare `:e`,
/// which starts the file over at the top. Insert mode survives too --
/// a reload is something that happened to the user, not something
/// they asked for. A file that can't be read or has turned binary is
/// skipped; `stamp` is recorded either way so it isn't retried every
/// second.
pub fn reloadFromDisk(self: *Ui, g: *Group, slot: *Slot, stamp: diskwatch.Stamp) void {
    slot.doc.disk = stamp;
    slot.doc.disk_warned = null;
    const path = slot.ed.path orelse return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(max_file_bytes)) catch return;
    defer self.alloc.free(bytes);
    if (filetype.looksBinary(bytes)) return;

    const pos = slot.ed.buf.posOf(slot.ed.cursor);
    const was_insert = slot.ed.mode == .insert;
    const active = slot == self.buf;
    if (active) {
        // Byte offsets into the old text are meaningless now.
        self.pointer.text_drag = null;
        _ = hoverui.close(self);
        completionui.closeCompletion(self);
    }

    // Null path: `loadText` keeps the one it has.
    slot.ed.loadText(bytes, null) catch return;
    syntaxglue.selectHighlightLanguage(self, slot);
    // Same as `reloadCurrent`: the servers' copy is stale in a way the
    // edit watermark can't express. A background buffer's goes out
    // when it is next made active, like any of its edits would.
    slot.doc.lsp_sent_edits = slot.ed.buf.edits -% 1;

    const last_line = slot.ed.buf.lineCount() - 1;
    const line = @min(pos.line, last_line);
    slot.ed.moveCursorTo(motion.atColumn(slot.ed.buf, line, pos.col, false));
    // `loadText` opened it in `start_mode`; a reload keeps the mode
    // it was in instead.
    slot.ed.mode = if (was_insert) .insert else .normal;
    slot.top_line = @min(slot.top_line, last_line);
    slot.full_redraw = true;
    g.buffer_dirty = true;
    g.tabs_dirty = true;
    if (active) {
        slot.ed.setStatus("\"{s}\" {d}L reloaded (changed on disk)", .{ path, slot.ed.buf.lineCount() });
        self.status_dirty = true;
    }
}
