// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's optional startup config, `~/.config/glyphwire/zoe.conf.lua` --
//! a Lua script assigning a global `config` table, the same shape
//! `host.conf.lua` and `ls.conf.lua` use. It carries the settings zoe
//! reads at startup:
//! extra languages / extension remaps, extra grammar directories,
//! the colour theme (`theme`/`themes`, read by `applib/themeconf.zig`),
//! an `injections` on/off switch, and
//! the editor's display options (`page_lines`, `line_numbers`,
//! `tab_width`, `expand_tab`, `show_whitespace`, `wrap`,
//! `auto_indent`, `auto_close`, `fold_column`, `start_mode`,
//! `tab_tooltip_delay_ms`), `workspace_autosave`, `session_memory`,
//! `backups`, `file_watch`, `unignore`, `open_actions` and
//! `tree_clicks`.
//! With no file present
//! zoe runs on the built-in languages, the `default` theme, injection
//! enabled, and a 4-cell expanding Tab.
//!
//! Split out here (rather than in `ui.zig`) so `tests/zoe_*_tests.zig` can
//! exercise the parse without a Lua state wired into a running client,
//! matching how `ls/config.zig` sits in `ls_support`.

const std = @import("std");
const luaconf = @import("luaconf");
const glyphwire = @import("glyphwire");
const syntax = @import("applib").syntax;
const themes = @import("applib").theme;
const themeconf = @import("themeconf");
const dividerconf = @import("dividerconf");
const openactionconf = @import("openactionconf");
const openaction = @import("applib").openaction;
const keybind = @import("applib").keybind;
const homepath = @import("applib").homepath;
const shellpanel = @import("applib").shellpanel;
const actions = @import("actions.zig");
const editor = @import("editor.zig");
const lsp = @import("lsp.zig");
const inotify = @import("applib").inotify;
const names = @import("applib").names;
const fileformat = @import("fileformat.zig");
const session = @import("session.zig");

const Lua = luaconf.Lua;

pub const conf_name = "zoe.conf.lua";
const conf: luaconf.Conf = .{ .prog = "zoe", .name = conf_name };

/// One typematic repeat cadence, as asked of glyphwire-host with
/// `set_key_repeat`: the hold before a key starts repeating, then the
/// gap between repeats.
pub const KeyRepeat = struct {
    delay_ms: f64,
    interval_ms: f64,
};

// zoe asks for a cadence per mode and switches between them on the mode
// change (see `ui.Ui.syncKeyRepeat`), because the same key means
// different things in each and glyphwire-host repeats *typed* characters
// on this clock too.
//
// Both default to the same 300/30, which is what the two modes turned
// out to want in practice. The hold is well short of a terminal's, so a
// held `j` or arrow starts moving quickly, but still long enough that an
// ordinary keystroke -- held for ~100ms while typing -- can't cross it
// and repeat itself. Going much below that made insert mode double
// characters. They stay two settings because a config can pull them
// apart, and because sending on the mode change is also what stops a key
// held across it from repeating.
pub const key_repeat_delay_ms_default: f64 = 300;
pub const key_repeat_interval_ms_default: f64 = 30;
pub const key_repeat_insert_delay_ms_default: f64 = 300;
pub const key_repeat_insert_interval_ms_default: f64 = 30;

/// The tab tooltip's hover delay. Long enough that sweeping the pointer
/// across the strip on the way to somewhere else doesn't flash a popup
/// per tab, short enough that resting on one to ask feels answered.
pub const tab_tooltip_delay_ms_default: f64 = 400;

/// `config.start_mode`'s values: the two modes a buffer can open in.
pub const StartMode = enum {
    normal,
    insert,

    pub fn mode(self: StartMode) editor.Mode {
        return switch (self) {
            .normal => .normal,
            .insert => .insert,
        };
    }
};

/// The language servers zoe knows about without being told. Each is started
/// only if its binary is on `PATH`, so having all three listed costs nothing
/// on a machine with none of them installed.
///
/// Two servers on Python is the point, not an oversight: the 2026 standard
/// setup is a type checker for hover and navigation (basedpyright -- the
/// open-source Pylance equivalent, pip-installable) *plus* `ruff server` for
/// lint and format diagnostics. The store keys diagnostics by
/// `(path, server)` precisely so the two can coexist.
pub const default_lsp_servers = [_]lsp.ServerConfig{
    .{ .name = "zls", .languages = &.{"zig"}, .cmd = &.{"zls"} },
    .{
        .name = "basedpyright",
        .languages = &.{"python"},
        .cmd = &.{ "basedpyright-langserver", "--stdio" },
    },
    .{ .name = "ruff", .languages = &.{"python"}, .cmd = &.{ "ruff", "server" } },
};

/// One language's save settings from `config.language_settings`. Null
/// leaves the global setting in charge.
pub const LanguageSettings = struct {
    language: []const u8,
    trim_trailing_whitespace: ?bool = null,
    insert_final_newline: ?bool = null,
};

/// Markdown keeps trailing whitespace: two spaces at a line's end are a
/// hard line break there, and trimming them changes the document.
pub const default_language_settings = [_]LanguageSettings{
    .{ .language = "markdown", .trim_trailing_whitespace = false },
};

/// The global save settings with no config file.
pub const default_save_fixups: editor.Editor.SaveFixups = .{
    .trim_trailing_whitespace = true,
    .insert_final_newline = false,
};

/// `global` with `language`'s entry in `settings` laid over it, field
/// by field. Null `language` (plain text) is `global` as it is.
pub fn saveFixupsFor(
    global: editor.Editor.SaveFixups,
    settings: []const LanguageSettings,
    language: ?[]const u8,
) editor.Editor.SaveFixups {
    var fx = global;
    const lang = language orelse return fx;
    for (settings) |s| {
        if (!std.mem.eql(u8, s.language, lang)) continue;
        if (s.trim_trailing_whitespace) |v| fx.trim_trailing_whitespace = v;
        if (s.insert_final_newline) |v| fx.insert_final_newline = v;
    }
    return fx;
}

/// The parsed config. Everything it points at is owned by `arena`.
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    /// Extension -> grammar mapping, highest priority first. Config
    /// entries come before the built-in `default_langs`, so a config can
    /// remap an extension the defaults also claim.
    langs: []const syntax.LangDef,
    /// Extra grammar directories from `config.grammar_dirs`, `~` expanded.
    grammar_dirs: []const []const u8,
    /// `config.theme` / `config.themes`: zoe's own theme, overriding the
    /// window's (`ownTheme`), and the themes `:theme <name>` can reach.
    themes: themeconf.Parsed = .{ .source = conf_name },
    /// The shared `theme.lua`'s `themes`, which `config.theme` and
    /// `:theme` may name too.
    shared_themes: themeconf.Parsed = .{},
    /// `config.injections` -- whether to run `injections.scm` and
    /// highlight embedded languages (code fences, Markdown inline).
    /// Default true; set `false` as an escape hatch.
    injections: bool = true,
    /// `config.page_lines` -- lines a PageDown / PageUp (or Ctrl-D /
    /// Ctrl-U) moves the cursor. Default 35; a non-positive or
    /// non-number value is ignored.
    page_lines: usize = 35,
    /// `config.tree_page_lines` -- rows a PageDown / PageUp moves the
    /// cursor in the file tree. Zero, the default, means "a viewport
    /// less one row of overlap", which is the rule a listing wants: a
    /// page through what is on screen, tracking a resized sidebar with
    /// nothing to keep in sync. A number >= 1 pins it to that many rows
    /// instead. Separate from `page_lines` because the buffer's page is a
    /// jump through *text*, where the window it is seen through is
    /// incidental -- see `Ui.treePageRows`.
    tree_page_lines: usize = 0,
    /// `config.key_repeat_delay_ms` / `config.key_repeat_interval_ms` --
    /// the typematic repeat cadence zoe asks glyphwire-host for in
    /// normal and visual mode (`Client.setKeyRepeat`), where a repeat is
    /// a motion: `j`, an arrow, PageDown. Shorter than a shell's, which
    /// waits half a second before repeating a key that might be a
    /// command. A negative delay, a non-positive interval, or a
    /// non-number is ignored; the host clamps whatever gets through.
    key_repeat_delay_ms: f64 = key_repeat_delay_ms_default,
    key_repeat_interval_ms: f64 = key_repeat_interval_ms_default,
    /// `config.key_repeat_insert_delay_ms` /
    /// `config.key_repeat_insert_interval_ms` -- the same, for insert and
    /// command mode, where a held letter types rather than moves. Kept
    /// separate so the two can be pulled apart: drop the motion delay far
    /// enough and ordinary typing starts repeating characters, which is
    /// only ever wrong. See the defaults above.
    key_repeat_insert_delay_ms: f64 = key_repeat_insert_delay_ms_default,
    key_repeat_insert_interval_ms: f64 = key_repeat_insert_interval_ms_default,
    /// `config.line_numbers` -- the buffer-pane line-number gutter.
    /// Absent or `true` means `.absolute` (the gutter is on); `false`
    /// turns it off; `"absolute"` / `"relative"` pick the style, where
    /// `"relative"` keeps the caret's own line absolute. `:set lineno=…`
    /// overrides it at runtime.
    line_numbers: editor.LineNumbers = .absolute,
    /// `config.divider_style` / `config.divider_chars` -- how the host
    /// draws zoe's split bands (`applib/dividerconf.zig`). Empty, the
    /// default, inherits the host's `pane_divider_style`.
    divider_style: glyphwire.divider_style.Override = .{},
    /// `config.tab_width` -- cells between tab stops, both for a `\t`
    /// already in the file and for the grid an expanding Tab indents
    /// onto. Default 4; anything outside 1..`editor.max_tab_width` is
    /// ignored. `:set tabwidth=…` overrides it at runtime.
    tab_width: usize = 4,
    /// `config.expand_tab` -- whether the Tab key inserts spaces rather
    /// than a literal `\t`. Default true; `:set expandtab=…` overrides.
    expand_tab: bool = true,
    /// `config.show_whitespace` -- mark whitespace in the buffer pane:
    /// a faint middle dot on each space, a faint arrow on each tab.
    /// Default true; `:set whitespace=…` overrides.
    show_whitespace: bool = true,
    /// `config.wrap` -- soft-wrap long lines in the buffer pane. Default
    /// false; `:set wrap=…` overrides.
    wrap: bool = false,
    /// `config.auto_indent` -- Enter, `o` and `O` indent the new line,
    /// and a closing bracket typed on a blank line lines up with its
    /// opener. Default true; `:set autoindent=…` overrides.
    auto_indent: bool = true,
    /// `config.auto_close` -- typing an opening bracket or quote types
    /// its partner too. Default true; `:set autoclose=…` overrides.
    auto_close: bool = true,
    /// `config.fold_column` -- the gutter column of fold markers.
    /// Default true; `:set foldcolumn=…` overrides.
    fold_column: bool = true,
    /// `config.line_ending` -- `"lf"` (the default) or `"crlf"`: what a
    /// new file is written with, and what a file mixing the two is
    /// normalised to on save. A file using one consistently keeps it
    /// (`zoe/fileformat.zig`).
    line_ending: fileformat.LineEnding = .lf,
    /// `config.trim_trailing_whitespace` -- a save strips spaces and tabs
    /// from the ends of lines. Default true; Markdown is exempt unless
    /// `language_settings` says otherwise, since two trailing spaces are
    /// a line break there. `:set trim=…` overrides per buffer.
    trim_trailing_whitespace: bool = default_save_fixups.trim_trailing_whitespace,
    /// `config.insert_final_newline` -- a save ends a file that doesn't
    /// with a newline. Default false. `:set finalnewline=…` overrides
    /// per buffer.
    insert_final_newline: bool = default_save_fixups.insert_final_newline,
    /// `config.language_settings` -- the two above per language, as
    /// `{ markdown = { trim_trailing_whitespace = false } }`, merged by
    /// language over `default_language_settings`. In the arena.
    language_settings: []const LanguageSettings = &default_language_settings,
    /// `config.start_mode` -- the mode a buffer opens in: `"normal"`
    /// (the default) or `"insert"`, for typing straight away the way a
    /// non-modal editor does. Every buffer, not just the first: `:e`,
    /// the tree, Ctrl+P and `:enew` all open in it.
    start_mode: StartMode = .normal,
    /// `config.tab_tooltip_delay_ms` -- how long the pointer rests on a
    /// tab before its file's full path pops up under it. Zero shows it
    /// at once; a negative value or a non-number is ignored.
    tab_tooltip_delay_ms: f64 = tab_tooltip_delay_ms_default,
    /// `config.workspace_autosave` -- rewrite the session's
    /// `.zoe-workspace` on the way out (`:q`, `:wq`, the window closing;
    /// never `:q!`). Default true.
    workspace_autosave: bool = true,
    /// `config.session_memory` -- where a session with no `.zoe-workspace`
    /// remembers its sidebar and editor groups: `"global"` (the default,
    /// one file for every plain session), `"folders"` (one per set of
    /// sidebar folders) or `"off"`. See `zoe/session.zig`.
    session_memory: session.Memory = .global,
    /// `config.backups` -- keep a copy of every modified buffer under
    /// `$XDG_STATE_HOME/glyphwire/zoe/backups` and put it back when the
    /// file is next opened, which also lets `:q` quit with unsaved
    /// changes (`zoe/backup.zig`). Default true.
    backups: bool = true,
    /// `config.shell_position` -- where the Ctrl+` shell panel sits:
    /// `"bottom"` (the default), `"top"`, `"left"`, `"right"`, or
    /// `"float"` for a framed box in the middle. `:shell <position>`
    /// moves it at runtime.
    shell_position: shellpanel.Position = .bottom,
    /// `config.shell_float_percent` -- how much of the window a floating
    /// panel takes, each way. Default 80; clamped to 10..100.
    shell_float_percent: u8 = shellpanel.default_float_percent,
    /// `config.file_watch` -- what notices an open file changing or
    /// vanishing on disk: `"auto"` (the default: inotify, but a stat a
    /// second on network and FUSE mounts), `"inotify"` (everywhere; Linux
    /// only), `"poll"` (a stat a second) or `"off"`. See
    /// `applib/inotify.zig` and `zoe/diskwatch.zig`.
    file_watch: inotify.Mode = .auto,
    /// Where a file name too long for its column is cut; null follows the
    /// window's `name_ellipsis` (`applib/names.zig`).
    name_ellipsis: ?names.Ellipsis = null,
    /// `config.unignore` -- globs, relative to a workspace folder, that
    /// Ctrl+P and the tree's `/` search list even though a `.gitignore`
    /// excludes them. The repository's own linked worktrees need no entry
    /// (`gitignore.Rescue`). In the arena.
    unignore: []const []const u8 = &.{},
    /// `config.open_actions` -- the program each file extension opens in
    /// from the sidebar (`openAssociated`), over `openaction.defaults`.
    /// The same table salacommander's config has. In the arena.
    open_actions: []const openaction.Action = &.{},
    /// `config.tree_clicks` -- what a modified click on a sidebar entry
    /// does, over `actions.tree_click_defaults`. In the arena.
    tree_clicks: []const actions.TreeClick = &.{},
    /// `config.lsp.enabled` -- the master switch. False stops every
    /// language server from starting, whatever `lsp_servers` says.
    lsp_enabled: bool = true,
    /// `config.lsp.servers`, merged **by name** over `default_lsp_servers`
    /// so overriding one server doesn't mean re-declaring the others. In
    /// the arena, like everything else here. Each entry's binary is
    /// probed on `PATH` at startup; one that isn't installed is simply not
    /// started (see `lsp.Pool.start`).
    lsp_servers: []const lsp.ServerConfig = &default_lsp_servers,
    /// `config.keys`, validated, in the arena: applied over the default
    /// bindings by `actions.Keymaps.apply` (`luaconf.scopedKeys`).
    keys: []const actions.Override = &.{},
    /// The `keys` entries naming something other than a built-in action:
    /// commands a Lua extension registers, resolved once the extensions
    /// have loaded (`ext.Runtime.resolveKeys`). In the arena.
    command_keys: []const actions.NamedOverride = &.{},
    /// The config file's text, in the arena, or null with no file. The
    /// extension runtime (`zoe/ext.zig`) runs it again in a Lua state of
    /// its own to read `config.extensions`, options and all -- this parse
    /// keeps nothing but plain values.
    source: ?[:0]const u8 = null,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    /// What a save in `language` (null: plain text) does to the text:
    /// that language's `language_settings` where it sets one, the
    /// global setting where it doesn't.
    pub fn saveFixups(self: *const Config, language: ?[]const u8) editor.Editor.SaveFixups {
        return saveFixupsFor(.{
            .trim_trailing_whitespace = self.trim_trailing_whitespace,
            .insert_final_newline = self.insert_final_newline,
        }, self.language_settings, language);
    }

    /// The theme `config.theme` names, resolved against zoe's `themes`
    /// and `theme.lua`'s, or null when zoe should follow the window's.
    /// Borrows from the arena.
    pub fn ownTheme(self: *Config) ?themes.Theme {
        return self.themes.resolve(self.arena.allocator(), self.shared_themes);
    }

    /// `:theme <name>`: a built-in, or one of either config's `themes`.
    pub fn findTheme(self: *Config, name: []const u8) ?themes.Theme {
        const all = std.mem.concat(self.arena.allocator(), themes.Custom, &.{ self.shared_themes.customs, self.themes.customs }) catch self.themes.customs;
        return themes.resolve(name, all);
    }
};

/// A `Config` holding nothing but the defaults, with a fresh arena. What
/// `load` starts from, and what a test hands to `parseSource`.
pub fn defaults(gpa: std.mem.Allocator) Config {
    return .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .langs = &syntax.default_langs,
        .grammar_dirs = &.{},
        .injections = true,
        .line_numbers = .absolute,
    };
}

/// Reads `zoe.conf.lua` from glyphwire's config dir and returns the merged
/// config. A missing file / missing config home is the normal case:
/// defaults, no error, nothing logged. Any parse problem is logged and
/// whatever parsed before it is kept.
pub fn load(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
) Config {
    var cfg = defaults(gpa);
    cfg.shared_themes = themeconf.loadShared(cfg.arena.allocator(), gpa, io, environ);
    const src = conf.read(cfg.arena.allocator(), io, environ) orelse return cfg;
    return parseSource(gpa, src, environ, cfg);
}

/// The parse half of `load`, over config text already in hand. Split out so
/// `tests/zoe_*_tests.zig` can exercise it against a string -- which is the
/// whole reason this file isn't part of `ui.zig` (see the module comment),
/// and what `config.lsp`'s merge-by-name rules are checked against.
///
/// `cfg` comes in holding the defaults and its arena owns everything the
/// result points at.
pub fn parseSource(
    gpa: std.mem.Allocator,
    src: [:0]const u8,
    environ: *const std.process.Environ.Map,
    cfg_in: Config,
) Config {
    var cfg = cfg_in;
    cfg.source = src;
    var ctx: Apply = .{ .cfg = &cfg, .environ = environ };
    conf.runLogged(gpa, src, &ctx, Apply.apply);
    return cfg;
}

const float_percent: luaconf.Range(u8) = .{
    .min = shellpanel.min_float_percent,
    .max = shellpanel.max_float_percent,
};

const Apply = struct {
    cfg: *Config,
    environ: *const std.process.Environ.Map,

    fn apply(self: *Apply, lua: *Lua) void {
        const cfg = self.cfg;
        const a = cfg.arena.allocator();
        cfg.themes = themeconf.read(lua, a, conf_name);
        cfg.divider_style = dividerconf.read(lua, conf_name);
        cfg.grammar_dirs = readGrammarDirs(lua, a, self.environ);
        cfg.langs = readLangs(lua, a);
        if (conf.boolean(lua, "injections")) |v| cfg.injections = v;
        // `page_lines` must move at least a line; `tree_page_lines` may be
        // 0, which is how its viewport-sized default is spelled.
        if (conf.uint(lua, usize, "page_lines", .{ .min = 1 })) |v| cfg.page_lines = v;
        if (conf.uint(lua, usize, "tree_page_lines", .{})) |v| cfg.tree_page_lines = v;
        // A repeat delay of 0 is meaningful ("no initial hold"); an
        // interval of 0 isn't.
        const delay: luaconf.Range(f64) = .{ .min = 0 };
        const interval: luaconf.Range(f64) = .{ .min = 1 };
        if (conf.number(lua, f64, "key_repeat_delay_ms", delay)) |v| cfg.key_repeat_delay_ms = v;
        if (conf.number(lua, f64, "key_repeat_interval_ms", interval)) |v| cfg.key_repeat_interval_ms = v;
        if (conf.number(lua, f64, "key_repeat_insert_delay_ms", delay)) |v| cfg.key_repeat_insert_delay_ms = v;
        if (conf.number(lua, f64, "key_repeat_insert_interval_ms", interval)) |v| cfg.key_repeat_insert_interval_ms = v;
        cfg.line_numbers = readLineNumbers(lua, cfg.line_numbers);
        if (conf.uint(lua, usize, "tab_width", .{ .min = 1, .max = editor.max_tab_width })) |v| cfg.tab_width = v;
        if (conf.boolean(lua, "expand_tab")) |v| cfg.expand_tab = v;
        if (conf.boolean(lua, "show_whitespace")) |v| cfg.show_whitespace = v;
        if (conf.boolean(lua, "wrap")) |v| cfg.wrap = v;
        if (conf.boolean(lua, "auto_indent")) |v| cfg.auto_indent = v;
        if (conf.boolean(lua, "auto_close")) |v| cfg.auto_close = v;
        if (conf.boolean(lua, "fold_column")) |v| cfg.fold_column = v;
        if (conf.enumValue(lua, fileformat.LineEnding, "line_ending")) |v| cfg.line_ending = v;
        if (conf.boolean(lua, "trim_trailing_whitespace")) |v| cfg.trim_trailing_whitespace = v;
        if (conf.boolean(lua, "insert_final_newline")) |v| cfg.insert_final_newline = v;
        cfg.language_settings = readLanguageSettings(lua, a, cfg.language_settings);
        if (conf.enumValue(lua, StartMode, "start_mode")) |v| cfg.start_mode = v;
        if (conf.number(lua, f64, "tab_tooltip_delay_ms", delay)) |v| cfg.tab_tooltip_delay_ms = v;
        if (conf.boolean(lua, "workspace_autosave")) |v| cfg.workspace_autosave = v;
        if (conf.enumValue(lua, session.Memory, "session_memory")) |v| cfg.session_memory = v;
        if (conf.boolean(lua, "backups")) |v| cfg.backups = v;
        if (conf.enumValue(lua, shellpanel.Position, "shell_position")) |v| cfg.shell_position = v;
        if (conf.uint(lua, u8, "shell_float_percent", float_percent)) |v| cfg.shell_float_percent = v;
        if (conf.enumValue(lua, names.Ellipsis, "name_ellipsis")) |v| cfg.name_ellipsis = v;
        if (conf.enumValue(lua, inotify.Mode, "file_watch")) |v| cfg.file_watch = v;
        if (conf.stringList(lua, a, "unignore")) |v| cfg.unignore = v;
        cfg.open_actions = openactionconf.read(conf, lua, a) catch &.{};
        cfg.tree_clicks = readTreeClicks(lua, a);
        readLsp(lua, a, cfg);
        // Per-mode tables (`global`, `normal`, `visual`, `insert`; see
        // `actions.zig`). `false` binds `.none`, which also hides the
        // global binding when it is in a mode table. A name that is no
        // action may be an extension's command, which isn't known yet.
        var named: std.ArrayList(actions.NamedOverride) = .empty;
        cfg.keys = conf.scopedKeysNamed(lua, a, actions.Scope, actions.Action, &named);
        cfg.command_keys = named.toOwnedSlice(a) catch &.{};
    }
};

/// `config.tree_clicks`: a click chord (`"ctrl+click"`) to the name of a
/// window-level action, or to `false` for the plain click. An entry that
/// is neither is logged and skipped.
fn readTreeClicks(lua: *Lua, a: std.mem.Allocator) []const actions.TreeClick {
    const t = lua.getField(-1, "tree_clicks");
    defer lua.pop(1);
    if (t != .table) {
        if (t != .nil) conf.warn("`tree_clicks` is not a table; ignored", .{});
        return &.{};
    }
    var out: std.ArrayList(actions.TreeClick) = .empty;
    lua.pushNil();
    while (lua.next(-2)) {
        // Key at -2, value at -1; `toString` on a number key would
        // convert it in place and break `next`.
        defer lua.pop(1);
        if (lua.typeOf(-2) != .string) {
            conf.warn("`tree_clicks` entry with a non-string key; ignored", .{});
            continue;
        }
        const chord = lua.toString(-2) catch continue;
        const mods = clickMods(chord) orelse {
            conf.warn("tree_clicks[\"{s}\"] is not a modified click (\"ctrl+click\"); ignored", .{chord});
            continue;
        };
        const action: actions.Action = switch (lua.typeOf(-1)) {
            .string => blk: {
                const name = lua.toString(-1) catch continue;
                const found = std.meta.stringToEnum(actions.Action, name);
                if (found == null or !found.?.isUi()) {
                    conf.warn("tree_clicks[\"{s}\"] = \"{s}\": not a window action; ignored", .{ chord, name });
                    continue;
                }
                break :blk found.?;
            },
            .boolean => if (lua.toBoolean(-1)) {
                conf.warn("tree_clicks[\"{s}\"] = true means nothing; use an action name or false", .{chord});
                continue;
            } else .none,
            else => {
                conf.warn("tree_clicks[\"{s}\"] must be an action name or false; ignored", .{chord});
                continue;
            },
        };
        out.append(a, .{ .mods = mods, .action = action }) catch return &.{};
    }
    return out.items;
}

/// The modifiers of `"ctrl+alt+click"`, or null when it isn't a click
/// with at least one (the plain click always opens the entry here).
fn clickMods(chord: []const u8) ?keybind.Mods {
    const plus = std.mem.lastIndexOfScalar(u8, chord, '+') orelse return null;
    const button = std.mem.trim(u8, chord[plus + 1 ..], " \t");
    if (!std.ascii.eqlIgnoreCase(button, "click")) return null;
    return keybind.parseMods(chord[0..plus]) catch null;
}

/// `config.line_numbers`: `false` -> off, `true` -> absolute,
/// `"off"` / `"absolute"` / `"relative"` -> that style. Absent, or a
/// value that is neither a boolean nor one of those strings, leaves
/// `current` (the default, `.absolute`).
fn readLineNumbers(lua: *Lua, current: editor.LineNumbers) editor.LineNumbers {
    const t = lua.getField(-1, "line_numbers");
    defer lua.pop(1);
    switch (t) {
        .boolean => return if (lua.toBoolean(-1)) .absolute else .off,
        .string => {
            const s = lua.toString(-1) catch return current;
            if (std.mem.eql(u8, s, "off")) return .off;
            if (std.mem.eql(u8, s, "absolute")) return .absolute;
            if (std.mem.eql(u8, s, "relative")) return .relative;
            return current;
        },
        else => return current,
    }
}

/// `config.grammar_dirs = { "~/x", ... }`, `~` expanded against $HOME.
fn readGrammarDirs(
    lua: *Lua,
    a: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) []const []const u8 {
    if (lua.getField(-1, "grammar_dirs") != .table) {
        lua.pop(1);
        return &.{};
    }
    defer lua.pop(1);

    var dirs: std.ArrayList([]const u8) = .empty;
    const n = lua.rawLen(-1);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        defer lua.pop(1);
        if (lua.rawGetIndex(-1, @intCast(i)) != .string) continue;
        const raw = lua.toString(-1) catch continue;
        const expanded = homepath.expandHomeAlloc(a, raw, environ.get("HOME")) catch continue;
        dirs.append(a, expanded) catch continue;
    }
    return dirs.toOwnedSlice(a) catch &.{};
}

/// `config.languages = { { name = "c", extensions = {".c", ".h"} }, ... }`
/// prepended to the built-in defaults. An entry may give `filenames`
/// (basename globs: `{ "*.conf", "PKGBUILD" }`) instead of or as well as
/// `extensions`.
fn readLangs(lua: *Lua, a: std.mem.Allocator) []const syntax.LangDef {
    if (lua.getField(-1, "languages") != .table) {
        lua.pop(1);
        return &syntax.default_langs;
    }
    defer lua.pop(1);

    var out: std.ArrayList(syntax.LangDef) = .empty;
    const n = lua.rawLen(-1);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        defer lua.pop(1); // the entry table pushed by rawGetIndex
        if (lua.rawGetIndex(-1, @intCast(i)) != .table) continue;

        // entry.name (required)
        if (lua.getField(-1, "name") != .string) {
            lua.pop(1);
            continue;
        }
        const name_raw = lua.toString(-1) catch {
            lua.pop(1);
            continue;
        };
        const name = a.dupe(u8, name_raw) catch {
            lua.pop(1);
            continue;
        };
        lua.pop(1); // entry.name value

        // entry.extensions (this or `filenames` is required)
        var exts: std.ArrayList([]const u8) = .empty;
        if (lua.getField(-1, "extensions") == .table) {
            const en = lua.rawLen(-1);
            var j: usize = 1;
            while (j <= en) : (j += 1) {
                defer lua.pop(1);
                if (lua.rawGetIndex(-1, @intCast(j)) != .string) continue;
                const e = lua.toString(-1) catch continue;
                exts.append(a, a.dupe(u8, e) catch continue) catch continue;
            }
        }
        lua.pop(1); // entry.extensions value (table or whatever it was)

        // entry.comment (optional): the line-comment marker for Ctrl+/.
        var comment: ?[]const u8 = null;
        if (lua.getField(-1, "comment") == .string) {
            if (lua.toString(-1)) |c| {
                if (c.len > 0) comment = a.dupe(u8, c) catch null;
            } else |_| {}
        }
        lua.pop(1);

        // entry.filenames (optional): basename globs, `PKGBUILD`, `*.conf`.
        const filenames = conf.stringList(lua, a, "filenames") orelse &.{};

        // One or the other: an entry that claims no file is a mistake.
        if (exts.items.len == 0 and filenames.len == 0) continue;
        out.append(a, .{
            .name = name,
            .extensions = exts.toOwnedSlice(a) catch continue,
            .filenames = filenames,
            .line_comment = comment,
        }) catch continue;
    }

    if (out.items.len == 0) return &syntax.default_langs;
    out.appendSlice(a, &syntax.default_langs) catch {};
    return out.toOwnedSlice(a) catch &syntax.default_langs;
}

/// `config.lsp`: the master switch and the server list, merged by name over
/// `default_lsp_servers`.
///
/// Merging by name rather than replacing the list wholesale is what makes
/// the common edits one line each: pointing `zls` at a different binary, or
/// turning `ruff` off, without having to restate the servers you were happy
/// with. A name the defaults don't have is a new server.
/// `config.language_settings`: a table keyed by language name, each value
/// a table of `trim_trailing_whitespace` / `insert_final_newline`.
/// Merged by language over `current`, so a config's `markdown` entry
/// changes only the fields it names. A key that isn't a string or a
/// value that isn't a table is warned about and skipped.
fn readLanguageSettings(lua: *Lua, a: std.mem.Allocator, current: []const LanguageSettings) []const LanguageSettings {
    const t = lua.getField(-1, "language_settings");
    defer lua.pop(1);
    if (t != .table) {
        if (t != .nil) conf.warn("`language_settings` is not a table; ignored", .{});
        return current;
    }
    var out: std.ArrayList(LanguageSettings) = .empty;
    out.appendSlice(a, current) catch return current;
    lua.pushNil();
    while (lua.next(-2)) {
        // Key at -2, value at -1; `toString` only on a real string key,
        // or it converts the key in place and breaks `next`.
        defer lua.pop(1);
        if (lua.typeOf(-2) != .string) continue;
        const name = lua.toString(-2) catch continue;
        if (lua.typeOf(-1) != .table) {
            conf.warn("language_settings.{s} is not a table; ignored", .{name});
            continue;
        }
        const entry: *LanguageSettings = blk: {
            for (out.items) |*s| if (std.mem.eql(u8, s.language, name)) break :blk s;
            const owned = a.dupe(u8, name) catch continue;
            const slot = out.addOne(a) catch continue;
            slot.* = .{ .language = owned };
            break :blk slot;
        };
        if (conf.boolean(lua, "trim_trailing_whitespace")) |v| entry.trim_trailing_whitespace = v;
        if (conf.boolean(lua, "insert_final_newline")) |v| entry.insert_final_newline = v;
    }
    return out.toOwnedSlice(a) catch current;
}

fn readLsp(lua: *Lua, a: std.mem.Allocator, cfg: *Config) void {
    if (lua.getField(-1, "lsp") != .table) {
        lua.pop(1);
        return;
    }
    defer lua.pop(1);

    if (conf.boolean(lua, "enabled")) |v| cfg.lsp_enabled = v;

    if (lua.getField(-1, "servers") != .table) {
        lua.pop(1);
        return;
    }
    defer lua.pop(1);

    // Start from the built-ins and edit in place, so an entry naming one of
    // them overrides just the fields it mentions.
    var out: std.ArrayList(lsp.ServerConfig) = .empty;
    out.appendSlice(a, &default_lsp_servers) catch return;

    const n = lua.rawLen(-1);
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        defer lua.pop(1); // the entry table
        if (lua.rawGetIndex(-1, @intCast(i)) != .table) continue;

        // `name` is what an entry is identified by, so an entry without one
        // can't be merged and can't stand alone either.
        if (lua.getField(-1, "name") != .string) {
            lua.pop(1);
            continue;
        }
        const name_raw = lua.toString(-1) catch {
            lua.pop(1);
            continue;
        };
        const name = a.dupe(u8, name_raw) catch {
            lua.pop(1);
            continue;
        };
        lua.pop(1);

        const existing: ?*lsp.ServerConfig = blk: {
            for (out.items) |*s| if (std.mem.eql(u8, s.name, name)) break :blk s;
            break :blk null;
        };
        var entry: lsp.ServerConfig = if (existing) |e| e.* else .{
            .name = name,
            .languages = &.{},
            .cmd = &.{},
        };

        if (conf.stringList(lua, a, "languages")) |langs| entry.languages = langs;
        if (conf.stringList(lua, a, "cmd")) |cmd| entry.cmd = cmd;
        if (conf.boolean(lua, "enabled")) |v| entry.enabled = v;
        {
            // Bracketed by the stack height rather than a counted `pop`:
            // `luaValueToJson` walks a table with `next`, which leaves a key
            // and a value on the stack, and an early return out of it would
            // otherwise make the pop below take the wrong thing and corrupt
            // the walk over the remaining entries.
            const top = lua.getTop();
            defer lua.setTop(top);
            if (lua.getField(-1, "settings") == .table) {
                var json: std.ArrayList(u8) = .empty;
                if (luaValueToJson(lua, a, &json, 0)) {
                    entry.settings_json = json.toOwnedSlice(a) catch null;
                }
            }
        }

        if (existing) |e| {
            e.* = entry;
        } else {
            // A brand-new server with nothing to run, or nothing to run it
            // for, would be started and immediately do nothing.
            if (entry.cmd.len == 0 or entry.languages.len == 0) continue;
            out.append(a, entry) catch continue;
        }
    }

    cfg.lsp_servers = out.toOwnedSlice(a) catch &default_lsp_servers;
}

/// Serializes the Lua value on top of the stack as JSON into `out`, for a
/// server's `initializationOptions` -- `settings` in the config.
///
/// Passed through rather than modelled: every server has its own settings
/// schema (basedpyright's `python.analysis.*`, zls's own keys), all of them
/// change faster than zoe would track, and none of them mean anything here.
/// So the config's table is transcribed and forwarded verbatim.
///
/// A table with a positive `rawLen` is an array and everything else is an
/// object, which is the usual Lua ambiguity and the usual resolution.
/// Returns false if the value isn't representable, leaving `out` unusable.
fn luaValueToJson(lua: *Lua, a: std.mem.Allocator, out: *std.ArrayList(u8), depth: u8) bool {
    // Bounded rather than trusting the config not to contain a cycle: a
    // self-referencing table would otherwise recurse until the stack went.
    if (depth > 16) return false;
    switch (lua.typeOf(-1)) {
        .nil => out.appendSlice(a, "null") catch return false,
        .boolean => out.appendSlice(a, if (lua.toBoolean(-1)) "true" else "false") catch return false,
        .number => {
            const v = lua.toNumber(-1) catch return false;
            // Lua has one number type; integral values are written without
            // a decimal point so a count or a port doesn't arrive as "8.0e0".
            if (v == @trunc(v) and @abs(v) < 1e15) {
                out.print(a, "{d}", .{@as(i64, @intFromFloat(v))}) catch return false;
            } else {
                out.print(a, "{d}", .{v}) catch return false;
            }
        },
        .string => {
            const s = lua.toString(-1) catch return false;
            appendJsonString(a, out, s) catch return false;
        },
        .table => {
            const len = lua.rawLen(-1);
            if (len > 0) {
                out.append(a, '[') catch return false;
                var i: usize = 1;
                while (i <= len) : (i += 1) {
                    if (i > 1) out.append(a, ',') catch return false;
                    _ = lua.rawGetIndex(-1, @intCast(i));
                    const ok = luaValueToJson(lua, a, out, depth + 1);
                    lua.pop(1);
                    if (!ok) return false;
                }
                out.append(a, ']') catch return false;
                return true;
            }
            out.append(a, '{') catch return false;
            var first = true;
            lua.pushNil();
            while (lua.next(-2)) {
                // key at -2, value at -1. Only string keys make sense in
                // JSON; a numeric key in a table with no array part is a
                // config mistake, not a thing to invent a name for.
                if (lua.typeOf(-2) != .string) {
                    lua.pop(1);
                    continue;
                }
                if (!first) out.append(a, ',') catch return false;
                first = false;
                // `toString` on the key would coerce it in place and break
                // `next`; it is already a string, so this is just a read.
                const key = lua.toString(-2) catch {
                    lua.pop(1);
                    continue;
                };
                appendJsonString(a, out, key) catch return false;
                out.append(a, ':') catch return false;
                const ok = luaValueToJson(lua, a, out, depth + 1);
                if (!ok) return false;
                lua.pop(1); // the value; the key stays for `next`
            }
            out.append(a, '}') catch return false;
        },
        else => return false,
    }
    return true;
}

/// One JSON string literal, quotes and escapes included, appended to `out`.
/// Through `Stringify` rather than hand-rolled so the escaping is the same
/// as everywhere else in the codebase.
fn appendJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(a, s, .{});
    defer a.free(quoted);
    try out.appendSlice(a, quoted);
}
