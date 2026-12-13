// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The one Lua state glyphwire-shell keeps for a whole session.
//!
//! `shell/config.zig` runs `shell.conf.lua` for its declarative `alias` /
//! `prompt` data; this module owns the *persistent* interpreter that runs
//! it, so a `function` the conf defines -- or a file dropped in
//! `~/.config/glyphwire/scripts/` -- stays callable as a builtin for the
//! rest of the session. It is the extension point other language runtimes
//! will hang off later; the Lua surface it exposes is deliberately small.
//!
//! What a script sees:
//!
//!  - `sh.setenv(name, value)` / `sh.unsetenv(name)` -- change this
//!    shell's environment *and* every child it launches afterwards.
//!    `value` has `~`, `$NAME` and `${NAME}` expanded first, as in a
//!    shell rc file; `sh.setenv(name, value, { raw = true })` stores it
//!    as written, and `sh.expand(s)` applies the expansion on its own.
//!    `sh.getenv(name)` reads the live view (anything a script set this
//!    session included); `sh.cwd()` and `sh.realpath(path)` are the two
//!    path helpers Lua's stdlib doesn't provide.
//!  - `defcmd(name, fn)` -- register `fn` as a builtin. Stored in a table
//!    kept only in the Lua registry, never as a global, so a builtin
//!    named `string` can't clobber the stdlib.
//!  - `defcomplete(name, fn)` -- register Tab completion for the command
//!    `name` (bash's `complete -F`). `fn(ctx)` gets `ctx.words` (the
//!    command's words before the one being completed, `words[1]` the
//!    command name), `ctx.current` (the partial word) and `ctx.line`
//!    (the text before the caret), and returns a list whose entries are a
//!    string or `{ text, desc }` -- or nil to fall back to the next
//!    source (fish, then file names). Kept in a registry table like
//!    `defcmd`'s.
//!  - a file `<scripts_dir>/<name>.lua` is also a builtin `name`, looked
//!    up by filename and re-read on every call (so editing it takes
//!    effect immediately). `require` finds shared helpers under
//!    `<scripts_dir>/lib/`.
//!  - `arg` (0 = command name, 1.. = positional) and the same values as
//!    `...`; a numeric return is the exit status.
//!  - `print` and `io.write` go to the grid. `os.exit` is disabled (it
//!    would kill the shell) -- calling it raises a catchable error.
//!
//! Dispatch precedence (see `shell/main.zig`): core builtins > aliases >
//! script builtins > `$PATH`. A runaway script is stopped by Ctrl-C
//! (polled through `HostHooks.poll_interrupt` from an instruction-count
//! hook) or, failing that, a hard wall-clock ceiling.

const std = @import("std");
const ziglua = @import("ziglua");
const Lua = ziglua.Lua;
const config = @import("config.zig");
const wordsplit = @import("applib").wordsplit;

const script_ext = ".lua";

/// Instructions between interrupt-hook checks. Small enough that a tight
/// `while true do end` is caught well under a second, large enough that
/// the check is noise on a normal script.
const hook_instruction_count: i32 = 100_000;

/// The same ceiling for a `defcomplete` function, which runs while the
/// user waits on a Tab: past this the completion is abandoned rather than
/// freezing the prompt.
const completer_deadline_ms: i64 = 2_000;

/// Hard ceiling on one builtin's wall-clock run time, in milliseconds. A
/// script still executing bytecode past this is force-aborted with a
/// (catchable) Lua error, so the shell always gets its prompt back.
/// Ctrl-C is the graceful stop; this is the backstop when no key is
/// coming.
const hook_deadline_ms: i64 = 30_000;

/// The services a running script needs from the shell. All of these are
/// implemented in `shell/main.zig` against the live `Prompt`; the engine
/// only ever reaches them through this struct.
pub const HostHooks = struct {
    ctx: *anyopaque,
    /// Set a variable for this shell and every child spawned afterwards.
    setenv: *const fn (ctx: *anyopaque, name: []const u8, value: []const u8) void,
    /// Remove a variable from this shell and future children.
    unsetenv: *const fn (ctx: *anyopaque, name: []const u8) void,
    /// The shell's live value for `name` (script-set values included).
    /// The returned slice only has to stay valid until the next env
    /// mutation -- callers copy it into Lua immediately.
    getenv: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    /// Absolute working directory into `buf`; null on failure.
    cwd: *const fn (ctx: *anyopaque, buf: []u8) ?[]const u8,
    /// Change the shell's working directory to `path`; false if it
    /// doesn't open. Goes through the same path an interactive `cd` does,
    /// so the jump is recorded in the `zj` database too.
    chdir: *const fn (ctx: *anyopaque, path: [:0]const u8) bool,
    /// Canonical absolute form of `path` into `buf` (libc `realpath`);
    /// null if it doesn't resolve on disk. `buf` must be PATH_MAX.
    realpath: *const fn (ctx: *anyopaque, path: [:0]const u8, buf: []u8) ?[]const u8,
    /// Write script output onto the grid.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// Run `line` as a shell command line (pipes, redirects,
    /// `&&` / `||` / `;` -- the same parser the interactive prompt uses).
    /// `capture` true (`sh.run`): the collected stdout / stderr are
    /// appended to `out` / `err` and nothing reaches the grid. `capture`
    /// false (`sh.exec`): the streams mirror to the grid and `out` / `err`
    /// are left untouched. `stdin` (may be empty) feeds the first stage of
    /// the first pipeline. Returns the last pipeline's exit status (2 for
    /// a syntax error -- its message is in `err` when capturing, on the
    /// grid otherwise). `out` / `err` belong to the caller
    /// (`ScriptEngine.alloc`).
    run_line: *const fn (
        ctx: *anyopaque,
        line: []const u8,
        capture: bool,
        stdin: []const u8,
        out: *std.ArrayList(u8),
        err: *std.ArrayList(u8),
    ) u8,
    /// True once the user has pressed Ctrl-C since the builtin started --
    /// polled from the interrupt hook while a script runs.
    poll_interrupt: *const fn (ctx: *anyopaque) bool,
};

/// Set while any call into the persistent state is in flight, so the
/// C-ABI Lua callbacks (`sh.*`, `defcmd`, the interrupt hook) can reach
/// the engine. The shell is single-threaded and has exactly one engine,
/// so a module-level pointer is enough -- same pattern as
/// `config.g_active`.
var g_engine: ?*ScriptEngine = null;

pub const ScriptEngine = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    lua: *Lua,
    hooks: HostHooks,
    /// `<config_dir>/scripts`, owned. Empty when the shell has no config
    /// directory: then only `defcmd` builtins exist, no file lookup.
    scripts_dir: []const u8,
    /// Registry key for the `name -> function` table `defcmd` fills.
    cmds_ref: i32,
    /// Registry key for the `name -> function` table `defcomplete` fills.
    comps_ref: i32,
    /// `alias` / `prompt` declarations from the last `runConf`. Owned for
    /// the session; `shell/main.zig` reads it live on every prompt draw.
    cfg: config.ShellConfig,
    /// Owned diagnostic from the last `runConf` (a `shell.conf.lua` syntax or
    /// runtime error), or null. The caller shows it once.
    conf_err: ?[]const u8 = null,

    /// Interrupt-hook state for the builtin currently running. Only one
    /// runs at a time -- dispatch is synchronous.
    call_started: ?std.Io.Clock.Timestamp = null,
    interrupted: bool = false,
    /// The wall-clock ceiling for the call in flight: `hook_deadline_ms`
    /// for a builtin, `completer_deadline_ms` for a completer.
    call_deadline_ms: i64 = hook_deadline_ms,

    /// Builds the persistent state: opens the stdlib, installs the config
    /// bindings and the script surface (`sh`, `defcmd`, grid-routed
    /// `print`/`io.write`, disabled `os.exit`), and points `require` at
    /// `<config_dir>/scripts/lib/`. Heap-allocated so the module-level
    /// `g_engine` and the `hooks` closures have a stable address.
    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        hooks: HostHooks,
        config_dir: ?[]const u8,
    ) !*ScriptEngine {
        const self = try alloc.create(ScriptEngine);
        errdefer alloc.destroy(self);

        const lua = try Lua.init(alloc);
        errdefer lua.deinit();
        lua.openLibs();

        self.* = .{
            .alloc = alloc,
            .io = io,
            .lua = lua,
            .hooks = hooks,
            .scripts_dir = "",
            .cmds_ref = 0,
            .comps_ref = 0,
            .cfg = .{ .alloc = alloc, .prompt_arena = std.heap.ArenaAllocator.init(alloc) },
        };
        errdefer self.cfg.deinit();

        if (config_dir) |dir| {
            self.scripts_dir = try std.fs.path.join(alloc, &.{ dir, "scripts" });
            setupPackagePath(lua, self.scripts_dir);
        }

        // The command registry: an anonymous table reachable only through
        // the Lua registry, so nothing a script does to `_G` can shadow
        // or leak it.
        lua.newTable();
        self.cmds_ref = try lua.ref(ziglua.registry_index);
        lua.newTable();
        self.comps_ref = try lua.ref(ziglua.registry_index);

        config.installBindings(lua);

        installShTable(lua);
        lua.pushFunction(ziglua.wrap(luaDefcmd));
        lua.setGlobal("defcmd");
        lua.pushFunction(ziglua.wrap(luaDefcomplete));
        lua.setGlobal("defcomplete");

        lua.pushFunction(ziglua.wrap(luaPrint));
        lua.setGlobal("print");
        overrideTableFn(lua, "os", "exit", ziglua.wrap(luaBlockedExit));
        overrideTableFn(lua, "io", "write", ziglua.wrap(luaIoWrite));

        g_engine = self;
        return self;
    }

    pub fn deinit(self: *ScriptEngine) void {
        if (g_engine == self) g_engine = null;
        self.lua.deinit(); // frees the registry table with everything else
        self.cfg.deinit();
        if (self.conf_err) |e| self.alloc.free(e);
        if (self.scripts_dir.len > 0) self.alloc.free(self.scripts_dir);
        self.alloc.destroy(self);
    }

    /// Runs `shell.conf.lua` in the persistent state. `alias` / `prompt`
    /// calls land in `self.cfg`; any `function` it defines and any
    /// `defcmd` it calls stay live as builtins. A syntax or runtime error
    /// is captured in `self.conf_err` (whatever ran before the failing
    /// line still took effect), never returned -- only an allocation
    /// failure is.
    ///
    /// Calling this a second time (the shell's `reload` builtin) *merges*
    /// into whatever `self.cfg` already holds. To reload rather than
    /// accumulate, `cfg.reset()` first -- and drop the borrows into the
    /// old arena before you do, as that function's doc comment spells out.
    pub fn runConf(self: *ScriptEngine, source: [:0]const u8) std.mem.Allocator.Error!void {
        if (self.conf_err) |e| {
            self.alloc.free(e);
            self.conf_err = null;
        }

        const prev = config.beginCollecting(&self.cfg);
        defer config.endCollecting(prev);

        self.lua.doString(source) catch {
            const msg = self.lua.toString(-1) catch "shell.conf.lua: unknown Lua error";
            self.conf_err = try self.alloc.dupe(u8, msg);
        };
        self.lua.setTop(0);
        self.cfg.applyDefaultLook();
    }

    /// Runs the bundled `defaults.lua` (`config.defaults_source`) into
    /// `self.cfg`, then sets its prompt look aside for `runConf` to fall
    /// back on. Call before `runConf`, and again after every
    /// `cfg.reset()`. A failure here is a bug in the bundled file, so it
    /// is logged rather than shown at the prompt.
    pub fn runDefaults(self: *ScriptEngine) void {
        const prev = config.beginCollecting(&self.cfg);
        defer config.endCollecting(prev);

        self.lua.doString(config.defaults_source) catch {
            const msg = self.lua.toString(-1) catch "unknown Lua error";
            std.log.err("gw-shell defaults.lua: {s}", .{msg});
        };
        self.lua.setTop(0);
        self.cfg.stashDefaultLook();
    }

    /// Fills in `sh.user` / `sh.host` / `sh.remote` -- who and where this
    /// shell is. Fields rather than functions because none of them changes
    /// over a session, and because what `shell.conf.lua` wants them for is
    /// branching at load time:
    ///
    ///     if sh.remote then prompt{ left = "{remote_dest} {cwd}> " } end
    ///
    /// `sh.remote` is nil in a local shell rather than an empty string, so
    /// that reads as a plain truth test. Call once, before `runConf`.
    pub fn setIdentity(self: *ScriptEngine, user: []const u8, host: []const u8, remote: []const u8) void {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        _ = lua.getGlobal("sh") catch return;
        if (lua.isNil(-1)) return;

        _ = lua.pushString(user);
        lua.setField(-2, "user");
        _ = lua.pushString(host);
        lua.setField(-2, "host");
        if (remote.len == 0) {
            lua.pushNil();
        } else {
            _ = lua.pushString(remote);
        }
        lua.setField(-2, "remote");
    }

    /// Whether `name` names a script builtin -- a `defcmd` registration
    /// or a readable `<scripts_dir>/<name>.lua`. Cheap: an in-memory
    /// table lookup, then at most one `access()` before dispatch falls
    /// through to `$PATH`. A name with a path separator is never a
    /// builtin.
    pub fn hasCommand(self: *ScriptEngine, name: []const u8) bool {
        if (!validName(name)) return false;

        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        var name_buf: [160]u8 = undefined;
        const name_z = toZ(&name_buf, name) orelse return false;

        _ = lua.rawGetIndex(ziglua.registry_index, self.cmds_ref);
        if (lua.getField(-1, name_z) == .function) return true;

        if (self.scripts_dir.len == 0) return false;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&path_buf, "{s}/{s}{s}", .{ self.scripts_dir, name, script_ext }) catch return false;
        std.Io.Dir.cwd().access(self.io, full, .{}) catch return false;
        return true;
    }

    /// Appends every script-builtin name starting with `prefix` to `out`
    /// as owned dups the caller frees: the `defcmd` registrations, then
    /// the readable `<scripts_dir>/*.lua` basenames (the `lib/` subdir and
    /// non-`.lua` entries skipped). Order is unspecified and a name can
    /// appear twice (a `defcmd` that also has a file) -- shell/main.zig's
    /// Tab completion, the only caller, sorts and dedups. Errors only on
    /// allocation failure; a missing or unreadable scripts dir is just an
    /// empty file contribution.
    pub fn collectCommandNames(
        self: *ScriptEngine,
        alloc: std.mem.Allocator,
        prefix: []const u8,
        out: *std.ArrayList([]const u8),
    ) !void {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        // `defcmd` table keys. `lua.next` walks the table; the key sits at
        // -2 and the value at -1, so pop only the value each turn.
        _ = lua.rawGetIndex(ziglua.registry_index, self.cmds_ref);
        lua.pushNil();
        while (lua.next(-2)) {
            if (lua.typeOf(-2) == .string) {
                const key = lua.toString(-2) catch "";
                if (std.mem.startsWith(u8, key, prefix))
                    try out.append(alloc, try alloc.dupe(u8, key));
            }
            lua.pop(1);
        }

        // `<scripts_dir>/<name>.lua` files (not the `lib/` subdir).
        if (self.scripts_dir.len == 0) return;
        var dir = std.Io.Dir.cwd().openDir(self.io, self.scripts_dir, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (entry.kind == .directory) continue;
            if (!std.mem.endsWith(u8, entry.name, script_ext)) continue;
            const stem = entry.name[0 .. entry.name.len - script_ext.len];
            if (stem.len == 0 or !std.mem.startsWith(u8, stem, prefix)) continue;
            try out.append(alloc, try alloc.dupe(u8, stem));
        }
    }

    /// Runs the builtin `name` with `args`, returning its exit status
    /// (a numeric Lua return, clamped to 0..255; 0 otherwise). A Lua
    /// error is written to the grid as `name: message` and reported as
    /// status 1; the shell itself is never taken down. `hasCommand` is
    /// assumed to have said yes.
    pub fn runCommand(self: *ScriptEngine, name: []const u8, args: []const []const u8) u8 {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        // `arg` global: [0] = command name, [1..] = positional. Cleared
        // again on the way out so it can't leak into the next builtin.
        lua.newTable();
        _ = lua.pushString(name);
        lua.rawSetIndex(-2, 0);
        for (args, 0..) |a, i| {
            _ = lua.pushString(a);
            lua.rawSetIndex(-2, @intCast(i + 1));
        }
        lua.setGlobal("arg");
        defer {
            lua.pushNil();
            lua.setGlobal("arg");
        }

        if (!self.pushCallable(name)) return 127;

        // The same values as `...`, so `function(a, b)` and `local a =
        // ...` work alongside `arg`.
        for (args) |a| _ = lua.pushString(a);

        self.call_started = std.Io.Clock.Timestamp.now(self.io, .awake);
        self.call_deadline_ms = hook_deadline_ms;
        self.interrupted = false;
        lua.setHook(ziglua.wrap(interruptHook), .{ .count = true }, hook_instruction_count);
        defer lua.setHook(ziglua.wrap(interruptHook), .{}, 0);

        lua.protectedCall(.{ .args = @intCast(args.len), .results = 1 }) catch {
            self.writeErr(name, lua.toStringEx(-1));
            return 1;
        };

        if (lua.isNumber(-1)) {
            const n = lua.toNumber(-1) catch 0;
            return std.math.lossyCast(u8, @max(0, n));
        }
        return 0;
    }

    /// Whether `defcomplete` registered a completer for `name`.
    pub fn hasCompleter(self: *ScriptEngine, name: []const u8) bool {
        if (!validName(name)) return false;
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        var name_buf: [160]u8 = undefined;
        const name_z = toZ(&name_buf, name) orelse return false;
        _ = lua.rawGetIndex(ziglua.registry_index, self.comps_ref);
        return lua.getField(-1, name_z) == .function;
    }

    /// One candidate a `defcomplete` function returned. Both fields owned
    /// by the allocator handed to `runCompleter`.
    pub const Completion = struct { text: []const u8, desc: []const u8 };

    /// Calls the `defcomplete` function for `words[0]` and appends what it
    /// returned to `out`. False when there is no completer, it returned
    /// nil (or something that isn't a list), or it failed -- the error is
    /// written to the grid like a builtin's, and completion falls back to
    /// the next source either way.
    pub fn runCompleter(
        self: *ScriptEngine,
        alloc: std.mem.Allocator,
        words: []const []const u8,
        current: []const u8,
        line: []const u8,
        out: *std.ArrayList(Completion),
    ) std.mem.Allocator.Error!bool {
        if (words.len == 0 or !validName(words[0])) return false;
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        var name_buf: [160]u8 = undefined;
        const name_z = toZ(&name_buf, words[0]) orelse return false;
        _ = lua.rawGetIndex(ziglua.registry_index, self.comps_ref);
        if (lua.getField(-1, name_z) != .function) return false;

        lua.newTable();
        lua.newTable();
        for (words, 0..) |w, i| {
            _ = lua.pushString(w);
            lua.rawSetIndex(-2, @intCast(i + 1));
        }
        lua.setField(-2, "words");
        _ = lua.pushString(current);
        lua.setField(-2, "current");
        _ = lua.pushString(line);
        lua.setField(-2, "line");

        self.call_started = std.Io.Clock.Timestamp.now(self.io, .awake);
        self.call_deadline_ms = completer_deadline_ms;
        self.interrupted = false;
        lua.setHook(ziglua.wrap(interruptHook), .{ .count = true }, hook_instruction_count);
        defer lua.setHook(ziglua.wrap(interruptHook), .{}, 0);

        lua.protectedCall(.{ .args = 1, .results = 1 }) catch {
            self.writeErr(words[0], lua.toStringEx(-1));
            return false;
        };
        if (lua.typeOf(-1) != .table) return false;

        var i: i32 = 1;
        while (true) : (i += 1) {
            const t = lua.rawGetIndex(-1, i);
            defer lua.pop(1);
            switch (t) {
                .nil => break,
                .string => {
                    const text = lua.toString(-1) catch continue;
                    try appendCompletion(alloc, out, text, "");
                },
                .table => {
                    // `{ text, desc }` or `{ text = ..., desc = ... }`.
                    const text = tableString(lua, 1, "text") orelse continue;
                    const desc = tableString(lua, 2, "desc") orelse "";
                    try appendCompletion(alloc, out, text, desc);
                },
                else => {},
            }
        }
        return true;
    }

    /// Pushes the function to run for `name`: a `defcmd` registration if
    /// there is one, otherwise the freshly compiled chunk of
    /// `<scripts_dir>/<name>.lua`. Returns false (nothing pushed, an
    /// error already written) when neither resolves.
    fn pushCallable(self: *ScriptEngine, name: []const u8) bool {
        const lua = self.lua;

        var name_buf: [160]u8 = undefined;
        const name_z = toZ(&name_buf, name) orelse return false;

        _ = lua.rawGetIndex(ziglua.registry_index, self.cmds_ref);
        if (lua.getField(-1, name_z) == .function) {
            lua.replace(-2); // drop the registry table, keep the function
            return true;
        }
        lua.pop(2); // the non-function field, then the registry table

        if (self.scripts_dir.len == 0) return false;

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}{s}", .{ self.scripts_dir, name, script_ext }, 0) catch return false;

        const src = std.Io.Dir.cwd().readFileAllocOptions(
            self.io,
            full,
            self.alloc,
            .limited(1 << 20),
            .of(u8),
            0,
        ) catch {
            self.writeErr(name, "could not read script");
            return false;
        };
        defer self.alloc.free(src);

        lua.loadString(src) catch {
            self.writeErr(name, lua.toStringEx(-1));
            lua.pop(1);
            return false;
        };
        return true; // the compiled chunk is on top
    }

    fn writeErr(self: *ScriptEngine, name: []const u8, msg: []const u8) void {
        var buf: [640]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s}: {s}\n", .{ name, msg }) catch "script error\n";
        self.hooks.write(self.hooks.ctx, line);
    }
};

// ─── name vetting / small helpers ─────────────────────────────────────

fn appendCompletion(alloc: std.mem.Allocator, out: *std.ArrayList(ScriptEngine.Completion), text: []const u8, desc: []const u8) !void {
    try out.ensureUnusedCapacity(alloc, 1);
    const text_owned = try alloc.dupe(u8, text);
    errdefer alloc.free(text_owned);
    out.appendAssumeCapacity(.{ .text = text_owned, .desc = try alloc.dupe(u8, desc) });
}

/// A string field of the table on top of the stack, by position `idx`
/// or else by `key`; null when neither is a string. The slice lives as
/// long as the table does.
fn tableString(lua: *Lua, idx: i32, key: [:0]const u8) ?[]const u8 {
    if (lua.rawGetIndex(-1, idx) == .string) {
        const s = lua.toString(-1) catch null;
        lua.pop(1);
        return s;
    }
    lua.pop(1);
    if (lua.getField(-1, key) == .string) {
        const s = lua.toString(-1) catch null;
        lua.pop(1);
        return s;
    }
    lua.pop(1);
    return null;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

/// Copies `s` into `buf` with a trailing NUL and returns it as a
/// sentinel slice, or null if it doesn't fit.
fn toZ(buf: []u8, s: []const u8) ?[:0]const u8 {
    if (s.len >= buf.len) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

// ─── Lua state setup ─────────────────────────────────────────────────

/// Prepends `<scripts_dir>/lib/?.lua` (and `/?/init.lua`) to
/// `package.path` so a script can `require` shared helpers. A best-effort
/// step: on any hiccup the stock path is left as-is.
fn setupPackagePath(lua: *Lua, scripts_dir: []const u8) void {
    _ = lua.getGlobal("package") catch return;
    if (lua.isNil(-1)) {
        lua.pop(1);
        return;
    }
    _ = lua.getField(-1, "path");
    const old = lua.toString(-1) catch "";

    var buf: [std.fs.max_path_bytes * 2 + 64]u8 = undefined;
    const combined = std.fmt.bufPrintSentinel(&buf, "{s}/lib/?.lua;{s}/lib/?/init.lua;{s}", .{
        scripts_dir, scripts_dir, old,
    }, 0) catch {
        lua.pop(2);
        return;
    };
    lua.pop(1); // the old path string

    _ = lua.pushStringZ(combined);
    lua.setField(-2, "path");
    lua.pop(1); // the package table
}

fn installShTable(lua: *Lua) void {
    lua.newTable();
    lua.pushFunction(ziglua.wrap(shSetenv));
    lua.setField(-2, "setenv");
    lua.pushFunction(ziglua.wrap(shUnsetenv));
    lua.setField(-2, "unsetenv");
    lua.pushFunction(ziglua.wrap(shGetenv));
    lua.setField(-2, "getenv");
    lua.pushFunction(ziglua.wrap(shExpand));
    lua.setField(-2, "expand");
    lua.pushFunction(ziglua.wrap(shAddPath));
    lua.setField(-2, "add_path");
    lua.pushFunction(ziglua.wrap(shCwd));
    lua.setField(-2, "cwd");
    lua.pushFunction(ziglua.wrap(shChdir));
    lua.setField(-2, "chdir");
    lua.pushFunction(ziglua.wrap(shRealpath));
    lua.setField(-2, "realpath");
    lua.pushFunction(ziglua.wrap(shRun));
    lua.setField(-2, "run");
    lua.pushFunction(ziglua.wrap(shExec));
    lua.setField(-2, "exec");
    lua.setGlobal("sh");
}

/// Replaces `table.field` with `f`, if `table` exists. Used to disable
/// `os.exit` and re-point `io.write` at the grid.
fn overrideTableFn(lua: *Lua, table: [:0]const u8, field: [:0]const u8, f: ziglua.CFn) void {
    _ = lua.getGlobal(table) catch return;
    if (lua.isNil(-1)) {
        lua.pop(1);
        return;
    }
    lua.pushFunction(f);
    lua.setField(-2, field);
    lua.pop(1);
}

// ─── C-ABI Lua callbacks ─────────────────────────────────────────────

/// `sh.setenv(name, value [, opts])`. `value` is expanded first (see
/// `expandValue`) unless `opts.raw` is true, so `sh.setenv("PATH",
/// "~/bin:$PATH")` does what the same line does in a shell rc file.
fn shSetenv(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const name = lua.checkString(1);
    const value = lua.checkString(2);
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null)
        lua.raiseErrorStr("sh.setenv: invalid variable name", .{});
    if (std.mem.indexOfScalar(u8, value, 0) != null)
        lua.raiseErrorStr("sh.setenv: value must not contain a NUL byte", .{});

    var raw = false;
    if (lua.typeOf(3) == .table) {
        _ = lua.getField(3, "raw");
        raw = lua.toBoolean(-1);
        lua.pop(1);
    }
    if (raw) {
        e.hooks.setenv(e.hooks.ctx, name, value);
        return 0;
    }

    // An expanded value can't pick up a NUL: nothing in the environment
    // holds one.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    expandValue(e.alloc, &out, value, e.hooks) catch return 0;
    e.hooks.setenv(e.hooks.ctx, name, out.items);
    return 0;
}

/// `sh.expand(s)` -- `s` with the same expansion `sh.setenv` applies,
/// for building a value by hand or passing a path to something else.
fn shExpand(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const s = lua.checkString(1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    expandValue(e.alloc, &out, s, e.hooks) catch {
        lua.pushNil();
        return 1;
    };
    _ = lua.pushString(out.items);
    return 1;
}

/// Expands an environment value the way a shell expands the right-hand
/// side of `NAME=value`, appending the result to `out`:
///
///   * `$NAME` and `${NAME}` become the live value from `hooks.getenv`;
///     an unset name is empty. A `$` that doesn't start one of those
///     shapes (`$`, `$5`, `${bad name}`) stays literal.
///   * a `~` at the start or right after a `:`, followed by `/`, `:` or
///     the end, becomes `$HOME` (bash does the same for assignments, so
///     `~/bin:~/go/bin:$PATH` works). `~user` is not supported, and with
///     no `HOME` the `~` stays.
///
/// There is no quoting or backslash escaping: the value is already a Lua
/// string, not a shell word. A value that needs a literal `$name` goes
/// through `sh.setenv`'s `{ raw = true }` instead.
fn expandValue(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: []const u8,
    hooks: HostHooks,
) std.mem.Allocator.Error!void {
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];

        if (c == '~' and (i == 0 or value[i - 1] == ':') and
            (i + 1 == value.len or value[i + 1] == '/' or value[i + 1] == ':'))
        {
            if (hooks.getenv(hooks.ctx, "HOME")) |home| {
                try out.appendSlice(alloc, home);
                i += 1;
                continue;
            }
        }

        if (c == '$' and i + 1 < value.len) {
            if (value[i + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, value, i + 2, '}')) |close| {
                    const name = value[i + 2 .. close];
                    if (name.len > 0 and wordsplit.nameEnd(name, 0) == name.len) {
                        if (hooks.getenv(hooks.ctx, name)) |v| try out.appendSlice(alloc, v);
                        i = close + 1;
                        continue;
                    }
                }
            } else {
                const name_end = wordsplit.nameEnd(value, i + 1);
                if (name_end > i + 1) {
                    if (hooks.getenv(hooks.ctx, value[i + 1 .. name_end])) |v| try out.appendSlice(alloc, v);
                    i = name_end;
                    continue;
                }
            }
        }

        try out.append(alloc, c);
        i += 1;
    }
}

/// `sh.add_path(dir [, opts])` -- adds `dir` to the end of `PATH`, or the
/// front with `opts.prepend`, unless it's already in there; `opts.var`
/// names another colon-separated list (`MANPATH`, `PKG_CONFIG_PATH`).
/// `dir` is expanded like `sh.setenv`'s value. A directory already in the
/// list is left where it is, so re-running the config (`reload`) never
/// piles up duplicates. It needn't exist: a config shared between
/// machines can name a directory only some of them have. Returns true if
/// the list changed.
fn shAddPath(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const dir_arg = lua.checkString(1);

    var name: []const u8 = "PATH";
    var prepend = false;
    if (lua.typeOf(2) == .table) {
        _ = lua.getField(2, "prepend");
        prepend = lua.toBoolean(-1);
        lua.pop(1);
        if (lua.getField(2, "var") == .string) name = lua.toString(-1) catch name;
        // The string stays alive in the options table after the pop.
        lua.pop(1);
    }
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null)
        lua.raiseErrorStr("sh.add_path: invalid variable name", .{});
    if (std.mem.indexOfScalar(u8, dir_arg, 0) != null)
        lua.raiseErrorStr("sh.add_path: directory must not contain a NUL byte", .{});
    if (dir_arg.len == 0 or std.mem.indexOfScalar(u8, dir_arg, ':') != null)
        lua.raiseErrorStr("sh.add_path: give one non-empty directory, without ':'", .{});

    var dir: std.ArrayList(u8) = .empty;
    defer dir.deinit(e.alloc);
    expandValue(e.alloc, &dir, dir_arg, e.hooks) catch return 0;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    const changed = addPathEntry(e.alloc, &out, e.hooks.getenv(e.hooks.ctx, name), dir.items, prepend) catch return 0;
    if (changed) e.hooks.setenv(e.hooks.ctx, name, out.items);
    lua.pushBoolean(changed);
    return 1;
}

/// Builds `current` with `dir` added at the front (`prepend`) or back into
/// `out`, and returns true; returns false (leaving `out` alone) when `dir`
/// is already one of `current`'s entries, or is empty or contains a `:`
/// (a variable in it expanded to one; it would turn into two entries). Entries compare with any trailing
/// `/` ignored, so `~/bin/` matches `~/bin`. An unset or empty `current`
/// becomes just `dir` rather than gaining an empty entry, which a shell
/// would read as the current directory.
fn addPathEntry(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    current: ?[]const u8,
    dir: []const u8,
    prepend: bool,
) std.mem.Allocator.Error!bool {
    if (dir.len == 0 or std.mem.indexOfScalar(u8, dir, ':') != null) return false;
    const list = current orelse "";
    const want = trimTrailingSlash(dir);
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |entry| {
        if (std.mem.eql(u8, trimTrailingSlash(entry), want)) return false;
    }

    if (list.len == 0) {
        try out.appendSlice(alloc, dir);
    } else if (prepend) {
        try out.appendSlice(alloc, dir);
        try out.append(alloc, ':');
        try out.appendSlice(alloc, list);
    } else {
        try out.appendSlice(alloc, list);
        try out.append(alloc, ':');
        try out.appendSlice(alloc, dir);
    }
    return true;
}

/// `p` without trailing slashes, except that `/` stays `/`.
fn trimTrailingSlash(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and p[end - 1] == '/') end -= 1;
    return p[0..end];
}

fn shUnsetenv(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const name = lua.checkString(1);
    if (!envNameOk(name)) return 0;
    e.hooks.unsetenv(e.hooks.ctx, name);
    return 0;
}

fn shGetenv(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const name = lua.checkString(1);
    if (envNameOk(name)) {
        if (e.hooks.getenv(e.hooks.ctx, name)) |v| {
            _ = lua.pushString(v);
            return 1;
        }
    }
    lua.pushNil();
    return 1;
}

/// A name safe to hand `std.process.Environ.Map` (it asserts these):
/// non-empty, no NUL.
fn envNameOk(name: []const u8) bool {
    return name.len > 0 and std.mem.indexOfScalar(u8, name, 0) == null;
}

fn shCwd(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (e.hooks.cwd(e.hooks.ctx, &buf)) |p| {
        _ = lua.pushString(p);
    } else {
        lua.pushNil();
    }
    return 1;
}

fn shRealpath(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const path = lua.checkString(1); // already NUL-terminated
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (e.hooks.realpath(e.hooks.ctx, path, &buf)) |p| {
        _ = lua.pushString(p);
    } else {
        lua.pushNil();
    }
    return 1;
}

/// `sh.chdir(path)` -- change the shell's working directory. Returns
/// true on success, false if `path` doesn't open (no Lua error, so a
/// script can branch on it).
fn shChdir(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const path = lua.checkString(1); // already NUL-terminated
    lua.pushBoolean(e.hooks.chdir(e.hooks.ctx, path));
    return 1;
}

/// `sh.run(line [, stdin])` -- run `line` as a shell command line and
/// return `{ code = <exit status>, ok = code == 0, out = <stdout>, err =
/// <stderr> }`. `line` goes through the same pipe / redirect / `&&` `||`
/// `;` parser as a typed prompt line, so `sh.run("ps aux | grep x")` and
/// `sh.run("make && ./run")` both work and read like shell. `stdin`, if
/// given, is fed to the first stage. A `2>&1` in `line` merges stderr
/// into `out` (that's just the redirect doing its job). A builtin stage
/// (`cd`, a `defcmd`) still writes to the grid, not into `out`.
fn shRun(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const line = lua.checkString(1);
    const stdin_s: []const u8 = if (lua.getTop() < 2 or lua.isNil(2)) "" else lua.checkString(2);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(e.alloc);

    const code = e.hooks.run_line(e.hooks.ctx, line, true, stdin_s, &out, &err);

    lua.newTable();
    lua.pushInteger(@intCast(code));
    lua.setField(-2, "code");
    lua.pushBoolean(code == 0);
    lua.setField(-2, "ok");
    _ = lua.pushString(out.items);
    lua.setField(-2, "out");
    _ = lua.pushString(err.items);
    lua.setField(-2, "err");
    return 1;
}

/// `sh.exec(line)` -- run `line` with its output streamed straight to the
/// grid (like a typed command), returning just the exit status. The
/// passthrough counterpart of `sh.run`.
fn shExec(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const line = lua.checkString(1);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(e.alloc);
    var err: std.ArrayList(u8) = .empty;
    defer err.deinit(e.alloc);

    const code = e.hooks.run_line(e.hooks.ctx, line, false, "", &out, &err);
    lua.pushInteger(@intCast(code));
    return 1;
}

fn luaDefcmd(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const name = lua.checkString(1);
    lua.checkType(2, .function);
    if (!validName(name) or std.mem.indexOfAny(u8, name, " \t") != null)
        lua.raiseErrorStr("defcmd: invalid command name", .{});

    _ = lua.rawGetIndex(ziglua.registry_index, e.cmds_ref);
    lua.pushValue(2);
    lua.setField(-2, name);
    lua.pop(1);
    return 0;
}

fn luaDefcomplete(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const name = lua.checkString(1);
    lua.checkType(2, .function);
    if (!validName(name) or std.mem.indexOfAny(u8, name, " \t") != null)
        lua.raiseErrorStr("defcomplete: invalid command name", .{});

    _ = lua.rawGetIndex(ziglua.registry_index, e.comps_ref);
    lua.pushValue(2);
    lua.setField(-2, name);
    lua.pop(1);
    return 0;
}

fn luaPrint(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const n = lua.getTop();
    var i: i32 = 1;
    while (i <= n) : (i += 1) {
        if (i > 1) e.hooks.write(e.hooks.ctx, "\t");
        e.hooks.write(e.hooks.ctx, lua.toStringEx(i));
        lua.pop(1); // luaL_tolstring pushed a copy
    }
    e.hooks.write(e.hooks.ctx, "\n");
    return 0;
}

fn luaIoWrite(lua: *Lua) i32 {
    const e = g_engine orelse return 0;
    const n = lua.getTop();
    var i: i32 = 1;
    while (i <= n) : (i += 1) {
        e.hooks.write(e.hooks.ctx, lua.toStringEx(i));
        lua.pop(1);
    }
    return 0;
}

fn luaBlockedExit(lua: *Lua) i32 {
    lua.raiseErrorStr("os.exit() is disabled inside glyphwire-shell scripts", .{});
    return 0;
}

/// Instruction-count hook: aborts the running builtin on Ctrl-C or once
/// it blows past the wall-clock ceiling. `raiseErrorStr` longjmps to the
/// `protectedCall` in `runCommand`, exactly how Lua's own CLI handles
/// SIGINT.
fn interruptHook(lua: *Lua, event: ziglua.Event, info: *ziglua.DebugInfo) void {
    _ = event;
    _ = info;
    const e = g_engine orelse return;

    if (e.interrupted or e.hooks.poll_interrupt(e.hooks.ctx)) {
        e.interrupted = true;
        lua.raiseErrorStr("interrupted", .{});
    }
    if (e.call_started) |started| {
        if (started.untilNow(e.io).raw.toMilliseconds() > e.call_deadline_ms)
            lua.raiseErrorStr("script exceeded its time limit", .{});
    }
}
