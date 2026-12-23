// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The pointer: clicks, drags and what is under a cell.
//!
//! A press in the buffer pane places the cursor; dragging from it turns
//! into a visual selection, a word or a line at a time after a double
//! or triple click. A press on a tab shows it, and dragging the tab
//! drops it on a strip (another group's, or its own to reorder) or on
//! another group's pane (`set_drop_target` shows where). The sidebar,
//! the statusline's path, the find widget, the gutter's fold markers
//! and the strip's arrows each take their own clicks.
//!
//! The hit-testing -- which group, tab, cell or byte a window cell is
//! -- is here too, since the tab tooltip and the drop highlight ask the
//! same questions.

const std = @import("std");
const glyphwire = @import("glyphwire");

const actions = @import("actions.zig");
const completionui = @import("completionui.zig");
const display = @import("display.zig");
const extglue = @import("extglue.zig");
const grepglue = @import("grepglue.zig");
const filedialogglue = @import("filedialogglue.zig");
const hoverui = @import("hoverui.zig");
const motion = @import("motion.zig");
const pickglue = @import("pickglue.zig");
const render_ui = @import("render.zig");
const softwrap = @import("wrap.zig");
const tabs = @import("tabs.zig");
const tabstrip = @import("applib").tabstrip;
const tabtip = @import("tabtip.zig");
const theming = @import("theming.zig");
const treepane = @import("treepane.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const paletteglue = @import("paletteglue.zig");
const groupops = @import("groupops.zig");
const Slot = ui.Slot;
const Group = ui.Group;

/// What a held button is doing, and the drop highlight it shows.
pub const State = struct {
    /// An in-progress left-button drag in the buffer pane. `anchor` is
    /// the buffer byte offset the press landed on; `moved` flips true the
    /// first time the pointer changes cell, which is when the drag turns
    /// into a visual selection (a press+release with no move is a plain
    /// click). Null when no button is down over the pane.
    ///
    /// A double-click (`unit = .word`) or triple-click (`.line`) selects
    /// on the press and starts out `moved`, so its release keeps the
    /// selection; dragging on from there grows it a whole word or line
    /// at a time. `word` is the `[start, end)` span the press landed on,
    /// which a word drag always keeps selected.
    text_drag: ?struct {
        anchor: usize,
        moved: bool,
        unit: enum { char, word, line } = .char,
        word: struct { start: usize, end: usize } = .{ .start = 0, .end = 0 },
    } = null,
    /// A left-button press on a tab, which becomes a tab drag the first
    /// time the pointer leaves the cell it pressed (`moved`). Released
    /// over a tab strip it drops the tab there -- another group's, or its
    /// own to reorder it; over another group's pane, at the end of that
    /// group's tabs. Null when no button is down over a tab.
    tab_drag: ?struct {
        slot: *Slot,
        start: glyphwire.CellPos,
        moved: bool = false,
    } = null,
    /// The drop-target highlight a tab drag is showing (`set_drop_target`):
    /// the slot between two tabs on a strip, or a whole pane. Kept so a
    /// pointer move that stays on the same target sends nothing, and so
    /// the layer showing it can be cleared when the target moves off it.
    drop_shown: ?DropShown = null,
};

/// A drop-target highlight and the layer it is on.
const DropShown = struct {
    layer: glyphwire.LayerHandle,
    target: glyphwire.DropTarget,
};

/// A left-button press or release. In the buffer pane a press moves
/// the caret and arms a drag (which turns into a visual selection the
/// moment the pointer moves); a release with no move is a plain click
/// that clears any selection. Elsewhere it falls through to the tree.
/// glyphwire-host forwards these raw now that zoe owns its context --
/// it only keeps drags that land on its own chrome (dividers,
/// scrollbars).
pub fn handleMouseButton(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
    // A click dismisses the popups the way a keystroke does, with any
    // button, and then does whatever it was going to do.
    if (ev.pressed) {
        _ = hoverui.close(self);
        completionui.closeCompletion(self);
        tabtip.dismiss(self);
    }
    const middle = ev.button == .middle;
    // A right click on a tab copies its file's path; it does nothing
    // anywhere else (there is no context menu).
    if (ev.button == .right) {
        if (!ev.pressed) return;
        const g = groupAt(self, ev.cell) orelse return;
        const h = tabAt(g, ev.cell) orelse return;
        self.copySlotPath(g.buffers.items[h.index]);
        return;
    }
    if (!middle and ev.button != .left) return;

    // While the finder is up it owns the pointer too: a result row
    // opens that file, anywhere outside the popup dismisses it, and
    // the click is swallowed either way -- a modal popup whose buffer
    // moves its cursor behind it is a trap. The release that follows
    // lands here with the popup already closed and nothing dragging,
    // so it does nothing.
    // The jump labels and the backup question don't take the
    // pointer; the list popups do.
    if (self.activeModal()) |m| switch (m) {
        .file_dialog => {
            if (ev.pressed) try filedialogglue.click(self, ev.cell, ev.clicks);
            return;
        },
        .grep => {
            if (ev.pressed) try grepglue.grepClick(self, ev.cell);
            return;
        },
        .pick => {
            if (ev.pressed) try pickglue.pickClick(self, ev.cell);
            return;
        },
        .theme_picker => {
            if (ev.pressed) try theming.pickerOutcome(self, self.theme_picker.popup.click(ev.cell));
            return;
        },
        .ext_list => {
            if (ev.pressed and self.ext.list.click(ev.cell) == .accept) try extglue.acceptList(self);
            return;
        },
        .palette => {
            if (ev.pressed and self.palette.click(ev.cell) == .accept) try paletteglue.accept(self);
            return;
        },
        .finder => {
            if (ev.pressed and self.finder.click(ev.cell) == .accept) try self.acceptFinder();
            return;
        },
        .jump, .recover => {},
        // A click could close a tab the question is waiting on.
        .overwrite => return,
    };

    // A middle click on a tab closes it, the browser way, with the
    // same E37 refusal as its `×`. Anywhere else it does nothing.
    if (middle) {
        if (!ev.pressed) return;
        const g = groupAt(self, ev.cell) orelse return;
        const h = tabAt(g, ev.cell) orelse return;
        if (g != self.grp) groupops.focusGroup(self, g);
        try self.closeBuffer(h.index, false);
        return;
    }

    if (ev.pressed) {
        // The find widget floats over the buffer, so it is asked
        // first; a press anywhere else in the buffer closes it, the
        // way Escape would, before moving the cursor there.
        if (try self.findBarClick(ev.cell)) return;
        if (self.buf.ed.mode == .find and cellInBuffer(self, ev.cell) != null) {
            self.buf.ed.closeFind();
            self.grp.buffer_dirty = true;
        }
        // A press anywhere in a group -- its strip or its pane -- gives
        // it the keyboard first, so what follows acts on that group.
        if (groupAt(self, ev.cell)) |g| {
            if (g != self.grp) groupops.focusGroup(self, g);
        }
        if (self.statusPathAt(ev.cell)) {
            self.copySlotPath(self.buf);
            return;
        }
        if (stripSpotAt(self.grp, ev.cell)) |spot| switch (spot) {
            .back => return stepStrip(self.grp, false),
            .forward => return stepStrip(self.grp, true),
            .strip, .past => {},
        };
        if (tabAt(self.grp, ev.cell)) |h| {
            if (h.close) {
                try self.closeBuffer(h.index, false);
            } else {
                self.setActive(h.index);
                self.pointer.tab_drag = .{ .slot = self.buf, .start = ev.cell };
            }
            return;
        }
        if (foldMarkerAt(self, ev.cell)) |line| {
            try self.buf.ed.toggleFoldAt(line);
            self.focus = .buffer;
            self.grp.buffer_dirty = true;
            self.status_dirty = true;
            return;
        }
        if (cellInBuffer(self, ev.cell)) |byte| {
            self.pointer.text_drag = .{ .anchor = byte, .moved = false };
            if (self.buf.ed.hasSelection()) self.buf.ed.exitVisual();
            self.buf.ed.moveCursorTo(byte);
            // The host counted the clicks: a double selects the word
            // under the pointer, a triple its line, both on the press.
            switch (ev.clicks) {
                2 => {
                    const w = motion.wordAt(self.buf.ed.buf, byte);
                    self.pointer.text_drag = .{ .anchor = byte, .moved = true, .unit = .word, .word = .{ .start = w.start, .end = w.end } };
                    self.buf.ed.setVisualSelection(w.start, lastByteOf(self, w.start, w.end));
                },
                3 => {
                    self.pointer.text_drag = .{ .anchor = byte, .moved = true, .unit = .line };
                    self.buf.ed.setVisualLineSelection(byte, byte);
                },
                else => {},
            }
            self.focus = .buffer;
            self.buf.full_redraw = true;
            self.grp.buffer_dirty = true;
            self.status_dirty = true;
        } else {
            try handleTreeClick(self, ev);
        }
        return;
    }

    // Released.
    if (self.pointer.tab_drag) |td| {
        self.pointer.tab_drag = null;
        showDropTarget(self, null);
        // Ctrl held at the drop copies: a new view of the file
        // there, the dragged tab staying where it was.
        if (td.moved) try dropTab(self, td.slot, ev.cell, ev.mods.ctrl);
        return;
    }
    if (self.pointer.text_drag) |d| {
        self.pointer.text_drag = null;
        // A plain click (no drag): make sure no selection lingers.
        if (!d.moved and self.buf.ed.hasSelection()) {
            self.buf.ed.exitVisual();
        }
        // A selection dropped here is repainted by `renderBuffer`'s
        // selection diff, like any other change to it.
        self.grp.buffer_dirty = true;
        self.status_dirty = true;
    }
}

/// A pointer move with the left button down: extend the buffer-pane
/// selection to the cell under the pointer, entering visual mode on
/// the first real move.
pub fn handleMouseDrag(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
    if (self.pointer.tab_drag) |*td| {
        // Closed from the keyboard with the button still down.
        if (groupops.findSlot(self, td.slot) == null) {
            self.pointer.tab_drag = null;
            showDropTarget(self, null);
            return;
        }
        if (!td.moved and (ev.cell.row != td.start.row or ev.cell.col != td.start.col)) {
            td.moved = true;
            // There is no ghost tab; the status line and the drop
            // target are what show a drag is on.
            self.buf.ed.setStatus("Moving tab \"{s}\" -- release over a tab strip or editor pane", .{tabs.labelFor(td.slot.ed.path)});
            self.status_dirty = true;
        }
        if (td.moved) showDropTarget(self, tabDropTarget(self, ev.cell));
        return;
    }
    if (self.pointer.text_drag) |*d| {
        const byte = cellToBufferByte(self, ev.cell);
        if (!d.moved) {
            if (byte == d.anchor) return;
            d.moved = true;
        } else if (motion.clampNormal(self.buf.ed.buf, byte) == self.buf.ed.cursor) {
            // A new cell, but the same selection end -- past the end
            // of a line, or across the columns of one tab. Nothing to
            // redraw.
            return;
        }
        switch (d.unit) {
            .char => self.buf.ed.setVisualSelection(d.anchor, byte),
            .line => self.buf.ed.setVisualLineSelection(d.anchor, byte),
            // Whole words both ways: the far end of the word the
            // double-click landed on stays the anchor, and the moving
            // end snaps to the edge of the word under the pointer.
            .word => {
                const w = motion.wordAt(self.buf.ed.buf, byte);
                if (byte < d.word.start) {
                    self.buf.ed.setVisualSelection(lastByteOf(self, d.word.start, d.word.end), w.start);
                } else {
                    self.buf.ed.setVisualSelection(d.word.start, lastByteOf(self, w.start, w.end));
                }
            },
        }
        // Just dirty: `renderBuffer` repaints the rows whose highlight
        // the step changed, not the whole pane.
        self.grp.buffer_dirty = true;
        self.status_dirty = true;
    }
}

/// Where a dragged tab lands when the button comes up over `cell`: on
/// a tab strip, in front of the tab whose left half is under the
/// pointer (`tabs.dropIndex`); on a group's pane, at the end of its
/// tabs. Anywhere else -- the tree, the statusline, its own pane --
/// it stays put. With `copy` (Ctrl held), another group gets a new
/// view of the file instead (`copyTab`); on its own strip a copy is
/// just the reorder, since a group shows a file once.
pub fn dropTab(self: *Ui, slot: *Slot, cell: glyphwire.CellPos, copy: bool) !void {
    self.buf.ed.status.clearRetainingCapacity();
    self.status_dirty = true;
    const to = groupAt(self, cell) orelse return;
    const from = (groupops.findSlot(self, slot) orelse return).group;
    if (copy and to != from) {
        const index: ?usize = if (dropStripCol(to, cell)) |col| tabs.dropIndex(to.strip.spans.items, col) else null;
        return copyTab(self, slot, to, index);
    }
    if (dropStripCol(to, cell)) |col| {
        const index = tabs.dropIndex(to.strip.spans.items, col);
        try groupops.moveTab(self, slot, to, index);
    } else if (to != self.grp) {
        try groupops.moveTab(self, slot, to, null);
    }
}

/// A new view of `slot`'s file in group `to` at `index` (the end when
/// null), which gets the keyboard; `slot` stays where it is. A group
/// already showing the file just brings that tab forward.
pub fn copyTab(self: *Ui, slot: *Slot, to: *Group, index: ?usize) !void {
    try groupops.unzoom(self);
    if (to.viewOf(slot.doc)) |i| {
        groupops.focusGroup(self, to);
        self.setActive(i);
        return;
    }
    const view = try self.newView(slot);
    errdefer view.deinit(self.alloc);
    const dest = @min(index orelse to.buffers.items.len, to.buffers.items.len);
    try to.buffers.insert(self.alloc, dest, view);
    to.active = dest;
    to.markRedraw();
    groupops.focusGroup(self, to);
    self.setActive(dest);
}

/// What a dragged tab released over `cell` would do, as the highlight
/// that shows it -- the same cases `dropTab` acts on. On a strip, a
/// bar at the gap the tab would land in (`tabs.dropIndex`), in screen
/// columns since the strip is client-scrolled; on another group's
/// pane, the whole pane. Null where the drop does nothing.
pub fn tabDropTarget(self: *const Ui, cell: glyphwire.CellPos) ?DropShown {
    const to = groupAt(self, cell) orelse return null;
    if (dropStripCol(to, cell)) |col| {
        const spans = to.strip.spans.items;
        const index = tabs.dropIndex(spans, col);
        // The left edge of the tab it would go in front of, or the
        // right edge of the last one for the end.
        const at: usize = if (index < spans.len)
            spans[index].start
        else if (spans.len > 0)
            spans[spans.len - 1].end
        else
            0;
        // A gap scrolled out of view is marked at the edge it's past.
        const win = to.strip.win;
        const shown_at = win.paneCol(to.strip.scroll, at) orelse
            if (at < to.strip.scroll) win.left else win.left + win.cols;
        return .{ .layer = to.tabs_layer, .target = .{ .insert = .{ .row = 0, .col = shown_at, .rows = to.tabs_bounds.rows } } };
    }
    if (to != self.grp) return .{ .layer = to.buffer_layer, .target = .layer };
    return null;
}

/// Moves the drop-target highlight to `want`, clearing it off the
/// layer it was on if that changed. Silent when nothing did.
pub fn showDropTarget(self: *Ui, want: ?DropShown) void {
    if (std.meta.eql(self.pointer.drop_shown, want)) return;
    if (self.pointer.drop_shown) |old| {
        if (want == null or want.?.layer != old.layer) self.client.setDropTarget(old.layer, null) catch {};
    }
    if (want) |w| self.client.setDropTarget(w.layer, w.target) catch {};
    self.pointer.drop_shown = want;
}

/// The offset of the last character in the `[start, end)` span of the
/// active buffer -- where a visual selection, whose ends are both
/// inclusive, has to stop to cover exactly that span. `start` for an
/// empty one.
pub fn lastByteOf(self: *const Ui, start: usize, end: usize) usize {
    if (end <= start) return start;
    return motion.prevCodepoint(self.buf.ed.buf, end);
}

/// What is under a root-grid cell of `g`'s strip, or null when the
/// cell isn't in the strip.
pub fn stripSpotAt(g: *const Group, cell: glyphwire.CellPos) ?tabstrip.Spot {
    const b = g.tabs_bounds;
    if (b.cols == 0 or b.rows == 0) return null;
    if (cell.row < b.row or cell.row >= b.row + b.rows) return null;
    if (cell.col < b.col or cell.col >= b.col + b.cols) return null;
    return g.strip.spotAt(cell.col - b.col);
}

/// The tab under a root-grid cell, or null when the cell isn't on
/// one. `stripSpotAt` turns the screen column into a strip column,
/// which the spans `renderTabs` recorded answer directly.
pub fn tabAt(g: *const Group, cell: glyphwire.CellPos) ?tabs.Hit {
    return switch (stripSpotAt(g, cell) orelse return null) {
        .strip => |col| tabs.hit(g.strip.spans.items, col),
        .back, .forward, .past => null,
    };
}

/// The strip column a tab dropped on `cell` is placed by, or null
/// off the strip. An arrow counts as the visible edge next to it, so
/// a drop there lands at the first or last tab in view.
pub fn dropStripCol(g: *const Group, cell: glyphwire.CellPos) ?usize {
    _ = stripSpotAt(g, cell) orelse return null;
    return g.strip.dropCol(cell.col - g.tabs_bounds.col);
}

/// A click on one of `g`'s strip arrows: scrolls the next tab hidden
/// that way into view. The shown tab stays shown.
pub fn stepStrip(g: *Group, forward: bool) void {
    if (g.strip.step(forward)) g.tabs_dirty = true;
}

/// The group whose strip or pane is under `cell`, if any.
pub fn groupAt(self: *const Ui, cell: glyphwire.CellPos) ?*Group {
    for (self.group_list.items) |g| {
        if (g.contains(cell)) return g;
    }
    return null;
}

/// The buffer line whose fold-column cell `cell` is, or null when
/// it isn't one: off the column, a wrapped line's continuation row,
/// or below the buffer's end.
pub fn foldMarkerAt(self: *Ui, cell: glyphwire.CellPos) ?usize {
    if (render_ui.foldWidth(self) == 0) return null;
    const b = self.grp.buffer_bounds;
    if (cell.row < b.row or cell.row >= b.row + b.rows) return null;
    if (cell.col != b.col + render_ui.signWidth(self)) return null;
    render_ui.layoutRows(self) catch return null;
    const r = cell.row - b.row;
    if (r >= self.paint.row_map.items.len) return null;
    const rv = self.paint.row_map.items[r];
    if (rv.sub > 0 or rv.line >= self.buf.ed.buf.lineCount()) return null;
    return rv.line;
}

/// The buffer byte offset under grid cell `cell`, or null if the
/// cell isn't inside the buffer pane -- the test a press uses to
/// decide between a buffer drag and a tree click.
pub fn cellInBuffer(self: *Ui, cell: glyphwire.CellPos) ?usize {
    const b = self.grp.buffer_bounds;
    if (b.cols == 0 or b.rows == 0) return null;
    if (cell.row < b.row or cell.row >= b.row + b.rows) return null;
    if (cell.col < b.col or cell.col >= b.col + b.cols) return null;
    return cellToBufferByte(self, cell);
}

/// The buffer byte offset under grid cell `cell`, clamping the cell
/// into the buffer pane first so a drag that wanders out of the pane
/// still tracks its nearest edge.
pub fn cellToBufferByte(self: *Ui, cell: glyphwire.CellPos) usize {
    const b = self.grp.buffer_bounds;
    const rows = @max(b.rows, 1);
    const screen_row = std.math.clamp(cell.row, b.row, b.row + rows - 1) - b.row;
    const last_line = self.buf.ed.buf.lineCount() - 1;
    render_ui.layoutRows(self) catch return self.buf.ed.buf.lineStart(@min(self.buf.top_line, last_line));
    var rv: render_ui.RowView = if (screen_row < self.paint.row_map.items.len)
        self.paint.row_map.items[screen_row]
    else
        .{ .line = last_line + 1, .sub = 0, .left = self.buf.left_col, .cols = render_ui.textCols(self), .last = true };
    const line = @min(rv.line, last_line);

    const line_text = self.buf.ed.buf.lineText(self.alloc, line) catch
        return self.buf.ed.buf.lineStart(line);
    defer self.alloc.free(line_text);
    const opts = render_ui.displayOpts(self);
    // Below the end of the buffer: the last line's last row, as if
    // the click had landed on it.
    if (rv.line > last_line and self.buf.ed.wrap) {
        const place = softwrap.rowAt(line_text, opts, render_ui.textCols(self), std.math.maxInt(usize));
        rv = .{ .line = line, .sub = place.index, .left = place.row.start_col, .cols = place.row.end_col - place.row.start_col, .last = true };
    }

    const text_left = b.col + render_ui.gutterWidth(self);
    const rel_col = if (cell.col > text_left) cell.col - text_left else 0;
    var dcol = rv.left + rel_col;
    // Past the end of a wrapped row that isn't its line's last is
    // still that row, not the start of the next one.
    if (!rv.last and rv.cols > 0 and dcol >= rv.left + rv.cols) dcol = rv.left + rv.cols - 1;

    return self.buf.ed.buf.lineStart(line) + display.byteAtCol(line_text, dcol, opts);
}

/// Whether zoe's context is the one currently on screen. Used to
/// ignore broadcasts (`copy_request`) meant for whoever is visible.
/// Assumes visible until the first `context` notification arrives.
pub fn isVisible(self: *Ui) bool {
    const vc = self.listener.visibleContext() orelse return true;
    return vc.context == self.context;
}

pub fn handleTreeClick(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
    if (!self.side.visible) return;
    // The click reports a root-grid cell; the panes are laid out on
    // that same grid, so a hit test is just the pane's bounds.
    const b = self.side.bounds;
    if (ev.cell.row < b.row or ev.cell.row >= b.row + b.rows) return;
    if (ev.cell.col < b.col or ev.cell.col >= b.col + b.cols) return;
    // A click abandons a name being typed -- and takes the virtual
    // row with it, so the index below is the tree's own. A delete
    // question is answered no.
    treepane.cancelTreeEdit(self);
    treepane.cancelTreeAsk(self);

    const index = self.side.scroll.row + (ev.cell.row - b.row);
    if (index >= self.tree.len()) return;
    // A click is a new starting point, so it drops any search the way
    // every other cursor move does.
    treepane.cancelFind(self);
    self.setFocus(.tree);
    treepane.treeGoto(self, index);
    self.status_dirty = true;
    // With a modifier held, whatever `tree_clicks` binds it to -- once,
    // so a double click doesn't start the program twice.
    const user: []const actions.TreeClick = if (self.config) |cfg| cfg.tree_clicks else &.{};
    const action = actions.treeClickAction(user, ev.mods);
    if (action != .none) {
        if (ev.clicks <= 1) _ = try self.performUi(action);
        return;
    }
    try treepane.treeActivate(self);
}
