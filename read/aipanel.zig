// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's AI panel, in the dictionary panel's slot: a translation of
//! the bubble (`a`, `startAi`), or study mode's guess-first quiz about it
//! (`quizAnswered`), sent through `ai.zig`'s job and cached by gw-yomi's
//! `ai_cache` (`aiCache`); and the conversation under a translation
//! (`i`, `Chat`, `startFollowUp`), each reply's points logged for study.
//! The request runs on a future that `pollAi` / `pollFollowUp` check
//! once a tick, so the reader never waits on the network.

const std = @import("std");
const glyphwire = @import("glyphwire");
const mokuro = @import("mokuro.zig");
const place = @import("place.zig");
const ai = @import("ai.zig");
const ai_cache = @import("gw_yomi").ai_cache;
const quiz_mod = @import("gw_yomi").quiz;
const chat_mod = @import("gw_yomi").chat;
const LineEdit = @import("applib").LineEdit;
const role = glyphwire.Color.role;
const fg_dim = ui_mod.fg_dim;
const fg_warn = ui_mod.fg_warn;
const fg_dialog = ui_mod.fg_dialog;
const fg_right = ui_mod.fg_right;
const fg_wrong = ui_mod.fg_wrong;
const fg_lookup_term = ui_mod.fg_lookup_term;

const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const dictpanel = @import("dictpanel.zig");
const Ocr = ui_mod.Ocr;
const PanelLine = Ui.PanelLine;
const ai_panel_cols = Ui.ai_panel_cols;
const appendWrapped = Ui.appendWrapped;
const BubbleContext = Ui.BubbleContext;
const Reveal = Ui.Reveal;

/// Draws the AI panel for `self.ai` in the side slot: the first-send
/// confirmation, the "sending" notice, the answer, or why there isn't
/// one.
pub fn renderAi(self: *Ui) !void {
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
            if (self.ai.?.chat) |*ch| try appendChat(self, a, &lines, ch, inner_max);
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
pub fn appendQuiz(a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), q: quiz_mod.Quiz, picked: ?usize, width: usize) !void {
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

pub fn aiSending(self: *const Ui) bool {
    const panel = self.ai orelse return false;
    if (panel.chat) |ch| if (ch.request != null) return true;
    return panel.phase == .sending;
}

/// `a`, or a click on the dialog's ` a:AI ` tag: ask about the open
/// bubble. Opens the AI panel in the side slot and, in order: answers
/// from the cache when it can (no confirm, nothing sent), reports a
/// missing API key, waits on the first-send confirmation, or sends.
pub fn startAi(self: *Ui) void {
    if (!self.conf.ai_lookup) {
        self.setMessage("AI lookup is off -- set ai_lookup = true in read.conf.lua", .{});
        self.status_dirty = true;
        return;
    }
    const o = &(self.ocr orelse return);
    if (o.current() == null or o.hidden) return;
    // One request at a time; `a` again while it's out is a no-op
    // rather than a second bill.
    if (aiSending(self)) return;
    // Study mode guesses first: the question, and only once it is
    // answered does `a` again fetch the translation.
    const kind: @FieldType(AiPanel, "kind") = if (self.studying and !quizAnswered(self)) .quiz else .translate;
    openAi(self, o, kind) catch |err| {
        self.setMessage("AI lookup failed ({t})", .{err});
        self.status_dirty = true;
    };
}

/// Whether the side panel holds an answered quiz about the open bubble.
pub fn quizAnswered(self: *const Ui) bool {
    const panel = self.ai orelse return false;
    const o = self.ocr orelse return false;
    const q = switch (panel.phase) {
        .quiz => |q| q,
        else => return false,
    };
    return q.picked != null and panel.page == self.page + 1 and o.at != null and panel.block == o.at.?;
}

pub fn openAi(self: *Ui, o: *Ocr, kind: @FieldType(AiPanel, "kind")) !void {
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

    const prompt = if (kind == .quiz) try buildQuizPrompt(self, o) else try buildAiPrompt(self, o, highlight);
    errdefer prompt.deinit(alloc);

    dictpanel.clearLookup(self);
    clearAi(self);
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

    if (cacheGet(self, panel.key)) |text| {
        if (kind == .quiz) {
            defer alloc.free(text);
            takeQuizAnswer(self, panel, text);
        } else {
            panel.phase = .{ .answer = text };
            openChat(self, panel);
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
    sendAi(self);
}

/// The AI request for the open bubble, asking about `highlight` when
/// it isn't empty. Shared by `openAi` and the card's cache check
/// (`cachedAiAnswer`), which has to rebuild the exact prompt to find
/// the answer it was cached under.
pub fn buildAiPrompt(self: *Ui, o: *Ocr, highlight: []const u8) !ai.Prompt {
    const alloc = self.alloc;
    const ctx = try bubbleContext(self, o);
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

pub fn bubbleContext(self: *Ui, o: *Ocr) !BubbleContext {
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
pub fn buildQuizPrompt(self: *Ui, o: *Ocr) !ai.Prompt {
    const alloc = self.alloc;
    const ctx = try bubbleContext(self, o);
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
pub fn takeQuizAnswer(self: *Ui, panel: *AiPanel, text: []const u8) void {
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
pub fn confirmAi(self: *Ui) void {
    self.ai_confirmed = true;
    sendAi(self);
}

/// Starts the request for `self.ai`'s prompt on a background task.
pub fn sendAi(self: *Ui) void {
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
    }) catch return failAi(self, "out of memory building the request");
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

pub fn failAi(self: *Ui, msg: []const u8) void {
    const panel = &(self.ai orelse return);
    const copy = self.alloc.dupe(u8, msg) catch return;
    panel.phase = .{ .failure = copy };
    self.side_dirty = true;
}

/// Once a tick while a request is out: collect it when it's done,
/// otherwise keep the elapsed counter on the panel current.
pub fn pollAi(self: *Ui) void {
    pollFollowUp(self);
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
    const answer = result orelse return failAi(self, "the request produced no result");
    switch (answer) {
        .failure => |msg| panel.phase = .{ .failure = msg },
        .text => |raw| {
            defer self.alloc.free(raw);
            if (panel.kind == .quiz) {
                // Cached raw, and only once it parses: a reply that
                // broke the format should be asked for again, not
                // served from the cache forever.
                takeQuizAnswer(self, panel, raw);
                if (panel.phase == .quiz) cachePut(self, panel, raw);
                return;
            }
            const text = ai.plainText(self.alloc, raw) catch return failAi(self, "out of memory");
            panel.phase = .{ .answer = text };
            cachePut(self, panel, text);
            openChat(self, panel);
        },
    }
}

/// Drops the AI panel. A request still out is cancelled -- the
/// future is cancelled and awaited before its job is freed, so the
/// background task never touches freed memory.
pub fn clearAi(self: *Ui) void {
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
    if (panel.chat) |*ch| dropChat(self, ch);
    panel.prompt.deinit(self.alloc);
    self.alloc.free(panel.highlight);
    self.ai = null;
    self.side_dirty = true;
}

/// The cache, opened on first use. Null when caching is off, there's
/// no config directory to keep it in, or it failed to open once
/// already this session.
pub fn aiCache(self: *Ui) ?*ai_cache.Cache {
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

pub fn cacheGet(self: *Ui, key: ai_cache.Key) ?[]u8 {
    const cch = aiCache(self) orelse return null;
    return cch.get(self.alloc, key) catch null;
}

pub fn cachePut(self: *Ui, panel: *const AiPanel, text: []const u8) void {
    const cch = aiCache(self) orelse return;
    cch.put(panel.key, text, .{
        .title = ai.bookTitle(self.book.path),
        .page = panel.page,
        .block = panel.block,
        .highlight = panel.highlight,
        .provider = self.conf.ai_provider,
        .model = self.conf.aiModel(),
    }) catch |err| std.log.warn("gw-read: couldn't cache the AI answer ({t})", .{err});
}

/// Starts the panel's chat once a translation is showing, with the
/// transcript cached for this translation when there is one.
pub fn openChat(self: *Ui, panel: *AiPanel) void {
    if (panel.kind != .translate or panel.chat != null) return;
    var ch: Chat = .{
        .arena = .init(self.alloc),
        .key = ai_cache.chatKey(self.conf.ai_provider, self.conf.aiModel(), panel.prompt),
    };
    if (cacheGet(self, ch.key)) |text| {
        defer self.alloc.free(text);
        if (chat_mod.parseTranscript(ch.arena.allocator(), text)) |t| {
            ch.turns.appendSlice(ch.arena.allocator(), t.turns) catch {};
        } else |err| std.log.warn("gw-read: couldn't read a cached chat ({t}); starting it afresh", .{err});
    }
    panel.chat = ch;
}

pub fn dropChat(self: *Ui, ch: *Chat) void {
    _ = cancelFollowUp(self);
    if (ch.input) |*field| field.deinit(self.alloc);
    if (ch.failure) |f| self.alloc.free(f);
    ch.arena.deinit();
}

/// The panel's chat, when there is one.
pub fn openPanelChat(self: *Ui) ?*Chat {
    if (self.ai) |*panel| if (panel.chat) |*ch| return ch;
    return null;
}

/// The question field, while it is open.
pub fn chatInput(self: *Ui) ?*LineEdit {
    const ch = openPanelChat(self) orelse return null;
    if (ch.input) |*field| return field;
    return null;
}

/// `i`: opens the question field under the translation.
pub fn startFollowUp(self: *Ui) void {
    const ch = openPanelChat(self) orelse {
        self.setMessage("a follow-up needs an AI translation showing -- press a first", .{});
        self.status_dirty = true;
        return;
    };
    if (ch.request != null or ch.input != null) return;
    ch.input = .empty;
    ch.reveal_end = true;
    self.side_dirty = true;
}

pub fn closeFollowUp(self: *Ui) void {
    const ch = openPanelChat(self) orelse return;
    if (ch.input) |*field| field.deinit(self.alloc);
    ch.input = null;
    self.side_dirty = true;
}

/// Enter in the question field: sends the question with the bubble,
/// the translation and the turns so far. Typing a question and
/// pressing Enter is consent enough to send it, so it also counts as
/// the session's first-send confirmation.
pub fn submitFollowUp(self: *Ui) void {
    const alloc = self.alloc;
    const panel = &(self.ai orelse return);
    const ch = &(panel.chat orelse return);
    const field = &(ch.input orelse return);
    const question = std.mem.trim(u8, field.text(), " \t");
    if (question.len == 0) return closeFollowUp(self);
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

    const ctx = bubbleContext(self, o) catch |err| return failed(self, ch, "couldn't read the bubble ({t})", .{err});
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
pub fn cancelFollowUp(self: *Ui) bool {
    const ch = openPanelChat(self) orelse return false;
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
pub fn pollFollowUp(self: *Ui) void {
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
            takeFollowUp(self, panel, ch, req.question, raw) catch {
                ch.failure = self.alloc.dupe(u8, "out of memory reading the reply") catch null;
            };
        },
    }
}

/// A reply into the transcript: its points logged as `explain`
/// events, the transcript re-cached.
pub fn takeFollowUp(self: *Ui, panel: *const AiPanel, ch: *Chat, question: []const u8, raw: []const u8) !void {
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

    const cch = aiCache(self) orelse return;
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
pub fn appendChat(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList(PanelLine), ch: *const Chat, width: usize) !void {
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

/// The AI translation panel, shown in the dictionary panel's slot
/// (`Ui.dict_layer`) -- the two replace each other, never both. Opened
/// by `a` or a click on the dialog's ` a:AI ` tag (`startAi`).
pub const AiPanel = struct {
    phase: union(enum) {
        /// `ai_confirm_before_send`: the first send of the session waits
        /// here for Enter, naming where the text is about to go.
        confirm,
        /// A request is out. `future` runs `job.run`; `run` polls
        /// `job.done` once a tick and `clearAi` cancels the future.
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
pub const Chat = struct {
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
