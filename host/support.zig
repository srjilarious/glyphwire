// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! `host_support`: glyphwire-host's windowless pieces. See CONTRIBUTING.md.
//! From `host_eng`, only pure types like `Key`; nothing needing a live engine.

pub const geometry = @import("geometry.zig");
pub const config = @import("config.zig");
pub const config_load = @import("config_load.zig");
pub const clipboard_files = @import("clipboard_files.zig");
pub const dividers = @import("dividers.zig");
pub const window_title = @import("window_title.zig");
pub const system_font = @import("system_font.zig");
pub const font_lookup = @import("font_lookup.zig");
pub const emoji = @import("emoji.zig");
pub const key_repeat = @import("key_repeat.zig");
pub const redraw = @import("redraw.zig");
pub const profiler = @import("profiler.zig");
pub const shadow = @import("shadow.zig");
pub const commands = @import("commands.zig");
pub const modal_list = @import("modal_list.zig");
pub const pane_focus = @import("pane_focus.zig");
pub const pane_dim = @import("pane_dim.zig");
pub const pane_lines = @import("pane_lines.zig");
pub const confirm_queue = @import("confirm_queue.zig");
pub const pane_scope = @import("pane_scope.zig");
