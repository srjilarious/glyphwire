// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Starting layouts: the panes a gmux window opens with, and what each
//! one runs, written in Lua.
//!
//!     layout = {
//!         split = "row",                      -- children side by side
//!         { run = "zoe .", size = 3, focus = true },
//!         { split = "column",                 -- children stacked
//!             "gw-ls -l",                     -- a bare string is { run = ... }
//!             { run = "gwmd README.md", cwd = "~/notes" },
//!         },
//!     }
//!
//! A table with `split` is a split; its array part holds any number of
//! children, each with an optional relative `size` (default 1). Anything
//! else is a pane: `run` is a command line typed into the pane's shell,
//! `cwd` where that shell starts, `focus` the pane that has the keyboard
//! once the window is up. `{}` is a plain shell.
//!
//! gmux's own tree is binary (`layout.zig`), so `plan` turns a split of
//! n children into a chain: the first child against the rest, the rest
//! split again the same way. Each step is one `splitPane` of a pane that
//! already exists, which is what `Ui` knows how to do; weights come from
//! the sizes, so three equal children get 1:2 and then 1:1.
//!
//! Everything here is plain data, read once and kept in the config's
//! arena, and testable without a server.

const std = @import("std");
const luaconf = @import("luaconf");
const layout = @import("layout.zig");

const Lua = luaconf.Lua;

/// The deepest nesting `read` follows. A layout file is hand-written, so
/// anything near this is a mistake (a table that contains itself).
pub const max_depth: usize = 32;

/// The most panes one layout makes: past this a window is unusable
/// anyway, and it bounds what a runaway file can ask the host for.
pub const max_panes: usize = 64;

pub const Pane = struct {
    /// A command line typed into the pane's shell, or null for a bare
    /// shell.
    run: ?[]const u8 = null,
    /// Where the shell starts: `~` and relative paths are resolved by
    /// `resolveCwd`. Null for gmux's own directory.
    cwd: ?[]const u8 = null,
    focus: bool = false,
};

pub const Node = struct {
    /// Relative to its siblings'; meaningless for the root.
    size: f32 = 1,
    kind: union(enum) {
        pane: Pane,
        split: struct { axis: layout.Axis, children: []const Node },
    },
};

/// A layout from `layouts`, by the name the palette and `--layout` use.
pub const Named = struct { name: []const u8, root: Node };

/// One split of `plan`: pane slot `target` split along `axis`, the new
/// pane (slot `made`) after it, `target` keeping `first` of the weight
/// and the new pane `second`.
pub const Step = struct {
    target: usize,
    made: usize,
    axis: layout.Axis,
    first: f32,
    second: f32,
};

/// What building a layout takes: the splits in order, then each pane
/// slot's settings (slot 0 is the pane the window starts with).
pub const Plan = struct {
    steps: []Step,
    panes: []Pane,

    pub fn deinit(self: Plan, alloc: std.mem.Allocator) void {
        alloc.free(self.steps);
        alloc.free(self.panes);
    }

    /// The slot that gets the keyboard: the first pane marked `focus`,
    /// else the first.
    pub fn focusSlot(self: Plan) usize {
        for (self.panes, 0..) |p, i| if (p.focus) return i;
        return 0;
    }
};

pub fn plan(alloc: std.mem.Allocator, root: *const Node) !Plan {
    var steps: std.ArrayList(Step) = .empty;
    errdefer steps.deinit(alloc);
    var panes: std.ArrayList(Pane) = .empty;
    errdefer panes.deinit(alloc);
    try panes.append(alloc, .{});
    try planInto(alloc, root, 0, &steps, &panes);
    return .{ .steps = try steps.toOwnedSlice(alloc), .panes = try panes.toOwnedSlice(alloc) };
}

/// Lays `node` out in slot `slot`, which already exists in `panes`.
fn planInto(alloc: std.mem.Allocator, node: *const Node, slot: usize, steps: *std.ArrayList(Step), panes: *std.ArrayList(Pane)) error{OutOfMemory}!void {
    switch (node.kind) {
        .pane => |p| panes.items[slot] = p,
        .split => |s| try planChain(alloc, s.axis, s.children, slot, steps, panes),
    }
}

/// `children` along `axis` in `slot`: the first child against the rest,
/// then the rest the same way in the new slot.
fn planChain(alloc: std.mem.Allocator, axis: layout.Axis, children: []const Node, slot: usize, steps: *std.ArrayList(Step), panes: *std.ArrayList(Pane)) !void {
    if (children.len == 0) return;
    if (children.len == 1) return planInto(alloc, &children[0], slot, steps, panes);
    var rest: f32 = 0;
    for (children[1..]) |c| rest += c.size;
    const made = panes.items.len;
    try panes.append(alloc, .{});
    try steps.append(alloc, .{ .target = slot, .made = made, .axis = axis, .first = children[0].size, .second = rest });
    try planInto(alloc, &children[0], slot, steps, panes);
    try planChain(alloc, axis, children[1..], made, steps, panes);
}

/// `cwd` as an absolute path: `~` and `~/...` under `home`, a relative
/// path under `base` (gmux's own directory). Null when it can't be made
/// absolute (no home, no base), and the pane then starts where gmux did.
pub fn resolveCwd(alloc: std.mem.Allocator, cwd: []const u8, home: ?[]const u8, base: ?[]const u8) !?[]u8 {
    if (std.mem.eql(u8, cwd, "~")) return if (home) |h| try alloc.dupe(u8, h) else null;
    if (std.mem.startsWith(u8, cwd, "~/")) {
        const h = home orelse return null;
        return try std.fs.path.join(alloc, &.{ h, cwd[2..] });
    }
    if (std.fs.path.isAbsolute(cwd)) return try alloc.dupe(u8, cwd);
    const b = base orelse return null;
    return try std.fs.path.join(alloc, &.{ b, cwd });
}

// ── Reading Lua ─────────────────────────────────────────────────────────

/// Reads the layout on top of the Lua stack into `alloc` (an arena: the
/// tree is never freed piecemeal). Null, with a warning, when it is no
/// layout at all; a bad field inside one is warned about and skipped,
/// the way every other config key is. `what` names it in warnings
/// (`layout`, `layouts.dev`).
pub fn read(conf: luaconf.Conf, lua: *Lua, alloc: std.mem.Allocator, what: []const u8) ?Node {
    var count: usize = 0;
    return readNode(conf, lua, alloc, what, 0, &count) catch |err| {
        conf.warn("`{s}`: {t}; ignored", .{ what, err });
        return null;
    };
}

const ReadError = error{ OutOfMemory, NotALayout, TooDeep, TooManyPanes };

fn readNode(conf: luaconf.Conf, lua: *Lua, alloc: std.mem.Allocator, what: []const u8, depth: usize, count: *usize) ReadError!Node {
    if (depth > max_depth) return error.TooDeep;
    switch (lua.typeOf(-1)) {
        .string => {
            count.* += 1;
            if (count.* > max_panes) return error.TooManyPanes;
            const s = lua.toString(-1) catch return error.NotALayout;
            return .{ .kind = .{ .pane = .{ .run = try alloc.dupe(u8, s) } } };
        },
        .table => {},
        else => return error.NotALayout,
    }
    var node: Node = .{ .kind = .{ .pane = .{} } };
    if (conf.number(lua, f32, "size", .{ .min = 0.01, .max = 1000 })) |v| node.size = v;

    if (conf.string(lua, "split")) |axis_name| {
        const axis = axisFromName(axis_name) orelse {
            conf.warn("`{s}`: split = '{s}' is not \"row\" or \"column\"; using \"row\"", .{ what, axis_name });
            return readSplit(conf, lua, alloc, what, depth, count, node.size, .row);
        };
        return readSplit(conf, lua, alloc, what, depth, count, node.size, axis);
    }

    count.* += 1;
    if (count.* > max_panes) return error.TooManyPanes;
    var pane: Pane = .{};
    if (conf.string(lua, "run")) |s| pane.run = try alloc.dupe(u8, s);
    if (conf.string(lua, "cwd")) |s| pane.cwd = try alloc.dupe(u8, s);
    if (conf.boolean(lua, "focus")) |b| pane.focus = b;
    node.kind = .{ .pane = pane };
    return node;
}

fn readSplit(conf: luaconf.Conf, lua: *Lua, alloc: std.mem.Allocator, what: []const u8, depth: usize, count: *usize, size: f32, axis: layout.Axis) ReadError!Node {
    var children: std.ArrayList(Node) = .empty;
    const n = lua.rawLen(-1);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        _ = lua.rawGetIndex(-1, @intCast(i));
        defer lua.pop(1);
        const child = readNode(conf, lua, alloc, what, depth + 1, count) catch |err| switch (err) {
            error.NotALayout => {
                conf.warn("`{s}`: child {d} is not a table or string; skipped", .{ what, i });
                continue;
            },
            else => return err,
        };
        try children.append(alloc, child);
    }
    // A split with nothing in it is still a pane: the window has to hold
    // something.
    if (children.items.len == 0) {
        conf.warn("`{s}`: a split with no children; a plain shell instead", .{what});
        count.* += 1;
        return .{ .size = size, .kind = .{ .pane = .{} } };
    }
    return .{ .size = size, .kind = .{ .split = .{ .axis = axis, .children = try children.toOwnedSlice(alloc) } } };
}

/// `"row"`: children side by side, left to right (what Ctrl+B % makes).
/// `"column"`: stacked top to bottom (Ctrl+B ").
pub fn axisFromName(name: []const u8) ?layout.Axis {
    if (std.mem.eql(u8, name, "row")) return .row;
    if (std.mem.eql(u8, name, "column")) return .column;
    return null;
}

/// `config.layouts`, a table of name -> layout, sorted by name (Lua's
/// own order is unspecified, and the palette lists them). A value that
/// is no layout is warned about and skipped.
pub fn readNamed(conf: luaconf.Conf, lua: *Lua, alloc: std.mem.Allocator) []const Named {
    const t = lua.getField(-1, "layouts");
    defer lua.pop(1);
    if (t != .table) {
        if (t != .nil) conf.warn("`layouts` is not a table; ignored", .{});
        return &.{};
    }
    var out: std.ArrayList(Named) = .empty;
    lua.pushNil();
    while (lua.next(-2)) {
        defer lua.pop(1);
        if (lua.typeOf(-2) != .string) {
            conf.warn("`layouts` has a key that is not a name; skipped", .{});
            continue;
        }
        const name = alloc.dupe(u8, lua.toString(-2) catch continue) catch continue;
        var what_buf: [96]u8 = undefined;
        const what = std.fmt.bufPrint(&what_buf, "layouts.{s}", .{name}) catch "layouts";
        const root = read(conf, lua, alloc, what) orelse continue;
        out.append(alloc, .{ .name = name, .root = root }) catch continue;
    }
    std.mem.sort(Named, out.items, {}, struct {
        fn lt(_: void, a: Named, b: Named) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lt);
    return out.toOwnedSlice(alloc) catch &.{};
}
