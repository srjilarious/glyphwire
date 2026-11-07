// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The host's key repeat, set per editor mode (`set_key_repeat`).
//!
//! Hold and rate mean opposite things either side of `i`. In normal and
//! visual mode a repeat is a motion -- `j`, an arrow, PageDown. In insert
//! and command mode the same key types, and a hold short enough to feel
//! instant while navigating would turn one ordinary ~100ms keystroke
//! into several characters. Both cadences are `zoe.conf.lua`'s.
//!
//! Sent on every mode change, not only when the numbers differ: the
//! message is also what stops a key held across the change from
//! repeating (`Keyboard.cancelRepeats`), and the key that needs that
//! most is `i` itself -- it types, so it would otherwise go on typing
//! `i` into the buffer it just opened. That holds even when both modes
//! are configured to the same cadence.
//!
//! The shell panel wants the host's own cadence, hold and all: an
//! editor's no-hold repeat re-runs a command a held Enter at a time.

const std = @import("std");
const glyphwire = @import("glyphwire");
const editor = @import("editor.zig");
const langconf = @import("langconf.zig");

pub const KeyRepeat = struct {
    /// The host is on its own cadence, for the shell panel.
    shell: bool = false,
    /// The mode the cadence was last sent for, so a sync sends once per
    /// mode change. Tracks the *mode* rather than the cadence because
    /// the send is also what stops a held key repeating across the
    /// change.
    mode_sent: ?editor.Mode = null,

    /// Sends the cadence `mode` wants, or the host's own while the shell
    /// panel has the keyboard, when that isn't what was last sent.
    /// Best-effort: a failure leaves the host on whatever cadence it was
    /// already using, and the next mode change tries again.
    pub fn sync(self: *KeyRepeat, client: *glyphwire.Client, shell_focused: bool, mode: editor.Mode, cfg: ?*const langconf.Config) void {
        if (shell_focused) {
            if (self.shell) return;
            client.setKeyRepeat(null, null) catch |err| {
                std.log.warn("zoe: set_key_repeat failed ({t}); keeping the host's cadence", .{err});
                return;
            };
            // Going back to the per-mode cadence afterwards means
            // forgetting what was sent.
            self.shell = true;
            self.mode_sent = null;
            return;
        }
        self.shell = false;

        if (self.mode_sent) |sent| {
            if (sent == mode) return;
        }
        const want = forMode(mode, cfg);
        client.setKeyRepeat(want.delay_ms, want.interval_ms) catch |err| {
            std.log.warn("zoe: set_key_repeat failed ({t}); keeping the host's cadence", .{err});
            return;
        };
        self.mode_sent = mode;
    }
};

/// The cadence `mode` wants, from `cfg` -- or from the same defaults
/// `zoe.conf.lua` would have left in place, if the config failed to
/// load at all.
pub fn forMode(mode: editor.Mode, cfg: ?*const langconf.Config) langconf.KeyRepeat {
    const typing = switch (mode) {
        // The `/` line is typed into, like the `:` line, so it wants the
        // typing cadence rather than the normal-mode one.
        .insert, .command, .search, .find, .goto_line => true,
        .normal, .visual, .visual_line, .select => false,
    };
    const c = cfg orelse return if (typing) .{
        .delay_ms = langconf.key_repeat_insert_delay_ms_default,
        .interval_ms = langconf.key_repeat_insert_interval_ms_default,
    } else .{
        .delay_ms = langconf.key_repeat_delay_ms_default,
        .interval_ms = langconf.key_repeat_interval_ms_default,
    };
    return if (typing) .{
        .delay_ms = c.key_repeat_insert_delay_ms,
        .interval_ms = c.key_repeat_insert_interval_ms,
    } else .{
        .delay_ms = c.key_repeat_delay_ms,
        .interval_ms = c.key_repeat_interval_ms,
    };
}
