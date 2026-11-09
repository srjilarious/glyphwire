// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Which theme zoe draws in, and changing it: `:theme` and its status,
//! the `:themes` picker (its rows are `applib/themepicker.zig`'s), following the
//! window's theme, and catching every buffer and popup up with a new one
//! (`themeChanged`).
//!
//! Every colour zoe draws is a role the host resolves against this
//! context's theme, so most of the screen recolours by itself; what this
//! does is choose the theme, remember where it came from
//! (`Ui.theme_source`), and redo the few things that don't follow on
//! their own.

const std = @import("std");
const glyphwire = @import("glyphwire");
const themes = @import("applib").theme;
const syntax = @import("applib").syntax;
const palette_mod = @import("applib").palette;
const langconf = @import("langconf.zig");
const themepicker = @import("applib").themepicker;
const treepane = @import("treepane.zig");
const completionui = @import("completionui.zig");
const pickglue = @import("pickglue.zig");
const tabtip = @import("tabtip.zig");

const ui = @import("ui.zig");
const filedialogglue = @import("filedialogglue.zig");
const Ui = ui.Ui;
const hoverui = @import("hoverui.zig");

/// The `:themes` popup and what it needs to put things back.
pub const Picker = struct {
    /// `:themes`: the palette's popup over every theme, modal the same
    /// way. The highlighted one is applied as the cursor moves.
    popup: palette_mod.Popup,
    /// The picker's rows, by palette id. Owned; empty while it's closed.
    choices: []themepicker.Choice = &.{},
    /// What was showing when the picker opened, and where it came from:
    /// Escape puts it back.
    before: themes.Stored = undefined,
    before_source: themepicker.Source = .window,
    /// The row the picker opened on, which is already showing.
    start: ?u32 = null,
    /// The choice the picker last applied; null until it applies one.
    previewed: ?u32 = null,
};

/// `:theme` reports the current theme; `:theme <name>` switches this
/// editor to a built-in or one of `zoe.conf.lua`'s or `theme.lua`'s
/// `themes`; `:theme window` goes back to following the window's.
/// `:theme <name>` switches to a theme by name; `:theme window`
/// follows the window's theme again and `:theme config` goes back to
/// `zoe.conf.lua`'s (the window's when it sets none), either undoing
/// a workspace's or an earlier `:theme`'s choice for this run.
/// `:theme` alone says what is showing and where it comes from.
pub fn themeCommand(self: *Ui, arg: ?[]const u8) void {
    self.status_dirty = true;
    const name = arg orelse return themeStatus(self);
    const cfg: ?*langconf.Config = if (self.config) |*c| c else null;
    const choice = resolveThemeChoice(cfg, name) orelse {
        self.buf.ed.setStatus("E185: Cannot find color scheme '{s}'", .{name});
        return;
    };
    setThemeChoice(self, choice) catch |err| {
        self.buf.ed.setStatus("E: theme switch failed ({t})", .{err});
        return;
    };
    if (themepicker.Source.of(name) == .config and choice.source == .window) {
        self.buf.ed.setStatus("theme: window ({s}; zoe.conf.lua sets no theme)", .{self.th.name()});
    } else themeStatus(self);
}

/// `theme: nord`, or for a theme followed rather than picked by
/// name, where from: `theme: window (nord)`.
pub fn themeStatus(self: *Ui) void {
    switch (self.theme_source) {
        .named => self.buf.ed.setStatus("theme: {s}", .{self.th.name()}),
        .window, .config => |src| self.buf.ed.setStatus("theme: {t} ({s})", .{ src, self.th.name() }),
    }
}

/// What a theme choice resolves to: the theme to set as this
/// context's own, or null to follow the window's.
pub const ThemeChoice = struct {
    theme: ?themes.Theme,
    source: themepicker.Source,
};

/// `name` as `:theme` and a workspace's `theme` read it: `window`,
/// `config`, or a theme's name (null when no theme has it). A null
/// `name` is zoe's startup choice, which `config` is too:
/// `zoe.conf.lua`'s theme when it sets one, else the window's.
pub fn resolveThemeChoice(cfg: ?*langconf.Config, name: ?[]const u8) ?ThemeChoice {
    const source: themepicker.Source = if (name) |n| .of(n) else .config;
    switch (source) {
        .window => return .{ .theme = null, .source = .window },
        .config => {
            const own = if (cfg) |c| c.ownTheme() else null;
            return if (own) |t| .{ .theme = t, .source = .config } else .{ .theme = null, .source = .window };
        },
        .named => {
            const t = (if (cfg) |c| c.findTheme(name.?) else themes.resolve(name.?, &.{})) orelse return null;
            return .{ .theme = t, .source = .named };
        },
    }
}

pub fn setThemeChoice(self: *Ui, choice: ThemeChoice) !void {
    if (choice.theme) |t| try applyTheme(self, t) else try followWindowTheme(self);
    self.theme_source = choice.source;
}

/// Whether `zoe.conf.lua` sets a `theme` of its own.
pub fn configSetsTheme(self: *Ui) bool {
    const cfg = if (self.config) |*c| c else return false;
    return cfg.themes.name != null;
}

/// `:themes`: every theme `:theme` could switch to, in the palette's
/// popup with the cursor on the one showing. Modal like the palette,
/// which it closes.
pub fn openPicker(self: *Ui) !void {
    if (self.theme_picker.popup.isOpen()) return;
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    pickglue.closePick(self);
    if (self.finder.isOpen()) self.finder.close();
    if (self.palette.isOpen()) self.palette.close();
    if (self.ext.list.isOpen()) self.ext.list.close();

    const shared: []const themes.Custom = if (self.config) |*cfg| cfg.shared_themes.customs else &.{};
    const own: []const themes.Custom = if (self.config) |*cfg| cfg.themes.customs else &.{};
    const config_theme = if (self.config) |*cfg| cfg.ownTheme() else null;
    const list = try themepicker.choices(self.alloc, shared, own, config_theme, langconf.conf_name);
    errdefer self.alloc.free(list);
    try self.theme_picker.popup.open(try themepicker.paletteList(self.alloc, list));
    self.theme_picker.choices = list;
    self.theme_picker.before = self.th;
    self.theme_picker.before_source = self.theme_source;
    self.theme_picker.previewed = null;

    // The cursor on the current theme. The popup hasn't been placed
    // yet, so the rows it will show are estimated from the window.
    const current = themepicker.current(list, self.theme_source, self.th.name()) orelse return;
    self.theme_picker.start = @intCast(current);
    const l = &self.theme_picker.popup.list.?;
    for (0..l.matchCount()) |row| {
        if (l.matchAt(row).?.id != current) continue;
        l.list.selected = row;
        const style = self.theme_picker.popup.chrome.style;
        l.follow(@max(@min(style.max_rows, self.winSize().rows) -| 3, 1));
        break;
    }
}

/// A keystroke while the picker is open. The chord that opens it
/// closes it again, as Escape does.
pub fn pickerKey(self: *Ui, k: glyphwire.KeyEvent) !void {
    if (self.keymaps.lookup(self.keyScope(), k.key, k.mods) == .selectTheme) {
        self.theme_picker.popup.close();
        return pickerOutcome(self, .closed);
    }
    try pickerOutcome(self, try self.theme_picker.popup.key(k));
}

/// Typing narrows the list, and the best match is shown at once.
pub fn pickerText(self: *Ui, t: []const u8) !void {
    try self.theme_picker.popup.text(t);
    try pickerOutcome(self, .handled);
}

/// After the popup took a key or a click: the highlighted theme
/// shown, kept on `.accept`, and on `.closed` (the popup already
/// shut) the one from before put back.
pub fn pickerOutcome(self: *Ui, outcome: palette_mod.Outcome) !void {
    self.status_dirty = true;
    switch (outcome) {
        .handled => preview(self),
        .accept => {
            preview(self);
            self.theme_picker.popup.close();
            // Picking the row already showing changes nothing.
            if (self.theme_picker.previewed) |id| self.theme_source = self.theme_picker.choices[id].source;
            endPicker(self);
            themeStatus(self);
        },
        .closed => {
            if (self.theme_picker.previewed != null) {
                var before = self.theme_picker.before;
                const restored = if (self.theme_picker.before_source != .window) blk: {
                    var t = before.theme;
                    t.name = before.name();
                    t.panel_style = before.panelStyle();
                    break :blk applyTheme(self, t);
                } else followWindowTheme(self);
                restored catch |err| self.buf.ed.setStatus("E: theme switch failed ({t})", .{err});
                self.theme_source = self.theme_picker.before_source;
            }
            endPicker(self);
        },
    }
}

/// Applies the highlighted theme unless it is already the one
/// applied (or showing, before anything was).
pub fn preview(self: *Ui) void {
    const id = self.theme_picker.popup.selected() orelse return;
    if (self.theme_picker.previewed == id) return;
    const choice = &self.theme_picker.choices[id];
    if (self.theme_picker.previewed == null and self.theme_picker.start == id) return;
    self.theme_picker.previewed = id;
    const applied = if (choice.theme) |t| applyTheme(self, t) else followWindowTheme(self);
    applied catch |err| {
        self.buf.ed.setStatus("E: theme switch failed ({t})", .{err});
    };
}

pub fn endPicker(self: *Ui) void {
    if (self.theme_picker.choices.len > 0) self.alloc.free(self.theme_picker.choices);
    self.theme_picker.choices = &.{};
    self.theme_picker.start = null;
    self.theme_picker.previewed = null;
}

pub fn followWindowTheme(self: *Ui) !void {
    try self.client.setTheme(null);
    const st = try self.client.getTheme();
    try themeChanged(self, st);
}

/// `:theme <name>`: `t` becomes this context's own theme.
pub fn applyTheme(self: *Ui, t: themes.Theme) !void {
    try self.client.setTheme(&t);
    try themeChanged(self, .init(t));
}

/// Catches up with a theme the host now resolves this context's
/// colours against. Every colour zoe draws is a role reference, so
/// what is on screen recolours by itself; what can't is the popups'
/// nine-patch frame (art, picked by name) and which capture groups
/// get a span at all, so every buffer is repainted once with the
/// highlighters' new capture table (their parse trees are kept). The
/// popups are closed rather than redrawn in place; they come back in
/// the new frame when next asked for.
pub fn themeChanged(self: *Ui, st: themes.Stored) !void {
    const frame_changed = !std.mem.eql(u8, st.panelStyle(), self.th.panelStyle());
    self.th = st;
    const c = self.client;
    const syn = syntax.Theme.fromTheme(&self.th.theme);

    for (self.group_list.items) |g| {
        g.buffer_dirty = true;
        g.tabs_dirty = true;
        for (g.buffers.items) |slot| {
            if (slot.doc.hl) |*h| h.setTheme(syn);
            slot.full_redraw = true;
        }
    }
    if (self.hover.hl) |*h| h.setTheme(syn);

    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    tabtip.dismiss(self);
    try self.popups.applyTheme(c, self.th.panelStyle(), frame_changed);
    if (frame_changed) self.shell.setFrameStyle(self.th.panelStyle());
    try self.finder.setStyle(ui.finderStyle(&self.th));
    try self.palette.setStyle(ui.paletteStyle(&self.th));
    try self.ext.list.setStyle(ui.extListStyle(&self.th));
    try self.theme_picker.popup.setStyle(themepicker.style(ui.paletteStyle(&self.th)));
    // Its preview's highlighter goes too: the colours were the old
    // theme's.
    try self.grep.popup.setStyle(ui.paletteStyle(&self.th));
    try self.file_dialog.dialog.setStyle(filedialogglue.style(&self.th));
    // Restyled per list as it opens; one up now closes like the hover.
    pickglue.closePick(self);

    self.side.dirty = .full;
    self.status_dirty = true;
}
