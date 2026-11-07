// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The two pick-one lists that share one palette popup (`Ui.pick`): the
//! language picker (`:syntax`, "Change Syntax Language") and the focused
//! group's files (Alt+P, "Go to File in Group"). `Ui` methods moved out
//! of ui.zig and aliased back.
//!
//! One popup rather than one each: only one can be up at a time, and
//! each would otherwise need its own row in every place `ui.zig` routes
//! keys, text, clicks, wheel and repaints to a modal (`Modal.pick`).
//! `Ui.pick_kind` says which list it holds; a palette row's id is the
//! row's index in that list's own table.
//!
//! **Languages.** Auto Detect first, then every language the config and
//! the built-ins name, then Plain Text. Each row shows the extensions
//! and file names that claim it, and those are matched too, so `sh`
//! finds bash. The cursor starts on the buffer's language and the
//! highlighted one is shown as it moves, like `:themes`; Enter keeps it
//! (`syntaxglue.setSyntax`: servers, every view, the memo) and Escape
//! puts back what was there.
//!
//! **Group files.** The focused group's tabs, most recently shown first
//! and the shown tab last, so Alt+P Enter goes back to the file before.
//! The order comes from `Slot.last_shown`, stamped by `Ui.setActive`; a
//! tab never shown sorts after the ones that were, in tab order. Enter
//! shows the picked tab, in that group.

const std = @import("std");
const glyphwire = @import("glyphwire");
const palette_mod = @import("applib").palette;
const syntax = @import("applib").syntax;
const syntaxglue = @import("syntaxglue.zig");
const Action = @import("actions.zig").Action;

const ui = @import("ui.zig");
const Ui = ui.Ui;
const hoverui = @import("hoverui.zig");
const completionui = @import("completionui.zig");
const grepglue = @import("grepglue.zig");
const render_ui = @import("render.zig");
const treepane = @import("treepane.zig");
const Slot = ui.Slot;
const Group = ui.Group;

pub const Kind = enum {
    /// `:syntax`.
    syntax,
    /// Alt+P.
    group_files,
};

/// The language row's label for `text`.
const plain_text_label = "Plain Text";
const auto_label = "Auto Detect";

/// What the popup says with nothing matching, per list.
fn style(self: *Ui, kind: Kind) palette_mod.Style {
    var s = ui.paletteStyle(&self.th);
    s.empty_text = switch (kind) {
        .syntax => "No matching languages",
        .group_files => "No matching files",
    };
    return s;
}

/// Shuts whichever other popup is up and resets the shared one for a new
/// list of `kind`.
fn prepare(self: *Ui, kind: Kind) !void {
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    if (self.finder.isOpen()) self.finder.close();
    if (self.palette.isOpen()) self.palette.close();
    if (self.ext_list.isOpen()) self.ext_list.close();
    if (self.theme_picker.popup.isOpen()) self.theme_picker.popup.close();
    if (self.pick.isOpen()) closePick(self);
    grepglue.closeGrep(self);
    // Row ids mean something different in every list: what was picked
    // last time is no ranking for this one.
    self.pick.recent = .{};
    try self.pick.setStyle(style(self, kind));
    self.pick_kind = kind;
}

/// Puts the cursor on row id `id`. The popup hasn't been placed yet, so
/// the rows it will show are estimated from the window, as
/// `openThemePicker` does.
fn selectId(self: *Ui, id: u32) void {
    const l = &self.pick.list.?;
    for (0..l.matchCount()) |row| {
        if (l.matchAt(row).?.id != id) continue;
        l.list.selected = row;
        const s = self.pick.chrome.style;
        l.follow(@max(@min(s.max_rows, self.winSize().rows) -| 3, 1));
        return;
    }
}

// ── Languages ───────────────────────────────────────────────────────

/// `:syntax` (bare) and "Change Syntax Language": every language the
/// focused buffer could be put in, the one it is in highlighted.
pub fn openSyntaxPicker(self: *Ui) !void {
    if (self.pick.isOpen() and self.pick_kind == .syntax) return;
    try prepare(self, .syntax);
    const slot = self.buf;

    const names = try syntax.languageNames(self.alloc, syntaxglue.langs(self));
    defer self.alloc.free(names);
    // Row 0 is auto-detect (null); the last is plain text.
    var rows: std.ArrayList(?[]const u8) = .empty;
    errdefer rows.deinit(self.alloc);
    try rows.append(self.alloc, null);
    for (names) |n| try rows.append(self.alloc, n);
    try rows.append(self.alloc, syntaxglue.plain_text);

    var l = palette_mod.List.init(self.alloc);
    errdefer l.deinit();
    var detail: std.ArrayList(u8) = .empty;
    defer detail.deinit(self.alloc);
    for (rows.items, 0..) |row, i| {
        detail.clearRetainingCapacity();
        const id: u32 = @intCast(i);
        const name = row orelse {
            try detail.print(self.alloc, "now {s}", .{syntaxglue.detectedLanguage(self, slot) orelse syntaxglue.plain_text});
            try l.addWithCommand(id, "auto", auto_label, null, detail.items);
            continue;
        };
        if (std.mem.eql(u8, name, syntaxglue.plain_text)) {
            try l.addWithCommand(id, name, plain_text_label, null, "");
            continue;
        }
        try claims(self, &detail, name);
        try l.addWithCommand(id, name, name, null, detail.items);
    }
    try self.pick.open(l);
    self.pick_langs = try rows.toOwnedSlice(self.alloc);
    self.pick_slot = slot;
    self.pick_before = if (slot.doc.lang_override) |o| try self.alloc.dupe(u8, o) else null;
    self.pick_previewed = null;

    // The cursor on the hand-set language, or on Auto Detect.
    const current: u32 = blk: {
        const o = slot.doc.lang_override orelse break :blk 0;
        for (self.pick_langs, 0..) |r, i| {
            if (r != null and std.mem.eql(u8, r.?, o)) break :blk @intCast(i);
        }
        break :blk 0;
    };
    selectId(self, current);
}

/// What claims language `name`, for its row: every extension and file
/// name any entry of that name lists, space-separated.
fn claims(self: *Ui, out: *std.ArrayList(u8), name: []const u8) !void {
    for (syntaxglue.langs(self)) |d| {
        if (!std.mem.eql(u8, d.name, name)) continue;
        for (d.extensions) |e| {
            if (out.items.len > 0) try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, e);
        }
        for (d.filenames) |f| {
            if (out.items.len > 0) try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, f);
        }
    }
}

/// Whether the tab the picker was opened for is still open.
fn pickSlotAlive(self: *Ui) bool {
    const want = self.pick_slot orelse return false;
    for (self.group_list.items) |g| {
        for (g.buffers.items) |s| {
            if (s == want) return true;
        }
    }
    return false;
}

/// Shows the highlighted language on the buffer, without telling the
/// servers or remembering it: that waits for Enter.
fn previewSyntax(self: *Ui) void {
    const id = self.pick.selected() orelse return;
    if (self.pick_previewed == id) return;
    if (!pickSlotAlive(self)) return;
    const slot = self.pick_slot.?;
    self.pick_previewed = id;
    syntaxglue.putOverride(self, slot.doc, self.pick_langs[id]) catch return;
    syntaxglue.refreshLanguage(self, slot);
}

fn acceptSyntax(self: *Ui, id: u32) void {
    if (!pickSlotAlive(self)) return;
    const slot = self.pick_slot.?;
    // Back to how it was before the preview, quietly, so `setSyntax`
    // lets go of the servers of the language the file really was in.
    syntaxglue.putOverride(self, slot.doc, self.pick_before) catch {};
    syntaxglue.setSyntax(self, slot, self.pick_langs[id]) catch |err| {
        slot.ed.setStatus("E: can't set the language ({t})", .{err});
        return;
    };
    syntaxglue.reportLanguage(self, slot);
}

fn restoreSyntax(self: *Ui) void {
    if (self.pick_previewed == null or !pickSlotAlive(self)) return;
    const slot = self.pick_slot.?;
    syntaxglue.putOverride(self, slot.doc, self.pick_before) catch {};
    syntaxglue.refreshLanguage(self, slot);
}

// ── Group files ─────────────────────────────────────────────────────

/// The focused group's tabs, most recently shown first and the shown one
/// last. Owned; the caller frees it.
pub fn groupFilesOrder(alloc: std.mem.Allocator, g: *const Group) ![]*Slot {
    const shown = g.slot();
    var out: std.ArrayList(*Slot) = .empty;
    errdefer out.deinit(alloc);
    for (g.buffers.items) |s| {
        if (s != shown) try out.append(alloc, s);
    }
    // Stable, so tabs never shown (all 0) keep their tab order.
    std.mem.sort(*Slot, out.items, {}, moreRecent);
    try out.append(alloc, shown);
    return out.toOwnedSlice(alloc);
}

fn moreRecent(_: void, a: *Slot, b: *Slot) bool {
    return a.last_shown > b.last_shown;
}

/// Alt+P: the focused group's files, to switch between by name.
pub fn openGroupFiles(self: *Ui) !void {
    if (self.pick.isOpen() and self.pick_kind == .group_files) {
        closePick(self);
        return;
    }
    try prepare(self, .group_files);
    const order = try groupFilesOrder(self.alloc, self.grp);
    errdefer self.alloc.free(order);

    var l = palette_mod.List.init(self.alloc);
    errdefer l.deinit();
    for (order, 0..) |s, i| {
        const label = s.ed.path orelse "[No Name]";
        try l.addWithCommand(@intCast(i), label, label, null, if (s.ed.buf.dirty) "modified" else "");
    }
    try self.pick.open(l);
    self.pick_slots = order;
    self.pick_group = self.grp;
    // The most recent other file, so Enter goes straight back to it. With
    // one tab that is the shown one.
    selectId(self, 0);
}

fn acceptGroupFile(self: *Ui, id: u32) void {
    const g = self.pick_group orelse return;
    // The group must be the focused one still, and the tab in it: both
    // can only have changed from outside (a `zoe` forwarded from the
    // shell panel), but a stale pointer is not worth the risk.
    if (g != self.grp) return;
    const want = self.pick_slots[id];
    for (g.buffers.items, 0..) |s, i| {
        if (s != want) continue;
        self.pushJump();
        self.setActive(i);
        self.setFocus(.buffer);
        return;
    }
}

// ── The shared popup ────────────────────────────────────────────────

/// A keystroke while the popup is up. The chord that opens a list closes
/// it again, as Escape does.
pub fn pickKey(self: *Ui, k: glyphwire.KeyEvent) !void {
    const opener: Action = switch (self.pick_kind) {
        .syntax => .selectSyntax,
        .group_files => .findInGroup,
    };
    if (self.keymaps.lookup(self.keyScope(), k.key, k.mods) == opener) {
        self.pick.close();
        return pickOutcome(self, .closed);
    }
    try pickOutcome(self, try self.pick.key(k));
}

/// Typing narrows the list; in the language picker, the best match is
/// shown at once.
pub fn pickText(self: *Ui, t: []const u8) !void {
    try self.pick.text(t);
    try pickOutcome(self, .handled);
}

pub fn pickClick(self: *Ui, cell: glyphwire.CellPos) !void {
    try pickOutcome(self, self.pick.click(cell));
}

/// After the popup took a key or a click: `.accept` acts on the row,
/// `.closed` (the popup already shut) undoes a preview.
pub fn pickOutcome(self: *Ui, outcome: palette_mod.Outcome) !void {
    self.status_dirty = true;
    switch (outcome) {
        .handled => if (self.pick_kind == .syntax) previewSyntax(self),
        .accept => {
            const id = self.pick.selected() orelse return;
            self.pick.close();
            switch (self.pick_kind) {
                .syntax => acceptSyntax(self, id),
                .group_files => acceptGroupFile(self, id),
            }
            endPick(self);
        },
        .closed => {
            if (self.pick_kind == .syntax) restoreSyntax(self);
            endPick(self);
        },
    }
}

/// Closes the popup as Escape would, undoing a preview.
pub fn closePick(self: *Ui) void {
    if (!self.pick.isOpen()) return;
    self.pick.close();
    if (self.pick_kind == .syntax) restoreSyntax(self);
    endPick(self);
}

/// Frees what the open list held.
fn endPick(self: *Ui) void {
    if (self.pick_langs.len > 0) self.alloc.free(self.pick_langs);
    self.pick_langs = &.{};
    if (self.pick_before) |b| self.alloc.free(b);
    self.pick_before = null;
    self.pick_slot = null;
    self.pick_previewed = null;
    if (self.pick_slots.len > 0) self.alloc.free(self.pick_slots);
    self.pick_slots = &.{};
    self.pick_group = null;
}
