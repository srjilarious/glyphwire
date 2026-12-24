// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");

// The engine-free pieces of glyphwire-host, reached through the
// `host_support` module (see build.zig) -- no window, no GL. The engine
// backend's own tests live in `host_eng_tests.zig`.
const glyphwire = @import("glyphwire");
const hs = @import("host_support");
const dividerconf = @import("dividerconf");
const geometry = hs.geometry;
const config = hs.config;
const system_font = hs.system_font;
const key_repeat = hs.key_repeat;
const redraw = hs.redraw;
const modal_list = hs.modal_list;

// ─── modal_list ───────────────────────────────────────────────────────

pub fn modalListLayoutCentresAndFramesTheListTest(_: std.Io, _: std.mem.Allocator) !void {
    const rows = [_]modal_list.Row{ .{ .text = "shell", .tag = "  (current)" }, .{ .text = "zoe main.zig" } };
    const view: modal_list.View = .{ .pane = @enumFromInt(0), .title = "Switch to", .foot = "Enter switch  Esc close", .rows = &rows, .selected = 1 };
    const lay = modal_list.layout(.{ .row = 0, .col = 0, .rows = 30, .cols = 80 }, view).?;
    // Title, both rows, footer; the frame one cell out all round.
    try testz.expectEqual(lay.content.rows, 4);
    try testz.expectEqual(lay.visible, 2);
    try testz.expectEqual(lay.first, 0);
    try testz.expectEqual(lay.frame.rows, lay.content.rows + 2);
    try testz.expectEqual(lay.frame.cols, lay.content.cols + 2);
    try testz.expectEqual(lay.content.row, lay.frame.row + 1);
    // Wide enough for the longest line (the footer) plus a margin.
    try testz.expectEqual(lay.content.cols, "Enter switch  Esc close".len + 2);
    // Centred across.
    try testz.expectEqual(lay.frame.col, (80 - lay.frame.cols) / 2);
}

pub fn modalListLayoutScrollsToTheSelectionTest(_: std.Io, _: std.mem.Allocator) !void {
    var rows: [20]modal_list.Row = undefined;
    for (&rows) |*r| r.* = .{ .text = "theme" };
    const view: modal_list.View = .{ .pane = @enumFromInt(0), .title = "Theme", .foot = "", .rows = &rows, .selected = 15 };
    // A 10-row pane fits 6 entries.
    const lay = modal_list.layout(.{ .row = 5, .col = 40, .rows = 10, .cols = 40 }, view).?;
    try testz.expectEqual(lay.visible, 6);
    try testz.expectEqual(lay.first, 10);
    // Inside the pane.
    try testz.expectTrue(lay.frame.row >= 5 and lay.frame.row + lay.frame.rows <= 15);
    try testz.expectTrue(lay.frame.col >= 40 and lay.frame.col + lay.frame.cols <= 80);
    // Too small for a frame at all.
    try testz.expectTrue(modal_list.layout(.{ .rows = 4, .cols = 40 }, view) == null);
}

/// A keyboard for `modal_list.readAction`: the keys pressed this frame
/// and the keys whose typematic repeat fired, by name, and the
/// modifiers held.
const FakeKeyboard = struct {
    down: []const []const u8 = &.{},
    repeats: []const []const u8 = &.{},
    shift_held: bool = false,
    ctrl_held: bool = false,

    fn has(list: []const []const u8, name: []const u8) bool {
        for (list) |k| {
            if (std.mem.eql(u8, k, name)) return true;
        }
        return false;
    }
    pub fn pressed(self: FakeKeyboard, comptime key: @EnumLiteral()) bool {
        return has(self.down, @tagName(key));
    }
    pub fn repeated(self: FakeKeyboard, comptime key: @EnumLiteral()) bool {
        return has(self.repeats, @tagName(key));
    }
    pub fn shift(self: FakeKeyboard) bool {
        return self.shift_held;
    }
    pub fn ctrl(self: FakeKeyboard) bool {
        return self.ctrl_held;
    }
    pub fn alt(_: FakeKeyboard) bool {
        return false;
    }
    pub fn super(_: FakeKeyboard) bool {
        return false;
    }
};

fn expectAction(kb: FakeKeyboard, want: modal_list.Action) !void {
    try testz.expectTrue(std.meta.eql(modal_list.readAction(kb, false), want));
}

pub fn modalListLabelsRunDigitsThenFreeLettersTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(modal_list.label(0).?, '1');
    try testz.expectEqual(modal_list.label(8).?, '9');
    try testz.expectEqual(modal_list.label(9).?, 'a');
    // j, k and n already mean something in the dialogs, h, v and m too (the
    // context switcher's split-out and move).
    for (modal_list.labels) |c| {
        try testz.expectTrue(c != 'j' and c != 'k' and c != 'n' and c != 'h' and c != 'v' and c != 'm');
    }
    try testz.expectTrue(modal_list.label(modal_list.labels.len) == null);
}

pub fn modalListReadActionPicksByLabelTest(_: std.Io, _: std.mem.Allocator) !void {
    try expectAction(.{ .down = &.{"three"} }, .{ .pick = 2 });
    try expectAction(.{ .down = &.{"kp_1"} }, .{ .pick = 0 });
    try expectAction(.{ .down = &.{"a"} }, .{ .pick = 9 });
    // l follows i: j and k are skipped, and h before them.
    try expectAction(.{ .down = &.{"l"} }, .{ .pick = 17 });
    // m moves a program to another pane, h and v split one out.
    try expectAction(.{ .down = &.{"m"} }, .none);
    try expectAction(.{ .down = &.{"h"} }, .none);
    try expectAction(.{ .down = &.{"z"} }, .{ .pick = modal_list.labels.len - 1 });
    // j still moves rather than picking.
    try expectAction(.{ .down = &.{"j"} }, .{ .move = 1 });
    // A chord is not a label.
    try expectAction(.{ .down = &.{"a"}, .ctrl_held = true }, .none);
}

pub fn modalListReadActionMovesOnRepeatTest(_: std.Io, _: std.mem.Allocator) !void {
    try expectAction(.{ .repeats = &.{"down"} }, .{ .move = 1 });
    try expectAction(.{ .repeats = &.{"up"} }, .{ .move = -1 });
    try expectAction(.{ .repeats = &.{"k"} }, .{ .move = -1 });
    try expectAction(.{ .repeats = &.{"tab"}, .shift_held = true }, .{ .move = -1 });
    // A repeat never picks or closes: only the movement keys keep firing.
    try expectAction(.{ .repeats = &.{ "a", "escape", "enter" } }, .none);
}

pub fn themeNamesPutsConfigThemesFirstOnceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const customs = [_]glyphwire.theme.Custom{
        .{ .name = "mine", .base = "nord" },
        // Shadows the built-in: listed once, here.
        .{ .name = "dracula", .base = "dracula" },
        // Defined twice: once.
        .{ .name = "mine", .base = "monokai" },
        // A base that never reaches a built-in can't be picked.
        .{ .name = "broken", .base = "nowhere" },
    };
    const names = try modal_list.themeNames(alloc, &customs);
    defer alloc.free(names);
    try testz.expectEqualStr(names[0], "mine");
    try testz.expectEqualStr(names[1], "dracula");
    try testz.expectEqual(names.len, 2 + glyphwire.theme.builtins.len - 1);
    for (names, 0..) |n, i| {
        try testz.expectFalse(std.mem.eql(u8, n, "broken"));
        for (names[i + 1 ..]) |other| try testz.expectFalse(std.mem.eql(u8, n, other));
    }
}

/// The command palette's dialog keeps its size while its list shrinks,
/// down to no pickable row at all.
pub fn modalListLayoutHoldsItsMinimumSizeTest(_: std.Io, _: std.mem.Allocator) !void {
    const area: modal_list.Rect = .{ .rows = 30, .cols = 80 };
    const rows = [_]modal_list.Row{ .{ .text = "Change Theme", .chord = "Super+F10" }, .{ .text = "Save" } };
    // Text, gap and chord; no label columns.
    const cols = modal_list.width(&rows);
    try testz.expectEqual(cols, "Change Theme".len + 3 + "Super+F10".len);

    var view: modal_list.View = .{ .pane = @enumFromInt(0), .title = "", .foot = "", .rows = &rows, .selected = 0, .labelled = false, .min_cols = cols, .min_rows = 9 };
    const full = modal_list.layout(area, view).?;
    try testz.expectEqual(full.content.cols, cols + 2);
    try testz.expectEqual(full.visible, 9);

    view.rows = rows[1..];
    view.selected = null;
    try testz.expectTrue(std.meta.eql(modal_list.layout(area, view).?, full));
}

pub fn modalListQueryScrollsToTheCaretTest(_: std.Io, _: std.mem.Allocator) !void {
    const short: modal_list.Query = .{ .text = "dim", .caret = 1 };
    try testz.expectEqualStr(short.visible(10).text, "dim");
    try testz.expectEqual(short.visible(10).caret_col, 1);
    // The caret at the end needs a column of its own.
    const long: modal_list.Query = .{ .text = "abcdefgh", .caret = 8 };
    try testz.expectEqualStr(long.visible(5).text, "efgh");
    try testz.expectEqual(long.visible(5).caret_col, 4);
    // Wide characters scroll whole.
    const wide: modal_list.Query = .{ .text = "日本語", .caret = 9 };
    try testz.expectEqualStr(wide.visible(4).text, "語");
    try testz.expectEqual(wide.visible(4).caret_col, 2);
}

// ─── commands ─────────────────────────────────────────────────────────

pub fn hostCommandsListTheirChordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var list = try hs.commands.buildList(alloc, .{ .theme_switcher = config.theme_switcher_default });
    defer list.deinit();
    try list.refilter();
    // Nothing typed: the order of the enum, dimming first.
    try testz.expectEqualStr(list.selected().?.label, "Toggle Pane Dimming");
    try testz.expectEqualStr(list.selected().?.chord, "");
    for (list.commands.items) |c| {
        const cmd: hs.commands.Command = @enumFromInt(c.id);
        switch (cmd) {
            .changeTheme => try testz.expectEqualStr(c.chord, "Super+F10"),
            // Turned off, so no key to show.
            .switchContext => try testz.expectEqualStr(c.chord, ""),
            // Not listed without `profile = true`.
            .toggleProfilerHud, .toggleForcedRedraw => try testz.expectTrue(false),
            else => {},
        }
    }
    _ = try list.query.insert(alloc, "dimm");
    try list.refilter();
    try testz.expectEqual(list.matchCount(), 1);
    try testz.expectEqual(list.selected().?.id, @intFromEnum(hs.commands.Command.togglePaneDimming));

    var profiling = try hs.commands.buildList(alloc, .{ .profiling = true });
    defer profiling.deinit();
    try testz.expectEqual(profiling.commands.items.len, hs.commands.count);
}

pub fn commandPaletteKeyConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    try testz.expectTrue(std.meta.eql(parse(arena, alloc, "config = {}").command_palette, config.parseChord("super+shift+p")));
    try testz.expectEqual(parse(arena, alloc, "config = { command_palette_key = \"super+f9\" }").command_palette.?.key, .F9);
    try testz.expectTrue(parse(arena, alloc, "config = { command_palette_key = false }").command_palette == null);
}

// ─── geometry.intersect ───────────────────────────────────────────────

pub fn intersectKeepsTheOverlapTest(_: std.Io, _: std.mem.Allocator) !void {
    // A layer hanging off its pane's top-left corner is cut to the pane.
    const pane: geometry.RectPx = .{ .x = 100, .y = 50, .w = 400, .h = 300 };
    const layer: geometry.RectPx = .{ .x = 80, .y = 30, .w = 100, .h = 100 };
    const r = geometry.intersect(pane, layer);
    try testz.expectEqual(r.x, 100.0);
    try testz.expectEqual(r.y, 50.0);
    try testz.expectEqual(r.w, 80.0);
    try testz.expectEqual(r.h, 80.0);

    // One wholly inside the other is itself.
    const inner: geometry.RectPx = .{ .x = 120, .y = 60, .w = 10, .h = 20 };
    const same = geometry.intersect(pane, inner);
    try testz.expectEqual(same.x, 120.0);
    try testz.expectEqual(same.w, 10.0);
    try testz.expectEqual(same.h, 20.0);
}

pub fn intersectOfDisjointRectsIsEmptyTest(_: std.Io, _: std.mem.Allocator) !void {
    const a: geometry.RectPx = .{ .x = 0, .y = 0, .w = 50, .h = 50 };
    const b: geometry.RectPx = .{ .x = 60, .y = 10, .w = 50, .h = 50 };
    const r = geometry.intersect(a, b);
    try testz.expectEqual(r.w, 0.0);
    try testz.expectTrue(!r.contains(60, 20));
}

// ─── geometry.resizeEdge* ─────────────────────────────────────────────

pub fn resizeEdgeBandSitsOnTheLayersTopTest(_: std.Io, _: std.mem.Allocator) !void {
    const rect: geometry.RectPx = .{ .x = 0, .y = 200, .w = 640, .h = 160 };
    const band = geometry.resizeEdgeBand(rect, .top);
    // Over the layer's own first row, full width, a few pixels thick.
    try testz.expectEqual(band.y, 200.0);
    try testz.expectEqual(band.w, 640.0);
    try testz.expectEqual(band.h, geometry.resize_edge_px);
    // The grab target reaches past it both ways.
    const grab = geometry.resizeEdgeHit(rect, .top);
    try testz.expectTrue(grab.contains(10, 200 - geometry.resize_edge_slop_px));
    try testz.expectTrue(grab.contains(10, 200 + geometry.resize_edge_px + geometry.resize_edge_slop_px - 1));
    try testz.expectFalse(grab.contains(10, 200 - geometry.resize_edge_slop_px - 1));
    try testz.expectFalse(grab.contains(10, 220));
}

pub fn resizeEdgeBandSitsOnTheNamedSideTest(_: std.Io, _: std.mem.Allocator) !void {
    const rect: geometry.RectPx = .{ .x = 100, .y = 50, .w = 400, .h = 300 };

    // A bottom edge sits inside the layer's last row.
    const bottom = geometry.resizeEdgeBand(rect, .bottom);
    try testz.expectEqual(bottom.y, 350 - geometry.resize_edge_px);
    try testz.expectEqual(bottom.w, 400.0);

    // Side edges run the full height, inside the edge column.
    const left = geometry.resizeEdgeBand(rect, .left);
    try testz.expectEqual(left.x, 100.0);
    try testz.expectEqual(left.w, geometry.resize_edge_px);
    try testz.expectEqual(left.h, 300.0);
    // A right edge sits just outside, clear of the layer's scrollbar,
    // and only grabs outward.
    const right = geometry.resizeEdgeBand(rect, .right);
    try testz.expectEqual(right.x, 500.0);
    const right_grab = geometry.resizeEdgeHit(rect, .right);
    try testz.expectFalse(right_grab.contains(499, 60));
    try testz.expectTrue(right_grab.contains(500 + geometry.resize_edge_px + geometry.resize_edge_slop_px - 1, 60));

    // A side edge's slop widens it sideways, not up and down.
    const grab = geometry.resizeEdgeHit(rect, .left);
    try testz.expectTrue(grab.contains(100 - geometry.resize_edge_slop_px, 60));
    try testz.expectFalse(grab.contains(100 - geometry.resize_edge_slop_px - 1, 60));
    try testz.expectFalse(grab.contains(110, 40));

    // No edge, nothing to grab.
    const none = geometry.resizeEdgeHit(rect, .none);
    try testz.expectFalse(none.contains(100, 50));
}

// ─── geometry.scrollbarGeom ───────────────────────────────────────────

pub fn scrollbarGeomNoHistoryFillsTrackTest(_: std.Io, _: std.mem.Allocator) !void {
    // No scrollback: the thumb is the whole track, flush at the top, and
    // the bar sits `scrollbar_width_px` in from the right edge.
    const g = geometry.scrollbarGeom(800, 400, 0, 100, 0);
    try testz.expectEqual(g.left, 788.0);
    try testz.expectEqual(g.track_h, 400.0);
    try testz.expectEqual(g.thumb_h, 400.0);
    try testz.expectEqual(g.thumb_top, 0.0);
}

pub fn scrollbarGeomLiveTailThumbFlushBottomTest(_: std.Io, _: std.mem.Allocator) !void {
    // 300 rows of history, 100 visible, viewing the live tail: the thumb
    // is 1/4 of the track and pinned to the bottom.
    const g = geometry.scrollbarGeom(800, 400, 300, 100, 0);
    try testz.expectEqual(g.thumb_h, 100.0);
    try testz.expectEqual(g.thumb_top, 300.0); // track_h - thumb_h
}

pub fn scrollbarGeomOldestRowThumbFlushTopTest(_: std.Io, _: std.mem.Allocator) !void {
    // Same buffer, scrolled all the way back: thumb flush to the top.
    const g = geometry.scrollbarGeom(800, 400, 300, 100, 300);
    try testz.expectEqual(g.thumb_h, 100.0);
    try testz.expectEqual(g.thumb_top, 0.0);
}

pub fn scrollbarGeomDeepHistoryClampsThumbToMinTest(_: std.Io, _: std.mem.Allocator) !void {
    // A very deep scrollback would give a sub-pixel thumb; it's clamped
    // up to `scrollbar_min_thumb_px` and its top is clamped into the
    // track.
    const g = geometry.scrollbarGeom(800, 400, 10_000, 100, 0);
    try testz.expectEqual(g.thumb_h, 24.0);
    try testz.expectEqual(g.thumb_top, 376.0); // track_h - thumb_h
}

pub fn paneScrollbarFromARingSitsAtTheTailTest(_: std.Io, _: std.mem.Allocator) !void {
    // What `Layer.scrollbarState` now reports for a terminal-style layer
    // (a `gmux` pane, `gw-shell --embed`'s panel): its scrollback, in a
    // viewport offset's sense. 30 rows of history under a 10-row pane,
    // viewing the live tail -- so the thumb is a quarter of the track and
    // pinned to the bottom, exactly as the window's own bar shows the
    // root layer's ring.
    const rect: geometry.RectPx = .{ .x = 0, .y = 0, .w = 200, .h = 400 };
    const live = geometry.paneScrollbars(rect, .{
        .vertical = true,
        .horizontal = false,
        .row = 30,
        .col = 0,
        .max_row = 30,
        .max_col = 0,
    }, 20, 10);
    const v = live.vertical.?;
    try testz.expectEqual(v.thumb.h, 100.0);
    try testz.expectEqual(v.thumb.y, 300.0);

    // Scrolled all the way back: flush to the top.
    const back = geometry.paneScrollbars(rect, .{
        .vertical = true,
        .horizontal = false,
        .row = 0,
        .col = 0,
        .max_row = 30,
        .max_col = 0,
    }, 20, 10);
    try testz.expectEqual(back.vertical.?.thumb.y, 0.0);

    // An empty ring draws no bar at all, the same as a pane with no
    // viewport slack.
    const empty = geometry.paneScrollbars(rect, .{
        .vertical = true,
        .horizontal = false,
        .row = 0,
        .col = 0,
        .max_row = 0,
        .max_col = 0,
    }, 20, 10);
    try testz.expectTrue(empty.vertical == null);
}

// ─── geometry.cellFromPixel ──────────────────────────────────────────

/// `cellFromPixel` reads the module-level cell/grid globals; set a known
/// layout before each case (no other test in the suite touches these).
fn setGrid(cell_w: i32, cell_h: i32, cols: usize, rows: usize) void {
    geometry.cell_w = cell_w;
    geometry.cell_h = cell_h;
    geometry.grid_cols = cols;
    geometry.grid_rows = rows;
}

pub fn cellFromPixelSubtractsContentPadTest(_: std.Io, _: std.mem.Allocator) !void {
    setGrid(10, 20, 100, 50);
    // x == content_pad_px lands on column 0, not -1.
    const c = geometry.cellFromPixel(2, 0);
    try testz.expectEqual(c.col, 0);
    try testz.expectEqual(c.row, 0);
}

pub fn cellFromPixelMapsInteriorPixelTest(_: std.Io, _: std.mem.Allocator) !void {
    setGrid(10, 20, 100, 50);
    const c = geometry.cellFromPixel(23, 45);
    try testz.expectEqual(c.col, 2); // (23 - 2) / 10 = 2.1
    try testz.expectEqual(c.row, 2); // 45 / 20 = 2.25
}

pub fn cellFromPixelClampsBelowZeroTest(_: std.Io, _: std.mem.Allocator) !void {
    setGrid(10, 20, 100, 50);
    const c = geometry.cellFromPixel(0, 0); // (0 - 2) / 10 is negative
    try testz.expectEqual(c.col, 0);
    try testz.expectEqual(c.row, 0);
}

pub fn cellFromPixelClampsToGridBoundsTest(_: std.Io, _: std.mem.Allocator) !void {
    setGrid(10, 20, 100, 50);
    const c = geometry.cellFromPixel(100_000, 100_000);
    try testz.expectEqual(c.col, 99); // grid_cols - 1
    try testz.expectEqual(c.row, 49); // grid_rows - 1
}

// ─── config.clamp* ───────────────────────────────────────────────────

pub fn clampFontSizeBoundsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.clampFontSize(4), config.min_font_size);
    try testz.expectEqual(config.clampFontSize(1000), config.max_font_size);
    try testz.expectEqual(config.clampFontSize(20), 20.0);
}

pub fn clampBlinkMsBoundsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.clampBlinkMs(50), config.cursor_blink_ms_min);
    try testz.expectEqual(config.clampBlinkMs(9000), config.cursor_blink_ms_max);
    try testz.expectEqual(config.clampBlinkMs(530), 530.0);
}

pub fn clampGridColsRowsFloorTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.clampGridCols(2), @as(usize, geometry.min_grid_cols));
    try testz.expectEqual(config.clampGridCols(200), @as(usize, 200));
    try testz.expectEqual(config.clampGridRows(1), @as(usize, geometry.min_grid_rows));
    try testz.expectEqual(config.clampGridRows(50), @as(usize, 50));
}

pub fn clampScrollbackCeilingTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.clampScrollback(9_999_999), @as(usize, config.scrollback_rows_max));
    try testz.expectEqual(config.clampScrollback(1000), @as(usize, 1000));
}

pub fn parseChordReadsModifiersAndKeyInAnyCaseTest(_: std.Io, _: std.mem.Allocator) !void {
    const sf12 = config.parseChord("super+f12").?;
    try testz.expectEqual(sf12.key, .F12);
    try testz.expectTrue(sf12.super);
    try testz.expectFalse(sf12.ctrl or sf12.alt or sf12.shift);

    // The switcher's default is Super+Tab.
    try testz.expectTrue(std.meta.eql(config.parseChord("super+tab").?, config.context_switcher_default));

    const cat = config.parseChord("Ctrl + Alt + Tab").?;
    try testz.expectEqual(cat.key, .tab);
    try testz.expectTrue(cat.ctrl and cat.alt);
    try testz.expectFalse(cat.super);

    try testz.expectTrue(config.parseChord("win+grave_accent").?.super);
    try testz.expectTrue(config.parseChord("f12").?.matches(false, false, false, false));
    // The same grammar as every program's `keys`, aliases included.
    try testz.expectEqual(config.parseChord("super+esc").?.key, .escape);
    try testz.expectEqual(config.parseChord("ctrl+1").?.key, .one);
}

/// `fullscreen_key` reads like the switchers' chords (Super+F11 unless
/// set, `false` turns it off, a bad chord keeps the default), and
/// `fullscreen` is off unless set.
pub fn fullscreenConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}");
    try testz.expectTrue(std.meta.eql(none.fullscreen_key.?, config.fullscreen_default));
    try testz.expectFalse(none.start_fullscreen);

    const set = parse(arena, alloc, "config = { fullscreen_key = \"f11\", fullscreen = true }");
    try testz.expectEqual(set.fullscreen_key.?.key, .F11);
    try testz.expectFalse(set.fullscreen_key.?.super);
    try testz.expectTrue(set.start_fullscreen);

    try testz.expectTrue(parse(arena, alloc, "config = { fullscreen_key = false }").fullscreen_key == null);
    const bad = parse(arena, alloc, "config = { fullscreen_key = \"super+\" }");
    try testz.expectTrue(std.meta.eql(bad.fullscreen_key.?, config.fullscreen_default));
}

/// `Chord.hits` is the key and exactly its modifiers: what decides both
/// the fullscreen toggle and which presses are swallowed.
pub fn chordHitsExactModifiersTest(_: std.Io, _: std.mem.Allocator) !void {
    const c = config.fullscreen_default;
    try testz.expectTrue(c.hits(.F11, false, false, false, true));
    try testz.expectFalse(c.hits(.F11, false, false, false, false)); // plain F11 is the program's
    try testz.expectFalse(c.hits(.F11, false, false, true, true)); // an extra modifier
    try testz.expectFalse(c.hits(.F10, false, false, false, true));
}

pub fn parseChordRejectsMalformedChordsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(config.parseChord("") == null);
    try testz.expectTrue(config.parseChord("super+") == null);
    try testz.expectTrue(config.parseChord("super") == null); // no key
    try testz.expectTrue(config.parseChord("a+b") == null); // two keys
    try testz.expectTrue(config.parseChord("hyper+f12") == null);
    try testz.expectTrue(config.parseChord("super+unknown") == null);
}

pub fn cursorShapeFromStrTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.cursorShapeFromStr("block").?, .block);
    try testz.expectEqual(config.cursorShapeFromStr("underline").?, .underline);
    try testz.expectTrue(config.cursorShapeFromStr("diamond") == null);
}

pub fn bundledFontRelPathAcceptsLegacyAssetsPrefixForAnySlotTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(config.bundledFontRelPath("NotoSansCJK-Regular.ttc", config.font_path_default).?, "NotoSansCJK-Regular.ttc");
    try testz.expectEqualStr(config.bundledFontRelPath("assets/NotoSansCJK-Regular.ttc", config.font_fallback_default).?, "NotoSansCJK-Regular.ttc");
    try testz.expectTrue(config.bundledFontRelPath("Noto Sans Mono", config.font_fallback_default) == null);
}

/// `font_fallback` takes one font or a list; neither (or an empty list)
/// keeps the default, so the primary never stands alone.
pub fn fontFallbackTakesOneFontOrAListTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}");
    try testz.expectEqual(none.font.fallbacks.len, 1);
    try testz.expectEqualStr(none.font.fallbacks[0], config.font_fallback_default);

    const one = parse(arena, alloc, "config = { font_fallback = \"Noto Sans CJK JP\" }");
    try testz.expectEqual(one.font.fallbacks.len, 1);
    try testz.expectEqualStr(one.font.fallbacks[0], "Noto Sans CJK JP");

    const list = parse(arena, alloc, "config = { font_fallback = { \"a.ttc\", \"Adwaita Mono\" } }");
    try testz.expectEqual(list.font.fallbacks.len, 2);
    try testz.expectEqualStr(list.font.fallbacks[0], "a.ttc");
    try testz.expectEqualStr(list.font.fallbacks[1], "Adwaita Mono");

    const empty = parse(arena, alloc, "config = { font_fallback = {} }");
    try testz.expectEqualStr(empty.font.fallbacks[0], config.font_fallback_default);
}

/// `default_program` takes one program or an argv list, and is `gmux`
/// when unset. `false`, an empty list or an empty string leave it empty,
/// which is the shell's own prompt. A lone string is never split on
/// spaces.
pub fn defaultProgramTakesOneProgramOrAListTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const unset = parse(arena, alloc, "config = {}").default_program;
    try testz.expectEqual(unset.len, 1);
    try testz.expectEqualStr(unset[0], "gmux");
    try testz.expectEqual(parse(arena, alloc, "config = { default_program = false }").default_program.len, 0);
    try testz.expectEqual(parse(arena, alloc, "config = { default_program = \"\" }").default_program.len, 0);
    // `true` is no program: the default stands.
    try testz.expectEqual(parse(arena, alloc, "config = { default_program = true }").default_program.len, 1);

    const one = parse(arena, alloc, "config = { default_program = \"gmux\" }");
    try testz.expectEqual(one.default_program.len, 1);
    try testz.expectEqualStr(one.default_program[0], "gmux");

    const spaced = parse(arena, alloc, "config = { default_program = \"/opt/my apps/gmux\" }");
    try testz.expectEqual(spaced.default_program.len, 1);
    try testz.expectEqualStr(spaced.default_program[0], "/opt/my apps/gmux");

    const list = parse(arena, alloc, "config = { default_program = { \"zoe\", \"notes.md\" } }");
    try testz.expectEqual(list.default_program.len, 2);
    try testz.expectEqualStr(list.default_program[0], "zoe");
    try testz.expectEqualStr(list.default_program[1], "notes.md");

    try testz.expectEqual(parse(arena, alloc, "config = { default_program = {} }").default_program.len, 0);
}

/// `max_image_side` / `max_image_pixels` set the image limits, clamped to
/// the ceilings stb_image is built with; unset keeps the defaults.
pub fn maxImageKeysSetTheImageLimitsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;
    const Limits = glyphwire.ImageLimits;

    const def = parse(arena, alloc, "config = {}").image_limits;
    try testz.expectEqual(def.max_side, (Limits{}).max_side);
    try testz.expectEqual(def.max_pixels, (Limits{}).max_pixels);

    const set = parse(arena, alloc, "config = { max_image_side = 4096, max_image_pixels = 1000000 }").image_limits;
    try testz.expectEqual(set.max_side, 4096);
    try testz.expectEqual(set.max_pixels, 1000000);

    const big = parse(arena, alloc, "config = { max_image_side = 999999, max_image_pixels = 1e15 }").image_limits;
    try testz.expectEqual(big.max_side, Limits.ceiling_side);
    try testz.expectEqual(big.max_pixels, Limits.ceiling_pixels);
}

pub fn fontEmojiDefaultsOnTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testz.expectTrue(hs.config_load.parseSource(arena, alloc, "config = {}").font.emoji);
    try testz.expectFalse(hs.config_load.parseSource(arena, alloc, "config = { font_emoji = false }").font.emoji);
}

pub fn fontSystemFallbackDefaultsOnTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testz.expectTrue(hs.config_load.parseSource(arena, alloc, "config = {}").font.system_fallback);
    try testz.expectFalse(hs.config_load.parseSource(arena, alloc, "config = { font_system_fallback = false }").font.system_fallback);
}

// ─── pane_dim ─────────────────────────────────────────────────────────

/// Dimming defaults to the panes you aren't typing in plus every pane of
/// an unfocused window, 20% toward the background; each key overrides its own part, and a percent out of
/// range is clamped.
pub fn paneDimConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}").pane_dim;
    try testz.expectTrue(none.inactive);
    try testz.expectTrue(none.unfocused_window);
    try testz.expectEqual(none.percent, 20);
    try testz.expectTrue(none.toward == .background);

    const set = parse(arena, alloc,
        \\config = { pane_dim_inactive = true, pane_dim_unfocused_window = false,
        \\  pane_dim_percent = 12.5, pane_dim_toward = "black" }
    ).pane_dim;
    try testz.expectTrue(set.toward == .black);
    try testz.expectTrue(set.inactive);
    try testz.expectFalse(set.unfocused_window);
    try testz.expectEqual(set.percent, 12.5);

    const high = parse(arena, alloc, "config = { pane_dim_percent = 300 }").pane_dim;
    try testz.expectEqual(high.percent, hs.pane_dim.percent_max);
    const low = parse(arena, alloc, "config = { pane_dim_percent = -4 }").pane_dim;
    try testz.expectEqual(low.percent, hs.pane_dim.percent_min);

    const bad = parse(arena, alloc, "config = { pane_dim_toward = \"grey\" }").pane_dim;
    try testz.expectTrue(bad.toward == .background);
}

/// Which panes are washed, for each combination of the two switches, and
/// that a percent of 0 or both switches off is no dimming at all.
pub fn paneDimAlphaTest(_: std.Io, _: std.mem.Allocator) !void {
    const alpha = hs.pane_dim.alpha;
    const pct: f32 = 10;

    // A window without focus only, and every pane in it.
    const window: hs.pane_dim.Config = .{ .inactive = false, .percent = pct };
    try testz.expectEqual(alpha(window, true, true), 0);
    try testz.expectEqual(alpha(window, false, true), 0);
    try testz.expectEqual(alpha(window, true, false), 0.1);
    try testz.expectEqual(alpha(window, false, false), 0.1);

    // Inactive panes only: window focus doesn't matter.
    const inactive: hs.pane_dim.Config = .{ .inactive = true, .unfocused_window = false, .percent = pct };
    try testz.expectEqual(alpha(inactive, true, true), 0);
    try testz.expectEqual(alpha(inactive, true, false), 0);
    try testz.expectEqual(alpha(inactive, false, true), 0.1);
    try testz.expectEqual(alpha(inactive, false, false), 0.1);

    // Both (the default): the focused pane joins the rest once the
    // window loses focus.
    const both: hs.pane_dim.Config = .{ .percent = pct };
    try testz.expectEqual(alpha(both, true, true), 0);
    try testz.expectEqual(alpha(both, false, true), 0.1);
    try testz.expectEqual(alpha(both, true, false), 0.1);

    const off: hs.pane_dim.Config = .{ .inactive = false, .unfocused_window = false };
    try testz.expectEqual(alpha(off, false, false), 0);
    const zero: hs.pane_dim.Config = .{ .inactive = true, .percent = 0 };
    try testz.expectEqual(alpha(zero, false, false), 0);
}

/// The palette's toggle: off, then back to exactly what was configured;
/// with nothing configured, on means the inactive panes.
pub fn paneDimToggledTest(_: std.Io, _: std.mem.Allocator) !void {
    const Config = hs.pane_dim.Config;
    const toggled = hs.pane_dim.toggled;

    const set: Config = .{ .inactive = false, .percent = 35, .toward = .black };
    const off = toggled(set, set);
    try testz.expectFalse(off.dims());
    try testz.expectEqual(hs.pane_dim.alpha(off, false, false), 0);
    try testz.expectTrue(std.meta.eql(toggled(off, set), set));

    const none: Config = .{ .inactive = false, .unfocused_window = false, .percent = 40 };
    const on = toggled(none, none);
    try testz.expectTrue(on.inactive and !on.unfocused_window);
    try testz.expectEqual(on.percent, 40);
    try testz.expectFalse(toggled(on, none).dims());

    const zero: Config = .{ .percent = 0 };
    try testz.expectFalse(zero.dims());
    try testz.expectEqual(toggled(zero, zero).percent, hs.pane_dim.percent_default);
}

// ─── pane_focus ───────────────────────────────────────────────────────

/// The highlight defaults to a 2-second pulse between the two theme
/// roles; each key overrides its own part, and a bad value keeps the
/// default.
pub fn paneFocusConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}").pane_focus;
    try testz.expectTrue(none.mode == .pulse);
    try testz.expectEqual(none.pulse_ms, 2000);
    try testz.expectTrue(none.color.role == .pane_focus);
    try testz.expectTrue(none.pulse_color.role == .pane_focus_pulse);

    const set = parse(arena, alloc,
        \\config = { pane_focus_highlight = "solid", pane_focus_color = "#ff8000",
        \\  pane_focus_pulse_color = "bright_red", pane_focus_pulse_seconds = 1.5 }
    ).pane_focus;
    try testz.expectTrue(set.mode == .solid);
    try testz.expectEqual(set.color.rgb.r, 0xff);
    try testz.expectEqual(set.color.rgb.g, 0x80);
    try testz.expectTrue(set.pulse_color == .slot);
    try testz.expectEqual(set.pulse_ms, 1500);

    const off = parse(arena, alloc, "config = { pane_focus_highlight = \"none\", pane_focus_color = \"accent\" }").pane_focus;
    try testz.expectTrue(off.mode == .none);
    try testz.expectTrue(off.color.role == .accent);

    const bad = parse(arena, alloc, "config = { pane_focus_highlight = \"glow\", pane_focus_color = \"nope\" }").pane_focus;
    try testz.expectTrue(bad.mode == .pulse);
    try testz.expectTrue(bad.color.role == .pane_focus);

    // Clamped, not ignored: a too-fast pulse is slowed to the floor.
    const fast = parse(arena, alloc, "config = { pane_focus_pulse_seconds = 0.01 }").pane_focus;
    try testz.expectEqual(fast.pulse_ms, hs.pane_focus.pulse_ms_min);
}

/// The pulse starts on the highlight colour, reaches the pulse colour one
/// leg later, comes back after another, and eases at both ends.
pub fn paneFocusPulseMixTest(_: std.Io, _: std.mem.Allocator) !void {
    const mixAt = hs.pane_focus.pulseMix;
    try testz.expectTrue(mixAt(0, 3000) == 0);
    try testz.expectTrue(@abs(mixAt(1500, 3000) - 0.5) < 0.001);
    try testz.expectTrue(@abs(mixAt(3000, 3000) - 1) < 0.001);
    try testz.expectTrue(@abs(mixAt(4500, 3000) - 0.5) < 0.001);
    try testz.expectTrue(@abs(mixAt(6000, 3000)) < 0.001);
    // Eased: a tenth of the way in is well under a tenth of the change.
    try testz.expectTrue(mixAt(300, 3000) < 0.05);
    // Symmetric about the turn.
    try testz.expectTrue(@abs(mixAt(2000, 3000) - mixAt(4000, 3000)) < 0.001);
}

/// A focus change, or the window losing the keyboard, restarts the pulse
/// on the highlight colour; only a focused window's pulse wakes the loop,
/// and only while there is a pane divider to colour.
pub fn paneFocusClockTest(_: std.Io, _: std.mem.Allocator) !void {
    var pf: hs.pane_focus.PaneFocus = .{ .cfg = .{ .pulse_ms = 1500 } };
    _ = pf.tick(@enumFromInt(1), true, 0);
    _ = pf.tick(@enumFromInt(1), true, 1000);
    try testz.expectEqual(pf.elapsed_ms, 1000);
    // Wraps at a whole period, two legs.
    _ = pf.tick(@enumFromInt(1), true, 5500);
    try testz.expectEqual(pf.elapsed_ms, 500);
    _ = pf.tick(@enumFromInt(2), true, 16);
    try testz.expectEqual(pf.elapsed_ms, 0);

    try testz.expectEqual(pf.idleTimeoutMs(true).?, hs.pane_focus.pulse_frame_ms);
    try testz.expectTrue(pf.idleTimeoutMs(false) == null);
    _ = pf.tick(@enumFromInt(2), false, 16);
    try testz.expectEqual(pf.elapsed_ms, 0);
    try testz.expectTrue(pf.idleTimeoutMs(true) == null);

    var solid: hs.pane_focus.PaneFocus = .{ .cfg = .{ .mode = .solid } };
    _ = solid.tick(@enumFromInt(1), true, 0);
    _ = solid.tick(@enumFromInt(1), true, 1000);
    try testz.expectEqual(solid.elapsed_ms, 0);
    try testz.expectTrue(solid.idleTimeoutMs(true) == null);

    const th = glyphwire.theme.initDefault();
    const off: hs.pane_focus.PaneFocus = .{ .cfg = .{ .mode = .none } };
    try testz.expectTrue(off.color(&th) == null);
    // Solid is the highlight colour itself; a pulse at its start too.
    const strong = th.roleColor(.pane_focus);
    try testz.expectEqual(solid.color(&th).?.b, strong.b);
    _ = pf.tick(@enumFromInt(2), true, 0);
    try testz.expectEqual(pf.color(&th).?.b, strong.b);

    // `tick` reports a change only when the highlight looks different:
    // a focus move, a pulse step, not a steady solid colour.
    var watched: hs.pane_focus.PaneFocus = .{};
    try testz.expectTrue(watched.tick(@enumFromInt(1), true, 0));
    try testz.expectFalse(watched.tick(@enumFromInt(1), true, 0));
    try testz.expectTrue(watched.tick(@enumFromInt(1), true, 750));
    try testz.expectTrue(watched.tick(@enumFromInt(3), true, 0));
    var steady: hs.pane_focus.PaneFocus = .{ .cfg = .{ .mode = .solid } };
    _ = steady.tick(@enumFromInt(1), true, 0);
    try testz.expectFalse(steady.tick(@enumFromInt(1), true, 1000));
}

/// The cells that border a pane are its one-cell ring, corners included;
/// a band is cut down to the stretch inside that ring.
pub fn paneFocusRingTest(_: std.Io, _: std.mem.Allocator) !void {
    const touches = hs.pane_focus.touches;
    const clip = hs.pane_focus.clip;
    // Left pane of a side-by-side pair, the divider at column 40.
    const left: glyphwire.CellRect = .{ .row = 0, .col = 0, .rows = 20, .cols = 40 };
    try testz.expectTrue(touches(0, 40, left));
    try testz.expectTrue(touches(19, 40, left));
    // One past the bottom: the corner where a horizontal divider below
    // would meet it.
    try testz.expectTrue(touches(20, 40, left));
    try testz.expectFalse(touches(21, 40, left));
    try testz.expectFalse(touches(5, 41, left));

    // A pane in the middle: its top-left corner junction is in the ring.
    const mid: glyphwire.CellRect = .{ .row = 10, .col = 10, .rows = 5, .cols = 5 };
    try testz.expectTrue(touches(9, 9, mid));
    try testz.expectFalse(touches(8, 9, mid));

    // A horizontal band right across the window, under the left pane:
    // only the part along it (and its corner) is lit.
    const band: glyphwire.CellRect = .{ .row = 20, .col = 0, .rows = 1, .cols = 81 };
    const part = clip(band, left).?;
    try testz.expectEqual(part.row, 20);
    try testz.expectEqual(part.col, 0);
    try testz.expectEqual(part.cols, 41);
    try testz.expectEqual(part.rows, 1);
    // A band nowhere near.
    try testz.expectTrue(clip(.{ .row = 0, .col = 60, .rows = 20, .cols = 1 }, left) == null);
}

// ─── emoji presentation ──────────────────────────────────────────────

pub fn emojiPresentationDefaultsTest(_: std.Io, _: std.mem.Allocator) !void {
    const p = hs.emoji.prefersColor;
    // Emoji by default: the two-cell ones.
    try testz.expectTrue(p(0x1F600, null)); // 😀
    try testz.expectTrue(p(0x274C, null)); // ❌
    try testz.expectTrue(p(0x1F680, null)); // 🚀
    // Text by default, though emoji fonts have them.
    try testz.expectFalse(p('1', null));
    try testz.expectFalse(p('#', null));
    try testz.expectFalse(p(0x00A9, null)); // ©
    try testz.expectFalse(p(0x2764, null)); // ❤
    // Wide, in emoji fonts, and still text by default.
    try testz.expectFalse(p(0x3030, null)); // 〰
    try testz.expectFalse(p(0x1F202, null)); // 🈂
}

pub fn emojiVariationSelectorsOverrideTest(_: std.Io, _: std.mem.Allocator) !void {
    const p = hs.emoji.prefersColor;
    try testz.expectTrue(p(0x2764, hs.emoji.vs16)); // ❤️
    try testz.expectTrue(p('1', hs.emoji.vs16)); // the keycap base
    try testz.expectFalse(p(0x1F600, hs.emoji.vs15)); // 😀︎
    // Anything else after it changes nothing.
    try testz.expectTrue(p(0x1F600, 0x1F3FB)); // a skin tone
    try testz.expectTrue(hs.emoji.isVariationSelector(0xFE0F));
    try testz.expectFalse(hs.emoji.isVariationSelector(0x200D));
}

// ─── system_font (fc-match parsing / match judging) ──────────────────

pub fn fcMatchOutputParsesFourFieldsTest(_: std.Io, _: std.mem.Allocator) !void {
    const raw = system_font.parseFcMatchOutput(
        "/usr/share/fonts/TTF/DejaVuSansMono.ttf|DejaVu Sans Mono|DejaVu Sans Mono Book|0\n",
    ).?;
    try testz.expectEqualStr(raw.file, "/usr/share/fonts/TTF/DejaVuSansMono.ttf");
    try testz.expectEqualStr(raw.family, "DejaVu Sans Mono");
    try testz.expectEqualStr(raw.fullname, "DejaVu Sans Mono Book");
    try testz.expectEqual(raw.index, @as(i32, 0));
}

pub fn fcMatchOutputReadsCollectionIndexTest(_: std.Io, _: std.mem.Allocator) !void {
    const raw = system_font.parseFcMatchOutput("/f/NotoSansCJK-Regular.ttc|Noto Sans Mono CJK JP|Noto Sans Mono CJK JP Regular|2").?;
    try testz.expectEqual(raw.index, @as(i32, 2));
}

pub fn fcMatchOutputRejectsShortLineTest(_: std.Io, _: std.mem.Allocator) !void {
    // An old fontconfig that doesn't understand `%{fullname}` leaves the
    // token literal, so the `|` count is wrong -- treat as unparseable.
    try testz.expectTrue(system_font.parseFcMatchOutput("only|three|fields\n") == null);
    try testz.expectTrue(system_font.parseFcMatchOutput("") == null);
    try testz.expectTrue(system_font.parseFcMatchOutput("|empty|file|0") == null);
}

pub fn codepointPatternAsksForMonospaceTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [system_font.codepoint_pattern_len]u8 = undefined;
    try testz.expectEqualStr(system_font.codepointPattern(&buf, 0x23f5), "monospace:charset=23f5");
    try testz.expectEqualStr(system_font.codepointPattern(&buf, 0x10ffff), "monospace:charset=10ffff");
}

pub fn codepointOutputParsesTest(_: std.Io, _: std.mem.Allocator) !void {
    const raw = system_font.parseCodepointOutput("/f/A|b.ttc|2|20-7e a0-377 23f5\n").?;
    // A `|` in the file name stays in the file name.
    try testz.expectEqualStr(raw.file, "/f/A|b.ttc");
    try testz.expectEqual(raw.index, @as(i32, 2));
    try testz.expectEqualStr(raw.charset, "20-7e a0-377 23f5");
    try testz.expectTrue(system_font.parseCodepointOutput("no fields") == null);
    try testz.expectTrue(system_font.parseCodepointOutput("|0|20-7e") == null);
    try testz.expectTrue(system_font.parseCodepointOutput("/f|x|20-7e") == null);
}

pub fn charsetHasReadsRangesTest(_: std.Io, _: std.mem.Allocator) !void {
    const cs = "20-7e a0-377 38c 23f0-23f5";
    try testz.expectTrue(system_font.charsetHas(cs, 'A'));
    try testz.expectTrue(system_font.charsetHas(cs, 0x38c));
    try testz.expectTrue(system_font.charsetHas(cs, 0x23f5));
    try testz.expectFalse(system_font.charsetHas(cs, 0x23f6));
    try testz.expectFalse(system_font.charsetHas(cs, 0x7f));
    try testz.expectFalse(system_font.charsetHas("", 'A'));
    try testz.expectTrue(system_font.charsetHas("zz 41", 'A')); // a bad token is skipped
}

pub fn genericAliasRecognizedTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(system_font.isGenericAlias("monospace"));
    try testz.expectTrue(system_font.isGenericAlias("Monospace"));
    try testz.expectTrue(system_font.isGenericAlias("sans-serif"));
    try testz.expectFalse(system_font.isGenericAlias("DejaVu Sans Mono"));
}

pub fn nameSatisfiesRequestMatchesFamilyTest(_: std.Io, _: std.mem.Allocator) !void {
    // Exact family.
    try testz.expectTrue(system_font.nameSatisfiesRequest("DejaVu Sans Mono", "DejaVu Sans Mono", "DejaVu Sans Mono Book"));
    // Space/hyphen-insensitive, case-insensitive.
    try testz.expectTrue(system_font.nameSatisfiesRequest("jetbrainsmono", "JetBrains Mono", "JetBrains Mono Regular"));
    try testz.expectTrue(system_font.nameSatisfiesRequest("JetBrains Mono", "JetBrainsMono", "JetBrainsMono-Regular"));
    // Match via the full name when the family alone doesn't carry it.
    try testz.expectTrue(system_font.nameSatisfiesRequest("Fira Code Retina", "Fira Code", "Fira Code Retina"));
    // A generic alias is always satisfied.
    try testz.expectTrue(system_font.nameSatisfiesRequest("monospace", "Noto Sans Mono", "Noto Sans Mono Regular"));
}

pub fn nameSatisfiesRequestRejectsFallbackTest(_: std.Io, _: std.mem.Allocator) !void {
    // fontconfig fell back to its default (Noto Sans) for a font that
    // isn't installed -- the request name is nowhere in the result.
    try testz.expectFalse(system_font.nameSatisfiesRequest("Comic Sans MS", "Noto Sans", "Noto Sans Regular"));
    try testz.expectFalse(system_font.nameSatisfiesRequest("NoSuchFontXYZ", "DejaVu Sans", "DejaVu Sans Book"));
}

// ─── geometry.resizeSettleStep ──────────────────────────────────────

pub fn resizeSettleDebouncesADragTest(_: std.Io, _: std.mem.Allocator) !void {
    const committed: geometry.GridSize = .{ .cols = 100, .rows = 40 };
    const a: geometry.GridSize = .{ .cols = 110, .rows = 40 };
    const b: geometry.GridSize = .{ .cols = 120, .rows = 40 };

    // First measurement of a new size with nothing pending: start timing.
    try testz.expectEqual(geometry.resizeSettleStep(committed, a, null, 0), .restart);
    // Same size, still inside the settle window: keep waiting.
    try testz.expectEqual(geometry.resizeSettleStep(committed, a, a, 50), .wait);
    // The drag moved on to a different size: restart the timer.
    try testz.expectEqual(geometry.resizeSettleStep(committed, b, a, 90), .restart);
    // b held past the settle window: commit it.
    try testz.expectEqual(geometry.resizeSettleStep(committed, b, b, 130), .commit);
    // Snapped back to the committed size mid-drag: drop the pending.
    try testz.expectEqual(geometry.resizeSettleStep(committed, committed, b, 200), .settled);
}

// ─── geometry.gridForFramebuffer / fontStepFit ───────────────────────

fn expectGrid(got: geometry.GridSize, cols: usize, rows: usize) !void {
    try testz.expectEqual(got.cols, cols);
    try testz.expectEqual(got.rows, rows);
}

pub fn gridForFramebufferRoundTripsTest(_: std.Io, _: std.mem.Allocator) !void {
    const gutter = geometry.scrollbar_width_px;
    const grid: geometry.GridSize = .{ .cols = 80, .rows = 24 };
    const fb = geometry.framebufferForGrid(grid, gutter, 10, 20);
    try testz.expectEqual(fb.w, 800 + 2 * geometry.content_pad_px + gutter);
    try testz.expectEqual(fb.h, 480);
    try expectGrid(geometry.gridForFramebuffer(fb, gutter, 10, 20), 80, 24);
    // A leftover part-cell is floored away, not rounded up.
    try expectGrid(geometry.gridForFramebuffer(.{ .w = fb.w + 9, .h = fb.h + 19 }, gutter, 10, 20), 80, 24);
}

pub fn fontStepFitKeepsTheWindowAndReflowsTheGridTest(_: std.Io, _: std.mem.Allocator) !void {
    const gutter = geometry.scrollbar_width_px;
    const fb = geometry.framebufferForGrid(.{ .cols = 80, .rows = 24 }, gutter, 10, 20);

    // Doubling the cell halves the grid; the window stays put.
    const bigger = geometry.fontStepFit(fb, gutter, 20, 40);
    try expectGrid(bigger.grid, 40, 12);
    try testz.expectTrue(bigger.grow == null);

    // Halving it doubles the grid.
    const smaller = geometry.fontStepFit(fb, gutter, 5, 10);
    try expectGrid(smaller.grid, 160, 48);
    try testz.expectTrue(smaller.grow == null);
}

pub fn fontStepFitGrowsOnlyForTheMinimumGridTest(_: std.Io, _: std.mem.Allocator) !void {
    const gutter = geometry.scrollbar_width_px;
    // Wide enough for plenty of columns, but only 2 rows at 40px.
    const fb: geometry.PxSize = .{ .w = 2000, .h = 80 };
    const fit = geometry.fontStepFit(fb, gutter, 20, 40);
    try testz.expectEqual(fit.grid.rows, geometry.min_grid_rows);
    const grow = fit.grow orelse return error.TestExpectedGrow;
    // Only the short axis grows, and just enough for the minimum.
    try testz.expectEqual(grow.w, fb.w);
    try testz.expectEqual(grow.h, @as(i32, geometry.min_grid_rows) * 40);
}

// ─── key_repeat: which keys repeat, and at what timing ───────────────

pub fn keyRepeatNamedKeysRepeatUnmodifiedTest(_: std.Io, _: std.mem.Allocator) !void {
    // Nothing types these, so a held one has to repeat on the key stream
    // -- page_up/page_down included, which is what zoe needs.
    try testz.expectTrue(key_repeat.repeatsKey(.page_up, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.page_down, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.up, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.backspace, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.home, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.F5, false, false));
}

pub fn keyRepeatTextKeysRepeatOnlyAsChordTest(_: std.Io, _: std.mem.Allocator) !void {
    // A bare held `u` types through the `text` stream; Ctrl+U is a chord
    // no text event fires for, so that one repeats here.
    try testz.expectFalse(key_repeat.repeatsKey(.u, false, false));
    try testz.expectTrue(key_repeat.repeatsKey(.u, true, false));
    try testz.expectTrue(key_repeat.repeatsKey(.u, false, true));
    try testz.expectFalse(key_repeat.repeatsKey(.space, false, false));
    try testz.expectFalse(key_repeat.repeatsKey(.five, false, false));
}

pub fn keyRepeatModifiersAndLocksNeverRepeatTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectFalse(key_repeat.repeatsKey(.left_control, true, false));
    try testz.expectFalse(key_repeat.repeatsKey(.right_alt, false, true));
    try testz.expectFalse(key_repeat.repeatsKey(.caps_lock, true, true));
    try testz.expectFalse(key_repeat.repeatsKey(.unknown, true, true));
}

pub fn keyRepeatResolveUsesDefaultWithoutOverrideTest(_: std.Io, _: std.mem.Allocator) !void {
    const default: key_repeat.Timing = .{ .delay_ms = 400, .interval_ms = 30 };
    const r = key_repeat.resolve(default, null);
    try testz.expectEqual(r.delay_ms, 400.0);
    try testz.expectEqual(r.interval_ms, 30.0);
    try testz.expectTrue(r.enabled);
}

pub fn keyRepeatResolvePrefersOverrideTest(_: std.Io, _: std.mem.Allocator) !void {
    // zoe's ask: no initial hold at all, so the first repeat lands one
    // interval after the press.
    const r = key_repeat.resolve(.{}, .{ .delay_ms = 30, .interval_ms = 30 });
    try testz.expectEqual(r.delay_ms, 30.0);
    try testz.expectEqual(r.interval_ms, 30.0);
}

pub fn keyRepeatResolveClampsOverrideTest(_: std.Io, _: std.mem.Allocator) !void {
    // A client can't hand the engine a cadence outside the host's range.
    const r = key_repeat.resolve(.{}, .{ .delay_ms = -100, .interval_ms = 0 });
    try testz.expectEqual(r.delay_ms, key_repeat.delay_ms_min);
    try testz.expectEqual(r.interval_ms, key_repeat.interval_ms_min);

    const hi = key_repeat.resolve(.{}, .{ .delay_ms = 99_000, .interval_ms = 99_000 });
    try testz.expectEqual(hi.delay_ms, key_repeat.delay_ms_max);
    try testz.expectEqual(hi.interval_ms, key_repeat.interval_ms_max);
}

// ─── geometry.paneScrollbars ──────────────────────────────────────────

const pane_rect: geometry.RectPx = .{ .x = 100, .y = 50, .w = 300, .h = 200 };

fn barState(vertical: bool, horizontal: bool, row: usize, col: usize, max_row: usize, max_col: usize) glyphwire.ScrollbarState {
    return .{
        .vertical = vertical,
        .horizontal = horizontal,
        .row = row,
        .col = col,
        .max_row = max_row,
        .max_col = max_col,
    };
}

pub fn paneScrollbarsOmittedWhenNotOptedInTest(_: std.Io, _: std.mem.Allocator) !void {
    const bars = geometry.paneScrollbars(pane_rect, barState(false, false, 0, 0, 100, 100), 30, 20);
    try testz.expectTrue(bars.vertical == null);
    try testz.expectTrue(bars.horizontal == null);
}

pub fn paneScrollbarsOmittedWhenNothingToScrollTest(_: std.Io, _: std.mem.Allocator) !void {
    // Opted in, but the viewport covers the content -- a bar that can't
    // move shouldn't be drawn.
    const bars = geometry.paneScrollbars(pane_rect, barState(true, true, 0, 0, 0, 0), 30, 20);
    try testz.expectTrue(bars.vertical == null);
    try testz.expectTrue(bars.horizontal == null);
}

pub fn paneVerticalBarSitsOnTheRightEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    const bars = geometry.paneScrollbars(pane_rect, barState(true, false, 0, 0, 80, 0), 30, 20);
    const v = bars.vertical.?;
    try testz.expectEqual(v.track.x, 400.0 - geometry.pane_scrollbar_px);
    try testz.expectEqual(v.track.y, 50.0);
    // No horizontal bar to make room for, so the track is the full height.
    try testz.expectEqual(v.track.h, 200.0);
    // Total content is view + reach = 20 + 80 = 100 rows, so the thumb is
    // a fifth of the track, flush at the top for offset 0.
    try testz.expectEqual(v.thumb.h, 40.0);
    try testz.expectEqual(v.thumb.y, 50.0);
}

pub fn paneVerticalThumbTravelsWithTheOffsetTest(_: std.Io, _: std.mem.Allocator) !void {
    // Fully scrolled: the thumb is flush at the bottom of its travel.
    const bars = geometry.paneScrollbars(pane_rect, barState(true, false, 80, 0, 80, 0), 30, 20);
    const v = bars.vertical.?;
    try testz.expectEqual(v.thumb.y, 50.0 + 200.0 - 40.0);

    // Halfway along.
    const mid = geometry.paneScrollbars(pane_rect, barState(true, false, 40, 0, 80, 0), 30, 20);
    try testz.expectEqual(mid.vertical.?.thumb.y, 50.0 + 80.0);
}

pub fn paneBarsMakeRoomForEachOtherTest(_: std.Io, _: std.mem.Allocator) !void {
    const bars = geometry.paneScrollbars(pane_rect, barState(true, true, 0, 0, 80, 70), 30, 20);
    const v = bars.vertical.?;
    const h = bars.horizontal.?;
    // Each track stops short of the other so they don't overlap in the
    // corner.
    try testz.expectEqual(v.track.h, 200.0 - geometry.pane_scrollbar_px);
    try testz.expectEqual(h.track.w, 300.0 - geometry.pane_scrollbar_px);
    try testz.expectEqual(h.track.y, 50.0 + 200.0 - geometry.pane_scrollbar_px);
}

pub fn paneThumbNeverShrinksBelowTheMinimumTest(_: std.Io, _: std.mem.Allocator) !void {
    // 20 rows visible out of 100_000: the honest fraction would be a
    // fraction of a pixel, so the thumb is floored at something grabbable.
    const bars = geometry.paneScrollbars(pane_rect, barState(true, false, 0, 0, 99_980, 0), 30, 20);
    try testz.expectEqual(bars.vertical.?.thumb.h, geometry.scrollbar_min_thumb_px);
}

pub fn paneThumbFractionFollowsTheVirtualExtentTest(_: std.Io, _: std.mem.Allocator) !void {
    // A self-scrolling pane (zoe's buffer): the real cell grid is exactly
    // the viewport, so the only thing that says "there is more content"
    // is `state.max_row`, derived from the layer's `content_extent`.
    // Viewport 20, reach 60 -> total 80 -> the thumb is a quarter of the
    // 200px track, not the whole track (the pre-fix bug, where the
    // geometry took the viewport-sized real grid as the content and drew
    // a full-height thumb).
    const bars = geometry.paneScrollbars(pane_rect, barState(true, false, 0, 0, 60, 0), 30, 20);
    const v = bars.vertical.?;
    try testz.expectEqual(v.thumb.h, 50.0);
    try testz.expectTrue(v.thumb.h < v.track.h);
}

pub fn rightGutterFollowsTheVisibleContextsBarTest(_: std.Io, _: std.mem.Allocator) !void {
    // A context that opts the window scrollbar out reclaims its columns
    // rather than leaving an unpainted strip beside its panes, so the
    // gutter follows `Context.window_scrollbar`. The cost is a grid
    // reflow when such a context comes and goes -- see
    // `geometry.rightGutterPx`. Both sides of the px<->cell math
    // (`syncWindowSize`, `applyFontSize`) read this one value, so
    // the reserved width and the width the window is sized to agree.
    try testz.expectEqual(geometry.rightGutterPx(true, false), geometry.scrollbar_width_px);
    try testz.expectEqual(geometry.rightGutterPx(false, false), 0);
}

pub fn rightGutterIsNeverReservedUnderAPaneTreeTest(_: std.Io, _: std.mem.Allocator) !void {
    // With panes, the focused context's bar flag must not move the grid
    // (a focus move would reflow every pane by a column), and a reserved
    // gutter would only be a blank strip: each pane draws its own bar.
    try testz.expectEqual(geometry.rightGutterPx(true, true), 0);
    try testz.expectEqual(geometry.rightGutterPx(false, true), 0);
}

// ─── geometry.layerRect / cellRectPx ──────────────────────────────────

pub fn layerRectCoversTheViewportNotTheContentTest(_: std.Io, _: std.mem.Allocator) !void {
    geometry.cell_w = 10;
    geometry.cell_h = 20;
    // A pane at (40px, 60px) showing 30x15 cells of a much bigger grid.
    const r = geometry.layerRect(.{ .x = 40, .y = 60 }, 30, 15);
    try testz.expectEqual(r.x, 40.0 + @as(f32, @floatFromInt(geometry.content_pad_px)));
    try testz.expectEqual(r.y, 60.0);
    try testz.expectEqual(r.w, 300.0);
    try testz.expectEqual(r.h, 300.0);
}

pub fn cellRectPxConvertsADividerBandTest(_: std.Io, _: std.mem.Allocator) !void {
    geometry.cell_w = 10;
    geometry.cell_h = 20;
    const r = geometry.cellRectPx(.{ .row = 2, .col = 20, .cols = 1, .rows = 38 });
    try testz.expectEqual(r.x, 200.0 + @as(f32, @floatFromInt(geometry.content_pad_px)));
    try testz.expectEqual(r.y, 40.0);
    try testz.expectEqual(r.w, 10.0);
    try testz.expectEqual(r.h, 760.0);
}

// ─── redraw.contextSig ───────────────────────────────────────────────
//
// The `Context`-derived half of the host's "only draw when something
// changed" check (see `host/redraw.zig`). A `std.meta.eql` compare of the
// returned value is what `App.needsRedraw` gates the frame on.

pub fn contextSigStableWhenNothingChangesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 8);
    defer ctx.deinit();
    try ctx.root.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const a = redraw.contextSig(&ctx);
    const b = redraw.contextSig(&ctx);
    try testz.expectTrue(std.meta.eql(a, b));
}

pub fn contextSigMovesOnCellWriteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 8);
    defer ctx.deinit();

    const before = redraw.contextSig(&ctx);
    try ctx.root.writeText("x", glyphwire.default_style.fg, glyphwire.default_style.bg);
    const after = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(before, after));
}

pub fn contextSigMovesOnScrollViewTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 4, 2, 8);
    defer ctx.deinit();
    // 3 content rows over a 2-row viewport => one row of scrollback.
    try ctx.root.writeText("aaaabbbbcccc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const at_tail = redraw.contextSig(&ctx);
    _ = ctx.root.scrollView(null, 1);
    const scrolled = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(at_tail, scrolled));
}

/// A theme change (the window's, which the context follows, or its own
/// `set_theme`) recolours everything without writing a cell.
pub fn contextSigMovesOnThemeChangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    const before = redraw.contextSig(&ctx);
    ctx.setOwnTheme(glyphwire.theme.initDefault());
    const after = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(before, after));
}

// ─── config.effectiveCursorShape ──────────────────────────────────────

/// With the window focused, a client's `set_caret_shape` wins over
/// `host.conf.lua` and no request leaves the configured shape alone.
pub fn cursorShapeFollowsTheClientWhileFocusedTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.effectiveCursorShape(.line, null, true), .line);
    try testz.expectEqual(config.effectiveCursorShape(.underline, null, true), .underline);
    try testz.expectEqual(config.effectiveCursorShape(.line, .block, true), .block);
    try testz.expectEqual(config.effectiveCursorShape(.block, .line, true), .line);
}

/// A window without the keyboard draws a hollow box, whatever anyone
/// asked for -- including a client that explicitly asked for a block.
pub fn cursorShapeIsAHollowBoxWhileUnfocusedTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(config.effectiveCursorShape(.line, null, false), .box);
    try testz.expectEqual(config.effectiveCursorShape(.underline, null, false), .box);
    try testz.expectEqual(config.effectiveCursorShape(.line, .block, false), .box);
}

/// A client switching the caret's shape (`set_caret_shape`) changes what
/// is drawn without writing a cell, so the frame has to be redrawn for it.
pub fn contextSigMovesOnCaretShapeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    const default_shape = redraw.contextSig(&ctx);
    ctx.caret_shape = .line;
    const line = redraw.contextSig(&ctx);
    ctx.caret_shape = .block;
    const block = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(default_shape, line));
    try testz.expectFalse(std.meta.eql(line, block));
}

pub fn contextSigMovesWhenALayerIsCreatedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();

    const before = redraw.contextSig(&ctx);
    _ = try ctx.createLayer(10, 5, 0);
    const after = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(before, after));
}

pub fn contextSigMovesOnRaiseLayerWithNoContentChangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const a = try ctx.createLayer(10, 5, 0);
    _ = try ctx.createLayer(10, 5, 0);

    // Reordering the compositing stack deliberately doesn't bump any
    // layer's render_gen (the host reads layer_order live), so the topo
    // hash is the only thing that can catch it.
    const before = redraw.contextSig(&ctx);
    try ctx.raiseLayer(a, null);
    const after = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(before, after));
}

pub fn contextSigMovesOnVisibilityToggleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 20, 0);
    defer ctx.deinit();
    const tree = try ctx.createLayer(10, 5, 0);

    const shown = redraw.contextSig(&ctx);
    try ctx.setLayerProperty(tree, .{ .visibility = false });
    const hidden = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(shown, hidden));
}

pub fn contextSigMovesWhenAFullScreenProgramTakesTheScreenTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    const before = redraw.contextSig(&ctx);
    // `CSI ? 1049 h` -- enter the alt screen. `rootScreenOwned` flips,
    // which the signature carries in root_view's top bit.
    try ctx.root.writeText("\x1b[?1049h", glyphwire.default_style.fg, glyphwire.default_style.bg);
    const owned = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(before, owned));
}

pub fn contextSigMovesWhenTheWindowScrollbarIsToggledTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    const on = redraw.contextSig(&ctx);
    // `set_window_scrollbar` changes nothing else the renderer hashes, so
    // the flag needs its own bit in the fingerprint or the repaint is
    // missed.
    ctx.window_scrollbar = false;
    const off = redraw.contextSig(&ctx);
    try testz.expectFalse(std.meta.eql(on, off));
}

// ─── shadow.build ─────────────────────────────────────────────────────

fn shadowAlpha(px: []const u8, side: u32, x: u32, y: u32) u8 {
    return px[(@as(usize, y) * side + x) * 4 + 3];
}

pub fn shadowTextureIsSolidInsideAndClearOutsideTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const sh: glyphwire.Shadow = .{ .blur = 6, .radius = 4, .color = .{ .r = 0, .g = 0, .b = 0, .a = 200 } };
    const g = hs.shadow.geometry(sh);
    try testz.expectEqual(g.corner, 16); // radius + 2 * blur
    const px = try hs.shadow.build(alloc, sh);
    defer alloc.free(px);
    try testz.expectEqual(px.len, @as(usize, g.side) * g.side * 4);

    // The 1px ring `ninePatchQuads` skips is empty, as is the art's own
    // outer corner, which is past the blur's reach.
    try testz.expectEqual(shadowAlpha(px, g.side, 0, 0), 0);
    try testz.expectEqual(shadowAlpha(px, g.side, g.side / 2, 0), 0);
    try testz.expectEqual(shadowAlpha(px, g.side, 1, 1), 0);
    // The middle is the full colour.
    try testz.expectEqual(shadowAlpha(px, g.side, g.side / 2, g.side / 2), 200);
}

pub fn shadowTextureMiddleStripIsUniformTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Every texel of the stretchable strip must match its neighbours
    // along the strip, or stretching it would smear the corners' shape
    // into the edges.
    const sh: glyphwire.Shadow = .{ .blur = 5, .radius = 7 };
    const g = hs.shadow.geometry(sh);
    const px = try hs.shadow.build(alloc, sh);
    defer alloc.free(px);

    const first = 1 + g.corner;
    var y: u32 = 1;
    while (y < 1 + g.corner) : (y += 1) {
        const a = shadowAlpha(px, g.side, first, y);
        var x = first;
        while (x < first + g.middle) : (x += 1) try testz.expectEqual(shadowAlpha(px, g.side, x, y), a);
    }
}

pub fn shadowWithoutBlurIsASharpRoundedRectTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const sh: glyphwire.Shadow = .{ .radius = 0, .color = .{ .r = 10, .g = 20, .b = 30, .a = 255 } };
    const g = hs.shadow.geometry(sh);
    const px = try hs.shadow.build(alloc, sh);
    defer alloc.free(px);
    // No blur and no radius: every art pixel is fully covered.
    try testz.expectEqual(shadowAlpha(px, g.side, 1, 1), 255);
    try testz.expectEqual(px[((1 * @as(usize, g.side)) + 1) * 4 + 2], 30);
    try testz.expectEqual(hs.shadow.outset(sh), 0);
}

// ── Pane divider glyphs ────────────────────────────────────────────────

fn dividerGlyphAt(cells: []const hs.dividers.Cell, row: usize, col: usize) ?[]const u8 {
    for (cells) |c| if (c.row == row and c.col == col) return c.glyph;
    return null;
}

/// The window split side by side, then the right pane split top/bottom:
/// one vertical line with a horizontal one leaving its right side.
pub fn aDividerJunctionGetsATeeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const lines = [_]hs.dividers.Line{
        .{ .rect = .{ .row = 0, .col = 10, .cols = 1, .rows = 10 }, .vertical = true },
        .{ .rect = .{ .row = 4, .col = 11, .cols = 9, .rows = 1 }, .vertical = false },
    };
    var cells: std.ArrayList(hs.dividers.Cell) = .empty;
    defer cells.deinit(alloc);
    try hs.dividers.layout(alloc, &lines, &hs.dividers.single, &cells);

    try testz.expectEqual(cells.items.len, 19);
    try testz.expectEqualStr("├", dividerGlyphAt(cells.items, 4, 10).?);
    try testz.expectEqualStr("│", dividerGlyphAt(cells.items, 0, 10).?);
    try testz.expectEqualStr("│", dividerGlyphAt(cells.items, 9, 10).?);
    try testz.expectEqualStr("─", dividerGlyphAt(cells.items, 4, 11).?);
    try testz.expectEqualStr("─", dividerGlyphAt(cells.items, 4, 19).?);
}

/// Horizontal lines on both sides of a vertical one meet in a cross, and a
/// vertical line hanging under a horizontal one is a downward tee.
pub fn dividerCrossAndDownTeeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const lines = [_]hs.dividers.Line{
        .{ .rect = .{ .row = 0, .col = 0, .cols = 21, .rows = 1 }, .vertical = false },
        .{ .rect = .{ .row = 1, .col = 10, .cols = 1, .rows = 9 }, .vertical = true },
        .{ .rect = .{ .row = 5, .col = 0, .cols = 10, .rows = 1 }, .vertical = false },
        .{ .rect = .{ .row = 5, .col = 11, .cols = 10, .rows = 1 }, .vertical = false },
    };
    var cells: std.ArrayList(hs.dividers.Cell) = .empty;
    defer cells.deinit(alloc);
    try hs.dividers.layout(alloc, &lines, &hs.dividers.heavy, &cells);

    try testz.expectEqualStr("╋", dividerGlyphAt(cells.items, 5, 10).?);
    try testz.expectEqualStr("┳", dividerGlyphAt(cells.items, 0, 10).?);
    try testz.expectEqualStr("━", dividerGlyphAt(cells.items, 0, 3).?);
}

/// A band two cells wide is two parallel lines, not a ladder of tees.
pub fn sideBySideDividerCellsDontJoinTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const lines = [_]hs.dividers.Line{
        .{ .rect = .{ .row = 0, .col = 4, .cols = 2, .rows = 3 }, .vertical = true },
    };
    var cells: std.ArrayList(hs.dividers.Cell) = .empty;
    defer cells.deinit(alloc);
    try hs.dividers.layout(alloc, &lines, &hs.dividers.single, &cells);
    for (cells.items) |c| try testz.expectEqualStr("│", c.glyph);
}

// ── A program's own divider style (`set_divider_style`) ────────────────

const divider_style = glyphwire.divider_style;

/// An empty override is the host's style, whatever that is -- a program
/// that sets nothing inherits it.
pub fn emptyDividerOverrideInheritsTheHostTest(_: std.Io, _: std.mem.Allocator) !void {
    const none: divider_style.Override = .{};
    try testz.expectTrue(none.inherits());
    try testz.expectTrue(none.resolve(.block) == .block);
    const g = none.resolve(.{ .glyphs = divider_style.double }).glyphs;
    try testz.expectEqualStr("║", g.v);
}

/// A preset replaces the host's style outright.
pub fn dividerOverridePresetBeatsTheHostTest(_: std.Io, _: std.mem.Allocator) !void {
    const o: divider_style.Override = .{ .preset = .heavy };
    try testz.expectFalse(o.inherits());
    try testz.expectEqualStr("┃", o.resolve(.{ .glyphs = divider_style.double }).glyphs.v);
    const block: divider_style.Override = .{ .preset = .block };
    try testz.expectTrue(block.resolve(divider_style.default_style) == .block);
}

/// Glyphs alone are laid over the host's style; over `block` they start
/// from `single`, as `pane_divider_chars` does.
pub fn dividerOverrideCharsLayOverTheHostTest(_: std.Io, _: std.mem.Allocator) !void {
    const o: divider_style.Override = .{ .chars = .{ .v = divider_style.Glyph.init("┆").? } };
    const over_double = o.resolve(.{ .glyphs = divider_style.double }).glyphs;
    try testz.expectEqualStr("┆", over_double.v);
    try testz.expectEqualStr("═", over_double.h);
    const over_block = o.resolve(.block).glyphs;
    try testz.expectEqualStr("┆", over_block.v);
    try testz.expectEqualStr("─", over_block.h);
}

/// A divider glyph must be exactly one cell: empty, wide and two-glyph
/// strings are refused.
pub fn dividerGlyphMustBeOneCellTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(divider_style.Glyph.init("|") != null);
    try testz.expectTrue(divider_style.Glyph.init("") == null);
    try testz.expectTrue(divider_style.Glyph.init("||") == null);
    try testz.expectTrue(divider_style.Glyph.init("中") == null);
}

/// `divider_style` / `divider_chars` in a program's own config; bad
/// values are skipped rather than failing the rest.
pub fn dividerconfReadsStyleAndCharsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const o = dividerconf.fromSource(alloc,
        \\config = { divider_style = "double", divider_chars = { v = "┇", h = "too wide" } }
    , "test.conf.lua");
    try testz.expectTrue(o.preset.? == .double);
    try testz.expectEqualStr("┇", o.chars.v.?.slice());
    try testz.expectTrue(o.chars.h == null);

    const bad = dividerconf.fromSource(alloc,
        \\config = { divider_style = "wavy" }
    , "test.conf.lua");
    try testz.expectTrue(bad.inherits());

    const absent = dividerconf.fromSource(alloc,
        \\config = { theme = "nord" }
    , "test.conf.lua");
    try testz.expectTrue(absent.inherits());
}

/// A `set_divider_style` changes nothing in any layer, so the redraw
/// signature has to see it on its own.
pub fn contextSigMovesOnDividerStyleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    const before = redraw.contextSig(&ctx);
    ctx.setDividerStyle(.{ .preset = .heavy });
    try testz.expectFalse(std.meta.eql(before, redraw.contextSig(&ctx)));
}

// ── Redraw signature ───────────────────────────────────────────────────

/// A change in a pane that doesn't have focus must still move the redraw
/// signature, or the window never repaints it until focus moves there.
pub fn panesSigSeesAnUnfocusedPaneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();

    const made = try session.createPane(0, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    // The root pane has focus; the change lands in the other one.
    const before = hs.redraw.panesSig(&session, glyphwire.root_tree_handle);
    const other = session.contextPtr(session.panePtr(made.pane).?.top()).?;
    try other.root.writeText("x", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectTrue(hs.redraw.panesSig(&session, glyphwire.root_tree_handle) != before);
}

// ── Window title ───────────────────────────────────────────────────────

/// The first frame always sets a title, an unchanged one sends nothing,
/// and a context with no title shows just the app name.
pub fn windowTitleFollowsTheContextTitleTest(_: std.Io, _: std.mem.Allocator) !void {
    var wt: hs.window_title.WindowTitle = .{};
    try testz.expectEqualStr("Glyphwire", wt.update("").?);
    try testz.expectTrue(wt.update("") == null);
    try testz.expectEqualStr("Glyphwire - zoe ~/code/x.zig", wt.update("zoe ~/code/x.zig").?);
    try testz.expectTrue(wt.update("zoe ~/code/x.zig") == null);
    try testz.expectEqualStr("Glyphwire - gw-shell ~/code", wt.update("gw-shell ~/code").?);
}

pub fn dividerPresetNamesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(hs.dividers.preset("block").? == .block);
    try testz.expectEqualStr("═", hs.dividers.preset("double").?.glyphs.h);
    try testz.expectTrue(hs.dividers.preset("dotted") == null);
}

// ─── wheel step ───────────────────────────────────────────────────────

/// A wheel step string is lines or pages, with an optional count; junk
/// and non-positive counts are refused.
pub fn parseWheelStepTest(_: std.Io, _: std.mem.Allocator) !void {
    const parse = config.parseWheelStep;
    try testz.expectEqual(parse("page").?.pages, 1);
    try testz.expectEqual(parse("2 pages").?.pages, 2);
    try testz.expectEqual(parse(" 0.5 Page ").?.pages, 0.5);
    try testz.expectEqual(parse("1.5pages").?.pages, 1.5);
    try testz.expectEqual(parse("8").?.lines, 8);
    try testz.expectTrue(parse("") == null);
    try testz.expectTrue(parse("lots") == null);
    try testz.expectTrue(parse("0 pages") == null);
    try testz.expectTrue(parse("-2") == null);
    try testz.expectTrue(parse("2 paragraphs") == null);
}

/// A step in pages scales with the pane and never drops below a line.
pub fn wheelStepCellsTest(_: std.Io, _: std.mem.Allocator) !void {
    const lines: config.WheelStep = .{ .lines = 5 };
    try testz.expectEqual(lines.cells(40), 5);
    const pages: config.WheelStep = .{ .pages = 2 };
    try testz.expectEqual(pages.cells(30), 60);
    const half: config.WheelStep = .{ .pages = 0.5 };
    try testz.expectEqual(half.cells(1), 1);
}

/// `wheel_lines` / `alt_wheel_lines` default to 3 lines and 0.8 page; a
/// number is lines, a string can be pages, and a bad value keeps the
/// default.
pub fn wheelConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}").wheel;
    try testz.expectEqual(none.plain.lines, 3);
    try testz.expectEqual(none.alt.pages, 0.8);

    const set = parse(arena, alloc, "config = { wheel_lines = 5, alt_wheel_lines = \"2 pages\" }").wheel;
    try testz.expectEqual(set.plain.lines, 5);
    try testz.expectEqual(set.alt.pages, 2);

    const num = parse(arena, alloc, "config = { alt_wheel_lines = 32 }").wheel;
    try testz.expectEqual(num.alt.lines, 32);

    const bad = parse(arena, alloc, "config = { wheel_lines = -1, alt_wheel_lines = \"heaps\" }").wheel;
    try testz.expectEqual(bad.plain.lines, 3);
    try testz.expectEqual(bad.alt.pages, 0.8);
}

/// `terminal_alt_wheel_multiplier` defaults to 5, takes a whole number,
/// and is clamped to 1..20; 1 is the off switch. It leaves
/// `alt_wheel_lines` alone.
pub fn terminalAltWheelMultiplierConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}").wheel;
    try testz.expectEqual(none.terminal_alt_multiplier, 5);
    try testz.expectEqual(none.alt.pages, 0.8);
    try testz.expectEqual(parse(arena, alloc, "config = { terminal_alt_wheel_multiplier = 8 }").wheel.terminal_alt_multiplier, 8);
    try testz.expectEqual(parse(arena, alloc, "config = { terminal_alt_wheel_multiplier = 1 }").wheel.terminal_alt_multiplier, 1);
    try testz.expectEqual(parse(arena, alloc, "config = { terminal_alt_wheel_multiplier = 0 }").wheel.terminal_alt_multiplier, 1);
    try testz.expectEqual(parse(arena, alloc, "config = { terminal_alt_wheel_multiplier = 100 }").wheel.terminal_alt_multiplier, 20);
    try testz.expectEqual(parse(arena, alloc, "config = { terminal_alt_wheel_multiplier = 2.5 }").wheel.terminal_alt_multiplier, 5);
}

// ─── pane_lines ───────────────────────────────────────────────────────

/// `pane_divider_style = "line"` is the host's own, and the default: the
/// pane bands are pixel lines and `pane_divider` (the layer bands' style)
/// stays `single`. Naming a glyph preset turns the lines off. The glow is
/// inward by default; bad values keep the defaults and sizes are clamped.
pub fn paneLinesConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    const none = parse(arena, alloc, "config = {}");
    try testz.expectTrue(none.pane_divider_line);
    try testz.expectEqual(none.pane_divider_line_px, hs.pane_lines.line_px_default);
    try testz.expectTrue(none.pane_focus.glow == .inward);

    const glyphs = parse(arena, alloc, "config = { pane_divider_style = \"heavy\" }");
    try testz.expectFalse(glyphs.pane_divider_line);
    try testz.expectEqual(none.pane_focus.glow_px, hs.pane_lines.glow_px_default);
    try testz.expectEqual(none.pane_focus.glow_alpha, hs.pane_lines.glow_alpha_default);

    const set = parse(arena, alloc,
        \\config = { pane_divider_style = "line", pane_divider_line_px = 3,
        \\  pane_focus_glow = "inward", pane_focus_glow_px = 4, pane_focus_glow_alpha = 0.9 }
    );
    try testz.expectTrue(@abs(set.pane_focus.glow_alpha - 0.9) < 0.0001);
    try testz.expectTrue(set.pane_divider_line);
    try testz.expectTrue(set.pane_divider == .glyphs);
    try testz.expectEqualStr("│", set.pane_divider.glyphs.v);
    try testz.expectEqual(set.pane_divider_line_px, 3);
    try testz.expectTrue(set.pane_focus.glow == .inward);
    try testz.expectEqual(set.pane_focus.glow_px, 4);

    const bad = parse(arena, alloc,
        \\config = { pane_focus_glow = "sideways", pane_divider_line_px = 100, pane_focus_glow_px = 0,
        \\  pane_focus_glow_alpha = 3 }
    );
    try testz.expectEqual(bad.pane_focus.glow_alpha, hs.pane_lines.glow_alpha_max);
    try testz.expectTrue(bad.pane_focus.glow == .inward);
    try testz.expectEqual(bad.pane_divider_line_px, hs.pane_lines.line_px_max);
    try testz.expectEqual(bad.pane_focus.glow_px, hs.pane_lines.glow_px_min);
}

// A 10x20 px cell grid split into a left pane (cols 0-9), a vertical
// band at col 10, and on the right a top pane (rows 0-8) over a bottom
// one, with a horizontal band at row 9 between them.
const lines_grid: hs.pane_lines.Grid = .{ .cell_w = 10, .cell_h = 20 };
const lines_bands = [_]hs.dividers.Line{
    .{ .rect = .{ .row = 0, .col = 10, .rows = 20, .cols = 1 }, .vertical = true },
    .{ .rect = .{ .row = 9, .col = 11, .rows = 1, .cols = 19 }, .vertical = false },
};
const lines_top_right: glyphwire.CellRect = .{ .row = 0, .col = 11, .rows = 9, .cols = 19 };

/// Lines are centred in their bands, and one ending against a band the
/// other way is stretched to meet that band's line (the `├` junction).
pub fn paneLinesMeetAtJunctionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(geometry.RectPx) = .empty;
    defer out.deinit(alloc);
    try hs.pane_lines.lines(alloc, &lines_bands, lines_grid, 1, &out);
    try testz.expectEqual(out.items.len, 2);
    const v = out.items[0];
    try testz.expectEqual(v.x, 104);
    try testz.expectEqual(v.w, 1);
    try testz.expectEqual(v.y, 0);
    try testz.expectEqual(v.h, 400);
    const h = out.items[1];
    try testz.expectEqual(h.y, 189);
    try testz.expectEqual(h.h, 1);
    // Reaches left to the vertical line, not just the band's edge (110).
    try testz.expectEqual(h.x, 104);
    try testz.expectEqual(h.x + h.w, 300);
}

/// The focus ring runs through the lines around a pane, so a line
/// clipped to it stops at the junction instead of overshooting it.
pub fn paneLinesRingClipsToThePaneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(geometry.RectPx) = .empty;
    defer out.deinit(alloc);
    try hs.pane_lines.lines(alloc, &lines_bands, lines_grid, 1, &out);
    const ring = hs.pane_lines.ring(lines_top_right, lines_grid, 1);
    const v = hs.pane_lines.clip(out.items[0], ring).?;
    try testz.expectEqual(v.y, 0);
    try testz.expectEqual(v.y + v.h, 190);
    const h = hs.pane_lines.clip(out.items[1], ring).?;
    try testz.expectEqual(h.x, 104);
    try testz.expectEqual(h.w, 196);
    // The left pane's ring holds the vertical line but only a single
    // junction pixel of the horizontal one beyond it.
    const left = hs.pane_lines.ring(.{ .row = 0, .col = 0, .rows = 20, .cols = 10 }, lines_grid, 1);
    const hl = hs.pane_lines.clip(out.items[1], left).?;
    try testz.expectEqual(hl.w, 1);
}

/// An outward glow starts right outside each divider line, on the far
/// side from the pane, and fades away from it. It runs along its side
/// out to the neighbouring side's line where that one glows too.
pub fn paneLinesOutwardGlowHugsTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(hs.pane_lines.Strip) = .empty;
    defer out.deinit(alloc);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 1, .outward, 6, hs.pane_lines.glow_alpha_default, &out);
    // One frame per depth, each a left strip then a bottom strip.
    try testz.expectEqual(out.items.len, 12);
    var prev_alpha: f32 = 1;
    for (out.items, 0..) |st, n| {
        const i: f32 = @floatFromInt(n / 2);
        if (n % 2 == 0) {
            // The vertical line is x 104; the first strip is 103.
            try testz.expectEqual(st.rect.x, 103 - i);
            try testz.expectEqual(st.rect.w, 1);
            // The window's top: no glowing side up there to meet.
            try testz.expectEqual(st.rect.y, 0);
            // Past the horizontal line (y 189) into the corner, down to
            // this frame's bottom strip at 190 + i, which it owns.
            try testz.expectEqual(st.rect.y + st.rect.h, 191 + i);
            // Each frame is fainter than the one nearer the line.
            try testz.expectTrue(st.alpha > 0 and st.alpha < prev_alpha);
            prev_alpha = st.alpha;
        } else {
            // The horizontal line is y 189; the first strip is 190.
            try testz.expectEqual(st.rect.y, 190 + i);
            try testz.expectEqual(st.rect.h, 1);
            // From just right of this frame's left strip (the mitre) to
            // the window's side.
            try testz.expectEqual(st.rect.x, 104 - i);
            try testz.expectEqual(st.rect.x + st.rect.w, 300);
            try testz.expectEqual(st.alpha, prev_alpha);
        }
    }
    // No glow at all with it turned off.
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 1, .none, 6, hs.pane_lines.glow_alpha_default, &out);
    try testz.expectEqual(out.items.len, 0);
}

/// An inward glow starts right inside each divider line and fades
/// toward the pane, and the bottom strips are mitred where the glowing
/// left side meets them.
pub fn paneLinesInwardGlowHugsTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(hs.pane_lines.Strip) = .empty;
    defer out.deinit(alloc);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 1, .inward, 6, hs.pane_lines.glow_alpha_default, &out);
    try testz.expectEqual(out.items.len, 12);
    for (out.items, 0..) |st, n| {
        const i: f32 = @floatFromInt(n / 2);
        if (n % 2 == 0) {
            try testz.expectEqual(st.rect.x, 105 + i);
            try testz.expectEqual(st.rect.y, 0);
            // Down to this frame's bottom edge, owning the corner pixel.
            try testz.expectEqual(st.rect.y + st.rect.h, 189 - i);
        } else {
            try testz.expectEqual(st.rect.y, 188 - i);
            try testz.expectEqual(st.rect.x, 106 + i);
            try testz.expectEqual(st.rect.x + st.rect.w, 300);
        }
    }
}

/// A thicker line moves the glow out with it: the strips start against
/// the line's own edge, not its centre.
pub fn paneLinesGlowFollowsLineThicknessTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var lines_out: std.ArrayList(geometry.RectPx) = .empty;
    defer lines_out.deinit(alloc);
    try hs.pane_lines.lines(alloc, &lines_bands, lines_grid, 3, &lines_out);
    const v = lines_out.items[0];
    try testz.expectEqual(v.x, 103);
    try testz.expectEqual(v.w, 3);

    var out: std.ArrayList(hs.pane_lines.Strip) = .empty;
    defer out.deinit(alloc);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 3, .inward, 6, hs.pane_lines.glow_alpha_default, &out);
    try testz.expectEqual(out.items[0].rect.x, v.x + v.w);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 3, .outward, 6, hs.pane_lines.glow_alpha_default, &out);
    try testz.expectEqual(out.items[0].rect.x, v.x - 1);
}

/// `pane_focus_glow_alpha` scales every strip: doubling it doubles each
/// one's opacity, and the shape of the fade stays the same.
pub fn paneLinesGlowAlphaScalesTheFadeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var soft: std.ArrayList(hs.pane_lines.Strip) = .empty;
    defer soft.deinit(alloc);
    var strong: std.ArrayList(hs.pane_lines.Strip) = .empty;
    defer strong.deinit(alloc);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 1, .outward, 6, 0.4, &soft);
    try hs.pane_lines.glow(alloc, &lines_bands, lines_top_right, lines_grid, 1, .outward, 6, 0.8, &strong);
    try testz.expectEqual(soft.items.len, strong.items.len);
    for (soft.items, strong.items) |s, t| {
        try testz.expectTrue(@abs(t.alpha - 2 * s.alpha) < 0.0001);
    }
    // Against the line it is just under the peak (the first strip is
    // sampled half a pixel in).
    try testz.expectTrue(strong.items[0].alpha < 0.8 and strong.items[0].alpha > 0.6);
}


// ─── clipboard_files ──────────────────────────────────────────────────

const clipboard_files = hs.clipboard_files;

/// A file copy goes out as RFC 2483 `text/uri-list` (CRLF after every
/// line) and as GNOME's verb-first list, with anything outside the
/// unreserved set percent-encoded so a space or `#` in a name survives.
pub fn clipboardFilesEncodeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const paths = [_][]const u8{ "/home/me/a b.txt", "/tmp/#x%" };
    const uris = try clipboard_files.uriList(alloc, &paths);
    defer alloc.free(uris);
    try testz.expectEqualStr("file:///home/me/a%20b.txt\r\nfile:///tmp/%23x%25\r\n", uris);

    const copy = try clipboard_files.gnomeCopiedFiles(alloc, paths[0..1], false);
    defer alloc.free(copy);
    try testz.expectEqualStr("copy\nfile:///home/me/a%20b.txt", copy);
    const cut = try clipboard_files.gnomeCopiedFiles(alloc, paths[0..1], true);
    defer alloc.free(cut);
    try testz.expectEqualStr("cut\nfile:///home/me/a%20b.txt", cut);
}

/// Reading another program's list: local `file://` URIs only (with or
/// without `localhost`), decoded; comments, blanks, a GNOME verb line,
/// other schemes and other hosts skipped, as is a malformed escape.
pub fn clipboardFilesParseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const data = "# comment\r\nfile:///home/me/a%20b.txt\r\n\r\nfile://localhost/etc/hosts\r\n" ++
        "smb://server/share\r\nfile://otherhost/x\r\nfile:///bad%2\r\nfile:///nul%00\r\ncut\nfile:///last";
    const paths = try clipboard_files.parseUriList(alloc, data);
    defer clipboard_files.freePaths(alloc, paths);
    try testz.expectEqual(paths.len, 3);
    try testz.expectEqualStr("/home/me/a b.txt", paths[0]);
    try testz.expectEqualStr("/etc/hosts", paths[1]);
    try testz.expectEqualStr("/last", paths[2]);

    // What `uriList` writes reads back as the same paths.
    const original = [_][]const u8{ "/x/ä ö", "/y/100%" };
    const uris = try clipboard_files.uriList(alloc, &original);
    defer alloc.free(uris);
    const back = try clipboard_files.parseUriList(alloc, uris);
    defer clipboard_files.freePaths(alloc, back);
    try testz.expectEqual(back.len, 2);
    try testz.expectEqualStr(original[0], back[0]);
    try testz.expectEqualStr(original[1], back[1]);
}

/// A cut is GNOME's first line or Dolphin's `1`; neither offered is a copy.
pub fn clipboardFilesCutTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(clipboard_files.isCut("cut\nfile:///a", null));
    try testz.expectFalse(clipboard_files.isCut("copy\nfile:///a", null));
    try testz.expectTrue(clipboard_files.isCut(null, "1"));
    try testz.expectTrue(clipboard_files.isCut(null, "1\x00"));
    try testz.expectFalse(clipboard_files.isCut(null, "0"));
    try testz.expectFalse(clipboard_files.isCut(null, null));
}

// ─── pane_scope ───────────────────────────────────────────────────────

const pane_scope = hs.pane_scope;

pub fn paneScopeUserManagerPrefixFromAnAppServiceTest(_: std.Io, _: std.mem.Allocator) !void {
    const text = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-dev.glyphwire.term@f3a3.service\n";
    try testz.expectEqualStr(pane_scope.userManagerPrefix(text).?, "/user.slice/user-1000.slice/user@1000.service");
}

pub fn paneScopeUserManagerPrefixSkipsV1LinesTest(_: std.Io, _: std.mem.Allocator) !void {
    const text = "12:cpu,cpuacct:/user.slice\n0::/user.slice/user-1000.slice/user@1000.service/app.slice/x.scope\n";
    try testz.expectEqualStr(pane_scope.userManagerPrefix(text).?, "/user.slice/user-1000.slice/user@1000.service");
}

pub fn paneScopeUserManagerPrefixNullOutsideOneTest(_: std.Io, _: std.mem.Allocator) !void {
    // A TTY login's session scope, a system service, and a v1-only system.
    try testz.expectTrue(pane_scope.userManagerPrefix("0::/user.slice/user-1000.slice/session-2.scope\n") == null);
    try testz.expectTrue(pane_scope.userManagerPrefix("0::/system.slice/foo.service\n") == null);
    try testz.expectTrue(pane_scope.userManagerPrefix("4:memory:/user.slice\n") == null);
    // Not a unit boundary: `user@1000.serviceX`.
    try testz.expectTrue(pane_scope.userManagerPrefix("0::/user.slice/user@1000.serviceX/a\n") == null);
}

pub fn paneScopeParseSystemdVersionTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(pane_scope.parseSystemdVersion("systemd 262 (262.1-1-arch)\n+PAM +AUDIT").?, 262);
    try testz.expectEqual(pane_scope.parseSystemdVersion("systemd 249\n").?, 249);
    try testz.expectTrue(pane_scope.parseSystemdVersion("systemd-run 1") == null);
    try testz.expectTrue(pane_scope.parseSystemdVersion("") == null);
}

pub fn paneScopeUnitNameTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(try pane_scope.unitName(&buf, 4242, 7), "app-glyphwire-4242-7.scope");
}

pub fn paneScopeWrapArgvPutsTheProgramAfterTheOptionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const w = try pane_scope.wrapArgv(alloc, "/usr/bin/systemd-run", "app-glyphwire-1-0.scope", &.{ "/opt/gw/gw-shell", "--context", "5" });
    defer w.deinit(alloc);
    try testz.expectEqualStr(w.argv[0], "/usr/bin/systemd-run");
    var has_unit = false;
    var has_oom = false;
    var has_desc = false;
    var dashdash: ?usize = null;
    for (w.argv, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--unit=app-glyphwire-1-0.scope")) has_unit = true;
        if (std.mem.eql(u8, a, "OOMPolicy=continue")) has_oom = true;
        if (std.mem.eql(u8, a, "--description=glyphwire pane: gw-shell")) has_desc = true;
        if (dashdash == null and std.mem.eql(u8, a, "--")) dashdash = i;
    }
    try testz.expectTrue(has_unit);
    try testz.expectTrue(has_oom);
    try testz.expectTrue(has_desc);
    // The program and its own arguments, untouched, after the first `--`.
    const rest = w.argv[dashdash.? + 1 ..];
    try testz.expectEqual(rest.len, 3);
    try testz.expectEqualStr(rest[0], "/opt/gw/gw-shell");
    try testz.expectEqualStr(rest[2], "5");
}

pub fn paneScopeStopArgvTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const argv = try pane_scope.stopArgv(alloc, "systemctl", &.{ "a.scope", "b.scope" });
    defer alloc.free(argv);
    try testz.expectEqual(argv.len, 6);
    try testz.expectEqualStr(argv[1], "--user");
    try testz.expectEqualStr(argv[2], "stop");
    try testz.expectEqualStr(argv[5], "b.scope");
}

pub fn paneScopeUnexpectedSignalTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectFalse(pane_scope.unexpectedSignal(0));
    try testz.expectFalse(pane_scope.unexpectedSignal(@intFromEnum(std.posix.SIG.HUP)));
    try testz.expectFalse(pane_scope.unexpectedSignal(@intFromEnum(std.posix.SIG.INT)));
    try testz.expectFalse(pane_scope.unexpectedSignal(@intFromEnum(std.posix.SIG.TERM)));
    try testz.expectTrue(pane_scope.unexpectedSignal(@intFromEnum(std.posix.SIG.KILL)));
    try testz.expectTrue(pane_scope.unexpectedSignal(@intFromEnum(std.posix.SIG.SEGV)));
}

pub fn paneScopeDeathMessageNamesTheSignalTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [256]u8 = undefined;
    const kill = pane_scope.deathMessage(&buf, @intFromEnum(std.posix.SIG.KILL));
    try testz.expectTrue(std.mem.indexOf(u8, kill, "SIGKILL") != null);
    try testz.expectTrue(std.mem.indexOf(u8, kill, "out-of-memory") != null);
    try testz.expectTrue(std.mem.indexOf(u8, kill, "Press Enter") != null);
    var buf2: [256]u8 = undefined;
    const segv = pane_scope.deathMessage(&buf2, @intFromEnum(std.posix.SIG.SEGV));
    try testz.expectTrue(std.mem.indexOf(u8, segv, "SIGSEGV") != null);
    try testz.expectTrue(std.mem.indexOf(u8, segv, "out-of-memory") == null);
}

pub fn paneScopeFindInPathTest(io: std.Io, alloc: std.mem.Allocator) !void {
    // `sh` is on every PATH this suite runs under; a made-up name isn't.
    const found = pane_scope.findInPath(alloc, io, "/nonexistent-dir:/usr/bin:/bin", "sh") orelse return error.NotFound;
    defer alloc.free(found);
    try testz.expectTrue(std.mem.endsWith(u8, found, "/sh"));
    try testz.expectTrue(pane_scope.findInPath(alloc, io, "/usr/bin:/bin", "no-such-program-glyphwire") == null);
}

// ─── confirm_queue ────────────────────────────────────────────────────

const confirm_queue = hs.confirm_queue;

/// What `ask` returned, from the asking thread.
const AskResult = struct {
    allowed: std.atomic.Value(u8) = .init(0), // 0 waiting, 1 allowed, 2 refused
};

fn askThread(q: *confirm_queue.Queue, entry: *confirm_queue.Entry, cancel: *std.atomic.Value(bool), out: *AskResult) void {
    const allowed = q.ask(entry, cancel);
    out.allowed.store(if (allowed) 1 else 2, .release);
}

/// Spins until `out` has an answer, at most about a second.
fn waitAnswer(io: std.Io, out: *AskResult) !u8 {
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const v = out.allowed.load(.acquire);
        if (v != 0) return v;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return error.NoAnswer;
}

/// Spins until the queue shows a question, and returns its copy.
fn waitFront(io: std.Io, q: *confirm_queue.Queue) !confirm_queue.Entry {
    var e: confirm_queue.Entry = undefined;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        if (q.front(&e)) return e;
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return error.NoQuestion;
}

pub fn confirmQueueAnswerReachesTheAskerTest(io: std.Io, _: std.mem.Allocator) !void {
    var q: confirm_queue.Queue = .{ .io = io, .poll_ms = 5 };
    var cancel: std.atomic.Value(bool) = .init(false);

    for ([_]bool{ true, false }) |allow| {
        var entry = confirm_queue.Entry.init(@enumFromInt(3), "box-a", "box-b");
        var out: AskResult = .{};
        const t = try std.Thread.spawn(.{}, askThread, .{ &q, &entry, &cancel, &out });
        const shown = try waitFront(io, &q);
        try testz.expectEqualStr(shown.fromText(), "box-a");
        try testz.expectEqualStr(shown.destText(), "box-b");
        try testz.expectEqual(@intFromEnum(shown.pane), 3);
        q.answer(shown.id, allow);
        try testz.expectEqual(try waitAnswer(io, &out), if (allow) @as(u8, 1) else 2);
        t.join();
        // Gone from the queue once answered.
        var e: confirm_queue.Entry = undefined;
        try testz.expectFalse(q.front(&e));
    }
}

/// A session stopped while its question is up stops waiting, refused.
pub fn confirmQueueCancelRefusesTest(io: std.Io, _: std.mem.Allocator) !void {
    var q: confirm_queue.Queue = .{ .io = io, .poll_ms = 5 };
    var cancel: std.atomic.Value(bool) = .init(false);
    var entry = confirm_queue.Entry.init(@enumFromInt(1), "a", "b");
    var out: AskResult = .{};
    const t = try std.Thread.spawn(.{}, askThread, .{ &q, &entry, &cancel, &out });
    _ = try waitFront(io, &q);
    cancel.store(true, .release);
    try testz.expectEqual(try waitAnswer(io, &out), 2);
    t.join();
    var e: confirm_queue.Entry = undefined;
    try testz.expectFalse(q.front(&e));
}

/// A full queue refuses straight away rather than stacking dialogs.
pub fn confirmQueueFullRefusesAtOnceTest(io: std.Io, _: std.mem.Allocator) !void {
    var q: confirm_queue.Queue = .{ .io = io, .poll_ms = 5 };
    // Fill the slots by hand: entries that never get answered.
    var held: [confirm_queue.max_pending]confirm_queue.Entry = undefined;
    for (&held, 0..) |*h, i| {
        h.* = confirm_queue.Entry.init(@enumFromInt(1), "a", "b");
        h.id = i + 1;
        q.slots[i] = h;
    }
    q.len = confirm_queue.max_pending;
    var cancel: std.atomic.Value(bool) = .init(false);
    var entry = confirm_queue.Entry.init(@enumFromInt(1), "a", "c");
    try testz.expectFalse(q.ask(&entry, &cancel));
}

pub fn confirmQueueEntryCutsLongNamesTest(_: std.Io, _: std.mem.Allocator) !void {
    const long: [300]u8 = @splat('x');
    const e = confirm_queue.Entry.init(@enumFromInt(1), &long, &long);
    try testz.expectEqual(e.fromText().len, e.from_buf.len);
    try testz.expectEqual(e.destText().len, e.dest_buf.len);
}

/// `window_close` picks what a window's close button does; unset, or an
/// unknown value, asks (move or close).
pub fn windowCloseConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = hs.config_load.parseSource;

    try testz.expectTrue(parse(arena, alloc, "config = {}").window_close == .ask);
    try testz.expectTrue(parse(arena, alloc, "config = { window_close = \"confirm\" }").window_close == .confirm);
    try testz.expectTrue(parse(arena, alloc, "config = { window_close = \"close\" }").window_close == .close);
    try testz.expectTrue(parse(arena, alloc, "config = { window_close = \"maybe\" }").window_close == .ask);
}

// ─── font_lookup (fontconfig last fallback) ───────────────────────────

const font_lookup = hs.font_lookup;

/// A `font_lookup.Source` that answers from a fixed table of codepoint
/// to font name; `load` hands back the name as the font's bytes.
const FakeFonts = struct {
    /// Codepoints with a font, and that font's name.
    table: []const struct { cp: u21, path: []const u8 },
    locates: std.atomic.Value(u32) = .init(0),
    loads: std.atomic.Value(u32) = .init(0),

    fn source(self: *FakeFonts) font_lookup.Source {
        return .{ .ctx = self, .locate = locate, .load = load };
    }

    fn locate(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: std.Io, cp: u21) ?font_lookup.Located {
        const self: *FakeFonts = @ptrCast(@alignCast(ctx.?));
        _ = self.locates.fetchAdd(1, .monotonic);
        for (self.table) |e| {
            if (e.cp != cp) continue;
            const path = gpa.dupeSentinel(u8, e.path, 0) catch return null;
            return .{ .path = path, .index = 0 };
        }
        return null;
    }

    fn load(ctx: ?*anyopaque, gpa: std.mem.Allocator, _: std.Io, path: [:0]const u8) ?[]u8 {
        const self: *FakeFonts = @ptrCast(@alignCast(ctx.?));
        _ = self.loads.fetchAdd(1, .monotonic);
        return gpa.dupe(u8, path) catch null;
    }
};

/// Takes answers until `want` have come or a second has passed.
fn takeAnswers(io: std.Io, l: *font_lookup.Lookup, out: []font_lookup.Found, want: usize) usize {
    var n: usize = 0;
    var tries: u32 = 0;
    while (n < want and tries < 200) : (tries += 1) {
        if (l.takeFound()) |f| {
            out[n] = f;
            n += 1;
            continue;
        }
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }
    return n;
}

pub fn fontLookupSkipsInvisibleCharactersTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(font_lookup.worthAsking(0x23f5));
    try testz.expectTrue(font_lookup.worthAsking(0xe0b0)); // private use: a Nerd Font may have it
    try testz.expectFalse(font_lookup.worthAsking(0x1b));
    try testz.expectFalse(font_lookup.worthAsking(0x85));
    try testz.expectFalse(font_lookup.worthAsking(0x200d)); // ZWJ
    try testz.expectFalse(font_lookup.worthAsking(0xfe0f)); // VS16
    try testz.expectFalse(font_lookup.worthAsking(0xe0041)); // tag A
}

/// Each codepoint is asked about once, however often it comes back, and
/// a font already handed back is neither read nor handed back again.
pub fn fontLookupAsksOnceAndReadsEachFontOnceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var fake: FakeFonts = .{ .table = &.{
        .{ .cp = 0x23f5, .path = "symbols" },
        .{ .cp = 0x23f4, .path = "symbols" },
        .{ .cp = 0x4e00, .path = "cjk" },
    } };
    var l = font_lookup.Lookup.init(alloc, io, fake.source());
    defer l.deinit();

    l.request(&.{ 0x23f5, 0x23f5, 0x4e00, 0x1b, 0xfe0f });
    var got: [4]font_lookup.Found = undefined;
    const n = takeAnswers(io, &l, &got, 2);
    defer for (got[0..n]) |f| l.release(f);
    try testz.expectEqual(n, @as(usize, 2));
    try testz.expectEqualStr(got[0].data, "symbols");
    try testz.expectEqual(got[0].cp, @as(u21, 0x23f5));
    try testz.expectEqualStr(got[1].data, "cjk");

    // Asked again, and a second codepoint of the same font: one more
    // locate (for 0x23f4), no more reads, no more answers.
    l.request(&.{ 0x23f5, 0x4e00, 0x23f4 });
    var more: [1]font_lookup.Found = undefined;
    const m = takeAnswers(io, &l, &more, 1);
    defer for (more[0..m]) |f| l.release(f);
    try testz.expectEqual(m, @as(usize, 0));
    try testz.expectEqual(fake.locates.load(.monotonic), @as(u32, 3));
    try testz.expectEqual(fake.loads.load(.monotonic), @as(u32, 2));
    try testz.expectFalse(l.hasFound());
}

/// Past `max_added` fonts nothing more is asked about.
pub fn fontLookupStopsAfterMaxAddedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var fake: FakeFonts = .{ .table = &.{.{ .cp = 0x23f5, .path = "symbols" }} };
    var l = font_lookup.Lookup.init(alloc, io, fake.source());
    defer l.deinit();
    for (0..font_lookup.max_added) |_| l.noteAdded();
    l.request(&.{0x23f5});
    var got: [1]font_lookup.Found = undefined;
    const n = takeAnswers(io, &l, &got, 1);
    defer for (got[0..n]) |f| l.release(f);
    try testz.expectEqual(n, @as(usize, 0));
    try testz.expectEqual(fake.locates.load(.monotonic), @as(u32, 0));
}
