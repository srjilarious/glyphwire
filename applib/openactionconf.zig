// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Reading `config.open_actions` out of a program's own Lua config
//! (`salacommander.conf.lua`, `zoe.conf.lua`): which command opens each
//! file extension, applied over `openaction.defaults`.
//!
//!   open_actions = {
//!       pdf = "zathura",                            -- path appended
//!       md  = "gwmd {sel}",
//!       png = false,                                -- back to xdg-open
//!       log = { "less +F {sel}", terminal = true }, -- needs a terminal
//!   }
//!
//! Bad entries are logged and skipped, never fatal. Its own build module,
//! like `themeconf`, because it needs Lua, which `applib` stays clear of.

const std = @import("std");
const luaconf = @import("luaconf");
const openaction = @import("applib").openaction;

const Lua = luaconf.Lua;
const Conf = luaconf.Conf;
const Action = openaction.Action;

/// Reads `config.open_actions`, a table of extension -> command template
/// / false. Assumes the `config` table is on top of the stack. Keys are
/// normalized the way `openaction.extensionKey` normalizes a file's
/// extension, so `".MD"`, `"*.md"` and `"md"` are one key. The entries
/// and their strings are `alloc`'s: `free` them, or use an arena.
pub fn read(conf: Conf, lua: *Lua, alloc: std.mem.Allocator) ![]Action {
    _ = lua.getField(-1, "open_actions");
    defer lua.pop(1);
    if (!lua.isTable(-1)) {
        if (!lua.isNil(-1)) conf.warn("`open_actions` is not a table; ignored", .{});
        return &.{};
    }

    var out: std.ArrayList(Action) = .empty;
    errdefer {
        for (out.items) |o| {
            alloc.free(o.ext);
            if (o.command) |c| alloc.free(c);
        }
        out.deinit(alloc);
    }

    lua.pushNil();
    while (lua.next(-2)) {
        // Key at -2, value at -1; only `toString` an actual string key:
        // it would convert a number key in place and break `next`.
        defer lua.pop(1);
        if (lua.typeOf(-2) != .string) {
            conf.warn("`open_actions` entry with a non-string key; ignored", .{});
            continue;
        }
        const raw = lua.toString(-2) catch continue;
        var terminal = false;
        const command: ?[]const u8 = switch (lua.typeOf(-1)) {
            .string => lua.toString(-1) catch continue,
            .table => blk: {
                var what_buf: [96]u8 = undefined;
                const what = std.fmt.bufPrint(&what_buf, "open_actions[\"{s}\"]", .{raw}) catch "open_actions";
                const entry = readCommandTable(conf, lua, what) orelse continue;
                terminal = entry.terminal;
                break :blk entry.command;
            },
            .boolean => if (lua.toBoolean(-1)) {
                conf.warn("open_actions[\"{s}\"] = true means nothing; use a command or false", .{raw});
                continue;
            } else null,
            else => {
                conf.warn("open_actions[\"{s}\"] must be a command, a table or false; ignored", .{raw});
                continue;
            },
        };
        const ext = (normalizeExt(alloc, raw) catch continue) orelse {
            conf.warn("open_actions[\"{s}\"] is not a file extension; ignored", .{raw});
            continue;
        };
        errdefer alloc.free(ext);
        const command_copy: ?[]u8 = if (command) |c| try alloc.dupe(u8, c) else null;
        try out.append(alloc, .{ .ext = ext, .command = command_copy, .terminal = terminal });
    }
    // Lua's table order is unspecified and a later entry for the same
    // extension wins, so sort for a stable outcome, as `luaconf.keys` does.
    std.mem.sort(Action, out.items, {}, struct {
        fn lessThan(_: void, a: Action, b: Action) bool {
            return std.mem.lessThan(u8, a.ext, b.ext);
        }
    }.lessThan);
    return out.toOwnedSlice(alloc);
}

/// Frees what `read` returned.
pub fn free(alloc: std.mem.Allocator, actions: []const Action) void {
    for (actions) |a| {
        alloc.free(a.ext);
        if (a.command) |c| alloc.free(c);
    }
    alloc.free(actions);
}

/// A command in either spelling: a bare string, or a table.
pub const Command = struct {
    command: []const u8,
    terminal: bool = false,
};

/// The table at the top of the stack as a command: its first array item
/// or its `command` field, and an optional `terminal` boolean. `what`
/// names it in warnings. Null (warned) when there's no command in it.
/// Borrowed from Lua.
pub fn readCommandTable(conf: Conf, lua: *Lua, what: []const u8) ?Command {
    var command: ?[]const u8 = null;
    if (lua.rawGetIndex(-1, 1) == .string) command = lua.toString(-1) catch null;
    lua.pop(1);
    if (command == null) {
        if (lua.getField(-1, "command") == .string) command = lua.toString(-1) catch null;
        lua.pop(1);
    }
    var terminal = false;
    switch (lua.getField(-1, "terminal")) {
        .nil => {},
        .boolean => terminal = lua.toBoolean(-1),
        else => conf.warn("{s}: `terminal` is not true/false; ignored", .{what}),
    }
    lua.pop(1);
    const c = command orelse {
        conf.warn("{s}: the table names no command; ignored", .{what});
        return null;
    };
    return .{ .command = c, .terminal = terminal };
}

/// An `open_actions` key as an extension: lowercased, with a leading dot
/// (`".md"`) or a whole glob (`"*.md"`) accepted and stripped. Null when
/// nothing is left, or when what remains still holds a dot, a separator
/// or a `*` -- those aren't extensions and would never match.
fn normalizeExt(alloc: std.mem.Allocator, raw: []const u8) !?[]u8 {
    var key = std.mem.trim(u8, raw, " ");
    if (std.mem.startsWith(u8, key, "*")) key = key[1..];
    if (std.mem.startsWith(u8, key, ".")) key = key[1..];
    if (key.len == 0) return null;
    if (std.mem.indexOfAny(u8, key, "./\\*") != null) return null;
    const out = try alloc.alloc(u8, key.len);
    for (key, out) |c, *o| o.* = std.ascii.toLower(c);
    return out;
}
