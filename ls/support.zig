// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `ls_support`: gw-ls's `ls.conf.lua` parser, the flags its entries
//! carry, its git status readers and the `--tree` model. See CONTRIBUTING.md.

pub const config = @import("config.zig");
pub const listargs = @import("listargs.zig");
pub const gitstatus = @import("applib").gitstatus;
pub const pathgit = @import("pathgit.zig");
pub const tree = @import("tree.zig");
