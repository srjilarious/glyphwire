// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The SDL3 window and its OpenGL context. Nothing above this file needs
//! to know which windowing library is underneath.

const std = @import("std");
const sdl = @import("sdl3");
const stbi = @import("zstbi");
const core = @import("core.zig");

/// Logs SDL's error string alongside the Zig error being returned. SDL
/// reports failures through a thread-local string rather than a code, so
/// without this the error is just `error.SdlCreateWindowFailed` with no
/// hint as to why.
pub fn sdlError(err: anyerror) anyerror {
    std.log.err("SDL3: {s}", .{sdl.SDL_GetError()});
    return err;
}

/// What `Window.setClipboardOffer` hands SDL: the MIME names (an array
/// of C strings, as `SDL_SetClipboardData` wants them) and each one's
/// bytes, all owned here until SDL calls `cleanup`.
const ClipboardOffer = struct {
    allocator: std.mem.Allocator,
    mimes: []?[*:0]const u8,
    entries: []Window.MimeData,
    /// How many of `entries` hold allocations, for a `create` that
    /// failed partway.
    filled: usize = 0,

    fn create(allocator: std.mem.Allocator, src: []const Window.MimeData) !*ClipboardOffer {
        const self = try allocator.create(ClipboardOffer);
        self.* = .{ .allocator = allocator, .mimes = &.{}, .entries = &.{} };
        errdefer self.destroy();
        self.mimes = try allocator.alloc(?[*:0]const u8, src.len);
        @memset(self.mimes, null);
        self.entries = try allocator.alloc(Window.MimeData, src.len);
        for (src, 0..) |s, i| {
            const mime = try allocator.dupeSentinel(u8, s.mime, 0);
            const data = allocator.dupe(u8, s.data) catch |err| {
                allocator.free(mime);
                return err;
            };
            self.entries[i] = .{ .mime = mime, .data = data };
            self.mimes[i] = mime.ptr;
            self.filled = i + 1;
        }
        return self;
    }

    fn destroy(self: *ClipboardOffer) void {
        for (self.entries[0..self.filled]) |e| {
            self.allocator.free(e.mime);
            self.allocator.free(e.data);
        }
        self.allocator.free(self.entries);
        self.allocator.free(self.mimes);
        self.allocator.destroy(self);
    }

    fn callback(userdata: ?*anyopaque, mime_type: [*c]const u8, size: [*c]usize) callconv(.c) ?*const anyopaque {
        const self: *ClipboardOffer = @ptrCast(@alignCast(userdata orelse return null));
        if (mime_type == null) return null;
        const want = std.mem.span(mime_type);
        for (self.entries) |e| {
            if (!std.mem.eql(u8, e.mime, want)) continue;
            size.* = e.data.len;
            return e.data.ptr;
        }
        return null;
    }

    fn cleanup(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ClipboardOffer = @ptrCast(@alignCast(userdata orelse return));
        self.destroy();
    }
};

pub const Window = struct {
    allocator: std.mem.Allocator,
    handle: *sdl.SDL_Window,
    gl_context: sdl.SDL_GLContext,
    /// Whether `gl_context` is this window's to destroy. The first window
    /// creates the one GL context every window draws with; later ones
    /// (`createShared`) borrow it, so textures, glyph atlases and vertex
    /// arrays are the same objects in every window.
    owns_context: bool = true,
    close_requested: bool = false,
    clipboard_buf: std.ArrayList(u8) = .empty,
    /// Whether `SDL_StartTextInput` succeeded, so `destroy` knows whether
    /// there is anything to stop.
    text_input_active: bool = false,

    /// `text_input` arms SDL's text-input machinery on the window, which
    /// is what makes `SDL_EVENT_TEXT_INPUT` and the IME composition events
    /// arrive at all. See `InputOptions.textInput`.
    pub fn create(
        allocator: std.mem.Allocator,
        title: [:0]const u8,
        options: core.EngineInitOptions,
        text_input: bool,
    ) !*Window {
        const handle = try createHandle(title, options);
        errdefer sdl.SDL_DestroyWindow(handle);

        const gl_context = sdl.SDL_GL_CreateContext(handle) orelse
            return sdlError(error.SdlCreateContextFailed);
        errdefer _ = sdl.SDL_GL_DestroyContext(gl_context);

        if (!sdl.SDL_GL_MakeCurrent(handle, gl_context)) return sdlError(error.SdlMakeCurrentFailed);

        const window = try allocator.create(Window);
        window.* = .{
            .allocator = allocator,
            .handle = handle,
            .gl_context = gl_context,
        };
        window.startTextInput(text_input);
        return window;
    }

    /// A further window drawing with `first`'s GL context rather than one
    /// of its own: same pixel format, so the context can be made current
    /// on either. Leaves the context current on whichever window it was.
    pub fn createShared(
        allocator: std.mem.Allocator,
        title: [:0]const u8,
        options: core.EngineInitOptions,
        text_input: bool,
        first: *const Window,
    ) !*Window {
        const handle = try createHandle(title, options);
        errdefer sdl.SDL_DestroyWindow(handle);

        const window = try allocator.create(Window);
        window.* = .{
            .allocator = allocator,
            .handle = handle,
            .gl_context = first.gl_context,
            .owns_context = false,
        };
        window.startTextInput(text_input);
        return window;
    }

    fn createHandle(title: [:0]const u8, options: core.EngineInitOptions) !*sdl.SDL_Window {
        var flags: sdl.SDL_WindowFlags = sdl.SDL_WINDOW_OPENGL | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        if (options.resizable) flags |= sdl.SDL_WINDOW_RESIZABLE;
        if (options.fullscreen) flags |= sdl.SDL_WINDOW_FULLSCREEN;

        const handle = sdl.SDL_CreateWindow(title.ptr, options.windowSize.x, options.windowSize.y, flags) orelse
            return sdlError(error.SdlCreateWindowFailed);
        _ = sdl.SDL_SetWindowMinimumSize(handle, 400, 400);
        return handle;
    }

    /// Makes the shared GL context draw into this window.
    pub fn makeCurrent(self: *Window) void {
        if (!sdl.SDL_GL_MakeCurrent(self.handle, self.gl_context)) {
            std.log.warn("SDL_GL_MakeCurrent failed: {s}", .{sdl.SDL_GetError()});
        }
    }

    /// SDL's id for this window, what its events carry.
    pub fn id(self: *const Window) sdl.SDL_WindowID {
        return sdl.SDL_GetWindowID(self.handle);
    }

    /// Raises the window and asks the window manager for the keyboard.
    /// Takes the window off the screen without destroying it: the first
    /// window owns the GL context every other one draws with, so when the
    /// user closes it while others stay, it is hidden instead.
    pub fn hide(self: *Window) void {
        if (!sdl.SDL_HideWindow(self.handle)) std.log.warn("SDL_HideWindow failed: {s}", .{sdl.SDL_GetError()});
    }

    pub fn raise(self: *Window) void {
        _ = sdl.SDL_RaiseWindow(self.handle);
    }

    fn startTextInput(window: *Window, text_input: bool) void {
        if (text_input) {
            // Failing here costs typed text and IME support but leaves a
            // perfectly usable window, so warn rather than abort startup.
            if (sdl.SDL_StartTextInput(window.handle)) {
                window.text_input_active = true;
            } else {
                std.log.warn("SDL_StartTextInput failed, typed text will be unavailable: {s}", .{sdl.SDL_GetError()});
            }
        }
    }

    /// Destroys the window, and the GL context with it when it owns it --
    /// so the first window goes last (`Engine.deinit`).
    pub fn destroy(self: *Window) void {
        self.clipboard_buf.deinit(self.allocator);
        if (self.text_input_active) _ = sdl.SDL_StopTextInput(self.handle);
        if (self.owns_context) {
            // Unbind before destroying: the context is still current here,
            // and some drivers object to having the current context pulled
            // out from under them.
            _ = sdl.SDL_GL_MakeCurrent(self.handle, null);
            _ = sdl.SDL_GL_DestroyContext(self.gl_context);
        }
        sdl.SDL_DestroyWindow(self.handle);
        self.allocator.destroy(self);
    }

    pub fn swapBuffers(self: *Window) void {
        _ = sdl.SDL_GL_SwapWindow(self.handle);
    }

    pub fn shouldClose(self: *const Window) bool {
        return self.close_requested;
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        _ = sdl.SDL_SetWindowTitle(self.handle, title.ptr);
    }

    /// Borderless fullscreen on the window's display (SDL3's default
    /// with no exclusive mode set: no video mode switch), or back to the
    /// windowed size it had. The WM may apply it a frame or more later;
    /// the resize then arrives like any other.
    pub fn setFullscreen(self: *Window, on: bool) void {
        if (!sdl.SDL_SetWindowFullscreen(self.handle, on)) {
            std.log.warn("SDL_SetWindowFullscreen({}) failed: {s}", .{ on, sdl.SDL_GetError() });
        }
    }

    /// Whether the window is fullscreen now, read back from SDL so a WM
    /// that refused (or left fullscreen on its own) is reflected.
    pub fn isFullscreen(self: *const Window) bool {
        return (sdl.SDL_GetWindowFlags(self.handle) & sdl.SDL_WINDOW_FULLSCREEN) != 0;
    }

    pub fn setSize(self: *Window, width: i32, height: i32) void {
        _ = sdl.SDL_SetWindowSize(self.handle, width, height);
    }

    pub fn getSize(self: *Window) core.Vec2I {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = sdl.SDL_GetWindowSize(self.handle, &w, &h);
        return .{ .x = @intCast(w), .y = @intCast(h) };
    }

    pub fn getFramebufferSize(self: *Window) core.Vec2I {
        var w: c_int = 0;
        var h: c_int = 0;
        _ = sdl.SDL_GetWindowSizeInPixels(self.handle, &w, &h);
        return .{ .x = @intCast(w), .y = @intCast(h) };
    }

    /// Sets the window icon from decoded RGBA8 pixels.
    pub fn setIcon(self: *Window, image: *const stbi.Image) void {
        const surface = sdl.SDL_CreateSurfaceFrom(
            @intCast(image.width),
            @intCast(image.height),
            sdl.SDL_PIXELFORMAT_RGBA32,
            image.data.ptr,
            @intCast(image.bytes_per_row),
        ) orelse {
            std.log.warn("SDL_CreateSurfaceFrom failed: {s}", .{sdl.SDL_GetError()});
            return;
        };
        // The surface borrows `image.data`; SDL copies what it needs out of
        // it during SetWindowIcon, so destroying it here is safe.
        defer sdl.SDL_DestroySurface(surface);

        if (!sdl.SDL_SetWindowIcon(self.handle, surface)) {
            std.log.warn("SDL_SetWindowIcon failed: {s}", .{sdl.SDL_GetError()});
        }
    }

    pub fn setClipboardString(self: *Window, text: [:0]const u8) void {
        _ = self;
        if (!sdl.SDL_SetClipboardText(text.ptr)) {
            std.log.warn("SDL_SetClipboardText failed: {s}", .{sdl.SDL_GetError()});
        }
    }

    /// One MIME type the clipboard offers and the bytes behind it.
    pub const MimeData = struct {
        mime: [:0]const u8,
        data: []const u8,
    };

    /// Takes the OS clipboard with several MIME types at once (a file
    /// copy is `text/uri-list` and its desktop variants beside the plain
    /// text). Everything is copied into one block that SDL frees through
    /// `offerCleanup` when the clipboard changes hands, since the paste
    /// may be asked for long after this returns.
    pub fn setClipboardOffer(self: *Window, entries: []const MimeData) void {
        const offer = ClipboardOffer.create(self.allocator, entries) catch |err| {
            std.log.warn("clipboard offer: {t}", .{err});
            return;
        };
        if (!sdl.SDL_SetClipboardData(ClipboardOffer.callback, ClipboardOffer.cleanup, offer, @ptrCast(offer.mimes.ptr), offer.mimes.len)) {
            std.log.warn("SDL_SetClipboardData failed: {s}", .{sdl.SDL_GetError()});
            offer.destroy();
        }
    }

    /// The OS clipboard's bytes for `mime`, or null when it offers none.
    /// Caller owns the result.
    pub fn getClipboardMime(self: *Window, alloc: std.mem.Allocator, mime: [:0]const u8) ?[]u8 {
        _ = self;
        if (!sdl.SDL_HasClipboardData(mime.ptr)) return null;
        var size: usize = 0;
        const raw = sdl.SDL_GetClipboardData(mime.ptr, &size) orelse return null;
        defer sdl.SDL_free(raw);
        const bytes: [*]const u8 = @ptrCast(raw);
        return alloc.dupe(u8, bytes[0..size]) catch null;
    }

    pub fn getClipboardString(self: *Window) ?[]const u8 {
        const text = sdl.SDL_GetClipboardText() orelse return null;
        defer sdl.SDL_free(text);

        const slice = std.mem.span(text);
        self.clipboard_buf.clearRetainingCapacity();
        self.clipboard_buf.appendSlice(self.allocator, slice) catch return null;
        return self.clipboard_buf.items;
    }

    pub fn setTextInputArea(self: *Window, x: i32, y: i32, width: i32, height: i32, cursor: i32) void {
        var rect = sdl.SDL_Rect{ .x = x, .y = y, .w = width, .h = height };
        if (!sdl.SDL_SetTextInputArea(self.handle, &rect, cursor)) {
            std.log.warn("SDL_SetTextInputArea failed: {s}", .{sdl.SDL_GetError()});
        }
    }
};
