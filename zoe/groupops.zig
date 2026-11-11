// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Editor groups as the user rearranges them: `:split` / `:vsplit` and
//! Ctrl+W's window commands, focusing a neighbour (Ctrl+hjkl), zooming
//! one group to fill the editor area, moving and copying tabs between
//! groups, and closing a group. The arrangement itself is `groups.zig`'s
//! `Layout`, mirrored one-for-one in host splits; this keeps the two in
//! step and the focused group (`Ui.grp`) pointing somewhere real.

const std = @import("std");
const glyphwire = @import("glyphwire");

const completionui = @import("completionui.zig");
const groups = @import("groups.zig");
const hoverui = @import("hoverui.zig");
const tabtip = @import("tabtip.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const Slot = ui.Slot;
const Group = ui.Group;
const Direction = ui.Direction;

/// The most editor groups the directional search looks at. Far more
/// than fit on a screen; past it, Ctrl+hjkl just can't reach the extras.
const max_groups: usize = 32;

pub fn groupById(self: *const Ui, id: groups.GroupId) *Group {
    for (self.group_list.items) |g| {
        if (g.id == id) return g;
    }
    unreachable; // every id in `layout` has a group
}

/// What fills the editor area: the layout's root, or the zoomed
/// group alone.
pub fn editorsChild(self: *const Ui) glyphwire.SplitChildInput {
    if (self.zoomed) |z| return glyphwire.SplitChildInput.splitWeighted(groupById(self, z.group).col_split, 1);
    return layoutChild(self, self.layout.root);
}

/// Ctrl+W z and `:zoom`: the focused group takes the whole editor
/// area, or the layout comes back. Like gmux's zoom it never touches
/// the layout, only which split sits in the editors' slot; the other
/// groups' layers are hidden as well, since a layer the split walk no
/// longer reaches would otherwise stay drawn where it last was.
pub fn zoomToggle(self: *Ui) !void {
    if (self.zoomed != null) return unzoom(self);
    if (self.group_list.items.len < 2) return;
    if (self.focus == .tree) self.setFocus(.buffer);
    self.zoomed = .{ .group = self.grp.id, .tabs_bounds = self.grp.tabs_bounds, .buffer_bounds = self.grp.buffer_bounds };
    setOtherGroupsVisible(self, false);
    try replaceEditorsSlot(self);
    self.grp.markRedraw();
    self.status_dirty = true;
}

/// Puts the layout back in the editors' slot. A no-op when not zoomed.
/// Every command that changes the layout or moves to another group
/// calls it first -- gmux's (and tmux's) rule.
pub fn unzoom(self: *Ui) !void {
    const z = self.zoomed orelse return;
    self.zoomed = null;
    try replaceEditorsSlot(self);
    // The zoomed group still has the keyboard (everything that moves
    // it elsewhere unzooms first), so "the others" are the hidden ones.
    setOtherGroupsVisible(self, true);
    for (self.group_list.items) |g| {
        if (g.id != z.group) continue;
        g.tabs_bounds = z.tabs_bounds;
        g.buffer_bounds = z.buffer_bounds;
    }
    for (self.group_list.items) |each| each.markRedraw();
    self.status_dirty = true;
}

pub fn setOtherGroupsVisible(self: *Ui, visible: bool) void {
    for (self.group_list.items) |g| {
        if (g == self.grp) continue;
        self.client.setLayerVisible(g.tabs_layer, visible) catch {};
        self.client.setLayerVisible(g.buffer_layer, visible) catch {};
    }
}

/// Re-points the editors' slot of `pane_split` at `editorsChild`,
/// keeping the slot's size (the sidebar's dragged width).
pub fn replaceEditorsSlot(self: *Ui) !void {
    const index: usize = if (self.side.visible) 1 else 0;
    try self.client.replaceSplitChild(self.pane_split, index, .{ .split = editorsChild(self).split.? }, .{});
}

/// The host split child a layout node stands for.
pub fn layoutChild(self: *const Ui, node: *const groups.Node) glyphwire.SplitChildInput {
    return layoutChildWeighted(self, node, 1);
}

pub fn layoutChildWeighted(self: *const Ui, node: *const groups.Node, weight: f32) glyphwire.SplitChildInput {
    return switch (node.kind) {
        .leaf => |id| glyphwire.SplitChildInput.splitWeighted(groupById(self, id).col_split, weight),
        .split => |s| glyphwire.SplitChildInput.splitWeighted(s.handle, weight),
    };
}

pub fn sendSplit(self: *Ui, node: *const groups.Node) !void {
    const s = node.kind.split;
    try self.client.setSplitChildren(s.handle, &.{ layoutChild(self, s.first), layoutChild(self, s.second) }, .{});
}

/// Points the slot that holds `node` -- in its parent split, or in
/// the tree|editor split when it is the layout's root -- at whatever
/// `node` now is, keeping the slot's size.
pub fn replaceInListHolding(self: *Ui, node: *const groups.Node) !void {
    const child: glyphwire.SplitChildInput = .{ .split = layoutChild(self, node).split.? };
    if (node.parent) |p| {
        try self.client.replaceSplitChild(p.kind.split.handle, node.slot().?.index(), child, .{});
    } else {
        // The editors follow the sidebar when it is shown (see
        // `applySplitChildren`).
        const index: usize = if (self.side.visible) 1 else 0;
        try self.client.replaceSplitChild(self.pane_split, index, child, .{});
    }
}

/// The group holding `slot`, and the slot's tab index there.
pub fn findSlot(self: *const Ui, slot: *const Slot) ?Ui.SlotAt {
    for (self.group_list.items) |g| {
        for (g.buffers.items, 0..) |s, i| {
            if (s == slot) return .{ .group = g, .index = i };
        }
    }
    return null;
}

/// Gives `g` the keyboard. The group that had it is repainted too,
/// to take its caret off.
pub fn focusGroup(self: *Ui, g: *Group) void {
    if (g != self.grp) {
        // Before `grp` moves: `unzoom` shows every group but `grp`.
        unzoom(self) catch {};
        self.grp.markRedraw();
        // Into another view of the same file: an insert session left
        // open in the one being left ends here, so the two views'
        // typing never shares a `u`.
        // (A group being closed has let go of its tabs already, and
        // `buf` with them: it is only read while the group has one.)
        if (self.grp.buffers.items.len > 0 and g.slot().doc == self.buf.doc) self.buf.doc.buf.closeUndoGroup();
        self.grp = g;
        self.buf = g.slot();
        _ = self.syncView(self.buf);
        g.markRedraw();
        // The host's caret, when it is drawing one, sits on a group's
        // buffer layer: point it at the new one.
        self.caret.forget();
        completionui.closeCompletion(self);
        _ = hoverui.close(self);
    }
    self.setFocus(.buffer);
    self.status_dirty = true;
}

/// `:vsplit` / `:split` and Ctrl+W v / s: a new group beside (or
/// under) the focused one, which gets the keyboard.
///
/// The new group shows a second view of the current file, the way
/// vim's does: the same text, its own cursor and scroll. `:vsplit
/// <path>` opens that file there instead (a view of it if it is
/// open already). `side` is where the new group goes: after (right
/// of / below) the focused one for every command, before it only for
/// Ctrl+W Shift+H / K moving a tab off the left or top edge, which
/// passes `move` to take the tab itself rather than a view of it.
pub fn splitGroup(self: *Ui, orientation: groups.Orientation, side: groups.Side, path: ?[]const u8) !void {
    return splitGroupWith(self, orientation, side, path, false);
}

pub fn splitGroupWith(self: *Ui, orientation: groups.Orientation, side: groups.Side, path: ?[]const u8, move: bool) !void {
    if (self.focus == .tree) self.setFocus(.buffer);
    const from = self.grp;

    // Resolve what the new group will show before creating anything,
    // so a refused file leaves the layout untouched.
    var fresh: ?*Slot = null;
    var moved: ?*Slot = null;
    if (path) |p| {
        if (self.findPath(p)) |hit| {
            fresh = try self.newView(hit.group.buffers.items[hit.index]);
        } else {
            fresh = self.newSlot(p) catch |err| switch (err) {
                error.NotTextFile => {
                    self.buf.ed.setStatus("E484: \"{s}\" is not a text file", .{p});
                    self.status_dirty = true;
                    return;
                },
                else => return err,
            };
        }
    } else if (move) {
        moved = self.buf;
    } else {
        fresh = try self.newView(self.buf);
    }
    errdefer if (fresh) |f| f.deinit(self.alloc);

    const g = try insertGroup(self, from, orientation, side);
    // Should filling it fail, the group must not stay on screen with
    // no tab: every other path assumes a group has one.
    errdefer if (g.buffers.items.len == 0) {
        if (self.layout.remove(g.id)) |removed| {
            dropGroup(self, g, removed) catch {};
        } else |_| {}
    };

    if (fresh) |f| {
        try g.buffers.append(self.alloc, f);
        fresh = null;
    } else if (moved) |m| {
        try moveSlot(self, m, g, null);
    }
    focusGroup(self, g);
    // Every group's pane just changed size; the `layout` that follows
    // repaints them, but the new one has never drawn at all.
    for (self.group_list.items) |each| each.markRedraw();
}

/// A new, empty group split off `from` on `side`, in the layout and on
/// screen. Its buffer list is empty: the caller gives it a tab before
/// anything draws, or takes it back out.
pub fn insertGroup(self: *Ui, from: *Group, orientation: groups.Orientation, side: groups.Side) !*Group {
    try unzoom(self);
    const size = try self.client.getSize();
    const g = try Ui.makeGroup(self.alloc, self.client, self.next_group_id, size);
    self.next_group_id += 1;
    // Created after the popups and the shell panel, so the new layers
    // would composite over them; split panes never overlap one
    // another, so the bottom of the stack is a safe place for them.
    self.client.lowerLayer(g.buffer_layer, null) catch {};
    self.client.lowerLayer(g.tabs_layer, null) catch {};
    try self.group_list.append(self.alloc, g);

    const handle = try self.client.createSplit(orientation.axis(), .{});
    const node = try self.layout.split(from.id, g.id, orientation, handle, side);
    errdefer if (self.layout.remove(g.id)) |removed| {
        dropGroup(self, g, removed) catch {};
    } else |_| {};
    try sendSplit(self, node);
    try replaceInListHolding(self, node);
    return g;
}

/// Moves `slot` from whichever group holds it into `to`'s tabs at
/// `index` (the end when null), as `to`'s shown tab. A group the move
/// leaves empty gets a scratch buffer rather than closing -- callers
/// that want it gone instead use `moveTab`.
pub fn moveSlot(self: *Ui, slot: *Slot, to: *Group, index: ?usize) !void {
    const at = findSlot(self, slot) orelse return;
    const from = at.group;
    if (from == to) return;
    // `to` has a view of this document already: that one comes
    // forward, and the moved tab goes (a group shows a document once).
    const existing = to.viewOf(slot.doc);
    const dest = existing orelse @min(index orelse to.buffers.items.len, to.buffers.items.len);
    if (existing == null) try to.buffers.insert(self.alloc, dest, slot);
    _ = from.buffers.orderedRemove(at.index);
    if (from.buffers.items.len == 0) {
        const scratch = try self.newSlot(null);
        from.buffers.append(self.alloc, scratch) catch |err| {
            scratch.deinit(self.alloc);
            return err;
        };
    }
    // The same index rule closing a tab uses: a tab left of the shown
    // one going shifts it down, and the shown one going leaves
    // whatever slid into its place.
    if (from.active > at.index) from.active -= 1;
    from.active = @min(from.active, from.buffers.items.len - 1);
    from.markRedraw();

    to.active = dest;
    if (existing != null) {
        slot.deinit(self.alloc);
    } else {
        // The layer it lands on has never shown this buffer.
        slot.full_redraw = true;
        slot.pushed_bar = .{ std.math.maxInt(usize), 0, 0, 0 };
    }
    to.markRedraw();
    if (from == self.grp) self.buf = from.slot();
    if (to == self.grp) self.buf = to.slot();
}

/// Ctrl+W Shift+H/J/K/L and a tab dragged onto another group: moves
/// `slot` into group `to` at `index` (the end when null) and gives
/// `to` the keyboard, so the moved tab is where you keep working.
///
/// Unlike `moveSlot`, a group the move leaves without tabs closes --
/// the same thing closing its last tab does -- rather than being
/// handed a scratch buffer nobody asked for. Within one group it is a
/// reorder.
pub fn moveTab(self: *Ui, slot: *Slot, to: *Group, index: ?usize) !void {
    const at = findSlot(self, slot) orelse return;
    const from = at.group;
    if (from == to) {
        reorderTab(self, from, at.index, index orelse from.buffers.items.len);
        return;
    }
    if (from.buffers.items.len > 1) {
        try moveSlot(self, slot, to, index);
        focusGroup(self, to);
        return;
    }

    // Its only tab: take it out by hand, so `moveSlot` doesn't leave a
    // scratch buffer behind, and close the group it leaves.
    if (to.viewOf(slot.doc)) |i| {
        // `to` has a view of it already, which stands in for it.
        _ = from.buffers.orderedRemove(at.index);
        to.active = i;
        slot.deinit(self.alloc);
    } else {
        const dest = @min(index orelse to.buffers.items.len, to.buffers.items.len);
        try to.buffers.insert(self.alloc, dest, slot);
        _ = from.buffers.orderedRemove(at.index);
        to.active = dest;
        slot.full_redraw = true;
        slot.pushed_bar = .{ std.math.maxInt(usize), 0, 0, 0 };
    }
    // Before the group goes: `grp` must not be left pointing at it.
    focusGroup(self, to);
    const removed = self.layout.remove(from.id) catch return;
    try dropGroup(self, from, removed);
}

/// Moves group `g`'s tab at `from_i` so it lands in front of what is
/// at `to_i` now (`to_i` may be the tab count: the end), keeping it
/// the shown tab if it was.
pub fn reorderTab(self: *Ui, g: *Group, from_i: usize, to_i: usize) void {
    const n = g.buffers.items.len;
    if (from_i >= n) return;
    // Removing it first shifts everything right of it down one.
    const dest = if (to_i > from_i) @min(to_i - 1, n - 1) else to_i;
    if (dest == from_i) return;
    const shown = g.slot();
    const slot = g.buffers.orderedRemove(from_i);
    // Can't fail: the list just gave the slot's capacity back.
    g.buffers.insertAssumeCapacity(dest, slot);
    for (g.buffers.items, 0..) |each, i| {
        if (each == shown) g.active = i;
    }
    g.tabs_dirty = true;
    self.status_dirty = true;
}

/// Ctrl+W Shift+H/J/K/L: moves the shown tab to the group that way.
/// With no group that way, splits one off on that side for it -- as
/// long as there is a tab left behind; a group's only tab has nowhere
/// new to go.
pub fn moveTabToward(self: *Ui, dir: groups.Direction) !void {
    if (self.focus == .tree) return;
    try unzoom(self);
    if (groupFacing(self, self.grp.rect(), self.grp, dir)) |g| {
        try moveTab(self, self.buf, g, null);
        return;
    }
    if (self.grp.buffers.items.len < 2) return;
    const orientation: groups.Orientation = switch (dir) {
        .left, .right => .vertical,
        .up, .down => .horizontal,
    };
    const side: groups.Side = switch (dir) {
        .left, .up => .before,
        .right, .down => .after,
    };
    try splitGroupWith(self, orientation, side, null, true);
}

/// `:close` and Ctrl+W q / c: closes the focused group, its tabs
/// moving to the group that grows into its space -- nothing is
/// abandoned, so nothing needs a `!`. The last group can't be
/// closed (`:q` is how zoe goes away).
pub fn closeGroup(self: *Ui) !void {
    if (self.group_list.items.len < 2) {
        self.buf.ed.setStatus("E444: Cannot close last window", .{});
        self.status_dirty = true;
        return;
    }
    try unzoom(self);
    const g = self.grp;
    const shown = self.buf;
    const removed = self.layout.remove(g.id) catch return;
    const to = groupById(self, removed.focus);

    // Its tabs go along to `to` -- except a lone, untouched scratch
    // buffer: carrying an empty `[No Name]` over is just clutter.
    const lone = g.buffers.items.len == 1;
    // A tab whose document `to` has a view of already goes, since a
    // group shows a document once; `to`'s own view stands in for it.
    var shown_in_to: ?*Slot = null;
    for (g.buffers.items) |slot| {
        if (lone and slot.ed.path == null and !slot.ed.buf.dirty and slot.ed.buf.len() == 0) {
            slot.deinit(self.alloc);
            continue;
        }
        if (to.viewOf(slot.doc)) |i| {
            if (slot == shown) shown_in_to = to.buffers.items[i];
            slot.deinit(self.alloc);
            continue;
        }
        slot.full_redraw = true;
        slot.pushed_bar = .{ std.math.maxInt(usize), 0, 0, 0 };
        try to.buffers.append(self.alloc, slot);
    }
    // `to` shows what `g` was showing, if that came along.
    for (to.buffers.items, 0..) |slot, i| {
        if (slot == shown or slot == shown_in_to) to.active = i;
    }
    g.buffers.clearRetainingCapacity();
    // Before the group goes: `grp` must not be left pointing at it.
    focusGroup(self, to);
    try dropGroup(self, g, removed);
}

/// The other way a group goes: its last tab was closed. Nothing to
/// carry over, and focus goes where `closeGroup`'s would.
pub fn closeEmptyGroup(self: *Ui, g: *Group) !void {
    try unzoom(self);
    const removed = self.layout.remove(g.id) catch return;
    // Before the group goes: `grp` must not be left pointing at it.
    // (`buf` already doesn't point anywhere -- its slot was the one
    // just closed -- and `focusGroup` replaces it without reading it.)
    focusGroup(self, groupById(self, removed.focus));
    try dropGroup(self, g, removed);
}

/// Takes an emptied group off the screen and frees it: its sibling
/// takes the parent split's place (and size) in the host tree, and
/// the group's own layers and split go. `g` must already be out of
/// `layout`, its buffers gone, and `grp` pointing at another group.
pub fn dropGroup(self: *Ui, g: *Group, removed: groups.Layout.Removed) !void {
    try replaceInListHolding(self, removed.replacement);
    self.client.destroySplit(removed.handle, .{}) catch {};
    self.client.destroySplit(g.col_split, .{}) catch {};
    self.client.destroyLayer(g.tabs_layer) catch {};
    self.client.destroyLayer(g.buffer_layer) catch {};
    // Its highlight went with the layer it was on.
    if (self.pointer.drop_shown) |d| {
        if (d.layer == g.tabs_layer or d.layer == g.buffer_layer) self.pointer.drop_shown = null;
    }
    if (self.tab_tip.group == g) {
        tabtip.dismiss(self);
        self.tab_tip.forgetGroup(g);
    }
    for (self.group_list.items, 0..) |each, i| {
        if (each == g) {
            _ = self.group_list.orderedRemove(i);
            break;
        }
    }
    g.buffers.deinit(self.alloc);
    g.strip.deinit(self.alloc);
    self.alloc.destroy(g);
    for (self.group_list.items) |each| each.markRedraw();
}

/// Ctrl+hjkl and Ctrl+W hjkl: the group (or the file tree) that way.
pub fn focusToward(self: *Ui, dir: groups.Direction) void {
    if (self.focus == .tree) {
        // Out of the sidebar: whichever group faces it.
        if (dir != .right) return;
        // Zoomed, the one group on screen is the one facing it.
        if (self.zoomed != null) return focusGroup(self, self.grp);
        const t = self.side.bounds;
        const from: groups.Rect = .{ .row = t.row, .col = t.col, .cols = t.cols, .rows = t.rows };
        focusGroup(self, groupFacing(self, from, null, dir) orelse self.grp);
        return;
    }
    // The other groups' rects are stale while zoomed, and the zoomed
    // one covers the whole area, so measure from the real layout.
    unzoom(self) catch {};
    if (groupFacing(self, self.grp.rect(), self.grp, dir)) |g| {
        focusGroup(self, g);
    } else if (dir == .left and self.side.visible) {
        self.setFocus(.tree);
    }
}

/// The group lying `dir` of the rect `from` -- a group's own (`self`
/// is that group, left out of the search) or the file tree's.
pub fn groupFacing(self: *Ui, from: groups.Rect, self_group: ?*Group, dir: groups.Direction) ?*Group {
    var rects: [max_groups + 1]groups.Rect = undefined;
    var owners: [max_groups + 1]?*Group = undefined;
    rects[0] = from;
    owners[0] = null;
    var n: usize = 1;
    for (self.group_list.items) |g| {
        if (n == rects.len) break;
        if (g == self_group) continue;
        rects[n] = g.rect();
        owners[n] = g;
        n += 1;
    }
    const hit = groups.neighbor(rects[0..n], 0, dir) orelse return null;
    return owners[hit];
}

/// Ctrl+W w / Ctrl+W Ctrl+W: the next group in reading order, with
/// the file tree as the stop after the last one when it is showing --
/// the same tree/buffer toggle the bare Ctrl+W was when there was
/// only one group.
pub fn cycleFocus(self: *Ui) !void {
    try unzoom(self);
    var order: std.ArrayList(groups.GroupId) = .empty;
    defer order.deinit(self.alloc);
    try self.layout.leavesInOrder(self.alloc, &order);
    if (self.focus == .tree) {
        focusGroup(self, groupById(self, order.items[0]));
        return;
    }
    const here = std.mem.indexOfScalar(groups.GroupId, order.items, self.grp.id) orelse 0;
    if (here + 1 < order.items.len) {
        focusGroup(self, groupById(self, order.items[here + 1]));
    } else if (self.side.visible) {
        self.setFocus(.tree);
    } else {
        focusGroup(self, groupById(self, order.items[0]));
    }
}

/// The key after Ctrl+W. Returns false for one that isn't a window
/// command, which is then handled as itself -- vim would drop it, but
/// a key that does something is less surprising than one that
/// silently vanishes.
pub fn windowCommand(self: *Ui, k: glyphwire.KeyEvent) !bool {
    const key = k.key;
    // Shift+H/J/K/L (or a Shift+arrow): take the shown tab that way.
    if (k.shift()) {
        const dir: ?groups.Direction = if (key == .h) .left else ui.focusDirection(key);
        if (dir) |d| {
            try moveTabToward(self, d);
            return true;
        }
    }
    if (key == .v) {
        try splitGroup(self, .vertical, .after, null);
    } else if (key == .s) {
        try splitGroup(self, .horizontal, .after, null);
    } else if (key == .q or key == .c) {
        try closeGroup(self);
    } else if (key == .x) {
        // The tab, not the group: vim's Ctrl+W x swaps windows, which
        // zoe's tab moves already cover.
        try self.closeBuffer(self.grp.active, false);
    } else if (key == .w) {
        try cycleFocus(self);
    } else if (key == .z) {
        try zoomToggle(self);
    } else if (key == .h) {
        // Plain `h` here, not Ctrl+H (hidden files), so the whole of
        // vim's hjkl is available behind the prefix.
        focusToward(self, .left);
    } else if (ui.focusDirection(key)) |dir| {
        focusToward(self, dir);
    } else {
        return false;
    }
    return true;
}
