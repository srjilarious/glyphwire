// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Cursor motions over a `Buffer`.
//!
//! Every function here is pure: buffer in, byte offset out, no editor
//! state touched. That split is what lets `editor.zig`'s operator-pending
//! handling (`d` + a motion) reuse the exact same code the bare motion
//! keys run -- vim's `dw` deletes to wherever `w` would have gone, and
//! here it literally does.
//!
//! Two conventions worth stating up front:
//!
//!  - **Codepoints, not bytes.** `h`/`l` and the up/down column snap step
//!    whole UTF-8 codepoints, so a cursor never lands mid-sequence, and
//!    take the combining marks after one with it: they share its cell,
//!    so a cursor between the two would have nowhere to show.
//!  - **`allow_eol`.** Normal mode puts the cursor *on* a character, so
//!    the rightmost legal offset is the line's last codepoint. Insert
//!    mode and operator-pending `$` go one further, to the newline
//!    itself. Callers pass which they want rather than there being two
//!    copies of each motion.

const std = @import("std");
const glyphwire = @import("glyphwire");
const Buffer = @import("buffer.zig").Buffer;

/// vim's three character classes. Bytes >= 0x80 are all `word`, so a run
/// of CJK or accented text is one word rather than one word per byte --
/// close enough to vim's per-script classes for `w`/`b`/`e` to feel right
/// without a Unicode table.
pub const CharClass = enum { blank, punct, word };

/// `big` is vim's WORD (`W`/`B`/`E`): punctuation counts as part of the
/// word, so only whitespace separates.
pub fn classOf(b: u8, big: bool) CharClass {
    if (b == ' ' or b == '\t' or b == '\n' or b == '\r') return .blank;
    if (big) return .word;
    if (b >= 0x80) return .word;
    if (std.ascii.isAlphanumeric(b) or b == '_') return .word;
    return .punct;
}

fn isContinuation(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// The line's rightmost legal cursor offset -- see the `allow_eol` note
/// in this file's header.
pub fn lineLimit(buf: *const Buffer, line: usize, allow_eol: bool) usize {
    const end = buf.lineEnd(line);
    if (allow_eol) return end;
    const start = buf.lineStart(line);
    if (end == start) return start;
    return prevCodepoint(buf, end);
}

pub fn prevCodepoint(buf: *const Buffer, off: usize) usize {
    if (off == 0) return 0;
    var i = @min(off, buf.len()) - 1;
    while (i > 0 and (isContinuation(buf.byteAt(i)) or joinsPrevious(buf, i))) i -= 1;
    return i;
}

/// Whether the codepoint at `off` is drawn in the cell of the one before
/// it: a combining mark, with something on its line to combine with.
fn joinsPrevious(buf: *const Buffer, off: usize) bool {
    if (off == 0 or off >= buf.len() or buf.byteAt(off) < 0x80) return false;
    if (buf.byteAt(off - 1) == '\n') return false;
    var bytes: [4]u8 = undefined;
    const n = @min(bytes.len, buf.len() - off);
    for (bytes[0..n], 0..) |*b, k| b.* = buf.byteAt(off + k);
    return glyphwire.joinsPrevious(bytes[0..n]);
}

pub fn nextCodepoint(buf: *const Buffer, off: usize) usize {
    const n = buf.len();
    if (off >= n) return n;
    const seq = std.unicode.utf8ByteSequenceLength(buf.byteAt(off)) catch 1;
    var i = @min(off + seq, n);
    while (joinsPrevious(buf, i)) i += std.unicode.utf8ByteSequenceLength(buf.byteAt(i)) catch 1;
    return i;
}

/// Snaps `off` back to the nearest codepoint boundary at or before it,
/// never crossing out of the line it lands in. The end of the buffer is
/// itself a boundary (and has no byte to read), which is where an
/// insert-mode cursor lands on a last line without a trailing newline.
fn snapInLine(buf: *const Buffer, line: usize, off: usize) usize {
    if (off >= buf.len()) return buf.len();
    const start = buf.lineStart(line);
    var i = off;
    while (i > start and (isContinuation(buf.byteAt(i)) or joinsPrevious(buf, i))) i -= 1;
    return i;
}

/// `h` -- stops at the line start, never wrapping to the previous line.
pub fn left(buf: *const Buffer, off: usize, count: usize) usize {
    const start = buf.lineStart(buf.lineAt(off));
    var i = @min(off, buf.len());
    var n: usize = 0;
    while (n < count and i > start) : (n += 1) i = prevCodepoint(buf, i);
    return @max(i, start);
}

/// `l` -- stops at the line's last character (or the newline when
/// `allow_eol`), never wrapping to the next line.
pub fn right(buf: *const Buffer, off: usize, count: usize, allow_eol: bool) usize {
    const limit = lineLimit(buf, buf.lineAt(off), allow_eol);
    var i = @min(off, buf.len());
    var n: usize = 0;
    while (n < count and i < limit) : (n += 1) i = nextCodepoint(buf, i);
    return @min(i, limit);
}

/// The offset `count` lines down (`j`), landing on byte column `col` --
/// the "sticky" column the editor remembers so a walk through a short
/// line and back out returns to where it started.
pub fn down(buf: *const Buffer, off: usize, count: usize, col: usize, allow_eol: bool) usize {
    const line = @min(buf.lineAt(off) + count, buf.lineCount() - 1);
    return atColumn(buf, line, col, allow_eol);
}

/// `k`.
pub fn up(buf: *const Buffer, off: usize, count: usize, col: usize, allow_eol: bool) usize {
    const line = buf.lineAt(off) -| count;
    return atColumn(buf, line, col, allow_eol);
}

/// Byte column `col` of `line`, clamped to the line and snapped to a
/// codepoint boundary.
pub fn atColumn(buf: *const Buffer, line: usize, col: usize, allow_eol: bool) usize {
    const start = buf.lineStart(line);
    const limit = lineLimit(buf, line, allow_eol);
    return snapInLine(buf, line, @min(start + col, limit));
}

/// `0`.
pub fn lineStart(buf: *const Buffer, off: usize) usize {
    return buf.lineStart(buf.lineAt(off));
}

/// `^` -- the first non-whitespace character, or the line's last legal
/// offset for an all-blank line.
pub fn firstNonBlank(buf: *const Buffer, off: usize) usize {
    const line = buf.lineAt(off);
    const start = buf.lineStart(line);
    const end = buf.lineEnd(line);
    var i = start;
    while (i < end and (buf.byteAt(i) == ' ' or buf.byteAt(i) == '\t')) i += 1;
    return @min(i, lineLimit(buf, line, false));
}

/// `$`.
pub fn lineEnd(buf: *const Buffer, off: usize, allow_eol: bool) usize {
    return lineLimit(buf, buf.lineAt(off), allow_eol);
}

/// `gg` / `G` / `:<n>` -- the first non-blank character of `line`
/// (clamped to the last line).
pub fn gotoLine(buf: *const Buffer, line: usize) usize {
    const clamped = @min(line, buf.lineCount() - 1);
    return firstNonBlank(buf, buf.lineStart(clamped));
}

/// The `[start, end)` byte span of the run of one `CharClass` around
/// `off` on its line -- vim's `iw`, and what a double-click selects: a
/// word, a punctuation run, or a run of blanks. Never crosses the line's
/// newline; `off` on the newline itself (an empty line, or past the last
/// character) is an empty span there. Byte-wise is enough: every byte of
/// a multi-byte codepoint classes as `word`, so a run never splits one.
pub fn wordAt(buf: *const Buffer, off: usize) struct { start: usize, end: usize } {
    const line = buf.lineAt(off);
    const line_start = buf.lineStart(line);
    const line_end = buf.lineEnd(line);
    if (off >= line_end) return .{ .start = line_end, .end = line_end };
    const class = classOf(buf.byteAt(off), false);
    var lo = off;
    while (lo > line_start and classOf(buf.byteAt(lo - 1), false) == class) lo -= 1;
    var hi = off + 1;
    while (hi < line_end and classOf(buf.byteAt(hi), false) == class) hi += 1;
    return .{ .start = lo, .end = hi };
}

/// Whether `off` is the start of an empty line. vim treats one as a word
/// on its own, which is why `w` stops on a blank line rather than
/// skipping the run of newlines around it.
fn isEmptyLine(buf: *const Buffer, off: usize) bool {
    if (off >= buf.len()) return false;
    if (buf.byteAt(off) != '\n') return false;
    return buf.posOf(off).col == 0;
}

/// `w` / `W`: past the current run, then past any whitespace, stopping
/// early on an empty line.
pub fn wordForward(buf: *const Buffer, off: usize, count: usize, big: bool) usize {
    var i = @min(off, buf.len());
    var n: usize = 0;
    while (n < count) : (n += 1) i = wordForwardOnce(buf, i, big);
    return i;
}

fn wordForwardOnce(buf: *const Buffer, off: usize, big: bool) usize {
    const end = buf.len();
    var i = off;
    if (i >= end) return end;

    const start_class = classOf(buf.byteAt(i), big);
    if (start_class != .blank) {
        while (i < end and classOf(buf.byteAt(i), big) == start_class) i += 1;
    } else {
        // Already on whitespace: still make progress, or a count would
        // spin in place.
        i += 1;
    }

    while (i < end) {
        if (isEmptyLine(buf, i)) return i;
        if (classOf(buf.byteAt(i), big) != .blank) break;
        i += 1;
    }
    return i;
}

/// `b` / `B`: back over whitespace, then to the start of that run.
pub fn wordBackward(buf: *const Buffer, off: usize, count: usize, big: bool) usize {
    var i = @min(off, buf.len());
    var n: usize = 0;
    while (n < count) : (n += 1) i = wordBackwardOnce(buf, i, big);
    return i;
}

fn wordBackwardOnce(buf: *const Buffer, off: usize, big: bool) usize {
    if (off == 0) return 0;
    var i = off - 1;
    while (true) {
        if (isEmptyLine(buf, i)) return i;
        if (classOf(buf.byteAt(i), big) != .blank) break;
        if (i == 0) return 0;
        i -= 1;
    }
    const c = classOf(buf.byteAt(i), big);
    while (i > 0 and classOf(buf.byteAt(i - 1), big) == c) i -= 1;
    return i;
}

/// `e` / `E`: forward to the last character of the next word. Unlike `w`
/// this always advances first, so sitting on a word's last character
/// moves to the next word rather than staying put.
pub fn wordEnd(buf: *const Buffer, off: usize, count: usize, big: bool) usize {
    var i = @min(off, buf.len());
    var n: usize = 0;
    while (n < count) : (n += 1) i = wordEndOnce(buf, i, big);
    return i;
}

fn wordEndOnce(buf: *const Buffer, off: usize, big: bool) usize {
    const end = buf.len();
    if (end == 0) return 0;
    var i = @min(off, end - 1) + 1;
    while (i < end and classOf(buf.byteAt(i), big) == .blank) i += 1;
    if (i >= end) return end - 1;

    const c = classOf(buf.byteAt(i), big);
    while (i + 1 < end and classOf(buf.byteAt(i + 1), big) == c) i += 1;
    return i;
}

/// What a subword boundary is read from. Bytes >= 0x80 count as `lower`,
/// so a multi-byte codepoint never starts a subword of its own mid-word
/// and its continuation bytes never split it.
const SubKind = enum { lower, upper, digit };

fn subKind(b: u8) SubKind {
    if (std.ascii.isUpper(b)) return .upper;
    if (std.ascii.isDigit(b)) return .digit;
    return .lower;
}

/// Whether `off` starts a subword: a word character (not `_`, which
/// separates subwords the way a blank separates words) that follows a
/// non-word character or an underscore, or that a case or digit change
/// inside the word starts -- `fooBar`, `HTTPServer` (the `S`), `v2Thing`
/// (both the `2` and the `T`).
fn isSubwordStart(buf: *const Buffer, off: usize) bool {
    const b = buf.byteAt(off);
    if (classOf(b, false) != .word or b == '_') return false;
    if (off == 0) return true;
    const prev = buf.byteAt(off - 1);
    if (classOf(prev, false) != .word or prev == '_') return true;
    const kp = subKind(prev);
    const kb = subKind(b);
    if ((kb == .digit) != (kp == .digit)) return true;
    if (kb == .upper and kp == .lower) return true;
    // The last capital of an acronym starts the word after it.
    if (kb == .upper and kp == .upper and off + 1 < buf.len()) {
        const next = buf.byteAt(off + 1);
        return classOf(next, false) == .word and next != '_' and subKind(next) == .lower;
    }
    return false;
}

/// Where Ctrl+Left / Ctrl+Right stop by subword: each subword's start,
/// the start of a punctuation run (as `w` does), and an empty line.
fn isSubwordStop(buf: *const Buffer, off: usize) bool {
    if (isEmptyLine(buf, off)) return true;
    if (isSubwordStart(buf, off)) return true;
    if (classOf(buf.byteAt(off), false) != .punct) return false;
    return off == 0 or classOf(buf.byteAt(off - 1), false) != .punct;
}

/// VS Code's word-part motion: forward to the next subword start,
/// crossing lines the way `w` does.
pub fn subwordForward(buf: *const Buffer, off: usize) usize {
    const end = buf.len();
    var i = @min(off, end);
    if (i >= end) return end;
    i += 1;
    while (i < end and !isSubwordStop(buf, i)) i += 1;
    return i;
}

/// Back to the previous subword start.
pub fn subwordBackward(buf: *const Buffer, off: usize) usize {
    var i = @min(off, buf.len());
    while (i > 0) {
        i -= 1;
        if (isSubwordStop(buf, i)) return i;
    }
    return 0;
}

/// Pulls an offset back onto a legal normal-mode position: on a
/// character, on a codepoint boundary, within its own line.
pub fn clampNormal(buf: *const Buffer, off: usize) usize {
    const capped = @min(off, buf.len());
    const line = buf.lineAt(capped);
    return snapInLine(buf, line, @min(capped, lineLimit(buf, line, false)));
}
