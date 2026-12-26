// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const luaconf = @import("luaconf");

const config = @import("config.zig");
const geometry = @import("geometry.zig");
const key_repeat = @import("key_repeat.zig");
const dividers = @import("dividers.zig");
const pane_focus = @import("pane_focus.zig");
const pane_dim = @import("pane_dim.zig");
const pane_lines = @import("pane_lines.zig");

const HostConfig = config.HostConfig;

/// `host.conf.lua` is a Lua script, so this file needs a Lua state -- but
/// nothing about parsing a config file belongs to the graphics engine, so
/// it goes through `luaconf` like every other program's config instead of
/// an engine scripting subsystem. `luaconf`'s `ziglua` is the same module
/// `host_eng` links, so this binary still carries one Lua C library.
const Lua = luaconf.Lua;

const conf: luaconf.Conf = .{ .prog = "glyphwire-host", .name = config.host_conf_name };

/// A string field from the `config` table, as a process-lifetime
/// (`arena`) null-terminated copy.
fn strField(lua: *Lua, arena: std.mem.Allocator, key: [:0]const u8) ?[:0]const u8 {
    const s = conf.string(lua, key) orelse return null;
    return arena.dupeSentinel(u8, s, 0) catch null;
}

/// A key that takes one string or a list of them: `font_fallback`
/// (`"Noto Sans CJK JP"` or `{ "Noto Sans CJK JP", "Adwaita Mono" }`),
/// `default_program` (`"gmux"` or `{ "zoe", "notes.md" }`). A lone
/// string is one item, never split on spaces. Null when absent, empty,
/// or neither shape, so the default stands.
fn readStringOrList(lua: *Lua, arena: std.mem.Allocator, key: [:0]const u8) ?[]const [:0]const u8 {
    const t = lua.getField(-1, key);
    lua.pop(1);
    if (t == .string) {
        const one = strField(lua, arena, key) orelse return null;
        return arena.dupe([:0]const u8, &.{one}) catch null;
    }
    const list = conf.stringList(lua, arena, key) orelse return null;
    if (list.len == 0) return null;
    const out = arena.alloc([:0]const u8, list.len) catch return null;
    for (list, out) |s, *o| o.* = arena.dupeSentinel(u8, s, 0) catch return null;
    return out;
}

/// `default_program`: one program or an argv list, as `readStringOrList`
/// reads it, or `false` / `{}` / `""` for none (gw-shell's own prompt,
/// in place of the `gmux` default). Anything else keeps `out`.
fn readDefaultProgram(lua: *Lua, arena: std.mem.Allocator, out: *[]const [:0]const u8) void {
    const t = lua.getField(-1, "default_program");
    const none = switch (t) {
        .boolean => !lua.toBoolean(-1),
        .table => lua.rawLen(-1) == 0,
        .string => blk: {
            const v: []const u8 = lua.toString(-1) catch "";
            break :blk v.len == 0;
        },
        else => false,
    };
    lua.pop(1);
    if (none) {
        out.* = &.{};
        return;
    }
    if (readStringOrList(lua, arena, "default_program")) |v| out.* = v;
}

/// Resolves everything `host.conf.lua` controls for this run: starts from
/// the `*_default` constants and overlays whatever the global `config`
/// table in `~/.config/glyphwire/host.conf.lua` (see
/// `glyphwire.configDirPath`) sets -- font fields (`font_face`,
/// `font_face_name`, `font_fallback`, `font_size`), caret fields
/// (`cursor_shape`, `cursor_blink`, `cursor_blink_ms`), key repeat
/// (`key_repeat_delay_ms`, `key_repeat_interval_ms`), and grid fields
/// (`grid_cols`, `grid_rows`, `scrollback_rows`), any subset.
/// A missing file (or no config home at all) is the normal case and is
/// silent; a file that fails to read/parse logs a warning and the
/// defaults stand.
/// `font_size` is clamped to `[min_font_size, max_font_size]`,
/// `cursor_blink_ms` to `[cursor_blink_ms_min, cursor_blink_ms_max]`,
/// `grid_cols` / `grid_rows` up to `min_grid_*`, and `scrollback_rows`
/// down to `scrollback_rows_max` (the same bounds as the `config.clamp*`
/// helpers). A `--grid-cols` / `--grid-rows` flag still wins over
/// `grid_cols` / `grid_rows` (applied later, in `main`). `gpa` is used
/// only for transient work (the source buffer, the Lua state); returned
/// strings are `arena`-allocated so they outlive this call.
pub fn loadConfig(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
) HostConfig {
    const src = conf.read(gpa, io, environ_map) orelse return .{};
    defer gpa.free(src);
    return parseSource(arena, gpa, src);
}

/// The parse half of `loadConfig`, over config text already in hand, so
/// `tests/host_tests.zig` can run it against a string.
pub fn parseSource(arena: std.mem.Allocator, gpa: std.mem.Allocator, src: [:0]const u8) HostConfig {
    var cfg: HostConfig = .{};
    var ctx: Apply = .{ .arena = arena, .cfg = &cfg };
    conf.runLogged(gpa, src, &ctx, Apply.apply);
    return cfg;
}

const Apply = struct {
    arena: std.mem.Allocator,
    cfg: *HostConfig,

    fn apply(self: *Apply, lua: *Lua) void {
        const cfg = self.cfg;
        const arena = self.arena;

        if (strField(lua, arena, "font_face")) |v| cfg.font.face = v;
        if (strField(lua, arena, "font_face_name")) |v| cfg.font.face_name = v;
        if (readStringOrList(lua, arena, "font_fallback")) |v| cfg.font.fallbacks = v;
        if (conf.boolean(lua, "font_emoji")) |v| cfg.font.emoji = v;
        if (conf.boolean(lua, "font_system_fallback")) |v| cfg.font.system_fallback = v;
        if (conf.number(lua, f32, "font_size", .{ .min = config.min_font_size, .max = config.max_font_size })) |v| cfg.font.size = v;

        if (strField(lua, arena, "icon_theme")) |v| cfg.icon_theme = v;

        readChordField(lua, arena, "context_switcher_key", &cfg.context_switcher);
        readChordField(lua, arena, "theme_switcher_key", &cfg.theme_switcher);
        readChordField(lua, arena, "command_palette_key", &cfg.command_palette);
        readChordField(lua, arena, "fullscreen_key", &cfg.fullscreen_key);
        if (conf.boolean(lua, "fullscreen")) |v| cfg.start_fullscreen = v;
        if (conf.enumValue(lua, glyphwire.NameEllipsis, "name_ellipsis")) |v| cfg.name_ellipsis = v;
        if (conf.boolean(lua, "remote_clipboard_read")) |v| cfg.remote_clipboard_read = v;
        const Limits = glyphwire.ImageLimits;
        if (conf.uint(lua, u32, "max_image_side", .{ .min = 1, .max = Limits.ceiling_side })) |v| cfg.image_limits.max_side = v;
        if (conf.uint(lua, u64, "max_image_pixels", .{ .min = 1, .max = Limits.ceiling_pixels })) |v| cfg.image_limits.max_pixels = v;
        if (conf.boolean(lua, "pane_scopes")) |v| cfg.pane_scopes = v;

        if (conf.string(lua, "pane_divider_style")) |v| {
            // "line" is the host's own, for the pane bands alone: the
            // bands inside a program's split tree keep `single`.
            if (std.mem.eql(u8, v, "line")) {
                cfg.pane_divider_line = true;
            } else if (dividers.preset(v)) |style| {
                cfg.pane_divider = style;
                cfg.pane_divider_line = false;
            } else {
                conf.warn("pane_divider_style '{s}' unknown (single, heavy, double, block, line); keeping the default", .{v});
            }
        }
        readDividerChars(lua, arena, &cfg.pane_divider);
        if (conf.number(lua, f32, "pane_divider_line_px", .{ .min = pane_lines.line_px_min, .max = pane_lines.line_px_max })) |v|
            cfg.pane_divider_line_px = @round(v);

        if (conf.number(lua, f32, "drop_target_opacity", .{ .min = config.drop_target_opacity_min, .max = 1.0 })) |v|
            cfg.drop_target_opacity = v;

        if (conf.string(lua, "pane_focus_highlight")) |v| {
            if (std.meta.stringToEnum(pane_focus.Mode, v)) |mode| {
                cfg.pane_focus.mode = mode;
            } else {
                conf.warn("pane_focus_highlight '{s}' unknown (none, solid, pulse); keeping '{t}'", .{ v, cfg.pane_focus.mode });
            }
        }
        readRoleValue(lua, "pane_focus_color", &cfg.pane_focus.color);
        readRoleValue(lua, "pane_focus_pulse_color", &cfg.pane_focus.pulse_color);
        if (conf.number(lua, f64, "pane_focus_pulse_seconds", .{ .min = pane_focus.pulse_ms_min / 1000, .max = pane_focus.pulse_ms_max / 1000 })) |v|
            cfg.pane_focus.pulse_ms = v * 1000;
        if (conf.string(lua, "pane_focus_glow")) |v| {
            if (std.meta.stringToEnum(pane_lines.Glow, v)) |g| {
                cfg.pane_focus.glow = g;
            } else {
                conf.warn("pane_focus_glow '{s}' unknown (none, outward, inward); keeping '{t}'", .{ v, cfg.pane_focus.glow });
            }
        }
        if (conf.number(lua, f32, "pane_focus_glow_px", .{ .min = pane_lines.glow_px_min, .max = pane_lines.glow_px_max })) |v|
            cfg.pane_focus.glow_px = @round(v);
        if (conf.number(lua, f32, "pane_focus_glow_alpha", .{ .min = pane_lines.glow_alpha_min, .max = pane_lines.glow_alpha_max })) |v|
            cfg.pane_focus.glow_alpha = v;

        if (conf.boolean(lua, "pane_dim_inactive")) |v| cfg.pane_dim.inactive = v;
        if (conf.boolean(lua, "pane_dim_unfocused_window")) |v| cfg.pane_dim.unfocused_window = v;
        if (conf.number(lua, f32, "pane_dim_percent", .{ .min = pane_dim.percent_min, .max = pane_dim.percent_max })) |v|
            cfg.pane_dim.percent = v;
        if (conf.string(lua, "pane_dim_toward")) |v| {
            if (std.meta.stringToEnum(pane_dim.Toward, v)) |t| {
                cfg.pane_dim.toward = t;
            } else {
                conf.warn("pane_dim_toward '{s}' unknown (background, black); keeping '{t}'", .{ v, cfg.pane_dim.toward });
            }
        }

        if (conf.string(lua, "cursor_shape")) |v| {
            if (config.cursorShapeFromStr(v)) |shape| {
                cfg.cursor.shape = shape;
            } else {
                conf.warn("cursor_shape '{s}' unknown; keeping '{t}'", .{ v, cfg.cursor.shape });
            }
        }
        if (conf.boolean(lua, "cursor_blink")) |v| cfg.cursor.blink = v;
        if (conf.number(lua, f64, "cursor_blink_ms", .{ .min = config.cursor_blink_ms_min, .max = config.cursor_blink_ms_max })) |v|
            cfg.cursor.blink_ms = v;

        if (conf.number(lua, f64, "key_repeat_delay_ms", .{ .min = key_repeat.delay_ms_min, .max = key_repeat.delay_ms_max })) |v|
            cfg.key_repeat.delay_ms = v;
        if (conf.number(lua, f64, "key_repeat_interval_ms", .{ .min = key_repeat.interval_ms_min, .max = key_repeat.interval_ms_max })) |v|
            cfg.key_repeat.interval_ms = v;

        if (conf.boolean(lua, "profile")) |v| cfg.profile.enabled = v;
        if (conf.boolean(lua, "profile_hud")) |v| cfg.profile.hud = v;
        if (conf.boolean(lua, "profile_force_redraw")) |v| cfg.profile.force_redraw = v;
        if (conf.number(lua, f64, "profile_window_ms", .{ .min = config.profile_window_ms_min, .max = config.profile_window_ms_max })) |v|
            cfg.profile.window_ms = v;
        // 0 or below means "no periodic summary", so it can't be a plain
        // range: only a positive value is clamped (and warned about).
        if (conf.number(lua, f64, "profile_log_ms", .{})) |v| {
            const c = config.clampProfileLogMs(v);
            if (c != v and v > 0)
                conf.warn("profile_log_ms {d} out of range; clamped to {d}", .{ v, c });
            cfg.profile.log_interval_ms = c;
        }

        if (conf.uint(lua, usize, "grid_cols", .{ .min = geometry.min_grid_cols })) |v| cfg.grid.cols = v;
        if (conf.uint(lua, usize, "grid_rows", .{ .min = geometry.min_grid_rows })) |v| cfg.grid.rows = v;
        if (conf.uint(lua, usize, "scrollback_rows", .{ .max = config.scrollback_rows_max })) |v| cfg.grid.scrollback = v;

        readDefaultProgram(lua, arena, &cfg.default_program);
        if (conf.string(lua, "window_close")) |v| {
            if (std.meta.stringToEnum(config.WindowClose, v)) |mode| {
                cfg.window_close = mode;
            } else {
                conf.warn("window_close '{s}' unknown (ask, confirm, close); keeping '{t}'", .{ v, cfg.window_close });
            }
        }

        readWheelStep(lua, "wheel_lines", &cfg.wheel.plain);
        readWheelStep(lua, "alt_wheel_lines", &cfg.wheel.alt);
        if (conf.uint(lua, u32, "terminal_alt_wheel_multiplier", .{ .min = 1, .max = config.terminal_alt_wheel_multiplier_max })) |v| cfg.wheel.terminal_alt_multiplier = v;
    }
};

/// A wheel step: a number of lines, or a string in pages (`"page"`,
/// `"2 pages"`; see `config.parseWheelStep`). Anything else warns and
/// keeps `out`.
fn readWheelStep(lua: *Lua, comptime name: [:0]const u8, out: *config.WheelStep) void {
    switch (lua.getField(-1, name)) {
        .number => {
            const n = lua.toNumber(-1) catch 0;
            lua.pop(1);
            if (!(n > 0)) {
                conf.warn(name ++ " {d} isn't a positive number of lines; keeping the default", .{n});
                return;
            }
            out.* = .{ .lines = @floatCast(@min(n, config.wheel_lines_max)) };
        },
        .string => {
            const v = lua.toString(-1) catch "";
            defer lua.pop(1);
            if (config.parseWheelStep(v)) |step| {
                out.* = step;
            } else {
                conf.warn(name ++ " '{s}' isn't lines or pages (\"page\", \"2 pages\"); keeping the default", .{v});
            }
        },
        .nil => lua.pop(1),
        else => {
            lua.pop(1);
            conf.warn(name ++ " must be a number of lines or a page count; ignored", .{});
        },
    }
}

/// A colour key: a palette slot (`"bright_blue"`), a theme role
/// (`"accent"`), or `#rrggbb`, kept as written so it follows the window
/// theme. Anything else warns and keeps `out`.
fn readRoleValue(lua: *Lua, comptime name: [:0]const u8, out: *glyphwire.theme.RoleValue) void {
    const v = conf.string(lua, name) orelse return;
    if (glyphwire.theme.parseRoleValue(v)) |rv| {
        out.* = rv;
    } else {
        conf.warn(name ++ " '{s}' isn't a slot, a role or #rrggbb; keeping the default", .{v});
    }
}

/// `pane_divider_chars`: a table of glyph overrides keyed by
/// `dividers.Glyphs`' field names (`h`, `v`, `cross`, `t_down`, ...). Any
/// subset; the rest keep the preset's. Over the `block` style it starts
/// from `single`, since naming glyphs only makes sense for a glyph style.
fn readDividerChars(lua: *Lua, arena: std.mem.Allocator, out: *dividers.Style) void {
    _ = lua.getField(-1, "pane_divider_chars");
    defer lua.pop(1);
    if (!lua.isTable(-1)) return;
    var glyphs: dividers.Glyphs = switch (out.*) {
        .glyphs => |g| g,
        .block => dividers.single,
    };
    inline for (@typeInfo(dividers.Glyphs).@"struct".field_names) |name| {
        if (strField(lua, arena, name)) |v| {
            if (glyphwire.stringWidth(v) == 1) {
                @field(glyphs, name) = v;
            } else {
                conf.warn("pane_divider_chars." ++ name ++ " '{s}' isn't one cell wide; keeping the preset's", .{v});
            }
        }
    }
    out.* = .{ .glyphs = glyphs };
}

/// A chord key (`context_switcher_key`, `theme_switcher_key`,
/// `command_palette_key`, `fullscreen_key`): a string names the chord, `false` turns it off,
/// and anything else keeps `out` as it was.
fn readChordField(lua: *Lua, arena: std.mem.Allocator, comptime name: [:0]const u8, out: *?config.Chord) void {
    switch (lua.getField(-1, name)) {
        .boolean => {
            if (!lua.toBoolean(-1)) out.* = null;
            lua.pop(1);
        },
        .string => {
            lua.pop(1);
            const v = strField(lua, arena, name) orelse return;
            if (config.parseChord(v)) |chord| {
                out.* = chord;
            } else {
                conf.warn(name ++ " '{s}' not a chord; keeping the default", .{v});
            }
        },
        .nil => lua.pop(1),
        else => {
            lua.pop(1);
            conf.warn(name ++ " must be a chord or false; ignored", .{});
        },
    }
}
