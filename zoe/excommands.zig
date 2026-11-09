// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The `:` commands the command palette lists (`paletteglue.open`), so
//! everything typed on the statusline can be found by name too:
//! "Add Folder to Workspace" is `:addfolder`. `Editor.runCommand` is
//! still what parses and runs them; this table only names them.
//!
//! A command that does what an `Action` does (`:bd` and `closeTab`) is
//! one palette row, the action's, with its `:` form shown beside the
//! chord. The rest are rows of their own: picked, one that needs an
//! argument puts the `:` line up holding `name ` for it (the Tab path
//! popup and Up's history then work as usual); one that doesn't runs
//! straight away.

const std = @import("std");
const Action = @import("actions.zig").Action;

pub const ExCommand = struct {
    /// What the palette shows after the `:`, and what it matches a query
    /// against. The spelling people type, not always vim's long one.
    name: []const u8,
    /// The palette's row label. Unused when `action` is set: the row is
    /// the action's, under the action's label.
    label: []const u8,
    /// The action this is the `:` form of, or null for a row of its own.
    action: ?Action = null,
    /// Picked from the palette, the `:` line is put up holding this and
    /// waits for the rest, rather than running `name`. Null runs it.
    prefill: ?[]const u8 = null,
};

pub const commands = [_]ExCommand{
    .{ .name = "w", .label = "Save", .action = .save },
    .{ .name = "saveas", .label = "", .action = .saveAs },
    .{ .name = "w", .label = "Save As by Path", .prefill = "w " },
    .{ .name = "w!", .label = "Save Read-Only File Anyway" },
    .{ .name = "wa", .label = "Save All" },
    .{ .name = "wq", .label = "Save and Quit" },
    .{ .name = "wqa", .label = "Save All and Quit" },
    .{ .name = "q", .label = "Quit" },
    .{ .name = "q!", .label = "Quit Without Saving" },
    .{ .name = "qa!", .label = "Quit Discarding All Changes" },
    .{ .name = "open", .label = "", .action = .openFile },
    .{ .name = "e", .label = "Open File by Path", .prefill = "e " },
    .{ .name = "view", .label = "Open File Read-Only", .prefill = "view " },
    .{ .name = "e!", .label = "Revert to Saved" },
    .{ .name = "enew", .label = "", .action = .newBuffer },
    .{ .name = "bn", .label = "", .action = .nextTab },
    .{ .name = "bp", .label = "", .action = .prevTab },
    .{ .name = "bd", .label = "", .action = .closeTab },
    .{ .name = "bd!", .label = "Close Tab Discarding Changes" },
    .{ .name = "tabcloseleft", .label = "", .action = .closeTabsLeft },
    .{ .name = "tabcloseright", .label = "", .action = .closeTabsRight },
    .{ .name = "tabonly", .label = "", .action = .closeOtherTabs },
    .{ .name = "tabcloseleft!", .label = "Close Tabs to the Left Discarding Changes" },
    .{ .name = "tabcloseright!", .label = "Close Tabs to the Right Discarding Changes" },
    .{ .name = "tabonly!", .label = "Close Other Tabs Discarding Changes" },
    .{ .name = "vsplit", .label = "Split Group Right" },
    .{ .name = "split", .label = "Split Group Down" },
    .{ .name = "close", .label = "Close Group" },
    .{ .name = "zoom", .label = "", .action = .zoomGroup },
    .{ .name = "N", .label = "Go to Line", .prefill = "" },
    .{ .name = "%s", .label = "Substitute in File", .prefill = "%s/" },
    .{ .name = "grep", .label = "", .action = .findInFiles },
    .{ .name = "noh", .label = "Clear Search Highlight" },
    .{ .name = "set", .label = "Set Option", .prefill = "set " },
    // `:set`'s options one row each, so they can be found by what they
    // do; each waits on the `:` line for its value. Wrap is the
    // `toggleWordWrap` action's row.
    .{ .name = "set lineno", .label = "Set Line Numbers (off, absolute, relative)", .prefill = "set lineno=" },
    .{ .name = "set tabwidth", .label = "Set Tab Width", .prefill = "set tabwidth=" },
    .{ .name = "set expandtab", .label = "Set Indent with Spaces (on, off)", .prefill = "set expandtab=" },
    .{ .name = "set whitespace", .label = "Set Show Whitespace (on, off)", .prefill = "set whitespace=" },
    .{ .name = "set autoindent", .label = "Set Auto Indent (on, off)", .prefill = "set autoindent=" },
    .{ .name = "set autoclose", .label = "Set Auto Close Brackets (on, off)", .prefill = "set autoclose=" },
    .{ .name = "set foldcolumn", .label = "Set Fold Column (on, off)", .prefill = "set foldcolumn=" },
    // This buffer's file only, not the session.
    .{ .name = "set ff", .label = "Convert Line Endings (lf, crlf)", .prefill = "set ff=" },
    .{ .name = "set ro", .label = "Make Buffer Read-Only" },
    .{ .name = "set noro", .label = "Make Buffer Editable" },
    .{ .name = "set trim", .label = "Set Trim Trailing Whitespace on Save (on, off, default)", .prefill = "set trim=" },
    .{ .name = "set finalnewline", .label = "Set Final Newline on Save (on, off, default)", .prefill = "set finalnewline=" },
    .{ .name = "cd", .label = "Change Directory", .prefill = "cd " },
    .{ .name = "pwd", .label = "Show Working Directory" },
    .{ .name = "addfolder", .label = "", .action = .addFolder },
    .{ .name = "addfolder", .label = "Add Folder to Workspace by Path", .prefill = "addfolder " },
    .{ .name = "rmfolder", .label = "Remove Folder from Workspace", .prefill = "rmfolder " },
    .{ .name = "wssave", .label = "Save Workspace" },
    .{ .name = "wssave", .label = "Save Workspace As", .prefill = "wssave " },
    .{ .name = "wsopen", .label = "", .action = .openWorkspace },
    .{ .name = "wsopen", .label = "Open Workspace by Path", .prefill = "wsopen " },
    .{ .name = "wsopen!", .label = "Open Workspace Discarding Changes", .prefill = "wsopen! " },
    .{ .name = "themes", .label = "", .action = .selectTheme },
    .{ .name = "theme", .label = "Change Theme by Name", .prefill = "theme " },
    .{ .name = "theme window", .label = "Follow the Window's Theme" },
    .{ .name = "theme config", .label = "Use zoe.conf.lua's Theme" },
    .{ .name = "syntax", .label = "", .action = .selectSyntax },
    .{ .name = "setsyntax", .label = "Change Syntax Language by Name", .prefill = "setsyntax " },
    .{ .name = "setsyntax", .label = "Detect Syntax Language from File Name" },
    .{ .name = "shell", .label = "Move Shell Panel", .prefill = "shell " },
    .{ .name = "lsp", .label = "Language Server Status" },
    .{ .name = "lsp restart", .label = "Restart Language Servers" },
    .{ .name = "diag", .label = "List Diagnostics" },
    .{ .name = "extensions", .label = "", .action = .listExtensions },
    .{ .name = "recover", .label = "Recover Backup" },
};

/// The `:` form of `action`, if it has one.
pub fn forAction(action: Action) ?[]const u8 {
    for (commands) |c| {
        if (c.action == action) return c.name;
    }
    return null;
}
