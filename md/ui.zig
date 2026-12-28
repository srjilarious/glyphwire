// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gwmd's client half: a dedicated context holding the rendered page on
//! one tall layer, plus a one-row statusline.
//!
//! The page layer is the whole document at once -- as many rows as the
//! layout needs, with the window as its viewport -- in the default `host`
//! scroll mode (the one gw-read's page and zoe's tree pane use). Scrolling
//! is then just moving the viewport: arrows, PgUp/PgDn and Home/End send
//! `set_layer_scroll_offset`, and the wheel and scrollbar are the host's
//! own, reported back as `scroll_offset`. Nothing is redrawn to scroll.
//!
//! Every link occurrence gets a metadata blob (`{"kind":"link","href":...}`)
//! tagged on every cell it covers -- its text, in a paragraph or a table
//! cell, or each row of a linked image. A click resolves through
//! `get_metadata`, Tab/Shift+Tab move a highlight (`set_highlight`)
//! through them in reading order and Enter follows the highlighted one. What following means is `nav.zig`'s
//! call: a `#section` scrolls, a local Markdown file replaces the page
//! (with Backspace/Alt+Left and Alt+Right as back and forward), and
//! everything else goes to `xdg-open` -- web and mail links straight
//! away, other schemes and linked launchers or executables after a y/n
//! in the statusline (`openLink`, `applib/openexternal.zig`).
//!
//! Text selects the way it does in the shell: the page layer is opted in
//! to the host's own drag, double- and triple-click selection
//! (`mouse_select`), so a plain click still reaches gwmd as a link click
//! and the host's Ctrl+Shift+C copies what was dragged over. What makes
//! the copy read as prose is in the writes: each word-wrapped line says
//! how it joins the next (`line_join`), so a paragraph copies as one
//! line, and the margin left of every line, rules, a quote's bar and a
//! code block's language tag are written unselectable, so none of the
//! layout's furniture comes along. Double-clicking the filename in the
//! statusline copies the page's absolute path.
//!
//! The open file is watched: written from elsewhere (an editor in the
//! next pane), the page re-reads and redraws where it was scrolled to,
//! the way `r` does by hand (`filewatch.zig`).
//!
//! `/` or Ctrl+F opens the find bar (`findbar.zig`) over the top-right
//! corner, on a layer of its own. Every rendered line and table cell is a
//! searchable `Line`; `search.zig` finds the hits, and each is shown by
//! rewriting its line with the hit's characters on the theme's
//! `match_bg` (`match_current_bg` for the one landed on). Every other
//! piece's background is spelled out rather than left as it was, so a
//! line that loses its hit is put back by the same write. Closing the
//! bar leaves the hits lit for `n` / Shift+N; Escape then drops them.

const std = @import("std");
const glyphwire = @import("glyphwire");
const homepath = @import("applib").homepath;
const names = @import("applib").names;
const StatusMessage = @import("applib").StatusMessage;
const inotify = @import("applib").inotify;
const openexternal = @import("applib").openexternal;
const fullscreen = @import("applib").fullscreen;
const lineedit = @import("applib").lineedit;
const actions = @import("actions.zig");
const config_mod = @import("config.zig");
const search = @import("search.zig");
const searchlines = @import("searchlines.zig");
const findbar = @import("findbar.zig");
const theming = @import("theming.zig");
const themes = @import("applib").theme;
const palette = @import("applib").palette;
const zmd = @import("zmd");
const layout_mod = @import("layout.zig");
const nav = @import("nav.zig");
const filewatch = @import("filewatch.zig");

const Layout = layout_mod.Layout;
const Piece = search.Piece;
const Tone = layout_mod.Tone;
const Color = glyphwire.Color;

// Every colour is a theme role the host resolves against the window's
// theme (`glyphwire.theme`): the document roles (`heading1`, `code_bg`,
// `quote`, ...) are shared with every other program that draws prose.
const role = Color.role;

const bg_page = role(.bg);
const bg_code = role(.code_block_bg);
const bg_inline_code = role(.code_bg);
const bg_status = role(.status_bg);
const bg_table_alt = role(.table_alt_row_bg);
const fg_body = role(.fg);
const fg_bold = role(.strong);
const fg_italic = role(.emphasis);
const fg_strike = role(.strike);
const fg_link = role(.link);
const fg_code = role(.code);
const fg_code_block = role(.code_block);
const fg_quote = role(.quote);
const fg_marker = role(.list_marker);
const fg_rule = role(.rule);
const fg_muted = role(.fg_dim);
const fg_status = role(.status_fg);
const fg_h1 = role(.heading1);
const fg_h2 = role(.heading2);
const fg_h3 = role(.heading3);
const fg_h4 = role(.heading4);
const fg_h5 = role(.heading5);
const fg_h6 = role(.heading6);
const bg_match = role(.match_bg);
const bg_match_current = role(.match_current_bg);
/// Spelled out (alpha 0) where a rewrite must put a cell's background
/// back to none: `transparent_bg` would keep a stale hit's.
const bg_none: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

fn toneColor(t: Tone) Color {
    return switch (t) {
        .body => fg_body,
        .h1 => fg_h1,
        .h2 => fg_h2,
        .h3 => fg_h3,
        .h4 => fg_h4,
        .h5 => fg_h5,
        .h6 => fg_h6,
        .quote => fg_quote,
        .code => fg_code_block,
        .marker => fg_marker,
        .rule => fg_rule,
        .muted => fg_muted,
    };
}

/// A span's foreground: a link's colour wins, then inline style, then the
/// block's tone. Headings keep their colour through bold/italic.
fn spanColor(s: layout_mod.Span) Color {
    if (s.link != null) return fg_link;
    if (s.style.code and s.tone != .code) return fg_code;
    switch (s.tone) {
        .body, .quote => {},
        else => return toneColor(s.tone),
    }
    if (s.style.strike) return fg_strike;
    if (s.style.bold) return fg_bold;
    if (s.style.italic) return fg_italic;
    return toneColor(s.tone);
}

const status_rows = 1;

/// One loaded image: the server handle and its pixel size. `handle` is
/// null for a source that couldn't be loaded, so a missing file is only
/// tried once per page.
const Image = struct {
    handle: ?glyphwire.ImageHandle,
    w: u32 = 0,
    h: u32 = 0,
};

/// Where the reader was, for Back and Forward.
const Visit = struct {
    path: []u8,
    scroll: usize,
};

/// The find bar's spot in the window, while it is up.
const FindPlace = struct { col: usize, layout: findbar.Layout };

/// Everything about the open file. Replaced wholesale on navigation.
const Page = struct {
    /// Absolute path of the file.
    path: []u8,
    source: []u8,
    doc: zmd.Document,
    /// Keyed by the source as written in the document (owned by `doc`).
    images: std.StringHashMapUnmanaged(Image) = .empty,

    fn dir(self: *const Page) []const u8 {
        return std.fs.path.dirname(self.path) orelse "/";
    }

    fn displayName(self: *const Page) []const u8 {
        return std.fs.path.basename(self.path);
    }
};

pub const Ui = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *glyphwire.Client,
    listener: *glyphwire.InputListener,

    context: glyphwire.ContextHandle,
    page_layer: glyphwire.LayerHandle,
    status_layer: glyphwire.LayerHandle,

    win: struct { cols: usize, rows: usize },
    cell: struct { w: u32, h: u32 },
    max_width: usize,
    /// The process environment, borrowed: `$HOME` for spelling the title's
    /// path with `~`, and whether this is a remote session (`openLink`).
    environ: *const std.process.Environ.Map,

    page: ?Page = null,
    lay: ?Layout = null,
    /// One metadata handle per `lay.links` entry.
    metas: std.ArrayList(glyphwire.MetadataHandle) = .empty,
    tables: std.ArrayList(glyphwire.TableHandle) = .empty,
    /// `lay.tabOrder()`: link indices in reading order.
    tab_order: []usize = &.{},
    /// Position in `tab_order` of the highlighted link.
    focus: ?usize = null,
    /// The link under the pointer, for the statusline.
    hover: ?usize = null,

    scroll: usize = 0,
    back: std.ArrayList(Visit) = .empty,
    forward: std.ArrayList(Visit) = .empty,

    /// A transient statusline message; cleared on the next keystroke.
    message: StatusMessage = .{},
    /// A link target waiting on "Open ... with xdg-open? (y/n)" in the
    /// statusline (`openLink`, `answerOpen`). Owned.
    pending_open: ?[]u8 = null,
    /// The key that answered `pending_open` comes again as `text`, which
    /// must not reach the keymap (`y` is nothing, but `/` is find). Cleared
    /// by the next key, so a key that types nothing can't eat later text.
    swallow_text: bool = false,
    status_dirty: bool = true,
    quit: bool = false,
    /// Every key, by action: `actions.defaults` under `config.keys`.
    keymap: actions.Keymap = .{},
    /// The find bar's: `actions.find_defaults` under `config.find_keys`.
    find_keymap: actions.FindKeymap = .{},

    /// `md.conf.lua`, for the picker's `themes`.
    cfg: *config_mod.Config,
    /// The theme showing (the window's, or gwmd's own), and where it came
    /// from (`theming.zig`).
    th: themes.Stored,
    theme_source: theming.Source,
    picker: theming.Picker,

    // ── Search ──
    find_layer: glyphwire.LayerHandle,
    /// The panel nine-patch behind the bar; null draws it flat.
    find_patch: ?glyphwire.NinePatchHandle = null,
    /// The theme's panel style the patch was made from, so a theme
    /// switch that changes it is noticed.
    panel_style_buf: [64]u8 = undefined,
    panel_style_len: usize = 0,
    /// Set while the bar is up and has the keyboard.
    find: ?FindPlace = null,
    query: lineedit.LineEdit,
    /// The field still holds the last search, shown selected: the first
    /// character typed replaces it.
    query_fresh: bool = false,
    search_opts: search.Options,
    results: search.Results = .{},
    /// Index into `results.hits` of the hit landed on.
    current: ?usize = null,
    /// Where typing searches from: the scroll position the bar opened at.
    find_anchor: usize = 0,
    /// The page's searchable lines in document order, rebuilt with every
    /// layout (`searchlines.zig`).
    lines: searchlines.Lines = .{},
    /// Each of `results.hits`' row, for `search.firstFrom`.
    hit_rows: std.ArrayList(usize) = .empty,
    /// Per line, its hits' span of `results.hits` (`lo..hi`).
    line_hits: std.ArrayList(struct { lo: usize, hi: usize }) = .empty,
    /// The lines drawn with a hit on them right now, so a change knows
    /// which to put back.
    drawn_lit: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// `config.file_watch`: how the page's file is followed (the policy
    /// zoe and salacommander share, `applib/inotify.zig`).
    watch_mode: inotify.Mode = .auto,
    /// The page's directory, watched so an outside write reloads it.
    /// Null under `poll` / `off`, or where inotify can't start; the file
    /// is polled instead (except under `off`).
    watcher: ?*inotify.Watcher = null,
    /// The page's directory is followed by polling: no watcher, a network
    /// or FUSE mount under `auto`, or one inotify couldn't watch.
    polled: bool = true,
    /// The page's file as last read, or null once it was reported gone
    /// (`filewatch.decide`).
    disk: ?filewatch.Stamp = null,
    /// When the next look at the file is due, if one is armed.
    disk_due: ?std.Io.Clock.Timestamp = null,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        client: *glyphwire.Client,
        listener: *glyphwire.InputListener,
        cfg: *config_mod.Config,
        start_theme: theming.Choice,
        max_width: usize,
        environ: *const std.process.Environ.Map,
    ) !*Ui {
        const self = try alloc.create(Ui);
        errdefer alloc.destroy(self);

        // A dedicated context; the page layer draws its own scrollbar. A
        // reader: nothing takes typed text, so no caret.
        // The theme is kept for the frames picked by name (the find
        // bar's, the picker's): gwmd's own when it starts in one, else
        // the window's.
        const opened = try fullscreen.open(client, listener, .{
            .title = "gwmd",
            .root_background = bg_page,
            .theme = start_theme.theme,
            .keep_theme = true,
        });
        errdefer opened.close(client);
        const context = opened.grant.context;
        const size = opened.size;
        const metrics = opened.metrics;

        const page_layer = try client.createLayer(size.cols, size.rows, 0);
        // Created after the page, so it composites on top.
        const status_layer = try client.createLayer(size.cols, status_rows, 0);
        // Last, over both; hidden until `/`.
        const find_layer = try client.createLayer(findbar.fixed_cols + findbar.max_field_cols, 1, 0);
        try client.setLayerVisible(find_layer, false);
        try client.setLayerShadow(find_layer, glyphwire.Shadow.dialog);
        // The theme picker over everything, hidden until `t`.
        const th = opened.th.?;
        var picker_popup = try palette.Popup.init(alloc, client, theming.paletteStyle(&th));
        errdefer picker_popup.deinit();

        try client.setLayerBackground(page_layer, bg_page);
        try client.setLayerBackground(status_layer, bg_status);
        try client.setLayerMouseSelect(page_layer, true);

        var keymap = try actions.Keymap.initDefaults(alloc, &actions.defaults);
        errdefer keymap.deinit(alloc);
        try keymap.apply(alloc, cfg.keys);
        var find_keymap = try actions.FindKeymap.initDefaults(alloc, &actions.find_defaults);
        errdefer find_keymap.deinit(alloc);
        try find_keymap.apply(alloc, cfg.find_keys);
        var query = try lineedit.LineEdit.init(alloc, "");
        errdefer query.deinit(alloc);

        self.* = .{
            .keymap = keymap,
            .find_keymap = find_keymap,
            .cfg = cfg,
            .th = th,
            .theme_source = start_theme.source,
            .picker = .{ .popup = picker_popup },
            .find_layer = find_layer,
            .query = query,
            .search_opts = .{ .case = cfg.search_case, .fuzzy = cfg.search_fuzzy },
            .alloc = alloc,
            .io = io,
            .client = client,
            .listener = listener,
            .context = context,
            .page_layer = page_layer,
            .status_layer = status_layer,
            .win = .{ .cols = size.cols, .rows = size.rows },
            .cell = .{ .w = metrics.w, .h = metrics.h },
            .max_width = max_width,
            .environ = environ,
            // Without it the page still follows the file, a second late.
            .watch_mode = cfg.file_watch,
            .watcher = if (inotify.wantsWatcher(cfg.file_watch)) inotify.Watcher.start(alloc, listener) catch null else null,
        };
        self.setPanelStyle(self.th.panelStyle());
        if (self.find_patch == null) try client.setLayerBackground(find_layer, role(.popup_bg));
        return self;
    }

    pub fn deinit(self: *Ui) void {
        const alloc = self.alloc;
        self.closePage();
        self.metas.deinit(alloc);
        self.tables.deinit(alloc);
        for (self.back.items) |v| alloc.free(v.path);
        for (self.forward.items) |v| alloc.free(v.path);
        self.back.deinit(alloc);
        self.forward.deinit(alloc);
        self.keymap.deinit(alloc);
        self.find_keymap.deinit(alloc);
        self.query.deinit(alloc);
        self.results.deinit(alloc);
        self.lines.deinit(alloc);
        self.hit_rows.deinit(alloc);
        self.line_hits.deinit(alloc);
        self.drawn_lit.deinit(alloc);
        theming.deinit(self);
        if (self.pending_open) |t| alloc.free(t);
        if (self.watcher) |w| w.stop();
        self.client.destroyContext(self.context) catch {};
        alloc.destroy(self);
    }

    // ── Loop ────────────────────────────────────────────────────────────

    pub fn run(self: *Ui) !void {
        while (!self.quit) {
            if (self.status_dirty) try self.renderStatus();
            if (self.picker.popup.dirty) try theming.render(self);
            // The watcher's thread ends this wait early (`wake`, which
            // `next` returns as no event); the poll's beat ends it on time.
            self.armDiskCheck();
            const timeout: std.Io.Timeout = if (self.disk_due) |due| .{ .deadline = due } else .none;
            var events = self.listener.drain(timeout);
            while (!self.quit) {
                const ev = try events.next() orelse break;
                try self.handleEvent(ev);
            }
            if (self.diskCheckDue()) try self.checkDisk();
        }
    }

    fn handleEvent(self: *Ui, ev: glyphwire.Event) !void {
        defer ev.deinit(self.alloc);
        switch (ev) {
            .resize => |r| {
                self.win = .{ .cols = r.cols, .rows = r.rows };
                // A font-size step changes the cell metrics too, and
                // arrives as one resize carrying them.
                self.cell = .{ .w = r.cell.w, .h = r.cell.h };
                const old_rows = if (self.lay) |l| l.rows else 1;
                const old_scroll = self.scroll;
                try self.relayout();
                // Keep roughly the same part of the document in view --
                // the text reflows, so a row number means nothing.
                const new_rows = if (self.lay) |l| l.rows else 1;
                self.scrollTo(old_scroll * new_rows / @max(old_rows, 1));
                if (self.picker.popup.isOpen()) self.picker.popup.dirty = true;
            },
            .scroll_offset => |so| {
                if (self.picker.popup.scrolled(so)) return;
                // The wheel or the scrollbar: the host already moved the
                // viewport, so just follow it.
                if (so.layer == self.page_layer) {
                    self.scroll = so.row;
                    self.status_dirty = true;
                }
            },
            .mouse_move => |m| self.handleMouseMove(m),
            .mouse_button => |m| try self.handleMouseButton(m),
            .key => |k| if (k.pressed) try self.handleKey(k),
            .text => |t| try self.handleText(t.text),
            // The window's theme changed (or ours did): every colour is a
            // role the host has already recoloured.
            .theme => try self.themeChanged(try self.client.getTheme()),
            .shutdown => self.quit = true,
            else => {},
        }
    }

    /// Catches up with the theme the host now draws this context in.
    /// Only the frames are picked by name, so only they are redone: the
    /// find bar's nine-patch when the panel style changed, and the
    /// picker's.
    pub fn themeChanged(self: *Ui, st: themes.Stored) !void {
        self.th = st;
        self.status_dirty = true;
        try self.picker.popup.setStyle(theming.paletteStyle(&self.th));
        if (std.mem.eql(u8, self.th.panelStyle(), self.panel_style_buf[0..self.panel_style_len])) return;
        if (self.find_patch) |np| self.client.destroyNinePatch(np) catch {};
        self.find_patch = null;
        self.setPanelStyle(self.th.panelStyle());
        try self.client.setLayerBackground(self.find_layer, if (self.find_patch == null) role(.popup_bg) else null);
        try self.drawFindBar();
    }

    // ── Pages ───────────────────────────────────────────────────────────

    /// Opens `path` as the current page, scrolled to `fragment`'s heading
    /// if it names one. `path` is borrowed. On failure the current page
    /// stays and the statusline says why.
    pub fn open(self: *Ui, path: []const u8, fragment: []const u8) !void {
        const page = (try self.readPage(path)) orelse return;
        self.closePage();
        self.page = page;
        self.syncTitle();
        self.watchPage();
        try self.loadImages();
        try self.relayout();
        self.scrollTo(self.anchorRow(fragment) orelse 0);
    }

    /// Names this context `gwmd <file>` after the open page (`~` for
    /// `$HOME`), so the context switcher and `jobs` say what is being
    /// read. Called on every page change; a failure only leaves the old
    /// title up.
    fn syncTitle(self: *Ui) void {
        const p = &(self.page orelse return);
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const shown = homepath.collapseHome(p.path, self.environ.get("HOME"), &home_buf);
        var buf: [glyphwire.Context.max_title_len]u8 = undefined;
        const title = std.fmt.bufPrint(&buf, "gwmd {s}", .{shown}) catch "gwmd";
        self.client.setContextTitle(title) catch {};
    }

    /// Reads and parses `path` into a `Page`, or sets the statusline and
    /// returns null when there's nothing there to read.
    fn readPage(self: *Ui, path: []const u8) !?Page {
        const abs = try homepath.absolute(self.io, self.alloc, path);
        defer self.alloc.free(abs);

        // A directory means its README, the way a forge shows one.
        const file = (try self.pickFile(abs)) orelse {
            self.setMessage("{s}: no such file", .{path});
            return null;
        };
        errdefer self.alloc.free(file);

        const source = std.Io.Dir.cwd().readFileAlloc(self.io, file, self.alloc, .limited(64 * 1024 * 1024)) catch |err| {
            self.setMessage("{s}: {t}", .{ path, err });
            self.alloc.free(file);
            return null;
        };
        errdefer self.alloc.free(source);
        const doc = try zmd.Document.parse(self.alloc, source);
        return .{ .path = file, .source = source, .doc = doc };
    }

    /// `abs` if it's a file; its README if it's a directory; null if
    /// neither exists. Caller owns the result.
    fn pickFile(self: *Ui, abs: []const u8) !?[]u8 {
        const stat = std.Io.Dir.cwd().statFile(self.io, abs, .{}) catch |err| switch (err) {
            error.IsDir => return self.readmeIn(abs),
            else => return null,
        };
        if (stat.kind == .directory) return self.readmeIn(abs);
        return try self.alloc.dupe(u8, abs);
    }

    fn readmeIn(self: *Ui, dir: []const u8) !?[]u8 {
        for ([_][]const u8{ "README.md", "readme.md", "Readme.md", "index.md" }) |name| {
            const candidate = try std.fs.path.join(self.alloc, &.{ dir, name });
            if (std.Io.Dir.cwd().statFile(self.io, candidate, .{})) |_| return candidate else |_| {}
            self.alloc.free(candidate);
        }
        return null;
    }

    /// Drops the page and everything it put on the server.
    fn closePage(self: *Ui) void {
        self.clearRendered();
        if (self.lay) |*l| l.deinit();
        self.lay = null;
        if (self.page) |*p| {
            var it = p.images.valueIterator();
            while (it.next()) |img| {
                if (img.handle) |h| self.client.destroyImage(h) catch {};
            }
            p.images.deinit(self.alloc);
            p.doc.deinit();
            self.alloc.free(p.source);
            self.alloc.free(p.path);
        }
        self.page = null;
    }

    /// Loads every local image the page shows, once, before the layout
    /// needs their sizes. A remote or unreadable one is remembered as a
    /// failure and gets a placeholder line instead.
    fn loadImages(self: *Ui) !void {
        const p = &(self.page orelse return);
        const srcs = try layout_mod.collectImages(self.alloc, &p.doc);
        defer self.alloc.free(srcs);
        for (srcs) |src| {
            try p.images.put(self.alloc, src, self.loadImage(p, src));
        }
    }

    fn loadImage(self: *Ui, p: *const Page, src: []const u8) Image {
        const target = nav.classify(self.alloc, src) catch return .{ .handle = null };
        const rel = switch (target) {
            .local => |l| l.path,
            else => return .{ .handle = null },
        };
        defer self.alloc.free(rel);
        const path = nav.resolve(self.alloc, p.dir(), rel) catch return .{ .handle = null };
        defer self.alloc.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(64 * 1024 * 1024)) catch return .{ .handle = null };
        defer self.alloc.free(bytes);
        const format = glyphwire.detectImageFormat(bytes) orelse return .{ .handle = null };
        const handle = self.client.loadImage(format.name(), bytes) catch return .{ .handle = null };
        const info = self.client.getImageInfo(handle) catch {
            self.client.destroyImage(handle) catch {};
            return .{ .handle = null };
        };
        return .{ .handle = handle, .w = info.width, .h = info.height };
    }

    fn imageSize(ctx: *const anyopaque, src: []const u8) ?layout_mod.ImageSize {
        const p: *const Page = @ptrCast(@alignCast(ctx));
        const img = p.images.get(src) orelse return null;
        if (img.handle == null) return null;
        return .{ .w = img.w, .h = img.h };
    }

    fn anchorRow(self: *const Ui, fragment: []const u8) ?usize {
        if (fragment.len == 0) return null;
        const l = &(self.lay orelse return null);
        // Heading rows start with the top padding already in them; back
        // off one so the heading isn't flush against the window edge.
        if (l.anchorRow(fragment)) |r| return r -| 1;
        // Anchors are lowercase; a hand-written link may not be.
        var buf: [256]u8 = undefined;
        if (fragment.len > buf.len) return null;
        const lower = std.ascii.lowerString(&buf, fragment);
        if (l.anchorRow(lower)) |r| return r -| 1;
        return null;
    }

    // ── Rendering ───────────────────────────────────────────────────────

    fn viewRows(self: *const Ui) usize {
        return @max(self.win.rows -| status_rows, 1);
    }

    /// Lays the page out for the current window and redraws all of it.
    fn relayout(self: *Ui) !void {
        const p = &(self.page orelse return);
        self.clearRendered();
        if (self.lay) |*l| l.deinit();
        self.lay = null;

        self.lay = try layout_mod.layout(self.alloc, &p.doc, .{
            .width = self.win.cols,
            .max_width = self.max_width,
            .cell_w = self.cell.w,
            .cell_h = self.cell.h,
            .max_image_rows = @max(self.viewRows() -| 2, 4),
            .images = .{ .ctx = p, .sizeOf = imageSize },
        });
        self.tab_order = try self.lay.?.tabOrder(self.alloc);
        try self.buildLines();
        // The hits move with the text. Land on the first one in view
        // again rather than keep the old index, which is another hit now.
        const had_current = self.current != null;
        try self.runSearch();
        if (had_current) self.current = search.firstFrom(self.hit_rows.items, self.scroll);
        try self.render();
        self.status_dirty = true;
        try self.drawFindBar();
    }

    /// Frees what the last render created server-side: tables, metadata.
    fn clearRendered(self: *Ui) void {
        for (self.tables.items) |t| self.client.destroyTable(t) catch {};
        self.tables.clearRetainingCapacity();
        for (self.metas.items) |m| self.client.destroyMetadata(m) catch {};
        self.metas.clearRetainingCapacity();
        if (self.tab_order.len > 0) self.alloc.free(self.tab_order);
        self.tab_order = &.{};
        if (self.focus != null) {
            var h = self.client.clearHighlight(self.page_layer) catch null;
            if (h) |*snap| snap.deinit();
        }
        self.focus = null;
        self.hover = null;
        // A selection's ends are cells; once the text reflows or the page
        // changes, they point at something else.
        self.client.clearSelection(self.page_layer) catch {};
    }

    fn render(self: *Ui) !void {
        const l = &(self.lay orelse return);
        const p = &(self.page orelse return);
        const c = self.client;
        const view = self.viewRows();
        const rows = @max(l.rows, view);

        try c.setLayerSize(self.page_layer, self.win.cols, rows);
        try c.setLayerViewport(self.page_layer, self.win.cols, view);
        try c.setLayerScrollbars(self.page_layer, l.rows > view, false);
        try c.setLayerCellPosition(self.page_layer, 0, 0);
        try c.setLayerSize(self.status_layer, self.win.cols, status_rows);
        try c.setLayerCellPosition(self.status_layer, view, 0);

        // Pass 1: one metadata blob per link, in one round trip.
        {
            var mb = c.batch();
            defer mb.deinit();
            const slots = try self.alloc.alloc(glyphwire.Client.Batch.Slot, l.links.len);
            defer self.alloc.free(slots);
            for (l.links, slots) |link, *slot| {
                const json = try std.json.Stringify.valueAlloc(self.alloc, .{ .kind = "link", .href = link.href }, .{});
                defer self.alloc.free(json);
                slot.* = try mb.createMetadata(json);
            }
            if (l.links.len > 0) {
                var results = try mb.send();
                defer results.deinit();
                try self.metas.ensureTotalCapacity(self.alloc, l.links.len);
                for (slots) |slot| self.metas.appendAssumeCapacity(try results.metadataHandle(slot));
            }
        }

        // Pass 2: every draw in one batch, so the page never shows half
        // drawn.
        var b = c.batch();
        defer b.deinit();
        try b.clear(.{ .layer = self.page_layer });
        try self.padMargins(&b, l);
        var spans: std.ArrayList(glyphwire.Client.Span) = .empty;
        defer spans.deinit(self.alloc);
        self.drawn_lit.clearRetainingCapacity();
        for (l.ops, 0..) |op, op_i| switch (op) {
            .fill => |f| try b.clear(.{ .layer = self.page_layer, .row = f.row, .col = f.col, .rows = f.rows, .cols = f.cols, .bg = bg_code }),
            .text => |t| try self.writeTextOp(&b, &spans, l, t, self.lines.partOf(.{ .op = op_i })),
            .image => |im| {
                const img = p.images.get(im.src) orelse continue;
                const handle = img.handle orelse continue;
                try b.drawImage(handle, .{ .layer = self.page_layer, .row = im.row, .col = im.col, .row_span = im.rows, .col_span = im.cols, .scale = im.scale });
                // A linked image: tag every cell it covers, leaving the
                // picture (the cells' background) in place.
                if (im.link) |li| {
                    const blank = try self.alloc.alloc(u8, im.cols);
                    defer self.alloc.free(blank);
                    @memset(blank, ' ');
                    for (0..im.rows) |r| {
                        try b.writeText(blank, .{
                            .layer = self.page_layer,
                            .row = im.row + r,
                            .col = im.col,
                            .transparent_bg = true,
                            .metadata_id = self.metas.items[li],
                        });
                    }
                }
            },
            .table => {},
        };
        try b.setLayerScrollOffset(self.page_layer, self.scroll, 0);
        var sent = try b.send();
        sent.deinit();

        // Tables last: each is a request (it hands back a handle).
        for (l.ops, 0..) |op, op_i| switch (op) {
            .table => |t| try self.drawTable(op_i, t),
            else => {},
        };
    }

    /// The background a text op's cells have under its text: a code
    /// block's panel, or none.
    fn baseBg(l: *const Layout, t: layout_mod.TextOp) Color {
        for (l.ops) |op| switch (op) {
            .fill => |f| if (t.row >= f.row and t.row < f.row + f.rows and t.col >= f.col and t.col < f.col + f.cols) return bg_code,
            else => {},
        };
        return bg_none;
    }

    /// Writes one text op, cut wherever a search hit on it (`part`, its
    /// part of a searchable line) starts or ends, with every piece's
    /// background spelled out: a rewrite is then all it takes to light or
    /// unlight it.
    fn writeTextOp(
        self: *Ui,
        b: *glyphwire.Client.Batch,
        spans: *std.ArrayList(glyphwire.Client.Span),
        l: *const Layout,
        t: layout_mod.TextOp,
        part: ?usize,
    ) !void {
        const base = baseBg(l, t);
        var pieces: std.ArrayList(Piece) = .empty;
        defer pieces.deinit(self.alloc);
        try self.linePieces(part, t.spans, &pieces);
        spans.clearRetainingCapacity();
        for (pieces.items) |p| {
            const s = t.spans[p.span];
            const inline_code = s.style.code and s.tone != .code;
            try spans.append(self.alloc, .{
                .text = s.text[p.start..p.end],
                .fg = spanColor(s),
                .bg = if (p.lit) hitBg(p) else if (inline_code) bg_inline_code else base,
                .metadata_id = if (s.link) |li| self.metas.items[li] else null,
                .scale = s.scale,
                // `~~struck~~`: the line, as well as the `strike` colour
                // `spanColor` gives it.
                .strikethrough = if (s.style.strike) true else null,
            });
        }
        try b.writeSpans(spans.items, .{
            .layer = self.page_layer,
            .row = t.row,
            .col = t.col,
            .selectable = t.selectable,
            .line_join = t.join,
        });
    }

    /// Writes the blank margin left of each row's text unselectable, so a
    /// selection's tint and copied text start where the text does rather
    /// than at the window's edge. Only rows with text or a table on them:
    /// a blank row (between paragraphs, inside a code block) must stay
    /// selectable to copy as the empty line it is.
    fn padMargins(self: *Ui, b: *glyphwire.Client.Batch, l: *const Layout) !void {
        const left = try self.alloc.alloc(usize, l.rows);
        defer self.alloc.free(left);
        @memset(left, std.math.maxInt(usize));
        for (l.ops) |op| switch (op) {
            .text => |t| if (t.selectable and t.row < l.rows) {
                left[t.row] = @min(left[t.row], t.col);
            },
            .table => |t| {
                var rows: usize = 4; // top border, header, separator, bottom border
                for (t.rows) |r| rows += layout_mod.tableRowHeight(t.columns, r);
                for (t.row..@min(t.row + rows, l.rows)) |r| left[r] = @min(left[r], t.col);
            },
            else => {},
        };
        var most: usize = 0;
        for (left) |c| {
            if (c != std.math.maxInt(usize)) most = @max(most, c);
        }
        if (most == 0) return;
        const blank = try self.alloc.alloc(u8, most);
        defer self.alloc.free(blank);
        @memset(blank, ' ');
        for (left, 0..) |c, row| {
            if (c == 0 or c == std.math.maxInt(usize)) continue;
            try b.writeText(blank[0..c], .{ .layer = self.page_layer, .row = row, .col = 0, .transparent_bg = true, .selectable = false });
        }
    }

    fn drawTable(self: *Ui, op_i: usize, t: layout_mod.TableOp) !void {
        const c = self.client;
        const cols = try self.alloc.alloc(glyphwire.Client.TableColumnInput, t.columns.len);
        defer self.alloc.free(cols);
        for (t.columns, cols) |src, *dst| dst.* = .{ .name = src.name, .width = src.width, .h_align = src.h_align, .overflow = src.overflow };

        const header_bgs = try self.alloc.alloc(?Color, t.columns.len);
        defer self.alloc.free(header_bgs);
        const handle = try c.createTable(self.page_layer, t.row, t.col, cols, try self.tableStyle(op_i, header_bgs));
        try self.tables.append(self.alloc, handle);
        try self.setTableRows(handle, op_i, t);
    }

    /// Table op `op_i`'s style, with each header cell a search hit is in
    /// lit (the host draws headers from plain names, so the whole cell
    /// rather than the letters). `header_bgs` holds one entry per column
    /// and backs the result.
    fn tableStyle(self: *Ui, op_i: usize, header_bgs: []?Color) !glyphwire.Client.TableStyleInput {
        var ranges: std.ArrayList(search.Range) = .empty;
        defer ranges.deinit(self.alloc);
        var any = false;
        for (header_bgs, 0..) |*bg, ci| {
            bg.* = null;
            const pi = self.lines.partOf(.{ .op = op_i, .kind = .header, .c = ci }) orelse continue;
            ranges.clearRetainingCapacity();
            const cur = try self.partRanges(pi, &ranges);
            if (ranges.items.len == 0) continue;
            bg.* = if (cur.hi > cur.lo) bg_match_current else bg_match;
            any = true;
        }
        return .{
            .alt_row_bg = bg_table_alt,
            .header_fg = role(.table_header),
            .header_bg = role(.table_header_bg),
            .column_header_bg = if (any) header_bgs else &.{},
        };
    }

    /// Sends a table's body, each cell cut at its search hits the way
    /// `writeTextOp` cuts a line. Sent again when a cell's hits change:
    /// `table_set_rows` replaces every row.
    fn setTableRows(self: *Ui, handle: glyphwire.TableHandle, op_i: usize, t: layout_mod.TableOp) !void {
        // Rows, cells and spans all live until the one send.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var pieces: std.ArrayList(Piece) = .empty;
        defer pieces.deinit(self.alloc);
        const rows = try a.alloc([]glyphwire.Client.TableCellInput, t.rows.len);
        for (t.rows, rows, 0..) |src, *dst, ri| {
            dst.* = try a.alloc(glyphwire.Client.TableCellInput, src.len);
            for (src, dst.*, 0..) |cell, *out, ci| {
                // Each run styled as `render` styles it in a paragraph:
                // its colour, inline code's background, a link's own
                // metadata, `~~struck~~`'s line.
                pieces.clearRetainingCapacity();
                try self.linePieces(self.lines.partOf(.{ .op = op_i, .kind = .cell, .r = ri, .c = ci }), cell.spans, &pieces);
                const spans = try a.alloc(glyphwire.Client.TableSpanInput, pieces.items.len);
                for (pieces.items, spans) |p, *o| {
                    const s = cell.spans[p.span];
                    o.* = .{
                        .text = s.text[p.start..p.end],
                        .fg = spanColor(s),
                        // Neither lit nor code: the row's own (a stripe).
                        .bg = if (p.lit) hitBg(p) else if (s.style.code) bg_inline_code else null,
                        .metadata_id = if (s.link) |li| self.metas.items[li] else null,
                        .strikethrough = if (s.style.strike) true else null,
                    };
                }
                out.* = .{ .spans = spans, .fg = fg_body };
            }
        }
        try self.client.tableSetRows(handle, rows);
    }

    fn renderStatus(self: *Ui) !void {
        self.status_dirty = false;
        const cols = self.win.cols;
        var left_buf: [512]u8 = undefined;
        var right_buf: [64]u8 = undefined;

        const name = if (self.page) |*p| p.displayName() else "gwmd";
        const left: []const u8 = if (self.message.text()) |m|
            std.fmt.bufPrint(&left_buf, " {s}", .{m}) catch " …"
        else if (self.shownLink()) |li|
            std.fmt.bufPrint(&left_buf, " {s}  →  {s}", .{ name, self.lay.?.links[li].href }) catch " …"
        else
            std.fmt.bufPrint(&left_buf, " {s}", .{name}) catch " …";

        const right: []const u8 = blk: {
            const l = self.lay orelse break :blk "";
            const view = self.viewRows();
            if (l.rows <= view) break :blk "All ";
            const max = l.rows - view;
            if (self.scroll == 0) break :blk "Top ";
            if (self.scroll >= max) break :blk "Bot ";
            break :blk std.fmt.bufPrint(&right_buf, "{d}% ", .{self.scroll * 100 / max}) catch "";
        };

        const right_w = glyphwire.stringWidth(right);
        const left_max = cols -| right_w;
        // Only the bare file name: a message or a link reads from its start.
        var fit_buf: [512]u8 = undefined;
        const shown = if (self.message.text() == null and self.shownLink() == null) names.fit(&fit_buf, left, left_max) else left;
        var b = self.client.batch();
        defer b.deinit();
        try b.writeText(shown, .{
            .layer = self.status_layer,
            .row = 0,
            .col = 0,
            .fg = if (self.message.text() != null) fg_code else fg_status,
            .bg = bg_status,
            .max_cols = left_max,
            .pad = true,
        });
        try b.writeText(right, .{ .layer = self.status_layer, .row = 0, .col = left_max, .fg = fg_muted, .bg = bg_status });
        var sent = try b.send();
        sent.deinit();
    }

    /// The link the statusline describes: the one under the pointer, or
    /// else the Tab-highlighted one.
    fn shownLink(self: *const Ui) ?usize {
        if (self.hover) |h| return h;
        if (self.focus) |f| return self.tab_order[f];
        return null;
    }

    // ── Scrolling ───────────────────────────────────────────────────────

    fn maxScroll(self: *const Ui) usize {
        const l = self.lay orelse return 0;
        return l.rows -| self.viewRows();
    }

    fn scrollTo(self: *Ui, row: usize) void {
        self.scroll = @min(row, self.maxScroll());
        self.client.setLayerScrollOffset(self.page_layer, self.scroll, 0) catch {};
        self.status_dirty = true;
    }

    fn scrollBy(self: *Ui, delta: i64) void {
        const target: usize = if (delta < 0) self.scroll -| @as(usize, @intCast(-delta)) else self.scroll + @as(usize, @intCast(delta));
        self.scrollTo(target);
    }

    /// One screenful, less a row of overlap so the last line read stays
    /// in view.
    fn pageStep(self: *const Ui) i64 {
        return @intCast(@max(self.viewRows() -| 1, 1));
    }

    // ── Input ───────────────────────────────────────────────────────────

    fn handleKey(self: *Ui, k: glyphwire.KeyEvent) !void {
        self.swallow_text = false;
        // The question has the keyboard until it's answered. Shift on its
        // own is not an answer.
        if (self.pending_open != null) {
            if (k.key.isModifier()) return;
            return self.answerOpen(k);
        }
        self.clearMessage();
        if (self.picker.popup.isOpen()) return theming.key(self, k);
        // The bar has the keyboard: its own keys, then its field. Nothing
        // falls through to the page, or typing `q` would quit.
        if (self.find != null) return self.findKey(k);
        const action = self.keymap.lookup(k.key, k.mods) orelse return;
        return self.perform(action);
    }

    /// A typed character: into the find field while the bar is up, else
    /// a typed-character binding (`/`).
    fn handleText(self: *Ui, text: []const u8) !void {
        if (self.swallow_text) {
            self.swallow_text = false;
            return;
        }
        if (self.picker.popup.isOpen()) return theming.text(self, text);
        if (self.find != null) {
            // Control characters arrive as keys; only printable text types.
            if (text.len == 0 or text[0] < 0x20 or text[0] == 0x7f) return;
            if (self.query_fresh) self.query.clear();
            self.query_fresh = false;
            _ = try self.query.insert(self.alloc, text);
            return self.queryChanged();
        }
        self.clearMessage();
        const action = self.keymap.lookupText(text) orelse return;
        return self.perform(action);
    }

    fn perform(self: *Ui, action: actions.Action) !void {
        switch (action) {
            .quit => self.quit = true,
            // Escape drops a Tab highlight, then the search's, before it
            // quits.
            .back => if (self.focus != null) self.setFocus(null) else if (self.results.hits.items.len > 0) {
                try self.clearSearch();
            } else {
                self.quit = true;
            },
            .find => try self.openFind(),
            .findNext => try self.stepHit(1),
            .findPrev => try self.stepHit(-1),
            .historyBack => try self.goBack(),
            .historyForward => try self.goForward(),
            .scrollUp => self.scrollBy(-1),
            .scrollDown => self.scrollBy(1),
            .pageUp => self.scrollBy(-self.pageStep()),
            .pageDown => self.scrollBy(self.pageStep()),
            .top => self.scrollTo(0),
            .bottom => self.scrollTo(self.maxScroll()),
            .nextLink => try self.stepFocus(1),
            .prevLink => try self.stepFocus(-1),
            .followLink => if (self.focus) |f| try self.follow(self.tab_order[f]),
            .reload => try self.reload(),
            .selectTheme => try theming.open(self),
        }
    }

    /// Moves the Tab highlight `delta` links along reading order. The
    /// first Tab starts from whatever is on screen rather than the top of
    /// the document, so it lands somewhere visible.
    fn stepFocus(self: *Ui, delta: i64) !void {
        const n = self.tab_order.len;
        if (n == 0) {
            self.setMessage("no links on this page", .{});
            return;
        }
        const next: usize = if (self.focus) |f|
            @intCast(@mod(@as(i64, @intCast(f)) + delta, @as(i64, @intCast(n))))
        else blk: {
            const l = &self.lay.?;
            if (delta > 0) {
                for (self.tab_order, 0..) |li, i| {
                    if (l.link_pos[li].?.row >= self.scroll) break :blk i;
                }
                break :blk 0;
            }
            const bottom = self.scroll + self.viewRows();
            var i = n;
            while (i > 0) {
                i -= 1;
                if (l.link_pos[self.tab_order[i]].?.row < bottom) break :blk i;
            }
            break :blk n - 1;
        };
        self.setFocus(next);
    }

    fn setFocus(self: *Ui, at: ?usize) void {
        self.focus = at;
        self.status_dirty = true;
        if (at) |f| {
            const li = self.tab_order[f];
            var h = self.client.setHighlight(self.page_layer, &.{self.metas.items[li]}) catch null;
            if (h) |*snap| snap.deinit();
            // Bring it on screen, with a little context above.
            const row = self.lay.?.link_pos[li].?.row;
            const view = self.viewRows();
            if (row < self.scroll or row >= self.scroll + view) self.scrollTo(row -| view / 3);
        } else {
            var h = self.client.clearHighlight(self.page_layer) catch null;
            if (h) |*snap| snap.deinit();
        }
    }

    /// The page-layer cell under window cell `cell`, or null when it's
    /// over the statusline.
    fn pageCell(self: *const Ui, cell: glyphwire.CellPos) ?glyphwire.CellPos {
        if (cell.row >= self.viewRows()) return null;
        return .{ .row = cell.row + self.scroll, .col = cell.col };
    }

    fn linkAt(self: *Ui, cell: glyphwire.CellPos) ?usize {
        const pc = self.pageCell(cell) orelse return null;
        const hit = self.client.getMetadata(self.page_layer, pc.row, pc.col, 0) catch return null;
        if (hit.json) |j| self.alloc.free(j);
        const id = hit.id orelse return null;
        for (self.metas.items, 0..) |m, i| {
            if (m == id) return i;
        }
        return null;
    }

    fn handleMouseMove(self: *Ui, ev: glyphwire.MouseMoveEvent) void {
        const li = self.linkAt(ev.cell);
        if (li != self.hover) {
            self.hover = li;
            self.status_dirty = true;
        }
    }

    fn handleMouseButton(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
        if (!ev.pressed or ev.button != .left) return;
        // The picker takes every click while it is up; one outside it
        // closes it.
        if (self.picker.popup.isOpen()) return theming.click(self, ev.cell);
        if (try self.findBarClick(ev.cell)) return;
        if (ev.cell.row >= self.viewRows()) {
            if (ev.clicks == 2 and self.onStatusName(ev.cell.col)) try self.copyPath();
            return;
        }
        const li = self.linkAt(ev.cell) orelse return;
        try self.follow(li);
    }

    /// Whether statusline column `col` is on the page's filename: it sits
    /// one column in (see `renderStatus`), and isn't shown at all while a
    /// message has the line.
    fn onStatusName(self: *const Ui, col: usize) bool {
        if (self.message.text() != null) return false;
        const p = &(self.page orelse return false);
        const w = glyphwire.stringWidth(p.displayName());
        return col >= 1 and col < 1 + w;
    }

    /// Puts the page's absolute path on the clipboard.
    fn copyPath(self: *Ui) !void {
        const p = &(self.page orelse return);
        try self.client.setClipboard(p.path);
        self.setMessage("copied {s}", .{p.path});
    }

    // ── Following links ─────────────────────────────────────────────────

    fn follow(self: *Ui, li: usize) !void {
        const l = &(self.lay orelse return);
        const href = l.links[li].href;
        const target = try nav.classify(self.alloc, href);
        switch (target) {
            .anchor => |slug| {
                const row = self.anchorRow(slug) orelse {
                    self.setMessage("no heading #{s} on this page", .{slug});
                    return;
                };
                try self.pushVisit(&self.back);
                self.clearVisits(&self.forward);
                self.setFocus(null);
                self.scrollTo(row);
            },
            .external => |url| try self.openLink(url, false),
            .local => |loc| {
                defer self.alloc.free(loc.path);
                const p = &(self.page orelse return);
                const abs = try nav.resolve(self.alloc, p.dir(), loc.path);
                defer self.alloc.free(abs);
                if (!nav.isMarkdownPath(abs) and !self.isDirectory(abs)) return self.openLink(abs, true);
                // Copied: `open` replaces the page, and with it the layout
                // `loc.fragment` points into.
                const fragment = try self.alloc.dupe(u8, loc.fragment);
                defer self.alloc.free(fragment);
                try self.pushVisit(&self.back);
                self.clearVisits(&self.forward);
                try self.open(abs, fragment);
            },
        }
    }

    fn isDirectory(self: *Ui, path: []const u8) bool {
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| return err == error.IsDir;
        return stat.kind == .directory;
    }

    /// Hands a link's target to the desktop's opener under the shared
    /// policy (`applib/openexternal.zig`): web and mail links open, a
    /// target that looks like an option never does, and anything else --
    /// another scheme, or (`local`) a linked file that is a launcher or
    /// an executable -- asks first, waiting in `pending_open`. The page
    /// is someone else's writing; following it shouldn't start a program
    /// the reader didn't see coming.
    ///
    /// In a remote session none of it opens; said before the question
    /// rather than after a yes, and with the target, so a web address can
    /// still be read off the bar.
    fn openLink(self: *Ui, target: []const u8, local: bool) !void {
        if (openexternal.remoteSession(self.environ)) {
            self.setMessage("{s}: {s}", .{ openexternal.remote_refusal, target });
            return;
        }
        var verdict = openexternal.classify(target);
        if (verdict == .open and local and openexternal.localNeedsAsk(self.io, target)) verdict = .ask;
        switch (verdict) {
            .refuse => self.setMessage("not opening {s}", .{target}),
            .open => self.spawnOpener(target),
            .ask => {
                const owned = try self.alloc.dupe(u8, target);
                if (self.pending_open) |old| self.alloc.free(old);
                self.pending_open = owned;
                self.setMessage("Open {s} with xdg-open? (y/n)", .{target});
            },
        }
    }

    /// The answer to `pending_open`'s question: `y` opens it, any other
    /// key (Escape, `n`, a stray chord) lets it go.
    fn answerOpen(self: *Ui, k: glyphwire.KeyEvent) !void {
        const target = self.pending_open.?;
        self.pending_open = null;
        defer self.alloc.free(target);
        self.swallow_text = !k.ctrl() and !k.alt();
        self.clearMessage();
        const yes = !k.ctrl() and !k.alt() and k.key.letter() == 'y';
        if (yes) self.spawnOpener(target) else self.setMessage("not opened", .{});
    }

    fn spawnOpener(self: *Ui, target: []const u8) void {
        openexternal.spawn(self.io, self.environ, target) catch |err| {
            self.setMessage("couldn't run xdg-open ({t})", .{err});
            return;
        };
        self.setMessage("opening {s}", .{target});
    }

    fn pushVisit(self: *Ui, list: *std.ArrayList(Visit)) !void {
        const p = &(self.page orelse return);
        try list.append(self.alloc, .{ .path = try self.alloc.dupe(u8, p.path), .scroll = self.scroll });
    }

    fn clearVisits(self: *Ui, list: *std.ArrayList(Visit)) void {
        for (list.items) |v| self.alloc.free(v.path);
        list.clearRetainingCapacity();
    }

    fn goBack(self: *Ui) !void {
        const v = self.back.pop() orelse {
            self.setMessage("nothing to go back to", .{});
            return;
        };
        defer self.alloc.free(v.path);
        try self.pushVisit(&self.forward);
        try self.revisit(v);
    }

    fn goForward(self: *Ui) !void {
        const v = self.forward.pop() orelse return;
        defer self.alloc.free(v.path);
        try self.pushVisit(&self.back);
        try self.revisit(v);
    }

    /// Returns to a remembered visit: the same file only scrolls (an
    /// in-page `#anchor` jump), another file is reopened.
    fn revisit(self: *Ui, v: Visit) !void {
        const same = if (self.page) |*p| std.mem.eql(u8, p.path, v.path) else false;
        if (!same) try self.open(v.path, "");
        self.setFocus(null);
        self.scrollTo(v.scroll);
    }

    // ── Search ──────────────────────────────────────────────────────────

    fn buildLines(self: *Ui) !void {
        self.line_hits.clearRetainingCapacity();
        self.drawn_lit.clearRetainingCapacity();
        self.hit_rows.clearRetainingCapacity();
        self.lines.clear(self.alloc);
        const l = &(self.lay orelse return);
        try self.lines.build(self.alloc, l);
    }

    /// Re-runs the search over the current lines and indexes the hits
    /// by line. Leaves `current` to the caller, clamped into range.
    fn runSearch(self: *Ui) !void {
        try self.results.run(self.alloc, self.lines.texts.items, self.query.text(), self.search_opts);
        try self.lines.hitRows(self.alloc, &self.results, &self.hit_rows);
        try self.line_hits.resize(self.alloc, self.lines.lines.items.len);
        @memset(self.line_hits.items, .{ .lo = 0, .hi = 0 });
        for (self.results.hits.items, 0..) |h, i| {
            const e = &self.line_hits.items[h.line];
            if (e.hi == e.lo) e.lo = i;
            e.hi = i + 1;
        }
        if (self.current) |c| {
            if (c >= self.results.hits.items.len) self.current = null;
        }
    }

    /// Part `pi`'s pieces of its line's hits, in the part's own offsets,
    /// appended to `out`; `lo..hi` of them are the current hit's. Notes
    /// the line as drawn lit when it has any hit, so it is put back later.
    fn partRanges(self: *Ui, pi: usize, out: *std.ArrayList(search.Range)) !struct { lo: usize, hi: usize } {
        const p = self.lines.parts.items[pi];
        if (p.line >= self.line_hits.items.len) return .{ .lo = 0, .hi = 0 };
        const lh = self.line_hits.items[p.line];
        if (lh.lo == lh.hi) return .{ .lo = 0, .hi = 0 };
        var lo: usize = 0;
        var hi: usize = 0;
        for (self.results.hits.items[lh.lo..lh.hi], lh.lo..) |h, i| {
            const n = try search.clipRanges(self.alloc, self.results.rangesOf(h), p.start, p.len, out);
            if (self.current) |c| {
                if (c == i) {
                    lo = out.items.len - n;
                    hi = out.items.len;
                }
            }
        }
        try self.drawn_lit.put(self.alloc, p.line, {});
        return .{ .lo = lo, .hi = hi };
    }

    /// Cuts `spans` (part `part`'s, or a line nobody searches) at the
    /// hits that fall in it.
    fn linePieces(self: *Ui, part: ?usize, spans: []const layout_mod.Span, out: *std.ArrayList(Piece)) !void {
        const texts = try self.alloc.alloc([]const u8, spans.len);
        defer self.alloc.free(texts);
        for (spans, texts) |s, *t| t.* = s.text;

        var ranges: std.ArrayList(search.Range) = .empty;
        defer ranges.deinit(self.alloc);
        const pi = part orelse return search.splitSpans(self.alloc, texts, &.{}, 0, 0, out);
        const cur = try self.partRanges(pi, &ranges);
        try search.splitSpans(self.alloc, texts, ranges.items, cur.lo, cur.hi, out);
    }

    fn hitBg(p: Piece) Color {
        return if (p.current) bg_match_current else bg_match;
    }

    /// Redraws every line whose highlight may have changed: the ones lit
    /// now and the ones lit before. A table with such a cell is sent
    /// again whole.
    fn redrawHits(self: *Ui) !void {
        const l = &(self.lay orelse return);
        var todo: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
        defer todo.deinit(self.alloc);
        var it = self.drawn_lit.keyIterator();
        while (it.next()) |k| try todo.put(self.alloc, k.*, {});
        for (self.results.hits.items) |h| try todo.put(self.alloc, h.line, {});
        self.drawn_lit.clearRetainingCapacity();
        if (todo.count() == 0) return;

        var tables_todo: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
        defer tables_todo.deinit(self.alloc);
        var spans: std.ArrayList(glyphwire.Client.Span) = .empty;
        defer spans.deinit(self.alloc);
        var b = self.client.batch();
        defer b.deinit();
        for (todo.keys()) |li| {
            // A paragraph is several text ops; an image's alt text has
            // nothing drawn to change.
            const first = self.lines.lines.items[li].first;
            for (self.lines.partsOf(li), first..) |part, pi| switch (l.ops[part.key.op]) {
                .text => |t| try self.writeTextOp(&b, &spans, l, t, pi),
                .table => try tables_todo.put(self.alloc, part.key.op, {}),
                else => {},
            };
        }
        var sent = try b.send();
        sent.deinit();

        // `self.tables` holds the tables in op order.
        var ti: usize = 0;
        for (l.ops, 0..) |op, op_i| switch (op) {
            .table => |t| {
                if (tables_todo.contains(op_i)) {
                    const handle = self.tables.items[ti];
                    const header_bgs = try self.alloc.alloc(?Color, t.columns.len);
                    defer self.alloc.free(header_bgs);
                    try self.client.tableSetStyle(handle, try self.tableStyle(op_i, header_bgs));
                    try self.setTableRows(handle, op_i, t);
                }
                ti += 1;
            },
            else => {},
        };
    }

    /// Brings the current hit into view, with a little context above,
    /// below the bar if it's up.
    fn revealCurrent(self: *Ui) void {
        const c = self.current orelse return;
        const row = self.lines.partOfHit(&self.results, self.results.hits.items[c]).row;
        const view = self.viewRows();
        const top = self.scroll + @as(usize, if (self.find != null) 1 else 0);
        if (row < top or row >= self.scroll + view) self.scrollTo(row -| view / 3);
    }

    /// The alt text of the image the current hit is in, when it is in a
    /// displayed picture's (none of which is drawn, so the status line
    /// says what was found).
    fn currentImageAlt(self: *const Ui) ?[]const u8 {
        const c = self.current orelse return null;
        const l = &(self.lay orelse return null);
        const p = self.lines.partOfHit(&self.results, self.results.hits.items[c]);
        return switch (l.ops[p.key.op]) {
            .image => |im| im.alt,
            else => null,
        };
    }

    /// `/` or Ctrl+F: the bar, holding the last search selected, so
    /// typing starts a new one and Enter goes on with the old.
    fn openFind(self: *Ui) !void {
        if (self.lay == null) return;
        self.setFocus(null);
        self.find_anchor = self.scroll;
        self.query_fresh = !self.query.isEmpty();
        _ = self.query.end();
        self.find = .{ .col = 0, .layout = undefined };
        try self.drawFindBar();
        if (self.find == null) {
            self.setMessage("window too narrow for the find bar", .{});
        }
    }

    fn closeFind(self: *Ui) !void {
        self.find = null;
        self.query_fresh = false;
        try self.client.setLayerVisible(self.find_layer, false);
    }

    /// Escape with the bar closed: the hits go dark, the query stays for
    /// the next `/`.
    fn clearSearch(self: *Ui) !void {
        self.results.clear();
        self.current = null;
        @memset(self.line_hits.items, .{ .lo = 0, .hi = 0 });
        try self.redrawHits();
    }

    /// The query or a toggle changed: search again from where the bar
    /// opened and land on the first hit from there.
    fn queryChanged(self: *Ui) !void {
        try self.runSearch();
        self.current = search.firstFrom(self.hit_rows.items, self.find_anchor);
        try self.redrawHits();
        if (self.current == null) self.scrollTo(self.find_anchor) else self.revealCurrent();
        if (self.currentImageAlt()) |alt| self.setMessage("image: {s}", .{alt});
        try self.drawFindBar();
    }

    /// Next / previous hit. With the bar closed after an Escape dropped
    /// the hits, `n` searches for the last query again from the screen.
    fn stepHit(self: *Ui, delta: i64) !void {
        if (self.query.isEmpty()) {
            self.setMessage("nothing to find yet: / to search", .{});
            return;
        }
        if (self.results.hits.items.len == 0 and self.find == null) try self.runSearch();
        const n = self.results.hits.items.len;
        if (n == 0) {
            self.setMessage("no matches for {s}", .{self.query.text()});
            try self.drawFindBar();
            return;
        }
        self.current = if (self.current) |c| search.step(c, n, delta) else blk: {
            const first = search.firstFrom(self.hit_rows.items, self.scroll).?;
            break :blk if (delta < 0) search.step(first, n, -1) else first;
        };
        try self.redrawHits();
        self.revealCurrent();
        const alt = self.currentImageAlt();
        if (self.find == null) {
            if (alt) |a| {
                self.setMessage("{s}  {d} of {d}  image: {s}", .{ self.query.text(), self.current.? + 1, n, a });
            } else self.setMessage("{s}  {d} of {d}", .{ self.query.text(), self.current.? + 1, n });
        } else if (alt) |a| self.setMessage("image: {s}", .{a});
        try self.drawFindBar();
    }

    fn findKey(self: *Ui, k: glyphwire.KeyEvent) !void {
        if (self.find_keymap.lookup(k.key, k.mods)) |a| return self.performFind(a);
        const was_fresh = self.query_fresh;
        switch (self.query.handleKey(k.key, k.mods)) {
            .edited => {
                // Backspace on a selected old query takes all of it.
                if (was_fresh) self.query.clear();
                self.query_fresh = false;
                try self.queryChanged();
            },
            .moved => {
                self.query_fresh = false;
                try self.drawFindBar();
            },
            else => {},
        }
    }

    fn performFind(self: *Ui, a: actions.FindAction) !void {
        switch (a) {
            .findNext => try self.stepHit(1),
            .findPrev => try self.stepHit(-1),
            .close => try self.closeFind(),
            .toggleCase => {
                self.search_opts.case = self.search_opts.case.next();
                self.setMessage("case: {s}", .{switch (self.search_opts.case) {
                    .smart => "smart (sensitive once the query has a capital)",
                    .sensitive => "sensitive",
                    .insensitive => "insensitive",
                }});
                try self.queryChanged();
            },
            .toggleFuzzy => {
                self.search_opts.fuzzy = !self.search_opts.fuzzy;
                self.setMessage("fuzzy {s}", .{if (self.search_opts.fuzzy) "on" else "off"});
                try self.queryChanged();
            },
        }
    }

    /// Places and draws the bar over the page's top-right corner while
    /// it is up; closes it when the window got too narrow for it.
    fn drawFindBar(self: *Ui) !void {
        if (self.find == null) return;
        const l = findbar.layout(self.win.cols) orelse {
            try self.closeFind();
            return;
        };
        const col = self.win.cols - l.cols - 1;
        self.find = .{ .col = col, .layout = l };
        var b = self.client.batch();
        defer b.deinit();
        try b.setLayerSize(self.find_layer, l.cols, 1);
        try b.setLayerCellPosition(self.find_layer, 0, col);
        if (self.find_patch) |np| try b.updateNinePatch(np, .{ .rows = 1, .cols = l.cols });
        try findbar.render(&b, self.find_layer, l, .{
            .query = &self.query,
            .fresh = self.query_fresh,
            .sensitive = search.isSensitive(self.search_opts.case, self.query.text()),
            .fuzzy = self.search_opts.fuzzy,
            .index = if (self.current) |c| c + 1 else 0,
            .total = self.results.hits.items.len,
        });
        try b.setLayerVisible(self.find_layer, true);
        var sent = try b.send();
        sent.deinit();
    }

    /// A press on the bar: a toggle, an arrow, the close button, or the
    /// field. Returns whether `cell` was on the bar at all, so the click
    /// doesn't also land on the page under it.
    fn findBarClick(self: *Ui, cell: glyphwire.CellPos) !bool {
        const fp = self.find orelse return false;
        if (cell.row != 0 or cell.col < fp.col or cell.col >= fp.col + fp.layout.cols) return false;
        const zone = findbar.hit(fp.layout, cell.col - fp.col) orelse return true;
        switch (zone) {
            .field => {},
            .case => try self.performFind(.toggleCase),
            .fuzzy => try self.performFind(.toggleFuzzy),
            .prev => try self.performFind(.findPrev),
            .next => try self.performFind(.findNext),
            .close => try self.performFind(.close),
        }
        return true;
    }

    /// Remembers the theme's panel style and makes the bar's nine-patch
    /// from it; a host without that style leaves the bar flat.
    fn setPanelStyle(self: *Ui, style: []const u8) void {
        const n = @min(style.len, self.panel_style_buf.len);
        @memcpy(self.panel_style_buf[0..n], style[0..n]);
        self.panel_style_len = n;
        self.find_patch = self.client.createNinePatch(self.find_layer, 0, 0, 1, findbar.fixed_cols + findbar.max_field_cols, style) catch |err| blk: {
            std.log.warn("gwmd: no '{s}' nine-patch for the find bar ({t}); drawing it flat", .{ style, err });
            break :blk null;
        };
    }

    // ── Following the file on disk ──────────────────────────────────────

    /// Points the watch at the page's directory and remembers the version
    /// just read. Called on every `open`, so following a link moves the
    /// watch with it.
    fn watchPage(self: *Ui) void {
        const p = &(self.page orelse return);
        self.disk = self.diskStamp(p.path);
        self.disk_due = null;
        self.polled = self.watch_mode != .off;
        const w = self.watcher orelse return;
        w.begin();
        // A directory inotify can't watch, or one on a network mount
        // under `auto`, is polled.
        self.polled = (w.follow(p.dir(), self.watch_mode) catch .poll) == .poll;
        w.sweep() catch {};
        // Whatever woke the watch before this read is already on screen.
        _ = w.takeChanged();
    }

    fn diskStamp(self: *Ui, path: []const u8) ?filewatch.Stamp {
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return .{ .size = st.size, .mtime_ns = st.mtime.nanoseconds };
    }

    /// Arms the look at the file: `settle_ms` after the watcher saw
    /// something, or every `poll_ms` while the page is polled. One
    /// already armed is left alone; `off` arms nothing.
    fn armDiskCheck(self: *Ui) void {
        if (self.disk_due != null or self.page == null) return;
        if (self.watch_mode == .off) return;
        const ms: i64 = if (self.polled) filewatch.poll_ms else blk: {
            const w = self.watcher orelse return;
            if (!w.takeChanged()) return;
            break :blk filewatch.settle_ms;
        };
        self.disk_due = std.Io.Clock.Timestamp.fromNow(self.io, .{ .raw = .fromMilliseconds(ms), .clock = .awake });
    }

    fn diskCheckDue(self: *Ui) bool {
        const due = self.disk_due orelse return false;
        return due.raw.durationTo(std.Io.Clock.awake.now(self.io)).toNanoseconds() >= 0;
    }

    /// Stats the page's file and follows it: re-reads a changed one,
    /// reports a deleted one once.
    fn checkDisk(self: *Ui) !void {
        self.disk_due = null;
        const p = &(self.page orelse return);
        const current = self.diskStamp(p.path);
        switch (filewatch.decide(self.disk, current)) {
            .none => {},
            .gone => {
                self.disk = null;
                self.setMessage("{s}: deleted on disk", .{p.displayName()});
            },
            .reload => {
                // Taken first, so a read that fails (the file caught
                // mid-write) isn't retried until it changes again.
                self.disk = current;
                self.clearMessage();
                try self.reload();
            },
        }
    }

    /// Re-reads the file from disk, keeping the scroll position.
    fn reload(self: *Ui) !void {
        const p = &(self.page orelse return);
        const path = try self.alloc.dupe(u8, p.path);
        defer self.alloc.free(path);
        const keep = self.scroll;
        try self.open(path, "");
        self.scrollTo(keep);
    }

    pub fn setMessage(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        self.message.set(fmt, args);
        self.status_dirty = true;
    }

    fn clearMessage(self: *Ui) void {
        if (self.message.clear()) self.status_dirty = true;
    }
};
