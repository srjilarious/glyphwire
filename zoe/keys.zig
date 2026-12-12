// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! A vim-notation key script: `"ihello<esc>3jdd"` fed to an `Editor` as
//! the same two streams glyphwire would deliver.
//!
//! This exists so the editor can be driven without a window. It is what
//! `tests/zoe_*_tests.zig` write their cases in and what `zoe --keys`
//! runs, which means the tests exercise the real `feedText`/`feedKey` split
//! rather than reaching past it into the edit functions.
//!
//! Everything outside `<...>` is committed text; a `<name>` is a named
//! key, and a `c-`, `s-` or `a-` prefix on one (`<c-r>`, `<s-tab>`,
//! `<a-up>`) makes it a Ctrl, Shift or Alt chord. `<lt>`
//! is a literal `<`, matching vim's own escape for it. An unrecognized
//! `<name>` is passed to `feedKey` verbatim, so a key glyphwire grows
//! later needs no change here.

const std = @import("std");
const glyphwire = @import("glyphwire");
const keybind = @import("applib").keybind;
const editor = @import("editor.zig");

const Editor = editor.Editor;
const Outcome = editor.Outcome;

/// Runs `script` against `ed`. Stops at the first command that produces
/// an `Outcome` other than `.none` and returns it -- a script containing
/// `:q<cr>` ends there, the way the real input loop would.
pub fn feed(ed: *Editor, script: []const u8) !Outcome {
    var i: usize = 0;
    while (i < script.len) {
        if (script[i] == '<') {
            if (std.mem.indexOfScalarPos(u8, script, i, '>')) |close| {
                const name = script[i + 1 .. close];
                i = close + 1;
                // `<lt>` and `<space>` stand for characters, so they go
                // down the text path; everything else is a named key.
                if (literalFor(name)) |literal| {
                    switch (try ed.feedText(literal)) {
                        .none => {},
                        else => |o| return o,
                    }
                } else {
                    // `<c-r>`: vim's notation for a Ctrl chord, and `s-` /
                    // `a-` (or `m-`) for Shift and Alt, in any order
                    // (`<s-tab>`, `<a-down>`). The host delivers those as
                    // a named key plus modifiers, which is the only way
                    // the editor can see Ctrl+R (redo) at all -- there is
                    // no character to carry it.
                    var mods: editor.Mods = .{};
                    var bare = name;
                    while (bare.len > 2 and bare[1] == '-') : (bare = bare[2..]) {
                        switch (std.ascii.toLower(bare[0])) {
                            'c' => mods.ctrl = true,
                            's' => mods.shift = true,
                            'a', 'm' => mods.alt = true,
                            else => break,
                        }
                    }
                    switch (try ed.feedKey(keyFor(bare), mods)) {
                        .none => {},
                        else => |o| return o,
                    }
                }
                continue;
            }
            // An unclosed `<` is just text.
        }

        // Take the whole run up to the next `<` as one committed-text
        // chunk, which is how a real keystroke burst or a paste arrives.
        const end = std.mem.indexOfScalarPos(u8, script, i + 1, '<') orelse script.len;
        switch (try ed.feedText(script[i..end])) {
            .none => {},
            else => |o| return o,
        }
        i = end;
    }
    return .none;
}

fn literalFor(name: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(name, "lt")) return "<";
    if (std.ascii.eqlIgnoreCase(name, "space")) return " ";
    return null;
}

/// The key a `<name>` spells: vim's short names first (`keyName`), then
/// any `glyphwire.Key` or chord alias, case-insensitively (`<f1>`,
/// `<page_up>`, `<pgdn>`). `unknown` for a name that is none of those,
/// which then binds nothing.
fn keyFor(name: []const u8) glyphwire.Key {
    return keybind.keyFromName(keyName(name)) orelse .unknown;
}

/// vim's short names mapped onto glyphwire's key names. An unlisted name
/// passes through for `keyFor` to look up.
fn keyName(name: []const u8) []const u8 {
    const aliases = [_]struct { short: []const u8, full: []const u8 }{
        .{ .short = "esc", .full = "escape" },
        .{ .short = "cr", .full = "enter" },
        .{ .short = "nl", .full = "enter" },
        .{ .short = "bs", .full = "backspace" },
        .{ .short = "del", .full = "delete" },
    };
    for (aliases) |a| {
        if (std.ascii.eqlIgnoreCase(name, a.short)) return a.full;
    }
    return name;
}
