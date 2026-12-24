// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-shell running a submitted line: parsing it into `&&` / `||` / `;`
//! chains (`dispatchLine`), expanding each word (variables, aliases,
//! globs; `expansion`, `expandAliases`, `expandGlobs`), and running each
//! stage -- a builtin, a single command on a pty (`jobs.zig`), or a `|`
//! pipeline spawned and pumped here (`runPipeline`, `spawnAndPump`,
//! `pumpPipeline`). `Prompt` methods moved out of main.zig and aliased
//! back.

const std = @import("std");
const builtin = @import("builtin");
const glyphwire = @import("glyphwire");
const wordsplit = @import("applib").wordsplit;
const parse = @import("shell_support").parse;
const envassign = @import("shell_support").envassign;
const pipeexec = @import("shell_support").pipeexec;
const complete = @import("shell_support").complete;
const glob = @import("shell_support").glob;
const jobstop = @import("shell_support").jobstop;
const keyencode = @import("shell_support").keyencode;
const builtins = @import("builtins.zig");
const completion = @import("completion.zig");
const jobs = @import("jobs.zig");

const main = @import("main.zig");
const Prompt = main.Prompt;
const err_color = main.err_color;
const c = main.c;
const ptyMods = main.ptyMods;
const ChainEnd = Prompt.ChainEnd;
const PipeSink = Prompt.PipeSink;
const RunEnd = Prompt.RunEnd;

/// How long `pumpPipeline` keeps flushing a finished pipeline's output
/// pipes. Only reached when something the pipeline started is still
/// writing to them after every stage has exited.
const pipe_flush_ms = 500;

/// Runs whatever the just-committed line (`self.line`) names.
///
/// The line goes through `parse.parse` first (pipes, redirects,
/// `&&` / `||` / `;`). A *bare* command -- one stage, no redirects --
/// keeps the original PTY-backed path (`dispatchBareCommand` ->
/// `runCommand`): interactive full-screen programs, the glyphwire
/// handshake and `{dur}` timing all depend on it. A chain
/// (`&&` / `||` / `;`) runs segment by segment (`runChain`): a bare
/// segment takes that same pty path, anything with a `|` or a
/// redirect the pipe-based executor (`runPipeline`).
/// `alias NAME=VALUE` is still handled off the raw line ahead of the
/// parser -- its value has rest-of-line semantics
/// (`wordsplit.parseAliasDef`) the tokenizer would destroy.
///
/// A leading `NAME=VALUE` run is also peeled off ahead of the parser
/// (`envassign.scanLeading` -> `dispatchWithAssignments`): a bare run
/// sets the session environment, a run before a command sets those
/// names just for that line and restores them after.
///
/// Within each command: quote-aware splitting with `$NAME` / `$?` /
/// `~` expanded where they were unquoted (`parse.parseWith`, against
/// `expansion()`), then alias expansion
/// (`expandAliases`), then `*` globs (`expandGlobs`), then
/// builtin / `$PATH` dispatch -- bash order. A core or script builtin
/// (`cd`, `exit`, a `defcmd`) works as a whole stage in an
/// `&&` / `||` / `;` chain, but not as one stage of a `|` pipeline
/// (see `runPipeline`).
pub fn dispatchLine(self: *Prompt) !void {
    return self.dispatchLineText(self.line.text());
}

/// The body of `dispatchLine`, split out so the `on{ chdir }`
/// auto-listing can dispatch a command line that isn't sitting in
/// `self.line`. See `dispatchLine`'s doc comment for the rules.
pub fn dispatchLineText(self: *Prompt, text: []const u8) !void {
    const alloc = self.client.alloc;
    const trimmed = std.mem.trimStart(u8, text, " \t");

    // A comment line runs nothing, but stays in the scrollback and in
    // history like in bash: a way to keep a command for later.
    if (wordsplit.isComment(trimmed)) return;

    if (std.mem.startsWith(u8, trimmed, "alias") and
        (trimmed.len == "alias".len or trimmed["alias".len] == ' ' or trimmed["alias".len] == '\t'))
    {
        return self.doAlias(text);
    }

    // Before any of the paths below, bare commands included: `htop`
    // has to be in the title while it runs, not after.
    self.syncCommandTitle(trimmed);

    // Leading `NAME=VALUE` words: a bare run sets the session
    // environment (`FOO=bar`), a run followed by a command sets those
    // names just for that line (`FOO=bar cmd args`), then restores.
    {
        const leading = try envassign.scanLeading(alloc, trimmed, &self.env);
        defer envassign.freeLeading(alloc, leading);
        if (leading.assignments.len > 0) {
            return self.dispatchWithAssignments(leading.assignments, leading.rest);
        }
    }

    switch (try parse.parseWith(alloc, text, self.expansion())) {
        .err => |msg| {
            defer alloc.free(msg);
            try self.client.writeText(msg, .{ .fg = err_color });
            self.last_status = 2;
            self.last_dur_ms = 0;
            self.have_status = true;
        },
        .ok => |ok_line| {
            var line = ok_line;
            defer line.deinit();
            if (line.segments.len == 0) return; // blank / whitespace only

            if (line.isBareCommand()) {
                try self.dispatchBareCommand(line.segments[0].pipeline.commands[0]);
                return;
            }

            // A parked segment records nothing, like a bare command
            // put in the background.
            _ = try self.runContinuation(line.segments, 0);
        },
    }
}

/// The bare-command path: the pre-pipeline dispatch, unchanged in
/// behavior from before pipelines existed. `cmd` is always a single
/// stage with no redirects (`Line.isBareCommand`).
pub fn dispatchBareCommand(self: *Prompt, cmd: parse.Command) !void {
    const alloc = self.client.alloc;

    var args = try alloc.alloc(wordsplit.Arg, cmd.words.len);
    defer alloc.free(args);
    for (cmd.words, cmd.quoted, 0..) |w, q, i| args[i] = .{ .text = w, .quoted = q };

    const expanded = try self.expandAliases(args);
    defer wordsplit.freeArgs(alloc, expanded);
    if (expanded.len == 0) return;

    const argv = try self.expandGlobs(expanded);
    defer wordsplit.freeTokens(alloc, argv);
    if (argv.len == 0) return;

    // Precedence: core builtins > aliases (already expanded above) >
    // script builtins > $PATH. A `cd.lua` can't shadow the real `cd`.
    //
    // This chain is the bare-command mirror of `runBuiltin`, and the
    // set of names has to match `isBuiltinName` -- a builtin added to
    // one and not the other works in an `&&` chain and falls through
    // to `$PATH` when typed on its own.
    if (std.mem.eql(u8, argv[0], "exit")) {
        self.should_exit = true;
        self.exit_typed = true;
    } else if (std.mem.eql(u8, argv[0], "unalias")) {
        try self.doUnalias(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "cd")) {
        try self.doCd(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "export")) {
        _ = try self.doExport(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "unset")) {
        _ = try self.doUnset(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "zj")) {
        try self.doZj(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "gwssh")) {
        // Records its own `last_status` (it has a remote session's
        // exit to report), like `runCommand` does.
        _ = try self.doGwssh(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "reload")) {
        _ = try self.doReload(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "jobs")) {
        _ = try self.doJobs();
    } else if (std.mem.eql(u8, argv[0], "fg")) {
        _ = try self.doFg(argv[1..]);
    } else if (std.mem.eql(u8, argv[0], "clear") or std.mem.eql(u8, argv[0], "cls")) {
        _ = try self.doClear();
    } else if (self.runScriptBuiltin(argv)) {
        // handled by the persistent Lua engine
    } else {
        try self.runCommand(argv);
    }
}

/// Walks a chain's segments left to right, running each pipeline
/// whose `&&` / `||` / `;` link permits it given the running exit
/// status, which starts at `status` -- 0 for a fresh line, a parked
/// job's exit status for the rest of its line. A segment killed by
/// Ctrl-C ends the chain whatever the separators say
/// (`parse.interrupted_status`). Interactive path only -- `sh.run` /
/// `sh.exec` drive `runPipeline` directly.
pub fn runChain(self: *Prompt, segments: []const parse.Segment, status: u8) !ChainEnd {
    var last = status;
    for (segments, 0..) |seg, i| {
        if (last == parse.interrupted_status) break;
        if (!seg.sep.permits(last)) continue;
        switch (try self.runSegment(seg.pipeline)) {
            .status => |s| last = s,
            .backgrounded => |job| {
                if (i + 1 < segments.len) {
                    job.rest = try parse.Line.cloneSegments(self.client.alloc, segments[i + 1 ..]);
                }
                return .backgrounded;
            },
        }
        if (self.should_exit) break;
    }
    return .{ .finished = last };
}

/// `runChain`, then records its outcome for the next prompt's
/// `{exit}` / `{dur}` the way a typed line does. Returns that status;
/// 0 when a segment was parked, which records nothing. `anyerror`
/// breaks the inferred-error-set cycle through `fg` (`doFg` runs the
/// rest of a line it brings back to an end).
pub fn runContinuation(self: *Prompt, segments: []const parse.Segment, status: u8) anyerror!u8 {
    const started = std.Io.Clock.Timestamp.now(self.client.io, .awake);
    switch (try self.runChain(segments, status)) {
        .finished => |s| {
            const elapsed_ms = started.untilNow(self.client.io).raw.toMilliseconds();
            self.last_status = s;
            if (s == parse.interrupted_status) self.interrupted = true;
            self.last_dur_ms = if (elapsed_ms > 0) @intCast(elapsed_ms) else 0;
            self.have_status = true;
            return s;
        },
        .backgrounded => return 0,
    }
}

/// One segment of a chain. A single command with no redirects gets
/// the bare-command treatment -- its own pty, which is its
/// controlling terminal -- so `sudo a && sudo b` can ask for a
/// password, `ls; ls` stays coloured, and `vim x && make` gets a real
/// screen. A builtin runs in-process; anything with a `|` or a
/// redirect goes to the pipe-based `runPipeline`.
pub fn runSegment(self: *Prompt, pl: parse.Pipeline) !RunEnd {
    if (!pl.isBare()) return .{ .status = try self.runPipeline(pl, .interactive) };

    const argv = try self.resolveArgv(pl.commands[0]);
    defer wordsplit.freeTokens(self.client.alloc, argv);
    if (argv.len == 0) return .{ .status = 0 };
    if (self.isBuiltinName(argv[0])) return .{ .status = try self.runBuiltin(argv) };
    return self.runCommandEnd(argv);
}

/// Runs one `|`-pipeline. A single-stage pipeline naming a builtin is
/// dispatched in-process (so `cd x && ls` works); a builtin as one
/// stage of a real `|` pipeline is rejected with a message: a builtin
/// draws its output on the grid, which a mid-pipeline stage can't
/// have, and keeping the pipe executor to external processes keeps it
/// simple. Everything else -- one external command
/// with redirects, or two-plus stages -- goes to `pipeexec.spawn`.
/// Returns the last stage's exit status (bash semantics, no
/// `pipefail`).
pub fn runPipeline(self: *Prompt, pl: parse.Pipeline, sink: PipeSink) !u8 {
    const alloc = self.client.alloc;

    if (pl.commands.len == 1) {
        const argv = try self.resolveArgv(pl.commands[0]);
        defer wordsplit.freeTokens(alloc, argv);
        if (argv.len == 0) return 0;
        if (self.isBuiltinName(argv[0])) {
            // Redirects on a builtin are parsed but not applied in v1.
            return self.runBuiltin(argv);
        }
        return self.spawnAndPump(pl.commands, &.{argv}, sink);
    }

    var argvs = try alloc.alloc([]const []const u8, pl.commands.len);
    for (argvs) |*a| a.* = &.{};
    defer {
        for (argvs) |a| wordsplit.freeTokens(alloc, a);
        alloc.free(argvs);
    }
    for (pl.commands, 0..) |cmd, i| {
        argvs[i] = try self.resolveArgv(cmd);
        if (argvs[i].len == 0) {
            try self.client.writeText("pipeline: empty command", .{ .fg = err_color });
            return 2;
        }
        if (self.isBuiltinName(argvs[i][0])) {
            var buf: [160]u8 = undefined;
            const m = std.fmt.bufPrint(&buf, "{s}: not supported inside a pipeline", .{argvs[i][0]}) catch
                "builtin not supported inside a pipeline";
            try self.client.writeText(m, .{ .fg = err_color });
            return 2;
        }
    }
    return self.spawnAndPump(pl.commands, argvs, sink);
}

/// What `$NAME` / `$?` / `~` expand against when this shell splits a
/// line to run it: the live environment (`env`, so a `sh.setenv` or
/// `export` shows up at once) and the last recorded exit status.
pub fn expansion(self: *Prompt) wordsplit.Expansion {
    return .{ .env = &self.env, .last_status = self.last_status };
}

/// alias-expands then glob-expands one parsed command into an owned
/// argv (`wordsplit.freeTokens` to free). The per-token "quoted" flag
/// is carried into `expandGlobs` so a quoted `*` stays literal.
pub fn resolveArgv(self: *Prompt, cmd: parse.Command) ![]const []const u8 {
    const alloc = self.client.alloc;
    var args = try alloc.alloc(wordsplit.Arg, cmd.words.len);
    defer alloc.free(args);
    for (cmd.words, cmd.quoted, 0..) |w, q, i| args[i] = .{ .text = w, .quoted = q };

    const expanded = try self.expandAliases(args);
    defer wordsplit.freeArgs(alloc, expanded);
    return self.expandGlobs(expanded);
}

/// Builds `pipeexec.Stage`s for `commands` (already resolved to
/// `argvs`), spawns them, and pumps output / input / Ctrl-C until the
/// last stage exits. All heap scratch is freed before returning; the
/// children hold their own copies. Reports a spawn failure onto the
/// grid and returns 127.
pub fn spawnAndPump(
    self: *Prompt,
    commands: []const parse.Command,
    argvs: []const []const []const u8,
    sink: PipeSink,
) !u8 {
    const alloc = self.client.alloc;
    const n = commands.len;

    // NUL-terminated strings referenced by the argv arrays and the
    // redirect targets; freed after the spawn.
    var zbufs: std.ArrayList([:0]u8) = .empty;
    defer {
        for (zbufs.items) |b| alloc.free(b);
        zbufs.deinit(alloc);
    }
    var argv_arrays: std.ArrayList([]?[*:0]const u8) = .empty;
    defer {
        for (argv_arrays.items) |a| alloc.free(a);
        argv_arrays.deinit(alloc);
    }
    var redir_store: std.ArrayList(pipeexec.Redir) = .empty;
    defer redir_store.deinit(alloc);
    var redir_counts = try alloc.alloc(usize, n);
    defer alloc.free(redir_counts);

    const stages = try alloc.alloc(pipeexec.Stage, n);
    defer alloc.free(stages);

    for (commands, argvs, 0..) |cmd, argv, i| {
        const arr = try alloc.alloc(?[*:0]const u8, argv.len + 1);
        try argv_arrays.append(alloc, arr);
        // `~` was already expanded where the line was split, only
        // where it was unquoted.
        for (argv, 0..) |a, k| {
            const z = try std.mem.concatWithSentinel(alloc, u8, &.{a}, 0);
            try zbufs.append(alloc, z);
            arr[k] = z.ptr;
        }
        arr[argv.len] = null;

        redir_counts[i] = cmd.redirs.len;
        for (cmd.redirs) |r| {
            const pr = (try self.resolveRedir(r, &zbufs)) orelse return 2;
            try redir_store.append(alloc, pr);
        }
        stages[i] = .{ .argv = @ptrCast(arr.ptr), .redirs = &.{} };
    }
    // Slice the flat redirect store per stage now that no more
    // appends can move it.
    {
        var off: usize = 0;
        for (stages, 0..) |*s, i| {
            s.redirs = redir_store.items[off..][0..redir_counts[i]];
            off += redir_counts[i];
        }
    }

    // stage-0 stdin: a pipe (write end kept for keystrokes / a fed
    // string) for the interactive and capture sinks; `/dev/null` for
    // `sh.exec`.
    var devnull_fd: c_int = -1;
    const stage0_stdin: i32 = switch (sink) {
        .script_grid => blk: {
            devnull_fd = c.open("/dev/null", 0, 0);
            break :blk devnull_fd;
        },
        else => -1,
    };

    var sp = pipeexec.spawn(alloc, stages, .{ .stage0_stdin = stage0_stdin }) catch |e| {
        if (devnull_fd >= 0) _ = c.close(devnull_fd);
        const m = switch (e) {
            error.Unsupported => "pipelines need Linux",
            error.OutOfMemory => return error.OutOfMemory,
            else => "pipeline: could not start",
        };
        try self.client.writeText(m, .{ .fg = err_color });
        return 127;
    };
    if (devnull_fd >= 0) _ = c.close(devnull_fd); // the child dup'd it
    defer sp.deinit(alloc);

    try self.pumpPipeline(&sp, sink);
    return sp.exit_code;
}

/// Turns a parsed redirect into a `pipeexec.Redir`. Resolves a `~`
/// and (for an unquoted target) a single glob match; a multi-match
/// glob is an "ambiguous redirect" reported onto the grid, and the
/// function returns null to mean "abort this pipeline". The target's
/// NUL-terminated storage is appended to `zbufs`.
pub fn resolveRedir(
    self: *Prompt,
    r: parse.Redir,
    zbufs: *std.ArrayList([:0]u8),
) !?pipeexec.Redir {
    const alloc = self.client.alloc;
    if (r.mode == .dup) {
        return .{ .fd = r.fd, .mode = .dup, .dup_fd = r.dup_fd };
    }

    // `~` was already expanded by the parser (`parseWith`).
    const tilded = r.path;

    var chosen: []const u8 = tilded;
    var matched: ?[]const []const u8 = null;
    defer if (matched) |m| wordsplit.freeTokens(alloc, m);
    if (!r.path_quoted and glob.hasWildcard(tilded)) {
        const one = [_]wordsplit.Arg{.{ .text = tilded, .quoted = false }};
        const m = try self.expandGlobs(&one);
        matched = m;
        if (m.len > 1) {
            try self.client.writeText("ambiguous redirect", .{ .fg = err_color });
            return null;
        }
        if (m.len == 1) chosen = m[0];
    }

    const z = try std.mem.concatWithSentinel(alloc, u8, &.{chosen}, 0);
    try zbufs.append(alloc, z);
    return .{
        .fd = r.fd,
        .mode = switch (r.mode) {
            .read => .read,
            .write => .write,
            .append => .append,
            .dup => unreachable,
        },
        .path = z.ptr,
        .also_stderr = r.also_stderr,
    };
}

/// Drives a spawned pipeline to completion: drains its stdout / stderr
/// pipes onto the grid (or into capture buffers), feeds stdin, and
/// turns Ctrl-C into a group SIGINT. Non-blocking `poll` throughout so
/// output appears as it happens; a 20 ms poll timeout paces the
/// non-interactive sinks and `nextInput` paces the
/// interactive one.
pub fn pumpPipeline(self: *Prompt, sp: *pipeexec.Spawned, sink: PipeSink) !void {
    var buf: [4096]u8 = undefined;
    // The kill-job key's progress on this pipeline, timed from here.
    var stop: jobstop.JobStop = .{};
    const started = std.Io.Clock.Timestamp.now(self.client.io, .awake);
    defer self.noteJobStop(stop);

    var stdin_rest: []const u8 = switch (sink) {
        .capture => |cap| cap.stdin,
        else => &.{},
    };
    if (sink == .capture and stdin_rest.len == 0 and sp.stdin_w >= 0) {
        _ = c.close(sp.stdin_w);
        sp.stdin_w = -1;
    }

    while (true) {
        _ = self.drainPipeOnce(sp, sink, &buf, 0);

        const now_ms = started.untilNow(self.client.io).raw.toMilliseconds();
        if (stop.tick(now_ms)) |sig| sp.signal(jobstop.posixSignal(sig));

        switch (sink) {
            .interactive => {
                if (try self.forwardKeystroke(sp, &stop, now_ms)) sp.signal(std.posix.SIG.INT);
            },
            .capture => {
                if (stdin_rest.len > 0 and sp.stdin_w >= 0) {
                    const w = c.write(sp.stdin_w, stdin_rest.ptr, stdin_rest.len);
                    if (w > 0) stdin_rest = stdin_rest[@intCast(w)..];
                    if (w < 0 or stdin_rest.len == 0) {
                        _ = c.close(sp.stdin_w);
                        sp.stdin_w = -1;
                    }
                }
                if (self.pollPipeInterrupt(sp, &stop, now_ms)) sp.signal(std.posix.SIG.INT);
            },
            .script_grid => {
                if (self.pollPipeInterrupt(sp, &stop, now_ms)) sp.signal(std.posix.SIG.INT);
            },
        }

        if (sp.reapAll()) {
            // Every stage is gone: flush what's buffered and stop.
            // Normally the pipes EOF promptly; but something a stage
            // left running in the background holds their write ends
            // too, and one that keeps writing would keep this loop
            // going for as long as it lives. So the flush gets
            // `pipe_flush_ms` at most, and that process its pipes.
            const flush_start = std.Io.Clock.Timestamp.now(self.client.io, .awake);
            while (sp.stdout_r >= 0 or sp.stderr_r >= 0) {
                if (!self.drainPipeOnce(sp, sink, &buf, 50)) break;
                if (flush_start.untilNow(self.client.io).raw.toMilliseconds() >= pipe_flush_ms) break;
            }
            break;
        }

        if (sink != .interactive) {
            // A plain sleep when there's nothing to read (all fds
            // redirected to files); `poll` with a timeout doubles as
            // one even with an empty set.
            var pf: [2]std.posix.pollfd = undefined;
            var nf: usize = 0;
            if (sp.stdout_r >= 0) {
                pf[nf] = .{ .fd = sp.stdout_r, .events = std.posix.POLL.IN, .revents = 0 };
                nf += 1;
            }
            if (sp.stderr_r >= 0) {
                pf[nf] = .{ .fd = sp.stderr_r, .events = std.posix.POLL.IN, .revents = 0 };
                nf += 1;
            }
            _ = std.posix.poll(pf[0..nf], 20) catch 0;
        }
    }
}

/// One non-blocking drain of `sp`'s stdout / stderr read ends.
/// `timeout_ms` is passed to `poll` (0 for a pure poll). Returns true
/// if it read any bytes -- the post-exit flush loop uses that to know
/// when the pipes are truly empty.
pub fn drainPipeOnce(
    self: *Prompt,
    sp: *pipeexec.Spawned,
    sink: PipeSink,
    buf: *[4096]u8,
    timeout_ms: i32,
) bool {
    var pf: [2]std.posix.pollfd = undefined;
    var slot: [2]i32 = undefined;
    var nf: usize = 0;
    if (sp.stdout_r >= 0) {
        pf[nf] = .{ .fd = sp.stdout_r, .events = std.posix.POLL.IN, .revents = 0 };
        slot[nf] = 1;
        nf += 1;
    }
    if (sp.stderr_r >= 0) {
        pf[nf] = .{ .fd = sp.stderr_r, .events = std.posix.POLL.IN, .revents = 0 };
        slot[nf] = 2;
        nf += 1;
    }
    if (nf == 0) return false;

    _ = std.posix.poll(pf[0..nf], timeout_ms) catch return false;

    var read_any = false;
    for (pf[0..nf], slot[0..nf]) |p, which| {
        if (p.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) continue;
        const fd = if (which == 1) sp.stdout_r else sp.stderr_r;
        if (fd < 0) continue;
        const nr = c.read(fd, buf, buf.len);
        if (nr <= 0) {
            _ = c.close(fd);
            if (which == 1) sp.stdout_r = -1 else sp.stderr_r = -1;
            continue;
        }
        read_any = true;
        const chunk = buf[0..@intCast(nr)];
        switch (sink) {
            .capture => |cap| {
                const dst = if (which == 2) cap.err_buf else cap.out;
                dst.appendSlice(self.client.alloc, chunk) catch {};
            },
            else => self.client.writeText(chunk, .{}) catch {},
        }
    }
    return read_any;
}

/// Interactive pipeline stdin: waits briefly for one input event and
/// forwards it to stage 0. Returns true if the event was Ctrl-C (the
/// caller SIGINTs the group); Ctrl-D closes stage 0's stdin. Simpler
/// than `runCommand`'s pty loop -- no mode tracking, mouse or resize,
/// since a pipe has no line discipline to match.
///
/// The kill-job key is handled here too, on `stop`, and swallowed.
pub fn forwardKeystroke(self: *Prompt, sp: *pipeexec.Spawned, stop: *jobstop.JobStop, now_ms: i64) !bool {
    const listener = self.listener orelse return false;
    const alloc = self.client.alloc;

    const ev = self.nextInput(listener, .{
        .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
    }) orelse return false;

    switch (ev) {
        .text => |tev| {
            defer alloc.free(tev.text);
            if (sp.stdin_w >= 0) _ = c.write(sp.stdin_w, tev.text.ptr, tev.text.len);
            return false;
        },
        .paste => |tev| {
            defer alloc.free(tev.text);
            if (sp.stdin_w >= 0) _ = c.write(sp.stdin_w, tev.text.ptr, tev.text.len);
            return false;
        },
        .copy_request => return false,
        // Host window closing: report it as an interrupt so the
        // caller SIGINTs the pipeline group and unwinds.
        .shutdown => {
            self.should_exit = true;
            return true;
        },
        // A window manager's own commands (see `Event.window_key`).
        // Never delivered here: this program is not one.
        .window_key, .window_text => return false,
        .key => |kev| {
            if (!kev.pressed) return false;
            if (self.isKillJobKey(kev)) {
                if (stop.press(now_ms)) |sig| sp.signal(jobstop.posixSignal(sig));
                return false;
            }
            const ctrl = kev.ctrl();
            if (ctrl and kev.key == .c) return true;
            if (ctrl and kev.key == .d) {
                if (sp.stdin_w >= 0) {
                    _ = c.close(sp.stdin_w);
                    sp.stdin_w = -1;
                }
                return false;
            }
            const mods = ptyMods(kev.mods);
            // A plain printable key already arrived as `.text`.
            if (!mods.ctrl and !mods.alt and keyencode.charFromKey(kev.key, false) != null)
                return false;
            var kb: [8]u8 = undefined;
            if (keyencode.toPtyBytes(kev.key, mods, .normal, &kb)) |seq| {
                if (sp.stdin_w >= 0) _ = c.write(sp.stdin_w, seq.ptr, seq.len);
            }
            return false;
        },
        // Not input (`Event.isInput`): filtered out before this.
        else => return false,
    }
}

/// Drains pending input events (dropped as type-ahead) while a
/// non-interactive pipeline runs, returning true the moment it sees
/// Ctrl-C -- the same shape as `hookPollInterrupt`.
pub fn pollPipeInterrupt(self: *Prompt, sp: *pipeexec.Spawned, stop: *jobstop.JobStop, now_ms: i64) bool {
    const listener = self.listener orelse return false;
    var hit = false;
    while (self.nextInput(listener, null)) |iev| switch (iev) {
        .key => |kev| {
            if (self.isKillJobKey(kev)) {
                if (stop.press(now_ms)) |sig| sp.signal(jobstop.posixSignal(sig));
            } else if (kev.pressed and kev.ctrl() and kev.key == .c)
                hit = true;
        },
        .text => |tev| self.client.alloc.free(tev.text),
        .paste => |tev| self.client.alloc.free(tev.text),
        .copy_request => {},
        .shutdown => {
            self.should_exit = true;
            hit = true;
        },
        // A window manager's own commands (see `Event.window_key`).
        // Never delivered here: this program is not one.
        .window_key => {},
        .window_text => |tev| self.client.alloc.free(tev.text),
        // Not input (`Event.isInput`): `nextInput` never returns one.
        else => {},
    };
    return hit;
}

/// The `NAME=VALUE cmd ...` / bare `NAME=VALUE` path. `assignments`
/// were already peeled and `expandValue`'d by `envassign.scanLeading`;
/// `rest` is the remaining command text (empty for a bare run).
///
/// Bare run: apply every assignment to the session environment.
/// Otherwise: snapshot each name's current value, apply the
/// assignments, dispatch `rest` as its own line, then restore every
/// name (set back or unset). Restoring in a `defer` covers a `rest`
/// that errors. The whole line -- pipeline / `&&` chain included --
/// runs with the assignments in effect (bash scopes them per pipeline
/// stage; that corner isn't worth the plumbing here).
///
/// Explicit `anyerror` rather than an inferred set: this and
/// `dispatchLineText` call each other, and two inferred error sets in
/// a cycle don't resolve.
pub fn dispatchWithAssignments(
    self: *Prompt,
    assignments: []const envassign.Assignment,
    rest: []const u8,
) anyerror!void {
    const alloc = self.client.alloc;

    if (rest.len == 0) {
        for (assignments) |a| self.setEnvVar(a.name, a.value);
        self.last_status = 0;
        self.last_dur_ms = 0;
        self.have_status = true;
        return;
    }

    const Saved = struct { name: []const u8, old: ?[]const u8 };
    var saved: std.ArrayList(Saved) = .empty;
    defer {
        // LIFO restore is fine: `saved` holds one entry per distinct
        // name (first occurrence wins), so order doesn't matter.
        for (saved.items) |s| {
            if (s.old) |o| {
                self.setEnvVar(s.name, o);
                alloc.free(o);
            } else {
                self.unsetEnvVar(s.name);
            }
        }
        saved.deinit(alloc);
    }

    for (assignments) |a| {
        var seen = false;
        for (saved.items) |s| {
            if (std.mem.eql(u8, s.name, a.name)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            const old: ?[]const u8 = if (self.env.get(a.name)) |v| try alloc.dupe(u8, v) else null;
            try saved.append(alloc, .{ .name = a.name, .old = old });
        }
        self.setEnvVar(a.name, a.value);
    }

    try self.dispatchLineText(rest);
}

/// Expands a leading alias in `words` into a fresh owned `Arg` list.
/// Follows an alias whose body again begins with an alias name
/// (bash-style chaining), but stops the first time a name would be
/// expanded twice on one line -- so `alias ls='ls --color'` resolves
/// exactly once instead of looping -- with a hard depth cap as a
/// backstop. When `words[0]` isn't an alias the result is just an
/// owned copy of `words`. Always freshly allocated; free with
/// `wordsplit.freeArgs`.
///
/// An alias body is re-split when it is used, with `$NAME` / `~`
/// expanded then: re-evaluating the body is exactly what makes
/// `alias x='echo *'` expand the `*` in the caller's directory and
/// `alias h='cd $PROJ'` follow `$PROJ`, the same as bash. A body
/// token keeps the quoting it was written with (`alias s='echo "*"'`
/// prints a literal `*`), and tokens carried over from the original
/// line keep their own `quoted` flag.
pub fn expandAliases(self: *Prompt, words: []const wordsplit.Arg) ![]wordsplit.Arg {
    const alloc = self.client.alloc;

    var list: std.ArrayList(wordsplit.Arg) = .empty;
    errdefer {
        for (list.items) |a| alloc.free(a.text);
        list.deinit(alloc);
    }
    for (words) |a| try list.append(alloc, .{ .text = try alloc.dupe(u8, a.text), .quoted = a.quoted });

    var seen: std.ArrayList([]const u8) = .empty;
    defer {
        for (seen.items) |n| alloc.free(n);
        seen.deinit(alloc);
    }

    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        if (list.items.len == 0) break;
        const first = list.items[0].text;
        // A quoted first word ('ls' foo) is a literal command name,
        // never an alias key -- matches bash.
        if (list.items[0].quoted) break;

        for (seen.items) |n| {
            if (std.mem.eql(u8, n, first)) return list.toOwnedSlice(alloc);
        }
        const body = self.aliases.get(first) orelse break;
        try seen.append(alloc, try alloc.dupe(u8, first));

        const body_words = try wordsplit.splitArgsWith(alloc, body, self.expansion());
        defer wordsplit.freeArgs(alloc, body_words);

        alloc.free(list.orderedRemove(0).text);
        var at: usize = 0;
        for (body_words) |bw| {
            try list.insert(alloc, at, .{ .text = try alloc.dupe(u8, bw.text), .quoted = bw.quoted });
            at += 1;
        }
    }

    return list.toOwnedSlice(alloc);
}

/// Expands single-segment `*` / `?` / `[...]` globs in `args` into a
/// plain owned token list (the `quoted` flag is consumed here and
/// dropped). For each arg: a quoted token or one with no wildcard
/// passes through unchanged; otherwise its final path segment is
/// matched against the entries of the directory its `dir/` prefix
/// names (cwd if none; `~`/`~/` expanded), and the sorted matches
/// replace it -- each with the original `dir/` prefix kept. A pattern
/// with no matches is left literally in place (bash's default,
/// nullglob off). Only the last segment is a pattern; a wildcard in
/// the `dir/` part is not expanded yet. Free the
/// result with `wordsplit.freeTokens`.
pub fn expandGlobs(self: *Prompt, args: []const wordsplit.Arg) ![]const []const u8 {
    const alloc = self.client.alloc;
    const io = self.client.io;

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |t| alloc.free(t);
        out.deinit(alloc);
    }

    for (args) |arg| {
        if (arg.quoted or !glob.hasWildcard(arg.text)) {
            try out.append(alloc, try alloc.dupe(u8, arg.text));
            continue;
        }

        const dp = complete.dirPrefix(arg.text);
        const scan_dir = try self.completionDir(dp.dir);
        defer alloc.free(scan_dir);

        var dir = std.Io.Dir.cwd().openDir(io, scan_dir, .{ .iterate = true }) catch {
            try out.append(alloc, try alloc.dupe(u8, arg.text));
            continue;
        };
        defer dir.close(io);

        var matches: std.ArrayList([]const u8) = .empty;
        defer {
            for (matches.items) |m| alloc.free(m);
            matches.deinit(alloc);
        }

        const want_hidden = dp.prefix.len > 0 and dp.prefix[0] == '.';
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (!want_hidden and std.mem.startsWith(u8, entry.name, ".")) continue;
            if (!glob.match(dp.prefix, entry.name)) continue;
            try matches.append(alloc, try std.fmt.allocPrint(alloc, "{s}{s}", .{ dp.dir, entry.name }));
        }

        if (matches.items.len == 0) {
            try out.append(alloc, try alloc.dupe(u8, arg.text));
            continue;
        }

        std.mem.sort([]const u8, matches.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        for (matches.items) |m| try out.append(alloc, try alloc.dupe(u8, m));
    }

    return out.toOwnedSlice(alloc);
}
