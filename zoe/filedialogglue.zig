// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's file dialog (`applib/filedialog.zig`): one window, put up for
//! whichever command left out a path. Its state is `Ui.file_dialog`.
//!
//!     Open File...                 Ctrl+Alt+O, `:open`
//!     Save As...                   Ctrl+Shift+S, `:saveas`, and Ctrl+S
//!                                  on a buffer with no file yet
//!     Add Folder to Workspace...   `:addfolder` with no folder
//!     Open Workspace...            `:wsopen[!]` with no file
//!
//! **Where it starts.** The focused buffer's folder, since that is
//! usually where the next file is; for a buffer with no file, the folder
//! the dialog was last left in this session, then the first workspace
//! folder, then the cwd. Adding a folder starts one level above the
//! first workspace folder instead, among its siblings, which is where a
//! second project usually sits.
//!
//! **Places.** Home, every workspace folder, and `/`. Hidden files
//! start hidden whatever the sidebar shows; Alt+H in the dialog shows
//! them for that dialog only.
//!
//! **Filters.** Opening a file offers the focused buffer's own kind
//! (`*.zig`) after "All files"; opening a workspace offers the two kinds
//! `:wsopen` reads first. Saving and adding a folder have none.

const std = @import("std");
const glyphwire = @import("glyphwire");
const applib = @import("applib");
const filedialog = applib.filedialog;
const filepicker = applib.filepicker;

const ui = @import("ui.zig");
const Ui = ui.Ui;
const Kind = @import("editor.zig").Outcome.FileDialog;
const zoe_workspace = @import("workspace.zig");
const workspaceglue = @import("workspaceglue.zig");
const saveglue = @import("saveglue.zig");
const backupglue = @import("backupglue.zig");
const lspglue = @import("lspglue.zig");
const hoverui = @import("hoverui.zig");
const completionui = @import("completionui.zig");
const treepane = @import("treepane.zig");
const pickglue = @import("pickglue.zig");
const grepglue = @import("grepglue.zig");

pub const State = struct {
    dialog: filedialog.Dialog,
    /// What the open dialog is for.
    kind: Kind = .open_file,
    /// `:wsopen!`: the workspace replaces unsaved tabs without asking.
    force: bool = false,
    /// The folder the last dialog was left in, owned.
    last_dir: ?[]u8 = null,

    pub fn deinit(self: *State, alloc: std.mem.Allocator) void {
        self.dialog.deinit();
        if (self.last_dir) |d| alloc.free(d);
        self.last_dir = null;
    }
};

/// The dialog's look: the palette's colours, the theme's panel frame.
pub fn style(th: *const applib.theme.Stored) filedialog.Style {
    var s: filedialog.Style = .{};
    const f = ui.finderStyle(th);
    s.frame_style = f.frame_style;
    s.bg = f.bg;
    s.title_bg = f.header_bg;
    s.title_fg = f.header_fg;
    s.selected_bg = f.selected_bg;
    s.selected_fg = f.selected_fg;
    s.text_fg = f.text_fg;
    s.dim_fg = f.dim_fg;
    return s;
}

fn title(kind: Kind) []const u8 {
    return switch (kind) {
        .open_file => "Open File",
        .save_as => "Save As",
        .add_folder => "Add Folder to Workspace",
        .open_workspace => "Open Workspace",
    };
}

const workspace_filter: filepicker.Filter = .{
    .label = "Workspaces",
    .patterns = &.{ "*" ++ zoe_workspace.zoe_extension, "*.code-workspace" },
};

pub fn open(self: *Ui, kind: Kind, force: bool) !void {
    // One modal at a time: whatever else is up goes.
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    if (self.finder.isOpen()) self.finder.close();
    if (self.palette.isOpen()) self.palette.close();
    if (self.ext.list.isOpen()) self.ext.list.close();
    if (self.theme_picker.popup.isOpen()) self.theme_picker.popup.close();
    pickglue.closePick(self);
    grepglue.closeGrep(self);

    const home = self.environ.get("HOME");
    const buf_abs: ?[]const u8 = if (self.buf.ed.path != null) lspglue.slotAbs(self, self.buf) else null;

    // Places: home, the workspace folders, `/`.
    var places: std.ArrayList(filepicker.Place) = .empty;
    defer places.deinit(self.alloc);
    if (home) |h| try places.append(self.alloc, .{ .label = "Home", .path = h });
    for (self.tree.roots.items) |r| try places.append(self.alloc, .{ .label = r.name, .path = r.path });
    try places.append(self.alloc, .{ .label = "/", .path = "/" });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_n = std.process.currentPath(self.io, &cwd_buf) catch 0;
    const cwd = if (cwd_n > 0) cwd_buf[0..cwd_n] else "/";
    const first_root: ?[]const u8 = if (self.tree.roots.items.len > 0) self.tree.roots.items[0].path else null;
    const start: []const u8 = switch (kind) {
        .add_folder => if (first_root) |r| std.fs.path.dirname(r) orelse r else cwd,
        else => if (buf_abs) |p| std.fs.path.dirname(p) orelse cwd else self.file_dialog.last_dir orelse first_root orelse cwd,
    };

    // The focused buffer's kind, as a filter after "All files".
    var ext_pattern_buf: [64]u8 = undefined;
    var ext_label_buf: [80]u8 = undefined;
    var ext_patterns: [1][]const u8 = undefined;
    var filters: std.ArrayList(filepicker.Filter) = .empty;
    defer filters.deinit(self.alloc);
    switch (kind) {
        .open_file => {
            try filters.append(self.alloc, filepicker.all_files);
            if (buf_abs) |p| {
                const ext = std.fs.path.extension(p);
                if (ext.len > 1) {
                    if (std.fmt.bufPrint(&ext_pattern_buf, "*{s}", .{ext})) |pat| {
                        ext_patterns[0] = pat;
                        const label = std.fmt.bufPrint(&ext_label_buf, "{s} files", .{ext[1..]}) catch pat;
                        try filters.append(self.alloc, .{ .label = label, .patterns = &ext_patterns });
                    } else |_| {}
                }
            }
        },
        .open_workspace => try filters.append(self.alloc, workspace_filter),
        .save_as, .add_folder => {},
    }

    const name: []const u8 = if (kind == .save_as) blk: {
        const p = self.buf.ed.path orelse break :blk "";
        break :blk std.fs.path.basename(p);
    } else "";

    try self.file_dialog.dialog.open(title(kind), .{
        .mode = switch (kind) {
            .open_file, .open_workspace => .open_file,
            .save_as => .save_file,
            .add_folder => .pick_dir,
        },
        .start_dir = start,
        .name = name,
        .filters = filters.items,
        .places = places.items,
        .home = home,
    });
    self.file_dialog.kind = kind;
    self.file_dialog.force = force;
    self.status_dirty = true;
}

fn rememberDir(self: *Ui) void {
    const d = self.file_dialog.dialog.dir() orelse return;
    const copy = self.alloc.dupe(u8, d) catch return;
    if (self.file_dialog.last_dir) |old| self.alloc.free(old);
    self.file_dialog.last_dir = copy;
}

pub fn key(self: *Ui, k: glyphwire.KeyEvent) !void {
    rememberDir(self);
    try outcome(self, try self.file_dialog.dialog.key(k));
}

pub fn text(self: *Ui, t: []const u8) !void {
    rememberDir(self);
    try outcome(self, try self.file_dialog.dialog.text(t));
}

pub fn click(self: *Ui, cell: glyphwire.CellPos, clicks: u8) !void {
    rememberDir(self);
    try outcome(self, try self.file_dialog.dialog.click(cell, clicks));
}

fn outcome(self: *Ui, r: filedialog.Result) !void {
    switch (r) {
        .handled, .closed => {},
        .accept => |path| {
            defer self.alloc.free(path);
            try accept(self, path);
        },
    }
    self.status_dirty = true;
}

/// Does what the dialog was opened for with the path picked.
fn accept(self: *Ui, path: []const u8) !void {
    switch (self.file_dialog.kind) {
        .open_file => try self.openFile(path),
        // The dialog already asked before replacing a file.
        .save_as => _ = saveglue.save(self, path, .{ .read_only = true, .changed = true }, .none),
        .add_folder => try workspaceglue.addFolder(self, path),
        .open_workspace => {
            if (self.file_dialog.force) backupglue.discardBackups(self) else if (!backupglue.hotExitReady(self)) return;
            try workspaceglue.workspaceOpen(self, path);
        },
    }
}
