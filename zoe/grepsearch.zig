// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Find in files, the searching half: ripgrep run in the background and
//! its results collected for the popup (`zoe/grepglue.zig` is the rest).
//!
//! **One run at a time.** Every edit to the pattern starts a new `Run`
//! (after `debounce_ms`), and starting one kills the one before: its
//! results are for a pattern nobody is looking at any more. A `Run` is
//! ripgrep's process, owned by the UI thread, and one reader thread that
//! feeds its `--json` output through the parser gw-grep uses too
//! (`applib/rg.zig`).
//! The reader publishes each file's hits as ripgrep finishes the file and
//! wakes the run loop (`InputListener.wake`), so results stream in while
//! a big tree is still being searched -- the same arrangement
//! `zoe/lsp.zig` has with a language server: the UI thread owns the
//! child, `kill` closes its stdout to unblock the reader, then `join`.
//!
//! The list itself (`Results`) and the argument building are plain data
//! with no process in them, so `tests/zoe_files_tests.zig` covers them
//! directly.

const std = @import("std");
const glyphwire = @import("glyphwire");
pub const rg = @import("applib").rg;

/// How long the pattern has to sit still before ripgrep runs. Short
/// enough to feel live, long enough that typing a word doesn't start and
/// kill a search per letter.
pub const debounce_ms: i64 = 150;

/// Matches past this are dropped and the run stopped, as gw-grep does: a
/// common word across a large tree is more hits than anyone reads, and
/// every one is a row to keep and draw.
pub const max_hits: usize = 2000;

/// Longest output line read whole. ripgrep's `--json` line carries the
/// matched line, so a minified file can make one enormous; past this the
/// line is skipped rather than ending the run.
const max_line_bytes: usize = 1 << 20;

pub const Case = enum {
    /// Case-insensitive unless the pattern has an uppercase letter
    /// (ripgrep's `--smart-case`).
    smart,
    sensitive,
    insensitive,

    /// Alt+C's step: smart, then sensitive, then insensitive.
    pub fn next(self: Case) Case {
        return switch (self) {
            .smart => .sensitive,
            .sensitive => .insensitive,
            .insensitive => .smart,
        };
    }

    /// What the prompt shows for it.
    pub fn label(self: Case) []const u8 {
        return switch (self) {
            .smart => "smart case",
            .sensitive => "match case",
            .insensitive => "ignore case",
        };
    }
};

pub const Options = struct {
    /// Alt+R: the pattern is literal text rather than a regex.
    fixed: bool = false,
    case: Case = .smart,
};

/// ripgrep's command line for `pattern` over `paths` (none: its working
/// directory). `.gitignore` and hidden files follow ripgrep's defaults.
/// The slice is owned; the strings in it are `pattern`, `paths` and
/// literals, borrowed.
pub fn argv(alloc: std.mem.Allocator, pattern: []const u8, opts: Options, paths: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, &.{ "rg", "--json" });
    try out.append(alloc, switch (opts.case) {
        .smart => "--smart-case",
        .sensitive => "--case-sensitive",
        .insensitive => "--ignore-case",
    });
    if (opts.fixed) try out.append(alloc, "--fixed-strings");
    // Sorted by path, so the list doesn't reshuffle from run to run with
    // ripgrep's thread scheduling. It costs ripgrep its parallelism,
    // which a popup over a working tree can afford.
    try out.appendSlice(alloc, &.{ "--sort", "path" });
    // The pattern after `--`, so one starting with `-` is a pattern.
    try out.append(alloc, "--");
    try out.append(alloc, pattern);
    try out.appendSlice(alloc, paths);
    return out.toOwnedSlice(alloc);
}

/// One row of the list: a match line, by where it sits in `Results.files`.
pub const Row = struct {
    file: u32,
    line: u32,
};

/// Everything the current run has found, in ripgrep's order, and the
/// flat row list the popup draws from.
pub const Results = struct {
    files: std.ArrayList(rg.FileHits) = .empty,
    rows: std.ArrayList(Row) = .empty,

    pub fn deinit(self: *Results, alloc: std.mem.Allocator) void {
        self.clear(alloc);
        self.files.deinit(alloc);
        self.rows.deinit(alloc);
    }

    pub fn clear(self: *Results, alloc: std.mem.Allocator) void {
        for (self.files.items) |f| f.deinit(alloc);
        self.files.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
    }

    /// Takes ownership of `more`, the files a run just published, and
    /// adds a row per match line. Context lines (there are none without
    /// `-A` / `-B`) get no row.
    pub fn append(self: *Results, alloc: std.mem.Allocator, more: []const rg.FileHits) !void {
        try self.files.ensureUnusedCapacity(alloc, more.len);
        for (more) |f| {
            const fi: u32 = @intCast(self.files.items.len);
            self.files.appendAssumeCapacity(f);
            for (f.lines, 0..) |l, li| {
                if (l.submatches.len == 0) continue;
                try self.rows.append(alloc, .{ .file = fi, .line = @intCast(li) });
            }
        }
    }

    pub fn count(self: *const Results) usize {
        return self.rows.items.len;
    }

    pub const Hit = struct {
        path: []const u8,
        line: *const rg.Line,
    };

    /// Row `i`'s file and line, borrowed until the next `clear`.
    pub fn hit(self: *const Results, i: usize) ?Hit {
        if (i >= self.rows.items.len) return null;
        const r = self.rows.items[i];
        const f = &self.files.items[r.file];
        return .{ .path = f.path, .line = &f.lines[r.line] };
    }
};

/// One ripgrep process and the thread reading it.
const Run = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    listener: ?*glyphwire.InputListener,
    child: std.process.Child,
    thread: std.Thread = undefined,

    mutex: std.Io.Mutex = .init,
    /// Files the reader has finished and the UI hasn't taken. Under
    /// `mutex`.
    inbox: std.ArrayList(rg.FileHits) = .empty,
    /// The reader is done: ripgrep's output ended or the hit cap was
    /// reached. Under `mutex`.
    done: bool = false,
    truncated: bool = false,

    fn readLoop(self: *Run, stdout: std.Io.File) void {
        var parser = rg.Parser.init(self.alloc, max_hits);
        defer parser.deinit();
        const buf = self.alloc.alloc(u8, max_line_bytes) catch {
            self.finish(&parser);
            return;
        };
        defer self.alloc.free(buf);
        var reader = stdout.readerStreaming(self.io, buf);
        while (!parser.truncated) {
            const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                    continue;
                },
                // The end, or `kill` closing the pipe under us.
                else => break,
            };
            parser.feedLine(line) catch break;
            if (parser.files.items.len > 0) self.publish(&parser, false);
        }
        self.finish(&parser);
    }

    fn finish(self: *Run, parser: *rg.Parser) void {
        parser.finish() catch {};
        self.publish(parser, true);
    }

    /// Hands the parser's finished files to the UI and wakes it.
    fn publish(self: *Run, parser: *rg.Parser, done: bool) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (parser.take()) |files| {
                defer self.alloc.free(files);
                self.inbox.appendSlice(self.alloc, files) catch {
                    for (files) |f| f.deinit(self.alloc);
                };
            } else |_| {}
            if (done) {
                self.done = true;
                self.truncated = parser.truncated;
            }
        }
        if (self.listener) |l| l.wake();
    }
};

/// What `Search.take` hands the UI each turn.
pub const Taken = struct {
    /// Owned by the caller now (`Results.append` takes them).
    files: []rg.FileHits,
    /// The run is over: no more is coming for this pattern.
    done: bool,
    /// It stopped at `max_hits`.
    truncated: bool,
};

/// The background search: at most one `Run` live.
pub const Search = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    listener: ?*glyphwire.InputListener,
    run: ?*Run = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, listener: ?*glyphwire.InputListener) Search {
        return .{ .alloc = alloc, .io = io, .listener = listener };
    }

    pub fn deinit(self: *Search) void {
        self.cancel();
    }

    pub fn running(self: *const Search) bool {
        return self.run != null;
    }

    /// Starts ripgrep on `pattern` in `cwd` over `paths`, killing any run
    /// still going. `error.RipgrepMissing` when `rg` can't be started.
    pub fn start(self: *Search, pattern: []const u8, opts: Options, cwd: []const u8, paths: []const []const u8) !void {
        self.cancel();
        const args = try argv(self.alloc, pattern, opts, paths);
        defer self.alloc.free(args);

        const r = try self.alloc.create(Run);
        errdefer self.alloc.destroy(r);
        r.* = .{
            .alloc = self.alloc,
            .io = self.io,
            .listener = self.listener,
            .child = std.process.spawn(self.io, .{
                .argv = args,
                .cwd = .{ .path = cwd },
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .ignore,
            }) catch return error.RipgrepMissing,
        };
        errdefer r.child.kill(self.io);
        r.thread = try std.Thread.spawn(.{}, Run.readLoop, .{ r, r.child.stdout.? });
        self.run = r;
    }

    /// Stops the run, if any, and throws away what it found and hasn't
    /// been taken.
    pub fn cancel(self: *Search) void {
        const r = self.run orelse return;
        self.run = null;
        // Closes ripgrep's stdout too, which is what ends the reader's
        // read so the join returns.
        r.child.kill(self.io);
        r.thread.join();
        destroy(r);
    }

    /// Whatever the run has published since the last call. Once it says
    /// `done`, the run is reaped and `running` is false.
    pub fn take(self: *Search) !Taken {
        const r = self.run orelse return .{ .files = &.{}, .done = true, .truncated = false };
        var out: Taken = undefined;
        {
            r.mutex.lockUncancelable(self.io);
            defer r.mutex.unlock(self.io);
            out = .{
                .files = try r.inbox.toOwnedSlice(self.alloc),
                .done = r.done,
                .truncated = r.truncated,
            };
        }
        if (out.done) {
            self.run = null;
            // The reader has returned (it set `done` last), so joining is
            // immediate. A run stopped at the cap still has ripgrep going.
            r.thread.join();
            if (out.truncated) r.child.kill(self.io) else _ = r.child.wait(self.io) catch {};
            destroy(r);
        }
        return out;
    }

    fn destroy(r: *Run) void {
        for (r.inbox.items) |f| f.deinit(r.alloc);
        r.inbox.deinit(r.alloc);
        r.alloc.destroy(r);
    }
};
