// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Loads glyphwire-shell's startup config, `~/.config/glyphwire/shell.conf.lua`,
//! which is a Lua script. Running it produces a `ShellConfig` -- the Lua
//! bindings (right now just `alias(name, value)`) append into that struct
//! rather than touching the live prompt, so `shell/main.zig` can apply the
//! parsed result in one place and the parsing itself is unit-testable
//! without a running shell. Mirrors how the engine parses a Lua config into a
//! Zig structure; new bindings add a field here and a collector in `load`.
//!
//! `load` spins up a throwaway Lua state for a one-shot parse (this is
//! what the unit tests drive). The live shell instead keeps one Lua state
//! for the whole session -- see `shell/script_engine.zig` -- and reuses
//! the `alias`/`prompt` collectors here through `installBindings` +
//! `beginCollecting`/`endCollecting`, so a `function` defined in
//! `shell.conf.lua` stays callable as a builtin afterwards.

const std = @import("std");
const ziglua = @import("ziglua");
const themeconf = @import("themeconf");
const luaconf = @import("luaconf");
const Lua = ziglua.Lua;
const openaction = @import("openaction.zig");
const jobstop = @import("jobstop.zig");
const keybind = @import("applib").keybind;

/// `shell.conf.lua` isn't a `config` table but a script of calls
/// (`alias(...)`, `prompt{...}`) run through the session-long
/// `script_engine`, so only `luaconf`'s file reading applies to it.
pub const conf: luaconf.Conf = .{ .prog = "gw-shell", .name = "shell.conf.lua" };

/// One `alias(name, value)` call collected from a shell.conf.lua run. Both
/// fields are owned by the enclosing `ShellConfig`.
pub const AliasDef = struct {
    name: []const u8,
    value: []const u8,
};

/// One `open_actions{ ["key"] = ... }` entry -- `openaction.Action`
/// verbatim (key = a mimetype "image/png" / group "image/*" / kind
/// keyword; `commands` = the ordered command templates, `{sel}` /
/// `{selections}` expanding to shell-quoted paths). A string value in the
/// conf becomes a one-element list; a table value is taken in order. Only
/// `commands[0]` runs today -- the list shape is kept for a future action
/// picker. All strings are owned by the enclosing `ShellConfig`
/// (`prompt_arena`).
pub const OpenActionDef = openaction.Action;

/// When a powerline segment is shown. `always` is the default; `err`
/// shows it only after a non-zero exit; `slow` only when the last
/// command ran at least `dur_min_ms`. A segment whose text renders empty
/// is dropped regardless.
pub const SegmentWhen = enum { always, err, slow };

/// One powerline segment from a `left_segments` / `right_segments` list.
/// `text` is itself a template (run through `shell/prompt_template.zig`,
/// so `{cwd}` / `{icon:...}` / `{time}` / `{env:VAR}` all work inside).
/// `fg`/`bg` are `#rgb` / `#rrggbb`. All strings owned by the enclosing
/// `ShellConfig`.
pub const PromptSegment = struct {
    text: []const u8,
    fg: ?[]const u8 = null,
    bg: ?[]const u8 = null,
    when: SegmentWhen = .always,
    /// Set when the segment's `when` value was a template expression (it
    /// contained a `{`) rather than one of the `always|error|slow`
    /// keywords -- `shell/main.zig` renders it against the command vars
    /// and shows the segment only when the result is truthy (non-empty,
    /// not `0`/`false`); a leading `!` negates. `when` stays `.always` in
    /// that case so the keyword filter is a pass-through.
    when_expr: ?[]const u8 = null,
};

/// One `commands = { name = ... }` entry from a `prompt{}` call. `run` is
/// a `/bin/sh -c` command line the shell runs *on demand* -- only when a
/// segment or a `when` clause actually references `{name}` -- and whose
/// trimmed stdout is interpolated for `{name}`. `when`, if set, is a
/// template expression (`{other_var}` tokens, optional leading `!`)
/// gating whether the command runs at all, so a `git` command can be
/// guarded by a cheap "am I in a repo" probe. `timeout_ms` overrides the
/// built-in per-command timeout. All strings owned by the enclosing
/// `ShellConfig` (`prompt_arena`).
pub const CommandVar = struct {
    name: []const u8,
    run: []const u8,
    when: ?[]const u8 = null,
    timeout_ms: ?u64 = null,
};

/// The prompt templating a `prompt{ ... }` call declared. Two forms:
///
///  - **Plain:** `left` / `right` are template strings (see
///    `shell/prompt_template.zig`); `exit` / `dur` are the sub-templates
///    `{exit}` / `{dur}` expand to.
///  - **Powerline:** `left_segments` / `right_segments` are lists of
///    `PromptSegment`, joined with `sep` (a Nerd Font separator glyph)
///    and optionally capped with `head` / `tail` / `right_head`. `lines`
///    makes the prompt multi-row (segments on the first row, input on the
///    last, prefixed with `input`).
///
/// A `null` field was never set across any `prompt` call and the prompt
/// keeps its built-in default for that piece. Every non-null string is
/// owned by the enclosing `ShellConfig`.
pub const PromptConfig = struct {
    left: ?[]const u8 = null,
    right: ?[]const u8 = null,
    exit: ?[]const u8 = null,
    dur: ?[]const u8 = null,
    /// Sub-template `{remote}` expands to, in a shell reached over `gwssh`
    /// / `glyphwire --ssh`. `null` -> `{remote}` renders nothing.
    remote: ?[]const u8 = null,
    /// Minimum last-command run time, in milliseconds, before `{dur}`
    /// (and a `when = "slow"` segment) renders anything. `null` -> the
    /// prompt's default (2000).
    dur_min_ms: ?u64 = null,

    left_segments: ?[]PromptSegment = null,
    right_segments: ?[]PromptSegment = null,
    /// On-demand command vars from `commands = { ... }`. `null` -> none
    /// declared. Looked up by `name` when a template hits an otherwise
    /// unknown `{name}` token (see `shell/main.zig`'s `resolveCmdVar`).
    command_vars: ?[]CommandVar = null,
    /// Separator glyph drawn between adjacent segments (fg = the left
    /// segment's bg, bg = the right segment's bg -- the powerline trick).
    sep: ?[]const u8 = null,
    /// Separator between right-side segments, if it should differ from
    /// `sep` (e.g. a left-pointing glyph). Falls back to `sep`.
    sep_right: ?[]const u8 = null,
    /// Cap glyph before the first left segment / after the last left
    /// segment / before the first right segment. Drawn in the adjacent
    /// segment's bg over the terminal background.
    head: ?[]const u8 = null,
    tail: ?[]const u8 = null,
    /// Left cap of the right-aligned chain (the edge facing the input).
    /// Unset, it falls back to `head`, mirroring `sep_right` -> `sep`.
    right_head: ?[]const u8 = null,
    /// Total prompt rows. `null`/1 -> single line. `>= 2` -> segments on
    /// the first row, the input line on the last row.
    lines: ?u8 = null,
    /// Prefix drawn on the input row (default `"> "`).
    input: ?[]const u8 = null,
    /// `strftime` format for `{time}` (default `"%H:%M"`).
    time_format: ?[]const u8 = null,
    /// Rows of context to keep between the browse cursor and the edge of
    /// the window while scrolling through scrollback with the arrow keys
    /// (a vim-style "scrolloff"). `null` -> the built-in default (8).
    /// Clamped at use to leave room for the cursor itself.
    scrolloff: ?u32 = null,
    /// Rows Ctrl+Up / Ctrl+Down jump per press while browsing scrollback
    /// (plain Up/Down still move one row). `null` -> the built-in default
    /// (5). Must be >= 1.
    scrollback_jump: ?u32 = null,
    /// Whether typing a printable character while browsing scrollback
    /// ends browse mode and inserts it on the live prompt (`true`, the
    /// default) or is ignored until Escape (`false`).
    scrollback_type_exits: ?bool = null,
    /// Max candidates the interactive Tab-completion picker shows at
    /// once before it scrolls (Up/Down/Tab to move, Enter to accept).
    /// `null` -> the built-in default (5). Must be >= 1.
    completion_max_items: ?u32 = null,
    /// Whether Tab asks fish (`fish -c 'complete -C ...'`) for a
    /// command's arguments -- subcommands, flags, branches -- when fish is
    /// installed and no `defcomplete` covers the command. `null` -> on.
    fish_completions: ?bool = null,
    /// Whether an idle prompt shows the newest history line extending
    /// what is typed as dim text after the caret (fish's autosuggestion).
    /// `null` -> on.
    autosuggest: ?bool = null,
};

/// `keys{ kill_job = ... }`: the chord, the default, or turned off.
pub const KillJobKey = union(enum) {
    default,
    off,
    chord: keybind.Chord,
};

/// What a `keys{ ... }` call declared: the shell's own keys, the ones it
/// acts on itself while a program holds the foreground. Merges key by
/// key across calls, last write winning.
pub const KeysConfig = struct {
    /// Stops the foreground job: SIGTERM, then SIGKILL (see
    /// `jobstop.zig`).
    kill_job: KillJobKey = .default,

    /// The kill-job chord to act on, or null when it is turned off.
    pub fn killJobChord(self: KeysConfig) ?keybind.Chord {
        return switch (self.kill_job) {
            .default => keybind.Chord.parse(jobstop.default_chord) catch unreachable,
            .off => null,
            .chord => |ch| ch,
        };
    }
};

/// What a `zj{ ... }` call declared -- config for the `zj` directory-jump
/// builtin (see `applib/zjump.zig`). Merges key by key across calls, last
/// write winning. `exclude_dirs` strings are owned by the enclosing
/// `ShellConfig` (`prompt_arena`) and are taken verbatim -- `shell/main.zig`
/// expands a leading `~` when it copies them.
pub const ZjConfig = struct {
    enabled: bool = true,
    exclude_dirs: []const []const u8 = &.{},
};

/// How a directory change should auto-run a listing command, from
/// `on{ chdir = { list = ... } }`:
///
///  - `off`      -- never list.
///  - `always`   -- list after every change (`cd`, `zj`, `sh.chdir`,
///                  activating a directory in gw-ls output).
///  - `metadata` -- list only when the change came from activating a
///                  directory in gw-ls output (a click, or Enter/Space
///                  while browsing), not a typed `cd` / `zj` / `sh.chdir`.
pub const ChdirListMode = enum { off, always, metadata };

/// `on{ chdir = { list, command, carry_args } }` -- what runs after the
/// shell's working directory changes. `command` is a full command line,
/// run through the normal dispatch path (so a glyphwire-aware lister
/// still handshakes) once the line that triggered the change finishes.
/// Owned by the enclosing `ShellConfig` (`prompt_arena`).
///
/// `carry_args`: a directory picked in gw-ls output lists with the flags
/// that listing was drawn with (`gw-ls -aS` stays `-aS`), carried in the
/// entry's metadata as `list_args`, instead of `command`. `command` still
/// lists a typed `cd`, Alt+Up, and anything tagged by another program.
pub const OnChdirConfig = struct {
    list: ChdirListMode = .metadata,
    command: []const u8 = "gw-ls -lS",
    carry_args: bool = true,
};

/// The `on{ ... }` event-hook table. Only `chdir` today; its own struct
/// so a later event is a single added field, matching `prompt` / `zj`.
pub const OnConfig = struct {
    chdir: OnChdirConfig = .{},
};

/// Everything one shell.conf.lua run declared, parsed into Zig data. Owns its
/// contents; call `deinit` once the caller has copied what it needs.
pub const ShellConfig = struct {
    alloc: std.mem.Allocator,
    /// `alias` bindings, in the order the conf declared them -- a later
    /// duplicate name is kept as its own entry, so whoever applies these
    /// (see `Prompt`) gets last-write-wins for free.
    aliases: std.ArrayList(AliasDef) = .empty,
    /// Prompt templating from `prompt{ ... }` calls. Multiple calls merge
    /// key by key, last write winning per key.
    prompt: PromptConfig = .{},
    /// `zj{ ... }` settings for the directory-jump builtin. Merged key by
    /// key across calls; `exclude_dirs` strings live in `prompt_arena`.
    zj: ZjConfig = .{},
    /// `keys{ ... }`: the shell's own keys. Merged key by key across
    /// calls.
    keys: KeysConfig = .{},
    /// `on{ ... }` event hooks. Merged key by key across calls;
    /// `chdir.command` lives in `prompt_arena`.
    on: OnConfig = .{},
    /// `open_actions{ ... }` entries, in declaration order across every
    /// call (a later entry for the same key wins -- `openaction.resolve`
    /// scans last-match). Empty means "defaults only". Backed by
    /// `prompt_arena` -- see its doc comment on why an arena.
    open_actions: std.ArrayList(OpenActionDef) = .empty,
    /// Backs every string and segment array in `prompt`, plus every
    /// `open_actions` entry (and its own list backing). An arena because
    /// `luaPrompt`'s / `luaOpenActions`' validation raises Lua errors (a C
    /// `longjmp` past Zig `defer`/`errdefer`), so per-allocation cleanup on
    /// a bad-config path is unreachable -- the arena frees the partial work
    /// wholesale in `deinit` instead. Merging calls just accumulates here.
    prompt_arena: std.heap.ArenaAllocator,
    /// `theme(...)`: this shell's own theme, overriding the window's for
    /// its context. Empty (`name == null`) follows the window. Strings
    /// live in `prompt_arena`.
    themes: themeconf.Parsed = .{ .source = "shell.conf.lua" },
    /// The prompt look `defaults.lua` declared, set aside by
    /// `stashDefaultLook` so the user's conf runs against an empty
    /// `prompt`. Strings live in `prompt_arena`.
    default_look: PromptConfig = .{},

    pub fn deinit(self: *ShellConfig) void {
        self.freeAliases();
        self.aliases.deinit(self.alloc);
        self.prompt_arena.deinit();
    }

    /// Throws away everything a previous run declared, leaving the struct
    /// ready to collect a fresh one. This is what the shell's `reload`
    /// builtin needs: re-running the conf on top of the old result would
    /// merge into it (see `prompt`'s doc comment), so a key the user
    /// *deleted* from shell.conf.lua would keep its old value until the
    /// next restart.
    ///
    /// The struct's own address, allocator and arena identity survive, so
    /// a long-lived `*ShellConfig` (the live prompt holds one) stays
    /// valid. Every *string* handed out from the old run does not: the
    /// caller has to drop its borrows -- prompt command-var caches, a
    /// queued `on{ chdir }` command, copied `zj` excludes -- before
    /// calling this.
    pub fn reset(self: *ShellConfig) void {
        self.freeAliases();
        self.aliases.clearRetainingCapacity();
        self.prompt = .{};
        self.zj = .{};
        self.keys = .{};
        self.on = .{};
        // `open_actions`' list backing is arena memory too, so it has to
        // be dropped wholesale rather than cleared -- the reset below is
        // what frees it.
        self.open_actions = .empty;
        self.themes = .{ .source = "shell.conf.lua" };
        self.default_look = .{};
        _ = self.prompt_arena.reset(.free_all);
    }

    /// Called right after `defaults.lua` ran: moves the prompt it
    /// declared into `default_look` and leaves `prompt` empty for the
    /// user's conf. Only the look moves; `defaults.lua` sets no
    /// behaviour keys.
    pub fn stashDefaultLook(self: *ShellConfig) void {
        self.default_look = self.prompt;
        self.prompt = .{};
    }

    /// Called once the user's conf has run (or there was none): when it
    /// set nothing about how the prompt looks, the default look goes in.
    /// All or nothing rather than key by key, because the default's
    /// segments would otherwise win over a user's plain `left`, and its
    /// `lines = 2` would split a prompt the user wrote for one row.
    /// Behaviour and tuning keys (`autosuggest`, `scrolloff`,
    /// `time_format`, `dur_min_ms`, ...) don't count as look, so setting
    /// one keeps the default look.
    pub fn applyDefaultLook(self: *ShellConfig) void {
        if (hasLook(self.prompt)) return;
        const d = self.default_look;
        inline for (look_fields) |name| @field(self.prompt, name) = @field(d, name);
    }

    fn freeAliases(self: *ShellConfig) void {
        for (self.aliases.items) |a| {
            self.alloc.free(a.name);
            self.alloc.free(a.value);
        }
    }
};

/// The `PromptConfig` keys that decide what the prompt looks like, as
/// opposed to how it behaves. See `ShellConfig.applyDefaultLook`.
const look_fields = .{
    "left",
    "right",
    "exit",
    "dur",
    "remote",
    "left_segments",
    "right_segments",
    "command_vars",
    "sep",
    "sep_right",
    "head",
    "tail",
    "right_head",
    "lines",
    "input",
};

/// Whether `p` has any look key set.
pub fn hasLook(p: PromptConfig) bool {
    inline for (look_fields) |name| {
        if (@field(p, name) != null) return true;
    }
    return false;
}

/// gw-shell's built-in defaults: the aliases, open actions and prompt a
/// fresh install gets. Run before the user's shell.conf.lua, which
/// overrides them (see the file's header for how).
pub const defaults_source: [:0]const u8 = @embedFile("defaults.lua");


/// Outcome of `load`: the parsed config plus, on a Lua load/run failure,
/// an owned diagnostic string. `config` still holds whatever the conf
/// managed to declare before the error (Lua stops at the failing line),
/// so the caller can apply the partial result and surface `err`.
pub const LoadResult = struct {
    config: ShellConfig,
    err: ?[]const u8 = null,

    pub fn deinit(self: *LoadResult) void {
        if (self.err) |e| self.config.alloc.free(e);
        self.config.deinit();
    }
};

/// The config currently being populated, reachable from the C-ABI Lua
/// callbacks. Set only while a config run is in flight (`load` here, or a
/// `shell.conf.lua` run inside `script_engine`) -- the shell runs
/// single-threaded, so a module-level pointer is enough (same pattern as
/// `script_engine.g_engine`).
var g_active: ?*ShellConfig = null;

/// Pushes the `alias` and `prompt` bindings as globals on `lua`. Split
/// out from `load` so the persistent `ScriptEngine` can install the same
/// collectors on its session-long state. Pair a run with
/// `beginCollecting`/`endCollecting`.
pub fn installBindings(lua: *Lua) void {
    lua.pushFunction(ziglua.wrap(luaAlias));
    lua.setGlobal("alias");

    lua.pushFunction(ziglua.wrap(luaPrompt));
    lua.setGlobal("prompt");

    lua.pushFunction(ziglua.wrap(luaOpenActions));
    lua.setGlobal("open_actions");

    lua.pushFunction(ziglua.wrap(luaZj));
    lua.setGlobal("zj");

    lua.pushFunction(ziglua.wrap(luaKeys));
    lua.setGlobal("keys");

    lua.pushFunction(ziglua.wrap(luaOn));
    lua.setGlobal("on");

    lua.pushFunction(ziglua.wrap(luaTheme));
    lua.setGlobal("theme");
}

/// `theme("nord")` / `theme{ base = "nord", keyword = "bright_magenta" }`
/// -- this shell's own theme, the same name-or-table every program config
/// takes (see `applib/themeconf.zig`), and it may name a theme
/// `theme.lua` defined. Without it the shell follows the window's.
fn luaTheme(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    // `{ theme = <arg> }`, so themeconf reads it the way it reads any
    // config's `config` table.
    lua.createTable(0, 1);
    lua.pushValue(1);
    lua.setField(-2, "theme");
    cfg.themes = themeconf.read(lua, cfg.prompt_arena.allocator(), "shell.conf.lua");
    lua.pop(1);
    return 0;
}

/// Makes `cfg` the `ShellConfig` every `alias`/`prompt` call appends
/// into, returning the previous target for `endCollecting` to restore.
pub fn beginCollecting(cfg: *ShellConfig) ?*ShellConfig {
    const prev = g_active;
    g_active = cfg;
    return prev;
}

/// Restores whatever `beginCollecting` displaced. Always pair the two.
pub fn endCollecting(prev: ?*ShellConfig) void {
    g_active = prev;
}

/// Runs `source` (the contents of shell.conf.lua, null-terminated) as Lua
/// with glyphwire's config bindings installed, collecting what it
/// declares. The standard Lua libraries are opened, so a conf can use
/// `string`/`table`/loops/conditionals to build its alias list. Only a
/// genuine allocation failure is returned as an error; a Lua syntax or
/// runtime error lands in `LoadResult.err` with a partial config.
pub fn load(alloc: std.mem.Allocator, source: [:0]const u8) error{OutOfMemory}!LoadResult {
    return loadImpl(alloc, source, false);
}

/// `load`, with `defaults.lua` run first the way the shell runs it
/// (`ScriptEngine.runDefaults`, then `runConf`): what a user with this
/// `shell.conf.lua` actually gets.
pub fn loadWithDefaults(alloc: std.mem.Allocator, source: [:0]const u8) error{OutOfMemory}!LoadResult {
    return loadImpl(alloc, source, true);
}

fn loadImpl(alloc: std.mem.Allocator, source: [:0]const u8, with_defaults: bool) error{OutOfMemory}!LoadResult {
    var cfg: ShellConfig = .{ .alloc = alloc, .prompt_arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer cfg.deinit();

    const lua = Lua.init(alloc) catch {
        return .{ .config = cfg, .err = try alloc.dupe(u8, "shell.conf.lua: could not create Lua interpreter") };
    };
    defer lua.deinit();
    lua.openLibs();

    installBindings(lua);

    const prev = beginCollecting(&cfg);
    defer endCollecting(prev);

    if (with_defaults) {
        lua.doString(defaults_source) catch {
            const msg = lua.toString(-1) catch "defaults.lua: unknown Lua error";
            return .{ .config = cfg, .err = try alloc.dupe(u8, msg) };
        };
        cfg.stashDefaultLook();
    }

    lua.doString(source) catch {
        const msg = lua.toString(-1) catch "shell.conf.lua: unknown Lua error";
        if (with_defaults) cfg.applyDefaultLook();
        return .{ .config = cfg, .err = try alloc.dupe(u8, msg) };
    };
    if (with_defaults) cfg.applyDefaultLook();

    return .{ .config = cfg };
}

/// `alias(name, value)` -- both arguments must be strings (a non-string
/// raises a Lua error, reported through `LoadResult.err`). Appends the
/// binding to the active `ShellConfig`.
fn luaAlias(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    const name = lua.checkString(1);
    const value = lua.checkString(2);

    const name_owned = try cfg.alloc.dupe(u8, name);
    errdefer cfg.alloc.free(name_owned);
    const value_owned = try cfg.alloc.dupe(u8, value);
    errdefer cfg.alloc.free(value_owned);

    try cfg.aliases.append(cfg.alloc, .{ .name = name_owned, .value = value_owned });
    return 0;
}

/// `prompt{ ... }` -- one table argument, every key optional. String keys
/// must be strings (a number coerces, like `alias`; other types raise).
/// `left_segments` / `right_segments` are arrays of `{ text|[1], fg, bg,
/// when }` tables. `dur_min_ms` / `lines` must be non-negative numbers.
/// Multiple `prompt` calls merge: a key set again replaces (and frees)
/// the earlier value, an omitted key is left as a prior call set it.
fn luaPrompt(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    lua.checkType(1, .table);

    inline for (.{
        .{ "left", &cfg.prompt.left },       .{ "right", &cfg.prompt.right },
        .{ "exit", &cfg.prompt.exit },       .{ "dur", &cfg.prompt.dur },
        .{ "sep", &cfg.prompt.sep },         .{ "sep_right", &cfg.prompt.sep_right },
        .{ "head", &cfg.prompt.head },       .{ "tail", &cfg.prompt.tail },
        .{ "right_head", &cfg.prompt.right_head }, .{ "input", &cfg.prompt.input },
        .{ "time_format", &cfg.prompt.time_format }, .{ "remote", &cfg.prompt.remote },
    }) |pair| {
        try promptStrField(lua, cfg, pair[1], pair[0]);
    }

    try promptSegmentsField(lua, cfg, &cfg.prompt.left_segments, "left_segments");
    try promptSegmentsField(lua, cfg, &cfg.prompt.right_segments, "right_segments");
    try promptCommandsField(lua, cfg, &cfg.prompt.command_vars, "commands");

    _ = lua.getField(1, "dur_min_ms");
    if (!lua.isNoneOrNil(-1)) {
        const n = lua.checkNumber(-1);
        if (n < 0) lua.raiseErrorStr("prompt: dur_min_ms must be >= 0", .{});
        cfg.prompt.dur_min_ms = @as(u64, @intFromFloat(n));
    }
    lua.pop(1);

    _ = lua.getField(1, "lines");
    if (!lua.isNoneOrNil(-1)) {
        const n = lua.checkNumber(-1);
        if (n < 1) lua.raiseErrorStr("prompt: lines must be >= 1", .{});
        cfg.prompt.lines = @as(u8, @intFromFloat(@min(n, 255)));
    }
    lua.pop(1);

    _ = lua.getField(1, "scrolloff");
    if (!lua.isNoneOrNil(-1)) {
        const n = lua.checkNumber(-1);
        if (n < 0) lua.raiseErrorStr("prompt: scrolloff must be >= 0", .{});
        cfg.prompt.scrolloff = @as(u32, @intFromFloat(@min(n, 1_000_000)));
    }
    lua.pop(1);

    _ = lua.getField(1, "scrollback_jump");
    if (!lua.isNoneOrNil(-1)) {
        const n = lua.checkNumber(-1);
        if (n < 1) lua.raiseErrorStr("prompt: scrollback_jump must be >= 1", .{});
        cfg.prompt.scrollback_jump = @as(u32, @intFromFloat(@min(n, 1_000_000)));
    }
    lua.pop(1);

    _ = lua.getField(1, "scrollback_type_exits");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .boolean);
        cfg.prompt.scrollback_type_exits = lua.toBoolean(-1);
    }
    lua.pop(1);

    _ = lua.getField(1, "completion_max_items");
    if (!lua.isNoneOrNil(-1)) {
        const n = lua.checkNumber(-1);
        if (n < 1) lua.raiseErrorStr("prompt: completion_max_items must be >= 1", .{});
        cfg.prompt.completion_max_items = @as(u32, @intFromFloat(@min(n, 1_000_000)));
    }
    lua.pop(1);

    _ = lua.getField(1, "fish_completions");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .boolean);
        cfg.prompt.fish_completions = lua.toBoolean(-1);
    }
    lua.pop(1);

    _ = lua.getField(1, "autosuggest");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .boolean);
        cfg.prompt.autosuggest = lua.toBoolean(-1);
    }
    lua.pop(1);

    return 0;
}

/// `zj{ enabled = true, exclude_dirs = { "/tmp", "~/scratch" } }` --
/// settings for the directory-jump builtin. A missing key leaves the
/// current value; `exclude_dirs` replaces any previous list wholesale.
/// Strings go in `prompt_arena`.
fn luaZj(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    lua.checkType(1, .table);

    _ = lua.getField(1, "enabled");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .boolean);
        cfg.zj.enabled = lua.toBoolean(-1);
    }
    lua.pop(1);

    _ = lua.getField(1, "exclude_dirs");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .table);
        const arena = cfg.prompt_arena.allocator();
        const tbl = lua.getTop();
        const n = lua.rawLen(tbl);
        const list = try arena.alloc([]const u8, n);
        var i: usize = 1;
        while (i <= n) : (i += 1) {
            _ = lua.getIndex(tbl, @intCast(i));
            defer lua.pop(1);
            list[i - 1] = try arena.dupe(u8, lua.checkString(-1));
        }
        cfg.zj.exclude_dirs = list;
    }
    lua.pop(1);

    return 0;
}

/// `keys{ kill_job = "super+delete" }` -- the shell's own keys. A chord
/// string sets one, `false` turns it off, `true` puts the default back,
/// and a missing key leaves the current value. A chord that doesn't
/// parse raises.
fn luaKeys(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    lua.checkType(1, .table);

    _ = lua.getField(1, "kill_job");
    if (!lua.isNoneOrNil(-1)) {
        if (lua.isBoolean(-1)) {
            cfg.keys.kill_job = if (lua.toBoolean(-1)) .default else .off;
        } else {
            const text = lua.checkString(-1);
            const chord = keybind.Chord.parse(text) catch
                lua.raiseErrorStr("keys: kill_job '%s' is not a chord (e.g. \"super+delete\")", .{text.ptr});
            cfg.keys.kill_job = .{ .chord = chord };
        }
    }
    lua.pop(1);

    return 0;
}

/// `on{ chdir = { list = "off"|"always"|"metadata", command = "...",
/// carry_args = true|false } }` -- event hooks. Today only `chdir`: run `command` after the shell's
/// working directory changes, gated by `list` (see `ChdirListMode`). A
/// missing key leaves the current value; an unknown `list` string raises.
/// `command` goes in `prompt_arena`.
fn luaOn(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    lua.checkType(1, .table);

    _ = lua.getField(1, "chdir");
    if (!lua.isNoneOrNil(-1)) {
        lua.checkType(-1, .table);
        const tbl = lua.getTop();

        _ = lua.getField(tbl, "list");
        if (!lua.isNoneOrNil(-1)) {
            const s = lua.checkString(-1);
            cfg.on.chdir.list = std.meta.stringToEnum(ChdirListMode, s) orelse
                lua.raiseErrorStr("on: chdir.list must be \"off\", \"always\", or \"metadata\"", .{});
        }
        lua.pop(1);

        _ = lua.getField(tbl, "command");
        if (!lua.isNoneOrNil(-1)) {
            const s = lua.checkString(-1);
            cfg.on.chdir.command = try cfg.prompt_arena.allocator().dupe(u8, s);
        }
        lua.pop(1);

        _ = lua.getField(tbl, "carry_args");
        if (!lua.isNoneOrNil(-1)) {
            lua.checkType(-1, .boolean);
            cfg.on.chdir.carry_args = lua.toBoolean(-1);
        }
        lua.pop(1);
    }
    lua.pop(1);

    return 0;
}

/// Reads one string key off the table at stack index 1 into `slot`.
/// A missing/nil key leaves `slot` untouched; a set key overwrites (the
/// old value stays in `prompt_arena` until `deinit`).
fn promptStrField(lua: *Lua, cfg: *ShellConfig, slot: *?[]const u8, key: [:0]const u8) !void {
    _ = lua.getField(1, key);
    defer lua.pop(1);
    if (lua.isNoneOrNil(-1)) return;

    const s = lua.checkString(-1); // raises on a non-string/non-number
    slot.* = try cfg.prompt_arena.allocator().dupe(u8, s);
}

/// Reads an array-of-tables segment list off the table at stack index 1
/// into `slot`, replacing any previous list. Each entry is
/// `{ text = "..." (or [1]), fg = "#rgb", bg = "#rgb", when = "..." }`.
fn promptSegmentsField(lua: *Lua, cfg: *ShellConfig, slot: *?[]PromptSegment, key: [:0]const u8) !void {
    _ = lua.getField(1, key);
    defer lua.pop(1);
    if (lua.isNoneOrNil(-1)) return;
    lua.checkType(-1, .table);

    const arena = cfg.prompt_arena.allocator();
    const tbl = lua.getTop();
    const n = lua.rawLen(tbl);
    if (n == 0) return;

    const list = try arena.alloc(PromptSegment, n);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        _ = lua.getIndex(tbl, @intCast(i));
        defer lua.pop(1);
        lua.checkType(-1, .table);
        list[i - 1] = try readSegment(lua, arena, lua.getTop());
    }
    slot.* = list;
}

/// Reads one segment table (at absolute stack index `idx`). Allocations
/// go in the `prompt_arena`, so a Lua error raised partway (bad `when`)
/// doesn't leak -- the arena frees everything in `ShellConfig.deinit`.
fn readSegment(lua: *Lua, arena: std.mem.Allocator, idx: i32) !PromptSegment {
    var seg = PromptSegment{ .text = &.{} };

    // text: the `text` field, or positional `[1]`.
    _ = lua.getField(idx, "text");
    if (lua.isNoneOrNil(-1)) {
        lua.pop(1);
        _ = lua.getIndex(idx, 1);
    }
    seg.text = try arena.dupe(u8, lua.checkString(-1));
    lua.pop(1);

    seg.fg = try optStrField(lua, arena, idx, "fg");
    seg.bg = try optStrField(lua, arena, idx, "bg");

    _ = lua.getField(idx, "when");
    if (!lua.isNoneOrNil(-1)) {
        const w = lua.checkString(-1);
        if (std.mem.indexOfScalar(u8, w, '{') != null) {
            // A `{var}` template expression, not a keyword -- kept as-is
            // and evaluated against the command vars by `shell/main.zig`.
            seg.when_expr = try arena.dupe(u8, w);
        } else {
            seg.when = if (std.mem.eql(u8, w, "always")) .always else if (std.mem.eql(u8, w, "error") or std.mem.eql(u8, w, "err"))
                .err
            else if (std.mem.eql(u8, w, "slow"))
                .slow
            else
                lua.raiseErrorStr("prompt: segment `when` must be always|error|slow or a {{var}} expression", .{});
        }
    }
    lua.pop(1);

    return seg;
}

/// Reads the `commands = { name = "cmd" | { "cmd" (or run), when,
/// timeout_ms }, ... }` map off the table at stack index 1 into `slot`,
/// replacing any previous list. Map keys are the var names; a string
/// value is the command line, a table value carries `when` /
/// `timeout_ms` alongside it. Allocations go in `prompt_arena`, so a Lua
/// error raised partway (a bad entry) frees wholesale in `deinit`.
fn promptCommandsField(lua: *Lua, cfg: *ShellConfig, slot: *?[]CommandVar, key: [:0]const u8) !void {
    _ = lua.getField(1, key);
    defer lua.pop(1);
    if (lua.isNoneOrNil(-1)) return;
    lua.checkType(-1, .table);

    const arena = cfg.prompt_arena.allocator();
    const tbl = lua.getTop();

    var list: std.ArrayList(CommandVar) = .empty;

    lua.pushNil();
    while (lua.next(tbl)) {
        // Key at -2, value at -1. A string coercion on a numeric key
        // mid-traversal would corrupt `next`, so type-check first.
        if (lua.typeOf(-2) != .string)
            lua.raiseErrorStr("prompt: `commands` keys must be strings (the var name)", .{});
        const name = try arena.dupe(u8, lua.toString(-2) catch unreachable);

        var cv = CommandVar{ .name = name, .run = &.{} };
        switch (lua.typeOf(-1)) {
            .string => cv.run = try arena.dupe(u8, lua.toString(-1) catch unreachable),
            .table => {
                const vidx = lua.getTop();

                _ = lua.getField(vidx, "run");
                if (lua.isNoneOrNil(-1)) {
                    lua.pop(1);
                    _ = lua.getIndex(vidx, 1);
                }
                cv.run = try arena.dupe(u8, lua.checkString(-1));
                lua.pop(1);

                cv.when = try optStrField(lua, arena, vidx, "when");

                _ = lua.getField(vidx, "timeout_ms");
                if (!lua.isNoneOrNil(-1)) {
                    const n = lua.checkNumber(-1);
                    if (n < 0) lua.raiseErrorStr("prompt: `commands` timeout_ms must be >= 0", .{});
                    cv.timeout_ms = @as(u64, @intFromFloat(n));
                }
                lua.pop(1);
            },
            else => lua.raiseErrorStr("prompt: a `commands` entry must be a string or a table", .{}),
        }

        try list.append(arena, cv);
        lua.pop(1); // pop value, leave key for the next `next`
    }

    if (list.items.len == 0) return;
    slot.* = try list.toOwnedSlice(arena);
}

/// `open_actions{ ["key"] = "cmd template" | { "cmd", ... }, ... }` --
/// one table argument, string keys (a mimetype / `"group/*"` / kind
/// keyword). A string value is a single command template; a table value
/// is an ordered list of them (for a future action picker). Every call
/// appends into `cfg.open_actions`; `openaction.resolve` handles a later
/// entry overriding an earlier one for the same key. Allocations go in
/// `prompt_arena`, so a Lua error raised partway frees wholesale in
/// `deinit`.
fn luaOpenActions(lua: *Lua) !i32 {
    const cfg = g_active orelse return 0;
    lua.checkType(1, .table);
    const arena = cfg.prompt_arena.allocator();

    lua.pushNil();
    while (lua.next(1)) {
        // Key at -2, value at -1. Type-check the key before any string
        // coercion so a stray numeric key can't corrupt `next`.
        if (lua.typeOf(-2) != .string)
            lua.raiseErrorStr("open_actions: keys must be strings (a mimetype, \"group/*\", or a kind keyword)", .{});
        const key = try arena.dupe(u8, lua.toString(-2) catch unreachable);

        var cmds: std.ArrayList([]const u8) = .empty;
        switch (lua.typeOf(-1)) {
            .string => try cmds.append(arena, try arena.dupe(u8, lua.toString(-1) catch unreachable)),
            .table => {
                const vidx = lua.getTop();
                const n = lua.rawLen(vidx);
                if (n == 0)
                    lua.raiseErrorStr("open_actions: a list value must hold at least one command string", .{});
                var i: usize = 1;
                while (i <= n) : (i += 1) {
                    _ = lua.getIndex(vidx, @intCast(i));
                    try cmds.append(arena, try arena.dupe(u8, lua.checkString(-1)));
                    lua.pop(1);
                }
            },
            else => lua.raiseErrorStr("open_actions: a value must be a command string or a list of them", .{}),
        }

        try cfg.open_actions.append(arena, .{ .key = key, .commands = try cmds.toOwnedSlice(arena) });
        lua.pop(1); // pop value, leave key for the next `next`
    }
    return 0;
}

fn optStrField(lua: *Lua, alloc: std.mem.Allocator, idx: i32, key: [:0]const u8) !?[]const u8 {
    _ = lua.getField(idx, key);
    defer lua.pop(1);
    if (lua.isNoneOrNil(-1)) return null;
    return try alloc.dupe(u8, lua.checkString(-1));
}
