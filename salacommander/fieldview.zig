// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Drawing a one-row text field: the Alt+D path field, the F2 rename
//! field, and the fields in dialogs and F1's forms all look the same --
//! the text on the input background, scrolled to keep the caret in view,
//! and the caret as the character under it in reverse.

const glyphwire = @import("glyphwire");
const lineedit = @import("applib").lineedit;
const style = @import("style.zig");

const Batch = glyphwire.Client.Batch;
const LineEdit = lineedit.LineEdit;

/// Draws a one-row text field at (`row`, `col`), `width` cells wide,
/// scrolled so the caret stays in it: the text on the input background
/// and the caret as the character under it (or a blank past the end) in
/// reverse, as a dialog's field draws it. A `hint` (only ever given with
/// the caret at the end) follows the text dimmed, the caret over its
/// first character, as gw-shell draws its autosuggestion. Returns the
/// byte the text was drawn from, which a click in the field needs to
/// find its offset.
pub fn writeField(b: *Batch, layer: glyphwire.LayerHandle, in: *const LineEdit, hint: ?[]const u8, row: usize, col: usize, width: usize) !usize {
    const view = fieldView(in.text(), in.caret, width);
    try b.writeText(in.text()[view.start..], .{ .layer = layer, .row = row, .col = col, .fg = style.fg_dialog, .bg = style.bg_input, .max_cols = width, .pad = true });
    const at_end = in.caret == in.text().len;
    const shown_hint: []const u8 = if (at_end) hint orelse "" else "";
    if (shown_hint.len > 0) {
        try b.writeText(shown_hint, .{ .layer = layer, .row = row, .col = col + view.caret_col, .fg = style.fg_hint, .bg = style.bg_input, .max_cols = width -| view.caret_col });
    }
    const under = if (!at_end)
        in.text()[in.caret..lineedit.nextBoundary(in.text(), in.caret)]
    else if (shown_hint.len > 0)
        shown_hint[0..lineedit.nextBoundary(shown_hint, 0)]
    else
        " ";
    try b.writeText(under, .{ .layer = layer, .row = row, .col = col + view.caret_col, .fg = style.bg_input, .bg = style.fg_dialog });
    return view.start;
}

/// Which part of a text field's contents to show so the caret stays in a
/// `width`-cell field: the byte to start drawing from, and the caret's
/// column within the field.
pub fn fieldView(text: []const u8, caret: usize, width: usize) struct { start: usize, caret_col: usize } {
    const w = @max(width, 2);
    var start: usize = 0;
    while (start < caret and lineedit.cellWidth(text[start..caret]) >= w) {
        start = lineedit.nextBoundary(text, start);
    }
    return .{ .start = start, .caret_col = lineedit.cellWidth(text[start..caret]) };
}

