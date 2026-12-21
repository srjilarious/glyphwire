// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's Anki card flow (`c`, see `anki.zig`): capturing the note
//! from the bubble and its lookup (`startCard`, `captureNote`), choosing
//! the context image with the crop box over the page (`enterCrop` and
//! the crop handlers), the preview, the editor that changes the note's
//! span and fields (`startEdit`, `applyEdit`, Ctrl+G's AI definition),
//! and sending it (`sendCard`, polled by `pollCard`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const actions = @import("actions.zig");
const mokuro = @import("mokuro.zig");
const dict_mod = @import("gw_yomi").dict;
const ai = @import("ai.zig");
const ai_cache = @import("gw_yomi").ai_cache;
const anki = @import("anki.zig");
const crop = @import("gw_yomi").crop;
const learn = @import("gw_yomi").learn;
const define_mod = @import("gw_yomi").define;
const aipanel = @import("aipanel.zig");
const dictpanel = @import("dictpanel.zig");
const LineEdit = @import("applib").LineEdit;
const zoom = @import("glyphwire").zoom;
const role = glyphwire.Color.role;
const fg_dim = ui_mod.fg_dim;
const fg_warn = ui_mod.fg_warn;
const fg_dialog = ui_mod.fg_dialog;
const fg_lookup_term = ui_mod.fg_lookup_term;
const fg_hint_current = ui_mod.fg_hint_current;
const bg_crop_shade = ui_mod.bg_crop_shade;

const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const crop_line_width = Ui.crop_line_width;
const charBytes = Ui.charBytes;
const appendWrapped = Ui.appendWrapped;
const selectionBytes = Ui.selectionBytes;
const PixelRect = Ui.PixelRect;
const PanelLine = Ui.PanelLine;
const Ocr = ui_mod.Ocr;
const ai_panel_cols = Ui.ai_panel_cols;

pub fn cropping(self: *const Ui) bool {
    const cd = self.card orelse return false;
    return cd.phase == .crop;
}

/// Whether a card has a request out, so `run` keeps ticking to
/// notice it finish.
pub fn cardBusy(self: *const Ui) bool {
    const cd = self.card orelse return false;
    if (cd.phase == .edit and cd.phase.edit.request != null) return true;
    return cd.probe != null or cd.phase == .sending;
}

pub fn cardMessage(self: *Ui, comptime fmt: []const u8, args: anytype) void {
    self.setMessage(fmt, args);
    self.status_dirty = true;
}

/// `c`: start a card from whatever the side panel is showing -- a
/// dictionary lookup (a word card), or an AI answer (a word card
/// around its highlighted word, else a sentence card). Captures the
/// note, starts the audio probe and puts the crop box up.
pub fn startCard(self: *Ui) void {
    if (!self.conf.anki_cards) return cardMessage(self, "Anki cards are off -- set anki_cards = true in read.conf.lua", .{});
    const o = &(self.ocr orelse return cardMessage(self, "Anki cards need a book with mokuro OCR", .{}));
    const page = o.page orelse return;
    const block = o.current() orelse return cardMessage(self, "open a bubble and click a word first", .{});

    const note = captureNote(self, o) catch |err| return cardMessage(self, "couldn't start the card ({t})", .{err});
    var captured = note orelse return cardMessage(self, "click a word to look it up, or ask the AI (a), then press c", .{});
    const bubble = self.alloc.dupe(u8, o.text.joined) catch {
        captured.deinit(self.alloc);
        return cardMessage(self, "couldn't start the card (out of memory)", .{});
    };

    const bounds: crop.Size = .{ .w = self.page_px.w, .h = self.page_px.h };
    self.card = .{
        .note = captured,
        .bubble = bubble,
        .phase = .{ .crop = .{} },
        .box = crop.initial(ocrImageRect(self, page, block.box), bounds),
    };
    startAudioProbe(self);
    enterCrop(self);
}

/// The note for the open bubble, or null when neither side panel has
/// anything to make a card from.
pub fn captureNote(self: *Ui, o: *Ocr) !?anki.Note {
    const alloc = self.alloc;
    const sentence = o.text.joined;
    const book = ai.bookTitle(self.book.path);
    const audio = self.conf.anki_audio_url;

    if (self.lookup) |lk| {
        const hit = lk.current();
        // A searched word may have no span in the bubble: an empty one.
        const sp = lk.span() orelse dictpanel.Lookup.Span{ .start = 0, .end = 0 };
        const start = @min(sp.start, sentence.len);
        const end = @min(@max(sp.end, start), sentence.len);
        const answer = cachedAiAnswer(self, o, sentence[start..end]);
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
pub fn cachedAiAnswer(self: *Ui, o: *Ocr, word: []const u8) ?[]u8 {
    if (!self.conf.ai_lookup) return null;
    for ([_][]const u8{ word, "" }) |highlight| {
        const prompt = aipanel.buildAiPrompt(self, o, highlight) catch return null;
        defer prompt.deinit(self.alloc);
        if (aipanel.cacheGet(self, ai_cache.key(self.conf.ai_provider, self.conf.aiModel(), prompt))) |text| return text;
    }
    return null;
}

/// A mokuro box in page-image pixels -- `ocrScale` without the zoom.
pub fn ocrImageRect(self: *const Ui, page: *const mokuro.Page, box: mokuro.Box) crop.Rect {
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

pub fn startAudioProbe(self: *Ui) void {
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

pub fn enterCrop(self: *Ui) void {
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
pub fn leaveCrop(self: *Ui) void {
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
pub fn acceptCrop(self: *Ui) void {
    const cd = &(self.card orelse return);
    const bytes = self.book.readPage(self.alloc, self.page) catch |err| {
        cardMessage(self, "couldn't re-read the page for the image ({t}); card has no image", .{err});
        return leaveCrop(self);
    };
    defer self.alloc.free(bytes);
    const encoded = crop.encodeJpeg(self.alloc, bytes, cd.box, .{
        .max_w = @intCast(self.conf.anki_image_max_width),
        .max_h = @intCast(self.conf.anki_image_max_height),
        .quality = @intCast(self.conf.anki_image_quality),
    }) catch |err| {
        cardMessage(self, "couldn't make the image ({t}); card has no image", .{err});
        return leaveCrop(self);
    };
    cd.note.setImage(self.alloc, .{ .jpeg = encoded.jpeg, .width = encoded.width, .height = encoded.height });
    leaveCrop(self);
}

/// The editor, while the card is in it.
pub fn cardEdit(self: *Ui) ?*CardEdit {
    if (self.card) |*cd| switch (cd.phase) {
        .edit => |*ed| return ed,
        else => {},
    };
    return null;
}

/// `e` on the preview: the editor, its fields filled from the note.
pub fn startEdit(self: *Ui) void {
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
    cardMessage(self, "editing the card: drag over the bubble, or click its first and last character, to set what it's about", .{});
    self.side_dirty = true;
    self.side_reset_scroll = true;
    // The dialog shows the card's sentence (fixed, if it was) and span.
    self.dialog_dirty = true;
}

/// The Sentence field changed from `old`: the span carried along, or
/// cleared when the edit crossed one of its ends, and the dialog
/// redrawn with the new text.
pub fn sentenceEdited(self: *Ui, ed: *CardEdit, old: []const u8) void {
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
    cardMessage(self, "the edit crossed the span: pick it again, or leave none for a sentence card", .{});
}

/// A copy of the Sentence field's text when it has the focus (and so
/// may be about to change), for `sentenceEdited`. Owned.
pub fn sentenceBeforeEdit(self: *Ui, ed: *const CardEdit) !?[]u8 {
    if (ed.focus != CardEdit.sentence) return null;
    return try self.alloc.dupe(u8, ed.text());
}

/// Frees the editor, cancelling an AI definition that's out.
pub fn dropEdit(self: *Ui, ed: *CardEdit) void {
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
pub fn leaveEdit(self: *Ui) void {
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
    dropEdit(self, ed);
    cd.phase = .preview;
    self.side_dirty = true;
    self.side_reset_scroll = true;
    self.dialog_dirty = true;
    cardMessage(self, "edit discarded", .{});
}

/// A key while editing. The focused field takes its editing keys;
/// around them: Tab / Shift+Tab / Up / Down move between fields,
/// Enter applies, Escape leaves, Ctrl+G asks the AI to define the
/// selection, Ctrl+X drops the span (a sentence card). PgUp/PgDn
/// still scroll the panel through the card's bindings.
pub fn editKey(self: *Ui, ed: *CardEdit, k: glyphwire.KeyEvent) !void {
    const key = k.key;
    if (k.mods.ctrl and key == .g) return askDefine(self, ed);
    if (k.mods.ctrl and key == .x) return setEditSpan(self, ed, 0, 0);
    if (key == .tab or key == .up or key == .down) {
        const back = key == .up or (key == .tab and k.mods.shift);
        const n = CardEdit.field_count;
        ed.focus = if (back) (ed.focus + n - 1) % n else (ed.focus + 1) % n;
        self.side_dirty = true;
        return;
    }
    const before = try sentenceBeforeEdit(self, ed);
    defer if (before) |b| self.alloc.free(b);
    switch (ed.fields[ed.focus].handleKey(key, k.mods)) {
        .submit => return applyEdit(self),
        .cancel => return leaveEdit(self),
        .moved => self.side_dirty = true,
        .edited => {
            self.side_dirty = true;
            if (before) |b| sentenceEdited(self, ed, b);
        },
        .ignored => {
            const action = self.keymaps.lookup(.card, key, k.mods) orelse return;
            return performCard(self, action);
        },
    }
}

/// A finished press in the dialog while editing: a drag sets the span
/// to what it covered; a click sets its first character, and the next
/// click its last (either order).
pub fn editSpanFromDialog(self: *Ui, ed: *CardEdit, anchor: glyphwire.SelectionPoint, active: glyphwire.SelectionPoint, moved: bool) void {
    const o = &(self.ocr orelse return);
    // `dialogText` shows the Sentence field over the card's bubble, so
    // anything else is another bubble (or an emptied field).
    if (!std.mem.eql(u8, o.text.joined, ed.text())) {
        return cardMessage(self, "the dialog shows another bubble than the card's", .{});
    }
    if (moved) {
        const r = selectionBytes(o, anchor, active) orelse return;
        return setEditSpan(self, ed, r.start, r.end);
    }
    self.client.clearSelection(self.dialog_layer) catch {};
    const at = charBytes(o, anchor) orelse return;
    if (!ed.picking_end) {
        ed.picking_end = true;
        ed.start = at.start;
        ed.end = at.end;
        ed.status = .none;
        self.side_dirty = true;
        return cardMessage(self, "now click the last character", .{});
    }
    setEditSpan(self, ed, @min(ed.start, at.start), @max(ed.end, at.end));
}

/// Sets the span and looks the selection up whole in the dictionary:
/// a match fills the word, reading and meaning; none leaves the word
/// as the selection and the rest as it was, for Ctrl+G or typing.
pub fn setEditSpan(self: *Ui, ed: *CardEdit, start: usize, end: usize) void {
    const alloc = self.alloc;
    ed.start = start;
    ed.end = end;
    ed.picking_end = false;
    self.side_dirty = true;
    // Redrawn so the dialog's tint is the span (`renderDialog`).
    self.dialog_dirty = true;
    if (end <= start) {
        ed.status = .none;
        return cardMessage(self, "no span: this will be a sentence card", .{});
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
    cardMessage(self, "not in the dictionary -- ctrl+g asks the AI", .{});
}

/// Ctrl+G: asks the AI for the selection's reading and meaning in its
/// bubble (gw-yomi's `define`), from the AI cache when it has been
/// asked before.
pub fn askDefine(self: *Ui, ed: *CardEdit) void {
    const alloc = self.alloc;
    if (ed.request != null) return;
    if (ed.end <= ed.start) return cardMessage(self, "select what the card is about first", .{});
    if (!self.conf.ai_lookup) return cardMessage(self, "AI lookup is off -- set ai_lookup = true in read.conf.lua", .{});
    const provider = self.conf.ai_provider;
    if (provider.needsKey() and self.ai_api_key == null) return cardMessage(self, "no API key: ${s} is not set", .{self.conf.aiApiKeyEnv()});

    const text = ed.text()[ed.start..ed.end];
    const prompt = define_mod.buildPrompt(alloc, .{ .text = text, .sentence = ed.text(), .level = self.conf.learn_level }) catch return;
    defer prompt.deinit(alloc);
    const key = ai_cache.key(provider, self.conf.aiModel(), prompt);
    if (aipanel.cacheGet(self, key)) |cached| {
        defer alloc.free(cached);
        _ = takeDefinition(self, ed, text, cached);
        return;
    }

    const io = self.client.io;
    const job = ai.Job.create(alloc, io, .{
        .provider = provider,
        .endpoint = self.conf.aiEndpoint(),
        .model = self.conf.aiModel(),
        .api_key = if (provider.needsKey()) self.ai_api_key else null,
        .prompt = prompt,
    }) catch return cardMessage(self, "out of memory building the request", .{});
    const owned = alloc.dupe(u8, text) catch {
        job.destroy();
        return;
    };
    const future = io.concurrent(ai.Job.run, .{job}) catch |err| {
        job.destroy();
        alloc.free(owned);
        return cardMessage(self, "couldn't start the request ({t})", .{err});
    };
    ed.request = .{ .job = job, .future = future, .key = key, .text = owned };
    ed.status = .asking;
    self.side_dirty = true;
}

/// Once a tick while editing: collects the AI definition.
pub fn pollDefine(self: *Ui, ed: *CardEdit) void {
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
            if (takeDefinition(self, ed, req.text, raw)) {
                if (aipanel.aiCache(self)) |cch| cch.put(req.key, raw, .{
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
pub fn takeDefinition(self: *Ui, ed: *CardEdit, text: []const u8, raw: []const u8) bool {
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
pub fn applyEdit(self: *Ui) void {
    const cd = &(self.card orelse return);
    const ed = &cd.phase.edit;
    const alloc = self.alloc;
    const old = &cd.note;
    const sentence = ed.text();
    if (std.mem.trim(u8, sentence, " \t").len == 0) return cardMessage(self, "the sentence is empty", .{});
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
    }) catch return cardMessage(self, "couldn't apply the edit (out of memory)", .{});
    note.image = old.image;
    old.image = null;

    if (cd.probe) |p| {
        var future = p.future;
        future.cancel(self.client.io);
        p.job.destroy();
        cd.probe = null;
    }
    dropEdit(self, ed);
    old.deinit(alloc);
    cd.note = note;
    cd.phase = .preview;
    startAudioProbe(self);
    self.side_dirty = true;
    self.side_reset_scroll = true;
    // Back to the bubble's own OCR; the fix lives on the card alone.
    self.dialog_dirty = true;
    cardMessage(self, "card updated", .{});
}

/// The editor in the side panel: the bubble with the span in brackets,
/// what the lookup found, the fields with the focused one's caret, and
/// the keys.
pub fn appendEdit(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), ed: *const CardEdit, width: usize) !void {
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

pub fn skipImage(self: *Ui) void {
    const cd = &(self.card orelse return);
    cd.note.setImage(self.alloc, null);
    leaveCrop(self);
}

/// Drops the card, cancelling anything it has out -- each future is
/// cancelled and awaited before its job is freed.
pub fn clearCard(self: *Ui) void {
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
        .edit => |*ed| dropEdit(self, ed),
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
pub fn performCard(self: *Ui, action: actions.Action) !void {
    const cd = &self.card.?;
    switch (cd.phase) {
        .crop => {
            // Nudge one cell's worth, for the last bit of framing.
            const step_x: i64 = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.w)) / self.layout.scale)), 1);
            const step_y: i64 = @max(@as(i64, @intFromFloat(@as(f32, @floatFromInt(self.cell.h)) / self.layout.scale)), 1);
            switch (action) {
                .accept => return acceptCrop(self),
                .cancel => return skipImage(self),
                .nudgeLeft => nudgeCrop(self, -step_x, 0),
                .nudgeRight => nudgeCrop(self, step_x, 0),
                .nudgeUp => nudgeCrop(self, 0, -step_y),
                .nudgeDown => nudgeCrop(self, 0, step_y),
                .cropGrow => scaleCrop(self, 1.15),
                .cropShrink => scaleCrop(self, 1.0 / 1.15),
                else => {},
            }
        },
        .preview => switch (action) {
            .accept => return sendCard(self),
            .cancel => {
                clearCard(self);
                return cardMessage(self, "card discarded", .{});
            },
            .recrop => return enterCrop(self),
            .editCard => return startEdit(self),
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
            return cardMessage(self, "send cancelled -- the card may still have reached Anki", .{});
        },
        .failure => |msg| switch (action) {
            .accept => {
                self.alloc.free(msg);
                cd.phase = .preview;
                return sendCard(self);
            },
            .cancel => return clearCard(self),
            .recrop => {
                self.alloc.free(msg);
                return enterCrop(self);
            },
            .editCard => {
                self.alloc.free(msg);
                cd.phase = .preview;
                return startEdit(self);
            },
            else => {},
        },
    }
}

pub fn nudgeCrop(self: *Ui, dx: i64, dy: i64) void {
    const cd = &(self.card orelse return);
    cd.box = crop.dragged(cd.box, .move, dx, dy, .{ .w = self.page_px.w, .h = self.page_px.h });
    self.crop_dirty = true;
}

pub fn scaleCrop(self: *Ui, factor: f32) void {
    const cd = &(self.card orelse return);
    cd.box = crop.scaled(cd.box, factor, .{ .w = self.page_px.w, .h = self.page_px.h });
    self.crop_dirty = true;
}

/// The page-image pixel under the centre of window cell `cell`. Not
/// clipped to the page: a press beside it still names a point the
/// box's nearest corner can be pulled towards.
pub fn cellImagePx(self: *const Ui, cell: glyphwire.CellPos) struct { x: i64, y: i64 } {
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
pub fn cellImageStep(self: *const Ui) struct { x: i64, y: i64 } {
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
pub fn handleCropButton(self: *Ui, ev: glyphwire.MouseButtonEvent) !void {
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
    const p = cellImagePx(self, ev.cell);
    const step = cellImageStep(self);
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

pub fn handleCropMove(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
    const cd = &self.card.?;
    const st = switch (cd.phase) {
        .crop => |*c| c,
        else => return,
    };
    const drag = st.drag orelse return;
    const step = cellImageStep(self);
    const dx = (@as(i64, @intCast(ev.cell.col)) - @as(i64, @intCast(drag.cell.col))) * step.x;
    const dy = (@as(i64, @intCast(ev.cell.row)) - @as(i64, @intCast(drag.cell.row))) * step.y;
    const next = crop.dragged(drag.start, drag.handle, dx, dy, .{ .w = self.page_px.w, .h = self.page_px.h });
    if (std.meta.eql(next, cd.box)) return;
    cd.box = next;
    self.crop_dirty = true;
}

/// Draws the crop box as rects on `page_layer` -- four filled,
/// translucent shades covering the page around the box, and the box's
/// outline -- or removes them when no card is cropping. In the scaled
/// page's own pixels, so the box sits exactly on the pixels that will
/// be cut and pans with the page by itself.
///
/// The rects are created once on entering the crop step (one round
/// trip) and only `update_rect`-ed after that: a drag redraws on every
/// cell of pointer motion, which is then one small notification batch.
pub fn renderCrop(self: *Ui) !void {
    self.crop_dirty = false;
    const layer = self.page_layer;
    var b = self.client.batch();
    defer b.deinit();

    const cd = self.card orelse return destroyCropRects(self, &b);
    if (cd.phase != .crop) return destroyCropRects(self, &b);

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

pub fn destroyCropRects(self: *Ui, b: *glyphwire.Client.Batch) !void {
    const handles = self.crop_rects orelse return;
    self.crop_rects = null;
    for (handles) |h| try b.destroyRect(h);
    var results = try b.send();
    results.deinit();
}

/// Enter on the preview: post the note to AnkiConnect in the
/// background.
pub fn sendCard(self: *Ui) void {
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
    }) catch return failCard(self, "out of memory building the request");
    defer alloc.free(body);
    const job = anki.Job.create(alloc, io, .{ .add = .{ .sync = self.conf.anki_sync_after_add } }, self.conf.anki_url, body) catch
        return failCard(self, "out of memory building the request");
    const future = io.concurrent(anki.Job.run, .{job}) catch {
        job.destroy();
        return failCard(self, "couldn't start the request");
    };
    cd.phase = .{ .sending = .{ .job = job, .future = future } };
    self.side_dirty = true;
}

pub fn failCard(self: *Ui, msg: []const u8) void {
    const cd = &(self.card orelse return);
    cd.phase = .{ .failure = self.alloc.dupe(u8, msg) catch return };
    self.side_dirty = true;
}

/// Once a tick: collect the audio probe and the send when they finish.
pub fn pollCard(self: *Ui) void {
    const cd = &(self.card orelse return);
    const io = self.client.io;
    if (cd.phase == .edit) pollDefine(self, &cd.phase.edit);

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

    const r = result orelse return failCard(self, "the request produced no result");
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
            clearCard(self);
            if (added.sync_failure) |f| {
                cardMessage(self, "added to {s}, but the AnkiWeb sync failed: {s}", .{ deck, f });
            } else if (self.conf.anki_sync_after_add) {
                cardMessage(self, "added to {s} and synced", .{deck});
            } else {
                cardMessage(self, "added to {s}", .{deck});
            }
        },
        .failure => |msg| cd.phase = .{ .failure = msg },
        .audio => failCard(self, "unexpected reply"),
    }
    self.side_dirty = true;
}

/// The card preview in the side slot: where it is going, every mapped
/// field with what will fill it, and the keys.
pub fn renderCard(self: *Ui) !void {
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
        try appendEdit(self, a, &lines, &cd.phase.edit, inner_max);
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

/// An Anki card being made (`c`, see anki.zig): the captured note, then
/// three steps -- pick the image, look over the preview, send -- with
/// `e` on the preview opening the editor (`CardEdit`) in between.
pub const Card = struct {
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
pub const CardEdit = struct {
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

    pub fn text(self: *const CardEdit) []const u8 {
        return self.fields[sentence].text();
    }
    /// How the meaning field joins and splits senses: one field, many senses.
    const sense_sep = " / ";

    const Status = enum { none, dictionary, missing, asking, ai, failed };
};
