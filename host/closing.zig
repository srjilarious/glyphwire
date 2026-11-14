// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Closing the window while pane scopes are alive (see `pane_scope`).
//!
//! A program in a scope is outside the host's own unit, so the window
//! going no longer takes it along. The host stops each scope it made
//! instead, and it does so with the window still up, saying what it is
//! waiting for: a close that hung for five seconds with nothing on
//! screen would look like a frozen terminal.
//!
//! Two phases, both driven from `App.update` once a close begins:
//!
//! 1. **flushing**: every client gets the `shutdown` notification, and
//!    the host waits up to `grace_ms` for the scopes to empty on their
//!    own. gw-shell saves its history and exits on that notification, so
//!    an ordinary close usually ends here.
//! 2. **stopping**: whatever is still running is stopped through
//!    `systemctl --user stop`, on a thread so the window keeps drawing:
//!    SIGTERM, then SIGKILL after `pane_scope.stop_timeout`.
//!
//! With no scopes (none made, or all already gone) closing is what it
//! always was: `begin` says so and `main` sends `shutdown` after the
//! window is gone.

const std = @import("std");
const app_mod = @import("app.zig");
const pane_scope = @import("pane_scope.zig");

const App = app_mod.App;

/// How long clients get to save and exit on `shutdown` before their
/// scopes are stopped. The same grace `main` gives the root shell when
/// there are no scopes.
pub const grace_ms: u32 = 1500;

pub const Closing = struct {
    app: *App,
    phase: Phase = .open,
    /// When `flushing` began.
    started_ms: i64 = 0,
    /// The scopes being stopped, for the overlay's count. Owned.
    units: [][]u8 = &.{},
    thread: ?std.Thread = null,
    /// Set by the stop thread when `systemctl` returns.
    stopped: std.atomic.Value(bool) = .init(false),

    pub const Phase = enum { open, flushing, stopping, finished };

    pub fn deinit(self: *Closing) void {
        if (self.thread) |t| t.join();
        self.thread = null;
        pane_scope.freeUnits(self.app.alloc, self.units);
        self.units = &.{};
    }

    /// Starts closing the window. Returns whether the window has to stay
    /// up for it; false means there is nothing to wait for and the caller
    /// closes as before.
    pub fn begin(self: *Closing) bool {
        if (self.phase != .open) return self.phase != .finished;
        const scopes = self.app.scopes orelse return false;
        const live = scopes.liveUnits(self.app.alloc) catch return false;
        if (live.len == 0) {
            pane_scope.freeUnits(self.app.alloc, live);
            return false;
        }
        self.units = live;

        self.app.server.reportShutdown(self.app.alloc, grace_ms) catch {};
        if (self.app.shutdown_sent) |flag| flag.* = true;
        self.started_ms = self.nowMs();
        self.phase = .flushing;
        self.app.invalidate();
        return true;
    }

    /// One frame of a close in progress. Returns whether the loop keeps
    /// running.
    pub fn tick(self: *Closing) bool {
        switch (self.phase) {
            .open => return true,
            .finished => return false,
            .flushing => {
                const scopes = self.app.scopes.?;
                const live = scopes.liveUnits(self.app.alloc) catch {
                    self.phase = .finished;
                    return false;
                };
                self.setUnits(live);
                if (self.units.len == 0) {
                    self.phase = .finished;
                    return false;
                }
                if (self.nowMs() - self.started_ms < grace_ms) return true;
                self.thread = std.Thread.spawn(.{}, stopThread, .{self}) catch {
                    // No thread: stop them here, with the window frozen
                    // for as long as it takes, rather than leave them.
                    scopes.stop(@ptrCast(self.units));
                    self.phase = .finished;
                    return false;
                };
                self.phase = .stopping;
                self.app.invalidate();
                return true;
            },
            .stopping => {
                if (!self.stopped.load(.acquire)) return true;
                if (self.thread) |t| t.join();
                self.thread = null;
                self.phase = .finished;
                return false;
            },
        }
    }

    fn stopThread(self: *Closing) void {
        self.app.scopes.?.stop(@ptrCast(self.units));
        self.stopped.store(true, .release);
        self.app.server.wake();
    }

    fn setUnits(self: *Closing, live: [][]u8) void {
        if (live.len != self.units.len) self.app.invalidate();
        pane_scope.freeUnits(self.app.alloc, self.units);
        self.units = live;
    }

    /// The overlay's line for the phase in progress, or null while the
    /// window isn't closing.
    pub fn message(self: *const Closing, buf: []u8) ?[]const u8 {
        const n = self.units.len;
        const noun: []const u8 = if (n == 1) "pane scope" else "pane scopes";
        return switch (self.phase) {
            .open, .finished => null,
            .flushing => std.fmt.bufPrint(buf, "Closing: waiting for {d} {s} to exit", .{ n, noun }) catch null,
            .stopping => std.fmt.bufPrint(buf, "Closing: stopping {d} {s} (SIGKILL after {s})", .{ n, noun, pane_scope.stop_timeout }) catch null,
        };
    }

    /// How soon the loop has to come back while closing: the grace
    /// deadline and the scopes emptying are both polled. Null while the
    /// window isn't closing.
    pub fn idleTimeoutMs(self: *const Closing) ?f64 {
        return switch (self.phase) {
            .flushing, .stopping => 50,
            .open, .finished => null,
        };
    }

    fn nowMs(self: *const Closing) i64 {
        return std.Io.Timestamp.now(self.app.server.io, .awake).toMilliseconds();
    }
};
