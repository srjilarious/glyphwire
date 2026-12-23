// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe and the disk: the sidebar's tree and its `.gitignore` rules,
//! following files on disk, unsaved-change backups, Ctrl+P, non-text
//! files, safe writes, the tree's create and rename, workspaces, opening
//! a file from the shell panel, line endings and save fixups, read-only
//! buffers, and find in files.

const std = @import("std");
const testz = @import("testz");
const zoe = @import("zoe_support");
const Editor = zoe.Editor;
const search = zoe.search;
const keys = zoe.keys;
const tabs = zoe.tabs;
const lsp = zoe.lsp;
const pathcomplete = @import("applib").pathcomplete;
const fsops = @import("applib").fsops;

const helpers = @import("zoe_helpers.zig");
const expectText = helpers.expectText;
const parseConf = helpers.parseConf;
const ScanScratch = helpers.ScanScratch;

// ─── Tree flattening ────────────────────────────────────────────────────
//
// The tree's directory reads need a filesystem, so these build the
// flattened list directly -- which is the part the pane actually renders
// and the part expand/collapse has to get right.

fn fakeEntry(alloc: std.mem.Allocator, name: []const u8, is_dir: bool, depth: usize) !zoe.tree.Entry {
    return .{
        .name = try alloc.dupe(u8, name),
        .path = try alloc.dupe(u8, name),
        .is_dir = is_dir,
        .depth = depth,
    };
}

/// `src/` expanded, holding `core.zig` and a nested `sub/` with one file
/// in it, then a top-level `README`.
fn fakeTree(alloc: std.mem.Allocator) !zoe.Tree {
    var t: zoe.Tree = .{ .alloc = alloc };
    try t.roots.append(alloc, .{ .path = try alloc.dupe(u8, "/tmp"), .name = try alloc.dupe(u8, "tmp") });
    try t.entries.append(alloc, try fakeEntry(alloc, "src", true, 0));
    t.entries.items[0].expanded = true;
    try t.entries.append(alloc, try fakeEntry(alloc, "core.zig", false, 1));
    try t.entries.append(alloc, try fakeEntry(alloc, "sub", true, 1));
    t.entries.items[2].expanded = true;
    try t.entries.append(alloc, try fakeEntry(alloc, "deep.zig", false, 2));
    try t.entries.append(alloc, try fakeEntry(alloc, "README", false, 0));
    return t;
}

pub fn treeWidestColsIncludesIndentAndIconTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    const ic = zoe.tree.icon_cols;
    // "deep.zig" at depth 2: 2*2 indent + icon + 8 name.
    try testz.expectEqual(t.widestCols(), 4 + ic + 8);
    // "src" at depth 0: icon + 3 name.
    try testz.expectEqual(t.at(0).?.cols(), ic + 3);
}

pub fn treeCollapseRemovesTheWholeSubtreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();
    try testz.expectEqual(t.len(), 5);

    // Collapsing `src` takes its nested `sub/` and that directory's own
    // child with it -- everything deeper, not just the immediate children.
    try t.toggle(io, 0);
    try testz.expectEqual(t.len(), 2);
    try testz.expectEqualStr(t.at(0).?.name, "src");
    try testz.expectFalse(t.at(0).?.expanded);
    try testz.expectEqualStr(t.at(1).?.name, "README");
}

pub fn treeCollapseOnAFileIsANoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    try t.toggle(io, 4); // README
    try testz.expectEqual(t.len(), 5);
}

pub fn treeCollapsePullsTheCursorBackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();
    t.cursor = 4;

    try t.toggle(io, 0);
    // The cursor was past the end of the shortened list.
    try testz.expectEqual(t.cursor, 1);
}

pub fn treeSortsCaseInsensitivelyWithDirectoriesFirstTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "sort");
    defer s.deinit();
    try s.file("downloads", "");
    try s.file("Zebra", "");
    try s.file("Downloads", "");
    try s.file("apple", "");
    try s.file("src/x", "");
    try s.file("Bin/x", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();

    // Directories still lead, and inside each group `Downloads` sits next
    // to `downloads` rather than ahead of every lower-case name. Two
    // names equal ignoring case fall back to the byte order, which puts
    // the capital first.
    try testz.expectEqualStr(t.at(0).?.name, "Bin");
    try testz.expectEqualStr(t.at(1).?.name, "src");
    try testz.expectEqualStr(t.at(2).?.name, "apple");
    try testz.expectEqualStr(t.at(3).?.name, "Downloads");
    try testz.expectEqualStr(t.at(4).?.name, "downloads");
    try testz.expectEqualStr(t.at(5).?.name, "Zebra");
}

pub fn treeRowStartingWithSearchesForwardAndWrapsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var t = try fakeTree(alloc);
    defer t.deinit();

    // src, core.zig, sub, deep.zig, README.
    try testz.expectEqual(t.rowStartingWith("s", 0).?, 0);
    // Forward from past `src` finds `sub`, not `src` again.
    try testz.expectEqual(t.rowStartingWith("s", 1).?, 2);
    // And past `sub` it wraps back round to `src`.
    try testz.expectEqual(t.rowStartingWith("s", 3).?, 0);
    // Case-insensitive, in both directions.
    try testz.expectEqual(t.rowStartingWith("readme", 0).?, 4);
    try testz.expectEqual(t.rowStartingWith("DEEP", 0).?, 3);
    try testz.expectTrue(t.rowStartingWith("zzz", 0) == null);
    // An empty prefix describes nothing, so it matches nothing.
    try testz.expectTrue(t.rowStartingWith("", 0) == null);
}

pub fn treeRevealExpandsAncestorsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "reveal");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    // Only the root's own entries to start with: `sub` and `a.txt`.
    try testz.expectEqual(t.len(), 2);

    const index = (try t.reveal(io, "sub/deep/c.zig")).?;
    // Both folders on the way down were opened, and the file is the row
    // the walk ended on: sub, deep, c.zig, a.txt.
    try testz.expectEqual(t.len(), 4);
    try testz.expectEqual(index, 2);
    try testz.expectEqualStr(t.at(index).?.name, "c.zig");
    try testz.expectTrue(t.at(0).?.expanded);
    try testz.expectTrue(t.at(1).?.expanded);

    // A path that isn't there leaves the tree as it found it.
    try testz.expectTrue((try t.reveal(io, "sub/deep/missing.zig")) == null);
    try testz.expectEqual(t.len(), 4);
}

pub fn treeSearchSurvivesThePrintableKeyEdgeTest(_: std.Io, _: std.mem.Allocator) !void {
    // Every printable keystroke is delivered twice, as a `key` *and* as
    // `text`. Only the pane's own cursor commands may cancel a running
    // search; a letter must not, or the `key` half of a keystroke kills
    // the search the `text` half was about to extend -- which is exactly
    // what made typing in the tree search nothing.
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.s));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.f));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.slash));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.tab));
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.backspace));
    // Escape belongs to the search itself while one is up, and has
    // nothing to cancel when none is.
    try testz.expectFalse(zoe.treepane.endsTreeSearch(.escape));

    try testz.expectTrue(zoe.treepane.endsTreeSearch(.down));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.up));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.page_up));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.page_down));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.home));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.end));
    try testz.expectTrue(zoe.treepane.endsTreeSearch(.enter));
}

pub fn treeScrollKeepsTheCursorClearOfBothEdgesTest(_: std.Io, _: std.mem.Allocator) !void {
    const top = zoe.treepane.treeScrollTop;
    // A 10-row pane over a 100-entry listing, 3 rows of margin.

    // At the very top there is nothing to scroll away, margin or not.
    try testz.expectEqual(top(0, 0, 10, 100), 0);
    try testz.expectEqual(top(3, 0, 10, 100), 0);

    // Moving down, the viewport starts following three rows early: the
    // cursor lands on screen row 6 of 0..9, leaving 7, 8 and 9 below it.
    // Row 9 is the one the horizontal scrollbar is drawn over, which is
    // the whole reason for the margin.
    try testz.expectEqual(top(7, 0, 10, 100), 1);
    try testz.expectEqual(top(20, 14, 10, 100), 14);
    try testz.expectEqual(top(21, 14, 10, 100), 15);

    // And the same three rows going up.
    try testz.expectEqual(top(17, 14, 10, 100), 14);
    try testz.expectEqual(top(16, 14, 10, 100), 13);

    // The end of the listing overrides the margin -- there is nothing
    // below to scroll into. The last entry (99) sits on screen row 8 with
    // the trailing blank row beneath it, so the scrollbar covers the
    // blank rather than the entry.
    const last = top(99, 90, 10, 100);
    try testz.expectEqual(last, 91);
    try testz.expectEqual(99 - last, 8);

    // A pane too short for the full margin still behaves: it is capped to
    // half the viewport rather than scrolling the cursor off the top.
    try testz.expectEqual(top(0, 0, 1, 100), 0);
    try testz.expectEqual(top(5, 0, 1, 100), 5);
    try testz.expectEqual(top(5, 0, 3, 100), 4);
}

// ─── .gitignore ─────────────────────────────────────────────────────────

/// A stack holding one root-level ignore file, built from text so the
/// matcher can be exercised without a filesystem.
fn ignoreStack(alloc: std.mem.Allocator, dir: []const u8, text: []const u8) !zoe.gitignore.Stack {
    var s: zoe.gitignore.Stack = .{ .alloc = alloc };
    errdefer s.deinit();
    _ = try s.pushText(dir, text);
    return s;
}

pub fn gitignoreMatchesNamesAnywhereUnlessRootedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ignoreStack(alloc, "",
        \\zig-out
        \\*.log
        \\/only-at-root
        \\build/
    );
    defer s.deinit();

    // A bare name matches at any depth -- git's rule, and what makes a
    // one-line `zig-out` cover the whole tree.
    try testz.expectTrue(s.isIgnored("zig-out", true));
    try testz.expectTrue(s.isIgnored("a/b/zig-out", true));
    // And a matched directory carries everything under it.
    try testz.expectTrue(s.isIgnored("zig-out/bin/app", false));
    try testz.expectTrue(s.isIgnored("debug.log", false));
    try testz.expectTrue(s.isIgnored("src/debug.log", false));

    // A leading slash anchors to the ignore file's own directory.
    try testz.expectTrue(s.isIgnored("only-at-root", false));
    try testz.expectFalse(s.isIgnored("src/only-at-root", false));

    // A trailing slash is directories only.
    try testz.expectTrue(s.isIgnored("build", true));
    try testz.expectFalse(s.isIgnored("build", false));

    try testz.expectFalse(s.isIgnored("src/main.zig", false));
}

pub fn gitignoreLastMatchingPatternWinsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ignoreStack(alloc, "",
        \\*.log
        \\!important.log
        \\# a comment, and the blank line below, are not patterns
        \\
    );
    defer s.deinit();

    try testz.expectTrue(s.isIgnored("debug.log", false));
    // The negation comes after, so it wins -- this is the rule people
    // are surprised by, and the reason `match` keeps going rather than
    // returning on the first hit.
    try testz.expectFalse(s.isIgnored("important.log", false));
    try testz.expectEqual(s.match("important.log", false), .included);
    try testz.expectEqual(s.match("main.zig", false), .none);
}

pub fn gitignoreNestedFileScopesToItsOwnSubtreeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var s: zoe.gitignore.Stack = .{ .alloc = alloc };
    defer s.deinit();
    _ = try s.pushText("", "*.tmp\n");
    _ = try s.pushText("vendor", "!keep.tmp\n");

    // The root's rule reaches everywhere...
    try testz.expectTrue(s.isIgnored("a/keep.tmp", false));
    try testz.expectTrue(s.isIgnored("scratch.tmp", false));
    // ...and the nested `!` rescues only inside the directory it sits in,
    // because it is consulted after the root's.
    try testz.expectFalse(s.isIgnored("vendor/keep.tmp", false));
    try testz.expectTrue(s.isIgnored("vendor/other.tmp", false));
}

pub fn gitignoreGlobsHandleStarsAndClassesTest(_: std.Io, _: std.mem.Allocator) !void {
    const m = zoe.gitignore.globMatch;

    try testz.expectTrue(m("*.zig", "main.zig"));
    try testz.expectFalse(m("*.zig", "main.zag"));
    // A single `*` never crosses a separator; `**` does.
    try testz.expectFalse(m("src/*.zig", "src/sub/a.zig"));
    try testz.expectTrue(m("src/**/a.zig", "src/sub/deep/a.zig"));
    try testz.expectTrue(m("**", "anything/at/all"));

    try testz.expectTrue(m("a?c", "abc"));
    try testz.expectFalse(m("a?c", "ac"));

    try testz.expectTrue(m("[abc]x", "bx"));
    try testz.expectFalse(m("[abc]x", "dx"));
    try testz.expectTrue(m("[a-z]x", "qx"));
    try testz.expectTrue(m("[!a-z]x", "Qx"));
    try testz.expectFalse(m("[!a-z]x", "qx"));

    // An escape makes the next character literal.
    try testz.expectTrue(m("a\\*b", "a*b"));
    try testz.expectFalse(m("a\\*b", "axb"));
}

pub fn treeHidesDotfilesAndIgnoredPathsUntilShownTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "hidden");
    defer s.deinit();
    try s.file(".gitignore", "zig-out\n*.log\n");
    try s.file("main.zig", "");
    try s.file("debug.log", "");
    try s.file(".hidden", "");
    try s.file("zig-out/bin/app", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    // Only `main.zig` survives: the dotfile, the ignored file and the
    // ignored directory are all absent.
    try testz.expectEqual(t.len(), 1);
    try testz.expectEqualStr(t.at(0).?.name, "main.zig");

    // Ctrl+H is this, and it rebuilds rather than filters.
    t.visible.show_hidden = true;
    try t.reload(io);
    try testz.expectEqual(t.len(), 5);

    // Showing them does not make them ordinary: each still knows it is
    // only on screen because the flag is on, which is what the pane draws
    // dim. `main.zig` is the one real entry here.
    var hidden_rows: usize = 0;
    for (0..t.len()) |i| {
        const e = t.at(i).?;
        if (e.hidden) hidden_rows += 1 else try testz.expectEqualStr(e.name, "main.zig");
    }
    try testz.expectEqual(hidden_rows, 4);

    // And the deep walk behind `/` honours the same flag, so a search can
    // never land on a row the tree refuses to show.
    var quiet = try zoe.tree.deepList(alloc, io, s.path, .{});
    defer quiet.deinit();
    try testz.expectEqual(quiet.paths.items.len, 1);

    var loud = try zoe.tree.deepList(alloc, io, s.path, .{ .show_hidden = true });
    defer loud.deinit();
    try testz.expectTrue(loud.paths.items.len > 1);
}

pub fn treeReloadKeepsOpenFoldersAndTheCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "reload");
    defer s.deinit();
    try s.file("src/deep/a.zig", "");
    try s.file("zzz.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/deep/a.zig");
    const before = t.len();
    t.cursor = (try t.reveal(io, "src/deep/a.zig")).?;

    try t.reload(io);

    // Restored by path, not by index -- a newly revealed sibling would
    // have moved every index below it.
    try testz.expectEqual(t.len(), before);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "a.zig");
    try testz.expectTrue(t.at(0).?.expanded);
}

pub fn treeDeepListWalksCollapsedFoldersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "deeplist");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");
    try s.file(".hidden/x.txt", "");

    var d = try zoe.tree.deepList(alloc, io, s.path, .{});
    defer d.deinit();

    // Directories are listed as well as walked -- a `/` search can land
    // on a folder -- and dotfiles are skipped, since the tree would never
    // show a row for one.
    try testz.expectEqual(d.paths.items.len, 4);
    try testz.expectEqualStr(d.paths.items[0], "a.txt");
    try testz.expectEqualStr(d.paths.items[1], "sub");
    try testz.expectEqualStr(d.paths.items[2], "sub/deep");
    try testz.expectEqualStr(d.paths.items[3], "sub/deep/c.zig");

    // A query is matched against the name, not the path.
    try testz.expectEqualStr(d.nameAt(3), "c.zig");
    try testz.expectEqualStr(d.nameAt(0), "a.txt");
    try testz.expectFalse(d.truncated);
}

// ─── Disk watch: deletion ──────────────────────────────────────────────

pub fn diskwatchGoneNeedsAFileThatWasThereTest(_: std.Io, _: std.mem.Allocator) !void {
    const s: zoe.diskwatch.Stamp = .{ .size = 1, .mtime_ns = 1 };
    try testz.expectTrue(zoe.diskwatch.gone(s, null));
    try testz.expectTrue(!zoe.diskwatch.gone(s, s));
    // A `[New]` buffer was never on disk: nothing was deleted.
    try testz.expectTrue(!zoe.diskwatch.gone(null, null));
    // And a deleted file is otherwise left alone, not reloaded.
    try testz.expectEqual(zoe.diskwatch.decide(s, null, null, false), .none);
}

pub fn fileWatchAndUnignoreConfigTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .auto);
        try testz.expectEqual(cfg.unignore.len, 0);
    }
    {
        var cfg = try parseConf(alloc,
            \\config = { file_watch = "inotify", unignore = { ".claude/worktrees", "vendor/*" } }
        );
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .inotify);
        try testz.expectEqual(cfg.unignore.len, 2);
        try testz.expectEqualStr(".claude/worktrees", cfg.unignore[0]);
    }
    {
        var cfg = try parseConf(alloc, "config = { file_watch = \"off\" }");
        defer cfg.deinit();
        try testz.expectEqual(cfg.file_watch, .off);
    }
}

pub fn rescueMatchesWorktreesAndGlobsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const gi = zoe.gitignore;
    var wts = try alloc.alloc([]u8, 1);
    wts[0] = try alloc.dupe(u8, ".claude/worktrees/x");
    var r: gi.Rescue = .{ .worktrees = wts, .globs = &.{ "/vendor/lib/", "gen/**/keep" } };
    defer r.deinit(alloc);

    try testz.expectTrue(r.rescues(".claude/worktrees/x"));
    try testz.expectTrue(!r.rescues(".claude/worktrees"));
    try testz.expectTrue(!r.rescues(".claude/worktrees/x/src"));
    try testz.expectTrue(r.leadsTo(".claude"));
    try testz.expectTrue(r.leadsTo(".claude/worktrees"));
    try testz.expectTrue(!r.leadsTo(".claude/commands"));
    try testz.expectTrue(!r.leadsTo(".claude/worktrees/x"));

    // Globs: slashes either end are dropped, and match the whole path.
    try testz.expectTrue(r.rescues("vendor/lib"));
    try testz.expectTrue(!r.rescues("vendor"));
    try testz.expectTrue(r.leadsTo("vendor"));
    try testz.expectTrue(!r.leadsTo("other"));
    // `**` stands for any depth, so everything under `gen` leads there.
    try testz.expectTrue(r.leadsTo("gen"));
    try testz.expectTrue(r.leadsTo("gen/a/b"));
    try testz.expectTrue(r.rescues("gen/a/b/keep"));
}

/// Hidden shown: a search reveals a dotfile but not an ignored path; a
/// rescued one is listed and walked under its own ignore files only.
pub fn searchFindsSkipsIgnoredEvenWithHiddenShownTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const gi = zoe.gitignore;
    var s = try ignoreStack(alloc, "", ".venv/\n.claude/\n");
    defer s.deinit();
    const r: gi.Rescue = .{ .globs = &.{".claude/keep"} };
    const shown: gi.Visibility = .{ .show_hidden = true };
    const hidden: gi.Visibility = .{};

    try testz.expectEqual(shown.searchFinds(&s, &r, ".env", ".env", false), .list);
    try testz.expectEqual(hidden.searchFinds(&s, &r, ".env", ".env", false), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, ".venv", ".venv", true), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, ".claude", ".claude", true), .list);
    try testz.expectEqual(shown.searchFinds(&s, &r, "other", ".claude/other", true), .skip);
    try testz.expectEqual(shown.searchFinds(&s, &r, "keep", ".claude/keep", true), .fresh);
    // Showing hidden files is still what lets a dot-directory in at all.
    try testz.expectEqual(hidden.searchFinds(&s, &r, ".claude", ".claude", true), .skip);

    // Inside the rescued directory the outer `.claude/` no longer applies.
    s.base = s.frames.items.len;
    try testz.expectTrue(!s.isIgnored(".claude/keep/src/a.zig", false));
}

pub fn tabLayoutPlacesSpansAndSeparatorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);

    const total = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = true },
    }, &spans);

    try testz.expectEqual(spans.items.len, 2);
    // ` a.zig × ` is 9 cells, then a one-cell separator.
    try testz.expectEqual(spans.items[0].start, 0);
    try testz.expectEqual(spans.items[0].end, 9);
    // The close box is one space in from the tab's right edge.
    try testz.expectEqual(spans.items[0].close, 7);
    // ` b.md + × ` is 10 cells, starting after tab + separator.
    try testz.expectEqual(spans.items[1].start, 10);
    try testz.expectEqual(spans.items[1].end, 20);
    try testz.expectEqual(spans.items[1].close, 18);
    // The total includes the separator but not a trailing one.
    try testz.expectEqual(total, 20);
}

pub fn tabHitDistinguishesCloseFromBodyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);
    _ = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = false },
    }, &spans);

    // Somewhere in the first label: the tab, not its close box.
    const body = tabs.hit(spans.items, 3).?;
    try testz.expectEqual(body.index, 0);
    try testz.expectFalse(body.close);

    // Exactly on the ×.
    const close = tabs.hit(spans.items, spans.items[0].close).?;
    try testz.expectEqual(close.index, 0);
    try testz.expectTrue(close.close);

    // The separator between tabs belongs to neither, and so does the
    // empty bar past the last tab.
    try testz.expectTrue(tabs.hit(spans.items, spans.items[0].end) == null);
    try testz.expectTrue(tabs.hit(spans.items, 999) == null);
}

pub fn tabDropIndexSplitsEachTabAtItsMiddleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var spans: std.ArrayList(tabs.Span) = .empty;
    defer spans.deinit(alloc);
    _ = try tabs.layout(alloc, &.{
        .{ .label = "a.zig", .dirty = false },
        .{ .label = "b.md", .dirty = false },
    }, &spans);
    const first = spans.items[0];
    const second = spans.items[1];

    // The left half of a tab drops in front of it, the right half after.
    try testz.expectEqual(tabs.dropIndex(spans.items, first.start), 0);
    try testz.expectEqual(tabs.dropIndex(spans.items, first.end - 1), 1);
    try testz.expectEqual(tabs.dropIndex(spans.items, second.start), 1);
    try testz.expectEqual(tabs.dropIndex(spans.items, second.end - 1), 2);
    // Past the last tab, and an empty strip: the end.
    try testz.expectEqual(tabs.dropIndex(spans.items, 999), 2);
    try testz.expectEqual(tabs.dropIndex(&.{}, 5), 0);
}

pub fn tabLabelIsTheBasenameTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(tabs.labelFor("src/zoe/ui.zig"), "ui.zig");
    try testz.expectEqualStr(tabs.labelFor("ui.zig"), "ui.zig");
    // A scratch buffer has no path, and says so the way the statusline
    // does.
    try testz.expectEqualStr(tabs.labelFor(null), "[No Name]");
}

// ── Unsaved-change backups ──────────────────────────────────────────────

const backup = zoe.backup;

pub fn backupRoundTripsAFileBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try backup.serialize(alloc, .{
        .pid = 4242,
        .disk = .{ .size = 12, .mtime_ns = 1760000000123456789 },
        .path = "/home/me/src/main.zig",
    }, "line one\n\nline three");
    defer alloc.free(bytes);

    const p = backup.parse(bytes) orelse return testz.fail();
    try testz.expectEqual(p.header.pid, 4242);
    try testz.expectEqualStr(p.header.path.?, "/home/me/src/main.zig");
    try testz.expectTrue(p.header.scope == null);
    try testz.expectEqual(p.header.disk.?.size, 12);
    try testz.expectTrue(p.header.disk.?.mtime_ns == 1760000000123456789);
    // The text is byte for byte, its own blank lines included.
    try testz.expectEqualStr(p.text, "line one\n\nline three");
}

pub fn backupRoundTripsAnUntitledBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try backup.serialize(alloc, .{ .pid = 7, .scope = "/a\t/b" }, "");
    defer alloc.free(bytes);
    const p = backup.parse(bytes) orelse return testz.fail();
    try testz.expectTrue(p.header.disk == null);
    try testz.expectTrue(p.header.path == null);
    try testz.expectEqualStr(p.header.scope.?, "/a\t/b");
    try testz.expectEqualStr(p.text, "");
}

pub fn backupParseRefusesWhatItDidNotWriteTest(_: std.Io, _: std.mem.Allocator) !void {
    // Not a backup at all, another version, a header cut short, and a
    // header naming neither a file nor a scope.
    try testz.expectTrue(backup.parse("hello\n\nworld") == null);
    try testz.expectTrue(backup.parse("zoe-backup 2\npid 1\ndisk -\npath /x\n\ntext") == null);
    try testz.expectTrue(backup.parse("zoe-backup 1\npid 1\ndisk -\npath /x") == null);
    try testz.expectTrue(backup.parse("zoe-backup 1\npid 1\ndisk -\n\ntext") == null);
    // A key a later version added is skipped, not refused.
    const p = backup.parse("zoe-backup 1\npid 1\ncolour blue\ndisk -\npath /x\n\ntext") orelse return testz.fail();
    try testz.expectEqualStr(p.text, "text");
}

pub fn backupRefusesAPathWithANewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectError(backup.serialize(alloc, .{ .path = "/odd\nname" }, "x"), error.Unrepresentable);
}

pub fn backupRestoresOnlyOverTheSameFileTest(_: std.Io, _: std.mem.Allocator) !void {
    const a: zoe.diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const b: zoe.diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    // Unchanged since the backup was taken: put it back.
    try testz.expectEqual(backup.decide(a, a), .restore);
    // A new file that still isn't on disk: nothing to clash with.
    try testz.expectEqual(backup.decide(null, null), .restore);
    // Written since, created since, or deleted since: ask.
    try testz.expectEqual(backup.decide(a, b), .ask);
    try testz.expectEqual(backup.decide(null, a), .ask);
    try testz.expectEqual(backup.decide(a, null), .ask);
}

pub fn backupNamesTest(_: std.Io, _: std.mem.Allocator) !void {
    var b1: [backup.name_len]u8 = undefined;
    var b2: [backup.name_len]u8 = undefined;
    const f = backup.fileName(&b1, "/home/me/a.zig");
    try testz.expectTrue(std.mem.startsWith(u8, f, backup.file_prefix));
    try testz.expectTrue(std.mem.endsWith(u8, f, backup.extension));
    // Another path, another name; the same path, the same one.
    try testz.expectFalse(std.mem.eql(u8, f, backup.fileName(&b2, "/home/me/b.zig")));
    try testz.expectEqualStr(f, backup.fileName(&b2, "/home/me/a.zig"));

    const u = backup.untitledName(&b1, "/proj", 0xabc);
    try testz.expectTrue(std.mem.startsWith(u8, u, backup.untitledPrefix(&b2, "/proj")));
    try testz.expectEqual(backup.untitledId(u).?, 0xabc);
    // Another scope's untitled buffers don't share the prefix.
    try testz.expectFalse(std.mem.startsWith(u8, u, backup.untitledPrefix(&b2, "/other")));
    try testz.expectTrue(backup.untitledId(backup.fileName(&b2, "/x")) == null);
}

pub fn backupScopeKeyTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    // A workspace file is the scope, whatever its folders.
    try testz.expectEqualStr(backup.scopeKey(&buf, "/p/x.zoe-workspace", &.{ "/a", "/b" }), "/p/x.zoe-workspace");
    try testz.expectEqualStr(backup.scopeKey(&buf, null, &.{ "/a", "/b" }), "/a\t/b");
    try testz.expectEqualStr(backup.scopeKey(&buf, null, &.{"/a"}), "/a");
}

pub fn backupDirFollowsXdgStateHomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try env.put("HOME", "/home/me");
    {
        const d = (try backup.dirPath(alloc, &env)).?;
        defer alloc.free(d);
        try testz.expectEqualStr(d, "/home/me/.local/state/glyphwire/zoe/backups");
    }
    try env.put("XDG_STATE_HOME", "/state");
    {
        const d = (try backup.dirPath(alloc, &env)).?;
        defer alloc.free(d);
        try testz.expectEqualStr(d, "/state/glyphwire/zoe/backups");
    }
}

pub fn backupFilesWriteListAndDeleteTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/zoe-backup-test-{d}/backups", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    const top = std.fs.path.dirname(dir).?;
    std.Io.Dir.cwd().deleteTree(io, top) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, top) catch {};

    // The directory doesn't exist yet: no backups, not an error.
    const none = try backup.list(alloc, io, dir);
    defer backup.freeNames(alloc, none);
    try testz.expectEqual(none.len, 0);

    try backup.writeFile(io, dir, "f-1.zoebak", "one");
    try backup.writeFile(io, dir, "f-1.zoebak", "two");
    try backup.writeFile(io, dir, "u-2.zoebak", "three");
    const names = try backup.list(alloc, io, dir);
    defer backup.freeNames(alloc, names);
    try testz.expectEqual(names.len, 2);

    // A rewrite replaces the file whole.
    const got = backup.readFile(alloc, io, dir, "f-1.zoebak", 1024) orelse return testz.fail();
    defer alloc.free(got);
    try testz.expectEqualStr(got, "two");

    // Private to the user: the files may hold anything being edited.
    const st = try std.Io.Dir.cwd().statFile(io, dir, .{});
    try testz.expectEqual(st.permissions.toMode() & 0o777, 0o700);

    backup.deleteFile(alloc, io, dir, "f-1.zoebak");
    backup.deleteFile(alloc, io, dir, "f-1.zoebak");
    try testz.expectTrue(backup.readFile(alloc, io, dir, "f-1.zoebak", 1024) == null);
}

pub fn backupOwnerAliveIgnoresThisProcessAndOthersTest(io: std.Io, _: std.mem.Allocator) !void {
    const me = std.os.linux.getpid();
    // This process is never "another zoe", and pid 0 is nobody.
    try testz.expectFalse(backup.ownerAlive(io, me, me));
    try testz.expectFalse(backup.ownerAlive(io, 0, me));
    // pid 1 is alive but isn't zoe.
    try testz.expectFalse(backup.ownerAlive(io, 1, me));
}

pub fn replaceAllTextIsOneUndoBackToCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "alpha\nbeta\ngamma\n", null);
    defer ed.deinit();
    try ed.replaceAllText("alpha\nBETA two\ngamma\n");
    try expectText(alloc, ed.buf, "alpha\nBETA two\ngamma\n");
    try testz.expectTrue(ed.buf.dirty);
    // The cursor goes to where the text first differs.
    try testz.expectEqual(ed.pos().line, 1);

    // One `u` is the file as it was, and clean again.
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "alpha\nbeta\ngamma\n");
    try testz.expectFalse(ed.buf.dirty);

    // The same text is no change at all.
    try ed.replaceAllText("alpha\nbeta\ngamma\n");
    try testz.expectFalse(ed.buf.dirty);
}

pub fn commandLineQuitLeavesADirtyBufferWithHotExitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    ed.hot_exit = true;
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":q<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn recoverCommandTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":recover<cr>")) {
        .recover => {},
        else => try testz.fail(),
    }
}

// ── Ctrl+P file finder ──────────────────────────────────────────────────
//
// The scan is the only part of `applib/finder.zig` that touches a
// filesystem, so these build the listing directly and exercise the
// ranking, the cursor and the scroll -- which is what the popup is.

/// A finder over `paths`, as if a walk of `root` had just produced them.
fn finderOf(alloc: std.mem.Allocator, root: []const u8, paths: []const []const u8) !zoe.Finder {
    var f: zoe.Finder = .{ .alloc = alloc, .root = try alloc.dupe(u8, root) };
    errdefer f.deinit();
    for (paths) |p| try f.addPath(p);
    f.sortPaths();
    try f.refilter();
    return f;
}

fn expectMatches(f: *const zoe.Finder, expected: []const []const u8) !void {
    try testz.expectEqual(f.matchCount(), expected.len);
    for (expected, 0..) |want, i| {
        try testz.expectEqualStr(f.matchAt(i).?, want);
    }
}

pub fn finderEmptyQueryListsEverythingAlphabeticallyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "zoe/ui.zig", "README.md", "src/core.zig" });
    defer f.deinit();

    // No query is nothing to rank by, so the listing's own order stands.
    try expectMatches(&f, &.{ "README.md", "src/core.zig", "zoe/ui.zig" });
}

pub fn finderRanksTighterMatchesFirstTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{
        "zoe/ui.zig",
        "ui.zig",
        "gui/build.zig",
        "README.md",
        "u/very/long/path/that/goes/on/i.zig",
    });
    defer f.deinit();

    try testz.expectTrue(try f.query.insert(alloc, "ui"));
    try f.refilter();

    // `README.md` has no `u` at all and drops out. The other four all
    // contain `ui` as one contiguous span *except* the last, which spends
    // most of the path getting from its `u` to its `i` -- so it ranks
    // last on score. The first three tie on score and are broken by path
    // length: the file at the root before the one a directory down.
    try expectMatches(&f, &.{
        "ui.zig",
        "zoe/ui.zig",
        "gui/build.zig",
        "u/very/long/path/that/goes/on/i.zig",
    });
}

pub fn finderCursorClampsAtBothEndsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "a.zig", "b.zig", "c.zig" });
    defer f.deinit();

    try testz.expectEqual(f.list.selected, 0);
    // Clamped, not wrapped: running off the top of a ranked list back to
    // its worst match is never what was meant.
    f.moveCursor(-1);
    try testz.expectEqual(f.list.selected, 0);
    f.moveCursor(2);
    try testz.expectEqual(f.list.selected, 2);
    f.moveCursor(10);
    try testz.expectEqual(f.list.selected, 2);
    try testz.expectEqualStr(f.selected().?, "c.zig");

    // A query that matches nothing leaves the cursor somewhere safe and
    // `selected` with no answer.
    try testz.expectTrue(try f.query.insert(alloc, "zzzz"));
    try f.refilter();
    try testz.expectEqual(f.matchCount(), 0);
    f.moveCursor(1);
    try testz.expectEqual(f.list.selected, 0);
    try testz.expectTrue(f.selected() == null);
}

pub fn finderScrollFollowsTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{ "a", "b", "c", "d", "e", "f" });
    defer f.deinit();

    // Three visible rows. Moving inside them doesn't scroll.
    f.moveCursor(2);
    f.follow(3);
    try testz.expectEqual(f.list.top, 0);

    // Past the bottom: scrolled just far enough to show the cursor.
    f.moveCursor(1);
    f.follow(3);
    try testz.expectEqual(f.list.top, 1);

    // Back to the top, and the view comes with it.
    f.moveCursor(-4);
    f.follow(3);
    try testz.expectEqual(f.list.top, 0);

    // A host-side scroll (the wheel) moves the view and leaves the cursor
    // alone -- and never past the end of the list.
    f.scrollTo(99, 3);
    try testz.expectEqual(f.list.top, 3);
    try testz.expectEqual(f.list.selected, 0);
}

pub fn finderOpensPathsAgainstItsRootTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var f = try finderOf(alloc, "/repo", &.{"zoe/ui.zig"});
    defer f.deinit();

    // The listing is relative (that is what gets matched and drawn), but
    // opening has to name the same file the tree pane would, or the same
    // file ends up in two tabs under two spellings.
    try testz.expectEqualStr(f.selected().?, "zoe/ui.zig");
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    try testz.expectEqualStr(path, "/repo/zoe/ui.zig");
}

// ── Non-text files ──────────────────────────────────────────────────────

pub fn nonTextFilesAreRefusedByTheirNulBytesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectFalse(zoe.filetype.looksBinary(""));
    try testz.expectFalse(zoe.filetype.looksBinary("const std = @import(\"std\");\n"));
    // A PNG's signature, which is a NUL two bytes in.
    try testz.expectTrue(zoe.filetype.looksBinary("\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"));

    // Latin-1, CRLF and a stray control character are all still text: the
    // test is a NUL, deliberately, and not "is this valid UTF-8".
    try testz.expectFalse(zoe.filetype.looksBinary("caf\xe9\r\nna\xefve\x07\n"));

    // Only the head is looked at, so a NUL past the sniff window doesn't
    // reach the verdict -- the rule the doc comment states.
    const tail_nul = try alloc.alloc(u8, zoe.filetype.sniff_bytes + 16);
    defer alloc.free(tail_nul);
    @memset(tail_nul, 'a');
    tail_nul[tail_nul.len - 1] = 0;
    try testz.expectFalse(zoe.filetype.looksBinary(tail_nul));
}

pub fn finderWalksTheTreeAndSkipsDotfilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "scan");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/b.zig", "");
    try s.file("sub/deep/c.zig", "");
    // Hidden, the same rule the tree pane uses -- which is what keeps a
    // `.git/` out of the listing without knowing what git is.
    try s.file(".dotfile", "");
    try s.file(".hidden/x.txt", "");

    var f = try zoe.Finder.init(alloc, io, s.path, .{});
    defer f.deinit();

    // Directories are walked, not listed: only files are things to open.
    try expectMatches(&f, &.{ "a.txt", "sub/b.zig", "sub/deep/c.zig" });
    try testz.expectFalse(f.truncated);

    // And a path opens against the root it was walked from.
    try testz.expectTrue(try f.query.insert(alloc, "cz"));
    try f.refilter();
    try expectMatches(&f, &.{"sub/deep/c.zig"});
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    const want = try std.fs.path.join(alloc, &.{ s.path, "sub/deep/c.zig" });
    defer alloc.free(want);
    try testz.expectEqualStr(path, want);
}

pub fn finderListsDirectoriesWhenAskedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "scandirs");
    defer s.deinit();
    try s.file("a.txt", "");
    try s.file("sub/deep/c.zig", "");
    try s.file(".hidden/x.txt", "");

    // salacommander's F3: directories are results too, each with a
    // trailing `/` so the popup (and `findTarget`) can tell them apart.
    var f = try zoe.Finder.init(alloc, io, s.path, .{ .include_dirs = true });
    defer f.deinit();
    try expectMatches(&f, &.{ "a.txt", "sub/", "sub/deep/", "sub/deep/c.zig" });

    // The hidden flag still decides what's walked, directories included.
    var all = try zoe.Finder.init(alloc, io, s.path, .{ .visible = .{ .show_hidden = true }, .include_dirs = true });
    defer all.deinit();
    try expectMatches(&all, &.{ ".hidden/", ".hidden/x.txt", "a.txt", "sub/", "sub/deep/", "sub/deep/c.zig" });
}

// ─── Disk watch ──────────────────────────────────────────────────────────

const diskwatch = zoe.diskwatch;

pub fn diskWatchChangedSinceAsksOnlyAboutOtherWritesTest(_: std.Io, _: std.mem.Allocator) !void {
    const old: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const new: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    // The file as zoe left it: write without asking.
    try testz.expectFalse(diskwatch.changedSince(old, old));
    // Someone else wrote it.
    try testz.expectTrue(diskwatch.changedSince(old, new));
    // It appeared under a buffer zoe never had on disk.
    try testz.expectTrue(diskwatch.changedSince(null, new));
    // Gone, or never there: writing it is what `:w` is for.
    try testz.expectFalse(diskwatch.changedSince(old, null));
    try testz.expectFalse(diskwatch.changedSince(null, null));
}

// ─── Safe write ─────────────────────────────────────────────────────────

const safewrite = zoe.safewrite;

/// A throwaway directory under the cwd, named per thread so parallel
/// runs don't share one.
const SaveScratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,

    fn init(io: std.Io, alloc: std.mem.Allocator) !SaveScratch {
        const path = try std.fmt.allocPrint(alloc, "safewrite-test-{d}", .{std.Thread.getCurrentId()});
        errdefer alloc.free(path);
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        try std.Io.Dir.cwd().createDirPath(io, path);
        return .{ .io = io, .alloc = alloc, .path = path };
    }

    fn deinit(self: *SaveScratch) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    fn join(self: *SaveScratch, name: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.path, name });
    }

    fn put(self: *SaveScratch, name: []const u8, data: []const u8) ![]u8 {
        const p = try self.join(name);
        errdefer self.alloc.free(p);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = data });
        return p;
    }

    fn read(self: *SaveScratch, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(1 << 20));
    }
};

pub fn safeWriteReplacesAFileAtomicallyKeepingItsModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const p = try s.put("a.sh", "old\n");
    defer alloc.free(p);
    const cwd = std.Io.Dir.cwd();
    try cwd.setFilePermissions(io, p, .fromMode(0o750), .{});
    const before = try cwd.statFile(io, p, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, p, "new\n"), .atomic);

    const got = try s.read(p);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
    const after = try cwd.statFile(io, p, .{});
    try testz.expectEqual(after.permissions.toMode() & 0o7777, 0o750);
    // A rename: a new inode, which is what makes it all or nothing.
    try testz.expectTrue(after.inode != before.inode);
    // Nothing left over beside it.
    var dir = try cwd.openDir(io, s.path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    try testz.expectEqual(n, 1);
}

pub fn safeWriteThroughASymlinkKeepsTheLinkTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const target = try s.put("real.txt", "old\n");
    defer alloc.free(target);
    const link = try s.join("link.txt");
    defer alloc.free(link);
    const cwd = std.Io.Dir.cwd();
    try cwd.symLink(io, "real.txt", link, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, link, "new\n"), .atomic);

    const lst = try cwd.statFile(io, link, .{ .follow_symlinks = false });
    try testz.expectEqual(lst.kind, .sym_link);
    const got = try s.read(target);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
}

pub fn safeWriteKeepsHardLinksTogetherByWritingInPlaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const a = try s.put("a.txt", "old\n");
    defer alloc.free(a);
    const b = try s.join("b.txt");
    defer alloc.free(b);
    const cwd = std.Io.Dir.cwd();
    try cwd.hardLink(a, cwd, b, io, .{});

    try testz.expectEqual(try safewrite.write(alloc, io, a, "new\n"), .in_place);

    // The other name sees the new text: still one file.
    const got = try s.read(b);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "new\n");
}

pub fn safeWriteCreatesANewFileTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try SaveScratch.init(io, alloc);
    defer s.deinit();
    const p = try s.join("fresh.txt");
    defer alloc.free(p);

    _ = try safewrite.write(alloc, io, p, "hello\n");

    const got = try s.read(p);
    defer alloc.free(got);
    try testz.expectEqualStr(got, "hello\n");
}

pub fn diskWatchReloadsCleanAndWarnsDirtyOnceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const old: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 100 };
    const new: diskwatch.Stamp = .{ .size = 10, .mtime_ns = 200 };
    const newer: diskwatch.Stamp = .{ .size = 12, .mtime_ns = 300 };

    try testz.expectTrue(diskwatch.decide(old, null, old, false) == .none);
    try testz.expectTrue(diskwatch.decide(old, null, new, false) == .reload);
    try testz.expectTrue(diskwatch.decide(old, null, new, true) == .warn);
    // Already reported this change: quiet...
    try testz.expectTrue(diskwatch.decide(old, new, new, true) == .none);
    // ...until the file changes again.
    try testz.expectTrue(diskwatch.decide(old, new, newer, true) == .warn);
}

pub fn diskWatchIgnoresMissingFilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    const s: diskwatch.Stamp = .{ .size = 1, .mtime_ns = 1 };
    // Deleted under us: the buffer is the only copy, leave it.
    try testz.expectTrue(diskwatch.decide(s, null, null, false) == .none);
    // Never read from disk (a `[New]` buffer): nothing to compare.
    try testz.expectTrue(diskwatch.decide(null, null, s, false) == .none);
}

// ─── tree: create, rename, auto-refresh ──────────────────────────────────

pub fn treeNoticesAnEntryAddedOnDiskTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treewatch");
    defer s.deinit();
    try s.file("src/a.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/a.zig");
    try testz.expectFalse(t.changedOnDisk(io));

    // Inside an open folder. Directory mtimes can be coarse, so wait for
    // the clock to move before changing it.
    try waitForMtimeTick(io);
    try s.file("src/b.zig", "");
    try testz.expectTrue(t.changedOnDisk(io));

    try t.reload(io);
    try testz.expectFalse(t.changedOnDisk(io));
    try testz.expectEqual(t.len(), 3);
    try testz.expectEqualStr(t.at(2).?.name, "b.zig");
}

pub fn treeIgnoresChangesInACollapsedFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treecollapsed");
    defer s.deinit();
    try s.file("src/a.zig", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    try waitForMtimeTick(io);
    try s.file("src/b.zig", "");
    // `src` was never opened: opening it reads it fresh anyway.
    try testz.expectFalse(t.changedOnDisk(io));
}

pub fn treeDirForPicksTheFolderUnderTheCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treedirfor");
    defer s.deinit();
    try s.file("src/a.zig", "");
    try s.file("top.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    const src = (try t.openDirRow(io, t.at(0).?.path)).?;
    try testz.expectTrue(t.at(src).?.expanded);
    // A directory row: the directory. A file in it: the same directory.
    try testz.expectEqualStr(t.dirFor(0), t.at(0).?.path);
    try testz.expectEqualStr(t.dirFor(1), t.at(0).?.path);
    // A top-level file: the root.
    try testz.expectEqualStr(t.dirFor(2), s.path);
    try testz.expectTrue((try t.openDirRow(io, s.path)) == null);
}

pub fn treeReloadOntoLandsOnANewEntryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "treeonto");
    defer s.deinit();
    try s.file("a.txt", "");

    var t = try zoe.Tree.init(alloc, io, s.path, .{});
    defer t.deinit();
    const made = try std.fs.path.join(alloc, &.{ s.path, "new/deep/file.zig" });
    defer alloc.free(made);
    try fsops.makeFile(io, made);
    try t.reloadOnto(io, made);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "file.zig");
}

/// Sleeps past one tick of the coarsest directory mtime a test filesystem
/// is likely to have, so a change made after it is a different stamp.
fn waitForMtimeTick(io: std.Io) !void {
    try io.sleep(.fromMilliseconds(20), .awake);
}

// ─── workspaces: several folders in the sidebar ──────────────────────────

const workspace = zoe.workspace;

pub fn workspaceStripJsoncBlanksCommentsAndTrailingCommasTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  // a line comment
        \\  "folders": [ /* inline */ {"path": "a//b", "name": "x/*y*/"}, ],
        \\}
    ;
    const text = try alloc.dupe(u8, src);
    defer alloc.free(text);
    workspace.stripJsonc(text);
    // Same length, so error columns still line up.
    try testz.expectEqual(text.len, src.len);
    // Comment markers inside strings are text, not comments.
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"a//b\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"x/*y*/\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "line comment") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "inline") == null);
    // Both trailing commas are gone, so std.json takes it.
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    parsed.deinit();
}

pub fn workspaceParseResolvesFoldersAgainstTheFileTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  "folders": [
        \\    { "path": "." },
        \\    { "path": "../lib", "name": "Library" },
        \\    { "uri": "vscode-remote://ssh/x" },
        \\    { "path": "./" },
        \\  ],
        \\  "settings": { "editor.tabSize": 2 },
        \\}
    ;
    var ws = try workspace.parse(alloc, src, "/home/me/proj", .vscode);
    defer ws.deinit();
    // The remote `uri` folder is skipped and `./` is a duplicate of `.`.
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.folders.items[0].path, "/home/me/proj");
    try testz.expectEqualStr(ws.folders.items[0].name, "proj");
    try testz.expectEqualStr(ws.folders.items[1].path, "/home/me/lib");
    try testz.expectEqualStr(ws.folders.items[1].name, "Library");
}

pub fn workspaceWithNoFoldersIsAnErrorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    if (workspace.parse(alloc, "{\"settings\": {}}", "/x", .vscode)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.NoFolders);
}

pub fn workspaceFromDirsCollapsesDuplicatesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ws = try workspace.fromDirs(alloc, "/w", &.{ "a", "b/", "/w/a", "./b" });
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.folders.items[0].path, "/w/a");
    try testz.expectEqualStr(ws.folders.items[1].path, "/w/b");
    try testz.expectTrue(workspace.isWorkspacePath("x/proj.code-workspace"));
    try testz.expectTrue(workspace.isWorkspacePath("x/proj.zoe-workspace"));
    try testz.expectFalse(workspace.isWorkspacePath("proj.code"));
    try testz.expectTrue(workspace.formatOf("a.zoe-workspace") == .zoe);
    try testz.expectTrue(workspace.formatOf("a.code-workspace") == .vscode);
}

pub fn workspaceZoeFormatReadsThemeAndEditorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{
        \\  "version": 1,
        \\  "folders": [ { "path": "." }, { "path": "../lib", "name": "Library" } ],
        \\  "theme": "tokyonight",
        \\  "editors": {
        \\    "split": "vertical", "ratio": 0.25,
        \\    "first": { "files": ["src/a.zig"], "active": 0 },
        \\    "second": {
        \\      "split": "horizontal",
        \\      "first": { "files": ["b.zig", "/etc/c.conf"], "active": 1, "focused": true },
        \\      "second": { "files": [] },
        \\    },
        \\  },
        \\}
    ;
    var ws = try workspace.parse(alloc, src, "/home/me/proj", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 2);
    try testz.expectEqualStr(ws.theme.?, "tokyonight");

    const root = ws.editors.?.root.split;
    try testz.expectTrue(root.orientation == .vertical);
    try testz.expectTrue(@abs(root.ratio - 0.25) < 0.001);
    try testz.expectEqualStr(root.first.group.files[0], "/home/me/proj/src/a.zig");
    const right = root.second.split;
    try testz.expectTrue(right.orientation == .horizontal);
    // An omitted ratio is an even split.
    try testz.expectTrue(@abs(right.ratio - 0.5) < 0.001);
    const top = right.first.group;
    try testz.expectEqual(top.files.len, 2);
    try testz.expectEqualStr(top.files[1], "/etc/c.conf");
    try testz.expectEqual(top.active, 1);
    try testz.expectTrue(top.focused);
    try testz.expectEqual(right.second.group.files.len, 0);
    try testz.expectFalse(right.second.group.focused);
}

pub fn workspaceVscodeFormatIgnoresZoeKeysTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{ "folders": [ { "path": "." } ], "theme": "x", "editors": { "files": ["a"] } }
    ;
    var ws = try workspace.parse(alloc, src, "/p", .vscode);
    defer ws.deinit();
    try testz.expectTrue(ws.theme == null);
    try testz.expectTrue(ws.editors == null);
}

pub fn workspaceZoeFormatRefusesANewerVersionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    if (workspace.parse(alloc, "{\"version\": 2, \"folders\": [{\"path\": \".\"}]}", "/x", .zoe)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.UnsupportedVersion);
}

pub fn workspaceZoeFormatRejectsAMalformedSplitTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const src =
        \\{ "folders": [ { "path": "." } ], "editors": { "split": "diagonal", "first": {}, "second": {} } }
    ;
    if (workspace.parse(alloc, src, "/x", .zoe)) |ws| {
        var w = ws;
        w.deinit();
        return error.TestUnexpectedResult;
    } else |err| try testz.expectTrue(err == error.BadEditors);
}

pub fn workspaceSerializeRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const left: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/src/a.zig"}, .active = 0 } };
    const right: workspace.EditorNode = .{ .group = .{
        .files = &.{ "/home/me/lib/b.zig", "/usr/share/x.txt" },
        .active = 1,
        .focused = true,
    } };
    const root: workspace.EditorNode = .{ .split = .{ .orientation = .horizontal, .ratio = 0.6, .first = &left, .second = &right } };
    const text = try workspace.serialize(alloc, "/home/me/proj", .{
        .folders = &.{
            .{ .path = "/home/me/proj", .name = "proj" },
            .{ .path = "/home/me/lib", .name = "Library" },
            .{ .path = "/opt/far/away", .name = "away" },
        },
        .theme = "gruvbox",
        .editors = &root,
    });
    defer alloc.free(text);

    // The project folder is ".", a sibling is "../x", anything further is
    // absolute; a default name isn't written.
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \".\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \"../lib\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"path\": \"/opt/far/away\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"name\": \"proj\"") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"/usr/share/x.txt\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "\"src/a.zig\"") != null);
    // Only the focused group says so.
    try testz.expectEqual(std.mem.count(u8, text, "\"focused\""), 1);
    try testz.expectTrue(text[text.len - 1] == '\n');

    var ws = try workspace.parse(alloc, text, "/home/me/proj", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.folders.items.len, 3);
    try testz.expectEqualStr(ws.folders.items[1].name, "Library");
    try testz.expectEqualStr(ws.folders.items[2].path, "/opt/far/away");
    try testz.expectEqualStr(ws.theme.?, "gruvbox");
    const s = ws.editors.?.root.split;
    try testz.expectTrue(s.orientation == .horizontal);
    try testz.expectTrue(@abs(s.ratio - 0.6) < 0.001);
    try testz.expectEqualStr(s.first.group.files[0], "/home/me/proj/src/a.zig");
    try testz.expectEqualStr(s.second.group.files[0], "/home/me/lib/b.zig");
    try testz.expectEqual(s.second.group.active, 1);
    try testz.expectTrue(s.second.group.focused);
}

pub fn workspaceSerializeLeavesOutAFollowedThemeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try workspace.serialize(alloc, "/p", .{ .folders = &.{.{ .path = "/p", .name = "p" }} });
    defer alloc.free(text);
    try testz.expectTrue(std.mem.indexOf(u8, text, "theme") == null);
    try testz.expectTrue(std.mem.indexOf(u8, text, "editors") == null);
    var ws = try workspace.parse(alloc, text, "/p", .zoe);
    defer ws.deinit();
    try testz.expectTrue(ws.theme == null);
}

pub fn workspaceSidebarRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try workspace.serialize(alloc, "/p", .{
        .folders = &.{.{ .path = "/p", .name = "p" }},
        .sidebar = .{ .width = 41, .visible = false },
    });
    defer alloc.free(text);
    var ws = try workspace.parse(alloc, text, "/p", .zoe);
    defer ws.deinit();
    try testz.expectEqual(ws.sidebar.?.width, 41);
    try testz.expectFalse(ws.sidebar.?.visible);
}

pub fn workspaceSidebarIsClampedAndOptionalTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        // A file from before the key existed leaves the default alone.
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}]}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectTrue(ws.sidebar == null);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"width\": -3}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.min_sidebar_cols);
        try testz.expectTrue(ws.sidebar.?.visible);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"width\": 99999}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.max_sidebar_cols);
    }
    {
        var ws = try workspace.parse(alloc, "{\"folders\": [{\"path\": \".\"}], \"sidebar\": {\"visible\": false}}", "/p", .zoe);
        defer ws.deinit();
        try testz.expectEqual(ws.sidebar.?.width, workspace.default_sidebar_cols);
        try testz.expectFalse(ws.sidebar.?.visible);
    }
}

const session = zoe.session;

/// `tree_clicks` applies over the defaults: `false` makes a chord the
/// plain click, and entries that name no click or no window action are
/// dropped.
pub fn configReadsTreeClicksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { tree_clicks = {
        \\  ["alt+click"] = false,
        \\  ["Ctrl+Shift+Click"] = "openSystem",
        \\  ["click"] = "openSystem",
        \\  ["hyper+click"] = "openSystem",
        \\  ["ctrl+enter"] = "openSystem",
        \\  ["shift+click"] = "undo",
        \\  ["super+click"] = true,
        \\} }
    );
    defer cfg.deinit();
    const actions = zoe.actions;
    try testz.expectEqual(cfg.tree_clicks.len, 2);
    try testz.expectEqual(actions.treeClickAction(cfg.tree_clicks, .{ .alt = true }), .none);
    try testz.expectEqual(actions.treeClickAction(cfg.tree_clicks, .{ .ctrl = true, .shift = true }), .openSystem);
    // Untouched chords keep their defaults.
    try testz.expectEqual(actions.treeClickAction(cfg.tree_clicks, .{ .ctrl = true }), .openAssociated);
    try testz.expectEqual(actions.treeClickAction(cfg.tree_clicks, .{ .super = true }), .openSystem);
}

pub fn configReadsZoeOpenActionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const openaction = @import("applib").openaction;
    var cfg = try parseConf(alloc,
        \\config = { open_actions = {
        \\  [".PDF"] = "zathura",
        \\  png = false,
        \\  log = { "less {sel}", terminal = true },
        \\} }
    );
    defer cfg.deinit();
    try testz.expectEqualStr(openaction.resolve(cfg.open_actions, "/x/a.pdf").?, "zathura");
    try testz.expectTrue(openaction.resolve(cfg.open_actions, "/x/a.png") == null);
    try testz.expectTrue(openaction.resolveAction(cfg.open_actions, "/x/a.log").?.terminal);
    // The built-in associations stay under it.
    try testz.expectEqualStr(openaction.resolve(cfg.open_actions, "/x/a.md").?, "gwmd {sel}");
    try testz.expectEqualStr(openaction.resolve(cfg.open_actions, "/x/a.jpg").?, "gw-view --interactive {sel}");
}

pub fn sessionMemoryDefaultsToGlobalTest(_: std.Io, alloc: std.mem.Allocator) !void {
    {
        var cfg = try parseConf(alloc, "config = {}");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .global);
    }
    {
        var cfg = try parseConf(alloc, "config = { session_memory = \"folders\" }");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .folders);
    }
    {
        var cfg = try parseConf(alloc, "config = { session_memory = \"off\" }");
        defer cfg.deinit();
        try testz.expectTrue(cfg.session_memory == .off);
    }
}

pub fn sessionPathPerModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const dir = "/state/glyphwire/zoe";
    try testz.expectTrue((try session.pathIn(alloc, dir, .off, &.{"/a"})) == null);

    // Global ignores the folders.
    const g1 = (try session.pathIn(alloc, dir, .global, &.{"/a"})).?;
    defer alloc.free(g1);
    const g2 = (try session.pathIn(alloc, dir, .global, &.{"/b"})).?;
    defer alloc.free(g2);
    try testz.expectEqualStr(g1, "/state/glyphwire/zoe/session.zoe-workspace");
    try testz.expectEqualStr(g1, g2);

    // Per folder set: the same set maps to the same file, another set to
    // another, each a .zoe-workspace under sessions/.
    const f1 = (try session.pathIn(alloc, dir, .folders, &.{"/a"})).?;
    defer alloc.free(f1);
    const f1again = (try session.pathIn(alloc, dir, .folders, &.{"/a"})).?;
    defer alloc.free(f1again);
    const f2 = (try session.pathIn(alloc, dir, .folders, &.{ "/a", "/b" })).?;
    defer alloc.free(f2);
    try testz.expectEqualStr(f1, f1again);
    try testz.expectFalse(std.mem.eql(u8, f1, f2));
    try testz.expectTrue(std.mem.startsWith(u8, f1, "/state/glyphwire/zoe/sessions/"));
    try testz.expectTrue(std.mem.endsWith(u8, f1, ".zoe-workspace"));
}

pub fn sessionSaveAndLoadRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var scratch = try ScanScratch.init(io, alloc, "session-file");
    defer scratch.deinit();
    // `sessions/` doesn't exist yet: `save` makes it.
    const path = (try session.pathIn(alloc, scratch.path, .folders, &.{"/home/me/proj"})).?;
    defer alloc.free(path);
    try testz.expectTrue(session.load(alloc, io, path) == null);

    const left: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/a.zig"} } };
    const right: workspace.EditorNode = .{ .group = .{ .files = &.{"/home/me/proj/b.zig"}, .focused = true } };
    const root: workspace.EditorNode = .{ .split = .{ .orientation = .vertical, .ratio = 0.3, .first = &left, .second = &right } };
    try session.save(alloc, io, path, .{
        .folders = &.{.{ .path = "/home/me/proj", .name = "proj" }},
        .editors = &root,
        .sidebar = .{ .width = 33, .visible = true },
    });

    var ws = session.load(alloc, io, path).?;
    defer ws.deinit();
    try testz.expectEqual(ws.sidebar.?.width, 33);
    const s = ws.editors.?.root.split;
    try testz.expectTrue(@abs(s.ratio - 0.3) < 0.001);
    // Absolute file paths survive the file living in the state directory.
    try testz.expectEqualStr(s.first.group.files[0], "/home/me/proj/a.zig");
    try testz.expectEqualStr(s.second.group.files[0], "/home/me/proj/b.zig");
}

/// Two scratch folders, `one` holding `src/a.zig` and `two` holding
/// `b.txt`, as roots of one tree.
const TwoRoots = struct {
    a: ScanScratch,
    b: ScanScratch,

    fn init(io: std.Io, alloc: std.mem.Allocator, label: []const u8) !TwoRoots {
        const la = try std.fmt.allocPrint(alloc, "{s}-one", .{label});
        defer alloc.free(la);
        const lb = try std.fmt.allocPrint(alloc, "{s}-two", .{label});
        defer alloc.free(lb);
        var a = try ScanScratch.init(io, alloc, la);
        errdefer a.deinit();
        var b = try ScanScratch.init(io, alloc, lb);
        errdefer b.deinit();
        try a.file("src/a.zig", "");
        try b.file("b.txt", "");
        return .{ .a = a, .b = b };
    }

    fn deinit(self: *TwoRoots) void {
        self.a.deinit();
        self.b.deinit();
    }

    fn specs(self: *const TwoRoots) [2]zoe.Tree.RootSpec {
        return .{ .{ .path = self.a.path, .name = "one" }, .{ .path = self.b.path, .name = "two" } };
    }
};

pub fn treeWithTwoRootsShowsAHeaderPerFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mroot");
    defer s.deinit();
    const specs = s.specs();
    var t = try zoe.Tree.initRoots(alloc, io, &specs, .{});
    defer t.deinit();

    // one / src / two / b.txt -- headers open, contents a level down.
    try testz.expectTrue(t.multiRoot());
    try testz.expectEqual(t.len(), 4);
    try testz.expectTrue(t.at(0).?.is_root);
    try testz.expectEqualStr(t.at(0).?.name, "one");
    try testz.expectTrue(t.at(0).?.expanded);
    try testz.expectEqualStr(t.at(1).?.name, "src");
    try testz.expectEqual(t.at(1).?.depth, 1);
    try testz.expectEqual(t.at(1).?.root, 0);
    try testz.expectEqualStr(t.at(2).?.name, "two");
    try testz.expectEqualStr(t.at(3).?.name, "b.txt");
    try testz.expectEqual(t.at(3).?.root, 1);

    // A header is the folder: new entries made from it go in it.
    try testz.expectEqualStr(t.dirFor(2), s.b.path);
    try testz.expectEqualStr(t.dirFor(3), s.b.path);

    // Revealing by absolute path finds the right root's subtree.
    const deep = try std.fs.path.join(alloc, &.{ s.a.path, "src/a.zig" });
    defer alloc.free(deep);
    const row = (try t.revealPath(io, deep)).?;
    try testz.expectEqualStr(t.at(row).?.name, "a.zig");
    try testz.expectEqual(t.at(row).?.depth, 2);
    // The root itself is its header row.
    try testz.expectEqual((try t.revealIn(io, 1, "")).?, t.headerRow(1).?);
}

pub fn treeReloadKeepsAClosedHeaderClosedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mreload");
    defer s.deinit();
    const specs = s.specs();
    var t = try zoe.Tree.initRoots(alloc, io, &specs, .{});
    defer t.deinit();

    try t.toggle(io, 0); // close `one`
    t.cursor = t.headerRow(1).?;
    try t.reload(io);
    try testz.expectFalse(t.at(0).?.expanded);
    try testz.expectEqual(t.len(), 3);
    try testz.expectEqualStr(t.at(t.cursor).?.name, "two");
}

pub fn treeLocatePrefersTheInnermostRootTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "mnested");
    defer s.deinit();
    try s.file("inner/x.zig", "");
    const inner = try std.fs.path.join(alloc, &.{ s.path, "inner" });
    defer alloc.free(inner);
    var t = try zoe.Tree.initRoots(alloc, io, &.{
        .{ .path = s.path, .name = "outer" },
        .{ .path = inner, .name = "inner" },
    }, .{});
    defer t.deinit();

    const x = try std.fs.path.join(alloc, &.{ inner, "x.zig" });
    defer alloc.free(x);
    const loc = t.locate(x).?;
    try testz.expectEqual(loc.root, 1);
    try testz.expectEqualStr(loc.rel, "x.zig");
    // On a component boundary: `<root>-sibling` is not under `<root>`.
    const sibling = try std.fmt.allocPrint(alloc, "{s}-sibling/y", .{s.path});
    defer alloc.free(sibling);
    try testz.expectTrue(t.locate(sibling) == null);
}

pub fn treeAddAndRemoveRootKeepWhatWasOpenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "maddrm");
    defer s.deinit();
    var t = try zoe.Tree.init(alloc, io, s.a.path, .{});
    defer t.deinit();
    _ = try t.reveal(io, "src/a.zig");
    try testz.expectEqual(t.len(), 2);

    // Single -> workspace: the first folder gains a header and `src`
    // stays open beneath it.
    try testz.expectTrue(try t.addRoot(io, .{ .path = s.b.path, .name = "two" }));
    try testz.expectFalse(try t.addRoot(io, .{ .path = s.b.path, .name = "two" }));
    try testz.expectEqual(t.len(), 5);
    try testz.expectTrue(t.at(0).?.is_root);
    try testz.expectTrue(t.at(1).?.expanded);
    try testz.expectEqualStr(t.at(2).?.name, "a.zig");
    try testz.expectEqualStr(t.at(4).?.name, "b.txt");

    // Removing the first folder renumbers the second, and back to a
    // single root there are no headers at all.
    try t.removeRoot(io, 0);
    try testz.expectFalse(t.multiRoot());
    try testz.expectEqual(t.len(), 1);
    try testz.expectEqualStr(t.at(0).?.name, "b.txt");
    try testz.expectEqual(t.at(0).?.depth, 0);
    try testz.expectEqual(t.at(0).?.root, 0);
    if (t.removeRoot(io, 0)) |_| return error.TestUnexpectedResult else |_| {}
}

pub fn treeDeepListRootsTagsEachPathWithItsRootTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mdeep");
    defer s.deinit();
    var d = try zoe.tree.deepListRoots(alloc, io, &.{ s.a.path, s.b.path }, .{});
    defer d.deinit();
    try testz.expectEqual(d.paths.items.len, 3);
    try testz.expectEqualStr(d.paths.items[0], "src");
    try testz.expectEqualStr(d.paths.items[1], "src/a.zig");
    try testz.expectEqual(d.root_of.items[1], 0);
    try testz.expectEqualStr(d.paths.items[2], "b.txt");
    try testz.expectEqual(d.root_of.items[2], 1);
}

pub fn finderInitRootsLabelsAndOpensTheRightFolderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try TwoRoots.init(io, alloc, "mfinder");
    defer s.deinit();
    var f = try zoe.finder.Finder.initRoots(alloc, io, &.{
        .{ .path = s.a.path, .label = "one" },
        .{ .path = s.b.path, .label = "two" },
    }, .{});
    defer f.deinit();
    try testz.expectEqual(f.matchCount(), 2);
    try testz.expectEqualStr(f.matchAt(0).?, "one/src/a.zig");
    try testz.expectEqualStr(f.matchAt(1).?, "two/b.txt");

    // The folder's name is part of what a query matches.
    try testz.expectTrue(try f.query.insert(alloc, "twob"));
    try f.refilter();
    try testz.expectEqual(f.matchCount(), 1);
    const path = (try f.selectedPath(alloc)).?;
    defer alloc.free(path);
    const want = try std.fs.path.join(alloc, &.{ s.b.path, "b.txt" });
    defer alloc.free(want);
    try testz.expectEqualStr(path, want);
}

pub fn lspWorkspaceFoldersJsonListsEveryFolderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const json = try lsp.workspaceFoldersJson(alloc, &.{
        .{ .path = "/a", .name = "a" },
        .{ .path = "/b c", .name = "say \"b\"" },
    });
    defer alloc.free(json);
    try testz.expectEqualStr(json,
        \\[{"uri":"file:///a","name":"a"},{"uri":"file:///b%20c","name":"say \"b\""}]
    );
}

pub fn editorAddAndRemoveFolderCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":addfolder ../lib<cr>")) {
        .add_folder => |p| try testz.expectEqualStr(p.?, "../lib"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":rmfolder<cr>")) {
        .remove_folder => |p| try testz.expectTrue(p == null),
        else => return error.TestUnexpectedResult,
    }
}

pub fn editorBareCommandsAskWithTheFileDialogTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    const Want = struct { line: []const u8, kind: zoe.editor.Outcome.FileDialog, force: bool = false };
    const cases = [_]Want{
        .{ .line = ":open<cr>", .kind = .open_file },
        .{ .line = ":saveas<cr>", .kind = .save_as },
        .{ .line = ":addfolder<cr>", .kind = .add_folder },
        .{ .line = ":wsopen<cr>", .kind = .open_workspace },
        .{ .line = ":wsopen!<cr>", .kind = .open_workspace, .force = true },
    };
    for (cases) |c| {
        switch (try keys.feed(&ed, c.line)) {
            .file_dialog => |fd| {
                try testz.expectEqual(fd.kind, c.kind);
                try testz.expectEqual(fd.force, c.force);
            },
            else => return error.TestUnexpectedResult,
        }
    }
    // With a path they are the commands they stand for.
    switch (try keys.feed(&ed, ":open notes.md<cr>")) {
        .edit => |p| try testz.expectEqualStr(p.?, "notes.md"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":saveas out.md<cr>")) {
        .write => |w| try testz.expectEqualStr(w.path.?, "out.md"),
        else => return error.TestUnexpectedResult,
    }
    switch (try keys.feed(&ed, ":wsopen! x.zoe-workspace<cr>")) {
        .ws_open => |o| {
            try testz.expectEqualStr(o.path, "x.zoe-workspace");
            try testz.expectTrue(o.force);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ── Opening a file in the zoe whose shell panel this is ─────────────────

const remote = zoe.remote;

pub fn remoteRequestRoundTripsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const bytes = try remote.encode(alloc, .{ .kind = .file, .path = "/src/main.zig", .line = 42, .wait = true });
    defer alloc.free(bytes);
    const req = try remote.decode(bytes);
    try testz.expectTrue(req.kind == .file);
    try testz.expectEqualStr(req.path, "/src/main.zig");
    try testz.expectEqual(req.line.?, 42);
    try testz.expectTrue(req.wait);

    const dir = try remote.encode(alloc, .{ .kind = .dir, .path = "/home/me/proj" });
    defer alloc.free(dir);
    const d = try remote.decode(dir);
    try testz.expectTrue(d.kind == .dir);
    try testz.expectTrue(d.line == null);
    try testz.expectFalse(d.wait);
}

pub fn remoteDecodeRefusesMalformedRequestsTest(_: std.Io, _: std.mem.Allocator) !void {
    const bad = [_][]const u8{
        // A relative path would be resolved against the wrong cwd.
        "file\x00\x000\x00src/main.zig",
        "tab\x00\x000\x00/x",
        "file\x00nine\x000\x00/x",
        "file\x00\x00yes\x00/x",
        "file\x00\x00",
        "file\x00\x000\x00",
    };
    for (bad) |b| {
        if (remote.decode(b)) |_| return error.TestUnexpectedSuccess else |_| {}
    }
}

const RemoteClient = struct {
    sock: []const u8,
    req: remote.Request,
    reply_buf: [128]u8 = undefined,
    answer: ?(anyerror!remote.Answer) = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *RemoteClient, alloc: std.mem.Allocator) void {
        self.answer = remote.forward(alloc, self.sock, self.req, &self.reply_buf);
        self.done.store(true, .release);
    }
};

/// The one request `server` parks next, waited for.
fn takeOne(io: std.Io, alloc: std.mem.Allocator, server: *remote.Server) !remote.Pending {
    for (0..300) |_| {
        const got = try server.take();
        defer alloc.free(got);
        if (got.len > 0) {
            try testz.expectEqual(got.len, 1);
            return got[0];
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.NoRequest;
}

pub fn remoteForwardOpensAndWaitsForTheTabTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const dir = try std.fmt.allocPrint(alloc, "remote-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    const server = try remote.Server.start(alloc, io, dir, null);
    defer server.stop();

    // Plain: answered, and done.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/a.txt", .line = 3 } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        try testz.expectEqualStr(p.req.path, "/a.txt");
        try testz.expectEqual(p.req.line.?, 3);
        remote.send(p.fd, "ok\n");
        remote.close(p.fd);
        t.join();
        try testz.expectTrue((try client.answer.?) == .opened);
    }

    // `--wait`: still blocked after the answer, released by the close.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/b.txt", .wait = true } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        try testz.expectTrue(p.req.wait);
        remote.send(p.fd, "ok\n");
        std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
        try testz.expectFalse(client.done.load(.acquire));
        remote.close(p.fd);
        t.join();
        try testz.expectTrue((try client.answer.?) == .opened);
    }

    // Refused: the reason comes back.
    {
        var client: RemoteClient = .{ .sock = server.path, .req = .{ .kind = .file, .path = "/c.png" } };
        const t = try std.Thread.spawn(.{}, RemoteClient.run, .{ &client, alloc });
        const p = try takeOne(io, alloc, server);
        defer p.deinit(alloc);
        remote.send(p.fd, "error: not a text file\n");
        remote.close(p.fd);
        t.join();
        const answer = try client.answer.?;
        try testz.expectEqualStr(answer.refused, "not a text file");
    }
}

pub fn remoteForwardToNoOneIsUnavailableTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    if (remote.forward(alloc, "remote-test-nobody.sock", .{ .kind = .file, .path = "/a" }, &buf)) |_| {
        return error.TestUnexpectedSuccess;
    } else |err| try testz.expectTrue(err == error.Unavailable);
}

// ─── File format: line endings, save fixups, read-only (fileformat.zig) ──

const fileformat = zoe.fileformat;

pub fn fileformatDetectsEachLineEndingTest(_: std.Io, _: std.mem.Allocator) !void {
    const lf = fileformat.detect("a\nb\n", .crlf);
    try testz.expectEqual(lf.ending, .lf);
    try testz.expectFalse(lf.mixed);

    const crlf = fileformat.detect("a\r\nb\r\n", .lf);
    try testz.expectEqual(crlf.ending, .crlf);
    try testz.expectFalse(crlf.mixed);

    // No line break at all: nothing to go by, so the default.
    const none = fileformat.detect("abc", .crlf);
    try testz.expectEqual(none.ending, .crlf);
    try testz.expectFalse(none.mixed);
}

pub fn fileformatMixedFileTakesTheDefaultTest(_: std.Io, _: std.mem.Allocator) !void {
    // Two CRLF and one LF: not a vote. The configured default wins.
    const d = fileformat.detect("a\r\nb\r\nc\n", .lf);
    try testz.expectEqual(d.ending, .lf);
    try testz.expectTrue(d.mixed);
    const c = fileformat.detect("a\r\nb\nc\n", .crlf);
    try testz.expectEqual(c.ending, .crlf);
    try testz.expectTrue(c.mixed);
}

pub fn fileformatCrlfRoundTripsByteForByteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const file = "one\r\ntwo\r\n\r\nthree";
    const d = try fileformat.decode(alloc, file, .lf);
    defer d.deinit(alloc);
    try testz.expectEqualStr(d.text, "one\ntwo\n\nthree");
    try testz.expectEqual(d.detected.ending, .crlf);

    const back = try fileformat.encode(alloc, d.text, d.detected.ending);
    defer alloc.free(back);
    try testz.expectEqualStr(back, file);
}

pub fn fileformatLoneCarriageReturnIsTextTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A `\r` not followed by `\n` isn't a line ending and stays put, on
    // the way in and the way out.
    const file = "a\rb\nc\n";
    const d = try fileformat.decode(alloc, file, .lf);
    defer d.deinit(alloc);
    try testz.expectTrue(d.owned == null);
    try testz.expectEqualStr(d.text, file);
    const back = try fileformat.encode(alloc, d.text, .lf);
    defer alloc.free(back);
    try testz.expectEqualStr(back, file);
}

pub fn fileformatNoteNamesWhatIsUnusualTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(fileformat.note(&buf, .{}), "");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .crlf }), " [CRLF]");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .lf, .mixed = true }), " [mixed line endings: saving as lf]");
    try testz.expectEqualStr(fileformat.note(&buf, .{ .line_ending = .crlf, .read_only = true }), " [CRLF] [RO]");
}

/// The buffer as a file would be written: in its own line ending.
fn expectFileBytes(alloc: std.mem.Allocator, ed: *Editor, want: []const u8) !void {
    const text = try ed.buf.text(alloc);
    defer alloc.free(text);
    const bytes = try fileformat.encode(alloc, text, ed.buf.format.line_ending);
    defer alloc.free(bytes);
    try testz.expectEqualStr(bytes, want);
}

pub fn crlfFileStaysCrlfThroughEditsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    try ed.loadText("one\r\ntwo\r\n", null);
    // The buffer never sees a `\r`.
    try expectText(alloc, ed.buf, "one\ntwo\n");
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);

    // A line opened, one joined, one split: every break comes out CRLF.
    _ = try keys.feed(&ed, "onew<esc>ggJ");
    _ = try keys.feed(&ed, "ggjO<esc>");
    try expectFileBytes(alloc, &ed, "one new\r\n\r\ntwo\r\n");
}

pub fn mixedFileNormalisesToTheDefaultTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    ed.default_line_ending = .crlf;
    try ed.loadText("a\r\nb\nc\r\n", null);
    try testz.expectTrue(ed.buf.format.mixed);
    try expectText(alloc, ed.buf, "a\nb\nc\n");
    try expectFileBytes(alloc, &ed, "a\r\nb\r\nc\r\n");
}

pub fn setFileformatConvertsAndMarksModifiedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb\n", null);
    defer ed.deinit();
    try testz.expectFalse(ed.buf.dirty);

    _ = try keys.feed(&ed, ":set ff=crlf<cr>");
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);
    try testz.expectTrue(ed.buf.dirty);
    try testz.expectEqualStr(ed.status.items, "fileformat=crlf");
    try expectFileBytes(alloc, &ed, "a\r\nb\r\n");

    // vim's names work too, and a bare `:set ff` reports.
    _ = try keys.feed(&ed, ":set ff=unix<cr>");
    try testz.expectEqual(ed.buf.format.line_ending, .lf);
    _ = try keys.feed(&ed, ":set ff<cr>");
    try testz.expectEqualStr(ed.status.items, "fileformat=lf");

    _ = try keys.feed(&ed, ":set ff=mac<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
}

pub fn reloadKeepsTheUsersFormatChoicesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "", null);
    defer ed.deinit();
    try ed.loadText("x\n", null);
    _ = try keys.feed(&ed, ":set ro<cr>:set trim=off<cr>");
    // A re-read takes the line ending from the new bytes, and keeps what
    // the user set.
    try ed.loadText("y\r\n", null);
    try testz.expectEqual(ed.buf.format.line_ending, .crlf);
    try testz.expectTrue(ed.buf.format.read_only);
    try testz.expectEqual(ed.buf.format.trim_trailing_whitespace, false);
}

// ─── Save fixups (Editor.applySaveFixups) ───────────────────────────────

pub fn saveFixupsTrimTrailingWhitespaceTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a  \nb\t\n  \nc", null);
    defer ed.deinit();
    try testz.expectTrue(try ed.applySaveFixups(.{ .trim_trailing_whitespace = true }));
    try expectText(alloc, ed.buf, "a\nb\n\nc");

    // Nothing left to trim: no change, and no empty undo step.
    try testz.expectFalse(try ed.applySaveFixups(.{ .trim_trailing_whitespace = true }));
}

pub fn saveFixupsAreOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a \nb ", null);
    defer ed.deinit();
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true, .insert_final_newline = true });
    try expectText(alloc, ed.buf, "a\nb\n");
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "a \nb ");
}

pub fn saveFixupsSpareTheLineBeingTypedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x \ny", null);
    defer ed.deinit();
    // Insert mode on line 2, a space just typed: Ctrl+S mid-word keeps
    // it, and the cursor where it was.
    _ = try keys.feed(&ed, "jA <esc>A");
    try testz.expectEqual(ed.mode, .insert);
    const before = ed.cursor;
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true });
    try expectText(alloc, ed.buf, "x\ny ");
    try testz.expectEqual(ed.cursor, before - 1);
}

pub fn saveFixupsClampTheCursorTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "ab   ", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "$");
    _ = try ed.applySaveFixups(.{ .trim_trailing_whitespace = true });
    try expectText(alloc, ed.buf, "ab");
    try testz.expectEqual(ed.cursor, 1);
}

pub fn saveFixupsFinalNewlineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a", null);
    defer ed.deinit();
    try testz.expectTrue(try ed.applySaveFixups(.{ .insert_final_newline = true }));
    try expectText(alloc, ed.buf, "a\n");
    // Already ends in one: left alone.
    try testz.expectFalse(try ed.applySaveFixups(.{ .insert_final_newline = true }));

    // An empty file stays empty.
    var empty = try Editor.initFromText(alloc, "", null);
    defer empty.deinit();
    try testz.expectFalse(try empty.applySaveFixups(.{ .insert_final_newline = true }));
    try testz.expectEqual(empty.buf.len(), 0);
}

pub fn setTrimAndFinalNewlineOverridePerBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":set trim=off<cr>:set finalnewline=on<cr>");
    try testz.expectEqual(ed.buf.format.trim_trailing_whitespace, false);
    try testz.expectEqual(ed.buf.format.insert_final_newline, true);
    _ = try keys.feed(&ed, ":set trim=default<cr>:set fixeol=default<cr>");
    try testz.expectTrue(ed.buf.format.trim_trailing_whitespace == null);
    try testz.expectTrue(ed.buf.format.insert_final_newline == null);
    _ = try keys.feed(&ed, ":set trim=maybe<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
}

// ─── Read-only buffers ──────────────────────────────────────────────────

pub fn readOnlyRefusesEveryEditTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\n", null);
    defer ed.deinit();
    // Fed apart: `x` yanks, and `feed` stops at the first outcome.
    _ = try keys.feed(&ed, "x");
    _ = try keys.feed(&ed, ":set ro<cr>");
    try expectText(alloc, ed.buf, "ne\ntwo\n");

    // Insert mode isn't entered at all.
    _ = try keys.feed(&ed, "i");
    try testz.expectEqual(ed.mode, .normal);
    try testz.expectEqualStr(ed.status.items, Editor.read_only_msg);

    // Deletes, a visual change, a paste, and undo all refuse, and leave
    // the editor in normal mode with the text as it was.
    _ = try keys.feed(&ed, "dd");
    _ = try keys.feed(&ed, "vlc");
    try testz.expectEqual(ed.mode, .normal);
    _ = try keys.feed(&ed, "u");
    try expectText(alloc, ed.buf, "ne\ntwo\n");
    try testz.expectEqualStr(ed.status.items, Editor.read_only_msg);
    try testz.expectError(ed.putText("z", true), error.ReadOnly);

    // Back to editable, and the undo history survived the refusal.
    _ = try keys.feed(&ed, ":set noro<cr>u");
    try expectText(alloc, ed.buf, "one\ntwo\n");
}

pub fn readOnlyStillMovesAndYanksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two\n", null);
    defer ed.deinit();
    ed.buf.format.read_only = true;
    _ = try keys.feed(&ed, "w");
    try testz.expectEqual(ed.cursor, 4);
    switch (try keys.feed(&ed, "yw")) {
        .set_clipboard => |t| try testz.expectEqualStr(t, "two"),
        else => try testz.fail(),
    }
}

pub fn readOnlyWriteNeedsBangTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", "f.txt");
    defer ed.deinit();
    _ = try keys.feed(&ed, ":set readonly=on<cr>");

    switch (try keys.feed(&ed, ":w<cr>")) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectEqualStr(ed.status.items, Editor.read_only_write_msg);
    switch (try keys.feed(&ed, ":w!<cr>")) {
        .write => |w| {
            try testz.expectTrue(w.path == null);
            try testz.expectTrue(w.force);
        },
        else => try testz.fail(),
    }
    // `:w <name>` writes a copy, which is allowed.
    switch (try keys.feed(&ed, ":w copy.txt<cr>")) {
        .write => |w| try testz.expectEqualStr(w.path.?, "copy.txt"),
        else => try testz.fail(),
    }
    // An untouched read-only buffer: `:wq` / `:x` just quit.
    switch (try keys.feed(&ed, ":x<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn viewCommandTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":view other.txt<cr>")) {
        .view => |p| try testz.expectEqualStr(p, "other.txt"),
        else => try testz.fail(),
    }
    try testz.expectFalse(ed.buf.format.read_only);
    // Bare: this buffer.
    _ = try keys.feed(&ed, ":view<cr>");
    try testz.expectTrue(ed.buf.format.read_only);
}

// ─── Find in files (grepsearch.zig, greppopup.zig) ──────────────────────

const grepsearch = zoe.grepsearch;
const greppopup = zoe.greppopup;
const glyphwire = @import("glyphwire");
const grep_syntax = @import("applib").syntax;

fn expectArgv(got: []const []const u8, want: []const []const u8) !void {
    try testz.expectEqual(got.len, want.len);
    for (got, want) |g, w| try testz.expectEqualStr(g, w);
}

pub fn grepArgvDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const a = try grepsearch.argv(alloc, "foo", .{}, &.{});
    defer alloc.free(a);
    try expectArgv(a, &.{ "rg", "--json", "--smart-case", "--sort", "path", "--", "foo" });
}

pub fn grepArgvOptionsAndPathsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // A pattern starting with `-` stays a pattern: it comes after `--`.
    const a = try grepsearch.argv(alloc, "-x", .{ .fixed = true, .case = .insensitive }, &.{ "/a", "/b" });
    defer alloc.free(a);
    try expectArgv(a, &.{ "rg", "--json", "--ignore-case", "--fixed-strings", "--sort", "path", "--", "-x", "/a", "/b" });
}

pub fn grepCaseCyclesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(grepsearch.Case.smart.next(), .sensitive);
    try testz.expectEqual(grepsearch.Case.sensitive.next(), .insensitive);
    try testz.expectEqual(grepsearch.Case.insensitive.next(), .smart);
}

pub fn grepResultsRowPerMatchLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var p = grepsearch.rg.Parser.init(alloc, null);
    defer p.deinit();
    const lines = [_][]const u8{
        \\{"type":"begin","data":{"path":{"text":"a.zig"}}}
        ,
        \\{"type":"match","data":{"path":{"text":"a.zig"},"lines":{"text":"  const foo = 1;\n"},"line_number":3,"submatches":[{"match":{"text":"foo"},"start":8,"end":11}]}}
        ,
        \\{"type":"match","data":{"path":{"text":"a.zig"},"lines":{"text":"foo()\n"},"line_number":9,"submatches":[{"match":{"text":"foo"},"start":0,"end":3}]}}
        ,
        \\{"type":"end","data":{"path":{"text":"a.zig"}}}
        ,
        \\{"type":"begin","data":{"path":{"text":"b.zig"}}}
        ,
        \\{"type":"match","data":{"path":{"text":"b.zig"},"lines":{"text":"x foo\n"},"line_number":1,"submatches":[{"match":{"text":"foo"},"start":2,"end":5}]}}
        ,
        \\{"type":"end","data":{"path":{"text":"b.zig"}}}
    };
    for (lines) |l| try p.feedLine(l);
    try p.finish();
    const files = try p.take();
    defer alloc.free(files);

    var r: grepsearch.Results = .{};
    defer r.deinit(alloc);
    try r.append(alloc, files);
    try testz.expectEqual(r.count(), 3);
    const h1 = r.hit(1).?;
    try testz.expectEqualStr(h1.path, "a.zig");
    try testz.expectEqual(h1.line.number, 9);
    const h2 = r.hit(2).?;
    try testz.expectEqualStr(h2.path, "b.zig");
    try testz.expectTrue(r.hit(3) == null);

    r.clear(alloc);
    try testz.expectEqual(r.count(), 0);
}

pub fn grepDisplayPathTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(greppopup.displayPath("/w/src/a.zig", "/w"), "src/a.zig");
    try testz.expectEqualStr(greppopup.displayPath("src/a.zig", "/w"), "src/a.zig");
    // A sibling sharing the prefix isn't under it.
    try testz.expectEqualStr(greppopup.displayPath("/wx/a.zig", "/w"), "/wx/a.zig");
}

/// The text of `runs`, joined.
fn joinRuns(alloc: std.mem.Allocator, runs: []const glyphwire.client.Client.Span) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (runs) |r| try out.appendSlice(alloc, r.text);
    return out.toOwnedSlice(alloc);
}

pub fn grepPreviewRunsExpandTabsAndMarkMatchesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var runs: std.ArrayList(glyphwire.client.Client.Span) = .empty;
    defer runs.deinit(alloc);

    const red = glyphwire.Color.role(.diag_error);
    const fg = glyphwire.Color.role(.fg);
    const mbg = glyphwire.Color.role(.match_bg);
    // `\tfoo bar`: a keyword span over `foo`, the match over `bar`.
    const spans = [_]grep_syntax.Span{.{ .start = 1, .end = 4, .color = red }};
    const matches = [_]grepsearch.rg.Range{.{ .start = 5, .end = 8 }};
    try greppopup.previewRuns(alloc, arena.allocator(), "\tfoo bar", &spans, &matches, 4, fg, mbg, &runs);

    const text = try joinRuns(alloc, runs.items);
    defer alloc.free(text);
    try testz.expectEqualStr(text, "    foo bar");
    try testz.expectEqual(runs.items.len, 4);
    try testz.expectTrue(runs.items[1].fg.?.eql(red));
    try testz.expectEqualStr(runs.items[3].text, "bar");
    try testz.expectTrue(runs.items[3].bg.?.eql(mbg));
    try testz.expectTrue(runs.items[2].bg == null);
}

pub fn grepPreviewRunsDrawControlBytesAsSpacesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var runs: std.ArrayList(glyphwire.client.Client.Span) = .empty;
    defer runs.deinit(alloc);
    const fg = glyphwire.Color.role(.fg);
    try greppopup.previewRuns(alloc, arena.allocator(), "a\x01b", &.{}, &.{}, 4, fg, fg, &runs);
    const text = try joinRuns(alloc, runs.items);
    defer alloc.free(text);
    try testz.expectEqualStr(text, "a b");
}

/// The background search end to end: real ripgrep, its reader thread,
/// results taken until done. Skipped without `rg` on PATH.
pub fn grepSearchRunsRipgrepTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const dir = try std.fmt.allocPrint(alloc, "/tmp/zoe-grep-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};
    const a_path = try std.fmt.allocPrint(alloc, "{s}/a.txt", .{dir});
    defer alloc.free(a_path);
    const b_path = try std.fmt.allocPrint(alloc, "{s}/b.txt", .{dir});
    defer alloc.free(b_path);
    try cwd.writeFile(io, .{ .sub_path = a_path, .data = "one needle\ntwo\nNeedle three\n" });
    try cwd.writeFile(io, .{ .sub_path = b_path, .data = "no match\n" });

    var s = grepsearch.Search.init(alloc, io, null);
    defer s.deinit();
    s.start("needle", .{}, dir, &.{}) catch |err| switch (err) {
        error.RipgrepMissing => return,
        else => return err,
    };
    var r: grepsearch.Results = .{};
    defer r.deinit(alloc);
    // Polled: there is no run loop for the reader to wake.
    var spins: usize = 0;
    while (spins < 2000) : (spins += 1) {
        const t = try s.take();
        defer alloc.free(t.files);
        try r.append(alloc, t.files);
        if (t.done) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testz.expectFalse(s.running());
    // Smart case: lowercase matches both.
    try testz.expectEqual(r.count(), 2);
    try testz.expectEqualStr(r.hit(0).?.path, "a.txt");
    try testz.expectEqual(r.hit(1).?.line.number, 3);

    // A run cancelled mid-way leaves nothing running.
    try s.start("needle", .{ .case = .sensitive }, dir, &.{});
    s.cancel();
    try testz.expectFalse(s.running());
}

pub fn pathCompleterFillsSharedPrefixThenListsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "completer");
    defer s.deinit();
    try s.file("source/a.zig", "");
    try s.file("sources/b.zig", "");
    try s.file("setup.py", "");

    var line = try @import("applib").LineEdit.init(alloc, "e so");
    defer line.deinit(alloc);
    var c: pathcomplete.Completer = .{};
    defer c.deinit();

    // Two matches sharing `source`: the line grows to it and the
    // dropdown opens on both.
    const seg: pathcomplete.Segment = .{ .seg_start = 2, .dir = s.path, .prefix = "so", .dirs_only = false };
    try testz.expectTrue(try c.complete(alloc, io, &line, seg));
    try testz.expectEqualStr(line.text(), "e source");
    try testz.expectTrue(c.isOpen());
    try testz.expectTrue(c.changed);
    try testz.expectEqual(c.menu.?.count(), 2);

    // Enter takes the pick, a directory, with its `/`.
    try testz.expectEqual(try c.accept(alloc, &line), true);
    try testz.expectEqualStr(line.text(), "e source/");
    try testz.expectFalse(c.isOpen());
}

pub fn pathCompleterOneMatchAndResyncTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try ScanScratch.init(io, alloc, "completer1");
    defer s.deinit();
    try s.file("setup.py", "");
    try s.file("src/a.zig", "");
    try s.file("scripts/b.sh", "");

    var line = try @import("applib").LineEdit.init(alloc, "cd se");
    defer line.deinit(alloc);
    var c: pathcomplete.Completer = .{};
    defer c.deinit();

    // Only directories: `setup.py` doesn't count, so nothing matches.
    try testz.expectFalse(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "se", .dirs_only = true }));
    try testz.expectFalse(c.isOpen());

    // `s` lists both directories without changing the line (they share
    // nothing past it); narrowing to `sr` re-lists one, then no segment
    // closes it.
    try line.setText(alloc, "cd s");
    try testz.expectFalse(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "s", .dirs_only = true }));
    try testz.expectEqual(c.menu.?.count(), 2);
    try c.resync(alloc, io, .{ .seg_start = 3, .dir = s.path, .prefix = "sr", .dirs_only = true });
    try testz.expectEqual(c.menu.?.count(), 1);
    try c.resync(alloc, io, null);
    try testz.expectFalse(c.isOpen());

    // One match is filled in outright.
    try testz.expectTrue(try c.complete(alloc, io, &line, .{ .seg_start = 3, .dir = s.path, .prefix = "sc", .dirs_only = true }));
    try testz.expectEqualStr(line.text(), "cd scripts/");
}
