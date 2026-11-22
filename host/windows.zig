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
        if (v.id == Engine.primary_window) continue;
        if (contains(trees, v.tree)) continue;
        closeView(app, eng, i);
    }
    for (trees, 0..) |t, n| {
        if (viewFor(app, t) != null) continue;
        openView(app, eng, t, sizes[n]) catch |err| {
            std.log.err("glyphwire-host: opening a window for pane tree {d} failed: {t}", .{ t, err });
        };
    }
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

/// The question a tree's window asks when its close button is pressed:
/// move its panes into the main window, or close them. Shown in that
/// window, in the look and keys of the other host dialogs. One at a time;
/// a second close request replaces the first.
pub const ClosePrompt = struct {
    app: *App,
    /// The tree whose window asked, or the root tree while nothing is up
    /// (the root tree's window never asks: closing it quits).
    tree: glyphwire.TreeHandle = glyphwire.root_tree_handle,
    /// The pane the dialog is centred on, in that window.
    pane: glyphwire.PaneHandle = glyphwire.root_pane_handle,
    selected: usize = move_row,
    /// As `Switcher.consumed`: this frame's presses are the dialog's.
    consumed: bool = false,
    rows_buf: [2]modal_list.Row = undefined,

    const move_row = 0;
    const close_row = 1;

    pub fn open(self: *const ClosePrompt) bool {
        return self.tree != glyphwire.root_tree_handle;
    }

    /// The close button of `view`'s window was pressed.
    pub fn ask(self: *ClosePrompt, target: *View) void {
        const app = self.app;
        const server = app.server;
        const pane = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            if (!server.hasWindowManager()) break :blk null;
            if (target.last_focused) |p| if (server.session.panePtr(p)) |pp| if (pp.mapped and pp.tree == target.tree) break :blk p;
            var it = server.session.panes.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.mapped and e.value_ptr.tree == target.tree) break :blk e.key_ptr.*;
            }
            break :blk null;
        };
        // No pane left (or no manager to ask): there is nothing to keep,
        // and nobody who could keep it.
        const p = pane orelse {
            std.log.info("glyphwire-host: pane tree {d}'s window closed with nothing to ask about", .{target.tree});
            return;
        };
        self.tree = target.tree;
        self.pane = p;
        self.selected = move_row;
        app.invalidate();
    }

    pub fn dismiss(self: *ClosePrompt) void {
        if (!self.open()) return;
        self.tree = glyphwire.root_tree_handle;
        self.app.invalidate();
    }

    /// Runs on every window's tick, before any key reaches the wire, and
    /// takes the keys only in the window it is shown in. Returns
    /// `consumed`.
    pub fn handleKeys(self: *ClosePrompt, eng: *Engine) bool {
        self.consumed = self.open() and self.app.view.tree == self.tree and self.step(eng);
        return self.consumed;
    }

    fn step(self: *ClosePrompt, eng: *Engine) bool {
        const kb = &eng.inputs.keyboard;
        const plain = !(kb.ctrl() or kb.alt() or kb.super());
        if (plain and kb.pressed(.m)) return self.decide(true);
        if (plain and kb.pressed(.c)) return self.decide(false);
        switch (modal_list.readAction(kb, false)) {
            .none => {},
            .close => self.dismiss(),
            .commit => return self.decide(self.selected == move_row),
            .move => |d| {
                self.selected = listcursor.wrap(self.selected, 2, d);
                self.app.invalidate();
            },
            .pick => |i| if (i < 2) return self.decide(i == move_row),
        }
        return true;
    }

    fn decide(self: *ClosePrompt, merge: bool) bool {
        const tree = self.tree;
        self.dismiss();
        self.app.server.requestTreeClose(self.app.alloc, tree, merge) catch |err| {
            std.log.err("glyphwire-host: asking the window manager to close pane tree {d} failed: {t}", .{ tree, err });
        };
        return true;
    }

    /// What to draw while the question is up, in its own window only.
    pub fn view(self: *ClosePrompt) ?modal_list.View {
        if (!self.open()) return null;
        self.rows_buf = .{
            .{ .text = "Move its panes to the main window" },
            .{ .text = "Close them", .tag = " (stops their programs)" },
        };
        return .{
            .pane = self.pane,
            .title = "Close this window",
            .foot = "m move  c close  Esc cancel",
            .rows = &self.rows_buf,
            .selected = self.selected,
        };
    }
};
