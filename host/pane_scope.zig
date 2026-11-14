// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Pane scopes: every program the host starts in a pane (the root
//! gw-shell, `spawn_in_pane` children, the switcher's new shells) runs in
//! a systemd user scope of its own, so whatever it starts is accounted,
//! and OOM-killed, there rather than in the host's own unit.
//!
//! Why: launched from a desktop, the host is itself a unit
//! (`app-<id>@<uuid>.service`) and everything a pane runs is a
//! descendant, so it lands in the same cgroup. With the default
//! `OOMPolicy=stop`, the kernel OOM-killing one rustc of a `cargo build`
//! made systemd stop the whole unit, window included, although the host
//! itself held about 180 MB of the 11 GB. In a scope with
//! `OOMPolicy=continue` only the process the kernel picked dies.
//!
//! **How.** `systemd-run --user --scope ... -- argv` registers the scope,
//! moves itself into it and execs `argv`, so nothing extra stays running
//! and the pid the PTY spawn returns is still the program's. Talking
//! D-Bus directly (`StartTransientUnit`) would save the `systemd-run`
//! exec per spawn; the wrapper keeps a bus client out of the host until
//! that cost matters.
//!
//! **Lifetime.** A scope is outside the host's unit, so its processes no
//! longer go when the window does: something disowned or `setsid`'d in a
//! pane would outlive it. The host stops every scope it made on exit
//! instead (`stop`, driven by `host/closing.zig`), and each scope gets
//! `TimeoutStopSec=stop_timeout` so a process ignoring SIGTERM can't hold
//! the exit for systemd's default 90 s.
//!
//! **When.** Only where it can work (`Scopes.detect`): Linux, the host
//! inside a systemd user manager's cgroup tree, and `systemd-run` on PATH
//! new enough to set `OOMPolicy` on a scope (`min_systemd_version`).
//! Anywhere else, or with `pane_scopes = false` in `host.conf.lua`,
//! programs start exactly as before.

const std = @import("std");
const builtin = @import("builtin");

/// How long a scope's processes get between SIGTERM and SIGKILL when the
/// host stops it on exit.
pub const stop_timeout = "5s";

/// `OOMPolicy=` on scope units arrived in systemd 253; an older
/// `systemd-run` would refuse the property and the program would never
/// start.
pub const min_systemd_version: u32 = 253;

/// Where every scope goes. The user manager's own default for
/// applications, so a scope shows up next to the desktop's other apps.
pub const slice = "app.slice";

const cgroup_root = "/sys/fs/cgroup";

/// The cgroup v2 path of the user manager the host runs under
/// (`/user.slice/user-1000.slice/user@1000.service`), read from the text
/// of `/proc/self/cgroup`. Null when the host isn't below one: started
/// from a TTY login, a container, or a cgroup v1 system, where there is
/// no user manager to ask for a scope.
pub fn userManagerPrefix(cgroup_file: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, cgroup_file, '\n');
    while (lines.next()) |line| {
        // The unified (v2) hierarchy's line; v1 controller lines are
        // `N:name:/path` with a non-empty name.
        if (!std.mem.startsWith(u8, line, "0::")) continue;
        const path = line["0::".len..];
        const at = std.mem.indexOf(u8, path, "/user@") orelse return null;
        const svc = std.mem.indexOf(u8, path[at..], ".service") orelse return null;
        const end = at + svc + ".service".len;
        if (end < path.len and path[end] != '/') return null;
        return path[0..end];
    }
    return null;
}

/// The major version from `systemd-run --version`'s first line
/// (`systemd 262 (262.1-1-arch)`).
pub fn parseSystemdVersion(text: []const u8) ?u32 {
    const prefix = "systemd ";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const rest = text[prefix.len..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

/// The unit name for the `n`th scope of the host with pid `host_pid`.
/// The pid keeps two windows' scopes apart; `n` keeps one window's.
pub fn unitName(buf: []u8, host_pid: i32, n: u32) ![]const u8 {
    return std.fmt.bufPrint(buf, "app-glyphwire-{d}-{d}.scope", .{ host_pid, n });
}

/// The deaths that keep a pane open with a message (`deathMessage`)
/// rather than closing it: any signal but the three that mean someone
/// asked the program to go. SIGHUP is the host's own hang-up and a
/// closing terminal's, SIGINT a Ctrl+C typed into a plain program, and
/// SIGTERM `kill` or a stopping session. Anything else, SIGKILL from the
/// OOM killer above all, the user never asked for, and a pane that just
/// vanished would leave them guessing.
pub fn unexpectedSignal(sig: u8) bool {
    if (sig == 0) return false;
    const deliberate = [_]std.posix.SIG{ .HUP, .INT, .TERM };
    for (deliberate) |d| {
        if (sig == @intFromEnum(d)) return false;
    }
    return true;
}

/// What a pane held open by `unexpectedSignal` shows, written onto its
/// screen below whatever the program left there.
pub fn deathMessage(buf: []u8, sig: u8) []const u8 {
    const name = signalName(sig);
    const why: []const u8 = if (sig == @intFromEnum(std.posix.SIG.KILL))
        ", most likely by the out-of-memory killer"
    else
        "";
    return std.fmt.bufPrint(buf, "\r\n\r\n[glyphwire] The program in this pane was killed by {s}{s}.\r\n[glyphwire] Press Enter to close it.\r\n", .{ name, why }) catch
        "\r\n\r\n[glyphwire] The program in this pane was killed. Press Enter to close it.\r\n";
}

fn signalName(sig: u8) []const u8 {
    return switch (sig) {
        @intFromEnum(std.posix.SIG.KILL) => "SIGKILL",
        @intFromEnum(std.posix.SIG.SEGV) => "SIGSEGV",
        @intFromEnum(std.posix.SIG.ABRT) => "SIGABRT",
        @intFromEnum(std.posix.SIG.BUS) => "SIGBUS",
        @intFromEnum(std.posix.SIG.ILL) => "SIGILL",
        @intFromEnum(std.posix.SIG.FPE) => "SIGFPE",
        @intFromEnum(std.posix.SIG.QUIT) => "SIGQUIT",
        @intFromEnum(std.posix.SIG.PIPE) => "SIGPIPE",
        else => "a signal",
    };
}

/// A program's argv with the `systemd-run` prefix in front of it. The
/// strings it made itself are `owned`; the rest borrow from the argv it
/// was built from.
pub const Wrapped = struct {
    argv: []const []const u8,
    owned: [2][]u8,

    pub fn deinit(self: Wrapped, alloc: std.mem.Allocator) void {
        alloc.free(self.argv);
        for (self.owned) |s| alloc.free(s);
    }
};

/// `argv` run in a new scope named `unit`, through `systemd_run`.
pub fn wrapArgv(
    alloc: std.mem.Allocator,
    systemd_run: []const u8,
    unit: []const u8,
    argv: []const []const u8,
) !Wrapped {
    const unit_arg = try std.fmt.allocPrint(alloc, "--unit={s}", .{unit});
    errdefer alloc.free(unit_arg);
    // `systemctl --user status` lists the scope by this.
    const prog = if (argv.len > 0) std.fs.path.basename(argv[0]) else "";
    const desc_arg = try std.fmt.allocPrint(alloc, "--description=glyphwire pane: {s}", .{prog});
    errdefer alloc.free(desc_arg);

    const prefix = [_][]const u8{
        systemd_run,
        "--user",
        "--scope",
        // Its "Running as unit" line would land on the pane's PTY.
        "--quiet",
        // Gone as soon as it is empty, failed or not: nothing for anyone
        // to `reset-failed`.
        "--collect",
        "--slice=" ++ slice,
        unit_arg,
        desc_arg,
        "-p",
        "OOMPolicy=continue",
        "-p",
        "TimeoutStopSec=" ++ stop_timeout,
        "--",
    };
    const out = try alloc.alloc([]const u8, prefix.len + argv.len);
    @memcpy(out[0..prefix.len], &prefix);
    @memcpy(out[prefix.len..], argv);
    return .{ .argv = out, .owned = .{ unit_arg, desc_arg } };
}

/// The command that stops `units` and waits for them to be gone.
pub fn stopArgv(alloc: std.mem.Allocator, systemctl: []const u8, units: []const []const u8) ![]const []const u8 {
    const prefix = [_][]const u8{ systemctl, "--user", "stop", "--" };
    const out = try alloc.alloc([]const u8, prefix.len + units.len);
    @memcpy(out[0..prefix.len], &prefix);
    @memcpy(out[prefix.len..], units);
    return out;
}

/// The first `name` on `path_env` (a `PATH` value) that exists, as an
/// allocated path. A `name` with a slash in it is checked as given.
pub fn findInPath(alloc: std.mem.Allocator, io: std.Io, path_env: []const u8, name: []const u8) ?[]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        std.Io.Dir.cwd().access(io, name, .{}) catch return null;
        return alloc.dupe(u8, name) catch null;
    }
    var dirs = std.mem.splitScalar(u8, path_env, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fs.path.join(alloc, &.{ dir, name }) catch return null;
        std.Io.Dir.cwd().access(io, candidate, .{}) catch {
            alloc.free(candidate);
            continue;
        };
        return candidate;
    }
    return null;
}

/// The scopes one host has made, and how to make more.
pub const Scopes = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// Passed to every child explicitly (see `system_font.resolve` for why
    /// a default spawn's environment can't be trusted once SDL is up).
    /// Borrowed for the process lifetime.
    environ: *const std.process.Environ.Map,
    systemd_run: []u8,
    systemctl: []u8,
    /// `/sys/fs/cgroup/<user manager>/app.slice`: a scope is live while
    /// its directory is here.
    slice_dir: []u8,
    host_pid: i32,

    /// Guards `next` and `units`: spawns come from the main loop (the
    /// switcher's new shell) and from connection threads
    /// (`spawn_in_pane`).
    mutex: std.Io.Mutex = .init,
    next: u32 = 0,
    /// Every unit `wrap` named, live or long gone. One short string per
    /// spawn; `liveUnits` sorts out which still exist.
    units: std.ArrayList([]u8) = .empty,

    /// A `Scopes` when this host can make them (see the module doc's
    /// When), else null. Logs why not, once, at info level: a desktop
    /// without systemd is not a problem to warn about.
    pub fn detect(alloc: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) ?*Scopes {
        if (builtin.os.tag != .linux) return null;

        var cgroup_buf: [4096]u8 = undefined;
        const cgroup_file = readProcFile("/proc/self/cgroup", &cgroup_buf) orelse return null;
        const prefix = userManagerPrefix(cgroup_file) orelse {
            std.log.info("glyphwire-host: not under a systemd user manager; panes run without scopes", .{});
            return null;
        };

        const path_env = environ.get("PATH") orelse return null;
        const systemd_run = findInPath(alloc, io, path_env, "systemd-run") orelse {
            std.log.info("glyphwire-host: no systemd-run on PATH; panes run without scopes", .{});
            return null;
        };
        errdefer alloc.free(systemd_run);
        const systemctl = findInPath(alloc, io, path_env, "systemctl") orelse {
            alloc.free(systemd_run);
            return null;
        };
        errdefer alloc.free(systemctl);

        const version = blk: {
            const res = std.process.run(alloc, io, .{
                .argv = &.{ systemd_run, "--version" },
                .environ_map = environ,
                .stdout_limit = .limited(16 * 1024),
                .stderr_limit = .limited(16 * 1024),
            }) catch break :blk null;
            defer alloc.free(res.stdout);
            defer alloc.free(res.stderr);
            break :blk parseSystemdVersion(res.stdout);
        };
        if (version == null or version.? < min_systemd_version) {
            std.log.info("glyphwire-host: systemd older than {d}; panes run without scopes", .{min_systemd_version});
            alloc.free(systemd_run);
            alloc.free(systemctl);
            return null;
        }

        const slice_dir = std.mem.concat(alloc, u8, &.{ cgroup_root, prefix, "/", slice }) catch {
            alloc.free(systemd_run);
            alloc.free(systemctl);
            return null;
        };
        const self = alloc.create(Scopes) catch {
            alloc.free(slice_dir);
            alloc.free(systemd_run);
            alloc.free(systemctl);
            return null;
        };
        self.* = .{
            .alloc = alloc,
            .io = io,
            .environ = environ,
            .systemd_run = systemd_run,
            .systemctl = systemctl,
            .slice_dir = slice_dir,
            .host_pid = std.c.getpid(),
        };
        return self;
    }

    pub fn deinit(self: *Scopes) void {
        for (self.units.items) |u| self.alloc.free(u);
        self.units.deinit(self.alloc);
        self.alloc.free(self.systemd_run);
        self.alloc.free(self.systemctl);
        self.alloc.free(self.slice_dir);
        self.alloc.destroy(self);
    }

    /// `argv` wrapped to run in a scope of its own, which is recorded for
    /// `liveUnits`. `argv[0]` must already be resolvable (`resolvable`):
    /// past the wrapper, a missing program is `systemd-run`'s error
    /// message on the pane rather than the spawn's `CommandNotFound`.
    pub fn wrap(self: *Scopes, alloc: std.mem.Allocator, argv: []const []const u8) !Wrapped {
        var name_buf: [64]u8 = undefined;
        const unit = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const name = try unitName(&name_buf, self.host_pid, self.next);
            self.next += 1;
            const owned = try self.alloc.dupe(u8, name);
            errdefer self.alloc.free(owned);
            try self.units.append(self.alloc, owned);
            break :blk name;
        };
        return wrapArgv(alloc, self.systemd_run, unit, argv);
    }

    /// Whether `name` would start: a path that exists, or a bare name
    /// found on the host's PATH, which every pane's environment carries.
    pub fn resolvable(self: *Scopes, name: []const u8) bool {
        const path_env = self.environ.get("PATH") orelse "";
        const found = findInPath(self.alloc, self.io, path_env, name) orelse return false;
        self.alloc.free(found);
        return true;
    }

    /// The units `wrap` made whose scope still exists, as copies the
    /// caller frees with `freeUnits`. A scope's cgroup goes as soon as
    /// its last process does (`--collect`), so this is "has something
    /// still running".
    pub fn liveUnits(self: *Scopes, alloc: std.mem.Allocator) ![][]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |u| alloc.free(u);
            out.deinit(alloc);
        }
        for (self.units.items) |unit| {
            const dir = try std.fs.path.join(alloc, &.{ self.slice_dir, unit });
            defer alloc.free(dir);
            std.Io.Dir.cwd().access(self.io, dir, .{}) catch continue;
            const copy = try alloc.dupe(u8, unit);
            errdefer alloc.free(copy);
            try out.append(alloc, copy);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Stops `units` and blocks until systemd reports them gone: SIGTERM
    /// to everything in them, SIGKILL after `stop_timeout`. Best-effort;
    /// a unit that went on its own in the meantime only makes
    /// `systemctl` complain.
    pub fn stop(self: *Scopes, units: []const []const u8) void {
        if (units.len == 0) return;
        const argv = stopArgv(self.alloc, self.systemctl, units) catch return;
        defer self.alloc.free(argv);
        const res = std.process.run(self.alloc, self.io, .{
            .argv = argv,
            .environ_map = self.environ,
            .stdout_limit = .limited(64 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch |err| {
            std.log.warn("glyphwire-host: stopping pane scopes failed: {t}", .{err});
            return;
        };
        defer self.alloc.free(res.stdout);
        defer self.alloc.free(res.stderr);
        if (!res.term.success()) {
            std.log.warn("glyphwire-host: systemctl stop {f}: {s}", .{ res.term, std.mem.trimEnd(u8, res.stderr, "\n") });
        }
    }
};

/// Reads a `/proc` file into `buf` until EOF. Not `readFileAlloc`: a
/// `/proc` file's size is 0 to `stat`, and reading by size gets nothing.
fn readProcFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = std.c.read(fd, buf[len..].ptr, buf.len - len);
        if (n < 0) return null;
        if (n == 0) break;
        len += @intCast(n);
    }
    return buf[0..len];
}

pub fn freeUnits(alloc: std.mem.Allocator, units: []const []u8) void {
    for (units) |u| alloc.free(u);
    alloc.free(units);
}
