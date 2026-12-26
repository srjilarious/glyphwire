// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Loads gw-view's optional startup config,
//! `~/.config/glyphwire/view.conf.lua`: a Lua script that assigns a
//! global `config` table, the same shape and loader skeleton
//! `read.conf.lua` and `gmux.conf.lua` use. With no file, gw-view runs on
//! its defaults and logs nothing.
//!
//! Small on purpose: whether to honour a file's EXIF orientation, the
//! pan step, and `keys` (see `actions.zig`). Everything else gw-view does
//! is a command-line flag.
//!
//! See `view/view.conf.template.lua` for the annotated reference copy.

const std = @import("std");
const luaconf = @import("luaconf");
const names = @import("applib").names;
const actions = @import("actions.zig");

const Lua = luaconf.Lua;

pub const conf_name = "view.conf.lua";
const conf: luaconf.Conf = .{ .prog = "gw-view", .name = conf_name };

/// The most a `pan_step` may ask for; past this one keystroke jumps a
/// screen or more and Space already does that.
pub const pan_step_max: usize = 200;

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    /// Turn an image the way its EXIF `Orientation` tag says (a phone
    /// photo taken in portrait). Off shows the pixels as stored.
    auto_orient: bool = true,
    /// Cells one pan keystroke moves.
    pan_step: usize = 3,
    /// Where a file name too long for its column is cut; null follows the
    /// window's `name_ellipsis` (`applib/names.zig`).
    name_ellipsis: ?names.Ellipsis = null,
    /// `config.keys`, validated, in the arena.
    keys: []const actions.Override = &.{},

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }
};

/// Reads `view.conf.lua` from glyphwire's config dir. A missing file is
/// the normal case: defaults, nothing logged. A Lua error is logged and
/// whatever the script set before it stands.
pub fn load(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Config {
    // Allocate through `cfg.arena` itself, never a copy of it: an
    // `ArenaAllocator` holds its block list by value (see gmux/config.zig).
    var cfg = Config{ .arena = std.heap.ArenaAllocator.init(gpa) };
    const src = conf.read(cfg.arena.allocator(), io, environ) orelse return cfg;
    conf.runLogged(gpa, src, &cfg, apply);
    return cfg;
}

/// Parses `source` (a `view.conf.lua`'s contents) without touching the
/// file system, for the tests. Returns the Lua error, if any, owned by
/// `gpa`; the config holds whatever ran before it.
pub fn parse(gpa: std.mem.Allocator, source: [:0]const u8, cfg: *Config) ?[]u8 {
    return conf.run(gpa, source, cfg, apply);
}

fn apply(cfg: *Config, lua: *Lua) void {
    if (conf.boolean(lua, "auto_orient")) |v| cfg.auto_orient = v;
    if (conf.uint(lua, usize, "pan_step", .{ .min = 1, .max = pan_step_max })) |v| cfg.pan_step = v;
    if (conf.enumValue(lua, names.Ellipsis, "name_ellipsis")) |v| cfg.name_ellipsis = v;
    cfg.keys = conf.keys(lua, cfg.arena.allocator(), actions.Action);
}
