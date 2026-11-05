// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The background operation queue: every F5/F6/F8/Shift+F8 (and their
//! Super+ root forms) runs here, on a worker thread, so the file manager
//! stays live while a big copy grinds on. The Ctrl+J operations pane
//! (`ui.zig`) shows each job and pauses, resumes, cancels or answers it.
//!
//! Jobs run one at a time, in the order they were given: two copies
//! fighting over one disk finish later than the same two in turn. A
//! queued job can be started out of turn ("run now"), and then runs
//! beside whatever holds the turn, which it never takes. A paused job
//! keeps its turn; to get past it, start the next one now.
//!
//! The questions an operation asks ("target exists", "this failed, carry
//! on?", "no trash here, delete it?") can't open a dialog from a worker.
//! The worker parks the question on its job, wakes the UI (`Waker`) and
//! waits for an answer; the job shows as asking until the UI gives one
//! (`answer`). Whether the UI asks at once or waits for the pane to be
//! opened is its business (`operation_questions` in the config). A
//! cancel answers a parked question for it, with the question's cancel.
//!
//! An in-process job is paused and cancelled through its
//! `fileops.Control`; a root job's operation runs in the sudo helper, so
//! there the same requests also go to sudo as signals (`sudo.zig`), and
//! the helper's `meter` messages keep the job's control's counts current.
//!
//! Locking: `Queue.mutex` guards the job list and every job's `status`,
//! `held`, `parallel`, `question`, `answer`, `result` and `failure`. A
//! job's `control` is atomics and needs no lock. The UI thread is the
//! only one that adds, removes or frees a job; a worker only ever
//! touches its own.

const std = @import("std");
const applib = @import("applib");
const fileops = applib.fileops;
const trash_mod = applib.trash;
const sudo = @import("sudo.zig");

pub const Status = enum(u8) {
    /// Waiting for its turn.
    queued,
    running,
    /// Parked on a question until the UI answers it.
    asking,
    /// Finished, cancelled or failed: `result` (or `failure`) says which.
    done,
};

/// A question a worker is waiting on. The strings are borrowed from the
/// worker, which stays parked (and so keeps them alive) until it has its
/// answer.
pub const Question = union(enum) {
    conflict: struct { src: []const u8, dest: []const u8 },
    failed: struct { path: []const u8, err: anyerror },
    no_trash: struct { path: []const u8, err: anyerror },
};

pub const Answer = union(enum) {
    conflict: fileops.Conflict,
    /// To a `failed`: carry on with the rest?
    go_on: bool,
    no_trash: fileops.NoTrash,

    /// The answer that stops the job, for `q`.
    pub fn cancelFor(q: Question) Answer {
        return switch (q) {
            .conflict => .{ .conflict = .cancel },
            .failed => .{ .go_on = false },
            .no_trash => .{ .no_trash = .cancel },
        };
    }
};

/// What to run. Everything is borrowed for the `submit` call; the job
/// keeps copies.
pub const Spec = struct {
    kind: fileops.Kind,
    sources: []const []const u8,
    /// Copy and move only.
    dest: []const u8 = "",
    /// Trash only.
    trash: ?trash_mod.Options = null,
    /// Run through the sudo helper. Credentials must be cached by the
    /// time the job starts (the UI asks before it submits).
    as_root: bool = false,
    /// salacommander's own path, for the helper. Root jobs only.
    exe: []const u8 = "",
    /// The directory the job was started from, for the pane's title line.
    from: []const u8 = "",
};

pub const Job = struct {
    id: u32,
    queue: *Queue,
    kind: fileops.Kind,
    as_root: bool,
    sources: []const []const u8,
    dest: []const u8,
    from: []const u8,
    exe: []const u8,
    home_trash: ?[]const u8,
    deletion_date: []const u8,
    uid: u32,

    control: fileops.Control = .{},
    /// sudo's pid while a root job's helper runs, else 0.
    sudo_pid: std.atomic.Value(i32) = .init(0),
    /// The helper has sent its first `meter`, so its signal handlers
    /// are in and a SIGUSR1 pauses it rather than killing it.
    helper_ready: std.atomic.Value(bool) = .init(false),
    /// The control state last signalled to the helper (`syncHelper`).
    helper_sent: fileops.Control.State = .running,

    status: Status = .queued,
    /// Paused before it started: not started when its turn comes.
    held: bool = false,
    /// Started out of turn ("run now"): runs beside the job that has the
    /// turn instead of taking it.
    parallel: bool = false,
    question: ?Question = null,
    answer: ?Answer = null,
    result: fileops.Result = .{},
    /// A root job that never got as far as a result: sudo's complaint,
    /// owned.
    failure: ?[]u8 = null,
    /// When it started running, for the rate. Zero before.
    started_ns: i96 = 0,
    /// Set by `takeFinished` once the UI has reported the job.
    reported: bool = false,
    thread: ?std.Thread = null,

    fn deinit(self: *Job, alloc: std.mem.Allocator) void {
        for (self.sources) |s| alloc.free(s);
        alloc.free(self.sources);
        alloc.free(self.dest);
        alloc.free(self.from);
        alloc.free(self.exe);
        if (self.home_trash) |h| alloc.free(h);
        alloc.free(self.deletion_date);
        if (self.failure) |f| alloc.free(f);
    }

    /// Whether the job is paused: held before it started, or its control
    /// paused while it runs.
    pub fn isPaused(self: *const Job) bool {
        return self.held or self.control.isPaused();
    }

    /// One line naming the job: "Copy 3 items to /x", "Delete foo".
    /// Borrows `buf`.
    pub fn describe(self: *const Job, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (self.as_root) w.writeAll("[root] ") catch {};
        w.writeAll(self.kind.label()) catch {};
        if (self.sources.len == 1) {
            w.print(" {s}", .{std.fs.path.basename(self.sources[0])}) catch {};
        } else {
            w.print(" {d} items", .{self.sources.len}) catch {};
        }
        if (self.kind == .copy or self.kind == .move) w.print(" to {s}", .{self.dest}) catch {};
        return w.buffered();
    }

    fn hooks(self: *Job) fileops.Hooks {
        return .{
            .ctx = self,
            .onConflict = onConflict,
            .onProgress = onProgress,
            .onError = onError,
            .onNoTrash = onNoTrash,
        };
    }

    fn onConflict(ctx: *anyopaque, src: []const u8, dest: []const u8) fileops.Conflict {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const a = self.queue.ask(self, .{ .conflict = .{ .src = src, .dest = dest } });
        return if (a == .conflict) a.conflict else .cancel;
    }

    fn onProgress(ctx: *anyopaque, _: fileops.Kind, _: usize, _: usize, path: []const u8) void {
        const self: *Job = @ptrCast(@alignCast(ctx));
        self.control.setCurrent(self.queue.io, path);
    }

    fn onError(ctx: *anyopaque, path: []const u8, err: anyerror) bool {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const a = self.queue.ask(self, .{ .failed = .{ .path = path, .err = err } });
        return a == .go_on and a.go_on;
    }

    fn onNoTrash(ctx: *anyopaque, path: []const u8, err: anyerror) fileops.NoTrash {
        const self: *Job = @ptrCast(@alignCast(ctx));
        const a = self.queue.ask(self, .{ .no_trash = .{ .path = path, .err = err } });
        return if (a == .no_trash) a.no_trash else .cancel;
    }
};

/// Called from a worker thread when the UI has something to look at: a
/// job finished, or one is asking. It must be safe from any thread
/// (glyphwire's `InputListener.wake` is).
pub const Waker = struct {
    ctx: *anyopaque,
    wakeFn: *const fn (ctx: *anyopaque) void,

    fn wake(self: Waker) void {
        self.wakeFn(self.ctx);
    }
};

/// How many finished jobs the pane keeps listed; older ones drop off.
pub const keep_finished = 20;

pub const Queue = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    waker: ?Waker = null,
    mutex: std.Io.Mutex = .init,
    /// Signalled when a parked question gets its answer (or its job is
    /// cancelled).
    cond: std.Io.Condition = .init,
    /// Oldest first. Owned.
    jobs: std.ArrayList(*Job) = .empty,
    next_id: u32 = 1,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, waker: ?Waker) Queue {
        return .{ .io = io, .alloc = alloc, .waker = waker };
    }

    /// Cancels everything and waits for the workers to stop.
    pub fn deinit(self: *Queue) void {
        self.cancelAll();
        for (self.jobs.items) |j| {
            if (j.thread) |t| t.join();
            j.deinit(self.alloc);
            self.alloc.destroy(j);
        }
        self.jobs.deinit(self.alloc);
    }

    fn lock(self: *Queue) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Queue) void {
        self.mutex.unlock(self.io);
    }

    /// Adds a job behind the others, starting it if it has the turn.
    pub fn submit(self: *Queue, spec: Spec) !*Job {
        const job = try self.newJob(spec);
        errdefer {
            job.deinit(self.alloc);
            self.alloc.destroy(job);
        }
        self.lock();
        defer self.unlock();
        try self.jobs.append(self.alloc, job);
        self.scheduleLocked();
        return job;
    }

    fn newJob(self: *Queue, spec: Spec) !*Job {
        const a = self.alloc;
        const sources = try a.alloc([]const u8, spec.sources.len);
        var made: usize = 0;
        errdefer {
            for (sources[0..made]) |s| a.free(s);
            a.free(sources);
        }
        for (spec.sources) |s| {
            sources[made] = try a.dupe(u8, s);
            made += 1;
        }
        const dest = try a.dupe(u8, spec.dest);
        errdefer a.free(dest);
        const from = try a.dupe(u8, spec.from);
        errdefer a.free(from);
        const exe = try a.dupe(u8, spec.exe);
        errdefer a.free(exe);
        const opts = spec.trash orelse trash_mod.Options{ .home_trash = null, .deletion_date = "", .uid = 0 };
        const home_trash = if (opts.home_trash) |h| try a.dupe(u8, h) else null;
        errdefer if (home_trash) |h| a.free(h);
        const date = try a.dupe(u8, opts.deletion_date);
        errdefer a.free(date);

        const job = try a.create(Job);
        job.* = .{
            .id = self.next_id,
            .queue = self,
            .kind = spec.kind,
            .as_root = spec.as_root,
            .sources = sources,
            .dest = dest,
            .from = from,
            .exe = exe,
            .home_trash = home_trash,
            .deletion_date = date,
            .uid = opts.uid,
        };
        self.next_id +%= 1;
        return job;
    }

    /// Starts the first queued job that isn't held, when nothing holds
    /// the turn.
    fn scheduleLocked(self: *Queue) void {
        for (self.jobs.items) |j| {
            if (j.parallel) continue;
            if (j.status == .running or j.status == .asking) return;
        }
        for (self.jobs.items) |j| {
            if (j.status == .queued and !j.held) {
                self.startLocked(j);
                return;
            }
        }
    }

    fn startLocked(self: *Queue, job: *Job) void {
        job.status = .running;
        job.started_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        job.thread = std.Thread.spawn(.{}, work, .{job}) catch |err| {
            job.status = .done;
            job.result = .{ .failed = 1, .first_error = err };
            return;
        };
    }

    /// Starts `job` now, beside whatever has the turn. A held job is
    /// let go of; one already running is left alone.
    pub fn runNow(self: *Queue, job: *Job) void {
        self.lock();
        defer self.unlock();
        if (job.status != .queued) return;
        job.held = false;
        job.parallel = true;
        self.startLocked(job);
    }

    /// Pauses a running job, or holds a queued one back.
    pub fn pause(self: *Queue, job: *Job) void {
        self.lock();
        defer self.unlock();
        switch (job.status) {
            .queued => job.held = true,
            .running, .asking => {
                job.control.pause();
                syncHelper(job);
            },
            .done => {},
        }
    }

    pub fn @"resume"(self: *Queue, job: *Job) void {
        self.lock();
        defer self.unlock();
        switch (job.status) {
            .queued => {
                job.held = false;
                self.scheduleLocked();
            },
            .running, .asking => {
                job.control.@"resume"();
                syncHelper(job);
            },
            .done => {},
        }
    }

    pub fn togglePause(self: *Queue, job: *Job) void {
        if (job.isPaused()) self.@"resume"(job) else self.pause(job);
    }

    /// Stops `job`: a queued one is done before it starts, a running one
    /// stops at its next checkpoint, a parked question is answered with
    /// its cancel.
    pub fn cancel(self: *Queue, job: *Job) void {
        self.lock();
        defer self.unlock();
        self.cancelLocked(job);
        self.scheduleLocked();
    }

    fn cancelLocked(self: *Queue, job: *Job) void {
        switch (job.status) {
            .queued => {
                job.status = .done;
                job.result = .{ .cancelled = true };
            },
            .running, .asking => {
                job.control.cancel();
                syncHelper(job);
                if (job.question) |q| {
                    if (job.answer == null) job.answer = .cancelFor(q);
                    self.cond.broadcast(self.io);
                }
            },
            .done => {},
        }
    }

    pub fn cancelAll(self: *Queue) void {
        self.lock();
        defer self.unlock();
        for (self.jobs.items) |j| self.cancelLocked(j);
    }

    /// A root job's helper hears pause, resume and cancel as signals
    /// sudo relays, sent when its control's state differs from what was
    /// last sent. A pause or resume waits for the helper's first `meter`
    /// -- before its handlers are in, SIGUSR1 would kill it -- and
    /// `tick` sends it then. A cancel goes at once: killing a helper
    /// that hasn't started anything is a fine way to cancel it.
    fn syncHelper(job: *Job) void {
        if (!job.as_root) return;
        const pid = job.sudo_pid.load(.acquire);
        if (pid == 0) return;
        const want = job.control.state.load(.acquire);
        if (want == job.helper_sent) return;
        if (want != .cancelled and !job.helper_ready.load(.acquire)) return;
        const sig: std.posix.SIG = switch (want) {
            .running => sudo.resume_signal,
            .paused => sudo.pause_signal,
            .cancelled => sudo.cancel_signal,
        };
        std.posix.kill(pid, sig) catch {};
        job.helper_sent = want;
    }

    /// Sends root jobs' helpers any pause or resume asked for before
    /// they were ready to hear it. The UI calls this on its progress
    /// beat while jobs run.
    pub fn tick(self: *Queue) void {
        self.lock();
        defer self.unlock();
        for (self.jobs.items) |j| {
            if (j.status == .running or j.status == .asking) syncHelper(j);
        }
    }

    /// The worker's side of a question: park it, wake the UI, wait.
    fn ask(self: *Queue, job: *Job, q: Question) Answer {
        self.lock();
        defer self.unlock();
        if (job.control.isCancelled()) return .cancelFor(q);
        job.question = q;
        job.answer = null;
        job.status = .asking;
        if (self.waker) |w| w.wake();
        while (job.answer == null) self.cond.waitUncancelable(self.io, &self.mutex);
        const a = job.answer.?;
        job.question = null;
        job.answer = null;
        job.status = .running;
        return a;
    }

    /// The first job waiting on an answer, oldest first.
    pub fn asking(self: *Queue) ?*Job {
        self.lock();
        defer self.unlock();
        for (self.jobs.items) |j| if (j.status == .asking and j.answer == null) return j;
        return null;
    }

    /// A copy of `job`'s parked question, or null if it has none (it was
    /// answered or cancelled meanwhile). The strings stay valid until it
    /// is answered: the worker is parked on them.
    pub fn questionOf(self: *Queue, job: *Job) ?Question {
        self.lock();
        defer self.unlock();
        if (job.status != .asking or job.answer != null) return null;
        return job.question;
    }

    /// Hands `job`'s worker its answer. Ignored when it isn't asking any
    /// more (cancelled while the dialog was up).
    pub fn answer(self: *Queue, job: *Job, a: Answer) void {
        self.lock();
        defer self.unlock();
        if (job.status != .asking or job.answer != null) return;
        job.answer = a;
        self.cond.broadcast(self.io);
    }

    fn work(job: *Job) void {
        const self = job.queue;
        var result: fileops.Result = .{};
        var failure: ?[]u8 = null;
        if (job.as_root) {
            runRoot(job, &result, &failure);
        } else {
            const opts: ?trash_mod.Options = if (job.kind == .trash) .{
                .home_trash = job.home_trash,
                .deletion_date = job.deletion_date,
                .uid = job.uid,
            } else null;
            result = (fileops.Operation{
                .kind = job.kind,
                .sources = job.sources,
                .dest = job.dest,
                .trash = opts,
                .control = &job.control,
            }).run(self.io, self.alloc, job.hooks());
        }
        if (job.control.isCancelled()) result.cancelled = true;

        self.lock();
        job.result = result;
        job.failure = failure;
        job.status = .done;
        self.scheduleLocked();
        self.unlock();
        if (self.waker) |w| w.wake();
    }

    fn runRoot(job: *Job, result: *fileops.Result, failure: *?[]u8) void {
        const self = job.queue;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.alloc);
        args.append(self.alloc, @tagName(job.kind)) catch |err| {
            result.* = .{ .failed = 1, .first_error = err };
            return;
        };
        if (job.kind != .delete) args.append(self.alloc, job.dest) catch {};
        args.appendSlice(self.alloc, job.sources) catch |err| {
            result.* = .{ .failed = 1, .first_error = err };
            return;
        };
        const outcome = sudo.runWith(self.io, self.alloc, job.exe, args.items, job.hooks(), .{
            .meter = .{ .io = self.io, .control = &job.control, .ready = &job.helper_ready },
            .pid = &job.sudo_pid,
        }) catch |err| {
            result.* = .{ .failed = 1, .first_error = err };
            return;
        };
        switch (outcome) {
            .result => |r| result.* = r,
            .failed => |why| {
                // A cancel before the helper had its handlers in kills it
                // outright; that is still just a cancel.
                if (job.control.isCancelled()) {
                    self.alloc.free(why);
                    result.* = .{ .cancelled = true };
                } else failure.* = why;
            },
        }
    }

    /// Jobs that finished since the last call, for the UI to report and
    /// reread the panes after. Joins their threads. Old reported jobs
    /// beyond `keep_finished` are freed. Caller owns the slice (not the
    /// jobs).
    pub fn takeFinished(self: *Queue) ![]*Job {
        var out: std.ArrayList(*Job) = .empty;
        errdefer out.deinit(self.alloc);
        self.lock();
        defer self.unlock();
        for (self.jobs.items) |j| {
            if (j.status != .done or j.reported) continue;
            if (j.thread) |t| {
                t.join();
                j.thread = null;
            }
            j.reported = true;
            try out.append(self.alloc, j);
        }
        self.trimLocked();
        return out.toOwnedSlice(self.alloc);
    }

    fn trimLocked(self: *Queue) void {
        var finished: usize = 0;
        for (self.jobs.items) |j| {
            if (j.status == .done and j.reported) finished += 1;
        }
        var i: usize = 0;
        while (finished > keep_finished and i < self.jobs.items.len) {
            const j = self.jobs.items[i];
            if (j.status == .done and j.reported) {
                _ = self.jobs.orderedRemove(i);
                j.deinit(self.alloc);
                self.alloc.destroy(j);
                finished -= 1;
            } else i += 1;
        }
    }

    /// Drops every reported finished job from the list.
    pub fn clearFinished(self: *Queue) void {
        self.lock();
        defer self.unlock();
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            const j = self.jobs.items[i];
            if (j.status == .done and j.reported) {
                _ = self.jobs.orderedRemove(i);
                j.deinit(self.alloc);
                self.alloc.destroy(j);
            } else i += 1;
        }
    }

    pub const Counts = struct {
        queued: usize = 0,
        running: usize = 0,
        asking: usize = 0,
        finished: usize = 0,

        /// Jobs not yet done.
        pub fn unfinished(self: Counts) usize {
            return self.queued + self.running + self.asking;
        }
    };

    pub fn counts(self: *Queue) Counts {
        self.lock();
        defer self.unlock();
        var c: Counts = .{};
        for (self.jobs.items) |j| switch (j.status) {
            .queued => c.queued += 1,
            .running => c.running += 1,
            .asking => c.asking += 1,
            .done => c.finished += 1,
        };
        return c;
    }

    /// A snapshot of one job for drawing, taken under the lock.
    pub const View = struct {
        job: *Job,
        status: Status,
        paused: bool,
        failure: bool,
        result: fileops.Result,
    };

    /// Snapshots of every job, oldest first, into `buf`.
    pub fn views(self: *Queue, buf: []View) []View {
        self.lock();
        defer self.unlock();
        const n = @min(buf.len, self.jobs.items.len);
        for (self.jobs.items[0..n], buf[0..n]) |j, *v| v.* = .{
            .job = j,
            .status = j.status,
            .paused = j.isPaused(),
            .failure = j.failure != null,
            .result = j.result,
        };
        return buf[0..n];
    }

    pub fn len(self: *Queue) usize {
        self.lock();
        defer self.unlock();
        return self.jobs.items.len;
    }
};

/// "1.2 GiB"-style size, into `buf`.
pub fn formatBytes(buf: []u8, n: u64) []const u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    if (u == 0) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[u] }) catch "";
}
