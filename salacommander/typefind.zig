// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Type to find: letters typed with no field open move the active pane's
//! cursor to the first entry starting with them. Text that would match
//! nothing is dropped rather than added, so the prefix always describes
//! where the cursor is. Space is left out of it: it's the marking key.
//!
//! `ui.zig` shows the prefix in the bar and drops it (`clear`) on every
//! action, click or wheel tick, so the next letter starts a new search.

const pane_mod = @import("pane.zig");

/// The longest prefix. Well past the point where a listing has one match
/// left.
pub const max = 64;

pub const Prefix = struct {
    buf: [max]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Prefix) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn isEmpty(self: *const Prefix) bool {
        return self.len == 0;
    }

    /// Adds what of `typed` still matches something in `p`, moving its
    /// cursor along. False when the prefix is still empty after it.
    pub fn extend(self: *Prefix, p: *pane_mod.Pane, typed: []const u8) bool {
        for (typed) |c| {
            if (c < 0x20 or c == 0x7f or c == ' ') continue;
            if (self.len == max) break;
            self.buf[self.len] = c;
            const row = p.rowStartingWith(self.buf[0 .. self.len + 1]) orelse continue;
            self.len += 1;
            p.setCursor(row);
        }
        return self.len > 0;
    }

    /// Backspace, moving `p`'s cursor back to what the shorter prefix
    /// finds. False once it is empty, which is the same as dropping it.
    pub fn backspace(self: *Prefix, p: *pane_mod.Pane) bool {
        self.len -= 1;
        if (self.len == 0) return false;
        if (p.rowStartingWith(self.text())) |row| p.setCursor(row);
        return true;
    }

    /// Drops it. True when there was one to drop.
    pub fn clear(self: *Prefix) bool {
        if (self.len == 0) return false;
        self.len = 0;
        return true;
    }
};
