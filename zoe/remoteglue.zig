// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `zoe <file>` typed in this zoe's own shell panel: the request comes
//! in over `ZOE_SOCK` (`remote.zig`) and is opened here, in a tab -- or,
//! for a directory, as a workspace folder -- rather than in a second
//! zoe. `--wait` holds the asking shell until that tab is closed.

const std = @import("std");
const glyphwire = @import("glyphwire");

const lspglue = @import("lspglue.zig");
const remote = @import("remote.zig");
const treepane = @import("treepane.zig");
const workspaceglue = @import("workspaceglue.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const Slot = ui.Slot;

/// Takes `server`'s requests from now on, and hands its path to the
/// shell panel's environment (already in `environ`, which `main` put
/// it in) so the shell, and every `zoe` run in it, can find it.
pub fn attach(self: *Ui, server: *remote.Server) void {
    self.remote = server;
    self.shell.environ_map = self.environ;
}

/// `zoe <file>` / `zoe <dir>` typed into the shell panel
/// (`zoe/remote.zig`): everything the socket thread parked since the
/// last turn. A file opens as `:e` would, a directory joins the
/// sidebar as `:addfolder` would, and the keyboard comes back from
/// the panel to that one; the panel stays up, as after a click on the
/// panes.
pub fn drain(self: *Ui) void {
    const server = self.remote orelse return;
    const reqs = server.take() catch return;
    defer self.alloc.free(reqs);
    for (reqs) |p| {
        defer p.deinit(self.alloc);
        openRequest(self, p) catch |err| {
            var buf: [128]u8 = undefined;
            remote.send(p.fd, std.fmt.bufPrint(&buf, "error: {t}\n", .{err}) catch "error\n");
            remote.close(p.fd);
        };
    }
}

/// One request: answered, and its connection closed or, for
/// `--wait`, left with the tab to close. An error leaves both to the
/// caller.
fn openRequest(self: *Ui, p: remote.Pending) !void {
    const req = p.req;
    switch (req.kind) {
        .dir => {
            try workspaceglue.addFolder(self, req.path);
            self.blurShell();
            if (!self.side.visible) try treepane.setTreeVisible(self, true);
            self.setFocus(.tree);
            // Nothing to wait on: a folder has no tab to close.
            remote.send(p.fd, "ok\n");
            remote.close(p.fd);
        },
        .file => {
            // The request's path is absolute and a tab's is whatever
            // was typed, so an open tab is found by its absolute
            // spelling and then switched to by its own.
            const open = findAbsolute(self, req.path);
            try self.openFile(if (open) |slot| slot.ed.path.? else req.path);
            // `openFile` refuses a binary file with only a status
            // message, leaving the tab that was shown.
            const shown = lspglue.slotAbs(self, self.buf);
            if (shown == null or !std.mem.eql(u8, shown.?, req.path)) {
                var buf: [512]u8 = undefined;
                const why = if (self.buf.ed.status.items.len > 0) self.buf.ed.status.items else "can't open";
                remote.send(p.fd, std.fmt.bufPrint(&buf, "error: {s}\n", .{why}) catch "error: can't open\n");
                remote.close(p.fd);
                return;
            }
            if (req.line) |line| {
                self.buf.ed.gotoStartLine(line);
                self.grp.buffer_dirty = true;
            }
            self.blurShell();
            self.setFocus(.buffer);
            remote.send(p.fd, "ok\n");
            if (req.wait) {
                self.buf.doc.waiters.append(self.alloc, p.fd) catch remote.close(p.fd);
            } else {
                remote.close(p.fd);
            }
        },
    }
}

/// The open buffer whose file is `abs`, in any group.
pub fn findAbsolute(self: *Ui, abs: []const u8) ?*Slot {
    for (self.group_list.items) |g| {
        for (g.buffers.items) |slot| {
            const p = lspglue.slotAbs(self, slot) orelse continue;
            if (std.mem.eql(u8, p, abs)) return slot;
        }
    }
    return null;
}
