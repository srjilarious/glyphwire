// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Git states for paths scattered over many directories: the loose files
//! of a `gw-ls **/*.zig` and everything a `--tree` shows. One `git status`
//! runs per repository the paths are in, limited to those paths, where a
//! run per directory would start hundreds of processes for one listing.
//!
//! `add` every path, `start`, `finish`, then ask `state`. States go by
//! real path (`realPath`), since git resolves the working tree and a path
//! as typed may go through a symlink or `..`.

const std = @import("std");
const gitignore = @import("applib").gitignore;
const gitstatus = @import("applib").gitstatus;

pub const PathGit = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    /// Backs the paths; must outlive this.
    arena: std.mem.Allocator,
    /// By the working tree's top.
    repos: std.StringArrayHashMapUnmanaged(Repo) = .empty,
    /// Directories already looked up, by path as typed: null for one that
    /// can't be resolved. Many paths share one directory.
    dirs: std.StringHashMapUnmanaged(?Dir) = .empty,

    const Dir = struct { real: []const u8, top: ?[]const u8 };

    const Repo = struct {
        pathspecs: std.ArrayList([]const u8) = .empty,
        pending: ?gitstatus.Pending = null,
        marks: ?gitstatus.PathMarks = null,
    };

    pub fn init(io: std.Io, alloc: std.mem.Allocator, arena: std.mem.Allocator) PathGit {
        return .{ .io = io, .alloc = alloc, .arena = arena };
    }

    pub fn deinit(self: *PathGit) void {
        for (self.repos.values()) |*repo| {
            if (repo.pending) |*p| gitstatus.cancel(self.io, self.alloc, p);
            if (repo.marks) |*m| m.deinit();
        }
    }

    /// Has the next `start` cover `path`: a directory with everything in
    /// it (`is_dir`), or one file. A path outside any repository is
    /// ignored.
    pub fn add(self: *PathGit, path: []const u8, is_dir: bool) !void {
        const real = try self.realPath(path, is_dir) orelse return;
        const dir = (try self.lookUp(if (is_dir) path else parentOf(path))) orelse return;
        const top = dir.top orelse return;
        const gop = try self.repos.getOrPut(self.arena, top);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const below = relative(top, real) orelse return;
        try gop.value_ptr.pathspecs.append(self.arena, if (below.len == 0) "." else below);

        // A repository checked out inside the one we're in (a vendored
        // clone) doesn't know that the outer one ignores it: ask that too.
        const outer = ((try self.lookUp(".")) orelse return).top orelse return;
        const inner = relative(outer, top) orelse return;
        if (inner.len == 0) return;
        const outer_gop = try self.repos.getOrPut(self.arena, outer);
        if (!outer_gop.found_existing) outer_gop.value_ptr.* = .{};
        const specs = &outer_gop.value_ptr.pathspecs;
        for (specs.items) |spec| if (std.mem.eql(u8, spec, inner)) return;
        try specs.append(self.arena, inner);
    }

    /// Whether a repository `add` found ignores `real`. Goes by git where
    /// it answered for `real` itself, else by the `.gitignore` files from the repository's
    /// top down, so this works without `start` too.
    pub fn isIgnored(self: *const PathGit, real: []const u8, is_dir: bool) !bool {
        for (self.repos.keys(), self.repos.values()) |top, *repo| {
            const below = relative(top, real) orelse continue;
            if (below.len == 0) continue;
            if (repo.marks) |*marks| {
                switch (marks.get(below)) {
                    .ignored => return true,
                    // Git names an untracked directory without looking
                    // inside, so what it ignores in there isn't known yet.
                    .untracked => {},
                    else => continue,
                }
            }
            var ignores: gitignore.Stack = .{ .alloc = self.alloc };
            defer ignores.deinit();
            if (try self.pushAbove(&ignores, top, below)) return true;
            if (ignores.isIgnored(below, is_dir)) return true;
        }
        return false;
    }

    /// Pushes the `.gitignore` files that govern `real` (a listed
    /// directory) from above it, and returns its path from the
    /// repository's top, which those are relative to. Empty outside a
    /// repository. The caller pops.
    pub fn pushScope(self: *const PathGit, ignores: *gitignore.Stack, real: []const u8) ![]const u8 {
        var best: ?struct { top: []const u8, below: []const u8 } = null;
        for (self.repos.keys()) |top| {
            const below = relative(top, real) orelse continue;
            if (best == null or below.len < best.?.below.len) best = .{ .top = top, .below = below };
        }
        const b = best orelse return "";
        if (b.below.len > 0) _ = try self.pushAbove(ignores, b.top, b.below);
        return b.below;
    }

    /// Pushes the ignore files of `top` and every directory between it
    /// and `below`. True when one of those directories is itself ignored,
    /// and `below` with it.
    fn pushAbove(self: *const PathGit, ignores: *gitignore.Stack, top: []const u8, below: []const u8) !bool {
        _ = try ignores.pushDir(self.io, top, "");
        var ignored = false;
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, below, at, '/')) |slash| : (at = slash + 1) {
            const dir = below[0..slash];
            if (ignores.isIgnored(dir, true)) ignored = true;
            const path = try std.fs.path.join(self.alloc, &.{ top, dir });
            defer self.alloc.free(path);
            _ = try ignores.pushDir(self.io, path, dir);
        }
        return ignored;
    }

    /// Starts one git per repository. One that can't be started leaves
    /// its paths without a state.
    pub fn start(self: *PathGit) !void {
        for (self.repos.keys(), self.repos.values()) |top, *repo| {
            repo.pending = try gitstatus.start(self.io, self.alloc, top, repo.pathspecs.items);
        }
    }

    /// Reads every git started, all within `deadline_ms`
    /// (`gitstatus.finish`).
    pub fn finish(self: *PathGit, deadline_ms: i64) void {
        for (self.repos.values()) |*repo| {
            if (repo.pending) |*p| repo.marks = gitstatus.finishPaths(self.io, self.alloc, p, deadline_ms);
            repo.pending = null;
        }
    }

    /// The state of the entry at `real` (from `realPath`, or a path below
    /// one), or null when no git answered for it.
    pub fn state(self: *const PathGit, real: []const u8) ?gitstatus.State {
        // The innermost repository: one can sit inside another.
        var best: ?struct { below: []const u8, marks: *const gitstatus.PathMarks } = null;
        for (self.repos.keys(), self.repos.values()) |top, *repo| {
            const marks = if (repo.marks) |*m| m else continue;
            const below = relative(top, real) orelse continue;
            if (best == null or below.len < best.?.below.len) best = .{ .below = below, .marks = marks };
        }
        const b = best orelse return null;
        return if (b.below.len == 0) .none else b.marks.get(b.below);
    }

    /// `path` with its directory resolved, or null when that can't be. A
    /// path that isn't `is_dir` keeps its own name, so a symlink stays the
    /// link git tracks.
    pub fn realPath(self: *PathGit, path: []const u8, is_dir: bool) !?[]const u8 {
        if (is_dir) return ((try self.lookUp(path)) orelse return null).real;
        const dir = (try self.lookUp(parentOf(path))) orelse return null;
        return try std.fs.path.join(self.arena, &.{ dir.real, std.fs.path.basename(path) });
    }

    fn lookUp(self: *PathGit, dir: []const u8) !?Dir {
        const gop = try self.dirs.getOrPut(self.arena, dir);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.arena.dupe(u8, dir);
            gop.value_ptr.* = if (std.Io.Dir.cwd().realPathFileAlloc(self.io, dir, self.arena)) |real|
                .{ .real = real, .top = gitstatus.findTop(self.io, real) }
            else |_|
                null;
        }
        return gop.value_ptr.*;
    }
};

fn parentOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

/// `path` below `top` (empty for `top` itself), or null when it isn't.
fn relative(top: []const u8, path: []const u8) ?[]const u8 {
    const root = std.mem.trimEnd(u8, top, "/");
    if (!std.mem.startsWith(u8, path, root)) return null;
    const rest = path[root.len..];
    if (rest.len == 0) return rest;
    return if (rest[0] == '/') rest[1..] else null;
}
