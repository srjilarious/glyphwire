// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The tab tooltip: a file's full path, hung from its tab after the
//! pointer has rested on it a moment (`tab_tip_delay_ms` in the config).
//! A keystroke or click takes it down without forgetting the tab, so it
//! stays down until the pointer moves onto another one. Its geometry is
//! `tabs.tipRect` / `tabs.clipHead`; the delay is the `.tab_tip` timer.

const std = @import("std");
const glyphwire = @import("glyphwire");
const homepath = @import("applib").homepath;
const tabs = @import("tabs.zig");
const lspglue = @import("lspglue.zig");
const render_ui = @import("render.zig");
const langconf = @import("langconf.zig");
const role = glyphwire.Color.role;

const ui = @import("ui.zig");
const Ui = ui.Ui;
const mouse = @import("mouse.zig");
const Group = ui.Group;

pub const State = struct {
    /// The tab the pointer is resting on (only tabs with a file behind
    /// them count), whether or not its tooltip is up yet, and its group.
    index: ?usize = null,
    group: ?*Group = null,
    /// The tooltip is up. The `.tab_tip` timer, armed on the move onto
    /// the tab, is what puts it up.
    shown: bool = false,

    /// `g` is going away: forget a tab in it.
    pub fn forgetGroup(self: *State, g: *const Group) void {
        if (self.group != g) return;
        self.group = null;
        self.index = null;
    }
};

/// Follows the pointer for the tab tooltip. Moving onto a tab arms its
/// tooltip after `tab_tooltip_delay_ms`; moving off one takes it down.
/// Moving straight from one tab to the next while a tooltip is up
/// shows the next one at once -- the user is already reading paths, so
/// making them wait again for each is only slower.
///
/// The host has no pointer-left-the-window event, so a pointer that
/// leaves the window from the strip leaves the tooltip up until the
/// next move, key or click.
pub fn track(self: *Ui, cell: glyphwire.CellPos) void {
    var over_group: ?*Group = null;
    const over: ?usize = blk: {
        // A drag and the modal popups own the pointer while they last.
        if (self.pointer.text_drag != null or self.pointer.tab_drag != null or self.finder.isOpen() or self.palette.isOpen() or self.ext.list.isOpen() or self.theme_picker.popup.isOpen() or self.pick.popup.isOpen() or self.grep.popup.isOpen()) break :blk null;
        const g = mouse.groupAt(self, cell) orelse break :blk null;
        const h = mouse.tabAt(g, cell) orelse break :blk null;
        if (h.index >= g.buffers.items.len) break :blk null;
        // `[No Name]` has no path to show.
        if (g.buffers.items[h.index].ed.path == null) break :blk null;
        over_group = g;
        break :blk h.index;
    };
    if (over == self.tab_tip.index and over_group == self.tab_tip.group) return;
    const was_shown = self.tab_tip.shown;
    self.tab_tip.index = over;
    self.tab_tip.group = over_group;
    self.timers.disarm(.tab_tip);
    if (was_shown) {
        self.tab_tip.shown = false;
        self.popups.tab_tip.dirty = true;
    }
    if (over == null) return;
    const delay = delayMs(self);
    if (was_shown or delay == 0) {
        show(self);
        return;
    }
    self.timers.armIn(self.io, .tab_tip, delay);
}

pub fn delayMs(self: *const Ui) i64 {
    const ms = if (self.hl_config) |cfg| cfg.tab_tooltip_delay_ms else langconf.tab_tooltip_delay_ms_default;
    return @intFromFloat(ms);
}

pub fn show(self: *Ui) void {
    self.timers.disarm(.tab_tip);
    if (self.tab_tip.index == null) return;
    self.tab_tip.shown = true;
    self.popups.tab_tip.dirty = true;
}

/// Takes the tooltip down (or stops it going up) for a key or click. The
/// hovered tab is kept, so it doesn't come straight back on the next
/// pointer move within the same tab.
pub fn dismiss(self: *Ui) void {
    self.timers.disarm(.tab_tip);
    if (!self.tab_tip.shown) return;
    self.tab_tip.shown = false;
    self.popups.tab_tip.dirty = true;
}

/// Draws the tab tooltip, or hides its layer: the hovered buffer's
/// absolute path with `$HOME` as `~`, on the hover popup's panel,
/// hanging from the tab (`tabs.tipRect`). A path wider than the window
/// loses its head rather than its file name (`tabs.clipHead`).
pub fn render(self: *Ui, batch: *glyphwire.client.Client.Batch) !void {
    const hide = !self.tab_tip.shown or self.tab_tip.index == null;
    const index = self.tab_tip.index orelse 0;
    const g = self.tab_tip.group orelse return self.popups.tab_tip.hide(batch);
    // The buffer list or the strip may have changed under a tooltip
    // that is still up.
    if (hide or index >= g.buffers.items.len or index >= g.strip.spans.items.len)
        return self.popups.tab_tip.hide(batch);
    const slot = g.buffers.items[index];
    const abs = lspglue.slotAbs(self, slot) orelse return self.popups.tab_tip.hide(batch);

    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = homepath.collapseHome(abs, self.environ.get("HOME"), &home_buf);

    // The window's full width: the statusline spans it.
    const area: tabs.TipArea = .{
        .strip_row = g.tabs_bounds.row,
        .strip_col = g.tabs_bounds.col + g.strip.win.left,
        .scroll = g.strip.scroll,
        .area_col = self.status_bounds.col,
        .area_cols = self.status_bounds.cols,
    };
    const r = tabs.tipRect(g.strip.spans.items[index], glyphwire.stringWidth(path), area) orelse
        return self.popups.tab_tip.hide(batch);
    const clipped = tabs.clipHead(path, r.cols - tabs.tip_chrome_cols);

    try self.popups.tab_tip.place(batch, .{ .row = r.row, .col = r.col, .rows = tabs.tip_rows, .cols = r.cols });
    // A resize keeps whatever the old cells held, so the corner cells
    // (which are otherwise never written) are blanked every time.
    try batch.clear(.{ .layer = self.popups.tab_tip.layer });
    // Transparent, so the panel is the text's background. Between the
    // two corner cells, and padded so a shorter path than last time
    // leaves nothing behind.
    const spans = [_]glyphwire.client.Client.Span{
        .{ .text = if (clipped.ellipsis) tabs.tip_ellipsis else "" },
        .{ .text = clipped.tail },
    };
    try batch.writeSpans(&spans, .{
        .layer = self.popups.tab_tip.layer,
        .row = 0,
        .col = 1,
        .fg = role(.popup_fg),
        .max_cols = r.cols - tabs.tip_chrome_cols,
        .pad = true,
    });
    try self.popups.tab_tip.show(batch);
}
