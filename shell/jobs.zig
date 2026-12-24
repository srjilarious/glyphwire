// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-shell's job control: running a command on a pty (`runCommand`),
//! foregrounding, parking and reaping jobs, the pty reader thread that
//! pumps a job's output onto the grid, the result pipe, and crash
//! reports. `Prompt` methods moved out of main.zig and aliased back.

const std = @import("std");
const glyphwire = @import("glyphwire");
const hs = @import("shell_support").handshake;
const crashlog = @import("shell_support").crashlog;
const keyencode = @import("shell_support").keyencode;
const parse = @import("shell_support").parse;
const jobproc = @import("shell_support").jobproc;
const jobstack = @import("shell_support").jobstack;
const jobstop = @import("shell_support").jobstop;
const embed = @import("shell_support").embed;

const main = @import("main.zig");
const Prompt = main.Prompt;
const ModeTracker = main.ModeTracker;
const Pty = main.Pty;
const c = main.c;
const err_color = main.err_color;
const job_color = main.job_color;
const job_hangup_grace_ms = main.job_hangup_grace_ms;
const ptyMods = main.ptyMods;
const ptyMouseButton = main.ptyMouseButton;
const ptyMouseMove = main.ptyMouseMove;
const result_fd_env = main.result_fd_env;

/// Runs `argv` under a B0 "dumb PTY" (`src/pty.zig`): the child's
/// stdin/stdout/stderr are a pseudo-terminal. A background thread
/// (`ptyReaderThread`) mirrors the master onto the grid via
/// `write_text` -- `Layer.writeText` interprets the child's own SGR
/// colour + simple cursor/erase (Phase A) -- and the key loop below
/// encodes `InputListener` keystrokes (`keyencode.toPtyBytes`) back
/// into the master. Versus the previous piped, stdin-less spawn this
/// gets: output as it happens (a child on a tty line-buffers instead
/// of block-buffering into a pipe), working stdin, `isatty()`-gated
/// colour/progress, and Ctrl-C as a real SIGINT via the tty line
/// discipline. Full-screen apps (alternate screen, scroll regions)
/// still need more: the screen model `core.Layer` interprets.
///
/// The handshake (`glyphwire.handshake_marker`) is unchanged: a
/// glyphwire-aware child writes the marker to its stdout (= pty
/// slave), the reader thread detects it and stops mirroring, passing
/// the rest through to this process's own real stdio instead -- the
/// child is drawing over its own wire connection. `argv[0]` is
/// PATH-resolved by libc `execvp` (`PATH` already has `zig-out/bin`
/// prepended -- see `prependZigOutBinToPath`). A spawn failure is
/// reported onto the grid, not propagated.
///
/// `argv` is used exactly as given: a typed line's `~` and `$NAME` were
/// expanded when it was split (`parse.parseWith`), where quoting could
/// still keep them literal.
pub fn runCommand(self: *Prompt, argv: []const []const u8) !void {
    _ = try self.runCommandEnd(argv);
}

/// How a `runCommandEnd` run ended.
pub const RunEnd = union(enum) {
    /// The child was reaped, or never started (then 127 / 1, the same
    /// status recorded for `{exit}`).
    status: u8,
    /// The child is still running behind the shell, parked on `jobs`.
    /// `runChain` hangs the rest of its line on it (`Job.rest`).
    backgrounded: *Job,
};

/// `runCommand`'s body -- see its doc comment. Split out so a chain
/// (`runChain`) learns how the run ended.
pub fn runCommandEnd(self: *Prompt, argv: []const []const u8) !RunEnd {
    const alloc = self.client.alloc;

    // NUL-terminated, NULL-terminated argv for libc `execvp`.
    var argv_bufs: std.ArrayList([:0]u8) = .empty;
    defer {
        for (argv_bufs.items) |b| alloc.free(b);
        argv_bufs.deinit(alloc);
    }
    for (argv) |a| try argv_bufs.append(alloc, try std.mem.concatWithSentinel(alloc, u8, &.{a}, 0));
    const argv_z = try alloc.allocSentinel(?[*:0]const u8, argv_bufs.items.len, null);
    defer alloc.free(argv_z);
    for (argv_bufs.items, 0..) |b, i| argv_z[i] = b.ptr;

    // Size the pty from the grid so a curses-ish child lays out right.
    const size = self.client.getSize() catch glyphwire.LayerSize{ .cols = self.grid_cols, .rows = 24 };

    // Monotonic start time of the whole run, for `{dur}` on the next
    // prompt (this reduced std has no `std.time.Timer`).
    const started = std.Io.Clock.Timestamp.now(self.client.io, .awake);

    // A "result pipe" every foreground child gets for free: a
    // glyphwire-aware interactive program (`gw-hist`'s fuzzy history
    // search is the first) can `write()` a value to
    // `$GLYPHWIRE_RESULT_FD` before exiting and have it become this
    // prompt's line once the child is reaped -- see `result_fd_env`
    // and `readResultPipe`. No `O_CLOEXEC` on the write end, matching
    // `pipeexec.zig`'s pipes: it has to survive fork+exec into the child
    // with no changes to `Pty.spawn` itself. The read end is close-on-exec
    // though: a child has no use for it, and every descendant would carry
    // it on.
    var result_pipe: [2]c_int = undefined;
    if (c.pipe2(&result_pipe, 0) != 0) return error.PipeFailed;
    _ = std.c.fcntl(result_pipe[0], std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC));
    const result_fd_var = try std.fmt.allocPrintSentinel(alloc, "{s}={d}", .{ result_fd_env, result_pipe[1] }, 0);
    defer alloc.free(result_fd_var);

    // Embedded, this prompt's surface is a layer someone else owns,
    // and a glyphwire-aware child drawing "inline" means inline
    // *here*. `GLYPHWIRE_LAYER` is what its `Client.connect` turns
    // into an `attach_layer`, so it lands in the panel instead of on
    // the root layer underneath it -- the layer counterpart of
    // `GLYPHWIRE_PANE`. Nothing is added when the shell owns its
    // context, so an ordinary session's children see no new variable.
    const layer_var: ?[:0]u8 = if (self.layer) |l|
        try std.fmt.allocPrintSentinel(alloc, "GLYPHWIRE_LAYER={d}", .{l}, 0)
    else
        null;
    defer if (layer_var) |v| alloc.free(v);
    // The terminal the job runs on, named before the environment is
    // built so the child can be told it (`terminal_tty_env`).
    var pair_or_err = Pty.openPair(@intCast(size.cols), @intCast(size.rows));
    const tty_var: ?[:0]u8 = if (pair_or_err) |*pair|
        try std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ glyphwire.client.terminal_tty_env, pair.name() }, 0)
    else |_|
        null;
    defer if (tty_var) |v| alloc.free(v);

    var extra_buf: [3][:0]const u8 = undefined;
    var extra: std.ArrayList([:0]const u8) = .initBuffer(&extra_buf);
    extra.appendAssumeCapacity(result_fd_var);
    if (layer_var) |v| extra.appendAssumeCapacity(v);
    if (tty_var) |v| extra.appendAssumeCapacity(v);
    const envp = glyphwire.pty.buildEnvWith(alloc, extra.items) catch |err| {
        if (pair_or_err) |*pair| pair.close() else |_| {}
        return err;
    };
    defer alloc.free(envp);

    const spawned = if (pair_or_err) |*pair|
        Pty.spawnOnPair(pair, argv_z.ptr, envp, null)
    else |err|
        err;
    const pty = spawned catch |err| {
        _ = c.close(result_pipe[0]);
        _ = c.close(result_pipe[1]);
        var buf: [160]u8 = undefined;
        const msg = switch (err) {
            error.CommandNotFound => std.fmt.bufPrint(&buf, "{s}: command not found", .{argv[0]}) catch "command not found",
            else => std.fmt.bufPrint(&buf, "{s}: {t}", .{ argv[0], err }) catch "failed to start command",
        };
        try self.client.writeText(msg, .{ .fg = err_color });
        // Couldn't start it: record a status so `{exit}` reflects the
        // failure, but no duration (it never ran).
        self.last_status = if (err == error.CommandNotFound) 127 else 1;
        self.last_dur_ms = 0;
        self.have_status = true;
        return .{ .status = self.last_status };
    };
    // The child now holds its own copy of the write end (or, if it
    // never touches it, will simply exit and close it); this process
    // only ever reads (`readResultPipe`, once the child is reaped).
    // Closing the parent's own write-end copy now is what lets that
    // read see EOF once every process holding the write end -- just
    // the child -- has exited.
    _ = c.close(result_pipe[1]);

    // A foreground child's output is the only thing this layer draws
    // until it exits -- turn on cross-call VT state
    // (`core.Layer.pty_mode`) so a `CSI`/OSC sequence split across two
    // master reads still parses as one and a colour it sets stays set
    // until it resets it, instead of the shell's usual call-scoped
    // reset (which exists for exactly the opposite reason: interleaved
    // prompt/echo writes on this same layer). Best-effort -- a failure
    // here just means this run keeps the old call-scoped behaviour.
    self.drawSetPtyMode(true) catch {};

    // From here the job owns the pty, the result pipe's read end and
    // the reader thread -- on the heap, since a job put in the
    // background outlives this call.
    const job = try self.startJob(argv, pty, result_pipe[0], started);

    // No listener means this isn't the interactive prompt (shouldn't
    // happen -- the exec path in `main` never calls here). Just wait.
    if (self.listener == null) {
        job.pty.wait();
        self.finishForegroundJob(job);
        return .{ .status = self.last_status };
    }

    switch (self.foregroundJob(job)) {
        .exited => {
            self.finishForegroundJob(job);
            return .{ .status = self.last_status };
        },
        .backgrounded => {
            try self.parkJob(job);
            return .{ .backgrounded = job };
        },
    }
}

/// A program started from this prompt, from spawn until it is reaped.
/// Heap-owned, because one that is put in the background (see
/// `foregroundJob`) keeps running while the prompt takes the next
/// line, and its pty, reader thread and result pipe go with it.
pub const Job = struct {
    /// `jobs` / `fg` number, assigned when it first goes to the
    /// background; 0 while it never has.
    id: u32 = 0,
    /// The command line, space-joined, for `jobs` when the program
    /// never named its context.
    name: []u8,
    pty: Pty,
    modes: ModeTracker = .{},
    reader_ctx: PtyReaderCtx = undefined,
    reader: std.Thread = undefined,
    /// The result pipe's read end -- see `result_fd_env`.
    result_fd: c_int,
    started: std.Io.Clock.Timestamp,
    /// The kill-job key's progress on this job (`jobstop.zig`). Kept on
    /// the job so a `fg` doesn't restart the SIGKILL countdown.
    stop: jobstop.JobStop = .{},
    /// The context the program drew its screen on, learned from this
    /// pane's stack while it ran (see `noteVisibleContext`). Null for a
    /// program that never made one: that includes every plain PTY
    /// program, which draws on the shell's own layer and so can't be
    /// put behind it.
    context: ?glyphwire.ContextHandle = null,
    /// What is left of the line this job was started from, when it was
    /// put in the background partway through a chain: `&& ./run` of
    /// `make && ./run`. Runs once the job exits, judged against its
    /// status -- straight away when it exits under `fg`, else through
    /// `ready_chains` (see `reportFinishedJobs`). Owned; null when the
    /// job ended its line.
    rest: ?parse.Line = null,
};

/// Wraps a just-spawned child as a `Job` and starts its output reader.
/// On failure the child is killed and everything is released, the
/// same as the old inline path did for a failed reader spawn.
pub fn startJob(self: *Prompt, argv: []const []const u8, pty: Pty, result_fd: c_int, started: std.Io.Clock.Timestamp) !*Job {
    const alloc = self.client.alloc;
    errdefer {
        var p = pty;
        p.signalGroup(std.posix.SIG.KILL);
        p.wait();
        p.deinit();
        _ = c.close(result_fd);
    }
    const job = try alloc.create(Job);
    errdefer alloc.destroy(job);
    const name = try std.mem.join(alloc, " ", argv);
    errdefer alloc.free(name);
    job.* = .{ .name = name, .pty = pty, .result_fd = result_fd, .started = started };
    job.reader_ctx = .{ .prompt = self, .master = job.pty.master, .modes = &job.modes };
    job.reader = try std.Thread.spawn(.{}, ptyReaderThread, .{&job.reader_ctx});
    return job;
}

/// How a stretch of `foregroundJob` ended.
pub const ForegroundEnd = enum {
    /// The child was reaped (or the host is going away).
    exited,
    /// This shell's own context came back on top of its pane while
    /// the child was still running -- the context switcher, or the
    /// program deactivating itself. The child keeps running behind.
    backgrounded,
};

/// Forwards input to `job`'s pty until the child exits or is put in
/// the background, in the order the host sent it -- a click, a resize
/// and a keystroke reach the child in the sequence they happened.
/// `pty.reaped()` polls (WNOHANG) once per loop; every event wakes
/// the wait, so its timeout only bounds how long an exit-with-no-input
/// waits. `fg` re-enters this for a job it brings back.
pub fn foregroundJob(self: *Prompt, job: *Job) ForegroundEnd {
    const alloc = self.client.alloc;
    const listener = self.listener.?;
    const pty = &job.pty;
    const modes = &job.modes;

    // Where the surface's top-left cell sits in the context, so a
    // click can be reported to the child in *its* screen's
    // coordinates. Zero when the shell owns the context and its
    // screen is the whole grid. Read once rather than per event: the
    // panel only moves when the host re-places it, which it says with
    // `size` (`JobControl`), and motion reporting would otherwise put a
    // round trip on every pointer move. Under `client_lock`, since a
    // plain child's reader may already be drawing.
    var mouse_origin: glyphwire.CellPos = blk: {
        self.client_lock.lockUncancelable(self.client.io);
        defer self.client_lock.unlock(self.client.io);
        break :blk self.surfaceOrigin();
    };
    var job_control: JobControl = .{ .prompt = self, .pty = pty, .mouse_origin = &mouse_origin };

    // Whether this pane's stack may have changed since it was last
    // read. A `context` event only sets this; the stack is read once
    // the child is known to be glyphwire-aware. The two race: an aware
    // program writes its handshake marker and creates its context
    // within a few milliseconds, so the event announcing its context
    // routinely arrives before the reader thread has resolved the
    // handshake. Acting on the event immediately dropped it, the
    // shell never learned the program's context, and switching back to
    // the shell left it stuck waiting. Starts true so a job brought
    // back by `fg` is checked straight away too.
    var stack_dirty = true;

    while (!pty.reaped()) {
        // The kill-job key's SIGKILL, once SIGTERM's grace has run out.
        if (job.stop.tick(jobMs(self, job))) |sig| pty.signalGroup(jobstop.posixSignal(sig));

        // Embedded, the panel's size and place are the host's to change,
        // and `size` is how it says so: read here, between events, so a
        // child in the panel is resized with it (see `JobControl`).
        if (self.control) |ctl| ctl.drain(&job_control, JobControl.apply) catch {};

        // Once the handshake resolves an aware child, it's drawing
        // over its own wire connection and never reads its own stdin
        // -- forwarding anything into its pty would just sit unread
        // or, worse, come back as a kernel-line-discipline echo (the
        // pty's termios is never put in raw/no-echo mode for it) that
        // the block below would then pass straight through to this
        // process's own real stdout as if the child had printed it.
        const is_aware = awareState(&job.reader_ctx) orelse false;

        // Only an aware child has a context of its own to put behind
        // the shell; a plain PTY child draws on this very layer. Also
        // the only case where the `Client` is free to ask: for a plain
        // child the reader thread is drawing through it.
        if (is_aware and stack_dirty) {
            stack_dirty = false;
            // The command-line title `dispatchLineText` set is now the
            // program's own context's job; left on this one, the
            // switcher would list two near-identical entries. Back to
            // `gw-shell <cwd>` (a no-op after the first time).
            self.syncPromptTitle();
            if (self.noteVisibleContext(job)) return .backgrounded;
        }

        const any_ev = (listener.next(.{ .duration = .{ .raw = .fromMilliseconds(120), .clock = .awake } }) catch null) orelse continue;
        // Read the pipe again before deciding whose this is: the wait
        // above can outlast a `blur` the host sent while it blocked.
        if (self.control) |ctl| ctl.drain(&job_control, JobControl.apply) catch {};
        // Embedded and blurred, input and the pointer are the host's: it
        // sees every event too, and the child would get them doubled up
        // (typing in zoe's buffer landing in a vim in the panel as well).
        // Dropped, not queued, the same as at the prompt. The host's own
        // toggle key goes too: it closes the panel, and a child on the
        // kitty keyboard protocol (neovim, helix) would get it as a key
        // of its own (`CSI 96;5u`).
        if (dropForHost(self, any_ev)) {
            any_ev.deinit(alloc);
            continue;
        }
        if (!any_ev.isInput()) {
            defer any_ev.deinit(alloc);
            switch (any_ev) {
                // Terminal resize -> SIGWINCH the child (via the kernel
                // line discipline). The listener coalesces a burst.
                //
                // It is also recorded for *this* process: the prompt's
                // own `grid_cols`/`grid_rows` and `line_start_row`
                // describe a grid that just moved out from under it,
                // and this loop is the only place those events are
                // read while a child holds the foreground. Dropping
                // them here would leave the shell laying out the next
                // prompt against the pre-resize grid -- the prompt landing mid-screen on top of
                // retained output, unusable until a ctrl+l. Applied by
                // `adoptPendingResize` once the child is reaped; not
                // here, since `handleResize` would redraw a prompt
                // over whatever the child is showing.
                //
                // Embedded, the event is the host's whole window, not
                // the panel: the child's size comes from the `size` the
                // host sends once it has re-placed the panel
                // (`JobControl`), and this is only recorded.
                .resize => |rev| {
                    if (self.layer == null) pty.resize(@intCast(rev.cols), @intCast(rev.rows));
                    self.noteResize(rev.cols, rev.rows);
                },
                // Visibility moved: read the pane's stack at the top of
                // the next pass, where awareness is current (see
                // `stack_dirty`).
                .context => stack_dirty = true,
                // Mouse: encoded to the child when it asked for
                // reporting, dropped otherwise.
                .mouse_button => |mev| if (!is_aware) ptyMouseButton(pty, modes, mev, mouse_origin),
                .mouse_move => |mev| if (!is_aware) ptyMouseMove(listener, pty, modes, mev, mouse_origin),
                // Terminal query replies (`CSI 6n` / DA / DECRQM) the
                // host parsed out of the child's own output on the way
                // to the grid.
                .terminal_reply => |reply| if (!is_aware) pty.writeAll(reply),
                // `?1004`: tell the child it gained or lost the
                // keyboard. The server sends `focus` per connection,
                // so under gmux this follows the focused pane.
                .focus => |fev| if (!is_aware and modes.focusEvents())
                    pty.writeAll(if (fev.focused) "\x1b[I" else "\x1b[O"),
                else => {},
            }
            continue;
        }
        const input_ev = any_ev;

        if (is_aware) {
            switch (input_ev) {
                .text => |tev| alloc.free(tev.text),
                .paste => |tev| alloc.free(tev.text),
                // Ctrl+C interrupts an aware child the way the tty line
                // discipline does a plain one: SIGINT to its whole
                // group (a `gw-grep` and its `rg`). Nothing reaches its
                // pty to be turned into one. A program that wants
                // Ctrl+C as a key of its own (zoe, gw-hist) ignores
                // SIGINT -- see `applib.interrupt` -- and still gets
                // the key on its own listener. Ctrl+Shift+C is copy.
                .key => |kev| {
                    if (self.isKillJobKey(kev)) {
                        if (job.stop.press(jobMs(self, job))) |sig| pty.signalGroup(jobstop.posixSignal(sig));
                    } else if (kev.pressed and kev.ctrl() and !kev.shift() and kev.key == .c)
                        pty.signalGroup(std.posix.SIG.INT);
                },
                .copy_request => {},
                .shutdown => {
                    self.should_exit = true;
                    pty.signalGroup(std.posix.SIG.HUP);
                    return .exited;
                },
                // A window manager's own commands (see `Event.window_key`).
                // Never delivered here: this program is not one.
                .window_key, .window_text => {},
                // Not input (`Event.isInput`): filtered out before this.
                else => {},
            }
            continue;
        }

        // Typed text (layout/dead-key/IME resolved) goes to the child's
        // stdin verbatim, exactly as a terminal feeds a pty -- taken
        // from the same ordered queue as key events so it can't
        // reorder around an Enter.
        const ev = switch (input_ev) {
            .text => |tev| {
                defer alloc.free(tev.text);
                pty.writeAll(tev.text);
                continue;
            },
            .paste => |tev| {
                // Ctrl+Shift+V while a child owns the pty: feed the
                // clipboard straight to its stdin, like a terminal
                // pasting into a running program. Wrap it in the
                // bracketed-paste guards if the child turned that mode
                // on (`?2004`), so an editor treats it as one literal
                // block instead of interpreting each line. The text goes
                // without its ESC bytes, so a `ESC [ 201 ~` someone put on
                // the clipboard can't end the paste early and type the
                // rest (`pty.pasteParts`).
                defer alloc.free(tev.text);
                if (modes.bracketedPaste()) pty.writeAll("\x1b[200~");
                var parts = glyphwire.pty.pasteParts(tev.text);
                while (parts.next()) |part| {
                    if (part.len > 0) pty.writeAll(part);
                }
                if (modes.bracketedPaste()) pty.writeAll("\x1b[201~");
                continue;
            },
            // No shell prompt to copy while a child is foregrounded;
            // a selection copy is handled entirely host-side.
            .copy_request => continue,
            // Host window closing: SIGHUP the child and break the
            // foreground loop so the shell can flush and exit.
            .shutdown => {
                self.should_exit = true;
                pty.signalGroup(std.posix.SIG.HUP);
                return .exited;
            },
            // A window manager's own commands (see
            // `Event.window_key`). Never delivered here.
            .window_key => {
                continue;
            },
            .window_text => |tev| {
                alloc.free(tev.text);
                continue;
            },
            .key => |kev| kev,
            // Not input (`Event.isInput`): filtered out before this.
            else => continue,
        };
        if (!ev.pressed) continue;
        // The shell's own key, never the child's: not forwarded.
        if (self.isKillJobKey(ev)) {
            if (job.stop.press(jobMs(self, job))) |sig| pty.signalGroup(jobstop.posixSignal(sig));
            continue;
        }
        const mods = ptyMods(ev.mods);
        // A plain printable key (no ctrl/alt) is delivered as a `text`
        // event, not re-encoded here -- otherwise the child sees it
        // twice. `toPtyBytes` still handles the named keys (Enter,
        // arrows, ...) and ctrl/alt combos, which produce no `text`.
        if (!mods.ctrl and !mods.alt and keyencode.charFromKey(ev.key, false) != null) continue;
        var kb: [32]u8 = undefined;
        if (keyencode.toPtyBytesOpts(ev.key, mods, modes.encodeOpts(), &kb)) |seq| pty.writeAll(seq);
    }
    return .exited;
}

/// The host's control pipe while a job holds the foreground of an
/// embedded shell (`foregroundJob` drains it each pass). The prompt
/// drains it between keystrokes, which it never reaches during a run, so
/// without this a panel resized under a running program left the child
/// at its old size.
///
/// `size` is acted on here: the panel's layer is asked its size and
/// corner (under `client_lock`, a plain child's reader may be drawing),
/// the child's pty takes the size, and the click origin follows the
/// corner. It is also recorded as a resize so the next prompt adopts it
/// (`Prompt.adoptPendingResize`). `cd` and `quit` only set state the
/// prompt acts on later anyway. `focus` / `blur` wait for the prompt in
/// `pending_focus`: taking the caret mid-run is not this loop's to do.
const JobControl = struct {
    prompt: *Prompt,
    pty: *Pty,
    mouse_origin: *glyphwire.CellPos,

    fn apply(self: *JobControl, d: embed.Directive) void {
        const p = self.prompt;
        switch (d) {
            .size => {
                const io = p.client.io;
                p.client_lock.lockUncancelable(io);
                const size = p.client.getSize();
                const origin = p.surfaceOrigin();
                p.client_lock.unlock(io);
                const s = size catch return;
                if (s.cols == 0 or s.rows == 0) return;
                self.pty.resize(@intCast(s.cols), @intCast(s.rows));
                p.noteResize(s.cols, s.rows);
                self.mouse_origin.* = origin;
            },
            .focus => p.pending_focus = true,
            .blur => p.pending_focus = false,
            .cd, .quit => p.applyDirective(d),
        }
    }
};

/// Whether `ev`, seen by `foregroundJob`, belongs to the host this shell
/// is embedded in rather than to the job: everything typed or clicked
/// while the panel doesn't have the keyboard, and the panel's toggle key
/// (Ctrl+`, which zoe and salacommander both close it on) whenever it
/// does. `shutdown` is never dropped. Always false for a shell that owns
/// its context.
fn dropForHost(self: *const Prompt, ev: glyphwire.Event) bool {
    if (self.layer == null) return false;
    const has_keyboard = self.pending_focus orelse self.focused;
    return switch (ev) {
        .key => |k| !has_keyboard or (k.ctrl() and k.key == .grave_accent),
        .text, .paste, .copy_request, .mouse_button, .mouse_move => !has_keyboard,
        else => false,
    };
}

/// Milliseconds since `job` started: `JobStop`'s clock.
fn jobMs(self: *Prompt, job: *const Job) i64 {
    return job.started.untilNow(self.client.io).raw.toMilliseconds();
}

/// Whether `kev` is a press of the kill-job key (`keys{ kill_job }`).
pub fn isKillJobKey(self: *const Prompt, kev: glyphwire.KeyEvent) bool {
    const chord = self.kill_job_key orelse return false;
    return kev.pressed and chord.matches(kev.key, kev.mods);
}

/// Prints the kill-job key's line under a job it stopped: which signal
/// it took. A job the key never touched prints nothing.
pub fn noteJobStop(self: *Prompt, stop: jobstop.JobStop) void {
    const sig = stop.sent() orelse return;
    const cur = self.client.getCursor(.{}) catch glyphwire.Cursor{ .row = 0, .col = 0 };
    if (cur.col != 0) self.client.writeText("\n", .{}) catch {};
    self.client.writeText(jobstop.notice(sig), .{ .fg = job_color }) catch {};
    self.client.writeText("\n", .{}) catch {};
}

/// Reads this pane's stack after a visibility change while `job` holds
/// the foreground. Returns true when this shell's own context is back
/// on top with the job's context still behind it -- the job has been
/// put in the background. Otherwise remembers the job's screen the first
/// time one of the job's own processes has one up, which is how `fg`
/// later knows what to activate. The rules are `jobstack.read`'s.
///
/// The pane's stack rather than the event's own `context`: the event
/// names the *focused* context, and under a multiplexer that moves
/// every time focus changes pane, which says nothing about this one.
pub fn noteVisibleContext(self: *Prompt, job: *Job) bool {
    var list = self.client.listContexts() catch return false;
    defer list.deinit();
    const entries = list.entries();
    // Only needed until the job's screen is known.
    var lineage_buf: [jobproc.max_depth]jobproc.Pid = undefined;
    const top_lineage: []const jobproc.Pid = if (job.context == null and entries.len > 0 and entries[0].pid != null)
        jobproc.lineage(jobproc.Proc{}, job.pty.pid, entries[0].pid.?, &lineage_buf)
    else
        &.{};
    switch (jobstack.read(entries, list.current(), job.context, list.movedOut(), top_lineage)) {
        .none => return false,
        .claim => |ctx| {
            job.context = ctx;
            return false;
        },
        .backgrounded => return true,
    }
}

/// The end of a foreground run: collects the reader thread and the
/// result pipe, puts the layer back in prompt mode, records `{exit}`
/// and `{dur}`, and frees the job. `job` has been reaped.
pub fn finishForegroundJob(self: *Prompt, job: *Job) void {
    const alloc = self.client.alloc;

    // Child reaped -> its slave is closed -> the reader's next master
    // read returns EOF/EIO and the thread exits on its own, unless
    // something the child left running still holds the terminal -- see
    // `joinReader`.
    joinReader(self, job);

    // Whatever the child wrote is in the pipe already; anything it left
    // running may still hold the write end, so this reads what is there
    // rather than waiting for EOF -- see `readResultPipe`.
    if (self.readResultPipe(job.result_fd) catch null) |line| {
        if (self.pending_result_line) |old| alloc.free(old);
        self.pending_result_line = line;
    }

    // Back to the shell's own prompt/echo writes on this layer --
    // restore the call-scoped reset (setting the property either way
    // also clears whatever the child left half-open or un-reset, the
    // re-arm `core.Layer.pty_mode`'s doc comment describes) before the
    // reset write below and the next prompt redraw.
    self.drawSetPtyMode(false) catch {};
    // And the mouse is the host's again, even if the child died with
    // mouse reporting still on.
    self.drawSetMouseReport(false) catch {};

    // Undo the screen state a program that died without cleaning up
    // could leave behind: `?1049l` exits the alt screen, then `! p`
    // (DECSTR soft reset) puts the scroll region back to full and
    // un-hides the caret without moving the cursor or clearing
    // anything. Both are no-ops if the program already reset them.
    // This matters for `less -X` / `bat` / git's default pager, which
    // set a bottom-margin scroll region on the *primary* screen (no
    // alt screen) and would otherwise leave `regionActive()` stuck,
    // freezing scrollback and making the host wheel page the shell.
    self.client.writeText("\x1b[?1049l\x1b[!p", .{}) catch {};

    self.noteJobStop(job.stop);
    self.reportCrash(job);

    // Record the run's outcome for the next prompt's `{exit}` / `{dur}`.
    const elapsed_ms = job.started.untilNow(self.client.io).raw.toMilliseconds();
    self.last_dur_ms = if (elapsed_ms > 0) @intCast(elapsed_ms) else 0;
    self.last_status = job.pty.exit_code;
    if (self.last_status == parse.interrupted_status) self.interrupted = true;
    self.have_status = true;

    self.freeJob(job);
}

/// Closes what `job` still holds and frees it. The reader thread must
/// already be joined.
pub fn freeJob(self: *Prompt, job: *Job) void {
    const alloc = self.client.alloc;
    if (job.rest) |*rest| rest.deinit();
    _ = c.close(job.result_fd);
    job.pty.deinit();
    alloc.free(job.name);
    alloc.destroy(job);
}

/// Puts `job` on the background list and says so, bash-style:
/// `[1] zoe main.zig`. It keeps its number if it had one (`fg` then
/// back again).
pub fn parkJob(self: *Prompt, job: *Job) !void {
    const alloc = self.client.alloc;
    if (job.id == 0) {
        self.next_job_id += 1;
        job.id = self.next_job_id;
    }
    self.jobs.append(alloc, job) catch |err| {
        // Nowhere to keep it: stop it rather than lose track of a
        // running child.
        job.pty.signalGroup(std.posix.SIG.HUP);
        job.pty.wait();
        joinReader(self, job);
        self.freeJob(job);
        return err;
    };
    // The child isn't writing this layer any more; the prompt is.
    self.drawSetPtyMode(false) catch {};
    self.drawSetMouseReport(false) catch {};
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "[{d}] {s}  (background)", .{ job.id, self.jobTitle(job) }) catch "[?] (background)";
    try self.client.writeText(msg, .{ .fg = job_color });
}

/// What `jobs` and the background notice call `job`: its context's
/// title when the program named one, else the command line. The
/// returned slice may point into `job_title_buf`, so use it before the
/// next call.
pub fn jobTitle(self: *Prompt, job: *const Job) []const u8 {
    const ctx = job.context orelse return job.name;
    var list = self.client.listContexts() catch return job.name;
    defer list.deinit();
    const title = list.title(ctx) orelse return job.name;
    if (title.len == 0) return job.name;
    const n = @min(title.len, self.job_title_buf.len);
    @memcpy(self.job_title_buf[0..n], title[0..n]);
    return self.job_title_buf[0..n];
}

/// Reaps every background job that has exited, printing a `[1] done`
/// line for each (bash reports these just before the next prompt,
/// which is where this runs). The exit status goes in the line, not in
/// `{exit}` -- that belongs to whatever was run in the foreground. A
/// job holding the rest of its line (`Job.rest`) hands it to
/// `ready_chains`, for `runReadyChains` to run between lines rather
/// than from inside whatever builtin called this.
pub fn reportFinishedJobs(self: *Prompt) void {
    var fresh_row = false;
    var i: usize = 0;
    while (i < self.jobs.items.len) {
        const job = self.jobs.items[i];
        if (!job.pty.reaped()) {
            i += 1;
            continue;
        }
        _ = self.jobs.orderedRemove(i);
        joinReader(self, job);
        // Onto a row of its own, not the tail of the last command's
        // output.
        if (!fresh_row) {
            fresh_row = true;
            const cur = self.client.getCursor(.{}) catch glyphwire.Cursor{ .row = 0, .col = 0 };
            if (cur.col != 0) self.client.writeText("\n", .{}) catch {};
        }
        var buf: [256]u8 = undefined;
        const msg = if (job.pty.exit_code == 0)
            std.fmt.bufPrint(&buf, "[{d}] done  {s}\n", .{ job.id, job.name }) catch "[?] done\n"
        else
            std.fmt.bufPrint(&buf, "[{d}] exit {d}  {s}\n", .{ job.id, job.pty.exit_code, job.name }) catch "[?] done\n";
        self.client.writeText(msg, .{ .fg = job_color }) catch {};
        self.reportCrash(job);
        if (job.rest) |rest| {
            job.rest = null;
            self.ready_chains.append(self.client.alloc, .{ .rest = rest, .status = job.pty.exit_code }) catch {
                // Nowhere to queue it: the rest of the line is dropped,
                // as if the job had been the end of it.
                var dropped = rest;
                dropped.deinit();
            };
        }
        self.freeJob(job);
    }
}

/// True when a background job still holding the rest of its line has
/// exited, so the idle prompt has a chain to run (see
/// `Prompt.runReadyChainsAtIdle`). Reaps as it checks, harmlessly:
/// `Pty.reaped` remembers the result for `reportFinishedJobs`.
pub fn chainReady(self: *Prompt) bool {
    for (self.jobs.items) |job| {
        if (job.rest != null and job.pty.reaped()) return true;
    }
    return false;
}

/// Lines of a crashed program's output shown in the scrollback; the
/// log file keeps all of `crashlog.Tail`.
pub const crash_report_lines = 40;

/// When a glyphwire-aware `job` died badly (see
/// `crashlog.shouldReport`), puts what it last wrote to its pty where
/// someone will see it: a banner and the tail of that output in the
/// scrollback, and the whole of it in a log file under
/// `crashlog.logDir`. A plain child needs none of this -- its output
/// was on the grid all along. `job` has been reaped and its reader
/// joined. Best-effort throughout.
pub fn reportCrash(self: *Prompt, job: *Job) void {
    const alloc = self.client.alloc;
    if (awareState(&job.reader_ctx) != true) return;
    const exit: crashlog.Exit = if (job.pty.term_signal != 0)
        .{ .signal = job.pty.term_signal }
    else
        .{ .code = job.pty.exit_code };
    const tail = &job.reader_ctx.tail;
    if (!crashlog.shouldReport(exit, tail.len)) return;

    const raw = alloc.alloc(u8, crashlog.Tail.capacity) catch return;
    defer alloc.free(raw);
    const clean_buf = alloc.alloc(u8, crashlog.Tail.capacity) catch return;
    defer alloc.free(clean_buf);
    const output = crashlog.stripAnsi(tail.contents(raw), clean_buf);

    var program_it = std.mem.tokenizeScalar(u8, job.name, ' ');
    const program = std.fs.path.basename(program_it.next() orelse job.name);
    var what_buf: [128]u8 = undefined;
    const what = crashlog.describe(&what_buf, program, exit);

    const log_path = self.writeCrashLog(job, program, what, output);
    defer if (log_path) |p| alloc.free(p);

    // Onto a row of its own, not the tail of whatever was last drawn.
    const cur = self.client.getCursor(.{}) catch glyphwire.Cursor{ .row = 0, .col = 0 };
    if (cur.col != 0) self.client.writeText("\n", .{}) catch {};
    var banner_buf: [192]u8 = undefined;
    const banner = std.fmt.bufPrint(&banner_buf, "{s}; its last output:\n", .{what}) catch "crashed; its last output:\n";
    self.client.writeText(banner, .{ .fg = err_color }) catch {};

    const shown = crashlog.lastLines(output, crash_report_lines);
    if (shown.len > 0) {
        self.client.writeText(shown, .{}) catch {};
        if (shown[shown.len - 1] != '\n') self.client.writeText("\n", .{}) catch {};
    } else {
        self.client.writeText("(nothing)\n", .{}) catch {};
    }

    if (log_path) |p| {
        var line_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "full log: {s}\n", .{p}) catch "";
        self.client.writeText(line, .{ .fg = err_color }) catch {};
    }
}

/// Writes a crash report for `job` into `crashlog.logDir`, creating
/// the directory as needed. Returns the file's path (owned), or null
/// when there is nowhere to put it or the write failed -- the
/// scrollback report stands on its own either way.
pub fn writeCrashLog(self: *Prompt, job: *const Job, program: []const u8, what: []const u8, output: []const u8) ?[]u8 {
    const alloc = self.client.alloc;
    const io = self.client.io;

    const dir = (crashlog.logDir(alloc, self.environ_map) catch return null) orelse return null;
    defer alloc.free(dir);
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        std.log.warn("gw-shell: cannot create crash log dir {s}: {t}", .{ dir, err });
        return null;
    };

    var stamp_buf: [32]u8 = undefined;
    const stamp = self.formatTime(&stamp_buf, "%Y%m%d-%H%M%S");
    var name_buf: [std.fs.max_name_bytes]u8 = undefined;
    const name = crashlog.logName(&name_buf, program, stamp, job.pty.pid);
    const path = std.fs.path.join(alloc, &.{ dir, name }) catch return null;

    var when_buf: [64]u8 = undefined;
    const when = self.formatTime(&when_buf, "%Y-%m-%d %H:%M:%S %z");
    const body = std.fmt.allocPrint(alloc, "command: {s}\nresult: {s}\ntime: {s}\n\n{s}", .{ job.name, what, when, output }) catch {
        alloc.free(path);
        return null;
    };
    defer alloc.free(body);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body }) catch |err| {
        std.log.warn("gw-shell: cannot write crash log {s}: {t}", .{ path, err });
        alloc.free(path);
        return null;
    };
    return path;
}

/// Stops every background job on the way out, the way a closing
/// terminal hangs up its session: SIGHUP, a short grace period to save
/// and exit, then SIGKILL for anything still there.
pub fn hangUpJobs(self: *Prompt) void {
    hangUp(self, false);
    self.jobs.deinit(self.client.alloc);
}

/// `hangUpJobs`' work on every job, or with `spare_screens` on every job
/// but those with a screen of their own (`Job.context`), which stay on
/// `jobs`.
fn hangUp(self: *Prompt, spare_screens: bool) void {
    var doomed: std.ArrayList(*Job) = .empty;
    defer doomed.deinit(self.client.alloc);
    var i: usize = 0;
    while (i < self.jobs.items.len) {
        const job = self.jobs.items[i];
        if (spare_screens and job.context != null) {
            i += 1;
            continue;
        }
        _ = self.jobs.orderedRemove(i);
        doomed.append(self.client.alloc, job) catch {
            // Nowhere to hold it for the grace period: hang it up now.
            job.pty.signalGroup(std.posix.SIG.KILL);
            job.pty.wait();
            joinReader(self, job);
            self.freeJob(job);
        };
    }

    for (doomed.items) |job| job.pty.signalGroup(std.posix.SIG.HUP);
    var waited_ms: u32 = 0;
    while (waited_ms < job_hangup_grace_ms) : (waited_ms += 20) {
        var all = true;
        for (doomed.items) |job| {
            if (!job.pty.reaped()) all = false;
        }
        if (all) break;
        std.Io.sleep(self.client.io, .fromMilliseconds(20), .awake) catch break;
    }
    for (doomed.items) |job| {
        if (!job.pty.reaped()) {
            job.pty.signalGroup(std.posix.SIG.KILL);
            job.pty.wait();
        }
        joinReader(self, job);
        self.freeJob(job);
    }
}

/// A typed `exit` with programs in the background that have screens of
/// their own (salacommander, zoe): those keep running rather than being
/// hung up with the shell. Their PTYs are this process's, so it stays
/// alive until the last of them has exited, but as a shell it is gone:
/// background jobs without a screen are hung up as usual, the prompt is
/// not drawn again, its context is retitled `gw-shell (exited)`, and if
/// it was on screen the newest program is brought up over it. A host
/// shutdown, or losing the connection, ends the wait early, and
/// `hangUpJobs` then stops whatever is left. Returns at once when there
/// is nothing to keep.
///
/// The window's pane stays open as long as this process does (and, past
/// it, as long as anything is left above the pane's base context), so a
/// program kept this way keeps its pane.
pub fn lingerForScreenJobs(self: *Prompt, listener: *glyphwire.InputListener) void {
    const alloc = self.client.alloc;
    hangUp(self, true);
    if (self.jobs.items.len == 0) return;

    self.client.setContextTitle("gw-shell (exited)") catch {};
    const cur = self.client.getCursor(.{}) catch glyphwire.Cursor{ .row = 0, .col = 0 };
    if (cur.col != 0) self.client.writeText("\n", .{}) catch {};
    self.client.writeText("exited; keeping its programs running:\n", .{ .fg = job_color }) catch {};
    for (self.jobs.items) |job| {
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "  [{d}] {s}\n", .{ job.id, self.jobTitle(job) }) catch "  [?]\n";
        self.client.writeText(line, .{ .fg = job_color }) catch {};
    }

    // Off this shell's dead prompt, if that is what is showing.
    on_top: {
        var list = self.client.listContexts() catch break :on_top;
        defer list.deinit();
        const entries = list.entries();
        if (entries.len == 0 or entries[0].context != list.current()) break :on_top;
        const newest = self.jobs.items[self.jobs.items.len - 1];
        self.client.activateContext(newest.context.?) catch {};
    }

    while (self.jobs.items.len > 0) {
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            const job = self.jobs.items[i];
            if (!job.pty.reaped()) {
                i += 1;
                continue;
            }
            _ = self.jobs.orderedRemove(i);
            joinReader(self, job);
            self.freeJob(job);
        }
        if (self.jobs.items.len == 0) break;

        // Nothing here wants input; the wait is only for the host
        // going away. Everything else is dropped as it arrives.
        const ev = (listener.next(.{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } }) catch return) orelse continue;
        const shutdown = ev == .shutdown;
        ev.deinit(alloc);
        if (shutdown) return;
    }
}

/// Reads what is waiting in `read_fd` (the result pipe's read end) and
/// returns it, trimming exactly one trailing `\n` for convenience --
/// or `null` if the child never wrote anything (the ordinary case: a
/// plain command that doesn't know about `$GLYPHWIRE_RESULT_FD`, or a
/// cancelled interactive picker). Caller frees a non-null result;
/// caller also owns closing `read_fd` itself (see `runCommand`'s
/// `defer`) -- this only reads.
///
/// It reads what is there rather than to EOF. The child has been reaped,
/// so whatever it wrote is already in the pipe; but anything it started
/// and left running inherited the write end too, and a read to EOF waits
/// for the last of those (a dev host run from this shell kept its own
/// shells alive and the prompt never came back).
pub fn readResultPipe(self: *Prompt, read_fd: c_int) !?[]u8 {
    const alloc = self.client.alloc;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var chunk: [1024]u8 = undefined;
    while (true) {
        var pfd = [_]std.posix.pollfd{.{ .fd = read_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, 0) catch break;
        if (ready == 0) break;
        const n = c.read(read_fd, &chunk, chunk.len);
        if (n <= 0) break;
        try out.appendSlice(alloc, chunk[0..@intCast(n)]);
    }
    if (out.items.len == 0) {
        out.deinit(alloc);
        return null;
    }
    if (out.items[out.items.len - 1] == '\n') out.items.len -= 1;
    return try out.toOwnedSlice(alloc);
}

/// Context for `ptyReaderThread`. `master` is owned by `runCommand`
/// (which closes it after the thread joins); the thread only reads it.
pub const PtyReaderCtx = struct {
    prompt: *Prompt,
    master: std.c.fd_t,
    /// Fed every master chunk so the foreground loop can see the DEC
    /// private modes the child sets.
    modes: *ModeTracker,
    /// Set once the handshake resolves: 0 = still unknown, 1 = aware,
    /// 2 = plain. The foreground loop below reads this to stop
    /// forwarding keystrokes/mouse/replies into an aware child's pty
    /// -- see `runCommand`'s use of `awareState`.
    aware: std.atomic.Value(u8) = .init(0),
    /// An aware child's output after the handshake, which goes to this
    /// process's real stdout where nobody sees it. Kept so a crash can
    /// be reported (see `reportCrash`). Written only by the reader
    /// thread and read only after it is joined.
    tail: crashlog.Tail = .{},
    /// The `mouse_report` value last sent for this child, so the
    /// reader only sends on a change (see `syncMouseReport`).
    mouse_report_sent: bool = false,
    /// Set by `joinReader` to stop a reader still running after the
    /// child is reaped; set by the reader itself as it returns.
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
};

/// How long `joinReader` lets a reaped job's reader finish on its own.
/// It normally ends within a read or two of the child exiting, as the
/// terminal's last writer goes away.
const reader_grace_ms: u32 = 300;

/// Joins `job`'s reader thread once the child is reaped. The reader
/// ends on its own when the terminal's last writer closes it, which is
/// usually the child. But a background process the child left behind
/// (`server &` in a script, a host started from this prompt) can hold
/// it open indefinitely; after `reader_grace_ms` the reader is told to
/// stop and the shell carries on, leaving that process running, as
/// bash does.
pub fn joinReader(self: *Prompt, job: *Job) void {
    var waited: u32 = 0;
    while (!job.reader_ctx.done.load(.acquire) and waited < reader_grace_ms) : (waited += 10) {
        std.Io.sleep(self.client.io, .fromMilliseconds(10), .awake) catch break;
    }
    job.reader_ctx.stop.store(true, .release);
    job.reader.join();
}

/// Mirrors the child's mouse-reporting modes onto the layer's
/// `mouse_report` whenever `ModeTracker` says they flipped. On the
/// reader thread, which is already the one drawing through the
/// client for a plain child.
pub fn syncMouseReport(ctx: *PtyReaderCtx) void {
    const on = ctx.modes.mouseReporting();
    if (on == ctx.mouse_report_sent) return;
    ctx.mouse_report_sent = on;
    const p = ctx.prompt;
    p.client_lock.lockUncancelable(p.client.io);
    defer p.client_lock.unlock(p.client.io);
    p.drawSetMouseReport(on) catch {};
}

pub fn awareState(ctx: *const PtyReaderCtx) ?bool {
    return switch (ctx.aware.load(.acquire)) {
        1 => true,
        2 => false,
        else => null,
    };
}

/// Reads the pty master and mirrors it onto the grid via `write_text`
/// with the default foreground -- `Layer.writeText` interprets the
/// child's own SGR colour + simple cursor/erase sequences (Phase A),
/// so no line-splitting or cursor bookkeeping is needed here (a pty
/// also merges the child's stdout and stderr onto the one fd).
///
/// The first bytes are sniffed for `glyphwire.handshake_marker`: once
/// a definite answer is in, an aware child's remaining output goes to
/// this process's real stdout instead (it's drawing over its own wire
/// connection), a plain child's keeps mirroring. Runs until the master
/// hits EOF/EIO, which happens right after the child exits. Errors are
/// logged at worst, never propagated -- there's no caller waiting.
pub fn ptyReaderThread(ctx: *PtyReaderCtx) void {
    const self = ctx.prompt;
    const alloc = self.client.alloc;
    const io = self.client.io;

    var pending: std.ArrayList(u8) = .empty; // held until the handshake resolves
    defer pending.deinit(alloc);
    var aware: ?bool = null;

    var out_buf: [512]u8 = undefined;
    var real_out = std.Io.File.stdout().writer(io, &out_buf);

    // Mirrored output goes out as `write_text`, which must be valid
    // UTF-8: a character split across two reads is held back to the
    // next one, and stray non-UTF-8 bytes become U+FFFD. See
    // `pty.Utf8Carry`.
    var carry: glyphwire.pty.Utf8Carry = .{};
    defer carry.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    const mirror: Mirror = .{ .carry = &carry, .text = &text };

    defer ctx.done.store(true, .release);

    var buf: [4096]u8 = undefined;
    // A short poll, so a `joinReader` stop is noticed promptly.
    while (!ctx.stop.load(.acquire)) {
        var pfd = [_]std.posix.pollfd{.{ .fd = ctx.master, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pfd, 100) catch break;
        if (pfd[0].revents == 0) continue; // timeout, nothing ready

        const n = std.c.read(ctx.master, &buf, buf.len);
        if (n <= 0) break; // EOF, or EIO once the slave is fully closed
        const chunk = buf[0..@intCast(n)];

        // Watch for `ESC [ ? ... h/l` the child emits regardless of
        // whether we're mirroring it or handing it to an aware child
        // (aware output is wire JSON -- no such sequences, harmless).
        ctx.modes.feed(chunk);
        // Only a plain child's screen is this layer; an aware child
        // draws on its own and handles its own mouse.
        if (aware == null or aware.? == false) syncMouseReport(ctx);

        if (aware == null) {
            pending.appendSlice(alloc, chunk) catch break;
            aware = hs.aware(pending.items);
            if (aware == null) continue; // still a prefix of the marker
            ctx.aware.store(if (aware.?) 1 else 2, .release);
            const body = if (aware.?) pending.items[hs.marker.len..] else pending.items;
            emitChunk(ctx, &real_out, mirror, aware.?, body);
            pending.clearRetainingCapacity();
            continue;
        }
        emitChunk(ctx, &real_out, mirror, aware.?, chunk);
    }

    // EOF before the handshake could resolve (total output shorter
    // than the marker) -> treat as a plain child, flush what we held.
    if (aware == null and pending.items.len > 0) {
        emitChunk(ctx, &real_out, mirror, false, pending.items);
    }
    // A character the child's last write cut short.
    if (aware != true) {
        carry.finish(alloc, &text) catch {};
        if (text.items.len > 0) {
            self.client_lock.lockUncancelable(io);
            defer self.client_lock.unlock(io);
            self.client.writeText(text.items, .{}) catch {};
        }
    }
}

/// `ptyReaderThread`'s UTF-8 repair state for mirrored output, handed
/// to `emitChunk`.
pub const Mirror = struct {
    carry: *glyphwire.pty.Utf8Carry,
    text: *std.ArrayList(u8),
};

/// One chunk from `ptyReaderThread`: onto the grid (plain child) or to
/// this process's real stdout and the crash tail (aware child).
/// Best-effort -- a write failure here has nowhere useful to go.
pub fn emitChunk(ctx: *PtyReaderCtx, real_out: *std.Io.File.Writer, mirror: Mirror, aware: bool, bytes: []const u8) void {
    if (bytes.len == 0) return;
    const self = ctx.prompt;
    if (aware) {
        ctx.tail.append(bytes);
        real_out.interface.writeAll(bytes) catch {};
        real_out.interface.flush() catch {};
    } else {
        mirror.carry.feed(self.client.alloc, bytes, mirror.text) catch return;
        if (mirror.text.items.len > 0) {
            // The foreground loop may be mid round trip (`client_lock`).
            self.client_lock.lockUncancelable(self.client.io);
            defer self.client_lock.unlock(self.client.io);
            self.client.writeText(mirror.text.items, .{}) catch {};
        }
    }
}
