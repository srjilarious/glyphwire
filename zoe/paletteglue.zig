// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The Ctrl+Shift+P command palette (`applib/palette.zig`): every action
//! the palette admits with its chord in the keymap where the keyboard
//! is, every `:` command without an action of its own, and the commands
//! extensions added. A row's id says which: actions first, numbered by
//! their enum, then the `:` commands (`ex_palette_base`), then the
//! extensions' (`ext_palette_base`).

const std = @import("std");
const glyphwire = @import("glyphwire");

const actions = @import("actions.zig");
const completionui = @import("completionui.zig");
const excommands = @import("excommands.zig");
const extglue = @import("extglue.zig");
const hoverui = @import("hoverui.zig");
const palette_mod = @import("applib").palette;
const pickglue = @import("pickglue.zig");
const treepane = @import("treepane.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;

/// Ctrl+Shift+P. Lists every action `inPalette` admits, each with the
/// chord that runs it where the keyboard is now -- the tree reads the
/// global table, a buffer its mode's -- and its `:` form when it has
/// one; then every `:` command that isn't an action's
/// (`excommands.zig`), then the extensions' commands.
pub fn open(self: *Ui) !void {
    // Modal, like the finder: a tree search left running under it
    // would have nothing to type into, and the hover and completion
    // popups would float over it.
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    pickglue.closePick(self);
    if (self.finder.isOpen()) self.finder.close();

    const scope = self.keyScope();
    var list = palette_mod.List.init(self.alloc);
    errdefer list.deinit();
    var line_buf: [64]u8 = undefined;
    for (std.enums.values(actions.Action)) |a| {
        if (!a.inPalette()) continue;
        const line = if (excommands.forAction(a)) |n| exLine(&line_buf, n) else "";
        try list.addWithCommand(@backingInt(a), @tagName(a), a.paletteLabel(), self.keymaps.chordFor(scope, a), line);
    }
    for (excommands.commands, 0..) |c, i| {
        if (c.action != null) continue;
        try list.addWithCommand(ex_palette_base + @as(u32, @intCast(i)), c.name, c.label, null, exLine(&line_buf, c.name));
    }
    // Extension commands after the actions, numbered on from them.
    if (self.ext.runtime) |rt| for (rt.commands.items, 0..) |c, i| {
        const id: u32 = @intCast(i);
        try list.add(ext_palette_base + id, c.name, c.label, rt.chordFor(scope, id));
    };
    try self.palette.open(list);
}

/// The first palette id that is a `:` command, not an action.
const ex_palette_base: u32 = std.enums.values(actions.Action).len;

/// The first palette id that is an extension command.
const ext_palette_base: u32 = ex_palette_base + excommands.commands.len;

/// `name` as the palette shows a `:` command: `:addfolder`.
pub fn exLine(buf: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, ":{s}", .{name}) catch name;
}

/// Runs whatever the palette is on, closed first so the action sees
/// the editor as it was before Ctrl+Shift+P: the same mode, the same
/// focus. A window action goes to `performUi`, the rest to the
/// editor, and one that doesn't apply where the keyboard is says so
/// in the statusline rather than doing nothing silently.
pub fn accept(self: *Ui) !void {
    const id = self.palette.selected() orelse return self.palette.close();
    self.palette.close();
    self.status_dirty = true;
    if (id >= ext_palette_base) return extglue.runCommand(self, id - ext_palette_base);
    if (id >= ex_palette_base) return runEx(self, excommands.commands[id - ex_palette_base]);
    const action: actions.Action = @fromBackingInt(@intCast(id));
    if (action.isUi()) {
        if (!try self.performUi(action)) notHere(self, action);
        return;
    }
    if (self.focus != .buffer) return notHere(self, action);
    try self.applyOutcome(try self.buf.ed.runAction(action));
    try self.syncPathMenu();
}

/// A `:` command picked from the palette, on the focused buffer's
/// `:` line whether the keyboard was in the buffer or the tree. One
/// that wants an argument waits there for it; the rest run.
pub fn runEx(self: *Ui, c: excommands.ExCommand) !void {
    if (self.focus != .buffer) self.setFocus(.buffer);
    if (c.prefill) |text| {
        try self.buf.ed.openCommandLine(text);
    } else {
        try self.applyOutcome(try self.buf.ed.runCommandLine(c.name));
    }
    try self.syncPathMenu();
}

pub fn notHere(self: *Ui, action: actions.Action) void {
    var buf: [palette_mod.max_label_len]u8 = undefined;
    const label = action.paletteLabel() orelse palette_mod.labelFromName(&buf, @tagName(action));
    self.buf.ed.setStatus("{s}: not available here", .{label});
}

/// A keystroke while the palette is open. Ctrl+Shift+P again closes
/// it; everything else is the palette's (`popupframe.applyKey`).
pub fn key(self: *Ui, k: glyphwire.KeyEvent) !void {
    if (self.keymaps.lookup(self.keyScope(), k.key, k.mods) == .commandPalette) return self.palette.close();
    if (try self.palette.key(k) == .accept) try accept(self);
}
