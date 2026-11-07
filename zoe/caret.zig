// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Who draws the caret. The host draws it in two cases, both of them
//! shapes that leave the character underneath readable: insert mode, as
//! a thin bar on the buffer layer (nvim's insert cursor), and a window
//! that has lost the keyboard, as a hollow box (every terminal's
//! convention). Every other mode is zoe's own inverted cell (see
//! `render.renderBuffer`), which is a filled block the host has no
//! equivalent for -- its `block` paints over the glyph rather than
//! inverting it -- and the host's caret is hidden.
//!
//! What was last sent is remembered so it is sent only when the answer
//! changes; `forget` makes the next sync send it afresh, which is what
//! the shell panel taking the caret and giving it back needs.

const std = @import("std");
const glyphwire = @import("glyphwire");
const editor = @import("editor.zig");

/// The shape the host should draw the caret in, or null when the caret
/// is zoe's own inverted cell.
pub fn shapeFor(has_focus: bool, mode: editor.Mode) ?glyphwire.CaretShape {
    if (!has_focus) return .box;
    if (mode == .insert or mode == .select) return .line;
    return null;
}

pub const Caret = struct {
    /// Whether the host is drawing it (`true`) or zoe is (`false`), as
    /// last sent; null when unknown and the next sync must send it.
    host: ?bool = null,
    /// The shape last asked of the host, so a mode change inside the
    /// host-drawn cases still re-sends it.
    shape: ?glyphwire.CaretShape = null,

    /// What was sent no longer stands: the shell panel took the caret.
    pub fn forget(self: *Caret) void {
        self.host = null;
    }

    /// Sends `shape` -- the host's caret on `layer`, or none -- unless it
    /// is what was last sent.
    pub fn sync(self: *Caret, client: *glyphwire.Client, layer: glyphwire.LayerHandle, shape: ?glyphwire.CaretShape) void {
        const host = shape != null;
        if (self.host == host and self.shape == shape) return;
        send(client, layer, shape) catch |err| {
            std.log.warn("zoe: can't set the caret ({t}); it may show in the wrong shape", .{err});
            return;
        };
        self.host = host;
        self.shape = shape;
    }
};

/// `shape` non-null hands the host the caret, on `layer`, in that shape;
/// null takes it back for zoe to draw.
fn send(client: *glyphwire.Client, layer: glyphwire.LayerHandle, shape: ?glyphwire.CaretShape) !void {
    if (shape) |s| {
        try client.setCaretLayer(layer);
        try client.setCaretShape(s);
        try client.setCaretVisible(true);
    } else {
        try client.setCaretVisible(false);
        try client.setCaretShape(null);
        try client.setCaretLayer(null);
    }
}
