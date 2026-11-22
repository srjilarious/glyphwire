// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");

pub fn writeTextAdvancesCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("e", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 3).grapheme());
    try testz.expectEqualStr("o", layer.cell(0, 4).grapheme());

    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 5);
}

pub fn writeTextAppliesStyleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    const style: glyphwire.Style = .{
        .fg = .{ .r = 10, .g = 20, .b = 30 },
        .bg = .{ .color = .{ .r = 1, .g = 2, .b = 3 } },
    };
    try layer.writeText("h", style.fg, style.bg);

    const c = layer.cell(0, 0);
    try testz.expectEqual(c.style.fg.r, 10);
    try testz.expectEqual(c.style.fg.g, 20);
    try testz.expectEqual(c.style.fg.b, 30);
    switch (c.style.bg) {
        .color => |bg| {
            try testz.expectEqual(bg.r, 1);
            try testz.expectEqual(bg.g, 2);
            try testz.expectEqual(bg.b, 3);
        },
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn writeTextNullBgLeavesExistingBackgroundUntouchedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // As an icon background would leave a cell -- `write_text`'s
    // `transparent_bg: true` (a `null` `bg` at this layer) has to survive
    // it, not reset it to `default_style.bg` the way omitting `bg`
    // otherwise does (`writeTextAppliesStyleTest`'s sibling case).
    layer.drawIcon(@enumFromInt(9), 0, 0, .{});

    try layer.writeText("h", .{ .r = 10, .g = 20, .b = 30 }, null);

    const c = layer.cell(0, 0);
    try testz.expectEqualStr("h", c.grapheme());
    try testz.expectEqual(c.style.fg.r, 10);
    try testz.expectEqual(@intFromEnum(c.style.bg.icon.handle), 9);
}

pub fn writeTextWrapsAtLayerEdgeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 0);
    defer layer.deinit();

    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("e", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("l", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("o", layer.cell(1, 1).grapheme());

    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 2);
}

pub fn getSetCursorPropertyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const before = layer.getProperty(.cursor);
    try testz.expectEqual(before.cursor.row, 0);
    try testz.expectEqual(before.cursor.col, 5);

    layer.setProperty(.{ .cursor = .{ .row = 3, .col = 7 } });

    const after = layer.getProperty(.cursor);
    try testz.expectEqual(after.cursor.row, 3);
    try testz.expectEqual(after.cursor.col, 7);
}

/// The regression: an explicit set_property(cursor) naming a row at or
/// past the bottom used to just take that row literally (no scrolling),
/// unlike write_text's cursor advancing past the edge (which scrolls via
/// putAtCursor). That mismatch is what let glyphwire-ls's icons silently
/// stop landing once enough rows had scrolled -- see Layer.resolveRow.
pub fn setCursorPastBottomScrollsLikeWritingPastItWouldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 3, 10);
    defer layer.deinit();

    try layer.writeText("a", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 0);

    // Row 3 is one past the last valid row (0..2) -- should scroll once
    // and land on the new bottom row (2), the same place writing a 4th
    // line's worth of text would land.
    layer.setProperty(.{ .cursor = .{ .row = 3, .col = 0 } });

    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 0);
    // The scroll actually happened (not just clamped in place): row 0's
    // "a" is now history, not the live top row.
    try testz.expectEqual(layer.history_len, 1);
}

/// A row far past the bottom still resolves sanely (scrolls until it
/// fits, landing on the last row) rather than hanging -- the loop in
/// resolveRow is capped at `capacity()` iterations specifically so this
/// can't spin forever for a hostile/buggy client-supplied row.
pub fn setCursorFarPastBottomStillTerminatesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 3, 5);
    defer layer.deinit();

    layer.setProperty(.{ .cursor = .{ .row = 1_000_000, .col = 1 } });

    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 1);
}

pub fn contextCreatesRootLayerAtSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    try testz.expectEqual(ctx.root.width, 80);
    try testz.expectEqual(ctx.root.height, 24);
    try testz.expectEqual(ctx.root.cursor.row, 0);
    try testz.expectEqual(ctx.root.cursor.col, 0);
}

pub fn scrollingRetainsScrolledOffRowsAsHistoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // width=3, height=2, scrollback=2 (capacity=4 rows). Writing 10
    // characters wraps across 4 logical rows, forcing the viewport to
    // scroll twice.
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 2);
    defer layer.deinit();

    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Viewport now shows the last two rows written.
    try testz.expectEqualStr("g", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("h", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("i", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("j", layer.cell(1, 0).grapheme());
    try testz.expectEqual(layer.cell(1, 1).grapheme().len, 0);
    try testz.expectEqual(layer.cell(1, 2).grapheme().len, 0);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 1);

    // The two rows that scrolled off are retained, most recent first.
    const most_recent = layer.scrollbackRow(0).?;
    try testz.expectEqualStr("d", most_recent[0].grapheme());
    try testz.expectEqualStr("e", most_recent[1].grapheme());
    try testz.expectEqualStr("f", most_recent[2].grapheme());

    const older = layer.scrollbackRow(1).?;
    try testz.expectEqualStr("a", older[0].grapheme());
    try testz.expectEqualStr("b", older[1].grapheme());
    try testz.expectEqualStr("c", older[2].grapheme());

    try testz.expectTrue(layer.scrollbackRow(2) == null);
}

/// Regression test for glyphwire-host: `cat`ing anything longer than the
/// window used to blast straight past with no way to scroll back, because
/// nothing read the scrollback the ring buffer was already retaining.
/// `viewRow` is the pure row-mapping logic the fix (mouse wheel ->
/// `App.scroll_offset` -> `renderLayer`) is built on -- same layer/write
/// as `scrollingRetainsScrolledOffRowsAsHistoryTest` above.
pub fn viewRowAtZeroOffsetMatchesLiveViewportTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 2);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const row0 = layer.viewRow(0, 0);
    try testz.expectEqualStr("g", row0[0].grapheme());
    try testz.expectEqualStr("h", row0[1].grapheme());
    try testz.expectEqualStr("i", row0[2].grapheme());

    const row1 = layer.viewRow(0, 1);
    try testz.expectEqualStr("j", row1[0].grapheme());
}

pub fn viewRowScrolledBackShowsHistoryAboveLiveRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 2);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Scrolled back 1 row: top row reveals the most recently scrolled-off
    // history row ("def"), bottom row shows the live top row ("ghi") --
    // the live bottom row ("j") has scrolled below the visible window.
    const row0 = layer.viewRow(1, 0);
    try testz.expectEqualStr("d", row0[0].grapheme());
    try testz.expectEqualStr("e", row0[1].grapheme());
    try testz.expectEqualStr("f", row0[2].grapheme());

    const row1 = layer.viewRow(1, 1);
    try testz.expectEqualStr("g", row1[0].grapheme());
    try testz.expectEqualStr("h", row1[1].grapheme());
    try testz.expectEqualStr("i", row1[2].grapheme());
}

pub fn viewRowScrolledToTopOfHistoryShowsOldestRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 2);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Scrolled back the full retained history (history_len == 2): shows
    // the two oldest rows still retained, "abc" then "def".
    const row0 = layer.viewRow(2, 0);
    try testz.expectEqualStr("a", row0[0].grapheme());
    try testz.expectEqualStr("b", row0[1].grapheme());
    try testz.expectEqualStr("c", row0[2].grapheme());

    const row1 = layer.viewRow(2, 1);
    try testz.expectEqualStr("d", row1[0].grapheme());
    try testz.expectEqualStr("e", row1[1].grapheme());
    try testz.expectEqualStr("f", row1[2].grapheme());
}

/// An offset past what's actually retained clamps to `history_len` rather
/// than panicking -- guards against a stale `App.scroll_offset` (e.g. if
/// scrollback were ever trimmed) reading past `scrollbackRow`'s range.
pub fn viewRowClampsOffsetPastRetainedHistoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 2);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const row0 = layer.viewRow(100, 0);
    try testz.expectEqualStr("a", row0[0].grapheme());

    const row1 = layer.viewRow(100, 1);
    try testz.expectEqualStr("d", row1[0].grapheme());
}

/// `scrollView` moves `view_scroll` and clamps to `0..history_len` --
/// the primitive glyphwire-host's wheel/scrollbar and glyphwire-shell's
/// browse cursor all drive (via `Server.reportScroll` / the `scroll_view`
/// wire method).
pub fn scrollViewClampsToRetainedHistoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 4);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // 10 chars over a 3-wide, 2-tall viewport => 4 rows written, 2 scrolled
    // off, so history_len == 2.
    try testz.expectEqual(layer.history_len, 2);

    try testz.expectEqual(layer.scrollView(1, null), 1);
    try testz.expectEqual(layer.view_scroll, 1);
    // Absolute past history clamps down; delta past 0 clamps up.
    try testz.expectEqual(layer.scrollView(99, null), 2);
    try testz.expectEqual(layer.scrollView(null, -99), 0);
    // Pure query (both null) leaves it unchanged.
    try testz.expectEqual(layer.scrollView(null, null), 0);
}

/// While the view is scrolled back, a fresh scroll (new output) bumps
/// `view_scroll` in step so the rows the user is looking at stay put on
/// screen instead of sliding down toward the tail -- terminal-style. Caps
/// at `history_len`, so once scrollback is full the oldest viewed row is
/// evicted and the view drifts.
pub fn scrollOneKeepsScrolledBackViewPinnedToContentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 10);
    defer layer.deinit();
    try layer.writeText("abcdefghi", glyphwire.default_style.fg, glyphwire.default_style.bg); // 3 rows, history_len 1

    // Scroll back to the oldest retained row ("abc" at viewport row 0).
    _ = layer.scrollView(1, null);
    try testz.expectEqualStr("a", layer.viewRow(layer.view_scroll, 0)[0].grapheme());

    // A row of new output scrolls the live tail; view_scroll follows so
    // "abc" is still what the top row shows.
    try layer.writeText("jkl", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.view_scroll, 2);
    try testz.expectEqualStr("a", layer.viewRow(layer.view_scroll, 0)[0].grapheme());
}

/// A view scrolled deeper than the post-resize `history_len` is clamped
/// back into range rather than left dangling past `scrollbackRow`'s
/// bounds.
pub fn layerResizeClampsScrollViewIntoNewHistoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 4, 10);
    defer layer.deinit();
    // 6 rows of content over a 4-tall viewport => history_len 2.
    try layer.writeText("aaabbbcccdddeeefff", glyphwire.default_style.fg, glyphwire.default_style.bg);
    _ = layer.scrollView(2, null);
    try testz.expectEqual(layer.view_scroll, 2);

    // Grow the viewport tall enough to pull all history back down:
    // history_len goes to 0, so view_scroll must clamp to 0.
    try layer.resize(3, 8);
    try testz.expectEqual(layer.history_len, 0);
    try testz.expectEqual(layer.view_scroll, 0);
}

/// A client that emits one `set_property(cursor)` + `write_text` pair per
/// line (glyphwire-shell's `writeCapturedText` did this before
/// `Layer.writeText` grew its own `\n` handling; other clients still
/// drive explicit cursor moves this way) must not hand `resolveRow` an
/// ever-growing absolute row count with no ceiling: once the grid has
/// scrolled once, naming a row two past the bottom, then three, and so on
/// makes `resolveRow` -- which scrolls once per row of overshoot a single
/// call names -- trigger more scrolls than the one line each call
/// represents, opening a widening run of blank rows nothing wrote into
/// (exactly what made `cat`ing a longer file show real content
/// interspersed with growing gaps once scrollback made it visible). This
/// drives `Layer` with that call pattern, target row capped at `height`
/// once the grid has scrolled, so every line past the bottom asks for
/// exactly the one scroll it should.
pub fn manyLinesPastBottomCursorCappedAtHeightLeavesNoBlankRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 4, 20);
    defer layer.deinit();

    var row: usize = 0; // the client's locally-tracked "next row"
    var line: usize = 0;
    while (line < 12) : (line += 1) {
        if (line > 0) {
            row = @min(row + 1, layer.height); // the fix
            layer.setProperty(.{ .cursor = .{ .row = row, .col = 0 } });
        }
        var buf: [8]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "L{d}", .{line}) catch unreachable;
        try layer.writeText(text, glyphwire.default_style.fg, glyphwire.default_style.bg);
    }

    // No blank rows: every visible row has real content.
    var r: usize = 0;
    while (r < layer.height) : (r += 1) {
        try testz.expectTrue(layer.cell(r, 0).grapheme().len > 0);
    }

    // The live viewport shows the last 4 lines written (L8..L11), in
    // order -- not scattered among blank rows.
    try testz.expectEqualStr("L", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("8", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("L", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("9", layer.cell(1, 1).grapheme());
    try testz.expectEqualStr("L", layer.cell(2, 0).grapheme());
    try testz.expectEqualStr("1", layer.cell(2, 1).grapheme());
    try testz.expectEqualStr("0", layer.cell(2, 2).grapheme());
    try testz.expectEqualStr("L", layer.cell(3, 0).grapheme());
    try testz.expectEqualStr("1", layer.cell(3, 1).grapheme());
    try testz.expectEqualStr("1", layer.cell(3, 2).grapheme());
}

pub fn keyFromNameDecodesWireNamesTest(_: std.Io, _: std.mem.Allocator) !void {
    const Key = glyphwire.Key;
    try testz.expectEqual(Key.fromName("page_up"), .page_up);
    try testz.expectEqual(Key.fromName("F5"), .F5);
    // Exact names only, and a name this build doesn't have (a newer
    // host's) is `unknown` rather than an error.
    try testz.expectEqual(Key.fromName("f5"), .unknown);
    try testz.expectEqual(Key.fromName("hyper_launch"), .unknown);
    try testz.expectEqual(glyphwire.MouseButton.fromName("wheel_up"), .wheel_up);
    try testz.expectEqual(glyphwire.MouseButton.fromName("x3"), .unknown);

    try testz.expectEqual(Key.seven.digit().?, 7);
    try testz.expectTrue(Key.kp_7.digit() == null);
    try testz.expectEqual(Key.q.letter().?, 'q');
    try testz.expectEqual(Key.F12.functionNumber().?, 12);
    try testz.expectTrue(Key.right_super.isModifier());
    try testz.expectFalse(Key.menu.isModifier());
}

pub fn inputStateTracksKeyAndMouseButtonDownSetsTest(_: std.Io, _: std.mem.Allocator) !void {
    var input: glyphwire.InputState = .{};

    try testz.expectTrue(!input.isKeyDown(.a));

    try testz.expectTrue(input.setKey(.a, true));
    try testz.expectTrue(input.isKeyDown(.a));
    // Redundant press-while-down reports no change.
    try testz.expectTrue(!input.setKey(.a, true));

    try testz.expectTrue(input.setKey(.a, false));
    try testz.expectTrue(!input.isKeyDown(.a));
    // Redundant release-while-up reports no change.
    try testz.expectTrue(!input.setKey(.a, false));

    try testz.expectTrue(!input.isMouseButtonDown(.left));
    try testz.expectTrue(input.setMouseButton(.left, true));
    try testz.expectTrue(input.isMouseButtonDown(.left));
}

pub fn scrollingWithNoScrollbackKeepsNoHistoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // A layer with scrollback_rows=0 (e.g. a small popup notification)
    // still scrolls its viewport, it just never retains history.
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 0);
    defer layer.deinit();

    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("g", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(1, 0).grapheme());
    try testz.expectTrue(layer.scrollbackRow(0) == null);
}

pub fn layerResizeGrowHeightPullsScrolledOffRowsBackIntoViewportTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // width=3, height=2, scrollback=4. "abcdefghij" wraps to four rows
    // (abc/def/ghi/j..); the viewport shows the last two, with abc/def
    // retained as history.
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 4);
    defer layer.deinit();
    try layer.writeText("abcdefghij", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("g", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(1, 0).grapheme());

    // Growing to height 4 brings both history rows back down into the
    // now-taller viewport, newest still at the bottom.
    try layer.resize(3, 4);
    try testz.expectEqual(layer.height, 4);
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("d", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("g", layer.cell(2, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(3, 0).grapheme());
    // History is now exhausted -- every retained row is back on screen.
    try testz.expectTrue(layer.scrollbackRow(0) == null);
}

pub fn layerResizeGrowHeightBeyondContentBlankPadsAtTopTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // Only two rows of content and no scrollback: growing the viewport
    // past what history can fill leaves blank rows at the top, content
    // still anchored to the bottom.
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 0);
    defer layer.deinit();
    try layer.writeText("abcdef", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.resize(3, 4);
    try testz.expectEqual(layer.height, 4);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqual(layer.cell(1, 0).grapheme().len, 0);
    try testz.expectEqualStr("a", layer.cell(2, 0).grapheme());
    try testz.expectEqualStr("d", layer.cell(3, 0).grapheme());
}

pub fn layerResizeShrinkHeightPushesTopRowsIntoHistoryNonDestructivelyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // width=3, height=4, scrollback=4. "abcdefghijkl" exactly fills the
    // four viewport rows (abc/def/ghi/jkl), no history yet.
    var layer = try glyphwire.Layer.init(alloc, 3, 4, 4);
    defer layer.deinit();
    try layer.writeText("abcdefghijkl", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Shrinking to height 2 keeps the bottom two rows visible and pushes
    // the top two up into history rather than discarding them.
    try layer.resize(3, 2);
    try testz.expectEqual(layer.height, 2);
    try testz.expectEqualStr("g", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("d", layer.scrollbackRow(0).?[0].grapheme());
    try testz.expectEqualStr("a", layer.scrollbackRow(1).?[0].grapheme());
    try testz.expectTrue(layer.scrollbackRow(2) == null);

    // Growing back restores every row into the viewport -- proof the
    // shrink lost nothing.
    try layer.resize(3, 4);
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("d", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("g", layer.cell(2, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(3, 0).grapheme());
}

pub fn layerResizeWidthClipsAndBlankPadsRowsWithoutReflowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 0);
    defer layer.deinit();
    try layer.writeText("abcdefgh", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("d", layer.cell(0, 3).grapheme());
    try testz.expectEqualStr("e", layer.cell(1, 0).grapheme());

    // Wider: each row keeps its cells and gains blank ones on the right
    // (no reflow -- "efgh" does not pull up onto row 0).
    try layer.resize(6, 2);
    try testz.expectEqual(layer.width, 6);
    try testz.expectEqualStr("d", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cell(0, 4).grapheme().len, 0);
    try testz.expectEqualStr("e", layer.cell(1, 0).grapheme());

    // Narrower: each row is clipped on the right.
    try layer.resize(2, 2);
    try testz.expectEqual(layer.width, 2);
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("b", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("e", layer.cell(1, 0).grapheme());
}

pub fn layerResizeClampsCursorIntoNewBoundsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();
    layer.setProperty(.{ .cursor = .{ .row = 4, .col = 9 } });

    try layer.resize(4, 2);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 3);
}

/// A resize is bottom-anchored -- every retained row keeps its distance
/// from the last viewport row -- so the cursor has to move with the
/// content rather than just being clamped. glyphwire-shell asks
/// `get_cursor` where its next prompt goes after a foreground command; a
/// cursor left on a stale row index puts that prompt on top of retained
/// output (the "prompt stuck mid-screen after exiting zoe" bug).
pub fn layerResizeMovesCursorWithBottomAnchoredContentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // width=3, height=4, scrollback=4: rows abc / def / ghi, row 3 blank.
    var layer = try glyphwire.Layer.init(alloc, 3, 4, 4);
    defer layer.deinit();
    try layer.writeText("abcdefghi", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 0 } });
    try testz.expectEqualStr("d", layer.cell(layer.cursor.row, 0).grapheme());

    // Grow by 2: content slides down two rows and the cursor with it, so
    // it's still on "def".
    try layer.resize(3, 6);
    try testz.expectEqual(layer.cursor.row, 3);
    try testz.expectEqualStr("d", layer.cell(layer.cursor.row, 0).grapheme());

    // Shrink past where it started: content slides up, cursor follows.
    try layer.resize(3, 3);
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqualStr("d", layer.cell(layer.cursor.row, 0).grapheme());
}

/// Reads viewport row `row` of `layer` as text: every cell's grapheme,
/// a blank cell as a space, trailing spaces trimmed.
fn rowText(buf: []u8, layer: *glyphwire.Layer, row: usize) []const u8 {
    var n: usize = 0;
    for (0..layer.width) |col| {
        const g = layer.cell(row, col).grapheme();
        const piece = if (g.len == 0) " " else g;
        @memcpy(buf[n..][0..piece.len], piece);
        n += piece.len;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

/// With `reflow` on, a width change rewraps instead of clipping: a line
/// VT autowrap split is rejoined and laid out again, so narrowing loses
/// nothing and widening puts it back on one row.
pub fn layerReflowShrinkWrapsAndGrowRejoinsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 6, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("abcdefgh\nxy", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("abcdef", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("gh", rowText(&buf, &layer, 1));

    try layer.resize(4, 4);
    try testz.expectEqualStr("abcd", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("efgh", rowText(&buf, &layer, 1));
    try testz.expectEqualStr("xy", rowText(&buf, &layer, 2));

    // One more row than there was: it grows into the blank row below
    // rather than pushing anything off the top.
    try layer.resize(3, 4);
    try testz.expectEqualStr("abc", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("def", rowText(&buf, &layer, 1));
    try testz.expectEqualStr("gh", rowText(&buf, &layer, 2));
    try testz.expectEqualStr("xy", rowText(&buf, &layer, 3));
    try testz.expectEqual(layer.cursor.row, 3);
    try testz.expectEqual(layer.cursor.col, 2);

    try layer.resize(8, 4);
    try testz.expectEqualStr("abcdefgh", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("xy", rowText(&buf, &layer, 1));
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 2);
    // Nothing on that row is a wrap any more.
    try testz.expectEqual(layer.cell(0, 7).line_join, .newline);
}

/// The cursor rides its cell through a rewrap, so the next write lands
/// right after the text it followed -- here from the pending-wrap spot
/// past a full row.
pub fn layerReflowCarriesTheCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 4, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("abcdefgh", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.resize(3, 4);
    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 2);
    try layer.writeText("i", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("ghi", rowText(&buf, &layer, 2));
}

/// A cursor in the pending-wrap spot that lands exactly at the end of a
/// new row stays pending there rather than opening a blank row below it.
pub fn layerReflowKeepsAPendingWrapCursorPendingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("abcdefgh", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.resize(4, 4);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 4);
    try layer.writeText("i", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("efgh", rowText(&buf, &layer, 1));
    try testz.expectEqualStr("i", rowText(&buf, &layer, 2));
}

/// Widening shrinks the content; with history to spare, the bottom stays
/// put and history comes back down rather than leaving blank rows.
pub fn layerReflowWidenPullsHistoryDownTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 10);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("abcdefgh\nij", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.history_len, 1);

    try layer.resize(8, 2);
    try testz.expectEqual(layer.history_len, 0);
    try testz.expectEqualStr("abcdefgh", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("ij", rowText(&buf, &layer, 1));
}

/// A view scrolled back into history stays on the row at its top when a
/// rewrap below that row changes how many rows of history there are.
pub fn layerReflowKeepsAScrolledBackViewOnItsRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 20);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("aa\nbb\ncc\ndd\nabcdefgh\nee\nff", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.history_len, 6);
    _ = layer.scrollView(4, null); // top of the view: "cc"

    try layer.resize(8, 2);
    try testz.expectEqual(layer.history_len, 5);
    try testz.expectEqual(layer.view_scroll, 3);
    try testz.expectEqualStr("c", layer.rowAtSigned(-@as(i64, @intCast(layer.view_scroll))).?[0].grapheme());
}

/// A height change keeps a scrolled-back view on the row at its top too,
/// with or without reflow; a view at the live tail stays there.
pub fn layerResizeKeepsAScrolledBackViewOnItsRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 20);
    defer layer.deinit();
    try layer.writeText("aa\nbb\ncc\ndd\nee\nff", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.history_len, 4);
    _ = layer.scrollView(2, null); // top of the view: "cc"

    try layer.resize(4, 3);
    try testz.expectEqual(layer.view_scroll, 1);
    try testz.expectEqualStr("c", layer.rowAtSigned(-1).?[0].grapheme());

    _ = layer.scrollView(0, null);
    try layer.resize(4, 2);
    try testz.expectEqual(layer.view_scroll, 0);
}

/// A wide character that would straddle the new edge moves to the next
/// row whole, leaving a blank, the way autowrap places it.
pub fn layerReflowMovesAStraddlingWideGlyphWholeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true } });
    try layer.writeText("ab日本", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.resize(5, 4);
    try testz.expectEqualStr("日", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cell(0, 4).grapheme().len, 0);
    try testz.expectEqualStr("本", layer.cell(1, 0).grapheme());
    try testz.expectEqual(layer.cell(1, 1).wide, .wide_spacer);
}

/// The floor and every row below it are clipped, not rewrapped, and keep
/// one row each; the floor itself is re-pinned to where its row went.
pub fn layerReflowLeavesTheFloorUnwrappedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 6, 5, 0);
    defer layer.deinit();
    try layer.writeText("abcdefgh\n$ cmd", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .reflow = .{ .enabled = true, .floor = 2 } });

    try layer.resize(3, 5);
    try testz.expectEqualStr("abc", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("def", rowText(&buf, &layer, 1));
    try testz.expectEqualStr("gh", rowText(&buf, &layer, 2));
    try testz.expectEqualStr("$ c", rowText(&buf, &layer, 3));
    try testz.expectEqual(layer.getProperty(.reflow).reflow.floor.?, 3);
    try testz.expectEqual(layer.cursor.row, 3);
}

/// The floor is pinned to its content as output scrolls, like a table.
pub fn layerReflowFloorFollowsScrollingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 3, 4);
    defer layer.deinit();
    layer.setProperty(.{ .reflow = .{ .enabled = true, .floor = 2 } });
    layer.scrollOne();
    try testz.expectEqual(layer.getProperty(.reflow).reflow.floor.?, 1);
    layer.scrollOne();
    layer.scrollOne();
    // Off the top: reported as none, though still pinned.
    try testz.expectEqual(layer.getProperty(.reflow).reflow.floor, null);
    try testz.expectEqual(layer.reflow_floor.?, -1);
}

/// Off (the default), a width change still clips, wrap marks or not.
pub fn layerWithoutReflowStillClipsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf: [64]u8 = undefined;
    var layer = try glyphwire.Layer.init(alloc, 6, 4, 0);
    defer layer.deinit();
    try layer.writeText("abcdefgh", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.resize(3, 4);
    try testz.expectEqualStr("abc", rowText(&buf, &layer, 0));
    try testz.expectEqualStr("gh", rowText(&buf, &layer, 1));
}

/// VT autowrap marks the row it leaves, and a selection copies the
/// wrapped line as one -- keeping a space that landed at column 0, which
/// a client's word-wrap indentation would have dropped.
pub fn selectionJoinsAutowrappedRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 3, 0);
    defer layer.deinit();
    try layer.writeText("ab c de", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 3).line_join, .wrap);

    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = -1, .col = 3 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("ab c de", text);
}

pub fn shiftRowByHeightDeltaClampsToTheNewViewportTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    try testz.expectEqual(glyphwire.shiftRowByHeightDelta(3, 2, 10), 5);
    try testz.expectEqual(glyphwire.shiftRowByHeightDelta(3, -2, 10), 1);
    // A shrink can push a row that was near the top out into scrollback;
    // a grow can't invent rows above zero.
    try testz.expectEqual(glyphwire.shiftRowByHeightDelta(1, -4, 10), 0);
    try testz.expectEqual(glyphwire.shiftRowByHeightDelta(9, 4, 6), 5);
}

pub fn layerResizeToSameSizeIsANoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 2);
    defer layer.deinit();
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.resize(8, 4);
    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cursor.col, 5);
}

pub fn contextResizeResizesRootAndBaseSizeTrackingLayersOnlyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    // A layer created with no explicit size tracks the context; one
    // created at an explicit size (a popup) does not.
    const tracking = try ctx.createLayer(null, null, 0);
    const popup = try ctx.createLayer(45, 3, 0);

    try ctx.resize(30, 12);
    try testz.expectEqual(ctx.root.width, 30);
    try testz.expectEqual(ctx.root.height, 12);

    const tracking_layer = ctx.layerPtr(tracking).?;
    try testz.expectEqual(tracking_layer.width, 30);
    try testz.expectEqual(tracking_layer.height, 12);

    const popup_layer = ctx.layerPtr(popup).?;
    try testz.expectEqual(popup_layer.width, 45);
    try testz.expectEqual(popup_layer.height, 3);
}

pub fn insertCellsShiftsRowRightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();

    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 1 } });

    layer.insertCells(1);

    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cell(0, 1).grapheme().len, 0);
    try testz.expectEqualStr("e", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 3).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 4).grapheme());
    try testz.expectEqualStr("o", layer.cell(0, 5).grapheme());
    try testz.expectEqual(layer.cell(0, 6).grapheme().len, 0);

    // insertCells doesn't move the cursor -- matches ECMA-48's ICH.
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 1);
}

pub fn insertCellsDiscardsCellsPastRowEdgeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 2, 0);
    defer layer.deinit();

    try layer.writeText("abcde", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 0 } });

    layer.insertCells(2);

    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqual(layer.cell(0, 1).grapheme().len, 0);
    try testz.expectEqualStr("a", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("b", layer.cell(0, 3).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 4).grapheme());
    // "d" and "e" were shifted past the row's right edge and discarded.
}

pub fn deleteCellsShiftsRowLeftAndBlanksTailTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();

    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 1 } });

    layer.deleteCells(1);

    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("l", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("o", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cell(0, 4).grapheme().len, 0);

    // deleteCells doesn't move the cursor -- matches ECMA-48's DCH.
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 1);
}

pub fn insertAndDeleteCellsAreNoOpsPastRowEdgeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 2, 0);
    defer layer.deinit();

    try layer.writeText("abcde", glyphwire.default_style.fg, glyphwire.default_style.bg);
    const revision_before = layer.revision;
    // Cursor is now at (0, 5) -- one past the row's last column.

    layer.insertCells(1);
    layer.deleteCells(1);
    layer.insertCells(0);
    layer.deleteCells(0);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("e", layer.cell(0, 4).grapheme());
    try testz.expectEqual(layer.revision, revision_before);
}

/// A minimal byte stream `pngDimensions` accepts: the 8-byte PNG signature
/// followed by exactly an IHDR chunk header (4-byte length, "IHDR", then
/// big-endian width/height) -- 24 bytes total, nothing past what
/// `pngDimensions` actually reads. Not a real, decodable PNG (no further
/// chunks, no CRC) -- fine, since the headless core never decodes pixels.
fn fakePngBytes(width: u32, height: u32) [24]u8 {
    var bytes: [24]u8 = undefined;
    @memcpy(bytes[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    std.mem.writeInt(u32, bytes[8..12], 13, .big); // IHDR chunk length, unchecked
    @memcpy(bytes[12..16], "IHDR");
    std.mem.writeInt(u32, bytes[16..20], width, .big);
    std.mem.writeInt(u32, bytes[20..24], height, .big);
    return bytes;
}

pub fn pngDimensionsParsesIhdrTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const bytes = fakePngBytes(64, 32);
    const info = try glyphwire.pngDimensions(&bytes);
    try testz.expectEqual(info.width, 64);
    try testz.expectEqual(info.height, 32);
}

pub fn pngDimensionsRejectsBadSignatureTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    var bytes = fakePngBytes(64, 32);
    bytes[0] = 0; // corrupt the signature
    try testz.expectError(glyphwire.pngDimensions(&bytes), glyphwire.ImageError.InvalidPng);
}

pub fn contextLoadImageParsesDimensionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try ctx.loadImage(.png, &bytes);

    const info = ctx.imageInfo(handle).?;
    try testz.expectEqual(info.width, 48);
    try testz.expectEqual(info.height, 24);
    try testz.expectTrue(ctx.imageInfo(@enumFromInt(@intFromEnum(handle) + 1)) == null);
}

/// A minimal JPEG byte stream `jpegDimensions` can walk: SOI, a stub APP0
/// segment (to exercise the segment-length skip), then an SOF0 frame
/// header carrying `precision(1) height(2) width(2)` and enough trailing
/// bytes to satisfy its declared length. Not a decodable JPEG.
fn fakeJpegBytes(width: u16, height: u16) [23]u8 {
    var bytes: [23]u8 = undefined;
    bytes[0] = 0xFF;
    bytes[1] = 0xD8; // SOI
    bytes[2] = 0xFF;
    bytes[3] = 0xE0; // APP0
    std.mem.writeInt(u16, bytes[4..6], 4, .big); // APP0 length (covers itself + 2)
    bytes[6] = 0;
    bytes[7] = 0;
    bytes[8] = 0xFF;
    bytes[9] = 0xC0; // SOF0
    std.mem.writeInt(u16, bytes[10..12], 11, .big); // SOF0 length: 2 + precision + h + w + 4 stub
    bytes[12] = 8; // sample precision
    std.mem.writeInt(u16, bytes[13..15], height, .big);
    std.mem.writeInt(u16, bytes[15..17], width, .big);
    @memset(bytes[17..23], 0); // component stub bytes the length accounts for
    return bytes;
}

pub fn jpegDimensionsParsesSofTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const bytes = fakeJpegBytes(640, 400);
    const info = try glyphwire.jpegDimensions(&bytes);
    try testz.expectEqual(info.width, 640);
    try testz.expectEqual(info.height, 400);
}

pub fn jpegDimensionsRejectsNonJpegTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const png = fakePngBytes(16, 16);
    try testz.expectError(glyphwire.jpegDimensions(&png), glyphwire.ImageError.InvalidJpeg);
}

/// A 26-byte TIFF block holding one IFD0 entry, `Orientation` =
/// `value`, in `endian` byte order ("II" little, "MM" big).
fn fakeExifTiff(endian: std.builtin.Endian, value: u16) [26]u8 {
    var t: [26]u8 = @splat(0);
    @memcpy(t[0..2], if (endian == .little) "II" else "MM");
    std.mem.writeInt(u16, t[2..4], 42, endian);
    std.mem.writeInt(u32, t[4..8], 8, endian); // IFD0 right after the header
    std.mem.writeInt(u16, t[8..10], 1, endian); // one entry
    std.mem.writeInt(u16, t[10..12], 0x0112, endian); // Orientation
    std.mem.writeInt(u16, t[12..14], 3, endian); // SHORT
    std.mem.writeInt(u32, t[14..18], 1, endian); // count
    std.mem.writeInt(u16, t[18..20], value, endian); // value, left-justified
    return t; // next-IFD offset 0
}

/// SOI, an APP1 `Exif` segment wrapping `fakeExifTiff`, EOI.
fn fakeExifJpeg(endian: std.builtin.Endian, value: u16) [40]u8 {
    var b: [40]u8 = undefined;
    b[0] = 0xFF;
    b[1] = 0xD8;
    b[2] = 0xFF;
    b[3] = 0xE1;
    std.mem.writeInt(u16, b[4..6], 34, .big); // 2 + "Exif\0\0" + 26
    @memcpy(b[6..12], "Exif\x00\x00");
    b[12..38].* = fakeExifTiff(endian, value);
    b[38] = 0xFF;
    b[39] = 0xD9;
    return b;
}

/// A PNG signature, a 1x1 IHDR, an `eXIf` chunk, IEND. CRCs are zero:
/// the reader doesn't check them.
fn fakeExifPng(value: u16) [83]u8 {
    var b: [83]u8 = @splat(0);
    @memcpy(b[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    std.mem.writeInt(u32, b[8..12], 13, .big);
    @memcpy(b[12..16], "IHDR");
    std.mem.writeInt(u32, b[16..20], 1, .big);
    std.mem.writeInt(u32, b[20..24], 1, .big);
    // b[24..29] IHDR's remaining fields, b[29..33] its CRC.
    std.mem.writeInt(u32, b[33..37], 26, .big);
    @memcpy(b[37..41], "eXIf");
    b[41..67].* = fakeExifTiff(.big, value);
    // b[67..71] CRC, then IEND.
    @memcpy(b[75..79], "IEND");
    return b;
}

pub fn imageOrientationReadsJpegExifEitherByteOrderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const le = fakeExifJpeg(.little, 6);
    const be = fakeExifJpeg(.big, 8);
    try testz.expectEqual(glyphwire.imageOrientation(.jpeg, &le), .rotate_90_cw);
    try testz.expectEqual(glyphwire.imageOrientation(.jpeg, &be), .rotate_90_ccw);
}

pub fn imageOrientationReadsPngExifChunkTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const png = fakeExifPng(3);
    try testz.expectEqual(glyphwire.imageOrientation(.png, &png), .rotate_180);
}

/// No EXIF, a value outside 1-8, a truncated block and a format that
/// can't carry EXIF all read as "no orientation" rather than failing.
pub fn imageOrientationAbsentOrBrokenIsNullTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const plain = fakeJpegBytes(10, 10);
    try testz.expectTrue(glyphwire.imageOrientation(.jpeg, &plain) == null);
    const out_of_range = fakeExifJpeg(.little, 9);
    try testz.expectTrue(glyphwire.imageOrientation(.jpeg, &out_of_range) == null);
    const whole = fakeExifJpeg(.little, 6);
    try testz.expectTrue(glyphwire.imageOrientation(.jpeg, whole[0..20]) == null);
    try testz.expectTrue(glyphwire.imageOrientation(.gif, &whole) == null);
}

/// `r` / Shift+R arithmetic: four turns come back round, a turn and its
/// opposite cancel, and a mirrored orientation stays mirrored.
pub fn imageOrientationRotatedWalksTheGroupTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const O = glyphwire.ImageOrientation;
    try testz.expectEqual(O.normal.rotated(.cw), .rotate_90_cw);
    try testz.expectEqual(O.normal.rotated(.ccw), .rotate_90_ccw);
    try testz.expectEqual(O.rotate_90_cw.rotated(.cw), .rotate_180);
    try testz.expectEqual(O.rotate_90_ccw.rotated(.cw), .normal);
    try testz.expectEqual(O.mirror_horizontal.rotated(.cw), .transverse);
    try testz.expectEqual(O.mirror_horizontal.rotated(.ccw), .transpose);
    var value: u32 = 1;
    while (value <= 8) : (value += 1) {
        const o = O.fromExif(value).?;
        try testz.expectEqual(o.rotated(.cw).rotated(.ccw), o);
        try testz.expectEqual(o.rotated(.cw).rotated(.cw).rotated(.cw).rotated(.cw), o);
        try testz.expectEqual(O.fromParts(o.parts()), o);
    }
}

/// The corners each orientation maps the displayed top-left to, on a
/// 4x2 stored image, and the displayed size it gives.
pub fn imageOrientationSourcePointCornersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const O = glyphwire.ImageOrientation;
    const Case = struct { o: O, x: f32, y: f32 };
    const cases = [_]Case{
        .{ .o = .normal, .x = 0, .y = 0 },
        .{ .o = .mirror_horizontal, .x = 4, .y = 0 },
        .{ .o = .rotate_180, .x = 4, .y = 2 },
        .{ .o = .mirror_vertical, .x = 0, .y = 2 },
        .{ .o = .transpose, .x = 0, .y = 0 },
        // Turned clockwise: the stored bottom-left comes to the top-left.
        .{ .o = .rotate_90_cw, .x = 0, .y = 2 },
        .{ .o = .transverse, .x = 4, .y = 2 },
        // Turned counter-clockwise: the stored top-right does.
        .{ .o = .rotate_90_ccw, .x = 4, .y = 0 },
    };
    for (cases) |c| {
        const p = c.o.sourcePoint(0, 0, 4, 2);
        try testz.expectEqual(p[0], c.x);
        try testz.expectEqual(p[1], c.y);
    }
    try testz.expectEqual(O.rotate_90_cw.displayedSize(4, 2).width, 2);
    try testz.expectEqual(O.rotate_90_cw.displayedSize(4, 2).height, 4);
    try testz.expectEqual(O.rotate_180.displayedSize(4, 2).width, 4);
}

/// A turned draw lays out over the displayed size: a 24x12 image on its
/// side covers one cell across and two down, offsets step down the
/// displayed frame, and each cell records the orientation.
pub fn layerDrawImageOrientedUsesDisplayedFrameTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawImageOriented(@enumFromInt(1), 0, 0, 3, 3, 24, 12, 12, 12, 1.0, .{}, .rotate_90_ccw);

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_y, 0);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.offset_y, 12);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.src_right, 12);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.src_bottom, 24);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.orientation, .rotate_90_ccw);
    try testz.expectTrue(layer.cell(0, 1).style.bg == .color);
    try testz.expectTrue(layer.cell(2, 0).style.bg == .color);
}

/// A BMP with a 40-byte BITMAPINFOHEADER: the 14-byte file header ("BM" +
/// sizes we don't read), then the DIB header size, then little-endian i32
/// width and height.
fn fakeBmpBytes(width: i32, height: i32) [26]u8 {
    var bytes = std.mem.zeroes([26]u8);
    bytes[0] = 'B';
    bytes[1] = 'M';
    std.mem.writeInt(u32, bytes[14..18], 40, .little);
    std.mem.writeInt(i32, bytes[18..22], width, .little);
    std.mem.writeInt(i32, bytes[22..26], height, .little);
    return bytes;
}

pub fn bmpDimensionsParsesInfoHeaderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const bytes = fakeBmpBytes(100, 50);
    const info = try glyphwire.bmpDimensions(&bytes);
    try testz.expectEqual(info.width, 100);
    try testz.expectEqual(info.height, 50);
}

pub fn bmpDimensionsTopDownHeightIsAbsoluteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const bytes = fakeBmpBytes(100, -50); // negative height = top-down row order
    const info = try glyphwire.bmpDimensions(&bytes);
    try testz.expectEqual(info.width, 100);
    try testz.expectEqual(info.height, 50);
}

pub fn gifDimensionsParsesScreenDescriptorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    var bytes = std.mem.zeroes([10]u8);
    @memcpy(bytes[0..6], "GIF89a");
    std.mem.writeInt(u16, bytes[6..8], 320, .little);
    std.mem.writeInt(u16, bytes[8..10], 240, .little);
    const info = try glyphwire.gifDimensions(&bytes);
    try testz.expectEqual(info.width, 320);
    try testz.expectEqual(info.height, 240);
}

pub fn detectImageFormatSniffsMagicBytesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const png = fakePngBytes(8, 8);
    const jpeg = fakeJpegBytes(8, 8);
    const bmp = fakeBmpBytes(8, 8);
    var gif = std.mem.zeroes([10]u8);
    @memcpy(gif[0..6], "GIF87a");

    try testz.expectEqual(glyphwire.detectImageFormat(&png).?, .png);
    try testz.expectEqual(glyphwire.detectImageFormat(&jpeg).?, .jpeg);
    try testz.expectEqual(glyphwire.detectImageFormat(&bmp).?, .bmp);
    try testz.expectEqual(glyphwire.detectImageFormat(&gif).?, .gif);
    try testz.expectTrue(glyphwire.detectImageFormat("not an image") == null);
}

pub fn imageFormatFromMimetypeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    try testz.expectEqual(glyphwire.ImageFormat.fromMimetype("image/png").?, .png);
    try testz.expectEqual(glyphwire.ImageFormat.fromMimetype("image/jpeg").?, .jpeg);
    try testz.expectEqual(glyphwire.ImageFormat.fromMimetype("image/jpg").?, .jpeg);
    try testz.expectEqual(glyphwire.ImageFormat.fromMimetype("image/bmp").?, .bmp);
    try testz.expectEqual(glyphwire.ImageFormat.fromMimetype("image/gif").?, .gif);
    // Tagged image/... by glyphwire-ls, but glyphwire-view can't open them.
    try testz.expectTrue(glyphwire.ImageFormat.fromMimetype("image/svg+xml") == null);
    try testz.expectTrue(glyphwire.ImageFormat.fromMimetype("image/webp") == null);
    try testz.expectTrue(glyphwire.ImageFormat.fromMimetype("directory") == null);
}

pub fn contextLoadImageDeclaredFormatMismatchFailsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    // PNG bytes handed over as a JPEG: the JPEG header parser rejects them.
    const png = fakePngBytes(48, 24);
    try testz.expectError(ctx.loadImage(.jpeg, &png), glyphwire.ImageError.InvalidJpeg);
}

pub fn contextLoadImageStoresDeclaredFormatTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const gif = blk: {
        var bytes = std.mem.zeroes([10]u8);
        @memcpy(bytes[0..6], "GIF89a");
        std.mem.writeInt(u16, bytes[6..8], 12, .little);
        std.mem.writeInt(u16, bytes[8..10], 34, .little);
        break :blk bytes;
    };
    const handle = try ctx.loadImage(.gif, &gif);
    const info = ctx.imageInfo(handle).?;
    try testz.expectEqual(info.width, 12);
    try testz.expectEqual(info.height, 34);
}

pub fn layerDrawImageMarksCoveredCellsWithOffsetsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // A 2x2-cell span at 12px cells covers a 24x24px image exactly.
    layer.drawImage(@enumFromInt(1), 1, 1, 2, 2, 24, 24, 12, 12, 1.0, .{});

    const c00 = layer.cell(1, 1).style.bg;
    const c01 = layer.cell(1, 2).style.bg;
    const c10 = layer.cell(2, 1).style.bg;
    const c11 = layer.cell(2, 2).style.bg;

    try testz.expectEqual(@intFromEnum(c00.image.handle), 1);
    try testz.expectEqual(c00.image.offset_x, 0);
    try testz.expectEqual(c00.image.offset_y, 0);
    try testz.expectEqual(c01.image.offset_x, 12);
    try testz.expectEqual(c01.image.offset_y, 0);
    try testz.expectEqual(c10.image.offset_x, 0);
    try testz.expectEqual(c10.image.offset_y, 12);
    try testz.expectEqual(c11.image.offset_x, 12);
    try testz.expectEqual(c11.image.offset_y, 12);

    // Untouched cells outside the span keep the default color background.
    switch (layer.cell(0, 0).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawImageLeavesCellsBeyondImageBoundsUntouchedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // Pre-mark a cell with a distinct color so an untouched cell is
    // distinguishable from the layer's blank default.
    layer.cell(0, 3).style.bg = .{ .color = .{ .r = 9, .g = 9, .b = 9 } };

    // A 12x12px image (one cell) drawn into a 2x2-cell span: only the
    // top-left cell is actually covered -- the other three cells the
    // image doesn't reach should be left as they were.
    layer.drawImage(@enumFromInt(1), 0, 2, 2, 2, 12, 12, 12, 12, 1.0, .{});

    try testz.expectEqual(@intFromEnum(layer.cell(0, 2).style.bg.image.handle), 1);
    switch (layer.cell(0, 3).style.bg) {
        .color => |c| try testz.expectEqual(c.r, 9),
        .image, .icon => return error.TestUnexpectedResult,
    }
    switch (layer.cell(1, 2).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawImageScrollsInsteadOfClippingRowSpanPastBottomTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // 3x3 layer, anchored at row 1 with a row_span of 3: the image's last
    // row (row 3) is one past `height`, so drawing it should scroll the
    // viewport once -- interleaving the image into the flow the way a
    // fourth line of text would -- rather than silently dropping that row
    // the way clamping `row_end` to `self.height` used to.
    var layer = try glyphwire.Layer.init(alloc, 3, 3, 5);
    defer layer.deinit();

    // Marker on the original top row, to confirm it got pushed into
    // scrollback by the forced scroll rather than just being left in
    // place (which would mean nothing actually scrolled).
    layer.cell(0, 0).style.bg = .{ .color = .{ .r = 9, .g = 9, .b = 9 } };

    layer.drawImage(@enumFromInt(1), 1, 0, 3, 1, 10, 30, 10, 10, 1.0, .{});

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_y, 0);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.offset_y, 10);
    try testz.expectEqual(layer.cell(2, 0).style.bg.image.offset_y, 20);

    const history_top = layer.scrollbackRow(0) orelse return error.TestUnexpectedResult;
    switch (history_top[0].style.bg) {
        .color => |c| try testz.expectEqual(c.r, 9),
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawImageScaledStepsSourceOffsetsByCellOverScaleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 6, 0);
    defer layer.deinit();

    // A 96x48px image at scale 0.5 renders 48x24px -- 4x2 cells at 12px.
    // Each cell samples cell_px / scale = 24 source pixels, so the stored
    // per-cell offsets step by 24, not 12, and every cell records the
    // scale for the renderer.
    layer.drawImage(@enumFromInt(1), 0, 0, 2, 4, 96, 48, 12, 12, 0.5, .{});

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_x, 0);
    try testz.expectEqual(layer.cell(0, 1).style.bg.image.offset_x, 24);
    try testz.expectEqual(layer.cell(0, 2).style.bg.image.offset_x, 48);
    try testz.expectEqual(layer.cell(0, 3).style.bg.image.offset_x, 72);
    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_y, 0);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.offset_y, 24);
    try testz.expectEqual(layer.cell(0, 0).style.bg.image.scale, 0.5);
    try testz.expectEqual(layer.cell(1, 3).style.bg.image.scale, 0.5);
}

pub fn layerDrawImageScaledStopsAtImageEdgeInSourceSpaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 8, 0);
    defer layer.deinit();

    // A 60x12px image at scale 0.5 samples 24 source px per cell, so only
    // cells 0, 1 and 2 (offsets 0, 24, 48) actually reach the image; a
    // col_span of 5 leaves cells 3 and 4 (offset 96, past width 60)
    // untouched -- the same "cell past the image's edge is left as it was"
    // contract the unscaled path has.
    layer.drawImage(@enumFromInt(1), 0, 0, 1, 5, 60, 12, 12, 12, 0.5, .{});

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_x, 0);
    try testz.expectEqual(layer.cell(0, 1).style.bg.image.offset_x, 24);
    try testz.expectEqual(layer.cell(0, 2).style.bg.image.offset_x, 48);
    switch (layer.cell(0, 3).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
    switch (layer.cell(0, 4).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawImageScaleOfOneMatchesUnscaledOffsetsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // scale 1.0 must be byte-identical to the pre-scale behavior: a 2x2
    // span over a 24x24px image at 12px cells still steps offsets by 12.
    layer.drawImage(@enumFromInt(1), 1, 1, 2, 2, 24, 24, 12, 12, 1.0, .{});

    try testz.expectEqual(layer.cell(1, 1).style.bg.image.offset_x, 0);
    try testz.expectEqual(layer.cell(1, 2).style.bg.image.offset_x, 12);
    try testz.expectEqual(layer.cell(2, 1).style.bg.image.offset_y, 12);
    try testz.expectEqual(layer.cell(1, 1).style.bg.image.scale, 1.0);
}

pub fn layerDrawImageSourceRectOffsetsSamplingIntoTheSheetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // A 48x48px sheet, sampling the 24x24px sprite starting at (24, 24) --
    // the bottom-right quadrant. Every stored offset should be shifted by
    // the source rect's own origin, not measured from the sheet's (0, 0).
    layer.drawImage(@enumFromInt(1), 0, 0, 2, 2, 48, 48, 12, 12, 1.0, .{ .x = 24, .y = 24, .w = 24, .h = 24 });

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_x, 24);
    try testz.expectEqual(layer.cell(0, 0).style.bg.image.offset_y, 24);
    try testz.expectEqual(layer.cell(0, 1).style.bg.image.offset_x, 36);
    try testz.expectEqual(layer.cell(1, 0).style.bg.image.offset_y, 36);
}

pub fn layerDrawImageSourceRectClipsAtItsOwnEdgeNotTheImagesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // A 12px-per-cell sprite at (0,0) sized 24x24 inside a much bigger
    // 96x96 sheet, drawn into a 3x3-cell span: the third row/column of
    // cells is past the *sprite's* edge even though the *sheet* still has
    // plenty of room there, so those cells must be left untouched rather
    // than sampling into the neighbouring sprite.
    layer.drawImage(@enumFromInt(1), 0, 0, 3, 3, 96, 96, 12, 12, 1.0, .{ .x = 0, .y = 0, .w = 24, .h = 24 });

    try testz.expectEqual(@intFromEnum(layer.cell(0, 0).style.bg.image.handle), 1);
    try testz.expectEqual(@intFromEnum(layer.cell(1, 1).style.bg.image.handle), 1);
    switch (layer.cell(0, 2).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
    switch (layer.cell(2, 0).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawImageSourceRectRecordsClipBoundsOnEveryCoveredCellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // The stored `src_right`/`src_bottom` are what host/render.zig clips
    // sampling to at the sprite's own partial edge cell -- confirm they
    // land on the sprite's bound (48), not the sheet's (96).
    layer.drawImage(@enumFromInt(1), 0, 0, 2, 2, 96, 96, 12, 12, 1.0, .{ .x = 12, .y = 12, .w = 36, .h = 36 });

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.src_right, 48);
    try testz.expectEqual(layer.cell(0, 0).style.bg.image.src_bottom, 48);
}

pub fn layerDrawImageDefaultSourceRectMatchesWholeImageBoundsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // `.{}` (no source rect) must be byte-identical to the pre-source-rect
    // behavior -- `src_right`/`src_bottom` land on the image's own edge.
    layer.drawImage(@enumFromInt(1), 0, 0, 2, 2, 24, 24, 12, 12, 1.0, .{});

    try testz.expectEqual(layer.cell(0, 0).style.bg.image.src_right, 24);
    try testz.expectEqual(layer.cell(0, 0).style.bg.image.src_bottom, 24);
}

pub fn layerDrawImageSourceRectPastImageEdgeDrawsNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.cell(0, 0).style.bg = .{ .color = .{ .r = 9, .g = 9, .b = 9 } };

    // A source rect starting at or past the image's own edge is empty
    // after clamping, so it must draw nothing rather than underflowing.
    layer.drawImage(@enumFromInt(1), 0, 0, 1, 1, 24, 24, 12, 12, 1.0, .{ .x = 24, .y = 0, .w = 12, .h = 12 });

    switch (layer.cell(0, 0).style.bg) {
        .color => |c| try testz.expectEqual(c.r, 9),
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawIconMarksExactlyOneCellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{});

    try testz.expectEqual(@intFromEnum(layer.cell(1, 2).style.bg.icon.handle), 7);
    switch (layer.cell(1, 3).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerDrawIconOverSetsFgIconWithoutTouchingBgTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    // An existing background (as `drawIcon` would leave) survives a
    // `drawIconOver` call on top of it -- the whole point of `fg_icon`
    // over `draw_icon`'s ordinary background-replacing behavior.
    layer.drawIcon(@enumFromInt(3), 1, 2, .{});
    layer.drawIconOver(@enumFromInt(7), 1, 2, .{});

    try testz.expectEqual(@intFromEnum(layer.cell(1, 2).style.bg.icon.handle), 3);
    try testz.expectEqual(@intFromEnum(layer.cell(1, 2).fg_icon.?.handle), 7);
}

pub fn layerDrawIconOverPastEdgeIsNoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIconOver(@enumFromInt(7), 1, 10, .{});

    try testz.expectTrue(layer.cell(1, 4).fg_icon == null);
}

pub fn layerDrawIconDefaultsToFitAndCenterTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{});

    const icon = layer.cell(1, 2).style.bg.icon;
    try testz.expectEqual(icon.scale, .fit);
    try testz.expectEqual(icon.h_align, .center);
    try testz.expectEqual(icon.v_align, .center);
}

pub fn layerDrawIconAppliesScaleAndAlignOptsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{ .scale = .natural, .h_align = .start, .v_align = .end });

    const icon = layer.cell(1, 2).style.bg.icon;
    try testz.expectEqual(@intFromEnum(icon.handle), 7);
    try testz.expectEqual(icon.scale, .natural);
    try testz.expectEqual(icon.h_align, .start);
    try testz.expectEqual(icon.v_align, .end);
}

pub fn layerDrawIconAppliesMaxWidthAndHeightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{ .scale = .natural, .max_w = 40, .max_h = 60 });

    const icon = layer.cell(1, 2).style.bg.icon;
    try testz.expectEqual(icon.max_w, 40);
    try testz.expectEqual(icon.max_h, 60);
}

pub fn layerDrawIconTaggedSetsMetadataIdTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{ .metadata_id = @enumFromInt(42) });

    try testz.expectEqual(@intFromEnum(layer.cell(1, 2).metadata_id.?), 42);
    // A sibling of style.bg, not part of the icon variant itself.
    try testz.expectEqual(@intFromEnum(layer.cell(1, 2).style.bg.icon.handle), 7);
}

pub fn layerTagMetadataSetsIdWithoutTouchingBgOrGraphemeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(7), 1, 2, .{ .metadata_id = @enumFromInt(42) });
    layer.tagMetadata(1, 3, @enumFromInt(42), false);

    // The neighboring cell got tagged with the same id as the icon's
    // anchor, but its background/grapheme are untouched -- still whatever
    // the layer's default is, not a copy of the icon.
    try testz.expectEqual(@intFromEnum(layer.cell(1, 3).metadata_id.?), 42);
    switch (layer.cell(1, 3).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
    try testz.expectEqual(layer.cell(1, 3).grapheme().len, 0);
}

pub fn layerTagMetadataOverwritesExistingTagTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();

    try layer.writeTextTagged("a", glyphwire.default_style.fg, glyphwire.default_style.bg, @enumFromInt(1));
    layer.tagMetadata(0, 0, @enumFromInt(2), false);

    try testz.expectEqual(@intFromEnum(layer.cell(0, 0).metadata_id.?), 2);
    // The grapheme write_text put there is still untouched.
    try testz.expectEqualStr(layer.cell(0, 0).grapheme(), "a");
}

pub fn layerWriteTextTaggedMarksEveryCellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();

    try layer.writeTextTagged("abc", glyphwire.default_style.fg, glyphwire.default_style.bg, @enumFromInt(7));

    try testz.expectEqual(@intFromEnum(layer.cell(0, 0).metadata_id.?), 7);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 1).metadata_id.?), 7);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 2).metadata_id.?), 7);
    // Untouched by this call: no tag.
    try testz.expectTrue(layer.cell(0, 3).metadata_id == null);
}

pub fn layerWriteTextLeavesMetadataUntaggedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();

    try layer.writeText("abc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectTrue(layer.cell(0, 0).metadata_id == null);
}

/// The same regression as setCursorPastBottomScrollsLikeWritingPastItWouldTest,
/// but for draw_icon's own anchor row directly (not via set_property) --
/// glyphwire-ls calls drawIcon with an explicit row before it ever calls
/// setCursor for that entry, so drawIcon itself has to resolve a
/// past-the-bottom row the same way, not just rely on setCursor doing it
/// afterward.
pub fn layerDrawIconPastBottomScrollsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 3, 10);
    defer layer.deinit();

    layer.drawIcon(@enumFromInt(1), 2, 0, .{}); // valid, the last row (height=3, rows 0..2)
    layer.drawIcon(@enumFromInt(2), 3, 0, .{}); // one past the bottom -- scrolls once, lands on row 2

    try testz.expectEqual(layer.history_len, 1);
    // The scroll shifted the first icon up into row 1 rather than losing
    // it, and the second landed on the freshly-scrolled-to row 2.
    try testz.expectEqual(@intFromEnum(layer.cell(1, 0).style.bg.icon.handle), 1);
    try testz.expectEqual(@intFromEnum(layer.cell(2, 0).style.bg.icon.handle), 2);
}

pub fn layerDrawIconColPastEdgeIsNoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();
    const revision_before = layer.revision;

    layer.drawIcon(@enumFromInt(1), 0, 10, .{});

    try testz.expectEqual(layer.revision, revision_before);
}

pub fn contextRegisterIconThenLookUpByNameTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const png = fakePngBytes(32, 32);
    const handle = try ctx.loadImage(.png, &png);
    try ctx.registerIcon("folder", handle);

    try testz.expectEqual(ctx.iconHandle("folder").?, handle);
    try testz.expectTrue(ctx.iconHandle("not-registered") == null);
}

pub fn contextRegisterIconTwiceUnderSameNameOverwritesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const png_a = fakePngBytes(16, 16);
    const handle_a = try ctx.loadImage(.png, &png_a);
    try ctx.registerIcon("icon", handle_a);

    const png_b = fakePngBytes(32, 32);
    const handle_b = try ctx.loadImage(.png, &png_b);
    try ctx.registerIcon("icon", handle_b);

    try testz.expectEqual(ctx.iconHandle("icon").?, handle_b);
}

pub fn imageHandlesRestartAtOneInEachContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // Load-bearing for glyphwire-host: `next_image_handle` is per
    // `Context`, so two contexts each call their first image 1, and a
    // freshly loaded image is always `generation` 0. Anything caching by
    // image handle has to key by **context and** handle or it will serve
    // one context's picture for another's -- which is exactly what made a
    // second `gw-read` show the first comic's pages
    // (`Renderer.image_textures` / `ImageKey`).
    var a = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer a.deinit();
    var b = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer b.deinit();

    const wide = fakePngBytes(64, 16);
    const tall = fakePngBytes(16, 64);
    const in_a = try a.loadImage(.png, &wide);
    const in_b = try b.loadImage(.png, &tall);

    try testz.expectEqual(in_a, in_b);
    try testz.expectEqual(in_a, @as(glyphwire.ImageHandle, @enumFromInt(1)));

    // Same handle, same generation, different pictures: the two are
    // indistinguishable to a cache that only remembers the handle.
    const entry_a = a.imageEntry(in_a).?;
    const entry_b = b.imageEntry(in_b).?;
    try testz.expectEqual(entry_a.generation, entry_b.generation);
    try testz.expectEqual(entry_a.width, 64);
    try testz.expectEqual(entry_b.width, 16);

    // And a context only answers for its own: the lookup the host does
    // per (context, handle) can't stray into a neighbour.
    try testz.expectEqual(a.imageEntry(in_a).?.height, 16);
    try testz.expectEqual(b.imageEntry(in_b).?.height, 64);
}

pub fn destroyedImageLeavesTheHandleUnreusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // The other half of the host's cache-invalidation contract: within
    // one context a destroyed handle is never handed out again, so a
    // stale texture can only ever be resolved as "gone", never as a
    // different picture. Across contexts that guarantee does not hold,
    // which is what the test above is about.
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const first = try ctx.loadImage(.png, &fakePngBytes(32, 32));
    try ctx.destroyImage(first);
    try testz.expectTrue(ctx.imageEntry(first) == null);

    const second = try ctx.loadImage(.png, &fakePngBytes(48, 48));
    try testz.expectTrue(second != first);
}

pub fn contextCreateMetadataThenLookUpByIdTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const id = try ctx.createMetadata("{\"path\":\"/tmp/afile.txt\"}");

    try testz.expectEqualStr(ctx.metadataJson(id).?, "{\"path\":\"/tmp/afile.txt\"}");
}

pub fn contextDestroyMetadataFreesItAndErrorsOnUnknownIdTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const id = try ctx.createMetadata("{}");
    try ctx.destroyMetadata(id);

    // Dangling read: not an error, just gone -- see destroyMetadata's doc
    // comment.
    try testz.expectTrue(ctx.metadataJson(id) == null);

    // Destroying again (or an id that was never created) is an error --
    // same treatment destroyLayer gives an unknown layer handle.
    try testz.expectError(ctx.destroyMetadata(id), glyphwire.MetadataError.UnknownMetadata);
}

/// A metadata tag's drag payload is a copy (the caller's strings can go
/// at once), read back by id, and freed with the tag; plain
/// `createMetadata` tags carry none.
pub fn contextMetadataDragPayloadRoundTripsAndFreesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const uri = try alloc.dupe(u8, "file:///tmp/a%20b.mp3");
    const id = try ctx.createMetadataDrag("{}", .{ .uris = &.{uri}, .label = "a b.mp3", .icon = "file/audio" });
    alloc.free(uri);

    const drag = ctx.metadataDrag(id).?;
    try testz.expectEqual(drag.uris.len, 1);
    try testz.expectEqualStr(drag.uris[0], "file:///tmp/a%20b.mp3");
    try testz.expectEqualStr(drag.label.?, "a b.mp3");
    try testz.expectEqualStr(drag.icon.?, "file/audio");

    const plain = try ctx.createMetadata("{}");
    try testz.expectTrue(ctx.metadataDrag(plain) == null);

    try ctx.destroyMetadata(id);
    try testz.expectTrue(ctx.metadataDrag(id) == null);
}

/// A press on a highlighted span drags every highlighted span, in id
/// (listing) order whatever order they were marked in; a press on an
/// unmarked one drags only its own; a highlighted id without a drag adds
/// nothing.
pub fn contextDragForPressTakesTheHighlightedSetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const a = try ctx.createMetadataDrag("{}", .{ .uris = &.{"file:///a"}, .label = "a", .icon = "file/audio" });
    const b = try ctx.createMetadataDrag("{}", .{ .uris = &.{"file:///b"}, .label = "b" });
    const c = try ctx.createMetadataDrag("{}", .{ .uris = &.{"file:///c"}, .label = "c" });
    const plain = try ctx.createMetadata("{}");
    try ctx.root.sel.setHighlights(&.{ c, plain, a });

    var marked = (try ctx.dragForPress(alloc, &ctx.root, c)).?;
    defer marked.deinit(alloc);
    try testz.expectEqual(marked.uris.len, 2);
    try testz.expectEqualStr(marked.uris[0], "file:///a");
    try testz.expectEqualStr(marked.uris[1], "file:///c");
    try testz.expectEqualStr(marked.label.?, "2 files");

    var single = (try ctx.dragForPress(alloc, &ctx.root, b)).?;
    defer single.deinit(alloc);
    try testz.expectEqual(single.uris.len, 1);
    try testz.expectEqualStr(single.label.?, "b");

    try testz.expectTrue((try ctx.dragForPress(alloc, &ctx.root, plain)) == null);
}

/// A drag with nothing to carry is refused, and no tag is created.
pub fn contextMetadataDragRefusesEmptyUrisTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    try testz.expectError(ctx.createMetadataDrag("{}", .{ .uris = &.{} }), glyphwire.DragError.EmptyDrag);
    try testz.expectEqual(ctx.metadata.count(), 0);
}

/// `start_drag` requests queue one deep: a newer one replaces one the
/// host hasn't taken, and taking empties the slot.
pub fn contextDragRequestReplacesAndTakesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    try testz.expectTrue(ctx.takeDragRequest() == null);
    try ctx.requestDrag(.{ .uris = &.{"file:///old"} });
    try ctx.requestDrag(.{ .uris = &.{ "file:///a", "file:///b" }, .label = "2 files" });

    var taken = ctx.takeDragRequest().?;
    defer taken.deinit(alloc);
    try testz.expectEqual(taken.uris.len, 2);
    try testz.expectEqualStr(taken.uris[1], "file:///b");
    try testz.expectEqualStr(taken.label.?, "2 files");
    try testz.expectTrue(ctx.takeDragRequest() == null);

    // An untaken request is freed with the context (the leak check is the
    // assertion here).
    try ctx.requestDrag(.{ .uris = &.{"file:///left-behind"} });
}

/// A `w x h` RGBA8 `.9.png` stand-in: transparent everywhere except
/// black guide pixels on the top row over `[h_first, h_last]` and on the
/// left column over `[v_first, v_last]` (full-image coordinates).
fn ninePatchPixels(alloc: std.mem.Allocator, w: u32, h: u32, h_first: u32, h_last: u32, v_first: u32, v_last: u32) ![]u8 {
    const px = try alloc.alloc(u8, w * h * 4);
    @memset(px, 0);
    var x = h_first;
    while (x <= h_last) : (x += 1) px[x * 4 + 3] = 255;
    var y = v_first;
    while (y <= v_last) : (y += 1) px[y * w * 4 + 3] = 255;
    return px;
}

pub fn parseNinePatchReadsInsetsFromGuidesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // 12x10 with its guide border: a 10x8 image. Top guide covers x 4..7
    // (inner 3..6), left guide covers y 3..5 (inner 2..4).
    const px = try ninePatchPixels(alloc, 12, 10, 4, 7, 3, 5);
    defer alloc.free(px);

    const style = try glyphwire.parseNinePatch(px, 12, 10);
    try testz.expectEqual(style.width, 10);
    try testz.expectEqual(style.height, 8);
    try testz.expectEqual(style.insets.left, 3);
    try testz.expectEqual(style.insets.right, 3); // inner 7..9
    try testz.expectEqual(style.insets.top, 2);
    try testz.expectEqual(style.insets.bottom, 3); // inner 5..7
}

pub fn parseNinePatchIgnoresNonBlackAndCornerPixelsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    const px = try ninePatchPixels(alloc, 8, 8, 3, 4, 3, 4);
    defer alloc.free(px);
    // The shared corner pixel and a translucent-black one on the guide
    // row aren't guides.
    px[3] = 255; // (0, 0)
    px[1 * 4 + 3] = 128; // (1, 0), alpha 128

    const style = try glyphwire.parseNinePatch(px, 8, 8);
    try testz.expectEqual(style.insets.left, 2);
    try testz.expectEqual(style.insets.top, 2);
}

pub fn parseNinePatchRejectsBadGuidesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    const tiny: [2 * 2 * 4]u8 = @splat(0);
    try testz.expectError(glyphwire.parseNinePatch(&tiny, 2, 2), glyphwire.NinePatchParseError.NinePatchTooSmall);

    // No top guide at all.
    const no_h = try ninePatchPixels(alloc, 8, 8, 1, 0, 3, 4);
    defer alloc.free(no_h);
    try testz.expectError(glyphwire.parseNinePatch(no_h, 8, 8), glyphwire.NinePatchParseError.NinePatchMissingStretch);

    // Two runs on the left guide.
    const split = try ninePatchPixels(alloc, 8, 8, 3, 4, 2, 5);
    defer alloc.free(split);
    split[4 * 8 * 4 + 3] = 0; // gap at y 4
    try testz.expectError(glyphwire.parseNinePatch(split, 8, 8), glyphwire.NinePatchParseError.NinePatchSplitStretch);
}

fn testNinePatchStyle() glyphwire.NinePatchStyle {
    // A 10x8 image (12x10 with guides) with 3/2/3/3 corners -- the
    // shape `parseNinePatchReadsInsetsFromGuidesTest` reads.
    return .{ .image = @enumFromInt(7), .width = 10, .height = 8, .insets = .{ .left = 3, .top = 2, .right = 3, .bottom = 3 } };
}

pub fn ninePatchQuadsKeepCornersNativeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const q = glyphwire.ninePatchQuads(testNinePatchStyle(), 40, 30);

    // Corners: native size, sampled from just inside the guide border.
    try testz.expectEqual(q[0].src_x, 1);
    try testz.expectEqual(q[0].src_y, 1);
    try testz.expectEqual(q[0].dst_w, 3);
    try testz.expectEqual(q[0].dst_h, 2);
    try testz.expectEqual(q[8].dst_x, 37);
    try testz.expectEqual(q[8].dst_y, 27);
    try testz.expectEqual(q[8].dst_w, 3);
    try testz.expectEqual(q[8].dst_h, 3);
    try testz.expectEqual(q[8].src_x, 8); // 1 + 3 + 4
    try testz.expectEqual(q[8].src_y, 6); // 1 + 2 + 3

    // Center: the 4x3 stretch span, stretched over what's left.
    try testz.expectEqual(q[4].src_w, 4);
    try testz.expectEqual(q[4].src_h, 3);
    try testz.expectEqual(q[4].dst_x, 3);
    try testz.expectEqual(q[4].dst_y, 2);
    try testz.expectEqual(q[4].dst_w, 34);
    try testz.expectEqual(q[4].dst_h, 25);
}

pub fn ninePatchQuadsShrinkCornersWhenTooSmallTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    // 4px wide: narrower than the 3+3 corners, so they split 4 in
    // proportion (2/2) and the middle column goes away.
    const q = glyphwire.ninePatchQuads(testNinePatchStyle(), 4, 30);
    try testz.expectEqual(q[0].dst_w, 2);
    try testz.expectEqual(q[1].dst_w, 0);
    try testz.expectEqual(q[2].dst_x, 2);
    try testz.expectEqual(q[2].dst_w, 2);
    // The vertical axis still had room.
    try testz.expectEqual(q[3].dst_h, 25);
}

pub fn contextNinePatchLifecycleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    try ctx.registerNinePatchStyle("dialog", testNinePatchStyle());
    try testz.expectTrue(ctx.ninePatchStyle("dialog") != null);
    try testz.expectTrue(ctx.ninePatchStyle("nope") == null);

    const h = try ctx.createNinePatch(null, .{ .style = ctx.ninePatchStyle("dialog").?, .row = 1, .col = 2, .rows = 3, .cols = 4 });
    const layer = ctx.layerPtr(null).?;
    try testz.expectEqual(layer.nine_patches.get(h).?.cols, 4);

    // A move leaves the size and style alone.
    try ctx.updateNinePatch(h, .{ .row = 5 });
    const moved = layer.nine_patches.get(h).?;
    try testz.expectEqual(moved.row, 5);
    try testz.expectEqual(moved.rows, 3);
    try testz.expectEqual(@intFromEnum(moved.style.image), 7);

    try ctx.destroyNinePatch(h);
    try testz.expectEqual(layer.nine_patches.count(), 0);
    try testz.expectError(ctx.destroyNinePatch(h), glyphwire.NinePatchError.UnknownNinePatch);
    try testz.expectError(ctx.updateNinePatch(h, .{}), glyphwire.NinePatchError.UnknownNinePatch);
}

/// A layer object's handle is unique across the context, so the
/// per-object calls take it alone: a rect on a created layer is found,
/// updated and destroyed without naming the layer, and its handle never
/// collides with one on the root.
pub fn contextObjectsAreAddressedByHandleAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    const lh = try ctx.createLayer(null, null, 0);
    const on_root = try ctx.createRect(null, .{ .x = 0, .y = 0, .w = 1, .h = 1, .color = .{ .r = 1, .g = 1, .b = 1 } });
    const on_layer = try ctx.createRect(lh, .{ .x = 0, .y = 0, .w = 1, .h = 1, .color = .{ .r = 1, .g = 1, .b = 1 } });
    try testz.expectTrue(on_root != on_layer);

    const ref = ctx.findRect(on_layer).?;
    try testz.expectEqual(ref.layer_handle, lh);
    try testz.expectTrue(ref.layer == ctx.layerPtr(lh).?);
    try testz.expectEqual(ctx.findRect(on_root).?.layer_handle, glyphwire.root_layer_handle);

    try ctx.updateRect(on_layer, .{ .x = 7 });
    try testz.expectEqual(ctx.layerPtr(lh).?.rects.get(on_layer).?.x, 7);
    try testz.expectEqual(ctx.root.rects.get(on_root).?.x, 0);

    try ctx.destroyRect(on_layer);
    try testz.expectTrue(ctx.findRect(on_layer) == null);
    try testz.expectEqual(ctx.layerPtr(lh).?.rects.count(), 0);
    try testz.expectEqual(ctx.root.rects.count(), 1);
}

/// Destroying a layer frees its objects, and their handles stop
/// resolving: the index forgets them rather than pointing at a layer
/// that's gone.
pub fn contextDestroyLayerReleasesObjectHandlesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    try ctx.registerNinePatchStyle("dialog", testNinePatchStyle());
    const lh = try ctx.createLayer(null, null, 0);
    const rect = try ctx.createRect(lh, .{ .x = 0, .y = 0, .w = 1, .h = 1, .color = .{ .r = 1, .g = 1, .b = 1 } });
    const np = try ctx.createNinePatch(lh, .{ .style = ctx.ninePatchStyle("dialog").?, .row = 0, .col = 0, .rows = 2, .cols = 2 });

    try ctx.destroyLayer(lh);
    try testz.expectTrue(ctx.rect_index.layerOf(rect) == null);
    try testz.expectTrue(ctx.nine_patch_index.layerOf(np) == null);
    try testz.expectError(ctx.updateRect(rect, .{}), glyphwire.RectError.UnknownRect);
    try testz.expectError(ctx.destroyNinePatch(np), glyphwire.NinePatchError.UnknownNinePatch);

    // Handles aren't reused: the next rect gets a fresh number.
    const next = try ctx.createRect(null, .{ .x = 0, .y = 0, .w = 1, .h = 1, .color = .{ .r = 1, .g = 1, .b = 1 } });
    try testz.expectTrue(next != rect);
}

/// `ObjectMap` keeps insertion order across a removal from the middle,
/// which is what the table and outline hit-tests rely on.
pub fn objectMapKeepsOrderAcrossRemoveTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var m: glyphwire.ObjectMap(glyphwire.RectHandle, u8) = .{};
    defer m.deinit(alloc);

    try m.put(alloc, @enumFromInt(1), 10);
    try m.put(alloc, @enumFromInt(2), 20);
    try m.put(alloc, @enumFromInt(3), 30);
    try testz.expectEqual(m.fetchRemove(@enumFromInt(2)).?, 20);
    try testz.expectTrue(m.fetchRemove(@enumFromInt(2)) == null);

    try testz.expectEqual(m.count(), 2);
    try testz.expectEqual(m.handles().len, 2);
    try testz.expectEqual(@intFromEnum(m.handles()[0]), 1);
    try testz.expectEqual(@intFromEnum(m.handles()[1]), 3);
}

pub fn ninePatchImageIsProtectedLikeAnIconTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    // Any valid PNG header will do: the core only reads its dimensions.
    const png = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 0, 12, 0, 0, 0, 10, 8, 6, 0, 0, 0 };
    var style = testNinePatchStyle();
    style.image = try ctx.loadImage(.png, &png);
    try ctx.registerNinePatchStyle("dialog", style);

    try testz.expectError(ctx.destroyImage(style.image), glyphwire.ImageResourceError.ImageIsIcon);
}

pub fn layerClearResetsRegionToBlankTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.drawIcon(@enumFromInt(1), 1, 1, .{});

    layer.clear(0, 0, 1, 5);

    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    // Untouched region keeps its content.
    try testz.expectEqual(@intFromEnum(layer.cell(1, 1).style.bg.icon.handle), 1);
}

pub fn layerClearWholeLayerViaFullSpanTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.drawIcon(@enumFromInt(1), 2, 2, .{});

    layer.clear(0, 0, layer.height, layer.width);

    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    switch (layer.cell(2, 2).style.bg) {
        .color => {},
        .image, .icon => return error.TestUnexpectedResult,
    }
}

pub fn layerClearOutOfBoundsAnchorIsNoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 5, 0);
    defer layer.deinit();
    const revision_before = layer.revision;

    layer.clear(10, 0, 3, 3);
    layer.clear(0, 10, 3, 3);
    layer.clear(0, 0, 0, 3);
    layer.clear(0, 0, 3, 0);

    try testz.expectEqual(layer.revision, revision_before);
}

// --- C0 control characters and ESC-sequence stripping in writeText -------------

pub fn writeTextNewlineActsAsCarriageReturnLineFeedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // "\n" moves to column 0 of the next row (CR + LF), so "b" lands under
    // "a" rather than staircasing after it.
    try layer.writeText("a\nb", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("b", layer.cell(1, 0).grapheme());
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 1);
    // The "\n" itself is never drawn as a grapheme.
    try testz.expectEqual(layer.cell(0, 1).grapheme().len, 0);
}

pub fn writeTextCarriageReturnReturnsToColumnZeroTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // A bare "\r" returns to column 0 of the *same* row -- the classic
    // progress-bar overwrite.
    try layer.writeText("12345\rXY", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("X", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("Y", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("3", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 2);
}

pub fn writeTextTabAdvancesToNextStopTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // Stops every `tab_width` (8) columns: from col 1 -> 8, then 9 -> 16.
    try layer.writeText("a\tb\tc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("b", layer.cell(0, 8).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 16).grapheme());
    try testz.expectEqual(layer.cursor.col, 17);
    // Cells the tab skipped over are left untouched, not space-filled.
    try testz.expectEqual(layer.cell(0, 3).grapheme().len, 0);
}

pub fn writeTextTabClampsToLastColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 3, 0);
    defer layer.deinit();

    // Next stop (8) is past the 6-wide layer -- the tab clamps to the last
    // column instead of wrapping to the next row.
    try layer.writeText("ab\tZ", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("Z", layer.cell(0, 5).grapheme());
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 6);
}

pub fn writeTextBackspaceStepsBackNonDestructivelyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // "\b" only moves the cursor; it doesn't erase. Writing after it
    // overwrites the stepped-back cell.
    try layer.writeText("abc\x08\x08X", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("X", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cursor.col, 2);
}

pub fn writeTextBackspaceAtColumnZeroIsNoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // No wrap back onto a previous row -- "\b" at column 0 does nothing.
    try layer.writeText("\x08\x08hi", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("i", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 2);
}

pub fn writeTextDropsOtherC0AndDelBytesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // NUL, BEL, and DEL are swallowed -- neither drawn nor cursor-moving.
    try layer.writeText("a\x00b\x07c\x7fd", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("b", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("d", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 4);
}

pub fn writeTextInterpretsSgrColourSequenceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // An SGR colour sequence's bytes are still kept off the grid (none of
    // "[31m" / "[0m" is drawn), but the colour is now applied: "RED" is
    // red, "!" after the reset is back to default.
    try layer.writeText("\x1b[31mRED\x1b[0m!", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("R", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("E", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("D", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("!", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 4);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);

    // ANSI 31 is the theme's normal red slot -- a reference, not RGB.
    const red = glyphwire.Color.ansi(.normal, .red);
    try testz.expectTrue(layer.cell(0, 0).style.fg.eql(red));
    try testz.expectTrue(layer.cell(0, 2).style.fg.eql(red));
    // "!" is drawn after `ESC [ 0 m` reset it to the call's fg argument.
    try testz.expectTrue(layer.cell(0, 3).style.fg.eql(glyphwire.default_style.fg));
}

pub fn writeTextStripsOscSequenceTerminatedByBelTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // OSC "set window title" -- ends at the BEL, which must not itself be
    // treated as a stray C0 byte to draw/skip separately.
    try layer.writeText("\x1b]0;title\x07done", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("d", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("o", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("n", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("e", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 4);
}

pub fn writeTextDoesNotCarryPartialEscSequenceAcrossCallsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // A sequence split across two calls ("\x1b[1" then "2mX") is NOT
    // stripped as one unit: the first call abandons the still-open
    // sequence (esc_state back to .ground) rather than leaving the
    // stripper armed, so the second call's "2mX" draws literally. This
    // is the deliberate trade for never letting an unterminated sequence
    // swallow a later write -- see writeText / EscState.
    try layer.writeText("\x1b[1", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
    try layer.writeText("2mX", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("2", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("m", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("X", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cursor.col, 3);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
}

pub fn writeTextUnterminatedEscSequenceDoesNotSwallowNextCallTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // An unterminated OSC ("\x1b]2;still-open", no BEL/ST) ends the call
    // with the stripper mid-sequence. Before the reset-at-end-of-call
    // fix this armed state persisted and ate the whole next write; the
    // shell's own prompt would silently vanish. Now the next call draws
    // in full.
    try layer.writeText("out\x1b]2;still-open", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);

    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("/home/user > ", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("/", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("h", layer.cell(1, 1).grapheme());
    try testz.expectEqualStr("e", layer.cell(1, 4).grapheme());
    try testz.expectEqual(layer.cursor.col, "/home/user > ".len);

    // A lone trailing ESC is abandoned the same way.
    layer.cursor = .{ .row = 2, .col = 0 };
    try layer.writeText("tail\x1b", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
    layer.cursor = .{ .row = 3, .col = 0 };
    try layer.writeText("next", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("n", layer.cell(3, 0).grapheme());
    try testz.expectEqualStr("t", layer.cell(3, 3).grapheme());
}

// --- SGR interpretation (the Phase A "VT fallback" pen) -----------------------

pub fn writeTextSgr256AndTruecolorForegroundTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();

    // 256-colour cube: index 208 -> {255, 135, 0}.
    try layer.writeText("\x1b[38;5;208mX", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).style.fg.r, 255);
    try testz.expectEqual(layer.cell(0, 0).style.fg.g, 135);
    try testz.expectEqual(layer.cell(0, 0).style.fg.b, 0);

    // Truecolor, colon-separated form.
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("\x1b[38:2::12:34:56mY", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(1, 0).style.fg.r, 12);
    try testz.expectEqual(layer.cell(1, 0).style.fg.g, 34);
    try testz.expectEqual(layer.cell(1, 0).style.fg.b, 56);
}

pub fn writeTextSgrBackgroundAndInverseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();

    // Green background (42), then inverse (7) swaps it onto the foreground.
    try layer.writeText("\x1b[42mA\x1b[7mB", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // "A": default fg on green bg. ANSI 42 is the normal green slot.
    const green = glyphwire.Color.ansi(.normal, .green);
    try testz.expectTrue(layer.cell(0, 0).style.fg.eql(glyphwire.default_style.fg));
    try testz.expectTrue(layer.cell(0, 0).style.bg.color.eql(green));
    // "B": inverse -> fg is the former bg (green), bg is the former fg.
    try testz.expectTrue(layer.cell(0, 1).style.fg.eql(green));
    try testz.expectTrue(layer.cell(0, 1).style.bg.color.eql(glyphwire.default_style.fg));
}

pub fn writeTextSgrBoldPromotesBasicForegroundToBrightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();

    // `ESC [ 1 ; 31 m` -- bold + red. Bold promotes basic red to the
    // bright red slot, a common terminal behaviour and the whole of
    // Phase A's "bold" support.
    try layer.writeText("\x1b[1;31mERR", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(0, 0).style.fg.eql(glyphwire.Color.ansi(.bright, .red)));

    // Bold with a non-basic (truecolor) fg is left as-is.
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("\x1b[1;38;2;10;20;30mZ", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(1, 0).style.fg.r, 10);
    try testz.expectEqual(layer.cell(1, 0).style.fg.b, 30);
}

pub fn writeTextSgrDimDarkensForegroundTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();

    // Dim (2) on the default fg is the theme's `fg_dim`...
    try layer.writeText("\x1b[2md", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(0, 0).style.fg.eql(glyphwire.Color.role(.fg_dim)));

    // ...on a basic colour its dim slot...
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("\x1b[2;34mb", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(1, 0).style.fg.eql(glyphwire.Color.ansi(.dim, .blue)));

    // ...and a literal colour is scaled to 55%: 200 -> 110.
    layer.cursor = .{ .row = 2, .col = 0 };
    try layer.writeText("\x1b[2;38;2;200;200;200mt", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(2, 0).style.fg.r, 110);
}

pub fn writeTextSgrColourDoesNotCarryAcrossCallsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();

    // An SGR colour set in one call and left un-reset (no `ESC [ 0 m`,
    // as a `cat`'d file of raw escapes or an interrupted program would
    // leave it) must NOT bleed into the next call -- otherwise every
    // shell prompt / `ls` listing after such a command renders in that
    // colour. The pen is call-local.
    try layer.writeText("\x1b[31mred", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(0, 0).style.fg.eql(glyphwire.Color.ansi(.normal, .red))); // "red" is red

    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("plain", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(1, 0).style.fg.eql(glyphwire.default_style.fg));
}

pub fn layerPtyModeCarriesPartialCsiAcrossCallsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // The default-mode trade (`writeTextDoesNotCarryPartialEscSequence...`)
    // draws "2mX" literally when a CSI is split across two writes. A
    // `pty_mode` layer keeps the machine armed: "\x1b[1" leaves it
    // mid-CSI, "2mX" finishes `ESC [ 1 2 m` (SGR) and only "X" prints.
    try layer.writeText("\x1b[1", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.csi);
    try layer.writeText("2mX", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("X", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cursor.col, 1);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
}

pub fn layerOscTitleWithNonAsciiDrawsNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // Claude Code animates a spinner in the window title. The glyph is
    // OSC payload, so none of it reaches the grid or moves the cursor
    // -- it used to be drawn at the input caret on every frame.
    try layer.writeText("ab\x1b]0;✳ Claude Code\x07c", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 3);

    // Split across writes, the payload is still swallowed.
    try layer.writeText("\x1b]0;◐ ", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("◑ title\x07d", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("d", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 4);

    // U+009C, the C1 string terminator, ends the OSC too.
    try layer.writeText("\x1b]2;x\u{9c}e", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("e", layer.cell(0, 4).grapheme());
}

/// `takeClipboard`'s text, or "" when there's none; frees it.
fn takeClipboardText(layer: *glyphwire.Layer, buf: []u8) []const u8 {
    const text = layer.takeClipboard() orelse return "";
    defer layer.alloc.free(text);
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

pub fn layerOsc52QueuesAClipboardWriteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });
    var buf: [64]u8 = undefined;

    // How Claude Code copies a selection: `c`, base64, BEL. Nothing of
    // it reaches the grid.
    try layer.writeText("a\x1b]52;c;aGVsbG8gd29ybGQ=\x07b", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("hello world", takeClipboardText(&layer, &buf));
    try testz.expectEqualStr("b", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cursor.col, 2);
    try testz.expectTrue(layer.takeClipboard() == null);

    // ST-terminated, no selection named, no padding.
    try layer.writeText("\x1b]52;;Y29waWVk\x1b\\", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("copied", takeClipboardText(&layer, &buf));

    // Split across two chunks of a program's output, as a pty read
    // can cut it: collected whole.
    try layer.writeText("\x1b]52;c;aGVsbG8g", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    try layer.writeText("d29ybGQ=\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("hello world", takeClipboardText(&layer, &buf));
}

pub fn layerOsc52IgnoresQueriesAndOtherSelectionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // A query would read the user's clipboard back to the program.
    try layer.writeText("\x1b]52;c;?\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    // The primary selection only: not the clipboard's to overwrite.
    try layer.writeText("\x1b]52;p;Y29waWVk\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    // Not base64.
    try layer.writeText("\x1b]52;c;!!!!\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    // Cancelled by CAN before its terminator.
    try layer.writeText("\x1b]52;c;Y29waWVk\x18", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    // Another OSC, and a DCS that looks like one.
    try layer.writeText("\x1b]0;52;c;Y29waWVk\x07\x1bP52;c;Y29waWVk\x1b\\", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
}

pub fn layerOsc52OnPlainLayerEndsWithTheCallTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    var buf: [64]u8 = undefined;

    // A non-pty layer resets the machine after every call, so an
    // unterminated OSC 52 never completes from a later write.
    try layer.writeText("\x1b]52;c;aGVsbG8g", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("d29ybGQ=\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.takeClipboard() == null);

    // A whole one in one call still works.
    try layer.writeText("\x1b]52;c;Y29waWVk\x07", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("copied", takeClipboardText(&layer, &buf));
}

pub fn layerNonAsciiInsideCsiAbandonsItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // A character that can't be part of a CSI cancels it (and is
    // dropped); the next byte prints normally.
    try layer.writeText("\x1b[3✳Z", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);
    try testz.expectEqualStr("Z", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cursor.col, 1);
}

pub fn layerEscIntermediateSequenceDrawsNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // DECALN, select-UTF-8, a G2 designation, S7C1T: each ends at its
    // final byte, which used to print.
    try layer.writeText("\x1b#8\x1b%G\x1b*0\x1b F" ++ "x", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("x", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cursor.col, 1);
}

pub fn layerC0InsideCsiExecutesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // A CR inside `ESC [ 5 C` returns to column 0 and the CSI still
    // completes: the cursor ends at column 5.
    try layer.writeText("abc\x1b[5\rC", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.col, 5);
    try testz.expectEqual(layer.vt.esc_state, glyphwire.EscState.ground);

    // CAN cancels a sequence; its tail prints.
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("\x1b[3\x18m", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("m", layer.cell(1, 0).grapheme());

    // ESC mid-CSI starts over: `ESC [ 9 ESC [ 2 C` moves 2, not 9.
    layer.cursor = .{ .row = 2, .col = 0 };
    try layer.writeText("\x1b[9\x1b[2C", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.col, 2);

    // SUB cancels a string sequence; what follows prints.
    layer.cursor = .{ .row = 3, .col = 0 };
    try layer.writeText("\x1b]0;t\x1ay", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("y", layer.cell(3, 0).grapheme());
}

pub fn layerCursorUpDownStopAtScrollMarginsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 10, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // Region rows 3..6 (1-based 3;6 -> 0-based 2..5).
    try layer.writeText("\x1b[3;6r", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.cursor = .{ .row = 4, .col = 0 };
    try layer.writeText("\x1b[9A", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 2);
    try layer.writeText("\x1b[9B", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 5);

    // Outside the region the screen edges are the limits.
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("\x1b[9A", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 0);
    layer.cursor = .{ .row = 7, .col = 0 };
    try layer.writeText("\x1b[9B", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 9);
}

pub fn layerPtyModeKeepsSgrColourAcrossCallsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 4, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    // A colour set in one chunk stays in effect for the next -- a program
    // that emits `ESC [ 31 m` then its text in separate `write()`s still
    // comes out red, where a default-mode layer would reset the pen
    // between the two.
    try layer.writeText("\x1b[31m", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("still-red", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(1, 0).style.fg.eql(glyphwire.Color.ansi(.normal, .red)));

    // Re-setting the property is the "program exited" re-arm: it drops
    // the lingering pen, so the following write is back to the default.
    layer.setProperty(.{ .pty_mode = true });
    layer.cursor = .{ .row = 2, .col = 0 };
    try layer.writeText("plain", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.cell(2, 0).style.fg.eql(glyphwire.default_style.fg));
}

// --- CSI cursor / erase interpretation --------------------------------------

pub fn writeTextInterpretsCsiEraseInLineTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();

    // Progress-bar shape: draw, carriage-return, erase-to-end-of-line,
    // redraw shorter.
    try layer.writeText("1234567890\r", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("\x1b[Kabc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    // The rest of the line was cleared, not left as "4567890".
    try testz.expectEqual(layer.cell(0, 3).grapheme().len, 0);
    try testz.expectEqual(layer.cell(0, 9).grapheme().len, 0);
}

pub fn writeTextInterpretsCsiCursorMovesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 5, 0);
    defer layer.deinit();

    // Absolute position (1-based), then relative nudges.
    try layer.writeText("\x1b[3;5HX", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("X", layer.cell(2, 4).grapheme());
    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 5);

    // Up 2, back 3, then draw.
    try layer.writeText("\x1b[2A\x1b[3DY", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("Y", layer.cell(0, 2).grapheme());

    // Column-absolute (CHA), 1-based.
    try layer.writeText("\x1b[10GZ", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("Z", layer.cell(0, 9).grapheme());
}

pub fn writeTextInterpretsCsiEraseInDisplayTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 3, 0);
    defer layer.deinit();

    try layer.writeText("aaaaaabbbbbbcccccc", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // Home, then erase whole display (`ESC [ 2 J`).
    try layer.writeText("\x1b[H\x1b[2J", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqual(layer.cell(1, 3).grapheme().len, 0);
    try testz.expectEqual(layer.cell(2, 5).grapheme().len, 0);
}

pub fn writeTextDiscardsUnhandledCsiAndPrivateSequencesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();

    // An unhandled CSI (`ESC [ 99 z`) and a `>`-prefixed device query
    // that isn't a DA (`ESC [ > 1 m`) are still recognized and dropped --
    // none of their bytes are drawn and the cursor is untouched. (`?25` /
    // `6n` now *do* things -- see the DECTCEM and reply-path tests.)
    try layer.writeText("\x1b[99zA\x1b[>1mB", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("A", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("B", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cursor.col, 2);
}

// --- VT100 alternate charset (ACS line drawing) -----------------------------

pub fn writeTextInterpretsXtermStyleAcsCharsetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // xterm-style `smacs`/`rmacs`: redesignate G0 directly, no SO/SI.
    // While G0 is line drawing, "qql" draws horizontal-line, horizontal-
    // line, upper-left-corner; `ESC ( B` (`rmacs`) reverts G0 to ASCII so
    // the trailing "q" prints literally.
    try layer.writeText("\x1b(0qql\x1b(Bq", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\u{2500}", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("\u{2500}", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("\u{250c}", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("q", layer.cell(0, 3).grapheme());
}

pub fn writeTextInterpretsScreenStyleAcsCharsetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // screen/tmux-style: designate G1 once (`ESC ) 0`), then shift in/out
    // with SO (0x0E) / SI (0x0F) around each run of line-drawing bytes.
    try layer.writeText("\x1b)0\x0ejkl\x0fm", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\u{2518}", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("\u{2510}", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("\u{250c}", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("m", layer.cell(0, 3).grapheme());
}

pub fn acsCharsetDoesNotCarryAcrossCallsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // Designating G0 as line drawing and leaving it shifted in (no
    // `ESC ( B`) must not bleed into the next `writeText` call -- the
    // same call-scoped reset as the SGR pen and CSI machine (see
    // `EscState` / `writeTextSgrColourDoesNotCarryAcrossCallsTest`).
    try layer.writeText("\x1b(0", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("q", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("q", layer.cell(1, 0).grapheme());
}

// --- B1 screen model: alt screen, DECTCEM, scroll region, IL/DL, ICH/DCH,
//     DECSC/DECRC, terminal query replies -------------------------------------

pub fn altScreenIsolatesContentAndCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 4);
    defer layer.deinit();

    try layer.writeText("primary\x1b[2;3HP", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 3);

    // Enter the alt screen: cleared, cursor homed, primary stashed.
    try layer.writeText("\x1b[?1049h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.on_alt, true);
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 0);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);

    try layer.writeText("ALT", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("A", layer.cell(0, 0).grapheme());

    // Back to primary: its content and cursor are exactly as they were.
    try layer.writeText("\x1b[?1049l", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.on_alt, false);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 3);
    try testz.expectEqualStr("p", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("P", layer.cell(1, 2).grapheme());
}

pub fn altScreenHasNoScrollbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 2, 8);
    defer layer.deinit();

    try layer.writeText("\x1b[?1049h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // Three lines on a 2-row alt screen: the first is discarded, not
    // pushed into history.
    try layer.writeText("one\ntwo\nthree", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.history_len, 0);
    try testz.expectEqualStr("t", layer.cell(0, 0).grapheme()); // "two"
    try testz.expectEqualStr("t", layer.cell(1, 0).grapheme()); // "three"
}

pub fn dectcemAndDecckmTrackModeStateTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();

    // DECTCEM (?25) -> cursor_visible.
    try testz.expectEqual(layer.vt.cursor_visible, true);
    try layer.writeText("\x1b[?25l", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.cursor_visible, false);
    try layer.writeText("\x1b[?25h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.cursor_visible, true);

    // DECCKM (?1) -> app_cursor_keys, read by the host to tell a
    // full-screen program owns the primary screen.
    try testz.expectEqual(layer.vt.app_cursor_keys, false);
    try layer.writeText("\x1b[?1h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.app_cursor_keys, true);
    try layer.writeText("\x1b[?1l", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.app_cursor_keys, false);
}

pub fn scrollRegionConfinesLineFeedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 5, 6);
    defer layer.deinit();

    // Rows: 0 "AA", 1 "BB", 2 "CC", 3 "DD", 4 "EE".
    try layer.writeText("AA\nBB\nCC\nDD\nEE", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // Region rows 2..4 (1-based 3;5), cursor homed inside it by DECSTBM.
    try layer.writeText("\x1b[3;5r", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.vt.scroll_top, 2);
    try testz.expectEqual(layer.vt.scroll_bot, 4);
    try testz.expectEqual(layer.cursor.row, 2);

    // Move to the bottom margin and line-feed: rows 2..4 scroll up, rows
    // 0..1 and the scrollback are untouched.
    try layer.writeText("\x1b[5;1H\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("A", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("B", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("D", layer.cell(2, 0).grapheme()); // was row 3
    try testz.expectEqualStr("E", layer.cell(3, 0).grapheme()); // was row 4
    try testz.expectEqual(layer.cell(4, 0).grapheme().len, 0); // blanked
    try testz.expectEqual(layer.history_len, 0);
}

pub fn scrollUpDownAndReverseIndexTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 4, 0);
    defer layer.deinit();

    try layer.writeText("11\n22\n33\n44", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // SU 1: everything moves up a row, bottom blanked.
    try layer.writeText("\x1b[S", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("2", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cell(3, 0).grapheme().len, 0);
    // SD 1: back down, top blanked.
    try layer.writeText("\x1b[T", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqualStr("2", layer.cell(1, 0).grapheme());
    // RI at the top margin scrolls down too.
    try layer.writeText("\x1b[H\x1bM", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqualStr("2", layer.cell(2, 0).grapheme());
}

pub fn moveContentShiftsBandInPlaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 5, 0);
    defer layer.deinit();

    try layer.writeText("11\n22\n33\n44\n55", glyphwire.default_style.fg, glyphwire.default_style.bg);
    const gen0 = layer.renderGeneration();

    // Whole grid up 2: rows climb, the bottom two blank.
    layer.moveContent(null, null, 2, .up);
    try testz.expectEqualStr("3", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("5", layer.cell(2, 0).grapheme());
    try testz.expectEqual(layer.cell(3, 0).grapheme().len, 0);
    try testz.expectEqual(layer.cell(4, 0).grapheme().len, 0);
    try testz.expectTrue(layer.renderGeneration() != gen0);

    // Back down 2: what's left slides back, the top two blank.
    layer.moveContent(null, null, 2, .down);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqual(layer.cell(1, 0).grapheme().len, 0);
    try testz.expectEqualStr("3", layer.cell(2, 0).grapheme());

    // A bounded band leaves the rows outside it untouched.
    var band = try glyphwire.Layer.init(alloc, 4, 5, 0);
    defer band.deinit();
    try band.writeText("aa\nbb\ncc\ndd\nee", glyphwire.default_style.fg, glyphwire.default_style.bg);
    band.moveContent(1, 3, 1, .up);
    try testz.expectEqualStr("a", band.cell(0, 0).grapheme()); // outside the band
    try testz.expectEqualStr("c", band.cell(1, 0).grapheme());
    try testz.expectEqual(band.cell(3, 0).grapheme().len, 0); // blanked at bot
    try testz.expectEqualStr("e", band.cell(4, 0).grapheme()); // outside the band

    // Out of range / zero count: no-op, no crash.
    band.moveContent(2, 99, 1, .up);
    band.moveContent(null, null, 0, .up);
    try testz.expectEqualStr("a", band.cell(0, 0).grapheme());
}

pub fn insertAndDeleteLinesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 4, 0);
    defer layer.deinit();

    try layer.writeText("aa\nbb\ncc\ndd", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // Cursor to row 1 (0-based), insert one line: bb/cc/dd shift down, a
    // blank appears at row 1, dd falls off the bottom.
    try layer.writeText("\x1b[2;1H\x1b[L", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cell(1, 0).grapheme().len, 0);
    try testz.expectEqualStr("b", layer.cell(2, 0).grapheme());
    try testz.expectEqualStr("c", layer.cell(3, 0).grapheme());

    // Delete that blank line again: bb/cc climb back, bottom blanks.
    try layer.writeText("\x1b[M", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("b", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("c", layer.cell(2, 0).grapheme());
    try testz.expectEqual(layer.cell(3, 0).grapheme().len, 0);
}

pub fn ichDchEchWireToCellPrimitivesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();

    try layer.writeText("abcdef\x1b[1;1H", glyphwire.default_style.fg, glyphwire.default_style.bg);
    // ICH 2 at col 0: "abcdef" -> "  abcdef" (clipped to width).
    try layer.writeText("\x1b[2@", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
    try testz.expectEqualStr("a", layer.cell(0, 2).grapheme());
    // DCH 2 at col 0: back to "abcdef".
    try layer.writeText("\x1b[2P", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    // ECH 3 at col 2: blanks 3 cells in place without shifting.
    try layer.writeText("\x1b[1;3H\x1b[3X", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("b", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cell(0, 2).grapheme().len, 0);
    try testz.expectEqual(layer.cell(0, 4).grapheme().len, 0);
    try testz.expectEqualStr("f", layer.cell(0, 5).grapheme());
}

pub fn decscDecrcSaveAndRestoreCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 4, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[2;4H\x1b7", glyphwire.default_style.fg, glyphwire.default_style.bg); // DECSC
    try layer.writeText("\x1b[4;9Hxx", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try layer.writeText("\x1b8", glyphwire.default_style.fg, glyphwire.default_style.bg); // DECRC
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 3);

    // `CSI u` restores the same save slot.
    try layer.writeText("\x1b[1;1H\x1b[u", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.cursor.col, 3);
}

pub fn absoluteCursorMovesClampAndNeverScrollTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 6);
    defer layer.deinit();

    try layer.writeText("r0\nr1\nr2\nr3", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.history_len, 0);

    // A full-screen program parking on (and past) its last row -- e.g.
    // `less`'s status line -- must clamp, not push the layer into
    // scrollback a row at a time.
    try layer.writeText("\x1b[99;1H", glyphwire.default_style.fg, glyphwire.default_style.bg); // CUP past the bottom
    try layer.writeText("\x1b[50B", glyphwire.default_style.fg, glyphwire.default_style.bg); // CUD past the bottom
    try layer.writeText("\x1b[40d", glyphwire.default_style.fg, glyphwire.default_style.bg); // VPA past the bottom
    try testz.expectEqual(layer.cursor.row, 3);
    try testz.expectEqual(layer.history_len, 0); // nothing scrolled
    try testz.expectEqualStr("r", layer.cell(0, 0).grapheme()); // row 0 still "r0"
}

pub fn decstrSoftResetRestoresRegionAndCursorVisibleWithoutMovingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 6, 0);
    defer layer.deinit();

    // A pager-ish state: scroll region set, cursor hidden, cursor parked
    // mid-screen, a cursor saved.
    try layer.writeText("\x1b[2;5r\x1b[?25l\x1b[4;3H\x1b7", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.regionActive(), true);
    try testz.expectEqual(layer.vt.cursor_visible, false);

    // `CSI ! p` (DECSTR): region back to full, caret shown, saved cursor
    // dropped -- but the cursor itself does NOT move and the screen isn't
    // cleared. This is what glyphwire-shell sends after a pty child exits.
    try layer.writeText("\x1b[!p", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.regionActive(), false);
    try testz.expectEqual(layer.vt.cursor_visible, true);
    try testz.expectEqual(layer.vt.saved_cursor, null);
    // Cursor stayed where `\x1b[4;3H` put it (row 3, col 2).
    try testz.expectEqual(layer.cursor.row, 3);
    try testz.expectEqual(layer.cursor.col, 2);
}

pub fn terminalQueryRepliesAreQueuedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 10, 0);
    defer layer.deinit();

    // CPR: reports the 1-based cursor position after the "hi".
    try layer.writeText("\x1b[3;5Hhi\x1b[6n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\x1b[3;7R", layer.takeReply().?);
    try testz.expectEqual(layer.takeReply(), null); // drained

    // Primary DA.
    try layer.writeText("\x1b[c", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\x1b[?1;2c", layer.takeReply().?);

    // DECRQM for DECTCEM: 2 (reset) after hiding the cursor, 1 (set) after.
    try layer.writeText("\x1b[?25l\x1b[?25$p", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\x1b[?25;2$y", layer.takeReply().?);
    try layer.writeText("\x1b[?25h\x1b[?25$p", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("\x1b[?25;1$y", layer.takeReply().?);
}

pub fn writeTextNewlineScrollsAtBottomRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 2);
    defer layer.deinit();

    // Cursor starts on the last row; "\n" there scrolls immediately, the
    // same one-row advance `resolveRow` gives explicit cursor moves.
    try layer.writeText("top\nbottom\nthird", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("b", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("t", layer.cell(1, 0).grapheme());
    try testz.expectEqual(layer.cursor.row, 1);
    try testz.expectEqual(layer.history_len, 1);
    try testz.expectEqualStr("t", layer.scrollbackRow(0).?[0].grapheme());
}

// --- B2 screen model: BCE, wrap, pending wrap, ED 3, zero-width, REP,
//     tab stops, IRM, DECAWM, DECSC pen, kitty keyboard query ---------------

const vt_fg = glyphwire.default_style.fg;
const vt_bg = glyphwire.default_style.bg;

/// BCE: an erase paints with the pen's background, not the transparent
/// default -- what nvim relies on to fill a colorscheme's background.
pub fn eraseUsesPenBackgroundTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 4, 0);
    defer layer.deinit();
    // The pen has to outlive one `writeText`, as it does for a pty child.
    layer.setProperty(.{ .pty_mode = true });

    try layer.writeText("\x1b[44mX\x1b[K", vt_fg, vt_bg);
    const blue = layer.cell(0, 0).style.bg;
    try testz.expectTrue(std.meta.eql(layer.cell(0, 5).style.bg, blue));

    // ECH and IL take it too.
    try layer.writeText("\x1b[2;3H\x1b[2X\x1b[3;1H\x1b[L", vt_fg, vt_bg);
    try testz.expectTrue(std.meta.eql(layer.cell(1, 3).style.bg, blue));
    try testz.expectTrue(std.meta.eql(layer.cell(2, 7).style.bg, blue));

    // With the pen reset, an erase is transparent again.
    try layer.writeText("\x1b[0m\x1b[4;1H\x1b[2K", vt_fg, vt_bg);
    try testz.expectTrue(std.meta.eql(layer.cell(3, 0).style.bg, glyphwire.default_style.bg));
}

/// Autowrap at the alt screen's last row scrolls it, rather than
/// overwriting that row in place.
pub fn wrapOnAltScreenBottomRowScrollsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[?1049habcdEFGHij", vt_fg, vt_bg);
    try testz.expectEqualStr("E", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("i", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("j", layer.cell(1, 1).grapheme());
}

/// A line feed below the scroll region moves the cursor down without
/// scrolling the region; reverse index above it moves up.
pub fn lineFeedOutsideRegionDoesNotScrollTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 5, 0);
    defer layer.deinit();

    try layer.writeText("A\nB\nC\nD\nE", vt_fg, vt_bg);
    try layer.writeText("\x1b[2;3r\x1b[4;1H\n", vt_fg, vt_bg);
    try testz.expectEqual(layer.cursor.row, 4);
    try testz.expectEqualStr("B", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("C", layer.cell(2, 0).grapheme());

    try layer.writeText("\x1b[1;1H\x1bM", vt_fg, vt_bg);
    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqualStr("A", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("B", layer.cell(1, 0).grapheme());
}

/// After the last column is written the cursor is in the pending-wrap
/// position; reports, backspace and erases treat it as the last column.
pub fn pendingWrapActsOnLastColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 5, 3, 0);
    defer layer.deinit();

    try layer.writeText("abcde\x1b[6n", vt_fg, vt_bg);
    try testz.expectEqualStr("\x1b[1;5R", layer.takeReply().?);

    try layer.writeText("\x08X", vt_fg, vt_bg);
    try testz.expectEqualStr("X", layer.cell(0, 3).grapheme());

    try layer.writeText("\x1b[2;1Hvwxyz\x1b[K", vt_fg, vt_bg);
    try testz.expectEqual(layer.cell(1, 4).grapheme().len, 0);
    try testz.expectEqualStr("y", layer.cell(1, 3).grapheme());

    // A relative move ends the pending wrap: CUB 1 from it lands on the
    // second-to-last column.
    try layer.writeText("\x1b[3;1Hlmnop\x1b[DQ", vt_fg, vt_bg);
    try testz.expectEqualStr("Q", layer.cell(2, 3).grapheme());
}

/// `ED 3` drops the scrollback and leaves the screen alone.
pub fn eraseDisplay3ClearsScrollbackOnlyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 4);
    defer layer.deinit();

    try layer.writeText("a\nb\nc\nd", vt_fg, vt_bg);
    try testz.expectEqual(layer.history_len, 2);
    try layer.writeText("\x1b[3J", vt_fg, vt_bg);
    try testz.expectEqual(layer.history_len, 0);
    try testz.expectEqualStr("c", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("d", layer.cell(1, 0).grapheme());
}

/// On a pty layer a zero-width codepoint joins the character before it
/// (the program's wcwidth gave it no column); elsewhere it still takes
/// a cell, matching `codepointWidth`.
pub fn zeroWidthJoinsPreviousCellOnPtyLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    try layer.writeText("e\u{301}x", vt_fg, vt_bg);
    try testz.expectEqualStr("e\u{301}", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("x", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cursor.col, 2);

    // Onto the lead of a wide pair, past its spacer.
    try layer.writeText("\r\n\u{4E16}\u{FE0F}a", vt_fg, vt_bg);
    try testz.expectEqualStr("\u{4E16}\u{FE0F}", layer.cell(1, 0).grapheme());
    try testz.expectEqualStr("a", layer.cell(1, 2).grapheme());

    var plain = try glyphwire.Layer.init(alloc, 10, 1, 0);
    defer plain.deinit();
    try plain.writeText("e\u{301}x", vt_fg, vt_bg);
    try testz.expectEqualStr("x", plain.cell(0, 2).grapheme());

    try testz.expectTrue(glyphwire.isZeroWidth(0x200D)); // ZWJ
    try testz.expectFalse(glyphwire.isZeroWidth('a'));
    try testz.expectFalse(glyphwire.isZeroWidth(0xAD)); // soft hyphen
}

/// A bare LF on a pty layer keeps the column -- a raw-mode program's
/// "cursor down"; an ordinary layer still reads it as a newline.
pub fn ptyLineFeedKeepsColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    layer.setProperty(.{ .pty_mode = true });

    try layer.writeText("ab\ncd", vt_fg, vt_bg);
    try testz.expectEqualStr("c", layer.cell(1, 2).grapheme());
    try layer.writeText("\r\nef", vt_fg, vt_bg);
    try testz.expectEqualStr("e", layer.cell(2, 0).grapheme());
}

pub fn cursorLineAndColumnFinalsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 6, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[2;5H\x1b[2E", vt_fg, vt_bg); // CNL
    try testz.expectEqual(layer.cursor.row, 3);
    try testz.expectEqual(layer.cursor.col, 0);
    try layer.writeText("\x1b[4G\x1b[F", vt_fg, vt_bg); // CPL
    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 0);
    try layer.writeText("\x1b[7`", vt_fg, vt_bg); // HPA
    try testz.expectEqual(layer.cursor.col, 6);
    try layer.writeText("\x1b[2a\x1b[2e", vt_fg, vt_bg); // HPR, VPR
    try testz.expectEqual(layer.cursor.col, 8);
    try testz.expectEqual(layer.cursor.row, 4);
}

/// REP repeats the last printed character, line-drawing glyphs included
/// (how ncurses draws a border run).
pub fn repRepeatsLastGlyphTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();

    try layer.writeText("x\x1b[3b", vt_fg, vt_bg);
    try testz.expectEqualStr("x", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.col, 4);

    try layer.writeText("\r\n\x1b(0q\x1b[2b", vt_fg, vt_bg);
    try testz.expectEqualStr("\u{2500}", layer.cell(1, 2).grapheme());
    try testz.expectEqual(layer.cursor.col, 3);
}

pub fn tabStopsSetClearAndBackTabTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    try layer.writeText("\tX", vt_fg, vt_bg);
    try testz.expectEqualStr("X", layer.cell(0, 8).grapheme());
    try layer.writeText("\x1b[1;11H\x1b[Z", vt_fg, vt_bg); // CBT
    try testz.expectEqual(layer.cursor.col, 8);

    // Clear every stop, set one at column 3, tab to it.
    try layer.writeText("\x1b[3g\x1b[2;4H\x1bH\r\tY", vt_fg, vt_bg);
    try testz.expectEqualStr("Y", layer.cell(1, 3).grapheme());
    // No stop past it: a tab runs to the last column.
    try layer.writeText("\t", vt_fg, vt_bg);
    try testz.expectEqual(layer.cursor.col, 19);
}

pub fn insertModeShiftsRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 1, 0);
    defer layer.deinit();

    try layer.writeText("abc\r\x1b[4hX\x1b[4lY", vt_fg, vt_bg);
    try testz.expectEqualStr("X", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("Y", layer.cell(0, 1).grapheme()); // replaced "a"
    try testz.expectEqualStr("b", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("c", layer.cell(0, 3).grapheme());
}

pub fn autowrapOffOverwritesLastColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 2, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[?7labcdef", vt_fg, vt_bg);
    try testz.expectEqualStr("c", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("f", layer.cell(0, 3).grapheme());
    try testz.expectEqual(layer.cursor.row, 0);
    try layer.writeText("\x1b[?7$p", vt_fg, vt_bg);
    try testz.expectEqualStr("\x1b[?7;2$y", layer.takeReply().?);
}

/// DECSC saves the pen with the cursor; DECRC brings both back.
pub fn decscSavesPenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 1, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[31mR\x1b7\x1b[0m\x1b[5Gn\x1b8S", vt_fg, vt_bg);
    try testz.expectEqualStr("S", layer.cell(0, 1).grapheme());
    try testz.expectTrue(std.meta.eql(layer.cell(0, 1).style.fg, layer.cell(0, 0).style.fg));
    try testz.expectFalse(std.meta.eql(layer.cell(0, 4).style.fg, layer.cell(0, 0).style.fg));
}

/// `CSI ? u` answers with the kitty flags in effect, masked to what
/// glyphwire supports; `CSI < u` pops and is not a cursor restore.
pub fn kittyKeyboardQueryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();

    try layer.writeText("\x1b[?u", vt_fg, vt_bg);
    try testz.expectEqualStr("\x1b[?0u", layer.takeReply().?);
    try layer.writeText("\x1b[>31u\x1b[?u", vt_fg, vt_bg);
    try testz.expectEqualStr("\x1b[?1u", layer.takeReply().?);

    try layer.writeText("\x1b7\x1b[3;4H\x1b[<u", vt_fg, vt_bg);
    try testz.expectEqual(layer.cursor.row, 2);
    try testz.expectEqual(layer.cursor.col, 3);
    try layer.writeText("\x1b[?u", vt_fg, vt_bg);
    try testz.expectEqualStr("\x1b[?0u", layer.takeReply().?);
}

// --- East Asian wide characters -----------------------------------------

pub fn codepointWidthClassifiesWideAndNarrowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    try testz.expectEqual(glyphwire.codepointWidth('A'), @as(u2, 1));
    try testz.expectEqual(glyphwire.codepointWidth(' '), @as(u2, 1));
    try testz.expectEqual(glyphwire.codepointWidth(0x3042), @as(u2, 2)); // HIRAGANA A
    try testz.expectEqual(glyphwire.codepointWidth(0x4E16), @as(u2, 2)); // CJK 世
    try testz.expectEqual(glyphwire.codepointWidth(0x30AB), @as(u2, 2)); // KATAKANA KA
    try testz.expectEqual(glyphwire.codepointWidth(0xAC00), @as(u2, 2)); // Hangul GA
    // Ambiguous width is treated as narrow.
    try testz.expectEqual(glyphwire.codepointWidth(0x041F), @as(u2, 1)); // CYRILLIC PE
    try testz.expectEqual(glyphwire.codepointWidth(0x0393), @as(u2, 1)); // GREEK GAMMA
}

pub fn writeTextWideCharTakesTwoCellsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    // "あい" -- two wide characters.
    try layer.writeText("\u{3042}\u{3044}", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("\u{3042}", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cell(0, 0).wide, glyphwire.CellWidth.wide_lead);
    try testz.expectEqual(layer.cell(0, 1).grapheme().len, @as(usize, 0));
    try testz.expectEqual(layer.cell(0, 1).wide, glyphwire.CellWidth.wide_spacer);
    try testz.expectEqualStr("\u{3044}", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cell(0, 2).wide, glyphwire.CellWidth.wide_lead);
    try testz.expectEqual(layer.cell(0, 3).wide, glyphwire.CellWidth.wide_spacer);

    try testz.expectEqual(layer.cursor.col, @as(usize, 4));
}

pub fn writeTextTaggedScaledSetsCellTextScaleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    try layer.writeTextTaggedScaled("A", glyphwire.default_style.fg, glyphwire.default_style.bg, null, .x2);
    try testz.expectEqual(layer.cell(0, 0).text_scale, glyphwire.TextScale.x2);

    // Plain writeText (via writeTextTagged's .x1 default) leaves later
    // cells at the default scale -- scale doesn't leak across calls.
    try layer.writeText("B", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 1).text_scale, glyphwire.TextScale.x1);
}

/// A 3x glyph advances three cells, the two after it blank but carrying
/// the run's metadata so a click anywhere under the glyph hit-tests.
pub fn writeTextScaledX3AdvancesThreeCellsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    try layer.writeTextTaggedScaled("AB", glyphwire.default_style.fg, glyphwire.default_style.bg, @enumFromInt(7), .x3);
    try testz.expectEqual(layer.cursor.col, @as(usize, 6));
    try testz.expectEqual(layer.cell(0, 0).text_scale, glyphwire.TextScale.x3);
    try testz.expectEqualStr(" ", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cell(0, 2).metadata_id, @as(?glyphwire.MetadataHandle, @enumFromInt(7)));
    try testz.expectEqualStr("B", layer.cell(0, 3).grapheme());
}

pub fn writeTextWideCharWrapsWhenItWontFitTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 2, 2, 0);
    defer layer.deinit();

    // 'a' fills column 0; the wide "あ" needs two cells, can't fit column 1
    // alone, so it wraps to the next row.
    try layer.writeText("a\u{3042}", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("\u{3042}", layer.cell(1, 0).grapheme());
    try testz.expectEqual(layer.cell(1, 0).wide, glyphwire.CellWidth.wide_lead);
    try testz.expectEqual(layer.cell(1, 1).wide, glyphwire.CellWidth.wide_spacer);
    try testz.expectEqual(layer.cursor.row, @as(usize, 1));
    try testz.expectEqual(layer.cursor.col, @as(usize, 2));
}

pub fn writeTextOverwritingHalfAWideCharBlanksItsPartnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 80, 24, 0);
    defer layer.deinit();

    try layer.writeText("\u{3042}\u{3044}", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Overwrite the spacer half of the first wide char with a narrow 'x'.
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 1 } });
    try layer.writeText("x", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // The lead it belonged to is now a blank narrow cell, no orphan glyph.
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, @as(usize, 0));
    try testz.expectEqual(layer.cell(0, 0).wide, glyphwire.CellWidth.narrow);
    try testz.expectEqualStr("x", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cell(0, 1).wide, glyphwire.CellWidth.narrow);
    // The second wide char is untouched.
    try testz.expectEqualStr("\u{3044}", layer.cell(0, 2).grapheme());
    try testz.expectEqual(layer.cell(0, 2).wide, glyphwire.CellWidth.wide_lead);
}

// ─── bundled icon naming ────────────────────────────────────────────────

/// `core.iconName` derives an icon's catalog name from its path under
/// `assets/icons/`: the path minus a trailing `.png` (case-insensitive),
/// or null for anything that isn't a `.png`. `glyphwire-host` walks the
/// tree at startup and registers every `.png` under this name -- there's
/// no hand-maintained manifest.
pub fn iconNameDerivesFromPathTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;

    try testz.expectEqualStr("oxygen/folder", glyphwire.iconName("oxygen/folder.png").?);
    try testz.expectEqualStr("box/tl", glyphwire.iconName("box/tl.png").?);
    try testz.expectEqualStr("dialog/fill", glyphwire.iconName("dialog/fill.png").?);
    try testz.expectEqualStr("notify/info", glyphwire.iconName("notify/info.png").?);
    try testz.expectEqualStr("status/error", glyphwire.iconName("status/error.png").?);
    try testz.expectEqualStr("distro/arch", glyphwire.iconName("distro/arch.png").?);
    // A bare filename with no subdirectory is still a valid name.
    try testz.expectEqualStr("plain", glyphwire.iconName("plain.png").?);
    // Extension match is case-insensitive.
    try testz.expectEqualStr("oxygen/folder", glyphwire.iconName("oxygen/folder.PNG").?);

    // Non-`.png` files in the tree (READMEs, licenses) are skipped.
    try testz.expectTrue(glyphwire.iconName("oxygen/README.txt") == null);
    try testz.expectTrue(glyphwire.iconName("oxygen/OXYGEN-LICENSE.txt") == null);
    try testz.expectTrue(glyphwire.iconName("no-extension") == null);
    try testz.expectTrue(glyphwire.iconName("trailingdotpng") == null);
}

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

// ── Layer.render_gen (host static-batch invalidation) ────────────────
//
// `renderGeneration()` must move on *any* change that alters what the
// renderer composites -- a superset of `revision` (which is cell content
// only). glyphwire-host caches a quad batch per layer and rebuilds only
// when this counter has moved (see host/render.zig).

pub fn renderGenBumpsOnContentWriteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 4);
    defer layer.deinit();

    const g0 = layer.renderGeneration();
    try layer.writeText("hi", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(layer.renderGeneration() != g0);

    const g1 = layer.renderGeneration();
    layer.clear(0, 0, 1, 2);
    try testz.expectTrue(layer.renderGeneration() != g1);
}

pub fn renderGenBumpsOnViewAndResizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 6, 2, 8);
    defer layer.deinit();
    // Build some history so `scrollView` has room to move.
    try layer.writeText("abcdefghijklmnop", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const g0 = layer.renderGeneration();
    _ = layer.scrollView(2, null);
    try testz.expectTrue(layer.renderGeneration() != g0);

    const g1 = layer.renderGeneration();
    try layer.resize(10, 3);
    try testz.expectTrue(layer.renderGeneration() != g1);
}

pub fn renderGenBumpsOnCursorPropertyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 0);
    defer layer.deinit();

    const g0 = layer.renderGeneration();
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 3 } });
    try testz.expectTrue(layer.renderGeneration() != g0);
}

pub fn renderGenBumpsOnSelectionAndHighlightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 0);
    defer layer.deinit();

    const g0 = layer.renderGeneration();
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 4 });
    try testz.expectTrue(layer.renderGeneration() != g0);

    const g1 = layer.renderGeneration();
    layer.sel.updateActive(.{ .above = 0, .col = 6 });
    try testz.expectTrue(layer.renderGeneration() != g1);

    const g2 = layer.renderGeneration();
    layer.sel.clear();
    try testz.expectTrue(layer.renderGeneration() != g2);

    const g3 = layer.renderGeneration();
    try layer.sel.setHighlights(&.{ @enumFromInt(1), @enumFromInt(2) });
    try testz.expectTrue(layer.renderGeneration() != g3);

    const g4 = layer.renderGeneration();
    try layer.sel.toggleHighlight(@enumFromInt(1));
    try testz.expectTrue(layer.renderGeneration() != g4);

    const g5 = layer.renderGeneration();
    layer.sel.clearHighlights();
    try testz.expectTrue(layer.renderGeneration() != g5);
}

pub fn renderGenStableAcrossPureReadsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 8, 3, 4);
    defer layer.deinit();
    try layer.writeText("abcdefgh", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const g0 = layer.renderGeneration();
    _ = layer.viewRow(0, 0);
    _ = layer.getProperty(.revision);
    _ = layer.getProperty(.cursor);
    _ = layer.capacity();
    _ = layer.renderGeneration();
    _ = layer.sel.colRange(0);
    // A no-op `sel.updateActive` (nothing selected) must not bump.
    layer.sel.updateActive(.{ .above = 0, .col = 2 });
    try testz.expectEqual(layer.renderGeneration(), g0);
}

// ─── Layer geometry, visibility and stacking ────────────────────────────

pub fn setLayerSizeResizesAndTakesOverLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    // Created with no explicit size, so it was tracking the context...
    const pane = try ctx.createLayer(null, null, 0);
    try testz.expectTrue(ctx.layerPtr(pane).?.tracks_context_size);

    // ...until the client sets its own size, which is the client saying
    // it owns the layout from here on.
    try ctx.setLayerProperty(pane, .{ .size = .{ .cols = 12, .rows = 20 } });
    try testz.expectEqual(ctx.layerPtr(pane).?.width, 12);
    try testz.expectFalse(ctx.layerPtr(pane).?.tracks_context_size);

    try ctx.resize(60, 30);
    try testz.expectEqual(ctx.layerPtr(pane).?.width, 12);
    try testz.expectEqual(ctx.layerPtr(pane).?.height, 20);
}

pub fn setLayerSizeClampsDegenerateDimensionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const pane = try ctx.createLayer(10, 10, 0);

    try ctx.setLayerProperty(pane, .{ .size = .{ .cols = 0, .rows = 0 } });
    try testz.expectEqual(ctx.layerPtr(pane).?.width, 1);
    try testz.expectEqual(ctx.layerPtr(pane).?.height, 1);
}

pub fn rootRefusesSizeAndVisibilityWritesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    // The host owns the window size, and a hidden root would blank the
    // session with no wire path back.
    try testz.expectError(ctx.setLayerProperty(null, .{ .size = .{ .cols = 5, .rows = 5 } }), error.ReadOnlyProperty);
    try testz.expectError(ctx.setLayerProperty(null, .{ .visibility = false }), error.ReadOnlyProperty);
    try testz.expectEqual(ctx.root.width, 40);
    try testz.expectTrue(ctx.root.visible);
}

pub fn layerVisibilityTogglesWithoutLosingContentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const tree = try ctx.createLayer(20, 20, 0);

    const layer = ctx.layerPtr(tree).?;
    try layer.writeText("src/", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try ctx.setLayerProperty(tree, .{ .visibility = false });
    try testz.expectFalse((try ctx.getLayerProperty(tree, .visibility)).visibility);
    // Hiding is a compositing decision, not a destruction: the cells stay.
    try testz.expectEqualStr(ctx.layerPtr(tree).?.cell(0, 0).grapheme(), "s");

    try ctx.setLayerProperty(tree, .{ .visibility = true });
    try testz.expectTrue((try ctx.getLayerProperty(tree, .visibility)).visibility);
}

pub fn cellPositionResolvesAgainstCellMetricsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    ctx.setCellMetrics(10, 20);

    const pane = try ctx.createLayer(20, 20, 0);
    try ctx.setLayerProperty(pane, .{ .cell_position = .{ .row = 2, .col = 3 } });
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.x, 30.0);
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.y, 40.0);

    // A font-size change re-derives it, so the layer keeps its column
    // instead of drifting off the grid.
    ctx.setCellMetrics(14, 28);
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.x, 42.0);
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.y, 56.0);

    const cell = (try ctx.getLayerProperty(pane, .cell_position)).cell_position;
    try testz.expectEqual(cell.row, 2);
    try testz.expectEqual(cell.col, 3);
}

pub fn pixelPositionUnsticksCellPlacementTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    ctx.setCellMetrics(10, 20);

    const pane = try ctx.createLayer(20, 20, 0);
    try ctx.setLayerProperty(pane, .{ .cell_position = .{ .row = 1, .col = 1 } });
    try ctx.setLayerProperty(pane, .{ .position = .{ .x = 7, .y = 9 } });

    ctx.setCellMetrics(20, 40);
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.x, 7.0);

    // A pixel-placed layer still answers `cell_position`, with the cell
    // its corner lands in.
    const cell = (try ctx.getLayerProperty(pane, .cell_position)).cell_position;
    try testz.expectEqual(cell.row, 0);
    try testz.expectEqual(cell.col, 0);
}

pub fn raiseAndLowerLayerRestackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    const a = try ctx.createLayer(4, 4, 0);
    const b = try ctx.createLayer(4, 4, 0);
    const c = try ctx.createLayer(4, 4, 0);
    try testz.expectEqual(ctx.layer_order.items[0], a);
    try testz.expectEqual(ctx.layer_order.items[2], c);

    // To the top, then to the bottom.
    try ctx.raiseLayer(a, null);
    try testz.expectEqual(ctx.layer_order.items[2], a);
    try ctx.lowerLayer(a, null);
    try testz.expectEqual(ctx.layer_order.items[0], a);

    // Directly above a named layer.
    try ctx.raiseLayer(a, b);
    try testz.expectEqual(ctx.layer_order.items[0], b);
    try testz.expectEqual(ctx.layer_order.items[1], a);
    try testz.expectEqual(ctx.layer_order.items[2], c);

    // Below a named layer.
    try ctx.lowerLayer(c, b);
    try testz.expectEqual(ctx.layer_order.items[0], c);
}

pub fn restackingRejectsUnknownHandlesIntactTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const a = try ctx.createLayer(4, 4, 0);
    const b = try ctx.createLayer(4, 4, 0);

    // The root is never in the stacking order, so it's unknown here.
    try testz.expectError(ctx.raiseLayer(glyphwire.root_layer_handle, null), error.UnknownLayer);
    try testz.expectError(ctx.raiseLayer(a, @enumFromInt(999)), error.UnknownLayer);

    // A rejected restack leaves the order exactly as it was.
    try testz.expectEqual(ctx.layer_order.items.len, 2);
    try testz.expectEqual(ctx.layer_order.items[0], a);
    try testz.expectEqual(ctx.layer_order.items[1], b);

    // Raising a layer above itself is a no-op, not an error.
    try ctx.raiseLayer(a, a);
    try testz.expectEqual(ctx.layer_order.items[0], a);
}

// ─── Layer viewport and scroll offset ───────────────────────────────────

pub fn viewportDefaultsToTheWholeContentGridTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 10, 0);
    defer layer.deinit();

    // Every layer that predates viewports behaves as one covering all of
    // its content: nothing to scroll, no offset.
    try testz.expectEqual(layer.viewportCols(), 40);
    try testz.expectEqual(layer.viewportRows(), 10);
    try testz.expectFalse(layer.scrollsAnywhere());
    try testz.expectEqual(layer.maxScroll().row, 0);
    try testz.expectEqual(layer.maxScroll().col, 0);
}

pub fn viewportClampsToTheContentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 40, 10, 0);
    defer layer.deinit();

    // A viewport bigger than the content is pointless, so it's clamped --
    // there's no scrolling into blank space.
    layer.setProperty(.{ .viewport = .{ .cols = 100, .rows = 100 } });
    try testz.expectEqual(layer.viewportCols(), 40);
    try testz.expectEqual(layer.viewportRows(), 10);
    try testz.expectFalse(layer.scrollsAnywhere());
}

pub fn viewportSmallerThanContentScrollsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // A file tree: 90 columns of names, 500 entries, shown 30x40 at a time.
    var layer = try glyphwire.Layer.init(alloc, 90, 500, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 30, .rows = 40 } });

    try testz.expectTrue(layer.scrollsAnywhere());
    try testz.expectEqual(layer.maxScroll().row, 460);
    try testz.expectEqual(layer.maxScroll().col, 60);
}

pub fn scrollOffsetClampsToMaxTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 90, 500, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 30, .rows = 40 } });

    const landed = layer.setScrollOffset(.{ .row = 9999, .col = 9999 });
    try testz.expectEqual(landed.row, 460);
    try testz.expectEqual(landed.col, 60);
    try testz.expectEqual(layer.scroll_off.row, 460);
}

pub fn scrollOffsetBySaturatesAtBothEndsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 100, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 20, .rows = 10 } });

    _ = layer.scrollOffsetBy(5, 0);
    try testz.expectEqual(layer.scroll_off.row, 5);
    // Past the top is 0, not a wrap into a huge usize.
    _ = layer.scrollOffsetBy(-50, 0);
    try testz.expectEqual(layer.scroll_off.row, 0);
    _ = layer.scrollOffsetBy(1000, 0);
    try testz.expectEqual(layer.scroll_off.row, 90);
}

pub fn shrinkingContentReclampsScrollTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 100, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 20, .rows = 10 } });
    _ = layer.setScrollOffset(.{ .row = 90 });

    // The content shrank under the viewport; the offset can't stay past
    // the end of it.
    try layer.resize(20, 30);
    try testz.expectEqual(layer.scroll_off.row, 20);

    // Same when the viewport grows instead.
    layer.setProperty(.{ .viewport = .{ .cols = 20, .rows = 25 } });
    try testz.expectEqual(layer.scroll_off.row, 5);
}

pub fn viewportOverABiggerGridScrollsTheRealOffsetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // The host scroll model (the default `scroll_mode`), and the one a
    // client wants when the whole of its content genuinely is in the
    // layer's grid: a viewport smaller than the real grid. Here the host
    // does the scrolling -- `scroll_off` moves and the renderer draws a
    // different window of the same cells.
    var layer = try glyphwire.Layer.init(alloc, 40, 100, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 40, .rows = 25 } });

    try testz.expectTrue(layer.scrollsAnywhere());
    try testz.expectEqual(layer.maxScroll().row, 75);

    const landed = layer.setScrollOffset(.{ .row = 30, .col = 0 });
    try testz.expectEqual(landed.row, 30);
    // The real offset moved -- this is the field the renderer reads.
    try testz.expectEqual(layer.scroll_off.row, 30);
    try testz.expectEqual(layer.content_off.row, 0);
    try testz.expectEqual(layer.scrollbarState().row, 30);

    // And the getters can't tell the two models apart, which is why the
    // distinction has to be understood rather than probed: `scroll_offset`
    // reports whichever offset is live, and `content_extent` falls back to
    // the real grid when it isn't set.
    try testz.expectEqual(layer.getProperty(.scroll_offset).scroll_offset.row, 30);
    try testz.expectEqual(layer.getProperty(.content_extent).content_extent.rows, 100);

    // A `content_extent` can no longer flip this layer into the virtual
    // model by accident (how gw-read's pan first shipped: the scrollbar
    // slid and the picture sat still). In host mode it is ignored here,
    // and refused with `WrongScrollMode` on the wire path.
    layer.setProperty(.{ .content_extent = .{ .cols = 40, .rows = 1000 } });
    try testz.expectEqual(layer.maxScroll().row, 75);
    try testz.expectEqual(layer.scroll_off.row, 30);
}

pub fn contentExtentDrivesAVirtualScrollbarTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // A self-scrolling pane: the real grid is only the viewport size, but
    // it reports a much taller virtual content.
    var layer = try glyphwire.Layer.init(alloc, 30, 20, 0);
    defer layer.deinit();
    try testz.expectFalse(layer.scrollsAnywhere()); // grid == viewport

    layer.setProperty(.{ .scroll_mode = .client });
    layer.setProperty(.{ .content_extent = .{ .cols = 30, .rows = 1000 } });
    try testz.expectTrue(layer.scrollsAnywhere());
    try testz.expectEqual(layer.maxScroll().row, 980);

    // The offset moves the *virtual* position, not the real grid.
    const landed = layer.setScrollOffset(.{ .row = 5000, .col = 0 });
    try testz.expectEqual(landed.row, 980);
    try testz.expectEqual(layer.content_off.row, 980);
    try testz.expectEqual(layer.scroll_off.row, 0);
    try testz.expectEqual(layer.scrollbarState().row, 980);
    try testz.expectEqual(layer.getProperty(.scroll_offset).scroll_offset.row, 980);
    try testz.expectEqual(layer.getProperty(.content_extent).content_extent.rows, 1000);

    // Clearing it drops back to an ordinary pane and zeroes the virtual
    // offset.
    layer.setProperty(.{ .content_extent = .{ .cols = 0, .rows = 0 } });
    try testz.expectFalse(layer.scrollsAnywhere());
    try testz.expectEqual(layer.content_off.row, 0);
    try testz.expectEqual(layer.getProperty(.content_extent).content_extent.rows, 20);
}

pub fn scrollModeSwitchResetsBothOffsetsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 30, 100, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 30, .rows = 20 } });
    _ = layer.setScrollOffset(.{ .row = 40, .col = 0 });
    try testz.expectEqual(layer.scroll_off.row, 40);

    // Into client mode: the real offset goes back to the origin, so the
    // picture doesn't stay parked mid-grid under a virtual position.
    layer.setProperty(.{ .scroll_mode = .client });
    try testz.expectEqual(layer.scroll_off.row, 0);
    layer.setProperty(.{ .content_extent = .{ .cols = 30, .rows = 500 } });
    _ = layer.setScrollOffset(.{ .row = 200, .col = 0 });
    try testz.expectEqual(layer.content_off.row, 200);

    // And back: the extent and virtual offset are dropped with the mode.
    layer.setProperty(.{ .scroll_mode = .host });
    try testz.expectTrue(layer.content_extent == null);
    try testz.expectEqual(layer.content_off.row, 0);
    try testz.expectEqual(layer.maxScroll().row, 80);
}

pub fn contentExtentOnHostScrolledLayerIsWrongScrollModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    const h = try ctx.createLayer(40, 10, 0);

    try testz.expectError(
        ctx.setLayerProperty(h, .{ .content_extent = .{ .cols = 40, .rows = 500 } }),
        glyphwire.PropertyError.WrongScrollMode,
    );
    try ctx.setLayerProperty(h, .{ .scroll_mode = .client });
    try ctx.setLayerProperty(h, .{ .content_extent = .{ .cols = 40, .rows = 500 } });
    try testz.expectEqual(ctx.layerPtr(h).?.maxScroll().row, 490);
}

pub fn writeTextMaxColsClipsAtADisplayColumnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // "日本語" is 6 columns; a 5-column limit fits two wide characters and
    // half of the third, which must not be drawn half-way.
    layer.cursor = .{ .row = 0, .col = 2 };
    try layer.writeTextOpts("日本語abc", fg, glyphwire.default_style.bg, .{ .max_cols = 5 });
    try testz.expectEqualStr("日", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("本", layer.cell(0, 4).grapheme());
    try testz.expectEqualStr(" ", layer.cell(0, 6).grapheme());
    try testz.expectEqual(layer.cell(0, 7).grapheme().len, 0);
    try testz.expectEqual(layer.cursor.col, 7);
    // Clipping never wraps onto the next row.
    try testz.expectEqual(layer.cell(1, 0).grapheme().len, 0);
}

pub fn writeTextPadFillsTheClippedSpanTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const bar: glyphwire.Color = .{ .r = 40, .g = 40, .b = 90 };

    try layer.writeTextOpts("ok", glyphwire.default_style.fg, .{ .color = bar }, .{ .max_cols = 8, .pad = true });
    try testz.expectEqualStr("k", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cell(0, 7).style.bg.color.b, 90);
    try testz.expectEqual(layer.cell(0, 8).style.bg.color.a, 0);
    try testz.expectEqual(layer.cursor.col, 8);

    // A span past the layer's right edge clamps to it.
    layer.cursor = .{ .row = 1, .col = 15 };
    try layer.writeTextOpts("x", glyphwire.default_style.fg, .{ .color = bar }, .{ .max_cols = 50, .pad = true });
    try testz.expectEqual(layer.cell(1, 19).style.bg.color.b, 90);
    try testz.expectEqual(layer.cell(2, 0).style.bg.color.a, 0);
}

pub fn writeRunsStylesEachRunAndClipsTheWholeWriteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();
    const red: glyphwire.Color = .{ .r = 200, .g = 0, .b = 0 };
    const bar: glyphwire.Background = .{ .color = .{ .r = 1, .g = 2, .b = 3 } };

    try layer.writeRuns(&.{
        .{ .text = "ab", .fg = glyphwire.default_style.fg, .bg = bar },
        .{ .text = "cd", .fg = red, .bg = bar, .metadata_id = @enumFromInt(7) },
        .{ .text = "efgh", .fg = glyphwire.default_style.fg, .bg = bar },
    }, .{ .max_cols = 5, .pad = false });
    try testz.expectEqualStr("b", layer.cell(0, 1).grapheme());
    try testz.expectEqual(layer.cell(0, 2).style.fg.r, 200);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 3).metadata_id.?), 7);
    try testz.expectTrue(layer.cell(0, 1).metadata_id == null);
    // Clipped at five columns across all runs, not per run.
    try testz.expectEqualStr("e", layer.cell(0, 4).grapheme());
    try testz.expectEqual(layer.cell(0, 5).grapheme().len, 0);
    try testz.expectEqual(layer.cursor.col, 5);
}

pub fn writeRunsRejectsBadUtf8BeforeDrawingAnythingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;
    try testz.expectError(layer.writeRuns(&.{
        .{ .text = "ok", .fg = fg, .bg = null },
        .{ .text = "\xff", .fg = fg, .bg = null },
    }, .{}), error.InvalidUtf8);
    try testz.expectEqual(layer.cell(0, 0).grapheme().len, 0);
}

pub fn scaledTextAdvancesByItsScaledWidthTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const bg: glyphwire.Background = .{ .color = .{ .r = 9, .g = 9, .b = 9 } };

    // Two cells per column at 2x: "a" at 0, a filler at 1, "日" (two
    // columns) at 2 with its spacer at 3 and fillers at 4-5.
    try layer.writeRuns(&.{.{ .text = "a日", .fg = glyphwire.default_style.fg, .bg = bg, .metadata_id = @enumFromInt(3), .scale = .x2 }}, .{});
    try testz.expectEqualStr("a", layer.cell(0, 0).grapheme());
    try testz.expectTrue(layer.cell(0, 0).text_scale == .x2);
    try testz.expectEqual(layer.cell(0, 1).style.bg.color.r, 9);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 1).metadata_id.?), 3);
    try testz.expectTrue(layer.cell(0, 1).text_scale == .x1);
    try testz.expectEqualStr("日", layer.cell(0, 2).grapheme());
    try testz.expectEqual(@intFromEnum(layer.cell(0, 5).metadata_id.?), 3);
    try testz.expectEqual(layer.cursor.col, 6);

    // A scaled glyph that doesn't fit before the edge wraps whole.
    layer.cursor = .{ .row = 1, .col = 19 };
    try layer.writeRuns(&.{.{ .text = "b", .fg = glyphwire.default_style.fg, .bg = bg, .scale = .x1_5 }}, .{});
    try testz.expectEqualStr("b", layer.cell(2, 0).grapheme());
    try testz.expectEqual(layer.cursor.col, 2);

    // Under a clip, the part of a footprint that fits is blanked instead.
    layer.cursor = .{ .row = 0, .col = 10 };
    try layer.writeRuns(&.{.{ .text = "xy", .fg = glyphwire.default_style.fg, .bg = bg, .scale = .x2 }}, .{ .max_cols = 3 });
    try testz.expectEqualStr("x", layer.cell(0, 10).grapheme());
    try testz.expectEqualStr(" ", layer.cell(0, 12).grapheme());
    try testz.expectEqual(layer.cell(0, 13).grapheme().len, 0);
}

/// A scaled glyph draws down over the rows below its own, so its
/// background and `metadata_id` fill the same span there too -- only the
/// footprint's columns, and without moving the cursor off the glyph's row.
pub fn scaledTextFillsRowsBelowItsGlyphTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 5, 0);
    defer layer.deinit();
    const bg: glyphwire.Background = .{ .color = .{ .r = 9, .g = 9, .b = 9 } };

    layer.cursor = .{ .row = 1, .col = 0 };
    try layer.writeText("zzzz", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.cursor = .{ .row = 0, .col = 0 };
    try layer.writeRuns(&.{.{ .text = "a", .fg = glyphwire.default_style.fg, .bg = bg, .metadata_id = @enumFromInt(4), .scale = .x3 }}, .{});

    try testz.expectEqual(layer.cursor.row, 0);
    try testz.expectEqual(layer.cursor.col, 3);
    var r: usize = 1;
    while (r < 3) : (r += 1) {
        var c: usize = 0;
        while (c < 3) : (c += 1) {
            try testz.expectEqualStr(" ", layer.cell(r, c).grapheme());
            try testz.expectEqual(layer.cell(r, c).style.bg.color.r, 9);
            try testz.expectEqual(@intFromEnum(layer.cell(r, c).metadata_id.?), 4);
        }
    }
    // Outside the footprint: the column past it and the row past it.
    try testz.expectEqualStr("z", layer.cell(1, 3).grapheme());
    try testz.expectEqual(layer.cell(3, 0).grapheme().len, 0);
}

/// The rows below a scaled glyph clip at the layer's bottom edge rather
/// than scrolling it, and `transparent_bg` (a null `bg`) leaves the
/// background already under them.
pub fn scaledTextRowsBelowClipAndKeepTransparentBgTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 5);
    defer layer.deinit();

    layer.clearFill(0, 0, 2, 10, .{ .r = 5, .g = 5, .b = 5 });
    try layer.writeRuns(&.{.{ .text = "a", .fg = glyphwire.default_style.fg, .bg = null, .metadata_id = @enumFromInt(2), .scale = .x2 }}, .{});
    try testz.expectEqual(@intFromEnum(layer.cell(1, 1).metadata_id.?), 2);
    try testz.expectEqual(layer.cell(1, 1).style.bg.color.r, 5);

    // A 3x glyph on the last row: nothing below it to fill, no scroll.
    layer.cursor = .{ .row = 1, .col = 4 };
    try layer.writeRuns(&.{.{ .text = "b", .fg = glyphwire.default_style.fg, .bg = null, .scale = .x3 }}, .{});
    try testz.expectEqual(layer.history_len, 0);
    try testz.expectEqualStr("b", layer.cell(1, 4).grapheme());
    try testz.expectEqual(layer.cursor.row, 1);
}

pub fn clearFillPaintsAnOpaqueBackgroundTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Black is a real fill now: only alpha makes a background transparent.
    layer.clearFill(0, 1, 2, 3, .{ .r = 0, .g = 0, .b = 0 });
    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqual(layer.cell(0, 1).grapheme().len, 0);
    try testz.expectEqual(layer.cell(1, 3).style.bg.color.a, 255);
    try testz.expectEqual(layer.cell(0, 4).style.bg.color.a, 0);
    try testz.expectEqualStr("o", layer.cell(0, 4).grapheme());

    // Plain `clear` still leaves transparent cells.
    layer.clear(0, 0, 5, 10);
    try testz.expectEqual(layer.cell(1, 3).style.bg.color.a, 0);
}

/// `fillBg` is `clearFill` with the content left alone -- the primitive a
/// client moves a highlight with. Everything that isn't the background
/// has to survive it, or a list row would lose its name and its icon
/// every time the cursor passed over it.
pub fn fillBgRepaintsOnlyTheBackgroundTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 5, 0);
    defer layer.deinit();
    try layer.writeRuns(&.{.{
        .text = "hello",
        .fg = .{ .r = 7, .g = 8, .b = 9 },
        .bg = .{ .color = .{ .r = 1, .g = 1, .b = 1 } },
        .metadata_id = @enumFromInt(3),
    }}, .{ .selectable = false });
    layer.drawIconOver(@enumFromInt(1), 0, 0, .{});

    layer.fillBg(0, 0, 1, 5, .{ .r = 30, .g = 40, .b = 50 });
    try testz.expectEqual(layer.cell(0, 0).style.bg.color.g, 40);
    try testz.expectEqual(layer.cell(0, 4).style.bg.color.b, 50);
    // The content is untouched: grapheme, foreground, metadata id, the
    // `selectable` flag and the foreground icon.
    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("o", layer.cell(0, 4).grapheme());
    try testz.expectEqual(layer.cell(0, 2).style.fg.r, 7);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 2).metadata_id.?), 3);
    try testz.expectFalse(layer.cell(0, 2).selectable);
    try testz.expectEqual(@intFromEnum(layer.cell(0, 0).fg_icon.?.handle), 1);

    // Clamped and bounds-checked exactly like `clearFill`: a region past
    // an edge is trimmed, one wholly past it (or empty) is a no-op.
    layer.fillBg(4, 8, 3, 9, .{ .r = 60, .g = 60, .b = 60 });
    try testz.expectEqual(layer.cell(4, 9).style.bg.color.r, 60);
    const before = layer.revision;
    layer.fillBg(5, 0, 1, 1, .{ .r = 99, .g = 0, .b = 0 });
    layer.fillBg(0, 0, 0, 5, .{ .r = 99, .g = 0, .b = 0 });
    try testz.expectEqual(layer.revision, before);
}

pub fn sgrInverseOnTheDefaultBackgroundStaysVisibleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 10, 2, 0);
    defer layer.deinit();
    // The default background is transparent black; swapped into the
    // foreground by SGR 7 it must come out as opaque ink.
    try layer.writeText("\x1b[7mx", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).style.fg.a, 255);
}

pub fn underlineRunsMarkOnlyTheirOwnCellsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // The diagnostic shape: a curly, separately coloured underline on one
    // span of an otherwise plain row.
    try layer.writeRuns(&.{
        .{ .text = "let ", .fg = glyphwire.default_style.fg, .bg = glyphwire.default_style.bg },
        .{
            .text = "oops",
            .fg = glyphwire.default_style.fg,
            .bg = glyphwire.default_style.bg,
            .underline = .{ .style = .curly, .color = .{ .r = 255, .g = 0, .b = 0 } },
        },
        .{ .text = " = 1", .fg = glyphwire.default_style.fg, .bg = glyphwire.default_style.bg },
    }, .{});

    try testz.expectEqual(layer.cell(0, 3).style.underline.style, .none);
    try testz.expectEqual(layer.cell(0, 4).style.underline.style, .curly);
    try testz.expectEqual(layer.cell(0, 7).style.underline.style, .curly);
    try testz.expectEqual(layer.cell(0, 7).style.underline.color.?.r, 255);
    // The colour rides with the underline and not with the text.
    try testz.expectEqual(layer.cell(0, 7).style.fg.r, glyphwire.default_style.fg.r);
    try testz.expectEqual(layer.cell(0, 8).style.underline.style, .none);

    // A plain rewrite of the row takes the mark off again -- underline is
    // set by a write, never merged into what was there.
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 0 } });
    try layer.writeText("let oops = 1", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 4).style.underline.style, .none);
    try testz.expectEqual(layer.cell(0, 4).style.underline.color, null);
}

pub fn underlinePadAndWidePairsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // `pad`'s blanks are deliberately not underlined: a padded row would
    // otherwise draw its line out to the full width.
    try layer.writeTextOpts("ab", glyphwire.default_style.fg, glyphwire.default_style.bg, .{
        .max_cols = 6,
        .pad = true,
        .underline = .{ .style = .single },
    });
    try testz.expectEqual(layer.cell(0, 1).style.underline.style, .single);
    try testz.expectEqual(layer.cell(0, 2).style.underline.style, .none);

    // Both halves of a wide character carry it, so the line spans the
    // whole glyph rather than half of it.
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 0 } });
    try layer.writeTextOpts("日", glyphwire.default_style.fg, glyphwire.default_style.bg, .{
        .underline = .{ .style = .double },
    });
    try testz.expectEqual(layer.cell(1, 0).style.underline.style, .double);
    try testz.expectEqual(layer.cell(1, 1).style.underline.style, .double);
}

pub fn sgrUnderlineStylesAndColorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    var pen: glyphwire.SgrPen = .{};

    pen.applySgr("4");
    try testz.expectEqual(pen.underline.style, .single);
    // `4:3` is a curly underline...
    pen.applySgr("0");
    pen.applySgr("4:3");
    try testz.expectEqual(pen.underline.style, .curly);
    // ...while `4;3` is an underline followed by an italic, which stays
    // parsed-and-ignored. Collapsing the two separators would make every
    // `ESC [ 4;3 m` a squiggle.
    pen.applySgr("0");
    pen.applySgr("4;3");
    try testz.expectEqual(pen.underline.style, .single);

    pen.applySgr("21");
    try testz.expectEqual(pen.underline.style, .double);
    pen.applySgr("24");
    try testz.expectEqual(pen.underline.style, .none);

    // `58` takes the same colour grammar as `38`/`48`, in both spellings,
    // and `59` puts it back to "follow the fg".
    pen.applySgr("4;58;2;255;0;0");
    try testz.expectEqual(pen.underline.style, .single);
    try testz.expectEqual(pen.underline.color.?.r, 255);
    try testz.expectEqual(pen.underline.color.?.g, 0);
    pen.applySgr("58:5:196");
    try testz.expectEqual(pen.underline.color.?.r, 255);
    pen.applySgr("59");
    try testz.expectEqual(pen.underline.color, null);

    // A truecolor fg after an underline colour still lands on the fg --
    // the shared parameter walk keeps the three targets apart.
    pen.applySgr("0");
    pen.applySgr("58;2;10;20;30;38;2;40;50;60");
    try testz.expectEqual(pen.underline.color.?.r, 10);
    try testz.expectEqual(pen.fg.?.r, 40);
}

pub fn sgrUnderlineReachesTheCellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 2, 0);
    defer layer.deinit();

    // An escape in a mirrored program's output underlines text the call
    // itself left plain.
    try layer.writeText("a\x1b[4:3;58;2;9;9;9mb", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqual(layer.cell(0, 0).style.underline.style, .none);
    try testz.expectEqual(layer.cell(0, 1).style.underline.style, .curly);
    try testz.expectEqual(layer.cell(0, 1).style.underline.color.?.b, 9);

    // ...and the call's own underline survives text that never mentions
    // one, since the pen only wins where it has an opinion.
    layer.setProperty(.{ .cursor = .{ .row = 1, .col = 0 } });
    try layer.writeTextOpts("\x1b[31mx", glyphwire.default_style.fg, glyphwire.default_style.bg, .{
        .underline = .{ .style = .dotted },
    });
    try testz.expectEqual(layer.cell(1, 0).style.underline.style, .dotted);
}

pub fn scrollbarStateReportsDerivedMaximaTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 50, 200, 0);
    defer layer.deinit();
    layer.setProperty(.{ .viewport = .{ .cols = 20, .rows = 20 } });
    layer.setProperty(.{ .scrollbars = .{
        .vertical = true,
        .horizontal = false,
        .row = 0,
        .col = 0,
        .max_row = 0,
        .max_col = 0,
    } });
    _ = layer.setScrollOffset(.{ .row = 7, .col = 3 });

    const st = layer.scrollbarState();
    try testz.expectTrue(st.vertical);
    try testz.expectFalse(st.horizontal);
    try testz.expectEqual(st.row, 7);
    try testz.expectEqual(st.col, 3);
    // Derived, never taken from what the client sent.
    try testz.expectEqual(st.max_row, 180);
    try testz.expectEqual(st.max_col, 30);
}

/// A terminal-style layer -- viewport exactly its grid, output scrolling
/// off into the ring -- has no viewport slack, so its bar has to come
/// from the scrollback or it never appears at all. This is `gmux`'s panes
/// and `gw-shell --embed`'s panel.
pub fn scrollbarStateReportsTheRingWhenThereIsNoViewportSlackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 4, 100);
    defer layer.deinit();
    layer.setProperty(.{ .scrollbars = .{
        .vertical = true,
        .horizontal = false,
        .row = 0,
        .col = 0,
        .max_row = 0,
        .max_col = 0,
    } });

    // Nothing written yet: no history, so nothing to draw either.
    try testz.expectEqual(layer.scrollbarState().max_row, 0);

    // Output past the bottom of a four-row layer becomes history.
    for (0..14) |_| try layer.writeText("x\n", glyphwire.default_style.fg, glyphwire.default_style.bg);
    const history = layer.history_len;
    try testz.expectTrue(history > 0);

    // Live at the tail: the thumb is at the bottom of its travel.
    var st = layer.scrollbarState();
    try testz.expectTrue(st.vertical);
    try testz.expectEqual(st.max_row, history);
    try testz.expectEqual(st.row, history);

    // Scrolled all the way back: the top.
    _ = layer.scrollView(history, null);
    st = layer.scrollbarState();
    try testz.expectEqual(st.row, 0);

    // ...and partway back is partway along, in the same sense a viewport
    // offset uses, which is what lets the bar's drag arithmetic stay as
    // it was.
    _ = layer.scrollView(4, null);
    try testz.expectEqual(layer.scrollbarState().row, history - 4);
}

// ─── split_tree.SplitTree ───────────────────────────────────────────────
//
// The generic tree under both `Context`'s layer splits and `Session`'s
// pane splits, tested with a leaf type of its own.

const TestChild = struct {
    target: Target,
    size: glyphwire.split_tree.Size = .{ .weight = 1 },

    const Target = union(enum) { leaf: u8, split: TestSplit };
    const TestSplit = enum(u32) { _ };
};
const TestTree = glyphwire.split_tree.SplitTree(TestChild, .{ .max_depth = 4, .min_extent = 3 });

const PlacedLeaf = struct { leaf: u8, rect: glyphwire.CellRect };

/// Collects every leaf `layout` places, in order.
const TestPlacer = struct {
    placed: *std.ArrayList(PlacedLeaf),
    alloc: std.mem.Allocator,

    pub fn place(self: TestPlacer, target: TestChild.Target, rect: glyphwire.CellRect) !void {
        try self.placed.append(self.alloc, .{ .leaf = target.leaf, .rect = rect });
    }
};

/// Fixed children are measured first, weights share the rest, the gap
/// sits between resizable children, and a nested split lays out inside
/// its slot.
pub fn splitTreeLaysOutLeavesAndBandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const inner = try tree.create(.column, false);
    try TestTree.setChildren(alloc, tree.node(inner).?, &.{
        .{ .target = .{ .leaf = 2 }, .size = .{ .weight = 1 } },
        .{ .target = .{ .leaf = 3 }, .size = .{ .fixed = 2 } },
    });
    const root = try tree.create(.row, true);
    try TestTree.setChildren(alloc, tree.node(root).?, &.{
        .{ .target = .{ .leaf = 1 }, .size = .{ .fixed = 10 } },
        .{ .target = .{ .split = inner }, .size = .{ .weight = 1 } },
    });
    tree.root = root;

    var placed: std.ArrayList(PlacedLeaf) = .empty;
    defer placed.deinit(alloc);
    var bands: std.ArrayList(TestTree.Divider) = .empty;
    defer bands.deinit(alloc);
    try tree.layout(alloc, .{ .cols = 41, .rows = 20 }, 1, TestPlacer{ .placed = &placed, .alloc = alloc }, &bands);

    try testz.expectEqual(placed.items.len, 3);
    try testz.expectEqual(placed.items[0].leaf, 1);
    try testz.expectEqual(placed.items[0].rect.cols, 10);
    // 41 - 10 - one gap cell, and no gap inside the non-resizable split.
    try testz.expectEqual(placed.items[1].rect.col, 11);
    try testz.expectEqual(placed.items[1].rect.cols, 30);
    try testz.expectEqual(placed.items[1].rect.rows, 18);
    try testz.expectEqual(placed.items[2].rect.row, 18);
    try testz.expectEqual(placed.items[2].rect.rows, 2);
    try testz.expectEqual(bands.items.len, 1);
    try testz.expectEqual(bands.items[0].split, root);
    try testz.expectEqual(bands.items[0].rect.col, 10);
}

/// A drag keeps each child's sizing mode, never squeezes one below
/// `min_extent`, and does nothing on a split that isn't resizable.
pub fn splitTreeMoveDividerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const root = try tree.create(.row, true);
    const split = tree.node(root).?;
    try TestTree.setChildren(alloc, split, &.{
        .{ .target = .{ .leaf = 1 }, .size = .{ .fixed = 10 } },
        .{ .target = .{ .leaf = 2 }, .size = .{ .weight = 1 } },
    });
    // Not laid out yet: nothing to drag against.
    try testz.expectFalse(TestTree.moveDivider(alloc, split, 0, 5, 1));

    tree.root = root;
    var placed: std.ArrayList(PlacedLeaf) = .empty;
    defer placed.deinit(alloc);
    try tree.layout(alloc, .{ .cols = 31, .rows = 5 }, 1, TestPlacer{ .placed = &placed, .alloc = alloc }, null);

    try testz.expectTrue(TestTree.moveDivider(alloc, split, 0, 5, 1));
    try testz.expectEqual(split.children.items[0].size.fixed, 15);
    try testz.expectTrue(split.children.items[1].size == .weight);
    // Clamped so the right child keeps `min_extent` cells.
    try testz.expectTrue(TestTree.moveDivider(alloc, split, 0, 100, 1));
    try testz.expectEqual(split.children.items[0].size.fixed, 27);

    split.resizable = false;
    try testz.expectFalse(TestTree.moveDivider(alloc, split, 0, -5, 1));
}

/// Destroying the root clears it; an unknown handle is reported, not
/// ignored.
pub fn splitTreeDestroyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const root = try tree.create(.row, true);
    tree.root = root;
    try testz.expectTrue(tree.destroy(alloc, root));
    try testz.expectTrue(tree.root == null);
    try testz.expectFalse(tree.destroy(alloc, root));
    try testz.expectFalse(TestTree.replaceChild(tree.node(try tree.create(.row, true)).?, 0, .{ .leaf = 1 }, null));
}

// ─── Split layout ───────────────────────────────────────────────────────

/// The pane arrangement zoe uses: a tree beside a buffer, with a
/// one-row statusline underneath both.
fn buildEditorLayout(ctx: *glyphwire.Context) !struct {
    root: glyphwire.SplitHandle,
    panes: glyphwire.SplitHandle,
    tree: glyphwire.LayerHandle,
    buffer: glyphwire.LayerHandle,
    status: glyphwire.LayerHandle,
} {
    const tree = try ctx.createLayer(30, 200, 0);
    const buffer = try ctx.createLayer(200, 500, 0);
    const status = try ctx.createLayer(200, 1, 0);

    const panes = try ctx.createSplit(.row);
    try ctx.setSplitChildren(panes, &.{
        .{ .target = .{ .layer = tree }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = buffer }, .size = .{ .weight = 1 } },
    });

    const root = try ctx.createSplit(.column);
    try ctx.setSplitChildren(root, &.{
        .{ .target = .{ .split = panes }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(root);

    return .{ .root = root, .panes = panes, .tree = tree, .buffer = buffer, .status = status };
}

pub fn splitLayoutPlacesPanesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);

    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);

    // Column split: the fixed 1-row statusline is measured first, the
    // nested row split takes the other 38 (one row goes to the divider).
    const status = ctx.layerPtr(l.status).?;
    try testz.expectEqual(status.pos_cells.?.row, 39);
    try testz.expectEqual(status.viewportRows(), 1);
    try testz.expectEqual(status.viewportCols(), 100);

    // Row split: a fixed 20-column tree, a divider, then the rest.
    const tree = ctx.layerPtr(l.tree).?;
    try testz.expectEqual(tree.pos_cells.?.col, 0);
    try testz.expectEqual(tree.viewportCols(), 20);
    try testz.expectEqual(tree.viewportRows(), 38);

    const buffer = ctx.layerPtr(l.buffer).?;
    try testz.expectEqual(buffer.pos_cells.?.col, 21);
    try testz.expectEqual(buffer.viewportCols(), 79);
    try testz.expectEqual(buffer.viewportRows(), 38);

    try testz.expectEqual(changed.items.len, 3);
}

pub fn splitLayoutIsIdempotentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var first: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer first.deinit(alloc);
    try ctx.layoutSplits(&first, null);
    try testz.expectEqual(first.items.len, 3);

    // Re-running with nothing changed reports nothing -- what makes it
    // safe for the host to re-walk the tree for divider geometry alone.
    var second: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer second.deinit(alloc);
    try ctx.layoutSplits(&second, null);
    try testz.expectEqual(second.items.len, 0);
}

pub fn splitLayoutStillReportsWhatASilentPassAppliedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var initial: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer initial.deinit(alloc);
    try ctx.layoutSplits(&initial, null);
    try testz.expectEqual(initial.items.len, 3);

    try ctx.resize(60, 20);

    // `Session.republish` re-walks every on-screen context's tree after
    // any pane change, collecting nothing -- and a window resize goes
    // through it (`layoutPanes`) *before* the server's `reportLayout`
    // gets to ask what moved. This silent pass therefore applies all the
    // new rects, and must not swallow them: a `layout` notification still
    // owes every client its new geometry.
    try ctx.layoutSplits(null, null);

    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);
    try testz.expectEqual(changed.items.len, 3);

    // And once reported, it stays reported.
    var again: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer again.deinit(alloc);
    try ctx.layoutSplits(&again, null);
    try testz.expectEqual(again.items.len, 0);
}

pub fn splitLayoutFollowsAWindowResizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    try ctx.resize(60, 20);
    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);

    const status = ctx.layerPtr(l.status).?;
    try testz.expectEqual(status.pos_cells.?.row, 19);
    try testz.expectEqual(status.viewportCols(), 60);

    // The fixed tree keeps its 20 columns; the weighted buffer absorbs
    // the loss, which is the whole point of the two sizing modes.
    try testz.expectEqual(ctx.layerPtr(l.tree).?.viewportCols(), 20);
    try testz.expectEqual(ctx.layerPtr(l.buffer).?.viewportCols(), 39);
}

pub fn splitDividersAreReportedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var dividers: std.ArrayList(glyphwire.DividerRect) = .empty;
    defer dividers.deinit(alloc);
    try ctx.layoutSplits(null, &dividers);

    // One per split with two children: the vertical band between tree and
    // buffer, and the horizontal one above the statusline.
    try testz.expectEqual(dividers.items.len, 2);

    var vertical_cols: usize = 0;
    var horizontal_rows: usize = 0;
    for (dividers.items) |d| switch (d.axis) {
        .row => {
            vertical_cols = d.rect.col;
            try testz.expectEqual(d.rect.cols, 1);
            try testz.expectEqual(d.rect.rows, 38);
        },
        .column => {
            horizontal_rows = d.rect.row;
            try testz.expectEqual(d.rect.rows, 1);
            try testz.expectEqual(d.rect.cols, 100);
        },
    };
    try testz.expectEqual(vertical_cols, 20);
    try testz.expectEqual(horizontal_rows, 38);
}

pub fn moveDividerResizesAFixedPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    // Dragging the tree/buffer divider right by 6 cells: the tree is
    // `fixed`, so its cell count changes and the weighted buffer absorbs
    // the difference.
    try ctx.moveDivider(l.panes, 0, 6);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(l.tree).?.viewportCols(), 26);
    try testz.expectEqual(ctx.layerPtr(l.buffer).?.viewportCols(), 73);
}

pub fn moveDividerKeepsCombinedWeightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // 99 usable columns, split evenly: 49 / 50.
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 49);

    try ctx.moveDivider(split, 0, 20);
    try ctx.layoutSplits(null, null);
    const l_cols = ctx.layerPtr(left).?.viewportCols();
    const r_cols = ctx.layerPtr(right).?.viewportCols();
    try testz.expectEqual(l_cols, 69);
    // The pair still fills the split exactly -- the combined weight was
    // preserved, so nothing leaked out to the rest of the tree.
    try testz.expectEqual(l_cols + r_cols, 99);
}

pub fn moveDividerWontSqueezeAPaneToNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // A pane dragged to zero could never be grabbed back, so the drag
    // stops one cell short of that at each end.
    try ctx.moveDivider(split, 0, -500);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 1);

    try ctx.moveDivider(split, 0, 500);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(right).?.viewportCols(), 1);
}

/// Swapping what sits in a slot keeps the ratio the user dragged it to:
/// the case a client splitting one pane of several hits, where re-sending
/// the whole list would reset every other divider.
pub fn replaceSplitChildKeepsTheSlotsSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);
    const other = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);
    try ctx.moveDivider(split, 0, 20);

    try ctx.replaceSplitChild(split, 1, .{ .layer = other }, null);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 69);
    try testz.expectEqual(ctx.layerPtr(other).?.viewportCols(), 30);

    // A size given with the swap replaces the slot's.
    try ctx.replaceSplitChild(split, 0, .{ .layer = left }, .{ .fixed = 10 });
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 10);
}

pub fn replaceSplitChildRejectsAMissingSlotTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const layer = try ctx.createLayer(10, 10, 0);
    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{.{ .target = .{ .layer = layer } }});

    try testz.expectError(ctx.replaceSplitChild(split, 1, .{ .layer = layer }, null), error.SplitChildOutOfRange);
    try testz.expectError(ctx.replaceSplitChild(@enumFromInt(77), 0, .{ .layer = layer }, null), error.UnknownSplit);
}

/// Extents are what the last layout gave each child, and nothing before
/// the split has ever been laid out.
pub fn splitExtentsAreTheLastLayoutsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);
    const handle = try ctx.createSplit(.row);
    try ctx.setSplitChildren(handle, &.{
        .{ .target = .{ .layer = left }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    const split = ctx.split_tree.node(handle).?;

    var extents: [2]usize = undefined;
    ctx.splitExtents(split, &extents);
    try testz.expectEqual(extents[0], 0);
    try testz.expectEqual(extents[1], 0);

    try ctx.setRootSplit(handle);
    try ctx.layoutSplits(null, null);
    ctx.splitExtents(split, &extents);
    try testz.expectEqual(extents[0], 20);
    try testz.expectEqual(extents[1], 79);
}

pub fn destroyingTheRootSplitDropsTheLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    try ctx.destroySplit(l.root);
    try testz.expectTrue(ctx.split_tree.root == null);

    // The layers survive their container, keeping the bounds they had --
    // a destroyed split frees the arrangement, not the panes.
    try testz.expectEqual(ctx.layerPtr(l.status).?.viewportRows(), 1);
    try testz.expectTrue(ctx.layerPtr(l.tree) != null);

    // And laying out again does nothing at all.
    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);
    try testz.expectEqual(changed.items.len, 0);
}

pub fn splitRejectsUnknownHandlesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();

    try testz.expectError(ctx.setRootSplit(@enumFromInt(77)), error.UnknownSplit);
    try testz.expectError(ctx.destroySplit(@enumFromInt(77)), error.UnknownSplit);
    try testz.expectError(ctx.setSplitChildren(@enumFromInt(77), &.{}), error.UnknownSplit);
    try testz.expectTrue(ctx.split_tree.root == null);
}

pub fn splitCycleStopsAtTheDepthCapTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();

    // A split containing itself: the layout walk has to terminate rather
    // than recurse until the stack runs out.
    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{.{ .target = .{ .split = split } }});
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);
    try testz.expectTrue(ctx.split_tree.node(split).?.laid_out);
}

pub fn nonResizableSplitReservesNoGapAndEmitsNoDividerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const body = try ctx.createLayer(100, 40, 0);
    const status = try ctx.createLayer(100, 1, 0);

    const split = try ctx.createSplit(.column);
    ctx.split_tree.node(split).?.resizable = false;
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = body }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(split);

    var dividers: std.ArrayList(glyphwire.DividerRect) = .empty;
    defer dividers.deinit(alloc);
    try ctx.layoutSplits(null, &dividers);

    // No `divider_cells` gap: the body takes all 40 rows bar the fixed
    // one-row status line, where a resizable split would have left it 38.
    try testz.expectEqual(ctx.layerPtr(body).?.viewportRows(), 39);
    try testz.expectEqual(ctx.layerPtr(status).?.viewportRows(), 1);
    // And nothing draggable was produced.
    try testz.expectEqual(dividers.items.len, 0);
}

pub fn moveDividerNoOpsOnNonResizableSplitTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const body = try ctx.createLayer(100, 40, 0);
    const status = try ctx.createLayer(100, 1, 0);

    const split = try ctx.createSplit(.column);
    ctx.split_tree.node(split).?.resizable = false;
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = body }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // The drag is silently ignored -- the split has no bands to move.
    try ctx.moveDivider(split, 0, -10);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(body).?.viewportRows(), 39);
    try testz.expectEqual(ctx.layerPtr(status).?.viewportRows(), 1);
}

// ── Layer ownership & lifecycle culling (see `core.ConnId`) ──────────────

pub fn addLayerOwnerThenHasOwnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    // A freshly created layer has no connection owner yet.
    try testz.expectTrue(!ctx.layerHasOwner(h, 1));

    try ctx.addLayerOwner(h, 1);
    try testz.expectTrue(ctx.layerHasOwner(h, 1));
    try testz.expectTrue(!ctx.layerHasOwner(h, 2));

    // The root handle is never connection-owned.
    try testz.expectTrue(!ctx.layerHasOwner(glyphwire.root_layer_handle, 1));
    // Neither is an unknown handle.
    try testz.expectTrue(!ctx.layerHasOwner(@enumFromInt(999), 1));
}

pub fn addLayerOwnerUnknownHandleErrorsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    try testz.expectError(ctx.addLayerOwner(@enumFromInt(999), 1), error.UnknownLayer);
    // The root layer has no lifecycle and can't be owned.
    try testz.expectError(ctx.addLayerOwner(glyphwire.root_layer_handle, 1), error.UnknownLayer);
}

pub fn removeConnectionOwnershipCullsSoleOwnedLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    try ctx.addLayerOwner(h, 7);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    // A different connection closing leaves the layer alone.
    try ctx.removeConnectionOwnership(8, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);

    // The owning connection closing culls it.
    try ctx.removeConnectionOwnership(7, &culled);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectEqual(culled.items[0], h);
    try testz.expectTrue(ctx.layerPtr(h) == null);
}

pub fn removeConnectionOwnershipKeepsLayerWithRemainingOwnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    try ctx.addLayerOwner(h, 1);
    try ctx.addLayerOwner(h, 2);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    try ctx.removeConnectionOwnership(1, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);

    try ctx.removeConnectionOwnership(2, &culled);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectTrue(ctx.layerPtr(h) == null);
}

pub fn removeConnectionOwnershipLeavesInProcessLayersAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    // Created in-process: no `addLayerOwner`, so never connection-owned.
    const h = try ctx.createLayer(null, null, 0);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    try ctx.removeConnectionOwnership(1, &culled);
    try ctx.removeConnectionOwnership(2, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);
}

// ── Session: multi-context registry + visibility stack (see core.Session) ──

pub fn sessionStartsWithOnlyTheRootContextVisibleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedContext(), &root);
    try testz.expectEqual(session.rootContext(), &root);
}

pub fn sessionCreateContextShowsItAndDefaultsToRootSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const before_gen = session.visible_gen.load(.monotonic);
    const h = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectTrue(h != glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedContextHandle(), h);
    try testz.expectTrue(session.visible_gen.load(.monotonic) != before_gen);

    const ctx = session.contextPtr(h).?;
    try testz.expectEqual(ctx.root.width, @as(usize, 40));
    try testz.expectEqual(ctx.root.height, @as(usize, 10));
    try testz.expectEqual(ctx.asset_fallback, &root);
}

pub fn sessionCreatedContextInheritsRootIconCatalogViaFallbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    try root.images.put(@enumFromInt(7), .{ .bytes = try alloc.dupe(u8, "x"), .format = .png, .width = 1, .height = 1 });
    try root.registerIcon("folder", @enumFromInt(7));

    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const h = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const ctx = session.contextPtr(h).?;

    try testz.expectEqual(ctx.iconHandle("folder").?, @as(glyphwire.ImageHandle, @enumFromInt(7)));
    try testz.expectEqual(ctx.imageEntry(@enumFromInt(7)).?.width, @as(u32, 1));
    try testz.expectTrue(ctx.iconHandle("missing") == null);
}

pub fn sessionActivateMovesAnExistingContextToTheTopTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectEqual(session.focusedContextHandle(), b);

    try session.activateContext(a);
    try testz.expectEqual(session.focusedContextHandle(), a);
    try testz.expectTrue(session.contextPtr(b) != null);

    try session.activateContext(a); // already visible: no-op, not an error
    try testz.expectEqual(session.focusedContextHandle(), a);

    try testz.expectError(session.activateContext(@enumFromInt(999)), glyphwire.ContextError.UnknownContext);
}

fn expectStack(got: []const glyphwire.ContextHandle, want: []const glyphwire.ContextHandle) !void {
    try testz.expectEqual(got.len, want.len);
    for (got, want) |g, w| try testz.expectEqual(g, w);
}

pub fn sessionPaneStackRunsBaseToTopAndFollowsActivateTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try expectStack(session.paneStack(glyphwire.root_pane_handle).?, &.{ glyphwire.root_context_handle, a, b });

    try session.activateContext(glyphwire.root_context_handle);
    try expectStack(session.paneStack(glyphwire.root_pane_handle).?, &.{ a, b, glyphwire.root_context_handle });

    try testz.expectTrue(session.paneStack(@enumFromInt(999)) == null);
}

pub fn contextSetTitleReplacesAndCutsOnACodepointBoundaryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    try ctx.setTitle("zoe main.zig");
    try testz.expectEqualStr(ctx.title.items, "zoe main.zig");
    try ctx.setTitle("gw-read");
    try testz.expectEqualStr(ctx.title.items, "gw-read");

    // `max_title_len - 1` ASCII bytes then a 3-byte kana: the cap lands
    // inside the kana, which is dropped whole rather than split.
    var long: [glyphwire.Context.max_title_len + 2]u8 = undefined;
    @memset(long[0 .. glyphwire.Context.max_title_len - 1], 'a');
    @memcpy(long[glyphwire.Context.max_title_len - 1 ..], "あ");
    try ctx.setTitle(&long);
    try testz.expectEqual(ctx.title.items.len, glyphwire.Context.max_title_len - 1);
    try testz.expectTrue(std.unicode.utf8ValidateSlice(ctx.title.items));
}

pub fn sessionDestroyVisibleContextFallsBackToWhatWasUnderItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectEqual(session.focusedContextHandle(), b);

    try session.destroyContext(b);
    try testz.expectEqual(session.focusedContextHandle(), a);
    try testz.expectTrue(session.contextPtr(b) == null);

    try session.destroyContext(a);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionDestroyRootContextIsRefusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectError(session.destroyContext(glyphwire.root_context_handle), glyphwire.ContextError.RootContextImmutable);
    try testz.expectError(session.destroyContext(@enumFromInt(999)), glyphwire.ContextError.UnknownContext);
}

pub fn sessionReapConnectionCullsContextsThatConnectionSolelyOwnedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.addContextOwner(a, 1);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.addContextOwner(b, 1);
    try session.addContextOwner(b, 2);

    var culled: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);

    try session.reapConnection(1, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectEqual(culled.items[0], a);
    try testz.expectTrue(session.contextPtr(a) == null);
    try testz.expectTrue(session.contextPtr(b) != null);
    try testz.expectEqual(session.focusedContextHandle(), b);

    culled.clearRetainingCapacity();
    try session.reapConnection(2, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectTrue(session.contextPtr(b) == null);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionReapConnectionLeavesTheRootContextAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var culled: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);
    try session.reapConnection(1, &culled, &culled_panes);
    try session.reapConnection(2, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionResizeWindowCatchesUpEveryContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bg = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    _ = try session.createContext(glyphwire.root_pane_handle, null, null, 0); // the visible one

    try session.resizeWindow(30, 8);
    try testz.expectEqual(root.root.width, @as(usize, 30));
    try testz.expectEqual(root.root.height, @as(usize, 8));
    try testz.expectEqual(session.contextPtr(bg).?.root.width, @as(usize, 30));
    try testz.expectEqual(session.contextPtr(bg).?.root.height, @as(usize, 8));
}

// ─── adjacentMetadataSpan: Ctrl+PgUp/PgDn scrollback-span navigation ────

pub fn adjacentMetadataSpanNextSkipsCurrentSpanToNextIdTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // Row 0: cols 0-3 tagged 1 ("aaa " -- trailing space still id 1), cols
    // 4-6 tagged 2 ("bbb").
    try layer.writeTextTagged("aaa ", fg, null, @enumFromInt(1));
    try layer.writeTextTagged("bbb", fg, null, @enumFromInt(2));

    const hit = layer.adjacentMetadataSpan(0, 0, .next).?;
    try testz.expectEqual(hit.above, @as(i64, 0));
    try testz.expectEqual(hit.col, @as(usize, 4));
    try testz.expectEqual(hit.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));

    // Nothing tagged past span 2.
    try testz.expectTrue(layer.adjacentMetadataSpan(0, 5, .next) == null);
}

pub fn adjacentMetadataSpanPrevLandsOnSpanFirstCharacterTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    try layer.writeTextTagged("aaa ", fg, null, @enumFromInt(1));
    try layer.writeTextTagged("bbb", fg, null, @enumFromInt(2));

    // From the middle of span 2, `.prev` walks back over span 2 to the
    // first cell of span 1.
    const hit = layer.adjacentMetadataSpan(0, 6, .prev).?;
    try testz.expectEqual(hit.above, @as(i64, 0));
    try testz.expectEqual(hit.col, @as(usize, 0));
    try testz.expectEqual(hit.id, @as(glyphwire.MetadataHandle, @enumFromInt(1)));

    try testz.expectTrue(layer.adjacentMetadataSpan(0, 0, .prev) == null);
}

pub fn adjacentMetadataSpanSkipsLeadingIconAndPaddingCellsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // Span 1 is a single "x"; span 2 leads with two blank cells (an icon /
    // padding stand-in) before its first real character at col 3.
    try layer.writeTextTagged("x", fg, null, @enumFromInt(1));
    try layer.writeTextTagged("  y", fg, null, @enumFromInt(2));

    const hit = layer.adjacentMetadataSpan(0, 0, .next).?;
    try testz.expectEqual(hit.col, @as(usize, 3));
    try testz.expectEqual(hit.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));
}

pub fn adjacentMetadataSpanTreatsGappedSameIdRunAsOneSpanTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // A `gw-ls -l` style row: one id spread across two runs ("drwx" then
    // "file") with an untagged separator cell between, then a second entry.
    try layer.writeTextTagged("drwx", fg, null, @enumFromInt(1));
    try layer.writeTextTagged(" ", fg, null, null); // col 4, untagged gap
    try layer.writeTextTagged("file", fg, null, @enumFromInt(1)); // cols 5-8, still id 1
    try layer.writeTextTagged(" ", fg, null, null); // col 9, untagged gap
    try layer.writeTextTagged("next", fg, null, @enumFromInt(2)); // cols 10-13

    // From inside the "file" run, `.next` steps over the whole id-1 group
    // (gap included) to id 2.
    const fwd = layer.adjacentMetadataSpan(0, 6, .next).?;
    try testz.expectEqual(fwd.col, @as(usize, 10));
    try testz.expectEqual(fwd.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));

    // From span 2, `.prev` walks back across the gap to the very first
    // cell of the id-1 group.
    const back = layer.adjacentMetadataSpan(0, 12, .prev).?;
    try testz.expectEqual(back.col, @as(usize, 0));
    try testz.expectEqual(back.id, @as(glyphwire.MetadataHandle, @enumFromInt(1)));
}

pub fn adjacentMetadataSpanPrefersFocusCellOverFirstCharacterTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // The `gw-ls -l` shape: one id across a permissions run and a name
    // run, with the name's first cell marked as the span's focus cell.
    try layer.writeTextTagged("x", fg, null, @enumFromInt(1));
    try layer.writeTextTagged("drwx", fg, null, @enumFromInt(2)); // cols 1-4
    try layer.writeTextTagged(" ", fg, null, null); // col 5, untagged gap
    try layer.writeTextTagged("file", fg, null, @enumFromInt(2)); // cols 6-9
    layer.tagMetadata(0, 6, @enumFromInt(2), true);

    // Without the focus cell this would land on col 1 (the "d").
    const hit = layer.adjacentMetadataSpan(0, 0, .next).?;
    try testz.expectEqual(hit.col, @as(usize, 6));
    try testz.expectEqual(hit.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));
}

pub fn adjacentMetadataSpanPrevFindsFocusCellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    try layer.writeTextTagged("drwx", fg, null, @enumFromInt(1)); // cols 0-3
    try layer.writeTextTagged("file", fg, null, @enumFromInt(1)); // cols 4-7
    layer.tagMetadata(0, 4, @enumFromInt(1), true);
    try layer.writeTextTagged("next", fg, null, @enumFromInt(2)); // cols 8-11

    // Walking back out of span 2 lands on span 1's focus cell, not its
    // leftmost character.
    const hit = layer.adjacentMetadataSpan(0, 9, .prev).?;
    try testz.expectEqual(hit.col, @as(usize, 4));
    try testz.expectEqual(hit.id, @as(glyphwire.MetadataHandle, @enumFromInt(1)));
}

pub fn writeTextClearsAStaleFocusMarkTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    try layer.writeTextTagged("ab", fg, null, @enumFromInt(1));
    layer.tagMetadata(0, 1, @enumFromInt(1), true);
    try testz.expectTrue(layer.cell(0, 1).meta_focus);

    // Redrawing over the cell wipes the mark, the same way it wipes the
    // grapheme and the tag -- a repaint must not leave a focus cell
    // pointing at content that is no longer there.
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 0 } });
    try layer.writeTextTagged("cd", fg, null, @enumFromInt(2));
    try testz.expectTrue(!layer.cell(0, 1).meta_focus);
}

pub fn adjacentMetadataSpanWalksIntoRetainedScrollbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 3, 2, 4);
    defer layer.deinit();
    const fg = glyphwire.default_style.fg;

    // Each 3-char write fills a row and wraps; the wrap past the bottom
    // scrolls the oldest row into history. End state: viewport row 0 =
    // "ccc" (id 3), row 1 = "ddd" (id 4); history "bbb" (id 2) one row
    // above the viewport, "aaa" (id 1) two rows above.
    try layer.writeTextTagged("aaa", fg, null, @enumFromInt(1));
    try layer.writeTextTagged("bbb", fg, null, @enumFromInt(2));
    try layer.writeTextTagged("ccc", fg, null, @enumFromInt(3));
    try layer.writeTextTagged("ddd", fg, null, @enumFromInt(4));

    // `.prev` from the bottom viewport row steps up one span at a time,
    // crossing from the viewport into retained scrollback. `above` is the
    // scroll-stable coordinate: 0 in the viewport, positive into history.
    const s3 = layer.adjacentMetadataSpan(-1, 0, .prev).?;
    try testz.expectEqual(s3.above, @as(i64, 0));
    try testz.expectEqual(s3.id, @as(glyphwire.MetadataHandle, @enumFromInt(3)));

    const s2 = layer.adjacentMetadataSpan(0, 0, .prev).?;
    try testz.expectEqual(s2.above, @as(i64, 1));
    try testz.expectEqual(s2.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));

    const s1 = layer.adjacentMetadataSpan(1, 0, .prev).?;
    try testz.expectEqual(s1.above, @as(i64, 2));
    try testz.expectEqual(s1.id, @as(glyphwire.MetadataHandle, @enumFromInt(1)));

    // Oldest retained span -- nothing further back.
    try testz.expectTrue(layer.adjacentMetadataSpan(2, 0, .prev) == null);

    // And `.next` climbs back down out of history.
    const down = layer.adjacentMetadataSpan(2, 0, .next).?;
    try testz.expectEqual(down.above, @as(i64, 1));
    try testz.expectEqual(down.id, @as(glyphwire.MetadataHandle, @enumFromInt(2)));
}

pub fn adjacentMetadataSpanReturnsNullWhenNothingTaggedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 20, 3, 0);
    defer layer.deinit();
    try layer.writeText("plain untagged text", glyphwire.default_style.fg, null);

    try testz.expectTrue(layer.adjacentMetadataSpan(0, 0, .next) == null);
    try testz.expectTrue(layer.adjacentMetadataSpan(0, 5, .prev) == null);
}

// ─── Panes ──────────────────────────────────────────────────────────────

pub fn sessionStartsWithOneMappedRootPaneFillingTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try session.layoutPanes(null, null);

    const pane = session.rootPane();
    try testz.expectTrue(pane.mapped);
    try testz.expectEqual(pane.rect.cols, @as(usize, 40));
    try testz.expectEqual(pane.rect.rows, @as(usize, 10));
    try testz.expectEqual(pane.top(), glyphwire.root_context_handle);
    // A single-pane session puts its context at the window origin, which is
    // why every pre-panes client is unaffected by panes existing.
    try testz.expectEqual(root.origin_row, @as(usize, 0));
    try testz.expectEqual(root.origin_col, @as(usize, 0));
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
}

pub fn sessionCreatePaneGetsItsOwnContextAndStaysUnmappedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(3, 100);
    try testz.expectTrue(made.pane != glyphwire.root_pane_handle);
    try testz.expectTrue(made.context != glyphwire.root_context_handle);

    const pane = session.panePtr(made.pane).?;
    try testz.expectEqual(pane.base, made.context);
    try testz.expectEqual(pane.top(), made.context);
    try testz.expectEqual(pane.owner, @as(glyphwire.ConnId, 3));
    // Created but not placed: the manager puts it in the tree separately.
    try testz.expectTrue(!pane.mapped);

    const ctx = session.contextPtr(made.context).?;
    try testz.expectEqual(ctx.pane, made.pane);
    try testz.expectEqual(ctx.asset_fallback, &root);
    // A pane holds one program's whole surface, so no window scrollbar.
    try testz.expectTrue(!ctx.window_scrollbar);
}

/// The pane mirror of `replaceSplitChildKeepsTheSlotsSizeTest`: what
/// gmux sends when one pane of a dragged pair is split.
pub fn replacePaneSplitChildKeepsTheSlotsSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);
    try session.movePaneDivider(split, 0, 10);

    try session.replacePaneSplitChild(split, 1, .{ .pane = b.pane }, null);
    try session.layoutPanes(null, null);
    try testz.expectEqual(session.panePtr(glyphwire.root_pane_handle).?.rect.cols, @as(usize, 30));
    try testz.expectEqual(session.panePtr(b.pane).?.rect.cols, @as(usize, 10));

    var extents: [2]usize = undefined;
    session.paneSplitExtents(session.pane_tree.node(split).?, &extents);
    try testz.expectEqual(extents[0], 30);
    try testz.expectEqual(extents[1], 10);

    try testz.expectError(session.replacePaneSplitChild(split, 2, .{ .pane = b.pane }, null), error.PaneSplitChildOutOfRange);
}

/// `layoutPanes` lists every mapped pane every time, not what moved. As
/// a diff, a relayout that reported to nobody (the host's divider-band
/// rebuild on the render thread, a window resize) consumed the change
/// `applyPaneLayout` owed the window manager, and gmux kept a new pane at
/// its zero placeholder rect and lost up/down focus.
pub fn layoutPanesListsEveryMappedPaneEveryTimeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    // Created but never placed: unmapped, so never listed.
    const hidden = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);

    var placed: std.ArrayList(glyphwire.PaneBounds) = .empty;
    defer placed.deinit(alloc);

    // The tree edit, laid out first by a caller that reports nothing.
    try session.layoutPanes(null, null);
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);

    // Nothing moved: still the whole layout.
    placed.clearRetainingCapacity();
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);

    // A window resize lays out without collecting; the next pass still
    // carries the new rects.
    try session.resizeWindow(60, 10);
    placed.clearRetainingCapacity();
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);
    const last = session.panePtr(a.pane).?.rect;
    try testz.expectEqual(last.col + last.cols, @as(usize, 60));
}

/// `placed` holds exactly the root pane and `a`, each at the rect the
/// session now has for it, and not `hidden`.
fn expectPlacedMatchesSession(
    session: *glyphwire.Session,
    placed: []const glyphwire.PaneBounds,
    a: glyphwire.PaneHandle,
    hidden: glyphwire.PaneHandle,
) !void {
    try testz.expectEqual(placed.len, 2);
    for (placed) |b| {
        try testz.expectTrue(b.pane == glyphwire.root_pane_handle or b.pane == a);
        try testz.expectTrue(b.pane != hidden);
        const rect = session.panePtr(b.pane).?.rect;
        try testz.expectEqual(b.row, rect.row);
        try testz.expectEqual(b.col, rect.col);
        try testz.expectEqual(b.cols, rect.cols);
        try testz.expectEqual(b.rows, rect.rows);
        try testz.expectTrue(b.cols > 0 and b.rows > 0);
    }
}

pub fn sessionLayoutPanesSplitsTheWindowAndSetsContextOriginsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);

    var dividers: std.ArrayList(glyphwire.PaneDividerRect) = .empty;
    defer dividers.deinit(alloc);
    try session.layoutPanes(null, &dividers);

    // 41 cols, one divider cell between them: 20 | divider | 20.
    const left = session.panePtr(glyphwire.root_pane_handle).?;
    const right = session.panePtr(made.pane).?;
    try testz.expectEqual(left.rect.col, @as(usize, 0));
    try testz.expectEqual(left.rect.cols, @as(usize, 20));
    try testz.expectEqual(right.rect.col, @as(usize, 21));
    try testz.expectEqual(right.rect.cols, @as(usize, 20));
    try testz.expectEqual(dividers.items.len, @as(usize, 1));
    try testz.expectEqual(dividers.items[0].rect.col, @as(usize, 20));

    // Each pane's context is resized to its rect and told where it sits.
    try testz.expectEqual(root.root.width, @as(usize, 20));
    try testz.expectEqual(root.origin_col, @as(usize, 0));
    const rctx = session.contextPtr(made.context).?;
    try testz.expectEqual(rctx.root.width, @as(usize, 20));
    try testz.expectEqual(rctx.origin_col, @as(usize, 21));
}

pub fn sessionCreateContextCoversItsOwnPaneNotTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    // A full-screen program inside that pane opens its own context. Under
    // the old model this replaced the whole window; now it covers the pane.
    const alt = try session.createContext(made.pane, null, null, 0);

    try testz.expectEqual(session.panePtr(made.pane).?.top(), alt);
    // The other pane is untouched, and focus hasn't moved.
    try testz.expectEqual(session.rootPane().top(), glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);

    // Dismissing it pops back to the pane's base -- alt-screen restore at
    // pane scope.
    try session.destroyContext(alt);
    try testz.expectEqual(session.panePtr(made.pane).?.top(), made.context);
}

pub fn sessionDestroyPaneTakesEveryContextInItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const alt = try session.createContext(made.pane, null, null, 0);
    try testz.expectTrue(session.contextPtr(alt) != null);

    try session.destroyPane(made.pane);
    try testz.expectTrue(session.panePtr(made.pane) == null);
    try testz.expectTrue(session.contextPtr(made.context) == null);
    try testz.expectTrue(session.contextPtr(alt) == null);
    // The root pane and its context are untouched.
    try testz.expectTrue(session.contextPtr(glyphwire.root_context_handle) != null);
}

/// `moveContext` takes a context off one pane's stack and puts it on top
/// of another's: the one under it takes the old pane back, the context
/// remembers where it came from, and destroying its old pane leaves it
/// alone. A pane's base never moves.
pub fn sessionMoveContextBetweenPanesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const prog = try session.createContext(a.pane, null, null, 0);
    try testz.expectEqual(session.panePtr(a.pane).?.top(), prog);

    try session.moveContext(prog, b.pane);
    try testz.expectEqual(session.panePtr(a.pane).?.top(), a.context);
    try testz.expectEqual(session.panePtr(b.pane).?.top(), prog);
    try testz.expectEqual(session.contextPtr(prog).?.pane, b.pane);

    var buf: [4]glyphwire.ContextHandle = undefined;
    const moved = session.movedOutOf(a.pane, &buf);
    try testz.expectEqual(moved.len, 1);
    try testz.expectEqual(moved[0], prog);

    try testz.expectError(session.moveContext(a.context, b.pane), error.BaseContextImmovable);
    try testz.expectError(session.moveContext(prog, @enumFromInt(99)), error.UnknownPane);

    try session.destroyPane(a.pane);
    try testz.expectTrue(session.contextPtr(prog) != null);
}

/// `joinPane` moves everything above the source's base, keeping order,
/// so what was on screen there is on screen in the target.
pub fn sessionJoinPaneKeepsStackOrderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const first = try session.createContext(a.pane, null, null, 0);
    const second = try session.createContext(a.pane, null, null, 0);

    var buf: [8]glyphwire.ContextHandle = undefined;
    const moved = try session.joinPane(a.pane, b.pane, &buf);
    try testz.expectEqual(moved.len, 2);
    const stack = session.paneStack(b.pane).?;
    try testz.expectEqual(stack.len, 3);
    try testz.expectEqual(stack[1], first);
    try testz.expectEqual(stack[2], second);
    try testz.expectEqual(session.paneStack(a.pane).?.len, 1);
    // Joining into itself moves nothing.
    try testz.expectEqual((try session.joinPane(b.pane, b.pane, &buf)).len, 0);
}

pub fn sessionRootPaneAndBaseContextsCannotBeDestroyedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectError(session.destroyPane(glyphwire.root_pane_handle), error.RootPaneImmutable);
    try testz.expectError(session.destroyContext(glyphwire.root_context_handle), error.RootContextImmutable);

    // A created pane's base context is equally protected: it lives and dies
    // with its pane, not on its own.
    const made = try session.createPane(1, 0);
    try testz.expectTrue(session.isBaseContext(made.context));
    try testz.expectError(session.destroyContext(made.context), error.RootContextImmutable);
}

pub fn sessionFocusPaneRefusesAnUnmappedPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    // Not placed in the tree yet: focusing it would send every keystroke
    // somewhere invisible.
    try testz.expectError(session.focusPane(made.pane), error.UnknownPane);
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
}

pub fn sessionOnlyOneConnectionHoldsTheWindowManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectTrue(session.claimManager(1, 0) != null);
    try testz.expectTrue(session.claimManager(1, 0) != null); // idempotent for the holder
    try testz.expectTrue(session.claimManager(2, 0) == null);
    try testz.expectTrue(session.isManager(1));
    try testz.expectTrue(!session.isManager(2));

    // Releasing from a non-holder does nothing.
    session.releaseManager(2);
    try testz.expectTrue(session.isManager(1));
    session.releaseManager(1);
    try testz.expectTrue(session.claimManager(2, 0) != null);
}

pub fn movePaneDividerRebalancesWeightsWithoutChangingSizingModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try session.movePaneDivider(split, 0, 5);
    try session.layoutPanes(null, null);

    const left = session.panePtr(glyphwire.root_pane_handle).?;
    const right = session.panePtr(made.pane).?;
    try testz.expectEqual(left.rect.cols, @as(usize, 25));
    try testz.expectEqual(right.rect.cols, @as(usize, 15));
    // Still weighted, not silently converted to fixed.
    const children = session.pane_tree.node(split).?.children.items;
    try testz.expectTrue(children[0].size == .weight);
    try testz.expectTrue(children[1].size == .weight);
}

pub fn resizeWindowReflowsEveryPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try session.resizeWindow(81, 20);
    try testz.expectEqual(session.panePtr(glyphwire.root_pane_handle).?.rect.cols, @as(usize, 40));
    try testz.expectEqual(session.panePtr(made.pane).?.rect.cols, @as(usize, 40));
    // And each pane's context followed, size and origin both.
    try testz.expectEqual(root.root.width, @as(usize, 40));
    try testz.expectEqual(root.root.height, @as(usize, 20));
    const rctx = session.contextPtr(made.context).?;
    try testz.expectEqual(rctx.root.width, @as(usize, 40));
    try testz.expectEqual(rctx.origin_col, @as(usize, 41));
}

pub fn paneAtResolvesAWindowCellToItsPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAt(5, 19).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAt(5, 21).?, made.pane);
    // Column 20 is the divider band: not inside any pane.
    try testz.expectTrue(session.paneAt(5, 20) == null);
}

// ─── The pane forest ────────────────────────────────────────────────────

/// A root tree split between the root pane and `a`, as a manager leaves
/// it before tearing `a` off into a tree of its own. Returns the split.
fn splitRootWith(session: *glyphwire.Session, a: glyphwire.PaneHandle) !glyphwire.SplitHandle {
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);
    return split;
}

/// Moving a pane into a new tree is two child edits: the root tree's
/// split loses it, a fresh split holding it becomes the new tree's root.
/// The pane keeps the size it had (so a torn-off window opens at the
/// pane's shape), its rect restarts at the new tree's origin, and its
/// context follows.
pub fn createTreeTakesAPaneIntoItsOwnRectSpaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const split = try splitRootWith(&session, a.pane);
    try testz.expectEqual(session.panePtr(a.pane).?.rect.col, @as(usize, 21));

    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
    });
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try testz.expectTrue(tree != glyphwire.root_tree_handle);
    try testz.expectEqual(session.trees.get(tree).?.cols, @as(usize, 20));
    try testz.expectEqual(session.trees.get(tree).?.rows, @as(usize, 10));

    var placed: std.ArrayList(glyphwire.PaneBounds) = .empty;
    defer placed.deinit(alloc);
    try session.layoutPanes(&placed, null);

    const pane = session.panePtr(a.pane).?;
    try testz.expectTrue(pane.mapped);
    try testz.expectEqual(pane.tree, tree);
    try testz.expectEqual(pane.rect.col, @as(usize, 0));
    try testz.expectEqual(pane.rect.cols, @as(usize, 20));
    try testz.expectEqual(session.paneContext(a.pane).?.origin_col, @as(usize, 0));
    // The root pane now fills the main window on its own.
    try testz.expectEqual(session.rootPane().rect.cols, @as(usize, 41));

    var saw_tree = false;
    for (placed.items) |b| {
        if (b.pane != a.pane) continue;
        try testz.expectEqual(b.tree, tree);
        saw_tree = true;
    }
    try testz.expectTrue(saw_tree);
}

/// Two trees' rects overlap, since each starts at 0, 0: a cell only
/// means something together with its tree.
pub fn paneAtInResolvesWithinOneTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.layoutPanes(null, null);

    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAtIn(tree, 0, 0).?, a.pane);
}

/// A tree that still reaches a live pane can't be destroyed; once its
/// root is gone (the pane moved out), it can. The root tree never can.
pub fn destroyTreeOnlyWhenEmptyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    const gen = session.trees_gen.load(.monotonic);

    try testz.expectError(session.destroyTree(tree), error.TreeNotEmpty);
    try testz.expectError(session.destroyTree(glyphwire.root_tree_handle), error.RootTreeImmutable);
    // The same split can't root two trees.
    try testz.expectError(session.createTree(wrapper), error.SplitInOtherTree);

    try session.destroyPaneSplit(wrapper);
    try testz.expectTrue(session.trees.get(tree).?.root == null);
    try session.destroyTree(tree);
    try testz.expectTrue(!session.trees.contains(tree));
    try testz.expectTrue(session.trees_gen.load(.monotonic) != gen);
    try testz.expectError(session.destroyTree(tree), error.UnknownTree);
}

/// Each tree resizes on its own; the root tree's size is what
/// `resizeWindow` still means.
pub fn resizeTreeResizesOnlyThatTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.resizeTree(tree, 70, 30);

    try testz.expectEqual(session.paneContext(a.pane).?.root.width, @as(usize, 70));
    try testz.expectEqual(session.paneContext(a.pane).?.root.height, @as(usize, 30));
    try testz.expectEqual(session.mainTree().cols, @as(usize, 40));
    try testz.expectEqual(session.rootPane().rect.cols, @as(usize, 40));
}

/// The overlay goes over the tree holding the focused pane, so a
/// manager's palette comes up in the window the user is in.
pub fn overlayPaneDefaultsToTheFocusedTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const overlay = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.resizeTree(tree, 30, 8);
    try session.focusPane(a.pane);
    try testz.expectEqual(session.focusedTree(), tree);

    try session.setOverlayPane(overlay.pane, null);
    try testz.expectEqual(session.overlay_tree, tree);
    try testz.expectEqual(session.panePtr(overlay.pane).?.rect.cols, @as(usize, 30));
    try testz.expectEqual(session.paneAtIn(tree, 0, 0).?, overlay.pane);
    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
}

/// Focus lost to a pane leaving the layout stays in the same tree when
/// another pane there can take it: closing a pane in one window must not
/// send the keyboard to another.
pub fn rescuedFocusStaysInItsTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = b.pane }, .size = .{ .weight = 1 } },
    });
    _ = try session.createTree(split);
    try session.layoutPanes(null, null);
    try session.focusPane(b.pane);

    // `b` leaves the tree; `a` is still there to take focus.
    try session.setPaneSplitChildren(split, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    try session.layoutPanes(null, null);
    try testz.expectEqual(session.focusedPaneHandle(), a.pane);
}

/// The manager going takes its panes, and every tree but the root with
/// them: the host closes those windows.
pub fn reapingTheManagerDropsItsTreesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(7, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);

    var culled_contexts: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled_contexts.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);
    try session.reapConnection(7, &culled_contexts, &culled_panes);

    try testz.expectTrue(!session.trees.contains(tree));
    try testz.expectTrue(session.trees.contains(glyphwire.root_tree_handle));
    try testz.expectEqual(session.trees.count(), @as(usize, 1));
}

// ─── The window prefix ──────────────────────────────────────────────────

pub fn routeKeyWithoutAPrefixPassesEverythingThroughTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

pub fn routeKeySwallowsThePrefixAndSendsTheNextToTheManagerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl down first -- the session learns the modifier from the key
    // events themselves, so a test that skipped this would be testing a
    // keyboard nobody has (see `Session.mods`).
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    // Ctrl-B is withheld from the program entirely.
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    // Its release goes with it, so the program never sees half a keystroke.
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // The next keystroke is a window command. `q` arrives as text, which is
    // how most prefix commands come in.
    try testz.expectEqual(session.routeText(), .manager);
    // One-shot: the following text is ordinary input again.
    try testz.expectEqual(session.routeText(), .pass);
}

pub fn routeKeyRequiresTheExactModifiersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // A bare `b` is just a letter.
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectTrue(!session.prefix_armed);
    try testz.expectEqual(session.routeKey(.b, false), .pass);

    // And Ctrl-Alt-B isn't the chord either: the chord is exact.
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.left_alt, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectTrue(!session.prefix_armed);
}

pub fn routeKeyDeliversANamedKeyCommandToTheManagerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    // An arrow (a named key, not text) after the prefix: also a command,
    // and its release is swallowed rather than reaching the program.
    try testz.expectEqual(session.routeKey(.left, true), .manager);
    try testz.expectEqual(session.routeKey(.left, false), .swallow);
    try testz.expectEqual(session.routeKey(.left, true), .pass);
}

pub fn releaseManagerClearsThePrefixSoNoKeysVanishTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    _ = session.claimManager(1, 0);
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);

    // The multiplexer dies mid-sequence. A prefix with nobody to deliver to
    // would swallow keystrokes into nothing.
    session.releaseManager(1);
    try testz.expectTrue(session.window_prefix == null);
    try testz.expectTrue(!session.prefix_armed);
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

/// The real host's event stream for a shifted command, which is what the
/// earlier tests got wrong: glyphwire-host forwards the modifier as a key
/// event of its own *before* the key it modifies, and then reports the
/// keystroke twice -- once as a key, once as committed text. Both of those
/// used to consume the one-shot arm, so `Ctrl-B "` never reached gmux and
/// the `"` landed in the shell instead.
pub fn routeKeyKeepsThePrefixArmedAcrossAShiftedKeystrokeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl down, then Ctrl-B, then both up -- exactly what the host sends.
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_control, false), .pass);
    try testz.expectTrue(session.prefix_armed);

    // Shift down for the `"`. A modifier is never the command.
    try testz.expectEqual(session.routeKey(.left_shift, true), .pass);
    try testz.expectTrue(session.prefix_armed);

    // The key event for the keystroke is withheld: the text is the command.
    try testz.expectEqual(session.routeKey(.apostrophe, true), .swallow);
    try testz.expectTrue(session.prefix_armed);
    try testz.expectEqual(session.routeText(), .manager);
    try testz.expectTrue(!session.prefix_armed);

    // The withheld press's release goes with it, and the modifier's
    // release is ordinary input.
    try testz.expectEqual(session.routeKey(.apostrophe, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_shift, false), .pass);
}

/// The same for an unshifted letter command (`x`, `z`, `q`): the key event
/// is withheld and the text that follows it is the command.
pub fn routeKeyWithholdsAPrintableKeyAndLetsItsTextBeTheCommandTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_control, false), .pass);

    try testz.expectEqual(session.routeKey(.x, true), .swallow);
    try testz.expectTrue(session.prefix_armed);
    try testz.expectEqual(session.routeText(), .manager);
    try testz.expectEqual(session.routeKey(.x, false), .swallow);

    // And once disarmed, the same key is ordinary input again.
    try testz.expectEqual(session.routeKey(.x, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

/// A printable key with Ctrl or Alt held has no text event coming after it,
/// so there the key event itself has to be the command.
pub fn routeKeySendsAPrintableKeyToTheManagerWhenCtrlIsHeldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // Ctrl never released: Ctrl-B Ctrl-X.
    try testz.expectEqual(session.routeKey(.x, true), .manager);
    try testz.expectTrue(!session.prefix_armed);
}

/// A held key that was part of a prefix sequence must not leak typematic
/// repeats into the program -- its press was withheld, so its repeats are
/// too (`Server.reportKeyRepeat` asks this).
pub fn isSwallowedKeyTracksTheKeyWhoseReleaseIsStillOwedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectTrue(!session.isSwallowedKey(.up));
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // A named key command: delivered, and still held.
    try testz.expectEqual(session.routeKey(.up, true), .manager);
    try testz.expectTrue(session.isSwallowedKey(.up));
    try testz.expectTrue(!session.isSwallowedKey(.down));
    // Released: the repeat guard lifts with it.
    try testz.expectEqual(session.routeKey(.up, false), .swallow);
    try testz.expectTrue(!session.isSwallowedKey(.up));
}

// ── Image lifecycle: destroy / update / scrollback sweep ─────────────

pub fn contextDestroyImageFreesHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try ctx.loadImage(.png, &bytes);
    try testz.expectEqual(ctx.image_bytes, bytes.len);

    try ctx.destroyImage(handle);
    try testz.expectTrue(ctx.imageInfo(handle) == null);
    try testz.expectEqual(ctx.image_bytes, 0);
    // Gone for good: a second release is an error, not a silent no-op.
    try testz.expectError(ctx.destroyImage(handle), glyphwire.ImageResourceError.UnknownImage);
}

/// The decided behavior for a destroyed image still on screen: the cell
/// keeps its dangling handle and simply renders nothing, rather than the
/// grid scan blanking it would take. See `Context.destroyImage`.
pub fn contextDestroyImageLeavesCellsDanglingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try ctx.loadImage(.png, &bytes);
    ctx.root.drawImage(handle, 0, 0, 2, 2, 48, 24, 12, 12, 1.0, .{});
    try testz.expectEqual(ctx.root.cell(0, 0).style.bg.image.handle, handle);

    try ctx.destroyImage(handle);
    try testz.expectEqual(ctx.root.cell(0, 0).style.bg.image.handle, handle);
    try testz.expectTrue(ctx.imageEntry(handle) == null);
}

pub fn contextDestroyImageRefusesIconHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const bytes = fakePngBytes(16, 16);
    const handle = try ctx.loadImage(.png, &bytes);
    const name = try alloc.dupe(u8, "status/error");
    try ctx.icons.put(name, handle);

    try testz.expectError(ctx.destroyImage(handle), glyphwire.ImageResourceError.ImageIsIcon);
    try testz.expectTrue(ctx.imageInfo(handle) != null);
}

pub fn contextUpdateImageReplacesBytesAndDimensionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const first = fakePngBytes(48, 24);
    const handle = try ctx.loadImage(.png, &first);
    try testz.expectEqual(ctx.imageEntry(handle).?.generation, 0);

    // A different size, the `.cbz` page-reader case: accepted, and the
    // handle is kept so already-drawn cells keep resolving.
    const second = fakePngBytes(100, 200);
    try ctx.updateImage(handle, .png, &second);

    const info = ctx.imageInfo(handle).?;
    try testz.expectEqual(info.width, 100);
    try testz.expectEqual(info.height, 200);
    try testz.expectEqual(ctx.imageEntry(handle).?.generation, 1);
    try testz.expectEqual(ctx.image_bytes, second.len);
}

/// A payload that doesn't match its declared format must leave the old
/// image intact rather than blanking the handle -- see `updateImage`.
pub fn contextUpdateImageRejectsBadBytesWithoutLosingOldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const good = fakePngBytes(48, 24);
    const handle = try ctx.loadImage(.png, &good);

    try testz.expectError(ctx.updateImage(handle, .jpeg, &good), glyphwire.ImageError.InvalidJpeg);

    const info = ctx.imageInfo(handle).?;
    try testz.expectEqual(info.width, 48);
    try testz.expectEqual(info.height, 24);
    try testz.expectEqual(ctx.imageEntry(handle).?.generation, 0);
}

pub fn contextUpdateImageUnknownHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const bytes = fakePngBytes(48, 24);
    try testz.expectError(ctx.updateImage(@enumFromInt(99), .png, &bytes), glyphwire.ImageResourceError.UnknownImage);
}

/// An image whose loading connection is still alive is pinned, even with
/// no cell referencing it: the client may be about to draw it.
pub fn sessionSweepKeepsPinnedImageTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImageFrom(.png, &bytes, 7);

    try testz.expectEqual(try session.sweepImages(), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);
}

/// An in-process load (the host's bundled icons) is never swept, however
/// long it goes unreferenced.
pub fn sessionSweepKeepsInProcessImageTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImage(.png, &bytes);

    try testz.expectEqual(try session.sweepImages(), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);
}

/// The whole point: a client loaded an image, drew it, and exited, and the
/// rows holding it have since scrolled off the end of the scrollback.
pub fn sessionSweepReclaimsScrolledOffImageTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // Two rows of scrollback, so a handful of newlines evicts the image.
    var root = try glyphwire.Context.init(alloc, 80, 4, 2);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImageFrom(.png, &bytes, 7);
    root.root.drawImage(handle, 0, 0, 1, 2, 48, 24, 12, 12, 1.0, .{});

    // Still on screen, and its loader has gone: pinned no longer, but
    // referenced, so the sweep must leave it.
    session.releaseImages(7);
    try testz.expectEqual(try session.sweepImages(), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);

    // Push it past the viewport *and* the two retained scrollback rows.
    for (0..10) |_| try root.root.writeText("\n", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqual(try session.sweepImages(), bytes.len);
    try testz.expectTrue(root.imageInfo(handle) == null);
    try testz.expectEqual(root.image_bytes, 0);
}

/// Scrolled out of the *viewport* but still in retained scrollback is
/// still displayed the moment the user scrolls back, so it must survive.
pub fn sessionSweepKeepsImageInRetainedScrollbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 80, 4, 20);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImageFrom(.png, &bytes, 7);
    root.root.drawImage(handle, 0, 0, 1, 2, 48, 24, 12, 12, 1.0, .{});
    session.releaseImages(7);

    // Off the viewport, but well inside the 20 retained rows.
    for (0..8) |_| try root.root.writeText("\n", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try testz.expectEqual(try session.sweepImages(), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);
}

/// A `create_context` program's cells resolve root-context handles through
/// `asset_fallback`, so marking has to span every context before any one
/// of them is swept.
pub fn sessionSweepKeepsImageReferencedFromAnotherContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 80, 4, 2);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImageFrom(.png, &bytes, 7);
    session.releaseImages(7);

    const other = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const other_ctx = session.contextPtr(other).?;
    other_ctx.root.drawImage(handle, 0, 0, 1, 2, 48, 24, 12, 12, 1.0, .{});

    try testz.expectEqual(try session.sweepImages(), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);
}

pub fn sessionSweepOnlyRunsOverBudgetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 80, 4, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bytes = fakePngBytes(48, 24);
    const handle = try root.loadImageFrom(.png, &bytes, 7);
    session.releaseImages(7);

    // Unreferenced and unpinned, but under budget -- left alone.
    try testz.expectEqual(try session.sweepImagesIfOverBudget(bytes.len * 4), 0);
    try testz.expectTrue(root.imageInfo(handle) != null);

    try testz.expectEqual(try session.sweepImagesIfOverBudget(bytes.len - 1), bytes.len);
    try testz.expectTrue(root.imageInfo(handle) == null);
}

pub fn layerOpacityRoundTripsAndClampsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(20, 5, 0);

    // Opaque until someone says otherwise.
    try testz.expectTrue((try ctx.getLayerProperty(panel, .opacity)).opacity == 1.0);

    try ctx.setLayerProperty(panel, .{ .opacity = 0.5 });
    try testz.expectTrue((try ctx.getLayerProperty(panel, .opacity)).opacity == 0.5);

    // Out of range is clamped, not rejected: a client computing a fade
    // shouldn't have to range-check before every step.
    try ctx.setLayerProperty(panel, .{ .opacity = 4.0 });
    try testz.expectTrue((try ctx.getLayerProperty(panel, .opacity)).opacity == 1.0);
    try ctx.setLayerProperty(panel, .{ .opacity = -1.0 });
    try testz.expectTrue((try ctx.getLayerProperty(panel, .opacity)).opacity == 0.0);

    // A NaN factor (a divide-by-zero upstream) leaves the layer visible
    // rather than making it vanish.
    try ctx.setLayerProperty(panel, .{ .opacity = std.math.nan(f32) });
    try testz.expectTrue((try ctx.getLayerProperty(panel, .opacity)).opacity == 1.0);
}

pub fn opacityIsDistinctFromVisibilityTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(20, 5, 0);

    // Fading a layer to nothing is not the same as hiding it: it keeps
    // its place in the stack, which is what lets it still take the mouse.
    try ctx.setLayerProperty(panel, .{ .opacity = 0.0 });
    try testz.expectTrue(ctx.layerPtr(panel).?.visible);
    try ctx.setLayerProperty(panel, .{ .visibility = false });
    try testz.expectTrue(ctx.layerPtr(panel).?.opacity == 0.0);
}

pub fn rootRefusesOpacityWritesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    // Same reason root refuses `visibility`: a root faded to 0 blanks the
    // session with no wire path back.
    try testz.expectError(ctx.setLayerProperty(null, .{ .opacity = 0.0 }), error.ReadOnlyProperty);
    try testz.expectTrue(ctx.root.opacity == 1.0);
}

pub fn opacityChangeBumpsTheRenderGenerationTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(20, 5, 0);

    // glyphwire-host bakes the factor into its cached vertex colours, so
    // a change that didn't invalidate the batch would never be drawn.
    const before = ctx.layerPtr(panel).?.renderGeneration();
    try ctx.setLayerProperty(panel, .{ .opacity = 0.25 });
    try testz.expectTrue(ctx.layerPtr(panel).?.renderGeneration() != before);
}

// ─── Layer.reflowAt ────────────────────────────────────────────────────
//
// `reflowAt` opens or closes rows in the *middle* of a layer so a
// component whose height changed (an `Outline` node toggling) can grow.
// The contract these exercise: content above the split moves, content
// below it does not, and an expand/collapse pair restores the grid.

/// The first column's grapheme at signed live-viewport row `row` --
/// negative rows reach up into scrollback. `"·"` for a row that isn't
/// retained at all, so an assertion failure reads as a position rather
/// than an error.
fn rowHead(layer: *const glyphwire.Layer, row: i64) []const u8 {
    if (row >= 0) return layer.cell(@intCast(row), 0).grapheme();
    const hist = layer.scrollbackRow(@intCast(-row - 1)) orelse return "·";
    return hist[0].grapheme();
}

/// Six single-letter rows (`a`..`f`) on a 4 x 6 layer, one per row, so
/// every row is identifiable by its first cell.
fn sixRowLayer(alloc: std.mem.Allocator, scrollback: usize) !glyphwire.Layer {
    var layer = try glyphwire.Layer.init(alloc, 4, 6, scrollback);
    errdefer layer.deinit();
    try layer.writeText("aa\nbb\ncc\ndd\nee\nff", glyphwire.default_style.fg, glyphwire.default_style.bg);
    return layer;
}

pub fn reflowAtOpensGapAboveAndLeavesRowsBelowPutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try sixRowLayer(alloc, 10);
    defer layer.deinit();

    // Expand by two rows directly below row 2 ("cc").
    try layer.reflowAt(2, 2);

    // Everything below the split is exactly where it was.
    try testz.expectEqualStr("d", rowHead(&layer, 3));
    try testz.expectEqualStr("e", rowHead(&layer, 4));
    try testz.expectEqualStr("f", rowHead(&layer, 5));

    // Two blank rows opened up for the body.
    try testz.expectEqualStr("", rowHead(&layer, 1));
    try testz.expectEqualStr("", rowHead(&layer, 2));

    // The content at and above the split rose by two, the top two rows
    // passing into scrollback rather than being lost.
    try testz.expectEqualStr("c", rowHead(&layer, 0));
    try testz.expectEqualStr("b", rowHead(&layer, -1));
    try testz.expectEqualStr("a", rowHead(&layer, -2));
    try testz.expectEqual(layer.history_len, 2);
}

pub fn reflowAtExpandThenCollapseRestoresTheGridTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try sixRowLayer(alloc, 10);
    defer layer.deinit();

    // Expand below row 2, which puts the split's own row at 0; collapsing
    // the same two rows from there is the toggle's return trip.
    try layer.reflowAt(2, 2);
    try layer.reflowAt(0, -2);

    try testz.expectEqualStr("a", rowHead(&layer, 0));
    try testz.expectEqualStr("b", rowHead(&layer, 1));
    try testz.expectEqualStr("c", rowHead(&layer, 2));
    try testz.expectEqualStr("d", rowHead(&layer, 3));
    try testz.expectEqualStr("e", rowHead(&layer, 4));
    try testz.expectEqualStr("f", rowHead(&layer, 5));
    try testz.expectEqual(layer.history_len, 0);
}

pub fn reflowAtCarriesCellStyleAcrossTheMoveTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try glyphwire.Layer.init(alloc, 4, 6, 10);
    defer layer.deinit();
    layer.setProperty(.{ .cursor = .{ .row = 4, .col = 0 } });
    try layer.writeText("zz", .{ .r = 9, .g = 8, .b = 7 }, .{ .color = .{ .r = 1, .g = 2, .b = 3 } });

    // Row 4 is below the split, so it is memcpy'd wholesale rather than
    // rewritten -- colours have to survive, not just graphemes.
    try layer.reflowAt(1, 2);

    const c = layer.cell(4, 0);
    try testz.expectEqualStr("z", c.grapheme());
    try testz.expectEqual(c.style.fg.r, 9);
    try testz.expectEqual(c.style.fg.g, 8);
    try testz.expectEqual(c.style.fg.b, 7);
    switch (c.style.bg) {
        .color => |bg| {
            try testz.expectEqual(bg.r, 1);
            try testz.expectEqual(bg.g, 2);
            try testz.expectEqual(bg.b, 3);
        },
        else => try testz.expectTrue(false),
    }
}

pub fn reflowAtCollapseWithoutHistoryTakesShortfallFromTheBottomTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    // No history to pull down from, so the gap can only close by moving
    // the content below the split *up* -- the documented degenerate case.
    var layer = try sixRowLayer(alloc, 0);
    defer layer.deinit();

    try layer.reflowAt(0, -2);

    try testz.expectEqualStr("a", rowHead(&layer, 0));
    try testz.expectEqualStr("d", rowHead(&layer, 1));
    try testz.expectEqualStr("e", rowHead(&layer, 2));
    try testz.expectEqualStr("f", rowHead(&layer, 3));
    // The two rows the below-content vacated are blanked, not stale.
    try testz.expectEqualStr("", rowHead(&layer, 4));
    try testz.expectEqualStr("", rowHead(&layer, 5));
}

pub fn reflowAtWithoutScrollbackEvictsTheTopRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try sixRowLayer(alloc, 0);
    defer layer.deinit();

    try layer.reflowAt(2, 2);

    // Same shape as the scrollback case, except "aa"/"bb" are simply gone
    // -- there is no ring to catch them, exactly as for ordinary output.
    try testz.expectEqualStr("c", rowHead(&layer, 0));
    try testz.expectEqualStr("", rowHead(&layer, 1));
    try testz.expectEqualStr("", rowHead(&layer, 2));
    try testz.expectEqualStr("d", rowHead(&layer, 3));
    try testz.expectEqualStr("f", rowHead(&layer, 5));
    try testz.expectEqual(layer.history_len, 0);
}

pub fn reflowAtIsANoOpOnTheAltScreenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try sixRowLayer(alloc, 10);
    defer layer.deinit();

    // The alt buffer has no scrollback, so there is nowhere for displaced
    // rows to go and the whole operation stands down.
    try layer.writeText("\x1b[?1049h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    layer.setProperty(.{ .cursor = .{ .row = 0, .col = 0 } });
    try layer.writeText("pp\nqq\nrr", glyphwire.default_style.fg, glyphwire.default_style.bg);

    try layer.reflowAt(0, 2);

    try testz.expectEqualStr("p", rowHead(&layer, 0));
    try testz.expectEqualStr("q", rowHead(&layer, 1));
    try testz.expectEqualStr("r", rowHead(&layer, 2));
}

pub fn reflowAtWithZeroDeltaChangesNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var layer = try sixRowLayer(alloc, 10);
    defer layer.deinit();

    try layer.reflowAt(3, 0);

    try testz.expectEqualStr("a", rowHead(&layer, 0));
    try testz.expectEqualStr("f", rowHead(&layer, 5));
    try testz.expectEqual(layer.history_len, 0);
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
