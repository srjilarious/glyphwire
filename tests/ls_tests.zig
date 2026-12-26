// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");

// glyphwire-ls is an executable (no importable module), but its pure
// helpers are gathered into the `ls_support` module (see build.zig)
// precisely so they can be exercised here.
const gridlayout = @import("applib").gridlayout;
const lsfmt = @import("applib").format;
const lsicons = @import("applib").icons;
const lsentries = @import("applib").entries;
const lsconfig = @import("ls_support").config;
const listargs = @import("ls_support").listargs;

const small_opts: gridlayout.Options = .{ .icon_cols = 2, .block_rows = 1 };

// ─── gridlayout.compute ─────────────────────────────────────────────────

pub fn computeNarrowLayerIsSingleColumnTest(_: std.Io, _: std.mem.Allocator) !void {
    // block_cols = 2 + clamp(12,8,40) + 2 = 16; a 20-wide layer holds one.
    const grid = gridlayout.compute(10, 12, 20, small_opts);
    try testz.expectEqual(grid.cols, 1);
    try testz.expectEqual(grid.rows, 10);
    try testz.expectEqual(grid.block_cols, 16);
    try testz.expectEqual(grid.name_cols, 12);
}

pub fn computeWideLayerPacksAndTightensColumnsTest(_: std.Io, _: std.mem.Allocator) !void {
    // block_cols = 2 + 8 + 2 = 12; (100+2)/12 = 8 columns would fit, but
    // 10 entries over 8 columns is really 2 rows, and 10 over 2 rows is
    // 5 columns -- no empty trailing column, same shape `ls -C` gives.
    const grid = gridlayout.compute(10, 8, 100, small_opts);
    try testz.expectEqual(grid.block_cols, 12);
    try testz.expectEqual(grid.rows, 2);
    try testz.expectEqual(grid.cols, 5);
}

pub fn computeTightensAwayEmptyTrailingColumnTest(_: std.Io, _: std.mem.Allocator) !void {
    // (50+2)/12 = 4 columns fit, but 5 entries over 4 columns is 2 rows,
    // and 5 over 2 rows is 3 columns.
    const grid = gridlayout.compute(5, 8, 50, small_opts);
    try testz.expectEqual(grid.rows, 2);
    try testz.expectEqual(grid.cols, 3);
}

pub fn computeColumnMajorSlotMappingTest(_: std.Io, _: std.mem.Allocator) !void {
    const grid = gridlayout.compute(10, 8, 100, small_opts); // 5 cols x 2 rows
    // Entries run down the first column, then the second, ...
    try testz.expectEqual(grid.slot(0).row, 0);
    try testz.expectEqual(grid.slot(0).col, 0);
    try testz.expectEqual(grid.slot(1).row, 1);
    try testz.expectEqual(grid.slot(1).col, 0);
    try testz.expectEqual(grid.slot(2).row, 0);
    try testz.expectEqual(grid.slot(2).col, 1);
    try testz.expectEqual(grid.slot(9).row, 1);
    try testz.expectEqual(grid.slot(9).col, 4);
}

pub fn computeClampsNameWidthToMaxTest(_: std.Io, _: std.mem.Allocator) !void {
    const grid = gridlayout.compute(3, 100, 400, .{ .icon_cols = 1, .block_rows = 1 });
    try testz.expectEqual(grid.name_cols, 40);
}

pub fn computeClampsNameWidthToMinTest(_: std.Io, _: std.mem.Allocator) !void {
    const grid = gridlayout.compute(3, 2, 400, .{ .icon_cols = 1, .block_rows = 1 });
    try testz.expectEqual(grid.name_cols, 8);
}

pub fn computeCarriesLargeBlockRowsTest(_: std.Io, _: std.mem.Allocator) !void {
    const grid = gridlayout.compute(4, 10, 200, .{ .icon_cols = 4, .block_rows = 2 });
    try testz.expectEqual(grid.block_rows, 2);
}

pub fn computeNeverExceedsEntryCountColumnsTest(_: std.Io, _: std.mem.Allocator) !void {
    // A very wide layer with only 3 short entries: 3 columns, 1 row, no
    // phantom columns past the entries that exist.
    const grid = gridlayout.compute(3, 4, 1000, small_opts);
    try testz.expectEqual(grid.cols, 3);
    try testz.expectEqual(grid.rows, 1);
}

// ─── gridlayout.truncateToCols ──────────────────────────────────────────

pub fn truncateLeavesShortTextUntouchedTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    const out = gridlayout.truncateToCols(&buf, "short.txt", 20);
    try testz.expectEqualStr(out, "short.txt");
}

pub fn truncateCutsWithEllipsisTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    const out = gridlayout.truncateToCols(&buf, "abcdefghij", 5);
    try testz.expectEqualStr(out, "abcd\u{2026}");
    // Exactly `max_cols` codepoints wide (4 kept + the ellipsis).
    try testz.expectEqual(std.unicode.utf8CountCodepoints(out) catch 0, 5);
}

pub fn truncateZeroWidthIsEmptyTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    const out = gridlayout.truncateToCols(&buf, "anything", 0);
    try testz.expectEqual(out.len, 0);
}

pub fn truncateCountsCodepointsNotBytesTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    // 6 codepoints, each 2 bytes ("é" = U+00E9). Fits in 6, not in 5.
    const six = "éééééé";
    try testz.expectEqualStr(gridlayout.truncateToCols(&buf, six, 6), six);
    const out = gridlayout.truncateToCols(&buf, six, 5);
    try testz.expectEqual(std.unicode.utf8CountCodepoints(out) catch 0, 5);
    try testz.expectEqualStr(out, "éééé\u{2026}");
}

pub fn displayWidthCountsWideCodepointsAsTwoTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(gridlayout.displayWidth("abc"), @as(usize, 3));
    // "日本語" -- three wide CJK codepoints.
    try testz.expectEqual(gridlayout.displayWidth("\u{65E5}\u{672C}\u{8A9E}"), @as(usize, 6));
    // Mixed: "a世b" -> 1 + 2 + 1.
    try testz.expectEqual(gridlayout.displayWidth("a\u{4E16}b"), @as(usize, 4));
}

pub fn truncateCountsWideCodepointsAsTwoCellsTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    // "日本語ドキュメント" = 9 wide codepoints = 18 cells.
    const name = "\u{65E5}\u{672C}\u{8A9E}\u{30C9}\u{30AD}\u{30E5}\u{30E1}\u{30F3}\u{30C8}";
    // Fits when the budget is its full display width.
    try testz.expectEqualStr(gridlayout.truncateToCols(&buf, name, gridlayout.displayWidth(name)), name);
    // Budget 7: room for 3 wide chars (6 cells) + the 1-cell ellipsis.
    const out = gridlayout.truncateToCols(&buf, name, 7);
    try testz.expectEqualStr(out, "\u{65E5}\u{672C}\u{8A9E}\u{2026}");
    try testz.expectEqual(gridlayout.displayWidth(out), @as(usize, 7));
    // Budget 6: a wide char would overshoot 6-1=5, so only 2 fit (4 cells)
    // before the ellipsis -- a wide glyph is never split.
    const out6 = gridlayout.truncateToCols(&buf, name, 6);
    try testz.expectEqualStr(out6, "\u{65E5}\u{672C}\u{2026}");
}

// ─── lsfmt.formatSize ───────────────────────────────────────────────────

pub fn formatSizeRawIsExactByteCountTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [24]u8 = undefined;
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 0, true), "0");
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 1536, true), "1536");
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 18446744073709551615, true), "18446744073709551615");
}

pub fn formatSizeHumanBucketsTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [24]u8 = undefined;
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 512, false), " 512 B ");
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 1536, false), "  1.5 KB");
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 5 * 1024 * 1024, false), "  5.0 MB");
    try testz.expectEqualStr(lsfmt.formatSize(&buf, 3 * 1024 * 1024 * 1024, false), "  3.0 GB");
}

// ─── lsfmt.formatOwnerGroup ────────────────────────────────────────────

pub fn formatOwnerGroupJoinsWithColonTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(lsfmt.formatOwnerGroup(&buf, "jeffdw", "jeffdw"), "jeffdw:jeffdw");
    try testz.expectEqualStr(lsfmt.formatOwnerGroup(&buf, "root", "wheel"), "root:wheel");
    // A caller with no name for an id passes the decimal id through as-is.
    try testz.expectEqualStr(lsfmt.formatOwnerGroup(&buf, "1000", "1000"), "1000:1000");
}

pub fn formatOwnerGroupOverflowIsEmptyTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [4]u8 = undefined;
    // Too small to hold "a:bbbb" -- bufPrint fails, empty slice returned,
    // same shape formatSize/formatTimestamp use on overflow.
    try testz.expectEqual(lsfmt.formatOwnerGroup(&buf, "a", "bbbb").len, 0);
}

// ─── lsfmt.formatPermBits ──────────────────────────────────────────────

pub fn formatPermBitsRegularFileTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [10]u8 = undefined;
    // S_IFREG (type nibble 8) | 0o644
    try testz.expectEqualStr(lsfmt.formatPermBits(&buf, (8 << 12) | 0o644), "-rw-r--r--");
}

pub fn formatPermBitsDirectoryAndSymlinkTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [10]u8 = undefined;
    // S_IFDIR (type nibble 4) | 0o755
    try testz.expectEqualStr(lsfmt.formatPermBits(&buf, (4 << 12) | 0o755), "drwxr-xr-x");
    // S_IFLNK (type nibble 10) | 0o777
    try testz.expectEqualStr(lsfmt.formatPermBits(&buf, (10 << 12) | 0o777), "lrwxrwxrwx");
}

// ─── lsfmt.permTypeChar / formatPermTriad (the `-l` table's split cells) ─

pub fn permTypeCharMapsFileTypeNibbleTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(lsfmt.permTypeChar((8 << 12) | 0o644), @as(u8, '-'));
    try testz.expectEqual(lsfmt.permTypeChar((4 << 12) | 0o755), @as(u8, 'd'));
    try testz.expectEqual(lsfmt.permTypeChar((10 << 12) | 0o777), @as(u8, 'l'));
    try testz.expectEqual(lsfmt.permTypeChar((12 << 12) | 0o755), @as(u8, 's')); // socket
    try testz.expectEqual(lsfmt.permTypeChar((0 << 12) | 0o644), @as(u8, '?')); // unknown
}

pub fn formatPermTriadPicksTheRightBitGroupTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [3]u8 = undefined;
    // 0o750: user rwx, group r-x, other ---
    const mode: u16 = (8 << 12) | 0o750;
    try testz.expectEqualStr(lsfmt.formatPermTriad(&buf, mode, .user), "rwx");
    try testz.expectEqualStr(lsfmt.formatPermTriad(&buf, mode, .group), "r-x");
    try testz.expectEqualStr(lsfmt.formatPermTriad(&buf, mode, .other), "---");
    // The three triads laid end to end reproduce `formatPermBits`' tail.
    var full: [10]u8 = undefined;
    try testz.expectEqualStr(lsfmt.formatPermBits(&full, mode)[1..], "rwxr-x---");
}

// ─── lsfmt.formatTimestamp ─────────────────────────────────────────────

pub fn formatTimestampEpochAndNegativeTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [20]u8 = undefined;
    try testz.expectEqualStr(lsfmt.formatTimestamp(&buf, 0), "1970-01-01 00:00");
    // 2021-01-01 00:00:00 UTC
    try testz.expectEqualStr(lsfmt.formatTimestamp(&buf, 1609459200), "2021-01-01 00:00");
    // Negative (pre-epoch / unset) yields an empty string.
    try testz.expectEqual(lsfmt.formatTimestamp(&buf, -1).len, 0);
}

// ─── lsicons.iconForExtension ─────────────────────────────────────────────

pub fn iconForExtensionMapsKnownBucketsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(lsicons.iconForExtension("photo.png"), "file/image");
    try testz.expectEqualStr(lsicons.iconForExtension("song.flac"), "file/audio");
    try testz.expectEqualStr(lsicons.iconForExtension("clip.mkv"), "file/video");
    try testz.expectEqualStr(lsicons.iconForExtension("bundle.tar.gz"), "file/archive");
}

pub fn iconForExtensionMapsNewFileTypeBucketsTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(lsicons.iconForExtension("report.pdf"), "file/pdf");
    try testz.expectEqualStr(lsicons.iconForExtension("notes.docx"), "file/document");
    try testz.expectEqualStr(lsicons.iconForExtension("budget.xlsx"), "file/spreadsheet");
    try testz.expectEqualStr(lsicons.iconForExtension("data.csv"), "file/spreadsheet");
    try testz.expectEqualStr(lsicons.iconForExtension("deck.odp"), "file/presentation");
    try testz.expectEqualStr(lsicons.iconForExtension("config.toml"), "file/text");
    try testz.expectEqualStr(lsicons.iconForExtension("pkg.deb"), "file/package");
    try testz.expectEqualStr(lsicons.iconForExtension("pkg.rpm"), "file/package");
}

pub fn iconForExtensionMapsSourceFilesToDevLogosTest(_: std.Io, _: std.mem.Allocator) !void {
    // Source files now get their language's real Devicon logo (dev/*)
    // rather than the coarse file/code / file/text bucket.
    try testz.expectEqualStr(lsicons.iconForExtension("main.zig"), "dev/zig");
    try testz.expectEqualStr(lsicons.iconForExtension("build.zig.zon"), "dev/zig");
    try testz.expectEqualStr(lsicons.iconForExtension("build.py"), "dev/python");
    try testz.expectEqualStr(lsicons.iconForExtension("app.ex"), "dev/elixir");
    try testz.expectEqualStr(lsicons.iconForExtension("app.exs"), "dev/elixir");
    try testz.expectEqualStr(lsicons.iconForExtension("gen_server.erl"), "dev/erlang");
    try testz.expectEqualStr(lsicons.iconForExtension("main.go"), "dev/go");
    try testz.expectEqualStr(lsicons.iconForExtension("lib.rs"), "dev/rust");
    try testz.expectEqualStr(lsicons.iconForExtension("widget.cpp"), "dev/cpp");
    try testz.expectEqualStr(lsicons.iconForExtension("widget.hpp"), "dev/cpp");
    try testz.expectEqualStr(lsicons.iconForExtension("main.c"), "dev/c");
    try testz.expectEqualStr(lsicons.iconForExtension("app.tsx"), "dev/react");
    try testz.expectEqualStr(lsicons.iconForExtension("index.ts"), "dev/typescript");
    try testz.expectEqualStr(lsicons.iconForExtension("README.md"), "dev/markdown");
    try testz.expectEqualStr(lsicons.iconForExtension("index.html"), "dev/html5");
    try testz.expectEqualStr(lsicons.iconForExtension("style.css"), "dev/css3");
}

pub fn iconForFileNameMatchesWholeBasenamesTest(_: std.Io, _: std.mem.Allocator) !void {
    // Whole-name matches (no useful extension) resolve via iconForFileName,
    // which iconForEntry checks before the extension table.
    try testz.expectEqualStr(lsicons.iconForFileName("Dockerfile").?, "dev/docker");
    try testz.expectEqualStr(lsicons.iconForFileName("CMakeLists.txt").?, "dev/cmake");
    try testz.expectEqualStr(lsicons.iconForFileName(".gitignore").?, "dev/git");
    try testz.expectEqualStr(lsicons.iconForFileName("package.json").?, "dev/npm");
    try testz.expectEqualStr(lsicons.iconForFileName("go.mod").?, "dev/go");
    try testz.expectEqual(lsicons.iconForFileName("notes.txt"), null);
    try testz.expectEqual(lsicons.iconForFileName("main.zig"), null);
}

pub fn iconForDirNameMatchesToolDirectoriesTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(lsicons.iconForDirName(".vscode").?, "dev/vscode");
    try testz.expectEqualStr(lsicons.iconForDirName(".claude").?, "dev/claude");
    try testz.expectEqualStr(lsicons.iconForDirName(".git").?, "dev/git");
    try testz.expectEqualStr(lsicons.iconForDirName(".github").?, "dev/github");
    try testz.expectEqualStr(lsicons.iconForDirName("node_modules").?, "dev/nodejs");
    // An ordinary directory name has no special icon; the caller falls
    // back to "file/folder".
    try testz.expectEqual(lsicons.iconForDirName("src"), null);
    try testz.expectEqual(lsicons.iconForDirName("assets"), null);
}

pub fn iconForExtensionIsCaseInsensitiveTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(lsicons.iconForExtension("SCAN.PDF"), "file/pdf");
    try testz.expectEqualStr(lsicons.iconForExtension("Photo.JPG"), "file/image");
}

pub fn iconForExtensionShellScriptsAreCodeNotExecutableTest(_: std.Io, _: std.mem.Allocator) !void {
    // Shell scripts get the bash logo, not the "executable" (binary)
    // bucket; the real binaries stay on "executable".
    try testz.expectEqualStr(lsicons.iconForExtension("deploy.sh"), "dev/bash");
    try testz.expectEqualStr(lsicons.iconForExtension("run.bash"), "dev/bash");
    try testz.expectEqualStr(lsicons.iconForExtension("tool.exe"), "file/executable");
    try testz.expectEqualStr(lsicons.iconForExtension("blob.bin"), "file/executable");
}

pub fn iconForExtensionFallsBackToFileTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(lsicons.iconForExtension("mystery.qwerty"), "file/file");
    try testz.expectEqualStr(lsicons.iconForExtension("NOEXTENSION"), "file/file");
    try testz.expectEqualStr(lsicons.iconForExtension(""), "file/file");
}

// ─── ls.conf.lua parsing (ls/config.zig) ───────────────────────────────────

pub fn lsConfigDefaultsWhenEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = lsconfig.load(alloc, "");
    defer r.deinit(alloc);
    try testz.expectTrue(r.err == null);
    try testz.expectEqual(r.config.large_icon_px, @as(u32, 32));
    try testz.expectEqual(r.config.small_icon_px, @as(u32, 16));
}

pub fn lsConfigReadsIconSizesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = lsconfig.load(alloc, "config = { large_icon_px = 64, small_icon_px = 20 }");
    defer r.deinit(alloc);
    try testz.expectTrue(r.err == null);
    try testz.expectEqual(r.config.large_icon_px, @as(u32, 64));
    try testz.expectEqual(r.config.small_icon_px, @as(u32, 20));
}

pub fn lsConfigClampsOutOfRangeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = lsconfig.load(alloc, "config = { large_icon_px = 9000, small_icon_px = 1 }");
    defer r.deinit(alloc);
    try testz.expectEqual(r.config.large_icon_px, lsconfig.icon_px_max);
    try testz.expectEqual(r.config.small_icon_px, lsconfig.icon_px_min);
}

pub fn lsConfigIgnoresWrongTypesAndUnknownKeysTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = lsconfig.load(alloc,
        \\config = { large_icon_px = "big", nonsense = true, small_icon_px = 22 }
    );
    defer r.deinit(alloc);
    try testz.expectTrue(r.err == null);
    // The bad key keeps its default; the good one still applies.
    try testz.expectEqual(r.config.large_icon_px, @as(u32, 32));
    try testz.expectEqual(r.config.small_icon_px, @as(u32, 22));
}

pub fn lsConfigSurfacesLuaErrorButKeepsDefaultsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = lsconfig.load(alloc, "this is not lua !!!");
    defer r.deinit(alloc);
    try testz.expectTrue(r.err != null);
    try testz.expectEqual(r.config.large_icon_px, @as(u32, 32));
}

// ─── entries.fileUri ────────────────────────────────────────────────────

/// Unreserved bytes and `/` pass through; a space, `#`, `%` and each byte
/// of a non-ASCII name are percent-encoded, upper-case hex.
pub fn fileUriPercentEncodesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const uri = try lsentries.fileUri(alloc, "/home/me/My Song #1 100%_ü.mp3");
    defer alloc.free(uri);
    try testz.expectEqualStr(uri, "file:///home/me/My%20Song%20%231%20100%25_%C3%BC.mp3");
}

// ─── listargs / list_args metadata ──────────────────────────────────────

pub fn listArgsAlwaysNameTheIconSizeTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [listargs.max][]const u8 = undefined;
    const plain = listargs.args(.{ .hidden = false, .long = false, .large = true, .raw_bytes = false }, &buf);
    try testz.expectEqual(plain.len, 1);
    try testz.expectEqualStr(plain[0], "-L");

    const all = listargs.args(.{ .hidden = true, .long = true, .large = false, .raw_bytes = true }, &buf);
    try testz.expectEqual(all.len, 4);
    try testz.expectEqualStr(all[0], "-a");
    try testz.expectEqualStr(all[1], "-l");
    try testz.expectEqualStr(all[2], "-S");
    try testz.expectEqualStr(all[3], "--bytes");
}

/// A directory carries `list_args`; a file never does, and null leaves
/// the key out.
pub fn entryMetadataCarriesListArgsOnDirectoriesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const dir: lsentries.FileEntry = .{ .name = "src", .kind = .directory, .link_target = null, .abs_path = "/p/src" };
    const file: lsentries.FileEntry = .{ .name = "a.txt", .kind = .file, .link_target = null, .abs_path = "/p/a.txt" };
    const args = [_][]const u8{ "-a", "-S" };

    const d = try lsentries.entryMetadataJson(alloc, dir, &args);
    defer alloc.free(d);
    try testz.expectEqualStr(d, "{\"kind\":\"directory\",\"path\":\"/p/src\",\"symlink\":false,\"list_args\":[\"-a\",\"-S\"]}");

    const bare = try lsentries.entryMetadataJson(alloc, dir, null);
    defer alloc.free(bare);
    try testz.expectEqualStr(bare, "{\"kind\":\"directory\",\"path\":\"/p/src\",\"symlink\":false}");

    const f = try lsentries.entryMetadataJson(alloc, file, &args);
    defer alloc.free(f);
    try testz.expectTrue(std.mem.indexOf(u8, f, "list_args") == null);
}

/// `--git` / `--no-git` ride along only when one was given; null leaves
/// the next listing to `ls.conf.lua`.
pub fn listArgsCarryGitOnlyWhenGivenTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [listargs.max][]const u8 = undefined;
    const unset = listargs.args(.{ .hidden = false, .long = false, .large = true, .raw_bytes = false }, &buf);
    try testz.expectEqual(unset.len, 1);

    const off = listargs.args(.{ .hidden = true, .long = true, .large = false, .raw_bytes = true, .git = false }, &buf);
    try testz.expectEqual(off.len, 5);
    try testz.expectEqualStr(off[4], "--no-git");

    const on = listargs.args(.{ .hidden = false, .long = false, .large = true, .raw_bytes = false, .git = true }, &buf);
    try testz.expectEqualStr(on[1], "--git");
}

/// `--tree` and its depth ride along, the depth as one word.
pub fn listArgsCarryTreeTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [listargs.max][]const u8 = undefined;
    const got = listargs.args(.{ .hidden = true, .long = true, .large = true, .raw_bytes = true, .git = true, .tree = true, .ignored = true, .depth_flag = "--depth=2" }, &buf);
    try testz.expectEqual(got.len, listargs.max);
    try testz.expectEqualStr(got[5], "--tree");
    try testz.expectEqualStr(got[6], "-g");
    try testz.expectEqualStr(got[7], "--depth=2");
}

// ─── ls.conf.lua git keys ───────────────────────────────────────────────

pub fn lsConfigGitDefaultsAndOverridesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = lsconfig.load(alloc, "");
    defer d.deinit(alloc);
    try testz.expectTrue(d.config.git);
    try testz.expectEqual(d.config.git_timeout_ms, @as(u32, 250));

    var r = lsconfig.load(alloc, "config = { git = false, git_timeout_ms = 99999 }");
    defer r.deinit(alloc);
    try testz.expectFalse(r.config.git);
    try testz.expectEqual(r.config.git_timeout_ms, lsconfig.git_timeout_max);
}

/// Only a tree hides what git ignores by default, and names follow the
/// window's setting until the file has its own.
pub fn lsConfigIgnoredAndNamesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var d = lsconfig.load(alloc, "");
    defer d.deinit(alloc);
    try testz.expectTrue(d.config.show_ignored);
    try testz.expectFalse(d.config.tree_show_ignored);
    try testz.expectTrue(d.config.name_ellipsis == null);

    var r = lsconfig.load(alloc, "config = { show_ignored = false, tree_show_ignored = true, name_ellipsis = 'end' }");
    defer r.deinit(alloc);
    try testz.expectFalse(r.config.show_ignored);
    try testz.expectTrue(r.config.tree_show_ignored);
    try testz.expectTrue(r.config.name_ellipsis.? == .end);
}

/// `-G` is carried as given; without a flag nothing is, so the listing
/// follows `ls.conf.lua`.
pub fn listArgsCarryIgnoredOnlyWhenGivenTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [listargs.max][]const u8 = undefined;
    const base: listargs.Display = .{ .hidden = false, .long = false, .large = false, .raw_bytes = false };
    try testz.expectEqual(listargs.args(base, &buf).len, 1);
    var off = base;
    off.ignored = false;
    try testz.expectEqualStr(listargs.args(off, &buf)[1], "-G");
}

// ─── names.fitAs ────────────────────────────────────────────────────────

const file_names = @import("applib").names;

fn expectFit(text: []const u8, cols: usize, mode: file_names.Ellipsis, want: []const u8) !void {
    var buf: [128]u8 = undefined;
    try testz.expectEqualStr(file_names.fitAs(&buf, text, cols, mode), want);
}

pub fn namesFitCutsTheMiddleOrTheEndTest(_: std.Io, _: std.mem.Allocator) !void {
    try expectFit("short.txt", 9, .middle, "short.txt");
    try expectFit("abcdefghij.mkv", 9, .middle, "abcd\u{2026}.mkv");
    try expectFit("abcdefghij.mkv", 9, .end, "abcdefgh\u{2026}");
    try expectFit("abcdef", 1, .middle, "\u{2026}");
    try expectFit("abcdef", 0, .middle, "");
}

/// A path keeps its last name whole when that leaves room for a start.
pub fn namesFitKeepsAPathsLastNameTest(_: std.Io, _: std.mem.Allocator) !void {
    try expectFit("/media/video/shows/movie-1.mkv", 17, .middle, "/med\u{2026}/movie-1.mkv");
    try expectFit("src/some/deep/folder/", 13, .middle, "src/\u{2026}/folder/");
    // Too long to keep whole: both ends, as for any name.
    try expectFit("a/bcdefghijklmnopqrstuvwxyz", 9, .middle, "a/bc\u{2026}wxyz");
}

/// Wide characters are never split, and the result never runs over.
pub fn namesFitNeverSplitsWideCharactersTest(_: std.Io, _: std.mem.Allocator) !void {
    try expectFit("漢字漢字漢字", 8, .middle, "漢字\u{2026}字");
    var buf: [64]u8 = undefined;
    for (1..12) |cols| {
        const out = file_names.fitAs(&buf, "漢字漢字漢字", cols, .middle);
        try testz.expectTrue(@import("glyphwire").stringWidth(out) <= cols);
    }
}

// ─── gitstatus.parse ────────────────────────────────────────────────────

const gitstatus = @import("ls_support").gitstatus;

/// Porcelain v2 records, NUL-separated as `-z` writes them, for a listing
/// of the working tree's top.
const porcelain_top =
    "1 .M N... 100644 100644 100644 aaaa bbbb build.zig\x00" ++
    "1 M. N... 100644 100644 100644 aaaa bbbb staged.zig\x00" ++
    "1 MM N... 100644 100644 100644 aaaa bbbb both.zig\x00" ++
    "2 R. N... 100644 100644 100644 aaaa bbbb R100 new name.zig\x00old.zig\x00" ++
    "u UU N... 100644 100644 100644 100644 aaaa bbbb cccc merge.zig\x00" ++
    "? notes.md\x00" ++
    "! zig-out/\x00" ++
    "! src/gen.zig\x00" ++
    "1 .M N... 100644 100644 100644 aaaa bbbb src/a.zig\x00" ++
    "? src/new.zig\x00" ++
    "? docs/draft.md\x00" ++
    "u AA N... 100644 100644 100644 100644 aaaa bbbb cccc deep/x/y.zig\x00";

pub fn gitParseDirectStatesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, porcelain_top, "");
    defer m.deinit(alloc);
    try testz.expectEqual(m.get("build.zig"), .modified);
    try testz.expectEqual(m.get("staged.zig"), .staged);
    // Staged and then changed again: the working tree wins.
    try testz.expectEqual(m.get("both.zig"), .modified);
    // A path with a space, and the rename's old path is not an entry.
    try testz.expectEqual(m.get("new name.zig"), .renamed);
    try testz.expectEqual(m.get("old.zig"), .none);
    try testz.expectEqual(m.get("merge.zig"), .conflict);
    try testz.expectEqual(m.get("notes.md"), .untracked);
    // An ignored directory comes with a trailing `/`.
    try testz.expectEqual(m.get("zig-out"), .ignored);
    try testz.expectEqual(m.get("clean.zig"), .none);
}

/// A directory shows the worst state below it, and ignored files inside
/// a tracked directory don't make it ignored.
pub fn gitParseRollsUpDirectoriesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, porcelain_top, "");
    defer m.deinit(alloc);
    try testz.expectEqual(m.get("src"), .modified);
    try testz.expectEqual(m.get("docs"), .untracked);
    try testz.expectEqual(m.get("deep"), .conflict);
}

/// Listing a subdirectory keeps only its children, by their own names.
pub fn gitParseSubdirectoryPrefixTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, porcelain_top, "src/");
    defer m.deinit(alloc);
    try testz.expectEqual(m.get("a.zig"), .modified);
    try testz.expectEqual(m.get("new.zig"), .untracked);
    try testz.expectEqual(m.get("gen.zig"), .ignored);
    try testz.expectEqual(m.get("build.zig"), .none);

    var deep = try gitstatus.parse(alloc, porcelain_top, "deep/");
    defer deep.deinit(alloc);
    try testz.expectEqual(deep.get("x"), .conflict);
}

/// Inside an untracked or ignored directory git names only that
/// directory; every child listed shares its state.
pub fn gitParseInsideReportedDirectoryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, "! zig-out/\x00", "zig-out/bin/");
    defer m.deinit(alloc);
    try testz.expectEqual(m.get("gw-ls"), .ignored);

    var same = try gitstatus.parse(alloc, "? scratch/\x00", "scratch/");
    defer same.deinit(alloc);
    try testz.expectEqual(same.get("anything"), .untracked);
}

/// Deletions, NUL-separated: unstaged (`rm`), staged (`git rm`), a
/// whole directory gone, a directory with one file gone and the rest
/// still there, a deleted dotfile, and a file `git rm --cached` dropped
/// but left on disk.
const porcelain_deleted =
    "1 .D N... 100644 100644 000000 aaaa aaaa gone.txt\x00" ++
    "1 D. N... 100644 000000 000000 aaaa 0000 staged-gone.txt\x00" ++
    "1 .D N... 100644 100644 000000 aaaa aaaa olddir/a.txt\x00" ++
    "1 D. N... 100644 000000 000000 aaaa 0000 olddir/b.txt\x00" ++
    "1 .D N... 100644 100644 000000 aaaa aaaa partial/c.txt\x00" ++
    "1 .D N... 100644 100644 000000 aaaa aaaa .hidden\x00" ++
    "1 D. N... 100644 000000 000000 aaaa 0000 kept.txt\x00" ++
    "? kept.txt\x00";

fn diskEntry(name: []const u8) lsentries.FileEntry {
    return .{ .name = name, .kind = .file, .link_target = null, .abs_path = "" };
}


/// A deleted name keeps its deleted state for listing it; one that's on
/// disk after all reads as a change (a directory with a file gone from
/// it is modified, a `git rm --cached` file staged). Unstaged beats
/// staged on a directory with both inside.
pub fn gitParseDeletedStatesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, porcelain_deleted, "");
    defer m.deinit(alloc);
    try testz.expectEqual(m.deletedState("gone.txt"), .deleted);
    try testz.expectEqual(m.deletedState("staged-gone.txt"), .deleted_staged);
    try testz.expectEqual(m.deletedState("olddir"), .deleted);
    try testz.expectEqual(m.get("partial"), .modified);
    try testz.expectEqual(m.get("kept.txt"), .staged);
    try testz.expectEqualStr(gitstatus.State.deleted.mark().?, "✗");
    try testz.expectEqualStr(gitstatus.State.deleted_staged.mark().?, "✗");
}

/// `deletedEntries` lists what git says is deleted and the disk lacks:
/// files and whole directories, dotfiles only when asked, never a name
/// the listing already has.
pub fn gitDeletedEntriesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, porcelain_deleted, "");
    defer m.deinit(alloc);
    const on_disk = [_]lsentries.FileEntry{ diskEntry("partial"), diskEntry("kept.txt") };

    const gone = try m.deletedEntries(alloc, &on_disk, "/repo", false);
    defer lsentries.freeEntries(alloc, gone);
    lsentries.sortEntries(gone);
    try testz.expectEqual(gone.len, 3);
    try testz.expectEqualStr(gone[0].name, "gone.txt");
    try testz.expectEqual(gone[0].kind, .file);
    try testz.expectTrue(gone[0].deleted);
    try testz.expectEqualStr(gone[0].abs_path, "/repo/gone.txt");
    try testz.expectEqualStr(gone[1].name, "olddir");
    try testz.expectEqual(gone[1].kind, .directory);
    try testz.expectEqualStr(gone[2].name, "staged-gone.txt");

    const with_hidden = try m.deletedEntries(alloc, &on_disk, "/repo", true);
    defer lsentries.freeEntries(alloc, with_hidden);
    try testz.expectEqual(with_hidden.len, 4);
}

/// A deleted entry's metadata says `deleted`, so gw-shell's Enter opens
/// nothing by default, and keeps the path to copy.
pub fn deletedEntryMetadataTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var e = diskEntry("gone.txt");
    e.abs_path = "/repo/gone.txt";
    e.deleted = true;
    const json = try lsentries.entryMetadataJson(alloc, e, null);
    defer alloc.free(json);
    try testz.expectEqualStr(json, "{\"kind\":\"deleted\",\"path\":\"/repo/gone.txt\",\"was\":\"file\"}");
}

pub fn gitParseSkipsMalformedRecordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.parse(alloc, "# branch.oid abc\x001 .M\x00?\x00zz\x00? ok.txt\x00", "");
    defer m.deinit(alloc);
    try testz.expectEqual(m.map.count(), 1);
    try testz.expectEqual(m.get("ok.txt"), .untracked);
}

pub fn gitPrefixOfTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    try testz.expectEqualStr(gitstatus.prefixOf(&buf, "/r", "/r").?, "");
    try testz.expectEqualStr(gitstatus.prefixOf(&buf, "/r", "/r/a/b").?, "a/b/");
    try testz.expectEqualStr(gitstatus.prefixOf(&buf, "/", "/etc").?, "etc/");
}

/// `findTop` refuses a path inside `.git`, where status means nothing.
pub fn gitFindTopRefusesGitDirTest(io: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(gitstatus.findTop(io, "/nowhere/.git/objects") == null);
}

// ─── gitstatus: an untrusted repository's config (review S8) ────────────

fn scanNames(arena: std.mem.Allocator, text: []const u8) !?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (!try gitstatus.scanConfig(arena, text, &names)) return null;
    return names.items;
}

/// Every way of writing a filter section is found, so none is left to
/// run: quoted, escaped, the old dotted spelling, indented, and a `]`
/// inside the quoted name.
pub fn gitScanConfigFindsFiltersTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const names = (try scanNames(arena,
        \\[core]
        \\    fsmonitor = "touch /tmp/x"
        \\[filter "evil"]
        \\    clean = "sh -c 'id'"
        \\  [Filter "a\"b"]
        \\[filter.Old]
        \\[filter "x]"]
        \\[remote "origin"]
    )).?;
    try testz.expectEqual(names.len, 4);
    try testz.expectEqualStr(names[0], "evil");
    try testz.expectEqualStr(names[1], "a\"b");
    try testz.expectEqualStr(names[2], "old");
    try testz.expectEqualStr(names[3], "x]");
}

/// A config that pulls in another file, names a filter `-c` can't carry,
/// or has a header git wouldn't parse refuses the repository.
pub fn gitScanConfigRefusesWhatItCantJudgeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testz.expectTrue((try scanNames(arena, "[include]\n\tpath = ../evil\n")) == null);
    try testz.expectTrue((try scanNames(arena, "[includeIf \"gitdir:/\"]\n\tpath = x\n")) == null);
    try testz.expectTrue((try scanNames(arena, "[filter \"a=b\"]\n")) == null);
    try testz.expectTrue((try scanNames(arena, "[filter \"unterminated]\n")) == null);
    try testz.expectEqual((try scanNames(arena, "[core]\n\tbare = false\n")).?.len, 0);
}

pub fn gitParseGitFileTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(gitstatus.parseGitFile("gitdir: /r/.git/worktrees/x\n").?, "/r/.git/worktrees/x");
    try testz.expectEqualStr(gitstatus.parseGitFile("gitdir: ../.git/modules/m").?, "../.git/modules/m");
    try testz.expectTrue(gitstatus.parseGitFile("ref: refs/heads/main\n") == null);
    try testz.expectTrue(gitstatus.parseGitFile("gitdir:   \n") == null);
}

fn argIndex(argv: []const []const u8, want: []const u8) ?usize {
    for (argv, 0..) |a, i| if (std.mem.eql(u8, a, want)) return i;
    return null;
}

/// The command line carries every guard the module doc lists, with the
/// repository's filters blanked before `status`, where `-c` is read.
pub fn gitStatusArgvGuardsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const argv = try gitstatus.statusArgv(arena_state.allocator(), .{
        .git_dir = "/r/.git",
        .work_tree = "/r",
        .dir = "src",
        .filters = &.{"evil"},
        .pathspecs = &.{"."},
    });
    const status = argIndex(argv, "status").?;
    for ([_][]const u8{
        "core.fsmonitor=false",
        "--git-dir=/r/.git",
        "--work-tree=/r",
        "filter.evil.clean=",
        "filter.evil.smudge=",
        "filter.evil.process=",
    }) |want| {
        try testz.expectTrue(argIndex(argv, want).? < status);
    }
    try testz.expectTrue(argIndex(argv, "--ignore-submodules=all").? > status);
    try testz.expectEqualStr(argv[argv.len - 1], ".");
}

/// `PathMarks` keeps full paths: directories roll up at every level, and
/// what is below a directory git reported whole shares its state.
pub fn gitPathMarksTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try gitstatus.PathMarks.parse(alloc, porcelain_top);
    defer m.deinit();
    try testz.expectEqual(m.get("build.zig"), .modified);
    try testz.expectEqual(m.get("src"), .modified);
    try testz.expectEqual(m.get("src/a.zig"), .modified);
    try testz.expectEqual(m.get("src/gen.zig"), .ignored);
    try testz.expectEqual(m.get("src/clean.zig"), .none);
    try testz.expectEqual(m.get("deep/x"), .conflict);
    try testz.expectEqual(m.get("zig-out"), .ignored);
    try testz.expectEqual(m.get("zig-out/bin/gw-ls"), .ignored);
}

// ─── tree ───────────────────────────────────────────────────────────────

const tree = @import("ls_support").tree;

/// Files made under a throwaway directory, and the tree of `operands`
/// (paths below it) as indented lines.
fn expectTree(io: std.Io, alloc: std.mem.Allocator, operands: []const tree.Operand, opts: tree.Options, want: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const root = try std.fmt.allocPrint(arena, "ls-tree-test-{d}", .{std.Thread.getCurrentId()});
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    for ([_][]const u8{ "top.mkv", "a/one.mkv", "a/one.txt", "a/deep/two.mkv", "b/three.mkv", "out/gen.o", ".hid/x" }) |name| {
        const path = try std.fs.path.join(arena, &.{ root, name });
        try cwd.createDirPath(io, std.fs.path.dirname(path).?);
        try cwd.writeFile(io, .{ .sub_path = path, .data = "" });
    }
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, ".gitignore" }), .data = "out/\n" });
    try cwd.symLink(io, "../a", try std.fs.path.join(arena, &.{ root, "b/up" }), .{});

    const placed = try arena.alloc(tree.Operand, operands.len);
    for (operands, placed) |op, *p| p.* = .{ .path = try std.fs.path.join(arena, &.{ root, op.path }), .is_dir = op.is_dir };
    const built = try tree.build(io, arena, placed, opts);

    var out: std.ArrayList(u8) = .empty;
    for (built.roots) |node| {
        try testz.expectTrue(std.fs.path.isAbsolute(node.entry.abs_path));
        try printNode(arena, &out, node, 0);
    }
    if (built.hidden_files + built.hidden_dirs > 0) try out.print(arena, "hid {d} {d}\n", .{ built.hidden_files, built.hidden_dirs });
    if (built.truncated) try out.appendSlice(arena, "...\n");
    const got = try std.mem.replaceOwned(u8, arena, out.items, root, "R");
    try testz.expectEqualStr(want, got);
}

fn printNode(arena: std.mem.Allocator, out: *std.ArrayList(u8), node: *const tree.Node, depth: usize) !void {
    try out.appendNTimes(arena, ' ', depth);
    try out.appendSlice(arena, node.label);
    try out.append(arena, '\n');
    for (node.children.values()) |child| try printNode(arena, out, child, depth + 1);
}

/// Matched files come under their directories, without what else is there;
/// the directories they all share are one row.
pub fn treeOfFilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    try expectTree(io, alloc, &.{
        .{ .path = "b/three.mkv", .is_dir = false },
        .{ .path = "a/one.mkv", .is_dir = false },
        .{ .path = "a/deep/two.mkv", .is_dir = false },
    }, .{}, "R\n a\n  deep\n   two.mkv\n  one.mkv\n b\n  three.mkv\n");
    try expectTree(io, alloc, &.{.{ .path = "a/deep/two.mkv", .is_dir = false }}, .{}, "R/a/deep\n two.mkv\n");
}

/// A directory is listed whole, except what `.gitignore` names (counted),
/// dotfiles, and through symlinks.
pub fn treeOfDirectoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const all: []const tree.Operand = &.{.{ .path = "", .is_dir = true }};
    try expectTree(io, alloc, all, .{}, "R\n a\n  deep\n   two.mkv\n  one.mkv\n  one.txt\n b\n  three.mkv\n  up\n top.mkv\nhid 0 1\n");
    try expectTree(io, alloc, all, .{ .depth = 1 }, "R\n a\n b\n top.mkv\nhid 0 1\n");
    try expectTree(io, alloc, all, .{ .depth = 2, .show_ignored = true }, "R\n a\n  deep\n  one.mkv\n  one.txt\n b\n  three.mkv\n  up\n out\n  gen.o\n top.mkv\n");
    try expectTree(io, alloc, all, .{ .max_entries = 3 }, "R\n a\n b\n...\n");
}

/// Naming an ignored directory opens it, also inside a directory that is
/// listed as well.
pub fn treeOpensNamedDirectoriesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    try expectTree(io, alloc, &.{.{ .path = "out", .is_dir = true }}, .{}, "R/out\n gen.o\n");
    try expectTree(io, alloc, &.{
        .{ .path = "", .is_dir = true },
        .{ .path = "out", .is_dir = true },
    }, .{ .depth = 1 }, "R\n a\n b\n out\n  gen.o\n top.mkv\n");
}

/// Paths a wildcard matched inside an ignored directory are left out and
/// counted, here by the `.gitignore` alone (`PathGit` never started). One
/// path on its own is shown.
pub fn treeLeavesOutIgnoredOperandsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const root = try std.fmt.allocPrint(arena, "ls-ignored-test-{d}", .{std.Thread.getCurrentId()});
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    // Its own repository, as far as finding the top goes.
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ root, ".git" }));
    const operands = try arena.alloc(tree.Operand, 3);
    for ([_][]const u8{ "a/one.md", "out/deep/two.md", "sub/out/three.md" }, operands) |name, *op| {
        op.* = .{ .path = try std.fs.path.join(arena, &.{ root, name }), .is_dir = false };
        try cwd.createDirPath(io, std.fs.path.dirname(op.path).?);
        try cwd.writeFile(io, .{ .sub_path = op.path, .data = "" });
    }
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, ".gitignore" }), .data = "out/\n" });

    var git: @import("ls_support").pathgit.PathGit = .init(io, alloc, arena);
    defer git.deinit();
    for (operands) |op| try git.add(op.path, false);

    const built = try tree.build(io, arena, operands, .{ .git = &git });
    try testz.expectEqual(built.hidden_files, 2);
    try testz.expectEqual(built.roots.len, 1);
    try testz.expectEqual(built.roots[0].children.count(), 1);
    try testz.expectEqualStr("one.md", built.roots[0].children.keys()[0]);

    const all = try tree.build(io, arena, operands, .{ .git = &git, .show_ignored = true });
    try testz.expectEqual(all.hidden_files, 0);
    try testz.expectEqual(all.roots[0].children.count(), 3);

    const one = try tree.build(io, arena, operands[1..2], .{ .git = &git });
    try testz.expectEqual(one.hidden_files, 0);
    try testz.expectEqual(one.roots.len, 1);
}
