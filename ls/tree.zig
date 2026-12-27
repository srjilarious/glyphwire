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
//! **What isn't opened.** A symlink to a directory (which also means a
//! link can't loop the tree), a directory git ignores, and `.git` are
//! listed but not opened. Naming one on the command line opens it, and
//! inside an ignored directory named that way everything is. Whether a
//! directory is ignored comes from `git status` when it answered
//! (`Options.git`), else from the `.gitignore` files met on the way down,
//! so a slow or switched-off git doesn't dump `zig-cache` on the screen.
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
    /// Finished git runs covering the operands, or null for none.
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
};

pub fn build(io: std.Io, arena: std.mem.Allocator, operands: []const Operand, opts: Options) !Tree {
    var b: Builder = .{ .io = io, .arena = arena, .opts = opts, .ignores = .{ .alloc = arena } };
    var top: std.StringArrayHashMapUnmanaged(*Node) = .empty;
    for (operands) |op| try b.place(&top, op);
    for (top.values()) |node| try b.expand(node, 0, "");
    sortNodes(&top);
    for (top.values()) |*node| node.* = try b.merged(node.*);
    return .{ .roots = top.values(), .truncated = b.truncated };
}

const Builder = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    opts: Options,
    /// The `.gitignore` files in scope while `expand` goes down.
    ignores: gitignore.Stack,
    count: usize = 0,
    truncated: bool = false,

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
    /// below it. `rel` is its path from the last operand above it, which
    /// the `.gitignore` files in scope are relative to.
    fn expand(self: *Builder, node: *Node, levels: usize, rel: []const u8) anyerror!void {
        // An operand starts afresh: its own depth, its own ignore files.
        const base = self.ignores.base;
        defer self.ignores.base = base;
        if (node.listed) self.ignores.base = self.ignores.frames.items.len;
        const here = if (node.listed) "" else rel;
        const left = if (node.listed) self.opts.depth orelse std.math.maxInt(usize) else levels;

        if (node.real) |real| {
            if (self.opts.git) |g| node.git = g.state(real) orelse node.git;
        }

        const pushed = left > 0 and try self.ignores.pushDir(self.io, node.path, here);
        defer if (pushed) self.ignores.pop();
        if (left > 0) try self.list(node);

        for (node.children.values()) |child| {
            const child_rel = try joinPath(self.arena, here, child.entry.name);
            if (child.real) |real| {
                if (self.opts.git) |g| child.git = g.state(real) orelse .none;
            }
            const is_dir = child.entry.kind == .directory;
            const closed = is_dir and self.staysClosed(node, child, child_rel);
            if (is_dir or child.listed or child.children.count() > 0) {
                try self.expand(child, if (closed or !is_dir) 0 else left -| 1, child_rel);
            }
        }
        sortNodes(&node.children);
    }

    /// Whether `child`, a directory `node` lists, is shown without its
    /// contents. Marks one ignored that only a `.gitignore` says is, so it
    /// is dimmed the same.
    fn staysClosed(self: *Builder, node: *const Node, child: *Node, rel: []const u8) bool {
        if (std.mem.eql(u8, child.entry.name, ".git")) {
            child.git = .ignored;
            return true;
        }
        // Everything in an ignored directory is ignored; one that was
        // opened anyway was asked for.
        if (child.git == .ignored) return node.git != .ignored;
        const known = if (child.real) |real| (if (self.opts.git) |g| g.state(real) != null else false) else false;
        // To the repository around it, a repository nested in it is one
        // untracked directory, whose own ignore files it doesn't read.
        if (known and child.git != .untracked) return false;
        if (!self.ignores.isIgnored(rel, true)) return false;
        child.git = .ignored;
        return true;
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
