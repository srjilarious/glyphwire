// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Every prefix command gmux answers to, by name, rebindable from
//! `gmux.conf.lua`'s `keys` (`luaconf.keys`):
//!
//!     config = { keys = { ["-"] = "splitBelow", ["|"] = "splitRight", ['"'] = false } }
//!
//! Most commands are typed characters (`%`, `"`, `H`), matched against
//! what the keyboard layout produced. A lowercase letter or digit
//! (`"x"`, `"z"`) is a key in chord syntax, but gmux reads it off the
//! typed text too (`Ui.command`), so it still follows the layout.

const keybind = @import("applib").keybind;

pub const Action = enum {
    focusLeft,
    focusRight,
    focusUp,
    focusDown,
    /// A new pane below the focused one.
    splitBelow,
    /// A new pane right of the focused one.
    splitRight,
    killPane,
    zoom,
    resizeLeft,
    resizeRight,
    resizeUp,
    resizeDown,
    /// Every pane moves one slot along the layout in reading order (left
    /// to right, top to bottom), the last wrapping to the first; the
    /// layout and its ratios stay put. Focus stays on the slot, so the
    /// pane that arrives there takes it (tmux's `rotate-window -D`).
    rotateForward,
    /// The same, the other way (`rotate-window -U`).
    rotateBackward,
    quit,
    /// Hands the prefix chord itself to the focused pane's program, once
    /// (tmux's `send-prefix`): the prefix pressed twice. What lets a
    /// program that wants the same chord -- zoe's Ctrl+B sidebar toggle --
    /// still have it.
    sendPrefix,
    /// Every command here, searchable by name and run from the list, with
    /// the keys that run it (`applib/palette.zig`, zoe's and
    /// salacommander's Ctrl+Shift+P). Drawn on gmux's overlay pane (see
    /// `Ui.raise`); the same keys again close it.
    commandPalette,
    /// Rearranging panes with the mouse: drag one onto another's edge to
    /// put it there, onto its middle to swap the two, or onto a window
    /// edge for a full-height column or full-width row (`arrange.zig`).
    /// Stays on for more moves until Escape, Enter or these keys again.
    layoutMode,
    /// Moves the program on screen in the focused pane into another pane:
    /// the neighbour the next arrow points at, the pane clicked, or with
    /// `M` the next window's. With Shift the arrow or click takes every
    /// program in the stack (all but the pane's own base), the way back
    /// from the host switcher's split-out (`v` / `h`). A pane that ran
    /// nothing of its own closes once emptied. Esc cancels.
    joinPane,
    /// Takes the focused pane out of its window into a new window of its
    /// own (tmux's `break-pane`), on the host's next frame: what puts a
    /// pane on another monitor. A pane already alone in its window stays
    /// where it is, and the main window always keeps one.
    breakPane,
    /// Moves the focused pane into the next window, in the order the
    /// windows opened (the main one first, wrapping back to it), beside
    /// the pane that last had focus there. A window left with nothing in
    /// it closes.
    movePaneToWindow,
    /// Lists `gmux.conf.lua`'s named `layouts`; the one picked opens in a
    /// new window, its panes split and their programs started
    /// (`startlayout.zig`). Nothing already running moves.
    openLayoutWindow,

    /// Whether the command leaves a zoom in place: `zoom` toggles it
    /// itself, `quit` is about to tear everything down, `sendPrefix` is a
    /// keystroke for the pane on screen, a rotate only changes which pane
    /// the zoom shows, and the palette only lists commands (the one it
    /// runs decides for itself). Everything else acts on the real layout,
    /// so a zoom is undone first.
    pub fn keepsZoom(self: Action) bool {
        return switch (self) {
            .zoom, .quit, .sendPrefix, .rotateForward, .rotateBackward, .commandPalette, .openLayoutWindow => true,
            else => false,
        };
    }
};

/// Whether the palette lists `action`: everything but the palette itself.
pub fn inPalette(action: Action) bool {
    return action != .commandPalette;
}

/// The palette's name for `action`, where its tag made into words
/// (`palette.labelFromName`) reads badly. Null for the rest.
pub fn paletteLabel(action: Action) ?[]const u8 {
    return switch (action) {
        .splitBelow => "Split Pane Below",
        .splitRight => "Split Pane Right",
        .zoom => "Toggle Zoom",
        .resizeLeft => "Resize Pane Left",
        .resizeRight => "Resize Pane Right",
        .resizeUp => "Resize Pane Up",
        .resizeDown => "Resize Pane Down",
        .rotateForward => "Rotate Panes Forward",
        .rotateBackward => "Rotate Panes Backward",
        .quit => "Quit gmux",
        .sendPrefix => "Send Prefix to Pane",
        .layoutMode => "Arrange Panes (Layout Mode)",
        .joinPane => "Move Program to Another Pane",
        .breakPane => "Move Pane to a New Window",
        .movePaneToWindow => "Move Pane to the Next Window",
        .openLayoutWindow => "Open a Layout in a New Window",
        else => null,
    };
}

/// `sendPrefix`'s default chord: the prefix chord itself (Ctrl plus
/// `prefix_key`), so it follows a configured prefix rather than being a
/// fixed `ctrl+b` in `defaults`.
pub fn sendPrefixChord(prefix_key: u8) keybind.Chord {
    var buf: [6]u8 = "ctrl+?".*;
    buf[5] = prefix_key;
    // `config.readPrefixKey` only lets one lowercase letter through.
    return keybind.Chord.parse(&buf) catch unreachable;
}

pub const Keymap = keybind.Keymap(Action);
pub const Override = keybind.Override(Action);

pub const defaults = [_]keybind.Default(Action){
    .{ .chord = "left", .action = .focusLeft },
    .{ .chord = "right", .action = .focusRight },
    .{ .chord = "up", .action = .focusUp },
    .{ .chord = "down", .action = .focusDown },
    .{ .chord = "\"", .action = .splitBelow },
    .{ .chord = "%", .action = .splitRight },
    .{ .chord = "x", .action = .killPane },
    .{ .chord = "z", .action = .zoom },
    .{ .chord = "H", .action = .resizeLeft },
    .{ .chord = "L", .action = .resizeRight },
    .{ .chord = "K", .action = .resizeUp },
    .{ .chord = "J", .action = .resizeDown },
    .{ .chord = "}", .action = .rotateForward },
    .{ .chord = "{", .action = .rotateBackward },
    .{ .chord = "q", .action = .quit },
    .{ .chord = "P", .action = .commandPalette },
    .{ .chord = "m", .action = .layoutMode },
    .{ .chord = "j", .action = .joinPane },
    .{ .chord = "!", .action = .breakPane },
    .{ .chord = "M", .action = .movePaneToWindow },
    .{ .chord = "w", .action = .openLayoutWindow },
};
