// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's syntax highlighting: tree-sitter parsing through applib's
//! `syntax`, the edit journal that drives incremental reparses, budgeted
//! parsing, injections, and the span cache and selection repaint built
//! on the spans.

const std = @import("std");
const testz = @import("testz");
const zoe = @import("zoe_support");
const Buffer = zoe.Buffer;
const SpanCache = zoe.spancache.SpanCache;
const rowcount = zoe.rowcount;

const helpers = @import("zoe_helpers.zig");
const grammarsInstalled = helpers.grammarsInstalled;
const grammar_test_dir = helpers.grammar_test_dir;
const spanAt = helpers.spanAt;

// ─── Syntax highlighting (tree-sitter) ──────────────────────────────────

const syntax = @import("applib").syntax;

pub fn themeColorForWalksDottedPrefixesTest(_: std.Io, _: std.mem.Allocator) !void {
    var theme = syntax.Theme.initDefault();
    // An exact group has a colour.
    try testz.expectTrue(theme.colorFor("keyword") != null);
    // A dotted name with no mapping of its own falls back to the nearest
    // prefix that has one: `keyword.function` -> `keyword`.
    try testz.expectTrue(theme.colorFor("keyword.function.macro").?.eql(theme.colorFor("keyword").?));
    // The walk stops at the *first* known prefix, so a name whose prefix
    // is itself mapped resolves to that, not further up.
    try testz.expectTrue(theme.colorFor("string.special.key").?.eql(theme.colorFor("string.special").?));
    // `@none` and unknown groups get nothing.
    try testz.expectTrue(theme.colorFor("none") == null);
    try testz.expectTrue(theme.colorFor("nonsense.group") == null);
    // An override by name takes effect for that group and its fallbacks.
    try testz.expectTrue(theme.setByName("keyword", .{ .r = 1, .g = 2, .b = 3 }));
    try testz.expectEqual(theme.colorFor("keyword.function").?.g, 2);
}

// The highlighter takes plain bytes; these hand it a `Buffer`'s text the
// way `ui.zig` does.
fn reparseBuf(hl: *syntax.Highlighter, buf: *const Buffer) !void {
    const text = try buf.text(hl.alloc);
    defer hl.alloc.free(text);
    try hl.reparse(text);
}

fn beginParseBuf(hl: *syntax.Highlighter, buf: *const Buffer, prefix_end: usize, budget: syntax.ParseBudget) !syntax.ParseProgress {
    const text = try buf.text(hl.alloc);
    defer hl.alloc.free(text);
    return hl.beginParse(text, prefix_end, budget);
}

/// Reads the gap buffer in place, the way zoe does; `buf` must outlive
/// `hl`'s use of the tree.
fn reparseIncrementalBuf(hl: *syntax.Highlighter, buf: *const Buffer, changed: *std.ArrayList(syntax.ByteRange)) !bool {
    return hl.reparseIncremental(buf.textSource(), changed);
}

pub fn syntaxRegistryLoadsBundledGrammarTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    try testz.expectEqualStr(reg.nameForPath("pkg/data.json").?, "json");
    try testz.expectTrue(reg.nameForPath("notes.txt") == null);

    const g = reg.get("json") orelse return error.GrammarMissing;
    try testz.expectTrue(g.language.abiVersion() >= syntax.min_abi_version);
}

pub fn syntaxHighlightsJsonSpansTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    const src = "{\"a\": 12}";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    try reparseBuf(&hl, &buf);
    try testz.expectTrue(hl.ready());

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    try hl.lineSpans(0, src.len, &spans);

    // The string key and the number are both captured; every span must
    // sit inside the line and be non-empty.
    try testz.expectTrue(spans.items.len >= 2);
    for (spans.items) |sp| {
        try testz.expectTrue(sp.start < sp.end);
        try testz.expectTrue(sp.end <= src.len);
    }
    // `12` is at bytes 6..8 -- some span must cover it.
    var covers_number = false;
    for (spans.items) |sp| {
        if (sp.start <= 6 and sp.end >= 7) covers_number = true;
    }
    try testz.expectTrue(covers_number);
}

pub fn syntaxMapsLuaAndShellExtensionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    try testz.expectEqualStr(reg.nameForPath("init.lua").?, "lua");
    // glyphwire's own configs are `X.conf.lua`, so the plain `.lua`
    // mapping is what highlights them -- no `.conf` entry needed.
    try testz.expectEqualStr(reg.nameForPath("~/.config/glyphwire/zoe.conf.lua").?, "lua");
    try testz.expectTrue(reg.nameForPath("nginx.conf") == null);
    try testz.expectEqualStr(reg.nameForPath("build.sh").?, "bash");
    try testz.expectEqualStr(reg.nameForPath("prompt.zsh").?, "bash");

    // A Markdown fence labelled `sh` has to find the `bash` directory.
    try testz.expectEqualStr(syntax.Registry.resolveAlias("sh"), "bash");
    try testz.expectEqualStr(syntax.Registry.resolveAlias("shell"), "bash");
}

pub fn syntaxHighlightsLuaAndShellTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();

    const cases = [_]struct { name: []const u8, src: []const u8 }{
        .{ .name = "lua", .src = "local x = 1" },
        .{ .name = "bash", .src = "if true; then echo hi; fi" },
    };
    for (cases) |c| {
        const g = reg.get(c.name) orelse return error.GrammarMissing;
        try testz.expectTrue(g.language.abiVersion() >= syntax.min_abi_version);

        var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
        defer hl.deinit();
        try hl.setLanguage(c.name, g);

        var buf = try Buffer.initFromText(alloc, c.src);
        defer buf.deinit();
        try reparseBuf(&hl, &buf);
        try testz.expectTrue(hl.ready());

        var spans: std.ArrayList(syntax.Span) = .empty;
        defer spans.deinit(alloc);
        try hl.lineSpans(0, c.src.len, &spans);

        // Both lines open with a keyword, so something must colour the
        // first byte -- which is the proof the query actually compiled
        // against the grammar rather than silently producing nothing.
        try testz.expectTrue(spans.items.len >= 1);
        try testz.expectEqual(spans.items[0].start, 0);
    }
}

// ─── Incremental reparse: the buffer edit journal ───────────────────────

pub fn bufferJournalsEditsOnlyWhileTrackingTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc\ndef\n");
    defer buf.deinit();

    // Off by default -- nothing is recorded.
    try buf.insert(1, "X");
    try testz.expectEqual(buf.pending_edits.items.len, 0);

    buf.track_edits = true;

    // "aXbc\ndef\n": insert "YY" just before the first newline (offset 4).
    try buf.insert(4, "YY");
    try testz.expectEqual(buf.pending_edits.items.len, 1);
    {
        const e = buf.pending_edits.items[0];
        try testz.expectEqual(e.start_byte, 4);
        try testz.expectEqual(e.old_end_byte, 4);
        try testz.expectEqual(e.new_end_byte, 6);
        try testz.expectEqual(e.start_point.line, 0);
        try testz.expectEqual(e.start_point.col, 4);
        try testz.expectEqual(e.new_end_point.line, 0);
        try testz.expectEqual(e.new_end_point.col, 6);
    }

    // "aXbcYY\ndef\n": delete 3 bytes from offset 5 -- "Y\nd", straddling
    // the newline, so the old end is on the next line.
    try buf.delete(5, 3);
    try testz.expectEqual(buf.pending_edits.items.len, 2);
    {
        const e = buf.pending_edits.items[1];
        try testz.expectEqual(e.start_byte, 5);
        try testz.expectEqual(e.old_end_byte, 8);
        try testz.expectEqual(e.new_end_byte, 5);
        try testz.expectEqual(e.start_point.line, 0);
        try testz.expectEqual(e.old_end_point.line, 1);
        try testz.expectEqual(e.old_end_point.col, 1);
    }

    buf.clearEdits();
    try testz.expectEqual(buf.pending_edits.items.len, 0);
    // A reader that was up to date stays so; one that wasn't lost them.
    try testz.expectEqual(buf.editsSince(2).?.len, 0);
    try testz.expectTrue(buf.editsSince(0) == null);
}

pub fn bufferJournalOverflowDropsOlderEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "");
    defer buf.deinit();
    buf.track_edits = true;

    // Way past the 512 cap: the older entries are dropped, so a reader
    // from the start has to start over, while a recent mark still reads.
    var i: usize = 0;
    while (i < 600) : (i += 1) try buf.insert(buf.len(), "x");
    try testz.expectEqual(buf.edit_seq, 600);
    try testz.expectTrue(buf.editsSince(0) == null);
    try testz.expectEqual(buf.editsSince(590).?.len, 10);
    try testz.expectTrue(buf.editsSince(601) == null);
}

/// Each reader reads from its own mark; trimming drops only what all of
/// them have read.
pub fn bufferJournalReadersKeepTheirOwnMarksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "abc");
    defer buf.deinit();
    buf.track_edits = true;
    buf.author = 7;
    try buf.insert(0, "x");
    buf.author = 9;
    try buf.insert(0, "y");
    try buf.insert(0, "z");
    try testz.expectEqual(buf.editsSince(0).?.len, 3);
    try testz.expectEqual(buf.editsSince(0).?[0].author, 7);
    try testz.expectEqual(buf.editsSince(1).?[0].author, 9);
    buf.trimEdits(1);
    try testz.expectTrue(buf.editsSince(0) == null);
    try testz.expectEqual(buf.editsSince(1).?.len, 2);
    try testz.expectEqual(buf.editsSince(3).?.len, 0);
    buf.trimEdits(3);
    try testz.expectEqual(buf.pending_edits.items.len, 0);
}

/// A position before an edit stays, one after it shifts, one inside the
/// replaced span keeps as far in as the new text reaches.
pub fn editMapsPositionsTest(_: std.Io, _: std.mem.Allocator) !void {
    const map = zoe.buffer.Edit.mapIn;
    // Insert 3 at 5.
    try testz.expectEqual(map(4, 5, 5, 8), 4);
    try testz.expectEqual(map(5, 5, 5, 8), 5);
    try testz.expectEqual(map(9, 5, 5, 8), 12);
    // Delete [5, 9).
    try testz.expectEqual(map(7, 5, 9, 5), 5);
    try testz.expectEqual(map(9, 5, 9, 5), 5);
    try testz.expectEqual(map(12, 5, 9, 5), 8);
    // Replace [5, 9) with 2 bytes.
    try testz.expectEqual(map(6, 5, 9, 7), 6);
    try testz.expectEqual(map(8, 5, 9, 7), 7);
}

// ─── Incremental reparse equivalence ───────────────────────────────────

pub fn syntaxIncrementalReparseMatchesFullTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = "{\n  \"a\": 1,\n  \"b\": 2\n}\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var inc = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer inc.deinit();
    try inc.setLanguage("json", g);
    try reparseBuf(&inc, &buf);

    // Widen the `1` to `123`, an edit contained in one line.
    const at = std.mem.indexOfScalar(u8, src, '1').?;
    try buf.delete(at, 1);
    try buf.insert(at, "123");
    for (buf.pending_edits.items) |e| inc.applyEdit(e.toSyntax());

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    _ = try reparseIncrementalBuf(&inc, &buf, &changed);
    buf.clearEdits();
    try testz.expectTrue(changed.items.len >= 1);

    // A fresh full parse of the final text must give identical spans.
    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);

    var a: std.ArrayList(syntax.Span) = .empty;
    defer a.deinit(alloc);
    var b: std.ArrayList(syntax.Span) = .empty;
    defer b.deinit(alloc);

    var line: usize = 0;
    while (line < buf.lineCount()) : (line += 1) {
        const ls = buf.lineStart(line);
        const le = buf.lineEnd(line);
        try inc.lineSpans(ls, le, &a);
        try full.lineSpans(ls, le, &b);
        try testz.expectEqual(a.items.len, b.items.len);
        for (a.items, b.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
            try testz.expectEqual(x.color.g, y.color.g);
            try testz.expectEqual(x.color.b, y.color.b);
        }
    }
}

// ─── Staged (budgeted) parsing ─────────────────────────────────────────

/// A JSON array long enough that a full parse runs through many of
/// tree-sitter's progress checks, so a `.checks` budget can stop it.
fn bigJson(alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "[\n");
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        try out.appendSlice(alloc, if (i + 1 < 2000) "  {\"k\": 1},\n" else "  {\"k\": 1}\n");
    }
    try out.appendSlice(alloc, "]\n");
    return out.toOwnedSlice(alloc);
}

fn expectSameSpans(alloc: std.mem.Allocator, buf: *const Buffer, a: *syntax.Highlighter, b: *syntax.Highlighter) !void {
    var sa: std.ArrayList(syntax.Span) = .empty;
    defer sa.deinit(alloc);
    var sb: std.ArrayList(syntax.Span) = .empty;
    defer sb.deinit(alloc);

    var line: usize = 0;
    while (line < buf.lineCount()) : (line += 1) {
        try a.lineSpans(buf.lineStart(line), buf.lineEnd(line), &sa);
        try b.lineSpans(buf.lineStart(line), buf.lineEnd(line), &sb);
        try testz.expectEqual(sa.items.len, sb.items.len);
        for (sa.items, sb.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
        }
    }
}

pub fn syntaxStagedParseFinishesSmallFileInOneStepTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, "{\"a\": 12}\n");
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    // Far too few operations to reach a progress check: never staged.
    try testz.expectTrue(try beginParseBuf(&hl, &buf, 0, .{ .checks = 0 }) == .done);
    try testz.expectFalse(hl.parsing());
    try testz.expectTrue(hl.ready());
}

pub fn syntaxStagedParseShowsPrefixThenFullTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = try bigJson(alloc);
    defer alloc.free(src);
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);

    // Two checks is a few hundred operations: nowhere near the whole
    // array, but plenty for the three-line prefix.
    const prefix_end = buf.lineEnd(3);
    try testz.expectTrue(try beginParseBuf(&hl, &buf, prefix_end, .{ .checks = 2 }) == .pending);
    try testz.expectTrue(hl.parsing());
    try testz.expectTrue(hl.ready());

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    // Inside the prefix: coloured already.
    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    try testz.expectTrue(spans.items.len > 0);
    // Past it: plain until the full parse lands.
    try hl.lineSpans(buf.lineStart(1500), buf.lineEnd(1500), &spans);
    try testz.expectEqual(spans.items.len, 0);

    // Small slices resume where the last stopped rather than restarting,
    // so they get there.
    var slices: usize = 0;
    while (try hl.continueParse(.{ .checks = 2 }) == .pending) : (slices += 1) {
        try testz.expectTrue(slices < 10_000);
    }
    try testz.expectTrue(slices > 0);
    try testz.expectFalse(hl.parsing());

    // The finished tree is exactly a plain full parse's.
    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);
    try expectSameSpans(alloc, &buf, &hl, &full);
}

pub fn syntaxStagedParseCancelledByReparseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const g = reg.get("json") orelse return error.GrammarMissing;

    const src = try bigJson(alloc);
    defer alloc.free(src);
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    try hl.setLanguage("json", g);
    try testz.expectTrue(try beginParseBuf(&hl, &buf, buf.lineEnd(3), .{ .checks = 2 }) == .pending);

    // An edit lands mid-parse. The prefix tree is not a tree of the
    // pre-edit buffer, so the incremental path must not build on it: it
    // drops the parked parse and parses the new text whole.
    try buf.insert(buf.lineStart(1), "  {\"new\": 2},\n");
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    try testz.expectFalse(try reparseIncrementalBuf(&hl, &buf, &changed));
    buf.clearEdits();
    try testz.expectFalse(hl.parsing());

    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    try full.setLanguage("json", g);
    try reparseBuf(&full, &buf);
    try expectSameSpans(alloc, &buf, &hl, &full);

    // And a restarted staged parse starts from the top, not from where
    // the cancelled one stopped.
    try testz.expectTrue(try beginParseBuf(&hl, &buf, buf.lineEnd(3), .{ .checks = 2 }) == .pending);
    while (try hl.continueParse(.{ .checks = 1_000_000 }) == .pending) {}
    try expectSameSpans(alloc, &buf, &hl, &full);
}

// ─── Injection queries ────────────────────────────────────────────────

fn markdownStackInstalled(io: std.Io) bool {
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown/libtree-sitter-markdown.so", .{}) catch return false;
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown/injections.scm", .{}) catch return false;
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/markdown_inline/libtree-sitter-markdown_inline.so", .{}) catch return false;
    return true;
}

pub fn syntaxInjectionHighlightsFencedCodeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    const src = "# Title\n\n```json\n{ \"x\": 42 }\n```\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();

    // Line 3 (0-based) is the JSON object inside the fence; `42` sits at
    // line-relative bytes 7..9. markdown paints the whole fenced block
    // `@text.literal` (green); only the injected JSON grammar paints `42`
    // with the number colour.
    const ls = buf.lineStart(3);
    const le = buf.lineEnd(3);
    const number = syntax.Theme.initDefault().colorFor("number").?;

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);

    var on = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer on.deinit();
    on.configureInjections(&reg, true);
    try on.setLanguage("markdown", md);
    try reparseBuf(&on, &buf);
    try on.lineSpans(ls, le, &spans);
    const on_span = spanAt(spans.items, 7) orelse return error.NoSpanOverNumber;
    try testz.expectTrue(on_span.color.eql(number));

    var off = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer off.deinit();
    off.configureInjections(&reg, false);
    try off.setLanguage("markdown", md);
    try reparseBuf(&off, &buf);
    try off.lineSpans(ls, le, &spans);
    if (spanAt(spans.items, 7)) |s| {
        try testz.expectFalse(s.color.eql(number));
    }
}

pub fn syntaxInjectionSurvivesIncrementalEditTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    const src = "```json\n{ \"x\": 1 }\n```\n";
    var buf = try Buffer.initFromText(alloc, src);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    const before = spans.items.len;
    try testz.expectTrue(before >= 1);

    // Edit inside the fence, then reparse incrementally: the injection is
    // rebuilt and the JSON grammar still colours the line.
    const at = std.mem.indexOfScalar(u8, src, '1').?;
    try buf.insert(at, "23");
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);
    _ = try reparseIncrementalBuf(&hl, &buf, &changed);
    buf.clearEdits();

    try hl.lineSpans(buf.lineStart(1), buf.lineEnd(1), &spans);
    try testz.expectTrue(spans.items.len >= 1);
}

const injection_doc =
    \\# Title
    \\
    \\First paragraph with `code` and *emphasis*.
    \\Still the first paragraph.
    \\
    \\Second paragraph, **bold** here.
    \\
    \\```json
    \\{ "x": 1 }
    \\```
    \\
    \\Third paragraph.
    \\
;

/// Replays `buf`'s journal onto `hl`, reparses incrementally, and checks
/// every line against a fresh whole-buffer parse of the same text.
fn reparseAndCompare(
    alloc: std.mem.Allocator,
    reg: *syntax.Registry,
    g: *const syntax.LoadedGrammar,
    buf: *Buffer,
    hl: *syntax.Highlighter,
    changed: *std.ArrayList(syntax.ByteRange),
) !bool {
    for (buf.pending_edits.items) |e| hl.applyEdit(e.toSyntax());
    changed.clearRetainingCapacity();
    const localized = try reparseIncrementalBuf(hl, buf, changed);
    buf.clearEdits();

    var full = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer full.deinit();
    full.configureInjections(reg, true);
    try full.setLanguage("markdown", g);
    try reparseBuf(&full, buf);
    try expectSameSpans(alloc, buf, hl, &full);
    return localized;
}

pub fn syntaxIncrementalInjectionsMatchFullParseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);
    const injected = hl.injections.items.len;
    try testz.expectTrue(injected >= 4);

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);

    // Typing inside the second paragraph: localized, and every changed
    // range stays inside that paragraph -- the others' injections are
    // kept, not rebuilt.
    const p2 = std.mem.indexOf(u8, injection_doc, "Second").?;
    const p2_end = p2 + std.mem.indexOfScalar(u8, injection_doc[p2..], '\n').?;
    try buf.insert(p2 + 7, "abc ");
    try testz.expectTrue(try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed));
    for (changed.items) |r| {
        try testz.expectTrue(r.start >= p2 and r.end <= p2_end + 4 + 1);
    }
    try testz.expectEqual(hl.injections.items.len, injected);

    // Typing emphasis open at the end of the third paragraph.
    const text0 = try buf.text(alloc);
    defer alloc.free(text0);
    const p3 = std.mem.indexOf(u8, text0, "Third").?;
    try buf.insert(p3 + 5, " *open");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Splitting the first paragraph with a blank line.
    const text1 = try buf.text(alloc);
    defer alloc.free(text1);
    const still = std.mem.indexOf(u8, text1, "Still").?;
    try buf.insert(still, "\n");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Editing inside the fenced JSON.
    const text2 = try buf.text(alloc);
    defer alloc.free(text2);
    const one = std.mem.indexOf(u8, text2, "1 }").?;
    try buf.insert(one + 1, ", \"y\": [2, 3]");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Deleting the closing fence: the code block now runs to the end.
    const text3 = try buf.text(alloc);
    defer alloc.free(text3);
    const close = std.mem.lastIndexOf(u8, text3, "```\n").?;
    try buf.delete(close, 4);
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // A new fenced block at the top, several edits in one batch.
    try buf.insert(0, "```json\n[1]\n```\n\n");
    try buf.insert(0, "Lead paragraph.\n\n");
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);

    // Deleting a whole paragraph.
    const text4 = try buf.text(alloc);
    defer alloc.free(text4);
    const p2b = std.mem.indexOf(u8, text4, "Second").?;
    const p2b_end = p2b + std.mem.indexOfScalar(u8, text4[p2b..], '\n').? + 1;
    try buf.delete(p2b, p2b_end - p2b);
    _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);
}

pub fn syntaxIncrementalInjectionsRandomEditsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc ++ injection_doc);
    defer buf.deinit();
    buf.track_edits = true;

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    var changed: std.ArrayList(syntax.ByteRange) = .empty;
    defer changed.deinit(alloc);

    // A span cache kept the way zoe's `syncHighlight` keeps it: every
    // edit applied, the changed ranges' lines dropped, refilled lazily.
    // It must never hand back a line whose colours have moved.
    var cache: SpanCache = .{};
    defer cache.deinit(alloc);
    var spans: std.ArrayList(syntax.Span) = .empty;
    defer spans.deinit(alloc);
    var fresh: std.ArrayList(syntax.Span) = .empty;
    defer fresh.deinit(alloc);

    // Fixed seed: a failure reproduces. Snippets chosen to open and close
    // the constructs that move injected regions around.
    const snippets = [_][]const u8{ "\n", "\n\n", "```json\n", "```\n", "*", "`", "**", "abc ", "{ \"k\": [1, 2] }", "# ", "<b>", "- item\n" };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rand = prng.random();
    for (0..60) |_| {
        try cache.sync(alloc, hl.generation, buf.lineCount());
        for (0..buf.lineCount()) |l| {
            if (cache.get(l) != null) continue;
            try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &spans);
            try cache.put(alloc, l, spans.items);
        }

        // One to three edits per reparse, as a fast typist's frame has.
        const n = rand.intRangeAtMost(usize, 1, 3);
        for (0..n) |_| {
            const at = rand.uintAtMost(usize, buf.len());
            if (rand.boolean() and buf.len() > 0) {
                const del = @min(rand.intRangeAtMost(usize, 1, 6), buf.len() - @min(at, buf.len() - 1));
                try buf.delete(@min(at, buf.len() - 1), del);
            } else {
                try buf.insert(at, snippets[rand.uintLessThan(usize, snippets.len)]);
            }
        }
        for (buf.pending_edits.items) |e| {
            try cache.applyEdit(alloc, e.start_point.line, e.old_end_point.line, e.new_end_point.line);
        }
        _ = try reparseAndCompare(alloc, &reg, md, &buf, &hl, &changed);
        for (changed.items) |cr| {
            cache.invalidate(alloc, buf.lineAt(cr.start), buf.lineAt(if (cr.end > cr.start) cr.end - 1 else cr.start));
        }

        // Every line still cached must match what a query gives now.
        try cache.sync(alloc, hl.generation, buf.lineCount());
        for (0..buf.lineCount()) |l| {
            const cached = cache.get(l) orelse continue;
            try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &fresh);
            try testz.expectEqual(cached.len, fresh.items.len);
            for (cached, fresh.items) |x, y| {
                try testz.expectEqual(x.start, y.start);
                try testz.expectEqual(x.end, y.end);
                try testz.expectTrue(x.color.eql(y.color));
                try testz.expectEqual(x.color.g, y.color.g);
                try testz.expectEqual(x.color.b, y.color.b);
            }
        }
    }
}

pub fn syntaxLinesSpansMatchesPerLineTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (!grammarsInstalled(io) or !markdownStackInstalled(io)) return;

    var reg = syntax.Registry.init(alloc, io, &.{grammar_test_dir}, &syntax.default_langs);
    defer reg.deinit();
    const md = reg.get("markdown") orelse return error.GrammarMissing;

    var buf = try Buffer.initFromText(alloc, injection_doc);
    defer buf.deinit();

    var hl = try syntax.Highlighter.init(alloc, syntax.Theme.initDefault());
    defer hl.deinit();
    hl.configureInjections(&reg, true);
    try hl.setLanguage("markdown", md);
    try reparseBuf(&hl, &buf);

    // Every line in one run, injections included, must colour exactly as
    // each line queried on its own.
    var lines: std.ArrayList(syntax.LineRange) = .empty;
    defer lines.deinit(alloc);
    for (0..buf.lineCount()) |l| try lines.append(alloc, .{ .start = buf.lineStart(l), .end = buf.lineEnd(l) });
    var run: std.ArrayList(syntax.Span) = .empty;
    defer run.deinit(alloc);
    var bounds: std.ArrayList(usize) = .empty;
    defer bounds.deinit(alloc);
    try hl.linesSpans(lines.items, &run, &bounds);
    try testz.expectEqual(bounds.items.len, buf.lineCount() + 1);

    var one: std.ArrayList(syntax.Span) = .empty;
    defer one.deinit(alloc);
    var colored: usize = 0;
    for (0..buf.lineCount()) |l| {
        try hl.lineSpans(buf.lineStart(l), buf.lineEnd(l), &one);
        const got = run.items[bounds.items[l]..bounds.items[l + 1]];
        try testz.expectEqual(got.len, one.items.len);
        for (got, one.items) |x, y| {
            try testz.expectEqual(x.start, y.start);
            try testz.expectEqual(x.end, y.end);
            try testz.expectTrue(x.color.eql(y.color));
            try testz.expectEqual(x.color.g, y.color.g);
            try testz.expectEqual(x.color.b, y.color.b);
        }
        colored += got.len;
    }
    try testz.expectTrue(colored > 0);
}

pub fn bufferLineIndexFollowsRandomEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "one\ntwo\n\nthree\nfour");
    defer buf.deinit();

    // Fixed seed. Inserts and deletes at random offsets -- line starts,
    // line ends, the very end, across several newlines -- each checked
    // against the line starts a rescan of the text gives.
    const pieces = [_][]const u8{ "\n", "x", "ab\ncd", "\n\n", "line\n", "z\nz\nz" };
    var prng = std.Random.DefaultPrng.init(0x11e5);
    const rand = prng.random();
    var expected: std.ArrayList(usize) = .empty;
    defer expected.deinit(alloc);
    for (0..500) |_| {
        const at = rand.uintAtMost(usize, buf.len());
        if (rand.uintLessThan(u8, 3) == 0 and buf.len() > 0) {
            try buf.delete(@min(at, buf.len() - 1), rand.intRangeAtMost(usize, 1, 8));
        } else {
            try buf.insert(at, pieces[rand.uintLessThan(usize, pieces.len)]);
        }

        const text = try buf.text(alloc);
        defer alloc.free(text);
        expected.clearRetainingCapacity();
        try expected.append(alloc, 0);
        for (text, 0..) |c, i| {
            if (c == '\n') try expected.append(alloc, i + 1);
        }
        try testz.expectEqual(buf.line_starts.items.len, expected.items.len);
        for (buf.line_starts.items, expected.items) |got, want| try testz.expectEqual(got, want);
    }
}

pub fn bufferTextSourceReadsAcrossGapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf = try Buffer.initFromText(alloc, "hello world");
    defer buf.deinit();
    // An insert in the middle leaves the gap there: the text is now two
    // runs in the backing store.
    try buf.insert(5, " big");
    const src = buf.textSource();
    try testz.expectEqual(src.len(), "hello big world".len);
    try testz.expectTrue(src.chunk(0).len < src.len());

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(alloc);
    const all = (try src.slice(alloc, 0, src.len(), &scratch)).?;
    try testz.expectEqualStr(all, "hello big world");
    // A range inside one run is borrowed, not copied.
    const tail = (try src.slice(alloc, 10, 15, &scratch)).?;
    try testz.expectEqualStr(tail, "world");
    try testz.expectTrue(src.chunk(src.len()).len == 0);
    try testz.expectTrue((try src.slice(alloc, 3, 99, &scratch)) == null);
}

// ─── Selection repaint diff ────────────────────────────────────────────

/// A selection ending at a line's first byte selects the newline of the
/// line above (one cell), not the rest of that row; one starting there
/// covers nothing of the line above at all.
pub fn selectionLineCoverAtALineStartTest(_: std.Io, _: std.mem.Allocator) !void {
    const diff = zoe.selection_diff;
    // "abc\ndef\n": line 0 is bytes 0..3 plus its newline at 3; line 1
    // starts at 4.
    const down_to_start: diff.SelSpan = .{ .lo = 1, .hi = 4, .linewise = false };
    const c0 = diff.lineCover(down_to_start, 0, 3, true).?;
    try testz.expectEqual(c0.lo, 1);
    try testz.expectEqual(c0.hi, 3);
    try testz.expectTrue(c0.newline);
    try testz.expectTrue(!c0.to_edge);
    try testz.expectTrue(diff.lineCover(down_to_start, 4, 3, true) == null);

    const from_start: diff.SelSpan = .{ .lo = 4, .hi = 6, .linewise = false };
    try testz.expectTrue(diff.lineCover(from_start, 0, 3, true) == null);
    const c1 = diff.lineCover(from_start, 4, 3, true).?;
    try testz.expectEqual(c1.lo, 0);
    try testz.expectEqual(c1.hi, 2);
    try testz.expectTrue(!c1.newline);

    // Just the newline, and a linewise span running to the edge.
    const nl = diff.lineCover(.{ .lo = 3, .hi = 4, .linewise = false }, 0, 3, true).?;
    try testz.expectEqual(nl.lo, 3);
    try testz.expectEqual(nl.hi, 3);
    try testz.expectTrue(nl.newline);
    try testz.expectTrue(diff.lineCover(.{ .lo = 0, .hi = 4, .linewise = true }, 0, 3, true).?.to_edge);
    // The last line has no newline to select.
    try testz.expectTrue(!diff.lineCover(.{ .lo = 5, .hi = 7, .linewise = false }, 4, 3, false).?.newline);
}

pub fn selectionDiffCoversOnlyMovedEndsTest(_: std.Io, _: std.mem.Allocator) !void {
    const diff = zoe.selection_diff;
    var out: [2]diff.ByteRange = undefined;

    // Nothing selected before or after.
    try testz.expectEqual(diff.changedRanges(null, null, &out), 0);

    // Appearing and going away: the whole span.
    const s: diff.SelSpan = .{ .lo = 10, .hi = 40, .linewise = false };
    try testz.expectEqual(diff.changedRanges(null, s, &out), 1);
    try testz.expectEqual(out[0].start, 10);
    try testz.expectEqual(out[0].end, 40);
    try testz.expectEqual(diff.changedRanges(s, null, &out), 1);
    try testz.expectEqual(out[0].start, 10);

    // A drag step: only the end moved, so only the bytes between the two
    // ends -- not the 30 bytes that stayed selected.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 10, .hi = 43, .linewise = false }, &out), 1);
    try testz.expectEqual(out[0].start, 40);
    try testz.expectEqual(out[0].end, 43);
    // Shrinking back is the same range.
    try testz.expectEqual(diff.changedRanges(.{ .lo = 10, .hi = 43, .linewise = false }, s, &out), 1);
    try testz.expectEqual(out[0].start, 40);
    try testz.expectEqual(out[0].end, 43);

    // The cursor crossing the anchor moves both ends.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 5, .hi = 11, .linewise = false }, &out), 2);
    try testz.expectEqual(out[0].start, 5);
    try testz.expectEqual(out[0].end, 10);
    try testz.expectEqual(out[1].start, 11);
    try testz.expectEqual(out[1].end, 40);

    // Charwise to linewise: the union of both.
    try testz.expectEqual(diff.changedRanges(s, .{ .lo = 0, .hi = 45, .linewise = true }, &out), 1);
    try testz.expectEqual(out[0].start, 0);
    try testz.expectEqual(out[0].end, 45);

    // Unchanged.
    try testz.expectEqual(diff.changedRanges(s, s, &out), 0);
}

// ─── Span cache ────────────────────────────────────────────────────────

fn cacheSpan(start: usize) [1]syntax.Span {
    return .{.{ .start = start, .end = start + 1, .color = .{ .r = 1, .g = 2, .b = 3 } }};
}

pub fn spanCacheFollowsEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cache: SpanCache = .{};
    defer cache.deinit(alloc);
    try cache.sync(alloc, 1, 5);
    for (0..5) |l| try cache.put(alloc, l, &cacheSpan(l));

    // A one-line edit on line 2 drops just that line.
    try cache.applyEdit(alloc, 2, 2, 2);
    try testz.expectTrue(cache.get(2) == null);
    try testz.expectEqual(cache.get(3).?[0].start, 3);

    // Two new lines after line 1 (1..=1 becomes 1..=3): line 1 and the
    // two new ones are uncomputed, old line 3 is now line 5.
    try cache.applyEdit(alloc, 1, 1, 3);
    try testz.expectEqual(cache.lines.items.len, 7);
    try testz.expectEqual(cache.get(0).?[0].start, 0);
    try testz.expectTrue(cache.get(1) == null and cache.get(2) == null and cache.get(3) == null);
    try testz.expectEqual(cache.get(5).?[0].start, 3);
    try testz.expectEqual(cache.get(6).?[0].start, 4);

    // Joining lines 5..=6 into one: old line 4 (now 6) moves up.
    try cache.applyEdit(alloc, 4, 5, 4);
    try testz.expectEqual(cache.lines.items.len, 6);
    try testz.expectEqual(cache.get(5).?[0].start, 4);

    // Invalidation by range, clamped to the end.
    cache.invalidate(alloc, 5, 100);
    try testz.expectTrue(cache.get(5) == null);
    try testz.expectEqual(cache.get(0).?[0].start, 0);

    // A new generation empties it; so does a line-count mismatch.
    try cache.sync(alloc, 1, 6);
    try testz.expectEqual(cache.get(0).?[0].start, 0);
    try cache.sync(alloc, 2, 6);
    try testz.expectTrue(cache.get(0) == null);
    try cache.put(alloc, 0, &cacheSpan(0));
    try cache.sync(alloc, 2, 9);
    try testz.expectEqual(cache.lines.items.len, 9);
    try testz.expectTrue(cache.get(0) == null);
}

/// `RowCounts.fill`'s line measure for the tests below: line `l` wraps
/// into `rows[l]` screen rows.
const FakeRows = struct {
    rows: []const usize,
    asked: *usize,
    pub fn lineRows(self: FakeRows, line: usize) usize {
        self.asked.* += 1;
        return self.rows[line];
    }
};

pub fn rowCountsReachTheLastWrappedRowTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Ten lines, two of which wrap onto a second row: twelve screen rows.
    // Counted in lines the bar's extent was ten, so a five-row pane
    // stopped the wheel at line 5 with rows 10 and 11 still below it.
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    const rows = [_]usize{ 1, 2, 1, 1, 1, 1, 2, 1, 1, 1 };
    var asked: usize = 0;
    try counts.sync(alloc, .{ .cols = 40, .tab_width = 4 }, rows.len);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(counts.total(&.{}), 12);

    // The wheel's last stop is 12 - 5 = 7: line 6, whose two rows and
    // lines 7 to 9 are exactly the five the pane shows.
    const last = counts.placeOf(&.{}, 7);
    try testz.expectEqual(last.line, 6);
    try testz.expectEqual(last.sub, 0);
    // Part-way down a wrapped line, and back.
    const mid = counts.placeOf(&.{}, 2);
    try testz.expectEqual(mid.line, 1);
    try testz.expectEqual(mid.sub, 1);
    try testz.expectEqual(counts.rowsAbove(&.{}, 1) + mid.sub, 2);
    try testz.expectEqual(counts.rowsAbove(&.{}, 7), 9);
    // Past the end is the last line's last row.
    const past = counts.placeOf(&.{}, 99);
    try testz.expectEqual(past.line, 9);
    try testz.expectEqual(past.sub, 0);
}

pub fn rowCountsSkipClosedFoldsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    const rows = [_]usize{ 1, 2, 3, 1, 2, 1 };
    var asked: usize = 0;
    try counts.sync(alloc, .{ .cols = 40, .tab_width = 4 }, rows.len);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    // Lines 2..=3 folded under line 1: their four rows are gone.
    const hidden = [_]zoe.fold.Range{.{ .first = 2, .last = 3 }};
    try testz.expectEqual(counts.total(&hidden), 6);
    try testz.expectEqual(counts.rowsAbove(&hidden, 4), 3);
    // Row 3 is line 4, the first below the fold, not a hidden one.
    const below = counts.placeOf(&hidden, 3);
    try testz.expectEqual(below.line, 4);
    try testz.expectEqual(below.sub, 0);

    // Unwrapped, a fold just takes its lines out of the count.
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 6), 2);
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 3), 1);
    try testz.expectEqual(rowcount.hiddenBefore(&hidden, 2), 0);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 1, 6), 1);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 2, 6), 4);
    try testz.expectEqual(rowcount.unwrappedLineOf(&hidden, 9, 6), 5);
}

pub fn rowCountsFollowEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var counts: rowcount.RowCounts = .{};
    defer counts.deinit(alloc);
    var rows = [_]usize{ 1, 2, 3, 4, 5, 6, 7 };
    var asked: usize = 0;
    const key: rowcount.RowCounts.Key = .{ .cols = 40, .tab_width = 4 };
    try counts.sync(alloc, key, 5);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 5);

    // Two lines inserted after line 1: only line 1 and the new two are
    // measured again, and old line 2 (three rows) is now line 4.
    try counts.applyEdit(alloc, 1, 1, 3);
    try counts.sync(alloc, key, 7);
    rows = .{ 1, 9, 9, 9, 3, 4, 5 };
    asked = 0;
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 3);
    try testz.expectEqual(counts.counts.items[4], 3);
    try testz.expectEqual(counts.total(&.{}), 1 + 27 + 3 + 4 + 5);

    // A narrower pane rewraps everything.
    asked = 0;
    try counts.sync(alloc, .{ .cols = 20, .tab_width = 4 }, 7);
    counts.fill(FakeRows{ .rows = &rows, .asked = &asked });
    try testz.expectEqual(asked, 7);
}
