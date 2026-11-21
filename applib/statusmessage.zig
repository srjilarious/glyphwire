// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! A one-line status message: "can't open foo: AccessDenied", "3 files
//! copied". gwmd, gw-read, salacommander and the file picker each had
//! their own `setMessage` / `clearMessage` over an allocated string; this
//! is the storage they share.
//!
//! The text lives in a fixed buffer, so setting it needs no allocator and
//! cannot fail. A message longer than `capacity` is cut at a UTF-8
//! boundary; it is shown on one row, which cuts it sooner anyway. Each app
//! keeps its own `setMessage` wrapper for the redraw flag it marks.

const std = @import("std");

pub const StatusMessage = struct {
    pub const capacity = 512;

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    /// Set, even to empty text. Separate from `len` so "" is still a
    /// message, the way a null-vs-empty string was before.
    present: bool = false,

    /// Replaces the message with `fmt` / `args`, cut to `capacity`.
    pub fn set(self: *StatusMessage, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.buf);
        // A full buffer is the only way this fails: keep what fit.
        w.print(fmt, args) catch {};
        self.len = utf8Prefix(w.buffered());
        self.present = true;
    }

    /// Drops the message. True when there was one, so the caller knows
    /// whether anything on screen changed.
    pub fn clear(self: *StatusMessage) bool {
        const was = self.present;
        self.present = false;
        self.len = 0;
        return was;
    }

    /// The message, or null when there is none. Borrowed until the next
    /// `set` or `clear`.
    pub fn text(self: *const StatusMessage) ?[]const u8 {
        return if (self.present) self.buf[0..self.len] else null;
    }
};

/// The length of the longest prefix of `bytes` that doesn't end inside a
/// UTF-8 sequence: what is left after a cut that may have landed
/// mid-character.
fn utf8Prefix(bytes: []const u8) usize {
    const end = bytes.len;
    // Back up over at most three continuation bytes to the lead byte.
    var back: usize = 0;
    while (back < 4 and end > back and bytes[end - 1 - back] & 0xC0 == 0x80) back += 1;
    if (back == end) return end;
    const lead_at = end - 1 - back;
    const want = std.unicode.utf8ByteSequenceLength(bytes[lead_at]) catch return end;
    // The sequence starting at the lead byte is whole: keep it.
    if (want == back + 1) return end;
    return lead_at;
}
