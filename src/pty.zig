// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Shared pty support: `Pty` allocates a pseudo-terminal, runs a command
//! with the slave as its controlling terminal, and exposes the master fd
//! for a read loop (master -> grid, `shell/main.zig`'s `ptyReaderThread`)
//! and keystroke injection (`key_encode.toPtyBytes` -> `Pty.writeAll`).
//! `ModeTracker` sniffs the master byte stream for the handful of DEC
//! private modes the input path has to honour (application cursor keys,
//! bracketed paste, mouse reporting) so the key/mouse encoder can match
//! what the child asked for -- no wire round trip.
//!
//! Was `shell/pty.zig`; moved here so more than glyphwire-shell can reach
//! it. The `Pty` half is Linux-only (libc `openpty`/`fork`/`execvp`/
//! `ioctl`/`waitpid` -- this reduced-`std.posix` Zig has none of them);
//! other platforms get a stub whose `spawn` returns `error.Unsupported`.
//! `ModeTracker` is pure and platform-independent.
//!
//! The point of the pty is not VT emulation -- `core.Layer` already
//! interprets SGR colour + simple cursor/erase (Phase A). It's that a
//! child on a real tty **line-buffers stdout** instead of block-buffering
//! it into a pipe (so output appears as it happens, not at exit),
//! `isatty()` is true (so `ls`/`grep`/`git` auto-colour and show
//! progress), stdin actually works, and Ctrl-C reaches the child as a
//! real SIGINT via the tty line discipline. Full-screen apps (`vim`,
//! `htop`, `less`'s alternate screen) still need more: the screen model
//! `core.Layer` interprets on top of this.

const std = @import("std");
const builtin = @import("builtin");
const key_encode = @import("key_encode.zig");
const c = std.c;

pub const SpawnError = error{ OpenptyFailed, PipeFailed, ForkFailed, CommandNotFound, Unsupported };

/// An opened pty not yet running anything: `Pty.openPair`, then
/// `Pty.spawnOnPair`. Split from `spawn` for a caller that has to know
/// the terminal's name before it builds the child's environment
/// (gw-shell's `GLYPHWIRE_TERMINAL_TTY`).
pub const Pair = struct {
    master: c.fd_t,
    slave: c.fd_t,
    /// The slave's device path, NUL-terminated: `/dev/pts/N`.
    name_buf: [128]u8 = @splat(0),

    pub fn name(self: *const Pair) [:0]const u8 {
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&self.name_buf)), 0);
    }

    /// Closes both ends, for a pair that never reaches `spawnOnPair`.
    pub fn close(self: *Pair) void {
        _ = c.close(self.master);
        _ = c.close(self.slave);
    }
};

/// The real pty on Linux; a stub returning `error.Unsupported` from
/// `spawn` everywhere else. Callers only ever name `Pty`.
pub const Pty = if (builtin.os.tag == .linux) PtyLinux else PtyStub;

const PtyStub = struct {
    master: c.fd_t = -1,
    pid: c.pid_t = -1,
    exit_code: u8 = 0,
    term_signal: u8 = 0,

    pub fn spawn(_: [*:null]const ?[*:0]const u8, _: u16, _: u16, _: ?[*:null]const ?[*:0]const u8) SpawnError!PtyStub {
        return error.Unsupported;
    }
    pub fn spawnIn(_: [*:null]const ?[*:0]const u8, _: u16, _: u16, _: ?[*:null]const ?[*:0]const u8, _: ?[*:0]const u8) SpawnError!PtyStub {
        return error.Unsupported;
    }
    pub fn openPair(_: u16, _: u16) SpawnError!Pair {
        return error.Unsupported;
    }
    pub fn spawnOnPair(_: *Pair, _: [*:null]const ?[*:0]const u8, _: ?[*:null]const ?[*:0]const u8, _: ?[*:0]const u8) SpawnError!PtyStub {
        return error.Unsupported;
    }
    pub fn resize(_: PtyStub, _: u16, _: u16) void {}
    pub fn writeAll(_: PtyStub, _: []const u8) void {}
    pub fn reaped(_: *PtyStub) bool {
        return true;
    }
    pub fn signalGroup(_: PtyStub, _: std.posix.SIG) void {}
    pub fn wait(_: *PtyStub) void {}
    pub fn deinit(_: PtyStub) void {}
};

// <asm-generic/ioctls.h>
const TIOCSCTTY: c_int = 0x540E;
const TIOCSWINSZ: c_int = 0x5414;

/// `struct winsize` from <termios.h>. Pixel fields stay 0 -- glyphwire is
/// a cell grid.
const Winsize = extern struct {
    row: u16,
    col: u16,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

// libutil, folded into libc on glibc >= 2.34 (no `-lutil` needed).
extern "c" fn openpty(
    amaster: *c_int,
    aslave: *c_int,
    name: ?[*]u8,
    termp: ?*const anyopaque,
    winp: ?*const Winsize,
) c_int;

// PATH-searching exec: `PATH` already has `<cwd>/zig-out/bin` prepended
// (shell startup) and libc's `execvp` reads it from the live environment.
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

// glibc extension: PATH-searching exec that also takes an explicit envp,
// for `spawn`'s `envp` argument (a pane that needs `GLYPHWIRE_PANE` set
// to something other than the parent's own environment). Building that
// envp is the caller's job, done *before*
// `fork` (see `buildEnvWith`): the child may only call async-signal-safe
// libc between `fork` and `exec`, and neither `setenv` nor an allocation
// is one of those.
extern "c" fn execvpe(
    file: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;

/// Builds a full envp array for `spawn`'s `envp` argument: every entry of
/// the *current* process's own environment (`c.environ`), with `extra`
/// (each already a `NAME=VALUE` string) laid over it. Allocates and
/// returns the array itself (free with `alloc` once `spawn` returns --
/// the entries alias `c.environ` and `extra`, not copies, so only the
/// outer array is ever freed here). Must be called before `fork` (walks
/// `c.environ` and allocates, neither of which `spawn`'s child may do
/// after it).
pub fn buildEnvWith(alloc: std.mem.Allocator, extra: []const [:0]const u8) ![:null]?[*:0]const u8 {
    return buildEnvWithout(alloc, &.{}, extra);
}

/// `buildEnvWith`, also leaving out every variable named in `drop`. How
/// a process filters what it hands its children without editing its own
/// environment: `unsetenv` shifts entries inside the very array Zig's
/// `std.Io` captured at startup, and its next spawn then reads a slot
/// that is suddenly null and panics.
pub fn buildEnvWithout(alloc: std.mem.Allocator, drop: []const []const u8, extra: []const [:0]const u8) ![:null]?[*:0]const u8 {
    var count: usize = 0;
    while (c.environ[count] != null) count += 1;
    const base: []const ?[*:0]const u8 = @ptrCast(c.environ[0..count]);
    return mergeEnv(alloc, base, drop, extra);
}

/// The variables a glyphwire session sets for the programs inside it:
/// they name a pane, a context, a layer and a result pipe of *that*
/// session. A host started from inside another one leaves them out of
/// everything it spawns; to its own children they would point at the
/// outer host.
pub const session_vars = [_][]const u8{
    "GLYPHWIRE_PANE",
    "GLYPHWIRE_CTX",
    "GLYPHWIRE_TOKEN",
    "GLYPHWIRE_TERMINAL_TTY",
    "GLYPHWIRE_LAYER",
    "GLYPHWIRE_RESULT_FD",
};

/// `base` with `extra` laid over it: an entry of `base` whose name an
/// `extra` entry also sets, or that `drop` names, is left out, then
/// every `extra` entry is
/// appended. Replacing rather than just appending matters because
/// `getenv` returns the *first* match: a glyphwire-host started from
/// inside another one's pane carries that pane's `GLYPHWIRE_PANE`, and
/// appending its own after it left every child it spawned attaching to
/// the outer host's pane number.
pub fn mergeEnv(alloc: std.mem.Allocator, base: []const ?[*:0]const u8, drop: []const []const u8, extra: []const [:0]const u8) ![:null]?[*:0]const u8 {
    // Counted first so the array is exactly as long as what goes in it:
    // callers free it with `alloc.free`, which needs the true length.
    var kept: usize = 0;
    for (base) |entry| {
        if (!leftOut(std.mem.span(entry.?), drop, extra)) kept += 1;
    }
    const out = try alloc.allocSentinel(?[*:0]const u8, kept + extra.len, null);
    var n: usize = 0;
    for (base) |entry| {
        if (leftOut(std.mem.span(entry.?), drop, extra)) continue;
        out[n] = entry;
        n += 1;
    }
    for (extra) |e| {
        out[n] = e.ptr;
        n += 1;
    }
    return out;
}

/// Whether `drop` names the variable `entry` sets, or an `extra` entry
/// sets it too.
fn leftOut(entry: []const u8, drop: []const []const u8, extra: []const [:0]const u8) bool {
    const name = entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse entry.len];
    for (drop) |d| {
        if (std.mem.eql(u8, d, name)) return true;
    }
    for (extra) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse e.len;
        if (std.mem.eql(u8, e[0..eq], name)) return true;
    }
    return false;
}

// A close-on-exec pipe carries the child's exec success/failure back to
// the parent: a successful `execvp` closes the write end (EOF for the
// parent's read), a failed one writes a byte first. Standard fork/exec
// idiom -- without it, `execvp` failing inside the child is invisible to
// the parent (it just sees a child that exited 127).
extern "c" fn pipe2(fds: *[2]c_int, flags: c_int) c_int;
const O_CLOEXEC: c_int = 0o2000000; // Linux

/// Turns a `waitpid` status word into a single number: the exit code for
/// a normal `exit()` (`WIFEXITED` -> `WEXITSTATUS`), or `128 + signal`
/// for a signalled death (`WIFSIGNALED` -> `WTERMSIG`), matching the
/// convention shells use for `$?`. The macros aren't in this reduced
/// `std.c`, so the bit math is inline: low 7 bits zero = exited (code in
/// bits 8..15); low 7 bits in `1..0x7e` = killed by that signal.
fn decodeWaitStatus(status: c_int) u8 {
    const s: u32 = @bitCast(status);
    const term_sig = s & 0x7f;
    if (term_sig == 0) return @intCast((s >> 8) & 0xff);
    if (term_sig != 0x7f) return @intCast(128 +| term_sig);
    return 0; // 0x7f = stopped; not expected with our waitpid flags
}

/// The signal that killed the child, or 0 for a normal exit -- the part
/// of the status `decodeWaitStatus` folds into `128 + signal`, which a
/// program calling `exit(134)` could also produce.
fn waitSignal(status: c_int) u8 {
    const s: u32 = @bitCast(status);
    const term_sig = s & 0x7f;
    if (term_sig == 0 or term_sig == 0x7f) return 0;
    return @intCast(term_sig);
}

const PtyLinux = struct {
    master: c.fd_t,
    pid: c.pid_t,
    /// The child's exit status once it's been reaped (by `reaped` or
    /// `wait`): the exit code for a normal exit, `128 + signal` for a
    /// signalled death, `0` before either has reaped it. `shell/main.zig`
    /// reads this for the prompt's `{exit}` token.
    exit_code: u8 = 0,
    /// The signal that killed the child, 0 if it exited normally (or
    /// hasn't been reaped). Lets gw-shell tell a crash from `exit(134)`.
    term_signal: u8 = 0,
    /// True once the child has actually been reaped, by whichever of
    /// `reaped`/`wait` got there first. Makes both idempotent: without
    /// it, a second reap attempt on an already-reaped pid (e.g. `gmux`'s
    /// `deinit` sweeping every pane with an unconditional `kill` after
    /// its reader thread already noticed that pane's child exit on its
    /// own) calls `waitpid` on a pid the kernel no longer knows about,
    /// which fails `ECHILD` forever -- `wait`'s blocking
    /// `while (waitpid(...) < 0) {}` loop then spins forever instead of
    /// ever returning.
    exited: bool = false,

    /// Allocates a pty, forks, and in the child: starts a new session,
    /// makes the slave its controlling terminal, wires the slave to
    /// stdin/stdout/stderr, and `execvp`s `argv`. The parent keeps the
    /// master fd and the child pid.
    ///
    /// `argv` is a NULL-terminated array of NUL-terminated C strings
    /// (`argv[0]` must be non-null). The child path between `fork` and
    /// `execvp`/`execvpe` calls only async-signal-safe libc functions --
    /// the usual fork/exec caveat for a process with other live threads
    /// (the `InputListener` runs one).
    ///
    /// `envp` null execs with the current process's own environment
    /// unchanged (`execvp`, same as before); non-null execs with exactly
    /// that environment instead (`execvpe`) -- build it with
    /// `buildEnvWith` before calling `spawn`, never after (see its doc
    /// comment).
    pub fn spawn(
        argv: [*:null]const ?[*:0]const u8,
        cols: u16,
        rows: u16,
        envp: ?[*:null]const ?[*:0]const u8,
    ) SpawnError!PtyLinux {
        return spawnIn(argv, cols, rows, envp, null);
    }

    /// `spawn`, with the child starting in `cwd` (null: this process's
    /// own). A `cwd` the child can't enter is ignored rather than failing
    /// the spawn, the way a shell started from a deleted directory still
    /// starts.
    pub fn spawnIn(
        argv: [*:null]const ?[*:0]const u8,
        cols: u16,
        rows: u16,
        envp: ?[*:null]const ?[*:0]const u8,
        cwd: ?[*:0]const u8,
    ) SpawnError!PtyLinux {
        var pair = try openPair(cols, rows);
        return spawnOnPair(&pair, argv, envp, cwd);
    }

    /// Allocates a pty of `cols` x `rows`, for `spawnOnPair`.
    pub fn openPair(cols: u16, rows: u16) SpawnError!Pair {
        var pair: Pair = .{ .master = undefined, .slave = undefined };
        const ws = Winsize{ .row = rows, .col = cols };
        // `name_buf` is far past glibc's own ttyname limit; openpty
        // writes the slave's path into it with no length to go by.
        if (openpty(&pair.master, &pair.slave, &pair.name_buf, null, &ws) != 0) return error.OpenptyFailed;
        return pair;
    }

    /// `spawnIn`'s fork and exec on a pair `openPair` made. The pair's
    /// fds pass to the result (master) or are closed (slave), on failure
    /// too, so the caller never closes them after this.
    pub fn spawnOnPair(
        pair: *Pair,
        argv: [*:null]const ?[*:0]const u8,
        envp: ?[*:null]const ?[*:0]const u8,
        cwd: ?[*:0]const u8,
    ) SpawnError!PtyLinux {
        const master: c_int = pair.master;
        const slave: c_int = pair.slave;

        var efd: [2]c_int = undefined; // exec-status pipe: [read, write]
        if (pipe2(&efd, O_CLOEXEC) != 0) {
            _ = c.close(master);
            _ = c.close(slave);
            return error.PipeFailed;
        }

        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(master);
            _ = c.close(slave);
            _ = c.close(efd[0]);
            _ = c.close(efd[1]);
            return error.ForkFailed;
        }

        if (pid == 0) {
            // --- child --- (only async-signal-safe libc calls until exec)
            _ = c.close(efd[0]);
            _ = c.setsid();
            _ = c.ioctl(slave, TIOCSCTTY, @as(c_int, 0));
            _ = c.dup2(slave, 0);
            _ = c.dup2(slave, 1);
            _ = c.dup2(slave, 2);
            if (slave > 2) _ = c.close(slave);
            _ = c.close(master);
            if (cwd) |d| _ = c.chdir(d);
            if (envp) |e| {
                _ = execvpe(argv[0].?, argv, e);
            } else {
                _ = execvp(argv[0].?, argv);
            }
            // execvp/execvpe only return on failure: tell the parent, then exit.
            var fail = [1]u8{1};
            _ = c.write(efd[1], &fail, 1);
            c._exit(127);
        }

        // --- parent ---
        _ = c.close(slave);
        _ = c.close(efd[1]);
        // Blocks (briefly) until the child either execs -- O_CLOEXEC
        // closes its `efd[1]`, so this reads EOF (0) -- or fails to exec
        // and writes a byte first (1).
        var got = [1]u8{0};
        const n = c.read(efd[0], &got, 1);
        _ = c.close(efd[0]);
        if (n == 1) {
            var status: c_int = undefined;
            _ = c.waitpid(pid, &status, 0); // reap the 127 exit
            _ = c.close(master);
            return error.CommandNotFound;
        }

        return .{ .master = master, .pid = pid };
    }

    /// Tells the kernel line discipline the terminal's new size; the
    /// child gets a SIGWINCH. Best-effort.
    pub fn resize(self: PtyLinux, cols: u16, rows: u16) void {
        const ws = Winsize{ .row = rows, .col = cols };
        _ = c.ioctl(self.master, TIOCSWINSZ, &ws);
    }

    /// Writes every byte of `bytes` to the master (the child's stdin).
    /// Best-effort: a short/failed write once the child is gone is
    /// dropped -- there's nothing to recover.
    pub fn writeAll(self: PtyLinux, bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(self.master, bytes.ptr + off, bytes.len - off);
            if (n <= 0) return;
            off += @intCast(n);
        }
    }

    /// Non-blocking reap. True once the child has exited *and* been
    /// reaped (no zombie left); false while it's still running. On the
    /// reaping call it decodes the wait status into `exit_code`.
    pub fn reaped(self: *PtyLinux) bool {
        if (self.exited) return true;
        var status: c_int = undefined;
        if (c.waitpid(self.pid, &status, 1) != self.pid) return false; // WNOHANG
        self.exit_code = decodeWaitStatus(status);
        self.term_signal = waitSignal(status);
        self.exited = true;
        return true;
    }

    /// Sends `sig` to the child's process group (negative pid), so a
    /// whole pipeline started under the pty goes down together.
    pub fn signalGroup(self: PtyLinux, sig: std.posix.SIG) void {
        std.posix.kill(-self.pid, sig) catch {};
    }

    /// Blocks until the child is reaped -- the error-path counterpart of
    /// `reaped`, for when the caller can't spin. Decodes the wait status
    /// into `exit_code`, same as `reaped`.
    pub fn wait(self: *PtyLinux) void {
        if (self.exited) return;
        var status: c_int = undefined;
        while (c.waitpid(self.pid, &status, 0) < 0) {}
        self.exit_code = decodeWaitStatus(status);
        self.term_signal = waitSignal(status);
        self.exited = true;
    }

    /// Closes the master. Call after the child has been reaped.
    pub fn deinit(self: PtyLinux) void {
        _ = c.close(self.master);
    }
};

/// Turns a pty master byte stream, read in arbitrary chunks, into valid
/// UTF-8 for `write_text`, which rejects a whole message over one bad
/// byte. Two things make raw chunks invalid:
///
///  - A read that ends partway through a multi-byte character. A
///    full-screen redraw (nvim's box drawing and icon glyphs) easily
///    crosses a read boundary mid-character; those leading bytes are held
///    back and joined to the next chunk.
///  - Bytes that are not UTF-8 at all (a Latin-1 file `cat`'d to the
///    screen). Each becomes U+FFFD, as a terminal shows it, rather than
///    costing the chunk -- and the escape sequences in it -- its place on
///    the grid.
pub const Utf8Carry = struct {
    /// The leading bytes of a character the last chunk ended inside.
    tail: [3]u8 = undefined,
    tail_len: usize = 0,
    /// `tail` + the incoming chunk, joined. Scratch, kept for reuse.
    joined: std.ArrayList(u8) = .empty,

    const replacement = "\u{FFFD}";

    pub fn deinit(self: *Utf8Carry, alloc: std.mem.Allocator) void {
        self.joined.deinit(alloc);
    }

    /// Replaces `out`'s contents with the valid UTF-8 `chunk` completes,
    /// holding back an incomplete character at its end for the next call.
    pub fn feed(self: *Utf8Carry, alloc: std.mem.Allocator, chunk: []const u8, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        self.joined.clearRetainingCapacity();
        try self.joined.appendSlice(alloc, self.tail[0..self.tail_len]);
        try self.joined.appendSlice(alloc, chunk);
        self.tail_len = 0;

        const in = self.joined.items;
        var i: usize = 0;
        while (i < in.len) {
            const len: usize = std.unicode.utf8ByteSequenceLength(in[i]) catch {
                try out.appendSlice(alloc, replacement);
                i += 1;
                continue;
            };
            if (i + len > in.len) {
                // Runs off the end: hold it if what's there could still
                // become a character, otherwise the lead byte is bad.
                if (allContinuation(in[i + 1 ..])) {
                    @memcpy(self.tail[0 .. in.len - i], in[i..]);
                    self.tail_len = in.len - i;
                    return;
                }
                try out.appendSlice(alloc, replacement);
                i += 1;
                continue;
            }
            const seq = in[i..][0..len];
            if (std.unicode.utf8Decode(seq)) |_| {
                try out.appendSlice(alloc, seq);
                i += len;
            } else |_| {
                try out.appendSlice(alloc, replacement);
                i += 1;
            }
        }
    }

    /// The end of the stream: a character still held back never got its
    /// remaining bytes, so it is shown as U+FFFD. `out` is replaced, and
    /// left empty when nothing was held.
    pub fn finish(self: *Utf8Carry, alloc: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        out.clearRetainingCapacity();
        if (self.tail_len == 0) return;
        self.tail_len = 0;
        try out.appendSlice(alloc, replacement);
    }

    fn allContinuation(bytes: []const u8) bool {
        for (bytes) |b| {
            if (b & 0xC0 != 0x80) return false;
        }
        return true;
    }
};

/// Sniffs a pty master byte stream for the DEC private modes the input
/// path has to honour, so `shell/main.zig`'s foreground key loop can
/// encode keys and mouse events the way the running child asked for
/// without a wire round trip. Only `ESC [ ? <params> h` (set), `... l`
/// (reset) and the kitty keyboard protocol's `ESC [ <lead> <params> u`
/// are recognized; every other escape is skipped. The
/// small parser state persists across `feed` calls, so a sequence split
/// across two master reads is still caught.
///
/// The setters run on the reader thread and the getters on the
/// foreground loop, so each mode is an atomic bool -- a torn read just
/// means one keystroke encoded against the previous mode, self-correcting
/// on the next.
pub const ModeTracker = struct {
    /// DECCKM (`?1`): arrows and Home/End are sent as `ESC O x` (SS3)
    /// instead of `ESC [ x` while set.
    app_cursor: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Bracketed paste (`?2004`): pasted text is wrapped in
    /// `ESC [ 200 ~` ... `ESC [ 201 ~` while set.
    bracketed_paste: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// `?1000` -- report button press/release.
    mouse_button: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// `?1002` -- also report motion while a button is held.
    mouse_drag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// `?1003` -- report all pointer motion.
    mouse_any: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// `?1006` -- SGR-form reports (`ESC [ < b ; x ; y M|m`) instead of
    /// the legacy `ESC [ M` byte triples.
    mouse_sgr: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// `?1004` -- send `ESC [ I` / `ESC [ O` when the program gains or
    /// loses keyboard focus (nvim's `FocusGained` / autoread).
    focus_events: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The kitty keyboard flags in effect on whichever screen is active
    /// -- `kitty.flags(on_alt)`, republished after every change so the
    /// foreground loop reads one atomic instead of the stack.
    kitty_flags: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// Reader-thread-only state behind `kitty_flags`: the per-screen flag
    /// stacks and which screen is active (`?1049` / `?47` / `?1047`).
    kitty: key_encode.KittyKeyboard = .{},
    on_alt: bool = false,

    state: enum { ground, esc, csi } = .ground,
    /// Parameter/intermediate bytes of the CSI being parsed. 32 is plenty
    /// for `?1000;1002;1003;1006`; a longer run just stops matching.
    params: [32]u8 = undefined,
    params_len: usize = 0,

    pub fn feed(self: *ModeTracker, bytes: []const u8) void {
        for (bytes) |b| self.step(b);
    }

    fn step(self: *ModeTracker, b: u8) void {
        switch (self.state) {
            .ground => if (b == 0x1b) {
                self.state = .esc;
            },
            .esc => switch (b) {
                '[' => {
                    self.state = .csi;
                    self.params_len = 0;
                },
                0x1b => {}, // ESC ESC -- stay armed
                else => self.state = .ground, // short 2-byte escape
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    if (b == 'h' or b == 'l') self.applyPrivateMode(b == 'h');
                    if (b == 'u') self.applyKitty();
                    self.state = .ground;
                    self.params_len = 0;
                } else if (self.params_len < self.params.len) {
                    self.params[self.params_len] = b;
                    self.params_len += 1;
                }
            },
        }
    }

    /// `params` is `? n ; n ; ...` for a private-mode set/reset. Split on
    /// `;`, apply each recognized number; ignore anything not a private
    /// (`?`-led) sequence and any mode we don't model.
    fn applyPrivateMode(self: *ModeTracker, set: bool) void {
        const p = self.params[0..self.params_len];
        if (p.len == 0 or p[0] != '?') return;
        var it = std.mem.splitScalar(u8, p[1..], ';');
        while (it.next()) |tok| {
            const n = std.fmt.parseInt(u32, tok, 10) catch continue;
            switch (n) {
                1 => self.app_cursor.store(set, .monotonic),
                2004 => self.bracketed_paste.store(set, .monotonic),
                1000 => self.mouse_button.store(set, .monotonic),
                1002 => self.mouse_drag.store(set, .monotonic),
                1003 => self.mouse_any.store(set, .monotonic),
                1006 => self.mouse_sgr.store(set, .monotonic),
                1004 => self.focus_events.store(set, .monotonic),
                47, 1047, 1049 => {
                    if (set and !self.on_alt) self.kitty.enterAlt();
                    self.on_alt = set;
                    self.kitty_flags.store(self.kitty.flags(self.on_alt), .monotonic);
                },
                else => {},
            }
        }
    }

    /// `CSI > f u` / `CSI < n u` / `CSI = f ; m u` -- the kitty keyboard
    /// protocol's flag stack (see `key_encode.KittyKeyboard`). A bare
    /// `CSI u` (ANSI.SYS restore cursor) has no lead byte and is ignored.
    fn applyKitty(self: *ModeTracker) void {
        const p = self.params[0..self.params_len];
        if (p.len == 0) return;
        if (!self.kitty.apply(p[0], p[1..], self.on_alt)) return;
        self.kitty_flags.store(self.kitty.flags(self.on_alt), .monotonic);
    }

    pub fn appCursor(self: *const ModeTracker) bool {
        return self.app_cursor.load(.monotonic);
    }
    pub fn bracketedPaste(self: *const ModeTracker) bool {
        return self.bracketed_paste.load(.monotonic);
    }
    /// Any mouse-reporting mode is on -- button events should be encoded
    /// to the child.
    pub fn mouseReporting(self: *const ModeTracker) bool {
        return self.mouse_button.load(.monotonic) or
            self.mouse_drag.load(.monotonic) or
            self.mouse_any.load(.monotonic);
    }
    /// Motion events should be encoded: `?1002` (only meaningful with a
    /// button down -- the caller checks that) or `?1003`.
    pub fn wantsMotion(self: *const ModeTracker) bool {
        return self.mouse_drag.load(.monotonic) or self.mouse_any.load(.monotonic);
    }
    /// Report motion regardless of button state (`?1003`).
    pub fn wantsAnyMotion(self: *const ModeTracker) bool {
        return self.mouse_any.load(.monotonic);
    }
    pub fn sgrMouse(self: *const ModeTracker) bool {
        return self.mouse_sgr.load(.monotonic);
    }
    pub fn focusEvents(self: *const ModeTracker) bool {
        return self.focus_events.load(.monotonic);
    }
    /// How keys should be encoded for the child right now.
    pub fn encodeOpts(self: *const ModeTracker) key_encode.EncodeOpts {
        return .{
            .cursor_mode = if (self.app_cursor.load(.monotonic)) .application else .normal,
            .kitty_flags = self.kitty_flags.load(.monotonic),
        };
    }
};

/// The runs of `text` between its ESC bytes, in order, some of them
/// empty: what a paste is written to a program's pty as, so that no ESC
/// in it ever reaches the program (review S9).
///
/// The clipboard is not the user's own typing. Any program can set it
/// (OSC 52 in output that was only `cat`ed, a remote box), and with
/// bracketed paste on, an `ESC [ 201 ~` inside the text would end the
/// paste early and send the rest as keystrokes: in a shell, a command
/// that runs. Dropping only the two guards would still let other
/// sequences through (a key the program reads as Escape then a command),
/// and a real paste has no use for a raw ESC, so all of them go, as in
/// kitty and foot.
pub fn pasteParts(text: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, text, 0x1b);
}
