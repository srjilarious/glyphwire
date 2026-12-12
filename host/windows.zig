// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! glyphwire-host's windows: one OS window per tree of the session's pane
//! forest (`core.TreeHandle`).
//!
//! The main window shows the root tree, which holds the root pane and its
//! shell; closing it quits the host, as it always has. A window manager
//! (gmux) can move panes into a tree of their own (`create_tree`), and
//! the host opens a window for each such tree and closes it when the tree
//! goes. Nothing on the wire names a window: which OS window shows which
//! tree, and where it sits, is the host's alone.
//!
//! **One window at a time.** The engine keeps one window's state in its
//! fields (`Engine.selectWindow`) and the runner updates and draws each
//! window in turn. The host does the same with what it keeps per window,
//! a `View`: `App.windowSelected` points `App.view` and `App.panes` at
//! the selected window's, swaps its grid size into `geometry`, and tells
//! the server which tree a pointer cell now belongs to
//! (`Server.setPointerTree`). Everything else the host keeps (the
//! keyboard's repeat state, the selection, the dialogs) is one per host,
//! because there is one keyboard and one focused pane.
//!
//! **Focus follows the OS.** The session has one focused pane. When the
//! window manager gives the keyboard to another window, the host focuses
//! the pane that window last had focused, so typing goes where the user
//! is looking (`followOsFocus`).
//!
//! **Closing a window.** The close button on a tree's window doesn't close
//! it: the panes in it belong to the manager, and so do their programs.
//! The host asks the user what to do (`ClosePrompt`) -- move the panes
//! into the main window, or close them -- and passes the answer to the
//! manager (`close_tree_request`), which edits its trees and destroys the
//! tree. The window closes when the tree has gone (`syncTrees`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const listcursor = @import("listcursor");

const app_mod = @import("app.zig");
const geometry = @import("geometry.zig");
const modal_list = @import("modal_list.zig");
const panes_mod = @import("panes.zig");
const window_title_mod = @import("window_title.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;

/// What the host keeps per OS window. Heap-allocated, so `App.view` and
/// `App.panes` can point into it across `views` growing.
pub const View = struct {
    /// The engine's id for the window.
    id: Engine.WindowId,
    /// The pane tree the window shows.
    tree: glyphwire.TreeHandle,
    /// The window's divider bands and the divider drag in it.
    panes: panes_mod.Panes,
    /// The window's grid as last committed, in cells. Lives in
    /// `geometry.grid_cols` / `grid_rows` while the window is selected.
    grid: geometry.GridSize,
    /// A resize still settling (`WindowSizing.syncWindowSize`).
    pending_grid: ?geometry.GridSize = null,
    pending_elapsed_ms: f64 = 0,
    /// The OS window title, following the pane this window last had
    /// focused.
    window_title: window_title_mod.WindowTitle = .{},
    /// The last drawn frame's fingerprint (`App.needsRedraw`). Null until
    /// the window has drawn once.
    redraw_prev: ?app_mod.RedrawSig = null,
    /// The pane in this window that last had the keyboard: what gets it
    /// back when the OS gives this window the keyboard.
    last_focused: ?glyphwire.PaneHandle = null,
    /// The OS window's own keyboard focus as of the last frame, so the
    /// edge is what `followOsFocus` acts on.
    os_focused: bool = true,
};

/// Opens a window for every tree that has none, and closes the window of
/// every tree that has gone. Runs on the main window's tick, so the
/// window being closed is never the selected one.
pub fn syncTrees(app: *App, eng: *Engine) void {
    const server = app.server;
    const gen = server.session.trees_gen.load(.monotonic);
    if (gen == app.trees_gen_seen) return;
    app.trees_gen_seen = gen;

    var trees_buf: [32]glyphwire.TreeHandle = undefined;
    const trees, const sizes = blk: {
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        const trees = server.session.extraTrees(&trees_buf);
        var sizes: [32]geometry.GridSize = undefined;
        for (trees, 0..) |t, i| {
            const pt = server.session.trees.get(t).?;
            sizes[i] = .{ .cols = pt.cols, .rows = pt.rows };
        }
        break :blk .{ trees, sizes };
    };

    // Gone first, so a tree replaced within one frame can't briefly have
    // two windows.
    var i: usize = app.views.items.len;
    while (i > 0) {
        i -= 1;
        const v = app.views.items[i];
        if (v.tree == glyphwire.root_tree_handle or v.tree == no_tree) continue;
        if (contains(trees, v.tree)) continue;
        // The main window was closed, and the window manager emptied this
        // tree into the root one (its panes moved, or the main window's
        // went and these took their place): this window becomes the main
        // one where it stands, rather than closing.
        if (app.main_handoff) {
            app.main_handoff = false;
            takeOverMain(app, eng, v);
            continue;
        }
        closeView(app, eng, i);
    }
    for (trees, 0..) |t, n| {
        if (viewFor(app, t) != null) continue;
        openView(app, eng, t, sizes[n]) catch |err| {
            std.log.err("glyphwire-host: opening a window for pane tree {d} failed: {t}", .{ t, err });
        };
    }
}

/// The tree of a view that shows none: the first window, hidden once
/// another took over as main (it owns the GL context, so it can't close).
pub const no_tree: glyphwire.TreeHandle = @enumFromInt(std.math.maxInt(u32));

/// `v`'s window shows the root tree from now on, in place of the window
/// that did. That one goes: closed, or hidden if it is the first window.
/// The root tree is resized to `v`'s grid, which the window sizing would
/// otherwise see as already committed.
fn takeOverMain(app: *App, eng: *Engine, v: *View) void {
    if (viewFor(app, glyphwire.root_tree_handle)) |old| {
        if (app.close_prompt.tree == old.tree) app.close_prompt.dismiss();
        if (old.id == Engine.primary_window) {
            eng.hideWindow(old.id);
            old.tree = no_tree;
            old.panes.deinit();
            old.panes = .{ .app = app, .tree = no_tree };
        } else {
            for (app.views.items, 0..) |x, n| {
                if (x == old) {
                    closeView(app, eng, n);
                    break;
                }
            }
        }
    }
    std.log.info("glyphwire-host: pane tree {d}'s window is the main window now", .{v.tree});
    if (app.close_prompt.tree == v.tree) app.close_prompt.dismiss();
    v.tree = glyphwire.root_tree_handle;
    v.panes.deinit();
    v.panes = .{ .app = app, .tree = glyphwire.root_tree_handle };
    v.redraw_prev = null;
    app.server.reportTreeResize(app.alloc, glyphwire.root_tree_handle, v.grid.cols, v.grid.rows) catch |err| {
        std.log.err("glyphwire-host: resizing the root tree for its new window failed: {t}", .{err});
    };
    app.invalidate();
}

fn contains(trees: []const glyphwire.TreeHandle, tree: glyphwire.TreeHandle) bool {
    for (trees) |t| {
        if (t == tree) return true;
    }
    return false;
}

/// The view showing `tree`, if one is open.
pub fn viewFor(app: *App, tree: glyphwire.TreeHandle) ?*View {
    for (app.views.items) |v| {
        if (v.tree == tree) return v;
    }
    return null;
}

/// The view of engine window `id`.
pub fn viewOf(app: *App, id: Engine.WindowId) ?*View {
    for (app.views.items) |v| {
        if (v.id == id) return v;
    }
    return null;
}

/// A new view, not yet in `app.views`.
pub fn createView(app: *App, id: Engine.WindowId, tree: glyphwire.TreeHandle, grid: geometry.GridSize) !*View {
    const v = try app.alloc.create(View);
    v.* = .{
        .id = id,
        .tree = tree,
        .panes = .{ .app = app, .tree = tree },
        .grid = grid,
    };
    return v;
}

fn openView(app: *App, eng: *Engine, tree: glyphwire.TreeHandle, grid: geometry.GridSize) !void {
    // The tree's own size, so a pane torn out of the main window keeps
    // its shape. In screen coordinates: the framebuffer is bigger by the
    // display scale on a HiDPI screen.
    const scale = eng.window_state.scale_factor;
    const fb_w = @as(f32, @floatFromInt(@as(i32, @intCast(grid.cols)) * geometry.cell_w + 2 * geometry.content_pad_px));
    const fb_h = @as(f32, @floatFromInt(@as(i32, @intCast(grid.rows)) * geometry.cell_h));
    const size: @import("host_eng").Vec2I = .{
        .x = @intFromFloat(@ceil(fb_w / @max(scale.x, 0.01))),
        .y = @intFromFloat(@ceil(fb_h / @max(scale.y, 0.01))),
    };
    const id = try eng.openWindow(window_title_mod.app_name, size);
    errdefer eng.closeWindow(id);
    const v = try createView(app, id, tree, grid);
    errdefer app.alloc.destroy(v);
    try app.views.append(app.alloc, v);
    std.log.info("glyphwire-host: opened a window for pane tree {d}", .{tree});
}

fn closeView(app: *App, eng: *Engine, index: usize) void {
    const v = app.views.orderedRemove(index);
    if (app.close_prompt.tree == v.tree) app.close_prompt.dismiss();
    std.log.info("glyphwire-host: closing the window of pane tree {d}", .{v.tree});
    eng.closeWindow(v.id);
    v.panes.deinit();
    app.alloc.destroy(v);
}

/// Frees every view (the host is quitting; the engine closes the
/// windows).
pub fn deinitViews(app: *App) void {
    for (app.views.items) |v| {
        v.panes.deinit();
        app.alloc.destroy(v);
    }
    app.views.deinit(app.alloc);
}

/// Keeps `view.last_focused` up to date, and moves the session's focus
/// into this window when the OS has just given it the keyboard. Runs on
/// each window's own tick.
pub fn followOsFocus(app: *App, eng: *Engine) void {
    const v = app.view;
    const server = app.server;
    const gained = eng.window_state.focused and !v.os_focused;
    v.os_focused = eng.window_state.focused;

    const focused_pane, const in_this_tree, const first = blk: {
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        const focused = server.session.focusedPaneHandle();
        const here = server.session.focusedTree() == v.tree and !server.session.isOverlayPane(focused);
        // The pane to fall back on, should this window have none on
        // record: any mapped pane of its tree.
        var any: ?glyphwire.PaneHandle = null;
        var it = server.session.panes.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.mapped or e.value_ptr.tree != v.tree) continue;
            if (server.session.isOverlayPane(e.key_ptr.*)) continue;
            any = e.key_ptr.*;
            break;
        }
        break :blk .{ focused, here, any };
    };
    if (in_this_tree) v.last_focused = focused_pane;
    if (!gained or in_this_tree) return;

    const target = v.last_focused orelse first orelse return;
    server.focusPane(app.alloc, target) catch {};
    // A stale record (the pane left this window) falls back to any pane
    // still here.
    const landed = blk: {
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        break :blk server.session.focusedPaneHandle() == target;
    };
    if (!landed) if (first) |f| server.focusPane(app.alloc, f) catch {};
    app.invalidate();
}

/// The title for this window: the program on screen in its pane that
/// last had focus, or the focused pane when that is in this window.
pub fn titlePane(app: *App) ?glyphwire.PaneHandle {
    const v = app.view;
    const server = app.server;
    if (server.session.focusedTree() == v.tree) return server.session.focusedPaneHandle();
    if (v.tree == glyphwire.root_tree_handle and v.last_focused == null) return glyphwire.root_pane_handle;
    return v.last_focused;
}

/// A window's close button was pressed: does what `host.conf.lua`'s
/// `window_close` says (`config.WindowClose`), for every window alike.
///
/// The main window (the root tree's) can't go the way another one does,
/// as the root tree can't: its panes close, or merge, and the next window
/// takes over as main where it stands (`syncTrees` rebinds it). The last
/// window closing quits the host.
pub fn closeRequested(app: *App, eng: *Engine, v: *View) void {
    const last = visibleCount(app, eng) <= 1;
    switch (app.window_close) {
        .close => closeNow(app, eng, v.tree, false),
        .confirm => if (windowBusy(app, v.tree)) app.close_prompt.ask(v, .confirm) else closeNow(app, eng, v.tree, false),
        .ask => if (!last)
            app.close_prompt.ask(v, .move_or_close)
        else if (windowBusy(app, v.tree))
            app.close_prompt.ask(v, .confirm)
        else
            closeNow(app, eng, v.tree, false),
    }
}

/// Closes the window showing `tree` now: with `merge` its panes move to
/// another window, else they close and their programs stop. The last
/// window quits the host instead.
pub fn closeNow(app: *App, eng: *Engine, tree: glyphwire.TreeHandle, merge: bool) void {
    if (visibleCount(app, eng) <= 1) {
        app.quit_requested = true;
        return;
    }
    if (tree == glyphwire.root_tree_handle) app.main_handoff = true;
    app.server.requestTreeClose(app.alloc, tree, merge) catch |err| {
        std.log.err("glyphwire-host: asking the window manager to close pane tree {d} failed: {t}", .{ tree, err });
        app.main_handoff = false;
    };
}

/// Windows on screen: every view but a hidden first window's.
fn visibleCount(app: *App, eng: *Engine) usize {
    var n: usize = 0;
    for (app.views.items) |v| {
        if (!eng.windowHidden(v.id)) n += 1;
    }
    return n;
}

/// Whether closing `tree`'s window would stop something more than idle
/// shells: a program on any of its panes' stacks, or a shell with a
/// child process (a build, a `less`). What `window_close = "confirm"`
/// asks about.
pub fn windowBusy(app: *App, tree: glyphwire.TreeHandle) bool {
    const Shell = struct { pane: glyphwire.PaneHandle, context: glyphwire.ContextHandle };
    var shells: [64]Shell = undefined;
    var n: usize = 0;
    {
        const server = app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        const session = &server.session;
        var it = session.panes.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.mapped or e.value_ptr.tree != tree) continue;
            if (session.isOverlayPane(e.key_ptr.*)) continue;
            for (e.value_ptr.stack.items) |ctx| {
                if (!session.isShellContext(ctx)) return true;
                if (n < shells.len) {
                    shells[n] = .{ .pane = e.key_ptr.*, .context = ctx };
                    n += 1;
                }
            }
        }
    }
    // Outside the session lock: `pidFor` takes the procs lock, and the
    // `/proc` reads needn't hold up every connection.
    const pp = app.pane_procs orelse return false;
    for (shells[0..n]) |sh| {
        const pid = pp.pidFor(sh.pane, sh.context) orelse
            (if (sh.pane == glyphwire.root_pane_handle and sh.context == glyphwire.root_context_handle) pp.rootShellPid() else null) orelse continue;
        if (hasChildren(app, pid)) return true;
    }
    return false;
}

/// Whether `pid` has a child process, by `/proc/<pid>/task/<pid>/children`.
/// False when that can't be read.
fn hasChildren(app: *App, pid: std.posix.pid_t) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return false;
    var buf: [64]u8 = undefined;
    const bytes = std.Io.Dir.cwd().readFile(app.server.io, path, &buf) catch return false;
    return std.mem.trim(u8, bytes, " \n").len > 0;
}

/// What a window asks when its close button is pressed, in the look and
/// keys of the other host dialogs: move its panes into another window or
/// close them (`move_or_close`), or just whether to close (`confirm`).
/// Shown in that window. One at a time; a second close request replaces
/// the first.
pub const ClosePrompt = struct {
    app: *App,
    active: bool = false,
    kind: Kind = .move_or_close,
    /// The tree whose window asked.
    tree: glyphwire.TreeHandle = glyphwire.root_tree_handle,
    /// The pane the dialog is centred on, in that window.
    pane: glyphwire.PaneHandle = glyphwire.root_pane_handle,
    selected: usize = 0,
    /// As `Switcher.consumed`: this frame's presses are the dialog's.
    consumed: bool = false,
    rows_buf: [2]modal_list.Row = undefined,

    pub const Kind = enum { move_or_close, confirm };

    const move_row = 0;
    const close_row = 1;
    const yes_row = 0;

    pub fn open(self: *const ClosePrompt) bool {
        return self.active;
    }

    /// Asks `kind` in `target`'s window.
    pub fn ask(self: *ClosePrompt, target: *View, kind: Kind) void {
        const app = self.app;
        const server = app.server;
        const pane = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            if (target.last_focused) |p| if (server.session.panePtr(p)) |pp| if (pp.mapped and pp.tree == target.tree) break :blk p;
            var it = server.session.panes.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.mapped and e.value_ptr.tree == target.tree) break :blk e.key_ptr.*;
            }
            if (target.tree == glyphwire.root_tree_handle) break :blk glyphwire.root_pane_handle;
            break :blk null;
        };
        // No pane left: there is nothing to keep.
        const p = pane orelse {
            std.log.info("glyphwire-host: pane tree {d}'s window closed with nothing to ask about", .{target.tree});
            return;
        };
        self.active = true;
        self.kind = kind;
        self.tree = target.tree;
        self.pane = p;
        self.selected = 0;
        app.invalidate();
    }

    pub fn dismiss(self: *ClosePrompt) void {
        if (!self.active) return;
        self.active = false;
        self.app.invalidate();
    }

    /// Runs on every window's tick, before any key reaches the wire, and
    /// takes the keys only in the window it is shown in. Returns
    /// `consumed`.
    pub fn handleKeys(self: *ClosePrompt, eng: *Engine) bool {
        self.consumed = self.active and self.app.view.tree == self.tree and self.step(eng);
        return self.consumed;
    }

    fn step(self: *ClosePrompt, eng: *Engine) bool {
        const kb = &eng.inputs.keyboard;
        const plain = !(kb.ctrl() or kb.alt() or kb.super());
        switch (self.kind) {
            .move_or_close => {
                if (plain and kb.pressed(.m)) return self.decide(eng, true);
                if (plain and kb.pressed(.c)) return self.decide(eng, false);
            },
            .confirm => {
                if (plain and kb.pressed(.y)) return self.decide(eng, false);
                if (plain and kb.pressed(.n)) {
                    self.dismiss();
                    return true;
                }
            },
        }
        switch (modal_list.readAction(kb, false)) {
            .none => {},
            .close => self.dismiss(),
            .commit => return self.choose(eng, self.selected),
            .move => |d| {
                self.selected = listcursor.wrap(self.selected, 2, d);
                self.app.invalidate();
            },
            .pick => |i| if (i < 2) return self.choose(eng, i),
        }
        return true;
    }

    /// Row `i` taken, by Enter or its label.
    fn choose(self: *ClosePrompt, eng: *Engine, i: usize) bool {
        switch (self.kind) {
            .move_or_close => return self.decide(eng, i == move_row),
            .confirm => {
                if (i == yes_row) return self.decide(eng, false);
                self.dismiss();
                return true;
            },
        }
    }

    fn decide(self: *ClosePrompt, eng: *Engine, merge: bool) bool {
        const tree = self.tree;
        self.dismiss();
        closeNow(self.app, eng, tree, merge);
        return true;
    }

    /// What to draw while the question is up, in its own window only.
    pub fn view(self: *ClosePrompt) ?modal_list.View {
        if (!self.active) return null;
        switch (self.kind) {
            .move_or_close => {
                self.rows_buf = .{
                    .{ .text = if (self.tree == glyphwire.root_tree_handle) "Move its panes to the next window" else "Move its panes to the main window" },
                    .{ .text = "Close them", .tag = " (stops their programs)" },
                };
                return .{
                    .pane = self.pane,
                    .title = "Close this window",
                    .foot = "m move  c close  Esc cancel",
                    .rows = &self.rows_buf,
                    .selected = self.selected,
                };
            },
            .confirm => {
                self.rows_buf = .{
                    .{ .text = "Close it", .tag = " (stops what is running in it)" },
                    .{ .text = "Keep it open" },
                };
                return .{
                    .pane = self.pane,
                    .title = "Programs are running in this window",
                    .foot = "y close  n keep  Esc cancel",
                    .rows = &self.rows_buf,
                    .selected = self.selected,
                };
            },
        }
    }
};
