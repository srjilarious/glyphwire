// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The terminal side of `core.Layer.writeText`: C0 controls and escape
//! stripping, SGR, cursor and erase sequences, line drawing, the B1 / B2
//! screen model (alternate screen, scroll regions, insert and delete,
//! wrapping) and East Asian wide characters.

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");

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

/// A combining mark joins the character before it on any layer. An
/// invisible format control does only on a pty layer, where the program's
/// wcwidth gave it no column; elsewhere it shows.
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
    try testz.expectEqualStr("e\u{301}", plain.cell(0, 0).grapheme());
    try testz.expectEqualStr("x", plain.cell(0, 1).grapheme());
    try plain.writeText("\ra\u{202E}b", vt_fg, vt_bg);
    try testz.expectEqualStr("b", plain.cell(0, 2).grapheme());

    try testz.expectTrue(glyphwire.isZeroWidth(0x200D)); // ZWJ
    try testz.expectFalse(glyphwire.isZeroWidth('a'));
    try testz.expectFalse(glyphwire.isZeroWidth(0xAD)); // soft hyphen
}

/// A decomposed name takes the cells its composed form does, keeps its
/// own bytes for a copy, and is drawn composed.
pub fn decomposedTextIsLaidOutLikeComposedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const nfd = "\u{30B7}\u{3099}\u{30E3}\u{30D5}\u{309A}5";
    const nfc = "\u{30B8}\u{30E3}\u{30D7}5";
    try testz.expectEqual(glyphwire.stringWidth(nfd), glyphwire.stringWidth(nfc));

    var layer = try glyphwire.Layer.init(alloc, 12, 1, 0);
    defer layer.deinit();
    try layer.writeText(nfd, vt_fg, vt_bg);
    try testz.expectEqualStr("\u{30B7}\u{3099}", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("\u{30E3}", layer.cell(0, 2).grapheme());
    try testz.expectEqualStr("5", layer.cell(0, 6).grapheme());

    var buf: [32]u8 = undefined;
    try testz.expectEqualStr("\u{30B8}", glyphwire.composeCluster("\u{30B7}\u{3099}", &buf));
    try testz.expectEqualStr("\u{30D7}", glyphwire.composeCluster("\u{30D5}\u{309A}", &buf));
    try testz.expectEqualStr("\u{E9}", glyphwire.composeCluster("e\u{301}", &buf));
    try testz.expectEqualStr("\u{1EC7}", glyphwire.composeCluster("e\u{323}\u{302}", &buf));
    try testz.expectEqualStr("x\u{301}", glyphwire.composeCluster("x\u{301}", &buf));
    // More marks than compose, and than fit a cell.
    try testz.expectEqualStr("x\u{301}\u{302}\u{303}\u{304}", glyphwire.composeCluster("x\u{301}\u{302}\u{303}\u{304}", &buf));
    try layer.writeText("\rx\u{301}\u{302}\u{303}\u{304}", vt_fg, vt_bg);
    try testz.expectEqualStr("x\u{301}\u{302}\u{303}", layer.cell(0, 0).grapheme());
    // Three jamo outgrow a cell, so the cell gets the syllable.
    try layer.writeText("\r\u{1112}\u{1161}\u{11AB}!", vt_fg, vt_bg);
    try testz.expectEqualStr("\u{D55C}", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("!", layer.cell(0, 2).grapheme());
}

/// A mark after a scaled glyph goes to the glyph, not to the blank cells
/// of its block.
pub fn combiningMarkJoinsScaledGlyphTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var layer = try glyphwire.Layer.init(alloc, 12, 3, 0);
    defer layer.deinit();
    try layer.writeRuns(&.{.{ .text = "\u{30B7}\u{3099}", .fg = vt_fg, .bg = null, .scale = .x2 }}, .{});
    try testz.expectEqualStr("\u{30B7}\u{3099}", layer.cell(0, 0).grapheme());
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

/// The byte stream can come from any file a user `cat`s: a count too big
/// to add to a column, or for an integer at all, is a big count, not a
/// panic in the host.
pub fn writeTextHugeCsiCountsAreClampedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    for ([_][]const u8{ "18446744073709551615", "99999999999999999999999" }) |count| {
        for ("ABCDEFGHIJKLMPSTXZ@`d") |final| {
            var layer = try glyphwire.Layer.init(alloc, 10, 3, 4);
            defer layer.deinit();
            const text = try std.fmt.allocPrint(alloc, "ab\x1b[{s}{c}", .{ count, final });
            defer alloc.free(text);
            try layer.writeText(text, glyphwire.default_style.fg, glyphwire.default_style.bg);
            try testz.expectTrue(layer.cursor.row < 3);
            try testz.expectTrue(layer.cursor.col <= 10);
        }
    }

    var layer = try glyphwire.Layer.init(alloc, 10, 3, 0);
    defer layer.deinit();
    try layer.writeText("a\x1b[99999999999999999999999Cz", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try testz.expectEqualStr("z", layer.cell(0, 9).grapheme());
}

/// A one-column layer has no cell for a wide character's spacer: it draws
/// as a blank rather than writing past the row.
pub fn writeTextWideCharOnOneColumnLayerDrawsBlankTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    for ([_]bool{ false, true }) |pty_mode| {
        var layer = try glyphwire.Layer.init(alloc, 1, 4, 0);
        defer layer.deinit();
        layer.pty_mode = pty_mode;
        try layer.writeText("\u{3042}", glyphwire.default_style.fg, glyphwire.default_style.bg);
        try testz.expectEqualStr(" ", layer.cell(0, 0).grapheme());
        try testz.expectEqual(layer.cell(0, 0).wide, glyphwire.CellWidth.narrow);
        // With autowrap off too, where the cursor backs up to fit.
        try layer.writeText("\x1b[?7l\u{3042}\u{3042}", glyphwire.default_style.fg, glyphwire.default_style.bg);
        try testz.expectTrue(layer.cursor.row < 4);
    }
}
