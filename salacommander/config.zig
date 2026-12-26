// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Loads salacommander's startup config,
//! `~/.config/glyphwire/salacommander.conf.lua`: a Lua script that assigns
//! a global `config` table, the same shape as every other glyphwire tool's
//! config. See `salacommander.conf.template.lua` for every key.
//!
//! `keys` rebinds actions by name (see `actions.zig`): each entry maps a
//! chord to an action name, or to `false` to unbind that chord. Entries
//! are applied over the built-in defaults, so a config only lists what it
//! changes. `open_actions` works the same way over
//! `openaction.defaults`, keyed by file extension. `editor` is the one
//! command F4 runs, with the same template rules.

const std = @import("std");
const luaconf = @import("luaconf");
const Lua = luaconf.Lua;
const pane_mod = @import("pane.zig");
const actions = @import("actions.zig");
const keybind = @import("applib").keybind;
const openaction = @import("applib").openaction;
const openactionconf = @import("openactionconf");
const glyphwire = @import("glyphwire");
const dividerconf = @import("dividerconf");
const themeconf = @import("themeconf");
const shellpanel = @import("applib").shellpanel;
const names = @import("applib").names;
const WatchMode = @import("applib").inotify.Mode;
const gitmarks = @import("gitmarks.zig");

pub const conf_name = "salacommander.conf.lua";
const conf: luaconf.Conf = .{ .prog = "salacommander", .name = conf_name };

/// One `keys` entry, validated: a chord and its action, or null to unbind
/// the chord (`false`).
pub const KeyOverride = keybind.Override(actions.Action);

/// F4's editor when the config names none.
pub const default_editor = "zoe";

/// `operation_questions`: what a background job's question ("target
/// exists", "this failed, carry on?") does when it comes up.
pub const OperationQuestions = enum {
    /// Waits, flagged in the bar and in the Ctrl+J operations pane,
    /// until it is answered from there. The default: nothing pops up
    /// over whatever you're doing.
    pane,
    /// Puts the dialog up at once.
    dialog,
};

pub const Config = struct {
    view: pane_mod.ViewMode = .small,
    show_hidden: bool = false,
    /// Where a file name too long for its column is cut; null follows the
    /// window's `name_ellipsis` (`applib/names.zig`).
    name_ellipsis: ?names.Ellipsis = null,
    /// Icon height caps in pixels, as `gw-ls` has them.
    large_icon_px: u32 = 32,
    small_icon_px: u32 = 16,
    /// Listing rows a PageUp / PageDown moves the cursor, the same
    /// `page_lines` name zoe's config uses. Deliberately *not* clamped to
    /// the pane's height: 6 means 6 whatever the window is, so a page is
    /// a predictable jump rather than one that changes with the layout.
    page_lines: usize = 6,
    keys: []KeyOverride = &.{},
    /// `menu_keys`: the F1 menu's own keymap over `actions.menu_defaults`,
    /// in the same shape as `keys`.
    menu_keys: []KeyOverride = &.{},
    /// Applied over `openaction.defaults`; a later entry for the same
    /// extension wins, as `openaction.resolve` scans last-match. Owned.
    open_actions: []openaction.Action = &.{},
    /// F4's command template, owned, or null for `default_editor`. Same
    /// rules as an `open_actions` command (`{sel}`, or the path
    /// appended), including the table form: `{ "vim {sel}", terminal =
    /// true }` runs it on a terminal context of its own.
    editor: ?[]u8 = null,
    /// The editor table's `terminal = true`.
    editor_terminal: bool = false,
    /// `operation_questions`: see `OperationQuestions`.
    operation_questions: OperationQuestions = .pane,
    /// `divider_style` / `divider_chars`: how the host draws the band
    /// between the panes (`applib/dividerconf.zig`). Empty, the default,
    /// inherits the host's `pane_divider_style`.
    divider_style: glyphwire.divider_style.Override = .{},
    /// `theme` / `themes`, read from the same Lua run as everything else
    /// (`applib/themeconf.zig`). Null when the config names no theme and
    /// salacommander follows the window's. Owned; freed by `deinit`.
    theme: ?themeconf.Owned = null,
    /// `shell_position`: where the Ctrl+` shell panel sits -- `"bottom"`
    /// (the default), `"top"`, `"left"`, `"right"` or `"float"`.
    shell_position: shellpanel.Position = .bottom,
    /// `shell_float_percent`: how much of the window a floating panel
    /// takes, each way. Default 80; clamped to 10..100.
    shell_float_percent: u8 = shellpanel.default_float_percent,
    /// `restore_session`: reopen the last run's tabs and folder history
    /// at startup, and save them on quit (`session.zig`). Default true.
    restore_session: bool = true,
    /// `dir_watch`: how each pane follows its directory on disk --
    /// `"auto"` (the default: inotify, polling on network and FUSE
    /// mounts), `"inotify"`, `"poll"` or `"off"`. See `applib/inotify.zig`.
    dir_watch: WatchMode = .auto,
    /// `git_status`: mark each entry's git state by its name, as gw-ls
    /// does (`gitmarks.zig`). Default true; `toggleGitStatus` flips it
    /// for the session.
    git_status: bool = true,
    /// `git_mark_position`: `"column"` (the default) lines the marks up
    /// at the Name column's right edge; `"after_name"` puts each right
    /// after its name, the way gw-ls does.
    git_mark_position: gitmarks.Position = .column,
    /// `git_timeout_ms`: how long a `git status` may run before it's
    /// killed and the listing goes without marks. The listing never
    /// waits for it, so this can be far longer than gw-ls's.
    git_timeout_ms: u32 = gitmarks.default_timeout_ms,
    /// `alt_double_click`: the action an Alt+double-click on a row runs,
    /// by its `keys` name, after landing the cursor there. `false` makes
    /// it a plain double click. A single Alt+click (or drag) is always
    /// the drag out of the window.
    alt_double_click: ?actions.Action = .openSystem,

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        alloc.free(self.keys);
        self.keys = &.{};
        alloc.free(self.menu_keys);
        self.menu_keys = &.{};
        openactionconf.free(alloc, self.open_actions);
        self.open_actions = &.{};
        if (self.editor) |e| alloc.free(e);
        self.editor = null;
        if (self.theme) |t| t.deinit(alloc);
        self.theme = null;
    }

    /// The template F4 runs. Borrowed from the config.
    pub fn editorCommand(self: *const Config) []const u8 {
        return self.editor orelse default_editor;
    }
};

pub const icon_px_min: u32 = 8;
pub const icon_px_max: u32 = 128;
const icon_px: luaconf.Range(u32) = .{ .min = icon_px_min, .max = icon_px_max };
const float_percent: luaconf.Range(u8) = .{
    .min = shellpanel.min_float_percent,
    .max = shellpanel.max_float_percent,
};

/// Bounds for `git_timeout_ms`: long enough for git to start, short
/// enough that a hung one is noticed.
pub const git_timeout_min: u32 = 100;
pub const git_timeout_max: u32 = 60_000;
const git_timeout: luaconf.Range(u32) = .{ .min = git_timeout_min, .max = git_timeout_max };

pub const LoadResult = struct {
    config: Config = .{},
    /// A Lua load/run failure, owned. `config` still holds whatever was
    /// read before it.
    err: ?[]const u8 = null,

    pub fn deinit(self: *LoadResult, alloc: std.mem.Allocator) void {
        self.config.deinit(alloc);
        if (self.err) |e| alloc.free(e);
    }
};

/// Parses `source` (the file's contents). Unknown keys are ignored; a
/// value of the wrong type keeps the default and is logged.
pub fn load(alloc: std.mem.Allocator, source: [:0]const u8) LoadResult {
    var result: LoadResult = .{};
    var ctx: Apply = .{ .alloc = alloc, .cfg = &result.config };
    result.err = conf.run(alloc, source, &ctx, Apply.apply);
    return result;
}

const Apply = struct {
    alloc: std.mem.Allocator,
    cfg: *Config,

    fn apply(self: *Apply, lua: *Lua) void {
        const cfg = self.cfg;
        if (conf.enumValue(lua, pane_mod.ViewMode, "view")) |v| cfg.view = v;
        if (conf.boolean(lua, "show_hidden")) |v| cfg.show_hidden = v;
        if (conf.enumValue(lua, names.Ellipsis, "name_ellipsis")) |v| cfg.name_ellipsis = v;
        if (conf.boolean(lua, "restore_session")) |v| cfg.restore_session = v;
        if (conf.enumValue(lua, WatchMode, "dir_watch")) |v| cfg.dir_watch = v;
        if (conf.boolean(lua, "git_status")) |v| cfg.git_status = v;
        if (conf.enumValue(lua, gitmarks.Position, "git_mark_position")) |v| cfg.git_mark_position = v;
        if (conf.uint(lua, u32, "git_timeout_ms", git_timeout)) |v| cfg.git_timeout_ms = v;
        if (conf.uint(lua, u32, "large_icon_px", icon_px)) |v| cfg.large_icon_px = v;
        if (conf.uint(lua, u32, "small_icon_px", icon_px)) |v| cfg.small_icon_px = v;
        // 0 is not "a screenful", it is nothing, so the floor is 1 -- the
        // rule zoe's `page_lines` follows too.
        if (conf.uint(lua, usize, "page_lines", .{ .min = 1 })) |v| cfg.page_lines = v;
        cfg.keys = conf.keys(lua, self.alloc, actions.Action);
        cfg.menu_keys = conf.keysNamed(lua, self.alloc, "menu_keys", actions.Action);
        cfg.open_actions = openactionconf.read(conf, lua, self.alloc) catch &.{};
        cfg.divider_style = dividerconf.read(lua, conf_name);
        cfg.theme = themeconf.Owned.read(lua, self.alloc, conf_name);
        if (conf.enumValue(lua, shellpanel.Position, "shell_position")) |v| cfg.shell_position = v;
        if (conf.uint(lua, u8, "shell_float_percent", float_percent)) |v| cfg.shell_float_percent = v;
        if (conf.enumValue(lua, OperationQuestions, "operation_questions")) |v| cfg.operation_questions = v;
        self.readEditor(lua);
        self.readAltDoubleClick(lua);
    }

    /// `alt_double_click`: an action name, or `false` for none.
    fn readAltDoubleClick(self: *Apply, lua: *Lua) void {
        _ = lua.getField(-1, "alt_double_click");
        const is_false = lua.typeOf(-1) == .boolean and !lua.toBoolean(-1);
        lua.pop(1);
        if (is_false) {
            self.cfg.alt_double_click = null;
            return;
        }
        if (conf.enumValue(lua, actions.Action, "alt_double_click")) |v| self.cfg.alt_double_click = v;
    }

    /// `editor`: a command, or the `{ command, terminal = bool }` table.
    fn readEditor(self: *Apply, lua: *Lua) void {
        _ = lua.getField(-1, "editor");
        defer lua.pop(1);
        const cmd: openactionconf.Command = switch (lua.typeOf(-1)) {
            .nil => return,
            .string => .{ .command = lua.toString(-1) catch return },
            .table => openactionconf.readCommandTable(conf, lua, "editor") orelse return,
            else => {
                conf.warn("`editor` must be a command or a table; ignored", .{});
                return;
            },
        };
        if (std.mem.trim(u8, cmd.command, " ").len == 0) {
            conf.warn("`editor` is empty; ignored", .{});
            return;
        }
        self.cfg.editor = self.alloc.dupe(u8, cmd.command) catch return;
        self.cfg.editor_terminal = cmd.terminal;
    }
};

/// `load`, reading the file from glyphwire's config directory. A missing
/// file is the normal case: defaults, nothing logged.
pub fn loadFromDir(alloc: std.mem.Allocator, io: std.Io, config_dir: []const u8) Config {
    const src = conf.readIn(alloc, io, config_dir) catch return .{};
    defer alloc.free(src);

    var result = load(alloc, src);
    if (result.err) |e| {
        conf.logRunError(e);
        alloc.free(e);
        result.err = null;
    }
    return result.config;
}
