// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const host_eng = @import("host_eng");

const config = @import("config.zig");
const geometry = @import("geometry.zig");
const caret_mod = @import("caret.zig");
const input_mod = @import("input.zig");
const key_repeat_mod = @import("key_repeat.zig");
const selection_mod = @import("selection.zig");
const scroll_mod = @import("scroll.zig");
const table_sort_mod = @import("table_sort.zig");
const outline_toggle_mod = @import("outline_toggle.zig");
const window_sizing_mod = @import("window_sizing.zig");
const preedit_mod = @import("preedit.zig");
const render_mod = @import("render.zig");
const panes_mod = @import("panes.zig");
const pane_focus_mod = @import("pane_focus.zig");
const pane_proc_mod = @import("pane_proc.zig");
const redraw_mod = @import("redraw.zig");
const profiler_mod = @import("profiler.zig");
const switcher_mod = @import("switcher.zig");
const context_kill = @import("context_kill.zig");
const theme_switcher_mod = @import("theme_switcher.zig");
const command_palette_mod = @import("command_palette.zig");
const remote_confirm_mod = @import("remote_confirm.zig");
const window_title_mod = @import("window_title.zig");
const windows_mod = @import("windows.zig");
const drag_out_mod = @import("drag_out.zig");
const closing_mod = @import("closing.zig");
const pane_scope = @import("pane_scope.zig");

const CursorConfig = config.CursorConfig;
const CursorShape = config.CursorShape;

/// Everything `App.needsRedraw` compares one drawn frame to the next: the
/// pure `Context` and pane fingerprints (`redraw.zig`), the window and
/// cell size, the caret, and `host_gen` for every host-drawn overlay. A
/// plain value type, compared with `std.meta.eql`.
///
/// An overlay the host draws on its own (switchers, the divider ghost,
/// the IME preedit, the focus highlight) doesn't get a field here: it
/// calls `App.invalidate` when it changes, so a new overlay can't be
/// forgotten in the fingerprint.
pub const RedrawSig = struct {
    ctx: redraw_mod.ContextSig,
    /// Every mapped pane's on-screen context, the pane layout and which
    /// pane has focus (`redraw.panesSig`). `ctx` is only the focused one, and a change in
    /// any other pane -- a wheel scroll there, a program redrawing on its
    /// own -- has to repaint too.
    panes: u64,
    /// The session's visibility change-counter
    /// (`Server.visibleContextGen`). A context switch re-points
    /// `server.ctx`, and two contexts could in principle share a
    /// `ContextSig`, so carry the gen explicitly.
    visible_gen: u64,
    /// Framebuffer pixel size -- a window resize moves every vertex.
    fb_w: i32,
    fb_h: i32,
    /// Cell pixel size -- a font zoom (Ctrl +/-) moves every vertex too.
    cell_w: i32,
    cell_h: i32,
    /// Caret screen cell + whether it is painted this phase + its shape.
    /// The caret is an immediate draw on its own blink clock, so a phase
    /// flip has to force a frame even when the grid didn't move.
    caret_shown: bool,
    caret_row: usize,
    caret_col: usize,
    caret_shape: CursorShape,
    /// Whether this window has the OS keyboard focus. Pane dimming
    /// (`pane_dim_unfocused_window`) follows each window's own, which
    /// the caret's shape doesn't: that changes only when the keyboard
    /// leaves the host's windows altogether.
    os_focused: bool,
    /// `App.host_gen`: bumped by `App.invalidate` whenever a host-drawn
    /// overlay changes.
    host_gen: u64,
};

pub const EngOptions: host_eng.EngineOptions = .{
    // `maxSprites` sizes the engine's immediate queues (sprites, shapes,
    // tinted text), which only the overlays use now: the grid itself goes
    // through `render.zig`'s own static batches. An overlay can still be
    // window-sized (a list dialog full of text, a dimmed backdrop of cell
    // fills), and a queue that auto-flushes mid-frame would paint its
    // category early, out of order with the others. 30k covers a ~240x125
    // cell window in one flush; the `u32` batch indices make it safe.
    .rendererOpts = .{ .textRendering = true, .maxSprites = 30_000 },
    // A terminal is static most of the time: block in the event loop when
    // idle and only repaint when `App.needsRedraw` says something changed
    // (see `redraw.zig`, `App.idleTimeoutMs`). The server's wake callback (registered in `main.zig`)
    // breaks the wait when a socket client mutates the grid.
    .redrawOnDemand = true,
};
pub const AppRunner = host_eng.AppRunner(App, EngOptions);

/// The loop's fixed update step in ms -- what one `App.update` call
/// advances every clock the host keeps (`EngOptions.updateStepHz`).
/// `input.KeyInput.repeatTimeoutMs` floors its idle wait at this: no
/// point waking sooner than the clock can move.
pub const update_step_ms: f64 = 1000.0 / EngOptions.updateStepHz;

/// The engine instance type, aliased so the sub-struct modules
/// (`input.zig`, `render.zig`, ...) can name it without re-deriving the
/// `AppRunner` instantiation.
pub const Engine = AppRunner.Engine;

/// The engine's key / mouse-button enums and window handle. Both enums'
/// field names are wire-visible -- `input.zig` forwards them by
/// `@tagName` -- so read `host_eng/input.zig`'s doc comments before
/// renaming anything in them.
pub const Key = host_eng.input.Key;
pub const MouseButton = host_eng.input.MouseButton;
pub const Window = host_eng.input.Window;

/// Font file/size passed to `App.init` -- what `window_sizing`'s
/// `applyFontSize` needs to repeat the startup `measureFontFileIndexed` at
/// a new size.
pub const FontRuntime = window_sizing_mod.WindowSizing.FontRuntime;

/// glyphwire-host: the SDL3-windowed glyphwire renderer. Owns the `Context` and `Server` in-process --
/// it's the graphical front end, not just another client of a separately
/// spawned server -- and reads/writes the grid directly (see
/// `render.Renderer.render`, `Server.reportKey`/`reportMouseButton`/
/// `reportMouseMove`), with no wire round trip for its own state.
/// glyphwire-shell is still a separate process (no engine dependency, so
/// it can't own an in-process `Context` itself) and only ever sees the grid
/// through the socket, exactly like any other client would --
/// `Server.serveForever` runs on a background thread the whole time so that
/// connection keeps working normally.
///
/// The struct is a thin owner: shared handles (`alloc`, `server`,
/// `window`) plus seven concern sub-structs, each of which holds a back
/// `app` pointer set in `init` (stable: `App` is heap-allocated once and
/// never moves). `update` is the per-frame orchestrator; `render` forwards
/// to `renderer`.
pub const App = struct {
    alloc: std.mem.Allocator,
    server: *glyphwire.server.Server,
    /// The platform window, kept so the OS clipboard can be read/written
    /// from the main thread (both backends' clipboard calls are
    /// main-thread-only, so the wire `set_clipboard` path can't touch it
    /// directly -- it goes through `session.clipboard` +
    /// `Selection.syncClipboardToOs` instead).
    window: *Window,
    /// Set by `reapChild` once glyphwire-shell's process actually exits
    /// (normally from its `exit` builtin, but this covers a crash or
    /// external kill just as well) -- the one thing that ends the host,
    /// deliberately not `escape` the way a typical engine example/game
    /// would: an accidental Escape shouldn't kill an interactive shell
    /// session out from under whatever's running in it.
    shell_exited: *std.atomic.Value(bool),

    /// Set from `--screenshot <path>`: once `elapsed_ms` passes `delay_ms`,
    /// `render` writes the composited grid region to `path` (see
    /// `capture.captureContentArea`) and `update` quits the next
    /// frame. `path` null for a normal run. Used by
    /// `scripts/regen-readme-assets.sh` together with the shell's
    /// `GLYPHWIRE_SHELL_SCRIPT` (see shell/main.zig) to produce the README
    /// screenshots without any keystroke injection.
    screenshot: struct {
        path: ?[]const u8 = null,
        delay_ms: f64 = 2500,
        elapsed_ms: f64 = 0,
        done: bool = false,
    } = .{},

    /// Previous frame's `Scroll.screenOwnedByProgram()`, to catch the
    /// moment a full-screen program takes the screen and snap the
    /// scrollback view back to the live tail (see `update`).
    screen_was_owned: bool = false,

    /// Change counter for everything the host draws over the grid on its
    /// own; see `invalidate`.
    host_gen: u64 = 0,

    /// Frame-timing profiler + HUD toggle. Inert (every call an
    /// early-return) unless `host.conf.lua`'s `profile` is set. See
    /// `host/profiler.zig`.
    profiler: profiler_mod.HostProfiler,

    caret: caret_mod.Caret,
    /// The focused pane's highlight on the dividers around it. Config
    /// set by `main` after `init`.
    pane_focus: pane_focus_mod.PaneFocus = .{},
    keys: input_mod.KeyInput,
    preedit: preedit_mod.Preedit,
    selection: selection_mod.Selection,
    scroll: scroll_mod.Scroll,
    table_sort: table_sort_mod.TableSort,
    outline_toggle: outline_toggle_mod.OutlineToggle,
    /// Alt+drag out of the window into other programs. See
    /// `drag_out.zig`.
    drag_out: drag_out_mod.DragOut,
    /// The selected window's divider bands (`view.panes`).
    panes: *panes_mod.Panes,
    /// One per OS window, the main window's first (`windows.zig`).
    views: std.ArrayList(*windows_mod.View) = .empty,
    /// The selected window's (`windowSelected`).
    view: *windows_mod.View,
    /// `Session.trees_gen` as of the last `windows.syncTrees`.
    trees_gen_seen: u64 = 0,
    /// A tree window's close button: move its panes, or close them.
    close_prompt: windows_mod.ClosePrompt,
    /// `host.conf.lua`'s `window_close`. Set by `main` after `init`.
    window_close: config.WindowClose = .ask,
    /// The main window was closed with others open, and the window
    /// manager has been asked to empty another tree into the root one;
    /// `windows.syncTrees` makes that tree's window the main one.
    main_handoff: bool = false,
    /// The last window was closed: quit, on the next main tick.
    quit_requested: bool = false,
    /// Super+Tab's context switcher. Its chord comes from `host.conf.lua`;
    /// `main` sets it after `init`.
    switcher: switcher_mod.Switcher,
    /// The switcher's kills waiting out their grace before SIGKILL.
    kills: context_kill.Kills = .{},
    /// The switcher killed the root pane's first shell, so its death by
    /// signal is no surprise to hold the window open for.
    root_kill_requested: bool = false,
    /// Super+F10's theme switcher. Chord and theme list set by `main`
    /// after `init`.
    theme_switcher: theme_switcher_mod.ThemeSwitcher,
    /// Super+Shift+P's command palette. Chord set by `main` after `init`.
    command_palette: command_palette_mod.CommandPalette,
    /// Asks the user whether a remote session may open `ssh` from this
    /// machine. Its queue is set by `main` after `init`.
    remote_confirm: remote_confirm_mod.RemoteConfirm,
    /// The chord that toggles fullscreen (`host.conf.lua`'s
    /// `fullscreen_key`, Super+F11 by default), or null when turned off.
    /// Set by `main` after `init`.
    fullscreen_chord: ?config.Chord = config.fullscreen_default,
    /// The programs `spawn_in_pane` started, one per pane, and the shells
    /// the context switcher spawned. Set by `main` before the first frame.
    pane_procs: ?*pane_proc_mod.PaneProcs = null,
    /// Whether the root pane has been brought off its first shell's dead
    /// screen yet, once that shell exited with the pane still held open.
    root_exit_handled: bool = false,
    /// The signal that killed the root pane's first shell, 0 for a normal
    /// exit; set by `main`'s `reapChild` before `shell_exited`. Null
    /// until `main` sets it.
    root_signal: ?*std.atomic.Value(u8) = null,
    /// The root shell's unexpected death (`pane_scope.unexpectedSignal`)
    /// has been written onto its screen, and the window waits for Enter
    /// (`root_death_acked`) before closing. The same hold `PaneProcs`
    /// gives every other pane.
    root_death_shown: bool = false,
    root_death_acked: bool = false,
    /// The systemd scopes panes run in, or null when there are none (see
    /// `pane_scope`). Set by `main` before the first frame.
    scopes: ?*pane_scope.Scopes = null,
    /// Stopping those scopes when the window closes.
    closing: closing_mod.Closing,
    /// `main`'s flag that the `shutdown` notification has gone out, so it
    /// doesn't send it again once the loop returns. Set by `main`.
    shutdown_sent: ?*bool = null,
    window_sizing: window_sizing_mod.WindowSizing,
    renderer: render_mod.Renderer,

    pub fn init(
        alloc: std.mem.Allocator,
        eng: *Engine,
        server: *glyphwire.server.Server,
        shell_exited: *std.atomic.Value(bool),
        screenshot_path: ?[]const u8,
        screenshot_delay_ms: f64,
        font: FontRuntime,
        cursor: CursorConfig,
        profile: config.ProfileConfig,
        key_repeat: key_repeat_mod.Timing,
    ) !*App {
        const app = try alloc.create(App);
        app.* = .{
            .alloc = alloc,
            .profiler = profiler_mod.HostProfiler.init(server.io, profile.enabled, profile.hud, profile.force_redraw, profile.window_ms, profile.log_interval_ms),
            .server = server,
            .window = eng.window,
            .shell_exited = shell_exited,
            .screenshot = .{ .path = screenshot_path, .delay_ms = screenshot_delay_ms },
            .caret = .{
                .app = undefined,
                .shape = cursor.shape,
                .blink = cursor.blink,
                .blink_ms = cursor.blink_ms,
            },
            .keys = .{ .app = undefined, .repeat_default = key_repeat },
            .preedit = .{ .app = undefined },
            .selection = .{ .app = undefined },
            .scroll = .{ .app = undefined },
            .table_sort = .{ .app = undefined },
            .outline_toggle = .{ .app = undefined },
            .drag_out = .{ .app = undefined },
            .panes = undefined,
            .view = undefined,
            .close_prompt = .{ .app = undefined },
            .switcher = .{ .app = undefined },
            .theme_switcher = .{ .app = undefined },
            .command_palette = .{ .app = undefined },
            .remote_confirm = .{ .app = undefined },
            .closing = .{ .app = undefined },
            .window_sizing = .{
                .app = undefined,
                .font_path = font.path,
                .font_face_index = font.face_index,
                .font_size = font.size,
                .initial_font_size = font.size,
            },
            .renderer = .{
                .app = undefined,
                .image_textures = std.AutoHashMap(render_mod.ImageKey, render_mod.CachedImage).init(alloc),
                .icon_uv = std.AutoHashMap(glyphwire.ImageHandle, host_eng.RectF).init(alloc),
                .shadow_textures = std.AutoHashMap(render_mod.ShadowKey, *host_eng.ManagedTexture).init(alloc),
            },
        };
        // Back-pointers: `app` is at a stable heap address for its whole
        // lifetime, so each concern can reach the shared handles through
        // `self.app.*`.
        app.caret.app = app;
        app.keys.app = app;
        app.preedit.app = app;
        app.selection.app = app;
        app.scroll.app = app;
        app.table_sort.app = app;
        app.outline_toggle.app = app;
        app.drag_out.app = app;
        app.close_prompt.app = app;
        // The main window's view, showing the root tree.
        const main_view = try windows_mod.createView(app, Engine.primary_window, glyphwire.root_tree_handle, .{ .cols = geometry.grid_cols, .rows = geometry.grid_rows });
        app.views.append(alloc, main_view) catch |err| {
            alloc.destroy(main_view);
            return err;
        };
        app.view = main_view;
        app.panes = &main_view.panes;
        app.switcher.app = app;
        app.theme_switcher.app = app;
        app.command_palette.app = app;
        app.remote_confirm.app = app;
        app.closing.app = app;
        app.window_sizing.app = app;
        app.renderer.app = app;

        // Pack the bundled icons into one texture now that a GL context
        // exists (the window is already open by the time `App.init` runs).
        // Non-fatal: on failure `icon_atlas` stays null and each icon
        // draws from its own lazily-uploaded texture instead.
        app.renderer.buildIconAtlas(eng) catch |err| {
            std.log.warn("glyphwire-host: icon atlas build failed ({t}); falling back to per-icon textures", .{err});
        };

        // Non-fatal and silent off Wayland: without it Alt+drag just
        // isn't a thing (see `DragSource.create`).
        app.drag_out.init(eng);

        return app;
    }

    pub fn deinit(self: *App) void {
        self.drag_out.deinit();
        self.closing.deinit();
        self.command_palette.deinit();
        windows_mod.deinitViews(self);
        self.renderer.deinit();
        self.alloc.destroy(self);
    }

    /// The runner selected another window (`Engine.selectWindow`): point
    /// the per-window state at its view, its grid into `geometry`, and the
    /// server's pointer at its tree.
    pub fn windowSelected(self: *App, eng: *Engine, id: Engine.WindowId) void {
        _ = eng;
        const next = windows_mod.viewOf(self, id) orelse return;
        if (next == self.view) return;
        self.view.grid = .{ .cols = geometry.grid_cols, .rows = geometry.grid_rows };
        self.view = next;
        self.panes = &next.panes;
        geometry.grid_cols = next.grid.cols;
        geometry.grid_rows = next.grid.rows;
        self.server.setPointerTree(next.tree);
    }

    /// A window's close button, the main one's included: what happens
    /// is `window_close`'s (`windows.closeRequested`).
    pub fn windowCloseRequested(self: *App, eng: *Engine, id: Engine.WindowId) void {
        const v = windows_mod.viewOf(self, id) orelse return;
        windows_mod.closeRequested(self, eng, v);
    }

    /// Whether the selected window is the main one, whose tick also runs
    /// everything there is one of per host.
    fn isMainWindow(self: *const App) bool {
        return self.view.id == Engine.primary_window;
    }

    pub fn update(self: *App, eng: *Engine, deltaTimeMs: f64) bool {
        const t0: ?std.Io.Timestamp = if (self.profiler.active()) self.profiler.now() else null;
        defer if (t0) |s| self.profiler.recordSince(.update, s);

        // The other windows only handle their own input and size; what
        // there is one of per host runs on the main window's tick.
        // While the host closes, none of them takes input any more.
        if (!self.isMainWindow()) {
            if (self.closing.phase != .open) return true;
            return self.updateWindow(eng, deltaTimeMs);
        }

        // A `--screenshot` run quits the frame after `render` has taken
        // the capture, so an automated run terminates on its own.
        if (self.screenshot.done) return false;
        if (self.screenshot.path != null) self.screenshot.elapsed_ms += deltaTimeMs;

        // Closing: the panes keep draining while their scopes stop, and
        // nothing else runs (see `closing.zig`).
        if (self.closing.phase != .open) {
            if (self.pane_procs) |pp| pp.pump(self.alloc);
            return self.closing.tick();
        }

        // The last window's close button, answered.
        if (self.quit_requested) {
            self.quit_requested = false;
            if (!self.closing.begin()) return false;
            return true;
        }

        // Before `pump`, so a pane released here closes in this frame's.
        self.acknowledgeDeath(eng);

        // Plain (non-glyphwire) programs' PTY output reaches the grid
        // here, on the main loop -- never from a reader thread. See
        // `pane_proc.PaneProcs.pump`.
        if (self.pane_procs) |pp| pp.pump(self.alloc);
        self.kills.tick(self, deltaTimeMs);

        // After `pump`, which may just have dropped the last thing
        // holding the window open.
        if (self.shell_exited.load(.acquire)) {
            self.noteRootDeath();
            if (!self.rootHeld() and !self.rootDeathHeld()) {
                if (!self.closing.begin()) return false;
                return true;
            }
        }

        // Windows for trees the manager made, or closed for trees it
        // destroyed.
        windows_mod.syncTrees(self, eng);
        // Another program's copy, into the session clipboard before this
        // frame's keys go out (a paste key may be among them).
        self.selection.syncClipboardFromOs(eng);
        // The first window hidden after another took over as main: it
        // still runs the per-host work above, but has no window of its
        // own to tick.
        if (eng.windowHidden(self.view.id)) return true;
        return self.updateWindow(eng, deltaTimeMs);
    }

    /// One window's tick: its keys, its mouse, its size. Every window's,
    /// the main one's included.
    fn updateWindow(self: *App, eng: *Engine, deltaTimeMs: f64) bool {
        const main = self.isMainWindow();
        windows_mod.followOsFocus(self, eng);
        self.syncWindowFocus();
        self.syncWindowTitle(eng);
        self.window_sizing.syncWindowSize(eng, deltaTimeMs);
        // After syncWindowSize: a font change commits its own grid for the
        // current framebuffer, and only when it had to grow the window
        // (the minimum grid no longer fit) is there anything left for the
        // *next* frame's syncWindowSize to reconcile.
        self.window_sizing.handleFontZoom(eng);
        // The switchers' and command palette's chords and, while one is open,
        // every key press: first, so nothing below -- selection shortcuts
        // included -- acts on a key meant for a dialog. `reportKeyEvents`
        // and `reportTextInput` ask `modalConsumed` whether to hold
        // presses back.
        const switcher_took = self.handleModalKeys(eng);
        // Not while a dialog has the keyboard: its chord is just another
        // key the dialog ignores, the same as the other dialogs'.
        if (!switcher_took) self.handleFullscreenKey(eng);
        // Ctrl+Shift+C / +V / +Space and, in keyboard selection mode, the
        // arrow/Home/End/Escape/Enter motions. Runs before
        // `reportKeyEvents`, which swallows the same keys so the shell
        // never sees them (see `Selection.swallows`).
        if (!switcher_took) self.selection.handleKeys(eng);
        // Push the session clipboard buffer to the OS clipboard if it
        // changed (a client's `set_clipboard`, or a selection copy just
        // above). Main-thread SDL call.
        self.selection.syncClipboardToOs();
        // Not every window's: a press needs the keyboard, and only one
        // window has it. Here so the key reaching the session below sees
        // the dialog's answer first.
        if (!main) self.acknowledgeDeath(eng);
        const key_pressed = self.keys.reportKeyEvents(eng);
        const text_typed = self.keys.reportTextInput(eng);
        // The scrollbar gets first refusal on the left button: a press or
        // drag that belongs to it is consumed here so `reportMouseEvents`
        // doesn't also forward it to the grid as a click. Mouse
        // drag-selection gets second refusal, for the same reason.
        // A divider drag gets first refusal of all: it sits *over* the
        // panes, so a press on the band between two of them is a resize,
        // never a click into either.
        // Click counting first of all, so every consumer below -- chrome,
        // selection, the wire -- agrees on whether this press is a
        // double-click.
        self.keys.countClicks(eng);
        // The Wayland drag source's listeners, before any mouse handling,
        // so a press just reported already has its serial. The drag
        // source is the main window's surface's, so Alt+drag out works
        // there only.
        if (main) self.drag_out.pump(eng);
        const divider_took_left = self.panes.handleMouse(eng);
        // Then a pane's own scrollbar, which sits inside a pane and so
        // covers the window bar wherever the two overlap.
        const pane_bar_took_left = !divider_took_left and self.scroll.handlePaneScrollbar(eng);
        const chrome_took_left = divider_took_left or pane_bar_took_left;
        const scrollbar_took_left = !chrome_took_left and self.scroll.handleScrollbar(eng);
        // An Alt+drag out of the window: before the table header and the
        // outline marker, so a draggable row is dragged from anywhere on
        // it. Chrome still gets first refusal.
        const drag_took_left = main and !(chrome_took_left or scrollbar_took_left) and self.drag_out.handleMouse(eng);
        const chrome_or_bar_took_left = chrome_took_left or scrollbar_took_left or drag_took_left;
        // A click on a sortable table header cycles that column's sort and
        // repaints the table in place; it's consumed so it isn't also
        // delivered to glyphwire-shell as a grid click.
        const table_took_left = !chrome_or_bar_took_left and self.table_sort.handleHeaderClick(eng);
        // Then an outline's expand/collapse marker, the same deal: real
        // server-side state, so the toggle needs no client. Only the two
        // marker cells are taken -- a click on the row's text falls
        // through to glyphwire-shell's metadata activation.
        const outline_took_left = !chrome_or_bar_took_left and !table_took_left and
            self.outline_toggle.handleMarkerClick(eng);
        const took_left = chrome_or_bar_took_left or table_took_left or outline_took_left;
        const select_took_left = self.selection.handleMouseSelection(eng, took_left);
        self.keys.reportMouseEvents(eng, took_left or select_took_left);
        self.keys.handleRepeatKeys(eng);
        // Last of the key handling: the timing the *next* tick's repeats
        // run at, from the focused program's `set_key_repeat` (or the
        // `host.conf.lua` default). Cheap -- one short locked read.
        self.keys.syncRepeatTiming(eng);
        self.scroll.handleScroll(eng);
        // When a full-screen program takes the screen, drop any scrollback
        // view the user had scrolled to -- its content is about to be
        // hidden behind the program anyway, and leaving `view_scroll` set
        // would show the wrong rows the moment the program exits.
        {
            const owned = self.scroll.screenOwnedByProgram();
            if (owned and !self.screen_was_owned) {
                self.server.reportScroll(self.alloc, 0, null) catch {};
            }
            self.screen_was_owned = owned;
        }
        // After both the key/text forwarding and the scroll handlers: a
        // key used this frame releases a mouse-scroll caret pin and snaps
        // the view back to the live tail (see `Caret.clearPinForKey`).
        self.caret.clearPinForKey(key_pressed or text_typed);
        self.caret.reconcilePin();

        // One clock each per host, not per window: ticked on the main
        // window's tick only, or they'd run once per window open.
        if (main) {
            self.caret.tickBlink(deltaTimeMs);
            if (self.pane_focus.tick(self.server.session.focused_pane.load(.monotonic), self.caret.window_focused, deltaTimeMs))
                self.invalidate();
        }
        self.preedit.noticeChange(eng);
        // Last, so the OS text-input area follows wherever every path
        // above left the caret. Drives the IME candidate window's
        // placement.
        self.preedit.syncInputArea(eng);

        return true;
    }

    pub fn render(self: *App, eng: *Engine) void {
        const t0: ?std.Io.Timestamp = if (self.profiler.active()) self.profiler.now() else null;
        self.renderer.render(eng);
        if (t0) |s| {
            self.profiler.recordSince(.draw, s);
            self.profiler.markDrawn();
        }
    }

    /// Whether the frame-timing profiler is collecting samples -- the
    /// loop hooks below check this so a non-profiling run pays no timer
    /// cost. See `host/profiler.zig`.
    pub fn profileActive(self: *App) bool {
        return self.profiler.active();
    }

    /// A monotonic timestamp for the loop's own `waitEvents` /
    /// `swapBuffers` brackets.
    pub fn profileNow(self: *App) std.Io.Timestamp {
        return self.profiler.now();
    }

    /// Called once at the top of each `AppRunner.gameLoopCore` iteration
    /// (guarded by `@hasDecl`). Flushes the last frame's counter / rate
    /// windows and records the wall period since the previous call as the
    /// `frame` span.
    pub fn profileFrameStart(self: *App) void {
        if (!self.profiler.active()) return;
        const period = self.profiler.core.frameBoundary();
        self.profiler.record(.frame, period);
    }

    /// The stretch `gameLoopCore` spent blocked in `waitEvents` this
    /// iteration, measured from `start` (a `profileNow` timestamp).
    pub fn profileWait(self: *App, start: std.Io.Timestamp) void {
        self.profiler.recordSince(.wait, start);
    }

    /// The stretch `gameLoopCore` spent in `swapBuffers` this iteration
    /// (includes any vsync block), measured from `start`.
    pub fn profileSwap(self: *App, start: std.Io.Timestamp) void {
        self.profiler.recordSince(.present, start);
    }

    /// Whether anything the renderer composites has moved since the last
    /// drawn frame. `AppRunner.gameLoopCore` calls this before `render` +
    /// `swapBuffers` when `EngOptions.redrawOnDemand` is set (it is), so a
    /// terminal sitting idle stops repainting entirely. Cheap: one
    /// `ctx_mutex`-held pass over the layers (`redraw.contextSig`) plus a
    /// few host-local reads. Always true on the first frame and while a
    /// `--screenshot` capture is still pending.
    /// Asks for the next frame to be drawn: an overlay the host draws
    /// itself changed in a way no grid or pane fingerprint can see. Main
    /// thread only, like every overlay that calls it.
    pub fn invalidate(self: *App) void {
        self.host_gen +%= 1;
    }

    pub fn needsRedraw(self: *App, eng: *Engine) bool {
        const t0: ?std.Io.Timestamp = if (self.profiler.active()) self.profiler.now() else null;
        defer if (t0) |s| self.profiler.recordSince(.redraw_check, s);

        // Runs every iteration, so it is also where the profiler snapshot
        // gets pushed onto the session (under `ctx_mutex`, inside
        // `redrawSig`) for `get_property "profile"` to read.
        const cur = self.redrawSig(eng);
        defer self.view.redraw_prev = cur;

        // Forced every-frame redraw (Ctrl+Alt+Shift+R) bypasses change
        // detection entirely -- for profiling steady-state draw cost.
        if (self.profiler.force_redraw) return true;
        // The HUD shows live numbers, so it repaints continuously while
        // visible -- `idleTimeoutMs` bounds that to ~10 Hz.
        if (self.profiler.hud_visible) return true;
        // The fontconfig fallback found a font for a character drawn as
        // tofu; `Renderer.pumpSystemFonts` adds it in the next render.
        if (self.renderer.font_lookup) |l| {
            if (l.hasFound()) return true;
        }
        // A pending `--screenshot` is taken inside `render`, so once its
        // delay has passed the frame must be drawn even if nothing on
        // screen changed -- a static full-screen program (gwmd,
        // salacommander) would otherwise never be captured.
        if (self.screenshot.path != null and !self.screenshot.done and
            self.screenshot.elapsed_ms >= self.screenshot.delay_ms) return true;

        const need = if (self.view.redraw_prev) |prev| !std.meta.eql(prev, cur) else true;
        if (!need) self.profiler.markSkipped();
        return need;
    }

    /// Runs the host's modal dialogs for this frame. The open one, if
    /// any, has every key -- the others' chords included, so they never
    /// stack. Otherwise each looks for its own chord. Returns whether
    /// this frame's presses were a dialog's.
    ///
    /// A remote session's question (`remote_confirm`) comes first: it
    /// opens on its own, not on a chord, and waits for an answer whatever
    /// else is up.
    fn handleModalKeys(self: *App, eng: *Engine) bool {
        // Each sets its own as it runs; one that isn't asked this frame
        // took nothing.
        self.remote_confirm.consumed = false;
        self.switcher.consumed = false;
        self.theme_switcher.consumed = false;
        self.command_palette.consumed = false;

        if (self.close_prompt.handleKeys(eng)) return true;
        if (self.remote_confirm.handleKeys(eng)) return true;
        if (self.command_palette.isOpen()) return self.command_palette.handleKeys(eng);
        if (self.theme_switcher.open) return self.theme_switcher.handleKeys(eng);
        if (self.switcher.handleKeys(eng)) return true;
        if (self.theme_switcher.handleKeys(eng)) return true;
        return self.command_palette.handleKeys(eng);
    }

    /// Toggles the OS window between fullscreen and windowed on
    /// `fullscreen_chord`. The press itself never reaches the wire
    /// (`KeyInput.swallowsKey`). The grid follows through the ordinary
    /// resize path: `syncWindowSize` sees the new framebuffer next frame.
    fn handleFullscreenKey(self: *App, eng: *Engine) void {
        const chord = self.fullscreen_chord orelse return;
        const kb = &eng.inputs.keyboard;
        if (!kb.pressed(chord.key)) return;
        if (!chord.matches(kb.ctrl(), kb.alt(), kb.shift(), kb.super())) return;
        self.toggleFullscreen(eng);
    }

    /// The fullscreen chord's action, and the command palette's.
    pub fn toggleFullscreen(_: *App, eng: *Engine) void {
        eng.window.setFullscreen(!eng.window.isFullscreen());
    }

    /// Whether a modal dialog took this frame's key presses (see
    /// `Switcher.consumed`).
    pub fn modalConsumed(self: *const App) bool {
        return self.close_prompt.consumed or self.remote_confirm.consumed or self.switcher.consumed or self.theme_switcher.consumed or self.command_palette.consumed;
    }

    /// Whether a modal dialog is open.
    pub fn modalOpen(self: *const App) bool {
        return self.close_prompt.open() or self.remote_confirm.open() or self.switcher.open or self.theme_switcher.open or self.command_palette.isOpen();
    }

    /// Mirrors the OS window's keyboard focus onto the caret and puts
    /// each change on the wire as a `focus` notification. Edge-triggered:
    /// clients hear about the change, not about every frame that follows
    /// it. The caret's own use of the flag is `Caret.shapeFor` (hollow
    /// box) and `Caret.blinkOn` (held still).
    fn syncWindowFocus(self: *App) void {
        // Any of the host's windows: the keyboard is the host's while one
        // of them has it.
        var focused = false;
        for (self.views.items) |v| focused = focused or v.os_focused;
        if (focused == self.caret.window_focused) return;
        self.caret.window_focused = focused;
        self.server.reportFocus(self.alloc, focused) catch |err| {
            std.log.err("glyphwire-host: reportFocus failed: {t}", .{err});
        };
    }

    /// Retitles the selected window when the program it shows has a
    /// different title from last frame's -- focus moved, a program started
    /// or exited, or one renamed its context (zoe switching buffers, the
    /// shell changing directory). The program is the focused pane's while
    /// focus is in this window, else the one this window last had focused
    /// (`windows.titlePane`). See `window_title.zig`.
    fn syncWindowTitle(self: *App, eng: *Engine) void {
        const server = self.server;
        const next = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const pane = windows_mod.titlePane(self) orelse break :blk null;
            const ctx = server.session.paneContext(pane) orelse break :blk null;
            break :blk self.view.window_title.update(ctx.title.items);
        };
        if (next) |title| eng.window.setTitle(title);
    }

    fn redrawSig(self: *App, eng: *Engine) RedrawSig {
        const server = self.server;
        const fb = eng.window_state.framebuffer_size;

        var ctx_sig: redraw_mod.ContextSig = .{};
        var panes_sig: u64 = 0;
        var caret_shown = false;
        var caret_row: usize = 0;
        var caret_col: usize = 0;
        var caret_shape: CursorShape = self.caret.shapeFor(null);
        {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            // Publish the latest profiler numbers for `get_property
            // "profile"` while we already hold the lock the wire handler
            // reads them under. Inert when profiling is off.
            if (self.profiler.active()) server.session.profile = self.profiler.snapshot();
            panes_sig = redraw_mod.panesSig(&server.session, self.view.tree);
            // The focused program and its caret are this window's to draw
            // only while focus is in it; another window's typing leaves
            // this one alone.
            const here = server.session.focusedTree() == self.view.tree;
            if (here) ctx_sig = redraw_mod.contextSig(server.ctx);
            // The shape actually drawn, not the configured one: a client
            // `set_caret_shape`, or the window losing focus, changes the
            // caret without touching a cell.
            caret_shape = self.caret.shapeFor(server.ctx.caret_shape);
            const root = &server.ctx.root;
            const view: usize = if (scroll_mod.rootOwned(root)) 0 else root.view_scroll;
            if (here and self.caret.visible()) {
                if (self.caret.screenCell(root, view)) |cell| {
                    caret_shown = true;
                    caret_row = cell.row;
                    caret_col = cell.col;
                }
            }
        }

        return .{
            .ctx = ctx_sig,
            .panes = panes_sig,
            .visible_gen = server.visibleContextGen(),
            .fb_w = fb.x,
            .fb_h = fb.y,
            .cell_w = geometry.cell_w,
            .cell_h = geometry.cell_h,
            .caret_shown = caret_shown,
            .caret_row = caret_row,
            .caret_col = caret_col,
            .caret_shape = caret_shape,
            .os_focused = self.view.os_focused,
            .host_gen = self.host_gen,
        };
    }

    /// How long `AppRunner.gameLoopCore` may block in `waitEvents` before
    /// waking to re-check state a background thread may have changed. Null
    /// means block until an OS event or an `Engine.wakeEventLoop` call --
    /// the server's wake callback fires that on any wire activity, so a
    /// socket-driven grid change needs no timeout. A pending screenshot or
    /// a configured caret blink still needs the loop back on its own
    /// clock, so those return a bounded wait in milliseconds.
    pub fn idleTimeoutMs(self: *App, eng: *Engine) ?f64 {
        // Forced every-frame redraw: never block on the event loop, so
        // the loop runs at the display's frame rate (vsync in
        // `swapBuffers` is then the only throttle).
        if (self.profiler.force_redraw) return 0;

        var wait: ?f64 = null;
        if (self.screenshot.path != null and !self.screenshot.done) wait = 16;
        // The profiler HUD refreshes its numbers off the OS event stream,
        // so wake ~10x/second to redraw it while it is shown.
        if (self.profiler.hud_visible) wait = softMin(wait, 100);
        if (self.caret.blink) {
            const period = @max(self.caret.blink_ms, 1.0);
            const into = @mod(self.caret.blink_elapsed_ms, period);
            wait = softMin(wait, @max(4.0, period - into));
        }
        // A resize still settling needs the loop back on its own clock to
        // commit it once the OS event stream goes quiet.
        wait = softMin(wait, self.window_sizing.settleTimeoutMs());
        // A held key's next typematic repeat: repeats are only checked
        // while the loop runs, so sleeping past the schedule would drop
        // the ones it slept through instead of keeping an even cadence.
        wait = softMin(wait, input_mod.repeatTimeoutMs(eng));
        wait = softMin(wait, self.drag_out.idleTimeoutMs());
        wait = softMin(wait, self.pane_focus.idleTimeoutMs(self.panes.hasPaneBands()));
        wait = softMin(wait, self.remote_confirm.idleTimeoutMs());
        wait = softMin(wait, self.closing.idleTimeoutMs());
        // A child at EOF but not yet reaped: nothing else will wake the
        // loop to find out how it died (`PaneProcs.reap_pending`).
        if (self.pane_procs) |pp| {
            if (pp.reap_pending) wait = softMin(wait, 20);
        }
        return wait;
    }

    /// The root pane's first shell has exited: whether the window stays
    /// open anyway, because something is left above the pane's base
    /// (`PaneProcs.paneHeld`). The first time it does, the shell's dead
    /// screen gives way to whatever was shown before it.
    fn rootHeld(self: *App) bool {
        const pp = self.pane_procs orelse return false;
        if (!pp.paneHeld(glyphwire.root_pane_handle)) return false;
        if (!self.root_exit_handled) {
            self.root_exit_handled = true;
            pp.bringForwardOverBase(self.alloc, glyphwire.root_pane_handle);
        }
        return true;
    }

    /// The root pane's first shell has exited: if it died of a signal
    /// nobody asked for, says so on its screen, once, and holds the
    /// window for Enter (`rootDeathHeld`) -- what `PaneProcs` does for
    /// every other pane, here because `main` started this shell.
    fn noteRootDeath(self: *App) void {
        if (self.root_death_shown or self.root_kill_requested) return;
        const sig = if (self.root_signal) |s| s.load(.monotonic) else 0;
        if (!pane_scope.unexpectedSignal(sig)) return;
        self.root_death_shown = true;
        var buf: [256]u8 = undefined;
        const server = self.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        server.ctx.root.writeText(pane_scope.deathMessage(&buf, sig), glyphwire.Color.role(.message_error), null) catch {};
        std.log.info("glyphwire-host: the root shell died of signal {d}; holding the window open", .{sig});
    }

    fn rootDeathHeld(self: *const App) bool {
        return self.root_death_shown and !self.root_death_acked;
    }

    /// Enter on a pane held open by its program's unexpected death lets
    /// it close: the root shell's (`noteRootDeath`) or any other
    /// (`PaneProcs.acknowledge`). The press still goes out on the wire;
    /// nothing is left on that context to hear it.
    fn acknowledgeDeath(self: *App, eng: *Engine) void {
        const kb = &eng.inputs.keyboard;
        if (!(kb.pressed(.enter) or kb.pressed(.kp_enter))) return;
        if (self.modalOpen()) return;
        const server = self.server;
        const pane, const context = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            break :blk .{ server.session.focused_pane.load(.monotonic), server.session.focusedContextHandle() };
        };
        if (pane == glyphwire.root_pane_handle and context == glyphwire.root_context_handle and self.rootDeathHeld()) {
            self.root_death_acked = true;
            return;
        }
        if (self.pane_procs) |pp| _ = pp.acknowledge(pane, context);
    }

    /// `AppRunner.gameLoop` asks this when the window's close button (or
    /// the session) asks it to close: true keeps it open, while pane
    /// scopes are stopped (`closing.zig`).
    pub fn holdClose(self: *App) bool {
        return self.closing.begin();
    }

    /// Whether `pane`'s own program has exited while the pane is held
    /// open. The context switcher leaves that program's base context out:
    /// there is nothing alive on it to switch to.
    pub fn paneProgramExited(self: *App, pane: glyphwire.PaneHandle) bool {
        if (pane == glyphwire.root_pane_handle and self.shell_exited.load(.monotonic)) return true;
        const pp = self.pane_procs orelse return false;
        return pp.programExited(pane);
    }

    /// The context switcher's "new shell": a `gw-shell` on a context of
    /// its own in `pane`, put on top, starting in the directory of the
    /// shell nearest the top of that pane (`PaneProcs.shellCwd`), or the
    /// host's own when there is none.
    pub fn spawnShell(self: *App, pane: glyphwire.PaneHandle) void {
        const pp = self.pane_procs orelse return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pp.shellCwd(pane, &buf);
        _ = pp.spawnShell(pane, cwd) catch |err| {
            std.log.err("glyphwire-host: spawning a shell in pane {d} failed: {t}", .{ pane, err });
        };
    }

    fn softMin(a: ?f64, b: ?f64) ?f64 {
        const x = a orelse return b;
        const y = b orelse return a;
        return @min(x, y);
    }
};
