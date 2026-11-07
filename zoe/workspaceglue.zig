// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The sidebar's folders and the editor layout as something that lasts:
//! `:cd`, `:addfolder` / `:rmfolder`, `.zoe-workspace` files (`:wssave`,
//! `:wsopen`; the format is `workspace.zig`'s) and the session memory a
//! run without one keeps in XDG state (`session.zig`).
//!
//! A snapshot walks the group layout into a split tree with each
//! group's tabs and the sidebar's width; restoring one tears the editor
//! groups down to a single scratch tab and rebuilds them, putting the
//! dragged ratios back once the host has the new splits.

const std = @import("std");
const glyphwire = @import("glyphwire");

const backupglue = @import("backupglue.zig");
const completionui = @import("completionui.zig");
const groups = @import("groups.zig");
const homepath = @import("applib").homepath;
const hoverui = @import("hoverui.zig");
const langconf = @import("langconf.zig");
const lspglue = @import("lspglue.zig");
const render_ui = @import("render.zig");
const session = @import("session.zig");
const tabs = @import("tabs.zig");
const tabtip = @import("tabtip.zig");
const theming = @import("theming.zig");
const treepane = @import("treepane.zig");
const zoe_workspace = @import("workspace.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const groupops = @import("groupops.zig");
const mouse = @import("mouse.zig");
const Slot = ui.Slot;
const Group = ui.Group;
const Tree = ui.Tree;

/// Where this session's layout is written, and `:cd -`'s way back.
pub const State = struct {
    /// The `.zoe-workspace` this session was opened from or last saved
    /// to, absolute and owned: where a bare `:wssave` writes.
    file: ?[]u8 = null,
    /// Whether this session's editor groups are its session file's to
    /// write (`zoe/session.zig`). False when it was started on a file,
    /// which leaves the groups saved there alone and updates only the
    /// sidebar.
    session_layout: bool = true,
    /// The working directory before the last `:cd`, for `:cd -`. Owned.
    prev_cwd: ?[]u8 = null,
};

/// `:cd` -- change the process working directory and re-root the
/// file tree there. `target` is null for `$HOME`, `"-"` for the
/// previous directory, `~/...` for a home-relative path, or a plain
/// path. The previous directory is remembered for the next `:cd -`.
pub fn changeDir(self: *Ui, target: ?[]const u8) void {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dest: []const u8 = blk: {
        const t = target orelse break :blk self.environ.get("HOME") orelse {
            self.buf.ed.setStatus("E: $HOME not set", .{});
            return;
        };
        if (std.mem.eql(u8, t, "-")) break :blk self.ws.prev_cwd orelse {
            self.buf.ed.setStatus("E: no previous directory", .{});
            return;
        };
        break :blk homepath.expandHome(t, self.environ.get("HOME"), &home_buf);
    };

    // Remember the current directory before leaving it.
    var cur_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cur_n = std.process.currentPath(self.io, &cur_buf) catch 0;

    std.process.setCurrentPath(self.io, dest) catch {
        self.buf.ed.setStatus("E344: Can't chdir to \"{s}\"", .{dest});
        return;
    };

    if (cur_n > 0) {
        if (self.alloc.dupe(u8, cur_buf[0..cur_n])) |owned| {
            if (self.ws.prev_cwd) |p| self.alloc.free(p);
            self.ws.prev_cwd = owned;
        } else |_| {}
    }

    var new_buf: [std.fs.max_path_bytes]u8 = undefined;
    const new_n = std.process.currentPath(self.io, &new_buf) catch 0;
    const new_root = if (new_n > 0) new_buf[0..new_n] else dest;

    // A workspace's folders aren't the cwd, so `:cd` leaves them be:
    // it moves where relative paths resolve and nothing else.
    if (self.tree.multiRoot()) {
        self.buf.ed.setStatus("{s}", .{new_root});
        self.status_dirty = true;
        return;
    }

    // Re-root the tree at the resolved absolute cwd. (A name field
    // can't be up -- `:cd` is typed in the buffer pane, and leaving
    // the tree closed it -- but its rows are about to vanish.)
    treepane.cancelTreeEdit(self);

    if (Tree.init(self.alloc, self.io, new_root, self.tree.visible)) |fresh| {
        // A search's candidates are indices into the listing that is
        // about to be replaced.
        treepane.cancelFind(self);
        self.tree.deinit();
        self.tree = fresh;
        self.side.scroll = .{};
        self.side.scroll_pending = null;
        self.client.setLayerScrollOffset(self.side.layer, 0, 0) catch {};
        self.syncContentSizes() catch {};
    } else |_| {}

    render_ui.markTreeDirty(self, .full);
    self.status_dirty = true;
    self.buf.ed.setStatus("{s}", .{new_root});
}

/// `:addfolder <dir>` -- another folder in the sidebar, at the end,
/// open. The first one added to a single-folder tree turns it into a
/// workspace: the existing folder gets a header of its own.
pub fn addFolder(self: *Ui, target: ?[]const u8) !void {
    self.status_dirty = true;
    const t = target orelse {
        self.buf.ed.setStatus("E471: Argument required", .{});
        return;
    };
    // Normalized, so `../x` and `x/` name the folder the same way the
    // tree's root list does and a duplicate is caught.
    const abs = homepath.absolute(self.io, self.alloc, t) catch |err| {
        self.buf.ed.setStatus("E: {s}: {t}", .{ t, err });
        return;
    };
    defer self.alloc.free(abs);
    const st = std.Io.Dir.cwd().statFile(self.io, abs, .{}) catch {
        self.buf.ed.setStatus("E: no such directory: {s}", .{abs});
        return;
    };
    if (st.kind != .directory) {
        self.buf.ed.setStatus("E: not a directory: {s}", .{abs});
        return;
    }

    // Row indices are about to move under both.
    treepane.cancelFind(self);
    treepane.cancelTreeEdit(self);
    const name = zoe_workspace.defaultName(abs);
    if (!try self.tree.addRoot(self.io, .{ .path = abs, .name = name })) {
        self.buf.ed.setStatus("\"{s}\" is already in the workspace", .{abs});
        return;
    }
    if (self.servers.pool) |*pool| pool.addFolder(abs, name) catch {};
    if (self.tree.headerRow(self.tree.roots.items.len - 1)) |row| self.tree.cursor = row;
    try treeChanged(self);
    self.buf.ed.setStatus("added folder {s}", .{abs});
}

/// `:rmfolder [dir]` -- takes a folder out of the sidebar (never off
/// the disk): the one named, or the one the tree's cursor is in.
/// The last folder stays.
pub fn removeFolder(self: *Ui, target: ?[]const u8) !void {
    self.status_dirty = true;
    const index: usize = if (target) |t| blk: {
        const abs = homepath.absolute(self.io, self.alloc, t) catch |err| {
            self.buf.ed.setStatus("E: {s}: {t}", .{ t, err });
            return;
        };
        defer self.alloc.free(abs);
        break :blk self.tree.rootIndex(abs) orelse {
            self.buf.ed.setStatus("E: not a workspace folder: {s}", .{abs});
            return;
        };
    } else blk: {
        const e = self.tree.at(self.tree.cursor) orelse {
            self.buf.ed.setStatus("E471: Argument required", .{});
            return;
        };
        break :blk e.root;
    };
    if (!self.tree.multiRoot()) {
        self.buf.ed.setStatus("E: can't remove the only folder", .{});
        return;
    }

    treepane.cancelFind(self);
    treepane.cancelTreeEdit(self);
    const path = try self.alloc.dupe(u8, self.tree.roots.items[index].path);
    defer self.alloc.free(path);
    try self.tree.removeRoot(self.io, index);
    if (self.servers.pool) |*pool| pool.removeFolder(path);
    try treeChanged(self);
    self.buf.ed.setStatus("removed folder {s}", .{path});
}

/// `:wssave [file]`: the named file, or the one this session was
/// opened from or last saved to. A name with no workspace extension
/// gets `.zoe-workspace`. False when nothing was written; the
/// status line says why.
pub fn workspaceSave(self: *Ui, target: ?[]const u8) bool {
    self.status_dirty = true;
    const path = target orelse self.ws.file orelse {
        self.buf.ed.setStatus("E32: No workspace file name (:wssave <file>)", .{});
        return false;
    };
    var arena_state = std.heap.ArenaAllocator.init(self.alloc);
    defer arena_state.deinit();
    const snap = workspaceSnapshot(self, arena_state.allocator()) catch |err| {
        self.buf.ed.setStatus("E: can't save the workspace ({t})", .{err});
        return false;
    };
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_n = std.process.currentPath(self.io, &cwd_buf) catch {
        self.buf.ed.setStatus("E: cannot read working directory", .{});
        return false;
    };
    const abs = zoe_workspace.save(self.alloc, self.io, cwd_buf[0..cwd_n], path, snap) catch |err| {
        switch (err) {
            error.VscodeWorkspace => self.buf.ed.setStatus("E: zoe doesn't write .code-workspace files; save to a .zoe-workspace", .{}),
            else => self.buf.ed.setStatus("E212: Can't write workspace {s} ({t})", .{ path, err }),
        }
        return false;
    };
    // `path` may be the old `ws.file`; it isn't read past `save`.
    if (self.ws.file) |old| self.alloc.free(old);
    self.ws.file = abs;
    self.buf.ed.setStatus("workspace saved: {s}", .{abs});
    return true;
}

/// On the way out (`:q`, `:wq`, the window closing): rewrites the
/// `.zoe-workspace` this session was opened from or last saved to,
/// unless `workspace_autosave = false`. A session with no such file
/// (plain directories, a `.code-workspace`) has nothing to write.
/// False when the write failed, which `:q` takes as a reason to stay;
/// `:q!` doesn't ask.
pub fn autosaveWorkspace(self: *Ui) bool {
    if (self.ws.file == null) {
        saveSession(self);
        return true;
    }
    if (self.config) |cfg| if (!cfg.workspace_autosave) return true;
    return workspaceSave(self, null);
}

/// What `:wssave` writes, borrowing from the tree, the slots and `th`
/// -- valid until any of them changes. `arena` holds the rest.
pub fn workspaceSnapshot(self: *Ui, arena: std.mem.Allocator) !zoe_workspace.Snapshot {
    const folders = try arena.alloc(zoe_workspace.FolderSpec, self.tree.roots.items.len);
    for (self.tree.roots.items, folders) |r, *f| f.* = .{ .path = r.path, .name = r.name };
    treepane.syncTreeCols(self);
    return .{
        .sidebar = .{ .width = self.side.cols, .visible = self.side.visible },
        .folders = folders,
        .theme = switch (self.theme_source) {
            .named => self.th.name(),
            // Reopening follows `zoe.conf.lua` by itself.
            .config => null,
            // Reopening would take `zoe.conf.lua`'s theme if it sets
            // one, so following the window has to be written down.
            .window => if (theming.configSetsTheme(self)) "window" else null,
        },
        .editors = try snapshotNode(self, arena, self.layout.root),
    };
}

/// Where this session remembers itself when it has no `.zoe-workspace`
/// (`zoe/session.zig`), owned, or null with `session_memory = "off"`
/// or no state directory. Keyed by the sidebar's folders as they are
/// now under `"folders"`, so a session reopened over the same folders
/// finds what the last one left.
pub fn sessionPath(self: *Ui) ?[]u8 {
    const memory: session.Memory = if (self.config) |cfg| cfg.session_memory else .global;
    var folders: [64][]const u8 = undefined;
    const n = @min(self.tree.roots.items.len, folders.len);
    for (self.tree.roots.items[0..n], folders[0..n]) |r, *f| f.* = r.path;
    return session.filePath(self.alloc, self.environ, memory, folders[0..n]) catch null;
}

/// Writes the session file on the way out of a session with no
/// `.zoe-workspace`: the sidebar, and the editor groups unless it was
/// started on a file (`session_layout`), in which case the groups
/// already in the file are written back unchanged. The theme is left
/// out: a plain session's comes from `zoe.conf.lua` or the window.
/// Best-effort and silent, since this is a convenience and never a
/// reason for `:q` to stay.
pub fn saveSession(self: *Ui) void {
    const path = sessionPath(self) orelse return;
    defer self.alloc.free(path);
    var arena_state = std.heap.ArenaAllocator.init(self.alloc);
    defer arena_state.deinit();
    var snap = workspaceSnapshot(self, arena_state.allocator()) catch return;
    snap.theme = null;
    var previous: ?zoe_workspace.Workspace = null;
    defer if (previous) |*p| p.deinit();
    if (!self.ws.session_layout) {
        previous = session.load(self.alloc, self.io, path);
        snap.editors = if (previous) |p| (if (p.editors) |e| e.root else null) else null;
    }
    session.save(self.alloc, self.io, path, snap) catch {};
}

pub fn snapshotNode(self: *Ui, arena: std.mem.Allocator, node: *const groups.Node) !*const zoe_workspace.EditorNode {
    const out = try arena.create(zoe_workspace.EditorNode);
    switch (node.kind) {
        .split => |s| {
            const ratio = try splitRatio(self, s.handle);
            out.* = .{ .split = .{
                .orientation = switch (s.axis) {
                    .vertical => .vertical,
                    .horizontal => .horizontal,
                },
                .ratio = ratio,
                .first = try snapshotNode(self, arena, s.first),
                .second = try snapshotNode(self, arena, s.second),
            } };
        },
        .leaf => |id| {
            const g = groupops.groupById(self, id);
            var files: std.ArrayList([]const u8) = .empty;
            var active: usize = 0;
            for (g.buffers.items, 0..) |slot, i| {
                // A scratch buffer has no file to come back from.
                const abs = lspglue.slotAbs(self, slot) orelse continue;
                if (i == g.active) active = files.items.len;
                try files.append(arena, abs);
            }
            out.* = .{ .group = .{ .files = files.items, .active = active, .focused = g == self.grp } };
        },
    }
    return out;
}

/// The first child's share of a two-child split, as the host holds
/// it now: the weights the user dragged the band to, read back with
/// `get_split`. A split whose children aren't both weighted (none of
/// zoe's, today) falls back to the cells each took at the last layout.
pub fn splitRatio(self: *Ui, handle: glyphwire.SplitHandle) !f32 {
    var state = try self.client.getSplit(handle);
    defer state.deinit();
    const children = state.value().children;
    if (children.len != 2) return 0.5;
    const a = children[0];
    const b = children[1];
    if (a.weight != null and b.weight != null) {
        const wa = @max(a.weight.?, 0);
        const wb = @max(b.weight.?, 0);
        return if (wa + wb <= 0) 0.5 else wa / (wa + wb);
    }
    const total = a.extent + b.extent;
    return if (total == 0) 0.5 else @as(f32, @floatFromInt(a.extent)) / @as(f32, @floatFromInt(total));
}

/// `:wsopen <file>`: the workspace's folders replace the sidebar's,
/// every tab closes and its editor groups come back in their place,
/// and its theme (or, when it names none, zoe's usual choice) applies.
/// The caller has already refused it over a modified buffer.
pub fn workspaceOpen(self: *Ui, path: []const u8) !void {
    self.status_dirty = true;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_n = std.process.currentPath(self.io, &cwd_buf) catch {
        self.buf.ed.setStatus("E: cannot read working directory", .{});
        return;
    };
    const cwd = cwd_buf[0..cwd_n];
    var ws = zoe_workspace.load(self.alloc, self.io, cwd, path) catch |err| {
        self.buf.ed.setStatus("E: can't read workspace {s} ({t})", .{ path, err });
        return;
    };
    defer ws.deinit();
    // From here on only `abs` names the file: `path` may borrow the
    // `:` line of an editor `resetEditors` is about to free.
    const abs = try std.fs.path.resolve(self.alloc, &.{ cwd, path });
    errdefer self.alloc.free(abs);

    try replaceFolders(self, ws.folders.items);
    // The first folder becomes the cwd, as it does on the command line.
    std.process.setCurrentPath(self.io, ws.folders.items[0].path) catch {};
    try resetEditors(self);
    var restore_err: ?anyerror = null;
    if (ws.editors) |e| restoreEditors(self, e.root) catch |err| {
        restore_err = err;
    };
    const theme_found = applyWorkspaceTheme(self, ws.theme);
    if (ws.sidebar) |sb| {
        // Read the current width first so `setTreeVisible`'s own
        // read-back can't overwrite the workspace's.
        treepane.syncTreeCols(self);
        if (self.focus == .tree and !sb.visible) self.setFocus(.buffer);
        self.side.visible = sb.visible;
        self.side.cols = sb.width;
        self.client.setLayerVisible(self.side.layer, sb.visible) catch {};
        try self.applySplitChildren();
        render_ui.markTreeDirty(self, .full);
    }

    if (!theme_found) {
        self.buf.ed.setStatus("E185: Cannot find color scheme '{s}' (workspace theme ignored)", .{ws.theme.?});
    } else if (restore_err) |err| {
        self.buf.ed.setStatus("E: couldn't restore the workspace's editors ({t})", .{err});
    } else {
        self.buf.ed.setStatus("workspace: {s}", .{abs});
    }

    // Only zoe's own format is somewhere a bare `:wssave` may write.
    if (self.ws.file) |old| self.alloc.free(old);
    self.ws.file = null;
    if (zoe_workspace.formatOf(abs) == .zoe) self.ws.file = abs else self.alloc.free(abs);
    // With `ws.file` set: the new scope is what picks them.
    backupglue.restoreUntitled(self);
}

/// Re-roots the sidebar on `folders`, telling the language servers
/// which folders came and went.
pub fn replaceFolders(self: *Ui, folders: []const zoe_workspace.Folder) !void {
    const specs = try self.alloc.alloc(Tree.RootSpec, folders.len);
    defer self.alloc.free(specs);
    for (folders, specs) |f, *s| s.* = .{ .path = f.path, .name = f.name };
    const fresh = try Tree.initRoots(self.alloc, self.io, specs, self.tree.visible);

    // Row indices are about to mean nothing.
    treepane.cancelFind(self);
    treepane.cancelTreeEdit(self);
    if (self.servers.pool) |*pool| {
        // New folders first, so a server never sees an empty workspace.
        for (folders) |f| {
            if (self.tree.rootIndex(f.path) == null) pool.addFolder(f.path, f.name) catch {};
        }
        for (self.tree.roots.items) |r| {
            const kept = for (folders) |f| {
                if (std.mem.eql(u8, f.path, r.path)) break true;
            } else false;
            if (!kept) pool.removeFolder(r.path);
        }
    }
    self.tree.deinit();
    self.tree = fresh;
    self.side.scroll = .{};
    self.side.scroll_pending = null;
    self.client.setLayerScrollOffset(self.side.layer, 0, 0) catch {};
    try treeChanged(self);
}

/// Closes every tab and every group but one, leaving the single group
/// with one scratch buffer that a fresh zoe starts with. Modified
/// buffers are thrown away: callers check first.
pub fn resetEditors(self: *Ui) !void {
    self.pointer.tab_drag = null;
    mouse.showDropTarget(self, null);
    self.pointer.text_drag = null;
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    tabtip.dismiss(self);
    self.tab_tip = .{};
    while (self.group_list.items.len > 1) {
        const g = self.group_list.items[self.group_list.items.len - 1];
        const removed = self.layout.remove(g.id) catch break;
        // While `g` still has its tabs: `focusGroup` repaints it.
        if (g == self.grp) groupops.focusGroup(self, groupops.groupById(self, removed.focus));
        releaseSlots(self, g);
        try groupops.dropGroup(self, g, removed);
    }
    const g = self.grp;
    const fresh = try self.newSlot(null);
    releaseSlots(self, g);
    g.buffers.append(self.alloc, fresh) catch |err| {
        fresh.deinit(self.alloc);
        return err;
    };
    g.active = 0;
    g.strip.reset();
    self.buf = fresh;
    g.markRedraw();
}

/// Closes and frees every buffer in `g`, leaving its list empty.
pub fn releaseSlots(self: *Ui, g: *Group) void {
    for (g.buffers.items) |slot| {
        if (slot.doc.refs == 1) lspglue.lspDidClose(self, slot);
        slot.deinit(self.alloc);
    }
    g.buffers.clearRetainingCapacity();
}

/// Rebuilds a saved `editors` tree from the single group zoe has at
/// startup (or after `resetEditors`): each split grows a group off the
/// one before it, each group opens its files, and the saved group gets
/// the keyboard. The split proportions go on last, once every split
/// they name exists: each new split starts out at even weights.
pub fn restoreEditors(self: *Ui, root: *const zoe_workspace.EditorNode) !void {
    std.debug.assert(self.group_list.items.len == 1);
    var focus: ?*Group = null;
    try restoreNode(self, root, self.grp, &focus);
    try applyRatios(self, self.layout.root, root);
    if (focus) |g| groupops.focusGroup(self, g);
    for (self.group_list.items) |each| each.markRedraw();
}

pub fn restoreNode(self: *Ui, node: *const zoe_workspace.EditorNode, g: *Group, focus: *?*Group) !void {
    switch (node.*) {
        .split => |s| {
            // `g` keeps the first half, as `:vsplit` / `:split` leave
            // it, so the layout grows the same shape the file has.
            const g2 = try groupops.insertGroup(self, g, switch (s.orientation) {
                .vertical => .vertical,
                .horizontal => .horizontal,
            }, .after);
            const scratch = try self.newSlot(null);
            g2.buffers.append(self.alloc, scratch) catch |err| {
                scratch.deinit(self.alloc);
                return err;
            };
            try restoreNode(self, s.first, g, focus);
            try restoreNode(self, s.second, g2, focus);
        },
        .group => |spec| {
            if (spec.focused) focus.* = g;
            try fillGroup(self, g, spec);
        },
    }
}

/// Opens a saved group's files as `g`'s tabs. A file gone since the
/// save is skipped rather than coming back as an empty `[New]` buffer,
/// and so is one already open in another group (a file is only ever
/// open in one). The untouched scratch buffer `g` started with makes
/// way once anything real opens.
pub fn fillGroup(self: *Ui, g: *Group, spec: zoe_workspace.EditorGroup) !void {
    const scratch: ?*Slot = if (g.buffers.items.len == 1 and isPristineScratch(g.buffers.items[0])) g.buffers.items[0] else null;
    var shown: ?*Slot = null;
    for (spec.files, 0..) |path, i| {
        _ = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch continue;
        // Open in an earlier group: this one gets a view of it.
        const open: ?*Slot = if (self.findPath(path)) |at| at.group.buffers.items[at.index] else null;
        if (open) |o| {
            if (g.viewOf(o.doc) != null) continue;
        }
        const slot = (if (open) |o| self.newView(o) else self.newSlot(path)) catch |err| switch (err) {
            error.NotTextFile => continue,
            else => return err,
        };
        g.buffers.append(self.alloc, slot) catch |err| {
            slot.deinit(self.alloc);
            return err;
        };
        if (i == spec.active) shown = slot;
    }
    if (scratch) |s| {
        if (g.buffers.items.len > 1) {
            _ = g.buffers.orderedRemove(0);
            s.deinit(self.alloc);
        }
    }
    g.active = 0;
    for (g.buffers.items, 0..) |s, i| {
        if (s == shown) g.active = i;
    }
    if (g == self.grp) self.buf = g.slot();
    g.markRedraw();
}

pub fn isPristineScratch(slot: *const Slot) bool {
    return slot.ed.path == null and !slot.ed.buf.dirty and slot.ed.buf.len() == 0;
}

/// Sends each saved split's proportions to the host split that
/// stands for it. `node` and `spec` have the same shape, since
/// `restoreNode` built one from the other.
pub fn applyRatios(self: *Ui, node: *const groups.Node, spec: *const zoe_workspace.EditorNode) !void {
    const s = switch (node.kind) {
        .split => |s| s,
        .leaf => return,
    };
    const ss = switch (spec.*) {
        .split => |x| x,
        .group => return,
    };
    try self.client.setSplitChildren(s.handle, &.{
        groupops.layoutChildWeighted(self, s.first, ss.ratio),
        groupops.layoutChildWeighted(self, s.second, 1 - ss.ratio),
    });
    try applyRatios(self, s.first, ss.first);
    try applyRatios(self, s.second, ss.second);
}

/// A workspace's theme (a theme's name, `window` or `config`), or --
/// when it names none -- the choice zoe makes at startup:
/// `zoe.conf.lua`'s own theme, else the window's. False when `name`
/// doesn't resolve, in which case the usual choice applies instead.
pub fn applyWorkspaceTheme(self: *Ui, name: ?[]const u8) bool {
    const cfg: ?*langconf.Config = if (self.config) |*c| c else null;
    const named: ?theming.ThemeChoice = if (name) |n| theming.resolveThemeChoice(cfg, n) else null;
    const found = name == null or named != null;
    theming.setThemeChoice(self, named orelse theming.resolveThemeChoice(cfg, null).?) catch {};
    return found;
}

/// After the listing changed shape under code that isn't a plain
/// expand or collapse: the viewport pulled back, the grid resized, the
/// cursor followed, everything repainted.
pub fn treeChanged(self: *Ui) !void {
    treepane.clampTreeScroll(self);
    try self.syncContentSizes();
    treepane.scrollTreeToCursor(self);
    render_ui.markTreeDirty(self, .full);
}
