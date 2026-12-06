// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The git state of a listing's entries: ignored names draw dimmed, and
//! modified / staged / renamed / untracked / conflicted ones get a mark
//! after the name (see `ls/main.zig`).
//!
//! The state comes from `git status --porcelain=v2 -z --ignored=matching`,
//! one process per listed directory, pathspec-limited to that directory
//! so a listing deep in a big repository only pays for its own subtree.
//! Parsing git's own index format was the other option; a process is
//! far less code and always agrees with what `git status` says.
//!
//! The run is time-boxed (`ls.conf.lua` `git_timeout_ms`): gw-ls runs on
//! every `cd` the shell lists, so a slow repository must cost a missing
//! decoration, never a slow prompt. Past the deadline git is killed and
//! that listing draws without marks. A directory that isn't in a working
//! tree is found by walking up for `.git` first, so outside a repository
//! no process starts at all.
//!
//! A directory entry rolls up the worst state below it (conflict, then
//! modified, then staged, then untracked), since `ls` shows the
//! directory and not what's in it. Ignored doesn't roll up: a tracked
//! directory with a build output inside it isn't itself ignored.

const std = @import("std");

/// One entry's git state, ordered so `@max` picks the one to show: a
/// direct state, or what a directory rolls up from below.
pub const State = enum(u8) {
    none,
    ignored,
    untracked,
    /// Renamed in the index, nothing more since.
    renamed,
    /// Staged changes and a clean working tree.
    staged,
    /// Working-tree changes, staged or not.
    modified,
    /// An unmerged path.
    conflict,

    pub fn worse(a: State, b: State) State {
        return if (@intFromEnum(b) > @intFromEnum(a)) b else a;
    }

    /// What `self`, somewhere below a directory, makes the directory
    /// show. See the module doc on why ignored is dropped.
    pub fn rollup(self: State) State {
        return switch (self) {
            .ignored => .none,
            .renamed => .staged,
            else => self,
        };
    }

    /// The one-cell mark drawn after a name, or null for none.
    /// Ignored has none: it dims the name instead.
    pub fn mark(self: State) ?[]const u8 {
        return switch (self) {
            .none, .ignored => null,
            .untracked => "?",
            .renamed => "»",
            .staged => "✚",
            .modified => "●",
            .conflict => "✖",
        };
    }
};

/// The states of one directory's direct children, by name.
pub const Marks = struct {
    /// Keys owned.
    map: std.StringHashMapUnmanaged(State) = .empty,
    /// Set when the directory itself sits in an untracked or ignored
    /// directory: git reports only that ancestor, and every child
    /// shares its state.
    all: State = .none,

    pub fn get(self: *const Marks, name: []const u8) State {
        if (self.all != .none) return self.all;
        return self.map.get(name) orelse .none;
    }

    pub fn deinit(self: *Marks, alloc: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.map.deinit(alloc);
    }

    fn put(self: *Marks, alloc: std.mem.Allocator, name: []const u8, state: State) !void {
        if (state == .none) return;
        const gop = try self.map.getOrPut(alloc, name);
        if (gop.found_existing) {
            gop.value_ptr.* = gop.value_ptr.worse(state);
        } else {
            gop.key_ptr.* = alloc.dupe(u8, name) catch |err| {
                self.map.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = state;
        }
    }
};

/// Parses `git status --porcelain=v2 -z` output (paths relative to the
/// working tree's top) into the states of the children of the directory
/// at `prefix` -- its path from the top with a trailing `/`, or empty for
/// the top itself. Records outside `prefix` are skipped. Malformed
/// records are skipped too, rather than failing the whole listing.
pub fn parse(alloc: std.mem.Allocator, output: []const u8, prefix: []const u8) !Marks {
    var marks: Marks = .{};
    errdefer marks.deinit(alloc);

    var fields = std.mem.splitScalar(u8, output, 0);
    while (fields.next()) |record| {
        if (record.len < 2) continue;
        const parsed: struct { state: State, path: []const u8 } = switch (record[0]) {
            '1' => .{ .state = changed(record, false), .path = afterSpaces(record, 8) orelse continue },
            '2' => blk: {
                // A rename or copy carries its original path as the next
                // NUL-separated field; it says nothing about this listing.
                _ = fields.next();
                break :blk .{ .state = changed(record, true), .path = afterSpaces(record, 9) orelse continue };
            },
            'u' => .{ .state = .conflict, .path = afterSpaces(record, 10) orelse continue },
            '?' => .{ .state = .untracked, .path = afterSpaces(record, 1) orelse continue },
            '!' => .{ .state = .ignored, .path = afterSpaces(record, 1) orelse continue },
            else => continue, // `#` headers, anything newer than v2
        };
        try place(&marks, alloc, parsed.path, parsed.state, prefix);
    }
    return marks;
}

/// The state of an ordinary (`1`) or renamed/copied (`2`) record from its
/// `XY` field: X the index, Y the working tree, `.` for unchanged.
fn changed(record: []const u8, rename: bool) State {
    if (record.len < 4) return .none;
    const x = record[2];
    const y = record[3];
    if (y != '.') return .modified;
    if (rename and x == 'R') return .renamed;
    if (x != '.') return .staged;
    return .none;
}

/// What follows the `n`th space in `record`: the path, which may itself
/// hold spaces, so it is everything after the fixed fields.
fn afterSpaces(record: []const u8, n: usize) ?[]const u8 {
    var seen: usize = 0;
    for (record, 0..) |c, i| {
        if (c != ' ') continue;
        seen += 1;
        if (seen == n) return if (i + 1 < record.len) record[i + 1 ..] else null;
    }
    return null;
}

fn place(marks: *Marks, alloc: std.mem.Allocator, raw_path: []const u8, state: State, prefix: []const u8) !void {
    // Untracked and ignored directories come with a trailing `/`.
    const is_dir = std.mem.endsWith(u8, raw_path, "/");
    const path = if (is_dir) raw_path[0 .. raw_path.len - 1] else raw_path;

    if (!std.mem.startsWith(u8, path, prefix)) {
        // An untracked or ignored directory at or above the listed one:
        // everything listed shares its state.
        if (is_dir and (state == .untracked or state == .ignored) and
            std.mem.startsWith(u8, prefix, raw_path))
        {
            marks.all = marks.all.worse(state);
        }
        return;
    }
    const rest = path[prefix.len..];
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        try marks.put(alloc, rest[0..slash], state.rollup());
    } else {
        try marks.put(alloc, rest, state);
    }
}

/// The working tree `dir_real` (an absolute, resolved path) sits in: the
/// nearest ancestor-or-self holding a `.git` file or directory. Null
/// outside a repository, and inside a `.git` directory, where `git
/// status` has nothing to say about the entries.
pub fn findTop(io: std.Io, dir_real: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, dir_real, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, ".git")) return null;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cand: []const u8 = dir_real;
    while (true) {
        const probe = std.fmt.bufPrint(&buf, "{s}/.git", .{if (std.mem.eql(u8, cand, "/")) "" else cand}) catch return null;
        if (std.Io.Dir.cwd().statFile(io, probe, .{ .follow_symlinks = false })) |_| {
            return cand;
        } else |_| {}
        const parent = std.fs.path.dirname(cand) orelse return null;
        if (parent.len == cand.len) return null;
        cand = parent;
    }
}

/// `dir_real`'s path below `top` with a trailing `/`, or empty when they
/// are the same directory, into `buf`. What `parse` takes as `prefix`.
pub fn prefixOf(buf: []u8, top: []const u8, dir_real: []const u8) ?[]const u8 {
    if (dir_real.len == top.len) return buf[0..0];
    // `top` is "/" only for a repository at the filesystem root.
    const from = if (std.mem.eql(u8, top, "/")) 1 else top.len + 1;
    if (from > dir_real.len) return null;
    return std.fmt.bufPrint(buf, "{s}/", .{dir_real[from..]}) catch null;
}

/// A `git status` started by `start` and not yet read.
pub const Pending = struct {
    child: std.process.Child,
    /// `prefixOf` the listed directory, owned.
    prefix: []u8,
};

/// Starts `git status` in `dir` limited to `pathspecs` (names relative
/// to `dir`, taken literally), or returns null when `dir` isn't in a
/// working tree or git can't be started. `finish` it, or `cancel` it.
pub fn start(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, pathspecs: []const []const u8) !?Pending {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, dir, alloc) catch return null;
    defer alloc.free(real);
    const top = findTop(io, real) orelse return null;
    var prefix_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const prefix = try alloc.dupe(u8, prefixOf(&prefix_buf, top, real) orelse return null);
    errdefer alloc.free(prefix);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{
        "git",
        // A listing must not take `index.lock` from under a running git
        // command: the same flag shell prompts use.
        "--no-optional-locks",
        "--literal-pathspecs",
        "-C",
        dir,
        "status",
        "--porcelain=v2",
        "-z",
        "--ignored=matching",
        "--untracked-files=normal",
        "--",
    });
    try argv.appendSlice(alloc, pathspecs);

    const child = std.process.spawn(io, .{
        .argv = argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch {
        alloc.free(prefix);
        return null;
    };
    return .{ .child = child, .prefix = prefix };
}

/// Reads `p`'s output until git exits or the clock passes `deadline_ms`
/// (`std.Io.Timestamp.now(io, .awake).toMilliseconds()` units), and
/// parses it. Null past the deadline, when git fails (not a repository
/// after all, an old git), or on a read error. Always reaps git and
/// frees `p`.
pub fn finish(io: std.Io, alloc: std.mem.Allocator, p: *Pending, deadline_ms: i64) ?Marks {
    defer alloc.free(p.prefix);
    const output = readUntil(io, alloc, p.child.stdout.?.handle, deadline_ms) orelse {
        p.child.kill(io);
        return null;
    };
    defer alloc.free(output);
    const term = p.child.wait(io) catch return null;
    if (!term.success()) return null;
    return parse(alloc, output, p.prefix) catch null;
}

/// Kills and reaps a `start`ed git without reading it.
pub fn cancel(io: std.Io, alloc: std.mem.Allocator, p: *Pending) void {
    alloc.free(p.prefix);
    p.child.kill(io);
}

/// Everything on `fd` up to end of file, or null if `deadline_ms` comes
/// first or the read fails. Polls so a stuck git can't hold the listing.
fn readUntil(io: std.Io, alloc: std.mem.Allocator, fd: std.posix.fd_t, deadline_ms: i64) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const left = deadline_ms - std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (left <= 0) {
            out.deinit(alloc);
            return null;
        }
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, @intCast(@min(left, std.math.maxInt(i32)))) catch {
            out.deinit(alloc);
            return null;
        };
        if (ready == 0) continue; // timed out: the loop's check ends it
        const n = std.posix.read(fd, &chunk) catch {
            out.deinit(alloc);
            return null;
        };
        if (n == 0) return out.toOwnedSlice(alloc) catch {
            out.deinit(alloc);
            return null;
        };
        out.appendSlice(alloc, chunk[0..n]) catch {
            out.deinit(alloc);
            return null;
        };
    }
}
