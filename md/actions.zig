// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Every key gwmd answers to, by name: looked up in a `keybind.Keymap`
//! and switched on in `Ui.perform` / `Ui.performFind`. Two tables, so
//! `md.conf.lua` can rebind either:
//!
//!     config = {
//!         keys = { ["ctrl+s"] = "find", ["/"] = false },
//!         find_keys = { ["ctrl+g"] = "findNext" },
//!     }
//!
//! `keys` is reading the page; `find_keys` is what the find bar claims
//! while it has the keyboard, ahead of its text field (whatever it
//! doesn't claim is typing). The tag names are the config names, so
//! they're camelCase on purpose and renaming one breaks users' configs.

const keybind = @import("applib").keybind;

pub const Action = enum {
    quit,
    /// Drops the Tab highlight, then the search's, else quits.
    back,
    historyBack,
    historyForward,
    scrollUp,
    scrollDown,
    pageUp,
    pageDown,
    top,
    bottom,
    nextLink,
    prevLink,
    followLink,
    reload,
    /// Opens the find bar, its field holding the last search.
    find,
    /// The next / previous hit of the last search, with the bar closed.
    findNext,
    findPrev,
    /// Opens the theme picker (`theming.zig`).
    selectTheme,
};

pub const Keymap = keybind.Keymap(Action);
pub const Override = keybind.Override(Action);

pub const defaults = [_]keybind.Default(Action){
    .{ .chord = "q", .action = .quit },
    .{ .chord = "escape", .action = .back },
    .{ .chord = "alt+left", .action = .historyBack },
    .{ .chord = "backspace", .action = .historyBack },
    .{ .chord = "alt+right", .action = .historyForward },
    .{ .chord = "up", .action = .scrollUp },
    .{ .chord = "k", .action = .scrollUp },
    .{ .chord = "down", .action = .scrollDown },
    .{ .chord = "j", .action = .scrollDown },
    .{ .chord = "page_up", .action = .pageUp },
    .{ .chord = "b", .action = .pageUp },
    .{ .chord = "page_down", .action = .pageDown },
    .{ .chord = "space", .action = .pageDown },
    .{ .chord = "home", .action = .top },
    .{ .chord = "g", .action = .top },
    .{ .chord = "end", .action = .bottom },
    .{ .chord = "shift+g", .action = .bottom },
    .{ .chord = "tab", .action = .nextLink },
    .{ .chord = "shift+tab", .action = .prevLink },
    .{ .chord = "enter", .action = .followLink },
    .{ .chord = "kp_enter", .action = .followLink },
    .{ .chord = "r", .action = .reload },
    // A typed `/`, whichever key the layout puts it on.
    .{ .chord = "/", .action = .find },
    .{ .chord = "ctrl+f", .action = .find },
    .{ .chord = "n", .action = .findNext },
    .{ .chord = "F3", .action = .findNext },
    .{ .chord = "shift+n", .action = .findPrev },
    .{ .chord = "shift+F3", .action = .findPrev },
    .{ .chord = "t", .action = .selectTheme },
};

/// What the find bar does with a key before its field sees it.
pub const FindAction = enum {
    findNext,
    findPrev,
    /// Closes the bar, leaving the hits lit for `n` / Shift+N.
    close,
    /// Smart case, then case-sensitive, then insensitive, then round.
    toggleCase,
    toggleFuzzy,
};

pub const FindKeymap = keybind.Keymap(FindAction);
pub const FindOverride = keybind.Override(FindAction);

pub const find_defaults = [_]keybind.Default(FindAction){
    .{ .chord = "enter", .action = .findNext },
    .{ .chord = "kp_enter", .action = .findNext },
    .{ .chord = "down", .action = .findNext },
    .{ .chord = "F3", .action = .findNext },
    .{ .chord = "shift+enter", .action = .findPrev },
    .{ .chord = "up", .action = .findPrev },
    .{ .chord = "shift+F3", .action = .findPrev },
    .{ .chord = "escape", .action = .close },
    .{ .chord = "alt+c", .action = .toggleCase },
    .{ .chord = "alt+f", .action = .toggleFuzzy },
};
