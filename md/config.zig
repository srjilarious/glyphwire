// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Loads gwmd's optional startup config, `~/.config/glyphwire/md.conf.lua`:
//! a Lua script that assigns a global `config` table, the same shape and
//! loader skeleton `view.conf.lua` and `read.conf.lua` use. With no file,
//! gwmd runs on its defaults and logs nothing.
//!
//! Small on purpose: the text column's width (which `--max-width` still
//! overrides), how the find bar starts out (case mode, fuzzy), the two
//! key tables (see `actions.zig`), and a `theme` / `themes` of gwmd's own
//! (`applib/themeconf.zig`, the shape every program config takes) to draw
//! in instead of the window's.
//!
//! See `md/md.conf.template.lua` for the annotated reference copy.

const std = @import("std");
const luaconf = @import("luaconf");
const themeconf = @import("themeconf");
const themes = @import("glyphwire").theme;
const actions = @import("actions.zig");
const search = @import("search.zig");
const inotify = @import("applib").inotify;
const names = @import("applib").names;

const Lua = luaconf.Lua;

pub const conf_name = "md.conf.lua";
const conf: luaconf.Conf = .{ .prog = "gwmd", .name = conf_name };

/// The narrowest and widest a configured text column may be. Below 20
/// cells a table or a list can't lay out; past 1000 there is no window.
pub const max_width_min: usize = 20;
pub const max_width_max: usize = 1000;

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    /// The widest the text column gets, however wide the window.
    max_width: usize = 100,
    /// How the find bar matches case until Alt+C changes it.
    search_case: search.CaseMode = .smart,
    /// Whether the find bar starts in fuzzy mode.
    search_fuzzy: bool = false,
    /// How the open file is followed on disk: `auto` (inotify, polling on
    /// network and FUSE mounts), `inotify`, `poll` or `off`. The same
    /// values as zoe's `file_watch` (`applib/inotify.zig`).
    file_watch: inotify.Mode = .auto,
    /// Where a file name too long for its column is cut; null follows the
    /// window's `name_ellipsis` (`applib/names.zig`).
    name_ellipsis: ?names.Ellipsis = null,
    /// `config.keys` and `config.find_keys`, validated, in the arena.
    keys: []const actions.Override = &.{},
    find_keys: []const actions.FindOverride = &.{},
    /// `config.theme` / `config.themes`: the theme gwmd starts in instead
    /// of the window's (`ownTheme`), and the ones the picker lists.
    themes: themeconf.Parsed = .{ .source = conf_name },
    /// `theme.lua`'s `themes`, which `md.conf.lua` can name too.
    shared_themes: themeconf.Parsed = .{},

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    /// `md.conf.lua`'s `theme`, resolved; null when it names none and
    /// gwmd follows the window's.
    pub fn ownTheme(self: *Config) ?themes.Theme {
        return self.themes.resolve(self.arena.allocator(), self.shared_themes);
    }

    /// A built-in, or one of either config's `themes`, by name.
    pub fn findTheme(self: *Config, name: []const u8) ?themes.Theme {
        const all = std.mem.concat(self.arena.allocator(), themes.Custom, &.{ self.shared_themes.customs, self.themes.customs }) catch self.themes.customs;
        return themes.resolve(name, all);
    }
};

/// Reads `md.conf.lua` from glyphwire's config dir. A missing file is
/// the normal case: defaults, nothing logged. A Lua error is logged and
/// whatever the script set before it stands.
pub fn load(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Config {
    // Allocate through `cfg.arena` itself, never a copy of it: an
    // `ArenaAllocator` holds its block list by value (see gmux/config.zig).
    var cfg = Config{ .arena = std.heap.ArenaAllocator.init(gpa) };
    cfg.shared_themes = themeconf.loadShared(cfg.arena.allocator(), gpa, io, environ);
    const src = conf.read(cfg.arena.allocator(), io, environ) orelse return cfg;
    conf.runLogged(gpa, src, &cfg, apply);
    return cfg;
}

/// Parses `source` (an `md.conf.lua`'s contents) without touching the
/// file system, for the tests. Returns the Lua error, if any, owned by
/// `gpa`; the config holds whatever ran before it.
pub fn parse(gpa: std.mem.Allocator, source: [:0]const u8, cfg: *Config) ?[]u8 {
    return conf.run(gpa, source, cfg, apply);
}

fn apply(cfg: *Config, lua: *Lua) void {
    if (conf.uint(lua, usize, "max_width", .{ .min = max_width_min, .max = max_width_max })) |v| cfg.max_width = v;
    if (conf.enumValue(lua, search.CaseMode, "search_case")) |v| cfg.search_case = v;
    if (conf.boolean(lua, "search_fuzzy")) |v| cfg.search_fuzzy = v;
    if (conf.enumValue(lua, inotify.Mode, "file_watch")) |v| cfg.file_watch = v;
    if (conf.enumValue(lua, names.Ellipsis, "name_ellipsis")) |v| cfg.name_ellipsis = v;
    cfg.keys = conf.keys(lua, cfg.arena.allocator(), actions.Action);
    cfg.find_keys = conf.keysNamed(lua, cfg.arena.allocator(), "find_keys", actions.FindAction);
    cfg.themes = themeconf.read(lua, cfg.arena.allocator(), conf_name);
}
