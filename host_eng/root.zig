// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl3");
const core = @import("core.zig");

const input_mod = @import("input.zig");
const platform_mod = @import("platform_sdl.zig");
const window_mod = @import("window.zig");
const wayland_drag_mod = @import("wayland_drag.zig");
const drag_image_mod = @import("drag_image.zig");

pub const gl = core.gl;
pub const zopengl = core.zopengl;
pub const zmath = core.zmath;
pub const stbi = core.stbi;
pub const renderer = core.renderer;
pub const shaders = core.shaders;
pub const resources = core.resources;
pub const system = core.system;
pub const ziglua = core.ziglua;

pub const Texture = core.Texture;
pub const ManagedTexture = core.ManagedTexture;
pub const ManagedShader = core.ManagedShader;
pub const Vec2I = core.Vec2I;
pub const Vec2F = core.Vec2F;
pub const RectI = core.RectI;
pub const RectF = core.RectF;
pub const Color = core.Color;
pub const Color8 = core.Color8;
pub const Viewport = core.Viewport;
pub const ScalePolicy = core.ScalePolicy;
pub const WindowState = window_mod.WindowState;
pub const AppMetadata = core.AppMetadata;
pub const InputOptions = core.InputOptions;
pub const EngineOptions = core.EngineOptions;
pub const EngineInitOptions = core.EngineInitOptions;

/// Input types and the platform window handle. `Key` / `MouseButton` are
/// this backend's own enums and `Window` wraps an `SDL_Window`. Callers
/// name keys as `host_eng.input.Key.escape`, mouse buttons as
/// `host_eng.input.MouseButton`.
pub const input = struct {
    pub const Window = platform_mod.Window;
    pub const Key = input_mod.Key;
    pub const MouseButton = input_mod.MouseButton;
    pub const Keyboard = input_mod.Keyboard;
    pub const KeyRepeat = input_mod.KeyRepeat;
    pub const Mouse = input_mod.Mouse;
    pub const InputManager = input_mod.InputManager;
};

/// Dragging out of the window into other programs (Wayland only), and
/// the card drawn under the pointer while it happens.
pub const drag_out = struct {
    pub const DragSource = wayland_drag_mod.DragSource;
    pub const DragOptions = wayland_drag_mod.DragOptions;
    pub const IconImage = wayland_drag_mod.IconImage;
    pub const image = drag_image_mod;
};

const ResourceManager = core.resources.ResourceManager;

fn glProcAddress(proc_name: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const ptr = sdl.SDL_GL_GetProcAddress(proc_name);
    return @ptrCast(ptr);
}

pub fn AppRunner(comptime AppData: type, comptime engOpts: EngineOptions) type {
    return struct {
        pub const Engine = EngineType(engOpts);

        engine: *Engine,
        alloc: std.mem.Allocator,
        lag: f64 = 0,
        currTime: f64 = 0,
        /// `redrawOnDemand` only: cleared once the first frame has been
        /// drawn. The idle wait at the top of `gameLoopCore` is skipped
        /// until then so startup always paints one frame without waiting
        /// on an OS event.
        drew_once: bool = false,

        const UpdateStepMs = 1000.0 / engOpts.updateStepHz;
        const Self = @This();

        pub fn init(
            title: [:0]const u8,
            alloc: std.mem.Allocator,
            engInitOpts: EngineInitOptions,
        ) !*Self {
            const runner = try alloc.create(Self);
            errdefer alloc.destroy(runner);
            runner.* = .{
                .engine = try Engine.init(title, alloc, engInitOpts),
                .alloc = alloc,
                .currTime = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS())) / 1_000_000.0,
            };
            return runner;
        }

        pub fn deinit(self: *Self) void {
            self.engine.deinit();
            self.alloc.destroy(self);
        }

        /// Upper bound on the simulated time a single iteration will try to
        /// catch up on, in `redrawOnDemand` mode. Without it, a loop that
        /// blocked for seconds waiting on an event would then run hundreds
        /// of fixed update steps in one burst.
        const MaxCatchupMs = 100.0;

        pub fn gameLoopCore(self: *Self, app: *AppData) bool {
            // Optional frame-timing hooks: an `AppData` that declares them
            // (glyphwire-host does -- see `host/profiler.zig`) gets the
            // per-iteration boundary plus the `waitEvents` / `swapBuffers`
            // durations the loop is the only place that can measure. Any
            // other app compiles these out entirely.
            const prof = comptime @hasDecl(AppData, "profileFrameStart");
            if (comptime prof) app.profileFrameStart();

            if (comptime engOpts.redrawOnDemand) {
                if (self.drew_once) {
                    // Idle until an OS event arrives, `Engine.wakeEventLoop`
                    // is called from another thread, or the app's own
                    // timeout elapses (a blinking caret, a pending
                    // screenshot, a held key's next typematic repeat).
                    // The app is handed the engine because that timeout
                    // is usually a deadline on engine state -- the
                    // keyboard's repeat schedule, say.
                    if (comptime prof) {
                        if (app.profileActive()) {
                            const t0 = app.profileNow();
                            self.engine.waitEvents(self.idleTimeoutMs(app));
                            app.profileWait(t0);
                        } else {
                            self.engine.waitEvents(self.idleTimeoutMs(app));
                        }
                    } else {
                        self.engine.waitEvents(self.idleTimeoutMs(app));
                    }
                }
            }

            const new_time = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS())) / 1_000_000.0;
            var delta = new_time - self.currTime;
            self.currTime = new_time;
            if (comptime engOpts.redrawOnDemand) {
                if (delta > MaxCatchupMs) delta = MaxCatchupMs;
            }
            self.lag += delta;

            self.engine.pollEvents();
            // An app with a `windowCloseRequested` hook answers every
            // window's close button, the first window's included
            // (glyphwire-host asks what to do with the panes, and may hand
            // the main role to another window). Without one, closing the
            // first window ends the loop (`gameLoop`). Quitting the whole
            // app (`quit_requested`) is never the hook's.
            if (comptime @hasDecl(AppData, "windowCloseRequested")) {
                for (self.engine.slots.items) |*slot| {
                    if (!slot.window.close_requested) continue;
                    slot.window.close_requested = false;
                    app.windowCloseRequested(self.engine, slot.id);
                }
            }
            for (self.engine.slots.items) |slot| {
                if (slot.hidden) continue;
                self.selectWindow(app, slot.id);
                self.engine.refreshWindowState();
            }

            // The keyboard's repeat clock runs on wall time, read after the
            // drain so no event it just took is stamped later than "now",
            // and shared by every tick below: the catch-up ticks simulate
            // time *before* those events landed, so stepping the clock
            // through them would hold a fresh press for the idle time
            // ahead of it. See `Keyboard.pressed_at_ms`.
            const input_now_ms = @as(f64, @floatFromInt(sdl.SDL_GetTicksNS())) / 1_000_000.0;
            while (self.lag > UpdateStepMs) {
                self.lag -= UpdateStepMs;
                // Each window's tick in turn, with its own input. An app
                // with a `windowSelected` hook keeps per-window state of
                // its own and swaps it in there.
                var i: usize = 0;
                while (i < self.engine.slots.items.len) : (i += 1) {
                    self.selectWindow(app, self.engine.slots.items[i].id);
                    self.engine.inputs.update(self.engine.window, self.engine.window_state.scale_factor, &self.engine.viewport, input_now_ms);
                    const keep_running = app.update(self.engine, UpdateStepMs);
                    self.engine.inputs.finishTick();
                    if (!keep_running) return false;
                }
            }

            var i: usize = 0;
            while (i < self.engine.slots.items.len) : (i += 1) {
                if (self.engine.slots.items[i].hidden) continue;
                self.selectWindow(app, self.engine.slots.items[i].id);
                if (comptime engOpts.redrawOnDemand) {
                    if (self.drew_once and !app.needsRedraw(self.engine)) continue;
                }
                app.render(self.engine);
                if (comptime prof) {
                    if (app.profileActive()) {
                        const t0 = app.profileNow();
                        self.engine.window.swapBuffers();
                        app.profileSwap(t0);
                    } else {
                        self.engine.window.swapBuffers();
                    }
                } else {
                    self.engine.window.swapBuffers();
                }
            }
            self.selectWindow(app, Engine.primary_window);
            self.drew_once = true;
            return true;
        }

        /// Puts window `id`'s state into the engine (`Engine.selectWindow`)
        /// and tells the app, when it keeps per-window state of its own.
        fn selectWindow(self: *Self, app: *AppData, id: Engine.WindowId) void {
            if (self.engine.active_window == id) return;
            self.engine.selectWindow(id);
            if (comptime @hasDecl(AppData, "windowSelected")) app.windowSelected(self.engine, id);
        }

        /// The shortest wait any window's app state asks for (see
        /// `idleTimeoutMs`), each asked with its own window selected.
        fn idleTimeoutMs(self: *Self, app: *AppData) ?f64 {
            var wait: ?f64 = null;
            for (self.engine.slots.items) |slot| {
                self.selectWindow(app, slot.id);
                const w = app.idleTimeoutMs(self.engine) orelse continue;
                wait = if (wait) |cur| @min(cur, w) else w;
            }
            self.selectWindow(app, Engine.primary_window);
            return wait;
        }

        pub fn gameLoop(self: *Self, app: *AppData) void {
            while (true) {
                const close_hooked = comptime @hasDecl(AppData, "windowCloseRequested");
                if (self.engine.quit_requested or (!close_hooked and self.engine.primaryWindow().shouldClose())) {
                    // An app that declares `holdClose` can keep the
                    // window up past a close request, to finish work it
                    // wants to show (glyphwire-host stopping its pane
                    // scopes). It then ends the loop itself, by returning
                    // false from `update`.
                    if (comptime !@hasDecl(AppData, "holdClose")) return;
                    if (!app.holdClose()) return;
                    self.engine.primaryWindow().close_requested = false;
                    self.engine.quit_requested = false;
                }
                if (!self.gameLoopCore(app)) return;
            }
        }

        pub fn run(self: *Self, app: *AppData) void {
            std.log.info("Starting SDL3 main loop...", .{});
            self.gameLoop(app);
            app.deinit();
            self.deinit();
        }
    };
}

/// Builds the engine type for a given set of compile-time options.
/// `AppRunner` instantiates one and re-exports it as `AppRunner.Engine`,
/// which is how host code normally names it.
pub fn EngineType(comptime engOpts: EngineOptions) type {
    return struct {
        // ── The selected window ──────────────────────────────────────
        //
        // `window`, `window_state`, `viewport`, `projMat` and `inputs` are
        // one OS window's own state: the *selected* window's
        // (`active_window`). Everything an app does with them (reading
        // the keyboard, drawing, sizing) is about whichever window is
        // selected, so an app written for one window works unchanged and
        // the runner selects each window in turn (`selectWindow`). The
        // other windows' state waits in `slots`.
        window: *platform_mod.Window,
        options: EngineInitOptions,
        allocator: std.mem.Allocator,
        projMat: zmath.Mat,
        window_state: WindowState,
        viewport: Viewport,
        resources: ResourceManager,
        inputs: input_mod.InputManager,
        renderer: Renderer = undefined,
        audio: void = {},
        manifest: void = {},

        /// Every open window, the first one (`primary_window`) included,
        /// in the order they opened. The selected window's entry is stale:
        /// its live state is in the fields above until another window is
        /// selected.
        slots: std.ArrayList(WindowSlot) = .empty,
        /// Which window's state is in the fields above.
        active_window: WindowId = primary_window,
        /// The app as a whole was asked to quit (`SDL_EVENT_QUIT`: a
        /// signal, the session ending), as opposed to one window's close
        /// button. `gameLoop` ends the loop on it.
        quit_requested: bool = false,
        next_window_id: WindowId = primary_window + 1,

        const Self = @This();
        pub const Renderer = renderer.Renderer(engOpts.rendererOpts);

        /// An open window, as the engine numbers them. Stable for the
        /// window's life; never reused.
        pub const WindowId = u32;
        /// The window `init` opens. Closing it ends the app (`gameLoop`).
        pub const primary_window: WindowId = 0;

        /// One window's own state while another is selected.
        pub const WindowSlot = struct {
            id: WindowId,
            window: *platform_mod.Window,
            window_state: WindowState,
            viewport: Viewport,
            projMat: zmath.Mat,
            inputs: input_mod.InputManager,
            /// Taken off the screen by `hideWindow`: neither drawn nor
            /// given events, but still ticked.
            hidden: bool = false,
        };

        pub fn init(title: [:0]const u8, allocator: std.mem.Allocator, options: EngineInitOptions) !*Self {
            if (comptime engOpts.audioOpts.enabled) @compileError("host_eng does not carry an audio engine");
            if (comptime engOpts.manifestOpts != null) @compileError("host_eng does not carry an asset manifest");
            if (comptime engOpts.inputOpts.numGamepads > 0) @compileError("host_eng does not carry gamepad support");

            if (options.appMetadata) |meta| {
                if (!sdl.SDL_SetAppMetadata(meta.name.ptr, meta.version.ptr, meta.identifier.ptr)) {
                    std.log.warn("SDL_SetAppMetadata failed: {s}", .{sdl.SDL_GetError()});
                }
            }

            // By default SDL swallows the press that activates the window
            // (Wayland, X11, Windows and macOS alike), so clicking a pane
            // from another window only raised it and a second click was
            // needed to focus that pane. Let it through: the activating
            // click is an ordinary click, pane focus and all.
            if (!sdl.SDL_SetHint(sdl.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, "1")) {
                std.log.warn("SDL_SetHint(MOUSE_FOCUS_CLICKTHROUGH) failed: {s}", .{sdl.SDL_GetError()});
            }

            // A window closing is the app's to answer, never an
            // automatic quit: glyphwire-host keeps running on its other
            // windows, and its first window may be hidden by then.
            if (!sdl.SDL_SetHint(sdl.SDL_HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0")) {
                std.log.warn("SDL_SetHint(QUIT_ON_LAST_WINDOW_CLOSE) failed: {s}", .{sdl.SDL_GetError()});
            }

            if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_EVENTS)) return platform_mod.sdlError(error.SdlInitFailed);
            errdefer sdl.SDL_Quit();

            const gl_major: c_int, const gl_minor: c_int = if (builtin.target.os.tag == .emscripten)
                .{ 2, 0 }
            else
                .{ 4, 5 };

            if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MAJOR_VERSION, gl_major)) return platform_mod.sdlError(error.SdlGlAttributeFailed);
            if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MINOR_VERSION, gl_minor)) return platform_mod.sdlError(error.SdlGlAttributeFailed);
            if (builtin.target.os.tag == .emscripten) {
                // WebGL comes through SDL's GLES profile; the core and
                // forward-compatible flags the desktop path sets are not
                // valid there, and asking for 2.0 *core* is a contradiction
                // SDL would have had to refuse.
                if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_PROFILE_MASK, sdl.SDL_GL_CONTEXT_PROFILE_ES)) return platform_mod.sdlError(error.SdlGlAttributeFailed);
            } else {
                if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_PROFILE_MASK, sdl.SDL_GL_CONTEXT_PROFILE_CORE)) return platform_mod.sdlError(error.SdlGlAttributeFailed);
                if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_FLAGS, sdl.SDL_GL_CONTEXT_FORWARD_COMPATIBLE_FLAG)) return platform_mod.sdlError(error.SdlGlAttributeFailed);
            }
            if (!sdl.SDL_GL_SetAttribute(sdl.SDL_GL_DOUBLEBUFFER, 1)) return platform_mod.sdlError(error.SdlGlAttributeFailed);

            const window = try platform_mod.Window.create(allocator, title, options, engOpts.inputOpts.textInput);
            errdefer window.destroy();

            std.log.info("Loading OpenGL profile.", .{});
            if (builtin.target.os.tag == .emscripten) {
                try zopengl.loadEsProfile(glProcAddress, @intCast(gl_major), @intCast(gl_minor));
                try zopengl.loadEsExtension(glProcAddress, .OES_vertex_array_object);
            } else {
                try zopengl.loadCoreProfile(glProcAddress, @intCast(gl_major), @intCast(gl_minor));
            }

            const gl_version = gl.getString(gl.VERSION);
            const glsl_version = gl.getString(gl.SHADING_LANGUAGE_VERSION);
            std.log.info("GL Version: {s}", .{gl_version});
            std.log.info("GLSL Version: {s}", .{glsl_version});

            const ws = WindowState.init(window);
            const logical_size = options.logicalSize orelse ws.framebuffer_size;
            const vp = Viewport.init(logical_size, ws.framebuffer_size, options.scalePolicy);
            vp.apply();

            const fb_w: f32 = @floatFromInt(ws.framebuffer_size.x);
            const fb_h: f32 = @floatFromInt(ws.framebuffer_size.y);
            const proj_mat = if (options.logicalSize == null)
                zmath.mul(
                    zmath.scaling(engOpts.gameScale, engOpts.gameScale, 1.0),
                    zmath.orthographicOffCenterLhGl(0, fb_w, 0, fb_h, -0.1, 1000),
                )
            else
                vp.projection();

            stbi.init(std.Io.Threaded.global_single_threaded.io(), allocator);
            errdefer stbi.deinit();

            const eng = try allocator.create(Self);
            eng.* = .{
                .window = window,
                .options = options,
                .allocator = allocator,
                .projMat = proj_mat,
                .window_state = ws,
                .viewport = vp,
                .resources = ResourceManager.init(allocator),
                .inputs = input_mod.InputManager.init(engOpts.inputOpts),
                .audio = {},
                .manifest = {},
            };
            errdefer {
                eng.resources.deinit();
                allocator.destroy(eng);
            }

            eng.renderer = try Renderer.init(allocator, &eng.resources, options.renderInitOpts);
            errdefer eng.renderer.deinit();
            try eng.slots.append(allocator, eng.currentSlot());
            if (options.windowIconPath) |icon_path| {
                eng.setIconFile(icon_path) catch |err| {
                    std.log.warn("could not set window icon '{s}': {t}", .{ icon_path, err });
                };
            }
            eng.enableVSync(engOpts.vsyncEnabled);
            eng.inputs.seedMousePos();

            return eng;
        }

        pub fn deinit(self: *Self) void {
            self.renderer.deinit();
            self.resources.deinit();
            stbi.deinit();
            // The first window owns the GL context every other one draws
            // with, so it goes last.
            self.saveSelected();
            var i: usize = self.slots.items.len;
            while (i > 0) {
                i -= 1;
                if (self.slots.items[i].id == primary_window) continue;
                self.slots.items[i].window.destroy();
            }
            self.primaryWindow().destroy();
            self.slots.deinit(self.allocator);
            sdl.SDL_Quit();
            self.allocator.destroy(self);
        }

        // ── Windows ──────────────────────────────────────────────────

        /// The selected window's state, as a slot.
        fn currentSlot(self: *const Self) WindowSlot {
            return .{
                .id = self.active_window,
                .window = self.window,
                .window_state = self.window_state,
                .viewport = self.viewport,
                .projMat = self.projMat,
                .inputs = self.inputs,
            };
        }

        fn slotIndex(self: *const Self, id: WindowId) ?usize {
            for (self.slots.items, 0..) |slot, i| {
                if (slot.id == id) return i;
            }
            return null;
        }

        /// Writes the selected window's live state back into its slot.
        fn saveSelected(self: *Self) void {
            const i = self.slotIndex(self.active_window) orelse return;
            var slot = self.currentSlot();
            slot.hidden = self.slots.items[i].hidden;
            self.slots.items[i] = slot;
        }

        /// Makes window `id` the selected one: its state into the engine's
        /// fields, and the GL context drawing into it. A no-op for the
        /// window already selected or one that isn't open.
        pub fn selectWindow(self: *Self, id: WindowId) void {
            if (id == self.active_window) return;
            const next = self.slotIndex(id) orelse return;
            self.saveSelected();
            const slot = self.slots.items[next];
            self.window = slot.window;
            self.window_state = slot.window_state;
            self.viewport = slot.viewport;
            self.projMat = slot.projMat;
            self.inputs = slot.inputs;
            self.active_window = id;
            self.window.makeCurrent();
            // The GL viewport is the context's, not the window's: the
            // last window drawn left its own size there.
            self.viewport.apply();
        }

        /// The first window, whichever window is selected.
        pub fn primaryWindow(self: *Self) *platform_mod.Window {
            if (self.active_window == primary_window) return self.window;
            return self.slots.items[self.slotIndex(primary_window).?].window;
        }

        /// The ids of every open window, the first one first.
        pub fn windowIds(self: *const Self, out: []WindowId) []WindowId {
            const n = @min(out.len, self.slots.items.len);
            for (self.slots.items[0..n], 0..) |slot, i| out[i] = slot.id;
            return out[0..n];
        }

        /// Whether window `id` is open.
        pub fn hasWindow(self: *const Self, id: WindowId) bool {
            return self.slotIndex(id) != null;
        }

        /// Opens another window, `size` in screen coordinates, drawing
        /// with the first window's GL context. It doesn't take the
        /// selection: the caller selects it when it wants to draw there.
        pub fn openWindow(self: *Self, title: [:0]const u8, size: Vec2I) !WindowId {
            var opts = self.options;
            opts.windowSize = size;
            opts.fullscreen = false;
            opts.resizable = true;
            const window = try platform_mod.Window.createShared(self.allocator, title, opts, engOpts.inputOpts.textInput, self.primaryWindow());
            errdefer window.destroy();
            // Creating a window can leave the context pointing anywhere;
            // put it back on the selected one.
            self.window.makeCurrent();

            const ws = WindowState.init(window);
            const vp = Viewport.init(ws.framebuffer_size, ws.framebuffer_size, self.options.scalePolicy);
            const fw: f32 = @floatFromInt(ws.framebuffer_size.x);
            const fh: f32 = @floatFromInt(ws.framebuffer_size.y);
            var inputs = input_mod.InputManager.init(engOpts.inputOpts);
            inputs.key_debug = self.inputs.key_debug;
            const id = self.next_window_id;
            try self.slots.append(self.allocator, .{
                .id = id,
                .window = window,
                // Its first selection rebuilds the viewport for whatever
                // size the window manager actually gave it.
                .window_state = blk: {
                    var s = ws;
                    s.resized = true;
                    // Not until the window manager says so: the app sees
                    // the keyboard arrive as an edge (`FOCUS_GAINED`).
                    s.focused = false;
                    break :blk s;
                },
                .viewport = vp,
                .projMat = zmath.mul(
                    zmath.scaling(engOpts.gameScale, engOpts.gameScale, 1.0),
                    zmath.orthographicOffCenterLhGl(0, fw, 0, fh, -0.1, 1000),
                ),
                .inputs = inputs,
            });
            self.next_window_id += 1;
            return id;
        }

        /// Closes window `id`. The first window can't be closed this way
        /// (`gameLoop` ends the app instead). When `id` is selected, the
        /// first window is selected in its place.
        /// Hides window `id` (see `Window.hide`). The first window can't be
        /// closed, as it owns the GL context; this is how it goes away
        /// while others stay.
        pub fn hideWindow(self: *Self, id: WindowId) void {
            const i = self.slotIndex(id) orelse return;
            const w = if (self.active_window == id) self.window else self.slots.items[i].window;
            w.hide();
            self.slots.items[i].hidden = true;
        }

        /// Whether window `id` was hidden by `hideWindow`.
        pub fn windowHidden(self: *const Self, id: WindowId) bool {
            const i = self.slotIndex(id) orelse return false;
            return self.slots.items[i].hidden;
        }

        pub fn closeWindow(self: *Self, id: WindowId) void {
            if (id == primary_window) return;
            if (self.active_window == id) self.selectWindow(primary_window);
            const i = self.slotIndex(id) orelse return;
            const slot = self.slots.orderedRemove(i);
            slot.window.destroy();
            self.window.makeCurrent();
        }

        /// The window an event belongs to: its state and input. The
        /// selected window's lives in the engine's fields, the rest in
        /// their slots. Events with no window of their own (quit, the
        /// clipboard, a wake) belong to the first window.
        const EventTarget = struct {
            window: *platform_mod.Window,
            window_state: *WindowState,
            inputs: *input_mod.InputManager,
        };

        fn eventTarget(self: *Self, event: *const sdl.SDL_Event) EventTarget {
            const id: WindowId = blk: {
                const handle = sdl.SDL_GetWindowFromEvent(event) orelse break :blk primary_window;
                for (self.slots.items) |slot| {
                    if (slot.window.handle == handle) break :blk slot.id;
                }
                break :blk primary_window;
            };
            if (id == self.active_window) return .{ .window = self.window, .window_state = &self.window_state, .inputs = &self.inputs };
            const slot = &self.slots.items[self.slotIndex(id).?];
            return .{ .window = slot.window, .window_state = &slot.window_state, .inputs = &slot.inputs };
        }

        pub fn pollEvents(self: *Self) void {
            var event: sdl.SDL_Event = undefined;
            while (sdl.SDL_PollEvent(&event)) {
                const target = self.eventTarget(&event);
                switch (event.type) {
                    sdl.SDL_EVENT_QUIT => self.quit_requested = true,
                    sdl.SDL_EVENT_WINDOW_CLOSE_REQUESTED => target.window.close_requested = true,
                    sdl.SDL_EVENT_WINDOW_RESIZED,
                    sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
                    sdl.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
                    => target.window_state.resized = true,
                    // An event-driven key bitset latches where per-frame
                    // polling self-healed, so anything held when the window
                    // loses focus would otherwise stay down forever.
                    sdl.SDL_EVENT_WINDOW_FOCUS_LOST => {
                        target.window_state.focused = false;
                        target.inputs.clear();
                    },
                    sdl.SDL_EVENT_WINDOW_FOCUS_GAINED => target.window_state.focused = true,
                    // Our own `setClipboard*` comes back as an update too,
                    // with `owner` set: nothing new to read.
                    sdl.SDL_EVENT_CLIPBOARD_UPDATE => {
                        if (!event.clipboard.owner) target.window_state.clipboard_changed = true;
                    },
                    // `wakeEventLoop`'s nudge from another thread: its only
                    // job was to break the wait above so the loop re-checks
                    // its redraw state -- nothing to handle here.
                    sdl.SDL_EVENT_USER => {},
                    else => target.inputs.handleEvent(event),
                }
            }
        }

        /// Blocks until the next OS event, a `wakeEventLoop` nudge, or
        /// `timeout_ms` elapses (null = no timeout). Used by
        /// `gameLoopCore` only when `engOpts.redrawOnDemand` is set; the
        /// event it unblocks on is left on the queue for `pollEvents` to
        /// drain normally.
        pub fn waitEvents(self: *Self, timeout_ms: ?f64) void {
            _ = self;
            if (timeout_ms) |ms| {
                const clamped: i32 = @intFromFloat(@max(1.0, @min(ms, @as(f64, std.math.maxInt(i32)))));
                _ = sdl.SDL_WaitEventTimeout(null, clamped);
            } else {
                _ = sdl.SDL_WaitEvent(null);
            }
        }

        /// Pushes an empty user event so a loop parked in `waitEvents`
        /// wakes and re-evaluates. Safe to call from any thread (SDL's
        /// event queue is internally locked) -- the server's wake callback
        /// (see `host/main.zig`) routes through here from a connection
        /// thread.
        pub fn wakeEventLoop(self: *Self) void {
            _ = self;
            var event: sdl.SDL_Event = std.mem.zeroes(sdl.SDL_Event);
            event.type = sdl.SDL_EVENT_USER;
            _ = sdl.SDL_PushEvent(&event);
        }

        /// Sets the window icon from an encoded image (PNG or anything
        /// else stbi decodes). There is no default icon: host_eng ships no
        /// assets of its own, so a host that wants one calls this with its
        /// own image.
        pub fn setIcon(self: *Self, icon_data: *std.Io.Reader) !void {
            const encoded = try icon_data.readAlloc(self.allocator, icon_data.end);
            defer self.allocator.free(encoded);

            try self.setIconBytes(encoded);
        }

        pub fn setIconFile(self: *Self, icon_path: []const u8) !void {
            const encoded = try std.Io.Dir.cwd().readFileAlloc(
                std.Io.Threaded.global_single_threaded.io(),
                icon_path,
                self.allocator,
                .limited(16 * 1024 * 1024),
            );
            defer self.allocator.free(encoded);

            try self.setIconBytes(encoded);
        }

        fn setIconBytes(self: *Self, encoded: []const u8) !void {
            var image = try stbi.Image.loadFromMemory(encoded, 4);
            defer image.deinit();

            self.window.setIcon(&image);
        }

        pub fn enableVSync(self: *Self, enabled: bool) void {
            _ = self;
            if (!sdl.SDL_GL_SetSwapInterval(if (enabled) 1 else 0)) {
                std.log.warn("SDL_GL_SetSwapInterval failed: {s}", .{sdl.SDL_GetError()});
            }
        }

        /// Shows or hides the system cursor. Global in SDL3 rather than
        /// per-window; nothing here depends on the difference, since the
        /// engine only ever owns one window.
        pub fn showCursor(self: *Self, visible: bool) void {
            _ = self;
            _ = if (visible) sdl.SDL_ShowCursor() else sdl.SDL_HideCursor();
        }

        pub fn defaultFontAtlas(self: *Self) ?*renderer.FontAtlas {
            return self.renderer.defaultFontAtlas();
        }

        pub fn refreshWindowState(self: *Self) void {
            if (!self.window_state.resized) return;
            self.window_state.resized = false;
            self.window_state.refresh(self.window);

            if (self.options.logicalSize == null) {
                self.viewport.logical_size = self.window_state.framebuffer_size;
            }
            const fbsz = self.window_state.framebuffer_size;
            self.viewport.updateFramebufferSize(fbsz);

            gl.disable(gl.SCISSOR_TEST);
            self.renderer.clear(0, 0, 0, 1);
            self.viewport.apply();

            if (self.options.logicalSize == null) {
                const fw: f32 = @floatFromInt(self.window_state.framebuffer_size.x);
                const fh: f32 = @floatFromInt(self.window_state.framebuffer_size.y);
                self.projMat = zmath.mul(
                    zmath.scaling(engOpts.gameScale, engOpts.gameScale, 1.0),
                    zmath.orthographicOffCenterLhGl(0, fw, 0, fh, -0.1, 1000),
                );
            } else {
                self.projMat = self.viewport.projection();
            }
        }

        pub fn projection(self: *const Self) zmath.Mat {
            return self.viewport.projection();
        }

        pub fn screenProjection(self: *const Self) zmath.Mat {
            const fw: f32 = @floatFromInt(self.window_state.framebuffer_size.x);
            const fh: f32 = @floatFromInt(self.window_state.framebuffer_size.y);
            return zmath.orthographicOffCenterLhGl(0, fw, 0, fh, -0.1, 1000);
        }

        pub fn windowToFramebuffer(self: *const Self, pos: Vec2F) Vec2F {
            return .{
                .x = pos.x * self.window_state.scale_factor.x,
                .y = pos.y * self.window_state.scale_factor.y,
            };
        }

        pub fn windowToLogical(self: *const Self, pos: Vec2F) ?Vec2F {
            return self.viewport.framebufferToLogical(self.windowToFramebuffer(pos));
        }
    };
}
