// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Every key `gw-view --interactive` answers to, by name. A key press (or
//! a typed character: `+`, `]`) is looked up in one table and the result
//! is switched on in `Ui.perform`, so `view.conf.lua` can rebind any of
//! them:
//!
//!     config = { keys = {
//!         ["e"] = "rotateClockwise",
//!         ["r"] = false,
//!     } }
//!
//! The tag names are the config names, so they're camelCase on purpose
//! (gw-read's spelling for the actions the two share) and renaming one
//! breaks users' configs.

const keybind = @import("applib").keybind;

pub const Action = enum {
    quit,
    /// The next / previous image in the folder, stopping at either end.
    nextImage,
    prevImage,
    /// The same, wrapping from the last image to the first and back.
    nextImageWrap,
    prevImageWrap,
    panLeft,
    panRight,
    panUp,
    panDown,
    /// A screenful down / up.
    screenDown,
    screenUp,
    /// Top-left / the bottom of the image.
    panTop,
    panBottom,
    fitScreen,
    fitWidth,
    fitHeight,
    naturalSize,
    zoomIn,
    zoomOut,
    /// A quarter turn on top of the file's own EXIF orientation.
    rotateClockwise,
    rotateCounterClockwise,
};

pub const Default = keybind.Default(Action);
pub const Keymap = keybind.Keymap(Action);
pub const Override = keybind.Override(Action);

pub const defaults = [_]Default{
    .{ .chord = "q", .action = .quit },
    .{ .chord = "escape", .action = .quit },
    .{ .chord = "page_down", .action = .nextImage },
    .{ .chord = "page_up", .action = .prevImage },
    .{ .chord = "]", .action = .nextImageWrap },
    .{ .chord = "n", .action = .nextImageWrap },
    .{ .chord = "[", .action = .prevImageWrap },
    .{ .chord = "p", .action = .prevImageWrap },
    .{ .chord = "h", .action = .panLeft },
    .{ .chord = "left", .action = .panLeft },
    .{ .chord = "l", .action = .panRight },
    .{ .chord = "right", .action = .panRight },
    .{ .chord = "k", .action = .panUp },
    .{ .chord = "up", .action = .panUp },
    .{ .chord = "j", .action = .panDown },
    .{ .chord = "down", .action = .panDown },
    .{ .chord = "space", .action = .screenDown },
    .{ .chord = "shift+space", .action = .screenUp },
    .{ .chord = "home", .action = .panTop },
    .{ .chord = "end", .action = .panBottom },
    .{ .chord = "f", .action = .fitScreen },
    .{ .chord = "w", .action = .fitWidth },
    .{ .chord = "t", .action = .fitHeight },
    .{ .chord = "1", .action = .naturalSize },
    // `=` as well as `+`, as in gw-read: the unshifted key is just as
    // good a "zoom in" and saves the reach.
    .{ .chord = "+", .action = .zoomIn },
    .{ .chord = "=", .action = .zoomIn },
    .{ .chord = "-", .action = .zoomOut },
    .{ .chord = "r", .action = .rotateClockwise },
    .{ .chord = "shift+r", .action = .rotateCounterClockwise },
};
