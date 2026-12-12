// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! How a file's bytes become a buffer's text and back: line endings,
//! and the per-file format state the buffer carries for the round trip.
//!
//! A buffer always holds `\n` line breaks. A CRLF file has the `\r` of
//! every `\r\n` stripped as it is read (`decode`) and put back as it is
//! written (`encode`), so motions, search, the parse tree and the
//! language servers never see a `\r`, and an edit -- a new line typed,
//! a line joined -- comes out in the file's own convention without the
//! editor knowing there is one. A lone `\r` not followed by `\n` is text
//! and stays exactly where it is.
//!
//! A file that mixes the two takes the configured default
//! (`config.line_ending`, LF unless set) rather than guessing from a
//! count: every line is written that way on save, and the open reports
//! the mix so the normalisation isn't silent. `:set ff=lf|crlf`
//! converts a file deliberately.
//!
//! Pure: bytes in, bytes out, no IO, so `tests/zoe_files_tests.zig` drives it
//! directly.

const std = @import("std");

pub const LineEnding = enum {
    lf,
    crlf,

    pub fn bytes(self: LineEnding) []const u8 {
        return switch (self) {
            .lf => "\n",
            .crlf => "\r\n",
        };
    }

    /// The spelling `:set ff=` and the status line use. `unix` / `dos`
    /// are accepted too, for fingers trained on vim.
    pub fn name(self: LineEnding) []const u8 {
        return @tagName(self);
    }

    pub fn parse(s: []const u8) ?LineEnding {
        if (std.mem.eql(u8, s, "lf") or std.mem.eql(u8, s, "unix")) return .lf;
        if (std.mem.eql(u8, s, "crlf") or std.mem.eql(u8, s, "dos")) return .crlf;
        return null;
    }
};

/// The format state a buffer carries for its file. Lives on `Buffer`, not
/// on a view, so every tab showing the file agrees on it.
pub const Format = struct {
    /// What `encode` writes each `\n` as.
    line_ending: LineEnding = .lf,
    /// The file mixed CRLF and LF when it was read; `line_ending` is the
    /// configured default, and the first save normalises it.
    mixed: bool = false,
    /// No edits at all: `Buffer.insert` / `delete` refuse with
    /// `error.ReadOnly`. Set by `zoe -R`, `:view`, `:set ro`, or opening
    /// a file the user can't write.
    read_only: bool = false,
    /// `:set trim=…` / `:set fixeol=…` on this buffer, overriding the
    /// language's and the global setting. Null follows the config.
    trim_trailing_whitespace: ?bool = null,
    insert_final_newline: ?bool = null,
};

/// What `detect` found.
pub const Detected = struct {
    ending: LineEnding,
    mixed: bool,
};

/// The line ending `bytes` use: CRLF if every line break is one, LF if
/// none is, and `default` for a file with no line break at all or one
/// that mixes them (`mixed` set).
pub fn detect(bytes: []const u8, default: LineEnding) Detected {
    var crlf: usize = 0;
    var lf: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, bytes, i, '\n')) |at| : (i = at + 1) {
        if (at > 0 and bytes[at - 1] == '\r') crlf += 1 else lf += 1;
        // Both seen: nothing further can change the answer.
        if (crlf > 0 and lf > 0) return .{ .ending = default, .mixed = true };
    }
    if (crlf > 0) return .{ .ending = .crlf, .mixed = false };
    if (lf > 0) return .{ .ending = .lf, .mixed = false };
    return .{ .ending = default, .mixed = false };
}

/// `bytes` with the `\r` of every `\r\n` removed, as a fresh allocation,
/// or null when there is no `\r\n` and `bytes` is already buffer text --
/// the common case, which then costs no copy.
pub fn stripCr(alloc: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, bytes, "\r\n") == null) return null;
    var out: std.ArrayList(u8) = try .initCapacity(alloc, bytes.len);
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out.appendAssumeCapacity(bytes[i]);
    }
    return try out.toOwnedSlice(alloc);
}

/// A file's bytes as buffer text, plus what they said about the format.
/// `text` is either `bytes` itself or `owned`; free `owned` when done.
pub const Decoded = struct {
    text: []const u8,
    owned: ?[]u8,
    detected: Detected,

    pub fn deinit(self: Decoded, alloc: std.mem.Allocator) void {
        if (self.owned) |o| alloc.free(o);
    }
};

pub fn decode(alloc: std.mem.Allocator, bytes: []const u8, default: LineEnding) !Decoded {
    const owned = try stripCr(alloc, bytes);
    return .{ .text = owned orelse bytes, .owned = owned, .detected = detect(bytes, default) };
}

/// Buffer text as file bytes: each `\n` written as `ending`. For LF that
/// is the text itself, copied so the caller always owns the result.
pub fn encode(alloc: std.mem.Allocator, text: []const u8, ending: LineEnding) ![]u8 {
    if (ending == .lf) return alloc.dupe(u8, text);
    const n = std.mem.count(u8, text, "\n");
    var out: std.ArrayList(u8) = try .initCapacity(alloc, text.len + n);
    errdefer out.deinit(alloc);
    for (text) |c| {
        if (c == '\n') out.appendAssumeCapacity('\r');
        out.appendAssumeCapacity(c);
    }
    return out.toOwnedSlice(alloc);
}

/// Text arriving from outside the buffer -- a paste from a Windows
/// program, say -- made into buffer text: the `\r` of each `\r\n`
/// dropped, so a CRLF file doesn't end up writing `\r\r\n`. Null when
/// there was nothing to drop.
pub const normalizeIncoming = stripCr;

/// What the open of a file says about its format, appended to the
/// `"name" 12L` status line: ` [CRLF]`, ` [mixed line endings: saving
/// as lf]`, ` [RO]`, or nothing for a plain LF file. Formatted into
/// `buf`.
pub fn note(buf: []u8, f: Format) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (f.mixed) {
        w.print(" [mixed line endings: saving as {s}]", .{f.line_ending.name()}) catch {};
    } else if (f.line_ending == .crlf) {
        w.writeAll(" [CRLF]") catch {};
    }
    if (f.read_only) w.writeAll(" [RO]") catch {};
    return w.buffered();
}

/// Whether `c` is trailing whitespace `trimTrailing` removes: spaces and
/// tabs. A form feed or a stray `\r` is left alone -- either could be
/// meant.
pub fn isTrailingSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}
