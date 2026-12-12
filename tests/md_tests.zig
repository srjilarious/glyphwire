// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");

// gwmd is an executable, but its parser (the vendored zmd fork), layout
// and link handling are gathered into the `md_support` module (see
// build.zig) so they can be exercised here without a window.
const md = @import("md_support");
const themepicker = @import("applib").themepicker;
const Doc = md.Document;
const Run = md.zmd.Inline.Run;
const layout = md.layout;
const nav = md.nav;

fn parse(alloc: std.mem.Allocator, src: []const u8) !Doc {
    return Doc.parse(alloc, src);
}

fn paragraphRuns(doc: *const Doc, i: usize) []const Run {
    return doc.blocks[i].paragraph.runs;
}

// ─── Inline parsing ─────────────────────────────────────────────────────

pub fn inlineStylesSplitIntoRunsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "a **b** _c_ `d` ~~e~~\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(runs.len, 8);
    try testz.expectEqualStr("b", runs[1].text);
    try testz.expectTrue(runs[1].style.bold);
    try testz.expectEqualStr("c", runs[3].text);
    try testz.expectTrue(runs[3].style.italic);
    try testz.expectEqualStr("d", runs[5].text);
    try testz.expectTrue(runs[5].style.code);
    try testz.expectEqualStr("e", runs[7].text);
    try testz.expectTrue(runs[7].style.strike);
}

/// `_` inside a word is literal, and a `*` with spaces both sides can't
/// open or close -- the two cases zmd's own inline pass gets wrong.
pub fn intrawordUnderscoreAndSpacedStarStayLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "snake_case_name and a * b * c\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(runs.len, 1);
    try testz.expectEqualStr("snake_case_name and a * b * c", runs[0].text);
}

pub fn nestedEmphasisPairsOuterDelimitersTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "*a **b** c*\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(runs.len, 3);
    try testz.expectTrue(runs[0].style.italic and !runs[0].style.bold);
    try testz.expectTrue(runs[1].style.italic and runs[1].style.bold);
    try testz.expectEqualStr("b", runs[1].text);
    try testz.expectTrue(runs[2].style.italic and !runs[2].style.bold);
}

/// A link inside bold keeps the bold, and every run of one link shares
/// one link index.
pub fn linkInsideBoldKeepsStyleAndIndexTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "**x [a *b*](t.md) y**\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(doc.links.len, 1);
    try testz.expectEqualStr("t.md", doc.links[0].href);
    var linked: usize = 0;
    for (runs) |r| {
        try testz.expectTrue(r.style.bold);
        if (r.link) |li| {
            try testz.expectEqual(li, 0);
            linked += 1;
        }
    }
    try testz.expectEqual(linked, 2);
}

/// `[![alt](a.png)](url)`: the image survives as an image, and carries
/// the surrounding link.
pub fn imageInsideLinkIsALinkedImageTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "[![alt text](a.png)](http://y.com)\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(runs.len, 1);
    try testz.expectEqual(runs[0].kind, .image);
    try testz.expectEqualStr("a.png", runs[0].src);
    try testz.expectEqualStr("alt text", runs[0].text);
    try testz.expectEqual(runs[0].link.?, 0);
    try testz.expectEqualStr("http://y.com", doc.links[0].href);
}

pub fn autolinksAndBareUrlsBecomeLinksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "see <http://a.com> and https://b.com/x_(y). and <me@c.org>\n");
    defer doc.deinit();
    try testz.expectEqual(doc.links.len, 3);
    try testz.expectEqualStr("http://a.com", doc.links[0].href);
    // The sentence's full stop isn't part of the URL; balanced parens are.
    try testz.expectEqualStr("https://b.com/x_(y)", doc.links[1].href);
    try testz.expectEqualStr("mailto:me@c.org", doc.links[2].href);
}

pub fn referenceLinksResolveFromLaterDefinitionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "[one][Ref] and [ref][] and [ref]\n\n[ref]: http://r.example \"Title\"\n");
    defer doc.deinit();
    // The definition itself renders nothing.
    try testz.expectEqual(doc.blocks.len, 1);
    try testz.expectEqual(doc.links.len, 3);
    for (doc.links) |l| try testz.expectEqualStr("http://r.example", l.href);
    try testz.expectEqualStr("Title", doc.links[0].title);
}

pub fn escapesAndCodeSpanBackticksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "\\*not em\\* and `` a`b ``\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqualStr("*not em* and ", runs[0].text);
    try testz.expectEqualStr("a`b", runs[1].text);
    try testz.expectTrue(runs[1].style.code);
}

pub fn twoTrailingSpacesMakeAHardBreakTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "one  \ntwo\nthree\n");
    defer doc.deinit();
    const runs = paragraphRuns(&doc, 0);
    try testz.expectEqual(runs.len, 3);
    try testz.expectEqualStr("one", runs[0].text);
    try testz.expectEqual(runs[1].kind, .line_break);
    // A plain newline is a soft break: a space.
    try testz.expectEqualStr("two three", runs[2].text);
}

// ─── Block parsing ──────────────────────────────────────────────────────

pub fn headingsAtxAndSetextWithUniqueSlugsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "# Hello, World! #\n\nSub\n---\n\n## Hello, World!\n");
    defer doc.deinit();
    try testz.expectEqual(doc.blocks.len, 3);
    const h1 = doc.blocks[0].heading;
    try testz.expectEqual(h1.level, 1);
    try testz.expectEqualStr("hello-world", h1.slug);
    try testz.expectEqual(doc.blocks[1].heading.level, 2);
    try testz.expectEqualStr("sub", doc.blocks[1].heading.slug);
    try testz.expectEqualStr("hello-world-1", doc.blocks[2].heading.slug);
}

pub fn nestedListsTasksAndOrderedStartTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "- a\n  - a1\n  - a2\n- [x] done\n\n3. three\n4. four\n");
    defer doc.deinit();
    try testz.expectEqual(doc.blocks.len, 2);
    const bullets = doc.blocks[0].list;
    try testz.expectFalse(bullets.ordered);
    try testz.expectEqual(bullets.items.len, 2);
    // Item "a": its paragraph, then the nested list.
    try testz.expectEqual(bullets.items[0].blocks.len, 2);
    try testz.expectEqual(bullets.items[0].blocks[1].list.items.len, 2);
    try testz.expectEqual(bullets.items[1].task.?, true);

    const ordered = doc.blocks[1].list;
    try testz.expectTrue(ordered.ordered);
    try testz.expectEqual(ordered.start, 3);
    // "4. four" is a sibling item, not a lazy continuation of "three".
    try testz.expectEqual(ordered.items.len, 2);
    try testz.expectTrue(ordered.tight);
}

pub fn blockQuoteWithLazyContinuationTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "> quoted\nlazy\n> - item\n\nafter\n");
    defer doc.deinit();
    try testz.expectEqual(doc.blocks.len, 2);
    const q = doc.blocks[0].quote;
    try testz.expectEqual(q.len, 2);
    try testz.expectEqualStr("quoted lazy", q[0].paragraph.runs[0].text);
    try testz.expectEqual(q[1].list.items.len, 1);
}

pub fn fencedCodeKeepsContentAndLanguageTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "```zig title\n  const x = *y;\n# not a heading\n```\n\n    indented\n");
    defer doc.deinit();
    try testz.expectEqual(doc.blocks.len, 2);
    try testz.expectEqualStr("zig", doc.blocks[0].code.lang);
    try testz.expectEqualStr("  const x = *y;\n# not a heading", doc.blocks[0].code.text);
    try testz.expectEqualStr("indented", doc.blocks[1].code.text);
}

pub fn tableCellsAlignmentAndEscapedPipesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "| A | B | C |\n|:--|--:|:-:|\n| `x\\|y` | 2 |\n");
    defer doc.deinit();
    const t = doc.blocks[0].table;
    try testz.expectEqual(t.header.len, 3);
    try testz.expectEqual(t.aligns[0], .left);
    try testz.expectEqual(t.aligns[1], .right);
    try testz.expectEqual(t.aligns[2], .center);
    try testz.expectEqual(t.rows.len, 1);
    // Short rows are padded out to the header's width.
    try testz.expectEqual(t.rows[0].len, 3);
    try testz.expectEqualStr("x|y", t.rows[0][0].runs[0].text);
    try testz.expectEqual(t.rows[0][2].runs.len, 0);
}

pub fn rulesFrontMatterAndCommentsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "---\ntitle: x\n---\ntext\n\n* * *\n\n<!-- hidden\nstill hidden -->\nend\n");
    defer doc.deinit();
    try testz.expectEqual(doc.blocks.len, 3);
    try testz.expectEqualStr("text", doc.blocks[0].paragraph.runs[0].text);
    try testz.expectTrue(doc.blocks[1] == .rule);
    try testz.expectEqualStr("end", doc.blocks[2].paragraph.runs[0].text);
}

// ─── Layout ─────────────────────────────────────────────────────────────

fn dumpOf(alloc: std.mem.Allocator, src: []const u8, width: usize) ![]u8 {
    var doc = try parse(alloc, src);
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = width });
    defer lay.deinit();
    return lay.renderText(alloc);
}

pub fn paragraphWrapsAtWordBoundariesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Width 22 leaves a 20-column text column with a 1-column margin.
    const out = try dumpOf(alloc, "one two three four five six\n", 22);
    defer alloc.free(out);
    try testz.expectEqualStr("\n one two three four\n five six\n\n", out);
}

/// "**bold**," is one word across two runs: it wraps as a unit.
pub fn wordSpanningRunsWrapsAsOneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const out = try dumpOf(alloc, "aaaa bbbbbbbbb **cc**, d\n", 18);
    defer alloc.free(out);
    try testz.expectEqualStr("\n aaaa bbbbbbbbb\n cc, d\n\n", out);
}

/// h1 is drawn 3x: three cells per character, three rows tall, then a
/// rule; h2 is 2x.
pub fn headingScaleSetsPitchAndRowsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "# Hi\n\n## Yo\n\n#### Four\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 22 });
    defer lay.deinit();

    const h1 = lay.ops[0].text;
    try testz.expectEqual(h1.row, 1);
    try testz.expectEqual(h1.spans[0].scale, .x3);
    try testz.expectEqual(h1.spans[0].tone, .h1);
    // Rule under h1 on row 1 + 3.
    try testz.expectEqual(lay.ops[1].text.row, 4);
    // Blank row, then h2 at 2x.
    try testz.expectEqual(lay.ops[2].text.row, 6);
    try testz.expectEqual(lay.ops[2].text.spans[0].scale, .x2);
    try testz.expectEqual(lay.ops[3].text.row, 8);
    // h4 is normal size.
    try testz.expectEqual(lay.ops[4].text.spans[0].scale, .x1);
    try testz.expectEqual(lay.anchorRow("hi").?, 1);
    try testz.expectEqual(lay.anchorRow("four").?, 10);
}

/// A 3x heading wraps at a third of the width.
pub fn scaledHeadingWrapsByPitchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "# abc def\n");
    defer doc.deinit();
    // 20-column text column: "abc" is 9 cells, "abc def" 21 -- too wide.
    var lay = try layout.layout(alloc, &doc, .{ .width = 22 });
    defer lay.deinit();
    try testz.expectEqualStr("abc", lay.ops[0].text.spans[0].text);
    try testz.expectEqualStr("def", lay.ops[1].text.spans[0].text);
    try testz.expectEqual(lay.ops[1].text.row, 4);
}

pub fn listMarkersIndentNestedItemsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const out = try dumpOf(alloc, "- a\n  - b\n\n9. x\n10. y\n", 40);
    defer alloc.free(out);
    // Ordered numbers right-align so the text column lines up.
    try testz.expectEqualStr("\n • a\n   ◦ b\n\n  9. x\n 10. y\n\n", out);
}

pub fn tableColumnsShrinkToFitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "| Name | Description |\n|---|---|\n| a | a much longer description here |\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 32 });
    defer lay.deinit();
    const t = lay.ops[0].table;
    // 30 columns of text less 3 border/separator cells.
    try testz.expectEqual(t.columns[0].width + t.columns[1].width, 27);
    try testz.expectEqual(t.columns[0].width, 4);
    // Only the shrunk column wraps.
    try testz.expectEqual(t.columns[0].overflow, .ellipsis);
    try testz.expectEqual(t.columns[1].overflow, .wrap);
    // Header, separator, one row wrapped onto two lines, two borders.
    try testz.expectEqual(lay.rows, 1 + 6 + 1);
}

/// A table cell keeps its inline runs as spans, each with its own style
/// and link, joining to the cell's text -- so a partly struck cell
/// strikes only its `~~...~~` part.
pub fn tableCellKeepsEachRunsStyleAndLinkTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "| A |\n|---|\n| ~~old~~ `x` [l](u) |\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 40 });
    defer lay.deinit();
    const cell = lay.ops[0].table.rows[0][0];
    try testz.expectEqualStr("old x l", cell.text);
    try testz.expectEqualStr("old", cell.spans[0].text);
    try testz.expectTrue(cell.spans[0].style.strike);
    try testz.expectFalse(cell.spans[1].style.strike);
    var code = false;
    var link = false;
    for (cell.spans) |s| {
        if (s.style.code) code = true;
        if (s.link != null) link = true;
    }
    try testz.expectTrue(code);
    try testz.expectTrue(link);
}

fn expectFit(alloc: std.mem.Allocator, want: []const usize, min: []const usize, dashes: []const usize, avail: usize, expected: []const usize) !void {
    var out: [8]usize = undefined;
    try layout.fitColumnWidths(alloc, want, min, dashes, avail, out[0..want.len]);
    for (expected, out[0..want.len]) |e, o| try testz.expectEqual(o, e);
}

/// `fitColumnWidths`: everything at its natural width when it fits;
/// otherwise every column gets its longest word and the rest of the room
/// goes to whichever wants it most, so a column that never wraps keeps
/// its width and the prose column takes the slack.
pub fn fitColumnWidthsSharesRoomByWhatEachWantsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const eq = &[_]usize{ 3, 3, 3, 3 };
    // Fits: natural widths.
    try expectFit(alloc, &.{ 8, 25, 7, 70 }, &.{ 8, 10, 7, 12 }, eq, 200, &.{ 8, 25, 7, 70 });
    // 55 cells: mins take 37, the 18 spare split 15:58 between the two
    // columns that want more. Flag and Default keep their width.
    try expectFit(alloc, &.{ 8, 25, 7, 70 }, &.{ 8, 10, 7, 12 }, eq, 55, &.{ 8, 13, 7, 27 });
    // Not even the words fit: from the mins, shrink the widest.
    try expectFit(alloc, &.{ 8, 25, 7, 70 }, &.{ 8, 10, 7, 12 }, eq, 30, &.{ 7, 8, 7, 8 });
}

/// Separator dash counts that differ are an author's width hint: the
/// room left after every column's longest word is shared in those
/// proportions, no column wider than it wants, what a capped column
/// can't use going to the others. Equal counts (the usual `|---|---|`)
/// are no hint at all.
pub fn fitColumnWidthsFollowsDashHintTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // 40 cells, dashes 1:1:6. After the 15 of mins, 25 spare: 3, 3, 19.
    try expectFit(alloc, &.{ 30, 30, 60 }, &.{ 5, 5, 5 }, &.{ 1, 1, 6 }, 40, &.{ 8, 8, 24 });
    // Same table without a hint: the room follows `want - min` instead.
    try expectFit(alloc, &.{ 30, 30, 60 }, &.{ 5, 5, 5 }, &.{ 3, 3, 3 }, 40, &.{ 10, 10, 20 });
    // The hinted column wants only 12, so what it can't take goes back
    // to the others by their dashes.
    try expectFit(alloc, &.{ 30, 30, 12 }, &.{ 5, 5, 5 }, &.{ 1, 1, 6 }, 40, &.{ 14, 14, 12 });
}

pub fn tableSeparatorDashesAreParsedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "| a | b | c |\n|--|:------:|---:|\n| 1 | 2 | 3 |\n");
    defer doc.deinit();
    const t = doc.blocks[0].table;
    try testz.expectEqual(t.dashes[0], 2);
    try testz.expectEqual(t.dashes[1], 6);
    try testz.expectEqual(t.dashes[2], 3);
}

/// A shrunk column's cells wrap instead of being cut off, a row grows to
/// its tallest cell, and whatever follows the table (and a link in a row
/// under a wrapped one) moves down to match.
pub fn tableShrunkColumnWrapsCellsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src = "| K | Description |\n|---|---|\n| a | one two three four |\n| [b](x) | ok |\n\nafter\n";
    const out = try dumpOf(alloc, src, 20);
    defer alloc.free(out);
    try testz.expectEqualStr(
        \\
        \\ +---+------------+
        \\ |K  |Description |
        \\ +---+------------+
        \\ |a  |one two     |
        \\ |   |three four  |
        \\ |b  |ok          |
        \\ +---+------------+
        \\
        \\ after
        \\
        \\
    , out);

    var doc = try parse(alloc, src);
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 20 });
    defer lay.deinit();
    // Top border at row 1, header, separator, a two-line row, then b's.
    try testz.expectEqual(lay.link_pos[0].?.row, 1 + 3 + 2);
}

pub fn linkPositionsAndTabOrderFollowReadingOrderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "[a](x) and [b](y)\n\n| L |\n|---|\n| [c](z) |\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 40 });
    defer lay.deinit();
    try testz.expectEqual(lay.link_pos[0].?.row, 1);
    try testz.expectEqual(lay.link_pos[1].?.col, lay.link_pos[0].?.col + 6);
    // The table cell's link: top border, header, separator, then the row.
    try testz.expectEqual(lay.link_pos[2].?.row, 3 + 3);
    const order = try lay.tabOrder(alloc);
    defer alloc.free(order);
    try testz.expectEqual(order.len, 3);
    try testz.expectEqual(order[2], 2);
}

const FakeImages = struct {
    fn sizeOf(_: *const anyopaque, src: []const u8) ?layout.ImageSize {
        if (std.mem.eql(u8, src, "wide.png")) return .{ .w = 800, .h = 160 };
        return null;
    }
};

/// A local image shrinks to the text column's width; one that can't be
/// shown becomes a placeholder, and a remote one links to itself.
pub fn imagesScaleToColumnOrFallBackToPlaceholderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "![w](wide.png)\n\n![r](https://x.example/p.png)\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{
        .width = 52,
        .cell_w = 8,
        .cell_h = 16,
        .images = .{ .ctx = &doc, .sizeOf = FakeImages.sizeOf },
    });
    defer lay.deinit();
    const im = lay.ops[0].image;
    // 50 columns * 8px = 400px wide: half size, so 80px tall = 5 rows.
    try testz.expectEqual(im.cols, 50);
    try testz.expectEqual(im.rows, 5);
    try testz.expectTrue(im.scale == 0.5);

    const placeholder = lay.ops[1].text;
    try testz.expectEqualStr("[image: r]", placeholder.spans[0].text);
    const li = placeholder.spans[0].link.?;
    try testz.expectEqualStr("https://x.example/p.png", lay.links[li].href);
}

pub fn collectImagesDedupesInReadingOrderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "![a](1.png)\n\n- ![b](2.png)\n\n> ![c](1.png)\n");
    defer doc.deinit();
    const srcs = try layout.collectImages(alloc, &doc);
    defer alloc.free(srcs);
    try testz.expectEqual(srcs.len, 2);
    try testz.expectEqualStr("1.png", srcs[0]);
    try testz.expectEqualStr("2.png", srcs[1]);
}

// ─── Link targets ───────────────────────────────────────────────────────

pub fn classifySortsAnchorsUrlsAndPathsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectEqualStr("setup", (try nav.classify(alloc, "#setup")).anchor);
    try testz.expectEqualStr("https://x.com/a#b", (try nav.classify(alloc, "https://x.com/a#b")).external);
    try testz.expectEqualStr("mailto:a@b.c", (try nav.classify(alloc, "mailto:a@b.c")).external);

    const local = (try nav.classify(alloc, "docs/My%20Notes.md#part-two")).local;
    defer alloc.free(local.path);
    try testz.expectEqualStr("docs/My Notes.md", local.path);
    try testz.expectEqualStr("part-two", local.fragment);

    // A path with only a fragment is an in-page anchor.
    try testz.expectEqualStr("x", (try nav.classify(alloc, "#x")).anchor);
}

pub fn markdownPathsAreRecognizedByExtensionTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(nav.isMarkdownPath("a/b.md"));
    try testz.expectTrue(nav.isMarkdownPath("README.MARKDOWN"));
    try testz.expectFalse(nav.isMarkdownPath("pic.png"));
    try testz.expectFalse(nav.isMarkdownPath("paper.pdf"));
}

pub fn resolveIsRelativeToThePagesDirectoryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const r = try nav.resolve(alloc, "/home/u/docs", "../other/x.md");
    defer alloc.free(r);
    try testz.expectEqualStr("/home/u/other/x.md", r);
    const abs = try nav.resolve(alloc, "/home/u/docs", "/etc/x.md");
    defer alloc.free(abs);
    try testz.expectEqualStr("/etc/x.md", abs);
}

pub fn mdKeymapDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try md.actions.Keymap.initDefaults(alloc, &md.actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.left, .{ .alt = true }).?, md.actions.Action.historyBack);
    try testz.expectEqual(km.lookup(.g, .{ .shift = true }).?, md.actions.Action.bottom);
    try testz.expectEqual(km.lookup(.tab, .{ .shift = true }).?, md.actions.Action.prevLink);
    try testz.expectEqual(km.lookup(.t, .{}).?, md.actions.Action.selectTheme);
}

// ─── Copying ────────────────────────────────────────────────────────────

fn textOps(alloc: std.mem.Allocator, lay: *const layout.Layout) ![]layout.TextOp {
    var out: std.ArrayList(layout.TextOp) = .empty;
    errdefer out.deinit(alloc);
    for (lay.ops) |op| switch (op) {
        .text => |t| try out.append(alloc, t),
        else => {},
    };
    return out.toOwnedSlice(alloc);
}

/// A line word wrap broke joins the next with a space, a split word
/// joins directly, and a paragraph's last line ends with a newline -- so
/// a selection copies a paragraph back as one line.
pub fn wrappedLinesSayHowTheyJoinTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "one two three four five six\n\naaaaaaaaaaaaaaa\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 22 });
    defer lay.deinit();
    const ops = try textOps(alloc, &lay);
    defer alloc.free(ops);
    try testz.expectEqual(ops.len, 3);
    try testz.expectEqual(ops[0].join, .space);
    try testz.expectEqual(ops[1].join, .newline);
    try testz.expectEqual(ops[2].join, .newline);
    // 10 columns can't hold the 15-letter word, so it splits.
    var narrow = try layout.layout(alloc, &doc, .{ .width = 12 });
    defer narrow.deinit();
    const nops = try textOps(alloc, &narrow);
    defer alloc.free(nops);
    try testz.expectEqual(nops[nops.len - 2].join, .direct);
    try testz.expectEqual(nops[nops.len - 1].join, .newline);
}

/// A code line too long for the block is split with a `.direct` join,
/// and the furniture -- the language tag, rules, a quote's bar -- is
/// written unselectable so a copy skips it.
pub fn codeSplitsJoinAndChromeIsUnselectableTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var doc = try parse(alloc, "```zig\nabcdefghijklmnopqrstuvwxyz\n```\n\n---\n\n> quoted\n");
    defer doc.deinit();
    var lay = try layout.layout(alloc, &doc, .{ .width = 22 });
    defer lay.deinit();
    const ops = try textOps(alloc, &lay);
    defer alloc.free(ops);
    var code_direct: usize = 0;
    var chrome: usize = 0;
    for (ops) |t| {
        if (t.spans[0].tone == .code and t.join == .direct) code_direct += 1;
        if (!t.selectable) {
            chrome += 1;
            const tone = t.spans[0].tone;
            try testz.expectTrue(tone == .muted or tone == .rule or tone == .quote);
        }
    }
    try testz.expectEqual(code_direct, 1);
    // The tag, the rule, the quote's one bar.
    try testz.expectEqual(chrome, 3);
}

// ─── Following the file on disk ─────────────────────────────────────────

/// A changed file reloads, a deleted one is reported once, and one that
/// comes back after that reloads again.
pub fn fileWatchDecidesReloadAndGoneTest(_: std.Io, _: std.mem.Allocator) !void {
    const fw = md.filewatch;
    const a: fw.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const b: fw.Stamp = .{ .size = 10, .mtime_ns = 200 };
    const c: fw.Stamp = .{ .size = 12, .mtime_ns = 100 };

    try testz.expectEqual(fw.decide(a, a), .none);
    try testz.expectEqual(fw.decide(a, b), .reload);
    try testz.expectEqual(fw.decide(a, c), .reload);
    try testz.expectEqual(fw.decide(a, null), .gone);
    // Already reported gone: no repeat while it stays gone...
    try testz.expectEqual(fw.decide(null, null), .none);
    // ...and back is read again, whatever its stamp.
    try testz.expectEqual(fw.decide(null, a), .reload);
}

// ─── Search ─────────────────────────────────────────────────────────────

const search = md.search;

fn hitRanges(r: *const search.Results, i: usize) []const search.Range {
    return r.rangesOf(r.hits.items[i]);
}

/// Literal: every occurrence is its own hit, in line order, and an empty
/// query finds nothing.
pub fn searchLiteralFindsEveryOccurrenceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r: search.Results = .{};
    defer r.deinit(alloc);
    const lines = [_][]const u8{ "the cat sat", "no", "cat and cat" };
    try r.run(alloc, &lines, "cat", .{});
    try testz.expectEqual(r.hits.items.len, 3);
    try testz.expectEqual(r.hits.items[0].line, 0);
    try testz.expectEqual(hitRanges(&r, 0)[0].start, 4);
    try testz.expectEqual(r.hits.items[1].line, 2);
    try testz.expectEqual(hitRanges(&r, 2)[0].start, 8);

    try r.run(alloc, &lines, "", .{});
    try testz.expectEqual(r.hits.items.len, 0);
}

/// Smart case: insensitive for an all-lowercase query, sensitive once it
/// has a capital. The explicit modes ignore the query.
pub fn searchSmartCaseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r: search.Results = .{};
    defer r.deinit(alloc);
    const lines = [_][]const u8{"Zig zig ZIG"};
    try r.run(alloc, &lines, "zig", .{ .case = .smart });
    try testz.expectEqual(r.hits.items.len, 3);
    try r.run(alloc, &lines, "Zig", .{ .case = .smart });
    try testz.expectEqual(r.hits.items.len, 1);
    try r.run(alloc, &lines, "zig", .{ .case = .sensitive });
    try testz.expectEqual(r.hits.items.len, 1);
    try r.run(alloc, &lines, "Zig", .{ .case = .insensitive });
    try testz.expectEqual(r.hits.items.len, 3);

    try testz.expectEqual(search.CaseMode.smart.next(), .sensitive);
    try testz.expectEqual(search.CaseMode.insensitive.next(), .smart);
}

/// Fuzzy: one hit per line, the tightest span of the line highlighted
/// character by character, adjacent characters merged into one range.
pub fn searchFuzzyTightestSpanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r: search.Results = .{};
    defer r.deinit(alloc);
    // `fb` taken greedily from the first `f` spans most of the line;
    // from the second it is just "fb".
    const lines = [_][]const u8{ "foo bar fb", "nothing", "f-o-o" };
    try r.run(alloc, &lines, "fb", .{ .fuzzy = true });
    try testz.expectEqual(r.hits.items.len, 1);
    const rs = hitRanges(&r, 0);
    try testz.expectEqual(rs.len, 1);
    try testz.expectEqual(rs[0].start, 8);
    try testz.expectEqual(rs[0].end, 10);

    try r.run(alloc, &lines, "foo", .{ .fuzzy = true });
    try testz.expectEqual(r.hits.items.len, 2);
    try testz.expectEqual(hitRanges(&r, 0).len, 1);
    // "f-o-o": three one-character ranges.
    try testz.expectEqual(r.hits.items[1].line, 2);
    try testz.expectEqual(hitRanges(&r, 1).len, 3);
}

/// A multi-byte query character matches only that whole character, never
/// bytes borrowed from two others.
pub fn searchFuzzyWholeUtf8CharactersTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r: search.Results = .{};
    defer r.deinit(alloc);
    // "é" is C3 A9. "Ã©" (C3 83 C2 A9) holds both bytes, in two
    // characters.
    const lines = [_][]const u8{ "\u{c3}\u{a9}x", "caf\u{e9}" };
    try r.run(alloc, &lines, "\u{e9}", .{ .fuzzy = true });
    try testz.expectEqual(r.hits.items.len, 1);
    try testz.expectEqual(r.hits.items[0].line, 1);
    const rs = hitRanges(&r, 0);
    try testz.expectEqual(rs[0].start, 3);
    try testz.expectEqual(rs[0].end, 5);
}

/// Spans cut at the hits: lit pieces line up with the ranges across a
/// span boundary, and the current hit's pieces are marked.
pub fn searchSplitSpansTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(search.Piece) = .empty;
    defer out.deinit(alloc);
    const spans = [_][]const u8{ "hello ", "world" };
    // "o w" (4..7) crosses the span boundary; "d" (10..11) is current.
    const ranges = [_]search.Range{ .{ .start = 4, .end = 7 }, .{ .start = 10, .end = 11 } };
    try search.splitSpans(alloc, &spans, &ranges, 1, 2, &out);
    const p = out.items;
    try testz.expectEqual(p.len, 5);
    try testz.expectEqualStr(spans[p[0].span][p[0].start..p[0].end], "hell");
    try testz.expectFalse(p[0].lit);
    try testz.expectEqualStr(spans[p[1].span][p[1].start..p[1].end], "o ");
    try testz.expectTrue(p[1].lit);
    try testz.expectFalse(p[1].current);
    try testz.expectEqualStr(spans[p[2].span][p[2].start..p[2].end], "w");
    try testz.expectTrue(p[2].lit);
    try testz.expectEqualStr(spans[p[3].span][p[3].start..p[3].end], "orl");
    try testz.expectFalse(p[3].lit);
    try testz.expectTrue(p[4].current);

    // No ranges: each span whole.
    out.clearRetainingCapacity();
    try search.splitSpans(alloc, &spans, &.{}, 0, 0, &out);
    try testz.expectEqual(out.items.len, 2);
    try testz.expectEqual(out.items[1].end, 5);
}

/// Landing: the first hit at or below a row, else round to the top; and
/// stepping wraps both ways.
pub fn searchFirstFromAndStepTest(_: std.Io, _: std.mem.Allocator) !void {
    const rows = [_]usize{ 5, 40 };
    try testz.expectEqual(search.firstFrom(&rows, 0).?, 0);
    try testz.expectEqual(search.firstFrom(&rows, 6).?, 1);
    try testz.expectEqual(search.firstFrom(&rows, 41).?, 0);
    try testz.expectEqual(search.firstFrom(&.{}, 0), null);
    try testz.expectEqual(search.step(1, 2, 1), 0);
    try testz.expectEqual(search.step(0, 2, -1), 1);
}

/// Ranges into a whole line cut to one part of it: shifted to the part's
/// offsets, cut at its edges, and dropped when they miss it.
pub fn searchClipRangesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(search.Range) = .empty;
    defer out.deinit(alloc);
    // Part is bytes 10..20. The first range misses, the second straddles
    // its start, the third is inside, the fourth only touches its end.
    const ranges = [_]search.Range{
        .{ .start = 2, .end = 5 },
        .{ .start = 8, .end = 12 },
        .{ .start = 14, .end = 16 },
        .{ .start = 20, .end = 22 },
    };
    try testz.expectEqual(try search.clipRanges(alloc, &ranges, 10, 10, &out), 2);
    try testz.expectEqual(out.items[0].start, 0);
    try testz.expectEqual(out.items[0].end, 2);
    try testz.expectEqual(out.items[1].start, 4);
    try testz.expectEqual(out.items[1].end, 6);
}

const searchlines = md.searchlines;

/// Builds `src` at `width` and its searchable lines.
const Searched = struct {
    doc: Doc,
    lay: layout.Layout,
    lines: searchlines.Lines = .{},

    fn init(self: *Searched, alloc: std.mem.Allocator, src: []const u8, width: usize) !void {
        self.doc = try parse(alloc, src);
        errdefer self.doc.deinit();
        self.lay = try layout.layout(alloc, &self.doc, .{
            .width = width,
            .cell_w = 8,
            .cell_h = 16,
            .images = .{ .ctx = &self.doc, .sizeOf = FakeImages.sizeOf },
        });
        self.lines = .{};
        try self.lines.build(alloc, &self.lay);
    }

    fn deinit(self: *Searched, alloc: std.mem.Allocator) void {
        self.lines.deinit(alloc);
        self.lay.deinit();
        self.doc.deinit();
    }
};

/// A wrapped paragraph is one searchable line, joined the way a copy
/// joins it, so a phrase word wrap split is found; the hit is cut into
/// both rendered lines and lands on the row it starts on.
pub fn searchFindsPhraseAcrossWordWrapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const para = "one two three four five six seven eight";
    var s: Searched = undefined;
    try s.init(alloc, para ++ "\n", 22);
    defer s.deinit(alloc);
    try testz.expectEqual(s.lines.lines.items.len, 1);
    try testz.expectEqualStr(s.lines.texts.items[0], para);
    const parts = s.lines.partsOf(0);
    try testz.expectTrue(parts.len >= 2);

    // The last word of the first rendered line and the first of the
    // second, wherever the wrap fell.
    const first = s.lines.texts.items[0][parts[0].start..][0..parts[0].len];
    const second = s.lines.texts.items[0][parts[1].start..][0..parts[1].len];
    const tail = first[std.mem.lastIndexOfScalar(u8, first, ' ').? + 1 ..];
    const head = second[0..std.mem.indexOfScalar(u8, second, ' ').?];
    const query = try std.mem.concat(alloc, u8, &.{ tail, " ", head });
    defer alloc.free(query);

    var r: search.Results = .{};
    defer r.deinit(alloc);
    try r.run(alloc, s.lines.texts.items, query, .{});
    try testz.expectEqual(r.hits.items.len, 1);
    try testz.expectEqual(s.lines.partOfHit(&r, r.hits.items[0]).row, parts[0].row);

    var clipped: std.ArrayList(search.Range) = .empty;
    defer clipped.deinit(alloc);
    const ranges = r.rangesOf(r.hits.items[0]);
    try testz.expectEqual(try search.clipRanges(alloc, ranges, parts[0].start, parts[0].len, &clipped), 1);
    try testz.expectEqual(clipped.items[0].end, parts[0].len);
    clipped.clearRetainingCapacity();
    try testz.expectEqual(try search.clipRanges(alloc, ranges, parts[1].start, parts[1].len, &clipped), 1);
    try testz.expectEqual(clipped.items[0].start, 0);
    try testz.expectEqual(clipped.items[0].end, head.len);

    // A hit on the second rendered line alone lands on that row.
    try r.run(alloc, s.lines.texts.items, "eight", .{});
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(alloc);
    try s.lines.hitRows(alloc, &r, &rows);
    try testz.expectEqual(rows.items[0], parts[parts.len - 1].row);
}

/// A word too long for the column is split with no space between its
/// halves, and a quote's bar between wrapped lines is skipped, so both
/// still search as written.
pub fn searchJoinsSplitWordsAndSkipsQuoteBarsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s: Searched = undefined;
    try s.init(alloc, "abcdefghijklmnopqrstu\n\n> one two three four five six seven\n", 12);
    defer s.deinit(alloc);
    try testz.expectEqual(s.lines.lines.items.len, 2);
    try testz.expectEqualStr(s.lines.texts.items[0], "abcdefghijklmnopqrstu");
    try testz.expectTrue(s.lines.partsOf(0).len >= 2);
    try testz.expectEqualStr(s.lines.texts.items[1], "one two three four five six seven");
    try testz.expectTrue(s.lines.partsOf(1).len >= 2);
}

/// Table header cells are searched (one line each, keyed as headers on
/// the header row), alongside the body cells.
pub fn searchFindsTableHeadersTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s: Searched = undefined;
    try s.init(alloc, "| Name | Size |\n|---|---|\n| a | 1 |\n", 40);
    defer s.deinit(alloc);
    const t = s.lay.ops[0].table;

    var r: search.Results = .{};
    defer r.deinit(alloc);
    try r.run(alloc, s.lines.texts.items, "size", .{});
    try testz.expectEqual(r.hits.items.len, 1);
    const part = s.lines.partOfHit(&r, r.hits.items[0]);
    try testz.expectEqual(part.key.kind, .header);
    try testz.expectEqual(part.key.c, 1);
    // Below the top border.
    try testz.expectEqual(part.row, t.row + 1);
    try testz.expectTrue(s.lines.partOf(.{ .op = 0, .kind = .header, .c = 0 }) != null);
    try testz.expectTrue(s.lines.partOf(.{ .op = 0, .kind = .cell, .r = 0, .c = 1 }) != null);
}

/// A displayed image's alt text is searched and lands on the picture; a
/// placeholder already shows its alt text, so it is searched as text and
/// not twice.
pub fn searchFindsImageAltTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s: Searched = undefined;
    try s.init(alloc, "![a wide picture](wide.png)\n\n![lost one](missing.png)\n", 52);
    defer s.deinit(alloc);
    const im = s.lay.ops[0].image;
    try testz.expectEqualStr(im.alt, "a wide picture");

    var r: search.Results = .{};
    defer r.deinit(alloc);
    try r.run(alloc, s.lines.texts.items, "wide", .{});
    try testz.expectEqual(r.hits.items.len, 1);
    const part = s.lines.partOfHit(&r, r.hits.items[0]);
    try testz.expectEqual(part.key.op, 0);
    try testz.expectEqual(part.row, im.row);

    try r.run(alloc, s.lines.texts.items, "lost", .{});
    try testz.expectEqual(r.hits.items.len, 1);
    try testz.expectEqualStr(s.lines.texts.items[r.hits.items[0].line], "[image: lost one]");
}

// ─── Find bar ───────────────────────────────────────────────────────────

/// The field takes what the window leaves, up to its cap; every part a
/// click can land on is found where it is drawn.
pub fn findBarLayoutAndHitTest(_: std.Io, _: std.mem.Allocator) !void {
    const fb = md.findbar;
    try testz.expectEqual(fb.layout(fb.fixed_cols + fb.min_field_cols + 1), null);
    const narrow = fb.layout(fb.fixed_cols + 10 + 2).?;
    try testz.expectEqual(narrow.field_cols, 10);
    const l = fb.layout(200).?;
    try testz.expectEqual(l.field_cols, fb.max_field_cols);
    try testz.expectEqual(l.cols, fb.fixed_cols + fb.max_field_cols);
    // The close button, then a gap and the frame.
    try testz.expectEqual(l.close_col + 3, l.cols);
    try testz.expectEqual(fb.hit(l, l.field_col).?, .field);
    try testz.expectEqual(fb.hit(l, l.case_col + 1).?, .case);
    try testz.expectEqual(fb.hit(l, l.fuzzy_col).?, .fuzzy);
    try testz.expectEqual(fb.hit(l, l.prev_col).?, .prev);
    try testz.expectEqual(fb.hit(l, l.next_col).?, .next);
    try testz.expectEqual(fb.hit(l, l.close_col).?, .close);
    try testz.expectEqual(fb.hit(l, l.count_col), null);

    var buf: [32]u8 = undefined;
    try testz.expectEqualStr(fb.countText(&buf, 3, 12, false), "3 of 12");
    try testz.expectEqualStr(fb.countText(&buf, 0, 0, false), "No results");
    try testz.expectEqualStr(fb.countText(&buf, 0, 0, true), "");
}

/// `/` is the typed character, Ctrl+F and n / Shift+N keys; the bar's
/// own table has Enter / Shift+Enter and the two toggles.
pub fn mdFindKeysDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try md.actions.Keymap.initDefaults(alloc, &md.actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookupText("/").?, md.actions.Action.find);
    try testz.expectEqual(km.lookup(.f, .{ .ctrl = true }).?, md.actions.Action.find);
    try testz.expectEqual(km.lookup(.n, .{}).?, md.actions.Action.findNext);
    try testz.expectEqual(km.lookup(.n, .{ .shift = true }).?, md.actions.Action.findPrev);

    var fk = try md.actions.FindKeymap.initDefaults(alloc, &md.actions.find_defaults);
    defer fk.deinit(alloc);
    try testz.expectEqual(fk.lookup(.enter, .{}).?, md.actions.FindAction.findNext);
    try testz.expectEqual(fk.lookup(.enter, .{ .shift = true }).?, md.actions.FindAction.findPrev);
    try testz.expectEqual(fk.lookup(.c, .{ .alt = true }).?, md.actions.FindAction.toggleCase);
    try testz.expectEqual(fk.lookup(.f, .{ .alt = true }).?, md.actions.FindAction.toggleFuzzy);
    // A plain letter is typing, never a bar action.
    try testz.expectEqual(fk.lookup(.n, .{}), null);
}

// ─── md.conf.lua ────────────────────────────────────────────────────────

fn parsedConfig(alloc: std.mem.Allocator, source: [:0]const u8) !md.config.Config {
    var cfg = md.config.Config{ .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer cfg.deinit();
    if (md.config.parse(alloc, source, &cfg)) |err| {
        alloc.free(err);
        return error.LuaFailed;
    }
    return cfg;
}

pub fn mdConfigDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parsedConfig(alloc, "config = {}");
    defer cfg.deinit();
    try testz.expectEqual(cfg.max_width, 100);
    try testz.expectEqual(cfg.search_case, .smart);
    try testz.expectFalse(cfg.search_fuzzy);
    try testz.expectEqual(cfg.file_watch, .auto);
    try testz.expectEqual(cfg.keys.len, 0);
    try testz.expectEqual(cfg.find_keys.len, 0);
}

/// Every option read, and both key tables applied over the defaults:
/// one rebinding, one taken away.
pub fn mdConfigReadsOptionsAndKeysTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parsedConfig(alloc,
        \\config = {
        \\  max_width = 5000,
        \\  search_case = "insensitive",
        \\  search_fuzzy = true,
        \\  file_watch = "poll",
        \\  keys = { ["ctrl+s"] = "find", ["/"] = false },
        \\  find_keys = { ["ctrl+g"] = "findNext" },
        \\}
    );
    defer cfg.deinit();
    // Clamped.
    try testz.expectEqual(cfg.max_width, md.config.max_width_max);
    try testz.expectEqual(cfg.search_case, .insensitive);
    try testz.expectTrue(cfg.search_fuzzy);
    try testz.expectEqual(cfg.file_watch, .poll);

    var km = try md.actions.Keymap.initDefaults(alloc, &md.actions.defaults);
    defer km.deinit(alloc);
    try km.apply(alloc, cfg.keys);
    try testz.expectEqual(km.lookup(.s, .{ .ctrl = true }).?, md.actions.Action.find);
    try testz.expectEqual(km.lookupText("/"), null);

    var fk = try md.actions.FindKeymap.initDefaults(alloc, &md.actions.find_defaults);
    defer fk.deinit(alloc);
    try fk.apply(alloc, cfg.find_keys);
    try testz.expectEqual(fk.lookup(.g, .{ .ctrl = true }).?, md.actions.FindAction.findNext);
}

/// An unknown case mode is ignored, keeping smart case.
pub fn mdConfigBadCaseModeIgnoredTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parsedConfig(alloc, "config = { search_case = \"loud\" }");
    defer cfg.deinit();
    try testz.expectEqual(cfg.search_case, .smart);
}

/// `theme` and `themes` read the way every program config reads them,
/// and the startup choice follows them: `md.conf.lua`'s theme when it
/// names one, the window's when it doesn't.
pub fn mdConfigThemeAndStartupChoiceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parsedConfig(alloc,
        \\config = {
        \\  theme = "paper",
        \\  themes = { paper = { base = "github-light" } },
        \\}
    );
    defer cfg.deinit();
    try testz.expectEqualStr(cfg.themes.name.?, "paper");
    try testz.expectEqualStr(cfg.ownTheme().?.name, "paper");
    try testz.expectFalse(cfg.ownTheme().?.dark);

    const start = md.theming.resolve(&cfg, null).?;
    try testz.expectEqual(start.source, .config);
    try testz.expectEqualStr(start.theme.?.name, "paper");

    // `--theme`: a built-in by name, `window`, or nothing at all.
    const named = md.theming.resolve(&cfg, "nord").?;
    try testz.expectEqual(named.source, .named);
    try testz.expectEqualStr(named.theme.?.name, "nord");
    const window = md.theming.resolve(&cfg, "window").?;
    try testz.expectEqual(window.source, .window);
    try testz.expectTrue(window.theme == null);
    try testz.expectTrue(md.theming.resolve(&cfg, "no-such-theme") == null);

    // No `theme`: the window's, and `config` falls back to it too.
    var plain = try parsedConfig(alloc, "config = {}");
    defer plain.deinit();
    const follow = md.theming.resolve(&plain, null).?;
    try testz.expectEqual(follow.source, .window);
    try testz.expectTrue(follow.theme == null);
    try testz.expectEqual(md.theming.resolve(&plain, "config").?.source, .window);
}

/// The shared picker names the program's own config, so gwmd's rows say
/// `md.conf.lua` where zoe's say `zoe.conf.lua`.
pub fn mdThemePickerNamesItsConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parsedConfig(alloc,
        \\config = { theme = "paper", themes = { paper = { base = "nord" } } }
    );
    defer cfg.deinit();
    const list = try themepicker.choices(alloc, cfg.shared_themes.customs, cfg.themes.customs, cfg.ownTheme(), md.config.conf_name);
    defer alloc.free(list);
    var buf: [64]u8 = undefined;
    // `window`, then `config`.
    try testz.expectEqualStr(themepicker.detail(&buf, &list[1]), "dark, md.conf.lua: paper");
    const paper = themepicker.indexOf(list, "paper").?;
    try testz.expectEqualStr(themepicker.detail(&buf, &list[paper]), "dark, md.conf.lua");
}
