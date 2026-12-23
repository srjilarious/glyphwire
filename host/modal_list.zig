// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! What glyphwire-host's modal list dialogs share: the context switcher
//! (`switcher.zig`) and the theme switcher (`theme_switcher.zig`). Each
//! hands the renderer a `View` while it is open, and `overlays.drawListDialog`
//! draws it the same way: a title bar, one row per entry with the
//! selected one highlighted, a key hint footer, all inside the window
//! theme's `panel_style` nine-patch with the dialog drop shadow -- the
//! look of zoe's file finder (`applib/finderpopup.zig`).
//!
//! The keys are shared too (`readAction`): Up/Down (k/j, Tab/Shift+Tab,
//! or the opening chord again) move, and keep moving while held; Enter
//! picks, a row's label (`labels`: 1..9, then letters) picks that row,
//! Escape closes.
//!
//! Pure apart from `readAction`'s duck-typed keyboard, so the geometry
//! and the theme list are covered by `tests/host_tests.zig`.

const std = @import("std");
const glyphwire = @import("glyphwire");
const listcursor = @import("listcursor");

const theme = glyphwire.theme;

pub const Row = struct {
    text: []const u8,
    /// Dim text after `text`: "(current)".
    tag: []const u8 = "",
};

/// One frame's worth of an open dialog. Every slice is borrowed from the
/// dialog until its next `handleKeys`.
pub const View = struct {
    /// The pane the dialog is centred on.
    pane: glyphwire.PaneHandle,
    title: []const u8,
    foot: []const u8,
    rows: []const Row,
    selected: usize,
};

/// A block of window cells.
pub const Rect = struct {
    row: usize = 0,
    col: usize = 0,
    rows: usize = 0,
    cols: usize = 0,
};

pub const Layout = struct {
    /// The nine-patch: `content` grown by one cell all round.
    frame: Rect,
    /// The title bar is its first row and the footer its last; the
    /// entries are in between.
    content: Rect,
    /// The first entry shown, and how many fit. A list longer than the
    /// pane scrolls to keep the selection in view.
    first: usize,
    visible: usize,
};

/// The keys that pick a row straight away, in row order: the digits,
/// then the letters the dialogs don't already use -- j and k move, n is
/// the context switcher's new shell, h / v its split-out, m its
/// move and x its kill. Fixed per entry, not per screen:
/// row 10 is always `a`, however far the list has scrolled, and rows past
/// the last label have none.
pub const labels = "123456789abcdefgilopqrstuwyz";

/// Row `index`'s label key, or null past the end of `labels`.
pub fn label(index: usize) ?u8 {
    return if (index < labels.len) labels[index] else null;
}

/// Text columns a row needs before the entry text: its label and a gap
/// ("a  ").
pub const label_cols = 3;

/// Where `view` goes inside `area` (the pane): sized to its longest line,
/// centred across, a third of the way down, never outside the pane. Null
/// when the pane is too small for a frame, a title, one row and a footer.
pub fn layout(area: Rect, view: View) ?Layout {
    if (area.rows < 5 or area.cols < 12 or view.rows.len == 0) return null;

    var want: usize = @max(glyphwire.stringWidth(view.title), glyphwire.stringWidth(view.foot));
    for (view.rows) |r| {
        want = @max(want, label_cols + glyphwire.stringWidth(r.text) + glyphwire.stringWidth(r.tag));
    }
    // A cell of margin either side inside the frame, and the frame's own
    // cell either side outside it.
    const cols = @min(want + 2, area.cols - 2);
    const visible = @min(view.rows.len, area.rows - 4);
    const rows = visible + 2;

    // Scrolled from the top just far enough to show the selection: the
    // dialog keeps no scroll of its own between frames.
    var list: listcursor.ListCursor = .{ .selected = @min(view.selected, view.rows.len - 1) };
    list.follow(visible);
    const first = list.top;

    const frame: Rect = .{
        .row = area.row + (area.rows - (rows + 2)) / 3,
        .col = area.col + (area.cols - (cols + 2)) / 2,
        .rows = rows + 2,
        .cols = cols + 2,
    };
    return .{
        .frame = frame,
        .content = .{ .row = frame.row + 1, .col = frame.col + 1, .rows = rows, .cols = cols },
        .first = first,
        .visible = visible,
    };
}

/// What a frame's key presses asked an open dialog to do.
pub const Action = union(enum) {
    none,
    close,
    /// Enter: the selected row.
    commit,
    move: isize,
    /// A row's label key (`labels`): that row, straight away.
    pick: usize,
};

/// `kb` is the engine's keyboard (`pressed`, `repeated`, and the
/// modifier reads); `chord_hit` is whether this frame pressed the
/// dialog's own chord, which steps down like Tab so holding the modifier
/// and tapping the key walks the list.
pub fn readAction(kb: anytype, chord_hit: bool) Action {
    if (chord_hit) return .{ .move = 1 };
    if (kb.pressed(.escape)) return .close;
    if (kb.pressed(.enter) or kb.pressed(.kp_enter)) return .commit;
    // The movement keys take the engine's typematic repeat as well as the
    // press, so a held Down walks the list rather than stopping after one.
    if (pressedOrRepeated(kb, .up) or pressedOrRepeated(kb, .k) or
        (pressedOrRepeated(kb, .tab) and kb.shift())) return .{ .move = -1 };
    if (pressedOrRepeated(kb, .down) or pressedOrRepeated(kb, .j) or
        pressedOrRepeated(kb, .tab)) return .{ .move = 1 };
    // A label is a plain key: Ctrl/Alt/Super with one is some other chord.
    if (kb.ctrl() or kb.alt() or kb.super()) return .none;
    inline for (label_keys, 0..) |keys, i| {
        inline for (keys) |key| {
            if (kb.pressed(key)) return .{ .pick = i };
        }
    }
    return .none;
}

fn pressedOrRepeated(kb: anytype, comptime key: @EnumLiteral()) bool {
    return kb.pressed(key) or kb.repeated(key);
}

/// The keys behind each of `labels`, in the same order: a digit on
/// either the main row or the keypad, then each letter's own key.
const label_keys = .{
    .{ .one, .kp_1 },   .{ .two, .kp_2 },   .{ .three, .kp_3 },
    .{ .four, .kp_4 },  .{ .five, .kp_5 },  .{ .six, .kp_6 },
    .{ .seven, .kp_7 }, .{ .eight, .kp_8 }, .{ .nine, .kp_9 },
    .{.a}, .{.b}, .{.c}, .{.d}, .{.e}, .{.f}, .{.g}, .{.i}, .{.l}, .{.o},
    .{.p}, .{.q}, .{.r}, .{.s}, .{.t}, .{.u}, .{.w}, .{.y}, .{.z},
};

comptime {
    std.debug.assert(label_keys.len == labels.len);
}

/// The theme switcher's list: `theme.lua`'s own themes first, in the
/// order it defined them, then every built-in it didn't shadow. A custom
/// defined twice is listed once (the last definition is the one that
/// resolves), and one whose `base` chain never reaches a built-in is
/// left out, since picking it would do nothing. The names borrow from
/// `customs` and the built-in table; only the slice is `alloc`'s.
pub fn themeNames(alloc: std.mem.Allocator, customs: []const theme.Custom) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(alloc);
    for (customs) |c| {
        if (contains(names.items, c.name)) continue;
        if (theme.resolve(c.name, customs) == null) continue;
        try names.append(alloc, c.name);
    }
    for (&theme.builtins) |*b| {
        if (contains(names.items, b.name)) continue;
        try names.append(alloc, b.name);
    }
    return names.toOwnedSlice(alloc);
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}
