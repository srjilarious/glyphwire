// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's dictionary: loading the Yomitan dictionaries and the
//! frequency list in the background (`loadDict`, `loadFreqDict`), looking
//! up the word under a click or a selection in the bubble's dialog
//! (`wordLookupAt`, `lookupSelection`), highlighting it there, and the
//! side panel listing what matched, one row per word with the focused one
//! expanded (`renderLookup`; `]` / `[` move the focus, `cycleLookupHit`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const config_mod = @import("config.zig");
const mokuro = @import("mokuro.zig");
const dict_mod = @import("gw_yomi").dict;
const dictzip = @import("dictzip.zig");
const aipanel = @import("aipanel.zig");
const role = glyphwire.Color.role;
const bg_dialog = ui_mod.bg_dialog;
const fg_dialog_border = ui_mod.fg_dialog_border;
const fg_lookup_term = ui_mod.fg_lookup_term;

const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const box_br = Ui.box_br;
const box_bl = Ui.box_bl;
const writePanelRow = Ui.writePanelRow;
const box_tr = Ui.box_tr;
const Reveal = Ui.Reveal;
const chromeOn = Ui.chromeOn;
const ribbonLines = Ui.ribbonLines;
const box_tl = Ui.box_tl;
const tagBg = ui_mod.tagBg;
const chromeAt = Ui.chromeAt;
const textByte = Ui.textByte;
const RibbonPiece = Ui.RibbonPiece;
const repeatInto = Ui.repeatInto;
const selectionBytes = Ui.selectionBytes;
const PanelLine = Ui.PanelLine;
const dialogTextPos = Ui.dialogTextPos;
const box_h = Ui.box_h;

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
pub fn loadDict(self: *Ui) void {
    if (self.conf.dictionary.len == 0) return;
    const load = dictzip.open(self.alloc, self.client.io, self.conf.dictionary, self.config_dir) catch |err| {
        std.log.warn("gw-read: couldn't load dictionary '{s}' ({t}); lookup off", .{ self.conf.dictionary, err });
        if (err == error.IndexOutdated) warnOutdated(self, "dictionary");
        return;
    };
    switch (load) {
        .ready => |d| finishDictLoad(self, d),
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
pub fn loadFreqDict(self: *Ui) void {
    if (self.conf.frequency_dictionary.len == 0) return;
    const load = dictzip.open(self.alloc, self.client.io, self.conf.frequency_dictionary, self.config_dir) catch |err| {
        std.log.warn(
            "gw-read: couldn't load frequency dictionary '{s}' ({t}); ranking unchanged",
            .{ self.conf.frequency_dictionary, err },
        );
        if (err == error.IndexOutdated) warnOutdated(self, "frequency_dictionary");
        return;
    };
    switch (load) {
        .ready => |d| finishFreqLoad(self, d),
        .building => |b| {
            self.dict_build = b;
            self.dict_build_is_freq = true;
            self.dict_build_dirty = true;
        },
    }
}

/// The status line's warning for an index too old to upgrade with no bank
/// files beside it to rebuild from: left as it is, and unused, until it's
/// installed again.
fn warnOutdated(self: *Ui, setting: []const u8) void {
    self.setMessage("{s}: index too old for this version; reinstall it (point it at the zip)", .{setting});
    self.status_dirty = true;
}

/// Tail of both `loadFreqDict` paths. A directory with no `term_meta`
/// rows is the interesting failure: it means the reader pointed
/// `frequency_dictionary` at a *term* dictionary (one with no
/// `term_meta_bank_*.json` in it at all), which is easy to do and
/// silently does nothing, so it says so.
pub fn finishFreqLoad(self: *Ui, dict_in: dict_mod.Dict) void {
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
pub fn finishDictLoad(self: *Ui, dict_in: dict_mod.Dict) void {
    var d = dict_in;
    if (dict_mod.isEmpty(&d)) {
        d.deinit();
        std.log.warn("gw-read: dictionary '{s}' has no term bank entries; lookup off", .{self.conf.dictionary});
        return;
    }
    self.dict = d;
    loadFreqDict(self);
}

/// Draws the dictionary lookup panel for `self.lookup`, or hides it
/// when there's nothing to show.
///
/// Follows the OCR dialog's own hide state (`o.hidden`): the panel is
/// answering something *on* the dialog, so it has no business staying
/// on screen after the thing it's annotating has gone.
pub fn renderLookup(self: *Ui) !void {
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
pub fn subheaderFor(a: std.mem.Allocator, lk: Lookup, g: dict_mod.Group) ![]const u8 {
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
pub fn collapsedEntryLine(a: std.mem.Allocator, lk: Lookup, g: dict_mod.Group) ![]const u8 {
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
pub fn appendOtherSpellings(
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
pub fn appendFrequency(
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

/// Draws (or hides) the "building dictionary index" panel for
/// `self.dict_build`. Unlike `renderDialog` / `renderLookup`, which
/// anchor to something already on screen, this has nothing to anchor
/// to -- a build can start before the reader has ever shown an OCR
/// dialog -- so it's centered on the window instead, the same
/// placement `buildHelp` uses for the same reason.
pub fn renderDictBuild(self: *Ui) !void {
    self.dict_build_dirty = false;
    const c = self.client;
    const job = &(self.dict_build orelse {
        try c.setLayerVisible(self.dict_build_layer, false);
        return;
    });
    const p = job.progress();

    const line1 = if (p.phase == .unpacking)
        (if (self.dict_build_is_freq) "Unpacking frequency list..." else "Unpacking dictionary...")
    else if (p.phase == .upgrading)
        (if (self.dict_build_is_freq) "Upgrading frequency index..." else "Upgrading dictionary index...")
    else if (self.dict_build_is_freq)
        "Building frequency index..."
    else
        "Building dictionary index...";
    const line2 = if (p.phase == .unpacking) try std.fmt.allocPrint(
        self.alloc,
        "file {d} / {d}",
        .{ p.done, p.total },
    ) else if (p.phase == .upgrading) try std.fmt.allocPrint(
        self.alloc,
        "{d} / {d} entries",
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

/// How many entries the open lookup panel lists; 0 with none open.
pub fn lookupHits(self: *const Ui) usize {
    const lk = self.lookup orelse return 0;
    return lk.count();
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
pub fn wordLookupAt(self: *Ui, p: glyphwire.SelectionPoint) void {
    if (self.dict == null) return;
    const o = &(self.ocr orelse return);

    const pos = dialogTextPos(o, p) orelse return clearLookup(self);
    const row = o.text.rows[pos.row_idx];
    const byte_off = textByte(o, row, pos.col);
    if (byte_off >= row.len) return clearLookup(self);
    lookupAtByte(self, mokuro.rowOffset(o.text.joined, row) + byte_off);
}

/// Looks up the dialog's text from byte `start` on, as a click there
/// would.
pub fn lookupAtByte(self: *Ui, start: usize) void {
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
    setLookupFromMatch(self, m, start);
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
pub fn lookupSelection(self: *Ui, a: glyphwire.SelectionPoint, b: glyphwire.SelectionPoint) void {
    const d = &(self.dict orelse return);
    const o = &(self.ocr orelse return);
    const range = selectionBytes(o, a, b) orelse return clearLookup(self);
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
    setLookupFromMatch(self, m, abs_start);
}

/// The dictionary searched for `query`, typed at the `/` prompt
/// (gw-yomi's `dict.search`: case, umlauts typed as ae/oe/ue, accents and
/// katakana ignored; the spelling, then what a lookup of it deinflects to
/// (たべた is 食べる), then the words it starts, then the words a typo or
/// two away). Its words replace the lookup panel's, with
/// no span of their own in the dialog: the one highlighted when the
/// search began stays highlighted, and is what a card marks. Nothing
/// found closes the panel.
pub fn searchDict(self: *Ui, query: []const u8) void {
    const d = &(self.dict orelse return);
    const span = if (self.lookup) |lk| lk.span() else null;
    const m = dict_mod.search(
        self.alloc,
        d,
        if (self.freq) |*f| f else null,
        self.conf.frequency_order,
        // gw-read's books are Japanese.
        .ja,
        query,
        .{},
    ) catch null;
    const match = m orelse return clearLookup(self);
    clearLookup(self);
    aipanel.clearAi(self);
    self.lookup = .{ .match = match, .source_start = 0, .searched = true, .search_span = span };
    self.side_dirty = true;
    self.side_reset_scroll = true;
}

/// The dialog text the lookup panel is about, as `searchDict`'s starting
/// query: the focused hit's span, or empty. Borrowed from the dialog.
pub fn lookupText(self: *const Ui) []const u8 {
    const lk = self.lookup orelse return "";
    const o = self.ocr orelse return "";
    const sp = lk.span() orelse return "";
    if (sp.end > o.text.joined.len or sp.start >= sp.end) return "";
    return o.text.joined[sp.start..sp.end];
}

/// Common tail of `wordLookupAt` and `lookupSelection`: keeps every
/// ranked hit as `self.lookup`, shown one at a time via `hit` (`]`/`[`
/// cycle through them, `cycleLookupHit`), and highlights the best
/// one's span. `source_start` is where the looked-up text began in
/// `Ocr.text.joined`. Clears any open lookup on no match.
pub fn setLookupFromMatch(self: *Ui, m: ?dict_mod.Match, source_start: usize) void {
    const match = m orelse return clearLookup(self);
    clearLookup(self);
    // The two share a slot: a dictionary click replaces an AI answer
    // (and cancels a request still out).
    aipanel.clearAi(self);
    self.lookup = .{ .match = match, .source_start = source_start };
    self.recordLookup(&self.lookup.?.match);
    self.side_dirty = true;
    self.side_reset_scroll = true;
    highlightLookup(self);
}

/// Selects the shown hit's span on the dialog layer -- the same as
/// dragging it by hand -- so it's visible which word the panel is
/// answering for, and Ctrl+Shift+C copies exactly that. Hits cover
/// different lengths (食べ物, then 食べる, then 食), so this runs again
/// on every `]`/`[` and the highlight resizes to match.
pub fn highlightLookup(self: *Ui) void {
    const lk = self.lookup orelse return;
    const sp = lk.span() orelse return;
    highlightSpan(self, sp.start, sp.end);
}

/// Tints bytes `[start, end)` of the dialog's text as its selection.
pub fn highlightSpan(self: *Ui, start: usize, end: usize) void {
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

pub fn clearLookup(self: *Ui) void {
    const lk = self.lookup orelse return;
    lk.match.deinit(self.alloc);
    self.lookup = null;
    self.side_dirty = true;
}

/// `]`/`[` while the lookup panel is showing more than one hit --
/// see `Ui.handleText`, which only routes here instead of its own
/// page-jump binding when that condition holds. Wraps at both ends.
pub fn cycleLookupHit(self: *Ui, delta: i64) void {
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
    highlightLookup(self);
}

/// `s` -- cycles the lookup panel's title size for the rest of the
/// session (`conf.dictionary_title_scale` is only the starting
/// value). Redraws immediately if a lookup is already showing.
pub fn cycleDictTitleScale(self: *Ui) void {
    self.dict_title_scale = switch (self.dict_title_scale) {
        .x1 => .x1_5,
        .x1_5 => .x2,
        .x2 => .x3,
        .x3 => .x1,
    };
    if (self.lookup != null) self.side_dirty = true;
}

/// A dictionary lookup result shown in `Ui.dict_layer`. `match` holds
/// every ranked hit (owned by `Ui.alloc`; `clearLookup` frees it
/// before every replacement and on shutdown) -- not only other spellings of
/// one word but shorter words off the same start, since
/// `dict_mod.lookup` collects every length the way Yomitan does.
///
/// **`entry` indexes `match.groups`, not `match.hits`.** The panel is a
/// list of *words*, one row per entry, with the focused one expanded in
/// place; several spellings of one word (する and 為る) are one entry and
/// one row. `]`/`[` move the focus (`cycleLookupHit`), which is what
/// the dialog highlight and an Anki capture follow.
pub const Lookup = struct {
    match: dict_mod.Match,
    entry: usize = 0,
    /// Where the looked-up text began, as a byte offset into
    /// `Ocr.text.joined`. Every hit's span starts here and runs its own
    /// `source_len`, which is what the dialog's highlight follows as the
    /// focused entry changes (`highlightLookup`).
    source_start: usize,
    /// Found by `searchDict` rather than from the dialog's text: the hits
    /// cover the typed query, not the dialog, so `source_start` and their
    /// `source_len` mean nothing there.
    searched: bool = false,
    /// For a search, the dialog span the lookup it replaced was showing,
    /// if any: still highlighted, and what a card marks.
    search_span: ?Span = null,

    pub const Span = struct { start: usize, end: usize };

    /// The bytes of `Ocr.text.joined` the focused entry is about, or null
    /// for a search begun with nothing highlighted.
    pub fn span(self: Lookup) ?Span {
        if (self.searched) return self.search_span;
        return .{ .start = self.source_start, .end = self.source_start + self.current().source_len };
    }

    fn group(self: Lookup) dict_mod.Group {
        return self.match.groups[self.entry];
    }

    /// The focused entry's best hit -- what the title, the highlight span
    /// and an Anki card are all about.
    pub fn current(self: Lookup) dict_mod.Hit {
        return self.match.hits[self.group().primary];
    }

    fn count(self: Lookup) usize {
        return self.match.groups.len;
    }
};
