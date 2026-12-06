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
const fg_dim = role(.fg_dim);
const fg_warn = role(.diag_warning);
/// The OCR dialog: a solid panel so Japanese at cell size stays legible
/// over whatever artwork it lands on.
const bg_dialog = role(.dialog_bg);
const fg_dialog = role(.dialog_fg);
/// The panel's drawn border. Dimmer than its text so the frame reads as
/// chrome rather than competing with the Japanese inside it.
const fg_dialog_border = role(.popup_border);
/// Study mode's underlines: a word the learner model has never seen you
/// handle, and one you have needed help with. The text keeps its colour;
/// only the line under it says which.
const ul_unknown = role(.diag_warning);
const ul_learning = role(.diag_info);
/// A quiz answer, once picked: right and wrong.
const fg_right = role(.success);
const fg_wrong = role(.diag_error);
/// The lookup panel's term/reading line -- the same highlight as the
/// current OCR block's outline, so the two feel like one interaction.
const fg_lookup_term = role(.match);
/// A dictionary tag badge's text; `tagBg` gives its background.
const fg_tag = role(.fg_strong);

/// A tag badge's background by its category (`dict.Tag.category`): the
/// dim palette row, muted enough that light text reads on all of them.
/// Part of speech, the most common badge by far, gets blue.
fn tagBg(category: []const u8) glyphwire.Color {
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
const fg_hint_current = role(.match);
/// The Anki crop overlay: everything outside the box is shaded with a
/// translucent black, so the part that goes on the card is the part
/// still at full brightness.
const bg_crop_shade = glyphwire.Color{ .r = 0, .g = 0, .b = 0, .a = 150 };

/// Everything the mokuro overlay needs, present only for a book that
/// came with OCR (`archive.Archive.mokuro`) and `ocr` left on in the
/// config.
const Ocr = struct {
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
    /// `joined`. Kept so a stationary click on the panel (`Ui.wordLookupAt`)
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
    fn current(self: *const Ocr) ?*const mokuro.Block {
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

    fn deinit(self: *Ocr, alloc: std.mem.Allocator) void {
        self.freeText(alloc);
        self.order.deinit(alloc);
        self.volume.deinit();
    }
};

/// A dictionary lookup result shown in `Ui.dict_layer`. `match` holds
/// every ranked hit (owned by `Ui.alloc`; `Ui.clearLookup` frees it
/// before every replacement and on shutdown) -- not only other spellings of
/// one word but shorter words off the same start, since
/// `dict_mod.lookup` collects every length the way Yomitan does.
///
/// **`entry` indexes `match.groups`, not `match.hits`.** The panel is a
/// list of *words*, one row per entry, with the focused one expanded in
/// place; several spellings of one word (する and 為る) are one entry and
/// one row. `]`/`[` move the focus (`Ui.cycleLookupHit`), which is what
/// the dialog highlight and an Anki capture follow.
const Lookup = struct {
    match: dict_mod.Match,
    entry: usize = 0,
    /// Where the looked-up text began, as a byte offset into
    /// `Ocr.text.joined`. Every hit's span starts here and runs its own
    /// `source_len`, which is what the dialog's highlight follows as the
    /// focused entry changes (`Ui.highlightLookup`).
    source_start: usize,

    fn group(self: Lookup) dict_mod.Group {
        return self.match.groups[self.entry];
    }

    /// The focused entry's best hit -- what the title, the highlight span
    /// and an Anki card are all about.
    fn current(self: Lookup) dict_mod.Hit {
        return self.match.hits[self.group().primary];
    }

    fn count(self: Lookup) usize {
        return self.match.groups.len;
    }
};

/// The AI translation panel, shown in the dictionary panel's slot
/// (`Ui.dict_layer`) -- the two replace each other, never both. Opened
/// by `a` or a click on the dialog's ` a:AI ` tag (`Ui.startAi`).
const AiPanel = struct {
    phase: union(enum) {
        /// `ai_confirm_before_send`: the first send of the session waits
        /// here for Enter, naming where the text is about to go.
        confirm,
        /// A request is out. `future` runs `job.run`; `run` polls
        /// `job.done` once a tick and `Ui.cancelAi` cancels the future.
        sending: struct { job: *ai.Job, future: std.Io.Future(void), started: std.Io.Timestamp },
        /// Owned, already passed through `ai.plainText`.
        answer: []u8,
        /// Owned: why there is no answer.
        failure: []u8,
        /// Study mode's question (`kind == .quiz`), parsed and shuffled.
        /// `picked` is null until a choice is made; after that the panel
        /// shows every choice's verdict and why.
        quiz: struct { q: quiz_mod.Quiz, picked: ?usize = null },
    },
    /// A translation, or study mode's guess-first question about the
    /// bubble (gw-yomi's `quiz`). Same request path and cache either way;
    /// only the prompt and what is done with the answer differ.
    kind: enum { translate, quiz } = .translate,
    /// Owned. Kept for the send after a confirm, and for the cache write
    /// when the answer arrives.
    prompt: ai.Prompt,
    key: ai_cache.Key,
    /// What `ai_cache.Meta` records beside the answer. `highlight` is
    /// owned (or empty).
    page: usize,
    block: usize,
    highlight: []u8,
    /// Whole seconds shown on the sending panel, so `run` only redraws it
    /// when the count changes.
    shown_secs: u64 = 0,
    /// Follow-up questions about the translation (`i`, see `Chat`). Set
    /// once a translation is showing; null for a quiz.
    chat: ?Chat = null,
};

/// A conversation about the translation in the AI panel (gw-yomi's
/// `chat`): questions typed under the answer, each sent with the bubble,
/// the translation and every earlier turn. Every reply's categorized
/// points go into the learner log as `explain` events, and the whole
/// transcript is cached under `ai_cache.chatKey` so reopening the bubble
/// shows it again.
const Chat = struct {
    /// Holds `turns` and everything they point at.
    arena: std.heap.ArenaAllocator,
    turns: std.ArrayList(chat_mod.Turn) = .empty,
    key: ai_cache.Key,
    /// The question being typed, while the field is open. It takes the
    /// keyboard (`Ui.handleKey`, `Ui.handleText`).
    input: ?LineEdit = null,
    /// A question that's out. Same job and future handling as the
    /// panel's own `.sending`; `question` is owned.
    request: ?struct { job: *ai.Job, future: std.Io.Future(void), started: std.Io.Timestamp, question: []u8 } = null,
    /// Owned: why the last question got no answer.
    failure: ?[]u8 = null,
    /// Something new is at the bottom (the field opened, a question went
    /// out, a reply came in): the next draw scrolls down to it once, and
    /// leaves PgUp/PgDn alone after that.
    reveal_end: bool = false,
};

/// An Anki card being made (`c`, see anki.zig): the captured note, then
/// three steps -- pick the image, look over the preview, send -- with
/// `e` on the preview opening the editor (`CardEdit`) in between.
const Card = struct {
    note: anki.Note,
    /// Owned: the bubble's OCR text, as the card was captured. The note's
    /// sentence may since have been fixed in the editor; this is how the
    /// dialog still knows the bubble is the card's (`Ui.dialogText`).
    bubble: []u8,
    phase: union(enum) {
        /// Choosing the context image (`Ui.crop_rects`). `drag` is a
        /// pointer drag in progress: where it started and the box as it
        /// was then, so each move is applied from the start rather than
        /// accumulated (cell-granular motion would otherwise drift).
        crop: struct { drag: ?CropDrag = null },
        /// The read-only field list in the side slot, waiting for Enter.
        preview,
        /// Changing the note's span and inputs (`e` on the preview).
        edit: CardEdit,
        /// `addNote` is out.
        sending: Pending,
        /// Owned: why the note wasn't added. Enter retries.
        failure: []u8,
    },
    /// The crop box in page-image pixels. Kept when the image is skipped,
    /// so `r` from the preview comes back to the same box.
    box: crop.Rect,
    /// The JapanesePod101 "is there a clip" HEAD, started with the card
    /// so its answer is usually in by the time the preview shows.
    probe: ?Pending = null,

    const Pending = struct { job: *anki.Job, future: std.Io.Future(void) };
    const CropDrag = struct { cell: glyphwire.CellPos, start: crop.Rect, handle: crop.Handle };
};

/// The card editor: the span of the bubble the card is about and the
/// inputs its fields are rendered from, each a text field. A drag over the
/// bubble's dialog, or a click on its first and then its last character,
/// sets the span; the selection is looked up whole in the dictionary, and
/// Ctrl+G asks the AI for a reading and meaning when the dictionary hasn't
/// got it (a set phrase like 名の売れた, past the longest match 売れた).
/// Enter re-creates the note from the fields; Escape leaves them.
///
/// The Sentence field fixes what OCR got wrong (furigana read in with the
/// kanji, a misread character) on the card alone, not in the book's OCR.
/// While the editor is open the dialog shows the edited text, so the span
/// is still picked over it; an edit carries the span along
/// (`anki.carrySpan`) or, when it crosses one of the span's ends, clears
/// it.
const CardEdit = struct {
    /// Byte span in the Sentence field's text; `start == end` is a
    /// sentence card.
    start: usize,
    end: usize,
    /// A click set `start`; the next click sets the end.
    picking_end: bool = false,
    fields: [field_count]LineEdit,
    /// Starts on Word, the field most edits are for.
    focus: usize = word,
    status: Status = .none,
    /// Owned: why the AI gave no definition, shown with `.failed`.
    failure: ?[]u8 = null,
    /// The AI definition that's out.
    request: ?struct { job: *ai.Job, future: std.Io.Future(void), key: ai_cache.Key, text: []u8 } = null,

    const field_count = 5;
    const sentence = 0;
    const word = 1;
    const reading = 2;
    const meaning = 3;
    const notes = 4;
    const labels = [field_count][]const u8{ "Sentence", "Word", "Reading", "Meaning", "AI notes" };

    fn text(self: *const CardEdit) []const u8 {
        return self.fields[sentence].text();
    }
    /// How the meaning field joins and splits senses: one field, many senses.
    const sense_sep = " / ";

    const Status = enum { none, dictionary, missing, asking, ai, failed };
};

/// The bookmark list popup: the book's bookmarks and the row the cursor
/// is on. `top` is the first row shown when there are more than fit.
const MarkList = struct {
    list: bookmarks_mod.List,
    cursor: usize = 0,
    top: usize = 0,
};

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
    /// the session (`Ui.cycleDictTitleScale`).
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

    /// The `g` prefix (as in `gg`) and the `:` goto-page prompt. Only one
    /// can be pending at a time, which is why they share a field.
    pending: union(enum) { none, goto_prefix, goto_prompt: std.ArrayList(u8) } = .none,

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
        self.loadDict();
        // Same best-effort policy: an unreadable log leaves study mode
        // without a history, not the book unopened.
        self.study = study_mod.Study.open(alloc, client.io, &self.conf, start.config_dir) catch |err| blk: {
            std.log.warn("gw-read: couldn't open the learner log ({t}); study mode has no history", .{err});
            break :blk null;
        };

        return self;
    }

    /// Opens `conf.dictionary`, if one is set: an unzipped directory or a
    /// Yomitan `.zip` (installed under the config directory, `dictzip`).
    /// Best effort, the same
    /// policy `loadOcr` follows: a missing directory or a bank that
    /// parses to nothing just leaves `dict` null and word lookup off,
    /// because a book you can still read without a dictionary is not a
    /// book that should refuse to open.
    ///
    /// If the directory hasn't been indexed yet, this does *not* block
    /// on the build -- it starts `self.dict_build` and returns, so `run`
    /// can step it one file at a time behind a progress panel instead of
    /// freezing the reader for however long indexing a real dictionary
    /// takes.
    fn loadDict(self: *Ui) void {
        if (self.conf.dictionary.len == 0) return;
        const load = dictzip.open(self.alloc, self.client.io, self.conf.dictionary, self.config_dir) catch |err| {
            std.log.warn("gw-read: couldn't load dictionary '{s}' ({t}); lookup off", .{ self.conf.dictionary, err });
            return;
        };
        switch (load) {
            .ready => |d| self.finishDictLoad(d),
            .building => |b| {
                self.dict_build = b;
                self.dict_build_dirty = true;
            },
        }
    }

    /// Starts (or finishes) loading `conf.frequency_dictionary`, the same
    /// way `loadDict` does for the term dictionary and with the same
    /// best-effort policy: anything wrong with it leaves `freq` null and
    /// ranking exactly as it was, because a dictionary that ranks its hits
    /// less well is not a reason to refuse to open a book.
    ///
    /// Called only once the term dictionary is in hand, so that the two
    /// builds queue through `dict_build` one after the other rather than
    /// competing for the one progress panel.
    fn loadFreqDict(self: *Ui) void {
        if (self.conf.frequency_dictionary.len == 0) return;
        const load = dictzip.open(self.alloc, self.client.io, self.conf.frequency_dictionary, self.config_dir) catch |err| {
            std.log.warn(
                "gw-read: couldn't load frequency dictionary '{s}' ({t}); ranking unchanged",
                .{ self.conf.frequency_dictionary, err },
            );
            return;
        };
        switch (load) {
            .ready => |d| self.finishFreqLoad(d),
            .building => |b| {
                self.dict_build = b;
                self.dict_build_is_freq = true;
                self.dict_build_dirty = true;
            },
        }
    }

    /// Tail of both `loadFreqDict` paths. A directory with no `term_meta`
    /// rows is the interesting failure: it means the reader pointed
    /// `frequency_dictionary` at a *term* dictionary (one with no
    /// `term_meta_bank_*.json` in it at all), which is easy to do and
    /// silently does nothing, so it says so.
    fn finishFreqLoad(self: *Ui, dict_in: dict_mod.Dict) void {
        var d = dict_in;
        if (!dict_mod.hasFrequency(&d)) {
            d.deinit();
            std.log.warn(
                "gw-read: frequency dictionary '{s}' has no term_meta_bank entries; ranking unchanged",
                .{self.conf.frequency_dictionary},
            );
            return;
        }
        self.freq = d;
    }

    /// Common tail of `loadDict`'s fast path and `run`'s "a build just
    /// finished" path: an empty dictionary (nothing parsed to anything)
    /// is treated the same as no dictionary at all.
    fn finishDictLoad(self: *Ui, dict_in: dict_mod.Dict) void {
        var d = dict_in;
        if (dict_mod.isEmpty(&d)) {
            d.deinit();
            std.log.warn("gw-read: dictionary '{s}' has no term bank entries; lookup off", .{self.conf.dictionary});
            return;
        }
        self.dict = d;
        self.loadFreqDict();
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
        self.clearLookup();
        // Cancels a request still in flight: the job must be finished
        // before it is freed, and nobody is left to read its answer.
        self.clearAi();
        self.clearCard();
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
            .goto_prompt => |*buf| buf.deinit(alloc),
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
                        if (is_freq) self.finishFreqLoad(d) else self.finishDictLoad(d);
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
            self.pollAi();
            self.pollCard();
            if (self.page_dirty) try self.renderPage();
            // Both after the page: `renderPage` recomputes the layout the
            // marks and the dialog are placed against, and marks them
            // dirty when it does.
            if (self.hints_dirty) try self.renderHints();
            if (self.crop_dirty) try self.renderCrop();
            if (self.dialog_dirty) {
                try self.renderDialog();
                // The side panel is placed against the dialog's rect,
                // which may just have moved or resized.
                if (self.lookup != null or self.ai != null) self.side_dirty = true;
            }
            // A bookmark's word, now that its bubble is the dialog's text.
            if (self.mark_lookup) |at| {
                self.mark_lookup = null;
                self.lookupAtByte(at);
            }
            if (self.marks_dirty) try self.renderMarks();
            if (self.side_dirty) try self.renderSide();
            if (self.dict_build_dirty) try self.renderDictBuild();
            if (self.status_dirty) try self.renderStatus();
            if (self.quit) break;

            // Every notification wakes this, so with nothing to do in the
            // background it blocks outright; only a dictionary build (to
            // keep stepping) and an AI request (to notice it finishing and
            // tick the elapsed counter) need the timeout. Then everything
            // already queued is handled in arrival order before the next
            // frame.
            const timeout: std.Io.Timeout = if (self.dict_build != null or self.aiSending() or self.cardBusy())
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

    fn goToPage(self: *Ui, page: usize) void {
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
    fn showBlock(self: *Ui, at: usize) void {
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
            self.clearLookup();
            self.clearAi();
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
        self.clearLookup();
        self.clearAi();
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
        if (self.cropping()) self.crop_dirty = true;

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
    fn ocrScale(self: *const Ui, page: *const mokuro.Page) struct { x: f32, y: f32 } {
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
    const PixelRect = struct { x: u32, y: u32, w: u32, h: u32 };

    /// The span `left..right` x `top..bottom` (in page-layer pixels, any
    /// order-preserving floats) rounded outward to whole pixels and
    /// clipped to the scaled page. Null when that leaves nothing.
    fn pagePixelRect(self: *const Ui, left: f32, top: f32, right: f32, bottom: f32) ?PixelRect {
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
        if (!self.cropping()) if (self.ocr) |*o| if (o.page) |page| {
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
        if (o.hidden or self.cropping()) {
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
        if (self.cardEdit()) |ed| {
            self.client.clearSelection(self.dialog_layer) catch {};
            self.highlightSpan(ed.start, ed.end);
        } else if (self.lookup != null) self.highlightLookup();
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
        const ed = self.cardEdit() orelse return joined;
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
    fn studyTokens(self: *Ui) []const learn.Token {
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
    fn bubbleEvent(self: *const Ui, ev: learn.Event) learn.Event {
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
    fn recordLookup(self: *Ui, match: *const dict_mod.Match) void {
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
    const PanelLine = struct {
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
    const RibbonPiece = struct {
        text: []const u8,
        bg: ?glyphwire.Color = null,
    };

    /// `pieces` run together and wrapped to `cols`, each row carrying the
    /// spans that colour its badges. Wraps on the plain text, so a badge
    /// can only break where its label has a space -- and the labels that
    /// have one (Jitendex's "old kanji form") use no-break spaces.
    fn ribbonLines(a: std.mem.Allocator, pieces: []const RibbonPiece, cols: usize) ![]const PanelLine {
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
    const Reveal = struct {
        row: usize,
        rows: usize,
    };

    /// Widest an AI answer's panel wraps to. Wider than the dictionary
    /// panel's `ocr_dialog_cols`: the answer is English prose, which reads
    /// badly in a 36-column ribbon.
    const ai_panel_cols: usize = 64;

    /// Shortest a side panel is squeezed to before it gives up on staying
    /// clear of the OCR dialog and covers it instead (`placeSide`).
    const side_min_rows: usize = 5;

    /// Draws whichever side panel is up -- the AI panel if there is one,
    /// else the dictionary lookup -- or hides the slot.
    fn renderSide(self: *Ui) !void {
        self.side_dirty = false;
        if (self.card) |cd| {
            if (cd.phase == .crop) return self.hideSide();
            return self.renderCard();
        }
        if (self.ai != null) return self.renderAi();
        return self.renderLookup();
    }

    fn hideSide(self: *Ui) !void {
        self.side_rect = .{};
        self.side_max_scroll = 0;
        try self.client.setLayerVisible(self.dict_layer, false);
    }

    /// The wrap cap for a side panel's text: `cap` display columns, but
    /// never wider than the window leaves room for.
    fn sideInnerMax(self: *const Ui, cap: usize) usize {
        return @max(@min(cap, self.win.cols -| 4), 8);
    }

    /// Draws the dictionary lookup panel for `self.lookup`, or hides it
    /// when there's nothing to show.
    ///
    /// Follows the OCR dialog's own hide state (`o.hidden`): the panel is
    /// answering something *on* the dialog, so it has no business staying
    /// on screen after the thing it's annotating has gone.
    fn renderLookup(self: *Ui) !void {
        if (self.ocr) |o| if (o.hidden) return self.hideSide();
        const lk = self.lookup orelse return self.hideSide();
        if (lk.current().entry.term.len == 0) return self.hideSide();

        // Every wrapped row points into a buffer built here, so one arena
        // holds the lot until the panel has been sent.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const inner_max = self.sideInnerMax(self.conf.ocr_dialog_cols -| 4);
        // At scale the term is `pitch` times wider, so it is measured
        // against the window rather than `inner_max` (the configured dialog
        // width): the panel widens to fit it, and only a term too wide even
        // for the window wraps onto further scaled rows. Sizing it against
        // `inner_max` clipped a long 3x term mid-word.
        const pitch = glyphwire.scaledPitch(self.dict_title_scale);
        const title_cap = @max(self.sideInnerMax(std.math.maxInt(usize)) / pitch, 1);

        var lines: std.ArrayList(PanelLine) = .empty;
        var panel_cap = inner_max;
        // The focused entry's block, as indices into `lines` -- converted to
        // cell rows below, since a scaled line is taller than one cell.
        var focus_from: usize = 0;
        var focus_to: usize = 0;

        for (lk.match.groups, 0..) |g, gi| {
            const hit = lk.match.hits[g.primary];
            const entry = hit.entry;
            if (entry.term.len == 0) continue;

            // A blank row between entries so the expanded block doesn't run
            // into the row above it. Not before the first.
            if (lines.items.len > 0) try lines.append(a, .{ .text = "" });

            if (gi != lk.entry) {
                // Collapsed: term, other spellings, reading and frequency on
                // one 1x row -- enough to tell whether it is the word you
                // meant. Otherwise an entry ranked fourth would be
                // invisible behind `]`.
                for (try mokuro.wrap(a, try collapsedEntryLine(a, lk, g), inner_max)) |r| {
                    try lines.append(a, .{ .text = r });
                }
                continue;
            }

            focus_from = lines.items.len;

            // Expanded: the treatment the one-hit-at-a-time panel always
            // gave its single hit.
            for (try mokuro.wrap(a, entry.term, title_cap)) |r| {
                panel_cap = @max(panel_cap, mokuro.displayWidth(r) * pitch);
                try lines.append(a, .{ .text = r, .fg = fg_lookup_term, .scale = self.dict_title_scale });
            }
            for (try mokuro.wrap(a, try subheaderFor(a, lk, g), inner_max)) |r| {
                try lines.append(a, .{ .text = r });
            }
            // The headword's own tags (★, old kanji form, ...) on a row of
            // their own, the way Yomitan puts them beside the term.
            if (entry.tags.len > 0) {
                var head: std.ArrayList(RibbonPiece) = .empty;
                for (entry.tags, 0..) |t, i| {
                    if (i > 0) try head.append(a, .{ .text = " " });
                    try head.append(a, .{ .text = t.label, .bg = tagBg(t.category) });
                }
                try lines.appendSlice(a, try ribbonLines(a, head.items, inner_max));
            }

            // Body: every sense joined onto one ribbon before wrapping, not
            // one row per sense -- a homograph can carry a dozen, and this
            // panel is meant to answer "what does this word mean", not
            // replace the dictionary. A sense's tags (part of speech, `uk`,
            // field, ...) are badges just before it.
            var body: std.ArrayList(RibbonPiece) = .empty;
            for (entry.glossary, 0..) |gl, i| {
                if (i > 0) try body.append(a, .{ .text = "; " });
                if (i < entry.sense_tags.len) for (entry.sense_tags[i]) |t| {
                    try body.append(a, .{ .text = t.label, .bg = tagBg(t.category) });
                    try body.append(a, .{ .text = " " });
                };
                try body.append(a, .{ .text = gl });
            }
            const body_lines = try ribbonLines(a, body.items, inner_max);
            if (body_lines.len > 0) try lines.append(a, .{ .text = "" });
            try lines.appendSlice(a, body_lines);

            focus_to = lines.items.len;
        }

        // `focus_from`/`focus_to` count lines; `drawSidePanel` scrolls in
        // cells, and a scaled title line occupies `pitch` of them.
        var reveal: Reveal = .{ .row = 0, .rows = 0 };
        for (lines.items, 0..) |l, i| {
            const p = glyphwire.scaledPitch(l.scale);
            if (i < focus_from) reveal.row += p;
            if (i >= focus_from and i < focus_to) reveal.rows += p;
        }
        // Only reachable if every group had an empty term, which `hideSide`
        // above has already ruled out for the focused one -- but a zero-row
        // reveal would mean "keep nothing on screen".
        if (reveal.rows == 0) reveal.rows = 1;

        try self.drawSidePanel(lines.items, panel_cap, reveal);
    }

    /// The focused entry's subheader: its reading when that differs from the
    /// term itself (a kana-only entry has the same string in both), its
    /// other spellings, the deinflection reason when this wasn't the
    /// dictionary form, its frequency, and -- when the lookup found more
    /// than one entry -- an "[n/total]" position, cycled with `]`/`[`.
    fn subheaderFor(a: std.mem.Allocator, lk: Lookup, g: dict_mod.Group) ![]const u8 {
        const hit = lk.match.hits[g.primary];
        const entry = hit.entry;
        var buf: std.ArrayList(u8) = .empty;

        if (entry.reading.len > 0 and !std.mem.eql(u8, entry.reading, entry.term)) {
            try buf.appendSlice(a, "\u{3010}");
            try buf.appendSlice(a, entry.reading);
            try buf.appendSlice(a, "\u{3011}");
        }
        try appendOtherSpellings(a, &buf, lk, g);
        if (hit.reason) |r| {
            if (buf.items.len > 0) try buf.append(a, ' ');
            try buf.append(a, '(');
            try buf.appendSlice(a, r);
            try buf.append(a, ')');
        }
        try appendFrequency(a, &buf, hit, buf.items.len > 0);
        if (lk.count() > 1) {
            if (buf.items.len > 0) try buf.append(a, ' ');
            try buf.print(a, "[{d}/{d}]", .{ lk.entry + 1, lk.count() });
        }
        return buf.items;
    }

    /// One unfocused entry's row: term, other spellings, reading and
    /// frequency. No senses -- reading those is what focusing it is for.
    fn collapsedEntryLine(a: std.mem.Allocator, lk: Lookup, g: dict_mod.Group) ![]const u8 {
        const hit = lk.match.hits[g.primary];
        const entry = hit.entry;
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(a, entry.term);
        try appendOtherSpellings(a, &buf, lk, g);
        if (entry.reading.len > 0 and !std.mem.eql(u8, entry.reading, entry.term)) {
            try buf.appendSlice(a, " \u{3010}");
            try buf.appendSlice(a, entry.reading);
            try buf.appendSlice(a, "\u{3011}");
        }
        try appendFrequency(a, &buf, hit, true);
        return buf.items;
    }

    /// The same word's other spellings, joined the way Japanese lists
    /// alternatives: `する・為る`. They are one entry because they share a
    /// JMdict sequence and therefore share every sense (see `dict.Group`),
    /// so the spelling is all there is left to show for them.
    fn appendOtherSpellings(
        a: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        lk: Lookup,
        g: dict_mod.Group,
    ) !void {
        for (g.others) |oi| {
            const other = lk.match.hits[oi].entry.term;
            if (other.len == 0) continue;
            try buf.appendSlice(a, "\u{30FB}");
            try buf.appendSlice(a, other);
        }
    }

    /// The frequency list's number for `hit`, shown next to the headword the
    /// way Yomitan does -- it is the first thing ranking goes on, so a
    /// reader should be able to see what the order was based on. The list's
    /// own `displayValue` wins when it supplied one, because a list that
    /// writes "1200㋕" means the ㋕.
    fn appendFrequency(
        a: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        hit: dict_mod.Hit,
        space_before: bool,
    ) !void {
        const f = hit.frequency orelse return;
        if (space_before) try buf.append(a, ' ');
        if (hit.frequency_display.len > 0)
            try buf.print(a, "#{s}", .{hit.frequency_display})
        else
            try buf.print(a, "#{d}", .{f});
    }

    /// Draws the AI panel for `self.ai` in the side slot: the first-send
    /// confirmation, the "sending" notice, the answer, or why there isn't
    /// one.
    fn renderAi(self: *Ui) !void {
        if (self.ocr) |o| if (o.hidden) return self.hideSide();
        const panel = self.ai orelse return self.hideSide();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const inner_max = self.sideInnerMax(@max(self.conf.ocr_dialog_cols, ai_panel_cols) -| 4);
        const provider = self.conf.ai_provider;
        const model = self.conf.aiModel();
        var lines: std.ArrayList(PanelLine) = .empty;

        switch (panel.phase) {
            .confirm => {
                try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "Send this bubble to {s}?", .{provider.label()}), .fg = fg_lookup_term });
                try lines.append(a, .{ .text = "" });
                // Spelled out, once a session: this is the moment text
                // leaves the machine.
                const neighbours = self.conf.ai_include_neighbor_dialog;
                const book_info = self.conf.ai_include_book_info;
                // `claude_code` has no URL to name: the text goes to
                // Anthropic through the CLI, on the user's own login.
                const dest = if (provider == .claude_code)
                    try std.fmt.allocPrint(a, "Anthropic through `{s} -p` on your Claude Code login", .{self.conf.aiEndpoint()})
                else
                    self.conf.aiEndpoint();
                const what = try std.fmt.allocPrint(a, "This bubble's OCR text{s}{s} will be sent to {s} ({s}). No images are sent.", .{
                    if (neighbours and book_info) ", the bubbles either side of it" else if (neighbours) " and the bubbles either side of it" else "",
                    if (book_info) " and the book's title and page number" else "",
                    dest,
                    model,
                });
                try appendWrapped(a, &lines, what, inner_max, fg_dialog);
                try lines.append(a, .{ .text = "" });
                try lines.append(a, .{ .text = "Enter  send        Esc  cancel", .fg = fg_dim });
            },
            .sending => |s| {
                try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "Asking {s} ({s})...", .{ model, provider.label() }), .fg = fg_lookup_term });
                const secs = s.started.durationTo(std.Io.Clock.awake.now(self.client.io)).toSeconds();
                try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "{d}s        Esc  cancel", .{secs}), .fg = fg_dim });
            },
            .answer => |text| {
                try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "AI  {s}", .{model}), .fg = fg_lookup_term });
                try lines.append(a, .{ .text = "" });
                try appendWrapped(a, &lines, text, inner_max, fg_dialog);
                if (self.ai.?.chat) |*ch| try self.appendChat(a, &lines, ch, inner_max);
            },
            .failure => |msg| {
                try lines.append(a, .{ .text = "AI lookup failed", .fg = fg_warn });
                try appendWrapped(a, &lines, msg, inner_max, fg_dialog);
            },
            .quiz => |qv| try appendQuiz(a, &lines, qv.q, qv.picked, inner_max),
        }

        // Scroll a new question, reply or the field into view, once.
        var reveal: ?Reveal = null;
        if (self.ai.?.chat) |*ch| if (ch.reveal_end and lines.items.len > 0) {
            reveal = .{ .row = lines.items.len - 1, .rows = 1 };
            ch.reveal_end = false;
        };
        try self.drawSidePanel(lines.items, inner_max, reveal);
    }

    /// The study quiz: the numbered choices, and once one is picked, a
    /// verdict on each with the model's reason, so a wrong guess shows
    /// what it misread as well as what was right.
    fn appendQuiz(a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), q: quiz_mod.Quiz, picked: ?usize, width: usize) !void {
        const title = if (picked) |p|
            (if (q.choices[p].correct) "Right!" else "Not quite.")
        else
            "What does this bubble say?";
        const title_fg = if (picked) |p| (if (q.choices[p].correct) fg_right else fg_wrong) else fg_lookup_term;
        try lines.append(a, .{ .text = title, .fg = title_fg });
        try lines.append(a, .{ .text = "" });
        for (q.choices, 0..) |c, i| {
            const mark: []const u8 = if (picked == null) "" else if (c.correct) "✓ " else if (picked.? == i) "✗ " else "  ";
            const fg = if (picked == null) fg_dialog else if (c.correct) fg_right else if (picked.? == i) fg_wrong else fg_dim;
            const line = try std.fmt.allocPrint(a, "{d}  {s}{s}", .{ i + 1, mark, c.text });
            try appendWrapped(a, lines, line, width, fg);
            if (picked != null and c.why.len > 0) {
                const why = try std.fmt.allocPrint(a, "     {s}", .{c.why});
                try appendWrapped(a, lines, why, width, fg_dim);
            }
        }
        try lines.append(a, .{ .text = "" });
        const keys = if (picked == null) "1-4  pick        Esc  close" else "a  full translation";
        try lines.append(a, .{ .text = keys, .fg = fg_dim });
    }

    /// Wraps `text` paragraph by paragraph -- `mokuro.wrap` knows nothing
    /// of newlines -- keeping a blank line wherever the text has one.
    fn appendWrapped(a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), text: []const u8, width: usize, fg: glyphwire.Color) !void {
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
    fn drawSidePanel(self: *Ui, lines: []const PanelLine, inner_cap: usize, reveal: ?Reveal) !void {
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

    /// Draws (or hides) the "building dictionary index" panel for
    /// `self.dict_build`. Unlike `renderDialog` / `renderLookup`, which
    /// anchor to something already on screen, this has nothing to anchor
    /// to -- a build can start before the reader has ever shown an OCR
    /// dialog -- so it's centered on the window instead, the same
    /// placement `buildHelp` uses for the same reason.
    fn renderDictBuild(self: *Ui) !void {
        self.dict_build_dirty = false;
        const c = self.client;
        const job = &(self.dict_build orelse {
            try c.setLayerVisible(self.dict_build_layer, false);
            return;
        });
        const p = job.progress();

        const line1 = if (p.phase == .unpacking)
            (if (self.dict_build_is_freq) "Unpacking frequency list..." else "Unpacking dictionary...")
        else if (self.dict_build_is_freq)
            "Building frequency index..."
        else
            "Building dictionary index...";
        const line2 = if (p.phase == .unpacking) try std.fmt.allocPrint(
            self.alloc,
            "file {d} / {d}",
            .{ p.done, p.total },
        ) else if (self.dict_build_is_freq) try std.fmt.allocPrint(
            self.alloc,
            "file {d} / {d} -- {d} frequencies indexed",
            .{ p.done, p.total, p.freqs },
        ) else try std.fmt.allocPrint(
            self.alloc,
            "file {d} / {d} -- {d} terms indexed",
            .{ p.done, p.total, p.terms },
        );
        defer self.alloc.free(line2);

        var inner: usize = @max(mokuro.displayWidth(line1), mokuro.displayWidth(line2));
        inner = std.math.clamp(inner, 1, config_mod.ocr_dialog_cols_max);
        const interior = inner + 2;
        const box_cols = interior + 2;
        const box_rows: usize = 4; // top border, two text rows, bottom border

        var batch = c.batch();
        defer batch.deinit();

        try batch.setLayerSize(self.dict_build_layer, box_cols, box_rows);
        try batch.setLayerCellPosition(self.dict_build_layer, (self.win.rows -| box_rows) / 2, (self.win.cols -| box_cols) / 2);
        try batch.clear(.{ .layer = self.dict_build_layer });

        var h_buf: [config_mod.ocr_dialog_cols_max * box_h.len]u8 = undefined;
        const h_line = repeatInto(&h_buf, box_h, interior);

        try chromeAt(&batch, self.dict_build_layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
        try chromeOn(&batch, self.dict_build_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&batch, self.dict_build_layer, box_tr, fg_dialog_border, bg_dialog);

        try writePanelRow(&batch, self.dict_build_layer, 1, .{ .text = line1 }, inner);
        try writePanelRow(&batch, self.dict_build_layer, 2, .{ .text = line2 }, inner);

        try chromeAt(&batch, self.dict_build_layer, box_rows - 1, 0, box_bl, fg_dialog_border, bg_dialog);
        try chromeOn(&batch, self.dict_build_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&batch, self.dict_build_layer, box_br, fg_dialog_border, bg_dialog);

        try batch.setLayerVisible(self.dict_build_layer, true);

        var results = try batch.send();
        results.deinit();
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
            else => if (self.cropping()) {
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

    const box_tl = "\u{250c}";
    const box_tr = "\u{2510}";
    const box_bl = "\u{2514}";
    const box_br = "\u{2518}";
    const box_h = "\u{2500}";
    const box_v = "\u{2502}";
    /// A text row's left and right edges: the border plus its one-cell
    /// pad, written as one chrome run so the pad is unselectable too and
    /// a wrapped selection's tint starts at the text, not the pad.
    const box_v_pad = box_v ++ " ";
    const pad_box_v = " " ++ box_v;

    /// `s` repeated `n` times into `buf` (sized by the caller for exactly
    /// that many copies) -- used to draw a solid horizontal border run
    /// without a `zig 0.17` `**` repeat operator, which no longer exists.
    fn repeatInto(buf: []u8, s: []const u8, n: usize) []const u8 {
        var i: usize = 0;
        while (i < n) : (i += 1) @memcpy(buf[i * s.len ..][0 .. s.len], s);
        return buf[0 .. n * s.len];
    }

    /// `repeatInto`, into a caller-freed allocation -- for a border whose
    /// width follows the window rather than a config cap.
    fn repeatAlloc(alloc: std.mem.Allocator, s: []const u8, n: usize) ![]u8 {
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
    fn chromeAt(b: *glyphwire.Client.Batch, layer: glyphwire.LayerHandle, row: usize, col: usize, text: []const u8, fg: glyphwire.Color, bg: glyphwire.Color) !void {
        try b.writeText(text, .{ .layer = layer, .row = row, .col = col, .fg = fg, .bg = bg, .selectable = false });
    }

    /// `chromeAt` continuing from wherever the last write left the
    /// cursor.
    fn chromeOn(b: *glyphwire.Client.Batch, layer: glyphwire.LayerHandle, text: []const u8, fg: glyphwire.Color, bg: glyphwire.Color) !void {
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
    fn writePanelRow(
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

    fn setMessage(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        self.message.set(fmt, args);
    }

    fn clearMessage(self: *Ui) void {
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

        // The follow-up question field, likewise: its editing keys, Enter
        // to ask, Escape to drop it. PgUp/PgDn still scroll the panel so
        // the answer above can be reread while typing.
        if (self.chatInput()) |field| {
            switch (field.handleKey(key, k.mods)) {
                .submit => return self.submitFollowUp(),
                .cancel => return self.closeFollowUp(),
                .moved, .edited => self.side_dirty = true,
                .ignored => if (key == .page_up) self.scrollSide(.up) else if (key == .page_down) self.scrollSide(.down),
            }
            return;
        }

        // The card editor's fields, likewise: see `editKey`.
        if (self.cardEdit()) |ed| return self.editKey(ed, k);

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
            .jumpForward => if (self.lookupHits() > 1) self.cycleLookupHit(1) else self.stepPage(@intCast(self.conf.jump_pages)),
            .jumpBack => if (self.lookupHits() > 1) self.cycleLookupHit(-1) else self.stepPage(-@as(i64, @intCast(self.conf.jump_pages))),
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
            .cycleDictScale => self.cycleDictTitleScale(),
            .cycleOcrScale => self.cycleOcrScale(),
            .startCard => self.startCard(),
            .startAi => self.startAi(),
            .askFollowUp => self.startFollowUp(),
            .toggleStudy => self.toggleStudy(),
            .markKnown => self.markLookup(true),
            .markUnknown => self.markLookup(false),
            .toggleBookmark => self.toggleBookmark(),
            .showBookmarks => self.showBookmarks(),
            .markPrev => self.moveMarkCursor(-1),
            .markNext => self.moveMarkCursor(1),
            .deleteMark => self.deleteMarkAtCursor(),
            .choose1 => self.chooseQuiz(0),
            .choose2 => self.chooseQuiz(1),
            .choose3 => self.chooseQuiz(2),
            .choose4 => self.chooseQuiz(3),

            .accept, .cancel, .recrop, .editCard, .nudgeLeft, .nudgeRight, .nudgeUp, .nudgeDown, .cropGrow, .cropShrink, .scrollPanelDown, .scrollPanelUp => switch (scope) {
                .card => try self.performCard(action),
                .confirm => if (action == .accept) self.confirmAi() else if (action == .cancel) self.clearAi(),
                .busy => if (action == .cancel) {
                    // A follow-up out cancels just that question; the
                    // translation and the earlier turns stay.
                    if (!self.cancelFollowUp()) self.clearAi();
                    self.setMessage("AI request cancelled", .{});
                    self.status_dirty = true;
                },
                .quiz => if (action == .cancel) self.clearAi(),
                .marks => if (action == .accept) self.jumpToMark() else if (action == .cancel) self.closeMarks(),
                .page => {},
            },
        }
    }

    /// How many entries the open lookup panel lists; 0 with none open.
    fn lookupHits(self: *const Ui) usize {
        const lk = self.lookup orelse return 0;
        return lk.count();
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
    /// 1. The digits of the goto prompt.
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

        if (self.chatInput()) |field| {
            if (try field.insert(self.alloc, text)) self.side_dirty = true;
            return;
        }
        if (self.cardEdit()) |ed| {
            const before = try self.sentenceBeforeEdit(ed);
            defer if (before) |b| self.alloc.free(b);
            if (try ed.fields[ed.focus].insert(self.alloc, text)) {
                self.side_dirty = true;
                if (before) |b| self.sentenceEdited(ed, b);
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
            if (ev.pressed) self.closeMarks();
            return;
        }
        // A card owns the button: the crop box takes the drag, and in the
        // preview a click on the page must not turn it or close the
        // dialog the card came from.
        if (self.card) |cd| if (cd.phase != .edit) return self.handleCropButton(ev);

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
            if (self.cardEdit()) |ed| return self.editSpanFromDialog(ed, td.anchor, td.active, td.moved);
            if (td.moved) {
                // A real selection: look up exactly what was dragged over
                // rather than guessing a word boundary, and leave the
                // selection as drawn so Ctrl+Shift+C still copies it.
                self.lookupSelection(td.anchor, td.active);
            } else if (self.onAiTag(td.anchor)) {
                // The ` a:AI ` tag: the same as pressing `a`. The zero-
                // width selection goes, but a highlighted lookup word
                // stays selected -- it is part of what gets asked about.
                if (self.lookup == null) self.client.clearSelection(self.dialog_layer) catch {};
                self.startAi();
            } else {
                // A click inside the dialog that never moved isn't a
                // selection; drop the zero-width one so it doesn't sit
                // there tinting a cell -- and try it as a word lookup
                // instead.
                self.client.clearSelection(self.dialog_layer) catch {};
                self.wordLookupAt(td.anchor);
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
    fn dialogTextPos(o: *const Ocr, p: glyphwire.SelectionPoint) ?struct { row_idx: usize, col: usize } {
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

    /// Resolves a stationary click at dialog-local point `p` (see
    /// `dialogPoint`) to a word and looks it up, replacing -- or, on no
    /// match, clearing -- `self.lookup`. A no-op with no dictionary
    /// loaded; also a no-op (clearing any open lookup) when the click
    /// landed on the border/pad rather than on text, since that's not a
    /// word either.
    ///
    /// No tokenizing happens here: `dict.lookup` is handed everything
    /// from the click point to the end of the *bubble* (`Ocr.text.joined`,
    /// not just the wrapped row, so a word split across a wrap is still
    /// found whole) and tries every prefix itself, the same trick Yomitan
    /// uses since Japanese has no spaces to split words on. The span of
    /// the hit being shown is then selected on the dialog layer
    /// (`highlightLookup`).
    fn wordLookupAt(self: *Ui, p: glyphwire.SelectionPoint) void {
        if (self.dict == null) return;
        const o = &(self.ocr orelse return);

        const pos = dialogTextPos(o, p) orelse return self.clearLookup();
        const row = o.text.rows[pos.row_idx];
        const byte_off = textByte(o, row, pos.col);
        if (byte_off >= row.len) return self.clearLookup();
        self.lookupAtByte(mokuro.rowOffset(o.text.joined, row) + byte_off);
    }

    /// Looks up the dialog's text from byte `start` on, as a click there
    /// would.
    fn lookupAtByte(self: *Ui, start: usize) void {
        const d = &(self.dict orelse return);
        const o = &(self.ocr orelse return);
        if (start >= o.text.joined.len) return;
        const m = dict_mod.lookup(
            self.alloc,
            d,
            if (self.freq) |*f| f else null,
            self.conf.frequency_order,
            o.text.joined[start..],
        ) catch null;
        self.setLookupFromMatch(m, start);
    }

    /// Resolves a completed drag inside the dialog (`a`/`b`, the anchor
    /// and release point, in either order) to source text and looks it
    /// up. The dragged text is the longest thing `dict.lookup` tries, so
    /// an exact match on it ranks first; shorter prefixes of it follow
    /// only as fallbacks, for a drag that overshot the word.
    ///
    /// The selection's end is inclusive -- the character under the
    /// release cell is part of it -- so the byte range runs to the end
    /// of that character (`mokuro.charEnd`), not to its start. (Treating
    /// it as exclusive used to drop the last character, so dragging over
    /// 面白い looked up 面白 and landed on 面.)
    ///
    /// `a` and `b` are clamped into the text region rather than rejected
    /// outright (`clampToText`) -- a drag that overshoots the border or
    /// pad, easy to do this close to a panel edge, still resolves to the
    /// nearest text instead of finding nothing.
    ///
    /// `Ocr.text.rows` are slices *into* `Ocr.text.joined` (see
    /// `mokuro.wrap`), so the span between two rows -- even across a
    /// multi-row selection -- is read straight out of `joined` by byte
    /// offset rather than reassembled row by row, which would either drop
    /// or duplicate whatever wrap folded into the seam between them.
    fn lookupSelection(self: *Ui, a: glyphwire.SelectionPoint, b: glyphwire.SelectionPoint) void {
        const d = &(self.dict orelse return);
        const o = &(self.ocr orelse return);
        const range = selectionBytes(o, a, b) orelse return self.clearLookup();
        const abs_start = range.start;
        const abs_end = range.end;
        const joined = o.text.joined;

        const m = dict_mod.lookup(
            self.alloc,
            d,
            if (self.freq) |*f| f else null,
            self.conf.frequency_order,
            joined[abs_start..abs_end],
        ) catch null;
        self.setLookupFromMatch(m, abs_start);
    }

    /// The byte range of the bubble's joined text a drag from `a` to `b`
    /// (either order) covers, the character under the later point
    /// included; null for no text or an empty range. See `lookupSelection`.
    fn selectionBytes(o: *const Ocr, a: glyphwire.SelectionPoint, b: glyphwire.SelectionPoint) ?struct { start: usize, end: usize } {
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
    fn charBytes(o: *const Ocr, p: glyphwire.SelectionPoint) ?struct { start: usize, end: usize } {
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
    fn textByte(o: *const Ocr, row: []const u8, at: usize) usize {
        return if (o.text.vertical) mokuro.charToByte(row, at) else mokuro.columnToByte(row, at);
    }

    /// Common tail of `wordLookupAt` and `lookupSelection`: keeps every
    /// ranked hit as `self.lookup`, shown one at a time via `hit` (`]`/`[`
    /// cycle through them, `cycleLookupHit`), and highlights the best
    /// one's span. `source_start` is where the looked-up text began in
    /// `Ocr.text.joined`. Clears any open lookup on no match.
    fn setLookupFromMatch(self: *Ui, m: ?dict_mod.Match, source_start: usize) void {
        const match = m orelse return self.clearLookup();
        self.clearLookup();
        // The two share a slot: a dictionary click replaces an AI answer
        // (and cancels a request still out).
        self.clearAi();
        self.lookup = .{ .match = match, .source_start = source_start };
        self.recordLookup(&self.lookup.?.match);
        self.side_dirty = true;
        self.side_reset_scroll = true;
        self.highlightLookup();
    }

    /// Selects the shown hit's span on the dialog layer -- the same as
    /// dragging it by hand -- so it's visible which word the panel is
    /// answering for, and Ctrl+Shift+C copies exactly that. Hits cover
    /// different lengths (食べ物, then 食べる, then 食), so this runs again
    /// on every `]`/`[` and the highlight resizes to match.
    fn highlightLookup(self: *Ui) void {
        const lk = self.lookup orelse return;
        self.highlightSpan(lk.source_start, lk.source_start + lk.current().source_len);
    }

    /// Tints bytes `[start, end)` of the dialog's text as its selection.
    fn highlightSpan(self: *Ui, start: usize, end: usize) void {
        const o = &(self.ocr orelse return);
        if (end <= start or end > o.text.joined.len) return;
        const pitch = o.pitch;
        if (o.text.vertical) {
            // Ends on the first and last characters' own slots; the
            // dialog layer's `selection_flow` makes everything between
            // them read down the columns. `row` is the column here.
            const span = mokuro.spanChars(o.text.joined, o.text.rows, start, end) orelse return;
            const n = o.text.rows.len;
            const col_cells = 2 * pitch;
            const first: glyphwire.SelectionPoint = .{ .above = -@as(i64, @intCast(span.first.col * pitch + 1)), .col = o.text.text_left + (n - 1 - span.first.row) * col_cells };
            const last: glyphwire.SelectionPoint = .{ .above = -@as(i64, @intCast(span.last.col * pitch + 1)), .col = o.text.text_left + (n - 1 - span.last.row) * col_cells };
            self.client.setSelection(self.dialog_layer, first, last) catch {};
            return;
        }
        const span = mokuro.spanCells(o.text.joined, o.text.rows, start, end) orelse return;
        // Text rows are 1-based on the panel (row 0 is the border) and
        // text columns start at 2 (border, then pad) -- see
        // `dialogTextPos`. At scale each display column is `pitch` cells,
        // and the inclusive end runs to the last of them. Both ends sit
        // on glyph rows; the host extends the tint down over the rows a
        // scaled glyph draws into (`core.Cell.under_scaled`).
        const first: glyphwire.SelectionPoint = .{ .above = -@as(i64, @intCast(span.first.row * pitch + 1)), .col = span.first.col * pitch + 2 };
        const last: glyphwire.SelectionPoint = .{ .above = -@as(i64, @intCast(span.last.row * pitch + 1)), .col = span.last.col * pitch + pitch - 1 + 2 };
        self.client.setSelection(self.dialog_layer, first, last) catch {};
    }

    fn clearLookup(self: *Ui) void {
        const lk = self.lookup orelse return;
        lk.match.deinit(self.alloc);
        self.lookup = null;
        self.side_dirty = true;
    }

    /// `]`/`[` while the lookup panel is showing more than one hit --
    /// see `Ui.handleText`, which only routes here instead of its own
    /// page-jump binding when that condition holds. Wraps at both ends.
    fn cycleLookupHit(self: *Ui, delta: i64) void {
        if (self.lookup == null) return;
        const n: i64 = @intCast(self.lookup.?.count());
        if (n <= 1) return;
        const idx = @mod(@as(i64, @intCast(self.lookup.?.entry)) + delta, n);
        self.lookup.?.entry = @intCast(idx);
        self.side_dirty = true;
        // Deliberately *not* `side_reset_scroll`: the list stays put and
        // `renderLookup` scrolls only as far as it must to bring the newly
        // focused entry into view, so cycling reads as moving down a list
        // rather than as replacing the panel.
        self.highlightLookup();
    }

    /// `s` -- cycles the lookup panel's title size for the rest of the
    /// session (`conf.dictionary_title_scale` is only the starting
    /// value). Redraws immediately if a lookup is already showing.
    fn cycleDictTitleScale(self: *Ui) void {
        self.dict_title_scale = switch (self.dict_title_scale) {
            .x1 => .x1_5,
            .x1_5 => .x2,
            .x2 => .x3,
            .x3 => .x1,
        };
        if (self.lookup != null) self.side_dirty = true;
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
    fn scrollSide(self: *Ui, dir: enum { up, down }) void {
        const step = @max(self.side_rect.rows -| 1, 1);
        self.side_scroll = switch (dir) {
            .up => self.side_scroll -| step,
            .down => @min(self.side_scroll + step, self.side_max_scroll),
        };
        self.client.setLayerScrollOffset(self.dict_layer, self.side_scroll, 0) catch {};
    }

    // -- AI lookup --------------------------------------------------------

    fn aiSending(self: *const Ui) bool {
        const panel = self.ai orelse return false;
        if (panel.chat) |ch| if (ch.request != null) return true;
        return panel.phase == .sending;
    }

    /// `a`, or a click on the dialog's ` a:AI ` tag: ask about the open
    /// bubble. Opens the AI panel in the side slot and, in order: answers
    /// from the cache when it can (no confirm, nothing sent), reports a
    /// missing API key, waits on the first-send confirmation, or sends.
    fn startAi(self: *Ui) void {
        if (!self.conf.ai_lookup) {
            self.setMessage("AI lookup is off -- set ai_lookup = true in read.conf.lua", .{});
            self.status_dirty = true;
            return;
        }
        const o = &(self.ocr orelse return);
        if (o.current() == null or o.hidden) return;
        // One request at a time; `a` again while it's out is a no-op
        // rather than a second bill.
        if (self.aiSending()) return;
        // Study mode guesses first: the question, and only once it is
        // answered does `a` again fetch the translation.
        const kind: @FieldType(AiPanel, "kind") = if (self.studying and !self.quizAnswered()) .quiz else .translate;
        self.openAi(o, kind) catch |err| {
            self.setMessage("AI lookup failed ({t})", .{err});
            self.status_dirty = true;
        };
    }

    /// Whether the side panel holds an answered quiz about the open bubble.
    fn quizAnswered(self: *const Ui) bool {
        const panel = self.ai orelse return false;
        const o = self.ocr orelse return false;
        const q = switch (panel.phase) {
            .quiz => |q| q,
            else => return false,
        };
        return q.picked != null and panel.page == self.page + 1 and o.at != null and panel.block == o.at.?;
    }

    fn openAi(self: *Ui, o: *Ocr, kind: @FieldType(AiPanel, "kind")) !void {
        const alloc = self.alloc;
        const at = o.at orelse return;
        if (o.current() == null) return;

        // The word the dictionary panel is showing, when there is one --
        // read out before `clearLookup` below drops it.
        const highlight = try alloc.dupe(u8, if (self.lookup) |lk| blk: {
            const end = @min(lk.source_start + lk.current().source_len, o.text.joined.len);
            break :blk o.text.joined[@min(lk.source_start, end)..end];
        } else "");
        errdefer alloc.free(highlight);

        const prompt = if (kind == .quiz) try self.buildQuizPrompt(o) else try self.buildAiPrompt(o, highlight);
        errdefer prompt.deinit(alloc);

        self.clearLookup();
        self.clearAi();
        self.ai = .{
            .phase = .confirm,
            .kind = kind,
            .prompt = prompt,
            .key = ai_cache.key(self.conf.ai_provider, self.conf.aiModel(), prompt),
            .page = self.page + 1,
            .block = at,
            .highlight = highlight,
        };
        self.side_dirty = true;
        self.side_reset_scroll = true;
        const panel = &self.ai.?;

        if (self.cacheGet(panel.key)) |text| {
            if (kind == .quiz) {
                defer alloc.free(text);
                self.takeQuizAnswer(panel, text);
            } else {
                panel.phase = .{ .answer = text };
                self.openChat(panel);
            }
            return;
        }
        if (self.conf.ai_provider.needsKey() and self.ai_api_key == null) {
            panel.phase = .{ .failure = try std.fmt.allocPrint(
                alloc,
                "No API key: ${s} is not set. Export it before starting gw-read, or point ai_api_key_env at the variable that holds it.",
                .{self.conf.aiApiKeyEnv()},
            ) };
            return;
        }
        // Stays on `.confirm` until Enter.
        if (!self.ai_confirmed) return;
        self.sendAi();
    }

    /// The AI request for the open bubble, asking about `highlight` when
    /// it isn't empty. Shared by `openAi` and the card's cache check
    /// (`cachedAiAnswer`), which has to rebuild the exact prompt to find
    /// the answer it was cached under.
    fn buildAiPrompt(self: *Ui, o: *Ocr, highlight: []const u8) !ai.Prompt {
        const alloc = self.alloc;
        const ctx = try self.bubbleContext(o);
        defer ctx.deinit(alloc);

        return ai.buildPrompt(alloc, self.conf.ai_prompt, .{
            .dialog = ctx.dialog,
            .highlight = if (highlight.len > 0) highlight else null,
            .previous = ctx.previous,
            .next = ctx.next,
            .title = if (self.conf.ai_include_book_info) ai.bookTitle(self.book.path) else null,
            .page = if (self.conf.ai_include_book_info) self.page + 1 else null,
        });
    }

    /// The open bubble's text, and the bubbles either side in reading
    /// order when `ai_include_neighbor_dialog` asks for them -- context
    /// for a line that only makes sense as a reply. What the translation,
    /// the quiz and a follow-up question all send. Owned.
    const BubbleContext = struct {
        dialog: []u8,
        previous: ?[]u8 = null,
        next: ?[]u8 = null,

        fn deinit(self: BubbleContext, alloc: std.mem.Allocator) void {
            alloc.free(self.dialog);
            if (self.previous) |p| alloc.free(p);
            if (self.next) |n| alloc.free(n);
        }
    };

    fn bubbleContext(self: *Ui, o: *Ocr) !BubbleContext {
        const alloc = self.alloc;
        const page = o.page orelse return error.NoOcrPage;
        const at = o.at orelse return error.NoOcrBlock;
        const block = o.current() orelse return error.NoOcrBlock;

        var ctx: BubbleContext = .{ .dialog = try mokuro.joinLines(alloc, block.lines) };
        errdefer ctx.deinit(alloc);
        if (self.conf.ai_include_neighbor_dialog) {
            if (at > 0) ctx.previous = try mokuro.joinLines(alloc, page.blocks[o.order.items[at - 1]].lines);
            if (at + 1 < o.order.items.len) ctx.next = try mokuro.joinLines(alloc, page.blocks[o.order.items[at + 1]].lines);
        }
        return ctx;
    }

    /// Study mode's question about the open bubble (gw-yomi's `quiz`):
    /// the bubble, its neighbours when `ai_include_neighbor_dialog` asks
    /// for them, the `learn_level`, and the words the learner model says
    /// are new or shaky, so the wrong answers are built around those.
    /// Never the book's name: the question doesn't need it.
    fn buildQuizPrompt(self: *Ui, o: *Ocr) !ai.Prompt {
        const alloc = self.alloc;
        const ctx = try self.bubbleContext(o);
        defer ctx.deinit(alloc);

        // As written in the bubble, which is what the model can find.
        var unfamiliar: std.ArrayList([]const u8) = .empty;
        defer unfamiliar.deinit(alloc);
        const toks = self.studyTokens();
        if (self.study) |*s| for (toks) |t| {
            if (s.status(t) == .known) continue;
            if (t.start + t.len > o.text.joined.len) continue;
            try unfamiliar.append(alloc, o.text.joined[t.start..][0..t.len]);
        };

        return quiz_mod.buildPrompt(alloc, .{
            .dialog = ctx.dialog,
            .previous = ctx.previous,
            .next = ctx.next,
            .level = self.conf.learn_level,
            .unfamiliar = unfamiliar.items,
        });
    }

    /// A quiz answer's text (fresh or cached) into the panel: parsed and
    /// shuffled, or a failure saying the model didn't keep to the format.
    fn takeQuizAnswer(self: *Ui, panel: *AiPanel, text: []const u8) void {
        var q = quiz_mod.parse(self.alloc, text) catch |err| {
            const msg = std.fmt.allocPrint(self.alloc, "couldn't read the quiz ({t}). The model said:\n\n{s}", .{ err, text[0..@min(text.len, 600)] }) catch return;
            panel.phase = .{ .failure = msg };
            return;
        };
        var seed: [8]u8 = undefined;
        self.client.io.random(&seed);
        q.shuffle(std.mem.readInt(u64, &seed, .little));
        panel.phase = .{ .quiz = .{ .q = q } };
    }

    /// Enter on the confirmation: send, and don't ask again this session.
    fn confirmAi(self: *Ui) void {
        self.ai_confirmed = true;
        self.sendAi();
    }

    /// Starts the request for `self.ai`'s prompt on a background task.
    fn sendAi(self: *Ui) void {
        const panel = &(self.ai orelse return);
        const alloc = self.alloc;
        const io = self.client.io;
        const provider = self.conf.ai_provider;

        const job = ai.Job.create(alloc, io, .{
            .provider = provider,
            .endpoint = self.conf.aiEndpoint(),
            .model = self.conf.aiModel(),
            .api_key = if (provider.needsKey()) self.ai_api_key else null,
            .prompt = panel.prompt,
        }) catch return self.failAi("out of memory building the request");
        const future = io.concurrent(ai.Job.run, .{job}) catch |err| {
            job.destroy();
            const msg = std.fmt.allocPrint(alloc, "couldn't start the request ({t})", .{err}) catch return;
            panel.phase = .{ .failure = msg };
            self.side_dirty = true;
            return;
        };
        panel.phase = .{ .sending = .{ .job = job, .future = future, .started = std.Io.Clock.awake.now(io) } };
        panel.shown_secs = 0;
        self.side_dirty = true;
    }

    fn failAi(self: *Ui, msg: []const u8) void {
        const panel = &(self.ai orelse return);
        const copy = self.alloc.dupe(u8, msg) catch return;
        panel.phase = .{ .failure = copy };
        self.side_dirty = true;
    }

    /// Once a tick while a request is out: collect it when it's done,
    /// otherwise keep the elapsed counter on the panel current.
    fn pollAi(self: *Ui) void {
        self.pollFollowUp();
        const panel = &(self.ai orelse return);
        const sending = switch (panel.phase) {
            .sending => |s| s,
            else => return,
        };
        const io = self.client.io;
        if (!sending.job.done.load(.acquire)) {
            const secs: u64 = @intCast(@max(sending.started.durationTo(std.Io.Clock.awake.now(io)).toSeconds(), 0));
            if (secs != panel.shown_secs) {
                panel.shown_secs = secs;
                self.side_dirty = true;
            }
            return;
        }

        var future = sending.future;
        future.await(io);
        const result = sending.job.takeResult();
        sending.job.destroy();

        self.side_dirty = true;
        self.side_reset_scroll = true;
        const answer = result orelse return self.failAi("the request produced no result");
        switch (answer) {
            .failure => |msg| panel.phase = .{ .failure = msg },
            .text => |raw| {
                defer self.alloc.free(raw);
                if (panel.kind == .quiz) {
                    // Cached raw, and only once it parses: a reply that
                    // broke the format should be asked for again, not
                    // served from the cache forever.
                    self.takeQuizAnswer(panel, raw);
                    if (panel.phase == .quiz) self.cachePut(panel, raw);
                    return;
                }
                const text = ai.plainText(self.alloc, raw) catch return self.failAi("out of memory");
                panel.phase = .{ .answer = text };
                self.cachePut(panel, text);
                self.openChat(panel);
            },
        }
    }

    /// Drops the AI panel. A request still out is cancelled -- the
    /// future is cancelled and awaited before its job is freed, so the
    /// background task never touches freed memory.
    fn clearAi(self: *Ui) void {
        const panel = &(self.ai orelse return);
        switch (panel.phase) {
            .sending => |s| {
                var future = s.future;
                future.cancel(self.client.io);
                s.job.destroy();
            },
            .answer, .failure => |text| self.alloc.free(text),
            .quiz => |*q| q.q.deinit(),
            .confirm => {},
        }
        if (panel.chat) |*ch| self.dropChat(ch);
        panel.prompt.deinit(self.alloc);
        self.alloc.free(panel.highlight);
        self.ai = null;
        self.side_dirty = true;
    }

    /// The cache, opened on first use. Null when caching is off, there's
    /// no config directory to keep it in, or it failed to open once
    /// already this session.
    fn aiCache(self: *Ui) ?*ai_cache.Cache {
        if (!self.conf.ai_cache or self.ai_cache_failed) return null;
        if (self.ai_cache) |*cch| return cch;
        const dir = self.config_dir orelse return null;
        const path = std.fs.path.joinZ(self.alloc, &.{ dir, ai_cache.file_name }) catch return null;
        defer self.alloc.free(path);
        // SQLite does its own file I/O and won't create the directory.
        std.Io.Dir.cwd().createDirPath(self.client.io, dir) catch {};
        self.ai_cache = ai_cache.Cache.open(path) catch |err| {
            std.log.warn("gw-read: couldn't open the AI cache '{s}' ({t}); answers won't be kept", .{ path, err });
            self.ai_cache_failed = true;
            return null;
        };
        return &self.ai_cache.?;
    }

    fn cacheGet(self: *Ui, key: ai_cache.Key) ?[]u8 {
        const cch = self.aiCache() orelse return null;
        return cch.get(self.alloc, key) catch null;
    }

    fn cachePut(self: *Ui, panel: *const AiPanel, text: []const u8) void {
        const cch = self.aiCache() orelse return;
        cch.put(panel.key, text, .{
            .title = ai.bookTitle(self.book.path),
            .page = panel.page,
            .block = panel.block,
            .highlight = panel.highlight,
            .provider = self.conf.ai_provider,
            .model = self.conf.aiModel(),
        }) catch |err| std.log.warn("gw-read: couldn't cache the AI answer ({t})", .{err});
    }

    // -- follow-up chat ----------------------------------------------------

    /// Starts the panel's chat once a translation is showing, with the
    /// transcript cached for this translation when there is one.
    fn openChat(self: *Ui, panel: *AiPanel) void {
        if (panel.kind != .translate or panel.chat != null) return;
        var ch: Chat = .{
            .arena = .init(self.alloc),
            .key = ai_cache.chatKey(self.conf.ai_provider, self.conf.aiModel(), panel.prompt),
        };
        if (self.cacheGet(ch.key)) |text| {
            defer self.alloc.free(text);
            if (chat_mod.parseTranscript(ch.arena.allocator(), text)) |t| {
                ch.turns.appendSlice(ch.arena.allocator(), t.turns) catch {};
            } else |err| std.log.warn("gw-read: couldn't read a cached chat ({t}); starting it afresh", .{err});
        }
        panel.chat = ch;
    }

    fn dropChat(self: *Ui, ch: *Chat) void {
        _ = self.cancelFollowUp();
        if (ch.input) |*field| field.deinit(self.alloc);
        if (ch.failure) |f| self.alloc.free(f);
        ch.arena.deinit();
    }

    /// The panel's chat, when there is one.
    fn openPanelChat(self: *Ui) ?*Chat {
        if (self.ai) |*panel| if (panel.chat) |*ch| return ch;
        return null;
    }

    /// The question field, while it is open.
    fn chatInput(self: *Ui) ?*LineEdit {
        const ch = self.openPanelChat() orelse return null;
        if (ch.input) |*field| return field;
        return null;
    }

    /// `i`: opens the question field under the translation.
    fn startFollowUp(self: *Ui) void {
        const ch = self.openPanelChat() orelse {
            self.setMessage("a follow-up needs an AI translation showing -- press a first", .{});
            self.status_dirty = true;
            return;
        };
        if (ch.request != null or ch.input != null) return;
        ch.input = .empty;
        ch.reveal_end = true;
        self.side_dirty = true;
    }

    fn closeFollowUp(self: *Ui) void {
        const ch = self.openPanelChat() orelse return;
        if (ch.input) |*field| field.deinit(self.alloc);
        ch.input = null;
        self.side_dirty = true;
    }

    /// Enter in the question field: sends the question with the bubble,
    /// the translation and the turns so far. Typing a question and
    /// pressing Enter is consent enough to send it, so it also counts as
    /// the session's first-send confirmation.
    fn submitFollowUp(self: *Ui) void {
        const alloc = self.alloc;
        const panel = &(self.ai orelse return);
        const ch = &(panel.chat orelse return);
        const field = &(ch.input orelse return);
        const question = std.mem.trim(u8, field.text(), " \t");
        if (question.len == 0) return self.closeFollowUp();
        const translation = switch (panel.phase) {
            .answer => |t| t,
            else => return,
        };

        const failed = struct {
            fn set(ui: *Ui, c: *Chat, comptime fmt: []const u8, args: anytype) void {
                if (c.failure) |f| ui.alloc.free(f);
                c.failure = std.fmt.allocPrint(ui.alloc, fmt, args) catch null;
                c.reveal_end = true;
                ui.side_dirty = true;
            }
        }.set;

        // The panel follows the bubble it was opened on; a follow-up
        // about another bubble would send the wrong text.
        const o = &(self.ocr orelse return);
        if (o.at == null or o.at.? != panel.block or panel.page != self.page + 1)
            return failed(self, ch, "the panel is about another bubble -- press a on this one first", .{});
        if (self.conf.ai_provider.needsKey() and self.ai_api_key == null)
            return failed(self, ch, "No API key: ${s} is not set.", .{self.conf.aiApiKeyEnv()});

        const ctx = self.bubbleContext(o) catch |err| return failed(self, ch, "couldn't read the bubble ({t})", .{err});
        defer ctx.deinit(alloc);
        const prompt = chat_mod.buildPrompt(alloc, .{
            .dialog = ctx.dialog,
            .previous = ctx.previous,
            .next = ctx.next,
            .translation = translation,
            .history = ch.turns.items,
            .question = question,
            .level = self.conf.learn_level,
        }) catch return failed(self, ch, "out of memory building the question", .{});
        // The job keeps its own copy.
        defer prompt.deinit(alloc);

        const provider = self.conf.ai_provider;
        const io = self.client.io;
        const job = ai.Job.create(alloc, io, .{
            .provider = provider,
            .endpoint = self.conf.aiEndpoint(),
            .model = self.conf.aiModel(),
            .api_key = if (provider.needsKey()) self.ai_api_key else null,
            .prompt = prompt,
        }) catch return failed(self, ch, "out of memory building the request", .{});
        const owned_question = alloc.dupe(u8, question) catch {
            job.destroy();
            return failed(self, ch, "out of memory", .{});
        };
        const future = io.concurrent(ai.Job.run, .{job}) catch |err| {
            job.destroy();
            alloc.free(owned_question);
            return failed(self, ch, "couldn't start the request ({t})", .{err});
        };
        self.ai_confirmed = true;
        if (ch.failure) |f| alloc.free(f);
        ch.failure = null;
        field.deinit(alloc);
        ch.input = null;
        ch.request = .{ .job = job, .future = future, .started = std.Io.Clock.awake.now(io), .question = owned_question };
        panel.shown_secs = 0;
        ch.reveal_end = true;
        self.side_dirty = true;
    }

    /// Cancels a follow-up that's out. False when there wasn't one.
    fn cancelFollowUp(self: *Ui) bool {
        const ch = self.openPanelChat() orelse return false;
        const req = ch.request orelse return false;
        var future = req.future;
        future.cancel(self.client.io);
        req.job.destroy();
        self.alloc.free(req.question);
        ch.request = null;
        self.side_dirty = true;
        return true;
    }

    /// Once a tick while a follow-up is out, like `pollAi` for the
    /// panel's own request.
    fn pollFollowUp(self: *Ui) void {
        const panel = &(self.ai orelse return);
        const ch = &(panel.chat orelse return);
        const req = ch.request orelse return;
        const io = self.client.io;
        if (!req.job.done.load(.acquire)) {
            const secs: u64 = @intCast(@max(req.started.durationTo(std.Io.Clock.awake.now(io)).toSeconds(), 0));
            if (secs != panel.shown_secs) {
                panel.shown_secs = secs;
                self.side_dirty = true;
            }
            return;
        }

        var future = req.future;
        future.await(io);
        const result = req.job.takeResult();
        req.job.destroy();
        ch.request = null;
        defer self.alloc.free(req.question);
        ch.reveal_end = true;
        self.side_dirty = true;

        const answer = result orelse {
            ch.failure = self.alloc.dupe(u8, "the request produced no result") catch null;
            return;
        };
        switch (answer) {
            .failure => |msg| ch.failure = msg,
            .text => |raw| {
                defer self.alloc.free(raw);
                self.takeFollowUp(panel, ch, req.question, raw) catch {
                    ch.failure = self.alloc.dupe(u8, "out of memory reading the reply") catch null;
                };
            },
        }
    }

    /// A reply into the transcript: its points logged as `explain`
    /// events, the transcript re-cached.
    fn takeFollowUp(self: *Ui, panel: *const AiPanel, ch: *Chat, question: []const u8, raw: []const u8) !void {
        var reply = try chat_mod.parse(self.alloc, raw);
        defer reply.deinit();

        const a = ch.arena.allocator();
        const points = try a.alloc(chat_mod.Point, reply.points.len);
        for (reply.points, points) |p, *dst| dst.* = .{
            .item = try a.dupe(u8, p.item),
            .category = try a.dupe(u8, p.category),
            .note = try a.dupe(u8, p.note),
        };
        try ch.turns.append(a, .{
            .question = try a.dupe(u8, question),
            .answer = try ai.plainText(a, reply.answer),
            .points = points,
        });

        if (self.study) |*st| {
            for (points) |p| st.record(self.bubbleEvent(chat_mod.explainEvent(p)));
            if (points.len > 0) {
                self.dialog_dirty = true;
                self.setMessage("{d} study point{s} logged", .{ points.len, if (points.len == 1) "" else "s" });
                self.status_dirty = true;
            }
        }

        const cch = self.aiCache() orelse return;
        const text = try chat_mod.encodeTranscript(self.alloc, ch.turns.items);
        defer self.alloc.free(text);
        cch.put(ch.key, text, .{
            .title = ai.bookTitle(self.book.path),
            .page = panel.page,
            .block = panel.block,
            .highlight = panel.highlight,
            .provider = self.conf.ai_provider,
            .model = self.conf.aiModel(),
        }) catch |err| std.log.warn("gw-read: couldn't cache the chat ({t})", .{err});
    }

    /// The chat under the translation: each question, its answer and the
    /// points it logged, then the field, the wait or the key hint.
    fn appendChat(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), ch: *const Chat, width: usize) !void {
        for (ch.turns.items) |t| {
            try lines.append(a, .{ .text = "" });
            try appendWrapped(a, lines, try std.fmt.allocPrint(a, "> {s}", .{t.question}), width, fg_lookup_term);
            try appendWrapped(a, lines, t.answer, width, fg_dialog);
            for (t.points) |p| {
                const name = if (std.mem.indexOfScalar(u8, p.item, ':')) |i| p.item[i + 1 ..] else p.item;
                const line = try std.fmt.allocPrint(a, "  + {s}  {s}{s}{s}", .{ p.category, name, if (p.note.len > 0) " -- " else "", p.note });
                try appendWrapped(a, lines, line, width, fg_dim);
            }
        }
        try lines.append(a, .{ .text = "" });
        if (ch.request) |req| {
            try appendWrapped(a, lines, try std.fmt.allocPrint(a, "> {s}", .{req.question}), width, fg_lookup_term);
            const secs = req.started.durationTo(std.Io.Clock.awake.now(self.client.io)).toSeconds();
            try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "Asking...  {d}s        Esc  cancel", .{secs}), .fg = fg_dim });
            return;
        }
        if (ch.failure) |f| {
            try appendWrapped(a, lines, f, width, fg_warn);
            try lines.append(a, .{ .text = "" });
        }
        if (ch.input) |field| {
            // The caret as a bar at its byte offset: the field is short
            // and redrawn whole, so there's no grid caret to place.
            const t = field.text();
            try appendWrapped(a, lines, try std.fmt.allocPrint(a, "> {s}\u{258f}{s}", .{ t[0..field.caret], t[field.caret..] }), width, fg_lookup_term);
            const hint = if (self.ai_confirmed)
                "Enter  ask        Esc  cancel"
            else
                try std.fmt.allocPrint(a, "Enter  ask {s}        Esc  cancel", .{self.conf.ai_provider.label()});
            try lines.append(a, .{ .text = hint, .fg = fg_dim });
            return;
        }
        try lines.append(a, .{ .text = "i  ask a follow-up", .fg = fg_dim });
    }

    // -- Anki cards -------------------------------------------------------

    /// The statusline's middle while the crop box is up: the whole
    /// control set, since nothing else on screen says what the box does.
    const crop_hint = "card image: drag move / edge or alt+drag resize / + - size / enter use / esc none";

    fn cropping(self: *const Ui) bool {
        const cd = self.card orelse return false;
        return cd.phase == .crop;
    }

    /// Whether a card has a request out, so `run` keeps ticking to
    /// notice it finish.
    fn cardBusy(self: *const Ui) bool {
        const cd = self.card orelse return false;
        if (cd.phase == .edit and cd.phase.edit.request != null) return true;
        return cd.probe != null or cd.phase == .sending;
    }

    fn cardMessage(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        self.setMessage(fmt, args);
        self.status_dirty = true;
    }

    /// `c`: start a card from whatever the side panel is showing -- a
    /// dictionary lookup (a word card), or an AI answer (a word card
    /// around its highlighted word, else a sentence card). Captures the
    /// note, starts the audio probe and puts the crop box up.
    fn startCard(self: *Ui) void {
        if (!self.conf.anki_cards) return self.cardMessage("Anki cards are off -- set anki_cards = true in read.conf.lua", .{});
        const o = &(self.ocr orelse return self.cardMessage("Anki cards need a book with mokuro OCR", .{}));
        const page = o.page orelse return;
        const block = o.current() orelse return self.cardMessage("open a bubble and click a word first", .{});

        const note = self.captureNote(o) catch |err| return self.cardMessage("couldn't start the card ({t})", .{err});
        var captured = note orelse return self.cardMessage("click a word to look it up, or ask the AI (a), then press c", .{});
        const bubble = self.alloc.dupe(u8, o.text.joined) catch {
            captured.deinit(self.alloc);
            return self.cardMessage("couldn't start the card (out of memory)", .{});
        };

        const bounds: crop.Size = .{ .w = self.page_px.w, .h = self.page_px.h };
        self.card = .{
            .note = captured,
            .bubble = bubble,
            .phase = .{ .crop = .{} },
            .box = crop.initial(self.ocrImageRect(page, block.box), bounds),
        };
        self.startAudioProbe();
        self.enterCrop();
    }

    /// The note for the open bubble, or null when neither side panel has
    /// anything to make a card from.
    fn captureNote(self: *Ui, o: *Ocr) !?anki.Note {
        const alloc = self.alloc;
        const sentence = o.text.joined;
        const book = ai.bookTitle(self.book.path);
        const audio = self.conf.anki_audio_url;

        if (self.lookup) |lk| {
            const hit = lk.current();
            const start = @min(lk.source_start, sentence.len);
            const end = @min(start + hit.source_len, sentence.len);
            const answer = self.cachedAiAnswer(o, sentence[start..end]);
            defer if (answer) |a| alloc.free(a);
            return try anki.Note.create(alloc, .{
                .term = hit.entry.term,
                .reading = hit.entry.reading,
                .sentence = sentence,
                .span_start = start,
                .span_end = end,
                .glossary = hit.entry.glossary,
                .ai = answer orelse "",
                .book = book,
                .page = self.page + 1,
                .audio_template = audio,
            });
        }

        const panel = self.ai orelse return null;
        const answer = switch (panel.phase) {
            .answer => |text| text,
            else => return null,
        };
        // A word was highlighted when the AI was asked: the card is about
        // that word, with the answer as its notes.
        if (panel.highlight.len > 0) if (self.dict) |*d| if (std.mem.indexOf(u8, sentence, panel.highlight)) |start| {
            const end = start + panel.highlight.len;
            const freq: ?*dict_mod.Dict = if (self.freq) |*f| f else null;
            if (dict_mod.lookup(alloc, d, freq, self.conf.frequency_order, sentence[start..end]) catch null) |m| {
                defer m.deinit(alloc);
                const hit = m.hits[0];
                return try anki.Note.create(alloc, .{
                    .term = hit.entry.term,
                    .reading = hit.entry.reading,
                    .sentence = sentence,
                    .span_start = start,
                    .span_end = start + hit.source_len,
                    .glossary = hit.entry.glossary,
                    .ai = answer,
                    .book = book,
                    .page = self.page + 1,
                    .audio_template = audio,
                });
            }
        };
        // No word: a sentence card, the bubble as its term and the
        // translation as its meaning.
        return try anki.Note.create(alloc, .{
            .kind = .sentence,
            .term = sentence,
            .sentence = sentence,
            .ai = answer,
            .book = book,
            .page = self.page + 1,
        });
    }

    /// An AI answer for the open bubble from the cache, if the bubble has
    /// been asked about -- about `word` first, then about the bubble with
    /// no word highlighted. Never sends anything. Owned.
    fn cachedAiAnswer(self: *Ui, o: *Ocr, word: []const u8) ?[]u8 {
        if (!self.conf.ai_lookup) return null;
        for ([_][]const u8{ word, "" }) |highlight| {
            const prompt = self.buildAiPrompt(o, highlight) catch return null;
            defer prompt.deinit(self.alloc);
            if (self.cacheGet(ai_cache.key(self.conf.ai_provider, self.conf.aiModel(), prompt))) |text| return text;
        }
        return null;
    }

    /// A mokuro box in page-image pixels -- `ocrScale` without the zoom.
    fn ocrImageRect(self: *const Ui, page: *const mokuro.Page, box: mokuro.Box) crop.Rect {
        const k = self.ocrScale(page);
        const sx = k.x / self.layout.scale;
        const sy = k.y / self.layout.scale;
        const x: i64 = @intFromFloat(@as(f32, @floatFromInt(box.x1)) * sx);
        const y: i64 = @intFromFloat(@as(f32, @floatFromInt(box.y1)) * sy);
        return .{
            .x = x,
            .y = y,
            .w = @as(i64, @intFromFloat(@as(f32, @floatFromInt(box.x2)) * sx)) - x,
            .h = @as(i64, @intFromFloat(@as(f32, @floatFromInt(box.y2)) * sy)) - y,
        };
    }

    fn startAudioProbe(self: *Ui) void {
        const cd = &(self.card orelse return);
        if (cd.note.audio != .unknown or !anki.isJpodUrl(cd.note.audio_url)) return;
        const io = self.client.io;
        const job = anki.Job.create(self.alloc, io, .probe, cd.note.audio_url, "") catch return;
        const future = io.concurrent(anki.Job.run, .{job}) catch {
            job.destroy();
            return;
        };
        cd.probe = .{ .job = job, .future = future };
    }

    fn enterCrop(self: *Ui) void {
        const cd = &(self.card orelse return);
        cd.phase = .{ .crop = .{} };
        self.crop_dirty = true;
        self.dialog_dirty = true;
        self.hints_dirty = true;
        self.side_dirty = true;
        self.status_dirty = true;
    }

    /// Crop done (with or without an image): on to the preview, and the
    /// dialog and marks come back.
    fn leaveCrop(self: *Ui) void {
        const cd = &(self.card orelse return);
        cd.phase = .preview;
        self.crop_dirty = true;
        self.dialog_dirty = true;
        self.hints_dirty = true;
        self.side_dirty = true;
        self.side_reset_scroll = true;
        self.status_dirty = true;
    }

    /// Enter on the crop: cut the box out of the page and keep it as the
    /// card's image. A page that won't re-read or re-decode costs the
    /// image, not the card.
    fn acceptCrop(self: *Ui) void {
        const cd = &(self.card orelse return);
        const bytes = self.book.readPage(self.alloc, self.page) catch |err| {
            self.cardMessage("couldn't re-read the page for the image ({t}); card has no image", .{err});
            return self.leaveCrop();
        };
        defer self.alloc.free(bytes);
        const encoded = crop.encodeJpeg(self.alloc, bytes, cd.box, .{
            .max_w = @intCast(self.conf.anki_image_max_width),
            .max_h = @intCast(self.conf.anki_image_max_height),
            .quality = @intCast(self.conf.anki_image_quality),
        }) catch |err| {
            self.cardMessage("couldn't make the image ({t}); card has no image", .{err});
            return self.leaveCrop();
        };
        cd.note.setImage(self.alloc, .{ .jpeg = encoded.jpeg, .width = encoded.width, .height = encoded.height });
        self.leaveCrop();
    }

    // -- bookmarks ---------------------------------------------------------

    /// The bookmark store, opened on first use. Null (and the status line
    /// says why) with no config directory or a file that won't open.
    fn marksStore(self: *Ui) ?*bookmarks_mod.Store {
        if (self.marks_store) |*s| return s;
        const dir = self.config_dir orelse {
            self.setMessage("no config directory to keep bookmarks in", .{});
            self.status_dirty = true;
            return null;
        };
        const path = std.fs.path.join(self.alloc, &.{ dir, bookmarks_mod.file_name }) catch return null;
        defer self.alloc.free(path);
        self.marks_store = bookmarks_mod.Store.open(self.alloc, path) catch |err| {
            self.setMessage("couldn't open {s} ({t})", .{ bookmarks_mod.file_name, err });
            self.status_dirty = true;
            return null;
        };
        return &self.marks_store.?;
    }

    /// `b`: bookmarks the open bubble, with the word looked up in it if
    /// there is one, or takes the bubble's bookmark away.
    fn toggleBookmark(self: *Ui) void {
        self.status_dirty = true;
        const o = &(self.ocr orelse return self.setMessage("bookmarks need a book with mokuro OCR", .{}));
        const at = o.at orelse return self.setMessage("open a bubble to bookmark it (tab, or click it)", .{});
        if (at >= o.order.items.len or o.text.joined.len == 0) return;
        const block = o.order.items[at];
        const store = self.marksStore() orelse return;

        const existing = store.find(self.book.path, self.page, block) catch |err|
            return self.setMessage("couldn't read the bookmarks ({t})", .{err});
        if (existing) |id| {
            store.delete(id) catch |err| return self.setMessage("couldn't remove the bookmark ({t})", .{err});
            return self.setMessage("bookmark removed", .{});
        }

        const text = o.text.joined;
        var word: []const u8 = "";
        var word_start: usize = 0;
        if (self.lookup) |lk| {
            const start = @min(lk.source_start, text.len);
            word = text[start..@min(start + lk.current().source_len, text.len)];
            word_start = bookmarks_mod.codepointsBefore(text, start);
        }
        _ = store.save(.{
            .book = self.book.path,
            .page = self.page,
            .block = block,
            .text = text,
            .word = word,
            .word_start = word_start,
        }) catch |err| return self.setMessage("couldn't save the bookmark ({t})", .{err});
        if (word.len > 0) self.setMessage("bookmarked, with {s}", .{word}) else self.setMessage("bookmarked", .{});
    }

    /// `B`: the book's bookmarks in a popup.
    fn showBookmarks(self: *Ui) void {
        self.status_dirty = true;
        const store = self.marksStore() orelse return;
        var list = store.list(self.alloc, self.book.path) catch |err|
            return self.setMessage("couldn't read the bookmarks ({t})", .{err});
        if (list.marks.len == 0) {
            list.deinit();
            return self.setMessage("no bookmarks in this book: b on an open bubble adds one", .{});
        }
        if (self.marks) |*m| m.list.deinit();
        // The cursor starts on the first bookmark at or after this page.
        var cursor: usize = list.marks.len - 1;
        for (list.marks, 0..) |m, i| if (m.page >= self.page) {
            cursor = i;
            break;
        };
        self.marks = .{ .list = list, .cursor = cursor };
        self.marks_dirty = true;
    }

    fn closeMarks(self: *Ui) void {
        const m = &(self.marks orelse return);
        m.list.deinit();
        self.marks = null;
        self.marks_dirty = true;
    }

    fn moveMarkCursor(self: *Ui, delta: i64) void {
        const m = &(self.marks orelse return);
        const last = m.list.marks.len - 1;
        m.cursor = if (delta < 0) m.cursor -| 1 else @min(m.cursor + 1, last);
        self.marks_dirty = true;
    }

    /// `d` in the list: deletes the bookmark under the cursor, closing
    /// the list when it was the last.
    fn deleteMarkAtCursor(self: *Ui) void {
        const m = &(self.marks orelse return);
        const store = self.marksStore() orelse return;
        store.delete(m.list.marks[m.cursor].id) catch |err| {
            self.setMessage("couldn't delete the bookmark ({t})", .{err});
            self.status_dirty = true;
            return;
        };
        const cursor = m.cursor;
        // Re-listed rather than spliced: the list is a few dozen rows.
        self.closeMarks();
        self.showBookmarks();
        if (self.marks) |*again| again.cursor = @min(cursor, again.list.marks.len - 1);
        self.clearMessage();
        self.setMessage("bookmark deleted", .{});
    }

    /// Enter in the list: to the bookmark's page, its bubble open and its
    /// word looked up again. The bubble is found by its text when the
    /// `.mokuro` was regenerated and the stored index no longer holds it.
    fn jumpToMark(self: *Ui) void {
        const m = &(self.marks orelse return);
        const mark = m.list.marks[m.cursor];
        // Copied out before the list (which owns it) is freed.
        const word_start = mark.word_start;
        const has_word = mark.word.len > 0;
        const block = self.findMarkBlock(mark);
        self.closeMarks();

        if (mark.page >= self.book.count()) return self.setMessage("the book has no page {d} now", .{mark.page + 1});
        self.goToPage(mark.page);
        const b = block orelse return self.setMessage("the bubble's text has changed; opened its page", .{});
        const o = &(self.ocr orelse return);
        const at = std.mem.indexOfScalar(usize, o.order.items, b) orelse return;
        self.showBlock(at);
        if (!has_word) return;
        const page = o.page orelse return;
        const joined = mokuro.joinLines(self.alloc, page.blocks[b].lines) catch return;
        defer self.alloc.free(joined);
        self.mark_lookup = bookmarks_mod.byteOfCodepoint(joined, word_start);
    }

    /// The block on the mark's page holding the mark's text: its stored
    /// index when that still matches, else the first block that does.
    fn findMarkBlock(self: *Ui, mark: bookmarks_mod.Mark) ?usize {
        const o = &(self.ocr orelse return null);
        const name = self.book.pages.items[@min(mark.page, self.book.count() -| 1)].name;
        const page = o.volume.pageFor(name) orelse return null;
        if (mark.block < page.blocks.len and self.blockHasText(&page.blocks[mark.block], mark.text)) return mark.block;
        for (page.blocks, 0..) |*blk, i| if (self.blockHasText(blk, mark.text)) return i;
        return null;
    }

    fn blockHasText(self: *Ui, block: *const mokuro.Block, text: []const u8) bool {
        const joined = mokuro.joinLines(self.alloc, block.lines) catch return false;
        defer self.alloc.free(joined);
        return std.mem.eql(u8, joined, text);
    }

    /// Widest the list's rows run before the host clips them.
    const marks_cols_max: usize = 72;

    /// Draws the bookmark list centred over the page, or hides it.
    fn renderMarks(self: *Ui) !void {
        self.marks_dirty = false;
        const c = self.client;
        const m = &(self.marks orelse {
            try c.setLayerVisible(self.marks_layer, false);
            return;
        });

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const inner = std.math.clamp(self.win.cols -| 8, 20, marks_cols_max);
        // Border, title, blank, rows, blank, keys, border.
        const room = @max(self.win.rows -| 10, 3);
        const shown = @min(m.list.marks.len, room);
        if (m.cursor < m.top) m.top = m.cursor;
        if (m.cursor >= m.top + shown) m.top = m.cursor + 1 - shown;
        const box_rows = shown + 6;
        const box_cols = inner + 4;

        var b = c.batch();
        defer b.deinit();
        try b.setLayerSize(self.marks_layer, box_cols, box_rows);
        try b.setLayerCellPosition(self.marks_layer, (self.win.rows -| box_rows) / 2, (self.win.cols -| box_cols) / 2);
        try b.clear(.{ .layer = self.marks_layer });

        const h_line = try repeatAlloc(a, box_h, inner + 2);
        try chromeAt(&b, self.marks_layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.marks_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.marks_layer, box_tr, fg_dialog_border, bg_dialog);

        const title = try std.fmt.allocPrint(a, "Bookmarks: {s} ({d})", .{ bookmarks_mod.bookKey(self.book.path), m.list.marks.len });
        try writePanelRow(&b, self.marks_layer, 1, .{ .text = title, .fg = fg_lookup_term }, inner);
        try writePanelRow(&b, self.marks_layer, 2, .{ .text = "" }, inner);
        for (m.list.marks[m.top .. m.top + shown], m.top..) |mark, i| {
            const here = i == m.cursor;
            const line = try std.fmt.allocPrint(a, "{s}p.{d:<4} {s}  {s}", .{
                if (here) "> " else "  ",
                mark.page + 1,
                if (mark.word.len > 0) mark.word else "-",
                mark.text,
            });
            try writePanelRow(&b, self.marks_layer, 3 + i - m.top, .{ .text = line, .fg = if (here) fg_lookup_term else fg_dialog }, inner);
        }
        try writePanelRow(&b, self.marks_layer, 3 + shown, .{ .text = "" }, inner);
        try writePanelRow(&b, self.marks_layer, 4 + shown, .{ .text = "enter  jump   d  delete   esc  close", .fg = fg_dim }, inner);

        try chromeAt(&b, self.marks_layer, box_rows - 1, 0, box_bl, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.marks_layer, h_line, fg_dialog_border, bg_dialog);
        try chromeOn(&b, self.marks_layer, box_br, fg_dialog_border, bg_dialog);
        try b.setLayerVisible(self.marks_layer, true);

        var results = try b.send();
        results.deinit();
    }

    // -- card editor -------------------------------------------------------

    /// The editor, while the card is in it.
    fn cardEdit(self: *Ui) ?*CardEdit {
        if (self.card) |*cd| switch (cd.phase) {
            .edit => |*ed| return ed,
            else => {},
        };
        return null;
    }

    /// `e` on the preview: the editor, its fields filled from the note.
    fn startEdit(self: *Ui) void {
        const cd = &(self.card orelse return);
        const alloc = self.alloc;
        const n = &cd.note;
        const meaning = std.mem.join(alloc, CardEdit.sense_sep, n.glossary) catch return;
        defer alloc.free(meaning);

        var fields: [CardEdit.field_count]LineEdit = .{ .empty, .empty, .empty, .empty, .empty };
        const values = [CardEdit.field_count][]const u8{ n.sentence, if (n.kind == .word) n.term else "", n.reading, meaning, n.ai };
        for (&fields, values) |*f, v| f.setText(alloc, v) catch {};
        const start = n.cloze_before.len;
        cd.phase = .{ .edit = .{ .start = start, .end = start + n.cloze_inside.len, .fields = fields } };
        self.cardMessage("editing the card: drag over the bubble, or click its first and last character, to set what it's about", .{});
        self.side_dirty = true;
        self.side_reset_scroll = true;
        // The dialog shows the card's sentence (fixed, if it was) and span.
        self.dialog_dirty = true;
    }

    /// The Sentence field changed from `old`: the span carried along, or
    /// cleared when the edit crossed one of its ends, and the dialog
    /// redrawn with the new text.
    fn sentenceEdited(self: *Ui, ed: *CardEdit, old: []const u8) void {
        self.dialog_dirty = true;
        self.side_dirty = true;
        ed.picking_end = false;
        if (ed.end <= ed.start) return;
        if (anki.carrySpan(old, ed.text(), ed.start, ed.end)) |s| {
            ed.start = s.start;
            ed.end = s.end;
            return;
        }
        ed.start = 0;
        ed.end = 0;
        ed.status = .none;
        self.cardMessage("the edit crossed the span: pick it again, or leave none for a sentence card", .{});
    }

    /// A copy of the Sentence field's text when it has the focus (and so
    /// may be about to change), for `sentenceEdited`. Owned.
    fn sentenceBeforeEdit(self: *Ui, ed: *const CardEdit) !?[]u8 {
        if (ed.focus != CardEdit.sentence) return null;
        return try self.alloc.dupe(u8, ed.text());
    }

    /// Frees the editor, cancelling an AI definition that's out.
    fn dropEdit(self: *Ui, ed: *CardEdit) void {
        if (ed.request) |req| {
            var future = req.future;
            future.cancel(self.client.io);
            req.job.destroy();
            self.alloc.free(req.text);
            ed.request = null;
        }
        if (ed.failure) |f| self.alloc.free(f);
        ed.failure = null;
        for (&ed.fields) |*f| f.deinit(self.alloc);
    }

    /// Escape: cancels the AI definition if one is out, else leaves the
    /// editor with the note as it was.
    fn leaveEdit(self: *Ui) void {
        const cd = &(self.card orelse return);
        const ed = &cd.phase.edit;
        if (ed.request) |req| {
            var future = req.future;
            future.cancel(self.client.io);
            req.job.destroy();
            self.alloc.free(req.text);
            ed.request = null;
            ed.status = .missing;
            self.side_dirty = true;
            return;
        }
        self.dropEdit(ed);
        cd.phase = .preview;
        self.side_dirty = true;
        self.side_reset_scroll = true;
        self.dialog_dirty = true;
        self.cardMessage("edit discarded", .{});
    }

    /// A key while editing. The focused field takes its editing keys;
    /// around them: Tab / Shift+Tab / Up / Down move between fields,
    /// Enter applies, Escape leaves, Ctrl+G asks the AI to define the
    /// selection, Ctrl+X drops the span (a sentence card). PgUp/PgDn
    /// still scroll the panel through the card's bindings.
    fn editKey(self: *Ui, ed: *CardEdit, k: glyphwire.KeyEvent) !void {
        const key = k.key;
        if (k.mods.ctrl and key == .g) return self.askDefine(ed);
        if (k.mods.ctrl and key == .x) return self.setEditSpan(ed, 0, 0);
        if (key == .tab or key == .up or key == .down) {
            const back = key == .up or (key == .tab and k.mods.shift);
            const n = CardEdit.field_count;
            ed.focus = if (back) (ed.focus + n - 1) % n else (ed.focus + 1) % n;
            self.side_dirty = true;
            return;
        }
        const before = try self.sentenceBeforeEdit(ed);
        defer if (before) |b| self.alloc.free(b);
        switch (ed.fields[ed.focus].handleKey(key, k.mods)) {
            .submit => return self.applyEdit(),
            .cancel => return self.leaveEdit(),
            .moved => self.side_dirty = true,
            .edited => {
                self.side_dirty = true;
                if (before) |b| self.sentenceEdited(ed, b);
            },
            .ignored => {
                const action = self.keymaps.lookup(.card, key, k.mods) orelse return;
                return self.performCard(action);
            },
        }
    }

    /// A finished press in the dialog while editing: a drag sets the span
    /// to what it covered; a click sets its first character, and the next
    /// click its last (either order).
    fn editSpanFromDialog(self: *Ui, ed: *CardEdit, anchor: glyphwire.SelectionPoint, active: glyphwire.SelectionPoint, moved: bool) void {
        const o = &(self.ocr orelse return);
        // `dialogText` shows the Sentence field over the card's bubble, so
        // anything else is another bubble (or an emptied field).
        if (!std.mem.eql(u8, o.text.joined, ed.text())) {
            return self.cardMessage("the dialog shows another bubble than the card's", .{});
        }
        if (moved) {
            const r = selectionBytes(o, anchor, active) orelse return;
            return self.setEditSpan(ed, r.start, r.end);
        }
        self.client.clearSelection(self.dialog_layer) catch {};
        const at = charBytes(o, anchor) orelse return;
        if (!ed.picking_end) {
            ed.picking_end = true;
            ed.start = at.start;
            ed.end = at.end;
            ed.status = .none;
            self.side_dirty = true;
            return self.cardMessage("now click the last character", .{});
        }
        self.setEditSpan(ed, @min(ed.start, at.start), @max(ed.end, at.end));
    }

    /// Sets the span and looks the selection up whole in the dictionary:
    /// a match fills the word, reading and meaning; none leaves the word
    /// as the selection and the rest as it was, for Ctrl+G or typing.
    fn setEditSpan(self: *Ui, ed: *CardEdit, start: usize, end: usize) void {
        const alloc = self.alloc;
        ed.start = start;
        ed.end = end;
        ed.picking_end = false;
        self.side_dirty = true;
        // Redrawn so the dialog's tint is the span (`renderDialog`).
        self.dialog_dirty = true;
        if (end <= start) {
            ed.status = .none;
            return self.cardMessage("no span: this will be a sentence card", .{});
        }
        const text = ed.text()[start..end];
        if (self.dict) |*d| {
            const freq: ?*dict_mod.Dict = if (self.freq) |*f| f else null;
            if (dict_mod.lookup(alloc, d, freq, self.conf.frequency_order, text) catch null) |m| {
                defer m.deinit(alloc);
                // Only a match of the whole selection: anything shorter
                // is what the reader is reaching past.
                for (m.hits) |hit| if (hit.source_len == text.len) {
                    const meaning = std.mem.join(alloc, CardEdit.sense_sep, hit.entry.glossary) catch return;
                    defer alloc.free(meaning);
                    ed.fields[CardEdit.word].setText(alloc, hit.entry.term) catch {};
                    ed.fields[CardEdit.reading].setText(alloc, hit.entry.reading) catch {};
                    ed.fields[CardEdit.meaning].setText(alloc, meaning) catch {};
                    ed.status = .dictionary;
                    return;
                };
            }
        }
        ed.fields[CardEdit.word].setText(alloc, text) catch {};
        ed.status = .missing;
        self.cardMessage("not in the dictionary -- ctrl+g asks the AI", .{});
    }

    /// Ctrl+G: asks the AI for the selection's reading and meaning in its
    /// bubble (gw-yomi's `define`), from the AI cache when it has been
    /// asked before.
    fn askDefine(self: *Ui, ed: *CardEdit) void {
        const alloc = self.alloc;
        if (ed.request != null) return;
        if (ed.end <= ed.start) return self.cardMessage("select what the card is about first", .{});
        if (!self.conf.ai_lookup) return self.cardMessage("AI lookup is off -- set ai_lookup = true in read.conf.lua", .{});
        const provider = self.conf.ai_provider;
        if (provider.needsKey() and self.ai_api_key == null) return self.cardMessage("no API key: ${s} is not set", .{self.conf.aiApiKeyEnv()});

        const text = ed.text()[ed.start..ed.end];
        const prompt = define_mod.buildPrompt(alloc, .{ .text = text, .sentence = ed.text(), .level = self.conf.learn_level }) catch return;
        defer prompt.deinit(alloc);
        const key = ai_cache.key(provider, self.conf.aiModel(), prompt);
        if (self.cacheGet(key)) |cached| {
            defer alloc.free(cached);
            _ = self.takeDefinition(ed, text, cached);
            return;
        }

        const io = self.client.io;
        const job = ai.Job.create(alloc, io, .{
            .provider = provider,
            .endpoint = self.conf.aiEndpoint(),
            .model = self.conf.aiModel(),
            .api_key = if (provider.needsKey()) self.ai_api_key else null,
            .prompt = prompt,
        }) catch return self.cardMessage("out of memory building the request", .{});
        const owned = alloc.dupe(u8, text) catch {
            job.destroy();
            return;
        };
        const future = io.concurrent(ai.Job.run, .{job}) catch |err| {
            job.destroy();
            alloc.free(owned);
            return self.cardMessage("couldn't start the request ({t})", .{err});
        };
        ed.request = .{ .job = job, .future = future, .key = key, .text = owned };
        ed.status = .asking;
        self.side_dirty = true;
    }

    /// Once a tick while editing: collects the AI definition.
    fn pollDefine(self: *Ui, ed: *CardEdit) void {
        const req = ed.request orelse return;
        if (!req.job.done.load(.acquire)) return;
        const io = self.client.io;
        var future = req.future;
        future.await(io);
        const result = req.job.takeResult();
        req.job.destroy();
        ed.request = null;
        defer self.alloc.free(req.text);
        self.side_dirty = true;

        const answer = result orelse {
            ed.status = .failed;
            ed.failure = self.alloc.dupe(u8, "the request produced no result") catch null;
            return;
        };
        switch (answer) {
            .failure => |msg| {
                ed.status = .failed;
                if (ed.failure) |f| self.alloc.free(f);
                ed.failure = msg;
            },
            .text => |raw| {
                defer self.alloc.free(raw);
                if (self.takeDefinition(ed, req.text, raw)) {
                    if (self.aiCache()) |cch| cch.put(req.key, raw, .{
                        .title = ai.bookTitle(self.book.path),
                        .page = self.page + 1,
                        .block = 0,
                        .highlight = req.text,
                        .provider = self.conf.ai_provider,
                        .model = self.conf.aiModel(),
                    }) catch |err| std.log.warn("gw-read: couldn't cache the definition ({t})", .{err});
                }
            },
        }
    }

    /// An AI definition into the fields. False (and the editor says why)
    /// when it doesn't parse.
    fn takeDefinition(self: *Ui, ed: *CardEdit, text: []const u8, raw: []const u8) bool {
        const alloc = self.alloc;
        var d = define_mod.parse(alloc, raw) catch {
            ed.status = .failed;
            if (ed.failure) |f| alloc.free(f);
            ed.failure = std.fmt.allocPrint(alloc, "couldn't read the AI's definition: {s}", .{raw[0..@min(raw.len, 200)]}) catch null;
            self.side_dirty = true;
            return false;
        };
        defer d.deinit();
        ed.fields[CardEdit.word].setText(alloc, if (d.form.len > 0) d.form else text) catch {};
        ed.fields[CardEdit.reading].setText(alloc, d.reading) catch {};
        ed.fields[CardEdit.meaning].setText(alloc, d.meaning) catch {};
        ed.status = .ai;
        self.side_dirty = true;
        return true;
    }

    /// Enter: the note made again from the fields, keeping its image, and
    /// back to the preview. The audio probe restarts for the new word.
    fn applyEdit(self: *Ui) void {
        const cd = &(self.card orelse return);
        const ed = &cd.phase.edit;
        const alloc = self.alloc;
        const old = &cd.note;
        const sentence = ed.text();
        if (std.mem.trim(u8, sentence, " \t").len == 0) return self.cardMessage("the sentence is empty", .{});
        const spanned = ed.end > ed.start and ed.end <= sentence.len;

        var senses: std.ArrayList([]const u8) = .empty;
        defer senses.deinit(alloc);
        var it = std.mem.splitSequence(u8, ed.fields[CardEdit.meaning].text(), CardEdit.sense_sep);
        while (it.next()) |part| {
            const t = std.mem.trim(u8, part, " \t");
            if (t.len > 0) senses.append(alloc, t) catch return;
        }
        const word = std.mem.trim(u8, ed.fields[CardEdit.word].text(), " \t");
        var note = anki.Note.create(alloc, .{
            .kind = if (spanned) .word else .sentence,
            .term = if (!spanned) sentence else if (word.len > 0) word else sentence[ed.start..ed.end],
            .reading = if (spanned) std.mem.trim(u8, ed.fields[CardEdit.reading].text(), " \t") else "",
            .sentence = sentence,
            .span_start = if (spanned) ed.start else 0,
            .span_end = if (spanned) ed.end else 0,
            .glossary = senses.items,
            .ai = ed.fields[CardEdit.notes].text(),
            .book = old.book,
            .page = old.page,
            .audio_template = if (spanned) self.conf.anki_audio_url else "",
        }) catch return self.cardMessage("couldn't apply the edit (out of memory)", .{});
        note.image = old.image;
        old.image = null;

        if (cd.probe) |p| {
            var future = p.future;
            future.cancel(self.client.io);
            p.job.destroy();
            cd.probe = null;
        }
        self.dropEdit(ed);
        old.deinit(alloc);
        cd.note = note;
        cd.phase = .preview;
        self.startAudioProbe();
        self.side_dirty = true;
        self.side_reset_scroll = true;
        // Back to the bubble's own OCR; the fix lives on the card alone.
        self.dialog_dirty = true;
        self.cardMessage("card updated", .{});
    }

    /// The editor in the side panel: the bubble with the span in brackets,
    /// what the lookup found, the fields with the focused one's caret, and
    /// the keys.
    fn appendEdit(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), ed: *const CardEdit, width: usize) !void {
        _ = self;
        const sentence = ed.text();
        const marked = if (ed.end > ed.start)
            try std.fmt.allocPrint(a, "{s}\u{3010}{s}\u{3011}{s}", .{ sentence[0..ed.start], sentence[ed.start..ed.end], sentence[ed.end..] })
        else
            sentence;
        try appendWrapped(a, lines, marked, width, fg_dialog);
        const status: []const u8 = switch (ed.status) {
            .none => if (ed.picking_end) "Now click the last character." else if (ed.end > ed.start) "" else "No span: a sentence card.",
            .dictionary => "From the dictionary.",
            .missing => "Not in the dictionary -- ctrl+g asks the AI.",
            .asking => "Asking the AI...        Esc  cancel",
            .ai => "From the AI. Check it before adding.",
            .failed => ed.failure orelse "The AI gave no definition.",
        };
        if (status.len > 0) try appendWrapped(a, lines, status, width, if (ed.status == .failed) fg_warn else fg_dim);
        try lines.append(a, .{ .text = "" });

        for (ed.fields, CardEdit.labels, 0..) |field, label, i| {
            const t = field.text();
            const focused = i == ed.focus;
            const line = if (focused)
                try std.fmt.allocPrint(a, "> {s}: {s}\u{258f}{s}", .{ label, t[0..field.caret], t[field.caret..] })
            else
                try std.fmt.allocPrint(a, "  {s}: {s}", .{ label, if (t.len > 0) t else "-" });
            try appendWrapped(a, lines, line, width, if (focused) fg_lookup_term else fg_dialog);
        }
        try lines.append(a, .{ .text = "" });
        try appendWrapped(a, lines, "drag over the bubble, or click its first and last character, to set the span; fix OCR mistakes in Sentence (the card only); senses are split by \" / \"", width, fg_dim);
        try lines.append(a, .{ .text = "tab  field   enter  apply   esc  back", .fg = fg_dim });
        try lines.append(a, .{ .text = "ctrl+g  ask AI   ctrl+x  no span", .fg = fg_dim });
    }

    fn skipImage(self: *Ui) void {
        const cd = &(self.card orelse return);
        cd.note.setImage(self.alloc, null);
        self.leaveCrop();
    }

    /// Drops the card, cancelling anything it has out -- each future is
    /// cancelled and awaited before its job is freed.
    fn clearCard(self: *Ui) void {
        const cd = &(self.card orelse return);
        const io = self.client.io;
        if (cd.probe) |p| {
            var future = p.future;
            future.cancel(io);
            p.job.destroy();
        }
        switch (cd.phase) {
            .sending => |p| {
                var future = p.future;
                future.cancel(io);
                p.job.destroy();
            },
            .failure => |msg| self.alloc.free(msg),
            .edit => |*ed| self.dropEdit(ed),
            .crop, .preview => {},
        }
        cd.note.deinit(self.alloc);
        self.alloc.free(cd.bubble);
        self.card = null;
        self.crop_dirty = true;
        self.dialog_dirty = true;
        self.hints_dirty = true;
        self.side_dirty = true;
        self.side_reset_scroll = true;
        self.status_dirty = true;
    }

    /// A `card`-scope action, which means something different in each
    /// phase of the card (and nothing in some).
    fn performCard(self: *Ui, action: actions.Action) !void {
        const cd = &self.card.?;
        switch (cd.phase) {
            .crop => {
                // Nudge one cell's worth, for the last bit of framing.
                const step_x: i64 = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.w)) / self.layout.scale)), 1);
                const step_y: i64 = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.h)) / self.layout.scale)), 1);
                switch (action) {
                    .accept => return self.acceptCrop(),
                    .cancel => return self.skipImage(),
                    .nudgeLeft => self.nudgeCrop(-step_x, 0),
                    .nudgeRight => self.nudgeCrop(step_x, 0),
                    .nudgeUp => self.nudgeCrop(0, -step_y),
                    .nudgeDown => self.nudgeCrop(0, step_y),
                    .cropGrow => self.scaleCrop(1.15),
                    .cropShrink => self.scaleCrop(1.0 / 1.15),
                    else => {},
                }
            },
            .preview => switch (action) {
                .accept => return self.sendCard(),
                .cancel => {
                    self.clearCard();
                    return self.cardMessage("card discarded", .{});
                },
                .recrop => return self.enterCrop(),
                .editCard => return self.startEdit(),
                .scrollPanelDown => self.scrollSide(.down),
                .scrollPanelUp => self.scrollSide(.up),
                else => {},
            },
            // The editor's keys go to its fields first (`handleKey`); what
            // reaches here is only what they don't claim.
            .edit => switch (action) {
                .scrollPanelDown => self.scrollSide(.down),
                .scrollPanelUp => self.scrollSide(.up),
                else => {},
            },
            .sending => |p| if (action == .cancel) {
                var future = p.future;
                future.cancel(self.client.io);
                p.job.destroy();
                cd.phase = .preview;
                self.side_dirty = true;
                return self.cardMessage("send cancelled -- the card may still have reached Anki", .{});
            },
            .failure => |msg| switch (action) {
                .accept => {
                    self.alloc.free(msg);
                    cd.phase = .preview;
                    return self.sendCard();
                },
                .cancel => return self.clearCard(),
                .recrop => {
                    self.alloc.free(msg);
                    return self.enterCrop();
                },
                .editCard => {
                    self.alloc.free(msg);
                    cd.phase = .preview;
                    return self.startEdit();
                },
                else => {},
            },
        }
    }

    fn nudgeCrop(self: *Ui, dx: i64, dy: i64) void {
        const cd = &(self.card orelse return);
        cd.box = crop.dragged(cd.box, .move, dx, dy, .{ .w = self.page_px.w, .h = self.page_px.h });
        self.crop_dirty = true;
    }

    fn scaleCrop(self: *Ui, factor: f32) void {
        const cd = &(self.card orelse return);
        cd.box = crop.scaled(cd.box, factor, .{ .w = self.page_px.w, .h = self.page_px.h });
        self.crop_dirty = true;
    }

    /// The page-image pixel under the centre of window cell `cell`. Not
    /// clipped to the page: a press beside it still names a point the
    /// box's nearest corner can be pulled towards.
    fn cellImagePx(self: *const Ui, cell: glyphwire.CellPos) struct { x: i64, y: i64 } {
        const layer_col = @as(f32, @floatFromInt(@as(i64, @intCast(cell.col)) + @as(i64, @intCast(self.pan.col)) - @as(i64, @intCast(self.layout.col))));
        const layer_row = @as(f32, @floatFromInt(@as(i64, @intCast(cell.row)) + @as(i64, @intCast(self.pan.row)) - @as(i64, @intCast(self.layout.row))));
        const k = @max(self.layout.scale, 0.0001);
        return .{
            .x = @intFromFloat((layer_col + 0.5) * @as(f32, @floatFromInt(self.cell.w)) / k),
            .y = @intFromFloat((layer_row + 0.5) * @as(f32, @floatFromInt(self.cell.h)) / k),
        };
    }

    /// Image pixels per cell step, per axis -- how far one cell of pointer
    /// motion moves the box, and the edge-grab tolerance.
    fn cellImageStep(self: *const Ui) struct { x: i64, y: i64 } {
        const k = @max(self.layout.scale, 0.0001);
        return .{
            .x = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.w)) / k)), 1),
            .y = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.h)) / k)), 1),
        };
    }

    /// The left button while a card is up. In the crop step: a press
    /// picks a handle (`crop.handleAt`, or with Alt held the nearest
    /// corner, from anywhere) and a press outside the box pulls that
    /// corner straight to the pointer. Otherwise a press is swallowed so
    /// the page underneath stays put.
    fn handleCropButton(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
        const cd = &self.card.?;
        const st = switch (cd.phase) {
            .crop => |*c| c,
            else => return,
        };
        if (!ev.pressed) {
            st.drag = null;
            return;
        }
        const bounds: crop.Size = .{ .w = self.page_px.w, .h = self.page_px.h };
        const p = self.cellImagePx(ev.cell);
        const step = self.cellImageStep();
        const handle = if (ev.mods.alt)
            crop.nearestCorner(cd.box, p.x, p.y)
        else
            crop.handleAt(cd.box, p.x, p.y, step.x, step.y);

        if (!ev.mods.alt and handle != .move and !cd.box.contains(p.x, p.y)) {
            const corner_x = if (handle == .nw or handle == .sw) cd.box.x else cd.box.right();
            const corner_y = if (handle == .nw or handle == .ne) cd.box.y else cd.box.bottom();
            cd.box = crop.dragged(cd.box, handle, p.x - corner_x, p.y - corner_y, bounds);
            self.crop_dirty = true;
        }
        st.drag = .{ .cell = ev.cell, .start = cd.box, .handle = handle };
    }

    fn handleCropMove(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
        const cd = &self.card.?;
        const st = switch (cd.phase) {
            .crop => |*c| c,
            else => return,
        };
        const drag = st.drag orelse return;
        const step = self.cellImageStep();
        const dx = (@as(i64, @intCast(ev.cell.col)) - @as(i64, @intCast(drag.cell.col))) * step.x;
        const dy = (@as(i64, @intCast(ev.cell.row)) - @as(i64, @intCast(drag.cell.row))) * step.y;
        const next = crop.dragged(drag.start, drag.handle, dx, dy, .{ .w = self.page_px.w, .h = self.page_px.h });
        if (std.meta.eql(next, cd.box)) return;
        cd.box = next;
        self.crop_dirty = true;
    }

    /// Outline width of the crop box, in pixels.
    const crop_line_width: u32 = 2;

    /// Draws the crop box as rects on `page_layer` -- four filled,
    /// translucent shades covering the page around the box, and the box's
    /// outline -- or removes them when no card is cropping. In the scaled
    /// page's own pixels, so the box sits exactly on the pixels that will
    /// be cut and pans with the page by itself.
    ///
    /// The rects are created once on entering the crop step (one round
    /// trip) and only `update_rect`-ed after that: a drag redraws on every
    /// cell of pointer motion, which is then one small notification batch.
    fn renderCrop(self: *Ui) !void {
        self.crop_dirty = false;
        const layer = self.page_layer;
        var b = self.client.batch();
        defer b.deinit();

        const cd = self.card orelse return self.destroyCropRects(&b);
        if (cd.phase != .crop) return self.destroyCropRects(&b);

        const k = self.layout.scale;
        const page_w: f32 = @as(f32, @floatFromInt(self.page_px.w)) * k;
        const page_h: f32 = @as(f32, @floatFromInt(self.page_px.h)) * k;
        const left: f32 = @as(f32, @floatFromInt(cd.box.x)) * k;
        const top: f32 = @as(f32, @floatFromInt(cd.box.y)) * k;
        const right: f32 = @as(f32, @floatFromInt(cd.box.right())) * k;
        const bottom: f32 = @as(f32, @floatFromInt(cd.box.bottom())) * k;

        // Above, below, left of and right of the box; an empty band (the
        // box touching that page edge) is a zero-size rect, which paints
        // nothing but keeps its handle for the next move.
        const empty: PixelRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const shapes = [5]struct { r: PixelRect, filled: bool, color: glyphwire.Color }{
            .{ .r = self.pagePixelRect(0, 0, page_w, top) orelse empty, .filled = true, .color = bg_crop_shade },
            .{ .r = self.pagePixelRect(0, bottom, page_w, page_h) orelse empty, .filled = true, .color = bg_crop_shade },
            .{ .r = self.pagePixelRect(0, top, left, bottom) orelse empty, .filled = true, .color = bg_crop_shade },
            .{ .r = self.pagePixelRect(right, top, page_w, bottom) orelse empty, .filled = true, .color = bg_crop_shade },
            .{ .r = self.pagePixelRect(left, top, right, bottom) orelse empty, .filled = false, .color = fg_hint_current },
        };

        if (self.crop_rects) |handles| {
            for (shapes, handles) |s, h| {
                try b.updateRect(h, .{ .x = s.r.x, .y = s.r.y, .w = s.r.w, .h = s.r.h });
            }
            var results = try b.send();
            results.deinit();
            return;
        }

        var slots: [5]glyphwire.Client.Batch.Slot = undefined;
        for (shapes, &slots) |s, *slot| {
            slot.* = try b.createRect(layer, .{
                .x = s.r.x,
                .y = s.r.y,
                .w = s.r.w,
                .h = s.r.h,
                .color = s.color,
                .filled = s.filled,
                .line_width = crop_line_width,
            });
        }
        var results = try b.send();
        defer results.deinit();
        var handles: [5]glyphwire.RectHandle = undefined;
        for (slots, &handles) |slot, *h| h.* = try results.rectHandle(slot);
        self.crop_rects = handles;
    }

    fn destroyCropRects(self: *Ui, b: *glyphwire.Client.Batch) !void {
        const handles = self.crop_rects orelse return;
        self.crop_rects = null;
        for (handles) |h| try b.destroyRect(h);
        var results = try b.send();
        results.deinit();
    }

    /// Enter on the preview: post the note to AnkiConnect in the
    /// background.
    fn sendCard(self: *Ui) void {
        const cd = &(self.card orelse return);
        const alloc = self.alloc;
        const io = self.client.io;

        // Media file names must be unique in Anki's flat media folder.
        var stamp_buf: [32]u8 = undefined;
        const now_ms = @divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms);
        const stamp = std.fmt.bufPrint(&stamp_buf, "{d}", .{now_ms}) catch "0";

        const body = anki.buildAddNote(alloc, &cd.note, .{
            .deck = self.conf.anki_deck,
            .model = self.conf.anki_model,
            .fields = self.conf.anki_fields,
            .tags = self.conf.anki_tags,
            .allow_duplicates = self.conf.anki_allow_duplicates,
            .stamp = stamp,
        }) catch return self.failCard("out of memory building the request");
        defer alloc.free(body);
        const job = anki.Job.create(alloc, io, .{ .add = .{ .sync = self.conf.anki_sync_after_add } }, self.conf.anki_url, body) catch
            return self.failCard("out of memory building the request");
        const future = io.concurrent(anki.Job.run, .{job}) catch {
            job.destroy();
            return self.failCard("couldn't start the request");
        };
        cd.phase = .{ .sending = .{ .job = job, .future = future } };
        self.side_dirty = true;
    }

    fn failCard(self: *Ui, msg: []const u8) void {
        const cd = &(self.card orelse return);
        cd.phase = .{ .failure = self.alloc.dupe(u8, msg) catch return };
        self.side_dirty = true;
    }

    /// Once a tick: collect the audio probe and the send when they finish.
    fn pollCard(self: *Ui) void {
        const cd = &(self.card orelse return);
        const io = self.client.io;
        if (cd.phase == .edit) self.pollDefine(&cd.phase.edit);

        if (cd.probe) |p| if (p.job.done.load(.acquire)) {
            var future = p.future;
            future.await(io);
            if (p.job.takeResult()) |r| switch (r) {
                .audio => |state| cd.note.audio = state,
                else => r.deinit(self.alloc),
            };
            p.job.destroy();
            cd.probe = null;
            self.side_dirty = true;
        };

        const sending = switch (cd.phase) {
            .sending => |p| p,
            else => return,
        };
        if (!sending.job.done.load(.acquire)) return;
        var future = sending.future;
        future.await(io);
        const result = sending.job.takeResult();
        sending.job.destroy();
        // Off `.sending` before anything else looks at the phase: the job
        // is gone, and `clearCard` on the success path below would
        // otherwise cancel and free it a second time (the crash on every
        // successfully added card).
        cd.phase = .preview;

        const r = result orelse return self.failCard("the request produced no result");
        switch (r) {
            .added => |added| {
                defer if (added.sync_failure) |f| self.alloc.free(f);
                const deck = self.conf.anki_deck;
                // The learner log's marker that this word is in Anki now
                // -- it sits alongside the deck, it doesn't replace it.
                if (self.study) |*s| if (cd.note.kind == .word) {
                    if (learn.vocabKey(self.alloc, cd.note.term)) |key| {
                        defer self.alloc.free(key);
                        s.record(self.bubbleEvent(.{ .id = "", .ts = 0, .device = "", .kind = .card, .item = key }));
                    } else |_| {}
                };
                self.clearCard();
                if (added.sync_failure) |f| {
                    self.cardMessage("added to {s}, but the AnkiWeb sync failed: {s}", .{ deck, f });
                } else if (self.conf.anki_sync_after_add) {
                    self.cardMessage("added to {s} and synced", .{deck});
                } else {
                    self.cardMessage("added to {s}", .{deck});
                }
            },
            .failure => |msg| cd.phase = .{ .failure = msg },
            .audio => self.failCard("unexpected reply"),
        }
        self.side_dirty = true;
    }

    /// The card preview in the side slot: where it is going, every mapped
    /// field with what will fill it, and the keys.
    fn renderCard(self: *Ui) !void {
        const cd = self.card orelse return self.hideSide();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const inner_max = self.sideInnerMax(ai_panel_cols -| 4);
        var lines: std.ArrayList(PanelLine) = .empty;

        const title = try std.fmt.allocPrint(a, "Anki card -> {s}", .{self.conf.anki_deck});
        try lines.append(a, .{ .text = title, .fg = fg_lookup_term });
        try lines.append(a, .{ .text = try std.fmt.allocPrint(a, "{s}{s}", .{
            self.conf.anki_model,
            if (cd.note.kind == .sentence) "  (sentence card)" else "",
        }), .fg = fg_dim });
        try lines.append(a, .{ .text = "" });

        if (cd.phase == .edit) {
            try self.appendEdit(a, &lines, &cd.phase.edit, inner_max);
            return self.drawSidePanel(lines.items, inner_max, null);
        }

        var label_w: usize = 0;
        for (self.conf.anki_fields) |f| label_w = @max(label_w, mokuro.displayWidth(f.field));
        for (self.conf.anki_fields) |f| {
            const value = try anki.previewValue(a, &cd.note, f.source);
            var row: std.ArrayList(u8) = .empty;
            try row.appendSlice(a, f.field);
            for (mokuro.displayWidth(f.field)..label_w + 2) |_| try row.append(a, ' ');
            try row.appendSlice(a, if (value.len > 0) value else "-");
            try lines.append(a, .{ .text = row.items, .fg = if (value.len > 0) fg_dialog else fg_dim });
        }
        try lines.append(a, .{ .text = "" });

        switch (cd.phase) {
            .crop => {},
            .preview => try lines.append(a, .{ .text = "Enter  add     e  edit     r  re-crop     Esc  discard", .fg = fg_dim }),
            .edit => {},
            .sending => try lines.append(a, .{ .text = "Sending to Anki...        Esc  stop waiting", .fg = fg_lookup_term }),
            .failure => |msg| {
                try lines.append(a, .{ .text = "Couldn't add the card", .fg = fg_warn });
                try appendWrapped(a, &lines, msg, inner_max, fg_dialog);
                try lines.append(a, .{ .text = "" });
                try lines.append(a, .{ .text = "Enter  retry     e  edit     r  re-crop     Esc  discard", .fg = fg_dim });
            },
        }

        try self.drawSidePanel(lines.items, inner_max, null);
    }

    fn handleMouseMove(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
        if (self.card) |cd| if (cd.phase != .edit) return self.handleCropMove(ev);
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
