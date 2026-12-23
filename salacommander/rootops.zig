// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The Super+F-key forms run as root, from the commander's side: asking
//! for the password (`sudoAuthorize`), running the helper and answering
//! its questions with the usual dialogs (`runSudo`), and `sudoedit` for
//! Super+F4 (`editAsRoot`). The helper and its wire format are
//! `sudo.zig`'s.

const std = @import("std");
const fileops = @import("applib").fileops;
const attrs = @import("attrs.zig");
const dialog_mod = @import("dialog.zig");
const sudo = @import("sudo.zig");
const Dialog = dialog_mod.Dialog;
const modal = @import("modal.zig");
const launch = @import("launch.zig");
const Landing = launch.Landing;
const Ui = @import("ui.zig").Ui;

/// sudoedit: sudo copies `path` somewhere you can write, runs the
/// editor on the copy *as you*, and puts it back as root if it
/// changed. Safer than an editor running as root, and a missing file
/// is created on save. sudo's refusals ("editing files in a writable
/// directory is not permitted") land in the bar.
pub fn editAsRoot(self: *Ui, template: []const u8, path: []const u8, land: ?Landing) !void {
    if (!try sudoAuthorize(self)) return;
    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();
    // Opens in the pane we are in now, but not on our screen.
    var env = self.shell.openedEnv() catch |err| switch (err) {
        error.NoEnvironment => null,
        else => |e| return e,
    };
    defer if (env) |*e| e.deinit();
    const argv = sudo.editArgv(arena.allocator(), if (env) |*e| e else null, template, path) catch |err| {
        return self.setMessage("editor \"{s}\": {t}", .{ template, err });
    };
    // `runInSessionAs` keeps it until sudoedit exits, and closes it.
    try self.runInSessionAs(argv, "sudoedit", sudo.Complaint.open(), self.startDir(path), land);
}

pub fn runAttrsAsRoot(self: *Ui, op: attrs.Operation) !?fileops.Result {
    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();
    return runSudo(self, try attrs.helperArgs(arena.allocator(), op));
}

/// Runs the sudo helper for `args` (see `sudo.Op`), after the
/// password if sudo wants one. Null when it didn't run.
pub fn runSudo(self: *Ui, args: []const []const u8) !?fileops.Result {
    if (!try sudoAuthorize(self)) return null;
    const exe = try std.process.executablePathAlloc(self.io, self.alloc);
    defer self.alloc.free(exe);
    const outcome = try sudo.run(self.io, self.alloc, exe, args, self.fileHooks());
    defer outcome.deinit(self.alloc);
    switch (outcome) {
        .result => |r| return r,
        .failed => |why| {
            self.setMessage("sudo: {s}", .{why});
            return null;
        },
    }
}

/// `runSudo` for a one-shot operation (mkdir, rename), as the error
/// it failed with, so its caller reads it like the in-process call's.
/// `error.NotRun` when it never ran.
pub fn runSudoSingle(self: *Ui, args: []const []const u8) anyerror!void {
    const r = (try runSudo(self, args)) orelse return error.NotRun;
    if (r.first_error) |err| return err;
}

/// Makes sure sudo will run things without asking: straight through
/// when it remembers a recent password (or needs none), otherwise a
/// masked password dialog, three tries as sudo itself gives. False
/// when cancelled or refused; a refusal is said in the bar.
pub fn sudoAuthorize(self: *Ui) !bool {
    if (sudo.hasCachedCredentials(self.io)) return true;
    var why: ?[]u8 = null;
    defer if (why) |w| self.alloc.free(w);
    for (0..3) |_| {
        const prompt = if (why) |w|
            try std.fmt.allocPrint(self.alloc, "{s}\nPassword for sudo:", .{w})
        else
            try self.alloc.dupe(u8, "Password for sudo:");
        defer self.alloc.free(prompt);
        var d = try Dialog.init(self.alloc, "sudo", prompt, &dialog_mod.ok_cancel, .{ .input = "", .masked = true });
        defer d.deinit(self.alloc);
        if (try modal.runDialog(self, &d) != .ok) return false;

        self.setMessage("checking the password...", .{});
        self.renderBar() catch {};
        switch (try sudo.checkPassword(self.io, self.alloc, d.inputText())) {
            .ok => {
                self.setMessage("", .{});
                return true;
            },
            .rejected => |w| {
                if (why) |old| self.alloc.free(old);
                why = w;
            },
        }
    }
    self.setMessage("sudo: {s}", .{why.?});
    return false;
}
