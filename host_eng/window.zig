// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Window metrics for the SDL3 backend. `Engine` owns one of these as
//! `eng.window_state` and refreshes it whenever SDL reports a resize,
//! pixel-size or display-scale change.

const core = @import("core.zig");

const sdl_window = @import("platform_sdl.zig");

pub const WindowState = struct {
    /// OS window size in screen coordinates. On non-HiDPI displays this
    /// equals `framebuffer_size`. On HiDPI it is smaller because the OS
    /// uses logical coordinates for window placement and cursor reporting.
    window_size: core.Vec2I,
    /// Actual framebuffer dimensions in pixels. This is what OpenGL sees
    /// and what you should use for GL viewport calls and projection
    /// matrices.
    framebuffer_size: core.Vec2I,
    /// Ratio of framebuffer pixels to OS window screen coordinates
    /// (`framebuffer_size / window_size`). Use this to convert cursor
    /// positions (which SDL reports in window screen coordinates) to
    /// framebuffer pixels for correct mouse-to-logical mapping on HiDPI.
    scale_factor: core.Vec2F,
    /// Set by `Engine.pollEvents` when SDL reports a resize / pixel-size /
    /// display-scale change. Cleared by `Engine.refreshWindowState` after
    /// it rebuilds the viewport.
    resized: bool = false,
    /// Whether the OS window currently has keyboard focus, tracked from
    /// SDL's focus events. Assumed true until told otherwise: a window
    /// that has just been created and shown normally has it, and SDL does
    /// not always send a gained event for that first focus.
    focused: bool = true,
    /// Set by `Engine.pollEvents` when another program took the OS
    /// clipboard (never for our own writes). The host clears it once it
    /// has read the new contents.
    clipboard_changed: bool = false,

    /// Initialises state from the current window metrics.
    pub fn init(window: *sdl_window.Window) WindowState {
        var state: WindowState = .{
            .window_size = .{ .x = 0, .y = 0 },
            .framebuffer_size = .{ .x = 0, .y = 0 },
            .scale_factor = .{ .x = 1, .y = 1 },
        };
        state.refresh(window);
        return state;
    }

    /// Re-queries window size and pixel size from SDL and recomputes
    /// `scale_factor`. `SDL_GetWindowDisplayScale` is deliberately not
    /// consulted: under Wayland fractional scaling it disagrees with the
    /// real framebuffer/window ratio, and that ratio is what every
    /// coordinate conversion here actually needs.
    pub fn refresh(self: *WindowState, window: *sdl_window.Window) void {
        self.window_size = window.getSize();
        self.framebuffer_size = window.getFramebufferSize();

        const fb_w: f32 = @floatFromInt(self.framebuffer_size.x);
        const fb_h: f32 = @floatFromInt(self.framebuffer_size.y);
        const win_w: f32 = @floatFromInt(self.window_size.x);
        const win_h: f32 = @floatFromInt(self.window_size.y);
        self.scale_factor = .{
            .x = if (win_w > 0) fb_w / win_w else 1.0,
            .y = if (win_h > 0) fb_h / win_h else 1.0,
        };
    }

    /// Returns a `RectI` covering the entire framebuffer (origin at 0,0).
    pub fn framebufferRect(self: *const WindowState) core.RectI {
        return .{ .l = 0, .t = 0, .r = self.framebuffer_size.x, .b = self.framebuffer_size.y };
    }
};
