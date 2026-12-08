// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Drawing the modal layer: a `Dialog` (a question, an optional field, a
//! row of buttons), F1's menu and its chmod/chown forms. One layer for
//! all of them, centred over the window, only ever one up at a time.
//!
//! `ui.zig` runs the nested event loops that wait on them
//! (`Ui.runDialog`, `Ui.runModal`) and feeds their answers back; this
//! only draws, and turns a click back into the button or the cell it
//! landed on.

const std = @import("std");
const glyphwire = @import("glyphwire");
const lineedit = @import("applib").lineedit;
const actions = @import("actions.zig");
const attrdialog = @import("attrdialog.zig");
const dialog_mod = @import("dialog.zig");
const form_mod = @import("form.zig");
const fieldview = @import("fieldview.zig");
const style = @import("style.zig");

const Batch = glyphwire.Client.Batch;
const Dialog = dialog_mod.Dialog;
const Button = dialog_mod.Button;

/// The window's size in cells, which the layer is centred in.
pub const Win = struct { cols: usize, rows: usize };

pub const DialogView = struct {
    layer: glyphwire.LayerHandle,
    /// Where the layer was last placed, in context cells.
    pos: struct { row: usize, col: usize } = .{ .row = 0, .col = 0 },
    /// Where each dialog button was drawn: its row and column span, in
    /// dialog-layer cells, for a click to hit.
    button_spans: [8]struct { row: usize, col: usize, w: usize } = undefined,

    pub fn hide(self: *const DialogView, client: *glyphwire.Client) void {
        client.setLayerVisible(self.layer, false) catch {};
    }

    pub fn buttonAt(self: *const DialogView, d: *const Dialog, cell: glyphwire.CellPos) ?Button {
            if (cell.row < self.pos.row or cell.col < self.pos.col) return null;
        const r = cell.row - self.pos.row;
        const c = cell.col - self.pos.col;
        for (d.buttons, 0..) |b, i| {
            if (i >= self.button_spans.len) break;
            const s = self.button_spans[i];
            if (r == s.row and c >= s.col and c < s.col + s.w) return b;
        }
        return null;
    }

    pub fn renderDialog(self: *DialogView, client: *glyphwire.Client, d: *const Dialog, win: Win) !void {
            const layer = self.layer;

        // Size: wide enough for the longest message line and the buttons,
        // a comfortable width for a path field, never wider than the
        // window allows.
        var widest: usize = glyphwire.stringWidth(d.title) + 4;
        var lines: usize = 0;
        var it = std.mem.splitScalar(u8, d.message, '\n');
        while (it.next()) |line| {
            widest = @max(widest, glyphwire.stringWidth(line));
            lines += 1;
        }
        var buttons_w: usize = 0;
        for (d.buttons) |b| buttons_w += b.label().len + 4 + 1;
        widest = @max(widest, buttons_w);
        if (d.input != null) widest = @max(widest, 60);
        const max_w = win.cols -| 4;
        const w = @min(widest + 4, @max(max_w, 20));
        const input_rows: usize = if (d.input != null) 2 else 0;
        // title, blank, message, blank, [input, blank], buttons, blank
        const h = @min(1 + 1 + lines + 1 + input_rows + 1 + 1, @max(win.rows -| 2, 6));
        const row0 = (win.rows -| h) / 2;
        const col0 = (win.cols -| w) / 2;
        self.pos = .{ .row = row0, .col = col0 };

        var b = client.batch();
        defer b.deinit();
        try b.setLayerSize(layer, w, h);
        try b.setLayerCellPosition(layer, row0, col0);
        try b.clear(.{ .layer = layer, .bg = style.bg_dialog });

        const title_bg = if (d.danger) style.bg_dialog_danger else style.bg_dialog_title;
        var title_buf: [256]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, " {s} ", .{d.title}) catch d.title;
        const title_col = (w -| glyphwire.stringWidth(title)) / 2;
        try b.clear(.{ .layer = layer, .row = 0, .rows = 1, .bg = title_bg });
        try b.writeText(title, .{ .layer = layer, .row = 0, .col = title_col, .fg = style.fg_title_active, .bg = title_bg, .max_cols = w });

        var row: usize = 2;
        it = std.mem.splitScalar(u8, d.message, '\n');
        while (it.next()) |line| : (row += 1) {
            if (row >= h -| 2) break;
            try b.writeText(line, .{ .layer = layer, .row = row, .col = 2, .fg = style.fg_dialog, .bg = style.bg_dialog, .max_cols = w -| 4 });
        }
        row += 1;

        if (d.input) |*in| {
            const field_w = w -| 4;
            // A password field shows its mask instead, on masked cells,
            // so the text never leaves this process and the ●s never
            // read back out of the grid. See `Dialog.masked`.
            var mask_buf: [512 * dialog_mod.mask_glyph.len]u8 = undefined;
            const shown = if (d.masked)
                dialog_mod.maskText(&mask_buf, in.text(), in.caret)
            else
                dialog_mod.Shown{ .text = in.text(), .caret = in.caret };
            const view = fieldview.fieldView(shown.text, shown.caret, field_w);
            try b.writeText(shown.text[view.start..], .{ .layer = layer, .row = row, .col = 2, .fg = style.fg_dialog, .bg = style.bg_input, .max_cols = field_w, .pad = true, .masked = d.masked });
            // The caret: the character under it (or a blank past the end)
            // drawn in reverse.
            const under = if (shown.caret < shown.text.len) shown.text[shown.caret..lineedit.nextBoundary(shown.text, shown.caret)] else " ";
            try b.writeText(under, .{ .layer = layer, .row = row, .col = 2 + view.caret_col, .fg = style.bg_input, .bg = style.fg_dialog, .masked = d.masked });
            row += 2;
        }

        // Buttons, centred: `[ OK ]` with the hotkey letter picked out
        // when there's no text field to type it into.
        var col = (w -| buttons_w) / 2;
        for (d.buttons, 0..) |btn, i| {
            const label = btn.label();
            const bw = label.len + 4;
            const focused = i == d.focus;
            const bg = if (focused) style.bg_button_focus else style.bg_button;
            var lbuf: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&lbuf, "[ {s} ]", .{label}) catch label;
            try b.writeText(text, .{ .layer = layer, .row = row, .col = col, .fg = style.fg_dialog, .bg = bg });
            if (d.input == null) {
                try b.writeText(label[0..1], .{ .layer = layer, .row = row, .col = col + 2, .fg = style.fg_marked, .bg = bg });
            }
            if (i < self.button_spans.len) self.button_spans[i] = .{ .row = row, .col = col, .w = bw };
            col += bw + 1;
        }

        try b.setLayerVisible(layer, true);
        var sent = try b.send();
        sent.deinit();
    }

    /// `cell` in dialog-layer cells, or null left of or above it.
    pub fn cellOf(self: *const DialogView, cell: glyphwire.CellPos) ?glyphwire.CellPos {
        if (cell.row < self.pos.row or cell.col < self.pos.col) return null;
        return .{ .row = cell.row - self.pos.row, .col = cell.col - self.pos.col };
    }

    /// Sizes the dialog layer to `w` x `h` (clamped to the window),
    /// centres it, clears it and draws the title bar. Returns the size
    /// used.
    fn beginFrame(self: *DialogView, b: *Batch, win: Win, title: []const u8, w_want: usize, h_want: usize, danger: bool) !struct { w: usize, h: usize } {
        const layer = self.layer;
        const w = @min(w_want, @max(win.cols, 10));
        const h = @min(h_want, @max(win.rows, 4));
        const row0 = (win.rows -| h) / 2;
        const col0 = (win.cols -| w) / 2;
        self.pos = .{ .row = row0, .col = col0 };
        try b.setLayerSize(layer, w, h);
        try b.setLayerCellPosition(layer, row0, col0);
        try b.clear(.{ .layer = layer, .bg = style.bg_dialog });

        const title_bg = if (danger) style.bg_dialog_danger else style.bg_dialog_title;
        var title_buf: [256]u8 = undefined;
        const shown = std.fmt.bufPrint(&title_buf, " {s} ", .{title}) catch title;
        try b.clear(.{ .layer = layer, .row = 0, .rows = 1, .bg = title_bg });
        try b.writeText(shown, .{ .layer = layer, .row = 0, .col = (w -| glyphwire.stringWidth(shown)) / 2, .fg = style.fg_title_active, .bg = title_bg, .max_cols = w });
        return .{ .w = w, .h = h };
    }

    /// The F1 menu: one line per entry, worded for what a pick does with
    /// the modifiers held right now, its hotkey picked out, and a hint
    /// under them naming the focused entry's modified chord. The title
    /// turns the warning colour while a pick would run as root.
    pub fn renderMenu(self: *DialogView, client: *glyphwire.Client, menu: *const attrdialog.Menu, menu_keymap: *const actions.Keymap, held: glyphwire.Mods, win: Win) !void {
        const layer = self.layer;

        var hint_buf: [128]u8 = undefined;
        const hint = menuHint(&hint_buf, menu);
        // Wide enough for every wording a line can take, so holding a
        // modifier doesn't resize the dialog under the pointer.
        var widest: usize = @max("File operations".len + 4, glyphwire.stringWidth(hint));
        for (menu_keymap.bindings.items) |bnd| widest = @max(widest, 5 + glyphwire.stringWidth(actions.menuLabel(bnd.action)));
        const n = menu.entries.len;

        var b = client.batch();
        defer b.deinit();
        const size = try self.beginFrame(&b, win, "File operations", widest + 4, n + 5, menu.asRoot(held));

        for (menu.entries, 0..) |entry, i| {
            const row = 2 + i;
            const bg = if (i == menu.focus) style.bg_button_focus else style.bg_dialog;
            try b.clear(.{ .layer = layer, .row = row, .rows = 1, .col = 1, .cols = size.w -| 2, .bg = bg });
            if (menu_keymap.chordFor(entry)) |chord| {
                var kbuf: [48]u8 = undefined;
                try b.writeText(chord.format(&kbuf), .{ .layer = layer, .row = row, .col = 2, .fg = style.fg_marked, .bg = bg });
            }
            const action = menu.shown(i, held);
            const fg = if (actions.isRoot(action)) style.fg_message else style.fg_dialog;
            try b.writeText(actions.menuLabel(action), .{ .layer = layer, .row = row, .col = 5, .fg = fg, .bg = bg, .max_cols = size.w -| 6 });
        }
        try b.writeText(hint, .{ .layer = layer, .row = 3 + n, .col = 2, .fg = style.fg_detail, .bg = style.bg_dialog, .max_cols = size.w -| 4 });

        try b.setLayerVisible(layer, true);
        var sent = try b.send();
        sent.deinit();
    }

    /// A `form.Form`: its widgets where it laid them out, the focused
    /// one highlighted, and its complaint (if any) in the message colour.
    pub fn renderForm(self: *DialogView, client: *glyphwire.Client, f: *const form_mod.Form, win: Win) !void {
        const layer = self.layer;
        var b = client.batch();
        defer b.deinit();
        const size = try self.beginFrame(&b, win, f.title, f.w, f.h, f.danger);

        for (f.widgets.items, 0..) |*wd, i| {
            if (wd.row >= size.h or wd.col >= size.w) continue;
            const focused = i == f.focus;
            const room = size.w - wd.col;
            const at: glyphwire.Client.TextOpts = .{ .layer = layer, .row = wd.row, .col = wd.col, .fg = style.fg_dialog, .bg = style.bg_dialog, .max_cols = room };
            switch (wd.kind) {
                .text => |t| try b.writeText(t, at),
                .field => |fl| {
                    const width = @min(fl.width, room);
                    const text = fl.edit.text();
                    const view = fieldview.fieldView(text, fl.edit.caret, width);
                    var o = at;
                    o.bg = style.bg_input;
                    o.max_cols = width;
                    o.pad = true;
                    try b.writeText(text[view.start..], o);
                    if (focused and view.caret_col < width) {
                        const under = if (fl.edit.caret < text.len) text[fl.edit.caret..lineedit.nextBoundary(text, fl.edit.caret)] else " ";
                        try b.writeText(under, .{ .layer = layer, .row = wd.row, .col = wd.col + view.caret_col, .fg = style.bg_input, .bg = style.fg_dialog });
                    }
                },
                .check, .radio => |t| {
                    const box = switch (wd.kind) {
                        .check => if (t.on) "[x]" else "[ ]",
                        else => if (t.on) "(\u{2022})" else "( )",
                    };
                    var o = at;
                    if (focused) o.bg = style.bg_button_focus;
                    if (t.on) o.fg = style.fg_marked;
                    try b.writeText(box, o);
                    if (t.label.len > 0 and room > 4) {
                        var lo = at;
                        lo.col = wd.col + 4;
                        lo.max_cols = room - 4;
                        if (focused) lo.bg = style.bg_button_focus;
                        try b.writeText(t.label, lo);
                    }
                },
                .button => |btn| {
                    var lbuf: [32]u8 = undefined;
                    var o = at;
                    o.bg = if (focused) style.bg_button_focus else style.bg_button;
                    try b.writeText(std.fmt.bufPrint(&lbuf, "[ {s} ]", .{btn.label()}) catch btn.label(), o);
                },
            }
        }
        if (f.err) |e| {
            try b.writeText(e, .{ .layer = layer, .row = f.error_row, .col = 2, .fg = style.fg_message, .bg = style.bg_dialog, .max_cols = size.w -| 4 });
        }

        try b.setLayerVisible(layer, true);
        var sent = try b.send();
        sent.deinit();
    }

};

/// The line under the F1 menu's entries: the focused entry's first
/// modified chord and what it runs (`Super+M  Change mode as root...`),
/// so the way to the root form is on screen. Borrows `buf`.
pub fn menuHint(buf: []u8, menu: *const attrdialog.Menu) []const u8 {
    if (menu.entries.len == 0) return "";
    const plain = menu.keymap.chordFor(menu.entries[menu.focus]) orelse return "";
    for (menu.keymap.bindings.items) |bnd| {
        if (std.meta.eql(bnd.chord.mods, glyphwire.Mods{})) continue;
        if (bnd.chord.text or bnd.chord.key != plain.key) continue;
        var kbuf: [48]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}  {s}", .{ bnd.chord.format(&kbuf), actions.menuLabel(bnd.action) }) catch "";
    }
    return "";
}

