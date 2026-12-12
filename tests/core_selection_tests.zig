// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Selection in the core: drag, word and line selection, copying it out
//! (`line_join`, unselectable cells), highlights, and multi-click.

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");

// ─── selection & clipboard ─────────────────────────────────────────────

/// A linear selection spanning three rows: the first row is clipped to
/// the start column, the last to the end column, the middle row is taken
/// whole, and each row's trailing blanks are trimmed. Rows join with
/// `\n`.
pub fn selectionTextSpansRowsLinearlyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 6, 0);
    defer layer.deinit();

    try layer.writeText("abcdefgh\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("second line\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("third row here", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // From row 0 col 2 ("cdefgh") through row 2 col 4 ("third"). All ends
    // are live-viewport rows, so `above` is 0/-1/-2.
    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = -2, .col = 4 });

    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("cdefgh\nsecond line\nthird", text);
}

/// The selection endpoints can be given in either order -- `ordered`
/// sorts them into reading order before extraction.
pub fn selectionTextIsOrderIndependentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 0);
    defer layer.deinit();
    try layer.writeText("one\ntwo", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // active end before anchor end in reading order.
    layer.sel.set(.{ .above = -1, .col = 3 }, .{ .above = 0, .col = 0 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("one\ntwo", text);
}

/// A zero-width selection is "nothing selected" as far as text goes; a
/// cleared selection returns null.
pub fn selectionTextEmptyForZeroWidthTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = 0, .col = 2 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("", text);

    layer.sel.clear();
    try testz.expectTrue((try layer.sel.text(alloc)) == null);
}

/// `LayerSelection.colRange` reports the selected span per row for the
/// renderer: clipped on the first/last row, the whole row between, null
/// outside.
pub fn selectionColRangeClipsEndsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();
    try layer.writeText("0123456789\n0123456789\n0123456789", glyphwire.default_style.fg, glyphwire.default_style.bg);

    layer.sel.set(.{ .above = 0, .col = 3 }, .{ .above = -2, .col = 6 });

    try testz.expectTrue(layer.sel.colRange(1) == null); // above the selection
    const first = layer.sel.colRange(0).?;
    try testz.expectEqual(first.start, 3);
    try testz.expectEqual(first.end, 10);
    const mid = layer.sel.colRange(-1).?;
    try testz.expectEqual(mid.start, 0);
    try testz.expectEqual(mid.end, 10);
    const last = layer.sel.colRange(-2).?;
    try testz.expectEqual(last.start, 0);
    try testz.expectEqual(last.end, 7); // end col + 1
    try testz.expectTrue(layer.sel.colRange(-3) == null); // below
}

/// A selection wrapping onto the next line tints each row only up to
/// its last character, not out to the layer's edge -- the same cells the
/// copied text covers. A blank row inside the selection tints nothing.
pub fn selectionColRangeStopsAtRowTextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 0);
    defer layer.deinit();
    try layer.writeText("hello there\n\nnext line", glyphwire.default_style.fg, glyphwire.default_style.bg);

    layer.sel.set(.{ .above = 0, .col = 6 }, .{ .above = -2, .col = 3 });

    const first = layer.sel.colRange(0).?;
    try testz.expectEqual(first.start, 6);
    try testz.expectEqual(first.end, 11);
    try testz.expectTrue(layer.sel.colRange(-1) == null);
    const last = layer.sel.colRange(-2).?;
    try testz.expectEqual(last.start, 0);
    try testz.expectEqual(last.end, 4);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("there\n\nnext", text);
}

/// Two 2x-scaled lines: `ab` on rows 0-1 and `cd` on rows 2-3 (each
/// glyph two cells wide, its lower half the row below). A drag ending on
/// a lower-half row belongs to the glyph row above it, so dragging from
/// `b` back onto the lower half of `a` selects `ab` -- not `b` plus the
/// start of a phantom line -- and the tint covers both rows of each
/// selected glyph. Wrapping onto the second line starts it at its own
/// first glyph, and the copied text skips the fill and the lower rows.
pub fn selectionTracksScaledGlyphRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 6, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;
    try layer.writeTextOpts("ab", fg, bg, .{ .scale = .x2 });
    layer.setProperty(.{ .cursor = .{ .row = 2, .col = 0 } });
    try layer.writeTextOpts("cd", fg, bg, .{ .scale = .x2 });

    // From `b` (row 0, col 2) back onto the lower half of `a` (row 1).
    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = -1, .col = 1 });
    const top = layer.sel.colRange(0).?;
    try testz.expectEqual(top.start, 0);
    try testz.expectEqual(top.end, 4);
    const lower = layer.sel.colRange(-1).?;
    try testz.expectEqual(lower.start, 0);
    try testz.expectEqual(lower.end, 4);
    try testz.expectTrue(layer.sel.colRange(-2) == null);
    {
        const text = (try layer.sel.text(alloc)).?;
        defer alloc.free(text);
        try testz.expectEqualStr("ab", text);
    }

    // From `b` down onto the lower half of `c` (row 3, col 1): two
    // pieces, `b` on the first line and `c` on the second.
    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = -3, .col = 1 });
    const first = layer.sel.colRange(0).?;
    try testz.expectEqual(first.start, 2);
    try testz.expectEqual(first.end, 4);
    const first_lower = layer.sel.colRange(-1).?;
    try testz.expectEqual(first_lower.start, 2);
    try testz.expectEqual(first_lower.end, 4);
    const second = layer.sel.colRange(-2).?;
    try testz.expectEqual(second.start, 0);
    try testz.expectEqual(second.end, 2);
    const second_lower = layer.sel.colRange(-3).?;
    try testz.expectEqual(second_lower.start, 0);
    try testz.expectEqual(second_lower.end, 2);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("b\nc", text);
}

/// Cells written `selectable = false` -- a panel's border and pad --
/// stay out of the tint and the copied text, and a row made of nothing
/// else (the top and bottom border) contributes no line.
pub fn selectionSkipsUnselectableChromeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;
    const chrome: glyphwire.Layer.WriteOpts = .{ .selectable = false };

    try layer.writeTextOpts("+------+", fg, bg, chrome);
    for ([_][]const u8{ "hi", "yo" }, 1..) |line, row| {
        layer.setProperty(.{ .cursor = .{ .row = row, .col = 0 } });
        try layer.writeTextOpts("| ", fg, bg, chrome);
        try layer.writeTextOpts(line, fg, bg, .{ .max_cols = 4, .pad = true });
        try layer.writeTextOpts(" |", fg, bg, chrome);
    }
    layer.setProperty(.{ .cursor = .{ .row = 3, .col = 0 } });
    try layer.writeTextOpts("+------+", fg, bg, chrome);

    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = -3, .col = 7 });
    try testz.expectTrue(layer.sel.colRange(0) == null);
    const row1 = layer.sel.colRange(-1).?;
    try testz.expectEqual(row1.start, 2);
    try testz.expectEqual(row1.end, 4);
    try testz.expectTrue(layer.sel.colRange(-3) == null);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("hi\nyo", text);
}

/// A `masked` write -- a password field's ●s -- marks its cells masked
/// and unselectable, padding included: a selection across the field
/// copies the text either side and nothing of the mask, and a later
/// plain write over a cell clears the flag.
pub fn maskedWriteIsNeverSelectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 12, 2, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;

    try layer.writeTextOpts("pw ", fg, bg, .{});
    try layer.writeTextOpts("\u{25cf}\u{25cf}\u{25cf}", fg, bg, .{ .masked = true, .max_cols = 5, .pad = true });
    try layer.writeTextOpts(" ok", fg, bg, .{});
    for (3..8) |col| {
        try testz.expectTrue(layer.cell(0, col).masked);
        try testz.expectFalse(layer.cell(0, col).selectable);
    }
    try testz.expectFalse(layer.cell(0, 8).masked);

    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 10 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("pw  ok", text);

    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 3 } });
    try layer.writeTextOpts("x", fg, bg, .{});
    try testz.expectFalse(layer.cell(0, 3).masked);
    try testz.expectTrue(layer.cell(0, 3).selectable);
}

/// A layer of vertical text for the `selection_flow` tests: one border
/// cell each side, three two-cell columns between them, read right to
/// left -- あいう in the rightmost column, えおか in the middle, and a
/// short leftmost column holding only き.
fn verticalTextLayer(alloc: std.mem.Allocator) !glyphwire.Layer {
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 0);
    errdefer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;
    const columns = [_][]const []const u8{ &.{ "あ", "い", "う" }, &.{ "え", "お", "か" }, &.{"き"} };
    for (columns, 0..) |chars, i| {
        const col = 5 - i * 2;
        for (chars, 0..) |ch, row| {
            layer.setProperty(.{ .cursor = .{ .row = row, .col = col } });
            try layer.writeTextOpts(ch, fg, bg, .{});
        }
    }
    for (0..4) |row| {
        layer.setProperty(.{ .cursor = .{ .row = row, .col = 0 } });
        try layer.writeTextOpts("|", fg, bg, .{ .selectable = false });
        layer.setProperty(.{ .cursor = .{ .row = row, .col = 7 } });
        try layer.writeTextOpts("|", fg, bg, .{ .selectable = false });
    }
    layer.setProperty(.{ .selection_flow = .{ .mode = .vertical_rl, .column_cols = 2, .origin_col = 1 } });
    return layer;
}

/// A `vertical_rl` selection reads columns right to left, each top to
/// bottom, and copies them one line per column; the short last column
/// adds no blanks.
pub fn verticalSelectionReadsColumnsRightToLeftTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try verticalTextLayer(alloc);
    defer layer.deinit();

    // あ (top of the right column) to き (top of the left one).
    layer.sel.set(.{ .above = 0, .col = 5 }, .{ .above = 0, .col = 1 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("あいう\nえおか\nき", text);

    const row0 = layer.sel.colRange(0).?;
    try testz.expectEqual(row0.start, 1);
    try testz.expectEqual(row0.end, 7);
    // Below き the end column is out, and the blank under it is trimmed.
    const row1 = layer.sel.colRange(-1).?;
    try testz.expectEqual(row1.start, 3);
    try testz.expectEqual(row1.end, 7);
    try testz.expectTrue(layer.sel.colRange(-3) == null);
}

/// A vertical selection that starts and ends mid-column: the start
/// column only from the start's row down, the end column only down to
/// the end's row -- and still one contiguous range per row. Which end is
/// the anchor doesn't matter.
pub fn verticalSelectionClipsFirstAndLastColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try verticalTextLayer(alloc);
    defer layer.deinit();

    // い (row 1, right column) to お (row 1, middle column), dragged
    // backwards so the anchor is the later end.
    layer.sel.set(.{ .above = -1, .col = 3 }, .{ .above = -1, .col = 6 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("いう\nえお", text);

    const row0 = layer.sel.colRange(0).?;
    try testz.expectEqual(row0.start, 3);
    try testz.expectEqual(row0.end, 5);
    const row1 = layer.sel.colRange(-1).?;
    try testz.expectEqual(row1.start, 3);
    try testz.expectEqual(row1.end, 7);
    const row2 = layer.sel.colRange(-2).?;
    try testz.expectEqual(row2.start, 5);
    try testz.expectEqual(row2.end, 7);
}

/// A glyph written with `copy_text` is copied as that text -- a vertical
/// presentation form drawn for punctuation copies as the punctuation --
/// in both selection flows, while an ordinary glyph next to it copies as
/// itself.
pub fn selectionCopiesCopyTextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;

    try layer.writeTextOpts("あ", fg, bg, .{});
    try layer.writeTextOpts("︒", fg, bg, .{ .copy_text = "。", .max_cols = 4, .pad = true });
    try testz.expectEqualStr("︒", layer.cell(0, 2).grapheme());

    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 9 });
    const flat = (try layer.sel.text(alloc)).?;
    defer alloc.free(flat);
    try testz.expectEqualStr("あ。", flat);

    // Overwriting the cell without a `copy_text` drops it.
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 2 } });
    try layer.writeTextOpts("い", fg, bg, .{});
    const plain = (try layer.sel.text(alloc)).?;
    defer alloc.free(plain);
    try testz.expectEqualStr("あい", plain);

    // And the vertical reader honours it too.
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 0 } });
    try layer.writeTextOpts("︑", fg, bg, .{ .copy_text = "、" });
    layer.setProperty(.{ .selection_flow = .{ .mode = .vertical_rl, .column_cols = 2, .origin_col = 0 } });
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = -1, .col = 0 });
    const vertical = (try layer.sel.text(alloc)).?;
    defer alloc.free(vertical);
    try testz.expectEqualStr("あ、", vertical);
}

/// A selection whose ends land mid-character covers whole wide
/// characters: a start on a spacer moves back to its lead, an end on a
/// lead takes in its spacer -- in the tint and the copied text alike.
pub fn selectionSnapsToWholeWideCharactersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();

    // "a" at 0, "日" at 1-2, "本" at 3-4, "b" at 5.
    try layer.writeText("a日本b", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = 0, .col = 3 });

    const range = layer.sel.colRange(0).?;
    try testz.expectEqual(range.start, 1);
    try testz.expectEqual(range.end, 5);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("日本", text);
    // The stored points are left as set.
    try testz.expectEqual(layer.sel.range.?.anchor.col, 2);
}

/// A selection stays pinned to its content as fresh output scrolls rows
/// into history (`scrollOne` bumps both ends' `above`), and is dropped
/// once an end scrolls off the top of retained scrollback.
pub fn selectionFollowsScrollAndDropsOnEvictionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 2); // 2 rows scrollback
    defer layer.deinit();

    try layer.writeText("row0\nrow1", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 4 });

    // Two newlines past the bottom scroll once: the selected row is now
    // one row further above the viewport top.
    try layer.writeText("\n\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.sel.range.?.anchor.above, 1);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("row0", text);

    // Enough further newlines evict that row from the 2-row scrollback.
    try layer.writeText("\n\n\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.sel.range == null);
}

/// `resize` rebuilds the ring buffer, so it drops any selection.
pub fn selectionClearedByResizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 2 });
    try layer.resize(12, 4);
    try testz.expectTrue(layer.sel.range == null);
}

// ─── highlights ───────────────────────────────────────────────────────

/// `LayerSelection.toggleHighlight` flips membership; `isHighlighted` is the per-cell
/// test the renderer runs, and an untagged (`null`) cell is never hit.
pub fn highlightToggleAndMembershipTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();

    try testz.expectFalse(layer.sel.isHighlighted(@enumFromInt(7)));
    try testz.expectFalse(layer.sel.isHighlighted(null));

    try layer.sel.toggleHighlight(@enumFromInt(7));
    try layer.sel.toggleHighlight(@enumFromInt(9));
    try testz.expectTrue(layer.sel.isHighlighted(@enumFromInt(7)));
    try testz.expectTrue(layer.sel.isHighlighted(@enumFromInt(9)));
    try testz.expectFalse(layer.sel.isHighlighted(@enumFromInt(8)));
    try testz.expectEqual(layer.sel.highlighted_ids.items.len, 2);

    try layer.sel.toggleHighlight(@enumFromInt(7)); // off again
    try testz.expectFalse(layer.sel.isHighlighted(@enumFromInt(7)));
    try testz.expectTrue(layer.sel.isHighlighted(@enumFromInt(9)));
    try testz.expectEqual(layer.sel.highlighted_ids.items.len, 1);
}

/// `setHighlights` replaces the whole set; `clearHighlights` empties it.
pub fn highlightSetAndClearIdsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();

    try layer.sel.toggleHighlight(@enumFromInt(1));
    try layer.sel.setHighlights(&.{ @enumFromInt(4), @enumFromInt(5), @enumFromInt(6) });
    try testz.expectEqual(layer.sel.highlighted_ids.items.len, 3);
    try testz.expectFalse(layer.sel.isHighlighted(@enumFromInt(1)));
    try testz.expectTrue(layer.sel.isHighlighted(@enumFromInt(5)));

    layer.sel.clearHighlights();
    try testz.expectEqual(layer.sel.highlighted_ids.items.len, 0);
}

/// Highlights are keyed by metadata id, not rows, so a `resize` leaves the
/// set intact (the tagged cells keep their tags through the reflow).
pub fn highlightSurvivesResizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    try layer.sel.setHighlights(&.{ @enumFromInt(2), @enumFromInt(3) });
    try layer.resize(12, 4);
    try testz.expectEqual(layer.sel.highlighted_ids.items.len, 2);
    try testz.expectTrue(layer.sel.isHighlighted(@enumFromInt(3)));
}

/// `setClipboard` replaces the buffer and bumps the serial each call;
/// `clipboardText` reads it back. Session-wide: one buffer whichever
/// context is on screen.
pub fn sessionClipboardBufferRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();

    try testz.expectEqualStr("", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 0);

    try session.setClipboard("hello");
    try testz.expectEqualStr("hello", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 1);

    try session.setClipboard("world!");
    try testz.expectEqualStr("world!", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 2);
}

// ── Multi-click selection ───────────────────────────────────────────────

pub fn clickCounterChainsDoubleAndTripleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    var c: glyphwire.ClickCounter = .{};
    try testz.expectEqual(c.press(0, .{ .x = 10, .y = 10 }, 1000), 1);
    try testz.expectEqual(c.press(0, .{ .x = 12, .y = 9 }, 1200), 2);
    try testz.expectEqual(c.press(0, .{ .x = 12, .y = 9 }, 1400), 3);
    // Past a triple: a fresh single click, not a fourth.
    try testz.expectEqual(c.press(0, .{ .x = 12, .y = 9 }, 1500), 1);
}

pub fn clickCounterResetsOnTimeDistanceOrButtonTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    var c: glyphwire.ClickCounter = .{};
    _ = c.press(0, .{ .x = 10, .y = 10 }, 1000);
    // Too slow.
    try testz.expectEqual(c.press(0, .{ .x = 10, .y = 10 }, 1401), 1);
    // Too far: past the slop on one axis.
    try testz.expectEqual(c.press(0, .{ .x = 15, .y = 10 }, 1500), 1);
    // Another button.
    try testz.expectEqual(c.press(2, .{ .x = 15, .y = 10 }, 1600), 1);
    try testz.expectEqual(c.press(2, .{ .x = 15, .y = 10 }, 1700), 2);
}

pub fn unitSpanWordStopsAtBlanksAndDelimitersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 2, 0);
    defer layer.deinit();
    try layer.writeText("see \"src/core.zig:42\" ok", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Inside the path: the quotes stop it, `/ . :` don't.
    const path = layer.sel.unitSpanAt(.{ .above = 0, .col = 9 }, .word);
    try testz.expectEqual(path.start.col, 5);
    try testz.expectEqual(path.end.col, 19);
    try testz.expectEqual(path.start.above, 0);

    // A quote is a word of its own.
    const quote = layer.sel.unitSpanAt(.{ .above = 0, .col = 4 }, .word);
    try testz.expectEqual(quote.start.col, 4);
    try testz.expectEqual(quote.end.col, 4);

    // The first word, from its middle.
    const see = layer.sel.unitSpanAt(.{ .above = 0, .col = 1 }, .word);
    try testz.expectEqual(see.start.col, 0);
    try testz.expectEqual(see.end.col, 2);

    // A blank run selects the blanks, out to the edge past the text.
    const tail = layer.sel.unitSpanAt(.{ .above = 0, .col = 30 }, .word);
    try testz.expectEqual(tail.start.col, 24);
    try testz.expectEqual(tail.end.col, 39);
}

pub fn unitSpanWordCopiesTheWordTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 2, 0);
    defer layer.deinit();
    try layer.writeText("ls ~/code/glyphwire|wc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const s = layer.sel.unitSpanAt(.{ .above = 0, .col = 6 }, .word);
    layer.sel.set(s.start, s.end);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("~/code/glyphwire", text);
}

pub fn unitSpanWordStepsOverWideGlyphsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 2, 0);
    defer layer.deinit();
    try layer.writeText("a 日本語 b", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Clicked on 本's spacer: the whole CJK run, spacers included.
    const s = layer.sel.unitSpanAt(.{ .above = 0, .col = 5 }, .word);
    try testz.expectEqual(s.start.col, 2);
    try testz.expectEqual(s.end.col, 7);
    layer.sel.set(s.start, s.end);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("日本語", text);
}

pub fn unitSpanLineCoversTheRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    try layer.writeText("first line\r\nsecond line", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const s = layer.sel.unitSpanAt(.{ .above = -1, .col = 3 }, .line);
    try testz.expectEqual(s.start.col, 0);
    try testz.expectEqual(s.end.col, 19);
    layer.sel.set(s.start, s.end);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("second line", text);
}

/// Rows a writer marked soft-wrapped (`line_join`) copy joined to the
/// next -- with a space or directly -- and the next row's indent is
/// dropped; an unmarked row still ends with a newline (the row after it
/// keeps its indent), and overwriting
/// the marked glyph takes the mark off.
pub fn selectionJoinsSoftWrappedRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 12, 4, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;

    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 2 } });
    try layer.writeTextOpts("one two", fg, bg, .{ .line_join = .space });
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 2 } });
    try layer.writeTextOpts("three", fg, bg, .{});
    layer.setProperty(.{ .cursor = .{ .row = 2, .col = 2 } });
    try layer.writeTextOpts("four", fg, bg, .{ .line_join = .direct });
    layer.setProperty(.{ .cursor = .{ .row = 3, .col = 2 } });
    try layer.writeTextOpts("teen", fg, bg, .{});

    layer.sel.set(.{ .above = 0, .col = 2 }, .{ .above = -3, .col = 11 });
    const joined = (try layer.sel.text(alloc)).?;
    defer alloc.free(joined);
    try testz.expectEqualStr("one two three\n  fourteen", joined);

    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 8 } });
    try layer.writeTextOpts("o", fg, bg, .{});
    const plain = (try layer.sel.text(alloc)).?;
    defer alloc.free(plain);
    try testz.expectEqualStr("one two\n  three\n  fourteen", plain);
}

/// `strikethrough` marks every glyph the write draws, but not `pad`'s
/// blanks; a scaled glyph carries it on its own cell only (the host draws
/// the footprint from there); and a plain write over the cell clears it.
pub fn strikethroughMarksGlyphsNotPaddingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 12, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;

    try layer.writeTextOpts("ab", fg, bg, .{ .strikethrough = true, .max_cols = 4, .pad = true });
    try testz.expectTrue(layer.cell(0, 0).style.strike);
    try testz.expectTrue(layer.cell(0, 1).style.strike);
    try testz.expectFalse(layer.cell(0, 2).style.strike);

    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 0 } });
    try layer.writeTextOpts("c", fg, bg, .{ .strikethrough = true, .scale = .x2 });
    try testz.expectTrue(layer.cell(1, 0).style.strike);
    try testz.expectFalse(layer.cell(1, 1).style.strike);
    try testz.expectFalse(layer.cell(2, 0).style.strike);

    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 0 } });
    try layer.writeTextOpts("x", fg, bg, .{});
    try testz.expectFalse(layer.cell(0, 0).style.strike);
    try testz.expectTrue(layer.cell(0, 1).style.strike);
}

/// SGR `9` turns strikethrough on and `29` off, and `0` resets it with the
/// rest of the pen.
pub fn sgrStrikethroughOnAndOffTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 12, 1, 0);
    defer layer.deinit();
    try layer.writeText("\x1b[9ma\x1b[29mb\x1b[9mc\x1b[0md", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(0, 0).style.strike);
    try testz.expectFalse(layer.cell(0, 1).style.strike);
    try testz.expectTrue(layer.cell(0, 2).style.strike);
    try testz.expectFalse(layer.cell(0, 3).style.strike);
}

/// A selection over a full-screen program (vim, nano) reads the alt
/// screen it is drawn on, not the primary buffer hidden under it: the
/// tint is trimmed against, and the copy taken from, what is on screen.
/// Switching screens drops the selection, whose cells are then gone.
pub fn selectionReadsTheAltScreenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 4);
    defer layer.deinit();

    try layer.writeText("a long primary line\r\n\r\nshell", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("\x1b[?1049h  hi\r\n\r\nvim", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Row 0 of the alt screen is two blanks then "hi"; the primary's row
    // 0 was 19 characters long and row 1 empty.
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = -2, .col = 19 });
    const r0 = layer.sel.colRange(0).?;
    try testz.expectEqual(r0.start, 0);
    try testz.expectEqual(r0.end, 4);
    try testz.expectTrue(layer.sel.colRange(-1) == null);
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr(text, "  hi\n\nvim");

    // No scrollback above the alt screen.
    try testz.expectTrue(layer.rowForAbove(1) == null);

    try layer.writeText("\x1b[?1049l", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.sel.range == null);

    // And entering it drops one made on the primary screen.
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 5 });
    try layer.writeText("\x1b[?1049h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.sel.range == null);
}

/// A selection follows its text through a region scroll (vim scrolling
/// on the alt screen): moved with the band, clipped at a margin its end
/// was pushed past, dropped once scrolled out or when it runs on past
/// the band into rows that stayed put.
pub fn selectionFollowsARegionScrollTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    const fg = glyphwire.default_style.fg;
    const bg = glyphwire.default_style.bg;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 4);
    defer layer.deinit();
    try layer.writeText("\x1b[?1049h\x1b[1;1Hzero\x1b[2;1Hone\x1b[3;1Htwo\x1b[4;1Hthree\x1b[5;1Hstatus", fg, bg);

    // "one".."two" (rows 1-2); SU 1 brings them to rows 0-1.
    layer.sel.set(.{ .above = -1, .col = 0 }, .{ .above = -2, .col = 2 });
    try layer.writeText("\x1b[S", fg, bg);
    {
        const t = (try layer.sel.text(alloc)).?;
        defer alloc.free(t);
        try testz.expectEqualStr(t, "one\ntwo");
    }
    try testz.expectEqual(layer.sel.range.?.anchor.above, 0);
    try testz.expectEqual(layer.sel.range.?.active.above, -1);

    // One more: "one" scrolls off the top, the start clips to row 0's
    // first column, and what is left is "two".
    try layer.writeText("\x1b[S", fg, bg);
    {
        const t = (try layer.sel.text(alloc)).?;
        defer alloc.free(t);
        try testz.expectEqualStr(t, "two");
    }

    // And once it's all gone, so is the selection.
    try layer.writeText("\x1b[S", fg, bg);
    try testz.expectTrue(layer.sel.range == null);

    // A region over rows 0-3, leaving the status line (row 4) alone.
    try layer.writeText("\x1b[2J\x1b[1;1Ha\x1b[2;1Hb\x1b[3;1Hc\x1b[4;1Hd\x1b[5;1Hstatus\x1b[1;4r", fg, bg);

    // Outside the band: untouched by its scroll.
    layer.sel.set(.{ .above = -4, .col = 0 }, .{ .above = -4, .col = 5 });
    try layer.writeText("\x1b[S", fg, bg);
    try testz.expectEqual(layer.sel.range.?.anchor.above, -4);

    // Down (SD) moves it the other way.
    layer.sel.set(.{ .above = -1, .col = 0 }, .{ .above = -2, .col = 0 });
    try layer.writeText("\x1b[T", fg, bg);
    try testz.expectEqual(layer.sel.range.?.anchor.above, -2);
    try testz.expectEqual(layer.sel.range.?.active.above, -3);

    // Straddling the band and the status line: dropped.
    layer.sel.set(.{ .above = -3, .col = 0 }, .{ .above = -4, .col = 5 });
    try layer.writeText("\x1b[S", fg, bg);
    try testz.expectTrue(layer.sel.range == null);
}

/// A context's root with `scrollbars` on reports its scrollback ring the
/// way a gmux pane's bar needs it: thumb at the bottom while live, at the
/// top when scrolled fully back.
pub fn rootScrollbarsReportTheScrollbackRingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 4, 2, 10);
    defer ctx.deinit();
    try ctx.setLayerProperty(null, .{ .scrollbars = .{ .vertical = true, .horizontal = false, .row = 0, .col = 0, .max_row = 0, .max_col = 0 } });
    try ctx.root.writeText("a\nb\nc\nd", glyphwire.default_style.fg, glyphwire.default_style.bg);

    var state = ctx.root.scrollbarState();
    try testz.expectTrue(state.vertical);
    try testz.expectEqual(state.max_row, 2);
    try testz.expectEqual(state.row, 2);

    _ = ctx.root.scrollView(2, null);
    state = ctx.root.scrollbarState();
    try testz.expectEqual(state.row, 0);
}
