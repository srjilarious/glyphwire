// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `md_support`: layout, navigation, search, config, actions, UI. See
//! CONTRIBUTING.md.

pub const zmd = @import("zmd");
pub const layout = @import("layout.zig");
pub const nav = @import("nav.zig");
pub const ui = @import("ui.zig");
pub const actions = @import("actions.zig");
pub const filewatch = @import("filewatch.zig");
pub const search = @import("search.zig");
pub const searchlines = @import("searchlines.zig");
pub const findbar = @import("findbar.zig");
pub const config = @import("config.zig");
pub const theming = @import("theming.zig");

pub const Document = zmd.Document;
pub const Layout = layout.Layout;
pub const Ui = ui.Ui;
