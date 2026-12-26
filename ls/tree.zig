// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The model behind `gw-ls --tree`: the operands and what's below them as
//! nodes, before anything is drawn. `main.zig` draws it as an outline in
//! a window and as `├── ` lines anywhere else.
//!
//! **Operands.** Each one is placed by its path, so `*/*.mkv` (expanded by
//! the shell) comes out as the matched files under the directories they
//! are in, with nothing else from those directories. A directory operand
//! is listed whole, down to `Options.depth` levels. Leading directories
//! that hold nothing but one more directory are drawn as one row
//! (`/media/video/`), or an absolute path would start with a staircase.
//!
//! **Ignored entries.** What git ignores is left out and counted
//! (`Tree.hidden_files`, `hidden_dirs`) unless `Options.show_ignored`.
//! That goes for operands too: the shell expands `**/*.md` without
//! looking at `.gitignore`, and gw-ls can't tell those paths from typed
//! ones. A single operand is always shown, with everything in it, so
//! `gw-ls --tree zig-out` works. Whether an entry is ignored comes from
//! `git status` when it answered (`Options.git`), else from the
//! `.gitignore` files, so a slow or switched-off git doesn't dump
//! `zig-cache` on the screen.
//!
//! A symlink to a directory (which also means a link can't loop the tree)
//! and `.git` are listed but not opened, unless named.
//!
//! Every allocation comes from the arena given to `build`.

const std = @import("std");
const applib = @import("applib");
const entries = applib.entries;
const gitignore = applib.gitignore;
const gitstatus = applib.gitstatus;
const PathGit = @import("pathgit.zig").PathGit;

const FileEntry = entries.FileEntry;

pub const Options = struct {
    show_hidden: bool = false,
    /// Stat every entry, for `-l`.
    stat: bool = false,
    /// Levels shown below a directory operand, or null for all.
    depth: ?usize = null,
    /// Stop after this many entries (`Tree.truncated`), or null.
    max_entries: ?usize = null,
    /// Show what git ignores, and open such directories.
    show_ignored: bool = false,
    /// Has every operand `add`ed, and finished if git status is wanted.
    /// Null looks at `.gitignore` files from each operand down only.
    git: ?*PathGit = null,
};

pub const Operand = struct {
    path: []const u8,
    /// A directory to list. A symlink to one isn't, unless it was typed
    /// with a trailing `/`.
    is_dir: bool,
};

pub const Node = struct {
    entry: FileEntry,
    /// What the row shows: the entry's name, or several joined.
    label: []const u8,
    git: gitstatus.State = .none,
    /// Why a directory's contents are missing, or null.
    problem: ?anyerror = null,
    children: std.StringArrayHashMapUnmanaged(*Node) = .empty,

    /// A directory operand: listed whatever its depth or ignore state.
    listed: bool = false,
    /// An operand or on the way to one, so never left out.
    placed: bool = false,
    /// Only here to hold operands below it.
    implied: bool = false,
    /// The path to open it by.
    path: []const u8,
    /// The resolved path git's states go by, when there is one.
    real: ?[]const u8 = null,

    pub fn isDir(self: *const Node) bool {
        return self.entry.kind == .directory or self.listed;
    }
};

pub const Tree = struct {
    roots: []const *Node,
    /// `max_entries` was reached and entries are missing.
    truncated: bool,
    /// Ignored entries left out. What is in a directory left out isn't
    /// counted, since it was never read.
    hidden_files: usize,
    hidden_dirs: usize,
};

pub fn build(io: std.Io, arena: std.mem.Allocator, operands: []const Operand, opts: Options) !Tree {
    var b: Builder = .{ .io = io, .arena = arena, .opts = opts, .ignores = .{ .alloc = arena } };
    var top: std.StringArrayHashMapUnmanaged(*Node) = .empty;
    for (operands) |op| {
        if (operands.len > 1 and !opts.show_ignored and try b.operandIgnored(op)) {
            b.hide(op.is_dir);
            continue;
        }
        try b.place(&top, op);
    }
    for (top.values()) |node| {
        if (b.gitState(node)) |state| node.git = state;
        try b.expand(node, 0, "");
    }
    sortNodes(&top);
    for (top.values()) |*node| node.* = try b.merged(node.*);
    return .{
        .roots = top.values(),
        .truncated = b.truncated,
        .hidden_files = b.hidden_files,
        .hidden_dirs = b.hidden_dirs,
    };
}

const Builder = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    opts: Options,
    /// The `.gitignore` files in scope while `expand` goes down.
    ignores: gitignore.Stack,
    count: usize = 0,
    truncated: bool = false,
    hidden_files: usize = 0,
    hidden_dirs: usize = 0,

    fn operandIgnored(self: *Builder, op: Operand) !bool {
        const g = self.opts.git orelse return false;
        return g.isIgnored(try g.realPath(op.path, op.is_dir) orelse return false, op.is_dir);
    }

    /// Finds or makes the node for `op` and every directory leading to it.
    fn place(self: *Builder, top: *std.StringArrayHashMapUnmanaged(*Node), op: Operand) !void {
        var parts: std.ArrayList([]const u8) = .empty;
        if (std.mem.startsWith(u8, op.path, "/")) try parts.append(self.arena, "/");
        var it = std.mem.tokenizeScalar(u8, op.path, '/');
        while (it.next()) |part| {
            if (!std.mem.eql(u8, part, ".")) try parts.append(self.arena, part);
        }
        if (parts.items.len == 0) try parts.append(self.arena, ".");

        var siblings = top;
        var path: []const u8 = "";
        for (parts.items, 0..) |part, i| {
            path = try joinPath(self.arena, path, part);
            const last = i + 1 == parts.items.len;
            const gop = try siblings.getOrPut(self.arena, part);
            if (!gop.found_existing) {
                gop.value_ptr.* = try self.arena.create(Node);
                gop.value_ptr.*.* = try self.nodeAt(path, part);
                gop.value_ptr.*.implied = !last;
                gop.value_ptr.*.placed = true;
                self.count += 1;
            }
            const node = gop.value_ptr.*;
            if (last) {
                node.implied = false;
                if (op.is_dir) {
                    node.listed = true;
                    // Resolved through a `link/`, unlike `nodeAt`'s.
                    if (self.opts.git) |g| node.real = try g.realPath(op.path, true);
                }
            }
            siblings = &node.children;
        }
    }

    fn nodeAt(self: *Builder, path: []const u8, name: []const u8) !Node {
        var entry: FileEntry = entries.statPath(self.io, self.arena, path, self.opts.stat) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // It was there a moment ago (or its parent can't be searched):
            // keep the operands below it.
            else => .{
                .name = name,
                .kind = .directory,
                .link_target = null,
                .abs_path = try applib.homepath.absolute(self.io, self.arena, path),
            },
        };
        entry.name = name;
        var node: Node = .{ .entry = entry, .label = name, .path = path };
        if (self.opts.git) |g| {
            // `..` and `.` name a directory by where it is, not by a name
            // its parent holds.
            const dots = std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, "/");
            node.real = try g.realPath(path, dots);
        }
        return node;
    }

    /// Lists `node` when it is an operand or `levels` allow, then goes on
    /// below it. `rel` is its path as the `.gitignore` files in scope see
    /// it: from the repository's top, or from the last operand above it
    /// outside one.
    fn expand(self: *Builder, node: *Node, levels: usize, rel: []const u8) anyerror!void {
        // An operand starts afresh: its own depth, its own ignore files.
        const base = self.ignores.base;
        const frames = self.ignores.frames.items.len;
        defer {
            while (self.ignores.frames.items.len > frames) self.ignores.pop();
            self.ignores.base = base;
        }
        var here = rel;
        if (node.listed) {
            self.ignores.base = frames;
            here = "";
            if (node.real) |real| if (self.opts.git) |g| {
                here = try g.pushScope(&self.ignores, real);
                if (try g.isIgnored(real, true)) node.git = .ignored;
            };
        }
        const left = if (node.listed) self.opts.depth orelse std.math.maxInt(usize) else levels;

        if (left > 0) {
            _ = try self.ignores.pushDir(self.io, node.path, here);
            try self.list(node);
        }

        var kept: std.StringArrayHashMapUnmanaged(*Node) = .empty;
        for (node.children.values()) |child| {
            const child_rel = try joinPath(self.arena, here, child.entry.name);
            const is_dir = child.entry.kind == .directory;
            const known = self.gitState(child);
            if (known) |state| child.git = state;
            if (self.isIgnored(child, known, child_rel, is_dir)) {
                child.git = .ignored;
                // Everything in an ignored directory is ignored; one that
                // is shown anyway was asked for.
                if (!child.placed and !self.opts.show_ignored and node.git != .ignored) {
                    self.hide(is_dir);
                    self.count -= 1;
                    continue;
                }
            }
            // Never worth reading, and as good as ignored.
            const closed = std.mem.eql(u8, child.entry.name, ".git");
            if (closed) child.git = .ignored;
            if (is_dir or child.listed or child.children.count() > 0) {
                try self.expand(child, if (closed or !is_dir) 0 else left -| 1, child_rel);
            }
            try kept.put(self.arena, child.entry.name, child);
        }
        node.children = kept;
        sortNodes(&node.children);
    }

    fn gitState(self: *const Builder, node: *const Node) ?gitstatus.State {
        const g = self.opts.git orelse return null;
        return g.state(node.real orelse return null);
    }

    fn isIgnored(self: *const Builder, child: *const Node, known: ?gitstatus.State, rel: []const u8, is_dir: bool) bool {
        if (child.git == .ignored) return true;
        // To the repository around it, a repository nested in it is one
        // untracked directory, whose own ignore files it doesn't read.
        if (known) |state| if (state != .untracked) return false;
        return self.ignores.isIgnored(rel, is_dir);
    }

    fn hide(self: *Builder, is_dir: bool) void {
        if (is_dir) self.hidden_dirs += 1 else self.hidden_files += 1;
    }

    /// Adds `node`'s directory entries that aren't among its children yet.
    fn list(self: *Builder, node: *Node) !void {
        if (self.truncated) return;
        const found = entries.listDir(self.io, self.arena, node.path, .{
            .show_hidden = self.opts.show_hidden,
            .stat = self.opts.stat,
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            node.problem = err;
            return;
        };
        for (found) |entry| {
            const gop = try node.children.getOrPut(self.arena, entry.name);
            if (gop.found_existing) continue;
            if (self.opts.max_entries) |max| if (self.count >= max) {
                _ = node.children.pop();
                self.truncated = true;
                return;
            };
            self.count += 1;
            const child = try self.arena.create(Node);
            child.* = .{
                .entry = entry,
                .label = entry.name,
                .path = try joinPath(self.arena, node.path, entry.name),
                .real = if (node.real) |real| try joinPath(self.arena, real, entry.name) else null,
            };
            gop.value_ptr.* = child;
        }
    }

    /// `node`, or the first directory below it that has something to
    /// show, labelled with the whole way there.
    fn merged(self: *Builder, node: *Node) !*Node {
        var at = node;
        while (at.implied and at.children.count() == 1) {
            const only = at.children.values()[0];
            if (!only.isDir()) break;
            only.label = try joinPath(self.arena, at.label, only.label);
            at = only;
        }
        return at;
    }
};

fn joinPath(arena: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    if (a.len == 0) return b;
    const slash = if (std.mem.endsWith(u8, a, "/")) "" else "/";
    return std.mem.concat(arena, u8, &.{ a, slash, b });
}

/// gw-ls's name order (`entries.nameLessThan`), directories among files.
fn sortNodes(nodes: *std.StringArrayHashMapUnmanaged(*Node)) void {
    const Order = struct {
        keys: []const []const u8,
        pub fn lessThan(self: @This(), a: usize, b: usize) bool {
            return entries.nameLessThan(self.keys[a], self.keys[b]);
        }
    };
    nodes.sortUnstable(Order{ .keys = nodes.keys() });
}
