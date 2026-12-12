// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `ls_support`: gw-ls's `ls.conf.lua` parser, the flags its entries
//! carry, and its git status reader. See CONTRIBUTING.md.

pub const config = @import("config.zig");
pub const listargs = @import("listargs.zig");
pub const gitstatus = @import("applib").gitstatus;
