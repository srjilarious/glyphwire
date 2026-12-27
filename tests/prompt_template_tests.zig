// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");

// The prompt template engine is pure, so it lives in `shell_support` (see
// build.zig) and is exercised here directly -- no running shell, no Lua.
const pt = @import("shell_support").prompt_template;

// ─── helpers ──────────────────────────────────────────────────────────

/// Renders `template` against `data` and flattens the op list to a string:
/// text runs verbatim, an icon op as `[icon:NAME]`. Owned by `alloc`.
fn flatten(alloc: std.mem.Allocator, template: []const u8, data: pt.Data) ![]u8 {
    var r = try pt.render(alloc, template, data);
    defer r.deinit();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (r.ops) |op| switch (op) {
        .text => |t| try out.appendSlice(alloc, t),
        .icon => |name| {
            try out.appendSlice(alloc, "[icon:");
            try out.appendSlice(alloc, name);
            try out.append(alloc, ']');
        },
    };
    return out.toOwnedSlice(alloc);
}

// ─── literals & escapes ──────────────────────────────────────────────

pub fn literalTextPassesThroughTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "hello > ", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("hello > ", s);
}

pub fn backslashEscapesAreUnescapedTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a\\nb\\tc\\\\d", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("a\nb\tc\\d", s);
}

pub fn unknownBackslashKeepsBothBytesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a\\qb", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("a\\qb", s);
}

pub fn doubledBracesAreLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{{cwd}}", .{ .cwd = "/x" });
    defer alloc.free(s);
    try testz.expectEqualStr("{cwd}", s);
}

pub fn unterminatedBraceIsLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a { b", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("a { b", s);
}

pub fn unknownTokenIsLeftVerbatimTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "x {bogus} y", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("x {bogus} y", s);
}

// ─── field substitution ──────────────────────────────────────────────

pub fn fieldsSubstituteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{user}@{host}:{cwd}$ ", .{
        .user = "jeff",
        .host = "box",
        .cwd = "~/code",
        .cwd_full = "/home/jeff/code",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("jeff@box:~/code$ ", s);
}

pub fn cwdFullIsAbsoluteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{cwd_full}", .{ .cwd = "~/code", .cwd_full = "/home/jeff/code" });
    defer alloc.free(s);
    try testz.expectEqualStr("/home/jeff/code", s);
}

pub fn missingFieldRendersEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "[{host}]", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("[]", s);
}

pub fn adjacentTextIsOneOpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "{user} {cwd} ", .{ .user = "a", .cwd = "b" });
    defer r.deinit();
    try testz.expectEqual(r.ops.len, 1);
    try testz.expectEqualStr("a b ", r.ops[0].text);
}

// ─── icons ────────────────────────────────────────────────────────────

pub fn iconBecomesItsOwnOpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "{icon:distro/arch} {cwd}", .{ .cwd = "~" });
    defer r.deinit();
    try testz.expectEqual(r.ops.len, 2);
    try testz.expectEqualStr("distro/arch", r.ops[0].icon);
    try testz.expectEqualStr(" ~", r.ops[1].text);
}

pub fn iconWithEmptyNameIsLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{icon:}", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("{icon:}", s);
}

// ─── {exit} / {exit_code} ────────────────────────────────────────────

pub fn exitIsEmptyOnSuccessTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{exit}b", .{
        .have_status = true,
        .last_status = 0,
        .exit_section = " [{exit_code}]",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn exitIsEmptyBeforeAnyCommandTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{exit}b", .{
        .have_status = false,
        .last_status = 3,
        .exit_section = " [{exit_code}]",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn exitRendersSectionOnNonZeroTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{exit}b", .{
        .have_status = true,
        .last_status = 2,
        .exit_section = " [{exit_code}]",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("a [2]b", s);
}

pub fn exitSectionCanCarryAnIconTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "{exit}", .{
        .have_status = true,
        .last_status = 1,
        .exit_section = "{icon:distro/arch} {exit_code}",
    });
    defer r.deinit();
    try testz.expectEqual(r.ops.len, 2);
    try testz.expectEqualStr("distro/arch", r.ops[0].icon);
    try testz.expectEqualStr(" 1", r.ops[1].text);
}

pub fn exitWithNoSectionIsEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{exit}b", .{ .have_status = true, .last_status = 5 });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn exitSectionSelfReferenceDoesNotLoopTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // The section references its own trigger token -- the depth guard has
    // to stop this rather than recurse forever.
    const s = try flatten(alloc, "{exit}", .{
        .have_status = true,
        .last_status = 1,
        .exit_section = "x{exit}",
    });
    defer alloc.free(s);
    // Bounded expansion: a few "x" then it stops.
    try testz.expectTrue(s.len >= 1 and s.len <= 8);
    for (s) |ch| try testz.expectEqual(ch, 'x');
}

pub fn exitCodeTokenWorksOutsideSectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "code {exit_code}", .{ .last_status = 7 });
    defer alloc.free(s);
    try testz.expectEqualStr("code 7", s);
}

// ─── {dur} / {duration} ──────────────────────────────────────────────

pub fn durIsEmptyBelowThresholdTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{dur}b", .{
        .last_dur_ms = 500,
        .dur_min_ms = 2000,
        .dur_section = " {duration}",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn durRendersSectionAtOrAboveThresholdTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{dur}b", .{
        .last_dur_ms = 2500,
        .dur_min_ms = 2000,
        .dur_section = " took {duration}",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("a took 2.5sb", s);
}

pub fn durMinZeroNeverShowsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{dur}b", .{
        .last_dur_ms = 10_000,
        .dur_min_ms = 0,
        .dur_section = " {duration}",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn durWithNoSectionIsEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{dur}b", .{ .last_dur_ms = 9999, .dur_min_ms = 1000 });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

// ─── {remote} / {remote_dest} ────────────────────────────────────────

pub fn remoteIsEmptyInALocalShellTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{remote}b", .{ .remote_section = " [{remote_dest}]" });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn remoteRendersSectionWhenRemoteTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{remote}b", .{
        .remote = "build-box",
        .remote_section = " [{remote_dest}]",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("a [build-box]b", s);
}

pub fn remoteWithNoSectionIsEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{remote}b", .{ .remote = "build-box" });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

/// `{remote_dest}` is usable outside the section too -- it is just a
/// value, and renders empty rather than literally when there is none.
pub fn remoteDestRendersOutsideTheSectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const on = try flatten(alloc, "[{remote_dest}]", .{ .remote = "user@host" });
    defer alloc.free(on);
    try testz.expectEqualStr("[user@host]", on);

    const off = try flatten(alloc, "[{remote_dest}]", .{});
    defer alloc.free(off);
    try testz.expectEqualStr("[]", off);
}

/// `{user}` / `{host}` are the box the shell actually runs on, so a remote
/// shell's are already the remote ones -- `{remote}` adds the fact that it
/// is remote, and changes nothing else.
pub fn remoteDoesNotDisturbUserAndHostTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{user}@{host}{remote}", .{
        .user = "jeff",
        .host = "build-box",
        .remote = "build-box",
        .remote_section = " (ssh)",
    });
    defer alloc.free(s);
    try testz.expectEqualStr("jeff@build-box (ssh)", s);
}

// ─── formatDuration ──────────────────────────────────────────────────

pub fn formatDurationCoversEachRangeTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [24]u8 = undefined;
    try testz.expectEqualStr("0ms", pt.formatDuration(&buf, 0));
    try testz.expectEqualStr("999ms", pt.formatDuration(&buf, 999));
    try testz.expectEqualStr("1.0s", pt.formatDuration(&buf, 1000));
    try testz.expectEqualStr("1.5s", pt.formatDuration(&buf, 1500));
    try testz.expectEqualStr("59.9s", pt.formatDuration(&buf, 59_900));
    try testz.expectEqualStr("1m0s", pt.formatDuration(&buf, 60_000));
    try testz.expectEqualStr("2m5s", pt.formatDuration(&buf, 125_000));
    try testz.expectEqualStr("1h0m", pt.formatDuration(&buf, 3_600_000));
    try testz.expectEqualStr("1h1m", pt.formatDuration(&buf, 3_660_000));
}

// ─── opsWidth ────────────────────────────────────────────────────────

pub fn opsWidthCountsTextAndIconsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "ab{icon:x}cd", .{});
    defer r.deinit();
    try testz.expectEqual(pt.opsWidth(r.ops, 1), 5);
    // A wider (natural-sized) icon reserves more columns.
    try testz.expectEqual(pt.opsWidth(r.ops, 3), 7);
}

pub fn opsWidthCountsOnlyTheFinalLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "abc\\ncd{icon:x}", .{});
    defer r.deinit();
    try testz.expectEqual(pt.opsWidth(r.ops, 1), 3);
}

pub fn opsWidthCountsUtf8CodepointsNotBytesTest(_: std.Io, _: std.mem.Allocator) !void {
    // "é" is two UTF-8 bytes, one column here.
    const ops = [_]pt.Op{.{ .text = "é!" }};
    try testz.expectEqual(pt.opsWidth(&ops, 1), 2);
}

// ─── {time} / {env:VAR} ──────────────────────────────────────────────

pub fn timeTokenInterpolatesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "[{time}]", .{ .time = "17:05" });
    defer alloc.free(s);
    try testz.expectEqualStr("[17:05]", s);
}

pub fn envTokenReadsTheMapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = std.process.Environ.Map.init(alloc);
    defer m.deinit();
    try m.put("KUBE_CTX", "prod");

    const s = try flatten(alloc, "ctx={env:KUBE_CTX} end", .{ .environ = &m });
    defer alloc.free(s);
    try testz.expectEqualStr("ctx=prod end", s);
}

pub fn envTokenMissingKeyRendersEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = std.process.Environ.Map.init(alloc);
    defer m.deinit();

    const s = try flatten(alloc, "[{env:NOPE}]", .{ .environ = &m });
    defer alloc.free(s);
    try testz.expectEqualStr("[]", s);
}

pub fn envTokenWithNoMapRendersEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "[{env:PATH}]", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("[]", s);
}

pub fn envTokenEmptyNameIsLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{env:}", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("{env:}", s);
}

// ─── parseColor ──────────────────────────────────────────────────────

pub fn parseColorHandlesShortAndLongHexTest(_: std.Io, _: std.mem.Allocator) !void {
    const white = pt.parseColor("#fff").?;
    try testz.expectEqual(white.r, 255);
    try testz.expectEqual(white.g, 255);
    try testz.expectEqual(white.b, 255);

    const c = pt.parseColor("#1e88e5").?;
    try testz.expectEqual(c.r, 30);
    try testz.expectEqual(c.g, 136);
    try testz.expectEqual(c.b, 229);

    // `#` is optional.
    const nohash = pt.parseColor("000000").?;
    try testz.expectEqual(nohash.r, 0);
}

pub fn parseColorRejectsMalformedTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(pt.parseColor(""), null);
    try testz.expectEqual(pt.parseColor("#12"), null);
    try testz.expectEqual(pt.parseColor("#12345"), null);
    try testz.expectEqual(pt.parseColor("#gggggg"), null);
}

// ─── {name} resolver hook (shell.conf.lua's command vars) ─────────────────

// Stands in for `shell/main.zig`'s `resolveCmdVar`: `branch` -> "main",
// `flag` -> "" (a var that ran but produced nothing), `cwd` -> a value
// that must never win over the built-in field, everything else -> null
// (not a declared var, so the token stays literal).
const StubVars = struct {
    fn resolve(_: *anyopaque, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "branch")) return "main";
        if (std.mem.eql(u8, name, "flag")) return "";
        if (std.mem.eql(u8, name, "cwd")) return "RESOLVER_CWD";
        return null;
    }
};
var stub_vars_ctx: u8 = 0;
const stub_vars: pt.VarResolver = .{ .ctx = &stub_vars_ctx, .resolve = StubVars.resolve };

pub fn resolverFillsUnknownTokenTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "on [{branch}]", .{ .vars = stub_vars });
    defer alloc.free(s);
    try testz.expectEqualStr("on [main]", s);
}

pub fn resolverNullKeepsTokenLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{branch} {nope}", .{ .vars = stub_vars });
    defer alloc.free(s);
    try testz.expectEqualStr("main {nope}", s);
}

pub fn resolverEmptyValueRendersEmptyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "a{flag}b", .{ .vars = stub_vars });
    defer alloc.free(s);
    try testz.expectEqualStr("ab", s);
}

pub fn resolverDoesNotOverrideBuiltinFieldTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `{cwd}` is a built-in field -- the resolver is only consulted for
    // tokens nothing else claimed, so the real cwd still wins.
    const s = try flatten(alloc, "{cwd}", .{ .cwd = "/home/x", .vars = stub_vars });
    defer alloc.free(s);
    try testz.expectEqualStr("/home/x", s);
}

pub fn resolverRunsInsideExitSectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const s = try flatten(alloc, "{exit}", .{
        .vars = stub_vars,
        .have_status = true,
        .last_status = 1,
        .exit_section = " on {branch}",
    });
    defer alloc.free(s);
    try testz.expectEqualStr(" on main", s);
}

pub fn resolverAbsentLeavesTokenLiteralTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // No resolver configured at all -> unchanged "unknown token stays
    // verbatim" behaviour.
    const s = try flatten(alloc, "x {branch} y", .{});
    defer alloc.free(s);
    try testz.expectEqualStr("x {branch} y", s);
}

// ─── whenTruthy (the `when = "{var}"` truthiness rule) ────────────────

pub fn whenTruthyAcceptsNonEmptyTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(pt.whenTruthy("true"));
    try testz.expectTrue(pt.whenTruthy("main"));
    try testz.expectTrue(pt.whenTruthy("  x  "));
    try testz.expectTrue(pt.whenTruthy("3"));
}

pub fn whenTruthyRejectsEmptyAndFalseyTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectTrue(!pt.whenTruthy(""));
    try testz.expectTrue(!pt.whenTruthy("   \n\t"));
    try testz.expectTrue(!pt.whenTruthy("0"));
    try testz.expectTrue(!pt.whenTruthy("false"));
    try testz.expectTrue(!pt.whenTruthy("False"));
    try testz.expectTrue(!pt.whenTruthy(" FALSE "));
}

// ─── ellipsizeMiddle ──────────────────────────────────────────────────

/// A `{cwd}` too long for the prompt row keeps both ends, the odd column
/// going to the end (the directory you are in).
pub fn ellipsizeMiddleKeepsBothEndsTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    const path = "~/code/glyphwire/src/zoe";
    try testz.expectEqualStr(pt.ellipsizeMiddle(path, 10, &buf), "~/co…c/zoe");
    try testz.expectEqual(pt.displayWidth(pt.ellipsizeMiddle(path, 10, &buf)), 10);
    try testz.expectEqualStr(pt.ellipsizeMiddle(path, 11, &buf), "~/cod…c/zoe");
    // Fits already, or no room for more than the ellipsis: unchanged.
    try testz.expectEqualStr(pt.ellipsizeMiddle(path, 40, &buf), path);
    try testz.expectEqualStr(pt.ellipsizeMiddle(path, 1, &buf), path);
    // Too small a buffer: unchanged rather than truncated.
    var tiny: [4]u8 = undefined;
    try testz.expectEqualStr(pt.ellipsizeMiddle(path, 10, &tiny), path);
}

/// Cuts fall between characters, so a multi-byte name is never split.
pub fn ellipsizeMiddleCutsOnCodepointsTest(_: std.Io, _: std.mem.Allocator) !void {
    var buf: [64]u8 = undefined;
    const cut = pt.ellipsizeMiddle("/home/ünïcødé/dir", 9, &buf);
    try testz.expectEqualStr(cut, "/hom…/dir");
    try testz.expectEqualStr(pt.ellipsizeMiddle("ääääää", 5, &buf), "ää…ää");
}

// ─── {icon:distro} ────────────────────────────────────────────────────

pub fn distroIconTokenDrawsDataDistroIconTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var r = try pt.render(alloc, "{icon:distro}", .{ .distro_icon = "distro/fedora" });
    defer r.deinit();
    try testz.expectEqualStr("distro/fedora", r.ops[0].icon);

    var d = try pt.render(alloc, "{icon:distro}", .{});
    defer d.deinit();
    try testz.expectEqualStr(pt.distro_fallback, d.ops[0].icon);
}

pub fn distroIconReadsOsReleaseTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr("distro/arch", pt.distroIcon("NAME=\"Arch Linux\"\nID=arch\n"));
    // Quoted values, and ID_LIKE when the ID has no logo of its own.
    try testz.expectEqualStr("distro/ubuntu", pt.distroIcon("ID=\"linuxmint\"\nID_LIKE=\"ubuntu debian\"\n"));
    try testz.expectEqualStr("distro/arch", pt.distroIcon("ID=manjaro\nID_LIKE=arch\n"));
    try testz.expectEqualStr("distro/redhat", pt.distroIcon("ID=\"rhel\"\n"));
    try testz.expectEqualStr("distro/raspberrypi", pt.distroIcon("ID=raspbian\nID_LIKE=debian\n"));
    try testz.expectEqualStr(pt.distro_fallback, pt.distroIcon("ID=void\n"));
    try testz.expectEqualStr(pt.distro_fallback, pt.distroIcon(""));
}

/// Wide characters are two columns and combining marks none, whether a
/// name is stored composed or not; a cut never splits either.
pub fn promptWidthsFollowTheGridTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(pt.displayWidth("~/\u{30B8}\u{30E3}"), 6);
    try testz.expectEqual(pt.displayWidth("~/\u{30B7}\u{3099}\u{30E3}"), 6);
    try testz.expectEqual(pt.displayWidth("long first line\n\u{65E5}"), 2);

    var buf: [64]u8 = undefined;
    // 12 columns into 8: three before the cut, where only one wide
    // character fits, and four after it.
    const cut = pt.ellipsizeMiddle("\u{30B7}\u{3099}\u{65E5}\u{672C}\u{8A9E}\u{30D5}\u{309A}\u{30AB}\u{3099}", 8, &buf);
    try testz.expectEqualStr(cut, "\u{30B7}\u{3099}…\u{30D5}\u{309A}\u{30AB}\u{3099}");
    try testz.expectEqual(pt.displayWidth(cut), 7);
}
