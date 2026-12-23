// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gmux's glyphwire client: a binary split tree of panes per window, each
//! pane running a program of its own, plus the command loop behind the
//! prefix key.
//!
//! **gmux draws nothing.** It owns no context, no layer, no PTY and no VT
//! state; it never sees a keystroke meant for a program, and never relays
//! one. Every pane is a sequestered host (see core.zig's Panes section):
//! the program inside it draws its own surface, the host runs its PTY, and
//! the session decides where input goes. What is left for a multiplexer to
//! do is exactly what a multiplexer is for -- deciding what panes exist,
//! where they sit, and which one has focus.
//!
//! That is the whole difference from the abandoned first version, which
//! made panes out of *layers* in one context that gmux owned, and therefore
//! had to be in the path of every byte of output and every keystroke.
//!
//! **The wire tree is edited minimally, not rebuilt.** A split's child
//! weights are the user's (a mouse drag or a resize key moved them), so a
//! structural edit sends the one fresh split's children and swaps exactly
//! one slot in its parent with window-scope `replace_split_child`, which keeps that
//! slot's size. Splitting a pane halves that pane and leaves every other
//! ratio alone; closing one hands its whole slot to its sibling -- see
//! `splittree`'s module doc comment. Zoom is cheaper still: it never
//! touches the real tree at all, just swaps which split is the wire root.
//!
//! **One tree per window.** The session lays panes out over a forest of
//! trees, and glyphwire-host shows each tree in an OS window of its own.
//! gmux keeps a `Group` per tree: its split tree, its wire root and zoom,
//! and its panes' rects (each tree's start at 0, 0). The first group is
//! the root tree's, the main window; `Ctrl+B !` breaks the focused pane
//! out into a new tree (`create_tree`), and `Ctrl+B M` moves it into the
//! next window. Moving a pane between trees is the same minimal edit as
//! closing it in one and splitting it into the other, so its program
//! sees nothing but a `resize`. A window left empty is destroyed
//! (`destroy_tree`), and the host closes it; when the user closes one
//! with the window's close button, the host asks gmux to move its panes
//! into the main window or close them (`close_tree_request`). Commands
//! act on the window holding the focused pane.
//!
//! **The overlay is the one exception to drawing nothing.** The palette
//! and layout mode need a surface over every pane and the keyboard and
//! mouse while they are up, so gmux keeps one pane of its own outside the
//! trees and raises it over the focused window for as long as a mode
//! lasts (`set_overlay_pane`, see `raise`). Both connections are bound to
//! it: this one draws there, the listener hears its input. It is still the
//! session that routes that input, by focus, so gmux sees keystrokes only
//! while its own pane has them.
//!
//! **A window can start from a layout.** `startlayout.zig` reads one
//! from `gmux.conf.lua` (or a `--layout` file) and plans it as a series of
//! ordinary pane splits, each with the weights its sizes ask for; the
//! programs start once every pane is placed, so each reads its real size
//! (`buildLayout`). Ctrl+B w opens a named one in a new window, which is
//! how a layout is applied while gmux runs: nothing already running is
//! touched.
//!
//! **Programs move between panes; their panes don't follow.** The host's
//! context switcher can ask for a program (a context in some pane's
//! stack) to get a pane of its own (`split_context_request`, its `v` /
//! `h`): gmux splits that pane without starting anything in the new one
//! and `move_context`s the program there. It can also ask for one to go
//! to a pane that already exists (`move_context_request`, its `m`), which
//! gmux has the user pick in join mode. `joinPane` (Ctrl+B j) is the same
//! mode for whatever is on screen in the focused pane, or, with Shift on
//! the pick, for every program above that pane's own base (`join_pane`):
//! the way back from a split-out. A pane holding only
//! moved programs has nothing of its own to keep it open, so the host
//! reports `pane_exit` for it once they have all gone -- moved away or
//! exited -- and it closes like any other.

const std = @import("std");
const glyphwire = @import("glyphwire");

const splittree = @import("applib").splittree;
const layout = @import("layout.zig");
const actions = @import("actions.zig");
const keybind = @import("applib").keybind;
const palette = @import("applib").palette;
const config = @import("config.zig");
const startlayout = @import("startlayout.zig");
const arrange = @import("arrange.zig");

const Client = glyphwire.Client;
const InputListener = glyphwire.InputListener;

/// Every split gmux edits is in the session's pane forest, never in its
/// own context's layer layout. Split handles are unique across the
/// forest, so only `setRootSplit` needs to say which tree (`rootOpts`).
const pane_tree: glyphwire.Client.SplitOpts = .{ .scope = .window };
const new_pane_tree_split: glyphwire.Client.CreateSplitOpts = .{ .scope = .window };
const PaneId = layout.PaneId;

/// Cells to move a divider per resize keystroke.
const resize_step: i64 = 2;

const Bounds = splittree.Rect;
const Direction = splittree.Direction;

/// What the raised overlay is for, if anything. `join` only holds the
/// keyboard and mouse until a pane is picked to move a program into.
const Mode = enum { none, palette, layout, join };

/// Palette ids at and above this are rows of `config.layouts` (Ctrl+B w,
/// and the same rows in Ctrl+B P), not actions.
const layout_row_base: u32 = 0x10000;

/// What darkens the pane being dragged: translucent black rather than a
/// theme role, since a light theme's background over a pane would lighten
/// it instead.
const shade_color: glyphwire.Color = .{ .r = 0, .g = 0, .b = 0, .a = 115 };

/// Layout mode's note across the top of the window.
const layout_hint = " Layout: drag a pane onto another's edge to move it there, onto its middle to swap  \u{00b7}  Esc to finish ";

/// Join mode's note, for what is on screen in the focused pane.
const join_hint = " Move program: arrow or click a pane, M next window  \u{00b7}  Shift moves them all  \u{00b7}  Esc to cancel ";

/// The same for one program named by the context switcher, where Shift
/// has nothing to add.
const move_hint = " Move program: arrow or click a pane, M next window  \u{00b7}  Esc to cancel ";

/// The same with nowhere to move it. Said rather than doing nothing,
/// since the switcher offers `m` without knowing what gmux has open.
const join_alone_hint = " No other pane to move this program into  \u{00b7}  Esc to close ";

pub const Error = error{
    /// Another connection already holds the window-manager role -- there is
    /// a multiplexer running in this window already.
    WindowManagerTaken,
};

/// One tree of the session's pane forest, which the host shows as one
/// window: the panes in it, how they are split, and what gmux has made
/// the tree's wire root.
const Group = struct {
    /// The session's handle for the tree.
    wire: glyphwire.TreeHandle,
    tree: layout.Tree,
    /// Every pane's last-known rect in this tree, mirrored from
    /// `pane_layout` events. Used for directional focus; the host owns the
    /// geometry itself, and resizing each program's terminal to match.
    bounds: std.AutoHashMap(PaneId, Bounds),
    /// Whichever split is *currently* the wire root -- the tree's own root
    /// split, the single-pane synthetic wrapper, or a zoom wrapper.
    current_root_wire: glyphwire.SplitHandle = @enumFromInt(0),
    /// The synthetic 1-child split installed while the tree has exactly one
    /// pane (window-scope `set_root_split` needs a real split even for one pane).
    /// Null once a second pane exists.
    single_wrapper: ?glyphwire.SplitHandle = null,
    zoomed: ?struct {
        pane: PaneId,
        wrapper: glyphwire.SplitHandle,
        /// What `current_root_wire` was before zooming, restored on unzoom.
        /// A tree edit made while zoomed (a hidden pane's program exiting)
        /// updates this instead of the wire root -- see `installRoot`.
        restore_root: glyphwire.SplitHandle,
        /// The pane's rect before it filled the window. Put back into
        /// `bounds` on unzoom, so a focus move in the same command (an
        /// arrow) doesn't measure from the full-window rect before the
        /// host's `pane_layout` for the restored layout has arrived.
        restore_bounds: Bounds,
    } = null,
    /// The pane in this window that last had focus: where a pane moved
    /// in from another window goes.
    last_focused: PaneId,

    /// `setRootSplit`'s options for this group's tree.
    fn rootOpts(self: *const Group) glyphwire.Client.SplitOpts {
        return .{ .scope = .window, .tree = self.wire };
    }

    fn deinit(self: *Group, alloc: std.mem.Allocator) void {
        self.tree.deinit();
        self.bounds.deinit();
        alloc.destroy(self);
    }
};

pub const Ui = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *Client,
    listener: *InputListener,

    /// One per window, the main window's (the root tree's) first.
    groups: std.ArrayList(*Group) = .empty,
    focused: PaneId,

    scrollback_rows: usize,
    /// The program a fresh pane runs. Borrowed from the config's arena.
    shell_cmd: []const u8,
    /// The directory gmux was started in: where the first pane's program
    /// starts, and where a split's does when the host can't read the
    /// split pane's shell's directory. Owned; null if it couldn't be read.
    start_cwd: ?[]const u8 = null,
    /// `$HOME`, for a layout pane's `cwd = "~/..."`. Borrowed from the
    /// environment, which outlives gmux's run.
    home: ?[]const u8 = null,
    /// `config.layouts`, for Ctrl+B w. Borrowed from the config's arena.
    layouts: []const startlayout.Named = &.{},
    /// Every prefix command: `actions.defaults` with the config's `keys`
    /// over them.
    keymap: actions.Keymap = .{},
    /// The prefix chord itself (Ctrl plus `prefix_key`), which the
    /// palette shows in front of every command's key.
    prefix_chord: keybind.Chord,

    /// gmux's own pane, never in a tree: raised over the focused window
    /// while a mode is up, lowered otherwise (see the module doc comment).
    overlay: PaneId = glyphwire.root_pane_handle,
    mode: Mode = .none,
    /// The window the mode is up in, as of `raise`.
    mode_group: ?*Group = null,
    /// The overlay's size in cells, i.e. the window's, as of the last
    /// raise or `resize`.
    win: struct { cols: usize = 0, rows: usize = 0 } = .{},
    /// Ctrl+B P. Its layers are on the overlay.
    palette: palette.Popup = undefined,
    /// The theme the palette's frame was last styled from. Kept, not a
    /// local, because the style borrows its panel name (`styleFromTheme`).
    palette_theme: glyphwire.theme.Stored = undefined,
    /// Layout mode's one-line note (`layout_hint`), on the overlay.
    hint_layer: glyphwire.LayerHandle = glyphwire.root_layer_handle,
    /// Layout mode's darkening over the pane being dragged (`showShade`),
    /// on the overlay.
    shade_layer: glyphwire.LayerHandle = glyphwire.root_layer_handle,
    /// The pane being dragged in layout mode, and where it would land.
    drag: ?struct { pane: PaneId, drop: ?arrange.Drop = null } = null,
    /// Join mode's source: the pane, and the one context to move out of it
    /// when the context switcher named one (null: what is on screen there,
    /// or all of it with Shift). Set exactly while `mode` is `.join`.
    join: ?struct { from: PaneId, context: ?glyphwire.ContextHandle } = null,

    quit: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        client: *Client,
        listener: *InputListener,
        cfg: *const config.Config,
        /// The panes the main window starts with (`--layout`, else
        /// `config.layout`); null for one shell.
        start: ?*const startlayout.Node,
        home: ?[]const u8,
    ) !*Ui {
        // Before anything else: only one multiplexer per window. Answered
        // rather than thrown by the server, so this is a clean message to
        // the user instead of a wire error.
        const token = try client.requestWindowManager() orelse return Error.WindowManagerTaken;
        // The role has two halves and gmux is two connections: this one
        // issues the pane calls, and the listener receives the window
        // commands. The token is how the listener joins the same role.
        try listener.joinWindowManager(token);

        const self = try alloc.create(Ui);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .io = io,
            .client = client,
            .listener = listener,
            .focused = glyphwire.root_pane_handle,
            .scrollback_rows = cfg.scrollback_rows,
            .shell_cmd = config.shellCommand(cfg),
            .start_cwd = currentDir(alloc, io),
            .home = home,
            .layouts = cfg.layouts,
            .prefix_chord = actions.sendPrefixChord(cfg.prefix_key),
        };
        errdefer if (self.start_cwd) |d| alloc.free(d);
        self.keymap = try actions.Keymap.initDefaults(alloc, &actions.defaults);
        errdefer self.keymap.deinit(alloc);
        // Before `apply`, so `keys` can still move or drop it.
        try self.keymap.bind(alloc, self.prefix_chord, .sendPrefix);
        try self.keymap.apply(alloc, cfg.keys);

        // The overlay, before anything is drawn on it: binding both
        // connections first is what puts the layers below on its context,
        // and what keeps the listener's raw input streams (subscribed in
        // `main.zig`) gated on its focus rather than the shell gmux was
        // started from.
        const overlay = try client.createPane(0);
        self.overlay = overlay.pane;
        try client.attachPane(overlay.pane);
        try listener.attachPane(overlay.pane);
        try client.setCaretVisible(false);
        // Created first, so the drop highlight's root layer is under it
        // and the hint and palette are over it.
        self.shade_layer = try client.createLayer(1, 1, 0);
        try client.setLayerVisible(self.shade_layer, false);
        try client.setLayerBackground(self.shade_layer, shade_color);
        self.hint_layer = try client.createLayer(1, 1, 0);
        try client.setLayerVisible(self.hint_layer, false);
        try client.setLayerBackground(self.hint_layer, glyphwire.Color.role(.popup_bg));
        // Last, so it composites over the hint.
        self.palette = try palette.Popup.init(alloc, client, try self.paletteStyle());
        errdefer self.palette.deinit();

        // The prefix chord the session will enforce for us. From here on
        // every `window_key` / `window_text` we receive is a command, and
        // nothing else reaches us at all -- see `core.WindowPrefix`.
        // `prefix_key` is a lowercase letter (`config.readPrefixKey`).
        try client.setWindowPrefix(keybind.keyFromName(&.{cfg.prefix_key}) orelse .b, true, false, false);

        const first = try client.createPane(cfg.scrollback_rows);
        const main = try self.newGroup(glyphwire.root_tree_handle, first.pane);
        errdefer {
            _ = self.groups.pop();
            main.deinit(alloc);
            self.groups.deinit(alloc);
        }
        self.focused = first.pane;

        if (start) |node| {
            try self.buildLayout(main, first.pane, node);
            return self;
        }
        // Placed before spawning, so the program's first `get_property
        // "size"` already reports the pane's real dimensions rather than
        // the window's.
        try self.spawnIn(first.pane, null);
        try client.focusPane(first.pane);
        return self;
    }

    pub fn deinit(self: *Ui) void {
        // Destroying each pane stops the program in it. The server would
        // cull them anyway when this connection closes (a pane belongs to
        // the manager that made it), but doing it explicitly keeps the
        // teardown order obvious.
        for (self.groups.items) |g| {
            var it = g.bounds.keyIterator();
            while (it.next()) |id| self.client.destroyPane(id.*) catch {};
        }
        self.client.destroyPane(self.overlay) catch {};
        for (self.groups.items) |g| {
            self.client.setRootSplit(null, g.rootOpts()) catch {};
            if (g.wire != glyphwire.root_tree_handle) self.client.destroyTree(g.wire) catch {};
        }
        self.client.setWindowPrefix(null, true, false, false) catch {};

        self.palette.deinit();
        for (self.groups.items) |g| g.deinit(self.alloc);
        self.groups.deinit(self.alloc);
        self.keymap.deinit(self.alloc);
        if (self.start_cwd) |d| self.alloc.free(d);
        self.alloc.destroy(self);
    }

    /// A group for tree `wire` holding just `pane`, installed on the wire
    /// as that tree's root (in a one-child wrapper split) and added to
    /// `groups`. The tree itself must already exist.
    fn newGroup(self: *Ui, wire: glyphwire.TreeHandle, pane: PaneId) !*Group {
        const g = try self.alloc.create(Group);
        errdefer self.alloc.destroy(g);
        g.* = .{
            .wire = wire,
            .tree = try layout.Tree.init(self.alloc, pane),
            .bounds = std.AutoHashMap(PaneId, Bounds).init(self.alloc),
            .last_focused = pane,
        };
        errdefer g.tree.deinit();
        errdefer g.bounds.deinit();
        try g.bounds.put(pane, .{});

        const wrapper = try self.client.createSplit(.row, new_pane_tree_split);
        try self.client.setSplitChildren(wrapper, &.{glyphwire.SplitChildInput.paneWeighted(pane, 1)}, pane_tree);
        try self.client.setRootSplit(wrapper, g.rootOpts());
        g.single_wrapper = wrapper;
        g.current_root_wire = wrapper;
        try self.groups.append(self.alloc, g);
        return g;
    }

    /// Starts this pane's program. `spawn_in_pane` hands the host the argv
    /// and nothing else: the host knows the pane's size and what env lets
    /// the child find it, which is why spawning isn't gmux's job (see
    /// `dispatch.PaneSpawner`).
    ///
    /// It starts in the directory of `cwd_from`'s shell, read by the host
    /// (only it knows which process in a pane is the shell), or else where
    /// gmux was started -- the way a terminal's new tab follows the one
    /// you were in.
    fn spawnIn(self: *Ui, pane: PaneId, cwd_from: ?PaneId) !void {
        _ = try self.client.spawnInPane(pane, &.{self.shell_cmd}, .{ .cwd = self.start_cwd, .cwd_from = cwd_from });
    }

    // ── Starting layouts ────────────────────────────────────────────────

    /// Lays `node` out in `g` from `first`, a pane already in its tree
    /// with nothing running yet: every split in `startlayout.plan`'s order
    /// with the weights its sizes give, then every pane's program, then
    /// focus on the pane the layout marks. Programs start last so each
    /// one's first size query already sees its finished pane. One that
    /// fails to start is logged and its pane left empty, which the host
    /// then closes like any pane whose program has gone.
    fn buildLayout(self: *Ui, g: *Group, first: PaneId, node: *const startlayout.Node) !void {
        const p = try startlayout.plan(self.alloc, node);
        defer p.deinit(self.alloc);
        const ids = try self.alloc.alloc(PaneId, p.panes.len);
        defer self.alloc.free(ids);
        ids[0] = first;
        for (p.steps) |st| {
            const made = try self.splitPane(g, ids[st.target], st.axis);
            ids[st.made] = made;
            // Still two bare panes: the split was just made, and each half
            // is split further only by a later step.
            const split = g.tree.find(made).?.parent.?.kind.split.handle;
            try self.client.setSplitChildren(split, &.{
                weightedInput(.{ .pane = ids[st.target] }, st.first),
                weightedInput(.{ .pane = made }, st.second),
            }, pane_tree);
        }
        for (p.panes, ids) |pane, id| self.spawnLayoutPane(id, pane) catch |err| self.logError("start a layout pane", err);
        self.setFocus(ids[p.focusSlot()]);
    }

    /// Starts a layout pane's shell, in its `cwd`, typing its `run` line.
    /// gw-shell takes the line with `--type` and keeps its prompt after;
    /// any other `config.shell` gets it with `-c`, so its pane closes when
    /// the command ends. A `cwd` that isn't a directory is logged and the
    /// shell starts where gmux did (the child's `chdir` would otherwise
    /// fail silently into the host's directory).
    fn spawnLayoutPane(self: *Ui, id: PaneId, pane: startlayout.Pane) !void {
        const resolved: ?[]u8 = if (pane.cwd) |c| try startlayout.resolveCwd(self.alloc, c, self.home, self.start_cwd) else null;
        defer if (resolved) |d| self.alloc.free(d);
        var cwd = self.start_cwd;
        if (resolved) |d| {
            if (std.Io.Dir.cwd().access(self.io, d, .{})) {
                cwd = d;
            } else |_| std.log.warn("gmux: layout cwd '{s}' isn't there; starting in gmux's directory", .{d});
        }
        const line = pane.run orelse {
            _ = try self.client.spawnInPane(id, &.{self.shell_cmd}, .{ .cwd = cwd });
            return;
        };
        const flag: []const u8 = if (std.mem.eql(u8, std.fs.path.basename(self.shell_cmd), "gw-shell")) "--type" else "-c";
        _ = try self.client.spawnInPane(id, &.{ self.shell_cmd, flag, line }, .{ .cwd = cwd });
    }

    /// Ctrl+B w's pick: layout `index` of `config.layouts` in a new
    /// window, sized like the main one. Nothing already running moves.
    fn openLayoutWindow(self: *Ui, index: usize) !void {
        if (index >= self.layouts.len) return;
        const first = try self.client.createPane(self.scrollback_rows);
        errdefer self.client.destroyPane(first.pane) catch {};
        const wrapper = try self.client.createSplit(.row, new_pane_tree_split);
        try self.client.setSplitChildren(wrapper, &.{glyphwire.SplitChildInput.paneWeighted(first.pane, 1)}, pane_tree);
        const wire = try self.client.createTree(wrapper);

        const g = try self.alloc.create(Group);
        errdefer self.alloc.destroy(g);
        g.* = .{
            .wire = wire,
            .tree = try layout.Tree.init(self.alloc, first.pane),
            .bounds = std.AutoHashMap(PaneId, Bounds).init(self.alloc),
            .current_root_wire = wrapper,
            .single_wrapper = wrapper,
            .last_focused = first.pane,
        };
        try g.bounds.put(first.pane, .{});
        try self.groups.append(self.alloc, g);
        try self.buildLayout(g, first.pane, &self.layouts[index].root);
    }

    fn currentDir(alloc: std.mem.Allocator, io: std.Io) ?[]const u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.currentPath(io, &buf) catch return null;
        return alloc.dupe(u8, buf[0..n]) catch null;
    }

    // ── Groups ──────────────────────────────────────────────────────────

    /// The main window's group: the root tree's. Always there.
    fn mainGroup(self: *const Ui) *Group {
        return self.groups.items[0];
    }

    /// The group holding `pane`, if gmux knows it.
    fn groupOf(self: *const Ui, pane: PaneId) ?*Group {
        for (self.groups.items) |g| {
            if (g.bounds.contains(pane)) return g;
        }
        return null;
    }

    /// The group of the session's tree `wire`, if gmux has one.
    fn groupFor(self: *const Ui, wire: glyphwire.TreeHandle) ?*Group {
        for (self.groups.items) |g| {
            if (g.wire == wire) return g;
        }
        return null;
    }

    /// The window the focused pane is in: what a command acts on.
    fn focusedGroup(self: *const Ui) *Group {
        return self.groupOf(self.focused) orelse self.mainGroup();
    }

    /// `pane`'s last-known rect, in whichever window it is.
    fn boundsOf(self: *const Ui, pane: PaneId) ?Bounds {
        const g = self.groupOf(pane) orelse return null;
        return g.bounds.get(pane);
    }

    // ── Loop ────────────────────────────────────────────────────────────

    /// Blocks on the listener's one ordered queue: every window command,
    /// pane layout and pane exit wakes it, so there is nothing to poll.
    pub fn run(self: *Ui) !void {
        while (!self.quit) {
            const ev = try self.listener.next(.none) orelse continue;
            defer ev.deinit(self.alloc);
            switch (ev) {
                // Each rect is relative to its own tree; it goes to the
                // group holding the pane, which is that tree's.
                .pane_layout => |l| for (l.panes) |b| {
                    const g = self.groupOf(b.pane) orelse continue;
                    try g.bounds.put(b.pane, .{ .row = b.row, .col = b.col, .cols = b.cols, .rows = b.rows });
                },
                // A pane's program exited. Nothing happens to the pane on
                // its own: it belongs to gmux, not to the program, so
                // closing it is gmux's decision -- and closing the last one
                // is gmux's cue to quit.
                .pane_exit => |e| try self.removePane(e.pane),
                // Focus moved -- often by a click, which no command of
                // ours caused, or by the host following the OS into
                // another window. Followed so `z`, `x` and the arrows act
                // on the pane the user is actually in. Only the record is
                // updated: the host has already moved focus.
                .pane_focus => |f| if (self.groupOf(f.pane)) |g| {
                    self.focused = f.pane;
                    g.last_focused = f.pane;
                },
                // The host's context switcher, `v` / `h` on a program.
                .split_context_request => |r| self.splitOutContext(r) catch |err| self.logError("split out", err),
                // The same, `m`.
                .move_context_request => |r| self.openMove(r) catch |err| {
                    self.logError("move program", err);
                    self.endMode();
                },
                // The close button of one of the host's windows.
                .close_tree_request => |r| self.closeTree(r) catch |err| self.logError("close window", err),
                // The overlay's own input: only ever while it is raised and
                // focused, since the session gates it on focus.
                .key => |k| self.modeKey(k),
                .text, .paste => |t| self.modeText(t.text),
                .mouse_button => |m| self.modeMouseButton(m),
                .mouse_move => |m| self.modeMouseMove(m.cell),
                .scroll_offset => |so| if (self.mode == .palette and self.palette.scrolled(so)) self.redraw(),
                .resize => |r| {
                    self.win = .{ .cols = r.cols, .rows = r.rows };
                    self.redraw();
                },
                .theme => self.restyle(),
                else => if (ev.isInput()) try self.handleInput(ev),
            }
        }
    }

    // ── Input ───────────────────────────────────────────────────────────

    /// Every event that reaches gmux is a window command. The session
    /// withholds the prefix itself and delivers only what follows it, so
    /// there is no prefix state to track here and no possibility of a
    /// command leaking through to a program -- the failure mode that
    /// defined the previous design.
    fn handleInput(self: *Ui, ev: glyphwire.Event) !void {
        switch (ev) {
            .window_key => |k| if (k.pressed) self.command(self.keyAction(k)),
            .window_text => |t| self.command(self.textAction(t.text)),
            .shutdown => self.quit = true,
            // Raw input is the overlay's, taken in `run` before this.
            .key, .text, .paste, .copy_request => {},
            // Not input (`Event.isInput`): `run` handles these itself.
            else => {},
        }
    }

    /// The command a named key means. A letter or digit with no command
    /// modifier is skipped here: that keystroke also arrives as typed
    /// text, and `textAction` takes it from there so it follows the
    /// keyboard layout and doesn't run twice.
    fn keyAction(self: *const Ui, k: glyphwire.KeyEvent) ?actions.Action {
        const typing = !k.mods.ctrl and !k.mods.alt and !k.mods.super;
        if (typing and (k.key.isLetter() or k.key.isDigit())) return null;
        return self.keymap.lookup(k.key, k.mods);
    }

    /// The command typed text means: a typed-character binding (`%`,
    /// `H`), else a lone letter or digit as the key of that name (`x`).
    fn textAction(self: *const Ui, text: []const u8) ?actions.Action {
        if (self.keymap.lookupText(text)) |a| return a;
        if (text.len != 1 or !std.ascii.isAlphanumeric(text[0])) return null;
        const key = keybind.keyFromName(text) orelse return null;
        return self.keymap.lookup(key, .{});
    }

    /// One prefix command. A failed command is logged, not propagated:
    /// crashing the multiplexer over one failed split would take every
    /// other pane's program down with it. An unbound prefix sequence is
    /// swallowed, same as tmux.
    fn command(self: *Ui, action: ?actions.Action) void {
        const a = action orelse return;
        // A mode's own keys close it again. Any other command ends the mode
        // first: it acts on the panes, which the overlay is covering.
        if (self.mode != .none) {
            const own = ((a == .commandPalette or a == .openLayoutWindow) and self.mode == .palette) or
                (a == .layoutMode and self.mode == .layout) or
                (a == .joinPane and self.mode == .join);
            self.endMode();
            if (own) return;
        }
        // Everything but zoom itself and quit acts on the real layout, so
        // a zoom is undone first -- tmux's rule. Silently ignoring a split
        // while zoomed looked like gmux had stopped listening.
        if (!a.keepsZoom()) self.unzoom(self.focusedGroup()) catch |err| self.logError("unzoom", err);

        switch (a) {
            .focusLeft => self.moveFocus(.left),
            .focusRight => self.moveFocus(.right),
            .focusUp => self.moveFocus(.up),
            .focusDown => self.moveFocus(.down),
            .splitBelow => self.splitFocused(.column) catch |err| self.logError("split", err),
            .splitRight => self.splitFocused(.row) catch |err| self.logError("split", err),
            .killPane => self.killFocused() catch |err| self.logError("kill pane", err),
            .zoom => self.zoomToggle() catch |err| self.logError("zoom", err),
            .resizeLeft => self.resizeFocused(.row, false) catch |err| self.logError("resize", err),
            .resizeRight => self.resizeFocused(.row, true) catch |err| self.logError("resize", err),
            .resizeUp => self.resizeFocused(.column, false) catch |err| self.logError("resize", err),
            .resizeDown => self.resizeFocused(.column, true) catch |err| self.logError("resize", err),
            .rotateForward => self.rotate(.after) catch |err| self.logError("rotate", err),
            .rotateBackward => self.rotate(.before) catch |err| self.logError("rotate", err),
            .quit => self.quit = true,
            .sendPrefix => self.client.sendWindowPrefix() catch |err| self.logError("send prefix", err),
            .commandPalette => self.openPalette() catch |err| {
                self.logError("command palette", err);
                self.endMode();
            },
            .layoutMode => self.openLayout() catch |err| {
                self.logError("layout mode", err);
                self.endMode();
            },
            .joinPane => self.openJoin() catch |err| {
                self.logError("join pane", err);
                self.endMode();
            },
            .breakPane => self.breakFocused() catch |err| self.logError("break pane", err),
            .movePaneToWindow => self.moveFocusedToNextWindow() catch |err| self.logError("move pane to window", err),
            .openLayoutWindow => self.openLayoutPicker() catch |err| {
                self.logError("layout list", err);
                self.endMode();
            },
        }
    }

    fn logError(self: *Ui, what: []const u8, err: anyerror) void {
        _ = self;
        std.log.err("gmux: {s} failed: {t}", .{ what, err });
    }

    /// While a mode is up the overlay keeps the keyboard: the pane is only
    /// recorded, and `endMode` focuses it.
    fn setFocus(self: *Ui, id: PaneId) void {
        self.focused = id;
        if (self.groupOf(id)) |g| g.last_focused = id;
        if (self.mode != .none) return;
        self.client.focusPane(id) catch {};
    }

    /// Moves focus to the pane facing the focused one in `dir`, in its
    /// own window.
    fn moveFocus(self: *Ui, dir: Direction) void {
        self.setFocus(self.neighbor(self.focusedGroup(), dir) orelse return);
    }

    /// The pane facing the focused one in `dir` within `g`: wholly on that
    /// side, overlapping it across the other axis, nearest first (see
    /// `splittree.neighbor`, which zoe's Ctrl+hjkl uses too). Another
    /// window's panes are never neighbours: their rects are in another
    /// tree's cells.
    fn neighbor(self: *Ui, g: *Group, dir: Direction) ?PaneId {
        const n = g.bounds.count();
        const ids = self.alloc.alloc(PaneId, n) catch return null;
        defer self.alloc.free(ids);
        const rects = self.alloc.alloc(Bounds, n) catch return null;
        defer self.alloc.free(rects);

        var from: ?usize = null;
        var it = g.bounds.iterator();
        var i: usize = 0;
        while (it.next()) |entry| : (i += 1) {
            ids[i] = entry.key_ptr.*;
            rects[i] = entry.value_ptr.*;
            if (ids[i] == self.focused) from = i;
        }
        const hit = splittree.neighbor(rects, from orelse return null, dir) orelse return null;
        return ids[hit];
    }

    // ── Commands ────────────────────────────────────────────────────────

    fn toWireAxis(axis: layout.Axis) glyphwire.SplitAxis {
        return switch (axis) {
            .row => .row,
            .column => .column,
        };
    }

    fn childInput(ref: layout.ChildRef) glyphwire.SplitChildInput {
        return weightedInput(ref, 1);
    }

    fn weightedInput(ref: layout.ChildRef, weight: f32) glyphwire.SplitChildInput {
        return switch (ref) {
            .pane => |id| glyphwire.SplitChildInput.paneWeighted(id, weight),
            .split => |wire| glyphwire.SplitChildInput.splitWeighted(wire, weight),
        };
    }

    /// Pushes split node `node`'s *current* two children at even weights --
    /// only for a split just created, whose list has never been sent.
    fn pushChildren(self: *Ui, node: *const layout.Node) !void {
        const refs = layout.childRefs(node);
        try self.client.setSplitChildren(node.kind.split.handle, &.{ childInput(refs[0]), childInput(refs[1]) }, pane_tree);
    }

    /// Re-points the slot `node` occupies in its parent split at whatever
    /// `node` now is, keeping the slot's size: the parent's ratio is
    /// whatever the user dragged it to (see the module doc comment).
    fn replaceInParent(self: *Ui, node: *const layout.Node) !void {
        const parent = node.parent.?;
        const child: glyphwire.SplitChildInput = switch (layout.childRef(node)) {
            .pane => |id| .{ .pane = id },
            .split => |wire| .{ .split = wire },
        };
        try self.client.replaceSplitChild(parent.kind.split.handle, node.slot().?.index(), child, pane_tree);
    }

    fn splitFocused(self: *Ui, axis: layout.Axis) !void {
        const from = self.focused;
        const made = try self.splitPane(self.focusedGroup(), from, axis);
        // After the tree edit, so the pane is already placed and sized when
        // the program starts and reads its own dimensions.
        try self.spawnIn(made, from);
        self.setFocus(made);
    }

    /// `split_context_request`: the host's context switcher wants
    /// `r.context` out of `r.pane`'s stack into a pane of its own beside
    /// it. The new pane runs nothing of its own -- the program moved there
    /// is all it holds, and the host closes it (`pane_exit`) once that is
    /// gone. A pane gmux doesn't know (its overlay, or one already
    /// closed) is ignored.
    fn splitOutContext(self: *Ui, r: glyphwire.SplitContextRequestEvent) !void {
        const g = self.groupOf(r.pane) orelse return;
        self.endMode();
        try self.unzoom(g);
        const axis: layout.Axis = switch (r.axis) {
            .row => .row,
            .column => .column,
        };
        const made = try self.splitPane(g, r.pane, axis);
        try self.client.moveContext(r.context, made);
        self.setFocus(made);
    }

    /// Splits `target` (in `g`) along `axis` with a fresh pane after it,
    /// placed in the tree but with nothing started in it. Returns the new
    /// pane.
    fn splitPane(self: *Ui, g: *Group, target: PaneId, axis: layout.Axis) !PaneId {
        const made = try self.client.createPane(self.scrollback_rows);
        errdefer self.client.destroyPane(made.pane) catch {};
        try self.insertBeside(g, target, made.pane, axis);
        return made.pane;
    }

    /// Puts pane `id`, in no tree yet, beside `target` in `g`: `target`'s
    /// slot split along `axis`, `id` after it.
    fn insertBeside(self: *Ui, g: *Group, target: PaneId, id: PaneId, axis: layout.Axis) !void {
        try g.bounds.put(id, .{});
        errdefer _ = g.bounds.remove(id);

        const handle = try self.client.createSplit(toWireAxis(axis), new_pane_tree_split);
        errdefer self.client.destroySplit(handle, pane_tree) catch {};
        const node = try g.tree.split(target, id, axis, handle, .after);
        try self.pushChildren(node);

        if (node.parent != null) {
            try self.replaceInParent(node);
        } else {
            // The fresh split is now the whole tree -- install it as the
            // real wire root, replacing the single-pane wrapper.
            try self.installRoot(g, handle);
            if (g.single_wrapper) |w| {
                self.client.destroySplit(w, pane_tree) catch {};
                g.single_wrapper = null;
            }
        }
    }

    fn killFocused(self: *Ui) !void {
        try self.removePane(self.focused);
    }

    /// What `detach` did with a pane.
    const Detached = union(enum) {
        /// Taken out; the pane that grew into its space.
        taken: PaneId,
        /// It is the group's last pane, so nothing was touched: what that
        /// means (quit, close the window) is the caller's call.
        last,
    };

    /// Takes `id` out of `g`'s tree without destroying it: promotes its
    /// sibling subtree (into the vacated split's slot, at that slot's
    /// size) and destroys the vacated split.
    fn detach(self: *Ui, g: *Group, id: PaneId) !Detached {
        const removal = g.tree.remove(id) catch |err| switch (err) {
            error.LastLeaf => return .last,
            else => return err,
        };

        if (removal.replacement.parent != null) {
            try self.replaceInParent(removal.replacement);
        } else {
            switch (removal.replacement.kind) {
                .leaf => |only_id| {
                    const wrapper = try self.client.createSplit(.row, new_pane_tree_split);
                    try self.client.setSplitChildren(wrapper, &.{
                        glyphwire.SplitChildInput.paneWeighted(only_id, 1),
                    }, pane_tree);
                    try self.installRoot(g, wrapper);
                    g.single_wrapper = wrapper;
                },
                .split => |s| try self.installRoot(g, s.handle),
            }
        }
        self.client.destroySplit(removal.handle, pane_tree) catch {};
        _ = g.bounds.remove(id);
        if (g.last_focused == id) g.last_focused = removal.focus;
        return .{ .taken = removal.focus };
    }

    /// Tears a pane down: takes it out of its window's tree and destroys
    /// it (which stops the program in it). The last pane of a window other
    /// than the main one closes that window; the main window's last pane
    /// brings another window's panes into the main one, and only with no
    /// other window left is it gmux's cue to quit -- from either `x` or a
    /// program exiting on its own.
    ///
    /// A no-op for a pane that is already gone, so a `pane_exit` arriving
    /// just after an `x` for the same pane is harmless.
    fn removePane(self: *Ui, id: PaneId) !void {
        const g = self.groupOf(id) orelse return;
        // Nothing left to move out of it. Ended before focus passes on.
        if (self.join) |j| if (j.from == id) self.endMode();
        // The zoomed pane itself going away (its program exited) ends the
        // zoom: there is nothing left to show full-window. Any other pane
        // goes quietly, underneath it.
        if (g.zoomed) |z| if (z.pane == id) try self.unzoom(g);

        switch (try self.detach(g, id)) {
            .taken => |focus| if (self.focused == id) self.setFocus(focus),
            .last => {
                _ = g.bounds.remove(id);
                if (g != self.mainGroup()) {
                    try self.dissolve(g);
                } else if (self.groups.items.len > 1) {
                    try self.absorbInto(g, self.groups.items[1]);
                } else {
                    self.quit = true;
                }
                if (self.focused == id) self.setFocus(self.focusedGroup().last_focused);
            },
        }
        self.client.destroyPane(id) catch {};
    }

    /// Closes the window of `g`, whose last pane has just left it: its
    /// wire root and wrappers go, then the tree, and the host closes the
    /// window. Never the main window's group.
    fn dissolve(self: *Ui, g: *Group) !void {
        std.debug.assert(g != self.mainGroup());
        self.client.setRootSplit(null, g.rootOpts()) catch {};
        if (g.zoomed) |z| self.client.destroySplit(z.wrapper, pane_tree) catch {};
        if (g.single_wrapper) |w| self.client.destroySplit(w, pane_tree) catch {};
        self.client.destroyTree(g.wire) catch |err| self.logError("destroy tree", err);
        if (self.mode_group == g) self.endMode();
        for (self.groups.items, 0..) |x, i| {
            if (x != g) continue;
            _ = self.groups.orderedRemove(i);
            break;
        }
        g.deinit(self.alloc);
    }

    /// The main window lost its last pane but `other` still has some:
    /// `other`'s whole layout becomes the main window's, and `other`'s
    /// window closes. Its panes keep their programs and their ratios.
    fn absorbInto(self: *Ui, main: *Group, other: *Group) !void {
        try self.unzoom(other);
        // The old one-pane wrapper of the main window, which held the pane
        // that just left.
        const old_wrapper = main.single_wrapper;
        // Off `other`'s tree first: one split can't root two trees.
        try self.client.setRootSplit(null, other.rootOpts());
        try self.client.setRootSplit(other.current_root_wire, main.rootOpts());
        if (old_wrapper) |w| if (w != other.current_root_wire) self.client.destroySplit(w, pane_tree) catch {};
        self.client.destroyTree(other.wire) catch |err| self.logError("destroy tree", err);

        std.mem.swap(layout.Tree, &main.tree, &other.tree);
        std.mem.swap(std.AutoHashMap(PaneId, Bounds), &main.bounds, &other.bounds);
        main.current_root_wire = other.current_root_wire;
        main.single_wrapper = other.single_wrapper;
        main.zoomed = null;
        main.last_focused = other.last_focused;
        if (self.mode_group == other) self.endMode();
        for (self.groups.items, 0..) |x, i| {
            if (x != other) continue;
            _ = self.groups.orderedRemove(i);
            break;
        }
        other.deinit(self.alloc);
    }

    /// Ctrl+B !: the focused pane out of its window into a new one of its
    /// own. A pane alone in its window stays put: it already has one.
    fn breakFocused(self: *Ui) !void {
        const id = self.focused;
        const from = self.groupOf(id) orelse return;
        if (from.tree.count() < 2) return;
        switch (try self.detach(from, id)) {
            .last => return,
            .taken => {},
        }
        // The new tree starts the size the pane had, so the window opens
        // at its shape (`Session.createTree`).
        const wrapper = try self.client.createSplit(.row, new_pane_tree_split);
        try self.client.setSplitChildren(wrapper, &.{glyphwire.SplitChildInput.paneWeighted(id, 1)}, pane_tree);
        const wire = try self.client.createTree(wrapper);

        const g = try self.alloc.create(Group);
        errdefer self.alloc.destroy(g);
        g.* = .{
            .wire = wire,
            .tree = try layout.Tree.init(self.alloc, id),
            .bounds = std.AutoHashMap(PaneId, Bounds).init(self.alloc),
            .current_root_wire = wrapper,
            .single_wrapper = wrapper,
            .last_focused = id,
        };
        try g.bounds.put(id, .{});
        try self.groups.append(self.alloc, g);
        self.setFocus(id);
    }

    /// Ctrl+B M: the focused pane into the next window, beside the pane
    /// that last had focus there. With one window there is nowhere to go.
    fn moveFocusedToNextWindow(self: *Ui) !void {
        const id = self.focused;
        const from = self.groupOf(id) orelse return;
        try self.moveToGroup(id, from, self.nextGroup(from) orelse return);
    }

    /// The window after `g` in the order they opened, wrapping back to the
    /// main one; null when `g` is the only one.
    fn nextGroup(self: *const Ui, g: *Group) ?*Group {
        if (self.groups.items.len < 2) return null;
        const at = std.mem.indexOfScalar(*Group, self.groups.items, g) orelse return null;
        return self.groups.items[(at + 1) % self.groups.items.len];
    }

    /// Moves pane `id` from `from` into `to`, beside `to`'s last focused
    /// pane, split along that pane's longer side. The pane's program sees
    /// a `resize` and nothing else. `from` closes if this was its last
    /// pane; the main window's last pane stays where it is.
    fn moveToGroup(self: *Ui, id: PaneId, from: *Group, to: *Group) !void {
        if (from == to) return;
        try self.unzoom(from);
        try self.unzoom(to);
        // Measured before the edit: the rect it has now.
        const target = to.last_focused;
        const r = to.bounds.get(target) orelse Bounds{};
        // Cells are about twice as tall as wide, so a pane at least twice
        // as many columns as rows is the wider one.
        const axis: layout.Axis = if (r.cols >= r.rows * 2) .row else .column;

        switch (try self.detach(from, id)) {
            .taken => {},
            .last => {
                if (from == self.mainGroup()) return;
                _ = from.bounds.remove(id);
                try self.dissolve(from);
            },
        }
        try self.insertBeside(to, target, id, axis);
        self.setFocus(id);
    }

    /// `close_tree_request`: the user closed one of the host's windows.
    /// With `merge` its panes move into the main window, else they close;
    /// either way the window's tree goes with its last pane.
    ///
    /// The main window's tree can't go, so closing the main window empties
    /// the next window into it instead, and the host makes that window
    /// the main one (it watches for the tree that goes). With `merge` the
    /// next window's panes join the main window's; without, the main
    /// window's panes close and the next window's layout takes their
    /// place (`removePane`'s `absorbInto`).
    fn closeTree(self: *Ui, r: glyphwire.CloseTreeRequestEvent) !void {
        const g = self.groupFor(r.tree) orelse return;
        if (g == self.mainGroup()) return self.closeMain(r.merge);
        self.endMode();
        try self.unzoom(g);
        var ids: std.ArrayList(PaneId) = .empty;
        defer ids.deinit(self.alloc);
        try g.tree.leavesInOrder(self.alloc, &ids);
        // The last pane dissolves `g`, so it isn't touched after that.
        for (ids.items) |id| {
            if (r.merge) {
                try self.moveToGroup(id, g, self.mainGroup());
            } else {
                try self.removePane(id);
            }
        }
    }

    /// The main window's half of `closeTree`. Nothing with no other
    /// window: the host quits instead of asking.
    fn closeMain(self: *Ui, merge: bool) !void {
        if (self.groups.items.len < 2) return;
        self.endMode();
        const main = self.mainGroup();
        const next = self.groups.items[1];
        try self.unzoom(main);
        try self.unzoom(next);
        var ids: std.ArrayList(PaneId) = .empty;
        defer ids.deinit(self.alloc);
        if (merge) {
            try next.tree.leavesInOrder(self.alloc, &ids);
            // The last one dissolves `next`.
            for (ids.items) |id| try self.moveToGroup(id, next, main);
        } else {
            try main.tree.leavesInOrder(self.alloc, &ids);
            // The last one brings `next`'s layout into the main window.
            for (ids.items) |id| try self.removePane(id);
        }
    }

    /// Zoom swaps the wire root for a 1-child wrapper holding the focused
    /// pane. Every other pane simply stops being reached by the layout walk
    /// and goes unmapped -- it keeps its program and its contents, it just
    /// isn't composited or focusable. The real tree, and whatever ratios a
    /// mouse drag left on it, sit untouched underneath.
    fn zoomToggle(self: *Ui) !void {
        const g = self.focusedGroup();
        if (g.zoomed != null) return self.unzoom(g);

        const wrapper = try self.client.createSplit(.row, new_pane_tree_split);
        try self.client.setSplitChildren(wrapper, &.{glyphwire.SplitChildInput.paneWeighted(self.focused, 1)}, pane_tree);
        try self.client.setRootSplit(wrapper, g.rootOpts());
        g.zoomed = .{
            .pane = self.focused,
            .wrapper = wrapper,
            .restore_root = g.current_root_wire,
            .restore_bounds = g.bounds.get(self.focused) orelse .{},
        };
        g.current_root_wire = wrapper;
        self.setFocus(self.focused);
    }

    /// Puts `g`'s real tree back as its wire root. A no-op when not zoomed.
    fn unzoom(self: *Ui, g: *Group) !void {
        const z = g.zoomed orelse return;
        try self.client.setRootSplit(z.restore_root, g.rootOpts());
        g.current_root_wire = z.restore_root;
        self.client.destroySplit(z.wrapper, pane_tree) catch {};
        g.zoomed = null;
        if (g.bounds.getPtr(z.pane)) |b| b.* = z.restore_bounds;
        // Focus has to be re-asserted: it fell back to another pane
        // while this pane's neighbours were unmapped.
        if (self.focused == z.pane) self.setFocus(z.pane);
    }

    /// Moves every pane one slot along the layout (`dir` as in
    /// `splittree.rotate`), leaving the splits and their ratios alone:
    /// each leaf's slot is re-pointed at its new pane with
    /// window-scope `replace_split_child`, all in one batch so no frame shows a
    /// pane in two slots at once. Focus stays on the slot. While zoomed
    /// the zoom stays on and shows the pane that arrived in its slot.
    fn rotate(self: *Ui, dir: splittree.Side) !void {
        const g = self.focusedGroup();
        if (g.tree.count() < 2) return;

        // Each slot's rect before the move, so `bounds` can follow the
        // panes right away: an arrow in the next command measures from
        // where each pane now is, not where it was. The zoomed pane's
        // real slot is its pre-zoom rect, not the full window.
        var before: std.ArrayList(PaneId) = .empty;
        defer before.deinit(self.alloc);
        try g.tree.leavesInOrder(self.alloc, &before);
        const rects = try self.alloc.alloc(Bounds, before.items.len);
        defer self.alloc.free(rects);
        var focus_slot: usize = 0;
        for (before.items, rects, 0..) |id, *r, i| {
            r.* = g.bounds.get(id) orelse .{};
            if (g.zoomed) |z| if (z.pane == id) {
                r.* = z.restore_bounds;
            };
            if (id == self.focused) focus_slot = i;
        }

        var leaves: std.ArrayList(*layout.Node) = .empty;
        defer leaves.deinit(self.alloc);
        try g.tree.rotate(self.alloc, dir, &leaves);

        var batch = self.client.batch();
        defer batch.deinit();
        for (leaves.items) |node| {
            const parent = node.parent.?; // two or more leaves: none is the root
            try batch.replaceSplitChild(parent.kind.split.handle, node.slot().?.index(), .{ .pane = node.kind.leaf }, pane_tree);
        }
        const arrived = leaves.items[focus_slot].kind.leaf;
        if (g.zoomed) |*z| {
            try batch.replaceSplitChild(z.wrapper, 0, .{ .pane = arrived }, pane_tree);
            const full = g.bounds.get(z.pane) orelse Bounds{};
            for (leaves.items, rects) |node, r| try g.bounds.put(node.kind.leaf, r);
            try g.bounds.put(arrived, full);
            z.pane = arrived;
            z.restore_bounds = rects[focus_slot];
        } else {
            for (leaves.items, rects) |node, r| try g.bounds.put(node.kind.leaf, r);
        }
        var res = try batch.send();
        res.deinit();
        self.setFocus(arrived);
    }

    /// Makes `handle` the root of `g`'s real tree. While zoomed the wire
    /// root is the zoom wrapper and must stay that way, so the new root is
    /// only recorded for `unzoom` to install.
    fn installRoot(self: *Ui, g: *Group, handle: glyphwire.SplitHandle) !void {
        if (g.zoomed) |*z| {
            z.restore_root = handle;
            return;
        }
        try self.client.setRootSplit(handle, g.rootOpts());
        g.current_root_wire = handle;
    }

    /// `axis`: which split axis this resize applies to (the focused pane's
    /// immediate parent has to have it, or there's nothing to move);
    /// `grow`: whether the focused pane should get bigger.
    /// `move_pane_divider`'s `delta` is signed relative to the child at
    /// `index` (always 0 here -- a binary split has exactly one divider):
    /// positive grows the first child and shrinks the second.
    fn resizeFocused(self: *Ui, axis: layout.Axis, grow: bool) !void {
        const g = self.focusedGroup();
        const leaf = g.tree.find(self.focused) orelse return;
        const parent = (leaf.parent orelse return).kind.split;
        if (parent.axis != axis) return; // this key doesn't apply here
        const grows_first = grow == (leaf.slot() == .first);
        const delta: i64 = if (grows_first) resize_step else -resize_step;
        try self.client.moveDivider(parent.handle, 0, delta, pane_tree);
    }

    // ── Modes: the palette and layout mode ──────────────────────────────

    /// Raises the overlay over the focused window and gives it the
    /// keyboard. The size is asked for after the raise, since only a
    /// raised overlay is laid out at the window's size.
    fn raise(self: *Ui, mode: Mode) !void {
        const g = self.focusedGroup();
        try self.client.setOverlayPane(self.overlay);
        try self.client.focusPane(self.overlay);
        self.mode = mode;
        self.mode_group = g;
        const size = try self.client.getSize();
        self.win = .{ .cols = size.cols, .rows = size.rows };
    }

    /// Ends whatever mode is up: everything on the overlay hidden, focus
    /// handed back to the pane that had it (or took it meanwhile, see
    /// `setFocus`), then the overlay lowered -- in that order, so focus is
    /// never on a pane that has left the screen. A no-op with no mode up.
    fn endMode(self: *Ui) void {
        if (self.mode == .none) return;
        self.mode = .none;
        self.mode_group = null;
        self.drag = null;
        self.join = null;
        if (self.palette.isOpen()) self.palette.close();
        self.client.setLayerVisible(self.hint_layer, false) catch {};
        self.client.setLayerVisible(self.shade_layer, false) catch {};
        self.client.setDropTarget(null, null) catch {};
        self.client.focusPane(self.focused) catch {};
        self.client.setOverlayPane(null) catch {};
    }

    /// Redraws what the mode up shows, after anything changed it.
    fn redraw(self: *Ui) void {
        switch (self.mode) {
            .none => {},
            .palette => self.renderPalette() catch |err| self.logError("draw palette", err),
            .layout => {
                self.renderHint(layout_hint) catch |err| self.logError("draw layout hint", err);
                if (self.drag) |d| {
                    self.showShade();
                    self.showDrop(d.drop, d.pane);
                }
            },
            .join => {
                const j = self.join orelse return;
                const g = self.mode_group orelse return;
                const alone = g.tree.count() < 2 and self.groups.items.len < 2;
                const hint = if (alone) join_alone_hint else if (j.context != null) move_hint else join_hint;
                self.renderHint(hint) catch |err| self.logError("draw join hint", err);
                self.showShadeOn(j.from);
            },
        }
    }

    /// Re-reads the theme for the palette's frame, which is a nine-patch
    /// picked by name and so doesn't recolour on its own.
    fn restyle(self: *Ui) void {
        const style = self.paletteStyle() catch return;
        self.palette.setStyle(style) catch |err| self.logError("restyle palette", err);
        self.redraw();
    }

    fn paletteStyle(self: *Ui) !palette.Style {
        self.palette_theme = try self.client.getTheme();
        return palette.styleFromTheme(&self.palette_theme, .{});
    }

    /// A keystroke while the overlay has the keyboard.
    fn modeKey(self: *Ui, k: glyphwire.KeyEvent) void {
        if (!k.pressed) return;
        switch (self.mode) {
            .none => {},
            .palette => switch (self.palette.key(k) catch .handled) {
                .accept => self.acceptPalette(),
                .closed => self.endMode(),
                .handled => if (self.palette.dirty) self.redraw(),
            },
            .layout => if (k.key == .escape or k.key == .enter) self.endMode(),
            .join => switch (k.key) {
                .escape => self.endMode(),
                .left => self.joinToward(.left, k.mods.shift),
                .right => self.joinToward(.right, k.mods.shift),
                .up => self.joinToward(.up, k.mods.shift),
                .down => self.joinToward(.down, k.mods.shift),
                else => {},
            },
        }
    }

    fn modeText(self: *Ui, text: []const u8) void {
        // Uppercase only: a held `m` from the context switcher repeats as
        // text here once the overlay has the keyboard.
        if (self.mode == .join and std.mem.eql(u8, text, "M")) return self.joinNextWindow();
        if (self.mode != .palette) return;
        self.palette.text(text) catch |err| self.logError("palette", err);
        if (self.palette.dirty) self.redraw();
    }

    fn modeMouseButton(self: *Ui, m: glyphwire.MouseButtonEvent) void {
        if (m.button != .left) return;
        switch (self.mode) {
            .none => {},
            .palette => if (m.pressed) switch (self.palette.click(m.cell)) {
                .accept => self.acceptPalette(),
                .closed => self.endMode(),
                .handled => {},
            },
            .layout => if (m.pressed) self.startDrag(m.cell) else self.endDrag(),
            .join => if (m.pressed) self.joinAt(m.cell, m.mods.shift),
        }
    }

    fn modeMouseMove(self: *Ui, cell: glyphwire.CellPos) void {
        if (self.mode != .layout) return;
        const g = self.mode_group orelse return;
        const d = if (self.drag) |*held| held else return;
        const rects = self.paneRects(g) catch return;
        defer self.alloc.free(rects);
        const drop = arrange.dropAt(rects, self.window(), d.pane, cell.row, cell.col);
        const same = if (drop) |a| (if (d.drop) |b| a.eql(b) else false) else d.drop == null;
        if (same) return;
        d.drop = drop;
        self.showDrop(drop, d.pane);
    }

    fn window(self: *const Ui) arrange.Rect {
        return .{ .cols = self.win.cols, .rows = self.win.rows };
    }

    /// Every pane in `g`'s tree with its rect. Caller frees.
    fn paneRects(self: *Ui, g: *Group) ![]arrange.PaneRect {
        const out = try self.alloc.alloc(arrange.PaneRect, g.bounds.count());
        var it = g.bounds.iterator();
        var i: usize = 0;
        while (it.next()) |e| : (i += 1) out[i] = .{ .pane = e.key_ptr.*, .rect = e.value_ptr.* };
        return out;
    }

    // ── The palette ─────────────────────────────────────────────────────

    /// Ctrl+B P: every command `inPalette` admits, with the keys that run
    /// it after the prefix.
    fn openPalette(self: *Ui) !void {
        try self.raise(.palette);
        var list = palette.List.init(self.alloc);
        {
            errdefer list.deinit();
            for (std.enums.values(actions.Action)) |a| {
                if (!actions.inPalette(a)) continue;
                try list.addAfterPrefix(@intFromEnum(a), @tagName(a), actions.paletteLabel(a), self.prefix_chord, self.keymap.chordFor(a));
            }
        }
        try self.palette.open(list);
        self.redraw();
    }

    /// Ctrl+B w: `config.layouts` by name, in the palette's popup. With
    /// none configured there is nothing to pick, and the log says why.
    fn openLayoutPicker(self: *Ui) !void {
        if (self.layouts.len == 0) {
            std.log.info("gmux: no named layouts; add some under `layouts` in gmux.conf.lua", .{});
            return;
        }
        try self.raise(.palette);
        var list = palette.List.init(self.alloc);
        {
            errdefer list.deinit();
            for (self.layouts, 0..) |l, i| try list.add(layout_row_base + @as(u32, @intCast(i)), l.name, l.name, null);
        }
        try self.palette.open(list);
        self.redraw();
    }

    /// Runs the pick as if its keys had been pressed, the overlay lowered
    /// first so the command acts on the panes with focus back where it was.
    /// A layout row (Ctrl+B w) opens that layout's window instead.
    fn acceptPalette(self: *Ui) void {
        const id = self.palette.selected() orelse return self.endMode();
        self.endMode();
        if (id >= layout_row_base) {
            self.openLayoutWindow(id - layout_row_base) catch |err| self.logError("open layout", err);
            return;
        }
        self.command(@enumFromInt(id));
    }

    /// Across the top of the window, as wide and tall as the palette's
    /// style allows.
    fn renderPalette(self: *Ui) !void {
        var b = self.client.batch();
        defer b.deinit();
        try self.palette.render(&b, .{ .row = 0, .col = 0, .cols = self.win.cols, .rows = self.win.rows });
        var sent = try b.send();
        sent.deinit();
    }

    // ── Join mode ───────────────────────────────────────────────────────

    /// Ctrl+B j: the focused pane is shaded and the next arrow, click or
    /// `M` picks the pane its program moves into.
    fn openJoin(self: *Ui) !void {
        try self.raise(.join);
        self.join = .{ .from = self.focused, .context = null };
        self.redraw();
    }

    /// `move_context_request`: the same for `r.context` alone, picked in
    /// the host's context switcher, wherever it is in `r.pane`'s stack. A
    /// pane gmux doesn't know is ignored, as in `splitOutContext`.
    fn openMove(self: *Ui, r: glyphwire.MoveContextRequestEvent) !void {
        const g = self.groupOf(r.pane) orelse return;
        self.endMode();
        try self.unzoom(g);
        self.setFocus(r.pane);
        try self.raise(.join);
        self.join = .{ .from = r.pane, .context = r.context };
        self.redraw();
    }

    /// Into the pane facing the source in `dir`. No pane that way keeps
    /// the mode up for another try.
    fn joinToward(self: *Ui, dir: Direction, all: bool) void {
        const g = self.mode_group orelse return;
        self.joinInto(self.neighbor(g, dir) orelse return, all);
    }

    /// Into the pane under a click. The source itself, or a divider,
    /// cancels.
    fn joinAt(self: *Ui, cell: glyphwire.CellPos, all: bool) void {
        const g = self.mode_group orelse return;
        const j = self.join orelse return;
        const into = paneAt(g, cell) orelse return self.endMode();
        if (into == j.from) return self.endMode();
        self.joinInto(into, all);
    }

    /// Into the pane that last had focus in the next window, the one
    /// Ctrl+B M would move the whole pane to.
    fn joinNextWindow(self: *Ui) void {
        const g = self.mode_group orelse return;
        const to = self.nextGroup(g) orelse return;
        // A zoom there may be hiding the pane.
        if (to.zoomed) |z| if (z.pane != to.last_focused) {
            self.unzoom(to) catch |err| return self.logError("unzoom", err);
        };
        self.joinInto(to.last_focused, false);
    }

    /// Ends the mode by moving its program onto `into`'s stack, and focus
    /// with it: the one context the switcher named (`move_context`), else
    /// what is on screen in the source, or with `all` everything above its
    /// base (`join_pane`). The pane left behind closes by itself if it ran
    /// nothing of its own (see the module doc).
    fn joinInto(self: *Ui, into: PaneId, all: bool) void {
        const j = self.join orelse return;
        self.endMode();
        if (j.context) |ctx| {
            self.client.moveContext(ctx, into) catch |err| return self.logError("move program", err);
        } else {
            const moved = self.client.joinPane(j.from, into, .{ .top_only = !all }) catch |err| return self.logError("join pane", err);
            if (moved == 0) return;
        }
        self.setFocus(into);
    }

    // ── Layout mode ─────────────────────────────────────────────────────

    /// Ctrl+B m. Nothing to arrange with one pane in the window, so it
    /// doesn't start.
    fn openLayout(self: *Ui) !void {
        if (self.focusedGroup().tree.count() < 2) return;
        try self.raise(.layout);
        self.redraw();
    }

    fn renderHint(self: *Ui, hint: []const u8) !void {
        const cols = @min(glyphwire.stringWidth(hint), self.win.cols);
        if (cols == 0) return;
        var b = self.client.batch();
        defer b.deinit();
        try b.setLayerSize(self.hint_layer, cols, 1);
        try b.setLayerCellPosition(self.hint_layer, 0, (self.win.cols - cols) / 2);
        try b.writeSpans(&.{.{ .text = hint }}, .{
            .layer = self.hint_layer,
            .row = 0,
            .col = 0,
            .fg = glyphwire.Color.role(.popup_fg),
            .max_cols = cols,
            .pad = true,
        });
        try b.setLayerVisible(self.hint_layer, true);
        var sent = try b.send();
        sent.deinit();
    }

    /// A press picks up the pane under the pointer; a press on a divider
    /// band picks up nothing.
    fn startDrag(self: *Ui, cell: glyphwire.CellPos) void {
        const g = self.mode_group orelse return;
        self.drag = .{ .pane = paneAt(g, cell) orelse return };
        self.showShade();
    }

    /// The pane of `g` whose rect holds `cell`; null on a divider.
    fn paneAt(g: *const Group, cell: glyphwire.CellPos) ?PaneId {
        var it = g.bounds.iterator();
        while (it.next()) |e| {
            const r = e.value_ptr.*;
            if (cell.row >= r.row and cell.row < r.row + r.rows and cell.col >= r.col and cell.col < r.col + r.cols) return e.key_ptr.*;
        }
        return null;
    }

    /// Darkens the pane being dragged (`shade_layer`), so it reads as the
    /// one picked up; hidden with no drag.
    fn showShade(self: *Ui) void {
        const d = self.drag orelse {
            self.client.setLayerVisible(self.shade_layer, false) catch {};
            return;
        };
        self.showShadeOn(d.pane);
    }

    /// Darkens `pane`: the one being dragged, or join mode's source.
    fn showShadeOn(self: *Ui, pane: PaneId) void {
        const r = self.boundsOf(pane) orelse return;
        if (r.cols == 0 or r.rows == 0) return;
        var b = self.client.batch();
        defer b.deinit();
        b.setLayerSize(self.shade_layer, r.cols, r.rows) catch return;
        b.setLayerCellPosition(self.shade_layer, r.row, r.col) catch return;
        b.setLayerVisible(self.shade_layer, true) catch return;
        var sent = b.send() catch |err| return self.logError("shade pane", err);
        sent.deinit();
    }

    /// The release drops the pane wherever the highlight says. Layout mode
    /// stays on for the next move.
    fn endDrag(self: *Ui) void {
        const d = self.drag orelse return;
        self.drag = null;
        self.showShade();
        self.client.setDropTarget(null, null) catch {};
        const drop = d.drop orelse return;
        const g = self.mode_group orelse return;
        self.applyDrop(g, d.pane, drop) catch |err| self.logError("move pane", err);
    }

    /// Washes the cells `drop` would give the dragged pane, on the
    /// overlay's root layer, under the hint; null clears it.
    fn showDrop(self: *Ui, drop: ?arrange.Drop, dragged: PaneId) void {
        const d = drop orelse {
            self.client.setDropTarget(null, null) catch {};
            return;
        };
        const g = self.mode_group orelse return;
        const rects = self.paneRects(g) catch return;
        defer self.alloc.free(rects);
        const root_run = switch (d) {
            .window => |e| arrange.windowRun(&g.tree, dragged, e.axis()),
            .pane => 0,
        };
        const r = arrange.highlight(d, rects, self.window(), root_run);
        self.client.setDropTarget(null, .{ .cells = .{ .row = r.row, .col = r.col, .rows = r.rows, .cols = r.cols } }) catch {};
    }

    /// Moves `dragged` to `drop` within `g`. The tree is edited first, then
    /// every split's children are re-sent in one batch with the weights
    /// `arrange.childWeights` gives them -- a move can reshape several
    /// splits at once, which the one-slot edits splitting and closing use
    /// can't express.
    fn applyDrop(self: *Ui, g: *Group, dragged: PaneId, drop: arrange.Drop) !void {
        const axis = switch (drop) {
            .pane => |p| switch (p.zone) {
                .center => return self.swapPanes(g, dragged, p.pane),
                .edge => |e| e.axis(),
            },
            .window => |e| e.axis(),
        };
        const handle = try self.client.createSplit(toWireAxis(axis), new_pane_tree_split);
        const moved = arrange.move(&g.tree, dragged, drop, handle) catch |err| {
            self.client.destroySplit(handle, pane_tree) catch {};
            return err;
        };

        var splits: std.ArrayList(*layout.Node) = .empty;
        defer splits.deinit(self.alloc);
        try arrange.splitNodes(self.alloc, g.tree.root, &splits);

        var batch = self.client.batch();
        defer batch.deinit();
        for (splits.items) |n| {
            const w = arrange.childWeights(n, &moved.runs, &g.bounds, dragged);
            const refs = layout.childRefs(n);
            try batch.setSplitChildren(n.kind.split.handle, &.{ weightedInput(refs[0], w[0]), weightedInput(refs[1], w[1]) }, pane_tree);
        }
        // Layout mode unzoomed on the way in, so the wire root is the
        // tree's. Two or more panes, so the root is a split.
        const root = g.tree.root.kind.split.handle;
        if (root != g.current_root_wire) try batch.setRootSplit(root, g.rootOpts());
        try batch.destroySplit(moved.removed_handle, pane_tree);
        var res = try batch.send();
        res.deinit();
        g.current_root_wire = root;
        self.setFocus(dragged);
    }

    /// A drop on another pane's middle: the two trade slots, every size
    /// kept, the way `rotate` moves panes.
    fn swapPanes(self: *Ui, g: *Group, a: PaneId, b: PaneId) !void {
        const nodes = try g.tree.swapLeaves(a, b);
        var batch = self.client.batch();
        defer batch.deinit();
        for (nodes) |node| {
            const parent = node.parent.?; // two or more leaves: none is the root
            try batch.replaceSplitChild(parent.kind.split.handle, node.slot().?.index(), .{ .pane = node.kind.leaf }, pane_tree);
        }
        var res = try batch.send();
        res.deinit();
        const ra = g.bounds.get(a) orelse Bounds{};
        const rb = g.bounds.get(b) orelse Bounds{};
        try g.bounds.put(a, rb);
        try g.bounds.put(b, ra);
        self.setFocus(a);
    }
};
