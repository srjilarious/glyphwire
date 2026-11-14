// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Yes/no questions a background thread needs the user to answer in the
//! window: today only "a remote session wants to open `ssh` from this
//! machine" (nested `gwssh`, see `host/remote.zig`). The asking thread
//! blocks in `ask`; the main loop shows the front question as a host
//! modal (`remote_confirm.zig`) and hands the answer back with `answer`.
//!
//! The dialog is the host's own, drawn over everything, and its keys
//! never reach the wire: a prompt drawn on the pane's grid could be
//! painted over by the very remote programs it is asking about.
//!
//! Bounded on purpose (`max_pending`): a remote box that floods the queue
//! gets its extra requests refused, not a stack of dialogs.

const std = @import("std");
const glyphwire = @import("glyphwire");

/// How many questions can wait at once. Past this `ask` refuses.
pub const max_pending = 4;

pub const Answer = enum(u8) { pending, allow, refuse };

/// One question. Lives on the asking thread's stack for the length of
/// its `ask`; the main loop only ever sees copies (`front`).
pub const Entry = struct {
    id: u64 = 0,
    /// The pane the dialog is centred on: the one the request came from.
    pane: glyphwire.PaneHandle = glyphwire.root_pane_handle,
    /// Who is asking (the remote session's destination) and where to.
    from_buf: [96]u8 = undefined,
    from_len: usize = 0,
    dest_buf: [128]u8 = undefined,
    dest_len: usize = 0,
    answer: Answer = .pending,

    /// A question from `from` to connect to `dest`, both cut to fit.
    pub fn init(pane: glyphwire.PaneHandle, from: []const u8, dest: []const u8) Entry {
        var e: Entry = .{ .pane = pane };
        e.from_len = @min(from.len, e.from_buf.len);
        @memcpy(e.from_buf[0..e.from_len], from[0..e.from_len]);
        e.dest_len = @min(dest.len, e.dest_buf.len);
        @memcpy(e.dest_buf[0..e.dest_len], dest[0..e.dest_len]);
        return e;
    }

    pub fn fromText(self: *const Entry) []const u8 {
        return self.from_buf[0..self.from_len];
    }

    pub fn destText(self: *const Entry) []const u8 {
        return self.dest_buf[0..self.dest_len];
    }
};

pub const Queue = struct {
    io: std.Io,
    /// Woken when a question arrives or goes, so an idle window shows or
    /// drops the dialog. Null in tests.
    server: ?*glyphwire.server.Server = null,
    mutex: std.Io.Mutex = .init,
    slots: [max_pending]*Entry = undefined,
    len: usize = 0,
    next_id: u64 = 1,
    /// How often a waiting `ask` looks for its answer.
    poll_ms: u32 = 50,

    /// Queues `entry` and blocks until the user answers it or `cancelled`
    /// turns true (the session was stopped while it waited). Returns
    /// whether the user allowed it. A full queue refuses at once.
    pub fn ask(self: *Queue, entry: *Entry, cancelled: *const std.atomic.Value(bool)) bool {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.len == max_pending) return false;
            entry.id = self.next_id;
            entry.answer = .pending;
            self.next_id += 1;
            self.slots[self.len] = entry;
            self.len += 1;
        }
        self.wake();
        while (true) {
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(self.poll_ms), .awake) catch {};
            self.mutex.lockUncancelable(self.io);
            const got = entry.answer;
            const stop = cancelled.load(.acquire);
            if (got != .pending or stop) {
                self.removeLocked(entry);
                self.mutex.unlock(self.io);
                // A cancel leaves the dialog up until the loop looks again.
                if (got == .pending) self.wake();
                return got == .allow;
            }
            self.mutex.unlock(self.io);
        }
    }

    /// The oldest question still unanswered, copied into `out`. Main
    /// thread. False when there is none.
    pub fn front(self: *Queue, out: *Entry) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots[0..self.len]) |e| {
            if (e.answer != .pending) continue;
            out.* = e.*;
            return true;
        }
        return false;
    }

    /// The user's answer to question `id`. A no-op for one that has
    /// already gone (its session was stopped meanwhile).
    pub fn answer(self: *Queue, id: u64, allow: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots[0..self.len]) |e| {
            if (e.id == id) e.answer = if (allow) .allow else .refuse;
        }
    }

    fn removeLocked(self: *Queue, entry: *Entry) void {
        for (self.slots[0..self.len], 0..) |e, i| {
            if (e != entry) continue;
            std.mem.copyForwards(*Entry, self.slots[i .. self.len - 1], self.slots[i + 1 .. self.len]);
            self.len -= 1;
            return;
        }
    }

    fn wake(self: *Queue) void {
        if (self.server) |s| s.wake();
    }
};
