// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The context switcher's `x`: kill the program on one context.
//!
//! A hangup first (SIGHUP), the signal a closing terminal sends, so a
//! program that cleans up on it gets to: zoe keeps its backups, a shell
//! hangs up its jobs. Whatever is still there after `grace_ms` gets
//! SIGKILL. Nothing asks first; the switcher is already a deliberate
//! place to be.
//!
//! What gets signalled depends on who started the program:
//!
//! - The host (a spawned shell, a pane's own program): its whole process
//!   group, through `PaneProcs.signalContext`, which also marks the death
//!   as asked for so the pane closes instead of holding open on SIGKILL.
//! - `main` (the root pane's first shell): that pid, and `App` is told
//!   the death was asked for.
//! - Anything else (a program run from a shell): the peers of the
//!   connections behind the context (`Server.contextPids`).
//!
//! Once the program is gone the usual exits follow: its context leaves
//! the pane's stack, a pane whose last context went closes, and a window
//! whose last pane went closes. Nothing here closes panes or windows
//! itself.
//!
//! The SIGKILL goes out only while the context still exists, so a pid
//! the kernel has handed to some new process in the meantime is never
//! hit: the context outlives its program only for as long as the program
//! is alive.

const std = @import("std");
const glyphwire = @import("glyphwire");

const app_mod = @import("app.zig");

const App = app_mod.App;

/// How long a hung-up program has to go before it is killed.
pub const grace_ms: f64 = 2000;

pub const Kills = struct {
    pending: [max_pending]Pending = undefined,
    len: usize = 0,

    const max_pending = 16;

    const Pending = struct {
        pane: glyphwire.PaneHandle,
        context: glyphwire.ContextHandle,
        left_ms: f64,
    };

    /// Hangs up the program on `context` in `pane`, and queues the
    /// SIGKILL that follows if it is still there after `grace_ms`.
    pub fn start(self: *Kills, app: *App, pane: glyphwire.PaneHandle, context: glyphwire.ContextHandle) void {
        if (!signal(app, pane, context, .HUP)) {
            std.log.warn("glyphwire-host: context {d} has no local process to kill", .{context});
            return;
        }
        for (self.pending[0..self.len]) |p| {
            if (p.context == context) return;
        }
        if (self.len == max_pending) return;
        self.pending[self.len] = .{ .pane = pane, .context = context, .left_ms = grace_ms };
        self.len += 1;
    }

    /// One frame: drops kills whose context has gone, and sends SIGKILL
    /// to those whose grace has run out.
    pub fn tick(self: *Kills, app: *App, delta_ms: f64) void {
        var i: usize = 0;
        while (i < self.len) {
            const p = &self.pending[i];
            p.left_ms -= delta_ms;
            const alive = contextAlive(app, p.context);
            if (alive and p.left_ms > 0) {
                i += 1;
                continue;
            }
            if (alive) {
                std.log.info("glyphwire-host: context {d} ignored the hangup; killing it", .{p.context});
                _ = signal(app, p.pane, p.context, .KILL);
            }
            self.pending[i] = self.pending[self.len - 1];
            self.len -= 1;
        }
    }
};

fn contextAlive(app: *App, context: glyphwire.ContextHandle) bool {
    const server = app.server;
    const session_lock = server.lockSession();
    defer session_lock.unlock();
    return server.session.contextPtr(context) != null;
}

/// Sends `sig` to whatever runs on `context`, by who started it (see the
/// module doc). False when no local process could be found.
fn signal(app: *App, pane: glyphwire.PaneHandle, context: glyphwire.ContextHandle, sig: std.posix.SIG) bool {
    if (app.pane_procs) |pp| {
        if (pp.signalContext(pane, context, sig)) return true;
        if (pane == glyphwire.root_pane_handle and context == glyphwire.root_context_handle) {
            if (pp.rootShellPid()) |pid| {
                app.root_kill_requested = true;
                std.posix.kill(pid, sig) catch {};
                return true;
            }
        }
    }
    var buf: [16]std.posix.pid_t = undefined;
    const pids = app.server.contextPids(context, &buf);
    for (pids) |pid| std.posix.kill(pid, sig) catch {};
    return pids.len > 0;
}
