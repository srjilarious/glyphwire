// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const host_eng = @import("host_eng");

const app_mod = @import("app.zig");
const pane_proc_mod = @import("pane_proc.zig");
const pane_scope = @import("pane_scope.zig");
const closing_mod = @import("closing.zig");
const config = @import("config.zig");
const config_load = @import("config_load.zig");
const themeconf = @import("themeconf");
const geometry = @import("geometry.zig");
const icons = @import("icons.zig");
const system_font = @import("system_font.zig");
const font_lookup_mod = @import("font_lookup.zig");
const remote_mod = @import("remote.zig");
const confirm_queue = @import("confirm_queue.zig");
const build_info = @import("build_info");

pub const panic = host_eng.system.panic;
pub const std_options = host_eng.system.std_options;

const app_name: [:0]const u8 = "Glyphwire";
/// This program's own version (its row in build.zig's `apps` table), as SDL's
/// app metadata wants it.
const app_version: [:0]const u8 = std.fmt.comptimePrint("{s}", .{build_info.version});
const app_id: [:0]const u8 = "dev.glyphwire.term";
const app_icon_asset = "glyphwire_icon.png";

/// glyphwire entry point. This file is deliberately thin: startup
/// wiring (config, fonts, icons, the in-process `Server` + its thread, the
/// gw-shell child) and then handing off to the engine's app runner.
/// Everything the running window does lives in `app.App` and the concern
/// sub-structs it owns (`caret.zig`, `input.zig`, `selection.zig`,
/// `scroll.zig`, `window_sizing.zig`, `render.zig`); the values `host.conf.lua`
/// resolves live in `config.zig` / `config_load.zig`; shared pixel/cell
/// geometry lives in `geometry.zig`.
///
/// The initial grid size is `geometry.initial_grid_cols` x
/// `initial_grid_rows`; after startup the window is user-resizable and
/// `geometry.grid_cols` / `grid_rows` track its live size. `host.conf.lua`'s
/// `grid_cols` / `grid_rows` (and `--grid-cols` / `--grid-rows`, which win
/// over the file) override the initial size here in `main`.
/// Waits for gw-shell to exit, then flags `shell_exited` so
/// `App.update` ends the window loop -- the shell process actually
/// terminating (via its `exit` builtin, a crash, or an external kill) is
/// what quits the host now, not a keypress. Not joined by `main`, same as
/// `serveForeverThread`: nothing needs its result once the run loop below
/// is what keeps the process alive.
///
/// The window doesn't necessarily end there: shells the context switcher
/// spawned, or programs this shell left running, hold the root pane open
/// (`App.update`). The wake gets an idle window to notice either way.
fn reapChild(io: std.Io, child_in: std.process.Child, shell_exited: *std.atomic.Value(bool), root_signal: *std.atomic.Value(u8), server: *glyphwire.server.Server) void {
    var child = child_in;
    const term = child.wait(io) catch null;
    // How it died, for `App.noteRootDeath`; stored before `shell_exited`
    // so the loop never sees the exit without it.
    if (term) |t| switch (t) {
        .signal => |sig| root_signal.store(@intCast(@intFromEnum(sig)), .monotonic),
        else => {},
    };
    // Release: pairs with `App.update`'s acquire load, which then reads
    // `root_signal`.
    shell_exited.store(true, .release);
    server.wake();
}

/// Runs `Server.serveForever` for the lifetime of the process, on its own
/// thread -- not joined, same as the reaped child processes below: it
/// keeps serving gw-shell (and any other socket client) for as long
/// as the process runs, and there's nothing to hand its result to once the
/// window/render loop below is what actually keeps the process alive.
fn serveForeverThread(server: *glyphwire.server.Server, alloc: std.mem.Allocator) void {
    server.serveForever(alloc) catch |err| {
        std.log.err("glyphwire server stopped: {t}", .{err});
    };
}

/// Registered on the `Server` as its wake hook (see
/// `Server.setWakeCallback`): a socket client's dispatch runs on that
/// connection's own thread, so after it may have changed the grid it
/// nudges the render loop -- which is otherwise parked in
/// `SDL_WaitEvent` when the terminal is idle (`EngOptions.redrawOnDemand`)
/// -- to wake and re-check `App.needsRedraw`. `ctx` is the `*Engine` handed
/// to `setWakeCallback` below.
fn wakeRenderLoop(ctx: ?*anyopaque) void {
    const eng: *app_mod.Engine = @ptrCast(@alignCast(ctx.?));
    eng.wakeEventLoop();
}

/// `font_lookup.Lookup`'s wake hook: a found font is drawn by the next
/// frame, so an idle window has to wake for it. `ctx` is the `*Server`.
fn wakeServer(ctx: ?*anyopaque) void {
    const srv: *glyphwire.server.Server = @ptrCast(@alignCast(ctx.?));
    srv.wake();
}

fn socketPath(alloc: std.mem.Allocator, environ_map: *const std.process.Environ.Map) ![]const u8 {
    var name_buf: [48]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "glyphwire-{d}.sock", .{std.os.linux.getpid()});
    return glyphwire.runtime_dir.socketPath(alloc, environ_map, name);
}

extern "c" fn close(fd: c_int) c_int;

/// Closes the result pipe of the glyphwire shell this host was started
/// from, if any. `gw-shell` hands every foreground child the pipe's
/// write end, and this host's own children would otherwise hold it for
/// as long as they live, long after this process is gone.
///
/// The outer session's *variables* are left in this process's
/// environment and filtered out of each child's instead
/// (`pty.session_vars`): `unsetenv` here crashed the next spawn (see
/// `pty.buildEnvWithout`).
fn forgetOuterSession(environ_map: *const std.process.Environ.Map) void {
    const v = environ_map.get("GLYPHWIRE_RESULT_FD") orelse return;
    const fd = std.fmt.parseInt(c_int, v, 10) catch return;
    if (fd > 2) _ = close(fd);
}

/// Resolves a sibling binary from this process's executable directory. The
/// `zig build glyphwire` run step sets `GLYPHWIRE_BIN_DIR` because Zig may
/// execute the just-built binary from its cache rather than `zig-out/bin`;
/// installed runs use the executable directory directly.
fn resolveSibling(alloc: std.mem.Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, name: []const u8) ![]const u8 {
    if (environ_map.get("GLYPHWIRE_BIN_DIR")) |dir| {
        return std.fs.path.join(alloc, &.{ dir, name });
    }
    const exe_dir = try std.process.executableDirPathAlloc(io, alloc);
    return std.fs.path.join(alloc, &.{ exe_dir, name });
}

/// Resolves bundled assets. Runtime intentionally has two ways to find
/// them: an explicit environment override, then the installed
/// `<prefix>/bin/glyphwire` -> `<prefix>/share/glyphwire/assets` layout.
fn resolveAssetDir(alloc: std.mem.Allocator, io: std.Io, environ_map: *const std.process.Environ.Map) ![]const u8 {
    if (environ_map.get("GLYPHWIRE_ASSET_DIR")) |dir| {
        return alloc.dupe(u8, dir);
    }
    const exe_dir = try std.process.executableDirPathAlloc(io, alloc);
    return std.fs.path.resolve(alloc, &.{ exe_dir, "..", "share", "glyphwire", "assets" });
}

fn bundledAssetPath(alloc: std.mem.Allocator, asset_dir: []const u8, rel_path: []const u8) ![:0]const u8 {
    return std.fs.path.joinZ(alloc, &.{ asset_dir, rel_path });
}

/// A resolved `host.conf.lua` `font_face` / `font_fallback`: the file on disk,
/// plus a face index when `fc-match` picked one for a system `.ttc`
/// (`null` otherwise -- face selection then follows the `font_face_name`
/// scan in `main`, as it always has).
const ResolvedFont = struct {
    path: [:0]const u8,
    fc_index: ?i32 = null,
};

/// Turns a `host.conf.lua` `font_face` / `font_fallback` value into a file on
/// disk, trying in order:
///   1. the untouched `*_default` value, or any legacy `assets/...`
///      spelling -> the bundled asset of that relative name;
///   2. the value as a path -> that file, if it exists (an absolute path,
///      or one resolved against the cwd);
///   3. `<asset_dir>/<value>` -> that file, if it exists (skipped for an
///      absolute value);
///   4. a system font `fc-match` resolves `<value>` to as a family name.
/// Returns `null` when none of those land -- `main` then falls back to the
/// bundled default face for the slot -- and logs which step failed.
fn resolveFontFile(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    asset_dir: []const u8,
    value: [:0]const u8,
    default_rel_path: []const u8,
) ?ResolvedFont {
    // 1. Bundled spellings. `assets/...` is accepted for both font slots so
    // old configs keep resolving after install, when cwd is no longer the
    // repo root.
    if (config.bundledFontRelPath(value, default_rel_path)) |rel_path| {
        const p = bundledAssetPath(arena, asset_dir, rel_path) catch return null;
        if (std.mem.eql(u8, rel_path, default_rel_path) or fileExists(io, p)) {
            return .{ .path = p };
        }
    }

    // 2. The value as a path -- absolute, or relative to the cwd.
    if (fileExists(io, value)) return .{ .path = value };

    // 3. The value as a basename inside the bundled assets directory.
    if (!std.fs.path.isAbsolute(value)) {
        const p = std.fs.path.joinZ(arena, &.{ asset_dir, value }) catch return null;
        if (fileExists(io, p)) return .{ .path = p };
    }

    // 4. The value as a system font family name, via fc-match.
    if (system_font.resolve(arena, gpa, io, environ_map, value)) |m| {
        std.log.info("glyphwire-host: font '{s}' -> system font {s} (face {d})", .{ value, m.path, m.index });
        return .{ .path = m.path, .fc_index = m.index };
    }

    std.log.warn("glyphwire-host: font '{s}' is not a readable path, a bundled asset, or an installed font; using the bundled default", .{value});
    return null;
}

/// Colour emoji (`FontAtlas.color`, drawn per `host/emoji.zig`). A colour
/// bitmap font named in `font_fallback` is already in place by now; with
/// none there, the system's own emoji font is asked of fontconfig
/// (`emoji`, Noto Color Emoji on most Linux desktops) and added if it is
/// one the host can draw. A non-colour answer (Symbola, say) is left out:
/// nobody asked for it as a fallback. `font_emoji = false` turns it all
/// off, a colour font in the fallback list included.
fn setUpColorEmoji(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    atlas: *host_eng.renderer.FontAtlas,
    enabled: bool,
) void {
    if (!enabled) {
        if (atlas.color) |*c| c.deinit();
        atlas.color = null;
        return;
    }
    if (atlas.color != null) return;

    const found = system_font.resolve(arena, gpa, io, environ_map, "emoji") orelse return;
    const data = std.Io.Dir.cwd().readFileAlloc(io, found.path, gpa, .unlimited) catch |err| {
        std.log.warn("glyphwire-host: emoji font '{s}' could not be read: {t}", .{ found.path, err });
        return;
    };
    defer gpa.free(data);
    if (!host_eng.renderer.color_font.isColorFont(data, @intCast(found.index))) {
        std.log.info("glyphwire-host: system emoji font '{s}' isn't a colour bitmap font; no colour emoji", .{found.path});
        return;
    }
    atlas.addFallbackFaceFromData(data, found.index) catch |err| {
        std.log.warn("glyphwire-host: emoji font '{s}' could not be loaded: {t}", .{ found.path, err });
        return;
    };
    std.log.info("glyphwire-host: colour emoji from {s}", .{found.path});
}

/// True when `path` names an existing file reachable from the cwd (an
/// absolute path included).
fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    // Process-lifetime setup values (args, paths, the shell's argv/environ)
    // that are never freed -- deliberately, they're needed until the
    // process exits below -- so they're allocated from `init.arena`
    // (reclaimed automatically on exit) rather than `alloc`, whose
    // DebugAllocator would otherwise flag every one of them as a leak.
    // Mirrors `server/main.zig`'s `args` allocation.
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    for (args[1..]) |a| {
        if (glyphwire.version.isFlag(a)) glyphwire.version.printAndExit(io, .of(build_info));
    }
    var version_buf: [256]u8 = undefined;
    std.log.info("{s} starting", .{glyphwire.version.Info.of(build_info).line(&version_buf)});
    const asset_dir = try resolveAssetDir(arena, io, init.environ_map);

    // Font face/size/fallback, caret shape/blink, and initial grid size /
    // scrollback: `~/.config/glyphwire/host.conf.lua` if present, else the
    // `*_default` constants in `config.zig`. Loaded before the arg loop so
    // a `--grid-cols` / `--grid-rows` flag can still override `host.conf.lua`'s
    // `grid_cols` / `grid_rows`.
    const host_cfg = config_load.loadConfig(arena, alloc, io, init.environ_map);
    var font_cfg = host_cfg.font;
    // Resolve `font_face` / `font_fallback` to real files: a bundled asset,
    // an absolute/cwd-relative path, or a system font by family name (see
    // `resolveFontFile`). An unresolvable value warns and falls back to the
    // bundled default for that slot rather than aborting startup.
    const face_resolved = resolveFontFile(arena, alloc, io, init.environ_map, asset_dir, font_cfg.face, config.font_path_default) orelse
        ResolvedFont{ .path = try bundledAssetPath(arena, asset_dir, config.font_path_default) };
    font_cfg.face = face_resolved.path;
    // Each fallback on its own: one that doesn't resolve is dropped with
    // a warning and the rest still load. Only when none does is the
    // bundled default used, so the primary is never left alone.
    var fallbacks: std.ArrayList(ResolvedFont) = .empty;
    for (font_cfg.fallbacks) |f| {
        if (resolveFontFile(arena, alloc, io, init.environ_map, asset_dir, f, config.font_fallback_default)) |r| try fallbacks.append(arena, r);
    }
    if (fallbacks.items.len == 0) try fallbacks.append(arena, .{ .path = try bundledAssetPath(arena, asset_dir, config.font_fallback_default) });
    if (host_cfg.grid.cols) |v| geometry.grid_cols = v;
    if (host_cfg.grid.rows) |v| geometry.grid_rows = v;
    if (host_cfg.grid.scrollback) |v| config.scrollback_rows = v;

    // Host-only options are pulled out here; everything else is forwarded
    // to gw-shell (an empty forward list = the shell's own
    // interactive prompt, its no-args mode, rather than exec'ing a child).
    //   --screenshot <path>          write the grid region to <path> (PNG) then quit
    //   --screenshot-delay-ms <n>    wait n ms before capturing (default 2500)
    //   --grid-cols <n> / --grid-rows <n>   open at a non-default grid size,
    //                                overriding host.conf.lua's grid_cols / grid_rows
    //                                (handy for a screenshot whose output is
    //                                taller/wider than the default 120x50)
    //   --ssh <dest>                 run the shell on <dest> over ssh (see host/remote.zig)
    //                                instead of spawning a local gw-shell
    //   --remote-command <cmd>       the agent command run on the far side (default: the
    //                                provisioned ~/.local/share/glyphwire/bin/gw-agent if
    //                                there, else gw-agent on PATH; see remote.zig)
    //   --                           everything after this is passed straight to ssh
    //                                (before the destination), e.g. -p 2222 / -J jump
    var screenshot_path: ?[]const u8 = null;
    var screenshot_delay_ms: f64 = 2500;
    var ssh_dest: ?[]const u8 = null;
    var remote_command: []const u8 = remote_mod.default_remote_command;
    var ssh_extra: std.ArrayList([]const u8) = .empty;
    var forwarded: std.ArrayList([]const u8) = .empty;
    {
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (std.mem.eql(u8, a, "--screenshot") and i + 1 < args.len) {
                i += 1;
                screenshot_path = args[i];
            } else if (std.mem.eql(u8, a, "--screenshot-delay-ms") and i + 1 < args.len) {
                i += 1;
                screenshot_delay_ms = std.fmt.parseFloat(f64, args[i]) catch screenshot_delay_ms;
            } else if (std.mem.eql(u8, a, "--grid-cols") and i + 1 < args.len) {
                i += 1;
                geometry.grid_cols = @max(geometry.min_grid_cols, std.fmt.parseInt(usize, args[i], 10) catch geometry.grid_cols);
            } else if (std.mem.eql(u8, a, "--grid-rows") and i + 1 < args.len) {
                i += 1;
                geometry.grid_rows = @max(geometry.min_grid_rows, std.fmt.parseInt(usize, args[i], 10) catch geometry.grid_rows);
            } else if (std.mem.eql(u8, a, "--ssh") and i + 1 < args.len) {
                i += 1;
                ssh_dest = args[i];
            } else if (std.mem.eql(u8, a, "--remote-command") and i + 1 < args.len) {
                i += 1;
                remote_command = args[i];
            } else if (std.mem.eql(u8, a, "--")) {
                try ssh_extra.appendSlice(arena, args[i + 1 ..]);
                break;
            } else {
                try forwarded.append(arena, a);
            }
        }
    }
    // No command on the command line: `host.conf.lua`'s `default_program`
    // stands in for one (`gmux`, say), and is exec'd the same way. Still
    // empty when that is unset too, which is the shell's own prompt.
    if (forwarded.items.len == 0) {
        for (host_cfg.default_program) |a| try forwarded.append(arena, a);
    }
    const shell_child_argv: []const []const u8 = forwarded.items;

    const socket_path = try socketPath(arena, init.environ_map);

    // Started from inside another glyphwire session (a dev build run from
    // a pane): let go of its result pipe before anything here spawns. See
    // `forgetOuterSession`.
    forgetOuterSession(init.environ_map);

    // The primary font may be a `.ttc` collection; find the index of the
    // wanted face inside it so both the metrics measured here and the atlas
    // packed later (in AppRunner.init) use the same face. When `fc-match`
    // already resolved a face for a system `.ttc`, use that -- unless
    // `host.conf.lua` also set an explicit `font_face_name`, which still wins
    // by re-scanning the resolved file. Otherwise scan for `font_face_name`
    // (the bundled Noto collection's "Mono CJK JP" default when unset); a
    // plain `.ttf` has no named faces, so this falls through to face 0.
    const font_face_index: i32 = blk: {
        if (face_resolved.fc_index) |idx| {
            if (font_cfg.face_name == null) break :blk idx;
        }
        const scan_name = font_cfg.face_name orelse config.font_face_name_default;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, font_cfg.face, alloc, .limited(64 * 1024 * 1024)) catch |err| {
            std.log.err("failed to read font '{s}': {t}", .{ font_cfg.face, err });
            return err;
        };
        defer alloc.free(bytes);
        break :blk host_eng.renderer.findFaceIndexByName(bytes, scan_name) orelse 0;
    };

    // Measuring metrics needs only the font's own bytes (stb_truetype's
    // InitFont/GetFontVMetrics/GetCodepointHMetrics), not a GL context, so
    // this can run before the window exists -- unlike packing the font into
    // an atlas texture, which does need one (see AppRunner.init below).
    // That means the window can be sized correctly for whatever font is
    // configured instead of a size tuned by hand for one specific font.
    const metrics = try host_eng.renderer.measureFontFileIndexed(font_cfg.face, font_face_index, font_cfg.size, alloc);
    geometry.cell_w = metrics.advance;
    geometry.cell_h = metrics.line_height;

    var ctx = try glyphwire.Context.init(alloc, geometry.grid_cols, geometry.grid_rows, config.scrollback_rows);
    defer ctx.deinit();
    // Context.init defaults these to 12x12 already; set explicitly so they
    // stay tied to this file's own cell_w/cell_h (now measured from
    // `font_path` above) rather than silently relying on the default
    // matching -- see Context's doc comment on cell_px_w/cell_px_h.
    ctx.setCellMetrics(@intCast(geometry.cell_w), @intCast(geometry.cell_h));
    // `theme.lua`: the window's theme -- the colours every program's
    // slot and role references resolve to unless it sets its own. Set on
    // the root context before the server wraps it, so the session starts
    // from it. Its `themes` are kept for the theme switcher's list.
    const shared_themes = themeconf.loadShared(arena, alloc, io, init.environ_map);
    ctx.theme.set(shared_themes.resolveOrDefault(arena, .{}));
    const icons_dir = try std.fs.path.join(arena, &.{ asset_dir, "icons" });
    icons.loadIconsFromDir(io, alloc, &ctx, icons_dir, "", true);
    // The file-type icon set (`file/*`, aliased `oxygen/*`) comes from
    // whichever `<asset-dir>/icons/filetype/<theme>/` `host.conf.lua`'s
    // `icon_theme` names -- Oxygen by default, else Papirus / Material.
    // An unknown or missing theme falls back to Oxygen.
    {
        const theme_dir = try std.fs.path.join(arena, &.{ asset_dir, "icons", "filetype", host_cfg.icon_theme });
        var ok = icons.loadFiletypeTheme(io, alloc, &ctx, theme_dir);
        if (!ok and !std.mem.eql(u8, host_cfg.icon_theme, config.default_icon_theme)) {
            const default_theme_dir = try std.fs.path.join(arena, &.{ asset_dir, "icons", "filetype", config.default_icon_theme });
            std.log.warn("glyphwire: icon_theme '{s}' not found under {s}; using '{s}'", .{ host_cfg.icon_theme, theme_dir, config.default_icon_theme });
            ok = icons.loadFiletypeTheme(io, alloc, &ctx, default_theme_dir);
        }
        if (!ok) std.log.warn("glyphwire: no file-type icon theme loaded under {s}/icons/filetype", .{asset_dir});
    }
    // Nine-patch panel styles (`create_nine_patch`), bundled then user,
    // the same override order as the icons.
    const ninepatch_dir = try std.fs.path.join(arena, &.{ asset_dir, "ninepatch" });
    icons.loadNinePatchesFromDir(io, alloc, &ctx, ninepatch_dir, true);
    // User icons: new names and overrides of the bundled set, from
    // `~/.config/glyphwire/icons/` (same config dir as `host.conf.lua`, see
    // `glyphwire.configDirPath`). Scanned last so a user file at a bundled
    // relative path -- `file/folder.png` included -- wins. Absent
    // directory is normal -- not warned.
    if (glyphwire.configDirPath(arena, init.environ_map)) |config_dir| {
        const user_icons = try std.fs.path.join(arena, &.{ config_dir, "icons" });
        icons.loadIconsFromDir(io, alloc, &ctx, user_icons, "", false);
        const user_ninepatch = try std.fs.path.join(arena, &.{ config_dir, "ninepatch" });
        icons.loadNinePatchesFromDir(io, alloc, &ctx, user_ninepatch, false);
    } else |_| {}

    // `.listen()` inside `bind` is synchronous -- the socket is already
    // accept-ready (kernel-queued, even before `serveForever`'s thread
    // starts calling `accept`) by the time this returns, so unlike the
    // old separate-process design, gw-shell can be spawned right
    // below with no wait-for-socket-ready polling loop needed.
    var srv = try glyphwire.server.Server.bind(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    // What `get_version` answers; set before any client can connect.
    srv.session.host_info = .of(build_info);
    _ = try std.Thread.spawn(.{}, serveForeverThread, .{ &srv, alloc });

    // Set false only if the local shell spawn fails and there's no `--ssh`
    // remote to end the session either -- an edge case not worth a
    // fallback keybinding for.
    var shell_exited: std.atomic.Value(bool) = .init(false);
    // The signal that killed the root shell, 0 for a normal exit. See
    // `reapChild`.
    var root_signal: std.atomic.Value(u8) = .init(0);
    // Whether `Closing` already sent `shutdown`, so it isn't sent twice
    // after the loop returns.
    var shutdown_sent = false;

    // Every program a pane runs gets a systemd scope of its own where
    // the host can make one: see `host/pane_scope.zig`.
    const scopes: ?*pane_scope.Scopes = if (host_cfg.pane_scopes) pane_scope.Scopes.detect(alloc, io, init.environ_map) else null;
    defer if (scopes) |s| s.deinit();

    // `spawn_in_pane`: a window manager asks the *host* to start programs,
    // because only the host knows what env a child needs in order to find
    // the pane it has been seated in. See `host/pane_proc.zig`. Registered
    // before the first shell starts: a `default_program` of `gmux` asks
    // for its first pane the moment it connects, long before the window
    // below is up, and an unregistered spawner answers `SpawnUnsupported`.
    var pane_procs = pane_proc_mod.PaneProcs.init(alloc, io, &srv, socket_path, init.environ_map);
    defer pane_procs.deinit();
    pane_procs.scopes = scopes;
    srv.setPaneSpawner(pane_procs.spawner());

    // `start_remote`: a shell in any pane asks the *host* to drop that pane
    // into a remote session, for the same reason `spawn_in_pane` is the
    // host's job -- only the host can spawn `ssh`, put its auth prompts on
    // the grid, and hand the trunk's channels back to itself as
    // connections. See `host/remote.zig`.
    const agent_path = try resolveSibling(arena, io, init.environ_map, "gw-agent");
    var remotes = remote_mod.Remotes.init(alloc, io, &srv, socket_path, agent_path, init.environ_map);
    defer remotes.deinit();
    // A session asked for from inside another (nested `gwssh`) waits on
    // the user's answer in a host dialog (`remote_confirm.zig`).
    var confirms: confirm_queue.Queue = .{ .io = io, .server = &srv };
    remotes.confirms = &confirms;
    remotes.window_dest = ssh_dest orelse "";
    srv.setRemoteStarter(remotes.starter());
    // Read by `get_clipboard` from remote programs; set before anything
    // can connect.
    srv.session.name_ellipsis = host_cfg.name_ellipsis;
    srv.session.remote_clipboard_read = host_cfg.remote_clipboard_read;
    srv.session.image_limits = host_cfg.image_limits.clamped();

    if (ssh_dest) |dest| {
        // `--ssh`: no local gw-shell. The remote agent's clients drive
        // this same `Context` over an ssh trunk instead. The session runs
        // on its own thread (it has to -- bringing it up waits on a human
        // typing a passphrase into a prompt this very process draws) while
        // the window loop below comes up to render the auth-prompt UI.
        // `shell_exited` doubles as the "ssh exited" flag: this session
        // *is* the window, so its ending ends the window.
        const remote = try remote_mod.Remote.create(alloc, io, &srv, &shell_exited, init.environ_map, .{
            .dest = dest,
            .remote_command = remote_command,
            .ssh_args = ssh_extra.items,
            .agent_path = agent_path,
            .host_sock = socket_path,
            .pane = glyphwire.root_pane_handle,
            .grant = .{ .context = glyphwire.root_context_handle, .token = ctx.token },
        }, null, 0);
        try remote.launch();
    } else {
        var shell_env = try init.environ_map.clone(arena);
        for (glyphwire.pty.session_vars) |name| _ = shell_env.swapRemove(name);
        try shell_env.put("GLYPHWIRE_SOCK", socket_path);
        try shell_env.put("GLYPHWIRE_CTX", glyphwire.default_context_id);
        // What lets the shell, and everything it starts, act on the root
        // context (see `core.AccessToken`).
        try shell_env.put("GLYPHWIRE_TOKEN", &ctx.token);

        const shell_path = try resolveSibling(arena, io, init.environ_map, "gw-shell");
        const plain_argv = try std.mem.concat(arena, []const u8, &.{ &.{shell_path}, shell_child_argv });
        // In a scope like every other pane's program. `systemd-run` execs
        // the shell in place, so `shell_child.id` is still the shell's.
        const shell_argv = if (scopes) |s| (try s.wrap(arena, plain_argv)).argv else plain_argv;

        if (std.process.spawn(io, .{ .argv = shell_argv, .environ_map = &shell_env })) |shell_child| {
            // The root pane's first shell, for the context switcher to
            // start a new shell in its directory. Never set under `--ssh`.
            pane_procs.setRootShellPid(shell_child.id);
            _ = try std.Thread.spawn(.{}, reapChild, .{ io, shell_child, &shell_exited, &root_signal, &srv });
        } else |err| {
            std.log.err("failed to spawn gw-shell: {t}", .{err});
        }
    }

    // Font atlas packing (unlike the metrics measured above) does need a GL
    // context, so it still happens here, after the window is created.
    const app_icon_path = try bundledAssetPath(arena, asset_dir, app_icon_asset);
    const appRunner = try app_mod.AppRunner.init("glyphwire", alloc, .{
        .appMetadata = .{
            .name = app_name,
            .version = app_version,
            .identifier = app_id,
        },
        .windowIconPath = app_icon_path,
        .windowSize = .{
            // Open wide enough for all `grid_cols` cells *plus* the
            // always-on scrollbar and a `content_pad_px` margin on each
            // side of the grid (see `window_sizing.WindowSizing.syncWindowSize`,
            // which subtracts the same back out when converting a resize
            // to cells).
            .x = @as(i32, @intCast(geometry.grid_cols)) * geometry.cell_w + 2 * geometry.content_pad_px + geometry.scrollbar_width_px,
            .y = @as(i32, @intCast(geometry.grid_rows)) * geometry.cell_h,
        },
        .resizable = true,
        // `fullscreen = true`: the windowed size above is still what the
        // first `fullscreen_key` press returns to.
        .fullscreen = host_cfg.start_fullscreen,
        .renderInitOpts = .{ .font = .{ .path = .{ .face = font_cfg.face, .size = font_cfg.size, .face_index = font_face_index } } },
    });

    // Register the fallback faces, in order: codepoints the primary lacks
    // are drawn from the first that has them, and anything none has
    // renders as the atlas's tofu box. Non-fatal -- text still works from
    // the primary alone. Each uses the face `fc-match` picked when it is a
    // system `.ttc`, else face 0.
    for (fallbacks.items) |f| {
        appRunner.engine.renderer.addDefaultFontFallback(&appRunner.engine.resources, f.path, f.fc_index orelse 0) catch |err| {
            std.log.warn("could not add fallback font '{s}': {t}", .{ f.path, err });
        };
    }

    // And a bundled Powerline-symbols subset (U+E0A0-E0D7) as a further
    // fallback, so a configured powerline shell prompt's separator /
    // rounded-cap glyphs render even though neither the CJK primary nor a
    // plain-Latin fallback covers that Private Use range.
    const powerline_symbols_path = try bundledAssetPath(arena, asset_dir, config.powerline_symbols_font);
    appRunner.engine.renderer.addDefaultFontFallback(&appRunner.engine.resources, powerline_symbols_path, 0) catch |err| {
        std.log.warn("could not add powerline symbols font '{s}': {t}", .{ powerline_symbols_path, err });
    };

    if (appRunner.engine.defaultFontAtlas()) |atlas| setUpColorEmoji(arena, alloc, io, init.environ_map, atlas, font_cfg.emoji);

    // `GLYPHWIRE_KEY_DEBUG=1`: log every raw SDL key event, mapped or
    // not. For working out what a keyboard actually reports -- an Insert
    // on a laptop's Fn layer, a key that seems to do nothing -- since an
    // unrecognised keycode is otherwise dropped without a trace. See
    // `host_eng.input.logKeyEvent`.
    appRunner.engine.inputs.key_debug = init.environ_map.get("GLYPHWIRE_KEY_DEBUG") != null;

    const app = try app_mod.App.init(alloc, appRunner.engine, &srv, &shell_exited, screenshot_path, screenshot_delay_ms, .{
        .path = font_cfg.face,
        .face_index = font_face_index,
        .size = font_cfg.size,
    }, host_cfg.cursor, host_cfg.profile, host_cfg.key_repeat);
    app.switcher.chord = host_cfg.context_switcher;
    app.window_close = host_cfg.window_close;
    app.theme_switcher.chord = host_cfg.theme_switcher;
    app.command_palette.chord = host_cfg.command_palette;
    app.fullscreen_chord = host_cfg.fullscreen_key;
    app.renderer.pane_divider = host_cfg.pane_divider;
    app.renderer.pane_divider_line = host_cfg.pane_divider_line;
    app.renderer.pane_divider_line_px = host_cfg.pane_divider_line_px;
    app.renderer.drop_target_opacity = host_cfg.drop_target_opacity;
    app.pane_focus.cfg = host_cfg.pane_focus;
    app.renderer.pane_dim = host_cfg.pane_dim;
    app.renderer.pane_dim_configured = host_cfg.pane_dim;
    app.scroll.wheel = host_cfg.wheel;
    try app.theme_switcher.setThemes(arena, shared_themes.customs);

    app.pane_procs = &pane_procs;
    app.remote_confirm.queue = &confirms;
    app.scopes = scopes;
    app.root_signal = &root_signal;
    app.shutdown_sent = &shutdown_sent;

    // The last font fallback (`font_lookup.zig`): a worker asks fontconfig
    // for a font for each character no configured font has. Joined before
    // `srv` goes, since it wakes it.
    var font_lookup = font_lookup_mod.Lookup.init(alloc, io, font_lookup_mod.systemSource(init.environ_map));
    defer font_lookup.deinit();
    font_lookup.wake_ctx = &srv;
    font_lookup.wake_fn = wakeServer;
    if (font_cfg.system_fallback) app.renderer.font_lookup = &font_lookup;

    // The render loop only repaints on demand (`EngOptions.redrawOnDemand`)
    // and parks in `SDL_WaitEvent` when idle; this lets the server's
    // connection threads break that wait after a client draws to the grid.
    // Registered here, after the window/engine exists -- any grid change a
    // client made during the startup gap is still picked up by the first
    // frame, which always draws.
    srv.setWakeCallback(appRunner.engine, wakeRenderLoop);

    appRunner.run(app);

    // If the window was closed (rather than the shell exiting on its own,
    // which is the other way `appRunner.run` returns), the shell child is
    // still connected and hasn't been told anything. Give it a chance to
    // flush its persistent state (command history, the `zj` directory
    // database) and exit cleanly: the `serveForever` thread is still up,
    // so a `shutdown` notification still reaches it, and then wait a
    // bounded time for its process to actually exit -- `reapChild` flips
    // `shell_exited` when it does. Sent even when that shell is gone:
    // shells the context switcher spawned can be holding the window open,
    // and they flush on the same notification.
    //
    // Skipped when the window closed through `Closing` (pane scopes were
    // alive): that already sent `shutdown`, waited, and stopped whatever
    // was left.
    const grace_ms: u32 = closing_mod.grace_ms;
    if (!shutdown_sent) srv.reportShutdown(alloc, grace_ms) catch {};
    if (!shutdown_sent and !shell_exited.load(.monotonic)) {
        const start = std.Io.Timestamp.now(io, .awake);
        while (!shell_exited.load(.monotonic)) {
            const elapsed = std.Io.Timestamp.now(io, .awake).toMilliseconds() - start.toMilliseconds();
            if (elapsed >= grace_ms) break;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(15), .awake) catch break;
        }
    }

    // `appRunner.run` only returns once the window closes, but
    // `serveForever`'s thread and any live per-connection threads (e.g.
    // the glyphwire-shell child, which is normally still connected) are
    // never joined -- see their own doc comments. Falling through to the
    // `ctx.deinit()`/`srv.deinit()` defers above would free `ctx` and the
    // listener out from under whichever of those threads is still
    // running, racing a live dispatch against `ctx` (unsynchronized: that
    // free doesn't take `srv.ctx_mutex`) and leaking each open
    // connection's still-alive `FrameDecoder` buffer. Exiting immediately
    // sidesteps all of that and lets the OS reclaim everything at once,
    // the same as how `server/main.zig` is only ever stopped externally.
    std.process.exit(0);
}
