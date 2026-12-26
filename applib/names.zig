// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Fitting a file name or path into a column, the same way in every
//! program: cut in the middle by default, or at the end.
//!
//! Which one is the window's setting (`host.conf.lua` `name_ellipsis`),
//! read once at startup with `load`, so it also holds for programs run
//! over ssh. A program with a config file of its own can override it with
//! the same key. One value for the whole process (`ellipsis`): the shared
//! widgets (`finderpopup.zig`, `filedialog.zig`) cut names too, and every
//! caller would only hand them the same thing.

const std = @import("std");
const glyphwire = @import("glyphwire");

pub const Ellipsis = glyphwire.NameEllipsis;

/// How `fit` cuts. Set by `load`.
pub var ellipsis: Ellipsis = .middle;

/// Whether the host knows the `.ellipsis_middle` table overflow, which
/// came with the setting (protocol 0.30.0). Set by `load`.
var host_cuts_middle = false;

/// Takes the program's own setting, or else the window's. A host too old
/// to have one leaves the default.
pub fn load(client: *glyphwire.Client, own: ?Ellipsis) void {
    if (client.getDisplayOptions()) |options| {
        ellipsis = options.name_ellipsis;
        host_cuts_middle = true;
    } else |_| {}
    if (own) |mode| ellipsis = mode;
}

/// The `overflow` for a table column of names.
pub fn tableOverflow() glyphwire.TableOverflow {
    return if (ellipsis == .middle and host_cuts_middle) .ellipsis_middle else .ellipsis;
}

/// `text` cut to `cols` cells with a `…`, or `text` itself when it fits.
/// Borrows `buf`, which holds up to `text.len + 3` bytes; a `text` too
/// long for it is returned whole, for the host to clip.
pub fn fit(buf: []u8, text: []const u8, cols: usize) []const u8 {
    return fitAs(buf, text, cols, ellipsis);
}

pub fn fitAs(buf: []u8, text: []const u8, cols: usize, mode: Ellipsis) []const u8 {
    if (cols == 0) return text[0..0];
    // Not cut: there are no codepoints to cut between.
    if (!std.unicode.utf8ValidateSlice(text)) return text[0..@min(text.len, cols)];
    const c = glyphwire.cutName(text, cols, mode) orelse return text;
    return std.fmt.bufPrint(buf, "{s}\u{2026}{s}", .{ text[0..c.head], text[c.tail..] }) catch text;
}
