// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `view_support`: gw-view's config and key actions, a module of their
//! own so `tests/view_tests.zig` can exercise them. See CONTRIBUTING.md.

pub const config = @import("config.zig");
pub const actions = @import("actions.zig");
