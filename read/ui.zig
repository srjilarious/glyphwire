// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's glyphwire client: a full-screen reader for one book.
//!
//! **Layout.** Three free-floating layers in a dedicated context, placed
//! by `set_property(cell_position)` rather than by a split tree. zoe uses
//! splits because its panes tile; this doesn't, because a fitted page has
//! to be *centred* in whatever space is left over, and a split tree only
//! knows how to fill.
//!
//!   - `page_layer` -- exactly as big as the scaled page (zoom.zig), which
//!     is bigger than the window whenever you're zoomed in. The window is
//!     its viewport, and panning is `set_property(scroll_offset)`. That's
//!     also what makes the host route the wheel and draw the scrollbars
//!     for free: `scrollablePaneAt` matches any layer with slack.
//!   - `status_layer` -- one row across the bottom.
//!   - `help_layer` -- the `?` overlay, hidden until asked for.
//!
//! **Page turning is direction-aware.** Manga reads right-to-left, so by
//! default Left is *forward*. `Direction` (config.zig) flips that, `d`
//! toggles it at runtime, and the choice is remembered per book.
//!
//! **The OCR overlay.** A book that came with a mokuro sidecar
//! (archive.zig finds it, mokuro.zig parses it) gets a fourth layer: a
//! floating dialog showing one speech bubble's text, opened by clicking
//! the bubble on the page or walked with `Tab`. Two things make it worth
//! having next to the page rather than instead of it -- the text is
//! *selectable* (the host's copy shortcut finds a selection on any
//! layer), and it gets out of the way on demand, because mokuro drops
//! furigana often enough that checking the artwork is part of reading:
//! hold `z` to fade the dialog to `ocr_peek`, or `\` to hide it outright.
//! A vertical bubble can be set the way the page sets it, in columns read
//! right to left (`v`, `renderVerticalDialog`); the dialog layer's
//! `selection_flow` then makes a drag select down the columns.
//!
//! **Beside this file.** The event loop, paging, the page and dialog
//! drawing, and input routing live here; the panels and flows with state
//! of their own have files of their own: `dictpanel.zig` (dictionary
//! loading, lookups and the side panel), `aipanel.zig` (the AI
//! translation, quiz and chat), `cardedit.zig` (making an Anki card: crop,
//! preview, editor, send) and `bookmarkview.zig` (`b` / `B`).
//!
//! **The arrow keys do two jobs.** When the page overflows an axis they
//! pan it; when it doesn't there's nothing to pan, so the horizontal pair
//! turns the page instead. That's the rule every comic reader uses and it
//! is never ambiguous, because "does this axis overflow" is exactly what
//! `Layout.max_pan_*` reports. `hjkl` always pans and `space` /
//! `backspace` always turn, for anyone who wants the unambiguous form.

const std = @import("std");
const glyphwire = @import("glyphwire");
const fullscreen = @import("applib").fullscreen;

const archive_mod = @import("gw_yomi").archive;
const cache_mod = @import("cache.zig");
const config_mod = @import("config.zig");
const actions = @import("actions.zig");
const mokuro = @import("mokuro.zig");
const place = @import("place.zig");
const dict_mod = @import("gw_yomi").dict;
const ai = @import("ai.zig");
const ai_cache = @import("gw_yomi").ai_cache;
const anki = @import("anki.zig");
const crop = @import("gw_yomi").crop;
const state_mod = @import("state.zig");
const study_mod = @import("study.zig");
const learn = @import("gw_yomi").learn;
const quiz_mod = @import("gw_yomi").quiz;
const chat_mod = @import("gw_yomi").chat;
const define_mod = @import("gw_yomi").define;
const dictzip = @import("dictzip.zig");
const bookmarks_mod = @import("bookmarks.zig");
const aipanel = @import("aipanel.zig");
const cardedit = @import("cardedit.zig");
const dictpanel = @import("dictpanel.zig");
const bookmarkview = @import("bookmarkview.zig");
const LineEdit = @import("applib").LineEdit;
const StatusMessage = @import("applib").StatusMessage;
const zoom = @import("glyphwire").zoom;

const Direction = config_mod.Direction;

/// Rows the statusline occupies at the bottom of the window. The page
/// gets everything above it.
const status_rows: usize = 1;

/// Colors. Deliberately few: a reader is a picture on a background, and
/// anything else competing for attention is noise. Theme roles and
/// palette slots, resolved by the host against this context's theme --
/// the window's, or `read.conf.lua`'s `theme`.
const role = glyphwire.Color.role;
const ansi = glyphwire.Color.ansi;
const bg_page = role(.bg_dark);
const bg_status = role(.status_bg);
const fg_status = role(.status_fg);
pub const fg_dim = role(.fg_dim);
pub const fg_warn = role(.diag_warning);
/// The OCR dialog: a solid panel so Japanese at cell size stays legible
/// over whatever artwork it lands on.
pub const bg_dialog = role(.dialog_bg);
pub const fg_dialog = role(.dialog_fg);
/// The panel's drawn border. Dimmer than its text so the frame reads as
/// chrome rather than competing with the Japanese inside it.
pub const fg_dialog_border = role(.popup_border);
/// Study mode's underlines: a word the learner model has never seen you
/// handle, and one you have needed help with. The text keeps its colour;
/// only the line under it says which.
const ul_unknown = role(.diag_warning);
const ul_learning = role(.diag_info);
/// A quiz answer, once picked: right and wrong.
pub const fg_right = role(.success);
pub const fg_wrong = role(.diag_error);
/// The lookup panel's term/reading line -- the same highlight as the
/// current OCR block's outline, so the two feel like one interaction.
pub const fg_lookup_term = role(.match);
/// A dictionary tag badge's text; `tagBg` gives its background.
const fg_tag = role(.fg_strong);

/// A tag badge's background by its category (`dict.Tag.category`): the
/// dim palette row, muted enough that light text reads on all of them.
/// Part of speech, the most common badge by far, gets blue.
pub fn tagBg(category: []const u8) glyphwire.Color {
    const Pair = struct { []const u8, glyphwire.Color };
    const table = [_]Pair{
        // Structured-content sense tags (Jitendex).
        .{ "part-of-speech-info", ansi(.dim, .blue) },
        .{ "misc-info", ansi(.dim, .yellow) },
        .{ "field-info", ansi(.dim, .green) },
        .{ "dialect-info", ansi(.dim, .magenta) },
        .{ "lang-source-wasei", ansi(.dim, .cyan) },
        // `tag_bank` categories on the headword.
        .{ "popular", ansi(.dim, .red) },
        .{ "frequent", ansi(.dim, .magenta) },
        .{ "archaism", ansi(.dim, .white) },
        .{ "expression", ansi(.dim, .yellow) },
    };
    for (table) |p| if (std.mem.eql(u8, p[0], category)) return p[1];
    return ansi(.normal, .black);
}

/// The region hints drawn over the page (`o`). Written with a transparent
/// background so the artwork still shows around the box glyphs.
const fg_hint = ansi(.bright, .cyan);
/// The block currently in the dialog, outlined whether hints are on or
/// not -- it is the answer to "which bubble am I reading".
pub const fg_hint_current = role(.match);
/// The Anki crop overlay: everything outside the box is shaded with a
/// translucent black, so the part that goes on the card is the part
/// still at full brightness.
pub const bg_crop_shade = glyphwire.Color{ .r = 0, .g = 0, .b = 0, .a = 150 };

/// Everything the mokuro overlay needs, present only for a book that
/// came with OCR (`archive.Archive.mokuro`) and `ocr` left on in the
/// config.
pub const Ocr = struct {
    volume: mokuro.Volume,
    /// The current page's OCR, re-resolved on every page turn. Null for a
    /// page the sidecar has no entry for -- a common enough case (a cover
    /// scanned in later, a bonus page) that it is not an error.
    page: ?*const mokuro.Page = null,
    /// `page.blocks` indices in reading order (mokuro.readingOrder), which
    /// is what `Tab` walks. Rebuilt per page and when the direction flips.
    order: std.ArrayList(usize) = .empty,
    /// Where in `order` the open dialog sits. Null means no dialog.
    at: ?usize = null,
    /// The `o` toggle: outline every region on the page.
    hints: bool = false,
    /// `\` -- the dialog is hidden outright until toggled back.
    hidden: bool = false,
    /// `z` is held: the dialog is faded to `conf.ocr_peek`. Separate from
    /// `hidden` so releasing the key restores the right state.
    peeking: bool = false,
    /// The dialog's on-screen rect in window cells, from the last render.
    /// A press inside it starts a text selection instead of a page pan.
    rect: struct { row: usize = 0, col: usize = 0, rows: usize = 0, cols: usize = 0 } = .{},
    /// Whether the last render put the dialog in a margin beside the
    /// page (`Ui.fitMargin`) rather than over it. A dialog there is
    /// narrow, so the lookup panel goes beside it, not under it.
    in_margin: bool = false,
    /// The text the last `renderDialog` drew: the joined-and-rewrapped
    /// source and the rows it wrapped to. `rows` are slices *into*
    /// `joined`. Kept so a stationary click on the panel (`dictpanel.wordLookupAt`)
    /// can turn its row/column back into source text without redoing the
    /// join/wrap `renderDialog` already did.
    ///
    /// When `vertical`, `rows` are the panel's *columns* instead
    /// (`mokuro.wrapVertical`), first (rightmost) first, and a position
    /// within one counts characters rather than display columns. Byte
    /// offsets into `joined` mean the same either way, which is what
    /// lets a lookup survive `v`. `text_left` is the cell column the
    /// leftmost column starts at (`Ui.renderVerticalDialog`).
    text: struct {
        joined: []u8 = &.{},
        rows: []const []const u8 = &.{},
        vertical: bool = false,
        text_left: usize = 2,
    } = .{},
    /// Cells per text row/column the last `renderDialog` drew at --
    /// `glyphwire.scaledPitch(Ui.ocr_scale)`. A panel point maps back to
    /// text by dividing by this (`Ui.dialogTextPos`).
    pitch: usize = 1,
    /// The clickable ` a:AI ` tag on the dialog's bottom border, in
    /// panel columns, when `ai_lookup` is on and the panel is wide enough
    /// to carry it.
    ai_tag: ?struct { col: usize, cols: usize } = null,

    /// The block the dialog is showing, or null.
    pub fn current(self: *const Ocr) ?*const mokuro.Block {
        const page = self.page orelse return null;
        const at = self.at orelse return null;
        if (at >= self.order.items.len) return null;
        return &page.blocks[self.order.items[at]];
    }

    fn freeText(self: *Ocr, alloc: std.mem.Allocator) void {
        if (self.text.joined.len > 0) alloc.free(self.text.joined);
        if (self.text.rows.len > 0) alloc.free(self.text.rows);
        self.text = .{};
    }

    pub fn deinit(self: *Ocr, alloc: std.mem.Allocator) void {
        self.freeText(alloc);
        self.order.deinit(alloc);
        self.volume.deinit();
    }
};

const Lookup = dictpanel.Lookup;
const AiPanel = aipanel.AiPanel;
const Chat = aipanel.Chat;

const Card = cardedit.Card;
const CardEdit = cardedit.CardEdit;

const MarkList = bookmarkview.MarkList;
pub const Ui = struct {
    alloc: std.mem.Allocator,
    client: *glyphwire.Client,
    listener: *glyphwire.InputListener,

    book: *archive_mod.Archive,
    conf: config_mod.ReadConfig,
    /// Every key, by mode: the defaults with `read.conf.lua`'s `keys`
    /// over them. See `actions.zig`.
    keymaps: actions.Keymaps,
    cache: cache_mod.Cache,

    context: glyphwire.ContextHandle,
    page_layer: glyphwire.LayerHandle,
    /// The OCR region marks: overlay rects (`create_rect`) on `page_layer`
    /// itself, in the scaled page's own pixels, so they pan with the
    /// artwork for free and land on the bubble's real edges rather than
    /// the cells around it. `renderHints` replaces the whole set.
    hint_rects: std.ArrayList(glyphwire.RectHandle) = .empty,
    /// The Anki crop box while it is up: four translucent shades around
    /// the box and its outline, rects on `page_layer` like the marks.
    /// Created on entering the crop step, moved by `update_rect` on every
    /// drag, destroyed on leaving it.
    crop_rects: ?[5]glyphwire.RectHandle = null,
    status_layer: glyphwire.LayerHandle,
    help_layer: glyphwire.LayerHandle,
    /// The mokuro text panel. Created for every session (a layer costs
    /// nothing while hidden) but only ever shown when `ocr` is set.
    dialog_layer: glyphwire.LayerHandle,
    /// The dictionary lookup panel. Same story as `dialog_layer`: created
    /// unconditionally, only ever shown when `conf.dictionary` loaded.
    dict_layer: glyphwire.LayerHandle,
    /// The "building dictionary index..." progress panel, shown only
    /// while `dict_build` is set -- i.e. only the first time a given
    /// dictionary directory is opened. Same "created unconditionally,
    /// costs nothing hidden" story as the other overlay layers.
    dict_build_layer: glyphwire.LayerHandle,

    /// Window size in cells, from `resize`, and the session's cell
    /// metrics. Both are re-read on every resize: a Ctrl+`+` font step
    /// changes the metrics *and* reflows the grid, so one notification
    /// covers both.
    win: struct { cols: usize, rows: usize },
    cell: zoom.Size,

    page: usize = 0,
    mode: zoom.Mode,
    direction: Direction,
    /// How the OCR dialog sets a bubble's text (`v`). On the `Ui` rather
    /// than `Ocr` so a book's remembered choice survives a session where
    /// OCR was off.
    ocr_layout: mokuro.Layout = .auto,
    /// The `.free` mode's factor. Seeded from whatever the last fit
    /// resolved to so the first `+` zooms in from what's on screen rather
    /// than jumping to 1:1 first.
    free_scale: f32 = 1.0,
    /// Pan offset in cells, i.e. the page layer's `scroll_offset`.
    pan: struct { row: usize = 0, col: usize = 0 } = .{},
    /// The layout the current frame drew, so key handlers can ask "does
    /// this axis overflow" without recomputing it.
    layout: zoom.Layout = .{ .scale = 1, .cols = 1, .rows = 1, .col = 0, .row = 0, .max_pan_col = 0, .max_pan_row = 0 },

    /// The current page image's real pixel dimensions, from `getImageInfo`
    /// via the cache. The OCR boxes are in whatever dimensions *mokuro*
    /// ran against, which is not always the same thing (a volume
    /// re-encoded after being OCR'd), so mapping a box onto the page goes
    /// through the ratio between the two -- see `ocrScale`.
    page_px: zoom.Size = .{ .w = 0, .h = 0 },

    /// Set by `goToPage` and consumed by `renderPage`: the pan can only
    /// be put at the new page's reading edge once its overflow is known,
    /// which is after its dimensions have been fetched.
    pan_to_reading_edge: bool = false,

    /// A left-button drag over the page: where it started, in cells, and
    /// the pan offset it started from. Null when no button is down.
    drag: ?struct { cell: glyphwire.CellPos, pan_row: usize, pan_col: usize, moved: bool } = null,

    /// A left-button drag *inside the OCR dialog*, which selects its text
    /// rather than panning the page. Held separately from `drag` because
    /// the two are decided at press time and never both live. `active` is
    /// wherever the drag currently is -- kept so mouse-up can hand the
    /// whole span to `lookupSelection` without the host round-tripping it
    /// back first.
    text_drag: ?struct { anchor: glyphwire.SelectionPoint, active: glyphwire.SelectionPoint, moved: bool } = null,

    /// The book's mokuro OCR, when it has any. See `Ocr`.
    ocr: ?Ocr = null,
    dialog_dirty: bool = false,
    hints_dirty: bool = false,

    /// The loaded dictionary, when `conf.dictionary` named one and it
    /// parsed. Null -- the common case for now -- leaves a click on the
    /// OCR dialog doing nothing but clearing its selection, same as
    /// before this feature existed.
    dict: ?dict_mod.Dict = null,
    /// The frequency list from `conf.frequency_dictionary`, when one is
    /// configured and indexed to something. A second `dict_mod.Dict` rather
    /// than a different type: a frequency list is a Yomitan dictionary
    /// directory like any other, just one whose banks are
    /// `term_meta_bank_*.json`, so it builds and opens through exactly the
    /// same path. Null leaves ranking as it was.
    freq: ?dict_mod.Dict = null,
    /// The last word looked up, shown in `dict_layer`. See `Lookup`.
    lookup: ?Lookup = null,
    /// The AI panel, shown in the same slot. See `AiPanel`. At most one
    /// of `lookup` / `ai` is set.
    ai: ?AiPanel = null,
    /// Either side panel's content changed: `renderSide` redraws
    /// whichever one is up.
    side_dirty: bool = false,
    /// The side panel's on-screen rect in window cells (its *viewport*,
    /// when it scrolls), from the last `renderSide`. A press inside it is
    /// swallowed rather than panning or closing anything.
    side_rect: struct { row: usize = 0, col: usize = 0, rows: usize = 0, cols: usize = 0 } = .{},
    /// How far the side panel is scrolled, and how far it can be. Reset
    /// to the top whenever its content changes; the wheel reports it back
    /// through `scroll_offset`, PgUp/PgDn move it (`scrollSide`).
    side_scroll: usize = 0,
    side_max_scroll: usize = 0,
    /// Set by anything that replaces the side panel's content, so the
    /// next `renderSide` starts it at the top rather than keeping the
    /// previous content's offset.
    side_reset_scroll: bool = false,
    /// The lookup panel's title size -- `conf.dictionary_title_scale` at
    /// startup, cycled 1x -> 1.5x -> 2x -> 3x -> 1x by `s` for the rest of
    /// the session (`dictpanel.cycleDictTitleScale`).
    dict_title_scale: glyphwire.TextScale = .x1,
    /// The OCR dialog's text size -- `conf.ocr_text_scale` at startup,
    /// cycled by `S` (`Ui.cycleOcrScale`).
    ocr_scale: glyphwire.TextScale = .x1,

    /// The first AI send of the session has been confirmed (or
    /// `ai_confirm_before_send` is off). Never persisted: every session
    /// starts by asking again.
    ai_confirmed: bool = false,
    /// The answer cache, opened on first use. `ai_cache_failed` stops a
    /// broken cache file from being retried (and logged) on every send.
    ai_cache: ?ai_cache.Cache = null,
    ai_cache_failed: bool = false,
    /// glyphwire's config directory, where the cache lives. Borrowed from
    /// main.zig, which outlives the UI.
    config_dir: ?[]const u8 = null,
    /// The API key, read from `conf.ai_api_key_env` by main.zig. Borrowed
    /// from the environment map.
    ai_api_key: ?[]const u8 = null,

    /// The learner log and model (study.zig), when `learn` is on. Every
    /// lookup, mark, quiz answer and card is recorded here whether study
    /// mode is on or not, so the history is there when it is wanted.
    study: ?study_mod.Study = null,
    /// Study mode (`L`): unfamiliar words in the dialog are underlined and
    /// `a` asks a multiple-choice question before it translates.
    studying: bool = false,

    /// The Anki card in progress, if any. See `Card`. While it is set it
    /// owns the keyboard (`handleCardKey`) and the left button.
    card: ?Card = null,
    crop_dirty: bool = false,

    /// `read.bookmarks.sqlite3`, opened on the first `b` or `B`.
    marks_store: ?bookmarks_mod.Store = null,
    /// The bookmark list (`B`) while it is up: a modal popup on
    /// `marks_layer` with its own keys (`actions.Scope.marks`).
    marks: ?MarkList = null,
    marks_layer: glyphwire.LayerHandle,
    marks_dirty: bool = false,
    /// A bookmark just jumped to: the byte in the reopened bubble its
    /// word's lookup starts at. Looked up once the dialog has rendered the
    /// bubble (`run`), since the lookup and its learner-log event read the
    /// dialog's text.
    mark_lookup: ?usize = null,

    /// Set for as long as `conf.dictionary` is being indexed for the
    /// first time (or, for a `.zip`, unpacked and indexed: `dictzip`) --
    /// `run` steps it a small unit per tick rather than blocking on the
    /// whole build up front, so the reader stays responsive and
    /// `dict_build_layer` can show progress. Null once the build finishes
    /// (or never started, because the dictionary was already indexed).
    dict_build: ?dictzip.Job = null,
    dict_build_dirty: bool = false,
    /// Whether `dict_build` is indexing the frequency list rather than the
    /// term dictionary. The two never build at once -- the frequency build
    /// only starts once the term build has finished -- so one slot and one
    /// progress panel serve both, and this says which is in it.
    dict_build_is_freq: bool = false,

    /// The `g` prefix (as in `gg`), the `:` goto-page prompt and the `/`
    /// dictionary search prompt. Only one can be pending at a time, which
    /// is why they share a field.
    pending: union(enum) { none, goto_prefix, goto_prompt: std.ArrayList(u8), search_prompt: std.ArrayList(u8) } = .none,

    help_visible: bool = false,
    quit: bool = false,
    page_dirty: bool = true,
    status_dirty: bool = true,
    /// A transient message shown in place of the page name -- a failed
    /// load, an out-of-range jump. Cleared on the next keystroke.
    message: StatusMessage = .{},

    pub fn init(
        alloc: std.mem.Allocator,
        client: *glyphwire.Client,
        listener: *glyphwire.InputListener,
        book: *archive_mod.Archive,
        conf: config_mod.ReadConfig,
        start: struct {
            page: usize,
            mode: zoom.Mode,
            direction: Direction,
            layout: mokuro.Layout = .auto,
            config_dir: ?[]const u8 = null,
            ai_api_key: ?[]const u8 = null,
            /// `read.conf.lua`'s own `theme`, or null to follow the
            /// window's (`themeconf.programTheme`).
            theme: ?glyphwire.theme.Theme = null,
        },
    ) !*Ui {
        const self = try alloc.create(Ui);
        errdefer alloc.destroy(self);

        // A dedicated context. The page layer draws its own bars when it
        // has something to scroll, and nothing here takes typed text, so
        // there's nowhere for a caret to point. The root's background is
        // the letterbox around a fitted page: painted by the host under
        // every cell, once, rather than a row of spaces per window row on
        // every resize.
        const opened = try fullscreen.open(client, listener, .{
            .title = "gw-read",
            .theme = start.theme,
            .root_background = bg_page,
        });
        errdefer opened.close(client);
        const context = opened.grant.context;
        const size = opened.size;
        const metrics = opened.metrics;

        // Provisional sizes: `applyLayout` resizes the page layer on the
        // first frame, and every resize after.
        const page_layer = try client.createLayer(size.cols, size.rows, 0);
        const status_layer = try client.createLayer(size.cols, status_rows, 0);
        const help_layer = try client.createLayer(help_cols, help_rows, 0);
        // Created last so it composites above the page and the help box:
        // `layer_order` is creation order and the dialog is the topmost
        // thing on screen when it is up.
        const dialog_layer = try client.createLayer(conf.ocr_dialog_cols, 3, 0);
        // Created after the dialog, so a lookup panel composites above it
        // -- it's answering a click made *on* the dialog.
        const dict_layer = try client.createLayer(conf.ocr_dialog_cols, 3, 0);
        // The bookmark list: modal, so above the dialog and its lookup.
        const marks_layer = try client.createLayer(1, 1, 0);
        // Created last: whenever it's up, nothing else should be able to
        // cover it. 1x1 until `renderDictBuild` sizes it -- most sessions
        // never touch a dictionary at all, let alone one that still needs
        // building.
        const dict_build_layer = try client.createLayer(1, 1, 0);

        // The panels' fill, so a row only has to write its border and its
        // text; the cells between composite as `bg_dialog`.
        try client.setLayerBackground(dialog_layer, bg_dialog);
        try client.setLayerBackground(dict_layer, bg_dialog);
        try client.setLayerBackground(dict_build_layer, bg_dialog);
        try client.setLayerBackground(marks_layer, bg_dialog);
        // Every floating panel stands off the page on the same host-drawn
        // shadow, which follows each one as it moves and resizes.
        for ([_]glyphwire.LayerHandle{ help_layer, dialog_layer, dict_layer, marks_layer, dict_build_layer }) |l| {
            try client.setLayerShadow(l, glyphwire.Shadow.dialog);
        }

        try client.setLayerVisible(help_layer, false);
        try client.setLayerVisible(dialog_layer, false);
        try client.setLayerVisible(dict_layer, false);
        try client.setLayerVisible(marks_layer, false);
        try client.setLayerVisible(dict_build_layer, false);

        var keymaps = try actions.Keymaps.initDefaults(alloc, actions.defaults);
        errdefer keymaps.deinit(alloc);
        try keymaps.apply(alloc, conf.keys);

        self.* = .{
            .alloc = alloc,
            .client = client,
            .listener = listener,
            .book = book,
            .conf = conf,
            .keymaps = keymaps,
            .cache = .init(conf.cache_pages),
            .context = context,
            .page_layer = page_layer,
            .status_layer = status_layer,
            .help_layer = help_layer,
            .dialog_layer = dialog_layer,
            .dict_layer = dict_layer,
            .dict_build_layer = dict_build_layer,
            .marks_layer = marks_layer,
            .dict_title_scale = conf.dictionary_title_scale,
            .ocr_scale = conf.ocr_text_scale,
            .ai_confirmed = !conf.ai_confirm_before_send,
            .config_dir = start.config_dir,
            .ai_api_key = start.ai_api_key,
            .win = .{ .cols = size.cols, .rows = size.rows },
            .cell = .{ .w = metrics.w, .h = metrics.h },
            .page = @min(start.page, book.count() -| 1),
            .mode = start.mode,
            .direction = start.direction,
            .ocr_layout = start.layout,
            .studying = conf.study_mode,
        };

        // After `self.*` is populated: the load reads `self.conf` and
        // records its outcome on `self.ocr`. A book with no sidecar, or a
        // sidecar that won't parse, just leaves `ocr` null -- the reader
        // opens exactly as it did before this feature existed.
        if (conf.ocr) self.loadOcr();
        dictpanel.loadDict(self);
        // Same best-effort policy: an unreadable log leaves study mode
        // without a history, not the book unopened.
        self.study = study_mod.Study.open(alloc, client.io, &self.conf, start.config_dir) catch |err| blk: {
            std.log.warn("gw-read: couldn't open the learner log ({t}); study mode has no history", .{err});
            break :blk null;
        };

        return self;
    }

    /// Reads and parses the book's mokuro sidecar, if it has one. Best
    /// effort throughout: a read error or an unparseable file is logged
    /// and the feature stays off, because a book you can still read
    /// without OCR is not a book that should refuse to open.
    fn loadOcr(self: *Ui) void {
        if (!self.book.hasMokuro()) return;
        const bytes = self.book.readMokuro(self.alloc) catch |err| {
            std.log.warn("gw-read: couldn't read the mokuro sidecar ({t}); OCR off", .{err});
            return;
        } orelse return;
        defer self.alloc.free(bytes);

        var volume = mokuro.parse(self.alloc, bytes) catch return;
        if (volume.pages.len == 0) {
            volume.deinit();
            std.log.warn("gw-read: the mokuro sidecar has no pages; OCR off", .{});
            return;
        }
        // A sidecar whose `img_path`s match none of this book's pages is
        // almost always the wrong volume's, dropped in beside the right
        // one. It still "works" -- every page just silently has no text --
        // so say so rather than leaving the reader to wonder why `Tab`
        // never does anything.
        if (volume.pagesWithText() > 0 and !self.anyPageMatches(&volume)) {
            std.log.warn(
                "gw-read: the mokuro sidecar names none of this book's pages; is it the right volume's?",
                .{},
            );
        }

        self.ocr = .{ .volume = volume, .hints = self.conf.ocr_hints };
        self.syncOcrPage();
    }

    /// Whether any of the book's pages resolves to an OCR page. Stops at
    /// the first hit, so the usual case costs one lookup.
    fn anyPageMatches(self: *const Ui, volume: *const mokuro.Volume) bool {
        for (self.book.pages.items) |p| {
            if (volume.pageFor(p.name)) |ocr_page| {
                if (ocr_page.blocks.len > 0) return true;
            }
        }
        return false;
    }

    pub fn deinit(self: *Ui) void {
        // A local copy, not `self.alloc`: `self` is destroyed at the end
        // of this function, and a `defer` that reaches back through it
        // would be reading freed memory by the time it runs.
        const alloc = self.alloc;

        // Hand every cached page's bytes back before the connection goes:
        // the server reclaims them anyway once this connection closes,
        // but a reader launched inside a long-lived shell session has
        // scrollback that could pin them until it scrolls away.
        var drained: std.ArrayList(cache_mod.Entry) = .empty;
        defer drained.deinit(alloc);
        self.cache.drain(alloc, &drained) catch {};
        for (drained.items) |e| self.client.destroyImage(e.handle) catch {};
        self.cache.deinit(alloc);

        if (self.ocr) |*o| o.deinit(alloc);
        // The rects themselves go with the context below.
        self.hint_rects.deinit(alloc);
        dictpanel.clearLookup(self);
        // Cancels a request still in flight: the job must be finished
        // before it is freed, and nobody is left to read its answer.
        aipanel.clearAi(self);
        cardedit.clearCard(self);
        if (self.ai_cache) |*cch| cch.close();
        if (self.dict) |*d| d.deinit();
        if (self.freq) |*f| f.deinit();
        if (self.study) |*s| s.deinit();
        if (self.marks) |*m| m.list.deinit();
        if (self.marks_store) |*s| s.close();
        // A quit mid-build: abandon it rather than let it finish
        // unobserved -- there is no reader left to hand the result to.
        if (self.dict_build) |*b| b.deinit();
        switch (self.pending) {
            .goto_prompt, .search_prompt => |*buf| buf.deinit(alloc),
            else => {},
        }
        self.keymaps.deinit(alloc);
        self.client.destroyContext(self.context) catch {};
        alloc.destroy(self);
    }

    /// Where the reader currently is, for the resume state file.
    pub fn bookmark(self: *const Ui) state_mod.Bookmark {
        return .{
            .page = self.page,
            .mode = @tagName(self.mode),
            .direction = self.direction.name(),
            .layout = @tagName(self.ocr_layout),
        };
    }

    // ── Loop ────────────────────────────────────────────────────────────

    pub fn run(self: *Ui) !void {
        while (!self.quit) {
            // One term bank file per tick rather than looping to
            // completion here: the wait below times out while a build is
            // running, so ticks keep coming with no input, and the reader
            // stays responsive (and `renderDictBuild` gets to actually
            // show a frame) the whole time a real dictionary is indexed.
            if (self.dict_build) |*b| {
                self.dict_build_dirty = true;
                const is_freq = self.dict_build_is_freq;
                const which = if (is_freq) self.conf.frequency_dictionary else self.conf.dictionary;
                if (b.isDone()) {
                    if (b.finish()) |d| {
                        // Clear the slot before dispatching: `finishDictLoad`
                        // goes on to start the frequency build, which wants
                        // to put its own builder here.
                        self.dict_build = null;
                        self.dict_build_is_freq = false;
                        if (is_freq) dictpanel.finishFreqLoad(self, d) else dictpanel.finishDictLoad(self, d);
                    } else |err| {
                        std.log.warn("gw-read: building dictionary '{s}' failed ({t})", .{ which, err });
                        self.dict_build = null;
                        self.dict_build_is_freq = false;
                    }
                } else if (b.step()) |_| {} else |err| {
                    std.log.warn("gw-read: building dictionary '{s}' failed ({t})", .{ which, err });
                    b.deinit();
                    self.dict_build = null;
                    self.dict_build_is_freq = false;
                }
            }
            aipanel.pollAi(self);
            cardedit.pollCard(self);
            if (self.page_dirty) try self.renderPage();
            // Both after the page: `renderPage` recomputes the layout the
            // marks and the dialog are placed against, and marks them
            // dirty when it does.
            if (self.hints_dirty) try self.renderHints();
            if (self.crop_dirty) try cardedit.renderCrop(self);
            if (self.dialog_dirty) {
                try self.renderDialog();
                // The side panel is placed against the dialog's rect,
                // which may just have moved or resized.
                if (self.lookup != null or self.ai != null) self.side_dirty = true;
            }
            // A bookmark's word, now that its bubble is the dialog's text.
            if (self.mark_lookup) |at| {
                self.mark_lookup = null;
                dictpanel.lookupAtByte(self, at);
            }
            if (self.marks_dirty) try bookmarkview.renderMarks(self);
            if (self.side_dirty) try self.renderSide();
            if (self.dict_build_dirty) try dictpanel.renderDictBuild(self);
            if (self.status_dirty) try self.renderStatus();
            if (self.quit) break;

            // Every notification wakes this, so with nothing to do in the
            // background it blocks outright; only a dictionary build (to
            // keep stepping) and an AI request (to notice it finishing and
            // tick the elapsed counter) need the timeout. Then everything
            // already queued is handled in arrival order before the next
            // frame.
            const timeout: std.Io.Timeout = if (self.dict_build != null or aipanel.aiSending(self) or cardedit.cardBusy(self))
                .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }
            else
                .none;
            var events = self.listener.drain(timeout);
            while (!self.quit) {
                const ev = try events.next() orelse break;
                try self.handleEvent(ev);
            }
        }
    }

    fn handleEvent(self: *Ui, ev: glyphwire.Event) !void {
        defer ev.deinit(self.alloc);
        switch (ev) {
            .resize => |r| {
                self.win = .{ .cols = r.cols, .rows = r.rows };
                // A font-size step reflows the grid *and* changes the cell
                // metrics, and arrives as one resize carrying both -- so
                // take them here rather than only at startup.
                self.cell = .{ .w = r.cell.w, .h = r.cell.h };
                self.page_dirty = true;
                self.status_dirty = true;
                // Centred and sized against the window.
                if (self.marks != null) self.marks_dirty = true;
            },
            .scroll_offset => |so| {
                // The wheel or a scrollbar thumb over the page: the host has
                // already moved the viewport and is telling us where it
                // landed. Follow it rather than pushing our own value back.
                // The marks and the crop box are rects on this same layer,
                // so they have already moved with it.
                if (so.layer == self.page_layer) {
                    self.pan = .{ .row = so.row, .col = so.col };
                    self.status_dirty = true;
                } else if (so.layer == self.dict_layer) {
                    // The wheel over a side panel taller than its slot.
                    // Only remembered, so PgUp/PgDn continue from here.
                    self.side_scroll = so.row;
                }
            },
            .mouse_move => |m| try self.handleMouseMove(m),
            // `defer ev.deinit` above frees the button string.
            .mouse_button => |m| try self.handleMouseButton(m),
            else => if (ev.isInput()) try self.handleInput(ev),
        }
    }

    // ── Paging ──────────────────────────────────────────────────────────

    /// Moves `delta` pages in *reading* order (positive is forward, which
    /// is leftward in `rtl`). Clamps at both ends rather than wrapping --
    /// a reader that jumps from the last page back to the cover on one
    /// extra keypress has lost your place.
    fn stepPage(self: *Ui, delta: i64) void {
        const last = self.book.count() -| 1;
        const target: usize = if (delta < 0)
            self.page -| @as(usize, @intCast(-delta))
        else
            @min(self.page + @as(usize, @intCast(delta)), last);
        self.goToPage(target);
    }

    pub fn goToPage(self: *Ui, page: usize) void {
        const clamped = @min(page, self.book.count() -| 1);
        if (clamped == self.page) {
            self.status_dirty = true;
            return;
        }
        self.page = clamped;
        // A new page starts at its top-left in reading order: the top
        // *right* corner for manga, which is where the first panel is.
        self.pan = .{ .row = 0, .col = 0 };
        self.pan_to_reading_edge = true;
        self.page_dirty = true;
        self.status_dirty = true;
        self.syncOcrPage();
    }

    // -- OCR ------------------------------------------------------------

    /// Points the overlay at the current page's OCR and rebuilds its
    /// reading order. Closes any open dialog: the block it was showing
    /// belonged to the page you just left.
    fn syncOcrPage(self: *Ui) void {
        const o = &(self.ocr orelse return);
        const name = self.book.pages.items[@min(self.page, self.book.count() -| 1)].name;
        o.page = o.volume.pageFor(name);
        self.rebuildOcrOrder();
        self.closeDialog();
    }

    /// Refills `ocr.order` from the current page. Also called when `d`
    /// flips the reading direction, which reverses what `Tab` walks.
    fn rebuildOcrOrder(self: *Ui) void {
        const o = &(self.ocr orelse return);
        o.order.clearRetainingCapacity();
        const page = o.page orelse return;
        if (page.blocks.len == 0) return;
        o.order.ensureTotalCapacity(self.alloc, page.blocks.len) catch return;
        o.order.items.len = page.blocks.len;

        // The band scratch `readingOrder` needs, one entry per block. A
        // page with more bubbles than the buffer holds falls back to the
        // file order rather than to no order: the allocation is a few
        // hundred bytes and failing it should not cost the whole overlay.
        const bands = self.alloc.alloc(u32, page.blocks.len) catch {
            for (o.order.items, 0..) |*slot, i| slot.* = i;
            return;
        };
        defer self.alloc.free(bands);

        _ = mokuro.readingOrder(page, switch (self.direction) {
            .rtl => .rtl,
            .ltr => .ltr,
        }, o.order.items, bands);
    }

    /// Opens the dialog on position `at` in reading order, clamped.
    pub fn showBlock(self: *Ui, at: usize) void {
        const o = &(self.ocr orelse return);
        if (o.order.items.len == 0) return;
        const next = @min(at, o.order.items.len - 1);

        // A selection belongs to the text that was on the panel, and
        // `clear` doesn't drop one -- `core.Layer.clear` resets cells and
        // leaves `Layer.sel` alone, so without this the old tint
        // would sit over the *new* bubble's text at the old coordinates,
        // and the copy shortcut would copy whatever now lies under it.
        if (o.at != next) {
            self.text_drag = null;
            self.client.clearSelection(self.dialog_layer) catch {};
            // A lookup belongs to the bubble it was clicked in; stepping
            // to a different one leaves it looking like the wrong word.
            // Same for an AI answer, and a request still out for the old
            // bubble is cancelled rather than left to land on the new one.
            dictpanel.clearLookup(self);
            aipanel.clearAi(self);
        }

        o.at = next;
        o.hidden = false;
        self.dialog_dirty = true;
        // The current block is marked whether the hints are on or not, so
        // the marks move with it -- but only the marks: they are rects,
        // not part of the page image, so stepping through a page's
        // bubbles doesn't redraw the scaled page once per `Tab`.
        self.hints_dirty = true;
        self.status_dirty = true;
    }

    /// Walks `delta` blocks in reading order, opening the dialog if it
    /// wasn't already. Clamps at both ends rather than wrapping, the same
    /// call `stepPage` makes: `Tab` past the last bubble should sit on the
    /// last bubble, not silently jump back to the first.
    fn stepBlock(self: *Ui, delta: i64) void {
        const o = &(self.ocr orelse return);
        if (o.order.items.len == 0) {
            self.setMessage("no OCR text on this page", .{});
            self.status_dirty = true;
            return;
        }
        const last = o.order.items.len - 1;
        const at: usize = if (o.at) |cur|
            (if (delta < 0) cur -| @as(usize, @intCast(-delta)) else @min(cur + @as(usize, @intCast(delta)), last))
        else
            // The first `Tab` on a page opens the first bubble in reading
            // order regardless of direction; Shift+Tab opens the last.
            (if (delta < 0) last else 0);
        self.showBlock(at);
    }

    fn closeDialog(self: *Ui) void {
        const o = &(self.ocr orelse return);
        if (o.at == null) return;
        o.at = null;
        o.peeking = false;
        o.hidden = false;
        self.text_drag = null;
        self.client.clearSelection(self.dialog_layer) catch {};
        self.client.setLayerVisible(self.dialog_layer, false) catch {};
        self.client.setLayerOpacity(self.dialog_layer, 1.0) catch {};
        dictpanel.clearLookup(self);
        aipanel.clearAi(self);
        self.hints_dirty = true;
        self.status_dirty = true;
    }

    /// Ensures page `index` is loaded server-side and returns its cache
    /// entry. The bytes are read from the archive, handed to
    /// `load_image`, and freed again immediately -- the server owns the
    /// only copy from then on, and the LRU owns the handle.
    fn ensureLoaded(self: *Ui, index: usize) !cache_mod.Entry {
        if (self.cache.get(index)) |e| return e;

        const bytes = try self.book.readPage(self.alloc, index);
        defer self.alloc.free(bytes);

        const format = glyphwire.detectImageFormat(bytes) orelse return error.UnsupportedImageFormat;
        const handle = try self.client.loadImage(format.name(), bytes);
        errdefer self.client.destroyImage(handle) catch {};
        const info = try self.client.getImageInfo(handle);

        const entry: cache_mod.Entry = .{
            .page = index,
            .handle = handle,
            .width = info.width,
            .height = info.height,
        };
        if (try self.cache.put(self.alloc, entry)) |evicted| {
            self.client.destroyImage(evicted.handle) catch {};
        }
        return entry;
    }

    /// Loads the next `conf.prefetch` pages in reading order if they
    /// aren't resident, so the page turn itself doesn't wait on a read.
    /// Failures are silent: a prefetch that can't load is only a missed
    /// optimisation, and the real load will report the error properly.
    fn prefetch(self: *Ui) void {
        var i: usize = 1;
        while (i <= self.conf.prefetch) : (i += 1) {
            const next = self.page + i;
            if (next >= self.book.count()) return;
            if (self.cache.contains(next)) continue;
            _ = self.ensureLoaded(next) catch return;
        }
    }

    // ── Rendering ───────────────────────────────────────────────────────

    /// The window area the page gets: everything above the statusline.
    fn pageView(self: *const Ui) zoom.View {
        return .{ .cols = self.win.cols, .rows = self.win.rows -| status_rows };
    }

    fn renderPage(self: *Ui) !void {
        self.page_dirty = false;

        const entry = self.ensureLoaded(self.page) catch |err| {
            self.setMessage("page {d} failed to load ({t})", .{ self.page + 1, err });
            self.status_dirty = true;
            return;
        };

        self.page_px = .{ .w = entry.width, .h = entry.height };
        const view = self.pageView();
        self.layout = zoom.layout(
            self.mode,
            self.free_scale,
            .{ .w = entry.width, .h = entry.height },
            .{ .cols = view.cols, .rows = view.rows },
            self.cell,
            self.conf.limits(),
        );
        // Keep `free_scale` tracking whatever is on screen, so switching
        // to `.free` with `+` continues from the current size.
        if (self.mode != .free) self.free_scale = self.layout.scale;

        if (self.pan_to_reading_edge) {
            self.pan_to_reading_edge = false;
            // Manga starts at the page's right edge; a left-to-right book
            // at its left. Vertically both start at the top.
            self.pan.col = switch (self.direction) {
                .rtl => self.layout.max_pan_col,
                .ltr => 0,
            };
            self.pan.row = 0;
        }
        self.clampPan();

        const c = self.client;
        try c.setLayerSize(self.page_layer, self.layout.cols, self.layout.rows);
        // The window is the layer's window onto its own, larger grid --
        // the page layer stays in the default `host` scroll mode, the one
        // zoe's *tree* pane uses, so a grid bigger than the viewport is
        // all it takes to turn the bars and the wheel on.
        try c.setLayerViewport(self.page_layer, @min(self.layout.cols, view.cols), @min(self.layout.rows, view.rows));
        try c.setLayerScrollbars(self.page_layer, self.layout.max_pan_row > 0, self.layout.max_pan_col > 0);
        try c.setLayerCellPosition(self.page_layer, self.layout.row, self.layout.col);

        // Wipe first: a page narrower than the last one would otherwise
        // leave the previous page's right-hand columns behind.
        try c.clear(.{ .layer = self.page_layer });
        try c.drawImage(entry.handle, .{ .layer = self.page_layer, .row = 0, .col = 0, .row_span = self.layout.rows, .col_span = self.layout.cols, .scale = self.layout.scale });
        try c.setLayerScrollOffset(self.page_layer, self.pan.row, self.pan.col);

        // The marks and the crop box are in the scaled page's pixels, and
        // the scale may just have changed.
        if (self.ocr != null) self.hints_dirty = true;
        if (cardedit.cropping(self)) self.crop_dirty = true;

        self.prefetch();
        self.status_dirty = true;
        // The layout the dialog is placed against just moved.
        if (self.ocr) |o| {
            if (o.at != null) self.dialog_dirty = true;
        }
    }

    // -- OCR geometry -----------------------------------------------------

    /// Multiplier from a mokuro box coordinate to a **page-layer pixel**.
    ///
    /// Two steps in one: mokuro's pixel space to the actual image's (they
    /// differ when a volume was re-encoded at another size after being
    /// OCR'd), then the image's to the scaled page on screen. A sidecar
    /// that never says how big it ran against is taken at face value.
    pub fn ocrScale(self: *const Ui, page: *const mokuro.Page) struct { x: f32, y: f32 } {
        const sx: f32 = if (page.img_width > 0 and self.page_px.w > 0)
            @as(f32, @floatFromInt(self.page_px.w)) / @as(f32, @floatFromInt(page.img_width))
        else
            1.0;
        const sy: f32 = if (page.img_height > 0 and self.page_px.h > 0)
            @as(f32, @floatFromInt(self.page_px.h)) / @as(f32, @floatFromInt(page.img_height))
        else
            1.0;
        return .{ .x = sx * self.layout.scale, .y = sy * self.layout.scale };
    }

    /// A cell rectangle, signed so it can sit partly (or wholly) off the
    /// left/top of whatever it is being placed in.
    const CellRect = place.Rect;

    /// A block's box in **page-layer** cells -- the grid the artwork is
    /// drawn on. Only for placing the dialog, which lives on the cell
    /// grid; the marks themselves are pixel rects (`blockPixelRect`).
    fn blockLayerRect(self: *const Ui, page: *const mokuro.Page, box: mokuro.Box) CellRect {
        const k = self.ocrScale(page);
        const cw: f32 = @floatFromInt(@max(self.cell.w, 1));
        const ch: f32 = @floatFromInt(@max(self.cell.h, 1));
        const c0: i64 = @intFromFloat(@floor(@as(f32, @floatFromInt(box.x1)) * k.x / cw));
        const r0: i64 = @intFromFloat(@floor(@as(f32, @floatFromInt(box.y1)) * k.y / ch));
        const c1: i64 = @intFromFloat(@ceil(@as(f32, @floatFromInt(box.x2)) * k.x / cw));
        const r1: i64 = @intFromFloat(@ceil(@as(f32, @floatFromInt(box.y2)) * k.y / ch));
        return .{ .row = r0, .col = c0, .rows = @max(r1 - r0, 1), .cols = @max(c1 - c0, 1) };
    }

    /// The same box in **window** cells: the layer rect shifted by where
    /// the page layer sits and by how far it is panned. Used to place the
    /// dialog next to the bubble it belongs to.
    fn blockWindowRect(self: *const Ui, page: *const mokuro.Page, box: mokuro.Box) CellRect {
        const r = self.blockLayerRect(page, box);
        return .{
            .row = r.row + @as(i64, @intCast(self.layout.row)) - @as(i64, @intCast(self.pan.row)),
            .col = r.col + @as(i64, @intCast(self.layout.col)) - @as(i64, @intCast(self.pan.col)),
            .rows = r.rows,
            .cols = r.cols,
        };
    }

    /// The mokuro pixel a **window** cell points at, or null when the cell
    /// isn't over the page at all. The inverse of `blockWindowRect`, and
    /// what turns a click into a bubble.
    fn ocrPixelAt(self: *const Ui, page: *const mokuro.Page, cell: glyphwire.CellPos) ?struct { x: i64, y: i64 } {
        const layer_col = @as(i64, @intCast(cell.col)) + @as(i64, @intCast(self.pan.col)) - @as(i64, @intCast(self.layout.col));
        const layer_row = @as(i64, @intCast(cell.row)) + @as(i64, @intCast(self.pan.row)) - @as(i64, @intCast(self.layout.row));
        if (layer_col < 0 or layer_row < 0) return null;
        if (layer_col >= @as(i64, @intCast(self.layout.cols)) or layer_row >= @as(i64, @intCast(self.layout.rows))) return null;

        const k = self.ocrScale(page);
        if (k.x <= 0 or k.y <= 0) return null;
        // The cell's *centre*, not its corner: a bubble whose edge falls
        // mid-cell is then hit by clicking the cell that mostly shows it.
        const px = (@as(f32, @floatFromInt(layer_col)) + 0.5) * @as(f32, @floatFromInt(self.cell.w));
        const py = (@as(f32, @floatFromInt(layer_row)) + 0.5) * @as(f32, @floatFromInt(self.cell.h));
        return .{ .x = @intFromFloat(px / k.x), .y = @intFromFloat(py / k.y) };
    }

    // -- OCR rendering ----------------------------------------------------

    /// Outline widths in pixels. The current bubble's is heavier so it
    /// reads as "this one" among the other marks.
    const mark_line_width: u32 = 2;
    const mark_current_line_width: u32 = 3;

    /// A mokuro box as a rect in `page_layer` pixels, clipped to the
    /// scaled page. Null when nothing of it is on the page.
    fn blockPixelRect(self: *const Ui, page: *const mokuro.Page, box: mokuro.Box) ?PixelRect {
        const k = self.ocrScale(page);
        return self.pagePixelRect(
            @as(f32, @floatFromInt(box.x1)) * k.x,
            @as(f32, @floatFromInt(box.y1)) * k.y,
            @as(f32, @floatFromInt(box.x2)) * k.x,
            @as(f32, @floatFromInt(box.y2)) * k.y,
        );
    }

    /// A rect in `page_layer` pixels -- the frame `create_rect` takes.
    pub const PixelRect = struct { x: u32, y: u32, w: u32, h: u32 };

    /// The span `left..right` x `top..bottom` (in page-layer pixels, any
    /// order-preserving floats) rounded outward to whole pixels and
    /// clipped to the scaled page. Null when that leaves nothing.
    pub fn pagePixelRect(self: *const Ui, left: f32, top: f32, right: f32, bottom: f32) ?PixelRect {
        const page_w: f32 = @as(f32, @floatFromInt(self.page_px.w)) * self.layout.scale;
        const page_h: f32 = @as(f32, @floatFromInt(self.page_px.h)) * self.layout.scale;
        const l = std.math.clamp(@floor(left), 0, page_w);
        const t = std.math.clamp(@floor(top), 0, page_h);
        const r = std.math.clamp(@ceil(right), 0, page_w);
        const b = std.math.clamp(@ceil(bottom), 0, page_h);
        if (r <= l or b <= t) return null;
        return .{
            .x = @intFromFloat(l),
            .y = @intFromFloat(t),
            .w = @intFromFloat(r - l),
            .h = @intFromFloat(b - t),
        };
    }

    /// Marks every OCR region on the page (when hints are on) plus the one
    /// the dialog is showing (always), as outline rects on `page_layer`.
    ///
    /// The whole set is replaced each time -- destroys and creates in one
    /// batch, so one round trip whatever the page holds. A mark moves only
    /// when the page, the zoom or the current bubble changes, and a page
    /// has tens of bubbles at most, so diffing the set isn't worth its
    /// bookkeeping.
    fn renderHints(self: *Ui) !void {
        self.hints_dirty = false;
        const alloc = self.alloc;

        var b = self.client.batch();
        defer b.deinit();
        for (self.hint_rects.items) |h| try b.destroyRect(h);
        self.hint_rects.clearRetainingCapacity();

        var slots: std.ArrayList(glyphwire.Client.Batch.Slot) = .empty;
        defer slots.deinit(alloc);
        // The bubble outline would sit inside the crop box, looking like
        // part of the picture.
        if (!cardedit.cropping(self)) if (self.ocr) |*o| if (o.page) |page| {
            const current: ?usize = blk: {
                const at = o.at orelse break :blk null;
                if (at >= o.order.items.len) break :blk null;
                break :blk o.order.items[at];
            };
            for (page.blocks, 0..) |blk, i| {
                const is_current = current != null and current.? == i;
                if (!o.hints and !is_current) continue;
                const r = self.blockPixelRect(page, blk.box) orelse continue;
                try slots.append(alloc, try b.createRect(self.page_layer, .{
                    .x = r.x,
                    .y = r.y,
                    .w = r.w,
                    .h = r.h,
                    .color = if (is_current) fg_hint_current else fg_hint,
                    .line_width = if (is_current) mark_current_line_width else mark_line_width,
                }));
            }
        };

        var results = try b.send();
        defer results.deinit();
        try self.hint_rects.ensureTotalCapacity(alloc, slots.items.len);
        for (slots.items) |slot| {
            self.hint_rects.appendAssumeCapacity(try results.rectHandle(slot));
        }
    }

    /// Draws (and places) the OCR text panel for the block the dialog is
    /// on, or hides it when there isn't one.
    ///
    /// The panel is sized to its text rather than to `ocr_dialog_cols`:
    /// that config value is the *cap* on the wrap, and a two-word bubble
    /// in a 40-column box would cover artwork for nothing.
    ///
    /// Placement (`place.zig`): with `ocr_dialog_placement = "margin"`,
    /// the empty columns beside a fitted page come first -- the dialog
    /// covers no artwork there -- re-shaped narrower or taller if that's
    /// what it takes to fit (`fitMargin`); otherwise it sits over the page
    /// next to its bubble (`place.nearBubble`).
    ///
    /// Border and fill are drawn the same way `buildHelp` draws the help
    /// popup: a flat background colour and box-drawing characters. (This
    /// predates `create_nine_patch`; the old per-cell `draw_box` "dialog"
    /// tiles banded their gradient at this scale and lost their per-cell
    /// background under text drawn over it.)
    /// Every cell -- border, pad and text alike -- is written with an
    /// explicit `bg`, so there is no transparent gap for the page to show
    /// through and nothing depends on a *previous* write's background
    /// still being there.
    ///
    /// The whole panel goes out as one `Batch`, again like the help popup:
    /// sent piecemeal, a half-drawn dialog is visible for a frame between
    /// round trips, which reads as a flicker every time you press `Tab`.
    fn renderDialog(self: *Ui) !void {
        self.dialog_dirty = false;
        const c = self.client;
        const o = &(self.ocr orelse return);

        const block = o.current() orelse {
            try c.setLayerVisible(self.dialog_layer, false);
            return;
        };
        // Out of the way of the artwork being cropped; `leaveCrop` marks
        // the dialog dirty again to bring it back.
        if (o.hidden or cardedit.cropping(self)) {
            try c.setLayerVisible(self.dialog_layer, false);
            return;
        }
        const page = o.page orelse return;

        // Joined and re-wrapped: mokuro's lines follow the bubble's
        // columns, not the sentence. See `mokuro.joinLines`.
        const joined = try self.dialogText(block);
        // Until `o.text` takes them over; after that, freeing them here
        // would leave `o.text` pointing at freed memory.
        var handed_over = false;
        errdefer if (!handed_over) self.alloc.free(joined);

        const vertical = self.ocr_layout.isVertical(block);
        var shape = try self.shapeDialog(joined, vertical, self.defaultLimit(vertical));
        errdefer if (!handed_over) self.alloc.free(shape.lines);
        if (shape.lines.len == 0) {
            self.alloc.free(joined);
            self.alloc.free(shape.lines);
            handed_over = true;
            try c.setLayerVisible(self.dialog_layer, false);
            return;
        }

        const bubble = self.blockWindowRect(page, block.box);
        const margin_spot = if (self.conf.ocr_dialog_placement == .margin) try self.fitMargin(joined, bubble, &shape) else null;
        const at = margin_spot orelse place.nearBubble(self.pageView(), bubble, shape.box_rows, shape.box_cols);

        // Replace what a click on the panel resolves against. Freed
        // *after* the new join/wrap succeeds, not before, so a failed
        // render above never leaves `o.text` pointing at freed memory.
        o.freeText(self.alloc);
        o.text = .{ .joined = joined, .rows = shape.lines, .vertical = shape.vertical, .text_left = shape.text_left };
        handed_over = true;
        o.pitch = glyphwire.scaledPitch(self.ocr_scale);
        o.in_margin = margin_spot != null;
        o.rect = .{ .row = at.row, .col = at.col, .rows = shape.box_rows, .cols = shape.box_cols };
        // Right-aligned on the bottom border, one border cell in from the
        // corner.
        const tag_cols = mokuro.displayWidth(ai_tag);
        o.ai_tag = if (self.conf.ai_lookup) .{ .col = shape.box_cols - 2 - tag_cols, .cols = tag_cols } else null;

        if (shape.vertical) try self.drawVerticalDialog(o, shape, at) else try self.drawHorizontalDialog(o, shape, at);

        // The lookup's highlight is in panel cells, which a re-wrap, a
        // move into a margin or a new text scale (`S`) just changed. In
        // the card editor the card's span stands in for it.
        if (cardedit.cardEdit(self)) |ed| {
            self.client.clearSelection(self.dialog_layer) catch {};
            dictpanel.highlightSpan(self, ed.start, ed.end);
        } else if (self.lookup != null) dictpanel.highlightLookup(self);
    }

    /// The text the dialog shows for `block`, owned: its OCR lines joined,
    /// or, while the card editor is open on this bubble, the card's
    /// Sentence field, so a fixed OCR mistake shows where the span is
    /// picked. Everything that reads `Ocr.text.joined` meanwhile is the
    /// editor's (it holds the keyboard and the dialog's clicks); leaving
    /// it redraws the OCR.
    fn dialogText(self: *Ui, block: *const mokuro.Block) ![]u8 {
        const joined = try mokuro.joinLines(self.alloc, block.lines);
        const cd = &(self.card orelse return joined);
        const ed = cardedit.cardEdit(self) orelse return joined;
        if (!std.mem.eql(u8, joined, cd.bubble) or std.mem.eql(u8, joined, ed.text())) return joined;
        // A Sentence field emptied out still shows something to click.
        if (ed.text().len == 0) return joined;
        defer self.alloc.free(joined);
        return self.alloc.dupe(u8, ed.text());
    }

    /// A bubble's text laid out for the dialog but not yet placed: the
    /// rows (horizontal) or columns (vertical, first = rightmost) it
    /// wrapped to -- slices into the joined text, the slice itself owned
    /// -- and the box that takes. Separate from drawing so `fitMargin` can
    /// ask for a narrower or taller one before anything is sent.
    const DialogShape = struct {
        lines: []const []const u8,
        vertical: bool,
        /// Interior cells between the two pad columns.
        inner: usize,
        box_rows: usize,
        box_cols: usize,
        /// Vertical only: the cell column the leftmost text column starts
        /// at -- the columns hug the right edge, where the text starts,
        /// so a panel widened for the AI tag takes the slack on the left.
        text_left: usize = 2,
        /// What it was wrapped to: display columns a row, or characters a
        /// column.
        limit: usize,
    };

    fn shapeDialog(self: *const Ui, joined: []const u8, vertical: bool, limit: usize) !DialogShape {
        return if (vertical) self.shapeVertical(joined, limit) else self.shapeHorizontal(joined, limit);
    }

    /// The wrap limit a dialog starts from. Horizontally, `ocr_dialog_cols`
    /// is the wrap width at 1x: a scaled dialog wraps to the same
    /// characters a line and is `pitch` times wider -- unless that would
    /// run off the window, when it wraps sooner. Vertically,
    /// `ocr_dialog_rows` characters a column, likewise capped by the
    /// window (`tallestColumn`).
    fn defaultLimit(self: *const Ui, vertical: bool) usize {
        if (vertical) return @max(@min(self.conf.ocr_dialog_rows, self.tallestColumn()), 2);
        const pitch = glyphwire.scaledPitch(self.ocr_scale);
        return @max(@min(self.conf.ocr_dialog_cols -| 4, (self.win.cols -| 4) / pitch), 2);
    }

    /// The most characters a vertical column can hold on screen: the
    /// window less the two border rows, and one slot held back for a
    /// closing mark hanging off a full column (`mokuro.wrapVertical`).
    fn tallestColumn(self: *const Ui) usize {
        const pitch = glyphwire.scaledPitch(self.ocr_scale);
        return @max(((self.pageView().rows -| 2) / pitch) -| 1, 2);
    }

    /// `joined` wrapped to `inner_max` display columns a row. Two border
    /// columns and a one-column pad inside each of them; a scaled row is
    /// `pitch` cells tall, each display column `pitch` cells wide.
    fn shapeHorizontal(self: *const Ui, joined: []const u8, inner_max: usize) !DialogShape {
        const pitch = glyphwire.scaledPitch(self.ocr_scale);
        const rows = try mokuro.wrap(self.alloc, joined, inner_max);
        // The widest row decides the panel's width, capped at the wrap
        // width it was produced against -- in display columns, then
        // scaled to cells.
        var text_cols: usize = 1;
        for (rows) |r| text_cols = @max(text_cols, mokuro.displayWidth(r));
        text_cols = @min(text_cols, inner_max);
        // Wide enough for the AI tag when there is one: a one-word bubble
        // still needs somewhere to click.
        var inner = text_cols * pitch;
        if (self.conf.ai_lookup) inner = @max(inner, mokuro.displayWidth(ai_tag) + 2);
        return .{
            .lines = rows,
            .vertical = false,
            .inner = inner,
            .box_rows = rows.len * pitch + 2,
            .box_cols = inner + 4,
            .limit = inner_max,
        };
    }

    /// `joined` in vertical columns of at most `max_chars` characters.
    /// Each column is two cells a pitch wide -- one wide character -- so
    /// the grid is regular and a selection can be told its geometry.
    fn shapeVertical(self: *const Ui, joined: []const u8, max_chars: usize) !DialogShape {
        const pitch = glyphwire.scaledPitch(self.ocr_scale);
        const cols = try mokuro.wrapVertical(self.alloc, joined, max_chars);
        var slots: usize = 1;
        for (cols) |col| slots = @max(slots, mokuro.charCount(col));
        const text_cells = cols.len * 2 * pitch;
        var inner = text_cells;
        if (self.conf.ai_lookup) inner = @max(inner, mokuro.displayWidth(ai_tag) + 2);
        return .{
            .lines = cols,
            .vertical = true,
            .inner = inner,
            .box_rows = slots * pitch + 2,
            .box_cols = inner + 4,
            .text_left = 2 + inner - text_cells,
            .limit = max_chars,
        };
    }

    /// Where in the page's side margins the dialog goes, the margin on
    /// the bubble's side first, or null when neither takes it -- including
    /// when the page fills the window's width and there are no margins.
    ///
    /// A dialog too wide for a margin is re-shaped to fit if it can
    /// (`marginLimit`), and `shape` is swapped for the one that fit: the
    /// whole point is that it covers nothing, and a re-wrap is cheap.
    fn fitMargin(self: *const Ui, joined: []const u8, bubble: place.Rect, shape: *DialogShape) !?place.Spot {
        const view = self.pageView();
        const page_col = @as(i64, @intCast(self.layout.col)) - @as(i64, @intCast(self.pan.col));
        const m = place.margins(view, page_col, self.layout.cols);
        for (place.marginOrder(page_col, self.layout.cols, bubble)) |side| {
            if (place.inMargin(m, side, view, bubble.row, shape.box_rows, shape.box_cols)) |spot| return spot;
            const limit = self.marginLimit(shape.*, m.width(side)) orelse continue;
            const alt = try self.shapeDialog(joined, shape.vertical, limit);
            if (place.inMargin(m, side, view, bubble.row, alt.box_rows, alt.box_cols)) |spot| {
                self.alloc.free(shape.lines);
                shape.* = alt;
                return spot;
            }
            self.alloc.free(alt.lines);
        }
        return null;
    }

    /// The wrap limit that might make `shape` fit a margin `width` cells
    /// wide, or null when none would or it is the limit already tried.
    /// A vertical dialog gets fewer, taller columns -- as tall as the
    /// window allows. A horizontal one wraps to the margin's width, but
    /// only into a margin of at least `place.min_margin_cols` and only if
    /// that still leaves a few characters a line; anything narrower reads
    /// worse than a panel over the page.
    fn marginLimit(self: *const Ui, shape: DialogShape, width: usize) ?usize {
        if (shape.vertical) {
            const tallest = self.tallestColumn();
            return if (tallest > shape.limit) tallest else null;
        }
        if (width < place.min_margin_cols) return null;
        const cols = (width - 4) / glyphwire.scaledPitch(self.ocr_scale);
        if (cols < margin_min_text_cols or cols >= shape.limit) return null;
        return cols;
    }

    /// Fewest display columns a horizontal dialog is re-wrapped to for a
    /// margin: three Japanese characters a line.
    const margin_min_text_cols: usize = 6;

    /// Draws a horizontal dialog shaped by `shapeHorizontal` at `at`.
    fn drawHorizontalDialog(self: *Ui, o: *const Ocr, shape: DialogShape, at: place.Spot) !void {
        const pitch = o.pitch;
        const inner = shape.inner;
        const interior = inner + 2;

        var b = self.client.batch();
        defer b.deinit();

        try b.setLayerSize(self.dialog_layer, shape.box_cols, shape.box_rows);
        try b.setLayerCellPosition(self.dialog_layer, at.row, at.col);
        try b.clear(.{ .layer = self.dialog_layer });
        try b.setLayerSelectionFlow(self.dialog_layer, .{});

        // Allocated rather than a fixed buffer: a scaled dialog is up to
        // the window's width, which has no fixed ceiling.
        const h_line = try repeatAlloc(self.alloc, box_h, interior);
        defer self.alloc.free(h_line);

        try chromeAt(&b, self.dialog_layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.dialog_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.dialog_layer, box_tr, fg_dialog_border, bg_dialog);

        // Each text row is written as border, pad, text, pad-to-width,
        // border -- one run per piece, all with the panel's background, so
        // the row is opaque from edge to edge however short the text is.
        // The pad is measured in *display* columns because Japanese sets
        // two cells per character (`mokuro.displayWidth`).
        // The text is clipped and padded to the interior by the host
        // (`max_cols` + `pad`, in display columns, so CJK can't overrun
        // the border). A scaled row's extra rows below carry only their
        // border cells: the glyph's own fill already paints the rest.
        // Study mode underlines the bubble's unfamiliar words; the spans
        // live only until the batch is sent.
        var span_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer span_arena.deinit();
        const toks = self.studyTokens();
        for (shape.lines, 0..) |line, i| {
            const row = 1 + i * pitch;
            try chromeAt(&b, self.dialog_layer, row, 0, box_v_pad, fg_dialog_border, bg_dialog);
            const opts: glyphwire.Client.TextOpts = .{
                .layer = self.dialog_layer,
                .row = row,
                .col = 2,
                .fg = fg_dialog,
                .bg = bg_dialog,
                .scale = self.ocr_scale,
                .max_cols = inner,
                .pad = true,
            };
            if (toks.len > 0) {
                try b.writeSpans(try self.studySpans(span_arena.allocator(), toks, o.text.joined, line), opts);
            } else {
                try b.writeText(line, opts);
            }
            try chromeAt(&b, self.dialog_layer, row, inner + 2, pad_box_v, fg_dialog_border, bg_dialog);
            for (1..pitch) |k| {
                try chromeAt(&b, self.dialog_layer, row + k, 0, box_v_pad, fg_dialog_border, bg_dialog);
                try chromeAt(&b, self.dialog_layer, row + k, inner + 2, pad_box_v, fg_dialog_border, bg_dialog);
            }
        }

        try self.finishDialog(&b, o, shape, h_line);
    }

    /// Draws a vertical dialog shaped by `shapeVertical` at `at`: read
    /// top to bottom and right to left, one character a slot.
    ///
    /// The dialog layer's `selection_flow` is told the column grid, so
    /// the host tints and copies down the columns instead of across the
    /// rows. Punctuation and brackets are drawn as their vertical forms
    /// (`mokuro.verticalForm`), each written with the original as its
    /// `copy_text`, so Ctrl+Shift+C still copies 。 and never ︒. Lookups
    /// and Anki never see the forms at all: they read `joined`.
    fn drawVerticalDialog(self: *Ui, o: *const Ocr, shape: DialogShape, at: place.Spot) !void {
        const pitch = o.pitch;
        const col_cells = 2 * pitch;
        const inner = shape.inner;
        const cols = shape.lines;

        var b = self.client.batch();
        defer b.deinit();

        try b.setLayerSize(self.dialog_layer, shape.box_cols, shape.box_rows);
        try b.setLayerCellPosition(self.dialog_layer, at.row, at.col);
        // Filled rather than cleared to transparent: a short column
        // leaves slots no glyph paints, which would otherwise be holes.
        try b.clear(.{ .layer = self.dialog_layer, .bg = bg_dialog });
        try b.setLayerSelectionFlow(self.dialog_layer, .{ .mode = .vertical_rl, .column_cols = col_cells, .origin_col = shape.text_left });

        const h_line = try repeatAlloc(self.alloc, box_h, inner + 2);
        defer self.alloc.free(h_line);
        try chromeAt(&b, self.dialog_layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.dialog_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.dialog_layer, box_tr, fg_dialog_border, bg_dialog);
        for (1..shape.box_rows - 1) |row| {
            try chromeAt(&b, self.dialog_layer, row, 0, box_v_pad, fg_dialog_border, bg_dialog);
            try chromeAt(&b, self.dialog_layer, row, inner + 2, pad_box_v, fg_dialog_border, bg_dialog);
        }

        // Study mode colours the unfamiliar words' characters -- an
        // underline means nothing down a column.
        const toks = self.studyTokens();
        // One write per character: each sits on its own row.
        for (cols, 0..) |column, k| {
            const x = shape.text_left + (cols.len - 1 - k) * col_cells;
            const base = mokuro.rowOffset(o.text.joined, column);
            var i: usize = 0;
            var slot: usize = 0;
            while (i < column.len) : (slot += 1) {
                const end = mokuro.charEnd(column, i);
                const ch = column[i..end];
                const fg = self.studyColorAt(toks, base + i) orelse fg_dialog;
                i = end;
                const cp = std.unicode.utf8Decode(ch) catch 0xFFFD;
                const form = mokuro.verticalForm(cp);
                // A narrow character (Latin, a digit) fills half a
                // column; set it as near the middle as whole cells allow.
                const nudge: usize = if (glyphwire.codepointWidth(cp) < 2) pitch / 2 else 0;
                try b.writeText(form orelse ch, .{
                    .layer = self.dialog_layer,
                    .row = 1 + slot * pitch,
                    .col = x + nudge,
                    .fg = fg,
                    .bg = bg_dialog,
                    .scale = self.ocr_scale,
                    .copy_text = if (form != null) ch else null,
                });
            }
        }

        try self.finishDialog(&b, o, shape, h_line);
    }

    // -- study mode -------------------------------------------------------

    /// The open bubble's words, when study mode is on and there is a
    /// dictionary to scan with; empty otherwise. Scanned once per bubble
    /// (`Study.tokens`), so redraws cost nothing.
    pub fn studyTokens(self: *Ui) []const learn.Token {
        if (!self.studying) return &.{};
        const s = if (self.study) |*st| st else return &.{};
        const d = &(self.dict orelse return &.{});
        const o = &(self.ocr orelse return &.{});
        if (o.text.joined.len == 0) return &.{};
        return s.tokens(d, if (self.freq) |*f| f else null, o.text.joined);
    }

    /// The colour study mode marks byte `at` of the bubble's text with:
    /// an unfamiliar word's, a shaky one's, or null for a known word or
    /// anything that isn't a word.
    fn studyColorAt(self: *const Ui, toks: []const learn.Token, at: usize) ?glyphwire.Color {
        const s = if (self.study) |*st| st else return null;
        for (toks) |t| {
            if (at < t.start) return null;
            if (at >= t.start + t.len) continue;
            return switch (s.status(t)) {
                .unknown => ul_unknown,
                .learning => ul_learning,
                .known => null,
            };
        }
        return null;
    }

    /// `line` (a row of the dialog, a slice of `joined`) cut into spans,
    /// with the words that aren't known underlined: a squiggle under one
    /// never handled, a dotted line under one that has needed help.
    fn studySpans(
        self: *const Ui,
        a: std.mem.Allocator,
        toks: []const learn.Token,
        joined: []const u8,
        line: []const u8,
    ) ![]const glyphwire.Client.Span {
        // Only called with tokens, which only come from a `Study`.
        const s = &self.study.?;
        const base = mokuro.rowOffset(joined, line);
        var spans: std.ArrayList(glyphwire.Client.Span) = .empty;
        var at: usize = 0;
        for (toks) |t| {
            const status = s.status(t);
            if (status == .known) continue;
            const from = @max(t.start, base);
            const to = @min(t.start + t.len, base + line.len);
            if (from >= to) continue;
            if (from - base > at) try spans.append(a, .{ .text = line[at .. from - base] });
            try spans.append(a, .{
                .text = line[from - base .. to - base],
                .underline = if (status == .unknown) .curly else .dotted,
                .underline_color = if (status == .unknown) ul_unknown else ul_learning,
            });
            at = to - base;
        }
        if (at < line.len) try spans.append(a, .{ .text = line[at..] });
        return spans.items;
    }

    /// The learner-log event for something that happened in the open
    /// bubble: `ev` with the book, page, block and bubble text filled in.
    pub fn bubbleEvent(self: *const Ui, ev: learn.Event) learn.Event {
        var e = ev;
        e.book = ai.bookTitle(self.book.path);
        e.page = @intCast(self.page + 1);
        if (self.ocr) |o| {
            if (o.at) |at| if (at < o.order.items.len) {
                e.block = @intCast(o.order.items[at]);
            };
            if (o.text.joined.len > 0) e.text = o.text.joined;
        }
        return e;
    }

    /// `L`: study mode on or off. The dialog redraws with (or without)
    /// its underlines.
    fn toggleStudy(self: *Ui) void {
        self.studying = !self.studying;
        self.dialog_dirty = true;
        self.status_dirty = true;
        if (self.studying and self.study == null) {
            self.setMessage("study mode on, but the learner log is off (learn = false)", .{});
        } else if (self.studying and self.dict == null) {
            self.setMessage("study mode on -- set a dictionary to see unfamiliar words", .{});
        } else {
            self.setMessage("study mode {s}", .{if (self.studying) "on" else "off"});
        }
    }

    /// `K` / `U`: the lookup panel's word is known / not known.
    fn markLookup(self: *Ui, known: bool) void {
        const s = if (self.study) |*st| st else {
            self.setMessage("the learner log is off (learn = false)", .{});
            self.status_dirty = true;
            return;
        };
        const lk = self.lookup orelse {
            self.setMessage("look a word up first, then mark it", .{});
            self.status_dirty = true;
            return;
        };
        const term = lk.current().entry.term;
        const key = learn.vocabKey(self.alloc, term) catch return;
        defer self.alloc.free(key);
        s.record(self.bubbleEvent(.{ .id = "", .ts = 0, .device = "", .kind = .mark, .item = key, .known = known }));
        self.setMessage("{s} marked {s}", .{ term, if (known) "known" else "not known" });
        self.status_dirty = true;
        self.dialog_dirty = true;
    }

    /// A dictionary lookup just landed: the reader needed help with the
    /// best hit's word and the conjugation that reached it.
    pub fn recordLookup(self: *Ui, match: *const dict_mod.Match) void {
        const s = if (self.study) |*st| st else return;
        const hit = match.hits[match.groups[0].primary];
        const key = learn.vocabKey(self.alloc, hit.entry.term) catch return;
        defer self.alloc.free(key);
        const grammar = learn.reasonKeys(self.alloc, hit.reason) catch return;
        defer learn.freeKeys(self.alloc, grammar);
        s.record(self.bubbleEvent(.{ .id = "", .ts = 0, .device = "", .kind = .lookup, .item = key, .grammar = grammar }));
        if (self.studying) self.dialog_dirty = true;
    }

    /// `1`..`4` on an open quiz: records the answer and reveals every
    /// choice's verdict.
    fn chooseQuiz(self: *Ui, choice: usize) void {
        const panel = &(self.ai orelse return);
        const qv = switch (panel.phase) {
            .quiz => |*q| q,
            else => return,
        };
        if (qv.picked != null or choice >= qv.q.choices.len) return;
        qv.picked = choice;
        self.side_dirty = true;
        if (self.study) |*s| {
            var tag_buf: [1][]const u8 = undefined;
            s.record(self.bubbleEvent(quiz_mod.answerEvent(&qv.q, choice, &tag_buf)));
            self.dialog_dirty = true;
        }
    }

    /// The bottom border (with the AI tag), the fade, and the reveal --
    /// shared by both layouts, and sent with the rest of the panel so the
    /// layer's first visible frame is already the finished panel (see
    /// `setHelp` for the same trick).
    fn finishDialog(self: *Ui, b: *glyphwire.Client.Batch, o: *const Ocr, shape: DialogShape, h_line: []const u8) !void {
        try chromeAt(b, self.dialog_layer, shape.box_rows - 1, 0, box_bl, fg_dialog_border, bg_dialog);
        try chromeOn(b, self.dialog_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(b, self.dialog_layer, box_br, fg_dialog_border, bg_dialog);
        if (o.ai_tag) |tag| try chromeAt(b, self.dialog_layer, shape.box_rows - 1, tag.col, ai_tag, fg_lookup_term, bg_dialog);

        try b.setLayerOpacity(self.dialog_layer, if (o.peeking) self.conf.ocr_peek else 1.0);
        try b.setLayerVisible(self.dialog_layer, true);

        var results = try b.send();
        results.deinit();
    }

    /// One row of a side panel before it is laid out. A `scale`d row is
    /// `scaledPitch(scale)` cells tall and each of its display columns
    /// that many cells wide (see `core.TextScale`).
    pub const PanelLine = struct {
        text: []const u8,
        fg: glyphwire.Color = fg_dialog,
        scale: glyphwire.TextScale = .x1,
        /// When set, drawn instead of `text` -- the same characters in
        /// several styles (a ribbon with tag badges). `text` still sizes
        /// the panel.
        spans: []const glyphwire.Client.Span = &.{},
    };

    /// One run of a badged ribbon: text, with a background when it is a
    /// tag badge.
    pub const RibbonPiece = struct {
        text: []const u8,
        bg: ?glyphwire.Color = null,
    };

    /// `pieces` run together and wrapped to `cols`, each row carrying the
    /// spans that colour its badges. Wraps on the plain text, so a badge
    /// can only break where its label has a space -- and the labels that
    /// have one (Jitendex's "old kanji form") use no-break spaces.
    pub fn ribbonLines(a: std.mem.Allocator, pieces: []const RibbonPiece, cols: usize) ![]const PanelLine {
        var text: std.ArrayList(u8) = .empty;
        const Mark = struct { start: usize, end: usize, bg: ?glyphwire.Color };
        var marks: std.ArrayList(Mark) = .empty;
        for (pieces) |p| {
            const start = text.items.len;
            try text.appendSlice(a, p.text);
            try marks.append(a, .{ .start = start, .end = text.items.len, .bg = p.bg });
        }

        var lines: std.ArrayList(PanelLine) = .empty;
        for (try mokuro.wrap(a, text.items, cols)) |row| {
            // `wrap` hands back slices of `text`, so a row's offset into it
            // is where its spans start.
            const from = @intFromPtr(row.ptr) - @intFromPtr(text.items.ptr);
            const to = from + row.len;
            var spans: std.ArrayList(glyphwire.Client.Span) = .empty;
            for (marks.items) |m| {
                const s = @max(m.start, from);
                const e = @min(m.end, to);
                if (s >= e) continue;
                try spans.append(a, .{ .text = text.items[s..e], .bg = m.bg, .fg = if (m.bg != null) fg_tag else null });
            }
            try lines.append(a, .{ .text = row, .spans = spans.items });
        }
        return lines.items;
    }

    /// A run of a side panel's content rows that must stay on screen: the
    /// focused dictionary entry, so `]`/`[` scroll the list to it instead of
    /// moving a selection out of view. In *cells*, not `PanelLine`s, since a
    /// scaled line is several cells tall.
    pub const Reveal = struct {
        row: usize,
        rows: usize,
    };

    /// Widest an AI answer's panel wraps to. Wider than the dictionary
    /// panel's `ocr_dialog_cols`: the answer is English prose, which reads
    /// badly in a 36-column ribbon.
    pub const ai_panel_cols: usize = 64;

    /// Shortest a side panel is squeezed to before it gives up on staying
    /// clear of the OCR dialog and covers it instead (`placeSide`).
    const side_min_rows: usize = 5;

    /// Draws whichever side panel is up -- the AI panel if there is one,
    /// else the dictionary lookup -- or hides the slot.
    fn renderSide(self: *Ui) !void {
        self.side_dirty = false;
        if (self.card) |cd| {
            if (cd.phase == .crop) return self.hideSide();
            return cardedit.renderCard(self);
        }
        if (self.ai != null) return aipanel.renderAi(self);
        return dictpanel.renderLookup(self);
    }

    pub fn hideSide(self: *Ui) !void {
        self.side_rect = .{};
        self.side_max_scroll = 0;
        try self.client.setLayerVisible(self.dict_layer, false);
    }

    /// The wrap cap for a side panel's text: `cap` display columns, but
    /// never wider than the window leaves room for.
    pub fn sideInnerMax(self: *const Ui, cap: usize) usize {
        return @max(@min(cap, self.win.cols -| 4), 8);
    }

    /// Wraps `text` paragraph by paragraph -- `mokuro.wrap` knows nothing
    /// of newlines -- keeping a blank line wherever the text has one.
    pub fn appendWrapped(a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), text: []const u8, width: usize, fg: glyphwire.Color) !void {
        var paras = std.mem.splitScalar(u8, text, '\n');
        while (paras.next()) |para| {
            const rows = try mokuro.wrap(a, para, width);
            if (rows.len == 0) {
                try lines.append(a, .{ .text = "", .fg = fg });
                continue;
            }
            for (rows) |r| try lines.append(a, .{ .text = r, .fg = fg });
        }
    }

    /// Lays `lines` out as a bordered panel on `dict_layer`, placed by
    /// `placeSide`. The layer's grid holds the whole panel; when that is
    /// taller than the slot it gets, the *viewport* is the slot and the
    /// panel scrolls in the host's own scroll mode -- a grid bigger than
    /// its viewport is all it takes for the host to route the wheel to it
    /// and draw its scrollbar, exactly as for the page layer.
    ///
    /// `inner_cap` bounds the interior width; the panel is otherwise sized
    /// to its widest line.
    pub fn drawSidePanel(self: *Ui, lines: []const PanelLine, inner_cap: usize, reveal: ?Reveal) !void {
        var inner: usize = 1;
        var content_rows: usize = 0;
        for (lines) |l| {
            const p = glyphwire.scaledPitch(l.scale);
            inner = @max(inner, mokuro.displayWidth(l.text) * p);
            content_rows += p;
        }
        inner = @min(inner, inner_cap);
        const interior = inner + 2;
        const box_cols = interior + 2;
        const box_rows = content_rows + 2;

        const slot = self.placeSide(box_rows, box_cols);
        self.side_max_scroll = box_rows - slot.rows;
        if (self.side_reset_scroll) {
            self.side_scroll = 0;
            self.side_reset_scroll = false;
        }
        self.side_scroll = @min(self.side_scroll, self.side_max_scroll);
        // Scroll only as far as it takes to bring `reveal` into view, and
        // prefer showing its top when it is taller than the slot -- a long
        // entry should start at its headword, not end at its last sense.
        if (reveal) |r| {
            // +1 for the top border row, which scrolls with the content.
            const top = r.row + 1;
            const bottom = top + r.rows;
            if (top < self.side_scroll) self.side_scroll = top;
            if (bottom > self.side_scroll + slot.rows)
                self.side_scroll = @min(bottom - slot.rows, top);
            self.side_scroll = @min(self.side_scroll, self.side_max_scroll);
        }
        self.side_rect = .{ .row = slot.row, .col = slot.col, .rows = slot.rows, .cols = box_cols };

        const layer = self.dict_layer;
        var b = self.client.batch();
        defer b.deinit();

        try b.setLayerSize(layer, box_cols, box_rows);
        try b.setLayerViewport(layer, box_cols, slot.rows);
        try b.setLayerScrollbars(layer, self.side_max_scroll > 0, false);
        try b.setLayerScrollOffset(layer, self.side_scroll, 0);
        try b.setLayerCellPosition(layer, slot.row, slot.col);
        try b.clear(.{ .layer = layer });

        const h_line = try repeatAlloc(self.alloc, box_h, interior);
        defer self.alloc.free(h_line);

        try chromeAt(&b, layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, layer, box_tr, fg_dialog_border, bg_dialog);

        var row: usize = 1;
        for (lines) |l| {
            const p = glyphwire.scaledPitch(l.scale);
            try writePanelRow(&b, layer, row, l, inner);
            // The rows a scaled glyph draws down into carry only their
            // border cells; its own fill paints the rest.
            for (1..p) |k| {
                try chromeAt(&b, layer, row + k, 0, box_v_pad, fg_dialog_border, bg_dialog);
                try chromeAt(&b, layer, row + k, inner + 2, pad_box_v, fg_dialog_border, bg_dialog);
            }
            row += p;
        }

        try chromeAt(&b, layer, box_rows - 1, 0, box_bl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, layer, box_br, fg_dialog_border, bg_dialog);

        try b.setLayerOpacity(layer, if (self.ocr) |o| (if (o.peeking) self.conf.ocr_peek else 1.0) else 1.0);
        try b.setLayerVisible(layer, true);

        var results = try b.send();
        results.deinit();
    }

    /// Where a side panel `rows` x `cols` goes, and how many rows of it
    /// are visible. Beside a tall, narrow dialog (vertical, or in a
    /// margin) -- right of it, else left -- when either side has the
    /// width (`place.beside`). Otherwise below the OCR dialog when it
    /// fits, above when that fits instead, left-aligned with the dialog
    /// and always wholly on screen; a panel that fits neither side takes
    /// whichever side is bigger and scrolls, and only when neither side
    /// has even `side_min_rows` does it give up and cover the dialog
    /// (`place.stacked`).
    fn placeSide(self: *const Ui, rows: usize, cols: usize) place.Slot {
        const view = self.pageView();
        const o = self.ocr orelse return place.stacked(view, .{ .row = 0, .col = 0, .rows = 0 }, 0, rows, cols, side_min_rows);
        const anchor: place.Slot = .{ .row = o.rect.row, .col = o.rect.col, .rows = o.rect.rows };
        // A vertical dialog, or one squeezed into a margin, is tall and
        // narrow: under it there's rarely room, beside it usually is.
        if (o.at != null and (o.text.vertical or o.in_margin)) {
            if (place.beside(view, anchor, o.rect.cols, rows, cols)) |slot| return slot;
        }
        return place.stacked(view, anchor, o.rect.rows, rows, cols, side_min_rows);
    }

    fn renderStatus(self: *Ui) !void {
        self.status_dirty = false;
        const c = self.client;

        try c.setLayerSize(self.status_layer, self.win.cols, status_rows);
        try c.setLayerCellPosition(self.status_layer, self.win.rows -| status_rows, 0);

        // Lay the band down first, then write the three groups over it.
        // `clear` resets a cell to the *default* style, not to a chosen
        // colour, so without this the gaps between the groups would be
        // transparent and the backdrop would show through -- a status
        // bar in three islands rather than one strip.
        var blanks_buf: [512]u8 = undefined;
        const band_len = @min(self.win.cols, blanks_buf.len);
        @memset(blanks_buf[0..band_len], ' ');
        try c.setCursor(0, 0, .{ .layer = self.status_layer });
        try c.writeText(blanks_buf[0..band_len], .{ .layer = self.status_layer, .fg = fg_status, .bg = bg_status });
        try c.setCursor(0, 0, .{ .layer = self.status_layer });

        var buf: [512]u8 = undefined;

        // Left: where you are in the book, and which way it pages.
        const left = std.fmt.bufPrint(&buf, " {d}/{d} {s} ", .{
            self.page + 1,
            self.book.count(),
            self.direction.label(),
        }) catch " ";
        try c.writeText(left, .{ .layer = self.status_layer, .fg = fg_status, .bg = bg_status });

        // Middle: the goto prompt while it's open, else the page's own
        // name, else whatever went wrong.
        switch (self.pending) {
            .goto_prompt => |prompt| {
                const text = std.fmt.bufPrint(&buf, ":{s}_ ", .{prompt.items}) catch ":";
                try c.writeText(text, .{ .layer = self.status_layer, .fg = fg_warn, .bg = bg_status });
            },
            .search_prompt => |prompt| {
                const text = std.fmt.bufPrint(&buf, "/{s}_ ", .{prompt.items}) catch "/";
                try c.writeText(text, .{ .layer = self.status_layer, .fg = fg_warn, .bg = bg_status });
            },
            else => if (cardedit.cropping(self)) {
                try c.writeText(crop_hint, .{ .layer = self.status_layer, .fg = fg_warn, .bg = bg_status });
            } else if (self.message.text()) |m| {
                try c.writeText(m, .{ .layer = self.status_layer, .fg = fg_warn, .bg = bg_status });
            } else {
                const name = self.book.pages.items[@min(self.page, self.book.count() -| 1)].name;
                try c.writeText(name, .{ .layer = self.status_layer, .fg = fg_dim, .bg = bg_status });
            },
        }

        // Right: the OCR marker (only for a book that has any), then the
        // sizing mode and, when it isn't a plain fit, the factor -- "fit"
        // alone says everything, "1:1 100%" does not.
        var ocr_buf: [32]u8 = undefined;
        const ocr_label: []const u8 = if (self.ocr) |o| blk: {
            const n = o.order.items.len;
            if (n == 0) break :blk "  ocr -";
            // 1-based, like the page counter next to it; 0 while the
            // dialog is closed, which reads as "none of the 5 open".
            const at = if (o.at) |i| i + 1 else 0;
            const layout: []const u8 = switch (self.ocr_layout) {
                .auto => "",
                .vertical => " vert",
                .horizontal => " horz",
            };
            break :blk std.fmt.bufPrint(&ocr_buf, "  ocr {d}/{d}{s}", .{ at, n, layout }) catch "  ocr";
        } else "";
        const right = std.fmt.bufPrint(&buf, "{s}{s}  {s} {d:.0}%  ? help ", .{
            if (self.studying) "  study" else "",
            ocr_label,
            self.mode.label(),
            self.layout.scale * 100,
        }) catch "";
        const at: usize = self.win.cols -| right.len;
        try c.setCursor(0, at, .{ .layer = self.status_layer });
        try c.writeText(right, .{ .layer = self.status_layer, .fg = fg_status, .bg = bg_status });

        if (self.help_visible) try self.renderHelp();
    }

    /// Wide enough for the longest line below plus the box's two border
    /// columns and the one-column inset the text is drawn at -- a line
    /// that doesn't fit wraps onto the next one and eats it. `help_rows`
    /// is derived rather than written down for the same reason.
    const help_cols: usize = 54;
    const help_rows: usize = help_lines.len + 2;

    /// Cells between the two border columns -- where the border corners
    /// and the padded interior line share the row.
    const help_interior: usize = help_cols - 2;

    const help_lines = [_][]const u8{
        "  gw-read",
        "",
        "  space / page_down    next page",
        "  backspace / page_up  previous page",
        "  left / right         turn, or pan when zoomed",
        "  h j k l              pan",
        "  ] / [                jump 5 pages",
        "  g g / G              first / last page",
        "  :  <digits> enter    go to page",
        "",
        "  f / w / t / 1        fit / width / height / 1:1",
        "  + / -                zoom in / out",
        "  d                    flip reading direction",
        "",
        "  mokuro OCR (when the book has a .mokuro file)",
        "  click a bubble       show its text",
        "  tab / shift-tab      next / previous bubble",
        "  o                    outline every text region",
        "  v                    text: auto / vertical / horiz.",
        "  z (hold)             fade the dialog to see the page",
        "  \\                    hide the dialog",
        "  S                    cycle the dialog's text size",
        "  click a word         dictionary lookup",
        "  /  <text> enter      search the dictionary",
        "  ] / [                focus the next / previous match",
        "  s                    cycle the lookup title size",
        "  a                    AI translation of the bubble",
        "  i                    ask a follow-up about it",
        "  c                    Anki card from the lookup / AI",
        "  e (on the card)      edit its text, span and fields",
        "  b                    bookmark the bubble (and word)",
        "  B                    the book's bookmarks",
        "  page_up / page_down  scroll a long lookup / answer",
        "  escape               close the dialog",
        "",
        "  study mode",
        "  L                    on / off: underline new words",
        "  a                    quiz first, then a again for AI",
        "  1 - 4                pick a quiz answer",
        "  K / U                mark the looked-up word known / not",
        "",
        "  ? toggle this   q quit",
    };

    pub const box_tl = "\u{250c}";
    pub const box_tr = "\u{2510}";
    pub const box_bl = "\u{2514}";
    pub const box_br = "\u{2518}";
    pub const box_h = "\u{2500}";
    const box_v = "\u{2502}";
    /// A text row's left and right edges: the border plus its one-cell
    /// pad, written as one chrome run so the pad is unselectable too and
    /// a wrapped selection's tint starts at the text, not the pad.
    const box_v_pad = box_v ++ " ";
    const pad_box_v = " " ++ box_v;

    /// `s` repeated `n` times into `buf` (sized by the caller for exactly
    /// that many copies) -- used to draw a solid horizontal border run
    /// without a `zig 0.17` `**` repeat operator, which no longer exists.
    pub fn repeatInto(buf: []u8, s: []const u8, n: usize) []const u8 {
        var i: usize = 0;
        while (i < n) : (i += 1) @memcpy(buf[i * s.len ..][0 .. s.len], s);
        return buf[0 .. n * s.len];
    }

    /// `repeatInto`, into a caller-freed allocation -- for a border whose
    /// width follows the window rather than a config cap.
    pub fn repeatAlloc(alloc: std.mem.Allocator, s: []const u8, n: usize) ![]u8 {
        const buf = try alloc.alloc(u8, n * s.len);
        _ = repeatInto(buf, s, n);
        return buf;
    }

    /// The OCR dialog's clickable AI tag, drawn into its bottom border
    /// when `ai_lookup` is on. Names the key that does the same thing.
    const ai_tag = " a:AI ";

    /// Panel chrome (border, pad, the AI tag) on `layer` at `(row, col)`,
    /// queued on `b`. Written `selectable = false`, so a selection over
    /// the panel tints and copies only the text inside it
    /// (`core.Cell.selectable`).
    pub fn chromeAt(b: *glyphwire.Client.Batch, layer: glyphwire.LayerHandle, row: usize, col: usize, text: []const u8, fg: glyphwire.Color, bg: glyphwire.Color) !void {
        try b.writeText(text, .{ .layer = layer, .row = row, .col = col, .fg = fg, .bg = bg, .selectable = false });
    }

    /// `chromeAt` continuing from wherever the last write left the
    /// cursor.
    pub fn chromeOn(b: *glyphwire.Client.Batch, layer: glyphwire.LayerHandle, text: []const u8, fg: glyphwire.Color, bg: glyphwire.Color) !void {
        try b.writeText(text, .{ .layer = layer, .fg = fg, .bg = bg, .selectable = false });
    }

    /// One panel row -- border, text, border -- the piece every bordered
    /// panel repeats once per line. The text is clipped and padded to the
    /// interior by the host (`max_cols` + `pad`, in display columns, so a
    /// CJK line can't overrun the border); the one-cell pad either side is
    /// written with its border as chrome, so a selection skips it. A
    /// `scale`d row is still one write: the
    /// host advances each glyph by its scaled width and fills the cells
    /// it steps over, the rows below included (`core.TextScale`) -- the
    /// caller leaves those rows alone apart from their borders.
    pub fn writePanelRow(
        b: *glyphwire.Client.Batch,
        layer: glyphwire.LayerHandle,
        row: usize,
        line: PanelLine,
        inner: usize,
    ) !void {
        try chromeAt(b, layer, row, 0, box_v_pad, fg_dialog_border, bg_dialog);
        const opts: glyphwire.Client.TextOpts = .{
            .layer = layer,
            .row = row,
            .col = 2,
            .fg = line.fg,
            .bg = bg_dialog,
            .scale = line.scale,
            .max_cols = inner,
            .pad = true,
        };
        if (line.spans.len > 0) {
            try b.writeSpans(line.spans, opts);
        } else {
            try b.writeText(line.text, opts);
        }
        try chromeAt(b, layer, row, inner + 2, pad_box_v, fg_dialog_border, bg_dialog);
    }

    /// Queues the dialog's full redraw (border + every line) onto `b`
    /// rather than sending each piece as its own notification: a
    /// half-drawn dialog would otherwise be visible for a frame between
    /// round trips, which is what caused the flicker the character
    /// border replaced the old `draw_box` tiles with -- see `setHelp`, which folds
    /// the `visibility` flip into the same batch on open so the layer's
    /// very first visible frame is already the finished dialog.
    fn buildHelp(self: *Ui, b: *glyphwire.Client.Batch) !void {
        try b.setLayerCellPosition(self.help_layer, (self.win.rows -| help_rows) / 2, (self.win.cols -| help_cols) / 2);
        try b.clear(.{ .layer = self.help_layer });

        var h_buf: [help_interior * box_h.len]u8 = undefined;
        const h_line = repeatInto(&h_buf, box_h, help_interior);

        try chromeAt(b, self.help_layer, 0, 0, box_tl, fg_status, bg_status);
        try chromeOn(b, self.help_layer, h_line, fg_status, bg_status);
        try chromeOn(b, self.help_layer, box_tr, fg_status, bg_status);

        var line_buf: [help_interior]u8 = undefined;
        for (help_lines, 0..) |line, i| {
            const keep = @min(line.len, help_interior);
            @memcpy(line_buf[0..keep], line[0..keep]);
            @memset(line_buf[keep..], ' ');

            try chromeAt(b, self.help_layer, i + 1, 0, box_v, fg_status, bg_status);
            try b.writeText(&line_buf, .{ .layer = self.help_layer, .fg = fg_status, .bg = bg_status });
            try chromeOn(b, self.help_layer, box_v, fg_status, bg_status);
        }

        try chromeAt(b, self.help_layer, help_rows - 1, 0, box_bl, fg_status, bg_status);
        try chromeOn(b, self.help_layer, h_line, fg_status, bg_status);
        try chromeOn(b, self.help_layer, box_br, fg_status, bg_status);
    }

    /// Redraws the dialog in place -- e.g. `render()` keeping it current
    /// across a resize while it's already showing. `setHelp` handles the
    /// open/close transition itself rather than calling this.
    fn renderHelp(self: *Ui) !void {
        var b = self.client.batch();
        defer b.deinit();
        try self.buildHelp(&b);
        var results = try b.send();
        results.deinit();
    }

    /// Moves the viewport over the page. The marks and the crop box are
    /// rects on the page layer, so they move with it.
    fn applyPan(self: *Ui, row: usize, col: usize) void {
        self.pan = .{ .row = row, .col = col };
        self.client.setLayerScrollOffset(self.page_layer, row, col) catch {};
    }

    fn clampPan(self: *Ui) void {
        self.pan.row = @min(self.pan.row, self.layout.max_pan_row);
        self.pan.col = @min(self.pan.col, self.layout.max_pan_col);
    }

    pub fn setMessage(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        self.message.set(fmt, args);
    }

    pub fn clearMessage(self: *Ui) void {
        if (self.message.clear()) self.status_dirty = true;
    }

    // ── Input ───────────────────────────────────────────────────────────

    fn handleInput(self: *Ui, ev: glyphwire.Event) !void {
        switch (ev) {
            // Every physical keystroke is a press *and* a release; acting
            // on both would turn two pages per tap. The one exception is
            // the hold-to-peek key, which is *defined* by the release.
            .key => |k| if (k.pressed) try self.handleKey(k) else try self.handleKeyRelease(k.key),
            .text => |t| try self.handleText(t.text),
            .shutdown => self.quit = true,
            else => {},
        }
    }

    fn handleKey(self: *Ui, k: glyphwire.KeyEvent) !void {
        const key = k.key;
        self.clearMessage();

        // The goto prompt swallows everything but its own control keys,
        // so a digit typed into it doesn't also page the book.
        if (self.pending == .goto_prompt) {
            if (key == .enter or key == .kp_enter) return self.commitGoto();
            if (key == .escape) return self.cancelGoto();
            if (key == .backspace) {
                var prompt = &self.pending.goto_prompt;
                if (prompt.items.len > 0) _ = prompt.pop();
                self.status_dirty = true;
                return;
            }
            return;
        }

        // The search prompt likewise: Enter keeps its results up to move
        // through with `]`/`[`, Escape closes it and them.
        if (self.pending == .search_prompt) {
            if (key == .enter or key == .kp_enter) return self.commitSearch();
            if (key == .escape) return self.cancelSearch();
            if (key == .backspace) {
                var prompt = &self.pending.search_prompt;
                // A whole character, not its last byte.
                while (prompt.items.len > 0) {
                    const last = prompt.pop().?;
                    if (last & 0xC0 != 0x80) break;
                }
                self.searchPrompt();
            }
            return;
        }

        // The follow-up question field, likewise: its editing keys, Enter
        // to ask, Escape to drop it. PgUp/PgDn still scroll the panel so
        // the answer above can be reread while typing.
        if (aipanel.chatInput(self)) |field| {
            switch (field.handleKey(key, k.mods)) {
                .submit => return aipanel.submitFollowUp(self),
                .cancel => return aipanel.closeFollowUp(self),
                .moved, .edited => self.side_dirty = true,
                .ignored => if (key == .page_up) self.scrollSide(.up) else if (key == .page_down) self.scrollSide(.down),
            }
            return;
        }

        // The card editor's fields, likewise: see `editKey`.
        if (cardedit.cardEdit(self)) |ed| return cardedit.editKey(self, ed, k);

        // `gg` -- the second `g` arrives as its own keystroke, so the
        // first one only arms the prefix.
        if (self.pending == .goto_prefix) {
            self.pending = .none;
            if (key == .g) {
                self.goToPage(0);
                return;
            }
            // Anything else cancels the prefix and is handled normally.
        }

        const scope = self.keyScope();
        const action = self.keymaps.lookup(scope, key, k.mods) orelse return;
        return self.perform(scope, action);
    }

    /// Which `actions.Scope` the keyboard is in: the precedence the modes
    /// take over the page, see `actions.parentScope`.
    fn keyScope(self: *const Ui) actions.Scope {
        if (self.marks != null) return .marks;
        if (self.card != null) return .card;
        if (self.ai) |panel| if (panel.chat) |ch| if (ch.request != null) return .busy;
        if (self.ai) |panel| switch (panel.phase) {
            .confirm => return .confirm,
            .sending => return .busy,
            .quiz => |q| if (q.picked == null) return .quiz,
            else => {},
        };
        return .page;
    }

    /// Does what a bound key or typed character asked for. `scope` is the
    /// mode it was looked up in, which decides what the dialog actions
    /// (`accept`, `cancel`, ...) mean.
    fn perform(self: *Ui, scope: actions.Scope, action: actions.Action) !void {
        const step: i64 = @intCast(self.conf.pan_step);
        switch (action) {
            .none => {},

            .quit, .back => {
                if (self.help_visible) return self.setHelp(false);
                // Escape closes the OCR dialog before it quits; `q`
                // doesn't, so there is still a one-key way out with the
                // dialog up.
                if (action == .back) if (self.ocr) |o| if (o.at != null) return self.closeDialog();
                self.quit = true;
            },
            .toggleHelp => try self.setHelp(!self.help_visible),
            .gotoPage => self.startGoto(),
            .searchDict => try self.startSearch(),
            .goPrefix => self.pending = .goto_prefix,
            .nextPage => self.stepPage(1),
            .prevPage => self.stepPage(-1),
            // A side panel taller than its slot captures the page keys for
            // as long as it has somewhere to scroll -- the same "capture
            // while there's something to do" rule `]`/`[` follow for
            // lookup hits.
            .pageDown => if (self.side_max_scroll > 0) self.scrollSide(.down) else self.stepPage(1),
            .pageUp => if (self.side_max_scroll > 0) self.scrollSide(.up) else self.stepPage(-1),
            .firstPage => self.goToPage(0),
            .lastPage => self.goToPage(self.book.count() -| 1),
            // While the lookup panel lists more than one entry, `]`/`[`
            // move along that list instead of jumping pages.
            .jumpForward => if (dictpanel.lookupHits(self) > 1) dictpanel.cycleLookupHit(self, 1) else self.stepPage(@intCast(self.conf.jump_pages)),
            .jumpBack => if (dictpanel.lookupHits(self) > 1) dictpanel.cycleLookupHit(self, -1) else self.stepPage(-@as(i64, @intCast(self.conf.jump_pages))),
            .panLeft => self.panBy(0, -step),
            .panRight => self.panBy(0, step),
            .panUp => self.panBy(-step, 0),
            .panDown => self.panBy(step, 0),
            .panOrTurnLeft => if (self.layout.max_pan_col > 0) self.panBy(0, -step) else self.turn(.left),
            .panOrTurnRight => if (self.layout.max_pan_col > 0) self.panBy(0, step) else self.turn(.right),
            .panOrPageUp => if (self.layout.max_pan_row > 0) self.panBy(-step, 0) else self.stepPage(-1),
            .panOrPageDown => if (self.layout.max_pan_row > 0) self.panBy(step, 0) else self.stepPage(1),
            .fitScreen => self.setMode(.fit_screen),
            .fitWidth => self.setMode(.fit_width),
            .fitHeight => self.setMode(.fit_height),
            .naturalSize => self.setMode(.natural),
            .zoomIn => self.zoomBy(.in),
            .zoomOut => self.zoomBy(.out),
            .flipDirection => self.flipDirection(),
            .nextBlock => self.stepBlock(1),
            .prevBlock => self.stepBlock(-1),
            .toggleHints => self.toggleHints(),
            .cycleLayout => self.cycleLayout(),
            .peek => self.setPeek(true),
            .toggleDialogHidden => self.toggleDialogHidden(),
            .cycleDictScale => dictpanel.cycleDictTitleScale(self),
            .cycleOcrScale => self.cycleOcrScale(),
            .startCard => cardedit.startCard(self),
            .startAi => aipanel.startAi(self),
            .askFollowUp => aipanel.startFollowUp(self),
            .toggleStudy => self.toggleStudy(),
            .markKnown => self.markLookup(true),
            .markUnknown => self.markLookup(false),
            .toggleBookmark => bookmarkview.toggleBookmark(self),
            .showBookmarks => bookmarkview.showBookmarks(self),
            .markPrev => bookmarkview.moveMarkCursor(self, -1),
            .markNext => bookmarkview.moveMarkCursor(self, 1),
            .deleteMark => bookmarkview.deleteMarkAtCursor(self),
            .choose1 => self.chooseQuiz(0),
            .choose2 => self.chooseQuiz(1),
            .choose3 => self.chooseQuiz(2),
            .choose4 => self.chooseQuiz(3),

            .accept, .cancel, .recrop, .editCard, .nudgeLeft, .nudgeRight, .nudgeUp, .nudgeDown, .cropGrow, .cropShrink, .scrollPanelDown, .scrollPanelUp => switch (scope) {
                .card => try cardedit.performCard(self, action),
                .confirm => if (action == .accept) aipanel.confirmAi(self) else if (action == .cancel) aipanel.clearAi(self),
                .busy => if (action == .cancel) {
                    // A follow-up out cancels just that question; the
                    // translation and the earlier turns stay.
                    if (!aipanel.cancelFollowUp(self)) aipanel.clearAi(self);
                    self.setMessage("AI request cancelled", .{});
                    self.status_dirty = true;
                },
                .quiz => if (action == .cancel) aipanel.clearAi(self),
                .marks => if (action == .accept) bookmarkview.jumpToMark(self) else if (action == .cancel) bookmarkview.closeMarks(self),
                .page => {},
            },
        }
    }

    /// The release half of a keystroke. Only the hold-to-peek key cares:
    /// everything else acts on the press and ignores this. Matched on the
    /// key alone, since the modifiers may have changed while it was held.
    fn handleKeyRelease(self: *Ui, key: glyphwire.Key) !void {
        for (self.keymaps.table(.page).bindings.items) |b| {
            if (b.action == .peek and !b.chord.text and b.chord.key == key) {
                return self.setPeek(false);
            }
        }
    }

    /// `z` down / up: fade the dialog -- and the lookup panel, when one is
    /// open -- to `ocr_peek` and back. A held key repeats, so the
    /// redundant set is filtered here rather than sent down the wire
    /// dozens of times a second.
    fn setPeek(self: *Ui, on: bool) void {
        const o = &(self.ocr orelse return);
        if (o.at == null or o.peeking == on) return;
        o.peeking = on;
        // Straight to the wire rather than through `dialog_dirty` /
        // `side_dirty`: the panels' contents haven't changed, only how
        // they composite, and a full redraw per keypress would be a lot
        // of writes for a fade.
        const opacity: f32 = if (on) self.conf.ocr_peek else 1.0;
        self.client.setLayerOpacity(self.dialog_layer, opacity) catch {};
        if (self.lookup != null or self.ai != null) self.client.setLayerOpacity(self.dict_layer, opacity) catch {};
    }

    /// `\`: hide the dialog -- and the lookup panel, when one is open --
    /// outright, for when even a faded panel is in the way. A no-op with
    /// no dialog open -- there is nothing to hide, and silently arming
    /// the flag would make the *next* `Tab` open nothing.
    fn toggleDialogHidden(self: *Ui) void {
        const o = &(self.ocr orelse return);
        if (o.at == null) return;
        o.hidden = !o.hidden;
        self.dialog_dirty = true;
        if (self.lookup != null or self.ai != null) self.side_dirty = true;
    }

    /// `v`: auto -> vertical -> horizontal -> auto (`mokuro.Layout`).
    /// The open dialog redraws in the new layout; a lookup's highlight
    /// follows it there (`renderDialog` re-runs `highlightLookup`, whose
    /// span is a byte range and so means the same in either). A plain
    /// selection's cell points don't survive the move, so it goes.
    fn cycleLayout(self: *Ui) void {
        self.ocr_layout = self.ocr_layout.next();
        self.status_dirty = true;
        const o = &(self.ocr orelse return);
        if (o.at == null) return;
        if (self.lookup == null) self.client.clearSelection(self.dialog_layer) catch {};
        self.dialog_dirty = true;
    }

    /// `o`: outline every OCR region on the page.
    fn toggleHints(self: *Ui) void {
        const o = &(self.ocr orelse return);
        o.hints = !o.hints;
        self.hints_dirty = true;
        self.status_dirty = true;
    }

    /// Committed text input. Two jobs:
    ///
    /// 1. The digits of the goto prompt, and the search prompt's text.
    /// 2. Every **punctuation** command -- `:` `?` `+` `-` `[` `]`.
    ///
    /// Punctuation deliberately does *not* go through `handleKey`. A key
    /// event names the physical key, so `:` would have to be spelled
    /// "shift held and the `semicolon` key", which is only true on a US
    /// layout -- on a German one that key is `ö` and the colon is
    /// somewhere else entirely. `text` is the host's char-callback
    /// output, already resolved through the OS layout and any IME, so
    /// matching the character itself is both simpler and correct
    /// everywhere. Letters and named keys stay on `handleKey`, where the
    /// physical position *is* what's wanted (vim-style, same as zoe).
    fn handleText(self: *Ui, text: []const u8) !void {
        if (self.pending == .search_prompt) {
            try self.pending.search_prompt.appendSlice(self.alloc, text);
            self.searchPrompt();
            return;
        }
        if (self.pending == .goto_prompt) {
            var prompt = &self.pending.goto_prompt;
            for (text) |ch| {
                if (!std.ascii.isDigit(ch)) continue;
                // A page number longer than this isn't a page number.
                if (prompt.items.len >= 9) break;
                try prompt.append(self.alloc, ch);
            }
            self.status_dirty = true;
            return;
        }

        if (aipanel.chatInput(self)) |field| {
            if (try field.insert(self.alloc, text)) self.side_dirty = true;
            return;
        }
        if (cardedit.cardEdit(self)) |ed| {
            const before = try cardedit.sentenceBeforeEdit(self, ed);
            defer if (before) |b| self.alloc.free(b);
            if (try ed.fields[ed.focus].insert(self.alloc, text)) {
                self.side_dirty = true;
                if (before) |b| cardedit.sentenceEdited(self, ed, b);
            }
            return;
        }

        // The typed-character bindings (`?`, `:`, `]`, `+` ...), as the
        // keyboard layout produced them.
        const scope = self.keyScope();
        const action = self.keymaps.lookupText(scope, text) orelse return;
        return self.perform(scope, action);
    }

    /// A page turn expressed as a screen direction, resolved against the
    /// reading direction: in `rtl`, leftward is forward.
    fn turn(self: *Ui, side: enum { left, right }) void {
        const forward = switch (self.direction) {
            .rtl => side == .left,
            .ltr => side == .right,
        };
        self.stepPage(if (forward) 1 else -1);
    }

    fn panBy(self: *Ui, d_row: i64, d_col: i64) void {
        const row = zoom.clampPan(@as(i64, @intCast(self.pan.row)) + d_row, self.layout.max_pan_row);
        const col = zoom.clampPan(@as(i64, @intCast(self.pan.col)) + d_col, self.layout.max_pan_col);
        if (row == self.pan.row and col == self.pan.col) return;
        self.applyPan(row, col);
        self.status_dirty = true;
    }

    fn setMode(self: *Ui, mode: zoom.Mode) void {
        if (self.mode == mode) return;
        self.mode = mode;
        // Land at the page's reading edge, same as a page turn: switching
        // a manga page to fit-width should show its top *right*, which is
        // where the first panel is. A `+`/`-` zoom deliberately doesn't do
        // this -- stepping the magnification shouldn't also jump you
        // across the page you were looking at.
        self.pan = .{};
        self.pan_to_reading_edge = true;
        self.page_dirty = true;
    }

    fn zoomBy(self: *Ui, dir: enum { in, out }) void {
        // The first zoom step from a fit mode continues from the size
        // currently on screen (`free_scale` tracks it in `renderPage`).
        self.free_scale = zoom.step(self.free_scale, switch (dir) {
            .in => .in,
            .out => .out,
        }, self.conf.limits());
        self.mode = .free;
        self.page_dirty = true;
    }

    fn flipDirection(self: *Ui) void {
        self.direction = switch (self.direction) {
            .rtl => .ltr,
            .ltr => .rtl,
        };
        // `Tab` walks the bubbles the way the page reads, so the order
        // reverses with the direction. The open dialog closes with it: its
        // position was an index into the old order.
        if (self.ocr != null) {
            self.closeDialog();
            self.rebuildOcrOrder();
        }
        self.status_dirty = true;
    }

    /// Showing the dialog flips `visibility` and redraws it in the same
    /// batch, so the layer never turns visible with last render's stale
    /// content (or nothing at all) for a frame before the real content
    /// lands -- see `buildHelp`. Hiding it is just the one flip.
    fn setHelp(self: *Ui, visible: bool) !void {
        self.help_visible = visible;
        if (visible) {
            var b = self.client.batch();
            defer b.deinit();
            try b.setLayerVisible(self.help_layer, true);
            try self.buildHelp(&b);
            var results = try b.send();
            results.deinit();
        } else {
            try self.client.setLayerVisible(self.help_layer, false);
        }
        self.status_dirty = true;
    }

    /// `/`: the dictionary search prompt, starting from the word the
    /// lookup panel is about (so a word the lookup got wrong can be
    /// edited into one it gets right), searched as it's typed.
    fn startSearch(self: *Ui) !void {
        if (self.dict == null) {
            self.setMessage("no dictionary loaded", .{});
            self.status_dirty = true;
            return;
        }
        var query: std.ArrayList(u8) = .empty;
        errdefer query.deinit(self.alloc);
        try query.appendSlice(self.alloc, dictpanel.lookupText(self));
        self.pending = .{ .search_prompt = query };
        self.searchPrompt();
    }

    /// Searches for what the prompt holds now.
    fn searchPrompt(self: *Ui) void {
        self.status_dirty = true;
        const query = self.pending.search_prompt.items;
        if (std.mem.trim(u8, query, " ").len == 0) return;
        dictpanel.searchDict(self, query);
    }

    fn commitSearch(self: *Ui) void {
        const found = self.lookup != null;
        self.pending.search_prompt.deinit(self.alloc);
        self.pending = .none;
        if (!found) self.setMessage("nothing in the dictionary near that", .{});
        self.status_dirty = true;
    }

    fn cancelSearch(self: *Ui) void {
        self.pending.search_prompt.deinit(self.alloc);
        self.pending = .none;
        if (self.lookup) |lk| if (lk.searched) dictpanel.clearLookup(self);
        self.status_dirty = true;
    }

    fn startGoto(self: *Ui) void {
        self.pending = .{ .goto_prompt = .empty };
        self.status_dirty = true;
    }

    fn cancelGoto(self: *Ui) void {
        self.pending.goto_prompt.deinit(self.alloc);
        self.pending = .none;
        self.status_dirty = true;
    }

    fn commitGoto(self: *Ui) void {
        // Everything the message needs is read out *before* the prompt's
        // buffer is freed. `handleText` caps the entry at 9 digits, so
        // this can't truncate anything the user actually typed.
        var typed: [9]u8 = undefined;
        const entered = self.pending.goto_prompt.items;
        const len = @min(entered.len, typed.len);
        @memcpy(typed[0..len], entered[0..len]);
        const n = std.fmt.parseInt(usize, typed[0..len], 10) catch 0;

        self.pending.goto_prompt.deinit(self.alloc);
        self.pending = .none;

        if (n == 0 or n > self.book.count()) {
            self.setMessage("no page {s}", .{typed[0..len]});
            self.status_dirty = true;
            return;
        }
        // Pages are 1-based everywhere the reader shows them.
        self.goToPage(n - 1);
    }

    // ── Mouse ───────────────────────────────────────────────────────────

    fn handleMouseButton(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
        if (ev.button != .left) return;
        // The bookmark list is modal: a click anywhere closes it, and
        // goes no further.
        if (self.marks != null) {
            if (ev.pressed) bookmarkview.closeMarks(self);
            return;
        }
        // A card owns the button: the crop box takes the drag, and in the
        // preview a click on the page must not turn it or close the
        // dialog the card came from.
        if (self.card) |cd| if (cd.phase != .edit) return cardedit.handleCropButton(self, ev);

        if (ev.pressed) {
            // A press inside the open dialog selects its text rather than
            // panning the page behind it -- the reader's context is
            // client-owned, so glyphwire-host leaves the drag to us (see
            // `Selection.handleMouseSelection`), and this is the client
            // half of the same gesture. The selection lands on the dialog
            // layer, where the host's Ctrl+Shift+C finds it.
            if (self.dialogPoint(ev.cell)) |p| {
                self.text_drag = .{ .anchor = p, .active = p, .moved = false };
                self.client.setSelection(self.dialog_layer, p, p) catch {};
                return;
            }
            // A press on the side panel is reading it (or reaching for
            // its scrollbar), not a click on the page behind it -- which
            // would pan, turn the page, or close the dialog the panel
            // belongs to.
            if (self.onSidePanel(ev.cell)) return;
            // Editing a card: only the dialog's text means anything.
            if (self.card != null) return;
            self.drag = .{
                .cell = ev.cell,
                .pan_row = self.pan.row,
                .pan_col = self.pan.col,
                .moved = false,
            };
            return;
        }

        if (self.text_drag) |td| {
            self.text_drag = null;
            if (cardedit.cardEdit(self)) |ed| return cardedit.editSpanFromDialog(self, ed, td.anchor, td.active, td.moved);
            if (td.moved) {
                // A real selection: look up exactly what was dragged over
                // rather than guessing a word boundary, and leave the
                // selection as drawn so Ctrl+Shift+C still copies it.
                dictpanel.lookupSelection(self, td.anchor, td.active);
            } else if (self.onAiTag(td.anchor)) {
                // The ` a:AI ` tag: the same as pressing `a`. The zero-
                // width selection goes, but a highlighted lookup word
                // stays selected -- it is part of what gets asked about.
                if (self.lookup == null) self.client.clearSelection(self.dialog_layer) catch {};
                aipanel.startAi(self);
            } else {
                // A click inside the dialog that never moved isn't a
                // selection; drop the zero-width one so it doesn't sit
                // there tinting a cell -- and try it as a word lookup
                // instead.
                self.client.clearSelection(self.dialog_layer) catch {};
                dictpanel.wordLookupAt(self, td.anchor);
            }
            return;
        }

        const started = self.drag orelse return;
        self.drag = null;
        // A release that never moved is a click, not a drag: click the
        // near half of the window to go back, the far half to go on --
        // the gesture every comic reader has, and direction-aware for the
        // same reason the arrow keys are.
        if (started.moved) return;
        self.clearMessage();

        // ...unless it landed on a bubble, which opens that bubble's text
        // instead. A click that misses every bubble while the dialog is up
        // *closes* it and stops there: having just been reading a bubble,
        // "get this out of the way" is far likelier to be what was meant
        // than "and also turn the page".
        if (self.blockAtCell(ev.cell)) |at| return self.showBlock(at);
        if (self.ocr) |o| {
            if (o.at != null) return self.closeDialog();
        }
        self.turn(if (ev.cell.col * 2 < self.win.cols) .left else .right);
    }

    /// Position in reading order of the OCR block under window cell
    /// `cell`, or null when there isn't one (no OCR, no page entry, or a
    /// click that missed every bubble).
    fn blockAtCell(self: *const Ui, cell: glyphwire.CellPos) ?usize {
        const o = &(self.ocr orelse return null);
        const page = o.page orelse return null;
        const px = self.ocrPixelAt(page, cell) orelse return null;
        const block = mokuro.blockAt(page, px.x, px.y) orelse return null;
        // `showBlock` and `Tab` both index reading order, not the file
        // order `blockAt` reports, so map across.
        for (o.order.items, 0..) |idx, at| {
            if (idx == block) return at;
        }
        return null;
    }

    /// The selection point for window cell `cell` inside the open dialog,
    /// or null when the cell isn't over it. The dialog layer has no
    /// viewport offset, so a content row is just the row within the panel
    /// and `above` is its negation (see `core.SelectionPoint`).
    fn dialogPoint(self: *const Ui, cell: glyphwire.CellPos) ?glyphwire.SelectionPoint {
        const o = &(self.ocr orelse return null);
        if (o.at == null or o.hidden) return null;
        const r = o.rect;
        if (r.rows == 0 or r.cols == 0) return null;
        if (cell.row < r.row or cell.row >= r.row + r.rows) return null;
        if (cell.col < r.col or cell.col >= r.col + r.cols) return null;
        return .{ .above = -@as(i64, @intCast(cell.row - r.row)), .col = cell.col - r.col };
    }

    fn onSidePanel(self: *const Ui, cell: glyphwire.CellPos) bool {
        if (self.lookup == null and self.ai == null and self.card == null) return false;
        const r = self.side_rect;
        if (r.rows == 0 or r.cols == 0) return false;
        return cell.row >= r.row and cell.row < r.row + r.rows and cell.col >= r.col and cell.col < r.col + r.cols;
    }

    /// Whether dialog-local point `p` is on the ` a:AI ` tag in the
    /// dialog's bottom border.
    fn onAiTag(self: *const Ui, p: glyphwire.SelectionPoint) bool {
        const o = &(self.ocr orelse return false);
        const tag = o.ai_tag orelse return false;
        if (-p.above != @as(i64, @intCast(o.rect.rows -| 1))) return false;
        return p.col >= tag.col and p.col < tag.col + tag.cols;
    }

    /// Text row and display column under dialog-local point `p`, or null
    /// on the border/pad or past the last row. Row 0 is the border and
    /// column 0/1 the border and pad, so text starts at (1, 2); a scaled
    /// dialog's rows and columns are `o.pitch` cells each.
    ///
    /// For a vertical dialog it is the *column* (`row_idx`, first =
    /// rightmost) and the character slot down it (`col`) instead -- see
    /// `Ocr.text`.
    pub fn dialogTextPos(o: *const Ocr, p: glyphwire.SelectionPoint) ?struct { row_idx: usize, col: usize } {
        const panel_row = -p.above;
        if (o.text.vertical) {
            if (panel_row < 1 or p.col < o.text.text_left) return null;
            const from_left = (p.col - o.text.text_left) / (2 * o.pitch);
            if (from_left >= o.text.rows.len) return null;
            return .{
                .row_idx = o.text.rows.len - 1 - from_left,
                .col = @intCast(@divTrunc(panel_row - 1, @as(i64, @intCast(o.pitch)))),
            };
        }
        if (panel_row < 1 or p.col < 2) return null;
        const row_idx: usize = @intCast(@divTrunc(panel_row - 1, @as(i64, @intCast(o.pitch))));
        if (row_idx >= o.text.rows.len) return null;
        return .{ .row_idx = row_idx, .col = (p.col - 2) / o.pitch };
    }

    /// The byte range of the bubble's joined text a drag from `a` to `b`
    /// (either order) covers, the character under the later point
    /// included; null for no text or an empty range. See `lookupSelection`.
    pub fn selectionBytes(o: *const Ocr, a: glyphwire.SelectionPoint, b: glyphwire.SelectionPoint) ?struct { start: usize, end: usize } {
        if (o.text.rows.len == 0) return null;
        const pa = clampToText(o, a);
        const pb = clampToText(o, b);
        const a_first = pa.row_idx < pb.row_idx or (pa.row_idx == pb.row_idx and pa.byte_off <= pb.byte_off);
        const first = if (a_first) pa else pb;
        const second = if (a_first) pb else pa;

        const joined = o.text.joined;
        const row_second = o.text.rows[second.row_idx];
        const start = mokuro.rowOffset(joined, o.text.rows[first.row_idx]) + first.byte_off;
        const end = mokuro.rowOffset(joined, row_second) + mokuro.charEnd(row_second, second.byte_off);
        if (end <= start) return null;
        return .{ .start = start, .end = end };
    }

    /// The byte range of the one character under dialog point `p`, or
    /// null off the text. See `wordLookupAt`.
    pub fn charBytes(o: *const Ocr, p: glyphwire.SelectionPoint) ?struct { start: usize, end: usize } {
        const pos = dialogTextPos(o, p) orelse return null;
        const row = o.text.rows[pos.row_idx];
        const byte_off = textByte(o, row, pos.col);
        if (byte_off >= row.len) return null;
        const row_start = mokuro.rowOffset(o.text.joined, row);
        return .{ .start = row_start + byte_off, .end = row_start + mokuro.charEnd(row, byte_off) };
    }

    /// Clamps dialog-local point `p` to the nearest text cell: rows above
    /// the first text row (or below the last) clamp to that row, and
    /// `mokuro.columnToByte` already clamps a column past a row's own
    /// width to its end. Used for selection endpoints, which -- unlike a
    /// plain click's exact point -- can legitimately land on the border
    /// or the pad when a drag overshoots the panel.
    ///
    /// Vertically, a point left or right of every column clamps to the
    /// nearest one, and a slot past a column's end to that end.
    fn clampToText(o: *const Ocr, p: glyphwire.SelectionPoint) struct { row_idx: usize, byte_off: usize } {
        const pitch: i64 = @intCast(o.pitch);
        const panel_row = -p.above;
        if (o.text.vertical) {
            const n = o.text.rows.len;
            const from_left = if (p.col < o.text.text_left) 0 else @min((p.col - o.text.text_left) / (2 * o.pitch), n - 1);
            const row_idx = n - 1 - from_left;
            const slot: usize = @intCast(@max(@divFloor(panel_row - 1, pitch), 0));
            return .{ .row_idx = row_idx, .byte_off = mokuro.charToByte(o.text.rows[row_idx], slot) };
        }
        const max_idx: i64 = @intCast(o.text.rows.len - 1);
        const row_idx: usize = @intCast(std.math.clamp(@divFloor(panel_row - 1, pitch), 0, max_idx));
        const row = o.text.rows[row_idx];
        const text_col: usize = if (p.col < 2) 0 else (p.col - 2) / o.pitch;
        return .{ .row_idx = row_idx, .byte_off = mokuro.columnToByte(row, text_col) };
    }

    /// Byte offset of position `at` within `row` of the dialog's text --
    /// a display column across a horizontal row, a character slot down
    /// a vertical column (see `Ocr.text`).
    pub fn textByte(o: *const Ocr, row: []const u8, at: usize) usize {
        return if (o.text.vertical) mokuro.charToByte(row, at) else mokuro.columnToByte(row, at);
    }

    /// `S` -- cycles the OCR dialog's text size for the rest of the
    /// session (`conf.ocr_text_scale` is only the starting value).
    fn cycleOcrScale(self: *Ui) void {
        self.ocr_scale = nextScale(self.ocr_scale);
        const o = &(self.ocr orelse return);
        // A drag in progress was measured against the old layout.
        self.text_drag = null;
        if (o.at != null) self.dialog_dirty = true;
    }

    fn nextScale(s: glyphwire.TextScale) glyphwire.TextScale {
        return switch (s) {
            .x1 => .x1_5,
            .x1_5 => .x2,
            .x2 => .x3,
            .x3 => .x1,
        };
    }

    /// PgUp/PgDn over a side panel taller than its slot: a slot's worth
    /// at a time, less one row so the reader keeps their place.
    pub fn scrollSide(self: *Ui, dir: enum { up, down }) void {
        const step = @max(self.side_rect.rows -| 1, 1);
        self.side_scroll = switch (dir) {
            .up => self.side_scroll -| step,
            .down => @min(self.side_scroll + step, self.side_max_scroll),
        };
        self.client.setLayerScrollOffset(self.dict_layer, self.side_scroll, 0) catch {};
    }

    // -- AI lookup --------------------------------------------------------

    /// The open bubble's text, and the bubbles either side in reading
    /// order when `ai_include_neighbor_dialog` asks for them -- context
    /// for a line that only makes sense as a reply. What the translation,
    /// the quiz and a follow-up question all send. Owned.
    pub const BubbleContext = struct {
        dialog: []u8,
        previous: ?[]u8 = null,
        next: ?[]u8 = null,

        pub fn deinit(self: BubbleContext, alloc: std.mem.Allocator) void {
            alloc.free(self.dialog);
            if (self.previous) |p| alloc.free(p);
            if (self.next) |n| alloc.free(n);
        }
    };

    // -- follow-up chat ----------------------------------------------------

    // -- Anki cards -------------------------------------------------------

    /// The statusline's middle while the crop box is up: the whole
    /// control set, since nothing else on screen says what the box does.
    const crop_hint = "card image: drag move / edge or alt+drag resize / + - size / enter use / esc none";

    // -- bookmarks ---------------------------------------------------------

    /// Widest the list's rows run before the host clips them.
    pub const marks_cols_max: usize = 72;

    // -- card editor -------------------------------------------------------

    /// Outline width of the crop box, in pixels.
    pub const crop_line_width: u32 = 2;

    fn handleMouseMove(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
        if (self.card) |cd| if (cd.phase != .edit) return cardedit.handleCropMove(self, ev);
        if (self.text_drag) |*td| {
            // Clamped to the panel: dragging off its edge extends the
            // selection to the nearest cell inside rather than stopping.
            const o = &(self.ocr orelse return);
            const r = o.rect;
            if (r.rows == 0 or r.cols == 0) return;
            const row = std.math.clamp(ev.cell.row, r.row, r.row + r.rows - 1) - r.row;
            const col = std.math.clamp(ev.cell.col, r.col, r.col + r.cols - 1) - r.col;
            const active: glyphwire.SelectionPoint = .{ .above = -@as(i64, @intCast(row)), .col = col };
            td.active = active;
            if (active.above == td.anchor.above and active.col == td.anchor.col and !td.moved) return;
            td.moved = true;
            self.client.updateSelection(self.dialog_layer, active) catch {};
            return;
        }

        var started = self.drag orelse return;
        // Cell-granular, because that's what the pan offset is. The host
        // coalesces motion to cell changes anyway, so there's no finer
        // signal to act on here.
        const d_col = @as(i64, @intCast(started.cell.col)) - @as(i64, @intCast(ev.cell.col));
        const d_row = @as(i64, @intCast(started.cell.row)) - @as(i64, @intCast(ev.cell.row));
        if (d_col == 0 and d_row == 0) return;

        started.moved = true;
        self.drag = started;

        // Drag *the page*, not the viewport: pulling the pointer left
        // moves the page left, which means the window moves right.
        const row = zoom.clampPan(@as(i64, @intCast(started.pan_row)) + d_row, self.layout.max_pan_row);
        const col = zoom.clampPan(@as(i64, @intCast(started.pan_col)) + d_col, self.layout.max_pan_col);
        if (row == self.pan.row and col == self.pan.col) return;
        self.applyPan(row, col);
    }
};
