// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The git marks by each pane's names: the same states and glyphs gw-ls
//! draws (`applib/gitstatus.zig`), ignored names dimmed, a directory
//! showing the worst state inside it.
//!
//! **The listing never waits for git.** gw-ls blocks for a few hundred
//! milliseconds at most, because it runs once per `cd`; a file manager
//! that stalled on every directory change in a big repository would be
//! worse than one without marks. So `update` only starts `git status`,
//! and each later loop turn reads what it has written so far without
//! blocking (`gitstatus.step`), waking every `beat_ms` while one runs
//! (`nextWakeNs`). The marks are drawn when git is done. Past
//! `git_timeout_ms` git is killed and the listing goes without them.
//!
//! **When git runs again.** For the directory each side shows, on:
//!
//!  - a new directory (marks cleared at once: the old ones name other
//!    entries);
//!  - a re-read of the same one (`Pane.reads`: dir watch, Ctrl+R, a file
//!    operation), keeping the old marks up until the new ones come so
//!    they don't flicker;
//!  - a change in the repository's git directory (`stale`), where
//!    `index` and `HEAD` live, so a `git add` or a commit in a terminal
//!    moves the marks though no listed entry changed. `watchDir` hands
//!    that directory to `dirwatch.zig`, which follows it the same way it
//!    follows a listing (inotify, or polling on a remote mount) and with
//!    the same settle and gap, so a long rebase can't spin git.
//!
//! A run asked for while one is going doesn't restart it: `again` runs
//! it once more when it's done. Restarting would never finish under a
//! directory that keeps changing (a build writing into it).
//!
//! Our own `git status` never writes the index (`--no-optional-locks`),
//! so it can't wake its own git-directory watch.
//!
//! Only each side's shown tab is followed, as with `dir_watch`: a tab
//! switched to is a new directory or a new read, which starts a run.
//!
//! **Deleted entries.** Tracked files gone from disk come back from git
//! too (`gitstatus.Marks.deletedEntries`). The pane lists them, struck
//! through with ✗ (`Pane.setDeleted`), so their paths can be copied
//! (Ctrl+Shift+C); every operation that needs the file skips them.

const std = @import("std");
const glyphwire = @import("glyphwire");
const gitstatus = @import("applib").gitstatus;
const FileEntry = @import("applib").entries.FileEntry;

pub const State = gitstatus.State;
const Color = glyphwire.Color;

/// `git_mark_position`: where a row's mark goes.
pub const Position = enum {
    /// A one-cell slot at the Name column's right edge, so the marks
    /// line up in a column beside Size.
    column,
    /// Right after the name, the way gw-ls draws it.
    after_name,
};

pub const default_timeout_ms: u32 = 2000;

/// How often the loop wakes to read a running git.
pub const beat_ms = 20;

const ns_per_ms = std.time.ns_per_ms;

/// What `update` needs to know about a side's shown pane.
pub const Shown = struct {
    path: []const u8,
    /// `Pane.reads`.
    reads: u64,
};

/// One side's marks and the git run behind them.
pub const Side = struct {
    /// The directory `marks` (or the run) are for. Owned; empty before
    /// the first `update` and while marks are off.
    path: []u8 = &.{},
    /// The `Pane.reads` the last run was asked for.
    reads: u64 = 0,
    marks: gitstatus.Marks = .{},
    run: ?gitstatus.Pending = null,
    /// When `run` is killed, in `nowNs` units.
    deadline_ns: i96 = 0,
    /// Asked for again while `run` was going: run once more after it.
    again: bool = false,
    /// The git directory of the repository `path` is in, from the last
    /// run started. Owned; empty outside a repository.
    git_dir: []u8 = &.{},
    /// The git directory changed (`stale`): run on the next `update`.
    stale: bool = false,
};

/// Both sides' marks. Owned by `Ui`.
pub const GitMarks = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// `git_status`, then whatever `toggleGitStatus` made it.
    enabled: bool,
    position: Position,
    timeout_ms: u32,
    sides: [2]Side = .{ .{}, .{} },

    pub fn init(alloc: std.mem.Allocator, io: std.Io, enabled: bool, position: Position, timeout_ms: u32) GitMarks {
        return .{ .alloc = alloc, .io = io, .enabled = enabled, .position = position, .timeout_ms = timeout_ms };
    }

    pub fn deinit(self: *GitMarks) void {
        for (&self.sides) |*s| self.reset(s);
    }

    /// Turns the marks on or off. Off stops any run and forgets every
    /// mark and git directory; on starts from nothing, so the next
    /// `update` runs git for both sides.
    pub fn setEnabled(self: *GitMarks, on: bool) void {
        if (self.enabled == on) return;
        self.enabled = on;
        for (&self.sides) |*s| self.reset(s);
    }

    /// The git directory side `i`'s repository changed: its marks may be
    /// out of date though its listing isn't.
    pub fn markStale(self: *GitMarks, i: usize) void {
        if (self.sides[i].path.len > 0) self.sides[i].stale = true;
    }

    /// The git directory to follow for side `i`, or empty for none.
    pub fn watchDir(self: *const GitMarks, i: usize) []const u8 {
        return if (self.enabled) self.sides[i].git_dir else "";
    }

    /// Run every loop turn with the panes the sides show: starts git
    /// where a side needs it and reads the runs going. Says which sides'
    /// marks changed, to be redrawn.
    pub fn update(self: *GitMarks, now_ns: i96, shown: [2]Shown) [2]bool {
        var changed: [2]bool = .{ false, false };
        if (!self.enabled) return changed;
        for (&self.sides, shown, &changed) |*s, sh, *c| {
            var want = false;
            if (!std.mem.eql(u8, s.path, sh.path)) {
                const copy = self.alloc.dupe(u8, sh.path) catch continue;
                if (s.marks.map.count() > 0 or s.marks.all != .none) c.* = true;
                self.reset(s);
                s.path = copy;
                s.reads = sh.reads;
                want = true;
            } else if (s.reads != sh.reads) {
                s.reads = sh.reads;
                want = true;
            }
            if (s.stale) {
                s.stale = false;
                want = true;
            }
            if (want) {
                if (s.run != null) s.again = true else if (self.start(s, now_ns)) c.* = true;
            }
            if (self.poll(s, now_ns)) c.* = true;
        }
        return changed;
    }

    /// When the loop has to wake to read a running git, or null when
    /// none is running.
    pub fn nextWakeNs(self: *const GitMarks, now_ns: i96) ?i96 {
        for (self.sides) |s| {
            if (s.run != null) return now_ns + beat_ms * ns_per_ms;
        }
        return null;
    }

    /// The entries git reports deleted in side `i`'s directory that
    /// `existing` (its listing) lacks, owned by the caller; none while
    /// marks are off. See `gitstatus.Marks.deletedEntries`.
    pub fn deletedEntries(self: *const GitMarks, i: usize, existing: []const FileEntry, show_hidden: bool) ![]FileEntry {
        const s = &self.sides[i];
        if (!self.enabled or s.path.len == 0) return self.alloc.alloc(FileEntry, 0);
        return s.marks.deletedEntries(self.alloc, existing, s.path, show_hidden);
    }

    /// What side `i`'s rows draw with.
    pub fn view(self: *const GitMarks, i: usize) View {
        if (!self.enabled) return .{};
        return .{ .marks = &self.sides[i].marks, .position = self.position };
    }

    /// Starts git for `s`. True when that cleared marks (no repository,
    /// or git wouldn't start), so the side needs a redraw.
    fn start(self: *GitMarks, s: *Side, now_ns: i96) bool {
        const p = (gitstatus.start(self.io, self.alloc, s.path, &.{"."}) catch null) orelse {
            const had = s.marks.map.count() > 0 or s.marks.all != .none;
            self.clearMarks(s);
            self.setGitDir(s, "");
            return had;
        };
        self.setGitDir(s, p.git_dir);
        s.run = p;
        s.deadline_ns = now_ns + @as(i96, self.timeout_ms) * ns_per_ms;
        return false;
    }

    /// Reads `s`'s run, if any. True when its marks changed.
    fn poll(self: *GitMarks, s: *Side, now_ns: i96) bool {
        const p = &(s.run orelse return false);
        if (now_ns >= s.deadline_ns) {
            gitstatus.cancel(self.io, self.alloc, p);
            s.run = null;
            s.again = false;
            // An answer that didn't come in time isn't one: no marks
            // rather than ones that may be wrong.
            self.clearMarks(s);
            return true;
        }
        switch (gitstatus.step(self.io, self.alloc, p)) {
            .running => return false,
            .done => |result| {
                s.run = null;
                s.marks.deinit(self.alloc);
                s.marks = result orelse .{};
                if (s.again) {
                    s.again = false;
                    _ = self.start(s, now_ns);
                }
                return true;
            },
        }
    }

    fn setGitDir(self: *GitMarks, s: *Side, dir: []const u8) void {
        if (std.mem.eql(u8, s.git_dir, dir)) return;
        const copy = self.alloc.dupe(u8, dir) catch return;
        self.alloc.free(s.git_dir);
        s.git_dir = copy;
    }

    fn clearMarks(self: *GitMarks, s: *Side) void {
        s.marks.deinit(self.alloc);
        s.marks = .{};
    }

    /// Back to an empty side: run stopped, marks, path and git dir gone.
    fn reset(self: *GitMarks, s: *Side) void {
        if (s.run) |*p| gitstatus.cancel(self.io, self.alloc, p);
        s.marks.deinit(self.alloc);
        self.alloc.free(s.path);
        self.alloc.free(s.git_dir);
        s.* = .{};
    }
};

/// One side's marks as its rows draw them. The default is no marks.
pub const View = struct {
    marks: ?*const gitstatus.Marks = null,
    position: Position = .column,

    pub fn stateOf(self: View, entry: FileEntry) State {
        const m = self.marks orelse return .none;
        return if (entry.deleted) m.deletedState(entry.name) else m.get(entry.name);
    }
};

pub const markColor = gitstatus.markColor;

/// Where a row's name and mark go in a Name column `name_w` cells wide
/// starting at `name_col`: the name cut to fit (into `buf`), and the
/// mark's column, or null for a row without one. A mark takes two cells
/// off the name (a gap and itself), and only on rows that have one.
pub const NameLayout = struct {
    text: []const u8,
    mark: ?[]const u8 = null,
    mark_col: usize = 0,
};

pub fn nameLayout(buf: []u8, name: []const u8, state: State, position: Position, name_col: usize, name_w: usize) NameLayout {
    const gridlayout = @import("applib").gridlayout;
    const mark = state.mark() orelse return .{ .text = gridlayout.truncateToCols(buf, name, name_w) };
    if (name_w < 3) return .{ .text = gridlayout.truncateToCols(buf, name, name_w) };
    const text = gridlayout.truncateToCols(buf, name, name_w - 2);
    const col = switch (position) {
        .column => name_col + name_w - 1,
        .after_name => name_col + gridlayout.displayWidth(text) + 1,
    };
    return .{ .text = text, .mark = mark, .mark_col = col };
}
