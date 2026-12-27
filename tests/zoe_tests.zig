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
const display = zoe.display;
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
const syntax = @import("applib").syntax;

const helpers = @import("zoe_helpers.zig");
const grammar_test_dir = helpers.grammar_test_dir;
const spanAt = helpers.spanAt;
const expectEdit = helpers.expectEdit;
const expectText = helpers.expectText;
const numberedLines = helpers.numberedLines;
const parseConf = helpers.parseConf;
const grammarsInstalled = helpers.grammarsInstalled;
const ScanScratch = helpers.ScanScratch;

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

pub fn truncatedCharacterIsOneReplacementCellTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const opts = zoe.display.Opts{};
    // "a" then the first two bytes of the three-byte em-dash: what the
    // caret's prefix looks like when the caret sits inside the dash.
    // That once reached `utf8Decode` short and panicked.
    const cut = "a\xe2\x80";
    try testz.expectEqual(zoe.display.width(cut, opts), 2);
    try testz.expectEqual(zoe.display.colOfByte(cut, 1, opts), 1);
    var a = try cols(alloc, cut, 0, 2, opts);
    defer a.deinit(alloc);
    try testz.expectEqualStr(a.items, "a" ++ zoe.display.replacement);

    // A lone lead byte, and a full-length sequence with a bad
    // continuation, draw as U+FFFD too rather than as raw bytes.
    try testz.expectEqual(zoe.display.width("\xe3", opts), 1);
    var b = try cols(alloc, "\xc3(x", 0, 2, opts);
    defer b.deinit(alloc);
    try testz.expectEqualStr(b.items, zoe.display.replacement ++ "x");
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

/// The sidebar's open-elsewhere pair: bound for every mode, answered by
/// the window, listed in the palette.
pub fn keymapsOpenAssociatedAndSystemTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.global, .enter, .{ .alt = true }).?, .openAssociated);
    try testz.expectEqual(km.lookup(.global, .enter, .{ .super = true }).?, .openSystem);
    for ([_]actions.Action{ .openAssociated, .openSystem }) |a| {
        try testz.expectTrue(a.isUi());
        try testz.expectTrue(a.inPalette());
    }
}

pub fn treeClickDefaultsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(actions.treeClickAction(&.{}, .{}), .none);
    try testz.expectEqual(actions.treeClickAction(&.{}, .{ .ctrl = true }), .openAssociated);
    try testz.expectEqual(actions.treeClickAction(&.{}, .{ .alt = true }), .openAssociated);
    try testz.expectEqual(actions.treeClickAction(&.{}, .{ .super = true }), .openSystem);
    try testz.expectEqual(actions.treeClickAction(&.{}, .{ .ctrl = true, .alt = true }), .openSystem);
    // Exact modifiers: an unbound combination is the plain click.
    try testz.expectEqual(actions.treeClickAction(&.{}, .{ .alt = true, .shift = true }), .none);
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

/// A combining mark shares its character's cell, so the cursor steps over
/// both and the columns after them don't move.
pub fn zoeCombiningMarkIsPartOfItsCharacterTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = "\u{30B7}\u{3099}b\n\u{3099}";
    var buf = try Buffer.initFromText(alloc, text);
    defer buf.deinit();
    try testz.expectEqual(motion.nextCodepoint(&buf, 0), 6);
    try testz.expectEqual(motion.prevCodepoint(&buf, 6), 0);
    // One that starts a line has nothing to join there.
    try testz.expectEqual(motion.nextCodepoint(&buf, 7), 8);
    try testz.expectEqual(motion.prevCodepoint(&buf, 11), 8);
    try testz.expectEqual(display.colOfByte(text[0..7], 6, .{}), 2);
    try testz.expectEqual(display.byteAtCol(text[0..7], 1, .{}), 0);
}
