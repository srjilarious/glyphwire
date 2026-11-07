// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's side of its Lua extensions: starting the ones `zoe.conf.lua`
//! turns on (`ext.zig` is the runtime), running their commands from the
//! palette or a binding, the hooks they call back into the editor
//! through, and the `:extensions` list (`extlist.zig`).

const std = @import("std");
const glyphwire = @import("glyphwire");

const actions = @import("actions.zig");
const completionui = @import("completionui.zig");
const ext = @import("ext.zig");
const extlist = @import("extlist.zig");
const homepath = @import("applib").homepath;
const hoverui = @import("hoverui.zig");
const pickglue = @import("pickglue.zig");
const treepane = @import("treepane.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const Slot = ui.Slot;
const Editor = ui.Editor;

/// What an extension can reach in the editor (`ext.Host`).
const ext_host: ext.Host.VTable = .{
    .editor = hookEditor,
    .open = hookOpen,
    .message = hookMessage,
    .modified = hookModified,
};

/// The `:extensions` popup and the runtime the config started.
pub const State = struct {
    /// `:extensions`: every extension and what became of it, modal like
    /// the palette and stacked over it.
    list: extlist.Popup,
    /// The Lua extensions `zoe.conf.lua` turned on, and the commands and
    /// bindings they added (`zoe/ext.zig`). Null with no config file.
    runtime: ?*ext.Runtime = null,
};

/// `:extensions`: the built-in extensions, the user directory's, and
/// what `start` made of `config.extensions`. Modal like the
/// palette, which it closes.
pub fn openList(self: *Ui) !void {
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    pickglue.closePick(self);
    if (self.finder.isOpen()) self.finder.close();
    if (self.palette.isOpen()) self.palette.close();

    const dir = ext.userDir(self.alloc, self.environ);
    defer if (dir) |d| self.alloc.free(d);
    const user_files = if (dir) |d| try extlist.userFiles(self.alloc, self.io, d) else try self.alloc.alloc([]const u8, 0);
    defer extlist.freeNames(self.alloc, user_files);

    var built_in: [ext.bundled.len][]const u8 = undefined;
    for (ext.bundled, 0..) |b, i| built_in[i] = b.name;
    const enabled: []const ext.Enabled = if (self.ext.runtime) |rt| rt.enabled.items else &.{};

    var shown_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shown: ?[]const u8 = if (dir) |d| homepath.collapseHome(d, self.environ.get("HOME"), &shown_buf) else null;
    self.ext.list.open(try extlist.build(self.alloc, &built_in, user_files, dir, shown, enabled));
}

/// A keystroke while the extension list is open. The chord that
/// opens it closes it again, the way Ctrl+Shift+P does the palette.
pub fn listKey(self: *Ui, k: glyphwire.KeyEvent) !void {
    if (self.keymaps.lookup(self.keyScope(), k.key, k.mods) == .listExtensions) return self.ext.list.close();
    if (self.ext.list.key(k) == .accept) try acceptList(self);
}

/// Enter on a row with a user file: open it, in the buffer pane.
pub fn acceptList(self: *Ui) !void {
    const path = self.ext.list.selectedPath() orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len > buf.len) return;
    @memcpy(buf[0..path.len], path);
    self.ext.list.close();
    try self.openFile(buf[0..path.len]);
    if (self.focus == .tree) self.setFocus(.buffer);
    self.status_dirty = true;
}

/// Loads the extensions `zoe.conf.lua` lists (`zoe/ext.zig`) and binds
/// the `keys` that name their commands. Best-effort like the rest of
/// the config: each problem is logged, and the first is put in the
/// statusline so a typo isn't silent.
pub fn start(self: *Ui) void {
    const cfg = if (self.hl_config) |*c| c else return;
    // No zoe.conf.lua still loads the default-on extensions.
    const source = cfg.source orelse "";
    const rt = ext.Runtime.init(self.alloc, self.io, self.environ.get("HOME"), .{
        .ctx = self,
        .vtable = &ext_host,
    }) catch |err| {
        std.log.warn("zoe: extensions not loaded ({t})", .{err});
        return;
    };
    const dir = ext.userDir(self.alloc, self.environ);
    defer if (dir) |d| self.alloc.free(d);
    rt.load(source, dir, &ext.default_on);
    rt.resolveKeys(cfg.command_keys, cfg.keys);
    for (rt.problems.items) |p| std.log.warn("zoe: {s}", .{p});
    if (rt.problems.items.len > 0) {
        const more = rt.problems.items.len - 1;
        if (more == 0)
            self.buf.ed.setStatus("{s}", .{rt.problems.items[0]})
        else
            self.buf.ed.setStatus("{s} (+{d} more in the log)", .{ rt.problems.items[0], more });
    }
    self.ext.runtime = rt;
}

/// The extension command a key runs where the keyboard is, if any.
/// A scope's own table is read before `global`'s, extension bindings
/// and built-in ones together, so a mode can still take a chord back
/// from a global command. Never in the `:` or `/` line, which own
/// their keys.
pub fn commandFor(self: *Ui, scope: actions.Scope, key: glyphwire.Key, mods: glyphwire.Mods) ?u32 {
    const rt = self.ext.runtime orelse return null;
    if (self.focus == .buffer and self.buf.ed.inPrompt()) return null;
    if (rt.lookup(scope, key, mods)) |cmd| return cmd;
    if (scope == .global) return null;
    if (self.keymaps.table(scope).lookup(key, mods) != null) return null;
    return rt.lookup(.global, key, mods);
}

/// Runs extension command `cmd`. It may have edited the buffer,
/// opened another or said something, so everything it could touch is
/// redrawn.
pub fn runCommand(self: *Ui, cmd: u32) void {
    const rt = self.ext.runtime orelse return;
    rt.run(cmd);
    self.grp.buffer_dirty = true;
    self.grp.tabs_dirty = true;
    self.status_dirty = true;
}

pub fn hookEditor(ctx: *anyopaque) ?*Editor {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    return if (self.focus == .buffer) &self.buf.ed else null;
}

pub fn hookOpen(ctx: *anyopaque, path: []const u8) anyerror!void {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    // Opened into the buffer pane even from the tree, the way Enter
    // on a file there leaves the keyboard -- a command that opens a
    // file means to work in it.
    try self.openFile(path);
    if (self.focus == .tree) self.setFocus(.buffer);
}

pub fn hookMessage(ctx: *anyopaque, text: []const u8) void {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    self.buf.ed.setStatus("{s}", .{text});
    self.status_dirty = true;
}

pub fn hookModified(ctx: *anyopaque, path: []const u8) ?bool {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    // Compared as absolute paths: a buffer opened with `:e` may hold
    // its path relative to the cwd.
    for (self.group_list.items) |g| {
        for (g.buffers.items) |slot| {
            const p = slot.ed.path orelse continue;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const full = homepath.absoluteBuf(self.io, p, &buf) orelse p;
            if (std.mem.eql(u8, full, path)) return slot.ed.buf.dirty;
        }
    }
    return null;
}
