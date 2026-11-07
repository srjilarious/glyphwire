// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The `/` / Ctrl+F find bar's box: where its parts sit, which part a
//! click lands on, and drawing it. Laid out like zoe's find widget
//! (`zoe/findbar.zig`), less replace and the toggles a reader has no use
//! for, plus fuzzy:
//!
//!     ┌──────────────────────────────────────────┐
//!     │ [find text          ] Aa ~  3 of 12  ↑ ↓ × │
//!     └──────────────────────────────────────────┘
//!
//! on the theme's panel nine-patch, whose frame takes the first and last
//! columns. `Aa` is lit while the search is case-sensitive -- which in
//! smart case depends on the query -- and `~` while it is fuzzy. The
//! search itself is `Ui`'s (`search.zig` does the matching); this only
//! shows it. `layout` and `hit` are pure, for the tests.

const std = @import("std");
const glyphwire = @import("glyphwire");
const lineedit = @import("applib").lineedit;

const role = glyphwire.Color.role;
const Batch = glyphwire.Client.Batch;

/// A part of the bar a click can land on.
pub const Zone = enum { field, case, fuzzy, prev, next, close };

pub const count_cols = 11;
/// The field widths the bar picks between.
pub const min_field_cols = 6;
pub const max_field_cols = 30;
/// The bar less its field: the frame's two columns, the gaps, `Aa ~`,
/// the count and `↑ ↓ ×`.
pub const fixed_cols = 1 + 1 + 2 + 1 + 1 + 2 + count_cols + 1 + 5 + 1 + 1;

pub const Layout = struct {
    cols: usize,
    field_col: usize,
    field_cols: usize,
    case_col: usize,
    fuzzy_col: usize,
    count_col: usize,
    prev_col: usize,
    next_col: usize,
    close_col: usize,
};

/// The bar's layout in a window `win_cols` wide, or null when it can't
/// fit at all. A cell of the window is left free on each side.
pub fn layout(win_cols: usize) ?Layout {
    if (win_cols < fixed_cols + min_field_cols + 2) return null;
    const field: usize = @min(win_cols - 2 - fixed_cols, max_field_cols);
    const field_col: usize = 1;
    const case_col = field_col + field + 1;
    const fuzzy_col = case_col + 3;
    const count_col = fuzzy_col + 3;
    const prev_col = count_col + count_cols + 1;
    return .{
        .cols = fixed_cols + field,
        .field_col = field_col,
        .field_cols = field,
        .case_col = case_col,
        .fuzzy_col = fuzzy_col,
        .count_col = count_col,
        .prev_col = prev_col,
        .next_col = prev_col + 2,
        .close_col = prev_col + 4,
    };
}

/// The part of the bar at column `col` (within it), or null for the
/// space between parts.
pub fn hit(l: Layout, col: usize) ?Zone {
    if (col >= l.field_col and col < l.field_col + l.field_cols) return .field;
    if (col >= l.case_col and col < l.case_col + 2) return .case;
    if (col == l.fuzzy_col) return .fuzzy;
    if (col == l.prev_col) return .prev;
    if (col == l.next_col) return .next;
    if (col == l.close_col) return .close;
    return null;
}

/// The count's text: "3 of 12", "No results", or nothing before
/// anything has been typed. `index` is 1-based.
pub fn countText(out: []u8, index: usize, total: usize, empty_query: bool) []const u8 {
    if (empty_query) return "";
    if (total == 0) return "No results";
    return std.fmt.bufPrint(out, "{d} of {d}", .{ index, total }) catch "";
}

/// The byte offset a field showing `text` in `cols` cells starts from,
/// so the caret at byte `caret` is in view.
fn scrollStart(text: []const u8, caret: usize, cols: usize) usize {
    const caret_col = lineedit.displayCol(text, caret);
    if (caret_col < cols) return 0;
    return lineedit.offsetAtCol(text, 0, caret_col - cols + 1);
}

/// What the bar shows.
pub const State = struct {
    query: *const lineedit.LineEdit,
    /// The last search, shown selected until typing replaces it.
    fresh: bool,
    /// Whether the search is matching case right now.
    sensitive: bool,
    fuzzy: bool,
    /// 1-based position of the current hit; 0 with none.
    index: usize,
    total: usize,
};

const field_blanks: [max_field_cols]u8 = @splat(' ');

/// Draws the bar into `layer`, already sized and placed to `l`. Like
/// zoe's, everything but the field's caret and a lit toggle is drawn
/// without a background, so the panel shows through.
pub fn render(batch: *Batch, layer: glyphwire.LayerHandle, l: Layout, s: State) !void {
    try batch.clear(.{ .layer = layer });

    // The field: underlined across its width in the accent colour, the
    // caret an inverted cell, the text red when it finds nothing.
    const text = s.query.text();
    const failed = s.total == 0 and text.len > 0;
    const start = scrollStart(text, s.query.caret, l.field_cols);
    const shown = text[start..];
    const rule = role(.accent);
    try batch.writeText(shown, .{
        .layer = layer,
        .row = 0,
        .col = l.field_col,
        .fg = if (failed) role(.message_error) else role(.popup_fg),
        .bg = if (s.fresh) role(.selection_bg) else null,
        .max_cols = l.field_cols,
        .underline = .single,
        .underline_color = rule,
    });
    const used = @min(lineedit.cellWidth(shown), l.field_cols);
    if (used < l.field_cols) {
        try batch.writeText(field_blanks[0 .. l.field_cols - used], .{
            .layer = layer,
            .row = 0,
            .col = l.field_col + used,
            .underline = .single,
            .underline_color = rule,
            .selectable = false,
        });
    }
    const caret_col = lineedit.displayCol(text, s.query.caret) - lineedit.displayCol(text, start);
    if (caret_col < l.field_cols) {
        const under = if (s.query.caret < text.len) text[s.query.caret..lineedit.nextBoundary(text, s.query.caret)] else " ";
        try batch.writeText(under, .{
            .layer = layer,
            .row = 0,
            .col = l.field_col + caret_col,
            .fg = role(.cursor_fg),
            .bg = role(.cursor_bg),
            .underline = .single,
            .underline_color = rule,
        });
    }

    try toggle(batch, layer, l.case_col, "Aa", s.sensitive);
    try toggle(batch, layer, l.fuzzy_col, "~", s.fuzzy);

    var count_buf: [32]u8 = undefined;
    try batch.writeText(countText(&count_buf, s.index, s.total, text.len == 0), .{
        .layer = layer,
        .row = 0,
        .col = l.count_col,
        .fg = if (failed) role(.message_error) else role(.popup_fg),
        .max_cols = count_cols,
    });
    try batch.writeText("\u{2191} \u{2193} \u{00d7}", .{
        .layer = layer,
        .row = 0,
        .col = l.prev_col,
        .fg = role(.popup_fg),
        .selectable = false,
    });
}

fn toggle(batch: *Batch, layer: glyphwire.LayerHandle, col: usize, label: []const u8, on: bool) !void {
    try batch.writeText(label, .{
        .layer = layer,
        .row = 0,
        .col = col,
        .fg = if (on) role(.accent) else role(.popup_fg),
        .bg = if (on) role(.popup_selected_bg) else null,
        .selectable = false,
    });
}
