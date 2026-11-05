// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The file operations behind salacommander's F2/F5/F6/F7/F8 and zoe's
//! sidebar `p`: rename, copy, move, make directory, move to
//! the trash and delete, run synchronously over absolute paths.
//!
//! No UI lives here. Whatever needs a person -- "the target exists,
//! overwrite it?", "this one failed, carry on?", "how far along are we?"
//! -- goes out through `Hooks`, so the same `Operation` runs under
//! salacommander's modal dialogs, under zoe's one-line prompts, under a test that answers every question
//! from a script, or on salacommander's background queue
//! (`salacommander/opqueue.zig`), a worker thread that forwards the
//! questions to the UI.
//!
//! An operation handed a `Control` can be paused, resumed and cancelled
//! from another thread, and reports how far along it is there: the
//! entries and bytes it means to get through (counted before it starts)
//! and those it has. With one, files are copied a chunk at a time so a
//! pause or a cancel takes hold inside a large one, and a cancelled copy
//! leaves no half-written file behind.
//!
//! Destination rules follow Midnight Commander: when `dest` is an existing
//! directory every source lands inside it under its own name; otherwise a
//! single source is copied/moved *to* `dest` (which is how F6 renames), and
//! several sources with a non-directory `dest` is an error.

const std = @import("std");
const fsops = @import("fsops.zig");
const trash_mod = @import("trash.zig");

pub const Kind = enum {
    copy,
    move,
    /// F8: to the freedesktop trash (`applib/trash.zig`), where the
    /// desktop's trash can can restore it from.
    trash,
    /// Shift+F8: gone for good.
    delete,
    /// F1's attribute changes. They report through the same `Hooks`, but
    /// run as an `attrs.Operation`, never an `Operation` here.
    chmod,
    chown,

    /// The verb for dialogs and progress lines: "Copy", "Move", "Delete".
    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .copy => "Copy",
            .move => "Move",
            .trash => "Trash",
            .delete => "Delete",
            .chmod => "Change mode",
            .chown => "Change owner",
        };
    }
};

/// What to do about a destination that already exists.
pub const Conflict = enum {
    overwrite,
    skip,
    /// Overwrite this one and every later conflict without asking.
    overwrite_all,
    /// Skip this one and every later conflict without asking.
    skip_all,
    /// Stop the whole operation here.
    cancel,
};

/// What to do with an entry that can't go to the trash -- there's no
/// trash on its filesystem we can use, or it's in a trash already.
pub const NoTrash = enum {
    /// Delete this one outright instead.
    delete,
    /// Leave it where it is.
    skip,
    /// Delete this one and every later one that can't be trashed.
    delete_all,
    /// Leave this one and every later one.
    skip_all,
    /// Stop the whole operation here.
    cancel,
};

pub const Hooks = struct {
    ctx: *anyopaque,
    /// `dest` exists and `src` would replace it.
    onConflict: *const fn (ctx: *anyopaque, src: []const u8, dest: []const u8) Conflict,
    /// About to start top-level source `index` of `total`.
    onProgress: *const fn (ctx: *anyopaque, kind: Kind, index: usize, total: usize, path: []const u8) void,
    /// `path` failed with `err`. Return true to carry on with the rest,
    /// false to stop.
    onError: *const fn (ctx: *anyopaque, path: []const u8, err: anyerror) bool,
    /// `path` can't be moved to the trash, for the reason `err` gives
    /// (`error.NoTrash`, `error.InTrash`). Only a `.trash` operation asks,
    /// so callers that never run one can leave it skipping.
    onNoTrash: *const fn (ctx: *anyopaque, path: []const u8, err: anyerror) NoTrash = skipNoTrash,
};

fn skipNoTrash(_: *anyopaque, _: []const u8, _: anyerror) NoTrash {
    return .skip;
}

/// Hooks that never ask: conflicts are skipped, errors are skipped and
/// counted, progress goes nowhere. For tests and for callers that want a
/// best-effort run.
pub const quiet_hooks: Hooks = .{
    .ctx = @ptrCast(@constCast(&quiet_ctx)),
    .onConflict = struct {
        fn f(_: *anyopaque, _: []const u8, _: []const u8) Conflict {
            return .skip;
        }
    }.f,
    .onProgress = struct {
        fn f(_: *anyopaque, _: Kind, _: usize, _: usize, _: []const u8) void {}
    }.f,
    .onError = struct {
        fn f(_: *anyopaque, _: []const u8, _: anyerror) bool {
            return true;
        }
    }.f,
};
const quiet_ctx: u8 = 0;

pub const Result = struct {
    /// Files, links and directories copied, moved or deleted -- counted per
    /// item actually written or removed, not per top-level source.
    done: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
    cancelled: bool = false,
    /// The first error seen, for a one-line summary.
    first_error: ?anyerror = null,
};

pub const Error = error{
    /// Several sources, and `dest` isn't a directory to put them in.
    DestNotDirectory,
    /// A directory copied or moved into itself or one of its own
    /// subdirectories.
    DestInsideSource,
};

/// Pause, resume and cancel for an operation running on another thread,
/// and the progress it has made. Every field is safe to read from any
/// thread while the operation runs; `checkpoint` is the operation's side.
pub const Control = struct {
    state: std.atomic.Value(State) = .init(.running),
    /// Counting what there is to do, before any of it is done.
    scanning: std.atomic.Value(bool) = .init(false),
    /// What `items_done` counts depends on the kind: every entry for a
    /// copy or a delete, each top-level source for a move or a trash (a
    /// rename takes a whole tree at once).
    items_total: std.atomic.Value(u64) = .init(0),
    items_done: std.atomic.Value(u64) = .init(0),
    /// Regular files' sizes, for a copy only. A move that falls back to
    /// copying counts its bytes as done with no total to measure them
    /// against, so `fraction` goes by items there.
    bytes_total: std.atomic.Value(u64) = .init(0),
    bytes_done: std.atomic.Value(u64) = .init(0),
    /// The entry being worked on, for showing; see `currentName`.
    current_mutex: std.Io.Mutex = .init,
    current_buf: [256]u8 = undefined,
    current_len: usize = 0,

    pub const State = enum(u8) { running, paused, cancelled };

    /// How long a paused operation sleeps between looks at `state`.
    pub const pause_poll_ms = 50;

    pub fn pause(self: *Control) void {
        _ = self.state.cmpxchgStrong(.running, .paused, .acq_rel, .acquire);
    }

    pub fn @"resume"(self: *Control) void {
        _ = self.state.cmpxchgStrong(.paused, .running, .acq_rel, .acquire);
    }

    /// Final: a cancelled operation stops at its next checkpoint, paused
    /// or not, and can't be resumed.
    pub fn cancel(self: *Control) void {
        self.state.store(.cancelled, .release);
    }

    pub fn isPaused(self: *const Control) bool {
        return self.state.load(.acquire) == .paused;
    }

    pub fn isCancelled(self: *const Control) bool {
        return self.state.load(.acquire) == .cancelled;
    }

    /// Where the operation lets itself be stopped: waits out a pause,
    /// and answers a cancel with `error.Cancelled`.
    pub fn checkpoint(self: *Control, io: std.Io) error{Cancelled}!void {
        while (true) switch (self.state.load(.acquire)) {
            .running => return,
            .cancelled => return error.Cancelled,
            .paused => std.Io.sleep(io, .fromMilliseconds(pause_poll_ms), .awake) catch return error.Cancelled,
        };
    }

    /// Records `path`'s base name as the entry being worked on.
    pub fn setCurrent(self: *Control, io: std.Io, path: []const u8) void {
        const name = std.fs.path.basename(path);
        self.current_mutex.lockUncancelable(io);
        defer self.current_mutex.unlock(io);
        const n = @min(name.len, self.current_buf.len);
        @memcpy(self.current_buf[0..n], name[0..n]);
        self.current_len = n;
    }

    /// The entry being worked on, copied into `buf` (it can change the
    /// moment the lock is let go).
    pub fn currentName(self: *Control, io: std.Io, buf: []u8) []const u8 {
        self.current_mutex.lockUncancelable(io);
        defer self.current_mutex.unlock(io);
        const n = @min(self.current_len, buf.len);
        @memcpy(buf[0..n], self.current_buf[0..n]);
        return buf[0..n];
    }

    /// How far along, 0..1: by bytes where there is a byte total, by
    /// items otherwise. Null while there's nothing to measure against.
    pub fn fraction(self: *const Control) ?f64 {
        const bt = self.bytes_total.load(.acquire);
        if (bt > 0) return ratio(self.bytes_done.load(.acquire), bt);
        const it = self.items_total.load(.acquire);
        if (it > 0) return ratio(self.items_done.load(.acquire), it);
        return null;
    }

    fn ratio(done: u64, total: u64) f64 {
        const d: f64 = @floatFromInt(@min(done, total));
        return d / @as(f64, @floatFromInt(total));
    }
};

/// How much of a file a controlled copy moves between checkpoints. Big
/// enough that copy_file_range does real work per call, small enough
/// that a pause is felt within a moment on a slow disk.
pub const copy_chunk_bytes = 1 << 20;

pub const Operation = struct {
    kind: Kind,
    /// Absolute paths. Borrowed.
    sources: []const []const u8,
    /// Absolute path; ignored for `.trash` and `.delete`. Borrowed.
    dest: []const u8 = "",
    /// Which trash, and the date to file things under. Required for
    /// `.trash`, ignored otherwise.
    trash: ?trash_mod.Options = null,
    /// Pause/cancel and progress from another thread. With one, a copy
    /// or a delete first counts what it is about to go through.
    control: ?*Control = null,

    pub fn run(self: Operation, io: std.Io, alloc: std.mem.Allocator, hooks: Hooks) Result {
        var runner: Runner = .{ .io = io, .alloc = alloc, .hooks = hooks, .control = self.control };
        if (self.control) |c| {
            measure(io, alloc, self, c) catch {
                runner.result.cancelled = true;
                return runner.result;
            };
        }
        runner.runAll(self);
        return runner.result;
    }
};

/// Fills in `c`'s totals for `op`: every entry beneath the sources (and,
/// for a copy, every regular file's size), or just the sources for a
/// move or a trash. What it can't read simply isn't counted; the run
/// proper reports it. Stops early on a cancel.
pub fn measure(io: std.Io, alloc: std.mem.Allocator, op: Operation, c: *Control) error{Cancelled}!void {
    switch (op.kind) {
        .move, .trash => {
            c.items_total.store(op.sources.len, .release);
            return;
        },
        .copy, .delete => {},
        .chmod, .chown => return,
    }
    c.scanning.store(true, .release);
    defer c.scanning.store(false, .release);
    for (op.sources) |src| try measureTree(io, alloc, c, src, op.kind == .copy);
}

fn measureTree(io: std.Io, alloc: std.mem.Allocator, c: *Control, path: []const u8, bytes: bool) error{Cancelled}!void {
    try c.checkpoint(io);
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return;
    _ = c.items_total.fetchAdd(1, .acq_rel);
    switch (st.kind) {
        .directory => {
            var dir = cwd.openDir(io, path, .{ .iterate = true }) catch return;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch return) |entry| {
                const child = std.fs.path.join(alloc, &.{ path, entry.name }) catch return;
                defer alloc.free(child);
                try measureTree(io, alloc, c, child, bytes);
            }
        },
        .file => if (bytes) {
            _ = c.bytes_total.fetchAdd(st.size, .acq_rel);
        },
        else => {},
    }
}

/// F7, F2 and F2's name check. They live in `applib` because zoe's
/// sidebar offers the same three in place; see `applib/fsops.zig`.
pub const makeDir = fsops.makeDir;
pub const checkNewName = fsops.checkNewName;
pub const renameInDir = fsops.renameInDir;

/// Where `src` lands when copied or moved to `dest`, per the MC rules in
/// the module doc. Caller owns the result.
pub fn targetPath(io: std.Io, alloc: std.mem.Allocator, src: []const u8, dest: []const u8, source_count: usize) ![]u8 {
    if (isDirectory(io, dest)) return std.fs.path.join(alloc, &.{ dest, std.fs.path.basename(src) });
    if (source_count > 1) return error.DestNotDirectory;
    return alloc.dupe(u8, dest);
}

/// True when `child` is `parent` itself or somewhere beneath it. Both are
/// absolute and normalized; the check is on whole path components, so
/// `/a/bc` is not inside `/a/b`.
pub fn isWithin(child: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (child.len == parent.len) return true;
    if (parent.len > 0 and parent[parent.len - 1] == '/') return true;
    return child[parent.len] == '/';
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

const Policy = enum { ask, overwrite_all, skip_all };
const NoTrashPolicy = enum { ask, delete_all, skip_all };

const Runner = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    hooks: Hooks,
    control: ?*Control = null,
    result: Result = .{},
    policy: Policy = .ask,
    no_trash_policy: NoTrashPolicy = .ask,

    const Stop = error{Cancelled};

    fn runAll(self: *Runner, op: Operation) void {
        for (op.sources, 0..) |src, i| {
            self.hooks.onProgress(self.hooks.ctx, op.kind, i, op.sources.len, src);
            const outcome = switch (op.kind) {
                .trash => self.trashOne(op.trash.?, src),
                .delete => if (self.control != null) self.deleteWalk(src) else self.deleteOne(src),
                .copy, .move => self.transferOne(op, src),
                .chmod, .chown => unreachable,
            };
            outcome catch {
                self.result.cancelled = true;
                return;
            };
            if (op.kind == .move or op.kind == .trash) self.countItem();
        }
    }

    /// A `Control` checkpoint, also naming `path` as the entry at hand.
    /// Free without a control.
    fn checkpoint(self: *Runner, path: []const u8) Stop!void {
        const c = self.control orelse return;
        try c.checkpoint(self.io);
        c.setCurrent(self.io, path);
    }

    fn countItem(self: *Runner) void {
        if (self.control) |c| _ = c.items_done.fetchAdd(1, .acq_rel);
    }

    /// `deleteOne` an entry at a time, so a pause or a cancel can take
    /// hold partway through a big tree. A directory whose contents
    /// didn't all go is left, without a second failure for it.
    fn deleteWalk(self: *Runner, path: []const u8) Stop!void {
        _ = try self.deleteEntry(path);
    }

    /// True when `path` is gone.
    fn deleteEntry(self: *Runner, path: []const u8) Stop!bool {
        try self.checkpoint(path);
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| {
            try self.fail(path, err);
            return false;
        };
        if (st.kind == .directory) {
            var emptied = true;
            {
                var dir = cwd.openDir(self.io, path, .{ .iterate = true }) catch |err| {
                    try self.fail(path, err);
                    return false;
                };
                defer dir.close(self.io);
                var it = dir.iterate();
                while (it.next(self.io) catch |err| {
                    try self.fail(path, err);
                    return false;
                }) |entry| {
                    const child = std.fs.path.join(self.alloc, &.{ path, entry.name }) catch |err| {
                        try self.fail(path, err);
                        return false;
                    };
                    defer self.alloc.free(child);
                    if (!try self.deleteEntry(child)) emptied = false;
                }
            }
            if (!emptied) return false;
            cwd.deleteDir(self.io, path) catch |err| {
                try self.fail(path, err);
                return false;
            };
        } else {
            cwd.deleteFile(self.io, path) catch |err| {
                try self.fail(path, err);
                return false;
            };
        }
        self.result.done += 1;
        self.countItem();
        return true;
    }

    /// `src` to `dest` a chunk at a time, with a checkpoint between
    /// chunks, through a temporary file that only replaces `dest` once
    /// it is whole: a cancel (or a failure) leaves nothing behind. The
    /// same steps as `Dir.copyFile`, which is what runs without a
    /// control.
    fn copyFileChunked(self: *Runner, src: []const u8, dest: []const u8) (Stop || std.Io.Dir.CopyFileError)!void {
        const cwd = std.Io.Dir.cwd();
        const c = self.control orelse return cwd.copyFile(src, cwd, dest, self.io, .{});

        const file = try cwd.openFile(self.io, src, .{});
        var reader: std.Io.File.Reader = .init(file, self.io, &.{});
        defer reader.file.close(self.io);
        const st = try reader.file.stat(self.io);
        reader.size = st.size;

        var atomic = try cwd.createFileAtomic(self.io, dest, .{ .permissions = st.permissions, .replace = true });
        defer atomic.deinit(self.io);
        // Only used when the kernel can't copy fd to fd itself.
        var buf: [64 * 1024]u8 = undefined;
        var writer = atomic.file.writer(self.io, &buf);

        while (true) {
            try c.checkpoint(self.io);
            const n = writer.interface.sendFileAll(&reader, .limited(copy_chunk_bytes)) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                error.WriteFailed => return writer.err.?,
            };
            _ = c.bytes_done.fetchAdd(n, .acq_rel);
            if (n < copy_chunk_bytes) break;
        }
        try writer.flush();
        try c.checkpoint(self.io);
        try atomic.replace(self.io);
    }

    /// Records a failure and asks whether to go on. `Stop` means no.
    fn fail(self: *Runner, path: []const u8, err: anyerror) Stop!void {
        self.result.failed += 1;
        if (self.result.first_error == null) self.result.first_error = err;
        if (!self.hooks.onError(self.hooks.ctx, path, err)) return error.Cancelled;
    }

    fn deleteOne(self: *Runner, path: []const u8) Stop!void {
        std.Io.Dir.cwd().deleteTree(self.io, path) catch |err| return self.fail(path, err);
        self.result.done += 1;
    }

    /// Moves `path` to the trash. One the trash can't take is put to
    /// `onNoTrash` (or a standing answer to it) instead of failing, since
    /// deleting it outright may be just what was wanted.
    fn trashOne(self: *Runner, opts: trash_mod.Options, path: []const u8) Stop!void {
        trash_mod.moveToTrash(self.io, self.alloc, path, opts) catch |err| switch (err) {
            error.NoTrash, error.InTrash => {
                if (!try self.resolveNoTrash(path, err)) return;
                return self.deleteOne(path);
            },
            else => return self.fail(path, err),
        };
        self.result.done += 1;
    }

    /// Asks (or applies a standing answer) whether an entry the trash
    /// can't take may be deleted outright. True means delete it.
    fn resolveNoTrash(self: *Runner, path: []const u8, err: anyerror) Stop!bool {
        switch (self.no_trash_policy) {
            .delete_all => return true,
            .skip_all => {
                self.result.skipped += 1;
                return false;
            },
            .ask => {},
        }
        switch (self.hooks.onNoTrash(self.hooks.ctx, path, err)) {
            .delete => return true,
            .delete_all => {
                self.no_trash_policy = .delete_all;
                return true;
            },
            .skip => {
                self.result.skipped += 1;
                return false;
            },
            .skip_all => {
                self.no_trash_policy = .skip_all;
                self.result.skipped += 1;
                return false;
            },
            .cancel => return error.Cancelled,
        }
    }

    fn transferOne(self: *Runner, op: Operation, src: []const u8) Stop!void {
        const dest = targetPath(self.io, self.alloc, src, op.dest, op.sources.len) catch |err| return self.fail(src, err);
        defer self.alloc.free(dest);

        if (std.mem.eql(u8, src, dest)) return self.fail(src, error.PathAlreadyExists);
        if (isDirectory(self.io, src) and isWithin(dest, src)) return self.fail(src, Error.DestInsideSource);

        switch (op.kind) {
            .copy => try self.copyTree(src, dest),
            .move => try self.moveTree(src, dest),
            .trash, .delete, .chmod, .chown => unreachable,
        }
    }

    /// Asks (or applies a standing answer) whether `dest` may be replaced.
    /// True means go ahead.
    fn resolveConflict(self: *Runner, src: []const u8, dest: []const u8) Stop!bool {
        switch (self.policy) {
            .overwrite_all => return true,
            .skip_all => {
                self.result.skipped += 1;
                return false;
            },
            .ask => {},
        }
        switch (self.hooks.onConflict(self.hooks.ctx, src, dest)) {
            .overwrite => return true,
            .overwrite_all => {
                self.policy = .overwrite_all;
                return true;
            },
            .skip => {
                self.result.skipped += 1;
                return false;
            },
            .skip_all => {
                self.policy = .skip_all;
                self.result.skipped += 1;
                return false;
            },
            .cancel => return error.Cancelled,
        }
    }

    /// Copies `src` to `dest`, recursing into directories. A directory
    /// that already exists at `dest` is merged into rather than treated as
    /// a conflict; files and links inside it conflict one by one.
    fn copyTree(self: *Runner, src: []const u8, dest: []const u8) Stop!void {
        try self.checkpoint(src);
        defer self.countItem();
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(self.io, src, .{ .follow_symlinks = false }) catch |err| return self.fail(src, err);
        switch (st.kind) {
            .directory => {
                if (!isDirectory(self.io, dest)) {
                    if (exists(self.io, dest)) {
                        if (!try self.resolveConflict(src, dest)) return;
                        cwd.deleteTree(self.io, dest) catch |err| return self.fail(dest, err);
                    }
                    cwd.createDir(self.io, dest, st.permissions) catch |err| return self.fail(dest, err);
                    self.result.done += 1;
                }
                var dir = cwd.openDir(self.io, src, .{ .iterate = true }) catch |err| return self.fail(src, err);
                defer dir.close(self.io);
                var it = dir.iterate();
                while (it.next(self.io) catch |err| return self.fail(src, err)) |entry| {
                    const child_src = std.fs.path.join(self.alloc, &.{ src, entry.name }) catch |err| return self.fail(src, err);
                    defer self.alloc.free(child_src);
                    const child_dest = std.fs.path.join(self.alloc, &.{ dest, entry.name }) catch |err| return self.fail(src, err);
                    defer self.alloc.free(child_dest);
                    try self.copyTree(child_src, child_dest);
                }
            },
            .sym_link => {
                if (exists(self.io, dest)) {
                    if (!try self.resolveConflict(src, dest)) return;
                    cwd.deleteTree(self.io, dest) catch |err| return self.fail(dest, err);
                }
                var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const len = cwd.readLink(self.io, src, &buf) catch |err| return self.fail(src, err);
                cwd.symLink(self.io, buf[0..len], dest, .{}) catch |err| return self.fail(dest, err);
                self.result.done += 1;
            },
            else => {
                if (exists(self.io, dest)) {
                    if (!try self.resolveConflict(src, dest)) return;
                    // A directory in the way isn't replaced by `copyFile`.
                    if (isDirectory(self.io, dest)) cwd.deleteTree(self.io, dest) catch |err| return self.fail(dest, err);
                }
                self.copyFileChunked(src, dest) catch |err| switch (err) {
                    error.Cancelled => return error.Cancelled,
                    else => return self.fail(src, err),
                };
                self.result.done += 1;
            },
        }
    }

    /// Moves `src` to `dest`: a rename when it can be one, else a copy
    /// followed by deleting the source -- but only when the copy finished
    /// with nothing skipped or failed, so a partial move never loses the
    /// files it didn't get to.
    fn moveTree(self: *Runner, src: []const u8, dest: []const u8) Stop!void {
        const cwd = std.Io.Dir.cwd();
        const src_is_dir = isDirectory(self.io, src);
        const dest_exists = exists(self.io, dest);

        // A directory onto an existing directory merges, which rename
        // can't do; everything else may try a rename first.
        if (!(src_is_dir and dest_exists and isDirectory(self.io, dest))) {
            if (dest_exists) {
                if (!try self.resolveConflict(src, dest)) return;
                if (isDirectory(self.io, dest) != src_is_dir) {
                    cwd.deleteTree(self.io, dest) catch |err| return self.fail(dest, err);
                }
            }
            if (std.Io.Dir.rename(cwd, src, cwd, dest, self.io)) {
                self.result.done += 1;
                return;
            } else |err| switch (err) {
                // Another filesystem, or a directory whose target couldn't
                // simply be replaced: fall back to copy + delete.
                error.CrossDevice, error.DirNotEmpty, error.IsDir, error.NotDir => {},
                else => return self.fail(src, err),
            }
        }

        const before = self.result;
        // The conflict (if any) was answered above; don't ask twice.
        const saved = self.policy;
        if (dest_exists and !src_is_dir) self.policy = .overwrite_all;
        const copied = self.copyTree(src, dest);
        self.policy = saved;
        try copied;
        if (self.result.skipped != before.skipped or self.result.failed != before.failed) return;
        cwd.deleteTree(self.io, src) catch |err| return self.fail(src, err);
    }
};
