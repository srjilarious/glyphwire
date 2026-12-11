// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Which theme gwmd draws in, and changing it: `--theme`, `md.conf.lua`'s
//! `theme`, and the `t` picker. zoe's model, sharing its picker rows
//! (`applib/themepicker.zig`):
//!
//! - **window** follows the window's theme, Super+F10 and all. The
//!   default when `md.conf.lua` names no theme.
//! - **config** is `md.conf.lua`'s `theme`, the startup choice when it
//!   sets one.
//! - **a name** is a built-in or one of `md.conf.lua`'s or `theme.lua`'s
//!   `themes`, set as this context's own theme.
//!
//! Every colour gwmd draws is a theme role, so the host recolours the
//! page by itself; what a switch has to redo is the art picked by name
//! (the find bar's and the picker's nine-patch frame), which
//! `Ui.themeChanged` does. The picker applies the highlighted theme as
//! the cursor moves, Enter keeps it, and Escape (or a click outside) puts
//! back the one from before.

const std = @import("std");
const glyphwire = @import("glyphwire");
const applib = @import("applib");
const themes = applib.theme;
const themepicker = applib.themepicker;
const palette = applib.palette;
const config_mod = @import("config.zig");
const Ui = @import("ui.zig").Ui;

const role = glyphwire.Color.role;

pub const Source = themepicker.Source;

/// What a theme choice resolves to: the theme to set as this context's
/// own, or null to follow the window's.
pub const Choice = struct {
    theme: ?themes.Theme,
    source: Source,
};

/// `name` as `--theme` reads it: `window`, `config`, or a theme's name.
/// A null `name` is the startup default, which is `config`:
/// `md.conf.lua`'s theme when it sets one, else the window's. Null when
/// no theme has that name.
pub fn resolve(cfg: *config_mod.Config, name: ?[]const u8) ?Choice {
    const source: Source = if (name) |n| .of(n) else .config;
    switch (source) {
        .window => return .{ .theme = null, .source = .window },
        .config => {
            const own = cfg.ownTheme() orelse return .{ .theme = null, .source = .window };
            return .{ .theme = own, .source = .config };
        },
        .named => {
            const t = cfg.findTheme(name.?) orelse return null;
            return .{ .theme = t, .source = .named };
        },
    }
}

/// The picker's look: the command palette's shape in the theme's popup
/// colours and frame.
pub fn paletteStyle(th: *const themes.Stored) palette.Style {
    var s = palette.default_style;
    s.frame_style = th.panelStyle();
    s.bg = role(.popup_bg);
    s.selected_bg = role(.finder_selected_bg);
    s.selected_fg = role(.finder_selected_fg);
    s.text_fg = role(.fg);
    s.dim_fg = role(.fg_dim);
    s.empty_text = "No matching themes";
    return s;
}

/// The picker popup and what it needs to put things back.
pub const Picker = struct {
    popup: palette.Popup,
    /// The rows, while it is open. Owned.
    choices: []themepicker.Choice = &.{},
    /// What was showing when it opened, for Escape.
    before: themes.Stored = undefined,
    before_source: Source = .window,
    /// The row last applied, if any has been.
    previewed: ?u32 = null,
    /// The row the cursor started on.
    start: ?u32 = null,
};

/// Switches to `choice`: its theme as this context's own, or the
/// window's.
pub fn apply(self: *Ui, choice: Choice) !void {
    if (choice.theme) |t| try applyTheme(self, t) else try followWindow(self);
    self.theme_source = choice.source;
}

fn applyTheme(self: *Ui, t: themes.Theme) !void {
    try self.client.setTheme(&t);
    try self.themeChanged(.init(t));
}

fn followWindow(self: *Ui) !void {
    try self.client.setTheme(null);
    try self.themeChanged(try self.client.getTheme());
}

/// `theme: nord`, or for a theme followed rather than picked by name,
/// where from: `theme: window (nord)`.
pub fn status(self: *Ui) !void {
    switch (self.theme_source) {
        .named => try self.setMessage("theme: {s}", .{self.th.name()}),
        .window, .config => |src| try self.setMessage("theme: {t} ({s})", .{ src, self.th.name() }),
    }
}

/// `t`: every theme gwmd could switch to, the cursor on the one showing.
pub fn open(self: *Ui) !void {
    const p = &self.picker;
    if (p.popup.isOpen()) return;
    const cfg = self.cfg;
    const list = try themepicker.choices(self.alloc, cfg.shared_themes.customs, cfg.themes.customs, cfg.ownTheme(), config_mod.conf_name);
    errdefer self.alloc.free(list);
    try p.popup.open(try themepicker.paletteList(self.alloc, list));
    p.choices = list;
    p.before = self.th;
    p.before_source = self.theme_source;
    p.previewed = null;
    p.start = null;

    const current = themepicker.current(list, self.theme_source, self.th.name()) orelse return;
    p.start = @intCast(current);
    const l = &p.popup.list.?;
    for (0..l.matchCount()) |row| {
        if (l.matchAt(row).?.id != current) continue;
        l.list.selected = row;
        l.follow(@max(@min(p.popup.chrome.style.max_rows, self.win.rows) -| 3, 1));
        break;
    }
}

/// A key while the picker is open. The key that opens it closes it
/// again, as Escape does.
pub fn key(self: *Ui, k: glyphwire.KeyEvent) !void {
    if (self.keymap.lookup(k.key, k.mods) == .selectTheme) {
        self.picker.popup.close();
        return outcome(self, .closed);
    }
    try outcome(self, try self.picker.popup.key(k));
}

/// Typing narrows the list, and the best match is shown at once.
pub fn text(self: *Ui, t: []const u8) !void {
    // Control characters arrive as keys; only printable text types.
    if (t.len == 0 or t[0] < 0x20 or t[0] == 0x7f) return;
    try self.picker.popup.text(t);
    try outcome(self, .handled);
}

/// A left press while the picker is open: a row picks it, anywhere
/// outside closes it.
pub fn click(self: *Ui, cell: glyphwire.CellPos) !void {
    try outcome(self, self.picker.popup.click(cell));
}

/// Draws the popup over the page and status line.
pub fn render(self: *Ui) !void {
    var b = self.client.batch();
    defer b.deinit();
    try self.picker.popup.render(&b, .{ .cols = self.win.cols, .rows = self.win.rows });
    var sent = try b.send();
    sent.deinit();
}

fn outcome(self: *Ui, o: palette.Outcome) !void {
    const p = &self.picker;
    switch (o) {
        .handled => preview(self),
        .accept => {
            preview(self);
            p.popup.close();
            // Picking the row already showing changes nothing.
            if (p.previewed) |id| self.theme_source = p.choices[id].source;
            end(self);
            try status(self);
        },
        .closed => {
            if (p.previewed != null) {
                // `name()` and `panelStyle()` point into the copy, so it
                // has to be a local that outlives the call.
                var before = p.before;
                const restored = if (p.before_source != .window) blk: {
                    var t = before.theme;
                    t.name = before.name();
                    t.panel_style = before.panelStyle();
                    break :blk applyTheme(self, t);
                } else followWindow(self);
                restored catch |err| try self.setMessage("theme switch failed ({t})", .{err});
                self.theme_source = p.before_source;
            }
            end(self);
        },
    }
}

/// Applies the highlighted theme unless it is already the one applied
/// (or showing, before anything was).
fn preview(self: *Ui) void {
    const p = &self.picker;
    const id = p.popup.selected() orelse return;
    if (p.previewed == id) return;
    if (p.previewed == null and p.start == id) return;
    p.previewed = id;
    const choice = &p.choices[id];
    const applied = if (choice.theme) |t| applyTheme(self, t) else followWindow(self);
    applied catch |err| {
        self.setMessage("theme switch failed ({t})", .{err}) catch {};
    };
}

fn end(self: *Ui) void {
    const p = &self.picker;
    if (p.choices.len > 0) self.alloc.free(p.choices);
    p.choices = &.{};
    p.start = null;
    p.previewed = null;
}

/// Frees the rows if the picker is still open at exit.
pub fn deinit(self: *Ui) void {
    end(self);
    self.picker.popup.deinit();
}
