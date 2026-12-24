// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The host's own named commands: what its command palette
//! (`command_palette.zig`, Super+Shift+P) lists.
//!
//! To add one: a field in `Command`, and an arm in
//! `CommandPalette.run` saying what it does (the compiler asks for it).
//! The rest is optional: `label` when the name split into words doesn't
//! read well, `chordFor` when a key runs it too, `available` when it
//! isn't always there, and `isOn` for a toggle's "(on)" / "(off)".
//!
//! Pure, so `tests/host_tests.zig` covers the list without a window.

const std = @import("std");
const applib = @import("applib");
const keybind = @import("keybind");

const config = @import("config.zig");

/// Every command, in the order the palette lists them before anything is
/// typed or run.
pub const Command = enum(u32) {
    togglePaneDimming,
    changeTheme,
    switchContext,
    toggleFullscreen,
    increaseFontSize,
    decreaseFontSize,
    resetFontSize,
    toggleProfilerHud,
    toggleForcedRedraw,
};

pub const count = std.enums.values(Command).len;

/// What the list depends on, read from the host when the palette opens.
pub const State = struct {
    /// The configurable chords, shown beside the commands they run. Null
    /// for one turned off.
    context_switcher: ?config.Chord = null,
    theme_switcher: ?config.Chord = null,
    fullscreen: ?config.Chord = null,
    dimming_on: bool = false,
    fullscreen_on: bool = false,
    /// `profile = true` in `host.conf.lua`; its toggles do nothing
    /// otherwise, so they aren't listed.
    profiling: bool = false,
    hud_on: bool = false,
    forced_redraw_on: bool = false,
};

/// The row's text, or null for the name made into words.
fn label(cmd: Command) ?[]const u8 {
    return switch (cmd) {
        .toggleProfilerHud => "Toggle Profiler HUD",
        else => null,
    };
}

fn available(cmd: Command, state: State) bool {
    return switch (cmd) {
        .toggleProfilerHud, .toggleForcedRedraw => state.profiling,
        else => true,
    };
}

/// A toggle's current state, or null for a command that isn't one.
pub fn isOn(cmd: Command, state: State) ?bool {
    return switch (cmd) {
        .togglePaneDimming => state.dimming_on,
        .toggleFullscreen => state.fullscreen_on,
        .toggleProfilerHud => state.hud_on,
        .toggleForcedRedraw => state.forced_redraw_on,
        else => null,
    };
}

/// The key that runs `cmd` without the palette. The font and profiler
/// keys are fixed (`WindowSizing.handleFontZoom`,
/// `KeyInput.reportKeyEvents`).
fn chordFor(cmd: Command, state: State) ?config.Chord {
    return switch (cmd) {
        .togglePaneDimming => null,
        .changeTheme => state.theme_switcher,
        .switchContext => state.context_switcher,
        .toggleFullscreen => state.fullscreen,
        .increaseFontSize => .{ .key = .equal, .ctrl = true },
        .decreaseFontSize => .{ .key = .minus, .ctrl = true },
        .resetFontSize => .{ .key = .zero, .ctrl = true },
        .toggleProfilerHud => .{ .key = .p, .ctrl = true, .alt = true, .shift = true },
        .toggleForcedRedraw => .{ .key = .r, .ctrl = true, .alt = true, .shift = true },
    };
}

/// The palette's list for `state`: the model zoe's and gmux's palettes
/// use, so the matching and ranking are theirs too. Not filtered yet
/// (`List.refilter`); the caller owns it.
pub fn buildList(alloc: std.mem.Allocator, state: State) !applib.palette.List {
    var list: applib.palette.List = .init(alloc);
    errdefer list.deinit();
    for (std.enums.values(Command)) |cmd| {
        if (!available(cmd, state)) continue;
        const chord: ?keybind.Chord = if (chordFor(cmd, state)) |c| .{
            .key = c.key,
            .mods = .{ .ctrl = c.ctrl, .alt = c.alt, .shift = c.shift, .super = c.super },
        } else null;
        try list.add(@intFromEnum(cmd), @tagName(cmd), label(cmd), chord);
    }
    return list;
}
