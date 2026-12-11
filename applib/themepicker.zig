// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! A program's theme picker (zoe's `:themes`, gwmd's `t`): every theme
//! the program could switch to, in the command palette's popup
//! (`palette.zig`), so a query narrows it the same way.
//!
//! The first rows aren't themes but where the program takes one from:
//! `window` follows the window's theme (the host's, from `theme.lua`),
//! and `config` -- listed only when the program's own config (zoe's
//! `zoe.conf.lua`, gwmd's `md.conf.lua`) sets a `theme` -- goes back to
//! that one. They are the way out of a theme picked earlier without
//! editing anything. Both names are reserved: a custom theme called
//! `window` or `config` isn't listed (the table form of `config.theme`
//! is named `config`, and is what the `config` row shows anyway).
//!
//! Then one row per theme: its name, and at the right end whether it is
//! dark or light and, for one a config defined, which config. That
//! column is matched like a palette command's `:` line, so `light` lists
//! the light ones. Built-ins come first in their own order, then
//! `theme.lua`'s, then the program config's; a config theme with a
//! built-in's name (or the program's with `theme.lua`'s) takes that row
//! over, since it is what a lookup by name would resolve it to.
//!
//! What the popup does with them is the program's: the highlighted
//! theme is applied as the cursor moves, Enter keeps it, and Escape (or
//! a click outside) puts back what was there before. `choices` is pure,
//! so `tests/zoe_tests.zig` covers the merging without a client.

const std = @import("std");
const themes = @import("glyphwire").theme;
const palette = @import("palette.zig");

/// Where a theme was defined.
pub const Origin = enum {
    built_in,
    /// `theme.lua`'s `themes`, shared by every program.
    shared,
    /// The program's own config's `theme` / `themes`.
    own,
};

/// Where the theme showing comes from (for zoe, also what `:wssave`
/// makes of it).
pub const Source = enum {
    /// The window's theme, followed as it changes: `window`.
    window,
    /// The program config's `theme`: `config`, and the startup choice
    /// when it sets one.
    config,
    /// A theme picked by name.
    named,

    /// `window` and `config` are the names those choices go by (zoe's
    /// `:theme window`, gwmd's `--theme window`); anything else names a
    /// theme.
    pub fn of(name: []const u8) Source {
        if (std.mem.eql(u8, name, "window")) return .window;
        if (std.mem.eql(u8, name, "config")) return .config;
        return .named;
    }
};

pub const Choice = struct {
    /// Borrowed: a built-in's static name or the config's arena copy;
    /// `window` / `config` for those rows.
    name: []const u8,
    origin: Origin,
    source: Source = .named,
    /// The program config's file name, which `detail` shows for an
    /// `.own` theme (`zoe.conf.lua`).
    own_label: []const u8 = "",
    /// Resolved once here, so moving the cursor only applies it. Null
    /// for the `window` row: that is whatever the host has when applied.
    theme: ?themes.Theme,
};

/// The `window` row, then a `config` row when `config` (the program
/// config's resolved `theme`) isn't null, then every theme reachable by
/// name: the built-ins, then `shared`'s customs, then `own`'s, each name
/// once (the later definition's row, at the earlier one's place). A
/// custom whose `base` chain never reaches a built-in can't be resolved
/// and is left out, as is one with a reserved name (`Source.of`).
/// `own_label` is the program config's file name. Owned slice; the names
/// borrow from the inputs.
pub fn choices(alloc: std.mem.Allocator, shared: []const themes.Custom, own: []const themes.Custom, config: ?themes.Theme, own_label: []const u8) ![]Choice {
    // Resolved against both, the way `langconf.Config.findTheme` does.
    const all = try std.mem.concat(alloc, themes.Custom, &.{ shared, own });
    defer alloc.free(all);

    var out: std.ArrayList(Choice) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, .{ .name = "window", .origin = .built_in, .source = .window, .theme = null, .own_label = own_label });
    if (config) |t| try out.append(alloc, .{ .name = "config", .origin = .own, .source = .config, .theme = t, .own_label = own_label });
    for (&themes.builtins) |*s| try put(alloc, &out, s.name, .built_in, all, own_label);
    for (shared) |c| try put(alloc, &out, c.name, .shared, all, own_label);
    for (own) |c| try put(alloc, &out, c.name, .own, all, own_label);
    return out.toOwnedSlice(alloc);
}

fn put(alloc: std.mem.Allocator, out: *std.ArrayList(Choice), name: []const u8, origin: Origin, all: []const themes.Custom, own_label: []const u8) !void {
    if (Source.of(name) != .named) return;
    const t = themes.resolve(name, all) orelse return;
    const choice: Choice = .{ .name = name, .origin = origin, .theme = t, .own_label = own_label };
    for (out.items) |*c| {
        if (c.source != .named or !std.mem.eql(u8, c.name, name)) continue;
        c.* = choice;
        return;
    }
    try out.append(alloc, choice);
}

/// The index of the choice called `name`, if there is one.
pub fn indexOf(list: []const Choice, name: []const u8) ?usize {
    for (list, 0..) |c, i| {
        if (std.mem.eql(u8, c.name, name)) return i;
    }
    return null;
}

/// The row the cursor starts on: the `window` or `config` row when the
/// theme showing comes from there, else the row of `name`, the theme
/// showing.
pub fn current(list: []const Choice, source: Source, name: []const u8) ?usize {
    return switch (source) {
        .window => indexOf(list, "window"),
        .config => indexOf(list, "config") orelse indexOf(list, name),
        .named => for (list, 0..) |c, i| {
            if (c.source == .named and std.mem.eql(u8, c.name, name)) break i;
        } else null,
    };
}

/// What a row shows at its right end: `dark` or `light`, and the config
/// a custom came from (`light, zoe.conf.lua`). The `window` row says
/// what it does, and the `config` row which theme the program config
/// sets (`dark, zoe.conf.lua: nord`). Borrows `buf`.
pub fn detail(buf: []u8, c: *const Choice) []const u8 {
    const t = c.theme orelse return "follow the window's theme";
    const shade = if (t.dark) "dark" else "light";
    if (c.source == .config) {
        if (std.mem.eql(u8, t.name, "config")) return std.fmt.bufPrint(buf, "{s}, {s}", .{ shade, c.own_label }) catch shade;
        return std.fmt.bufPrint(buf, "{s}, {s}: {s}", .{ shade, c.own_label, t.name }) catch shade;
    }
    const from = switch (c.origin) {
        .built_in => return shade,
        .shared => "theme.lua",
        .own => c.own_label,
    };
    return std.fmt.bufPrint(buf, "{s}, {s}", .{ shade, from }) catch shade;
}

/// The palette list for `list`: each row's id is its index there.
pub fn paletteList(alloc: std.mem.Allocator, list: []const Choice) !palette.List {
    var l = palette.List.init(alloc);
    errdefer l.deinit();
    var buf: [64]u8 = undefined;
    for (list, 0..) |*c, i| {
        try l.addWithCommand(@intCast(i), c.name, c.name, null, detail(&buf, c));
    }
    return l;
}

/// The palette's shape for the picker: the command palette's, with its
/// own empty text.
pub fn style(base: palette.Style) palette.Style {
    var s = base;
    s.empty_text = "No matching themes";
    return s;
}
