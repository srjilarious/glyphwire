// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's editor core: the gap buffer, the line index, the motions and the
//! modal state machine.
//!
//! The editor cases are written as vim-notation key scripts (see
//! `zoe/keys.zig`) so they go in through the same `feedText`/`feedKey`
//! pair glyphwire's input notifications land on, rather than calling the
//! edit functions directly -- a normal-mode command that stopped being
//! dispatched off committed text would fail here.

const std = @import("std");
const testz = @import("testz");

const zoe = @import("zoe_support");
const GapBuffer = zoe.GapBuffer;
const Buffer = zoe.Buffer;
const Editor = zoe.Editor;
const motion = zoe.motion;
const search = zoe.search;
const keys = zoe.keys;
const tabs = zoe.tabs;
const SpanCache = zoe.spancache.SpanCache;
const rowcount = zoe.rowcount;
const lsp = zoe.lsp;
const diag = zoe.diag;
const langconf = zoe.langconf;
const pathcomplete = @import("applib").pathcomplete;
const fsops = @import("applib").fsops;

/// Builds an editor over `text`, runs `script`, and asserts the buffer
/// matches `expected`. Most cases below are one call to this.
fn expectEdit(alloc: std.mem.Allocator, text: []const u8, script: []const u8, expected: []const u8) !void {
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, script);

    const got = try ed.buf.text(alloc);
    defer alloc.free(got);
    try testz.expectEqualStr(got, expected);
}

fn expectText(alloc: std.mem.Allocator, buf: *const Buffer, expected: []const u8) !void {
    const got = try buf.text(alloc);
    defer alloc.free(got);
    try testz.expectEqualStr(got, expected);
}

// ─── GapBuffer ──────────────────────────────────────────────────────────

pub fn gapInsertAtEndTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var gap = try GapBuffer.initFrom(alloc, "hello");
    defer gap.deinit();
    try gap.insert(5, " world");
    try testz.expectEqual(gap.len(), 11);

    const out = try gap.read(alloc, 0, gap.len());
    defer alloc.free(out);
    try testz.expectEqualStr(out, "hello world");
}

pub fn gapInsertInMiddleMovesGapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var gap = try GapBuffer.initFrom(alloc, "held");
    defer gap.deinit();
    try gap.insert(3, "lo wor");

    const out = try gap.read(alloc, 0, gap.len());
    defer alloc.free(out);
    try testz.expectEqualStr(out, "hello word");
}

pub fn gapMoveLeftThenRightRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Moving the gap further than its own width is the case where the
    // source and destination ranges overlap -- the copy direction has to
    // be right or bytes are duplicated over each other.
    var gap = try GapBuffer.initFrom(alloc, "abcdefghijklmnopqrstuvwxyz");
    defer gap.deinit();
    gap.moveGapTo(0);
    gap.moveGapTo(26);
    gap.moveGapTo(13);

    const out = try gap.read(alloc, 0, gap.len());
    defer alloc.free(out);
    try testz.expectEqualStr(out, "abcdefghijklmnopqrstuvwxyz");
}

pub fn gapReadStraddlingTheGapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var gap = try GapBuffer.initFrom(alloc, "abcdef");
    defer gap.deinit();
    gap.moveGapTo(3);

    const out = try gap.read(alloc, 1, 5);
    defer alloc.free(out);
    try testz.expectEqualStr(out, "bcde");
}

pub fn gapDeleteClampsPastTheEndTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var gap = try GapBuffer.initFrom(alloc, "abcdef");
    defer gap.deinit();
    gap.delete(4, 100);
    try testz.expectEqual(gap.len(), 4);

    const out = try gap.read(alloc, 0, gap.len());
    defer alloc.free(out);
    try testz.expectEqualStr(out, "abcd");
}

pub fn gapGrowsPastInitialCapacityTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var gap = try GapBuffer.init(alloc);
    defer gap.deinit();
    var i: usize = 0;
    while (i < 500) : (i += 1) try gap.insert(gap.len(), "x");
    try testz.expectEqual(gap.len(), 500);
    try testz.expectEqual(gap.byteAt(499), 'x');
}

// ─── Buffer line index ──────────────────────────────────────────────────

pub fn bufferEmptyIsOneLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.init(alloc);
    defer buf.deinit();
    try testz.expectEqual(buf.lineCount(), 1);
    try testz.expectEqual(buf.lineLen(0), 0);
}

pub fn bufferTrailingNewlineMakesAFinalEmptyLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "a\nb\n");
    defer buf.deinit();
    try testz.expectEqual(buf.lineCount(), 3);
    try testz.expectEqual(buf.lineLen(2), 0);
}

pub fn bufferLineBoundsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "alpha\nbeta\ngamma");
    defer buf.deinit();
    try testz.expectEqual(buf.lineCount(), 3);
    try testz.expectEqual(buf.lineStart(1), 6);
    try testz.expectEqual(buf.lineEnd(1), 10);
    try testz.expectEqual(buf.lineLen(1), 4);
    try testz.expectEqual(buf.lineEnd(2), 16);
}

pub fn bufferLineAtIsBinarySearchedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "a\nbb\nccc\ndddd");
    defer buf.deinit();
    try testz.expectEqual(buf.lineAt(0), 0);
    try testz.expectEqual(buf.lineAt(1), 0); // the newline belongs to its line
    try testz.expectEqual(buf.lineAt(2), 1);
    try testz.expectEqual(buf.lineAt(5), 2);
    try testz.expectEqual(buf.lineAt(9), 3);
    try testz.expectEqual(buf.lineAt(999), 3); // clamped
}

pub fn bufferPosOffsetRoundTripTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "alpha\nbeta\ngamma");
    defer buf.deinit();
    const pos = buf.posOf(8);
    try testz.expectEqual(pos.line, 1);
    try testz.expectEqual(pos.col, 2);
    try testz.expectEqual(buf.offsetOf(pos), 8);
    // A column past the line's end clamps to it rather than spilling.
    try testz.expectEqual(buf.offsetOf(.{ .line = 1, .col = 99 }), 10);
}

pub fn bufferEditsReindexLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "one\ntwo");
    defer buf.deinit();
    try buf.insert(3, "\nmid");
    try testz.expectEqual(buf.lineCount(), 3);
    try expectText(alloc, &buf, "one\nmid\ntwo");

    try buf.delete(3, 4);
    try testz.expectEqual(buf.lineCount(), 2);
    try expectText(alloc, &buf, "one\ntwo");
}

pub fn bufferDirtyFlagTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "x");
    defer buf.deinit();
    try testz.expectFalse(buf.dirty);
    try buf.insert(1, "y");
    try testz.expectTrue(buf.dirty);
    buf.markClean();
    try testz.expectFalse(buf.dirty);
}

pub fn bufferEditCounterBumpsOnRealMutationsOnlyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc");
    defer buf.deinit();
    try testz.expectEqual(buf.edits, 0);
    try buf.insert(1, "X");
    try buf.delete(0, 1);
    try testz.expectEqual(buf.edits, 2);
    // The no-op guards don't count.
    try buf.insert(0, "");
    try buf.delete(99, 3);
    try testz.expectEqual(buf.edits, 2);
}

// ─── Buffer-pane render planning ────────────────────────────────────────

pub fn planBufferRenderShiftsOnPureSubScreenScrollTest(_: std.Io, _: std.mem.Allocator) !void {
    const plan = zoe.render.planBufferRender;

    // Scrolled down 3 lines on a 20-row pane: shift up 3, repaint the
    // bottom 3.
    switch (plan(.{ .prev_top = 10, .top = 13, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = false })) {
        .full => return error.TestExpectedShift,
        .shift => |s| {
            try testz.expectEqual(s.count, 3);
            try testz.expectEqual(s.dir, .up);
            try testz.expectEqual(s.exposed_lo, 17);
            try testz.expectEqual(s.exposed_hi, 20);
        },
    }

    // Scrolled up 2: shift down 2, repaint the top 2.
    switch (plan(.{ .prev_top = 10, .top = 8, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = false })) {
        .full => return error.TestExpectedShift,
        .shift => |s| {
            try testz.expectEqual(s.dir, .down);
            try testz.expectEqual(s.exposed_lo, 0);
            try testz.expectEqual(s.exposed_hi, 2);
        },
    }
}

pub fn planBufferRenderFallsBackToFullTest(_: std.Io, _: std.mem.Allocator) !void {
    const plan = zoe.render.planBufferRender;
    const S = zoe.render.BufferRenderState;
    const expectFull = struct {
        fn f(s: S) !void {
            try testz.expectTrue(plan(s) == .full);
        }
    }.f;

    // No scroll.
    try expectFull(.{ .prev_top = 10, .top = 10, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = false });
    // An edit landed.
    try expectFull(.{ .prev_top = 10, .top = 13, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 5, .rows = 20, .force_full = false });
    // Horizontal scroll.
    try expectFull(.{ .prev_top = 10, .top = 13, .prev_left = 0, .left = 4, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = false });
    // Jump of a screen or more -- nothing to keep.
    try expectFull(.{ .prev_top = 10, .top = 40, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = false });
    // Forced.
    try expectFull(.{ .prev_top = 10, .top = 13, .prev_left = 0, .left = 0, .prev_edits = 4, .edits = 4, .rows = 20, .force_full = true });
}

// ─── Motions ────────────────────────────────────────────────────────────

pub fn motionLeftRightStopAtLineEdgesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "ab\ncd");
    defer buf.deinit();
    // Normal mode stops on the last character, not the newline.
    try testz.expectEqual(motion.right(&buf, 0, 5, false), 1);
    try testz.expectEqual(motion.right(&buf, 0, 5, true), 2);
    try testz.expectEqual(motion.left(&buf, 1, 5), 0);
    // No wrapping onto the previous line.
    try testz.expectEqual(motion.left(&buf, 3, 5), 3);
}

pub fn motionStepsWholeCodepointsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // "héllo" -- the e-acute is two bytes, so one `l` must move two.
    var buf = try Buffer.initFromText(alloc, "h\u{00e9}llo");
    defer buf.deinit();
    try testz.expectEqual(motion.right(&buf, 0, 1, false), 1);
    try testz.expectEqual(motion.right(&buf, 1, 1, false), 3);
    try testz.expectEqual(motion.left(&buf, 3, 1), 1);
}

pub fn motionStickyColumnSnapsToCodepointTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Column 2 of line 1 is mid-sequence; `j` must land on the start of
    // the two-byte character rather than inside it.
    var buf = try Buffer.initFromText(alloc, "abcd\nx\u{00e9}z");
    defer buf.deinit();
    try testz.expectEqual(motion.down(&buf, 2, 1, 2, false), 6);
}

pub fn motionDownOntoUnterminatedLastLineInInsertModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // No trailing newline, so the last line's end-of-line offset is the
    // end of the buffer. A long sticky column clamps to it with
    // `allow_eol`, and the codepoint snap must not read the byte there.
    var buf = try Buffer.initFromText(alloc, "abcdefgh\nxyz");
    defer buf.deinit();
    try testz.expectEqual(motion.down(&buf, 7, 1, 7, true), 12);
    try testz.expectEqual(motion.atColumn(&buf, 1, 99, true), 12);
}

pub fn motionWordForwardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "foo bar.baz qux");
    defer buf.deinit();
    try testz.expectEqual(motion.wordForward(&buf, 0, 1, false), 4); // foo -> bar
    try testz.expectEqual(motion.wordForward(&buf, 4, 1, false), 7); // bar -> .
    try testz.expectEqual(motion.wordForward(&buf, 7, 1, false), 8); // . -> baz
    // WORD ignores the punctuation split.
    try testz.expectEqual(motion.wordForward(&buf, 4, 1, true), 12);
    // Counts chain.
    try testz.expectEqual(motion.wordForward(&buf, 0, 3, false), 8);
}

pub fn motionWordStopsOnEmptyLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim treats a blank line as a word of its own.
    var buf = try Buffer.initFromText(alloc, "foo\n\nbar");
    defer buf.deinit();
    try testz.expectEqual(motion.wordForward(&buf, 0, 1, false), 4);
    try testz.expectEqual(motion.wordBackward(&buf, 5, 1, false), 4);
}

pub fn motionWordBackwardAndEndTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "foo bar baz");
    defer buf.deinit();
    try testz.expectEqual(motion.wordBackward(&buf, 9, 1, false), 8);
    try testz.expectEqual(motion.wordBackward(&buf, 8, 1, false), 4);
    try testz.expectEqual(motion.wordBackward(&buf, 0, 1, false), 0);
    // `e` always advances, so sitting on a word's last character moves on.
    try testz.expectEqual(motion.wordEnd(&buf, 0, 1, false), 2);
    try testz.expectEqual(motion.wordEnd(&buf, 2, 1, false), 6);
}

pub fn motionSubwordForwardStopsInsideWordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    //                                        0         1         2
    //                                        0123456789012345678901234567
    var buf = try Buffer.initFromText(alloc, "fooBar baz_qux HTTPServer v2x");
    defer buf.deinit();
    try testz.expectEqual(motion.subwordForward(&buf, 0), 3); // foo|Bar
    try testz.expectEqual(motion.subwordForward(&buf, 3), 7); // -> baz
    try testz.expectEqual(motion.subwordForward(&buf, 7), 11); // baz_|qux
    try testz.expectEqual(motion.subwordForward(&buf, 11), 15); // -> HTTP
    try testz.expectEqual(motion.subwordForward(&buf, 15), 19); // HTTP|Server
    try testz.expectEqual(motion.subwordForward(&buf, 19), 26); // -> v
    try testz.expectEqual(motion.subwordForward(&buf, 26), 27); // v|2
    try testz.expectEqual(motion.subwordForward(&buf, 27), 28); // 2|x
    try testz.expectEqual(motion.subwordForward(&buf, 28), 29); // the end
}

pub fn motionSubwordBackwardMirrorsForwardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "fooBar baz_qux HTTPServer");
    defer buf.deinit();
    try testz.expectEqual(motion.subwordBackward(&buf, 25), 19);
    try testz.expectEqual(motion.subwordBackward(&buf, 19), 15);
    try testz.expectEqual(motion.subwordBackward(&buf, 15), 11);
    try testz.expectEqual(motion.subwordBackward(&buf, 11), 7);
    try testz.expectEqual(motion.subwordBackward(&buf, 7), 3);
    try testz.expectEqual(motion.subwordBackward(&buf, 3), 0);
    try testz.expectEqual(motion.subwordBackward(&buf, 0), 0);
}

pub fn motionSubwordStopsOnPunctuationAndEmptyLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "a.bC\n\nné");
    defer buf.deinit();
    try testz.expectEqual(motion.subwordForward(&buf, 0), 1); // -> .
    try testz.expectEqual(motion.subwordForward(&buf, 1), 2); // -> b
    try testz.expectEqual(motion.subwordForward(&buf, 2), 3); // -> C
    try testz.expectEqual(motion.subwordForward(&buf, 3), 5); // the empty line
    try testz.expectEqual(motion.subwordForward(&buf, 5), 6); // -> né
    // A multi-byte letter never starts a part of its own.
    try testz.expectEqual(motion.subwordForward(&buf, 6), buf.len());
}

pub fn ctrlBackspaceDeletesAWordPartTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "let fooBarBaz", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A");
    _ = try ed.feedKey(.backspace, .{ .ctrl = true });
    try expectText(alloc, ed.buf, "let fooBar");
    _ = try ed.feedKey(.backspace, .{ .ctrl = true });
    try expectText(alloc, ed.buf, "let foo");
    // The whole-word action is still there for `keys` to bind.
    _ = try ed.runAction(.deleteWordBack);
    try expectText(alloc, ed.buf, "let ");
}

pub fn ctrlDeleteDeletesAWordPartTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo_bar", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    _ = try ed.feedKey(.delete, .{ .ctrl = true });
    try expectText(alloc, ed.buf, "bar");
}

pub fn ctrlArrowsMoveByWordPartAltByWordTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "fooBar baz", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 3);
    _ = try ed.feedKey(.right, .{ .alt = true });
    try testz.expectEqual(ed.cursor, 7);
    _ = try ed.feedKey(.left, .{ .alt = true });
    try testz.expectEqual(ed.cursor, 0);
    // Ctrl+Shift selects by part.
    _ = try ed.feedKey(.right, .{ .ctrl = true, .shift = true });
    try testz.expectEqual(ed.mode, .select);
    try testz.expectEqual(ed.selectionSpan().?.hi, 3);
}

pub fn toggleWordWrapFlipsWrapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    try testz.expectFalse(ed.wrap);
    _ = try ed.feedKey(.z, .{ .alt = true });
    try testz.expectTrue(ed.wrap);
    _ = try ed.runAction(.toggleWordWrap);
    try testz.expectFalse(ed.wrap);
}

pub fn jumpToExtendsASelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two three", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "v");
    try testz.expectTrue(ed.jumpTo(8));
    try testz.expectEqual(ed.mode, .visual);
    try testz.expectEqual(ed.selectionSpan().?.lo, 0);
    // Normal mode stays on a character.
    _ = try keys.feed(&ed, "<esc>");
    try testz.expectTrue(ed.jumpTo(99));
    try testz.expectEqual(ed.cursor, 12);
    _ = try keys.feed(&ed, ":");
    try testz.expectFalse(ed.jumpTo(0));
}

// ─── Jump labels ─────────────────────────────────────────────────────────

const jump = zoe.jump;

pub fn jumpCollectsWordStartsOnTheRowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(jump.Target) = .empty;
    defer out.deinit(alloc);
    // A tab is four columns; `.` and blanks start nothing.
    try jump.collectRow(alloc, &out, "\tab.cd ef", 100, 3, 0, 80, .{ .tab_width = 4 });
    try testz.expectEqual(out.items.len, 3);
    try testz.expectEqual(out.items[0].off, 101);
    try testz.expectEqual(out.items[0].col, 4);
    try testz.expectEqual(out.items[1].off, 104);
    try testz.expectEqual(out.items[1].col, 7);
    try testz.expectEqual(out.items[2].row, 3);
    // Only the columns the row shows: scrolled right by 5, 3 wide.
    out.clearRetainingCapacity();
    try jump.collectRow(alloc, &out, "\tab.cd ef", 100, 0, 5, 3, .{ .tab_width = 4 });
    try testz.expectEqual(out.items.len, 1);
    try testz.expectEqual(out.items[0].off, 104);
    try testz.expectEqual(out.items[0].col, 2);
}

pub fn jumpLabelsTheNearestFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const cands = [_]jump.Target{
        .{ .off = 1, .row = 0, .col = 0 },
        .{ .off = 2, .row = 5, .col = 9 },
        .{ .off = 3, .row = 5, .col = 2 },
    };
    var j = try jump.Jump.init(alloc, &cands, 5, 0);
    defer j.deinit(alloc);
    try testz.expectEqual(j.targets.items[0].off, 3);
    try testz.expectEqual(j.targets.items[1].off, 2);
    try testz.expectEqual(j.targets.items[2].off, 1);
    try testz.expectEqualStr(&jump.Jump.labelOf(0), "aa");
    try testz.expectEqualStr(&jump.Jump.labelOf(1), "as");
    try testz.expectEqualStr(&jump.Jump.labelOf(jump.alphabet.len), "sa");
}

pub fn jumpNarrowsBacksUpAndChoosesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cands: std.ArrayList(jump.Target) = .empty;
    defer cands.deinit(alloc);
    // Thirty targets on one row: `aa` .. `am`, then `sa` .. `sf`.
    for (0..30) |i| try cands.append(alloc, .{ .off = i * 10, .row = 0, .col = i * 2 });
    var j = try jump.Jump.init(alloc, cands.items, 0, 0);
    defer j.deinit(alloc);

    var buf: [2]u8 = undefined;
    try testz.expectEqualStr(j.shown(27, &buf).?, "ss");
    try testz.expectTrue(j.key('s') == .narrowed);
    // Only the `s` labels are left, each showing its second letter.
    try testz.expectEqual(j.shown(0, &buf), null);
    try testz.expectEqualStr(j.shown(27, &buf).?, "s");
    // Backspace puts the whole set back.
    try testz.expectTrue(j.back());
    try testz.expectEqualStr(j.shown(0, &buf).?, "aa");
    try testz.expectFalse(j.back());

    try testz.expectTrue(j.key('s') == .narrowed);
    const step = j.key('d');
    try testz.expectEqual(step.chosen, j.targets.items[28].off);
}

pub fn jumpMissesALetterNoLabelHasTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const cands = [_]jump.Target{ .{ .off = 1, .row = 0, .col = 0 }, .{ .off = 5, .row = 0, .col = 4 } };
    var j = try jump.Jump.init(alloc, &cands, 0, 0);
    defer j.deinit(alloc);
    // Two targets are `aa` and `as`: nothing starts with `s`.
    try testz.expectTrue(j.key('s') == .miss);
    try testz.expectTrue(j.key('1') == .miss);
    try testz.expectTrue(j.key('a') == .narrowed);
    try testz.expectTrue(j.key('d') == .miss);
    try testz.expectEqual(j.key('s').chosen, 5);
}

pub fn motionFirstNonBlankAndGotoLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "one\n    two\nthree");
    defer buf.deinit();
    try testz.expectEqual(motion.firstNonBlank(&buf, 4), 8);
    try testz.expectEqual(motion.gotoLine(&buf, 1), 8);
    try testz.expectEqual(motion.gotoLine(&buf, 99), 12); // clamped to the last
}

pub fn motionClampNormalPullsOffTheNewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc\ndef");
    defer buf.deinit();
    try testz.expectEqual(motion.clampNormal(&buf, 3), 2);
    // An empty line has exactly one legal position.
    var empty = try Buffer.initFromText(alloc, "\nx");
    defer empty.deinit();
    try testz.expectEqual(motion.clampNormal(&empty, 0), 0);
}

// ─── Editor: modes ──────────────────────────────────────────────────────

pub fn editorStartsInNormalModeAndIgnoresTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // "zzz" is not a command, so nothing is typed into the buffer -- the
    // whole point of a modal editor.
    try expectEdit(alloc, "abc", "zzz", "abc");
}

pub fn editorInsertModeTypesTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "world", "ihello <esc>", "hello world");
}

pub fn editorEscapeStepsCursorBackTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A!<esc>");
    try testz.expectEqual(ed.mode, .normal);
    // "abc!" with the cursor left on the `!`, not past it.
    try testz.expectEqual(ed.cursor, 3);
}

pub fn editorAppendAtLineEndTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "ab\ncd", "A!<esc>", "ab!\ncd");
    try expectEdit(alloc, "ab\ncd", "a!<esc>", "a!b\ncd");
    try expectEdit(alloc, "  ab", "Ix<esc>", "  xab");
}

pub fn editorOpenLineBelowAndAboveTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "one\ntwo", "onew<esc>", "one\nnew\ntwo");
    try expectEdit(alloc, "one\ntwo", "Onew<esc>", "new\none\ntwo");
}

pub fn editorBackspaceJoinsLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "ab\ncd", "ji<bs><esc>", "abcd");
}

pub fn editorEnterSplitsLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "abcd", "lli<cr><esc>", "ab\ncd");
}

pub fn editorInsertModeAcceptsMultibyteTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    _ = try ed.feedText("\u{65e5}\u{672c}"); // committed IME text
    _ = try keys.feed(&ed, "<esc>");
    try expectText(alloc, ed.buf, "\u{65e5}\u{672c}");
}

// ─── Editor: motions and counts ─────────────────────────────────────────

pub fn editorCountedMotionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdefgh", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "3l");
    try testz.expectEqual(ed.cursor, 3);
    _ = try keys.feed(&ed, "12l"); // clamped to the line's last character
    try testz.expectEqual(ed.cursor, 7);
}

pub fn editorZeroIsLineStartNotACountTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdef", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "4l0");
    try testz.expectEqual(ed.cursor, 0);
    // But `0` after a digit is part of the count.
    _ = try keys.feed(&ed, "10l");
    try testz.expectEqual(ed.cursor, 5);
}

pub fn editorGotoLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\nfour", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "G");
    try testz.expectEqual(ed.pos().line, 3);
    _ = try keys.feed(&ed, "gg");
    try testz.expectEqual(ed.pos().line, 0);
    _ = try keys.feed(&ed, "3G");
    try testz.expectEqual(ed.pos().line, 2);
    _ = try keys.feed(&ed, "2gg");
    try testz.expectEqual(ed.pos().line, 1);
}

pub fn editorStickyColumnSurvivesAShortLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdef\nx\nabcdef", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "4l"); // column 4 of line 0
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.pos().col, 0); // clamped on the short line
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.pos().col, 4); // and back out again
}

/// `"l0\nl1\n...\nl<n-1>"` -- a buffer tall enough to page through.
fn numberedLines(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i > 0) try out.append(alloc, '\n');
        try out.print(alloc, "l{d}", .{i});
    }
    return out.toOwnedSlice(alloc);
}

pub fn editorPageDownAndUpMoveByPageLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 100);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    // Default page is 35 lines.
    _ = try keys.feed(&ed, "<page_down>");
    try testz.expectEqual(ed.pos().line, 35);
    _ = try keys.feed(&ed, "<page_down>");
    try testz.expectEqual(ed.pos().line, 70);
    _ = try keys.feed(&ed, "<page_up>");
    try testz.expectEqual(ed.pos().line, 35);
    // Clamped at the ends, never wrapping.
    _ = try keys.feed(&ed, "<page_up>");
    _ = try keys.feed(&ed, "<page_up>");
    try testz.expectEqual(ed.pos().line, 0);
}

pub fn editorPageLinesIsConfigurableTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 40);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    ed.page_lines = 15; // what `zoe.conf.lua`'s `page_lines` would set
    _ = try keys.feed(&ed, "<page_down>");
    try testz.expectEqual(ed.pos().line, 15);
}

pub fn editorCtrlDAndCtrlUPageInNormalModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 40);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    // Ctrl carries no character, so these arrive as named keys.
    _ = try ed.feedKey(.d, .{ .ctrl = true });
    try testz.expectEqual(ed.pos().line, 35);
    _ = try ed.feedKey(.u, .{ .ctrl = true });
    try testz.expectEqual(ed.pos().line, 0);
    // Plain `d` (via the text stream) is still the delete operator.
    _ = try keys.feed(&ed, "d");
    try testz.expectEqual(ed.operator.?, 'd');
}

pub fn editorInsertCtrlArrowsJumpByWordTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim's `w` / `b`: punctuation is its own word, lines are crossed.
    var ed = try Editor.initFromText(alloc, "foo.bar baz\nqux", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 3);
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 4);
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 8);
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 12);
    _ = try ed.feedKey(.left, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 8);
    _ = try ed.feedKey(.left, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 4);
    try testz.expectEqual(ed.mode, .insert);
}

pub fn editorInsertCtrlHomeEndGoToFileEndsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "ji");
    _ = try ed.feedKey(.end, .{ .ctrl = true });
    // Past the last character, so typing appends to the file.
    try testz.expectEqual(ed.cursor, 13);
    _ = try ed.feedText("!");
    const tail = try ed.buf.read(alloc, 8, 14);
    defer alloc.free(tail);
    try testz.expectEqualStr(tail, "three!");
    _ = try ed.feedKey(.home, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 0);
    // Plain Home / End stay line-local.
    _ = try ed.feedKey(.end, .{});
    try testz.expectEqual(ed.cursor, 3);
}

/// Bound globally, so normal mode has them too, not only insert.
pub fn editorNormalCtrlHomeEndGoToFileEndsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    try testz.expectEqual(ed.mode, .normal);
    _ = try ed.feedKey(.end, .{ .ctrl = true });
    // On the last line, and still in normal mode.
    try testz.expectTrue(ed.cursor >= 8);
    try testz.expectEqual(ed.mode, .normal);
    _ = try ed.feedKey(.home, .{ .ctrl = true });
    try testz.expectEqual(ed.cursor, 0);
    try testz.expectEqual(ed.mode, .normal);
    // With Shift, a selection from the cursor to the end of the file.
    _ = try ed.feedKey(.end, .{ .ctrl = true, .shift = true });
    try testz.expectEqual(ed.mode, .visual);
    try testz.expectTrue(ed.cursor >= 8);
}

// ─── Editor: edits ──────────────────────────────────────────────────────

pub fn editorDeleteCharTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "abcdef", "x", "bcdef");
    try expectEdit(alloc, "abcdef", "3x", "def");
    try expectEdit(alloc, "abcdef", "llX", "acdef");
    // `x` never eats the newline out from under the line.
    try expectEdit(alloc, "ab\ncd", "l5x", "a\ncd");
}

pub fn editorDeleteToLineEndTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "abcdef\nxyz", "llD", "ab\nxyz");
    try expectEdit(alloc, "abcdef", "llC!<esc>", "ab!");
}

pub fn editorSubstituteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "abc", "sX<esc>", "Xbc");
}

pub fn editorDeleteLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "one\ntwo\nthree", "jdd", "one\nthree");
    try expectEdit(alloc, "one\ntwo\nthree", "2dd", "three");
    // The last line takes the newline *before* it, leaving no blank line.
    try expectEdit(alloc, "one\ntwo", "jdd", "one");
    // Deleting the only line leaves an empty buffer, not a stray newline.
    try expectEdit(alloc, "only", "dd", "");
}

pub fn editorDeleteWordTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo bar baz", "dw", "bar baz");
    try expectEdit(alloc, "foo bar baz", "2dw", "baz");
    // `dw` on the last word of a line stops at the line end rather than
    // pulling the next line up.
    try expectEdit(alloc, "foo bar\nbaz", "wdw", "foo \nbaz");
}

pub fn editorDeleteWithMotionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo bar", "$db", "foo r");
    try expectEdit(alloc, "abcdef", "3ld0", "def");
    try expectEdit(alloc, "abcdef", "lld$", "ab");
    try expectEdit(alloc, "abcdef", "2dl", "cdef");
    try expectEdit(alloc, "abcdef", "3l2dh", "adef");
    try expectEdit(alloc, "foo bar", "de", " bar");
}

pub fn editorLinewiseDeleteMotionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "one\ntwo\nthree\nfour", "dj", "three\nfour");
    try expectEdit(alloc, "one\ntwo\nthree\nfour", "2jdk", "one\nfour");
    try expectEdit(alloc, "one\ntwo\nthree\nfour", "jdG", "one");
    try expectEdit(alloc, "one\ntwo\nthree\nfour", "2jdgg", "four");
}

pub fn editorOperatorCountsMultiplyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim's rule: the count before the operator times the motion's own.
    try expectEdit(alloc, "a b c d e f g", "2d3w", "g");
}

pub fn editorEscapeCancelsAPendingOperatorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The `d` is abandoned, so the following `w` is a plain motion.
    var ed = try Editor.initFromText(alloc, "foo bar", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "d<esc>w");
    try expectText(alloc, ed.buf, "foo bar");
    try testz.expectEqual(ed.cursor, 4);
}

// ─── Editor: visual mode & clipboard ────────────────────────────────────

/// Runs `script` and asserts the resulting outcome is a `set_clipboard`
/// carrying `expected`.
fn expectClipboard(alloc: std.mem.Allocator, text: []const u8, script: []const u8, expected: []const u8) !void {
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    switch (try keys.feed(&ed, script)) {
        .set_clipboard => |got| try testz.expectEqualStr(got, expected),
        else => try testz.fail(),
    }
}

pub fn visualCharwiseYankReportsSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `v` from the start, `e` to the end of "foo", `y` yanks it inclusive.
    try expectClipboard(alloc, "foo bar", "vey", "foo");
}

pub fn visualCharwiseYankLeavesNormalModeAtSelectionStartTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo bar", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "llvey");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectTrue(ed.select_anchor == null);
    try testz.expectEqual(ed.cursor, 2);
}

pub fn visualLinewiseYankTakesWholeLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectClipboard(alloc, "one\ntwo\nthree", "Vjy", "one\ntwo\n");
}

pub fn visualDeleteRemovesSelectionAndYanksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello world", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, "vlld")) {
        .set_clipboard => |got| try testz.expectEqualStr(got, "hel"),
        else => try testz.fail(),
    }
    try expectText(alloc, ed.buf, "lo world");
    try testz.expectEqual(ed.mode, .normal);
}

pub fn visualChangeEntersInsertModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vlc");
    try testz.expectEqual(ed.mode, .insert);
    try expectText(alloc, ed.buf, "llo");
}

pub fn visualModeSwitchesCharwiseToLinewiseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vV");
    try testz.expectEqual(ed.mode, .visual_line);
    // A second `v`/`V` on the matching submode leaves visual mode.
    _ = try keys.feed(&ed, "V");
    try testz.expectEqual(ed.mode, .normal);
}

pub fn visualCountedGotoLineExtendsSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `3gg` while visual keeps the count for the `gg` and grows the
    // selection to line 3.
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\nfour", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "v3gg");
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(ed.buf.lineAt(span.hi -| 1), 2); // through line 3
}

pub fn visualEscapeReturnsToNormalTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vl<esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectTrue(ed.select_anchor == null);
}

pub fn visualPasteReturnsAPasteOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello", null);
    defer ed.deinit();
    // `vll` selects "hel"; `p` drops it and asks the host to splice the
    // clipboard in.
    switch (try keys.feed(&ed, "vllp")) {
        .paste => |p| try testz.expectTrue(!p.after),
        else => try testz.fail(),
    }
    try expectText(alloc, ed.buf, "lo");
    try testz.expectEqual(ed.mode, .normal);
}

pub fn normalDeleteFeedsTheClipboardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim's unnamed register: `x`, `dd`, `dw` all land on the clipboard.
    try expectClipboard(alloc, "abc", "x", "a");
    try expectClipboard(alloc, "one\ntwo", "dd", "one\n");
    try expectClipboard(alloc, "foo bar", "dw", "foo ");
}

pub fn normalYankOperatorReportsClipboardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectClipboard(alloc, "one\ntwo\nthree", "yy", "one\n");
    try expectClipboard(alloc, "foo bar baz", "yw", "foo ");
    try expectClipboard(alloc, "one\ntwo\nthree", "yj", "one\ntwo\n");
}

pub fn normalYankLeavesBufferUnchangedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jyy");
    try expectText(alloc, ed.buf, "one\ntwo");
}

pub fn normalPasteAndPutTextCharwiseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, "p")) {
        .paste => |p| try testz.expectTrue(p.after),
        else => try testz.fail(),
    }
    // The host would call `putText` with whatever the clipboard held.
    try ed.putText("XY", true);
    try expectText(alloc, ed.buf, "aXYbc");
    try testz.expectEqual(ed.cursor, 2);
}

pub fn putTextLinewisePastesWholeLinesBelowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    try ed.putText("new\n", true); // `p` on line 1
    try expectText(alloc, ed.buf, "one\nnew\ntwo");
}

pub fn putTextLinewiseAboveTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    try ed.putText("new\n", false); // `P` on line 1
    try expectText(alloc, ed.buf, "new\none\ntwo");
}

pub fn putTextLinewiseOnLastLineAddsTheSeparatorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "j"); // on "two", the last line, no trailing \n
    try ed.putText("new\n", true);
    try expectText(alloc, ed.buf, "one\ntwo\nnew\n");
}

pub fn selectionSpanCharwiseIsInclusiveTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vll"); // anchor 0, cursor 2
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 3); // includes the cursor cell
    try testz.expectTrue(!span.linewise);
}

pub fn selectionSpanLinewiseCoversWholeLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jVj"); // lines 1..2
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 4);
    try testz.expectEqual(span.hi, 13); // "two\nthree" through the end of the buffer
    try testz.expectTrue(span.linewise);
}

pub fn clipboardCopyWithNoSelectionTakesTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "j");
    switch (try ed.clipboardCopy()) {
        .set_clipboard => |got| try testz.expectEqualStr(got, "two\n"),
        else => try testz.fail(),
    }
    try expectText(alloc, ed.buf, "one\ntwo"); // copy never mutates
}

pub fn clipboardCutWithNoSelectionRemovesTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "j");
    switch (try ed.clipboardCut()) {
        .set_clipboard => |got| try testz.expectEqualStr(got, "two\n"),
        else => try testz.fail(),
    }
    try expectText(alloc, ed.buf, "one\nthree");
}

pub fn clipboardCopyUsesTheVisualSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello world", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vee"); // "hello world" -> through "world"
    switch (try ed.clipboardCopy()) {
        .set_clipboard => |got| try testz.expectEqualStr(got, "hello world"),
        else => try testz.fail(),
    }
    try testz.expectEqual(ed.mode, .normal);
}

/// Ctrl+A from normal mode: charwise visual over the whole buffer, so
/// `y` / `d` take everything.
pub fn selectAllFromNormalIsVisualTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jl<c-a>");
    try testz.expectEqual(ed.mode, .visual);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 7);
    try expectEdit(alloc, "one\ntwo", "<c-a>d", "");
}

/// Ctrl+A from insert mode: select mode, so typing replaces it all and
/// one undo brings it back.
pub fn selectAllFromInsertIsSelectModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i<c-a>");
    try testz.expectEqual(ed.mode, .select);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 7);
    try expectEdit(alloc, "one\ntwo", "i<c-a>new<esc>", "new");
    try expectEdit(alloc, "one\ntwo", "i<c-a>new<c-z>", "one\ntwo");
    // Nothing to select in an empty buffer: insert mode stays.
    var empty = try Editor.initFromText(alloc, "", null);
    defer empty.deinit();
    _ = try keys.feed(&empty, "i<c-a>");
    try testz.expectEqual(empty.mode, .insert);
}

pub fn clipboardCopyKeepsASelectAllSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i<c-a>");
    switch (try ed.clipboardCopy()) {
        .set_clipboard => |got| try testz.expectEqualStr(got, "one\ntwo"),
        else => try testz.fail(),
    }
    try testz.expectEqual(ed.mode, .select);
}

pub fn mouseDragBuildsACharwiseSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello world", null);
    defer ed.deinit();
    ed.setVisualSelection(2, 7);
    try testz.expectEqual(ed.mode, .visual);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 2);
    try testz.expectEqual(span.hi, 8);
}

pub fn dropSelectionRemovesSelectedTextWithoutClipboardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vll");
    try ed.dropSelection();
    try expectText(alloc, ed.buf, "lo");
    try testz.expectEqual(ed.mode, .normal);
}

// ─── Editor: command line ───────────────────────────────────────────────

pub fn commandLineWriteReturnsAnOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    const outcome = try keys.feed(&ed, ":w<cr>");
    switch (outcome) {
        .write => |w| {
            try testz.expectTrue(w.path == null);
            try testz.expectFalse(w.force);
        },
        else => try testz.fail(),
    }
    try testz.expectEqual(ed.mode, .normal);
}

pub fn commandLineWriteCarriesItsArgumentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    const outcome = try keys.feed(&ed, ":w out.txt<cr>");
    switch (outcome) {
        .write => |w| try testz.expectEqualStr(w.path.?, "out.txt"),
        else => try testz.fail(),
    }
}

pub fn commandLineQuitRefusesADirtyBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");

    const refused = try keys.feed(&ed, ":q<cr>");
    switch (refused) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E37:"));

    // `!` overrides.
    const forced = try keys.feed(&ed, ":q!<cr>");
    switch (forced) {
        .quit => |q| try testz.expectTrue(q.force),
        else => try testz.fail(),
    }
}

pub fn commandLineBufferStepReturnsADirectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    switch (try keys.feed(&ed, ":bn<cr>")) {
        .buffer_step => |b| try testz.expectTrue(b.forward),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":bp<cr>")) {
        .buffer_step => |b| try testz.expectFalse(b.forward),
        else => try testz.fail(),
    }
    // The spelled-out forms are the same commands.
    switch (try keys.feed(&ed, ":bnext<cr>")) {
        .buffer_step => |b| try testz.expectTrue(b.forward),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":bprevious<cr>")) {
        .buffer_step => |b| try testz.expectFalse(b.forward),
        else => try testz.fail(),
    }
}

pub fn commandLineSplitAndCloseNameTheGroupCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    // Bare: move the current buffer into the new group.
    switch (try keys.feed(&ed, ":vsp<cr>")) {
        .split => |sp| {
            try testz.expectTrue(sp.vertical);
            try testz.expectTrue(sp.path == null);
        },
        else => try testz.fail(),
    }
    // With a path, and the long spelling.
    switch (try keys.feed(&ed, ":split other.zig<cr>")) {
        .split => |sp| {
            try testz.expectFalse(sp.vertical);
            try testz.expectEqualStr(sp.path.?, "other.zig");
        },
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":clo<cr>")) {
        .close_group => {},
        else => try testz.fail(),
    }
    // A dirty buffer splits and closes freely: its tab moves along, so
    // nothing is abandoned.
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":close<cr>")) {
        .close_group => {},
        else => try testz.fail(),
    }
}

pub fn commandLineBufferDeleteRefusesADirtyBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    // Clean: `:bd` closes.
    switch (try keys.feed(&ed, ":bd<cr>")) {
        .buffer_close => |b| try testz.expectFalse(b.force),
        else => try testz.fail(),
    }

    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":bd<cr>")) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E37:"));

    // `!` overrides, the same guard `:q` uses.
    switch (try keys.feed(&ed, ":bd!<cr>")) {
        .buffer_close => |b| try testz.expectTrue(b.force),
        else => try testz.fail(),
    }
}

pub fn commandLineEnewOpensAScratchTabTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // A modified buffer doesn't stop it: the new tab sits beside it.
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":enew<cr>")) {
        .buffer_new => {},
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":ene<cr>")) {
        .buffer_new => {},
        else => try testz.fail(),
    }
}

pub fn commandLineQuitAfterSaveIsCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");
    ed.markSaved();

    switch (try keys.feed(&ed, ":q<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn commandLineGotoLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":3<cr>");
    try testz.expectEqual(ed.pos().line, 2);
}

pub fn commandLineDollarAndDotAddressesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\nfour\nfive", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":$<cr>");
    try testz.expectEqual(ed.pos().line, 4);
    _ = try keys.feed(&ed, ":2<cr>");
    _ = try keys.feed(&ed, ":.<cr>");
    try testz.expectEqual(ed.pos().line, 1);
}

pub fn commandLineRelativeAddressesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 20);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":10<cr>"); // line 10 == index 9
    _ = try keys.feed(&ed, ":+5<cr>");
    try testz.expectEqual(ed.pos().line, 14);
    _ = try keys.feed(&ed, ":-3<cr>");
    try testz.expectEqual(ed.pos().line, 11);
    _ = try keys.feed(&ed, ":-<cr>"); // bare `-` is one line
    try testz.expectEqual(ed.pos().line, 10);
}

pub fn commandLineCountedMotionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 40);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":25<cr>"); // line index 24
    _ = try keys.feed(&ed, ":23k<cr>");
    try testz.expectEqual(ed.pos().line, 1);
    _ = try keys.feed(&ed, ":10j<cr>");
    try testz.expectEqual(ed.pos().line, 11);
}

pub fn commandLineChdirAndPwdReturnOutcomesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":cd /tmp<cr>")) {
        .chdir => |dir| try testz.expectEqualStr(dir.?, "/tmp"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":cd<cr>")) {
        .chdir => |dir| try testz.expectTrue(dir == null),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":cd -<cr>")) {
        .chdir => |dir| try testz.expectEqualStr(dir.?, "-"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":pwd<cr>")) {
        .pwd => {},
        else => try testz.fail(),
    }
}

pub fn commandLineUnknownCommandReportsE492Test(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":nope<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E492:"));
    try testz.expectEqual(ed.mode, .normal);
}

pub fn commandLineSetLinenoChangesTheGutterModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    try testz.expectEqual(ed.line_numbers, .absolute); // the default

    _ = try keys.feed(&ed, ":set lineno=relative<cr>");
    try testz.expectEqual(ed.line_numbers, .relative);
    try testz.expectEqual(ed.mode, .normal);

    _ = try keys.feed(&ed, ":set lineno=off<cr>");
    try testz.expectEqual(ed.line_numbers, .off);

    // Spaces around the `=` are tolerated.
    _ = try keys.feed(&ed, ":set lineno = absolute<cr>");
    try testz.expectEqual(ed.line_numbers, .absolute);
}

pub fn commandLineSetRejectsUnknownOptionAndValueTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, ":set spell=on<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E518:"));

    _ = try keys.feed(&ed, ":set lineno=sideways<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    // A bad value leaves the setting as it was.
    try testz.expectEqual(ed.line_numbers, .absolute);
}

pub fn commandLineSetTabOptionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // The defaults: a 4-cell expanding Tab, space dots shown.
    try testz.expectEqual(ed.tab_width, 4);
    try testz.expectTrue(ed.expand_tab);
    try testz.expectTrue(ed.show_whitespace);

    _ = try keys.feed(&ed, ":set tabwidth=8<cr>");
    try testz.expectEqual(ed.tab_width, 8);
    _ = try keys.feed(&ed, ":set expandtab=off<cr>");
    try testz.expectTrue(!ed.expand_tab);
    _ = try keys.feed(&ed, ":set whitespace=off<cr>");
    try testz.expectTrue(!ed.show_whitespace);
    _ = try keys.feed(&ed, ":set whitespace=on<cr>");
    try testz.expectTrue(ed.show_whitespace);

    // A width outside 1..max is refused and leaves the setting alone.
    _ = try keys.feed(&ed, ":set tabwidth=0<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectEqual(ed.tab_width, 8);
    _ = try keys.feed(&ed, ":set tabwidth=4096<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectEqual(ed.tab_width, 8);

    _ = try keys.feed(&ed, ":set whitespace=sometimes<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectTrue(ed.show_whitespace);
}

// ─── Soft wrap ──────────────────────────────────────────────────────────

const wrap_opts = zoe.display.Opts{ .tab_width = 4 };

/// Collects every row `text` wraps into at `width`.
fn wrapRows(text: []const u8, width: usize, out: []zoe.wrap.Row) usize {
    var it = zoe.wrap.Rows.init(text, wrap_opts, width);
    var n: usize = 0;
    while (it.next()) |row| : (n += 1) out[n] = row;
    return n;
}

pub fn wrapBreaksAfterTheLastSpaceThatFitsTest(_: std.Io, _: std.mem.Allocator) !void {
    var rows: [8]zoe.wrap.Row = undefined;
    const n = wrapRows("the quick brown fox", 10, &rows);
    try testz.expectEqual(n, 2);
    // The space stays at the end of the row it follows.
    try testz.expectEqual(rows[0].start_col, 0);
    try testz.expectEqual(rows[0].end_col, 10);
    try testz.expectEqual(rows[0].end_byte, 10);
    try testz.expectEqual(rows[1].start_col, 10);
    try testz.expectEqual(rows[1].end_col, 19);
    try testz.expectEqual(rows[1].end_byte, 19);
}

pub fn wrapCutsAWordWithNoSpaceAtThePaneEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    var rows: [8]zoe.wrap.Row = undefined;
    const n = wrapRows("abcdefghij", 4, &rows);
    try testz.expectEqual(n, 3);
    try testz.expectEqual(rows[0].end_col, 4);
    try testz.expectEqual(rows[1].end_col, 8);
    try testz.expectEqual(rows[2].end_col, 10);
}

pub fn wrapEmptyAndExactlyFullLinesAreOneRowTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(zoe.wrap.rowCount("", wrap_opts, 4), 1);
    // A line that fills its row exactly doesn't grow a blank one.
    try testz.expectEqual(zoe.wrap.rowCount("abcd", wrap_opts, 4), 1);
    try testz.expectEqual(zoe.wrap.rowCount("abcde", wrap_opts, 4), 2);
}

pub fn wrapNeverSplitsAWideCharacterTest(_: std.Io, _: std.mem.Allocator) !void {
    var rows: [8]zoe.wrap.Row = undefined;
    // Two columns each in a three-column pane: one per row.
    const n = wrapRows("日本語", 3, &rows);
    try testz.expectEqual(n, 3);
    try testz.expectEqual(rows[0].end_col, 2);
    try testz.expectEqual(rows[1].start_col, 2);
    try testz.expectEqual(rows[1].end_col, 4);
    // Wider than the pane altogether: still a row of its own.
    try testz.expectEqual(zoe.wrap.rowCount("日本", wrap_opts, 1), 2);
}

pub fn wrapRowOfColPutsTheEndOfLineOnTheLastRowTest(_: std.Io, _: std.mem.Allocator) !void {
    const text = "the quick brown fox";
    try testz.expectEqual(zoe.wrap.rowOfCol(text, wrap_opts, 10, 0).index, 0);
    try testz.expectEqual(zoe.wrap.rowOfCol(text, wrap_opts, 10, 9).index, 0);
    try testz.expectEqual(zoe.wrap.rowOfCol(text, wrap_opts, 10, 12).index, 1);
    // The insert-mode caret past the last character.
    try testz.expectEqual(zoe.wrap.rowOfCol(text, wrap_opts, 10, 19).index, 1);
}

/// A wrapped editor: "aaaa bbbb cccc" breaks into three five-column rows
/// ("aaaa ", "bbbb ", "cccc"), then a short second line.
fn wrappedEditor(alloc: std.mem.Allocator) !Editor {
    var ed = try Editor.initFromText(alloc, "aaaa bbbb cccc\nxy", null);
    ed.wrap = true;
    ed.wrap_cols = 5;
    return ed;
}

pub fn wrapJAndKMoveByScreenRowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try wrappedEditor(alloc);
    defer ed.deinit();
    _ = try keys.feed(&ed, "l"); // column 1 of the first row
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.cursor, 6); // column 1 of "bbbb "
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.cursor, 11); // column 1 of "cccc"
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.cursor, 16); // on to the next line: "xy"
    _ = try keys.feed(&ed, "k");
    try testz.expectEqual(ed.cursor, 11); // back onto the last row
    _ = try keys.feed(&ed, "<up>");
    try testz.expectEqual(ed.cursor, 6);
    _ = try keys.feed(&ed, "<down>");
    try testz.expectEqual(ed.cursor, 11);
}

pub fn wrapRowMoveKeepsItsColumnAcrossAShortRowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdefgh\nab\nabcdefgh", null);
    defer ed.deinit();
    ed.wrap = true;
    ed.wrap_cols = 5;
    _ = try keys.feed(&ed, "6l"); // "fgh" row, column 1 (byte 6)
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.pos().line, 1);
    try testz.expectEqual(ed.pos().col, 1); // "ab" is long enough
    _ = try keys.feed(&ed, "jj");
    try testz.expectEqual(ed.pos().line, 2);
    try testz.expectEqual(ed.pos().col, 6); // second row, column 1 again
}

pub fn wrapCountedJStillMovesByLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try wrappedEditor(alloc);
    defer ed.deinit();
    _ = try keys.feed(&ed, "1j");
    try testz.expectEqual(ed.pos().line, 1);
}

pub fn wrapOffJMovesByLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try wrappedEditor(alloc);
    defer ed.deinit();
    ed.wrap = false;
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.pos().line, 1);
}

pub fn commandLineSetWrapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    try testz.expectTrue(!ed.wrap);
    _ = try keys.feed(&ed, ":set wrap=on<cr>");
    try testz.expectTrue(ed.wrap);
    _ = try keys.feed(&ed, ":set nowrap<cr>");
    try testz.expectTrue(!ed.wrap);
    _ = try keys.feed(&ed, ":set wrap<cr>");
    try testz.expectTrue(ed.wrap);
    _ = try keys.feed(&ed, ":set wrap=maybe<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectTrue(ed.wrap);
}

/// `layoutRowMap`'s view of a fixed list of lines.
const TestLines = struct {
    lines: []const []const u8,
    pub fn count(self: TestLines) usize {
        return self.lines.len;
    }
    pub fn text(self: TestLines, alloc: std.mem.Allocator, line: usize) ![]u8 {
        return alloc.dupe(u8, self.lines[line]);
    }
};

pub fn layoutRowMapWrapsFromAPartScrolledLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var map: std.ArrayList(zoe.render.RowView) = .empty;
    defer map.deinit(alloc);
    const lines = TestLines{ .lines = &.{ "aaaa bbbb", "x" } };
    // Scrolled one row into the first line.
    try zoe.render.layoutRowMap(alloc, &map, lines, 0, 1, 0, 4, 5, true, wrap_opts, &.{});
    try testz.expectEqual(map.items.len, 4);
    try testz.expectEqual(map.items[0].line, 0);
    try testz.expectEqual(map.items[0].sub, 1);
    try testz.expectEqual(map.items[0].left, 5);
    try testz.expectEqual(map.items[0].cols, 4);
    try testz.expectTrue(map.items[0].last);
    try testz.expectEqual(map.items[1].line, 1);
    try testz.expectEqual(map.items[1].sub, 0);
    try testz.expectTrue(map.items[2].pastEnd(2));
    try testz.expectTrue(map.items[3].pastEnd(2));
}

pub fn layoutRowMapUnwrappedIsOneRowPerLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var map: std.ArrayList(zoe.render.RowView) = .empty;
    defer map.deinit(alloc);
    const lines = TestLines{ .lines = &.{ "aaaa bbbb", "x", "y" } };
    try zoe.render.layoutRowMap(alloc, &map, lines, 1, 0, 3, 2, 5, false, wrap_opts, &.{});
    try testz.expectEqual(map.items.len, 2);
    try testz.expectEqual(map.items[0].line, 1);
    try testz.expectEqual(map.items[1].line, 2);
    try testz.expectEqual(map.items[0].left, 3);
    try testz.expectEqual(map.items[0].cols, 5);
}

pub fn rowMapHashSeesARowCountChangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var map: std.ArrayList(zoe.render.RowView) = .empty;
    defer map.deinit(alloc);
    try zoe.render.layoutRowMap(alloc, &map, TestLines{ .lines = &.{ "aaaa", "x" } }, 0, 0, 0, 3, 5, true, wrap_opts, &.{});
    const before = zoe.render.rowMapHash(map.items);
    // The first line grew a second row, pushing "x" down.
    try zoe.render.layoutRowMap(alloc, &map, TestLines{ .lines = &.{ "aaaa bb", "x" } }, 0, 0, 0, 3, 5, true, wrap_opts, &.{});
    try testz.expectNotEqual(zoe.render.rowMapHash(map.items), before);
}

pub fn insertTabExpandsToTheNextStopTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();

    // Column 0: the full width.
    _ = try keys.feed(&ed, "i<tab>x");
    try expectText(alloc, ed.buf, "    x");

    // Column 5 now, so the next stop is 3 cells away, not 4.
    _ = try keys.feed(&ed, "<tab>y");
    try expectText(alloc, ed.buf, "    x   y");
}

pub fn insertTabHonoursTabWidthAndExpandTabTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, ":set tabwidth=2<cr>i<tab>x");
    try expectText(alloc, ed.buf, "  x");

    // `expandtab=off` puts the byte itself in, whatever the width is.
    _ = try keys.feed(&ed, "<esc>:set expandtab=off<cr>A<tab>z");
    try expectText(alloc, ed.buf, "  x\tz");
}

pub fn insertTabStepsOverAnExistingTabTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A line that already holds a tab: the stop is measured in display
    // columns, so the tab counts as the cells it covers, not one byte.
    var ed = try Editor.initFromText(alloc, "\tab", null);
    defer ed.deinit();

    // Append at end of line: the tab covers columns 0..3 and `ab` takes
    // 4 and 5, so the Tab is typed at column 6 and inserts the two
    // spaces that reach the stop at 8 -- not four.
    _ = try keys.feed(&ed, "A<tab>z");
    try expectText(alloc, ed.buf, "\tab  z");
}

pub fn commandLineEscapeAbandonsTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":q<esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectTrue(ed.cmdline.isEmpty());
}

pub fn commandLineBackspaceOverTheColonLeavesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":w<bs><bs>");
    try testz.expectEqual(ed.mode, .normal);
}

pub fn commandLineIsARealEditableFieldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The `:` line is glyphwire's shared `LineEdit` now, so a long path
    // can be fixed in place instead of backspaced away. Driven through
    // `feedKey` rather than `keys.feed`, which has no notation for a
    // modifier chord.
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try ed.feedText(":");
    _ = try ed.feedText("e /home/me/notes.md");

    // Ctrl+Backspace drops one path segment, not the whole argument.
    _ = try ed.feedKey(.backspace, .{ .ctrl = true });
    try testz.expectEqualStr(ed.cmdline.text(), "e /home/me/notes.");
    // Home, then a word jump over the `e`, then more typing: movement
    // the old append-only line simply had no key for.
    _ = try ed.feedKey(.home, .{});
    try testz.expectEqual(ed.cmdline.caret, @as(usize, 0));
    _ = try ed.feedKey(.right, .{ .ctrl = true });
    _ = try ed.feedText("dit");
    try testz.expectEqualStr(ed.cmdline.text(), "edit /home/me/notes.");
}

pub fn commandLineBackspaceInTheMiddleDoesNotLeaveTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Only an *empty* line leaves command mode on Backspace; with the
    // caret moved to the front there is still a line, so the key is the
    // field's no-op rather than the mode's exit.
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try ed.feedText(":wq");
    _ = try ed.feedKey(.home, .{});
    _ = try ed.feedKey(.backspace, .{});
    try testz.expectEqual(ed.mode, .command);
    try testz.expectEqualStr(ed.cmdline.text(), "wq");
}

pub fn commandLineRunsTheWholeLineWhereverTheCaretIsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Enter runs what is on the line wherever the caret happens to be --
    // the field reports `.submit`, it does not split the text.
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try ed.feedText(":q");
    _ = try ed.feedKey(.home, .{});
    const out = try ed.feedKey(.enter, .{});
    try testz.expectTrue(out == .quit);
    try testz.expectEqual(ed.mode, .normal);
}

// ─── Editor: :e and loadText ────────────────────────────────────────────

pub fn editorLoadTextReplacesTheBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "old\ncontent", "a.txt");
    defer ed.deinit();
    _ = try keys.feed(&ed, "jll");

    try ed.loadText("brand new", "b.txt");
    try expectText(alloc, ed.buf, "brand new");
    try testz.expectEqualStr(ed.path.?, "b.txt");
    // A fresh file starts at the top, unmodified, in normal mode.
    try testz.expectEqual(ed.cursor, 0);
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectFalse(ed.buf.dirty);
}

pub fn commandLineEditReturnsAnOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    switch (try keys.feed(&ed, ":e notes.md<cr>")) {
        .edit => |path| try testz.expectEqualStr(path.?, "notes.md"),
        else => try testz.fail(),
    }
}

pub fn commandLineBareEditRefusesADirtyBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");

    // A *bare* `:e` re-reads this buffer over the top of the changes, so
    // it keeps the rule `:q` has -- unsaved work isn't discarded
    // silently.
    switch (try keys.feed(&ed, ":e<cr>")) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E37:"));

    switch (try keys.feed(&ed, ":e!<cr>")) {
        .edit => |path| try testz.expectTrue(path == null),
        else => try testz.fail(),
    }
}

pub fn commandLineEditWithAPathAbandonsNothingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");

    // `:e <path>` opens another tab now: this buffer stays open and
    // modified, so there is nothing to guard against.
    switch (try keys.feed(&ed, ":e other<cr>")) {
        .edit => |path| try testz.expectEqualStr(path.?, "other"),
        else => try testz.fail(),
    }
    try testz.expectTrue(ed.buf.dirty);
}

// ─── Tree flattening ────────────────────────────────────────────────────
//
// The tree's directory reads need a filesystem, so these build the
// flattened list directly -- which is the part the pane actually renders
// and the part expand/collapse has to get right.

fn fakeEntry(alloc: std.mem.Allocator, name: []const u8, is_dir: bool, depth: usize) !zoe.tree.Entry {
    return .{
        .name = try alloc.dupe(u8, name),
        .path = try alloc.dupe(u8, name),
        .is_dir = is_dir,
        .depth = depth,
    };
}

/// `src/` expanded, holding `core.zig` and a nested `sub/` with one file
/// in it, then a top-level `README`.
fn fakeTree(alloc: std.mem.Allocator) !zoe.Tree {
    var t: zoe.Tree = .{ .alloc = alloc };
    try t.roots.append(alloc, .{ .path = try alloc.dupe(u8, "/tmp"), .name = try alloc.dupe(u8, "tmp") });
    try t.entries.append(alloc, try fakeEntry(alloc, "src", true, 0));
    t.entries.items[0].expanded = true;
    try t.entries.append(alloc, try fakeEntry(alloc, "core.zig", false, 1));
    try t.entries.append(alloc, try fakeEntry(alloc, "sub", true, 1));
    t.entries.items[2].expanded = true;
    try t.entries.append(alloc, try fakeEntry(alloc, "deep.zig", false, 2));
    try t.entries.append(alloc, try fakeEntry(alloc, "README", false, 0));
    return t;
}

pub fn treeWidestColsIncludesIndentAndIconTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    const ic = zoe.tree.icon_cols;
    // "deep.zig" at depth 2: 2*2 indent + icon + 8 name.
    try testz.expectEqual(t.widestCols(), 4 + ic + 8);
    // "src" at depth 0: icon + 3 name.
    try testz.expectEqual(t.at(0).?.cols(), ic + 3);
}

pub fn treeCollapseRemovesTheWholeSubtreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();
    try testz.expectEqual(t.len(), 5);

    // Collapsing `src` takes its nested `sub/` and that directory's own
    // child with it -- everything deeper, not just the immediate children.
    try t.toggle(io, 0);
    try testz.expectEqual(t.len(), 2);
    try testz.expectEqualStr(t.at(0).?.name, "src");
    try testz.expectFalse(t.at(0).?.expanded);
    try testz.expectEqualStr(t.at(1).?.name, "README");
}

pub fn treeCollapseOnAFileIsANoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    try t.toggle(io, 4); // README
    try testz.expectEqual(t.len(), 5);
}

pub fn treeCollapsePullsTheCursorBackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();
    t.cursor = 4;

    try t.toggle(io, 0);
    // The cursor was past the end of the shortened list.
    try testz.expectEqual(t.cursor, 1);
}

pub fn treeSortsCaseInsensitivelyWithDirectoriesFirstTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "sort");
    defer s.deinit();
    try s.file("downloads", "");
    try s.file("Zebra", "");
    try s.file("Downloads", "");
    try s.file("apple", "");
    try s.file("src/x", "");
    try s.file("Bin/x", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();

    // Directories still lead, and inside each group `Downloads` sits next
    // to `downloads` rather than ahead of every lower-case name. Two
    // names equal ignoring case fall back to the byte order, which puts
    // the capital first.
    try testz.expectEqualStr(t.at(0).?.name, "Bin");
    try testz.expectEqualStr(t.at(1).?.name, "src");
    try testz.expectEqualStr(t.at(2).?.name, "apple");
    try testz.expectEqualStr(t.at(3).?.name, "Downloads");
    try testz.expectEqualStr(t.at(4).?.name, "downloads");
    try testz.expectEqualStr(t.at(5).?.name, "Zebra");
}

pub fn treeRowStartingWithSearchesForwardAndWrapsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    // src, core.zig, sub, deep.zig, README.
    try testz.expectEqual(t.rowStartingWith("s", 0).?, 0);
    // Forward from past `src` finds `sub`, not `src` again.
    try testz.expectEqual(t.rowStartingWith("s", 1).?, 2);
    // And past `sub` it wraps back round to `src`.
    try testz.expectEqual(t.rowStartingWith("s", 3).?, 0);
    // Case-insensitive, in both directions.
    try testz.expectEqual(t.rowStartingWith("readme", 0).?, 4);
    try testz.expectEqual(t.rowStartingWith("DEEP", 0).?, 3);
    try testz.expectTrue(t.rowStartingWith("zzz", 0) == null);
    // An empty prefix describes nothing, so it matches nothing.
    try testz.expectTrue(t.rowStartingWith("", 0) == null);
}

pub fn treeRevealExpandsAncestorsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "reveal");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    // Only the root's own entries to start with: `sub` and `a.txt`.
    try testz.expectEqual(t.len(), 2);

    const index = (try t.reveal(io, "sub/deep/c.zig")).?;
    // Both folders on the way down were opened, and the file is the row
    // the walk ended on: sub, deep, c.zig, a.txt.
    try testz.expectEqual(t.len(), 4);
    try testz.expectEqual(index, 2);
    try testz.expectEqualStr(t.at(index).?.name, "c.zig");
    try testz.expectTrue(t.at(0).?.expanded);
    try testz.expectTrue(t.at(1).?.expanded);

    // A path that isn't there leaves the tree as it found it.
    try testz.expectTrue((try t.reveal(io, "sub/deep/missing.zig")) == null);
    try testz.expectEqual(t.len(), 4);
}

pub fn treeSearchSurvivesThePrintableKeyEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    // Every printable keystroke is delivered twice, as a `key` *and* as
    // `text`. Only the pane's own cursor commands may cancel a running
    // search; a letter must not, or the `key` half of a keystroke kills
    // the search the `text` half was about to extend -- which is exactly
    // what made typing in the tree search nothing.
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.s));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.f));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.slash));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.tab));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.backspace));
    // Escape belongs to the search itself while one is up, and has
    // nothing to cancel when none is.
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.escape));

    try testz.expectTrue(zoe.treepane.endsTreeSearch(.down));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.up));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.page_up));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.page_down));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.home));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.end));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.enter));
}

pub fn treeScrollKeepsTheCursorClearOfBothEdgesTest(_: std.Io, _: std.mem.Allocator) !void {
    const top = zoe.treepane.treeScrollTop;
    // A 10-row pane over a 100-entry listing, 3 rows of margin.

    // At the very top there is nothing to scroll away, margin or not.
    try testz.expectEqual(top(0, 0, 10, 100), 0);
    try testz.expectEqual(top(3, 0, 10, 100), 0);

    // Moving down, the viewport starts following three rows early: the
    // cursor lands on screen row 6 of 0..9, leaving 7, 8 and 9 below it.
    // Row 9 is the one the horizontal scrollbar is drawn over, which is
    // the whole reason for the margin.
    try testz.expectEqual(top(7, 0, 10, 100), 1);
    try testz.expectEqual(top(20, 14, 10, 100), 14);
    try testz.expectEqual(top(21, 14, 10, 100), 15);

    // And the same three rows going up.
    try testz.expectEqual(top(17, 14, 10, 100), 14);
    try testz.expectEqual(top(16, 14, 10, 100), 13);

    // The end of the listing overrides the margin -- there is nothing
    // below to scroll into. The last entry (99) sits on screen row 8 with
    // the trailing blank row beneath it, so the scrollbar covers the
    // blank rather than the entry.
    const last = top(99, 90, 10, 100);
    try testz.expectEqual(last, 91);
    try testz.expectEqual(99 - last, 8);

    // A pane too short for the full margin still behaves: it is capped to
    // half the viewport rather than scrolling the cursor off the top.
    try testz.expectEqual(top(0, 0, 1, 100), 0);
    try testz.expectEqual(top(5, 0, 1, 100), 5);
    try testz.expectEqual(top(5, 0, 3, 100), 4);
}

// ─── .gitignore ─────────────────────────────────────────────────────────

/// A stack holding one root-level ignore file, built from text so the
/// matcher can be exercised without a filesystem.
fn ignoreStack(alloc: std.mem.Allocator, dir: []const u8, text: []const u8) !zoe.gitignore.Stack {
    var s: zoe.gitignore.Stack = .{ .alloc = alloc };
    errdefer s.deinit();
    _ = try s.pushText(dir, text);
    return s;
}

pub fn gitignoreMatchesNamesAnywhereUnlessRootedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ignoreStack(alloc, "",
        \\zig-out
        \\*.log
        \\/only-at-root
        \\build/
    );
    defer s.deinit();

    // A bare name matches at any depth -- git's rule, and what makes a
    // one-line `zig-out` cover the whole tree.
    try testz.expectTrue(s.isIgnored("zig-out", true));
    try testz.expectTrue(s.isIgnored("a/b/zig-out", true));
    // And a matched directory carries everything under it.
    try testz.expectTrue(s.isIgnored("zig-out/bin/app", false));
    try testz.expectTrue(s.isIgnored("debug.log", false));
    try testz.expectTrue(s.isIgnored("src/debug.log", false));

    // A leading slash anchors to the ignore file's own directory.
    try testz.expectTrue(s.isIgnored("only-at-root", false));
    try testz.expectFalse(s.isIgnored("src/only-at-root", false));

    // A trailing slash is directories only.
    try testz.expectTrue(s.isIgnored("build", true));
    try testz.expectFalse(s.isIgnored("build", false));

    try testz.expectFalse(s.isIgnored("src/main.zig", false));
}

pub fn gitignoreLastMatchingPatternWinsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ignoreStack(alloc, "",
        \\*.log
        \\!important.log
        \\# a comment, and the blank line below, are not patterns
        \\
    );
    defer s.deinit();

    try testz.expectTrue(s.isIgnored("debug.log", false));
    // The negation comes after, so it wins -- this is the rule people
    // are surprised by, and the reason `match` keeps going rather than
    // returning on the first hit.
    try testz.expectFalse(s.isIgnored("important.log", false));
    try testz.expectEqual(s.match("important.log", false), .included);
    try testz.expectEqual(s.match("main.zig", false), .none);
}

pub fn gitignoreNestedFileScopesToItsOwnSubtreeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s: zoe.gitignore.Stack = .{ .alloc = alloc };
    defer s.deinit();
    _ = try s.pushText("", "*.tmp\n");
    _ = try s.pushText("vendor", "!keep.tmp\n");

    // The root's rule reaches everywhere...
    try testz.expectTrue(s.isIgnored("a/keep.tmp", false));
    try testz.expectTrue(s.isIgnored("scratch.tmp", false));
    // ...and the nested `!` rescues only inside the directory it sits in,
    // because it is consulted after the root's.
    try testz.expectFalse(s.isIgnored("vendor/keep.tmp", false));
    try testz.expectTrue(s.isIgnored("vendor/other.tmp", false));
}

pub fn gitignoreGlobsHandleStarsAndClassesTest(_: std.Io, _: std.mem.Allocator) !void {
    const m = zoe.gitignore.globMatch;

    try testz.expectTrue(m("*.zig", "main.zig"));
    try testz.expectFalse(m("*.zig", "main.zag"));
    // A single `*` never crosses a separator; `**` does.
    try testz.expectFalse(m("src/*.zig", "src/sub/a.zig"));
    try testz.expectTrue(m("src/**/a.zig", "src/sub/deep/a.zig"));
    try testz.expectTrue(m("**", "anything/at/all"));

    try testz.expectTrue(m("a?c", "abc"));
    try testz.expectFalse(m("a?c", "ac"));

    try testz.expectTrue(m("[abc]x", "bx"));
    try testz.expectFalse(m("[abc]x", "dx"));
    try testz.expectTrue(m("[a-z]x", "qx"));
    try testz.expectTrue(m("[!a-z]x", "Qx"));
    try testz.expectFalse(m("[!a-z]x", "qx"));

    // An escape makes the next character literal.
    try testz.expectTrue(m("a\\*b", "a*b"));
    try testz.expectFalse(m("a\\*b", "axb"));
}

pub fn treeHidesDotfilesAndIgnoredPathsUntilShownTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "hidden");
    defer s.deinit();
    try s.file(".gitignore", "zig-out\n*.log\n");
    try s.file("main.zig", "");
    try s.file("debug.log", "");
    try s.file(".hidden", "");
    try s.file("zig-out/bin/app", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    // Only `main.zig` survives: the dotfile, the ignored file and the
    // ignored directory are all absent.
    try testz.expectEqual(t.len(), 1);
    try testz.expectEqualStr(t.at(0).?.name, "main.zig");

    // Ctrl+H is this, and it rebuilds rather than filters.
    t.visible.show_hidden = true;
    try t.reload(io);
    try testz.expectEqual(t.len(), 5);

    // Showing them does not make them ordinary: each still knows it is
    // only on screen because the flag is on, which is what the pane draws
    // dim. `main.zig` is the one real entry here.
    var hidden_rows: usize = 0;
    for (0..t.len()) |i| {
        const e = t.at(i).?;
        if (e.hidden) hidden_rows += 1 else try testz.expectEqualStr(e.name, "main.zig");
    }
    try testz.expectEqual(hidden_rows, 4);

    // And the deep walk behind `/` honours the same flag, so a search can
    // never land on a row the tree refuses to show.
    var quiet = try zoe.tree.deepList(alloc, io, s.path, .{});
    defer quiet.deinit();
    try testz.expectEqual(quiet.paths.items.len, 1);

    var loud = try zoe.tree.deepList(alloc, io, s.path, .{ .show_hidden = true });
    defer loud.deinit();
    try testz.expectTrue(loud.paths.items.len > 1);
}

pub fn treeReloadKeepsOpenFoldersAndTheCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "reload");
    defer s.deinit();
    try s.file("src/deep/a.zig", "");
    try s.file("zzz.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/deep/a.zig");
    const before = t.len();
    t.cursor = (try t.reveal(io, "src/deep/a.zig")).?;

    try t.reload(io);

    // Restored by path, not by index -- a newly revealed sibling would
    // have moved every index below it.
    try testz.expectEqual(t.len(), before);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "a.zig");
    try testz.expectTrue(t.at(0).?.expanded);
}

pub fn treeDeepListWalksCollapsedFoldersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "deeplist");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");
    try s.file(".hidden/x.txt", "");

    var d = try zoe.tree.deepList(alloc, io, s.path, .{});
    defer d.deinit();

    // Directories are listed as well as walked -- a `/` search can land
    // on a folder -- and dotfiles are skipped, since the tree would never
    // show a row for one.
    try testz.expectEqual(d.paths.items.len, 4);
    try testz.expectEqualStr(d.paths.items[0], "a.txt");
    try testz.expectEqualStr(d.paths.items[1], "sub");
    try testz.expectEqualStr(d.paths.items[2], "sub/deep");
    try testz.expectEqualStr(d.paths.items[3], "sub/deep/c.zig");

    // A query is matched against the name, not the path.
    try testz.expectEqualStr(d.nameAt(3), "c.zig");
    try testz.expectEqualStr(d.nameAt(0), "a.txt");
    try testz.expectFalse(d.truncated);
}

// ─── Display cells: tabs, spaces and column slicing ────────────────────

/// `display.appendCols` into a fresh list, so a test reads as one
/// expected string. Always exactly `max` columns wide.
fn cols(alloc: std.mem.Allocator, text: []const u8, start: usize, max: usize, opts: zoe.display.Opts) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try zoe.display.appendCols(alloc, &out, text, start, max, opts);
    return out;
}

pub fn appendColsClipsToTheViewportTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var a = try cols(alloc, "abcdefgh", 0, 4, .{});
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "abcd");

    var b = try cols(alloc, "abcdefgh", 2, 3, .{});
    defer b.deinit(alloc);
    try testz.expectEqualStr(b.items, "cde");

    // Past the end of the line is blanks, not an error: the row still has
    // to paint its background out to the pane's edge.
    var c = try cols(alloc, "abc", 10, 4, .{});
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.items, "    ");
}

pub fn appendColsCountsDisplayWidthTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Three double-width characters: six columns, nine bytes. Asking for
    // four columns gets two of them, not four bytes through the middle of
    // one.
    const cjk = "\u{65e5}\u{672c}\u{8a9e}";
    var a = try cols(alloc, cjk, 0, 4, .{});
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "\u{65e5}\u{672c}");

    // A double-width character straddling the right edge is blanked
    // rather than half-drawn.
    var b = try cols(alloc, cjk, 0, 3, .{});
    defer b.deinit(alloc);
    try testz.expectEqualStr(b.items, "\u{65e5} ");

    var c = try cols(alloc, cjk, 2, 2, .{});
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.items, "\u{672c}");
}

pub fn tabsPaintBlankWithoutWhitespaceMarksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Markers off is the default: a tab is its run of blanks and nothing
    // else, which is what every editor shows until you ask otherwise.
    var a = try cols(alloc, "\tx", 0, 5, .{ .tab_width = 4 });
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "    x");
}

pub fn tabsExpandToTheNextStopTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const opts = zoe.display.Opts{ .tab_width = 4 };
    // A tab in column 0 covers four cells; one in column 2 covers the two
    // that reach the stop, not another four.
    try testz.expectEqual(zoe.display.width("\tx", opts), 5);
    try testz.expectEqual(zoe.display.width("ab\tx", opts), 5);

    var a = try cols(alloc, "ab\tcd", 0, 6, opts);
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "ab  cd");

    // A viewport opening inside a tab sees blanks, never a stray glyph.
    var b = try cols(alloc, "\tx", 2, 3, opts);
    defer b.deinit(alloc);
    try testz.expectEqualStr(b.items, "  x");
}

pub fn tabColumnsMapBothWaysTest(_: std.Io, _: std.mem.Allocator) !void {
    const opts = zoe.display.Opts{ .tab_width = 4 };
    const text = "\tab";
    // The tab is byte 0 at column 0; `a` is byte 1 at column 4.
    try testz.expectEqual(zoe.display.colOfByte(text, 0, opts), 0);
    try testz.expectEqual(zoe.display.colOfByte(text, 1, opts), 4);
    try testz.expectEqual(zoe.display.colOfByte(text, 2, opts), 5);
    // Every column the tab covers resolves back to the tab's own byte,
    // which is what makes a click anywhere in the indent land on it.
    try testz.expectEqual(zoe.display.byteAtCol(text, 0, opts), 0);
    try testz.expectEqual(zoe.display.byteAtCol(text, 3, opts), 0);
    try testz.expectEqual(zoe.display.byteAtCol(text, 4, opts), 1);
    // Past the end clamps rather than running off.
    try testz.expectEqual(zoe.display.byteAtCol(text, 99, opts), text.len);
}

pub fn tabStopWidthTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(zoe.display.tabStop(0, 4), 4);
    try testz.expectEqual(zoe.display.tabStop(1, 4), 3);
    try testz.expectEqual(zoe.display.tabStop(3, 4), 1);
    try testz.expectEqual(zoe.display.tabStop(4, 4), 4);
    // A nonsense width can't divide by zero.
    try testz.expectEqual(zoe.display.tabStop(7, 0), 1);
}

pub fn showWhitespaceMarksSpacesAndTabsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const opts = zoe.display.Opts{ .tab_width = 4, .show_whitespace = true };
    var a = try cols(alloc, "a b", 0, 3, opts);
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "a" ++ zoe.display.space_marker ++ "b");

    // A tab is an arrow in its *first* cell and blanks the rest of the
    // way, so four spaces and one tab still read differently.
    var b = try cols(alloc, "\tx", 0, 5, opts);
    defer b.deinit(alloc);
    try testz.expectEqualStr(b.items, zoe.display.tab_marker ++ "   x");

    // A tab reaching only one cell is the arrow alone -- the marker can
    // never overflow its run.
    var c = try cols(alloc, "abc\tx", 0, 5, opts);
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.items, "abc" ++ zoe.display.tab_marker ++ "x");

    // Padding past the end of the line is background, not whitespace the
    // file actually holds, so it gets no marks.
    var d = try cols(alloc, "a", 0, 3, opts);
    defer d.deinit(alloc);
    try testz.expectEqualStr(d.items, "a  ");
}

pub fn showWhitespaceHidesAClippedTabArrowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const opts = zoe.display.Opts{ .tab_width = 4, .show_whitespace = true };
    // Scrolled two columns in: the arrow is off to the left, so the two
    // columns of the tab still on screen are blanks, not a second arrow.
    var a = try cols(alloc, "\tx", 2, 3, opts);
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "  x");
}

// ─── Pane focus chords ─────────────────────────────────────────────────

pub fn focusDirectionReadsHjklAndArrowsTest(_: std.Io, _: std.mem.Allocator) !void {
    // `h` is *not* a focus chord: Ctrl+H toggles hidden files, the
    // binding every file manager uses for it. Focusing left is Ctrl+Left
    // (and Ctrl+W cycles), so nothing was lost that had no other key.
    try testz.expectTrue(zoe.ui.focusDirection(.h) == null);
    try testz.expectEqual(zoe.ui.focusDirection(.left).?, .left);
    try testz.expectEqual(zoe.ui.focusDirection(.l).?, .right);
    try testz.expectEqual(zoe.ui.focusDirection(.right).?, .right);
    try testz.expectEqual(zoe.ui.focusDirection(.k).?, .up);
    try testz.expectEqual(zoe.ui.focusDirection(.up).?, .up);
    try testz.expectEqual(zoe.ui.focusDirection(.j).?, .down);
    try testz.expectEqual(zoe.ui.focusDirection(.down).?, .down);

    // Everything else is not a focus chord, which is what keeps Ctrl+W,
    // Ctrl+Tab and the Ctrl+D / Ctrl+U page keys reaching their own
    // handlers.
    try testz.expectTrue(zoe.ui.focusDirection(.w) == null);
    try testz.expectTrue(zoe.ui.focusDirection(.tab) == null);
    try testz.expectTrue(zoe.ui.focusDirection(.d) == null);
    try testz.expectTrue(zoe.ui.focusDirection(.u) == null);
}

// ─── Line-number gutter ────────────────────────────────────────────────

pub fn gutterWidthFloorsAtThreeDigitsTest(_: std.Io, _: std.mem.Allocator) !void {
    // Off means no gutter at all.
    try testz.expectEqual(zoe.render.gutterWidthFor(.off, 9999), 0);
    // 1..999 lines: three digit cells plus a separator space.
    try testz.expectEqual(zoe.render.gutterWidthFor(.absolute, 1), 4);
    try testz.expectEqual(zoe.render.gutterWidthFor(.absolute, 999), 4);
    // A fourth (then fifth) digit widens it a column at a time.
    try testz.expectEqual(zoe.render.gutterWidthFor(.absolute, 1000), 5);
    try testz.expectEqual(zoe.render.gutterWidthFor(.relative, 12345), 6);
}

pub fn gutterCellTextRightAlignsAbsoluteNumbersTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [32]u8 = undefined;
    // Width 4 = three digit cells + one separator. Line 0 shows "1".
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .absolute, 4, 0, 0, false), "  1 ");
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .absolute, 4, 41, 0, false), " 42 ");
    // Past the last buffer line: a blank cell, like the space beside vim's `~`.
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .absolute, 4, 100, 0, true), "    ");
}

pub fn gutterCellTextRelativeKeepsTheCaretLineAbsoluteTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [32]u8 = undefined;
    // The caret's own row (distance 0) shows its absolute number...
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .relative, 4, 10, 0, false), " 11 ");
    // ...every other row shows its distance from the caret.
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .relative, 4, 7, 3, false), "  3 ");
    try testz.expectEqualStr(zoe.render.gutterCellText(&buf, .relative, 4, 13, 3, false), "  3 ");
}

// ─── Syntax highlighting (tree-sitter) ──────────────────────────────────

const syntax = @import("applib").syntax;

pub fn themeColorForWalksDottedPrefixesTest(_: std.Io, _: std.mem.Allocator) !void {
    var theme = syntax.Theme.initDefault();
    // An exact group has a colour.
    try testz.expectTrue(theme.colorFor("keyword") != null);
    // A dotted name with no mapping of its own falls back to the nearest
    // prefix that has one: `keyword.function` -> `keyword`.
    try testz.expectTrue(theme.colorFor("keyword.function.macro").?.eql(theme.colorFor("keyword").?));
    // The walk stops at the *first* known prefix, so a name whose prefix
    // is itself mapped resolves to that, not further up.
    try testz.expectTrue(theme.colorFor("string.special.key").?.eql(theme.colorFor("string.special").?));
    // `@none` and unknown groups get nothing.
    try testz.expectTrue(theme.colorFor("none") == null);
    try testz.expectTrue(theme.colorFor("nonsense.group") == null);
    // An override by name takes effect for that group and its fallbacks.
    try testz.expectTrue(theme.setByName("keyword", .{ .r = 1, .g = 2, .b = 3 }));
    try testz.expectEqual(theme.colorFor("keyword.function").?.g, 2);
}

const grammar_test_dir = "zig-out/share/glyphwire/grammars";

// The highlighter takes plain bytes; these hand it a `Buffer`'s text the
// way `ui.zig` does.
fn reparseBuf(hl: *syntax.Highlighter, buf: *const Buffer) !void {
    const text = try buf.text(hl.alloc);
    defer hl.alloc.free(text);
    try hl.reparse(text);
}

fn beginParseBuf(hl: *syntax.Highlighter, buf: *const Buffer, prefix_end: usize, budget: syntax.ParseBudget) !syntax.ParseProgress {
    const text = try buf.text(hl.alloc);
    defer hl.alloc.free(text);
    return hl.beginParse(text, prefix_end, budget);
}

/// Reads the gap buffer in place, the way zoe does; `buf` must outlive
/// `hl`'s use of the tree.
fn reparseIncrementalBuf(hl: *syntax.Highlighter, buf: *const Buffer, changed: *std.ArrayList(syntax.ByteRange)) !bool {
    return hl.reparseIncremental(buf.textSource(), changed);
}

/// The grammar `.so`s only exist after `zig build` has run the install
/// step; when they don't, the two tests below no-op rather than fail (a
/// bare `zig test` on this file has nothing to load).
fn grammarsInstalled(io: std.Io) bool {
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/json/libtree-sitter-json.so", .{}) catch return false;
    return true;
}

pub fn syntaxRegistryLoadsBundledGrammarTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    try testz.expectEqualStr(reg.nameForPath("pkg/data.json").?, "json");
    try testz.expectTrue(reg.nameForPath("notes.txt") == null);

    const g = reg.get("json") orelse return error.GrammarMissing;
    try testz.expectTrue(g.language.abiVersion() >= syntax.min_abi_version);
}

pub fn syntaxHighlightsJsonSpansTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    const src = "{\"a\": 12}";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    try reparseBuf(&hl, &buf);
    try testz.expectTrue(hl.ready());

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    try hl.lineSpans(0, src.len, &spans);

    // The string key and the number are both captured; every span must
    // sit inside the line and be non-empty.
    try testz.expectTrue(spans.items.len >= 2);
    for (spans.items) |sp| {
        try testz.expectTrue(sp.start < sp.end);
        try testz.expectTrue(sp.end <= src.len);
    }
    // `12` is at bytes 6..8 -- some span must cover it.
    var covers_number = false;
    for (spans.items) |sp| {
        if (sp.start <= 6 and sp.end >= 7) covers_number = true;
    }
    try testz.expectTrue(covers_number);
}

pub fn syntaxMapsLuaAndShellExtensionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    try testz.expectEqualStr(reg.nameForPath("init.lua").?, "lua");
    // glyphwire's own configs are `X.conf.lua`, so the plain `.lua`
    // mapping is what highlights them -- no `.conf` entry needed.
    try testz.expectEqualStr(reg.nameForPath("~/.config/glyphwire/zoe.conf.lua").?, "lua");
    try testz.expectTrue(reg.nameForPath("nginx.conf") == null);
    try testz.expectEqualStr(reg.nameForPath("build.sh").?, "bash");
    try testz.expectEqualStr(reg.nameForPath("prompt.zsh").?, "bash");

    // A Markdown fence labelled `sh` has to find the `bash` directory.
    try testz.expectEqualStr(syntax.Registry.resolveAlias("sh"), "bash");
    try testz.expectEqualStr(syntax.Registry.resolveAlias("shell"), "bash");
}

pub fn syntaxHighlightsLuaAndShellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    const cases = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "lua", .src = "local x = 1" },
        .{ .name = "bash", .src = "if true; then echo hi; fi" },
    };
    for (cases) |c| {
        const g = reg.get(c.name) orelse return error.GrammarMissing;
        try testz.expectTrue(g.language.abiVersion() >= syntax.min_abi_version);

        var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
        defer hl.deinit();
        try hl.setLanguage(c.name, g);

        var buf = try Buffer.initFromText(alloc, c.src);
        defer buf.deinit();
        try reparseBuf(&hl, &buf);
        try testz.expectTrue(hl.ready());

        var spans: std.ArrayList(syntax.Span) = .empty;
        defer spans.deinit(alloc);
        try hl.lineSpans(0, c.src.len, &spans);

        // Both lines open with a keyword, so something must colour the
        // first byte -- which is the proof the query actually compiled
        // against the grammar rather than silently producing nothing.
        try testz.expectTrue(spans.items.len >= 1);
        try testz.expectEqual(spans.items[0].start, 0);
    }
}

// ─── Incremental reparse: the buffer edit journal ───────────────────────

pub fn bufferJournalsEditsOnlyWhileTrackingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc\ndef\n");
    defer buf.deinit();

    // Off by default -- nothing is recorded.
    try buf.insert(1, "X");
    try testz.expectEqual(buf.pending_edits.items.len, 0);

    buf.track_edits = true;

    // "aXbc\ndef\n": insert "YY" just before the first newline (offset 4).
    try buf.insert(4, "YY");
    try testz.expectEqual(buf.pending_edits.items.len, 1);
    {
        const e = buf.pending_edits.items[0];
        try testz.expectEqual(e.start_byte, 4);
        try testz.expectEqual(e.old_end_byte, 4);
        try testz.expectEqual(e.new_end_byte, 6);
        try testz.expectEqual(e.start_point.line, 0);
        try testz.expectEqual(e.start_point.col, 4);
        try testz.expectEqual(e.new_end_point.line, 0);
        try testz.expectEqual(e.new_end_point.col, 6);
    }

    // "aXbcYY\ndef\n": delete 3 bytes from offset 5 -- "Y\nd", straddling
    // the newline, so the old end is on the next line.
    try buf.delete(5, 3);
    try testz.expectEqual(buf.pending_edits.items.len, 2);
    {
        const e = buf.pending_edits.items[1];
        try testz.expectEqual(e.start_byte, 5);
        try testz.expectEqual(e.old_end_byte, 8);
        try testz.expectEqual(e.new_end_byte, 5);
        try testz.expectEqual(e.start_point.line, 0);
        try testz.expectEqual(e.old_end_point.line, 1);
        try testz.expectEqual(e.old_end_point.col, 1);
    }

    buf.clearEdits();
    try testz.expectEqual(buf.pending_edits.items.len, 0);
    // A reader that was up to date stays so; one that wasn't lost them.
    try testz.expectEqual(buf.editsSince(2).?.len, 0);
    try testz.expectTrue(buf.editsSince(0) == null);
}

pub fn bufferJournalOverflowDropsOlderEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "");
    defer buf.deinit();
    buf.track_edits = true;

    // Way past the 512 cap: the older entries are dropped, so a reader
    // from the start has to start over, while a recent mark still reads.
    var i: usize = 0;
    while (i < 600) : (i += 1) try buf.insert(buf.len(), "x");
    try testz.expectEqual(buf.edit_seq, 600);
    try testz.expectTrue(buf.editsSince(0) == null);
    try testz.expectEqual(buf.editsSince(590).?.len, 10);
    try testz.expectTrue(buf.editsSince(601) == null);
}

/// Each reader reads from its own mark; trimming drops only what all of
/// them have read.
pub fn bufferJournalReadersKeepTheirOwnMarksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc");
    defer buf.deinit();
    buf.track_edits = true;
    buf.author = 7;
    try buf.insert(0, "x");
    buf.author = 9;
    try buf.insert(0, "y");
    try buf.insert(0, "z");
    try testz.expectEqual(buf.editsSince(0).?.len, 3);
    try testz.expectEqual(buf.editsSince(0).?[0].author, 7);
    try testz.expectEqual(buf.editsSince(1).?[0].author, 9);
    buf.trimEdits(1);
    try testz.expectTrue(buf.editsSince(0) == null);
    try testz.expectEqual(buf.editsSince(1).?.len, 2);
    try testz.expectEqual(buf.editsSince(3).?.len, 0);
    buf.trimEdits(3);
    try testz.expectEqual(buf.pending_edits.items.len, 0);
}

/// A position before an edit stays, one after it shifts, one inside the
/// replaced span keeps as far in as the new text reaches.
pub fn editMapsPositionsTest(_: std.Io, _: std.mem.Allocator) !void {
    const map = zoe.buffer.Edit.mapIn;
    // Insert 3 at 5.
    try testz.expectEqual(map(4, 5, 5, 8), 4);
    try testz.expectEqual(map(5, 5, 5, 8), 5);
    try testz.expectEqual(map(9, 5, 5, 8), 12);
    // Delete [5, 9).
    try testz.expectEqual(map(7, 5, 9, 5), 5);
    try testz.expectEqual(map(9, 5, 9, 5), 5);
    try testz.expectEqual(map(12, 5, 9, 5), 8);
    // Replace [5, 9) with 2 bytes.
    try testz.expectEqual(map(6, 5, 9, 7), 6);
    try testz.expectEqual(map(8, 5, 9, 7), 7);
}

// ─── Incremental reparse equivalence ───────────────────────────────────

pub fn syntaxIncrementalReparseMatchesFullTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = "{\n  \"a\": 1,\n  \"b\": 2\n}\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var inc = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer inc.deinit();
    try inc.setLanguage("json", g);
    try reparseBuf(&inc, &buf);

    // Widen the `1` to `123`, an edit contained in one line.
    const at = std.mem.indexOfScalar(u8, src, '1').?;
    try buf.delete(at, 1);
    try buf.insert(at, "123");
    for (buf.pending_edits.items) |e| inc.applyEdit(e.toSyntax());

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    _ = try reparseIncrementalBuf(&inc, &buf, &changed);
    buf.clearEdits();
    try testz.expectTrue(changed.items.len >= 1);

    // A fresh full parse of the final text must give identical spans.
    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);

    var a: std.ArrayList(syntax.Span) = .empty;
    defer a.deinit(alloc);
    var b: std.ArrayList(syntax.Span) = .empty;
    defer b.deinit(alloc);

    var line: usize = 0;
    while (line < buf.lineCount()) : (line += 1) {
        const ls = buf.lineStart(line);
        const le = buf.lineEnd(line);
        try inc.lineSpans(ls, le, &a);
        try full.lineSpans(ls, le, &b);
        try testz.expectEqual(a.items.len, b.items.len);
        for (a.items, b.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
            try testz.expectEqual(x.color.g, y.color.g);
            try testz.expectEqual(x.color.b, y.color.b);
        }
    }
}

// ─── Staged (budgeted) parsing ─────────────────────────────────────────

/// A JSON array long enough that a full parse runs through many of
/// tree-sitter's progress checks, so a `.checks` budget can stop it.
fn bigJson(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "[\n");
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        try out.appendSlice(alloc, if (i + 1 < 2000) "  {\"k\": 1},\n" else "  {\"k\": 1}\n");
    }
    try out.appendSlice(alloc, "]\n");
    return out.toOwnedSlice(alloc);
}

fn expectSameSpans(alloc: std.mem.Allocator, buf: *const Buffer, a: *syntax.Highlighter, b: *syntax.Highlighter) !void {
    var sa: std.ArrayList(syntax.Span) = .empty;
    defer sa.deinit(alloc);
    var sb: std.ArrayList(syntax.Span) = .empty;
    defer sb.deinit(alloc);

    var line: usize = 0;
    while (line < buf.lineCount()) : (line += 1) {
        try a.lineSpans(buf.lineStart(line), buf.lineEnd(line), &sa);
        try b.lineSpans(buf.lineStart(line), buf.lineEnd(line), &sb);
        try testz.expectEqual(sa.items.len, sb.items.len);
        for (sa.items, sb.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
        }
    }
}

pub fn syntaxStagedParseFinishesSmallFileInOneStepTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, "{\"a\": 12}\n");
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    // Far too few operations to reach a progress check: never staged.
    try testz.expectTrue(try beginParseBuf(&hl, &buf, 0, .{ .checks = 0 }) == .done);
    try testz.expectFalse(hl.parsing());
    try testz.expectTrue(hl.ready());
}

pub fn syntaxStagedParseShowsPrefixThenFullTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = try bigJson(alloc);
    defer alloc.free(src);
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    // Two checks is a few hundred operations: nowhere near the whole
    // array, but plenty for the three-line prefix.
    const prefix_end = buf.lineEnd(3);
    try testz.expectTrue(try beginParseBuf(&hl, &buf, prefix_end, .{ .checks = 2 }) == .pending);
    try testz.expectTrue(hl.parsing());
    try testz.expectTrue(hl.ready());

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    // Inside the prefix: coloured already.
    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    try testz.expectTrue(spans.items.len > 0);
    // Past it: plain until the full parse lands.
    try hl.lineSpans(buf.lineStart(1500), buf.lineEnd(1500), &spans);
    try testz.expectEqual(spans.items.len, 0);

    // Small slices resume where the last stopped rather than restarting,
    // so they get there.
    var slices: usize = 0;
    while (try hl.continueParse(.{ .checks = 2 }) == .pending) : (slices += 1) {
        try testz.expectTrue(slices < 10_000);
    }
    try testz.expectTrue(slices > 0);
    try testz.expectFalse(hl.parsing());

    // The finished tree is exactly a plain full parse's.
    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);
    try expectSameSpans(alloc, &buf, &hl, &full);
}

pub fn syntaxStagedParseCancelledByReparseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = try bigJson(alloc);
    defer alloc.free(src);
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);
    try testz.expectTrue(try beginParseBuf(&hl, &buf, buf.lineEnd(3), .{ .checks = 2 }) == .pending);

    // An edit lands mid-parse. The prefix tree is not a tree of the
    // pre-edit buffer, so the incremental path must not build on it: it
    // drops the parked parse and parses the new text whole.
    try buf.insert(buf.lineStart(1), "  {\"new\": 2},\n");
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    try testz.expectFalse(try reparseIncrementalBuf(&hl, &buf, &changed));
    buf.clearEdits();
    try testz.expectFalse(hl.parsing());

    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);
    try expectSameSpans(alloc, &buf, &hl, &full);

    // And a restarted staged parse starts from the top, not from where
    // the cancelled one stopped.
    try testz.expectTrue(try beginParseBuf(&hl, &buf, buf.lineEnd(3), .{ .checks = 2 }) == .pending);
    while (try hl.continueParse(.{ .checks = 1_000_000 }) == .pending) {}
    try expectSameSpans(alloc, &buf, &hl, &full);
}

// ─── Injection queries ────────────────────────────────────────────────

fn markdownStackInstalled(io: std.Io) bool {
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown/libtree-sitter-markdown.so", .{}) catch return false;
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown/injections.scm", .{}) catch return false;
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown_inline/libtree-sitter-markdown_inline.so", .{}) catch return false;
    return true;
}

/// The span covering line-relative byte `off`, or null.
fn spanAt(spans: []const syntax.Span, off: usize) ?syntax.Span {
    for (spans) |s| {
        if (off >= s.start and off < s.end) return s;
    }
    return null;
}

pub fn syntaxInjectionHighlightsFencedCodeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    const src = "# Title\n\n```json\n{ \"x\": 42 }\n```\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();

    // Line 3 (0-based) is the JSON object inside the fence; `42` sits at
    // line-relative bytes 7..9. markdown paints the whole fenced block
    // `@text.literal` (green); only the injected JSON grammar paints `42`
    // with the number colour.
    const ls = buf.lineStart(3);
    const le = buf.lineEnd(3);
    const number = syntax.Theme.initDefault().colorFor("number").?;

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);

    var on = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer on.deinit();
    on.configureInjections(&reg, true);
    try on.setLanguage("markdown", md);
    try reparseBuf(&on, &buf);
    try on.lineSpans(ls, le, &spans);
    const on_span = spanAt(spans.items, 7) orelse return error.NoSpanOverNumber;
    try testz.expectTrue(on_span.color.eql(number));

    var off = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer off.deinit();
    off.configureInjections(&reg, false);
    try off.setLanguage("markdown", md);
    try reparseBuf(&off, &buf);
    try off.lineSpans(ls, le, &spans);
    if (spanAt(spans.items, 7)) |s| {
        try testz.expectFalse(s.color.eql(number));
    }
}

pub fn syntaxInjectionSurvivesIncrementalEditTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    const src = "```json\n{ \"x\": 1 }\n```\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    const before = spans.items.len;
    try testz.expectTrue(before >= 1);

    // Edit inside the fence, then reparse incrementally: the injection is
    // rebuilt and the JSON grammar still colours the line.
    const at = std.mem.indexOfScalar(u8, src, '1').?;
    try buf.insert(at, "23");
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    _ = try reparseIncrementalBuf(&hl, &buf, &changed);
    buf.clearEdits();

    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    try testz.expectTrue(spans.items.len >= 1);
}

const injection_doc =
    \\# Title
    \\
    \\First paragraph with `code` and *emphasis*.
    \\Still the first paragraph.
    \\
    \\Second paragraph, **bold** here.
    \\
    \\```json
    \\{ "x": 1 }
    \\```
    \\
    \\Third paragraph.
    \\
;

/// Replays `buf`'s journal onto `hl`, reparses incrementally, and checks
/// every line against a fresh whole-buffer parse of the same text.
fn reparseAndCompare(
    alloc: std.mem.Allocator,
    reg: *syntax.Registry,
    g: *const syntax.LoadedGrammar,
    buf: *Buffer,
    hl: *syntax.Highlighter,
    changed: *std.ArrayList(syntax.ByteRange),
) !bool {
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    changed.clearRetainingCapacity();
    const localized = try reparseIncrementalBuf(hl, buf, changed);
    buf.clearEdits();

    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    full.configureInjections(reg, true);
    try full.setLanguage("markdown", g);
    try reparseBuf(&full, buf);
    try expectSameSpans(alloc, buf, hl, &full);
    return localized;
}

pub fn syntaxIncrementalInjectionsMatchFullParseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);
    const injected = hl.injections.items.len;
    try testz.expectTrue(injected >= 4);

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);

    // Typing inside the second paragraph: localized, and every changed
    // range stays inside that paragraph -- the others' injections are
    // kept, not rebuilt.
    const p2 = std.mem.indexOf(u8, injection_doc, "Second").?;
    const p2_end = p2 + std.mem.indexOfScalar(u8, injection_doc[p2..], '\n').?;
    try buf.insert(p2 + 7, "abc ");
    try testz.expectTrue(try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed));
    for (changed.items) |r| {
        try testz.expectTrue(r.start >= p2 and r.end <= p2_end + 4 + 1);
    }
    try testz.expectEqual(hl.injections.items.len, injected);

    // Typing emphasis open at the end of the third paragraph.
    const text0 = try buf.text(alloc);
    defer alloc.free(text0);
    const p3 = std.mem.indexOf(u8, text0, "Third").?;
    try buf.insert(p3 + 5, " *open");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Splitting the first paragraph with a blank line.
    const text1 = try buf.text(alloc);
    defer alloc.free(text1);
    const still = std.mem.indexOf(u8, text1, "Still").?;
    try buf.insert(still, "\n");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Editing inside the fenced JSON.
    const text2 = try buf.text(alloc);
    defer alloc.free(text2);
    const one = std.mem.indexOf(u8, text2, "1 }").?;
    try buf.insert(one + 1, ", \"y\": [2, 3]");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Deleting the closing fence: the code block now runs to the end.
    const text3 = try buf.text(alloc);
    defer alloc.free(text3);
    const close = std.mem.lastIndexOf(u8, text3, "```\n").?;
    try buf.delete(close, 4);
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // A new fenced block at the top, several edits in one batch.
    try buf.insert(0, "```json\n[1]\n```\n\n");
    try buf.insert(0, "Lead paragraph.\n\n");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Deleting a whole paragraph.
    const text4 = try buf.text(alloc);
    defer alloc.free(text4);
    const p2b = std.mem.indexOf(u8, text4, "Second").?;
    const p2b_end = p2b + std.mem.indexOfScalar(u8, text4[p2b..], '\n').? + 1;
    try buf.delete(p2b, p2b_end - p2b);
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);
}

pub fn syntaxIncrementalInjectionsRandomEditsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc ++ injection_doc);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);

    // A span cache kept the way zoe's `syncHighlight` keeps it: every
    // edit applied, the changed ranges' lines dropped, refilled lazily.
    // It must never hand back a line whose colours have moved.
    var cache: SpanCache = .{};
    defer cache.deinit(alloc);
    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    var fresh: std.ArrayList(syntax.Span) = .empty;
    defer fresh.deinit(alloc);

    // Fixed seed: a failure reproduces. Snippets chosen to open and close
    // the constructs that move injected regions around.
    const snippets = [_][]const u8{ "\n", "\n\n", "```json\n", "```\n", "*", "`", "**", "abc ", "{ \"k\": [1, 2] }", "# ", "<b>", "- item\n" };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    for (0..60) |_| {
        try cache.sync(alloc, hl.generation, buf.lineCount());
        for (0..buf.lineCount()) |l| {
            if (cache.get(l) != null) continue;
            try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &spans);
            try cache.put(alloc, l, spans.items);
        }

        // One to three edits per reparse, as a fast typist's frame has.
        const n = rand.intRangeAtMost(usize, 1, 3);
        for (0..n) |_| {
            const at = rand.uintAtMost(usize, buf.len());
            if (rand.boolean() and buf.len() > 0) {
                const del = @min(rand.intRangeAtMost(usize, 1, 6), buf.len() - @min(at, buf.len() - 1));
                try buf.delete(@min(at, buf.len() - 1), del);
            } else {
                try buf.insert(at, snippets[rand.uintLessThan(usize, snippets.len)]);
            }
        }
        for (buf.pending_edits.items) |e| {
            try cache.applyEdit(alloc, e.start_point.line, e.old_end_point.line, e.new_end_point.line);
        }
        _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);
        for (changed.items) |cr| {
            cache.invalidate(alloc, buf.lineAt(cr.start), buf.lineAt(if (cr.end > cr.start) cr.end - 1 else cr.start));
        }

        // Every line still cached must match what a query gives now.
        try cache.sync(alloc, hl.generation, buf.lineCount());
        for (0..buf.lineCount()) |l| {
            const cached = cache.get(l) orelse continue;
            try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &fresh);
            try testz.expectEqual(cached.len, fresh.items.len);
            for (cached, fresh.items) |x, y| {
                try testz.expectEqual(x.start, y.start);
                try testz.expectEqual(x.end, y.end);
                try testz.expectTrue(x.color.eql(y.color));
                try testz.expectEqual(x.color.g, y.color.g);
                try testz.expectEqual(x.color.b, y.color.b);
            }
        }
    }
}

pub fn syntaxLinesSpansMatchesPerLineTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc);
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    // Every line in one run, injections included, must colour exactly as
    // each line queried on its own.
    var lines: std.ArrayList(syntax.LineRange) = .empty;
    defer lines.deinit(alloc);
    for (0..buf.lineCount()) |l| try lines.append(alloc, .{ .start = buf.lineStart(l), .end = buf.lineEnd(l) });
    var run: std.ArrayList(syntax.Span) = .empty;
    defer run.deinit(alloc);
    var bounds: std.ArrayList(usize) = .empty;
    defer bounds.deinit(alloc);
    try hl.linesSpans(lines.items, &run, &bounds);
    try testz.expectEqual(bounds.items.len, buf.lineCount() + 1);

    var one: std.ArrayList(syntax.Span) = .empty;
    defer one.deinit(alloc);
    var colored: usize = 0;
    for (0..buf.lineCount()) |l| {
        try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &one);
        const got = run.items[bounds.items[l]..bounds.items[l + 1]];
        try testz.expectEqual(got.len, one.items.len);
        for (got, one.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
            try testz.expectEqual(x.color.g, y.color.g);
            try testz.expectEqual(x.color.b, y.color.b);
        }
        colored += got.len;
    }
    try testz.expectTrue(colored > 0);
}

pub fn bufferLineIndexFollowsRandomEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "one\ntwo\n\nthree\nfour");
    defer buf.deinit();

    // Fixed seed. Inserts and deletes at random offsets -- line starts,
    // line ends, the very end, across several newlines -- each checked
    // against the line starts a rescan of the text gives.
    const pieces = [_][]const u8{ "\n", "x", "ab\ncd", "\n\n", "line\n", "z\nz\nz" };
    var prng = std.Random.DefaultPrng.init(0x11e5);
    const rand = prng.random();
    var expected: std.ArrayList(usize) = .empty;
    defer expected.deinit(alloc);
    for (0..500) |_| {
        const at = rand.uintAtMost(usize, buf.len());
        if (rand.uintLessThan(u8, 3) == 0 and buf.len() > 0) {
            try buf.delete(@min(at, buf.len() - 1), rand.intRangeAtMost(usize, 1, 8));
        } else {
            try buf.insert(at, pieces[rand.uintLessThan(usize, pieces.len)]);
        }

        const text = try buf.text(alloc);
        defer alloc.free(text);
        expected.clearRetainingCapacity();
        try expected.append(alloc, 0);
        for (text, 0..) |c, i| {
            if (c == '\n') try expected.append(alloc, i + 1);
        }
        try testz.expectEqual(buf.line_starts.items.len, expected.items.len);
        for (buf.line_starts.items, expected.items) |got, want| try testz.expectEqual(got, want);
    }
}

pub fn bufferTextSourceReadsAcrossGapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "hello world");
    defer buf.deinit();
    // An insert in the middle leaves the gap there: the text is now two
    // runs in the backing store.
    try buf.insert(5, " big");
    const src = buf.textSource();
    try testz.expectEqual(src.len(), "hello big world".len);
    try testz.expectTrue(src.chunk(0).len < src.len());

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);
    const all = (try src.slice(alloc, 0, src.len(), &scratch)).?;
    try testz.expectEqualStr(all, "hello big world");
    // A range inside one run is borrowed, not copied.
    const tail = (try src.slice(alloc, 10, 15, &scratch)).?;
    try testz.expectEqualStr(tail, "world");
    try testz.expectTrue(src.chunk(src.len()).len == 0);
    try testz.expectTrue((try src.slice(alloc, 3, 99, &scratch)) == null);
}

// ─── Selection repaint diff ────────────────────────────────────────────

/// A selection ending at a line's first byte selects the newline of the
/// line above (one cell), not the rest of that row; one starting there
/// covers nothing of the line above at all.
pub fn selectionLineCoverAtALineStartTest(_: std.Io, _: std.mem.Allocator) !void {
    const diff = zoe.selection_diff;
    // "abc\ndef\n": line 0 is bytes 0..3 plus its newline at 3; line 1
    // starts at 4.
    const down_to_start: diff.SelSpan = .{ .lo = 1, .hi = 4, .linewise = false };
    const c0 = diff.lineCover(down_to_start, 0, 3, true).?;
    try testz.expectEqual(c0.lo, 1);
    try testz.expectEqual(c0.hi, 3);
    try testz.expectTrue(c0.newline);
    try testz.expectTrue(!c0.to_edge);
    try testz.expectTrue(diff.lineCover(down_to_start, 4, 3, true) == null);

    const from_start: diff.SelSpan = .{ .lo = 4, .hi = 6, .linewise = false };
    try testz.expectTrue(diff.lineCover(from_start, 0, 3, true) == null);
    const c1 = diff.lineCover(from_start, 4, 3, true).?;
    try testz.expectEqual(c1.lo, 0);
    try testz.expectEqual(c1.hi, 2);
    try testz.expectTrue(!c1.newline);

    // Just the newline, and a linewise span running to the edge.
    const nl = diff.lineCover(.{ .lo = 3, .hi = 4, .linewise = false }, 0, 3, true).?;
    try testz.expectEqual(nl.lo, 3);
    try testz.expectEqual(nl.hi, 3);
    try testz.expectTrue(nl.newline);
    try testz.expectTrue(diff.lineCover(.{ .lo = 0, .hi = 4, .linewise = true }, 0, 3, true).?.to_edge);
    // The last line has no newline to select.
    try testz.expectTrue(!diff.lineCover(.{ .lo = 5, .hi = 7, .linewise = false }, 4, 3, false).?.newline);
}

pub fn selectionDiffCoversOnlyMovedEndsTest(_: std.Io, _: std.mem.Allocator) !void {
    const diff = zoe.selection_diff;
    var out: [2]diff.ByteRange = undefined;

    // Nothing selected before or after.
    try testz.expectEqual(diff.changedRanges(null, null, &out), 0);

    // Appearing and going away: the whole span.
    const s: diff.SelSpan = .{ .lo = 10, .hi = 40, .linewise = false };
    try testz.expectEqual(diff.changedRanges(null, s, &out), 1);
    try testz.expectEqual(out[0].start, 10);
    try testz.expectEqual(out[0].end, 40);
    try testz.expectEqual(diff.changedRanges(s, null, &out), 1);
    try testz.expectEqual(out[0].start, 10);

    // A drag step: only the end moved, so only the bytes between the two
    // ends -- not the 30 bytes that stayed selected.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 10, .hi = 43, .linewise = false }, &out), 1);
    try testz.expectEqual(out[0].start, 40);
    try testz.expectEqual(out[0].end, 43);
    // Shrinking back is the same range.
    try testz.expectEqual(diff.changedRanges(.{ .lo = 10, .hi = 43, .linewise = false }, s, &out), 1);
    try testz.expectEqual(out[0].start, 40);
    try testz.expectEqual(out[0].end, 43);

    // The cursor crossing the anchor moves both ends.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 5, .hi = 11, .linewise = false }, &out), 2);
    try testz.expectEqual(out[0].start, 5);
    try testz.expectEqual(out[0].end, 10);
    try testz.expectEqual(out[1].start, 11);
    try testz.expectEqual(out[1].end, 40);

    // Charwise to linewise: the union of both.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 0, .hi = 45, .linewise = true }, &out), 1);
    try testz.expectEqual(out[0].start, 0);
    try testz.expectEqual(out[0].end, 45);

    // Unchanged.
    try testz.expectEqual(diff.changedRanges(s, s, &out), 0);
}

// ─── Span cache ────────────────────────────────────────────────────────

fn cacheSpan(start: usize) [1]syntax.Span {
    return .{.{ .start = start, .end = start + 1, .color = .{ .r = 1, .g = 2, .b = 3 } }};
}

pub fn spanCacheFollowsEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cache: SpanCache = .{};
    defer cache.deinit(alloc);
    try cache.sync(alloc, 1, 5);
    for (0..5) |l| try cache.put(alloc, l, &cacheSpan(l));

    // A one-line edit on line 2 drops just that line.
    try cache.applyEdit(alloc, 2, 2, 2);
    try testz.expectTrue(cache.get(2) == null);
    try testz.expectEqual(cache.get(3).?[0].start, 3);

    // Two new lines after line 1 (1..=1 becomes 1..=3): line 1 and the
    // two new ones are uncomputed, old line 3 is now line 5.
    try cache.applyEdit(alloc, 1, 1, 3);
    try testz.expectEqual(cache.lines.items.len, 7);
    try testz.expectEqual(cache.get(0).?[0].start, 0);
    try testz.expectTrue(cache.get(1) == null and cache.get(2) == null and cache.get(3) == null);
    try testz.expectEqual(cache.get(5).?[0].start, 3);
    try testz.expectEqual(cache.get(6).?[0].start, 4);

    // Joining lines 5..=6 into one: old line 4 (now 6) moves up.
    try cache.applyEdit(alloc, 4, 5, 4);
    try testz.expectEqual(cache.lines.items.len, 6);
    try testz.expectEqual(cache.get(5).?[0].start, 4);

    // Invalidation by range, clamped to the end.
    cache.invalidate(alloc, 5, 100);
    try testz.expectTrue(cache.get(5) == null);
    try testz.expectEqual(cache.get(0).?[0].start, 0);

    // A new generation empties it; so does a line-count mismatch.
    try cache.sync(alloc, 1, 6);
    try testz.expectEqual(cache.get(0).?[0].start, 0);
    try cache.sync(alloc, 2, 6);
    try testz.expectTrue(cache.get(0) == null);
    try cache.put(alloc, 0, &cacheSpan(0));
    try cache.sync(alloc, 2, 9);
    try testz.expectEqual(cache.lines.items.len, 9);
    try testz.expectTrue(cache.get(0) == null);
}

/// `RowCounts.fill`'s line measure for the tests below: line `l` wraps
/// into `rows[l]` screen rows.
const FakeRows = struct {
    rows: []const usize,
    asked: *usize,
    pub fn lineRows(self: FakeRows, line: usize) usize {
        self.asked.* += 1;
        return self.rows[line];
    }
};

pub fn rowCountsReachTheLastWrappedRowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Ten lines, two of which wrap onto a second row: twelve screen rows.
    // Counted in lines the bar's extent was ten, so a five-row pane
    // stopped the wheel at line 5 with rows 10 and 11 still below it.
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    const rows = [_]usize{ 1, 2, 1, 1, 1, 1, 2, 1, 1, 1 };
    var asked: usize = 0;
    try counts.sync(alloc, .{ .cols = 40, .tab_width = 4 }, rows.len);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(counts.total(&.{}), 12);

    // The wheel's last stop is 12 - 5 = 7: line 6, whose two rows and
    // lines 7 to 9 are exactly the five the pane shows.
    const last = counts.placeOf(&.{}, 7);
    try testz.expectEqual(last.line, 6);
    try testz.expectEqual(last.sub, 0);
    // Part-way down a wrapped line, and back.
    const mid = counts.placeOf(&.{}, 2);
    try testz.expectEqual(mid.line, 1);
    try testz.expectEqual(mid.sub, 1);
    try testz.expectEqual(counts.rowsAbove(&.{}, 1) + mid.sub, 2);
    try testz.expectEqual(counts.rowsAbove(&.{}, 7), 9);
    // Past the end is the last line's last row.
    const past = counts.placeOf(&.{}, 99);
    try testz.expectEqual(past.line, 9);
    try testz.expectEqual(past.sub, 0);
}

pub fn rowCountsSkipClosedFoldsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    const rows = [_]usize{ 1, 2, 3, 1, 2, 1 };
    var asked: usize = 0;
    try counts.sync(alloc, .{ .cols = 40, .tab_width = 4 }, rows.len);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    // Lines 2..=3 folded under line 1: their four rows are gone.
    const hidden = [_]zoe.fold.Range{.{ .first = 2, .last = 3 }};
    try testz.expectEqual(counts.total(&hidden), 6);
    try testz.expectEqual(counts.rowsAbove(&hidden, 4), 3);
    // Row 3 is line 4, the first below the fold, not a hidden one.
    const below = counts.placeOf(&hidden, 3);
    try testz.expectEqual(below.line, 4);
    try testz.expectEqual(below.sub, 0);

    // Unwrapped, a fold just takes its lines out of the count.
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 6), 2);
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 3), 1);
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 2), 0);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 1, 6), 1);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 2, 6), 4);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 9, 6), 5);
}

pub fn rowCountsFollowEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    var rows = [_]usize{ 1, 2, 3, 4, 5, 6, 7 };
    var asked: usize = 0;
    const key: rowcount.RowCounts.Key = .{ .cols = 40, .tab_width = 4 };
    try counts.sync(alloc, key, 5);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 5);

    // Two lines inserted after line 1: only line 1 and the new two are
    // measured again, and old line 2 (three rows) is now line 4.
    try counts.applyEdit(alloc, 1, 1, 3);
    try counts.sync(alloc, key, 7);
    rows = .{ 1, 9, 9, 9, 3, 4, 5 };
    asked = 0;
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 3);
    try testz.expectEqual(counts.counts.items[4], 3);
    try testz.expectEqual(counts.total(&.{}), 1 + 27 + 3 + 4 + 5);

    // A narrower pane rewraps everything.
    asked = 0;
    try counts.sync(alloc, .{ .cols = 20, .tab_width = 4 }, 7);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 7);
}

// ─── Buffer tabs ───────────────────────────────────────────────────────

pub fn tabWidthCountsPaddingAndCloseBoxTest(_: std.Io, _: std.mem.Allocator) !void {
    // ` main.zig × ` -- a space either side of the label, the close box
    // and its own leading space.
    try testz.expectEqual(tabs.tabWidth(.{ .label = "main.zig", .dirty = false }), 12);
    // ` main.zig + × ` -- the modified marker costs two more cells.
    try testz.expectEqual(tabs.tabWidth(.{ .label = "main.zig", .dirty = true }), 14);
    // Measured in display columns, so a double-width label is 2 a glyph.
    try testz.expectEqual(tabs.tabWidth(.{ .label = "\u{65e5}\u{672c}", .dirty = false }), 8);
}

pub fn tabWidthCountsTheDeletedMarkTest(_: std.Io, _: std.mem.Allocator) !void {
    // ` ✘ main.zig × ` -- one cell for the mark, plus its own space.
    try testz.expectEqual(tabs.tabWidth(.{ .label = "main.zig", .dirty = false, .gone = true }), 14);
    // ` ✘ main.zig + × ` -- and the two marks stack.
    try testz.expectEqual(tabs.tabWidth(.{ .label = "main.zig", .dirty = true, .gone = true }), 16);
}

pub fn tabLayoutKeepsTheCloseBoxAfterTheDeletedMarkTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);
    _ = try tabs.layout(alloc, &.{
        .{ .label = "a", .dirty = false, .gone = true },
        .{ .label = "b", .dirty = false },
    }, &spans);
    // ` ✘ a × ` is 7 wide; the close box one in from its right edge.
    try testz.expectEqual(spans.items[0].end, 7);
    try testz.expectEqual(spans.items[0].close, 5);
    try testz.expectEqual(tabs.hit(spans.items, 5).?.close, true);
    // The mark itself is the tab body, not the close box.
    try testz.expectEqual(tabs.hit(spans.items, 1).?.close, false);
}

// ─── Disk watch: deletion ──────────────────────────────────────────────

pub fn diskwatchGoneNeedsAFileThatWasThereTest(_: std.Io, _: std.mem.Allocator) !void {
    const s: zoe.diskwatch.Stamp = .{ .size = 1, .mtime_ns = 1 };
    try testz.expectTrue(zoe.diskwatch.gone(s, null));
    try testz.expectTrue(!zoe.diskwatch.gone(s, s));
    // A `[New]` buffer was never on disk: nothing was deleted.
    try testz.expectTrue(!zoe.diskwatch.gone(null, null));
    // And a deleted file is otherwise left alone, not reloaded.
    try testz.expectEqual(zoe.diskwatch.decide(s, null, null, false), .none);
}

pub fn fileWatchAndUnignoreConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .poll);
        try testz.expectEqual(cfg.unignore.len, 0);
    }
    {
        var cfg = try parseConf(alloc,
            \\config = { file_watch = "inotify", unignore = { ".claude/worktrees", "vendor/*" } }
        );
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .inotify);
        try testz.expectEqual(cfg.unignore.len, 2);
        try testz.expectEqualStr(".claude/worktrees", cfg.unignore[0]);
    }
    {
        var cfg = try parseConf(alloc, "config = { file_watch = \"off\" }");
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .off);
    }
}

/// The inotify watcher wakes on a deletion in a watched directory, and
/// stops seeing one it has swept away.
pub fn inotifyWatcherReportsADeletionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const dir = try std.fmt.allocPrint(alloc, "inotify-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const file = try std.fs.path.join(alloc, &.{ dir, "a.txt" });
    defer alloc.free(file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "x" });

    const w = try zoe.inotify.Watcher.start(alloc, null);
    defer w.stop();
    w.begin();
    try w.want(dir);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 1);
    try testz.expectTrue(!w.takeChanged());

    try std.Io.Dir.cwd().deleteFile(io, file);
    var seen = false;
    for (0..200) |_| {
        if (w.takeChanged()) {
            seen = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testz.expectTrue(seen);

    // A sync that no longer wants it drops the watch.
    w.begin();
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 0);
}

pub fn rescueMatchesWorktreesAndGlobsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const gi = zoe.gitignore;
    var wts = try alloc.alloc([]u8, 1);
    wts[0] = try alloc.dupe(u8, ".claude/worktrees/x");
    var r: gi.Rescue = .{ .worktrees = wts, .globs = &.{ "/vendor/lib/", "gen/**/keep" } };
    defer r.deinit(alloc);

    try testz.expectTrue(r.rescues(".claude/worktrees/x"));
    try testz.expectTrue(!r.rescues(".claude/worktrees"));
    try testz.expectTrue(!r.rescues(".claude/worktrees/x/src"));
    try testz.expectTrue(r.leadsTo(".claude"));
    try testz.expectTrue(r.leadsTo(".claude/worktrees"));
    try testz.expectTrue(!r.leadsTo(".claude/commands"));
    try testz.expectTrue(!r.leadsTo(".claude/worktrees/x"));

    // Globs: slashes either end are dropped, and match the whole path.
    try testz.expectTrue(r.rescues("vendor/lib"));
    try testz.expectTrue(!r.rescues("vendor"));
    try testz.expectTrue(r.leadsTo("vendor"));
    try testz.expectTrue(!r.leadsTo("other"));
    // `**` stands for any depth, so everything under `gen` leads there.
    try testz.expectTrue(r.leadsTo("gen"));
    try testz.expectTrue(r.leadsTo("gen/a/b"));
    try testz.expectTrue(r.rescues("gen/a/b/keep"));
}

/// Hidden shown: a search reveals a dotfile but not an ignored path; a
/// rescued one is listed and walked under its own ignore files only.
pub fn searchFindsSkipsIgnoredEvenWithHiddenShownTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const gi = zoe.gitignore;
    var s = try ignoreStack(alloc, "", ".venv/\n.claude/\n");
    defer s.deinit();
    const r: gi.Rescue = .{ .globs = &.{".claude/keep"} };
    const shown: gi.Visibility = .{ .show_hidden = true };
    const hidden: gi.Visibility = .{};

    try testz.expectEqual(shown.searchFinds(&s, &r, ".env", ".env", false), .list);
    try testz.expectEqual(hidden.searchFinds(&s, &r, ".env", ".env", false), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, ".venv", ".venv", true), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, ".claude", ".claude", true), .list);
    try testz.expectEqual(shown.searchFinds(&s, &r, "other", ".claude/other", true), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, "keep", ".claude/keep", true), .fresh);
    // Showing hidden files is still what lets a dot-directory in at all.
    try testz.expectEqual(hidden.searchFinds(&s, &r, ".claude", ".claude", true), .skip);

    // Inside the rescued directory the outer `.claude/` no longer applies.
    s.base = s.frames.items.len;
    try testz.expectTrue(!s.isIgnored(".claude/keep/src/a.zig", false));
}

pub fn tabLayoutPlacesSpansAndSeparatorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);

    const total = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = true },
    }, &spans);

    try testz.expectEqual(spans.items.len, 2);
    // ` a.zig × ` is 9 cells, then a one-cell separator.
    try testz.expectEqual(spans.items[0].start, 0);
    try testz.expectEqual(spans.items[0].end, 9);
    // The close box is one space in from the tab's right edge.
    try testz.expectEqual(spans.items[0].close, 7);
    // ` b.md + × ` is 10 cells, starting after tab + separator.
    try testz.expectEqual(spans.items[1].start, 10);
    try testz.expectEqual(spans.items[1].end, 20);
    try testz.expectEqual(spans.items[1].close, 18);
    // The total includes the separator but not a trailing one.
    try testz.expectEqual(total, 20);
}

pub fn tabHitDistinguishesCloseFromBodyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);
    _ = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = false },
    }, &spans);

    // Somewhere in the first label: the tab, not its close box.
    const body = tabs.hit(spans.items, 3).?;
    try testz.expectEqual(body.index, 0);
    try testz.expectFalse(body.close);

    // Exactly on the ×.
    const close = tabs.hit(spans.items, spans.items[0].close).?;
    try testz.expectEqual(close.index, 0);
    try testz.expectTrue(close.close);

    // The separator between tabs belongs to neither, and so does the
    // empty bar past the last tab.
    try testz.expectTrue(tabs.hit(spans.items, spans.items[0].end) == null);
    try testz.expectTrue(tabs.hit(spans.items, 999) == null);
}

pub fn tabDropIndexSplitsEachTabAtItsMiddleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);
    _ = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = false },
    }, &spans);
    const first = spans.items[0];
    const second = spans.items[1];

    // The left half of a tab drops in front of it, the right half after.
    try testz.expectEqual(tabs.dropIndex(spans.items, first.start), 0);
    try testz.expectEqual(tabs.dropIndex(spans.items, first.end - 1), 1);
    try testz.expectEqual(tabs.dropIndex(spans.items, second.start), 1);
    try testz.expectEqual(tabs.dropIndex(spans.items, second.end - 1), 2);
    // Past the last tab, and an empty strip: the end.
    try testz.expectEqual(tabs.dropIndex(spans.items, 999), 2);
    try testz.expectEqual(tabs.dropIndex(&.{}, 5), 0);
}

pub fn tabLabelIsTheBasenameTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(tabs.labelFor("src/zoe/ui.zig"), "ui.zig");
    try testz.expectEqualStr(tabs.labelFor("ui.zig"), "ui.zig");
    // A scratch buffer has no path, and says so the way the statusline
    // does.
    try testz.expectEqualStr(tabs.labelFor(null), "[No Name]");
}

// ── Tab path tooltip ────────────────────────────────────────────────────

const tip_area: tabs.TipArea = .{ .strip_row = 0, .strip_col = 30, .scroll = 0, .area_col = 0, .area_cols = 100 };

pub fn tabTipHangsUnderTheTabsLeftEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    const r = tabs.tipRect(.{ .start = 10, .end = 20, .close = 18 }, 20, tip_area).?;
    try testz.expectEqual(r.row, 1);
    try testz.expectEqual(r.col, 40);
    // The path plus a corner cell each side.
    try testz.expectEqual(r.cols, 22);
}

pub fn tabTipFollowsTheStripScrollTest(_: std.Io, _: std.mem.Allocator) !void {
    var area = tip_area;
    area.scroll = 5;
    try testz.expectEqual(tabs.tipRect(.{ .start = 10, .end = 20, .close = 18 }, 20, area).?.col, 35);
    // A tab scrolled partly off the strip's left edge: the strip's edge.
    area.scroll = 15;
    try testz.expectEqual(tabs.tipRect(.{ .start = 10, .end = 20, .close = 18 }, 20, area).?.col, 30);
}

pub fn tabTipIsPulledLeftAtTheWindowEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    // A 40-column path on a tab at column 90 would end at 132.
    const r = tabs.tipRect(.{ .start = 60, .end = 70, .close = 68 }, 40, tip_area).?;
    try testz.expectEqual(r.col, 58);
    try testz.expectEqual(r.col + r.cols, 100);
}

pub fn tabTipNeverOutgrowsTheWindowTest(_: std.Io, _: std.mem.Allocator) !void {
    const r = tabs.tipRect(.{ .start = 0, .end = 10, .close = 8 }, 500, tip_area).?;
    try testz.expectEqual(r.col, 0);
    try testz.expectEqual(r.cols, 100);
    // Too narrow for even one column of path: no tooltip.
    var tiny = tip_area;
    tiny.area_cols = 2;
    try testz.expectTrue(tabs.tipRect(.{ .start = 0, .end = 10, .close = 8 }, 20, tiny) == null);
}

pub fn tabTipClipsThePathsHeadTest(_: std.Io, _: std.mem.Allocator) !void {
    const fits = tabs.clipHead("~/code/ui.zig", 13);
    try testz.expectTrue(!fits.ellipsis);
    try testz.expectEqualStr(fits.tail, "~/code/ui.zig");
    // The file name survives; the head is what goes, behind a `…`.
    const cut = tabs.clipHead("~/code/glyphwire/zoe/ui.zig", 12);
    try testz.expectTrue(cut.ellipsis);
    try testz.expectEqualStr(cut.tail, "/zoe/ui.zig");
}

pub fn tabTipClipNeverSplitsACharacterTest(_: std.Io, _: std.mem.Allocator) !void {
    // Each kana is two columns and three bytes: with 5 columns, the `…`
    // and two of them fit, and the cut lands on a character boundary.
    const cut = tabs.clipHead("/あいうえ", 5);
    try testz.expectTrue(cut.ellipsis);
    try testz.expectEqualStr(cut.tail, "うえ");
}

pub fn tabTooltipDelayIsConfigurableTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectEqual(cfg.tab_tooltip_delay_ms, 400);
    }
    {
        var cfg = try parseConf(alloc, "config = { tab_tooltip_delay_ms = 0 }");
        defer cfg.deinit();
        try testz.expectEqual(cfg.tab_tooltip_delay_ms, 0);
    }
    {
        // Below the 0 floor clamps to it, like every out-of-range config
        // number.
        var cfg = try parseConf(alloc, "config = { tab_tooltip_delay_ms = -5 }");
        defer cfg.deinit();
        try testz.expectEqual(cfg.tab_tooltip_delay_ms, 0);
    }
}

pub fn workspaceAutosaveIsOnByDefaultTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectTrue(cfg.workspace_autosave);
    }
    {
        var cfg = try parseConf(alloc, "config = { workspace_autosave = false }");
        defer cfg.deinit();
        try testz.expectFalse(cfg.workspace_autosave);
    }
}

pub fn backupsAreOnByDefaultTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectTrue(cfg.backups);
    }
    {
        var cfg = try parseConf(alloc, "config = { backups = false }");
        defer cfg.deinit();
        try testz.expectFalse(cfg.backups);
    }
}

// ── Unsaved-change backups ──────────────────────────────────────────────

const backup = zoe.backup;

pub fn backupRoundTripsAFileBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try backup.serialize(alloc, .{
        .pid = 4242,
        .disk = .{ .size = 12, .mtime_ns = 1760000000123456789 },
        .path = "/home/me/src/main.zig",
    }, "line one\n\nline three");
    defer alloc.free(bytes);

    const p = backup.parse(bytes) orelse return testz.fail();
    try testz.expectEqual(p.header.pid, 4242);
    try testz.expectEqualStr(p.header.path.?, "/home/me/src/main.zig");
    try testz.expectTrue(p.header.scope == null);
    try testz.expectEqual(p.header.disk.?.size, 12);
    try testz.expectTrue(p.header.disk.?.mtime_ns == 1760000000123456789);
    // The text is byte for byte, its own blank lines included.
    try testz.expectEqualStr(p.text, "line one\n\nline three");
}

pub fn backupRoundTripsAnUntitledBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try backup.serialize(alloc, .{ .pid = 7, .scope = "/a\t/b" }, "");
    defer alloc.free(bytes);
    const p = backup.parse(bytes) orelse return testz.fail();
    try testz.expectTrue(p.header.disk == null);
    try testz.expectTrue(p.header.path == null);
    try testz.expectEqualStr(p.header.scope.?, "/a\t/b");
    try testz.expectEqualStr(p.text, "");
}

pub fn backupParseRefusesWhatItDidNotWriteTest(_: std.Io, _: std.mem.Allocator) !void {
    // Not a backup at all, another version, a header cut short, and a
    // header naming neither a file nor a scope.
    try testz.expectTrue(backup.parse("hello\n\nworld") == null);
    try testz.expectTrue(backup.parse("zoe-backup 2\npid 1\ndisk -\npath /x\n\ntext") == null);
    try testz.expectTrue(backup.parse("zoe-backup 1\npid 1\ndisk -\npath /x") == null);
    try testz.expectTrue(backup.parse("zoe-backup 1\npid 1\ndisk -\n\ntext") == null);
    // A key a later version added is skipped, not refused.
    const p = backup.parse("zoe-backup 1\npid 1\ncolour blue\ndisk -\npath /x\n\ntext") orelse return testz.fail();
    try testz.expectEqualStr(p.text, "text");
}

pub fn backupRefusesAPathWithANewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectError(backup.serialize(alloc, .{ .path = "/odd\nname" }, "x"), error.Unrepresentable);
}

pub fn backupRestoresOnlyOverTheSameFileTest(_: std.Io, _: std.mem.Allocator) !void {
    const a: zoe.diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const b: zoe.diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    // Unchanged since the backup was taken: put it back.
    try testz.expectEqual(backup.decide(a, a), .restore);
    // A new file that still isn't on disk: nothing to clash with.
    try testz.expectEqual(backup.decide(null, null), .restore);
    // Written since, created since, or deleted since: ask.
    try testz.expectEqual(backup.decide(a, b), .ask);
    try testz.expectEqual(backup.decide(null, a), .ask);
    try testz.expectEqual(backup.decide(a, null), .ask);
}

pub fn backupNamesTest(_: std.Io, _: std.mem.Allocator) !void {
    var b1: [backup.name_len]u8 = undefined;
    var b2: [backup.name_len]u8 = undefined;
    const f = backup.fileName(&b1, "/home/me/a.zig");
    try testz.expectTrue(std.mem.startsWith(u8, f, backup.file_prefix));
    try testz.expectTrue(std.mem.endsWith(u8, f, backup.extension));
    // Another path, another name; the same path, the same one.
    try testz.expectFalse(std.mem.eql(u8, f, backup.fileName(&b2, "/home/me/b.zig")));
    try testz.expectEqualStr(f, backup.fileName(&b2, "/home/me/a.zig"));

    const u = backup.untitledName(&b1, "/proj", 0xabc);
    try testz.expectTrue(std.mem.startsWith(u8, u, backup.untitledPrefix(&b2, "/proj")));
    try testz.expectEqual(backup.untitledId(u).?, 0xabc);
    // Another scope's untitled buffers don't share the prefix.
    try testz.expectFalse(std.mem.startsWith(u8, u, backup.untitledPrefix(&b2, "/other")));
    try testz.expectTrue(backup.untitledId(backup.fileName(&b2, "/x")) == null);
}

pub fn backupScopeKeyTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    // A workspace file is the scope, whatever its folders.
    try testz.expectEqualStr(backup.scopeKey(&buf, "/p/x.zoe-workspace", &.{ "/a", "/b" }), "/p/x.zoe-workspace");
    try testz.expectEqualStr(backup.scopeKey(&buf, null, &.{ "/a", "/b" }), "/a\t/b");
    try testz.expectEqualStr(backup.scopeKey(&buf, null, &.{"/a"}), "/a");
}

pub fn backupDirFollowsXdgStateHomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try env.put("HOME", "/home/me");
    {
        const d = (try backup.dirPath(alloc, &env)).?;
        defer alloc.free(d);
        try testz.expectEqualStr(d, "/home/me/.local/state/glyphwire/zoe/backups");
    }
    try env.put("XDG_STATE_HOME", "/state");
    {
        const d = (try backup.dirPath(alloc, &env)).?;
        defer alloc.free(d);
        try testz.expectEqualStr(d, "/state/glyphwire/zoe/backups");
    }
}

pub fn backupFilesWriteListAndDeleteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/zoe-backup-test-{d}/backups", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    const top = std.fs.path.dirname(dir).?;
    std.Io.Dir.cwd().deleteTree(io, top) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, top) catch {};

    // The directory doesn't exist yet: no backups, not an error.
    const none = try backup.list(alloc, io, dir);
    defer backup.freeNames(alloc, none);
    try testz.expectEqual(none.len, 0);

    try backup.writeFile(io, dir, "f-1.zoebak", "one");
    try backup.writeFile(io, dir, "f-1.zoebak", "two");
    try backup.writeFile(io, dir, "u-2.zoebak", "three");
    const names = try backup.list(alloc, io, dir);
    defer backup.freeNames(alloc, names);
    try testz.expectEqual(names.len, 2);

    // A rewrite replaces the file whole.
    const got = backup.readFile(alloc, io, dir, "f-1.zoebak", 1024) orelse return testz.fail();
    defer alloc.free(got);
    try testz.expectEqualStr(got, "two");

    // Private to the user: the files may hold anything being edited.
    const st = try std.Io.Dir.cwd().statFile(io, dir, .{});
    try testz.expectEqual(st.permissions.toMode() & 0o777, 0o700);

    backup.deleteFile(alloc, io, dir, "f-1.zoebak");
    backup.deleteFile(alloc, io, dir, "f-1.zoebak");
    try testz.expectTrue(backup.readFile(alloc, io, dir, "f-1.zoebak", 1024) == null);
}

pub fn backupOwnerAliveIgnoresThisProcessAndOthersTest(io: std.Io, _: std.mem.Allocator) !void {
    const me = std.os.linux.getpid();
    // This process is never "another zoe", and pid 0 is nobody.
    try testz.expectFalse(backup.ownerAlive(io, me, me));
    try testz.expectFalse(backup.ownerAlive(io, 0, me));
    // pid 1 is alive but isn't zoe.
    try testz.expectFalse(backup.ownerAlive(io, 1, me));
}

pub fn replaceAllTextIsOneUndoBackToCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "alpha\nbeta\ngamma\n", null);
    defer ed.deinit();
    try ed.replaceAllText("alpha\nBETA two\ngamma\n");
    try expectText(alloc, ed.buf, "alpha\nBETA two\ngamma\n");
    try testz.expectTrue(ed.buf.dirty);
    // The cursor goes to where the text first differs.
    try testz.expectEqual(ed.pos().line, 1);

    // One `u` is the file as it was, and clean again.
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "alpha\nbeta\ngamma\n");
    try testz.expectFalse(ed.buf.dirty);

    // The same text is no change at all.
    try ed.replaceAllText("alpha\nbeta\ngamma\n");
    try testz.expectFalse(ed.buf.dirty);
}

pub fn commandLineQuitLeavesADirtyBufferWithHotExitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    ed.hot_exit = true;
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":q<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn recoverCommandTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":recover<cr>")) {
        .recover => {},
        else => try testz.fail(),
    }
}

// ── Ctrl+P file finder ──────────────────────────────────────────────────
//
// The scan is the only part of `applib/finder.zig` that touches a
// filesystem, so these build the listing directly and exercise the
// ranking, the cursor and the scroll -- which is what the popup is.

/// A finder over `paths`, as if a walk of `root` had just produced them.
fn finderOf(alloc: std.mem.Allocator, root: []const u8, paths: []const []const u8) !zoe.Finder {
    var f: zoe.Finder = .{ .alloc = alloc, .root = try alloc.dupe(u8, root) };
    errdefer f.deinit();
    for (paths) |p| try f.addPath(p);
    f.sortPaths();
    try f.refilter();
    return f;
}

fn expectMatches(f: *const zoe.Finder, expected: []const []const u8) !void {
    try testz.expectEqual(f.matchCount(), expected.len);
    for (expected, 0..) |want, i| {
        try testz.expectEqualStr(f.matchAt(i).?, want);
    }
}

pub fn finderEmptyQueryListsEverythingAlphabeticallyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "zoe/ui.zig", "README.md", "src/core.zig" });
    defer f.deinit();

    // No query is nothing to rank by, so the listing's own order stands.
    try expectMatches(&f, &.{ "README.md", "src/core.zig", "zoe/ui.zig" });
}

pub fn finderRanksTighterMatchesFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{
        "zoe/ui.zig",
        "ui.zig",
        "gui/build.zig",
        "README.md",
        "u/very/long/path/that/goes/on/i.zig",
    });
    defer f.deinit();

    try testz.expectTrue(try f.query.insert(alloc, "ui"));
    try f.refilter();

    // `README.md` has no `u` at all and drops out. The other four all
    // contain `ui` as one contiguous span *except* the last, which spends
    // most of the path getting from its `u` to its `i` -- so it ranks
    // last on score. The first three tie on score and are broken by path
    // length: the file at the root before the one a directory down.
    try expectMatches(&f, &.{
        "ui.zig",
        "zoe/ui.zig",
        "gui/build.zig",
        "u/very/long/path/that/goes/on/i.zig",
    });
}

pub fn finderCursorClampsAtBothEndsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "a.zig", "b.zig", "c.zig" });
    defer f.deinit();

    try testz.expectEqual(f.list.selected, 0);
    // Clamped, not wrapped: running off the top of a ranked list back to
    // its worst match is never what was meant.
    f.moveCursor(-1);
    try testz.expectEqual(f.list.selected, 0);
    f.moveCursor(2);
    try testz.expectEqual(f.list.selected, 2);
    f.moveCursor(10);
    try testz.expectEqual(f.list.selected, 2);
    try testz.expectEqualStr(f.selected().?, "c.zig");

    // A query that matches nothing leaves the cursor somewhere safe and
    // `selected` with no answer.
    try testz.expectTrue(try f.query.insert(alloc, "zzzz"));
    try f.refilter();
    try testz.expectEqual(f.matchCount(), 0);
    f.moveCursor(1);
    try testz.expectEqual(f.list.selected, 0);
    try testz.expectTrue(f.selected() == null);
}

pub fn finderScrollFollowsTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "a", "b", "c", "d", "e", "f" });
    defer f.deinit();

    // Three visible rows. Moving inside them doesn't scroll.
    f.moveCursor(2);
    f.follow(3);
    try testz.expectEqual(f.list.top, 0);

    // Past the bottom: scrolled just far enough to show the cursor.
    f.moveCursor(1);
    f.follow(3);
    try testz.expectEqual(f.list.top, 1);

    // Back to the top, and the view comes with it.
    f.moveCursor(-4);
    f.follow(3);
    try testz.expectEqual(f.list.top, 0);

    // A host-side scroll (the wheel) moves the view and leaves the cursor
    // alone -- and never past the end of the list.
    f.scrollTo(99, 3);
    try testz.expectEqual(f.list.top, 3);
    try testz.expectEqual(f.list.selected, 0);
}

pub fn finderOpensPathsAgainstItsRootTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{"zoe/ui.zig"});
    defer f.deinit();

    // The listing is relative (that is what gets matched and drawn), but
    // opening has to name the same file the tree pane would, or the same
    // file ends up in two tabs under two spellings.
    try testz.expectEqualStr(f.selected().?, "zoe/ui.zig");
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    try testz.expectEqualStr(path, "/repo/zoe/ui.zig");
}

// ── Non-text files ──────────────────────────────────────────────────────

pub fn nonTextFilesAreRefusedByTheirNulBytesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectFalse(zoe.filetype.looksBinary(""));
    try testz.expectFalse(zoe.filetype.looksBinary("const std = @import(\"std\");\n"));
    // A PNG's signature, which is a NUL two bytes in.
    try testz.expectTrue(zoe.filetype.looksBinary("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"));

    // Latin-1, CRLF and a stray control character are all still text: the
    // test is a NUL, deliberately, and not "is this valid UTF-8".
    try testz.expectFalse(zoe.filetype.looksBinary("caf\xe9\r\nna\xefve\x07\n"));

    // Only the head is looked at, so a NUL past the sniff window doesn't
    // reach the verdict -- the rule the doc comment states.
    const tail_nul = try alloc.alloc(u8, zoe.filetype.sniff_bytes + 16);
    defer alloc.free(tail_nul);
    @memset(tail_nul, 'a');
    tail_nul[tail_nul.len - 1] = 0;
    try testz.expectFalse(zoe.filetype.looksBinary(tail_nul));
}

/// A throwaway directory tree to walk, removed when the test ends. The
/// scan is the one part of the finder that touches a filesystem, so it
/// is the one part that needs a real one.
const ScanScratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,
    dir: std.Io.Dir,

    fn init(io: std.Io, alloc: std.mem.Allocator, label: []const u8) !ScanScratch {
        const rel = try std.fmt.allocPrint(alloc, "zoe-test-{s}-{d}", .{ label, std.Thread.getCurrentId() });
        defer alloc.free(rel);
        std.Io.Dir.cwd().deleteTree(io, rel) catch {};
        try std.Io.Dir.cwd().createDirPath(io, rel);
        const cwd = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(cwd);
        const path = try std.fs.path.join(alloc, &.{ cwd, rel });
        errdefer alloc.free(path);
        return .{
            .io = io,
            .alloc = alloc,
            .path = path,
            .dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }),
        };
    }

    fn deinit(self: *ScanScratch) void {
        self.dir.close(self.io);
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    fn file(self: *ScanScratch, name: []const u8, contents: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try self.dir.createDirPath(self.io, parent);
        try self.dir.writeFile(self.io, .{ .sub_path = name, .data = contents });
    }
};

pub fn finderWalksTheTreeAndSkipsDotfilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "scan");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/b.zig", "");
    try s.file("sub/deep/c.zig", "");
    // Hidden, the same rule the tree pane uses -- which is what keeps a
    // `.git/` out of the listing without knowing what git is.
    try s.file(".dotfile", "");
    try s.file(".hidden/x.txt", "");

    var f = try zoe.Finder.init(alloc, io, s.path, .{});
    defer f.deinit();

    // Directories are walked, not listed: only files are things to open.
    try expectMatches(&f, &.{ "a.txt", "sub/b.zig", "sub/deep/c.zig" });
    try testz.expectFalse(f.truncated);

    // And a path opens against the root it was walked from.
    try testz.expectTrue(try f.query.insert(alloc, "cz"));
    try f.refilter();
    try expectMatches(&f, &.{"sub/deep/c.zig"});
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    const want = try std.fs.path.join(alloc, &.{ s.path, "sub/deep/c.zig" });
    defer alloc.free(want);
    try testz.expectEqualStr(path, want);
}

pub fn finderListsDirectoriesWhenAskedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "scandirs");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");
    try s.file(".hidden/x.txt", "");

    // salacommander's F3: directories are results too, each with a
    // trailing `/` so the popup (and `findTarget`) can tell them apart.
    var f = try zoe.Finder.init(alloc, io, s.path, .{ .include_dirs = true });
    defer f.deinit();
    try expectMatches(&f, &.{ "a.txt", "sub/", "sub/deep/", "sub/deep/c.zig" });

    // The hidden flag still decides what's walked, directories included.
    var all = try zoe.Finder.init(alloc, io, s.path, .{ .visible = .{ .show_hidden = true }, .include_dirs = true });
    defer all.deinit();
    try expectMatches(&all, &.{ ".hidden/", ".hidden/x.txt", "a.txt", "sub/", "sub/deep/", "sub/deep/c.zig" });
}

// ─── Search ─────────────────────────────────────────────────────────────

pub fn searchSmartcaseFoldsOnlyLowercasePatternsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "editor Editor EDITOR");
    defer buf.deinit();

    // All-lowercase: case-insensitive, so the first hit is at 0.
    const lower = search.optsFor("editor", false);
    try testz.expectTrue(lower.ignore_case);
    try testz.expectEqual(search.firstIn(&buf, "editor", lower, 0, buf.len()).?, 0);
    try testz.expectEqual(search.firstIn(&buf, "editor", lower, 1, buf.len()).?, 7);

    // One uppercase letter and the whole pattern turns case-sensitive.
    const mixed = search.optsFor("Editor", false);
    try testz.expectFalse(mixed.ignore_case);
    try testz.expectEqual(search.firstIn(&buf, "Editor", mixed, 0, buf.len()).?, 7);
}

pub fn searchForwardAndBackwardWrapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "a.a.a");
    defer buf.deinit();
    const opts = search.optsFor("a", false);

    // Forward never matches at the offset it starts from, so repeating
    // moves; past the last match it comes round to the first.
    try testz.expectEqual(search.forward(&buf, "a", opts, 0, true).?.at, 2);
    try testz.expectEqual(search.forward(&buf, "a", opts, 2, true).?.at, 4);
    const wrapped = search.forward(&buf, "a", opts, 4, true).?;
    try testz.expectEqual(wrapped.at, 0);
    try testz.expectTrue(wrapped.wrapped);

    try testz.expectEqual(search.backward(&buf, "a", opts, 4, true).?.at, 2);
    const back_wrapped = search.backward(&buf, "a", opts, 0, true).?;
    try testz.expectEqual(back_wrapped.at, 4);
    try testz.expectTrue(back_wrapped.wrapped);

    // With wrapping off, running out of buffer is simply no match.
    try testz.expectTrue(search.forward(&buf, "a", opts, 4, false) == null);
}

pub fn searchWholeWordRejectsSubstringsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "foo foobar barfoo foo");
    defer buf.deinit();
    const opts = search.Opts{ .whole_word = true };

    try testz.expectEqual(search.firstIn(&buf, "foo", opts, 0, buf.len()).?, 0);
    // 4 (`foobar`) and 14 (`barfoo`) are both rejected by a word
    // character on one side; the next standalone `foo` is at 18.
    try testz.expectEqual(search.firstIn(&buf, "foo", opts, 1, buf.len()).?, 18);
}

pub fn searchWordAtScansForwardOnTheLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "  hello world\nnext");
    defer buf.deinit();

    // From the middle of a word: the whole word, not the tail.
    const mid = search.wordAt(&buf, 4).?;
    try testz.expectEqual(mid.lo, 2);
    try testz.expectEqual(mid.hi, 7);

    // From leading whitespace: vim scans on to the first word.
    const from_blank = search.wordAt(&buf, 0).?;
    try testz.expectEqual(from_blank.lo, 2);

    // A line with nothing left on it has no word under the cursor.
    var blank = try Buffer.initFromText(alloc, "   ");
    defer blank.deinit();
    try testz.expectTrue(search.wordAt(&blank, 0) == null);
}

pub fn editorSlashJumpsToTheNextMatchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two three two", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "/two<cr>");

    try testz.expectEqual(ed.cursor, 4);
    try testz.expectEqual(ed.mode, .normal);
    // The highlight is on, and it is the pattern that was typed.
    try testz.expectEqualStr(ed.highlightPattern().?, "two");
}

pub fn editorIncrementalSearchPreviewsAndEscapeRestoresTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "alpha beta gamma", null);
    defer ed.deinit();

    // Typing walks the preview onto the match without leaving the prompt.
    _ = try keys.feed(&ed, "/bet");
    try testz.expectEqual(ed.mode, .search);
    try testz.expectEqual(ed.cursor, 6);

    // Deleting a character re-runs from the *origin*, not from the
    // preview, so the cursor doesn't creep forward.
    _ = try keys.feed(&ed, "<bs>");
    try testz.expectEqual(ed.cursor, 6);

    // A pattern that matches nothing says so and parks at the origin.
    _ = try keys.feed(&ed, "zz");
    try testz.expectTrue(ed.search_failed);
    try testz.expectEqual(ed.cursor, 0);

    _ = try keys.feed(&ed, "<esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.cursor, 0);
}

pub fn editorSearchRepeatsForwardAndBackTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "aXaXa", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, "/a<cr>");
    try testz.expectEqual(ed.cursor, 2);
    _ = try keys.feed(&ed, "n");
    try testz.expectEqual(ed.cursor, 4);
    // Past the last one, `n` comes round to the top.
    _ = try keys.feed(&ed, "n");
    try testz.expectEqual(ed.cursor, 0);
    // `N` is the same search the other way.
    _ = try keys.feed(&ed, "N");
    try testz.expectEqual(ed.cursor, 4);
}

pub fn editorQuestionMarkSearchesBackwardsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "aXaXa", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, "$?a<cr>");
    try testz.expectEqual(ed.cursor, 2);
    // `n` repeats the stored *direction*, which `?` made backward.
    _ = try keys.feed(&ed, "n");
    try testz.expectEqual(ed.cursor, 0);
}

pub fn editorStarSearchesTheWordUnderTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo foobar foo", null);
    defer ed.deinit();

    // Whole-word, so `foobar` is skipped.
    _ = try keys.feed(&ed, "*");
    try testz.expectEqual(ed.cursor, 11);
    try testz.expectTrue(ed.searchOpts().whole_word);

    // `#` is the same search the other way, and wraps back round.
    _ = try keys.feed(&ed, "#");
    try testz.expectEqual(ed.cursor, 0);
}

pub fn editorNohClearsTheHighlightButKeepsThePatternTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "aXaXa", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, "/a<cr>");
    try testz.expectTrue(ed.highlightPattern() != null);

    _ = try keys.feed(&ed, ":noh<cr>");
    try testz.expectTrue(ed.highlightPattern() == null);

    // The pattern survives, so `n` still steps -- and turns the highlight
    // back on, the way vim does.
    _ = try keys.feed(&ed, "n");
    try testz.expectEqual(ed.cursor, 4);
    try testz.expectEqualStr(ed.highlightPattern().?, "a");
}

pub fn editorBareSlashRepeatsThePreviousPatternTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "aXaXa", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, "/a<cr>");
    try testz.expectEqual(ed.cursor, 2);
    _ = try keys.feed(&ed, "/<cr>");
    try testz.expectEqual(ed.cursor, 4);
}

pub fn parseGotoLineTest(_: std.Io, _: std.mem.Allocator) !void {
    const parse = zoe.editor.parseGotoLine;
    try testz.expectEqual(parse("12").?.line, 12);
    try testz.expectEqual(parse("12").?.col, null);
    try testz.expectEqual(parse(" 12 : 5 ").?.col.?, 5);
    // A trailing `:` is the line while the column is still to come.
    try testz.expectEqual(parse("12:").?.col, null);
    try testz.expectEqual(parse(""), null);
    try testz.expectEqual(parse("x"), null);
    try testz.expectEqual(parse("1:2:3"), null);
    try testz.expectEqual(parse("3:y"), null);
}

/// Ctrl+G previews the line as it is typed, Enter keeps it, and Escape
/// puts the cursor back where the prompt opened.
pub fn gotoLinePromptPreviewsAndRestoresTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\n  two\nthree\nfour", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "l<c-g>");
    try testz.expectEqual(ed.mode, .goto_line);
    _ = try keys.feed(&ed, "2");
    try testz.expectEqual(ed.pos().line, 1);
    try testz.expectEqual(ed.pos().col, 2); // first non-blank, like `:2`
    _ = try keys.feed(&ed, "<esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.cursor, 1);

    // Past the end clamps; Enter keeps it.
    _ = try keys.feed(&ed, "<c-g>99<cr>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.pos().line, 3);

    // `N:col`, 1-based.
    _ = try keys.feed(&ed, "<c-g>3:4<cr>");
    try testz.expectEqual(ed.pos().line, 2);
    try testz.expectEqual(ed.pos().col, 3);

    // Garbage restores the cursor and says so.
    _ = try keys.feed(&ed, "<c-g>abc");
    try testz.expectTrue(ed.goto_failed);
    try testz.expectEqual(ed.pos().line, 2);
    _ = try keys.feed(&ed, "<cr>");
    try testz.expectEqual(ed.pos().line, 2);
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E"));

    // Backspacing past the empty prompt closes it.
    _ = try keys.feed(&ed, "<c-g>1<bs><bs>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.pos().line, 2);
}

/// From insert mode the prompt goes back to insert mode, and a column
/// may be the line's end.
pub fn gotoLineFromInsertStaysInInsertTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i<c-g>2:4<cr>");
    try testz.expectEqual(ed.mode, .insert);
    try testz.expectEqual(ed.pos().line, 1);
    try testz.expectEqual(ed.pos().col, 3);
    _ = try keys.feed(&ed, "!");
    try expectText(alloc, ed.buf, "one\ntwo!");
}

pub fn gotoLineFromVisualExtendsTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "v<c-g>3<cr>");
    try testz.expectEqual(ed.mode, .visual);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 9);
}

pub fn editorSearchFromVisualModeExtendsTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two three", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, "v/three<cr>");
    try testz.expectEqual(ed.mode, .visual);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 9);
}

// ─── Undo / redo ────────────────────────────────────────────────────────

pub fn undoRestoresASingleDeleteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "hello", "xu", "hello");
}

pub fn undoTreatsAnInsertSessionAsOneStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Every character typed between `i` and `<esc>` is one `u`, which is
    // the whole reason the undo group is opened on entering insert mode
    // rather than per mutation.
    try expectEdit(alloc, "abc", "ihello<esc>u", "abc");
}

pub fn undoTreatsAChangeAndItsTypingAsOneStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    // `s` deletes *and* enters insert mode; both halves belong to the
    // same step. Two `feed` calls because the delete's `set_clipboard`
    // ends the first script -- see `keys.feed`.
    _ = try keys.feed(&ed, "sX");
    _ = try keys.feed(&ed, "<esc>u");
    try expectText(alloc, ed.buf, "abc");
}

pub fn redoReappliesAnUndoneChangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "xu");
    try expectText(alloc, ed.buf, "abc");
    _ = try keys.feed(&ed, "<c-r>");
    try expectText(alloc, ed.buf, "bc");
}

pub fn anEditAfterUndoDiscardsTheRedoStackTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdef", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "xu");
    // A fresh edit between the undo and the redo: Ctrl+R now has nothing
    // to re-apply, so the `dd` stands.
    _ = try keys.feed(&ed, "dd");
    _ = try keys.feed(&ed, "<c-r>");
    try expectText(alloc, ed.buf, "");
    try testz.expectFalse(ed.buf.canRedo());
}

pub fn undoBackToTheLoadedTextIsCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "xx");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try testz.expectFalse(ed.buf.dirty);
    // Redoing away from it is a change again, and undoing returns.
    _ = try keys.feed(&ed, "<c-r>");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try testz.expectFalse(ed.buf.dirty);
}

pub fn undoBackToAnEmptyUnsavedBufferIsCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "ihello<esc>");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "");
    try testz.expectFalse(ed.buf.dirty);
}

pub fn undoAndRedoBackToTheSavePointIsCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcd", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "x");
    ed.markSaved();
    _ = try keys.feed(&ed, "x");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "bcd");
    try testz.expectFalse(ed.buf.dirty);
    // Past the save point the text differs from the file again.
    _ = try keys.feed(&ed, "u");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "<c-r>");
    try testz.expectFalse(ed.buf.dirty);
}

pub fn anEditAfterUndoingPastTheSavePointLosesItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcd", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "x");
    ed.markSaved();
    _ = try keys.feed(&ed, "u");
    // Same depth as the save point, different text: the redo history
    // that led back to it is gone, so nothing is clean until a save.
    _ = try keys.feed(&ed, "$x");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "abcd");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "<c-r>");
    try testz.expectTrue(ed.buf.dirty);
}

pub fn aSaveMidInsertSplitsTheUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "ihello");
    ed.markSaved();
    _ = try keys.feed(&ed, "XY<esc>");
    try testz.expectTrue(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "helloabc");
    try testz.expectFalse(ed.buf.dirty);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "abc");
    try testz.expectTrue(ed.buf.dirty);
}

pub fn trimmingTheOldestUndoStepShiftsTheSavePointTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "");
    defer buf.deinit();
    // Save after the first step, then push enough steps that the oldest
    // falls off: the save point slides down with the rest, until it is
    // the one that falls off.
    buf.undoCheckpoint(0);
    try buf.insert(0, "a");
    buf.markClean();
    var i: usize = 0;
    while (i < 511) : (i += 1) {
        buf.undoCheckpoint(0);
        try buf.insert(0, "b");
    }
    buf.closeUndoGroup();
    try testz.expectEqual(buf.clean_depth.?, 1);
    buf.undoCheckpoint(0);
    try buf.insert(0, "c");
    buf.closeUndoGroup();
    try testz.expectEqual(buf.clean_depth.?, 0);
    buf.undoCheckpoint(0);
    try buf.insert(0, "d");
    buf.closeUndoGroup();
    try testz.expectTrue(buf.clean_depth == null);
}

pub fn undoTakesACountTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "abcdef", "xxx2u", "bcdef");
}

pub fn undoOfALinewiseDeleteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "one\ntwo\nthree", "jddu", "one\ntwo\nthree");
}

pub fn undoPutsTheCursorBackWhereTheChangeWasTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jjx");
    try testz.expectEqual(ed.cursor, 8);
    // Wander off, then undo: the cursor goes back to the change, not to
    // wherever it happened to be.
    _ = try keys.feed(&ed, "ggu");
    try testz.expectEqual(ed.cursor, 8);
}

pub fn undoWithNothingToUndoReportsItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "u");
    try testz.expectEqualStr(ed.status.items, "Already at oldest change");

    _ = try keys.feed(&ed, "<c-r>");
    try testz.expectEqualStr(ed.status.items, "Already at newest change");
}

pub fn undoOfAPasteIsOneStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    // The host's half of `p`: the editor asked for the clipboard and the
    // text came back.
    try ed.putText("XY", true);
    try expectText(alloc, ed.buf, "aXYbc");
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "abc");
}

pub fn undoOfAVisualReplaceIsOneStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdef", null);
    defer ed.deinit();
    // `v l l p` -- the selection goes first, then the host splices the
    // clipboard into the gap. One `u` has to put "abc" back.
    _ = try keys.feed(&ed, "vllp");
    try ed.putText("Z", false);
    try expectText(alloc, ed.buf, "Zdef");
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "abcdef");
}

// ─── r / J / ~ / >> ─────────────────────────────────────────────────────

pub fn replaceCharOverwritesUnderTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "hello", "rx", "xello");
    try expectEdit(alloc, "hello", "3rx", "xxxlo");
}

pub fn replaceCharIsAllOrNothingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim refuses a count that runs past the end of the line rather than
    // replacing what fits.
    try expectEdit(alloc, "abc", "5rx", "abc");
    // And it never reaches onto the next line.
    try expectEdit(alloc, "ab\ncd", "3rx", "ab\ncd");
}

pub fn replaceCharTakesTheNextCharacterLiterallyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A digit after `r` is the replacement, not a count, and `r` survives
    // a multi-byte character.
    try expectEdit(alloc, "abc", "r3", "3bc");
    try expectEdit(alloc, "abc", "rä", "äbc");
}

pub fn joinPullsTheNextLineUpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo\nbar", "J", "foo bar");
    // The next line's indent goes with the newline.
    try expectEdit(alloc, "foo\n    bar", "J", "foo bar");
    // A count joins that many lines into one.
    try expectEdit(alloc, "a\nb\nc\nd", "3J", "a b c\nd");
}

pub fn joinSkipsTheSpaceInVimsThreeCasesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A close paren starting the next line...
    try expectEdit(alloc, "foo\n)bar", "J", "foo)bar");
    // ...a line that already ends in whitespace...
    try expectEdit(alloc, "foo \nbar", "J", "foo bar");
    // ...and an empty line on either side.
    try expectEdit(alloc, "\nbar", "J", "bar");
    try expectEdit(alloc, "foo\n", "J", "foo");
}

pub fn toggleCaseFlipsAndStepsRightTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "~");
    try expectText(alloc, ed.buf, "Abc");
    try testz.expectEqual(ed.cursor, 1);

    try expectEdit(alloc, "aBc", "3~", "AbC");
    // Non-letters are stepped over untouched, and it stops at the line
    // end rather than running on.
    try expectEdit(alloc, "a1b\nxy", "9~", "A1B\nxy");
}

pub fn shiftIndentsAndDedentsWholeLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo\nbar", ">>", "    foo\nbar");
    try expectEdit(alloc, "foo\nbar", "2>>", "    foo\n    bar");
    try expectEdit(alloc, "        foo", "<<", "    foo");
    // A dedent stops at the first non-blank rather than eating text.
    try expectEdit(alloc, "  foo", "<<", "foo");
    try expectEdit(alloc, "foo", "<<", "foo");
    // A leading tab comes off in one step, however wide it renders.
    try expectEdit(alloc, "\tfoo", "<<", "foo");
}

pub fn shiftTakesAMotionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", ">j", "    a\n    b\nc");
    try expectEdit(alloc, "a\nb\nc", ">G", "    a\n    b\n    c");
    try expectEdit(alloc, "a\nb\nc", "jj>gg", "    a\n    b\n    c");
}

pub fn shiftLeavesEmptyLinesAloneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // An indented blank line is just trailing whitespace, so vim skips it.
    try expectEdit(alloc, "a\n\nb", "3>>", "    a\n\n    b");
}

pub fn shiftLandsTheCursorOnTheFirstNonBlankTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo\nbar", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ">>");
    try testz.expectEqual(ed.cursor, 4);
}

pub fn visualShiftIndentsEveryLineItTouchesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "Vj>", "    a\n    b\nc");
    try expectEdit(alloc, "    a\n    b\nc", "Vj<", "a\nb\nc");
}

pub fn visualShiftKeepsTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The whole point of diverging from vim here: `>` again shifts the
    // same block again, and Escape is what leaves visual mode.
    try expectEdit(alloc, "a\nb\nc", "Vj>>", "        a\n        b\nc");

    var ed = try Editor.initFromText(alloc, "a\nb\nc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Vj>");
    try testz.expectEqual(ed.mode, .visual_line);
    // Still the same two lines, so the next `>` shifts neither more nor
    // fewer of them.
    const span = ed.selectionSpan().?;
    try testz.expectEqual(ed.buf.lineAt(span.lo), 0);
    try testz.expectEqual(ed.buf.lineAt(span.hi - 1), 1);
}

pub fn visualShiftCountIsLevelsNotLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim's rule: a normal-mode count is lines (`3>>`), a visual-mode one
    // is shift widths (`3>`).
    try expectEdit(alloc, "a\nb\nc", "Vj3>", "            a\n            b\nc");
    try expectEdit(alloc, "a\nb\nc", "3>>", "    a\n    b\n    c");
}

pub fn visualShiftCarriesTheColumnsWithTheIndentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc\nabc", null);
    defer ed.deinit();
    // A charwise selection starting on the first `a`: after the shift it
    // is still on that `a`, not four columns of fresh indent.
    _ = try keys.feed(&ed, "vj>");
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 4);
    try testz.expectEqual(ed.buf.byteAt(span.lo), 'a');
}

pub fn visualShiftUndoesOneLevelAtATimeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Each `>` is its own command, so each is its own `u`.
    try expectEdit(alloc, "a\nb", "Vj>><esc>u", "    a\n    b");
}

pub fn gvReselectsTheLastVisualRangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abcdef", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "vll<esc>");
    try testz.expectEqual(ed.mode, .normal);

    _ = try keys.feed(&ed, "gv");
    try testz.expectEqual(ed.mode, .visual);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 0);
    try testz.expectEqual(span.hi, 3);

    // And it is a real selection, so an operator acts on it.
    _ = try keys.feed(&ed, "d");
    try expectText(alloc, ed.buf, "def");
}

pub fn gvRemembersLinewiseSelectionsTooTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb\nc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Vj<esc>gv");
    try testz.expectEqual(ed.mode, .visual_line);
}

pub fn gvWithNoPreviousSelectionDoesNothingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "gv");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectTrue(ed.selectionSpan() == null);
}

pub fn shiftUndoesInOneStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "3>>u", "a\nb\nc");
}

// ─── Tab / Shift+Tab ─────────────────────────────────────────────────────

pub fn tabShiftsTheCursorLineInNormalModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb", "<tab>", "    a\nb");
    try expectEdit(alloc, "    a\nb", "<s-tab>", "a\nb");
    // A count is lines, like `3>>`.
    try expectEdit(alloc, "a\nb\nc", "2<tab>", "    a\n    b\nc");
}

pub fn tabShiftsTheSelectionAndKeepsItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "Vj<tab><tab>", "        a\n        b\nc");
    try expectEdit(alloc, "        a\n        b\nc", "Vj<s-tab>", "    a\n    b\nc");

    var ed = try Editor.initFromText(alloc, "a\nb", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Vj<tab>");
    try testz.expectEqual(ed.mode, .visual_line);
}

pub fn tabInInsertModeStillInsertsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "ab", "a<tab><esc>", "a   b");
}

// ─── Alt+Up / Alt+Down ───────────────────────────────────────────────────

pub fn altDownMovesTheCursorLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "<a-down>", "b\na\nc");
    try expectEdit(alloc, "a\nb\nc", "<a-down><a-down>", "b\nc\na");
    try expectEdit(alloc, "a\nb\nc", "j<a-up>", "b\na\nc");
}

pub fn altMoveKeepsTheCursorOnItsCharacterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc\nxy", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "ll<a-down>");
    try expectText(alloc, ed.buf, "xy\nabc");
    try testz.expectEqual(ed.cursor, 5);
    try testz.expectEqual(ed.buf.byteAt(ed.cursor), 'c');
}

pub fn altMoveStopsAtTheBufferEndsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb", "<a-up>", "a\nb");
    try expectEdit(alloc, "a\nb", "j<a-down>", "a\nb");
    // A count larger than the room left goes as far as it can.
    try expectEdit(alloc, "a\nb\nc", "5<a-down>", "b\nc\na");
}

pub fn altMoveHandlesTheUnterminatedLastLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb", "j<a-up>", "b\na");
    try expectEdit(alloc, "a\nb\n", "<a-down>", "b\na\n");
}

pub fn altMoveCarriesTheSelectedBlockTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc\nd", "Vj<a-down>", "c\na\nb\nd");
    try expectEdit(alloc, "a\nb\nc\nd", "jjVj<a-up>", "a\nc\nd\nb");

    // The selection rides along, so a second press moves it again.
    var ed = try Editor.initFromText(alloc, "a\nb\nc\nd", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Vj<a-down><a-down>");
    try expectText(alloc, ed.buf, "c\nd\na\nb");
    try testz.expectEqual(ed.mode, .visual_line);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(ed.buf.lineAt(span.lo), 2);
    try testz.expectEqual(ed.buf.lineAt(span.hi - 1), 3);
}

pub fn altMoveIsOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "Vj<a-down><esc>u", "a\nb\nc");
}

pub fn altMoveInInsertModeIsItsOwnUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The typing survives undoing the move, and the move happened with
    // the caret riding along (the `y` lands on the moved line).
    try expectEdit(alloc, "a\nb", "Ax<a-down>y<esc>", "b\naxy");
    try expectEdit(alloc, "a\nb", "Ax<a-down><esc>u", "ax\nb");
}

// ─── Shift+Alt+Up / Shift+Alt+Down ───────────────────────────────────────

pub fn shiftAltCopiesTheCursorLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb", "<s-a-down>", "a\na\nb");
    try expectEdit(alloc, "a\nb", "j<s-a-up>", "a\nb\nb");
    // The unterminated last line still gets a line of its own.
    try expectEdit(alloc, "a\nb", "j<s-a-down>", "a\nb\nb");
    try expectEdit(alloc, "a\nb\n", "j<s-a-down>", "a\nb\nb\n");
    // A count is copies.
    try expectEdit(alloc, "a", "3<s-a-down>", "a\na\na\na");
}

pub fn shiftAltCopyLeavesTheCursorOnTheCopyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Down: the cursor follows the copy below, same column.
    var ed = try Editor.initFromText(alloc, "abc\nxy", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "l<s-a-down>");
    try expectText(alloc, ed.buf, "abc\nabc\nxy");
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);
    try testz.expectEqual(ed.cursor - ed.buf.lineStart(1), 1);
    // Up: the copy takes the original's place, so the cursor stays put
    // and a second press copies again above it.
    _ = try keys.feed(&ed, "<s-a-up><s-a-up>");
    try expectText(alloc, ed.buf, "abc\nabc\nabc\nabc\nxy");
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);
}

pub fn shiftAltCopiesTheSelectedBlockTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "Vj<s-a-down>", "a\nb\na\nb\nc");
    try expectEdit(alloc, "a\nb\nc", "jVj<s-a-up>", "a\nb\nc\nb\nc");

    // The selection moves onto the copy below and stays selected.
    var ed = try Editor.initFromText(alloc, "a\nb\nc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Vj<s-a-down>");
    try testz.expectEqual(ed.mode, .visual_line);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(ed.buf.lineAt(span.lo), 2);
    try testz.expectEqual(ed.buf.lineAt(span.hi - 1), 3);
}

pub fn shiftAltCopyIsOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "Vj<s-a-down><esc>u", "a\nb\nc");
    // In insert mode it is its own step, separate from the typing.
    try expectEdit(alloc, "a\nb", "Ax<s-a-down>y<esc>", "ax\naxy\nb");
    try expectEdit(alloc, "a\nb", "Ax<s-a-down><esc>u", "ax\nb");
}

// ─── Shift+motion selection ──────────────────────────────────────────────

pub fn shiftArrowInInsertTypesOverTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `[anchor, cursor)`, not vim's inclusive cell: two Shift+Rights
    // select two characters.
    try expectEdit(alloc, "hello world", "i<s-right><s-right>XY<esc>", "XYllo world");
    try expectEdit(alloc, "hello world", "A<c-s-left>there<esc>", "hello there");
    try expectEdit(alloc, "ab\ncd", "i<s-down><s-end>X<esc>", "X");
    // Backspace and Delete just remove it.
    try expectEdit(alloc, "hello world", "i<s-end><bs>x<esc>", "x");
    try expectEdit(alloc, "hello world", "i<s-right><del><esc>", "ello world");
    // One undo step for the replace and the typing.
    try expectEdit(alloc, "hello", "i<s-right>XY<esc>u", "hello");
}

pub fn shiftArrowSelectModeStateTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello world", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "ll");
    _ = try keys.feed(&ed, "i<s-right><s-right>");
    try testz.expectEqual(ed.mode, .select);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 2);
    try testz.expectEqual(span.hi, 4);

    // An unshifted Left lands on the selection's start, back in insert.
    _ = try keys.feed(&ed, "<left>");
    try testz.expectEqual(ed.mode, .insert);
    try testz.expectEqual(ed.cursor, 2);
    try testz.expectEqual(ed.selectionSpan(), null);

    // Right lands on its end.
    _ = try keys.feed(&ed, "<s-right><s-right><right>");
    try testz.expectEqual(ed.mode, .insert);
    try testz.expectEqual(ed.cursor, 4);

    // Shrinking it back to nothing drops it.
    _ = try keys.feed(&ed, "<s-right><s-left>");
    try testz.expectEqual(ed.mode, .insert);

    // Escape goes all the way to normal mode.
    _ = try keys.feed(&ed, "<s-right><esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.select_anchor, null);
}

pub fn shiftArrowInNormalIsVisualModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // vim's inclusive selection, and vim's operators on it.
    try expectEdit(alloc, "hello world", "<s-right><s-right>d", "lo world");
    var ed = try Editor.initFromText(alloc, "hello", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "<s-end>");
    try testz.expectEqual(ed.mode, .visual);
    // An unshifted arrow keeps extending, as in vim.
    _ = try keys.feed(&ed, "<home>");
    try testz.expectEqual(ed.mode, .visual);
}

pub fn selectModeTabIndentsTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Down to column 0 of `c` doesn't touch `c`, as in every editor.
    try expectEdit(alloc, "a\nb\nc", "i<s-down><s-down><tab><esc>", "    a\n    b\nc");
}

pub fn selectModeAltDownMovesTheSelectedLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb\nc", "i<s-right><a-down><esc>", "b\na\nc");
}

pub fn selectModePasteReplacesTheSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "hello world", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i<s-c-right>");
    try ed.putText("bye ", true);
    try expectText(alloc, ed.buf, "bye world");
    try testz.expectEqual(ed.mode, .insert);
    try testz.expectEqual(ed.cursor, 4);
}

// ─── Word delete ─────────────────────────────────────────────────────────

pub fn ctrlBackspaceDeletesTheWordBeforeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo bar", "A<c-bs><esc>", "foo ");
    try expectEdit(alloc, "foo bar", "A<c-bs><c-bs><esc>", "");
    // Stops at the line's start rather than eating the line above...
    try expectEdit(alloc, "a\n  b", "jA<c-bs><c-bs><esc>", "a\n");
    // ...and at it, joins the lines like Backspace.
    try expectEdit(alloc, "ab\ncd", "j0i<c-bs><esc>", "abcd");
}

pub fn ctrlDeleteDeletesTheWordAfterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "foo bar", "i<c-del><esc>", "bar");
    try expectEdit(alloc, "foo bar", "i<c-del><c-del><esc>", "");
    try expectEdit(alloc, "ab\ncd", "A<c-del><esc>", "abcd");
}

// ─── Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y ──────────────────────────────────────

pub fn ctrlZUndoesInNormalModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\nb", "Ax<esc><c-z>", "a\nb");
    try expectEdit(alloc, "a\nb", "Ax<esc><c-z><c-s-z>", "ax\nb");
    try expectEdit(alloc, "a\nb", "Ax<esc><c-z><c-y>", "ax\nb");
}

pub fn ctrlZInInsertModeStaysInInsertTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "ab", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Axyz<c-z>");
    try expectText(alloc, ed.buf, "ab");
    try testz.expectEqual(ed.mode, .insert);
    // The caret goes where the undone step started, the same as `u`.
    try testz.expectEqual(ed.cursor, 0);
    _ = try keys.feed(&ed, "Q<esc>");
    try expectText(alloc, ed.buf, "Qab");

    // Redo puts it back, still in insert mode.
    _ = try keys.feed(&ed, "A<c-z><c-y>");
    try expectText(alloc, ed.buf, "Qab");
    try testz.expectEqual(ed.mode, .insert);
}

pub fn ctrlZDropsASelectionFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "Ax<esc>V<c-z>");
    try expectText(alloc, ed.buf, "a\nb");
    try testz.expectEqual(ed.mode, .normal);
}

// ─── Ctrl+/ ──────────────────────────────────────────────────────────────

/// `expectEdit` over a buffer that comments with `marker`.
fn expectCommentEdit(alloc: std.mem.Allocator, marker: ?[]const u8, text: []const u8, script: []const u8, expected: []const u8) !void {
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    ed.line_comment = marker;
    _ = try keys.feed(&ed, script);
    try expectText(alloc, ed.buf, expected);
}

pub fn ctrlSlashCommentsTheCursorLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectCommentEdit(alloc, "//", "a\nb", "<c-slash>", "// a\nb");
    try expectCommentEdit(alloc, "//", "// a\nb", "<c-slash>", "a\nb");
    // No space after the marker is fine to take off too.
    try expectCommentEdit(alloc, "#", "#a", "<c-slash>", "a");
    // At its indent, not column 0.
    try expectCommentEdit(alloc, "//", "    x = 1;", "<c-slash>", "    // x = 1;");
    // An empty line gets one to type after.
    try expectCommentEdit(alloc, "--", "", "<c-slash>", "-- ");
    // It is one undo step.
    try expectCommentEdit(alloc, "//", "a", "<c-slash>u", "a");
}

pub fn ctrlSlashTogglesTheSelectedBlockTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Lined up at the smallest indent, blank lines left alone.
    try expectCommentEdit(alloc, "//", "  a\n    b\n\n  c", "Vjjj<c-slash>", "  // a\n  //   b\n\n  // c");
    try expectCommentEdit(alloc, "//", "  // a\n  //   b\n\n  // c", "Vjjj<c-slash>", "  a\n    b\n\n  c");
    // Partly commented: comment the lot.
    try expectCommentEdit(alloc, "//", "// a\nb", "Vj<c-slash>", "// // a\n// b");
    // Selections from insert mode work the same.
    try expectCommentEdit(alloc, "#", "a\nb", "i<s-down><s-right><c-slash><esc>", "# a\n# b");
}

pub fn ctrlSlashKeepsTheCursorOnItsCharacterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    ed.line_comment = "//";
    _ = try keys.feed(&ed, "ll<c-slash>");
    try testz.expectEqual(ed.buf.byteAt(ed.cursor), 'c');
    _ = try keys.feed(&ed, "<c-slash>");
    try testz.expectEqual(ed.buf.byteAt(ed.cursor), 'c');
}

pub fn ctrlSlashWithoutAMarkerSaysSoTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "<c-slash>");
    try expectText(alloc, ed.buf, "a");
    try testz.expectTrue(std.mem.indexOf(u8, ed.status.items, "No line comment") != null);
}

pub fn lineCommentForFollowsTheLanguageTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    try testz.expectEqualStr(syntax.lineCommentFor(&syntax.default_langs, "a/b.zig").?, "//");
    try testz.expectEqualStr(syntax.lineCommentFor(&syntax.default_langs, "x.PY").?, "#");
    try testz.expectEqual(syntax.lineCommentFor(&syntax.default_langs, "x.json"), null);
    try testz.expectEqual(syntax.lineCommentFor(&syntax.default_langs, "README"), null);

    // A config entry that only re-claims extensions keeps the built-in
    // marker for its language; one that names a marker wins.
    const langs = [_]syntax.LangDef{
        .{ .name = "c", .extensions = &.{".ino"} },
        .{ .name = "lua", .extensions = &.{".luau"}, .line_comment = "--!" },
    } ++ syntax.default_langs;
    try testz.expectEqualStr(syntax.lineCommentFor(&langs, "s.ino").?, "//");
    try testz.expectEqualStr(syntax.lineCommentFor(&langs, "s.lua").?, "--!");
}

// ─── Key bindings ────────────────────────────────────────────────────────

const actions = zoe.actions;

pub fn keymapsLookInTheModeTableFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    // Ctrl+Left moves focus everywhere but insert mode, where it is a
    // word-part jump.
    try testz.expectEqual(km.lookup(.normal, .left, .{ .ctrl = true }).?, .focusLeft);
    try testz.expectEqual(km.lookup(.insert, .left, .{ .ctrl = true }).?, .subwordLeft);
    try testz.expectEqual(km.lookup(.global, .s, .{ .ctrl = true }).?, .save);
    // Modifiers match exactly.
    try testz.expectEqual(km.lookup(.normal, .s, .{ .ctrl = true, .alt = true }), null);
    try testz.expectEqual(km.lookup(.normal, .s, .{ .ctrl = true, .shift = true }).?, .saveAs);
    try testz.expectEqual(km.lookup(.insert, .o, .{ .ctrl = true, .alt = true }).?, .openFile);
    // Every default chord parses, and the UI/editor split is what
    // `isUi` says.
    try testz.expectTrue(actions.Action.save.isUi());
    try testz.expectTrue(actions.Action.complete.isUi());
    try testz.expectFalse(actions.Action.left.isUi());
    try testz.expectFalse(actions.Action.none.isUi());
}

/// Ctrl+arrows (and their Shift and Backspace / Delete forms) go by word
/// part; whole words are on Alt.
pub fn keymapsWordPartsOnCtrlWholeWordsOnAltTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.insert, .right, .{ .ctrl = true }).?, .subwordRight);
    try testz.expectEqual(km.lookup(.insert, .backspace, .{ .ctrl = true }).?, .deleteSubwordBack);
    try testz.expectEqual(km.lookup(.insert, .delete, .{ .ctrl = true }).?, .deleteSubwordForward);
    try testz.expectEqual(km.lookup(.normal, .left, .{ .ctrl = true, .shift = true }).?, .selectSubwordLeft);
    try testz.expectEqual(km.lookup(.normal, .left, .{ .alt = true }).?, .wordLeft);
    try testz.expectEqual(km.lookup(.insert, .right, .{ .alt = true }).?, .wordRight);
    try testz.expectEqual(km.lookup(.insert, .left, .{ .alt = true, .shift = true }).?, .selectWordLeft);
}

/// Shift+Enter is the jump in every mode, insert's included, and Alt+Z
/// is VS Code's word wrap.
pub fn keymapsJumpAndWordWrapChordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .enter, .{ .shift = true }).?, .jump);
    try testz.expectEqual(km.lookup(.insert, .enter, .{ .shift = true }).?, .jump);
    try testz.expectEqual(km.lookup(.visual, .enter, .{ .shift = true }).?, .jump);
    try testz.expectEqual(km.lookup(.normal, .z, .{ .alt = true }).?, .toggleWordWrap);
    try testz.expectTrue(actions.Action.jump.isUi());
    try testz.expectTrue(actions.Action.jump.inPalette());
    try testz.expectTrue(actions.Action.toggleWordWrap.inPalette());
    try testz.expectFalse(actions.Action.toggleWordWrap.isUi());
    try testz.expectFalse(actions.Action.subwordLeft.inPalette());
}

/// VS Code's clipboard, select-all and go-to-line chords, in every mode.
pub fn keymapsVsCodeClipboardChordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    const ctrl: zoe.editor.Mods = .{ .ctrl = true };
    for ([_]actions.Scope{ .normal, .visual, .insert, .global }) |scope| {
        try testz.expectEqual(km.lookup(scope, .c, ctrl).?, .copy);
        try testz.expectEqual(km.lookup(scope, .x, ctrl).?, .cut);
        try testz.expectEqual(km.lookup(scope, .v, ctrl).?, .paste);
        try testz.expectEqual(km.lookup(scope, .a, ctrl).?, .selectAll);
        try testz.expectEqual(km.lookup(scope, .g, ctrl).?, .gotoLine);
    }
    // The shifted cut stays.
    try testz.expectEqual(km.lookup(.normal, .x, .{ .ctrl = true, .shift = true }).?, .cut);
    try testz.expectTrue(actions.Action.copy.isUi());
    try testz.expectFalse(actions.Action.selectAll.isUi());
    try testz.expectFalse(actions.Action.gotoLine.isUi());
    try testz.expectEqualStr(actions.Action.gotoLine.paletteLabel().?, "Go to Line");
    try testz.expectEqualStr(actions.Action.copy.paletteLabel().?, "Copy to Clipboard");
}

/// The palette lists the start and end of the file and the LSP's `gd` /
/// `K`, under names someone who doesn't know the keys would look for.
pub fn paletteListsFileEndsAndLspLookupsTest(_: std.Io, _: std.mem.Allocator) !void {
    const A = actions.Action;
    for ([_]A{ .fileStart, .fileEnd, .gotoDefinition, .showHover }) |a| {
        try testz.expectTrue(a.inPalette());
        try testz.expectTrue(a.paletteLabel() != null);
    }
    try testz.expectEqualStr(A.fileStart.paletteLabel().?, "Go to Start of File");
    try testz.expectTrue(A.gotoDefinition.isUi());
    try testz.expectTrue(A.showHover.isUi());
    try testz.expectFalse(A.fileEnd.isUi());
}

// ─── `:` commands in the palette (excommands.zig) ───────────────────────

const excommands = zoe.excommands;

pub fn excommandsThatRunAreAllEditorCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Picked from the palette, each of these runs as typed: none may be
    // a name `runCommand` doesn't know.
    for (excommands.commands) |c| {
        if (c.prefill != null) continue;
        var ed = try Editor.initFromText(alloc, "x", null);
        defer ed.deinit();
        _ = try ed.runCommandLine(c.name);
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E492:"));
        try testz.expectEqual(ed.mode, .normal);
    }
}

pub fn excommandsMergedWithAnActionAreInThePaletteTest(_: std.Io, _: std.mem.Allocator) !void {
    // A merged row is the action's, so the action has to be listed.
    for (excommands.commands) |c| {
        if (c.action) |a| try testz.expectTrue(a.inPalette());
    }
    try testz.expectEqualStr(excommands.forAction(.closeTab).?, "bd");
    try testz.expectEqualStr(excommands.forAction(.save).?, "w");
    try testz.expectTrue(excommands.forAction(.toggleTree) == null);
}

pub fn excommandsSetRowsNameRealOptionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Each `:set` row's prefill, finished with a value its option takes,
    // runs without vim's unknown-option or bad-value errors.
    var n: usize = 0;
    for (excommands.commands) |c| {
        const pre = c.prefill orelse continue;
        if (!std.mem.startsWith(u8, pre, "set ") or !std.mem.endsWith(u8, pre, "=")) continue;
        n += 1;
        const value = if (std.mem.endsWith(u8, pre, "lineno="))
            "relative"
        else if (std.mem.endsWith(u8, pre, "tabwidth="))
            "4"
        else if (std.mem.endsWith(u8, pre, "ff="))
            "crlf"
        else
            "on";
        const line = try std.fmt.allocPrint(alloc, "{s}{s}", .{ pre, value });
        defer alloc.free(line);
        var ed = try Editor.initFromText(alloc, "x", null);
        defer ed.deinit();
        _ = try ed.runCommandLine(line);
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E518:"));
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E474:"));
    }
    try testz.expectEqual(n, 10);
}

pub fn openCommandLineLeavesInsertModeWithTheTextUpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A");
    try testz.expectEqual(ed.mode, .insert);
    try ed.openCommandLine("addfolder ");
    try testz.expectEqual(ed.mode, .command);
    try testz.expectEqualStr(ed.cmdline.text(), "addfolder ");
    // The rest typed and run is the command as if typed whole.
    switch (try keys.feed(&ed, "/tmp<cr>")) {
        .add_folder => |dir| try testz.expectEqualStr(dir.?, "/tmp"),
        else => try testz.fail(),
    }
}

/// Ctrl+B is VS Code's sidebar chord, and Ctrl+N stays for when gmux has
/// Ctrl+B as its prefix.
pub fn sidebarToggleHasBothChordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .b, .{ .ctrl = true }).?, .toggleTree);
    try testz.expectEqual(km.lookup(.normal, .n, .{ .ctrl = true }).?, .toggleTree);
    try testz.expectEqual(km.lookup(.global, .b, .{ .ctrl = true }).?, .toggleTree);
}

/// Ctrl+W is the window prefix, so closing a tab is Ctrl+F4; both it and
/// Ctrl+Shift+N's scratch tab are window-level, so they work from the
/// tree and from insert mode alike.
pub fn tabChordsCloseAndOpenTabsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .F4, .{ .ctrl = true }).?, .closeTab);
    try testz.expectEqual(km.lookup(.insert, .F4, .{ .ctrl = true }).?, .closeTab);
    try testz.expectEqual(km.lookup(.normal, .n, .{ .ctrl = true, .shift = true }).?, .newBuffer);
    try testz.expectEqual(km.lookup(.insert, .n, .{ .ctrl = true, .shift = true }).?, .newBuffer);
    try testz.expectTrue(actions.Action.closeTab.isUi());
    try testz.expectTrue(actions.Action.newBuffer.isUi());
    try testz.expectTrue(actions.Action.closeTab.inPalette());
    try testz.expectTrue(actions.Action.newBuffer.inPalette());
}

/// A bulk close never takes the shown tab, so it can't empty a group.
pub fn tabCloseSetSkipsTheShownTabTest(_: std.Io, _: std.mem.Allocator) !void {
    const L = tabs.CloseSet.left;
    const R = tabs.CloseSet.right;
    const O = tabs.CloseSet.others;
    try testz.expectTrue(L.takes(2, 0) and L.takes(2, 1));
    try testz.expectFalse(L.takes(2, 2) or L.takes(2, 3));
    try testz.expectTrue(R.takes(2, 3));
    try testz.expectFalse(R.takes(2, 2) or R.takes(2, 1));
    try testz.expectTrue(O.takes(2, 0) and O.takes(2, 3));
    try testz.expectFalse(O.takes(2, 2));
}

/// `:tabcloseleft`, `:tabcloseright` and `:tabonly` (vim's `:tabo`), each
/// with a forcing `!`, reach the UI as one outcome; dirtiness is the
/// UI's to check, since only it sees the other tabs.
pub fn tabCloseCommandsParseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    const cases = [_]struct { cmd: []const u8, which: tabs.CloseSet, force: bool }{
        .{ .cmd = "tabcloseleft", .which = .left, .force = false },
        .{ .cmd = "tabcloseright!", .which = .right, .force = true },
        .{ .cmd = "tabonly", .which = .others, .force = false },
        .{ .cmd = "tabo!", .which = .others, .force = true },
    };
    for (cases) |c| switch (try ed.runCommandLine(c.cmd)) {
        .tabs_close => |tc| {
            try testz.expectEqual(tc.which, c.which);
            try testz.expectEqual(tc.force, c.force);
        },
        else => try testz.fail(),
    };
    try testz.expectTrue(zoe.editor.tabCloseCommand("tabclose") == null);
    try testz.expectEqualStr(excommands.forAction(.closeOtherTabs).?, "tabonly");
    try testz.expectEqualStr(excommands.forAction(.closeTabsLeft).?, "tabcloseleft");
    try testz.expectTrue(actions.Action.closeTabsRight.isUi());
    try testz.expectTrue(actions.Action.closeOtherTabs.inPalette());
}

pub fn keysConfigRebindsAndUnbindsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { keys = {
        \\  global = { ["ctrl+h"] = false, ["alt+h"] = "toggleHidden" },
        \\  insert = { ["ctrl+d"] = "deleteWordForward", ["ctrl+left"] = false },
        \\  normal = { ["ctrl+q"] = "noSuchAction", ["ctrl+bogus+x"] = "save" },
        \\  nope = { ["ctrl+s"] = "save" },
        \\} }
    );
    defer cfg.deinit();
    // The two bad entries and the unknown table are dropped.
    try testz.expectEqual(cfg.keys.len, 4);

    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try km.apply(alloc, cfg.keys);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .ctrl = true }).?, .none);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .alt = true }).?, .toggleHidden);
    // `false` in a mode table hides the global binding there.
    try testz.expectEqual(km.lookup(.insert, .left, .{ .ctrl = true }).?, .none);
    try testz.expectEqual(km.lookup(.normal, .left, .{ .ctrl = true }).?, .focusLeft);

    // And the editor runs what the table says.
    var ed = try Editor.initFromText(alloc, "foo bar", null);
    defer ed.deinit();
    ed.keymaps = &km;
    _ = try keys.feed(&ed, "i<c-d><esc>");
    try expectText(alloc, ed.buf, "bar");
}

pub fn languagesConfigTakesACommentMarkerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { languages = {
        \\  { name = "bash", extensions = { ".envrc" }, comment = ";;" },
        \\} }
    );
    defer cfg.deinit();
    try testz.expectEqualStr(syntax.lineCommentFor(cfg.langs, "site.envrc").?, ";;");
}

pub fn languagesConfigTakesFilenameGlobsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { languages = {
        \\  { name = "bash", filenames = { "*.conf", "**/etc/profile.d/*" } },
        \\  { name = "toml", extensions = { ".lock" }, filenames = { "Pipfile" } },
        \\} }
    );
    defer cfg.deinit();
    // A filenames-only entry is kept, and a glob is matched on the
    // basename -- or the whole path once it holds a `/`.
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "/etc/pacman.conf").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "/etc/profile.d/locale").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "proj/Pipfile").?, "toml");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "Cargo.lock").?, "toml");
    try testz.expectEqual(syntax.languageFor(cfg.langs, "locale"), null);
    // The built-ins are still behind them, with their comment markers.
    try testz.expectEqualStr(syntax.lineCommentFor(cfg.langs, "x.conf").?, "#");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "a.zig").?, "zig");
}

pub fn languageForPrefersFilenamesOverExtensionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    // Built-in dotfiles with no extension to go by.
    try testz.expectEqualStr(syntax.languageFor(&syntax.default_langs, "/home/u/.bashrc").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(&syntax.default_langs, "pkg/PKGBUILD").?, "bash");
    try testz.expectEqual(syntax.languageFor(&syntax.default_langs, "README"), null);

    // A glob anywhere in the list beats an extension earlier in it.
    const langs = [_]syntax.LangDef{
        .{ .name = "json", .extensions = &.{".tmpl"} },
        .{ .name = "bash", .extensions = &.{}, .filenames = &.{"*.sh.tmpl"} },
    } ++ syntax.default_langs;
    try testz.expectEqualStr(syntax.languageFor(&langs, "run.sh.tmpl").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(&langs, "data.tmpl").?, "json");
}

pub fn languageNamesListsEachOnceInOrderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const langs = [_]syntax.LangDef{
        .{ .name = "nginx", .extensions = &.{".nginx"} },
        .{ .name = "c", .extensions = &.{".ino"} },
    } ++ syntax.default_langs;
    const names = try syntax.languageNames(alloc, &langs);
    defer alloc.free(names);
    try testz.expectEqualStr(names[0], "nginx");
    try testz.expectEqualStr(names[1], "c");
    // The built-in `c` is not listed a second time.
    try testz.expectEqual(names.len, syntax.default_langs.len + 1);
    try testz.expectEqualStr(names[2], "zig");
}

// ─── Hand-set syntax: the commands and the memo ──────────────────────────

pub fn commandLineSyntaxCommandsReturnOutcomesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":syntax<cr>")) {
        .syntax_picker => {},
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":syntax bash<cr>")) {
        .set_syntax => |l| try testz.expectEqualStr(l.?, "bash"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":setsyntax<cr>")) {
        .set_syntax => |l| try testz.expectTrue(l == null),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":set syntax = lua<cr>")) {
        .set_syntax => |l| try testz.expectEqualStr(l.?, "lua"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":set ft=<cr>")) {
        .set_syntax => |l| try testz.expectTrue(l == null),
        else => try testz.fail(),
    }
    // Every other option is still the editor's own.
    switch (try keys.feed(&ed, ":set tabwidth=2<cr>")) {
        .none => try testz.expectEqual(ed.tab_width, 2),
        else => try testz.fail(),
    }
}

const syntaxmemo = zoe.syntaxmemo;

pub fn syntaxMemoRoundTripsAndKeepsTheLatestTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try syntaxmemo.Memo.parse(alloc, "bash\t/etc/a.conf\n" ++
        "no tab here\n" ++
        "\t/empty/lang\n" ++
        "lua\t/x/with\ttab\n" ++
        "toml\t/etc/a.conf\n");
    defer m.deinit();
    // The later line for a path wins; malformed lines are skipped; a tab
    // in the path is kept.
    try testz.expectEqual(m.entries.items.len, 2);
    try testz.expectEqualStr(m.get("/etc/a.conf").?, "toml");
    try testz.expectEqualStr(m.get("/x/with\ttab").?, "lua");

    // A newer pick moves to the end; null forgets.
    try m.set("/x/with\ttab", "bash");
    try m.set("/etc/a.conf", null);
    try m.set("/no\nnewline", "bash");
    try testz.expectTrue(m.get("/etc/a.conf") == null);
    try testz.expectTrue(m.get("/no\nnewline") == null);

    const out = try m.serialize(alloc);
    defer alloc.free(out);
    try testz.expectEqualStr(out, "bash\t/x/with\ttab\n");
}

pub fn syntaxMemoDropsTheOldestPastTheCapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = syntaxmemo.Memo.init(alloc);
    defer m.deinit();
    var buf: [32]u8 = undefined;
    for (0..syntaxmemo.max_entries + 2) |i| {
        try m.set(try std.fmt.bufPrint(&buf, "/f{d}", .{i}), "bash");
    }
    try testz.expectEqual(m.entries.items.len, syntaxmemo.max_entries);
    try testz.expectTrue(m.get("/f0") == null);
    try testz.expectTrue(m.get("/f1") == null);
    try testz.expectTrue(m.get("/f2") != null);
}

// ─── Alt+P: the focused group's files, most recent first ─────────────────

pub fn groupFilesListMostRecentFirstAndShownLastTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Only `last_shown` is read, so the rest of each tab can stay unset.
    var slots: [4]zoe.ui.Slot = undefined;
    var g: zoe.ui.Group = .{
        .id = 1,
        .tabs_layer = @enumFromInt(1),
        .buffer_layer = @enumFromInt(2),
        .col_split = @enumFromInt(3),
    };
    defer g.buffers.deinit(alloc);
    const shown_at = [_]u64{ 5, 0, 9, 7 };
    for (&slots, shown_at) |*s, t| {
        s.last_shown = t;
        try g.buffers.append(alloc, s);
    }
    g.active = 2;

    const order = try zoe.pickglue.groupFilesOrder(alloc, &g);
    defer alloc.free(order);
    // 7, 5, then the never-shown one, then the shown tab last.
    try testz.expectEqual(order.len, 4);
    try testz.expectTrue(order[0] == &slots[3]);
    try testz.expectTrue(order[1] == &slots[0]);
    try testz.expectTrue(order[2] == &slots[1]);
    try testz.expectTrue(order[3] == &slots[2]);
}

pub fn altPOpensTheGroupFilesByDefaultTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .p, .{ .alt = true }).?, .findInGroup);
    try testz.expectEqual(km.lookup(.insert, .p, .{ .alt = true }).?, .findInGroup);
}

// ─── LSP: position encoding ──────────────────────────────────────────────
//
// The trap this whole group exists for: LSP counts UTF-16 code units by
// default, zls negotiates UTF-8, and basedpyright does not. A conversion bug
// here is invisible in ASCII and silently off-by-N on the first line with a
// non-ASCII character in it.

pub fn lspUtf8PositionsAreByteOffsetsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    const line = "let x = \"日本\";";
    // Under `utf-8` a character *is* a byte, so nothing moves.
    try testz.expectEqual(lsp.byteToCharacter(line, 4, .utf8), 4);
    try testz.expectEqual(lsp.characterToByte(line, 4, .utf8), 4);
    // Past the end clamps rather than running off it.
    try testz.expectEqual(lsp.characterToByte(line, 9999, .utf8), line.len);
    try testz.expectEqual(lsp.byteToCharacter(line, 9999, .utf8), line.len);
}

pub fn lspUtf16PositionsCountCodeUnitsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    // `日` and `本` are 3 UTF-8 bytes each but one UTF-16 unit each.
    const line = "a日本b";
    try testz.expectEqual(lsp.byteToCharacter(line, 0, .utf16), 0);
    try testz.expectEqual(lsp.byteToCharacter(line, 1, .utf16), 1); // after "a"
    try testz.expectEqual(lsp.byteToCharacter(line, 4, .utf16), 2); // after "日"
    try testz.expectEqual(lsp.byteToCharacter(line, 7, .utf16), 3); // after "本"
    try testz.expectEqual(lsp.byteToCharacter(line, 8, .utf16), 4); // after "b"

    try testz.expectEqual(lsp.characterToByte(line, 1, .utf16), 1);
    try testz.expectEqual(lsp.characterToByte(line, 2, .utf16), 4);
    try testz.expectEqual(lsp.characterToByte(line, 3, .utf16), 7);
    try testz.expectEqual(lsp.characterToByte(line, 4, .utf16), 8);

    // An astral-plane codepoint is a surrogate *pair*: two units for four
    // bytes. This is the case that makes utf-16 more than a rename.
    const emoji = "x🎉y";
    try testz.expectEqual(lsp.byteToCharacter(emoji, 5, .utf16), 3); // after the emoji
    try testz.expectEqual(lsp.characterToByte(emoji, 3, .utf16), 5);
    // A character landing between the surrogate halves can't split the
    // codepoint -- it rounds down to its start.
    try testz.expectEqual(lsp.characterToByte(emoji, 2, .utf16), 1);
}

pub fn lspPositionRoundTripsAcrossAnAwkwardLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    const line = "// é日🎉 tail";
    // Every byte offset that starts a codepoint must survive the round trip
    // in both encodings; the ones inside a codepoint have no character of
    // their own and are not round-tripped.
    var i: usize = 0;
    while (i <= line.len) : (i += 1) {
        if (i < line.len and std.unicode.utf8ByteSequenceLength(line[i]) catch 0 == 0) continue;
        inline for (.{ lsp.PositionEncoding.utf8, lsp.PositionEncoding.utf16 }) |enc| {
            const ch = lsp.byteToCharacter(line, i, enc);
            try testz.expectEqual(lsp.characterToByte(line, ch, enc), i);
        }
    }
}

// ─── LSP: URIs ───────────────────────────────────────────────────────────

pub fn lspUriRoundTripTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const cases = [_][]const u8{
        "/home/j/code/main.zig",
        "/tmp/a dir/with space.py",
        "/srv/日本/読む.md",
        "/x/100%.txt",
        "/x/hash#and?query.zig",
    };
    for (cases) |path| {
        const uri = try lsp.pathToUri(alloc, path);
        defer alloc.free(uri);
        try testz.expectTrue(std.mem.startsWith(u8, uri, "file:///"));
        // Path separators stay readable; nothing else questionable does.
        const back = (try lsp.uriToPath(alloc, uri)).?;
        defer alloc.free(back);
        try testz.expectEqualStr(path, back);
    }

    // A space really is encoded, not passed through.
    const spaced = try lsp.pathToUri(alloc, "/a b");
    defer alloc.free(spaced);
    try testz.expectEqualStr("file:///a%20b", spaced);

    // Lowercase hex from another client decodes too.
    const lower = (try lsp.uriToPath(alloc, "file:///a%2fb")).?;
    defer alloc.free(lower);
    try testz.expectEqualStr("/a/b", lower);

    // `localhost` is this machine; any other scheme is not a file we can
    // open, and says so rather than guessing.
    const local = (try lsp.uriToPath(alloc, "file://localhost/etc/hosts")).?;
    defer alloc.free(local);
    try testz.expectEqualStr("/etc/hosts", local);
    try testz.expectEqual(try lsp.uriToPath(alloc, "untitled:Untitled-1"), null);
}

pub fn lspLanguageIdMapsOnlyWhereItMustTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    // The grammar names double as LSP languageIds for everything that
    // matters...
    try testz.expectEqualStr("zig", lsp.languageId("zig"));
    try testz.expectEqualStr("python", lsp.languageId("python"));
    // ...except the handful where LSP spells it differently.
    try testz.expectEqualStr("shellscript", lsp.languageId("bash"));
}

// ─── Diagnostics store ───────────────────────────────────────────────────

/// Builds one owned `lsp.Diagnostic` the way `lsp.Pool` would, so a test can
/// hand it to `Store.publish` (which takes ownership).
fn makeDiag(
    alloc: std.mem.Allocator,
    line: u32,
    from: u32,
    to: u32,
    severity: lsp.Severity,
    message: []const u8,
    source: []const u8,
) !lsp.Diagnostic {
    return .{
        .range = .{
            .start = .{ .line = line, .character = from },
            .end = .{ .line = line, .character = to },
        },
        .severity = severity,
        .message = try alloc.dupe(u8, message),
        .source = try alloc.dupe(u8, source),
        .code = null,
    };
}

/// `Store.publish` copies, so the test's own diagnostics are freed here
/// afterwards -- exactly what `lsp.Event.deinit` does in the real path.
fn publishOne(store: *diag.Store, alloc: std.mem.Allocator, server: []const u8, items: []const lsp.Diagnostic) !void {
    defer for (items) |*d| d.deinit(alloc);
    try store.publish("/p/main.py", server, items);
}

pub fn diagStoreReplacesPerServerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var store = diag.Store.init(alloc);
    defer store.deinit();

    // Two servers on one Python file -- the setup the whole store is shaped
    // for (basedpyright for types, ruff for lint).
    try publishOne(&store, alloc, "basedpyright", &.{
        try makeDiag(alloc, 3, 4, 8, .err, "is not defined", "basedpyright"),
    });
    try publishOne(&store, alloc, "ruff", &.{
        try makeDiag(alloc, 3, 0, 1, .warning, "unused import", "ruff"),
    });
    try testz.expectEqual(store.counts("/p/main.py").errors, 1);
    try testz.expectEqual(store.counts("/p/main.py").warnings, 1);

    // One server republishing a clean file must not take the other's
    // findings with it.
    try publishOne(&store, alloc, "ruff", &.{});
    try testz.expectEqual(store.counts("/p/main.py").errors, 1);
    try testz.expectEqual(store.counts("/p/main.py").warnings, 0);

    // A crashed server's marks go away entirely -- nothing will refresh them.
    store.clearServer("basedpyright");
    try testz.expectEqual(store.counts("/p/main.py").errors, 0);
    try testz.expectEqual(store.worstOnLine("/p/main.py", 3), null);
}

pub fn diagStoreQueriesByLineAndSeverityTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var store = diag.Store.init(alloc);
    defer store.deinit();

    try publishOne(&store, alloc, "basedpyright", &.{
        try makeDiag(alloc, 10, 5, 9, .warning, "shadows a builtin", "basedpyright"),
        try makeDiag(alloc, 10, 2, 4, .err, "bad type", "basedpyright"),
        try makeDiag(alloc, 2, 0, 3, .hint, "could be simpler", "basedpyright"),
    });

    // The sign column takes the worst on the row, whatever order they were
    // published in.
    try testz.expectEqual(store.worstOnLine("/p/main.py", 10), .err);
    try testz.expectEqual(store.worstOnLine("/p/main.py", 2), .hint);
    try testz.expectEqual(store.worstOnLine("/p/main.py", 11), null);

    // The row painter gets them sorted, worst first within a line.
    var row: std.ArrayList(diag.Entry) = .empty;
    defer row.deinit(alloc);
    try store.onLine("/p/main.py", 10, &row, alloc);
    try testz.expectEqual(row.items.len, 2);
    try testz.expectEqual(row.items[0].range.start.character, 2);

    // The cursor inside a range gets that range's message...
    const inside = store.atCursor("/p/main.py", 10, 6).?;
    try testz.expectEqualStr("shadows a builtin", inside.message);
    // ...and a cursor on the line but inside nothing still gets the worst
    // one on it, because a zero-width range nobody can stand inside is the
    // common case and a message nobody can see is no message.
    const fallback = store.atCursor("/p/main.py", 10, 40).?;
    try testz.expectEqualStr("bad type", fallback.message);
    try testz.expectEqual(store.atCursor("/p/main.py", 11, 0), null);
}

pub fn diagStoreStepsAndWrapsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var store = diag.Store.init(alloc);
    defer store.deinit();

    try publishOne(&store, alloc, "ruff", &.{
        try makeDiag(alloc, 1, 0, 1, .warning, "first", "ruff"),
        try makeDiag(alloc, 5, 2, 3, .warning, "middle", "ruff"),
        try makeDiag(alloc, 9, 0, 1, .warning, "last", "ruff"),
    });

    try testz.expectEqualStr("middle", store.step("/p/main.py", 1, 0, .next).?.message);
    try testz.expectEqualStr("first", store.step("/p/main.py", 5, 2, .prev).?.message);
    // Off the end either way is null: wrapping is the caller's decision, so
    // `]d` can wrap while a plain search doesn't.
    try testz.expectEqual(store.step("/p/main.py", 9, 0, .next), null);
    try testz.expectEqual(store.step("/p/main.py", 1, 0, .prev), null);
    try testz.expectEqualStr("first", store.first("/p/main.py").?.message);
    try testz.expectEqualStr("last", store.last("/p/main.py").?.message);
}

// ─── config.lsp ──────────────────────────────────────────────────────────

/// Parses `src` as a `zoe.conf.lua` and hands back the config. The caller
/// deinits it.
fn parseConf(alloc: std.mem.Allocator, src: [:0]const u8) !langconf.Config {
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    return langconf.parseSource(alloc, src, &env, langconf.defaults(alloc));
}

fn findServer(cfg: *const langconf.Config, name: []const u8) ?lsp.ServerConfig {
    for (cfg.lsp_servers) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

pub fn lspConfigDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc, "config = {}");
    defer cfg.deinit();

    // With nothing said about LSP, the three built-ins stand.
    try testz.expectTrue(cfg.lsp_enabled);
    try testz.expectEqual(cfg.lsp_servers.len, 3);
    try testz.expectEqualStr("zls", findServer(&cfg, "zls").?.cmd[0]);
    try testz.expectEqualStr("basedpyright-langserver", findServer(&cfg, "basedpyright").?.cmd[0]);
    try testz.expectEqualStr("ruff", findServer(&cfg, "ruff").?.cmd[0]);
    try testz.expectEqualStr("python", findServer(&cfg, "ruff").?.languages[0]);
}

pub fn lspConfigMergesByNameTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = {
        \\  lsp = {
        \\    servers = {
        \\      { name = "zls", cmd = { "/opt/zls/zls" } },
        \\      { name = "ruff", enabled = false },
        \\      { name = "ty", languages = { "python" }, cmd = { "ty", "server" } },
        \\    },
        \\  },
        \\}
    );
    defer cfg.deinit();

    // Overriding one server must not drop the ones the config never
    // mentioned -- the whole point of merging by name.
    try testz.expectEqual(cfg.lsp_servers.len, 4);
    const zls = findServer(&cfg, "zls").?;
    try testz.expectEqualStr("/opt/zls/zls", zls.cmd[0]);
    // ...and an override touches only the fields it named.
    try testz.expectEqualStr("zig", zls.languages[0]);
    try testz.expectTrue(zls.enabled);

    try testz.expectFalse(findServer(&cfg, "ruff").?.enabled);
    try testz.expectEqualStr("basedpyright-langserver", findServer(&cfg, "basedpyright").?.cmd[0]);
    const ty = findServer(&cfg, "ty").?;
    try testz.expectEqualStr("server", ty.cmd[1]);
    try testz.expectEqualStr("python", ty.languages[0]);
}

pub fn lspConfigRejectsUnusableNewEntriesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = {
        \\  lsp = {
        \\    enabled = false,
        \\    servers = {
        \\      { name = "nocmd", languages = { "zig" } },
        \\      { name = "nolangs", cmd = { "thing" } },
        \\      { cmd = { "nameless" }, languages = { "zig" } },
        \\    },
        \\  },
        \\}
    );
    defer cfg.deinit();

    try testz.expectFalse(cfg.lsp_enabled);
    // A new entry with nothing to run, nothing to run it for, or no name to
    // be known by would start and then do nothing; only the built-ins are
    // left.
    try testz.expectEqual(cfg.lsp_servers.len, 3);
    try testz.expectEqual(findServer(&cfg, "nocmd"), null);
    try testz.expectEqual(findServer(&cfg, "nolangs"), null);
}

pub fn lspConfigPassesSettingsThroughAsJsonTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = {
        \\  lsp = {
        \\    servers = {
        \\      {
        \\        name = "basedpyright",
        \\        settings = {
        \\          python = { analysis = { typeCheckingMode = "standard", extraPaths = { "a", "b" } } },
        \\          depth = 3,
        \\          quiet = true,
        \\        },
        \\      },
        \\    },
        \\  },
        \\}
    );
    defer cfg.deinit();

    // Transcribed, not modelled: every server's settings schema is its own
    // and changes faster than zoe would track one.
    const json = findServer(&cfg, "basedpyright").?.settings_json.?;
    try testz.expectTrue(std.mem.indexOf(u8, json, "\"typeCheckingMode\":\"standard\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, json, "\"extraPaths\":[\"a\",\"b\"]") != null);
    // An integral Lua number must not arrive as "3e0" -- a count or a port
    // written that way is rejected by the server, not merely ugly.
    try testz.expectTrue(std.mem.indexOf(u8, json, "\"depth\":3") != null);
    try testz.expectTrue(std.mem.indexOf(u8, json, "\"quiet\":true") != null);
    // It has to parse as JSON, which is the only claim that really matters.
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    try testz.expectTrue(parsed.value == .object);
}

pub fn diagStoreForgetsAClosedFileTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var store = diag.Store.init(alloc);
    defer store.deinit();
    try publishOne(&store, alloc, "ruff", &.{
        try makeDiag(alloc, 0, 0, 1, .err, "boom", "ruff"),
    });
    store.clearPath("/p/main.py");
    try testz.expectEqual(store.counts("/p/main.py").errors, 0);
}

// ── Hover markdown ─────────────────────────────────────────────────────────

const hover = zoe.hover;

/// What zls sends for a function: a fenced signature, a rule, then docs.
pub fn hoverSplitsFencedCodeFromProseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try hover.parse(alloc,
        \\```zig
        \\fn add(a: u32, b: u32) u32
        \\```
        \\
        \\---
        \\
        \\Adds **two** numbers, see `sub`.
        \\
        \\
        \\Second paragraph.
        \\
    );
    defer doc.deinit();

    try testz.expectEqual(doc.blocks.len, 1);
    try testz.expectEqualStr("zig", doc.blocks[0].lang);
    try testz.expectEqual(doc.blocks[0].first, 0);
    try testz.expectEqual(doc.blocks[0].count, 1);

    // code, blank, rule, blank, prose, blank (the run of two collapsed),
    // prose -- and no trailing blank.
    const kinds = [_]hover.Kind{ .code, .prose, .rule, .prose, .prose, .prose, .prose };
    try testz.expectEqual(doc.lines.len, kinds.len);
    for (kinds, doc.lines) |k, l| try testz.expectEqual(l.kind, k);
    try testz.expectEqualStr("fn add(a: u32, b: u32) u32", doc.lines[0].text);
    try testz.expectEqualStr("Adds two numbers, see sub.", doc.lines[4].text);
    try testz.expectEqualStr("Second paragraph.", doc.lines[6].text);
}

pub fn hoverFenceEdgeCasesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A bare fence has no language (the caller falls back to the buffer's),
    // `~~~` fences work, a longer closing fence closes, and an info string
    // is cut at its first space and lowercased.
    var doc = try hover.parse(alloc,
        \\```
        \\bare
        \\```
        \\~~~Python extra words
        \\    indented = 1
        \\~~~~
        \\````
        \\unterminated
    );
    defer doc.deinit();

    try testz.expectEqual(doc.blocks.len, 3);
    try testz.expectEqualStr("", doc.blocks[0].lang);
    try testz.expectEqualStr("python", doc.blocks[1].lang);
    // Code is verbatim, indentation included.
    try testz.expectEqualStr("    indented = 1", doc.lines[doc.blocks[1].first].text);
    // An unterminated fence runs to the end.
    try testz.expectEqual(doc.blocks[2].count, 1);
    try testz.expectEqualStr("unterminated", doc.lines[doc.blocks[2].first].text);

    const src = try doc.blockSource(alloc, doc.blocks[1]);
    defer alloc.free(src);
    try testz.expectEqualStr("    indented = 1", src);
}

pub fn hoverProseLosesMarkdownPunctuationTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    try testz.expectEqualStr("Heading", try hover.cleanProse(a, "## Heading"));
    // pyright escapes underscores in identifiers.
    try testz.expectEqualStr("my_var = __init__", try hover.cleanProse(a, "my\\_var = \\_\\_init\\_\\_"));
    // A `__` inside a word is a name, not emphasis.
    try testz.expectEqualStr("a__b", try hover.cleanProse(a, "a__b"));
    try testz.expectEqualStr("bold and code", try hover.cleanProse(a, "__bold__ and `code`"));
    try testz.expectEqualStr("see the docs now", try hover.cleanProse(a, "see [the docs](https://x.y/z) now"));
    // A lone `*` stays: it is as likely a glob as emphasis.
    try testz.expectEqualStr("*.zig files", try hover.cleanProse(a, "*.zig files"));
    // `#` not followed by a space is not a heading.
    try testz.expectEqualStr("#tag", try hover.cleanProse(a, "#tag"));
}

pub fn hoverRowsWrapAndKeepIndentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try hover.parse(alloc,
        \\```zig
        \\    fn f(alpha: u32, beta: u32) void
        \\```
    );
    defer doc.deinit();

    var rows: std.ArrayList(zoe.hoverui.HoverRow) = .empty;
    defer rows.deinit(alloc);
    try zoe.hoverui.wrapLines(alloc, &doc, 24, &rows);

    const text = doc.lines[0].text;
    try testz.expectTrue(rows.items.len >= 2);
    // The first row carries its own indentation...
    try testz.expectEqual(rows.items[0].start, 0);
    try testz.expectEqual(rows.items[0].indent, 0);
    // ...and each continuation is indented to match it, pointing into the
    // same line so the syntax colours still line up.
    try testz.expectEqual(rows.items[1].indent, 4);
    try testz.expectTrue(rows.items[1].start > 4);
    // Every byte but the spaces a wrap swallowed is on some row.
    try testz.expectEqual(rows.items[rows.items.len - 1].end, text.len);
}

pub fn hoverColorRunsFillGapsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const Color = @import("glyphwire").Color;
    const kw = Color{ .r = 1, .g = 0, .b = 0, .a = 255 };
    const ty = Color{ .r = 0, .g = 1, .b = 0, .a = 255 };
    const plain = Color{ .r = 9, .g = 9, .b = 9, .a = 255 };
    const text = "fn f(a: u32) void";
    const spans = [_]syntax.Span{
        .{ .start = 0, .end = 2, .color = kw },
        .{ .start = 8, .end = 11, .color = ty },
        .{ .start = 13, .end = 17, .color = ty },
    };

    var runs: std.ArrayList(@import("glyphwire").client.Client.Span) = .empty;
    defer runs.deinit(alloc);
    // A window that starts mid-gap and ends mid-span.
    try zoe.render.colorRuns(alloc, text, &spans, 3, 15, plain, &runs);

    try testz.expectEqual(runs.items.len, 4);
    try testz.expectEqualStr("f(a: ", runs.items[0].text);
    try testz.expectEqualStr("u32", runs.items[1].text);
    try testz.expectEqual(runs.items[1].fg.?.g, 1);
    try testz.expectEqualStr(") ", runs.items[2].text);
    try testz.expectEqualStr("vo", runs.items[3].text);
}

// ── Completion ─────────────────────────────────────────────────────────────

const complete = zoe.complete;

/// An owned item the way `lsp.Pool` builds one.
fn makeItem(alloc: std.mem.Allocator, label: []const u8, sort: []const u8) !lsp.CompletionItem {
    return .{
        .label = try alloc.dupe(u8, label),
        .insert = try alloc.dupe(u8, label),
        .filter = try alloc.dupe(u8, label),
        .sort = try alloc.dupe(u8, sort),
    };
}

fn makeMenu(alloc: std.mem.Allocator, specs: []const [2][]const u8) !complete.Menu {
    const items = try alloc.alloc(lsp.CompletionItem, specs.len);
    for (specs, items) |s, *it| it.* = try makeItem(alloc, s[0], s[1]);
    return complete.Menu.init(alloc, items, 0, 0, false);
}

fn currentLabel(m: *const complete.Menu) []const u8 {
    return if (m.current()) |it| it.label else "";
}

pub fn completeMatchTiersTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(complete.match("String", "Str").?, .prefix);
    try testz.expectEqual(complete.match("String", "str").?, .prefix_nocase);
    try testz.expectEqual(complete.match("getCellLength", "gcl").?, .subsequence);
    try testz.expectEqual(complete.match("abc", "abd"), null);
    // Longer than the candidate can't match.
    try testz.expectEqual(complete.match("ab", "abc"), null);
    // Nothing typed matches everything, as a prefix.
    try testz.expectEqual(complete.match("anything", "").?, .prefix);
}

pub fn completeMenuRanksByTierThenSortTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try makeMenu(alloc, &.{
        .{ "getCellLength", "0" },
        .{ "Get", "2" },
        .{ "get", "3" },
        .{ "getter", "1" },
        .{ "unrelated", "0" },
    });
    defer m.deinit();

    try m.refilter("get");
    // Exact-case prefixes first, in the server's sortText order; then the
    // case-insensitive prefix; the non-match is gone.
    try testz.expectEqual(m.count(), 4);
    const want = [_][]const u8{ "getCellLength", "getter", "get", "Get" };
    for (want, 0..) |w, i| try testz.expectEqualStr(w, m.items[m.matches.items[i]].label);

    // A subsequence match ranks below every prefix match whatever its
    // sortText says.
    try m.refilter("gcl");
    try testz.expectEqual(m.count(), 1);
    try testz.expectEqualStr("getCellLength", currentLabel(&m));

    try m.refilter("zzz");
    try testz.expectEqual(m.count(), 0);
    try testz.expectEqual(m.current(), null);
}

pub fn completeMenuSelectionWrapsAndScrollsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try makeMenu(alloc, &.{
        .{ "a1", "1" }, .{ "a2", "2" }, .{ "a3", "3" }, .{ "a4", "4" }, .{ "a5", "5" },
    });
    defer m.deinit();
    try m.refilter("a");

    // Three rows visible.
    m.move(1, 3);
    m.move(1, 3);
    try testz.expectEqualStr("a3", currentLabel(&m));
    try testz.expectEqual(m.list.top, 0);
    // Past the bottom row scrolls one.
    m.move(1, 3);
    try testz.expectEqual(m.list.top, 1);
    try testz.expectEqualStr("a2", m.visible(0).?.label);
    // Up from the first wraps to the last...
    m.move(-4, 3);
    try testz.expectEqualStr("a5", currentLabel(&m));
    // ...and down from the last wraps to the first, scrolling back up.
    m.move(1, 3);
    try testz.expectEqualStr("a1", currentLabel(&m));
    try testz.expectEqual(m.list.top, 0);
    // Refiltering puts the selection back on the best match.
    m.move(2, 3);
    try m.refilter("a");
    try testz.expectEqual(m.list.selected, 0);
}

pub fn completeWordStartTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(complete.wordStart("foo.bar", 7), 4);
    try testz.expectEqual(complete.wordStart("foo.", 4), 4);
    try testz.expectEqual(complete.wordStart("  snake_case1", 13), 2);
    // A non-ASCII identifier is one word.
    try testz.expectEqual(complete.wordStart("x = 名前", 9), 4);
    try testz.expectEqual(complete.wordStart("", 0), 0);
    try testz.expectEqualStr("fn", complete.kindLabel(3));
    try testz.expectEqualStr("", complete.kindLabel(0));
    try testz.expectEqualStr("", complete.kindLabel(200));
}

pub fn completeAcceptIsOneUndoWithTheTypingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x = \n", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A");
    _ = try ed.feedText("ap");
    // Accepting replaces the word typed so far.
    try ed.replaceBeforeCursor(4, "append(item)");
    try expectText(alloc, ed.buf, "x = append(item)\n");
    try testz.expectEqual(ed.cursor, 16);
    // Typing continues after it.
    _ = try ed.feedText(";");
    try expectText(alloc, ed.buf, "x = append(item);\n");
    // And one `u` takes back the whole insert session, completion included.
    _ = try keys.feed(&ed, "<Esc>u");
    try expectText(alloc, ed.buf, "x = \n");
}

// ─── Double-click words ──────────────────────────────────────────────────

pub fn wordAtSelectsTheClassRunTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf = try Buffer.initFromText(alloc, "foo_bar(x, ->y)  z\nnext");
    defer buf.deinit();

    // An identifier, from its middle.
    const w = motion.wordAt(&buf, 5);
    try testz.expectEqual(w.start, 0);
    try testz.expectEqual(w.end, 7);
    // A punctuation run.
    const p = motion.wordAt(&buf, 11);
    try testz.expectEqual(p.start, 11);
    try testz.expectEqual(p.end, 13);
    // A blank run.
    const b = motion.wordAt(&buf, 16);
    try testz.expectEqual(b.start, 15);
    try testz.expectEqual(b.end, 17);
    // Never past the line: the last word stops at the newline...
    const z = motion.wordAt(&buf, 17);
    try testz.expectEqual(z.start, 17);
    try testz.expectEqual(z.end, 18);
    // ...and on the newline itself it is empty.
    const nl = motion.wordAt(&buf, 18);
    try testz.expectEqual(nl.start, 18);
    try testz.expectEqual(nl.end, 18);
}

pub fn wordAtKeepsMultibyteRunsWholeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var buf = try Buffer.initFromText(alloc, "a café b");
    defer buf.deinit();
    const w = motion.wordAt(&buf, 3);
    try testz.expectEqual(w.start, 2);
    try testz.expectEqual(w.end, 7);
}

pub fn visualLineSelectionIsLinewiseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\n", null);
    defer ed.deinit();
    ed.setVisualLineSelection(5, 9);
    try testz.expectTrue(ed.mode == .visual_line);
    try testz.expectEqual(ed.select_anchor.?, 5);
    try testz.expectEqual(ed.cursor, 9);
}

// ─── Disk watch ──────────────────────────────────────────────────────────

const diskwatch = zoe.diskwatch;

pub fn diskWatchChangedSinceAsksOnlyAboutOtherWritesTest(_: std.Io, _: std.mem.Allocator) !void {
    const old: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const new: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    // The file as zoe left it: write without asking.
    try testz.expectFalse(diskwatch.changedSince(old, old));
    // Someone else wrote it.
    try testz.expectTrue(diskwatch.changedSince(old, new));
    // It appeared under a buffer zoe never had on disk.
    try testz.expectTrue(diskwatch.changedSince(null, new));
    // Gone, or never there: writing it is what `:w` is for.
    try testz.expectFalse(diskwatch.changedSince(old, null));
    try testz.expectFalse(diskwatch.changedSince(null, null));
}

// ─── Safe write ─────────────────────────────────────────────────────────

const safewrite = zoe.safewrite;

/// A throwaway directory under the cwd, named per thread so parallel
/// runs don't share one.
const SaveScratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,

    fn init(io: std.Io, alloc: std.mem.Allocator) !SaveScratch {
        const path = try std.fmt.allocPrint(alloc, "safewrite-test-{d}", .{std.Thread.getCurrentId()});
        errdefer alloc.free(path);
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        try std.Io.Dir.cwd().createDirPath(io, path);
        return .{ .io = io, .alloc = alloc, .path = path };
    }

    fn deinit(self: *SaveScratch) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    fn join(self: *SaveScratch, name: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.path, name });
    }

    fn put(self: *SaveScratch, name: []const u8, data: []const u8) ![]u8 {
        const p = try self.join(name);
        errdefer self.alloc.free(p);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = data });
        return p;
    }

    fn read(self: *SaveScratch, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(1 << 20));
    }
};

pub fn safeWriteReplacesAFileAtomicallyKeepingItsModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const p = try s.put("a.sh", "old\n");
    defer alloc.free(p);
    const cwd = std.Io.Dir.cwd();
    try cwd.setFilePermissions(io, p, .fromMode(0o750), .{});
    const before = try cwd.statFile(io, p, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, p, "new\n"), .atomic);

    const got = try s.read(p);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
    const after = try cwd.statFile(io, p, .{});
    try testz.expectEqual(after.permissions.toMode() & 0o7777, 0o750);
    // A rename: a new inode, which is what makes it all or nothing.
    try testz.expectTrue(after.inode != before.inode);
    // Nothing left over beside it.
    var dir = try cwd.openDir(io, s.path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    try testz.expectEqual(n, 1);
}

pub fn safeWriteThroughASymlinkKeepsTheLinkTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const target = try s.put("real.txt", "old\n");
    defer alloc.free(target);
    const link = try s.join("link.txt");
    defer alloc.free(link);
    const cwd = std.Io.Dir.cwd();
    try cwd.symLink(io, "real.txt", link, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, link, "new\n"), .atomic);

    const lst = try cwd.statFile(io, link, .{ .follow_symlinks = false });
    try testz.expectEqual(lst.kind, .sym_link);
    const got = try s.read(target);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
}

pub fn safeWriteKeepsHardLinksTogetherByWritingInPlaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const a = try s.put("a.txt", "old\n");
    defer alloc.free(a);
    const b = try s.join("b.txt");
    defer alloc.free(b);
    const cwd = std.Io.Dir.cwd();
    try cwd.hardLink(a, cwd, b, io, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, a, "new\n"), .in_place);

    // The other name sees the new text: still one file.
    const got = try s.read(b);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
}

pub fn safeWriteCreatesANewFileTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const p = try s.join("fresh.txt");
    defer alloc.free(p);

    _ = try safewrite.write(alloc, io, p, "hello\n");

    const got = try s.read(p);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "hello\n");
}

pub fn diskWatchReloadsCleanAndWarnsDirtyOnceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const old: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const new: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    const newer: diskwatch.Stamp = .{ .size = 12, .mtime_ns = 300 };

    try testz.expectTrue(diskwatch.decide(old, null, old, false) == .none);
    try testz.expectTrue(diskwatch.decide(old, null, new, false) == .reload);
    try testz.expectTrue(diskwatch.decide(old, null, new, true) == .warn);
    // Already reported this change: quiet...
    try testz.expectTrue(diskwatch.decide(old, new, new, true) == .none);
    // ...until the file changes again.
    try testz.expectTrue(diskwatch.decide(old, new, newer, true) == .warn);
}

pub fn diskWatchIgnoresMissingFilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const s: diskwatch.Stamp = .{ .size = 1, .mtime_ns = 1 };
    // Deleted under us: the buffer is the only copy, leave it.
    try testz.expectTrue(diskwatch.decide(s, null, null, false) == .none);
    // Never read from disk (a `[New]` buffer): nothing to compare.
    try testz.expectTrue(diskwatch.decide(null, null, s, false) == .none);
}

// ─── Editor groups: layout tree ──────────────────────────────────────────
//
// The tree itself is `applib/splittree.zig`, covered in
// splittree_tests.zig; this is zoe's name for a split's direction.

pub fn groupsOrientationIsTheHostAxisTest(_: std.Io, _: std.mem.Allocator) !void {
    // `:vsplit` lays groups out side by side: a host `row` split.
    try testz.expectEqual(zoe.groups.Orientation.vertical.axis(), .row);
    try testz.expectEqual(zoe.groups.Orientation.horizontal.axis(), .column);
}

// ─── Themes ──────────────────────────────────────────────────────────────
//
// The theme model itself is covered in theme_tests.zig; these are zoe's
// half: its config's `theme`, `:theme`, and the highlighter's captures.

const themes = @import("applib").theme;
const themeconf = @import("themeconf");
const RoleColor = @import("glyphwire").Color;

pub fn themeConfigNameAndTablesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        // No `theme`: zoe follows the window's.
        var cfg = try parseConf(alloc, "config = { page_lines = 3 }");
        defer cfg.deinit();
        try testz.expectTrue(cfg.ownTheme() == null);
    }
    {
        var cfg = try parseConf(alloc, "config = { theme = \"tokyo-night\" }");
        defer cfg.deinit();
        const t = cfg.ownTheme().?;
        try testz.expectEqualStr(t.name, "tokyo-night");
        try testz.expectTrue(t.roleColor(.bg).eql(themes.rgb(0x1a1b26)));
    }
    {
        // The old form -- a bare table of capture colours -- still works,
        // as overrides on `default`.
        var cfg = try parseConf(alloc, "config = { theme = { keyword = \"#010203\" } }");
        defer cfg.deinit();
        const t = cfg.ownTheme().?;
        try testz.expectEqualStr(t.name, themeconf.table_theme_name);
        try testz.expectTrue(t.roleColor(.keyword).eql(themes.rgb(0x010203)));
        try testz.expectTrue(t.roleColor(.string).eql(themes.rgb(0x98c379)));
    }
    {
        var cfg = try parseConf(alloc,
            \\config = {
            \\  themes = {
            \\    paper = { base = "github-light", ui = { bg_buffer = "#fafafa", nonsense = "#000000" } },
            \\  },
            \\  theme = "paper",
            \\}
        );
        defer cfg.deinit();
        const t = cfg.ownTheme().?;
        try testz.expectEqualStr(t.name, "paper");
        try testz.expectFalse(t.dark);
        try testz.expectEqualStr(t.panel_style, "panel_light");
        // zoe's old `ui` names still land on their roles.
        try testz.expectTrue(t.roleColor(.bg).eql(themes.rgb(0xfafafa)));
        // Kept for `:theme`.
        try testz.expectTrue(cfg.findTheme("paper") != null);
        try testz.expectTrue(cfg.findTheme("nord") != null);
        try testz.expectTrue(cfg.findTheme("nope") == null);
    }
    {
        // An unknown name falls back to `default` rather than failing.
        var cfg = try parseConf(alloc, "config = { theme = \"nope\" }");
        defer cfg.deinit();
        try testz.expectEqualStr(cfg.ownTheme().?.name, "default");
    }
}

pub fn commandLineThemeReturnsOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":theme nord<cr>")) {
        .theme => |name| try testz.expectEqualStr(name.?, "nord"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":theme<cr>")) {
        .theme => |name| try testz.expectTrue(name == null),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":colorscheme dracula<cr>")) {
        .theme => |name| try testz.expectEqualStr(name.?, "dracula"),
        else => try testz.fail(),
    }
}

pub fn configShellPositionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectEqual(cfg.shell_position, .bottom);
        try testz.expectEqual(cfg.shell_float_percent, 80);
    }
    {
        var cfg = try parseConf(alloc, "config = { shell_position = \"float\", shell_float_percent = 65 }");
        defer cfg.deinit();
        try testz.expectEqual(cfg.shell_position, .float);
        try testz.expectEqual(cfg.shell_float_percent, 65);
    }
}

pub fn commandLineShellReturnsOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":shell left<cr>")) {
        .shell_position => |name| try testz.expectEqualStr(name.?, "left"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":shell<cr>")) {
        .shell_position => |name| try testz.expectTrue(name == null),
        else => try testz.fail(),
    }
}

pub fn syntaxThemeIsRoleReferencesTest(_: std.Io, _: std.mem.Allocator) !void {
    // Every coloured capture is its role, for the host to resolve.
    const st = syntax.Theme.initDefault();
    try testz.expectTrue(st.colorFor("keyword.function").?.eql(RoleColor.role(.keyword)));
    try testz.expectTrue(st.colorFor("string.special.key").?.eql(RoleColor.role(.string_special)));
    // `variable` and `punctuation` stay plain by default...
    try testz.expectTrue(st.colorFor("variable") == null);
    try testz.expectTrue(st.colorFor("punctuation.bracket") == null);
    // ...until a theme colours them.
    var t = themes.initDefault();
    t.roles.set(.variable, .{ .slot = themes.slot(.normal, .red) });
    const coloured = syntax.Theme.fromTheme(&t);
    try testz.expectTrue(coloured.colorFor("variable").?.eql(RoleColor.role(.variable)));
}

pub fn syntaxSetThemeKeepsTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const json = reg.get("json") orelse return error.GrammarMissing;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", json);
    try hl.reparse("{ \"x\": 42 }");

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    try hl.lineSpans(0, 11, &spans);
    try testz.expectTrue((spanAt(spans.items, 7) orelse return error.NoSpanOverNumber).color.eql(RoleColor.role(.number)));

    const gen = hl.generation;
    const dracula = themes.resolve("dracula", &.{}).?;
    hl.setTheme(syntax.Theme.fromTheme(&dracula));
    // A span cache keyed on `generation` must notice.
    try testz.expectFalse(hl.generation == gen);
    try hl.lineSpans(0, 11, &spans);
    try testz.expectTrue((spanAt(spans.items, 7) orelse return error.NoSpanOverNumber).color.eql(RoleColor.role(.number)));
}

// ─── cmdhistory: Up/Down on the `:` and `/` lines ────────────────────────

pub fn cmdHistoryUpWalksBackAndDownRestoresTheTypedLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var h = zoe.cmdhistory.History.init(alloc);
    defer h.deinit();
    try h.record("e a.zig");
    try h.record("w");
    try h.record("e b.zig");

    try testz.expectEqualStr((try h.older("")).?, "e b.zig");
    try testz.expectEqualStr((try h.older("e b.zig")).?, "w");
    try testz.expectEqualStr((try h.older("w")).?, "e a.zig");
    // Nothing older: the line stays as it is.
    try testz.expectTrue((try h.older("e a.zig")) == null);
    try testz.expectEqualStr(h.newer().?, "w");
    try testz.expectEqualStr(h.newer().?, "e b.zig");
    // Past the newest is what was typed before Up, and the browse ends.
    try testz.expectEqualStr(h.newer().?, "");
    try testz.expectTrue(h.newer() == null);
}

pub fn cmdHistoryFiltersOnWhatWasTypedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var h = zoe.cmdhistory.History.init(alloc);
    defer h.deinit();
    try h.record("e src/a.zig");
    try h.record("set tabwidth=4");
    try h.record("e src/b.zig");
    try h.record("noh");

    try testz.expectEqualStr((try h.older("e ")).?, "e src/b.zig");
    try testz.expectEqualStr((try h.older("e src/b.zig")).?, "e src/a.zig");
    try testz.expectTrue((try h.older("e src/a.zig")) == null);
    try testz.expectEqualStr(h.newer().?, "e src/b.zig");
    try testz.expectEqualStr(h.newer().?, "e ");
}

pub fn cmdHistoryRecordsLikeTheShellTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var h = zoe.cmdhistory.History.init(alloc);
    defer h.deinit();
    try h.record("w");
    try h.record("w");
    try h.record("");
    try testz.expectEqual(h.entries.items.len, 1);
    try testz.expectEqual(h.pending.items.len, 1);

    // The write merges onto what is on disk rather than replacing it.
    const bytes = try h.serializeOnto("q\n");
    defer alloc.free(bytes);
    try testz.expectEqualStr(bytes, "q\nw\n");
    h.markWritten();
    try testz.expectFalse(h.hasPending());
}

pub fn cmdHistoryLoadsAFileTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var h = zoe.cmdhistory.History.init(alloc);
    defer h.deinit();
    try h.load("e x\n\nw\nw\n");
    try testz.expectEqual(h.entries.items.len, 2);
    try testz.expectFalse(h.hasPending());
    try testz.expectEqualStr((try h.older("")).?, "w");
}

pub fn editorColonLineRecallsHistoryWithUpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var h = zoe.cmdhistory.History.init(alloc);
    defer h.deinit();
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\n", null);
    defer ed.deinit();
    ed.cmd_history = &h;

    _ = try keys.feed(&ed, ":3<cr>:1<cr>");
    try testz.expectEqual(h.entries.items.len, 2);
    // Up twice reaches `:3`; Enter runs it.
    _ = try keys.feed(&ed, ":<up><up><cr>");
    try testz.expectEqual(ed.pos().line, 2);
    // Typing after Up ends the browse: the next Up filters on `1`.
    _ = try keys.feed(&ed, ":<up><bs>1<up>");
    try testz.expectEqualStr(ed.cmdline.text(), "1");
}

pub fn editorSearchHistoryIsSeparateFromColonTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cmd = zoe.cmdhistory.History.init(alloc);
    defer cmd.deinit();
    var srch = zoe.cmdhistory.History.init(alloc);
    defer srch.deinit();
    var ed = try Editor.initFromText(alloc, "alpha\nbeta\nalpha\n", null);
    defer ed.deinit();
    ed.cmd_history = &cmd;
    ed.search_history = &srch;

    _ = try keys.feed(&ed, "/beta<cr>:noh<cr>");
    try testz.expectEqual(srch.entries.items.len, 1);
    try testz.expectEqual(cmd.entries.items.len, 1);
    _ = try keys.feed(&ed, "gg/<up>");
    try testz.expectEqualStr(ed.cmdline.text(), "beta");
    // The recalled pattern previews like a typed one.
    try testz.expectEqual(ed.pos().line, 1);
}

// ─── pathmenu: Tab on a `:` path argument ────────────────────────────────

pub fn pathMenuTargetFindsTheLastSegmentTest(_: std.Io, _: std.mem.Allocator) !void {
    const line = "e ~/code/nest";
    const t = zoe.pathmenu.target(line, line.len).?;
    try testz.expectEqualStr(t.dir, "~/code/");
    try testz.expectEqualStr(t.prefix, "nest");
    try testz.expectEqual(t.seg_start, 9);
    try testz.expectFalse(t.dirs_only);
}

pub fn pathMenuTargetKeepsSpacesInTheArgumentTest(_: std.Io, _: std.mem.Allocator) !void {
    // `:e` takes the rest of the line as one path.
    const line = "e My Docs/no";
    const t = zoe.pathmenu.target(line, line.len).?;
    try testz.expectEqualStr(t.dir, "My Docs/");
    try testz.expectEqualStr(t.prefix, "no");
}

pub fn pathMenuTargetNeedsAPathCommandTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(zoe.pathmenu.target("set tab", 7) == null);
    // Still on the command name.
    try testz.expectTrue(zoe.pathmenu.target("e", 1) == null);
    // Straight after the space: an empty argument, completed in the cwd.
    const t = zoe.pathmenu.target("vs ", 3).?;
    try testz.expectEqualStr(t.dir, "");
    try testz.expectEqualStr(t.prefix, "");
    try testz.expectEqual(t.seg_start, 3);
    try testz.expectTrue(zoe.pathmenu.target("cd sr", 5).?.dirs_only);
}

pub fn pathMenuKeepDirsDropsFilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "pathmenu");
    defer s.deinit();
    try s.file("src/a.zig", "");
    try s.file("scripts/b.sh", "");
    try s.file("setup.py", "");
    try s.file(".secret", "");

    const all = try pathcomplete.scanDir(alloc, io, s.path, "s");
    try testz.expectEqual(all.len, 3);
    const dirs = try zoe.pathmenu.keepDirs(alloc, all);
    defer pathcomplete.freeMatches(alloc, dirs);
    try testz.expectEqual(dirs.len, 2);
    try testz.expectEqualStr(dirs[0].name, "scripts");
    try testz.expectEqualStr(dirs[1].name, "src");

    const ins = try zoe.pathmenu.insertion(alloc, dirs[1]);
    defer alloc.free(ins);
    try testz.expectEqualStr(ins, "src/");
}

pub fn pathMenuMoveWrapsAndScrollsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const names = [_][]const u8{ "a", "b", "c", "d" };
    const matches = try alloc.alloc(pathcomplete.Match, names.len);
    for (names, 0..) |n, i| matches[i] = .{ .name = try alloc.dupe(u8, n), .is_dir = false };
    var m = zoe.pathmenu.Menu.init(alloc, matches, 2);
    defer m.deinit();

    m.move(-1, 2);
    try testz.expectEqualStr(m.current().?.name, "d");
    try testz.expectEqual(m.list.top, 2);
    m.move(1, 2);
    try testz.expectEqualStr(m.current().?.name, "a");
    try testz.expectEqual(m.list.top, 0);
}

// ─── tree: create, rename, auto-refresh ──────────────────────────────────

pub fn treeNoticesAnEntryAddedOnDiskTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treewatch");
    defer s.deinit();
    try s.file("src/a.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/a.zig");
    try testz.expectFalse(t.changedOnDisk(io));

    // Inside an open folder. Directory mtimes can be coarse, so wait for
    // the clock to move before changing it.
    try waitForMtimeTick(io);
    try s.file("src/b.zig", "");
    try testz.expectTrue(t.changedOnDisk(io));

    try t.reload(io);
    try testz.expectFalse(t.changedOnDisk(io));
    try testz.expectEqual(t.len(), 3);
    try testz.expectEqualStr(t.at(2).?.name, "b.zig");
}

pub fn treeIgnoresChangesInACollapsedFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treecollapsed");
    defer s.deinit();
    try s.file("src/a.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    try waitForMtimeTick(io);
    try s.file("src/b.zig", "");
    // `src` was never opened: opening it reads it fresh anyway.
    try testz.expectFalse(t.changedOnDisk(io));
}

pub fn treeDirForPicksTheFolderUnderTheCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treedirfor");
    defer s.deinit();
    try s.file("src/a.zig", "");
    try s.file("top.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    const src = (try t.openDirRow(io, t.at(0).?.path)).?;
    try testz.expectTrue(t.at(src).?.expanded);
    // A directory row: the directory. A file in it: the same directory.
    try testz.expectEqualStr(t.dirFor(0), t.at(0).?.path);
    try testz.expectEqualStr(t.dirFor(1), t.at(0).?.path);
    // A top-level file: the root.
    try testz.expectEqualStr(t.dirFor(2), s.path);
    try testz.expectTrue((try t.openDirRow(io, s.path)) == null);
}

pub fn treeReloadOntoLandsOnANewEntryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treeonto");
    defer s.deinit();
    try s.file("a.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    const made = try std.fs.path.join(alloc, &.{ s.path, "new/deep/file.zig" });
    defer alloc.free(made);
    try fsops.makeFile(io, made);
    try t.reloadOnto(io, made);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "file.zig");
}

/// Sleeps past one tick of the coarsest directory mtime a test filesystem
/// is likely to have, so a change made after it is a different stamp.
fn waitForMtimeTick(io: std.Io) !void {
    try io.sleep(.fromMilliseconds(20), .awake);
}

// ─── workspaces: several folders in the sidebar ──────────────────────────

const workspace = zoe.workspace;

pub fn workspaceStripJsoncBlanksCommentsAndTrailingCommasTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  // a line comment
        \\  "folders": [ /* inline */ {"path": "a//b", "name": "x/*y*/"}, ],
        \\}
    ;
    const text = try alloc.dupe(u8, src);
    defer alloc.free(text);
    workspace.stripJsonc(text);
    // Same length, so error columns still line up.
    try testz.expectEqual(text.len, src.len);
    // Comment markers inside strings are text, not comments.
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"a//b\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"x/*y*/\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "line comment") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "inline") == null);
    // Both trailing commas are gone, so std.json takes it.
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    parsed.deinit();
}

pub fn workspaceParseResolvesFoldersAgainstTheFileTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  "folders": [
        \\    { "path": "." },
        \\    { "path": "../lib", "name": "Library" },
        \\    { "uri": "vscode-remote://ssh/x" },
        \\    { "path": "./" },
        \\  ],
        \\  "settings": { "editor.tabSize": 2 },
        \\}
    ;
    var ws = try workspace.parse(alloc, src, "/home/me/proj", .vscode);
    defer ws.deinit();
    // The remote `uri` folder is skipped and `./` is a duplicate of `.`.
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.folders.items[0].path, "/home/me/proj");
    try testz.expectEqualStr(ws.folders.items[0].name, "proj");
    try testz.expectEqualStr(ws.folders.items[1].path, "/home/me/lib");
    try testz.expectEqualStr(ws.folders.items[1].name, "Library");
}

pub fn workspaceWithNoFoldersIsAnErrorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    if (workspace.parse(alloc, "{\"settings\": {}}", "/x", .vscode)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.NoFolders);
}

pub fn workspaceFromDirsCollapsesDuplicatesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ws = try workspace.fromDirs(alloc, "/w", &.{ "a", "b/", "/w/a", "./b" });
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.folders.items[0].path, "/w/a");
    try testz.expectEqualStr(ws.folders.items[1].path, "/w/b");
    try testz.expectTrue(workspace.isWorkspacePath("x/proj.code-workspace"));
    try testz.expectTrue(workspace.isWorkspacePath("x/proj.zoe-workspace"));
    try testz.expectFalse(workspace.isWorkspacePath("proj.code"));
    try testz.expectTrue(workspace.formatOf("a.zoe-workspace") == .zoe);
    try testz.expectTrue(workspace.formatOf("a.code-workspace") == .vscode);
}

pub fn workspaceZoeFormatReadsThemeAndEditorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  "version": 1,
        \\  "folders": [ { "path": "." }, { "path": "../lib", "name": "Library" } ],
        \\  "theme": "tokyonight",
        \\  "editors": {
        \\    "split": "vertical", "ratio": 0.25,
        \\    "first": { "files": ["src/a.zig"], "active": 0 },
        \\    "second": {
        \\      "split": "horizontal",
        \\      "first": { "files": ["b.zig", "/etc/c.conf"], "active": 1, "focused": true },
        \\      "second": { "files": [] },
        \\    },
        \\  },
        \\}
    ;
    var ws = try workspace.parse(alloc, src, "/home/me/proj", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.theme.?, "tokyonight");

    const root = ws.editors.?.root.split;
    try testz.expectTrue(root.orientation == .vertical);
    try testz.expectTrue(@abs(root.ratio - 0.25) < 0.001);
    try testz.expectEqualStr(root.first.group.files[0], "/home/me/proj/src/a.zig");
    const right = root.second.split;
    try testz.expectTrue(right.orientation == .horizontal);
    // An omitted ratio is an even split.
    try testz.expectTrue(@abs(right.ratio - 0.5) < 0.001);
    const top = right.first.group;
    try testz.expectEqual(top.files.len, 2);
    try testz.expectEqualStr(top.files[1], "/etc/c.conf");
    try testz.expectEqual(top.active, 1);
    try testz.expectTrue(top.focused);
    try testz.expectEqual(right.second.group.files.len, 0);
    try testz.expectFalse(right.second.group.focused);
}

pub fn workspaceVscodeFormatIgnoresZoeKeysTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{ "folders": [ { "path": "." } ], "theme": "x", "editors": { "files": ["a"] } }
    ;
    var ws = try workspace.parse(alloc, src, "/p", .vscode);
    defer ws.deinit();
    try testz.expectTrue(ws.theme == null);
    try testz.expectTrue(ws.editors == null);
}

pub fn workspaceZoeFormatRefusesANewerVersionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    if (workspace.parse(alloc, "{\"version\": 2, \"folders\": [{\"path\": \".\"}]}", "/x", .zoe)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.UnsupportedVersion);
}

pub fn workspaceZoeFormatRejectsAMalformedSplitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{ "folders": [ { "path": "." } ], "editors": { "split": "diagonal", "first": {}, "second": {} } }
    ;
    if (workspace.parse(alloc, src, "/x", .zoe)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.BadEditors);
}

pub fn workspaceSerializeRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const left: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/src/a.zig"}, .active = 0 } };
    const right: workspace.EditorNode = .{ .group = .{
        .files = &.{ "/home/me/lib/b.zig", "/usr/share/x.txt" },
        .active = 1,
        .focused = true,
    } };
    const root: workspace.EditorNode = .{ .split = .{ .orientation = .horizontal, .ratio = 0.6, .first = &left, .second = &right } };
    const text = try workspace.serialize(alloc, "/home/me/proj", .{
        .folders = &.{
            .{ .path = "/home/me/proj", .name = "proj" },
            .{ .path = "/home/me/lib", .name = "Library" },
            .{ .path = "/opt/far/away", .name = "away" },
        },
        .theme = "gruvbox",
        .editors = &root,
    });
    defer alloc.free(text);

    // The project folder is ".", a sibling is "../x", anything further is
    // absolute; a default name isn't written.
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \".\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \"../lib\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \"/opt/far/away\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"name\": \"proj\"") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"/usr/share/x.txt\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"src/a.zig\"") != null);
    // Only the focused group says so.
    try testz.expectEqual(std.mem.count(u8, text, "\"focused\""), 1);
    try testz.expectTrue(text[text.len - 1] == '\n');

    var ws = try workspace.parse(alloc, text, "/home/me/proj", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 3);
    try testz.expectEqualStr(ws.folders.items[1].name, "Library");
    try testz.expectEqualStr(ws.folders.items[2].path, "/opt/far/away");
    try testz.expectEqualStr(ws.theme.?, "gruvbox");
    const s = ws.editors.?.root.split;
    try testz.expectTrue(s.orientation == .horizontal);
    try testz.expectTrue(@abs(s.ratio - 0.6) < 0.001);
    try testz.expectEqualStr(s.first.group.files[0], "/home/me/proj/src/a.zig");
    try testz.expectEqualStr(s.second.group.files[0], "/home/me/lib/b.zig");
    try testz.expectEqual(s.second.group.active, 1);
    try testz.expectTrue(s.second.group.focused);
}

pub fn workspaceSerializeLeavesOutAFollowedThemeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try workspace.serialize(alloc, "/p", .{ .folders = &.{.{ .path = "/p", .name = "p" }} });
    defer alloc.free(text);
    try testz.expectTrue(std.mem.indexOf(u8, text, "theme") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "editors") == null);
    var ws = try workspace.parse(alloc, text, "/p", .zoe);
    defer ws.deinit();
    try testz.expectTrue(ws.theme == null);
}

pub fn workspaceSidebarRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try workspace.serialize(alloc, "/p", .{
        .folders = &.{.{ .path = "/p", .name = "p" }},
        .sidebar = .{ .width = 41, .visible = false },
    });
    defer alloc.free(text);
    var ws = try workspace.parse(alloc, text, "/p", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.sidebar.?.width, 41);
    try testz.expectFalse(ws.sidebar.?.visible);
}

pub fn workspaceSidebarIsClampedAndOptionalTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        // A file from before the key existed leaves the default alone.
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}]}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectTrue(ws.sidebar == null);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"width\": -3}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.min_sidebar_cols);
        try testz.expectTrue(ws.sidebar.?.visible);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"width\": 99999}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.max_sidebar_cols);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"visible\": false}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.default_sidebar_cols);
        try testz.expectFalse(ws.sidebar.?.visible);
    }
}

const session = zoe.session;

pub fn sessionMemoryDefaultsToGlobalTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .global);
    }
    {
        var cfg = try parseConf(alloc, "config = { session_memory = \"folders\" }");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .folders);
    }
    {
        var cfg = try parseConf(alloc, "config = { session_memory = \"off\" }");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .off);
    }
}

pub fn sessionPathPerModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const dir = "/state/glyphwire/zoe";
    try testz.expectTrue((try session.pathIn(alloc, dir, .off, &.{"/a"})) == null);

    // Global ignores the folders.
    const g1 = (try session.pathIn(alloc, dir, .global, &.{"/a"})).?;
    defer alloc.free(g1);
    const g2 = (try session.pathIn(alloc, dir, .global, &.{"/b"})).?;
    defer alloc.free(g2);
    try testz.expectEqualStr(g1, "/state/glyphwire/zoe/session.zoe-workspace");
    try testz.expectEqualStr(g1, g2);

    // Per folder set: the same set maps to the same file, another set to
    // another, each a .zoe-workspace under sessions/.
    const f1 = (try session.pathIn(alloc, dir, .folders, &.{"/a"})).?;
    defer alloc.free(f1);
    const f1again = (try session.pathIn(alloc, dir, .folders, &.{"/a"})).?;
    defer alloc.free(f1again);
    const f2 = (try session.pathIn(alloc, dir, .folders, &.{ "/a", "/b" })).?;
    defer alloc.free(f2);
    try testz.expectEqualStr(f1, f1again);
    try testz.expectFalse(std.mem.eql(u8, f1, f2));
    try testz.expectTrue(std.mem.startsWith(u8, f1, "/state/glyphwire/zoe/sessions/"));
    try testz.expectTrue(std.mem.endsWith(u8, f1, ".zoe-workspace"));
}

pub fn sessionSaveAndLoadRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var scratch = try ScanScratch.init(io, alloc, "session-file");
    defer scratch.deinit();
    // `sessions/` doesn't exist yet: `save` makes it.
    const path = (try session.pathIn(alloc, scratch.path, .folders, &.{"/home/me/proj"})).?;
    defer alloc.free(path);
    try testz.expectTrue(session.load(alloc, io, path) == null);

    const left: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/a.zig"} } };
    const right: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/b.zig"}, .focused = true } };
    const root: workspace.EditorNode = .{ .split = .{ .orientation = .vertical, .ratio = 0.3, .first = &left, .second = &right } };
    try session.save(alloc, io, path, .{
        .folders = &.{.{ .path = "/home/me/proj", .name = "proj" }},
        .editors = &root,
        .sidebar = .{ .width = 33, .visible = true },
    });

    var ws = session.load(alloc, io, path).?;
    defer ws.deinit();
    try testz.expectEqual(ws.sidebar.?.width, 33);
    const s = ws.editors.?.root.split;
    try testz.expectTrue(@abs(s.ratio - 0.3) < 0.001);
    // Absolute file paths survive the file living in the state directory.
    try testz.expectEqualStr(s.first.group.files[0], "/home/me/proj/a.zig");
    try testz.expectEqualStr(s.second.group.files[0], "/home/me/proj/b.zig");
}

/// Two scratch folders, `one` holding `src/a.zig` and `two` holding
/// `b.txt`, as roots of one tree.
const TwoRoots = struct {
    a: ScanScratch,
    b: ScanScratch,

    fn init(io: std.Io, alloc: std.mem.Allocator, label: []const u8) !TwoRoots {
        const la = try std.fmt.allocPrint(alloc, "{s}-one", .{label});
        defer alloc.free(la);
        const lb = try std.fmt.allocPrint(alloc, "{s}-two", .{label});
        defer alloc.free(lb);
        var a = try ScanScratch.init(io, alloc, la);
        errdefer a.deinit();
        var b = try ScanScratch.init(io, alloc, lb);
        errdefer b.deinit();
        try a.file("src/a.zig", "");
        try b.file("b.txt", "");
        return .{ .a = a, .b = b };
    }

    fn deinit(self: *TwoRoots) void {
        self.a.deinit();
        self.b.deinit();
    }

    fn specs(self: *const TwoRoots) [2]zoe.Tree.RootSpec {
        return .{ .{ .path = self.a.path, .name = "one" }, .{ .path = self.b.path, .name = "two" } };
    }
};

pub fn treeWithTwoRootsShowsAHeaderPerFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mroot");
    defer s.deinit();
    const specs = s.specs();
    var t = try zoe.Tree.initRoots(alloc, io, &specs, .{});
    defer t.deinit();

    // one / src / two / b.txt -- headers open, contents a level down.
    try testz.expectTrue(t.multiRoot());
    try testz.expectEqual(t.len(), 4);
    try testz.expectTrue(t.at(0).?.is_root);
    try testz.expectEqualStr(t.at(0).?.name, "one");
    try testz.expectTrue(t.at(0).?.expanded);
    try testz.expectEqualStr(t.at(1).?.name, "src");
    try testz.expectEqual(t.at(1).?.depth, 1);
    try testz.expectEqual(t.at(1).?.root, 0);
    try testz.expectEqualStr(t.at(2).?.name, "two");
    try testz.expectEqualStr(t.at(3).?.name, "b.txt");
    try testz.expectEqual(t.at(3).?.root, 1);

    // A header is the folder: new entries made from it go in it.
    try testz.expectEqualStr(t.dirFor(2), s.b.path);
    try testz.expectEqualStr(t.dirFor(3), s.b.path);

    // Revealing by absolute path finds the right root's subtree.
    const deep = try std.fs.path.join(alloc, &.{ s.a.path, "src/a.zig" });
    defer alloc.free(deep);
    const row = (try t.revealPath(io, deep)).?;
    try testz.expectEqualStr(t.at(row).?.name, "a.zig");
    try testz.expectEqual(t.at(row).?.depth, 2);
    // The root itself is its header row.
    try testz.expectEqual((try t.revealIn(io, 1, "")).?, t.headerRow(1).?);
}

pub fn treeReloadKeepsAClosedHeaderClosedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mreload");
    defer s.deinit();
    const specs = s.specs();
    var t = try zoe.Tree.initRoots(alloc, io, &specs, .{});
    defer t.deinit();

    try t.toggle(io, 0); // close `one`
    t.cursor = t.headerRow(1).?;
    try t.reload(io);
    try testz.expectFalse(t.at(0).?.expanded);
    try testz.expectEqual(t.len(), 3);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "two");
}

pub fn treeLocatePrefersTheInnermostRootTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "mnested");
    defer s.deinit();
    try s.file("inner/x.zig", "");
    const inner = try std.fs.path.join(alloc, &.{ s.path, "inner" });
    defer alloc.free(inner);
    var t = try zoe.Tree.initRoots(alloc, io, &.{
        .{ .path = s.path, .name = "outer" },
        .{ .path = inner, .name = "inner" },
    }, .{});
    defer t.deinit();

    const x = try std.fs.path.join(alloc, &.{ inner, "x.zig" });
    defer alloc.free(x);
    const loc = t.locate(x).?;
    try testz.expectEqual(loc.root, 1);
    try testz.expectEqualStr(loc.rel, "x.zig");
    // On a component boundary: `<root>-sibling` is not under `<root>`.
    const sibling = try std.fmt.allocPrint(alloc, "{s}-sibling/y", .{s.path});
    defer alloc.free(sibling);
    try testz.expectTrue(t.locate(sibling) == null);
}

pub fn treeAddAndRemoveRootKeepWhatWasOpenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "maddrm");
    defer s.deinit();
    var t = try zoe.Tree.init(alloc, io, s.a.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/a.zig");
    try testz.expectEqual(t.len(), 2);

    // Single -> workspace: the first folder gains a header and `src`
    // stays open beneath it.
    try testz.expectTrue(try t.addRoot(io, .{ .path = s.b.path, .name = "two" }));
    try testz.expectFalse(try t.addRoot(io, .{ .path = s.b.path, .name = "two" }));
    try testz.expectEqual(t.len(), 5);
    try testz.expectTrue(t.at(0).?.is_root);
    try testz.expectTrue(t.at(1).?.expanded);
    try testz.expectEqualStr(t.at(2).?.name, "a.zig");
    try testz.expectEqualStr(t.at(4).?.name, "b.txt");

    // Removing the first folder renumbers the second, and back to a
    // single root there are no headers at all.
    try t.removeRoot(io, 0);
    try testz.expectFalse(t.multiRoot());
    try testz.expectEqual(t.len(), 1);
    try testz.expectEqualStr(t.at(0).?.name, "b.txt");
    try testz.expectEqual(t.at(0).?.depth, 0);
    try testz.expectEqual(t.at(0).?.root, 0);
    if (t.removeRoot(io, 0)) |_| return error.TestUnexpectedResult else |_| {}
}

pub fn treeDeepListRootsTagsEachPathWithItsRootTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mdeep");
    defer s.deinit();
    var d = try zoe.tree.deepListRoots(alloc, io, &.{ s.a.path, s.b.path }, .{});
    defer d.deinit();
    try testz.expectEqual(d.paths.items.len, 3);
    try testz.expectEqualStr(d.paths.items[0], "src");
    try testz.expectEqualStr(d.paths.items[1], "src/a.zig");
    try testz.expectEqual(d.root_of.items[1], 0);
    try testz.expectEqualStr(d.paths.items[2], "b.txt");
    try testz.expectEqual(d.root_of.items[2], 1);
}

pub fn finderInitRootsLabelsAndOpensTheRightFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mfinder");
    defer s.deinit();
    var f = try zoe.finder.Finder.initRoots(alloc, io, &.{
        .{ .path = s.a.path, .label = "one" },
        .{ .path = s.b.path, .label = "two" },
    }, .{});
    defer f.deinit();
    try testz.expectEqual(f.matchCount(), 2);
    try testz.expectEqualStr(f.matchAt(0).?, "one/src/a.zig");
    try testz.expectEqualStr(f.matchAt(1).?, "two/b.txt");

    // The folder's name is part of what a query matches.
    try testz.expectTrue(try f.query.insert(alloc, "twob"));
    try f.refilter();
    try testz.expectEqual(f.matchCount(), 1);
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    const want = try std.fs.path.join(alloc, &.{ s.b.path, "b.txt" });
    defer alloc.free(want);
    try testz.expectEqualStr(path, want);
}

pub fn lspWorkspaceFoldersJsonListsEveryFolderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const json = try lsp.workspaceFoldersJson(alloc, &.{
        .{ .path = "/a", .name = "a" },
        .{ .path = "/b c", .name = "say \"b\"" },
    });
    defer alloc.free(json);
    try testz.expectEqualStr(json,
        \\[{"uri":"file:///a","name":"a"},{"uri":"file:///b%20c","name":"say \"b\""}]
    );
}

pub fn editorAddAndRemoveFolderCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":addfolder ../lib<cr>")) {
        .add_folder => |p| try testz.expectEqualStr(p.?, "../lib"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":rmfolder<cr>")) {
        .remove_folder => |p| try testz.expectTrue(p == null),
        else => return error.TestUnexpectedResult,
    }
}

pub fn editorBareCommandsAskWithTheFileDialogTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    const Want = struct { line: []const u8, kind: zoe.editor.Outcome.FileDialog, force: bool = false };
    const cases = [_]Want{
        .{ .line = ":open<cr>", .kind = .open_file },
        .{ .line = ":saveas<cr>", .kind = .save_as },
        .{ .line = ":addfolder<cr>", .kind = .add_folder },
        .{ .line = ":wsopen<cr>", .kind = .open_workspace },
        .{ .line = ":wsopen!<cr>", .kind = .open_workspace, .force = true },
    };
    for (cases) |c| {
        switch (try keys.feed(&ed, c.line)) {
            .file_dialog => |fd| {
                try testz.expectEqual(fd.kind, c.kind);
                try testz.expectEqual(fd.force, c.force);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // With a path they are the commands they stand for.
    switch (try keys.feed(&ed, ":open notes.md<cr>")) {
        .edit => |p| try testz.expectEqualStr(p.?, "notes.md"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":saveas out.md<cr>")) {
        .write => |w| try testz.expectEqualStr(w.path.?, "out.md"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":wsopen! x.zoe-workspace<cr>")) {
        .ws_open => |o| {
            try testz.expectEqualStr(o.path, "x.zoe-workspace");
            try testz.expectTrue(o.force);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── Auto-indent ─────────────────────────────────────────────────────────

pub fn autoIndentEnterKeepsTheIndentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "    foo", "A<cr>bar<esc>", "    foo\n    bar");
    // Tabs are copied as tabs.
    try expectEdit(alloc, "\tfoo", "A<cr>bar<esc>", "\tfoo\n\tbar");
}

pub fn autoIndentEnterAfterAnOpenerGoesALevelInTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "fn x() {", "A<cr>y<esc>", "fn x() {\n    y");
    try expectEdit(alloc, "  call(", "A<cr>y<esc>", "  call(\n      y");
}

pub fn autoIndentEnterBetweenAPairSplitsItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `{|}`: the closer goes onto its own line at the outer indent, the
    // caret onto an indented blank line between.
    try expectEdit(alloc, "{}", "a<cr>x<esc>", "{\n    x\n}");
    try expectEdit(alloc, "  f()", "$i<cr>x<esc>", "  f(\n      x\n  )");
}

pub fn autoIndentEnterDropsBlanksAroundTheBreakTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Blanks before the caret would be trailing whitespace; blanks after
    // it would sit between the new indent and the text.
    try expectEdit(alloc, "a   b", "lli<cr><esc>", "a\nb");
}

pub fn autoIndentEscapeTakesAnUnusedIndentBackTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "    foo", "A<cr><esc>", "    foo\n");
    try expectEdit(alloc, "    foo", "o<esc>", "    foo\n");
    // Something typed on it keeps it, even if it was deleted again.
    try expectEdit(alloc, "    foo", "A<cr>x<bs><esc>", "    foo\n    ");
}

pub fn autoIndentEnterOnABlankLineLeavesItEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "    foo", "A<cr><cr>bar<esc>", "    foo\n\n    bar");
}

pub fn autoIndentOpenLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "  a", "ob<esc>", "  a\n  b");
    try expectEdit(alloc, "  a", "Ob<esc>", "  b\n  a");
    // `o` under an opener, and `O` over a closer, land inside the block.
    try expectEdit(alloc, "if x {", "oy<esc>", "if x {\n    y");
    try expectEdit(alloc, "{\n}", "jOy<esc>", "{\n    y\n}");
}

pub fn autoIndentColonOpensABlockOnlyWhereTheLanguageSaysTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "if x:", "A<cr>y<esc>", "if x:\ny");

    var ed = try Editor.initFromText(alloc, "if x:", null);
    defer ed.deinit();
    ed.colon_block = true;
    _ = try keys.feed(&ed, "A<cr>y<esc>");
    try expectText(alloc, ed.buf, "if x:\n    y");
}

pub fn autoIndentCloserLinesUpWithItsOpenerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "fn {\n    a", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "GA<cr>");
    try expectText(alloc, ed.buf, "fn {\n    a\n    ");
    try typeKeys(&ed, "}");
    try expectText(alloc, ed.buf, "fn {\n    a\n}");
}

pub fn autoIndentOffIsABareNewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "    foo {", ":set autoindent=off<cr>A<cr>bar<esc>", "    foo {\nbar");
}

// ─── Auto-close ──────────────────────────────────────────────────────────

/// Types `text` one character at a time, the way keystrokes arrive.
/// Auto-close only acts on a single typed character; a run fed as one
/// chunk (an IME commit) goes in as it is.
fn typeKeys(ed: *Editor, text: []const u8) !void {
    for (text) |c| _ = try ed.feedText(&.{c});
}

pub fn autoCloseTypesThePartnerAndStepsOverItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    try typeKeys(&ed, "(");
    try expectText(alloc, ed.buf, "()");
    try testz.expectEqual(ed.cursor, 1);
    // The typed closer steps over the one auto-close put there.
    try typeKeys(&ed, "x)");
    try expectText(alloc, ed.buf, "(x)");
    try testz.expectEqual(ed.cursor, 3);
    // Nested pairs each step over their own closer.
    try typeKeys(&ed, " {[");
    try typeKeys(&ed, "]}");
    try expectText(alloc, ed.buf, "(x) {[]}");
    try testz.expectEqual(ed.cursor, 8);
}

pub fn autoCloseLeavesAnOpenerBeforeAWordAloneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    try typeKeys(&ed, "(");
    try expectText(alloc, ed.buf, "(foo");
}

pub fn autoCloseNeverStepsOverAClosingBracketItDidNotTypeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, ")", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    try typeKeys(&ed, ")");
    try expectText(alloc, ed.buf, "))");
}

pub fn autoCloseBackspaceTakesBothHalvesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    try typeKeys(&ed, "[");
    _ = try keys.feed(&ed, "<bs>");
    try expectText(alloc, ed.buf, "");
}

pub fn autoCloseQuotesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i");
    try typeKeys(&ed, "\"ab\"");
    try expectText(alloc, ed.buf, "\"ab\"");
    try testz.expectEqual(ed.cursor, 4);

    // Not straight after a word character: an apostrophe.
    var word = try Editor.initFromText(alloc, "don", null);
    defer word.deinit();
    _ = try keys.feed(&word, "A");
    try typeKeys(&word, "'");
    try expectText(alloc, word.buf, "don'");

    // An odd number of them before the caret: this one closes a string.
    var open = try Editor.initFromText(alloc, "x = \"ab", null);
    defer open.deinit();
    _ = try keys.feed(&open, "A");
    try typeKeys(&open, "\"");
    try expectText(alloc, open.buf, "x = \"ab\"");
}

pub fn autoCloseWrapsASelectModeSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "foo", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A<s-left><s-left><s-left>");
    try typeKeys(&ed, "(");
    try expectText(alloc, ed.buf, "(foo)");
    // Still selected, on the text inside.
    try testz.expectEqual(ed.mode, .select);
    const span = ed.selectionSpan().?;
    try testz.expectEqual(span.lo, 1);
    try testz.expectEqual(span.hi, 4);
}

pub fn autoCloseOffTypesOneCharacterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":set autoclose=off<cr>i");
    try typeKeys(&ed, "(\"");
    try expectText(alloc, ed.buf, "(\"");
}

pub fn autoCloseAndIndentTogetherTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The everyday sequence: `{`, Enter, the body.
    var ed = try Editor.initFromText(alloc, "fn f() ", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A");
    try typeKeys(&ed, "{");
    _ = try keys.feed(&ed, "<cr>body<esc>");
    try expectText(alloc, ed.buf, "fn f() {\n    body\n}");
}

// ─── Folding ─────────────────────────────────────────────────────────────

const fold_src = "fn a() {\n    one\n    two\n}\nfn b() {\n    three\n}";

pub fn foldRangesFollowIndentationTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, fold_src);
    defer buf.deinit();
    try testz.expectEqual(zoe.fold.foldEnd(&buf, 0, 4).?, 2);
    try testz.expectEqual(zoe.fold.foldEnd(&buf, 4, 4).?, 5);
    // The closing brace is back at the outer indent: no fold.
    try testz.expectTrue(zoe.fold.foldEnd(&buf, 3, 4) == null);
    try testz.expectTrue(zoe.fold.foldEnd(&buf, 1, 4) == null);
    try testz.expectTrue(zoe.fold.isFoldStart(&buf, 0, 4));
    try testz.expectFalse(zoe.fold.isFoldStart(&buf, 1, 4));
}

pub fn foldKeepsInnerBlankLinesAndDropsTrailingOnesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "a:\n    b\n\n    c\n\nd");
    defer buf.deinit();
    try testz.expectEqual(zoe.fold.foldEnd(&buf, 0, 4).?, 3);
    // A blank line belongs to the block around it.
    try testz.expectEqual(zoe.fold.foldAt(&buf, 2, 4).?, 0);
}

pub fn foldCloseMovesTheCaretOntoItsLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jzc");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 1);
    try testz.expectEqual(ed.buf.closed_folds.items[0], 0);
    try testz.expectEqual(ed.pos().line, 0);
    const hidden = ed.hiddenLines();
    try testz.expectEqual(hidden.len, 1);
    try testz.expectEqual(hidden[0].first, 1);
    try testz.expectEqual(hidden[0].last, 2);
}

pub fn foldUpAndDownStepOverAClosedFoldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jzcj");
    try testz.expectEqual(ed.pos().line, 3);
    _ = try keys.feed(&ed, "k");
    try testz.expectEqual(ed.pos().line, 0);
    _ = try keys.feed(&ed, "<down>");
    try testz.expectEqual(ed.pos().line, 3);
    _ = try keys.feed(&ed, "2k");
    try testz.expectEqual(ed.pos().line, 0);
}

pub fn foldLinewiseCommandsTakeTheWholeFoldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, fold_src, "jzcdd", "}\nfn b() {\n    three\n}");
    try expectEdit(alloc, fold_src, "jzcjdk", "fn b() {\n    three\n}");

    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jzcyy");
    try testz.expectEqualStr(ed.yank.items, "fn a() {\n    one\n    two\n");
}

pub fn foldOpenLineBelowGoesUnderTheFoldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, fold_src, ":set autoindent=off<cr>jzcox<esc>", "fn a() {\n    one\n    two\nx\n}\nfn b() {\n    three\n}");
}

pub fn foldToggleAndAllTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "za");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 1);
    _ = try keys.feed(&ed, "za");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 0);

    _ = try keys.feed(&ed, "zM");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 2);
    _ = try keys.feed(&ed, "jjj");
    try testz.expectEqual(ed.pos().line, 6);
    _ = try keys.feed(&ed, "zR");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 0);
}

pub fn foldCloseRepeatedFoldsOutwardTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src = "class A:\n    def f(self):\n        return 1\n    def g(self):\n        pass";
    var ed = try Editor.initFromText(alloc, src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jjzc");
    try testz.expectEqual(ed.pos().line, 1);
    _ = try keys.feed(&ed, "zc");
    try testz.expectEqual(ed.pos().line, 0);
    try testz.expectEqual(ed.buf.closed_folds.items.len, 2);
    // The inner fold is covered by the outer one.
    const hidden = ed.hiddenLines();
    try testz.expectEqual(hidden.len, 1);
    try testz.expectEqual(hidden[0].last, 4);
    // Opening the outer one shows the inner one still closed.
    _ = try keys.feed(&ed, "zoj");
    try testz.expectEqual(ed.pos().line, 1);
    _ = try keys.feed(&ed, "j");
    try testz.expectEqual(ed.pos().line, 3);
}

pub fn foldFollowsItsLineThroughEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "5Gzc");
    try testz.expectEqual(ed.buf.closed_folds.items[0], 4);
    _ = try keys.feed(&ed, "ggOnew<esc>");
    try testz.expectEqual(ed.buf.closed_folds.items[0], 5);
    _ = try keys.feed(&ed, "ggdd");
    try testz.expectEqual(ed.buf.closed_folds.items[0], 4);
    // Undo replays through the same calls, so the fold rides along.
    _ = try keys.feed(&ed, "u");
    try testz.expectEqual(ed.buf.closed_folds.items[0], 5);
    // Deleting the fold's own line takes it away.
    _ = try keys.feed(&ed, "6Gdd");
    try testz.expectEqual(ed.buf.closed_folds.items.len, 0);
}

pub fn foldRevealCursorOpensAFoldHidingItTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, fold_src, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "jzc");
    ed.setCursor(ed.buf.lineStart(2));
    ed.revealCursor();
    try testz.expectEqual(ed.buf.closed_folds.items.len, 0);
}

pub fn foldVisibleLineArithmeticTest(_: std.Io, _: std.mem.Allocator) !void {
    const hidden = [_]zoe.fold.Range{.{ .first = 1, .last = 2 }};
    try testz.expectEqual(zoe.fold.visibleDown(&hidden, 0, 1, 7), 3);
    try testz.expectEqual(zoe.fold.visibleDown(&hidden, 0, 10, 7), 6);
    try testz.expectEqual(zoe.fold.visibleUp(&hidden, 3, 1), 0);
    try testz.expectEqual(zoe.fold.visibleDistance(&hidden, 0, 3), 1);
    try testz.expectEqual(zoe.fold.visibleDistance(&hidden, 5, 0), 3);
    try testz.expectEqual(zoe.fold.lastOfRow(&hidden, 0), 2);
    try testz.expectEqual(zoe.fold.lastOfRow(&hidden, 3), 3);
}

pub fn layoutRowMapSkipsHiddenLinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var map: std.ArrayList(zoe.render.RowView) = .empty;
    defer map.deinit(alloc);
    const lines = TestLines{ .lines = &.{ "a {", "  b", "  c", "}", "d" } };
    const hidden = [_]zoe.fold.Range{.{ .first = 1, .last = 2 }};
    try zoe.render.layoutRowMap(alloc, &map, lines, 0, 0, 0, 3, 5, false, wrap_opts, &hidden);
    try testz.expectEqual(map.items[0].line, 0);
    try testz.expectEqual(map.items[1].line, 3);
    try testz.expectEqual(map.items[2].line, 4);

    try zoe.render.layoutRowMap(alloc, &map, lines, 0, 0, 0, 3, 5, true, wrap_opts, &hidden);
    try testz.expectEqual(map.items[1].line, 3);
}

pub fn editorConfigTogglesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc, "config = { auto_indent = false, auto_close = false, fold_column = false }");
    defer cfg.deinit();
    try testz.expectFalse(cfg.auto_indent);
    try testz.expectFalse(cfg.auto_close);
    try testz.expectFalse(cfg.fold_column);

    var dflt = try parseConf(alloc, "config = {}");
    defer dflt.deinit();
    try testz.expectTrue(dflt.auto_indent);
    try testz.expectTrue(dflt.auto_close);
    try testz.expectTrue(dflt.fold_column);
}

pub fn startModeConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc, "config = { start_mode = \"insert\" }");
    defer cfg.deinit();
    try testz.expectEqual(cfg.start_mode, .insert);
    try testz.expectEqual(cfg.start_mode.mode(), .insert);

    // Anything else is ignored and the default stands.
    var bad = try parseConf(alloc, "config = { start_mode = \"visual\" }");
    defer bad.deinit();
    try testz.expectEqual(bad.start_mode, .normal);
}

/// `:e` (`loadText`) opens the new file in `start_mode`.
pub fn loadTextOpensInStartModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one", null);
    defer ed.deinit();
    ed.start_mode = .insert;
    try ed.loadText("two", null);
    try testz.expectEqual(ed.mode, .insert);
    _ = try keys.feed(&ed, "x");
    try expectText(alloc, ed.buf, "xtwo");
}

// ─── :s and ranges ──────────────────────────────────────────────────────

const substitute = zoe.substitute;

pub fn substituteRangeAddressesTest(_: std.Io, _: std.mem.Allocator) !void {
    const ctx: substitute.Context = .{ .current = 4, .last = 9, .visual = .{ .first = 2, .last = 6 } };

    var p = substitute.parseRange("%s/a/b/", ctx);
    try testz.expectEqual(p.range.?.first, 0);
    try testz.expectEqual(p.range.?.last, 9);
    try testz.expectTrue(p.explicit);
    try testz.expectEqualStr(p.rest, "s/a/b/");

    p = substitute.parseRange("3,$s", ctx);
    try testz.expectEqual(p.range.?.first, 2);
    try testz.expectEqual(p.range.?.last, 9);

    p = substitute.parseRange(".,+2", ctx);
    try testz.expectEqual(p.range.?.first, 4);
    try testz.expectEqual(p.range.?.last, 6);
    try testz.expectEqualStr(p.rest, "");

    p = substitute.parseRange("'<,'>s", ctx);
    try testz.expectEqual(p.range.?.first, 2);
    try testz.expectEqual(p.range.?.last, 6);
    try testz.expectTrue(p.explicit);

    // Backwards is turned round; offsets stack; a bare `-` is one.
    p = substitute.parseRange("$-1,2", ctx);
    try testz.expectEqual(p.range.?.first, 1);
    try testz.expectEqual(p.range.?.last, 8);
    p = substitute.parseRange("-", ctx);
    try testz.expectEqual(p.range.?.first, 3);
    try testz.expectFalse(p.explicit);

    // No address: no range, the whole line is the command.
    p = substitute.parseRange("set wrap", ctx);
    try testz.expectEqual(p.range, null);
    try testz.expectEqualStr(p.rest, "set wrap");
}

pub fn substituteRangeErrorsAreKeptNotReturnedTest(_: std.Io, _: std.mem.Allocator) !void {
    const ctx: substitute.Context = .{ .current = 0, .last = 4 };
    var p = substitute.parseRange("1,99s/a/b/", ctx);
    try testz.expectEqual(p.err.?, .invalid_range);
    try testz.expectEqualStr(p.rest, "s/a/b/");
    p = substitute.parseRange("'<,'>s/a/b/", ctx);
    try testz.expectEqual(p.err.?, .mark_not_set);
}

pub fn substituteCommandNameTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(substitute.commandArg("s/a/b/").?, "/a/b/");
    try testz.expectEqualStr(substitute.commandArg("substitute#a#b#").?, "#a#b#");
    try testz.expectEqualStr(substitute.commandArg(" s/a/b/").?, "/a/b/");
    try testz.expectEqualStr(substitute.commandArg("s").?, "");
    try testz.expectEqual(substitute.commandArg("set"), null);
    try testz.expectEqual(substitute.commandArg("sp"), null);
    try testz.expectEqual(substitute.commandArg("split"), null);
    try testz.expectEqual(substitute.commandArg("shell"), null);
}

pub fn substituteParsesEscapesAndFlagsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var c = try substitute.parse(alloc, "/a\\/b\\n/x\\/y/gI");
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.pat, "a/b\n");
    try testz.expectEqualStr(c.rep, "x\\/y");
    try testz.expectTrue(c.global);
    try testz.expectEqual(c.case, .exact);

    // No closing delimiter: the replacement runs to the end, or is empty.
    var d = try substitute.parse(alloc, "#foo#bar");
    defer d.deinit(alloc);
    try testz.expectEqualStr(d.rep, "bar");
    var e = try substitute.parse(alloc, "/foo");
    defer e.deinit(alloc);
    try testz.expectEqualStr(e.rep, "");

    try testz.expectError(substitute.parse(alloc, "/a/b/gc"), error.TrailingCharacters);
    try testz.expectError(substitute.parse(alloc, "xaxbx"), error.BadDelimiter);
}

pub fn substituteExpandsAmpersandAndEscapesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try substitute.expand(alloc, &out, "[&] \\& \\\\ \\/ \\r\\t \\q", '/', "hit");
    try testz.expectEqualStr(out.items, "[hit] & \\ / \n\t \\q");
}

pub fn editorSubstituteCurrentLineFirstMatchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "aa aa\naa", ":s/aa/b/<cr>", "b aa\naa");
    try expectEdit(alloc, "aa aa\naa", ":s/aa/b/g<cr>", "b b\naa");
    try expectEdit(alloc, "aa aa\naa", ":%s/aa/b/g<cr>", "b b\nb");
    // `&` is the match; smartcase finds both cases.
    try expectEdit(alloc, "Foo foo", ":s/foo/<lt>&>/g<cr>", "<Foo> <foo>");
}

pub fn editorSubstituteRangesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "x\nx\nx\nx", ":2,3s/x/y/<cr>", "x\ny\ny\nx");
    try expectEdit(alloc, "x\nx\nx\nx", "j:.,$s/x/y/<cr>", "x\ny\ny\ny");
    // From visual mode the line starts with `'<,'>`.
    try expectEdit(alloc, "x\nx\nx\nx", "jVj:s/x/y/<cr>", "x\ny\ny\nx");
}

pub fn editorSubstituteNewlinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `\r` splits a line; `\n` in the pattern joins them.
    try expectEdit(alloc, "a,b,c", ":s/,/\\r/g<cr>", "a\nb\nc");
    try expectEdit(alloc, "a\nb\nc", ":%s/\\n/+/g<cr>", "a+b+c");
}

pub fn editorSubstituteIsOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\na\na", ":%s/a/b/<cr>u", "a\na\na");
}

pub fn editorSubstituteReportsAndRepeatsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two\none\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":%s/one/1/<cr>");
    try testz.expectEqualStr(ed.status.items, "2 substitutions on 2 lines");
    // The cursor ends on the last line changed.
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);

    _ = try keys.feed(&ed, ":s/nope/x/<cr>");
    try testz.expectEqualStr(ed.status.items, "E486: Pattern not found: nope");

    // A bare `:s` repeats the last one; an empty pattern is the search's.
    try ed.loadText("one\none", null);
    _ = try keys.feed(&ed, ":%s/one/1/<cr>");
    try ed.loadText("one\none", null);
    _ = try keys.feed(&ed, "j:s<cr>");
    try expectText(alloc, ed.buf, "one\n1");
    _ = try keys.feed(&ed, "/one<cr>:%s//2/<cr>");
    try expectText(alloc, ed.buf, "2\n1");
}

pub fn editorSubstituteRangeErrorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":1,9s/a/b/<cr>");
    try testz.expectEqualStr(ed.status.items, "E16: Invalid range");
    _ = try keys.feed(&ed, ":'<lt>,'>s/a/b/<cr>");
    try testz.expectEqualStr(ed.status.items, "E20: Mark not set");
    // A plain out-of-range line jump still clamps, as before.
    _ = try keys.feed(&ed, ":99<cr>");
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);
    try expectText(alloc, ed.buf, "a\nb");
}

// ─── Find widget ────────────────────────────────────────────────────────

pub fn findWidgetFindsIncrementallyAndStepsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "cat dog cat dog cat", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "<c-f>");
    try testz.expectEqual(ed.mode, .find);
    _ = try keys.feed(&ed, "dog");
    try testz.expectEqual(ed.cursor, 4);
    var n = ed.findCount(100);
    try testz.expectEqual(n.index, 1);
    try testz.expectEqual(n.total, 2);
    _ = try keys.feed(&ed, "<cr>");
    try testz.expectEqual(ed.cursor, 12);
    // Round the end and back.
    _ = try keys.feed(&ed, "<cr>");
    try testz.expectEqual(ed.cursor, 4);
    _ = try keys.feed(&ed, "<s-cr>");
    try testz.expectEqual(ed.cursor, 12);
    n = ed.findCount(100);
    try testz.expectEqual(n.index, 2);

    // Escape keeps the match and the pattern, so `n` carries on.
    _ = try keys.feed(&ed, "<esc>");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqual(ed.cursor, 12);
    _ = try keys.feed(&ed, "n");
    try testz.expectEqual(ed.cursor, 4);
}

pub fn findWidgetPrefillIsReplacedByTypingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "alpha beta", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "/alpha<cr><c-f>");
    try testz.expectEqualStr(ed.cmdline.text(), "alpha");
    try testz.expectTrue(ed.find_fresh);
    _ = try keys.feed(&ed, "be");
    try testz.expectEqualStr(ed.cmdline.text(), "be");
    try testz.expectEqual(ed.cursor, 6);

    // A word selected on one line is what to find.
    _ = try keys.feed(&ed, "<esc>0ve<c-f>");
    try testz.expectEqualStr(ed.cmdline.text(), "alpha");
    try testz.expectEqual(ed.cursor, 0);
}

pub fn findWidgetTogglesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "Cat cat category", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "<c-f>cat");
    try testz.expectEqual(ed.findCount(100).total, 3);
    _ = try keys.feed(&ed, "<a-c>");
    try testz.expectTrue(ed.find_case);
    try testz.expectEqual(ed.findCount(100).total, 2);
    _ = try keys.feed(&ed, "<a-w>");
    try testz.expectEqual(ed.findCount(100).total, 1);
    // The text a host may send with the Alt chord is dropped.
    _ = try keys.feed(&ed, "<a-c>c");
    try testz.expectEqualStr(ed.cmdline.text(), "cat");
    try testz.expectFalse(ed.find_case);
    // The toggles go with the pattern when the widget closes.
    _ = try keys.feed(&ed, "<esc>");
    try testz.expectTrue(ed.search_word);
}

pub fn findWidgetReplaceOneAndAllTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a b a b a", null);
    defer ed.deinit();
    // Ctrl+H opens on the replace field; Tab goes back to find.
    _ = try keys.feed(&ed, "<c-h>");
    try testz.expectEqual(ed.find_field, .replace);
    try testz.expectTrue(ed.find_show_replace);
    _ = try keys.feed(&ed, "<tab>a<tab>aa");
    try testz.expectEqualStr(ed.cmdline.text(), "a");
    try testz.expectEqualStr(ed.find_replace.text(), "aa");

    // On a match, Enter replaces it and moves past the replacement.
    _ = try keys.feed(&ed, "<cr>");
    try expectText(alloc, ed.buf, "aa b a b a");
    try testz.expectEqual(ed.cursor, 5);
    // Replace all takes the first replacement's two `a`s as well.
    _ = try keys.feed(&ed, "<c-a-cr>");
    try expectText(alloc, ed.buf, "aaaa b aa b aa");
    try testz.expectEqualStr(ed.status.items, "Replaced 4 occurrences");
    // Replace all is one undo step.
    _ = try keys.feed(&ed, "<esc>u");
    try expectText(alloc, ed.buf, "aa b a b a");
}

pub fn findWidgetInSelectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x\nx\nx\nx", null);
    defer ed.deinit();
    // Over a selection of several lines the widget finds inside it.
    _ = try keys.feed(&ed, "jVj<c-h>");
    try testz.expectTrue(ed.find_in_selection);
    _ = try keys.feed(&ed, "<tab>x<tab>y<c-a-cr>");
    try expectText(alloc, ed.buf, "x\ny\ny\nx");
    // Alt+L widens it back to the buffer.
    _ = try keys.feed(&ed, "<a-l><c-a-cr>");
    try expectText(alloc, ed.buf, "y\ny\ny\ny");
}

pub fn findWidgetFromInsertModeReturnsThereTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "i<c-f>two<esc>");
    try testz.expectEqual(ed.mode, .insert);
    try testz.expectEqual(ed.cursor, 4);
}

pub fn findBarLayoutAndHitTest(_: std.Io, _: std.mem.Allocator) !void {
    const findbar = zoe.findbar;
    try testz.expectEqual(findbar.layout(20, false), null);
    const l = findbar.layout(200, true).?;
    try testz.expectEqual(l.field_cols, findbar.max_field_cols);
    try testz.expectEqual(l.cols, findbar.fixed_cols + findbar.max_field_cols);
    try testz.expectEqual(l.rows, 2);
    try testz.expectEqual(findbar.hit(l, 0, 1).?, .find_field);
    try testz.expectEqual(findbar.hit(l, 1, 1).?, .replace_field);
    try testz.expectEqual(findbar.hit(l, 0, l.case_col).?, .case);
    try testz.expectEqual(findbar.hit(l, 0, l.word_col + 1).?, .word);
    try testz.expectEqual(findbar.hit(l, 0, l.close_col).?, .close);
    try testz.expectEqual(findbar.hit(l, 1, l.replace_all_col + 2).?, .replace_all);
    try testz.expectEqual(findbar.hit(l, 0, l.count_col), null);
    // Without replace the second row isn't there.
    const one = findbar.layout(200, false).?;
    try testz.expectEqual(findbar.hit(one, 1, 1), null);
    // The rightmost part ends inside the widget.
    try testz.expectTrue(l.close_col < l.cols);
}

pub fn findBarFieldScrollsToTheCaretTest(_: std.Io, _: std.mem.Allocator) !void {
    const findbar = zoe.findbar;
    try testz.expectEqual(findbar.scrollStart("abcdef", 3, 10), 0);
    try testz.expectEqual(findbar.scrollStart("abcdefghij", 10, 4), 7);
    var buf: [32]u8 = undefined;
    try testz.expectEqualStr(findbar.countText(&buf, 2, 7, 100), "2 of 7");
    try testz.expectEqualStr(findbar.countText(&buf, 0, 7, 100), "? of 7");
    try testz.expectEqualStr(findbar.countText(&buf, 1, 100, 100), "1 of 100+");
    try testz.expectEqualStr(findbar.countText(&buf, 0, 0, 100), "No results");
}

pub fn keymapCtrlHIsReplaceAndAltHIsHiddenTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .ctrl = true }).?, .replace);
    try testz.expectEqual(km.lookup(.insert, .f, .{ .ctrl = true }).?, .find);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .alt = true }).?, .toggleHidden);
}

// ── Opening a file in the zoe whose shell panel this is ─────────────────

const remote = zoe.remote;

pub fn remoteRequestRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try remote.encode(alloc, .{ .kind = .file, .path = "/src/main.zig", .line = 42, .wait = true });
    defer alloc.free(bytes);
    const req = try remote.decode(bytes);
    try testz.expectTrue(req.kind == .file);
    try testz.expectEqualStr(req.path, "/src/main.zig");
    try testz.expectEqual(req.line.?, 42);
    try testz.expectTrue(req.wait);

    const dir = try remote.encode(alloc, .{ .kind = .dir, .path = "/home/me/proj" });
    defer alloc.free(dir);
    const d = try remote.decode(dir);
    try testz.expectTrue(d.kind == .dir);
    try testz.expectTrue(d.line == null);
    try testz.expectFalse(d.wait);
}

pub fn remoteDecodeRefusesMalformedRequestsTest(_: std.Io, _: std.mem.Allocator) !void {
    const bad = [_][]const u8{
        // A relative path would be resolved against the wrong cwd.
        "file\x00\x000\x00src/main.zig",
        "tab\x00\x000\x00/x",
        "file\x00nine\x000\x00/x",
        "file\x00\x00yes\x00/x",
        "file\x00\x00",
        "file\x00\x000\x00",
    };
    for (bad) |b| {
        if (remote.decode(b)) |_| return error.TestUnexpectedSuccess else |_| {}
    }
}

const RemoteClient = struct {
    sock: []const u8,
    req: remote.Request,
    reply_buf: [128]u8 = undefined,
    answer: ?(anyerror!remote.Answer) = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *RemoteClient, alloc: std.mem.Allocator) void {
        self.answer = remote.forward(alloc, self.sock, self.req, &self.reply_buf);
        self.done.store(true, .release);
    }
};

/// The one request `server` parks next, waited for.
fn takeOne(io: std.Io, alloc: std.mem.Allocator, server: *remote.Server) !remote.Pending {
    for (0..300) |_| {
        const got = try server.take();
        defer alloc.free(got);
        if (got.len > 0) {
            try testz.expectEqual(got.len, 1);
            return got[0];
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.NoRequest;
}

pub fn remoteForwardOpensAndWaitsForTheTabTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const dir = try std.fmt.allocPrint(alloc, "remote-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const server = try remote.Server.start(alloc, io, dir, null);
    defer server.stop();

    // Plain: answered, and done.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/a.txt", .line = 3 } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        try testz.expectEqualStr(p.req.path, "/a.txt");
        try testz.expectEqual(p.req.line.?, 3);
        remote.send(p.fd, "ok\n");
        remote.close(p.fd);
        t.join();
        try testz.expectTrue((try client.answer.?) == .opened);
    }

    // `--wait`: still blocked after the answer, released by the close.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/b.txt", .wait = true } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        try testz.expectTrue(p.req.wait);
        remote.send(p.fd, "ok\n");
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        try testz.expectFalse(client.done.load(.acquire));
        remote.close(p.fd);
        t.join();
        try testz.expectTrue((try client.answer.?) == .opened);
    }

    // Refused: the reason comes back.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/c.png" } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        remote.send(p.fd, "error: not a text file\n");
        remote.close(p.fd);
        t.join();
        const answer = try client.answer.?;
        try testz.expectEqualStr(answer.refused, "not a text file");
    }
}

pub fn remoteForwardToNoOneIsUnavailableTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    if (remote.forward(alloc, "remote-test-nobody.sock", .{ .kind = .file, .path = "/a" }, &buf)) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| try testz.expectTrue(err == error.Unavailable);
}

// ── Theme picker (`applib/themepicker.zig`) ────────────────────────────────

const themepicker = zoe.themepicker;
const theme_mod = @import("applib").theme;

pub fn themePickerListsBuiltInsInOrderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const list = try themepicker.choices(alloc, &.{}, &.{}, null, "zoe.conf.lua");
    defer alloc.free(list);
    // The `window` row first, and no `config` row without a config theme.
    try testz.expectEqual(list.len, theme_mod.builtins.len + 1);
    try testz.expectEqualStr(list[0].name, "window");
    try testz.expectTrue(list[0].source == .window and list[0].theme == null);
    try testz.expectTrue(themepicker.indexOf(list, "config") == null);
    for (list[1..], theme_mod.builtins) |c, s| {
        try testz.expectEqualStr(c.name, s.name);
        try testz.expectTrue(c.origin == .built_in);
    }
    var buf: [64]u8 = undefined;
    const i = themepicker.indexOf(list, "vscode-light").?;
    try testz.expectEqualStr(themepicker.detail(&buf, &list[i]), "light");
}

pub fn themePickerConfigThemesTakeOverByNameTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const shared = [_]theme_mod.Custom{
        .{ .name = "nord", .base = "nord" },
        .{ .name = "mine", .base = "github-light" },
        // Its base chain never reaches a built-in: left out.
        .{ .name = "lost", .base = "nowhere" },
    };
    const own = [_]theme_mod.Custom{
        .{ .name = "mine", .base = "dracula" },
        .{ .name = "zoe-only", .base = "mine" },
    };
    const list = try themepicker.choices(alloc, &shared, &own, null, "zoe.conf.lua");
    defer alloc.free(list);

    // The `window` row, the built-ins, `mine` and `zoe-only`.
    try testz.expectEqual(list.len, theme_mod.builtins.len + 3);
    try testz.expectTrue(themepicker.indexOf(list, "lost") == null);

    // A shadowed built-in keeps its place under the config's origin.
    const nord = themepicker.indexOf(list, "nord").?;
    try testz.expectEqualStr(theme_mod.builtins[nord - 1].name, "nord");
    try testz.expectTrue(list[nord].origin == .shared);

    // `zoe.conf.lua`'s over `theme.lua`'s, at `theme.lua`'s place.
    const mine = themepicker.indexOf(list, "mine").?;
    try testz.expectEqual(mine, theme_mod.builtins.len + 1);
    try testz.expectTrue(list[mine].origin == .own);
    try testz.expectTrue(list[mine].theme.?.dark);
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(themepicker.detail(&buf, &list[mine]), "dark, zoe.conf.lua");
    try testz.expectEqual(themepicker.indexOf(list, "zoe-only").?, theme_mod.builtins.len + 2);

    // The detail column is matched, so a config's name finds its themes.
    var pl = try themepicker.paletteList(alloc, list);
    defer pl.deinit();
    _ = try pl.query.insert(alloc, "zoe.conf");
    try pl.refilter();
    try testz.expectEqual(pl.matchCount(), 2);
}

pub fn themePickerWindowAndConfigRowsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A custom named `config` (the table form of `config.theme`) or
    // `window` is not a row of its own: those names are reserved.
    const own = [_]theme_mod.Custom{
        .{ .name = "config", .base = "dracula" },
        .{ .name = "window", .base = "nord" },
    };
    const conf_theme = theme_mod.resolve("nord", &.{}).?;
    const list = try themepicker.choices(alloc, &.{}, &own, conf_theme, "zoe.conf.lua");
    defer alloc.free(list);

    try testz.expectEqual(list.len, theme_mod.builtins.len + 2);
    try testz.expectEqualStr(list[0].name, "window");
    try testz.expectEqualStr(list[1].name, "config");
    try testz.expectTrue(list[1].source == .config);
    try testz.expectEqualStr(list[1].theme.?.name, "nord");

    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(themepicker.detail(&buf, &list[0]), "follow the window's theme");
    try testz.expectEqualStr(themepicker.detail(&buf, &list[1]), "dark, zoe.conf.lua: nord");

    // The cursor starts on the row the theme showing comes from, even
    // when a named row shows the same theme.
    try testz.expectEqual(themepicker.current(list, .window, "nord").?, 0);
    try testz.expectEqual(themepicker.current(list, .config, "nord").?, 1);
    try testz.expectEqualStr(list[themepicker.current(list, .named, "nord").?].name, "nord");
    try testz.expectTrue(list[themepicker.current(list, .named, "nord").?].source == .named);

    try testz.expectTrue(themepicker.Source.of("window") == .window);
    try testz.expectTrue(themepicker.Source.of("config") == .config);
    try testz.expectTrue(themepicker.Source.of("nord") == .named);
}

// ─── timers / popups ──────────────────────────────────────────────────

fn atMs(ms: i64) std.Io.Clock.Timestamp {
    return .{ .raw = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .clock = .awake };
}

/// The loop waits for the soonest armed deadline; a timer is due at or
/// after its deadline, and only while armed.
pub fn timersFoldToTheSoonestDeadlineTest(_: std.Io, _: std.mem.Allocator) !void {
    const T = zoe.timers;
    var t: T.Timers = .{};
    try testz.expectTrue(t.next() == null);
    t.at.set(.backup, atMs(500));
    t.at.set(.tab_tip, atMs(200));
    t.at.set(.disk_check, atMs(900));
    try testz.expectEqual(t.next().?.raw.nanoseconds, atMs(200).raw.nanoseconds);
    try testz.expectFalse(t.isDue(.tab_tip, atMs(199).raw));
    try testz.expectTrue(t.isDue(.tab_tip, atMs(200).raw));
    try testz.expectFalse(t.isDue(.completion, atMs(10_000).raw));
    t.disarm(.tab_tip);
    try testz.expectFalse(t.armed(.tab_tip));
    try testz.expectEqual(t.next().?.raw.nanoseconds, atMs(500).raw.nanoseconds);
    try testz.expectTrue(T.earlier(null, atMs(3)).?.raw.nanoseconds == atMs(3).raw.nanoseconds);
    try testz.expectTrue(T.earlier(atMs(2), atMs(3)).?.raw.nanoseconds == atMs(2).raw.nanoseconds);
}

/// `Popups.anyDirty` and `clearDirty` cover every popup in the set.
pub fn popupsDirtyCoversEveryPopupTest(_: std.Io, _: std.mem.Allocator) !void {
    const P = zoe.popup;
    const one: P.Popup = .{ .layer = @enumFromInt(1), .look = .flat, .init_rows = 1, .init_cols = 1, .what = "x" };
    var set: P.Popups = .{ .hover = one, .completion = one, .path_menu = one, .find_bar = one, .tab_tip = one };
    try testz.expectFalse(set.anyDirty());
    inline for (@typeInfo(P.Popups).@"struct".field_names) |name| {
        @field(set, name).dirty = true;
        try testz.expectTrue(set.anyDirty());
        set.clearDirty();
        try testz.expectFalse(set.anyDirty());
    }
}

// ─── Views: two editors over one buffer ───────────────────────────────

/// What `Ui.syncView` does for a tab: replay the journal since its mark,
/// skipping its own edits.
fn followOthers(ed: *Editor, mark: *u64) void {
    const edits = ed.buf.editsSince(mark.*) orelse {
        ed.clampToText();
        mark.* = ed.buf.edit_seq;
        return;
    };
    for (edits) |e| {
        if (e.author != ed.author) ed.followEdit(e);
    }
    mark.* = ed.buf.edit_seq;
}

/// An edit made through one view moves the other's cursor along with the
/// text around it, and leaves the editing view's own cursor where its
/// editor put it.
pub fn viewsFollowEachOthersEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const buf = try alloc.create(zoe.buffer.Buffer);
    defer alloc.destroy(buf);
    buf.* = try zoe.buffer.Buffer.initFromText(alloc, "one\ntwo\nthree\n");
    defer buf.deinit();
    buf.track_edits = true;

    var a = try Editor.initView(alloc, buf, null);
    defer a.deinit();
    a.author = 1;
    var b = try Editor.initView(alloc, buf, null);
    defer b.deinit();
    b.author = 2;
    var a_mark: u64 = 0;
    var b_mark: u64 = 0;

    // B sits on "three".
    b.moveCursorTo(8);
    // A types two lines at the top.
    _ = try keys.feed(&a, "Onew<cr>new<esc>");
    try expectText(alloc, buf, "new\nnew\none\ntwo\nthree\n");
    const a_cursor = a.cursor;
    followOthers(&a, &a_mark);
    followOthers(&b, &b_mark);
    try testz.expectEqual(a.cursor, a_cursor);
    try testz.expectEqual(b.cursor, 16);
    try testz.expectEqual(b.pos().line, 4);

    // B deletes the line A's cursor is on; A lands where it was.
    _ = try keys.feed(&b, "ggdd");
    followOthers(&a, &a_mark);
    followOthers(&b, &b_mark);
    try expectText(alloc, buf, "new\none\ntwo\nthree\n");
    try testz.expectTrue(a.cursor <= buf.len());

    // A journal dropped past a view's mark: it clamps into the text.
    b.moveCursorTo(buf.len() - 1);
    buf.clearEdits();
    _ = try keys.feed(&a, "ggdG");
    followOthers(&b, &b_mark);
    try testz.expectTrue(b.cursor <= buf.len());
}

/// Freeing an editor that borrows its buffer leaves the buffer alone.
pub fn viewEditorDoesNotFreeABorrowedBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try zoe.buffer.Buffer.initFromText(alloc, "abc");
    defer buf.deinit();
    var ed = try Editor.initView(alloc, &buf, "x.txt");
    ed.deinit();
    try testz.expectEqual(buf.len(), 3);
}

// ─── File format: line endings, save fixups, read-only (fileformat.zig) ──

const fileformat = zoe.fileformat;

pub fn fileformatDetectsEachLineEndingTest(_: std.Io, _: std.mem.Allocator) !void {
    const lf = fileformat.detect("a\nb\n", .crlf);
    try testz.expectEqual(lf.ending, .lf);
    try testz.expectFalse(lf.mixed);

    const crlf = fileformat.detect("a\r\nb\r\n", .lf);
    try testz.expectEqual(crlf.ending, .crlf);
    try testz.expectFalse(crlf.mixed);

    // No line break at all: nothing to go by, so the default.
    const none = fileformat.detect("abc", .crlf);
    try testz.expectEqual(none.ending, .crlf);
    try testz.expectFalse(none.mixed);
}

pub fn fileformatMixedFileTakesTheDefaultTest(_: std.Io, _: std.mem.Allocator) !void {
    // Two CRLF and one LF: not a vote. The configured default wins.
    const d = fileformat.detect("a\r\nb\r\nc\n", .lf);
    try testz.expectEqual(d.ending, .lf);
    try testz.expectTrue(d.mixed);
    const c = fileformat.detect("a\r\nb\nc\n", .crlf);
    try testz.expectEqual(c.ending, .crlf);
    try testz.expectTrue(c.mixed);
}

pub fn fileformatCrlfRoundTripsByteForByteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const file = "one\r\ntwo\r\n\r\nthree";
    const d = try fileformat.decode(alloc, file, .lf);
    defer d.deinit(alloc);
    try testz.expectEqualStr(d.text, "one\ntwo\n\nthree");
    try testz.expectEqual(d.detected.ending, .crlf);

    const back = try fileformat.encode(alloc, d.text, d.detected.ending);
    defer alloc.free(back);
    try testz.expectEqualStr(back, file);
}

pub fn fileformatLoneCarriageReturnIsTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A `\r` not followed by `\n` isn't a line ending and stays put, on
    // the way in and the way out.
    const file = "a\rb\nc\n";
    const d = try fileformat.decode(alloc, file, .lf);
    defer d.deinit(alloc);
    try testz.expectTrue(d.owned == null);
    try testz.expectEqualStr(d.text, file);
    const back = try fileformat.encode(alloc, d.text, .lf);
    defer alloc.free(back);
    try testz.expectEqualStr(back, file);
}

pub fn fileformatNoteNamesWhatIsUnusualTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(fileformat.note(&buf, .{}), "");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .crlf }), " [CRLF]");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .lf, .mixed = true }), " [mixed line endings: saving as lf]");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .crlf, .read_only = true }), " [CRLF] [RO]");
}

/// The buffer as a file would be written: in its own line ending.
fn expectFileBytes(alloc: std.mem.Allocator, ed: *Editor, want: []const u8) !void {
    const text = try ed.buf.text(alloc);
    defer alloc.free(text);
    const bytes = try fileformat.encode(alloc, text, ed.buf.format.line_ending);
    defer alloc.free(bytes);
    try testz.expectEqualStr(bytes, want);
}

pub fn crlfFileStaysCrlfThroughEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    try ed.loadText("one\r\ntwo\r\n", null);
    // The buffer never sees a `\r`.
    try expectText(alloc, ed.buf, "one\ntwo\n");
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);

    // A line opened, one joined, one split: every break comes out CRLF.
    _ = try keys.feed(&ed, "onew<esc>ggJ");
    _ = try keys.feed(&ed, "ggjO<esc>");
    try expectFileBytes(alloc, &ed, "one new\r\n\r\ntwo\r\n");
}

pub fn mixedFileNormalisesToTheDefaultTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    ed.default_line_ending = .crlf;
    try ed.loadText("a\r\nb\nc\r\n", null);
    try testz.expectTrue(ed.buf.format.mixed);
    try expectText(alloc, ed.buf, "a\nb\nc\n");
    try expectFileBytes(alloc, &ed, "a\r\nb\r\nc\r\n");
}

pub fn setFileformatConvertsAndMarksModifiedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb\n", null);
    defer ed.deinit();
    try testz.expectFalse(ed.buf.dirty);

    _ = try keys.feed(&ed, ":set ff=crlf<cr>");
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);
    try testz.expectTrue(ed.buf.dirty);
    try testz.expectEqualStr(ed.status.items, "fileformat=crlf");
    try expectFileBytes(alloc, &ed, "a\r\nb\r\n");

    // vim's names work too, and a bare `:set ff` reports.
    _ = try keys.feed(&ed, ":set ff=unix<cr>");
    try testz.expectEqual(ed.buf.format.line_ending, .lf);
    _ = try keys.feed(&ed, ":set ff<cr>");
    try testz.expectEqualStr(ed.status.items, "fileformat=lf");

    _ = try keys.feed(&ed, ":set ff=mac<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
}

pub fn reloadKeepsTheUsersFormatChoicesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    try ed.loadText("x\n", null);
    _ = try keys.feed(&ed, ":set ro<cr>:set trim=off<cr>");
    // A re-read takes the line ending from the new bytes, and keeps what
    // the user set.
    try ed.loadText("y\r\n", null);
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);
    try testz.expectTrue(ed.buf.format.read_only);
    try testz.expectEqual(ed.buf.format.trim_trailing_whitespace, false);
}

// ─── Save fixups (Editor.applySaveFixups) ───────────────────────────────

pub fn saveFixupsTrimTrailingWhitespaceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a  \nb\t\n  \nc", null);
    defer ed.deinit();
    try testz.expectTrue(try ed.applySaveFixups(.{ .trim_trailing_whitespace = true }));
    try expectText(alloc, ed.buf, "a\nb\n\nc");

    // Nothing left to trim: no change, and no empty undo step.
    try testz.expectFalse(try ed.applySaveFixups(.{ .trim_trailing_whitespace = true }));
}

pub fn saveFixupsAreOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a \nb ", null);
    defer ed.deinit();
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true, .insert_final_newline = true });
    try expectText(alloc, ed.buf, "a\nb\n");
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "a \nb ");
}

pub fn saveFixupsSpareTheLineBeingTypedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x \ny", null);
    defer ed.deinit();
    // Insert mode on line 2, a space just typed: Ctrl+S mid-word keeps
    // it, and the cursor where it was.
    _ = try keys.feed(&ed, "jA <esc>A");
    try testz.expectEqual(ed.mode, .insert);
    const before = ed.cursor;
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true });
    try expectText(alloc, ed.buf, "x\ny ");
    try testz.expectEqual(ed.cursor, before - 1);
}

pub fn saveFixupsClampTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "ab   ", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "$");
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true });
    try expectText(alloc, ed.buf, "ab");
    try testz.expectEqual(ed.cursor, 1);
}

pub fn saveFixupsFinalNewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a", null);
    defer ed.deinit();
    try testz.expectTrue(try ed.applySaveFixups(.{ .insert_final_newline = true }));
    try expectText(alloc, ed.buf, "a\n");
    // Already ends in one: left alone.
    try testz.expectFalse(try ed.applySaveFixups(.{ .insert_final_newline = true }));

    // An empty file stays empty.
    var empty = try Editor.initFromText(alloc, "", null);
    defer empty.deinit();
    try testz.expectFalse(try empty.applySaveFixups(.{ .insert_final_newline = true }));
    try testz.expectEqual(empty.buf.len(), 0);
}

pub fn setTrimAndFinalNewlineOverridePerBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":set trim=off<cr>:set finalnewline=on<cr>");
    try testz.expectEqual(ed.buf.format.trim_trailing_whitespace, false);
    try testz.expectEqual(ed.buf.format.insert_final_newline, true);
    _ = try keys.feed(&ed, ":set trim=default<cr>:set fixeol=default<cr>");
    try testz.expectTrue(ed.buf.format.trim_trailing_whitespace == null);
    try testz.expectTrue(ed.buf.format.insert_final_newline == null);
    _ = try keys.feed(&ed, ":set trim=maybe<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
}

// ─── Read-only buffers ──────────────────────────────────────────────────

pub fn readOnlyRefusesEveryEditTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\n", null);
    defer ed.deinit();
    // Fed apart: `x` yanks, and `feed` stops at the first outcome.
    _ = try keys.feed(&ed, "x");
    _ = try keys.feed(&ed, ":set ro<cr>");
    try expectText(alloc, ed.buf, "ne\ntwo\n");

    // Insert mode isn't entered at all.
    _ = try keys.feed(&ed, "i");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqualStr(ed.status.items, Editor.read_only_msg);

    // Deletes, a visual change, a paste, and undo all refuse, and leave
    // the editor in normal mode with the text as it was.
    _ = try keys.feed(&ed, "dd");
    _ = try keys.feed(&ed, "vlc");
    try testz.expectEqual(ed.mode, .normal);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "ne\ntwo\n");
    try testz.expectEqualStr(ed.status.items, Editor.read_only_msg);
    try testz.expectError(ed.putText("z", true), error.ReadOnly);

    // Back to editable, and the undo history survived the refusal.
    _ = try keys.feed(&ed, ":set noro<cr>u");
    try expectText(alloc, ed.buf, "one\ntwo\n");
}

pub fn readOnlyStillMovesAndYanksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two\n", null);
    defer ed.deinit();
    ed.buf.format.read_only = true;
    _ = try keys.feed(&ed, "w");
    try testz.expectEqual(ed.cursor, 4);
    switch (try keys.feed(&ed, "yw")) {
        .set_clipboard => |t| try testz.expectEqualStr(t, "two"),
        else => try testz.fail(),
    }
}

pub fn readOnlyWriteNeedsBangTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", "f.txt");
    defer ed.deinit();
    _ = try keys.feed(&ed, ":set readonly=on<cr>");

    switch (try keys.feed(&ed, ":w<cr>")) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectEqualStr(ed.status.items, Editor.read_only_write_msg);
    switch (try keys.feed(&ed, ":w!<cr>")) {
        .write => |w| {
            try testz.expectTrue(w.path == null);
            try testz.expectTrue(w.force);
        },
        else => try testz.fail(),
    }
    // `:w <name>` writes a copy, which is allowed.
    switch (try keys.feed(&ed, ":w copy.txt<cr>")) {
        .write => |w| try testz.expectEqualStr(w.path.?, "copy.txt"),
        else => try testz.fail(),
    }
    // An untouched read-only buffer: `:wq` / `:x` just quit.
    switch (try keys.feed(&ed, ":x<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn viewCommandTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":view other.txt<cr>")) {
        .view => |p| try testz.expectEqualStr(p, "other.txt"),
        else => try testz.fail(),
    }
    try testz.expectFalse(ed.buf.format.read_only);
    // Bare: this buffer.
    _ = try keys.feed(&ed, ":view<cr>");
    try testz.expectTrue(ed.buf.format.read_only);
}

// ─── :wa / :qa / :wqa ───────────────────────────────────────────────────

pub fn allBufferCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // Modified: `:qa` still gets through -- the UI checks every buffer.
    _ = try keys.feed(&ed, "iy<esc>");

    for ([_][]const u8{ ":wa<cr>", ":wall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .write_all => {},
        else => try testz.fail(),
    };
    for ([_][]const u8{ ":qa<cr>", ":qall<cr>", ":quitall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .quit_all => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    };
    switch (try keys.feed(&ed, ":qa!<cr>")) {
        .quit_all => |q| try testz.expectTrue(q.force),
        else => try testz.fail(),
    }
    for ([_][]const u8{ ":wqa<cr>", ":wqall<cr>", ":xa<cr>", ":xall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .write_quit_all => {},
        else => try testz.fail(),
    };
}

// ─── config: line_ending, trim, final newline, language_settings ────────

pub fn fileFormatConfigDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc, "config = {}");
    defer cfg.deinit();
    try testz.expectEqual(cfg.line_ending, .lf);
    try testz.expectTrue(cfg.trim_trailing_whitespace);
    try testz.expectFalse(cfg.insert_final_newline);
    // Markdown keeps its two-space line breaks; everything else trims.
    try testz.expectFalse(cfg.saveFixups("markdown").trim_trailing_whitespace);
    try testz.expectTrue(cfg.saveFixups("zig").trim_trailing_whitespace);
    try testz.expectTrue(cfg.saveFixups(null).trim_trailing_whitespace);
}

pub fn fileFormatConfigParsesAndMergesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = {
        \\  line_ending = "crlf",
        \\  trim_trailing_whitespace = false,
        \\  insert_final_newline = true,
        \\  language_settings = {
        \\    markdown = { insert_final_newline = false },
        \\    zig = { trim_trailing_whitespace = true },
        \\  },
        \\}
    );
    defer cfg.deinit();
    try testz.expectEqual(cfg.line_ending, .crlf);

    // Global, with nothing for the language.
    const py = cfg.saveFixups("python");
    try testz.expectFalse(py.trim_trailing_whitespace);
    try testz.expectTrue(py.insert_final_newline);
    // A language turning one back on.
    try testz.expectTrue(cfg.saveFixups("zig").trim_trailing_whitespace);
    // Merged over the built-in markdown entry: its trim stays off.
    const md = cfg.saveFixups("markdown");
    try testz.expectFalse(md.trim_trailing_whitespace);
    try testz.expectFalse(md.insert_final_newline);
}

pub fn fileFormatConfigIgnoresBadValuesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { line_ending = "cr", language_settings = { markdown = 3 } }
    );
    defer cfg.deinit();
    try testz.expectEqual(cfg.line_ending, .lf);
    try testz.expectFalse(cfg.saveFixups("markdown").trim_trailing_whitespace);
}

// ─── Find in files (grepsearch.zig, greppopup.zig) ──────────────────────

const grepsearch = zoe.grepsearch;
const greppopup = zoe.greppopup;
const glyphwire = @import("glyphwire");
const grep_syntax = @import("applib").syntax;

fn expectArgv(got: []const []const u8, want: []const []const u8) !void {
    try testz.expectEqual(got.len, want.len);
    for (got, want) |g, w| try testz.expectEqualStr(g, w);
}

pub fn grepArgvDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const a = try grepsearch.argv(alloc, "foo", .{}, &.{});
    defer alloc.free(a);
    try expectArgv(a, &.{ "rg", "--json", "--smart-case", "--sort", "path", "--", "foo" });
}

pub fn grepArgvOptionsAndPathsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A pattern starting with `-` stays a pattern: it comes after `--`.
    const a = try grepsearch.argv(alloc, "-x", .{ .fixed = true, .case = .insensitive }, &.{ "/a", "/b" });
    defer alloc.free(a);
    try expectArgv(a, &.{ "rg", "--json", "--ignore-case", "--fixed-strings", "--sort", "path", "--", "-x", "/a", "/b" });
}

pub fn grepCaseCyclesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(grepsearch.Case.smart.next(), .sensitive);
    try testz.expectEqual(grepsearch.Case.sensitive.next(), .insensitive);
    try testz.expectEqual(grepsearch.Case.insensitive.next(), .smart);
}

pub fn grepResultsRowPerMatchLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var p = grepsearch.rg.Parser.init(alloc, null);
    defer p.deinit();
    const lines = [_][]const u8{
        \\{"type":"begin","data":{"path":{"text":"a.zig"}}}
        ,
        \\{"type":"match","data":{"path":{"text":"a.zig"},"lines":{"text":"  const foo = 1;\n"},"line_number":3,"submatches":[{"match":{"text":"foo"},"start":8,"end":11}]}}
        ,
        \\{"type":"match","data":{"path":{"text":"a.zig"},"lines":{"text":"foo()\n"},"line_number":9,"submatches":[{"match":{"text":"foo"},"start":0,"end":3}]}}
        ,
        \\{"type":"end","data":{"path":{"text":"a.zig"}}}
        ,
        \\{"type":"begin","data":{"path":{"text":"b.zig"}}}
        ,
        \\{"type":"match","data":{"path":{"text":"b.zig"},"lines":{"text":"x foo\n"},"line_number":1,"submatches":[{"match":{"text":"foo"},"start":2,"end":5}]}}
        ,
        \\{"type":"end","data":{"path":{"text":"b.zig"}}}
    };
    for (lines) |l| try p.feedLine(l);
    try p.finish();
    const files = try p.take();
    defer alloc.free(files);

    var r: grepsearch.Results = .{};
    defer r.deinit(alloc);
    try r.append(alloc, files);
    try testz.expectEqual(r.count(), 3);
    const h1 = r.hit(1).?;
    try testz.expectEqualStr(h1.path, "a.zig");
    try testz.expectEqual(h1.line.number, 9);
    const h2 = r.hit(2).?;
    try testz.expectEqualStr(h2.path, "b.zig");
    try testz.expectTrue(r.hit(3) == null);

    r.clear(alloc);
    try testz.expectEqual(r.count(), 0);
}

pub fn grepDisplayPathTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(greppopup.displayPath("/w/src/a.zig", "/w"), "src/a.zig");
    try testz.expectEqualStr(greppopup.displayPath("src/a.zig", "/w"), "src/a.zig");
    // A sibling sharing the prefix isn't under it.
    try testz.expectEqualStr(greppopup.displayPath("/wx/a.zig", "/w"), "/wx/a.zig");
}

/// The text of `runs`, joined.
fn joinRuns(alloc: std.mem.Allocator, runs: []const glyphwire.client.Client.Span) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (runs) |r| try out.appendSlice(alloc, r.text);
    return out.toOwnedSlice(alloc);
}

pub fn grepPreviewRunsExpandTabsAndMarkMatchesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var runs: std.ArrayList(glyphwire.client.Client.Span) = .empty;
    defer runs.deinit(alloc);

    const red = glyphwire.Color.role(.diag_error);
    const fg = glyphwire.Color.role(.fg);
    const mbg = glyphwire.Color.role(.match_bg);
    // `\tfoo bar`: a keyword span over `foo`, the match over `bar`.
    const spans = [_]grep_syntax.Span{.{ .start = 1, .end = 4, .color = red }};
    const matches = [_]grepsearch.rg.Range{.{ .start = 5, .end = 8 }};
    try greppopup.previewRuns(alloc, arena.allocator(), "\tfoo bar", &spans, &matches, 4, fg, mbg, &runs);

    const text = try joinRuns(alloc, runs.items);
    defer alloc.free(text);
    try testz.expectEqualStr(text, "    foo bar");
    try testz.expectEqual(runs.items.len, 4);
    try testz.expectTrue(runs.items[1].fg.?.eql(red));
    try testz.expectEqualStr(runs.items[3].text, "bar");
    try testz.expectTrue(runs.items[3].bg.?.eql(mbg));
    try testz.expectTrue(runs.items[2].bg == null);
}

pub fn grepPreviewRunsDrawControlBytesAsSpacesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var runs: std.ArrayList(glyphwire.client.Client.Span) = .empty;
    defer runs.deinit(alloc);
    const fg = glyphwire.Color.role(.fg);
    try greppopup.previewRuns(alloc, arena.allocator(), "a\x01b", &.{}, &.{}, 4, fg, fg, &runs);
    const text = try joinRuns(alloc, runs.items);
    defer alloc.free(text);
    try testz.expectEqualStr(text, "a b");
}

/// The background search end to end: real ripgrep, its reader thread,
/// results taken until done. Skipped without `rg` on PATH.
pub fn grepSearchRunsRipgrepTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir = try std.fmt.allocPrint(alloc, "/tmp/zoe-grep-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};
    const a_path = try std.fmt.allocPrint(alloc, "{s}/a.txt", .{dir});
    defer alloc.free(a_path);
    const b_path = try std.fmt.allocPrint(alloc, "{s}/b.txt", .{dir});
    defer alloc.free(b_path);
    try cwd.writeFile(io, .{ .sub_path = a_path, .data = "one needle\ntwo\nNeedle three\n" });
    try cwd.writeFile(io, .{ .sub_path = b_path, .data = "no match\n" });

    var s = grepsearch.Search.init(alloc, io, null);
    defer s.deinit();
    s.start("needle", .{}, dir, &.{}) catch |err| switch (err) {
        error.RipgrepMissing => return,
        else => return err,
    };
    var r: grepsearch.Results = .{};
    defer r.deinit(alloc);
    // Polled: there is no run loop for the reader to wake.
    var spins: usize = 0;
    while (spins < 2000) : (spins += 1) {
        const t = try s.take();
        defer alloc.free(t.files);
        try r.append(alloc, t.files);
        if (t.done) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testz.expectFalse(s.running());
    // Smart case: lowercase matches both.
    try testz.expectEqual(r.count(), 2);
    try testz.expectEqualStr(r.hit(0).?.path, "a.txt");
    try testz.expectEqual(r.hit(1).?.line.number, 3);

    // A run cancelled mid-way leaves nothing running.
    try s.start("needle", .{ .case = .sensitive }, dir, &.{});
    s.cancel();
    try testz.expectFalse(s.running());
}

pub fn pathCompleterFillsSharedPrefixThenListsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "completer");
    defer s.deinit();
    try s.file("source/a.zig", "");
    try s.file("sources/b.zig", "");
    try s.file("setup.py", "");

    var line = try @import("applib").LineEdit.init(alloc, "e so");
    defer line.deinit(alloc);
    var c: pathcomplete.Completer = .{};
    defer c.deinit();

    // Two matches sharing `source`: the line grows to it and the
    // dropdown opens on both.
    const seg: pathcomplete.Segment = .{ .seg_start = 2, .dir = s.path, .prefix = "so", .dirs_only = false };
    try testz.expectTrue(try c.complete(alloc, io, &line, seg));
    try testz.expectEqualStr(line.text(), "e source");
    try testz.expectTrue(c.isOpen());
    try testz.expectTrue(c.changed);
    try testz.expectEqual(c.menu.?.count(), 2);

    // Enter takes the pick, a directory, with its `/`.
    try testz.expectEqual(try c.accept(alloc, &line), true);
    try testz.expectEqualStr(line.text(), "e source/");
    try testz.expectFalse(c.isOpen());
}

pub fn pathCompleterOneMatchAndResyncTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "completer1");
    defer s.deinit();
    try s.file("setup.py", "");
    try s.file("src/a.zig", "");
    try s.file("scripts/b.sh", "");

    var line = try @import("applib").LineEdit.init(alloc, "cd se");
    defer line.deinit(alloc);
    var c: pathcomplete.Completer = .{};
    defer c.deinit();

    // Only directories: `setup.py` doesn't count, so nothing matches.
    try testz.expectFalse(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "se", .dirs_only = true }));
    try testz.expectFalse(c.isOpen());

    // `s` lists both directories without changing the line (they share
    // nothing past it); narrowing to `sr` re-lists one, then no segment
    // closes it.
    try line.setText(alloc, "cd s");
    try testz.expectFalse(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "s", .dirs_only = true }));
    try testz.expectEqual(c.menu.?.count(), 2);
    try c.resync(alloc, io, .{ .seg_start = 3, .dir = s.path, .prefix = "sr", .dirs_only = true });
    try testz.expectEqual(c.menu.?.count(), 1);
    try c.resync(alloc, io, null);
    try testz.expectFalse(c.isOpen());

    // One match is filled in outright.
    try testz.expectTrue(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "sc", .dirs_only = true }));
    try testz.expectEqualStr(line.text(), "cd scripts/");
}
