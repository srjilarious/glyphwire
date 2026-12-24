// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const build_options = @import("build_options");

const all_tests = blk: {
    // testz's per-module discovery walks every `pub` decl with an
    // `inline for`; enough test functions across the groups below tips it
    // past the default 1000-branch comptime limit.
    @setEvalBranchQuota(20000);
    break :blk testz.discoverTests(.{
        testz.Group{ .name = "Core Tests", .tag = "core", .mod = @import("./core_tests.zig") },
        testz.Group{ .name = "Core VT Tests", .tag = "core-vt", .mod = @import("./core_vt_tests.zig") },
        testz.Group{ .name = "Core Selection Tests", .tag = "core-selection", .mod = @import("./core_selection_tests.zig") },
        testz.Group{ .name = "Core Session Tests", .tag = "core-session", .mod = @import("./core_session_tests.zig") },
        testz.Group{ .name = "Wire Tests", .tag = "wire", .mod = @import("./wire_tests.zig") },
        testz.Group{ .name = "Mux Tests", .tag = "mux", .mod = @import("./mux_tests.zig") },
        testz.Group{ .name = "RPC Tests", .tag = "rpc", .mod = @import("./rpc_tests.zig") },
        testz.Group{ .name = "MessagePack Tests", .tag = "msgpack", .mod = @import("./msgpack_tests.zig") },
        testz.Group{ .name = "Profiler Tests", .tag = "profiler", .mod = @import("./profiler_tests.zig") },
        testz.Group{ .name = "Dispatch Tests", .tag = "dispatch", .mod = @import("./dispatch_tests.zig") },
        testz.Group{ .name = "Dispatch Layer Tests", .tag = "dispatch-layer", .mod = @import("./dispatch_layer_tests.zig") },
        testz.Group{ .name = "Dispatch Context Tests", .tag = "dispatch-context", .mod = @import("./dispatch_context_tests.zig") },
        testz.Group{ .name = "Dispatch Remote Tests", .tag = "dispatch-remote", .mod = @import("./dispatch_remote_tests.zig") },
        testz.Group{ .name = "Fuzz Tests", .tag = "fuzz", .mod = @import("./fuzz_tests.zig") },
        testz.Group{ .name = "Server Tests", .tag = "server", .mod = @import("./server_tests.zig") },
        testz.Group{ .name = "Client Tests", .tag = "client", .mod = @import("./client_tests.zig") },
        testz.Group{ .name = "Table Tests", .tag = "table", .mod = @import("./table_tests.zig") },
        testz.Group{ .name = "Outline Tests", .tag = "outline", .mod = @import("./outline_tests.zig") },
        testz.Group{ .name = "Theme Tests", .tag = "theme", .mod = @import("./theme_tests.zig") },
        testz.Group{ .name = "End-to-end Tests", .tag = "e2e", .mod = @import("./e2e_tests.zig") },
        testz.Group{ .name = "Shell Tests", .tag = "shell", .mod = @import("./shell_tests.zig") },
        testz.Group{ .name = "Shell Parse Tests", .tag = "shell-parse", .mod = @import("./shell_parse_tests.zig") },
        testz.Group{ .name = "Shell Env Assign Tests", .tag = "shell-envassign", .mod = @import("./shell_envassign_tests.zig") },
        testz.Group{ .name = "Shell Completion Context Tests", .tag = "shell-compctx", .mod = @import("./shell_compctx_tests.zig") },
        testz.Group{ .name = "Shell Config Tests", .tag = "shell-config", .mod = @import("./shell_config_tests.zig") },
        testz.Group{ .name = "Shell Script Engine Tests", .tag = "shell-script", .mod = @import("./shell_script_engine_tests.zig") },
        testz.Group{ .name = "Shell Zjump Tests", .tag = "shell-zjump", .mod = @import("./shell_zjump_tests.zig") },
        testz.Group{ .name = "Shell Flush Gate Tests", .tag = "shell-flushgate", .mod = @import("./shell_flushgate_tests.zig") },
        testz.Group{ .name = "Shell Crash Log Tests", .tag = "shell-crashlog", .mod = @import("./shell_crashlog_tests.zig") },
        testz.Group{ .name = "Shell Remote Tests", .tag = "shell-remote", .mod = @import("./shell_remote_tests.zig") },
        testz.Group{ .name = "Prompt Template Tests", .tag = "prompt", .mod = @import("./prompt_template_tests.zig") },
        testz.Group{ .name = "Ls Tests", .tag = "ls", .mod = @import("./ls_tests.zig") },
        testz.Group{ .name = "Grep Tests", .tag = "grep", .mod = @import("./grep_tests.zig") },
        testz.Group{ .name = "Inotify Tests", .tag = "inotify", .mod = @import("./inotify_tests.zig") },
        testz.Group{ .name = "Open External Tests", .tag = "openexternal", .mod = @import("./openexternal_tests.zig") },
        testz.Group{ .name = "Open Action Tests", .tag = "openaction", .mod = @import("./openaction_tests.zig") },
        testz.Group{ .name = "Host Tests", .tag = "host", .mod = @import("./host_tests.zig") },
        testz.Group{ .name = "Host Engine Tests", .tag = "host-eng", .mod = @import("./host_eng_tests.zig") },
        testz.Group{ .name = "Zoe Tests", .tag = "zoe", .mod = @import("./zoe_tests.zig") },
        testz.Group{ .name = "Zoe Command Line Tests", .tag = "zoe-commands", .mod = @import("./zoe_commands_tests.zig") },
        testz.Group{ .name = "Zoe File Tests", .tag = "zoe-files", .mod = @import("./zoe_files_tests.zig") },
        testz.Group{ .name = "Zoe Syntax Tests", .tag = "zoe-syntax", .mod = @import("./zoe_syntax_tests.zig") },
        testz.Group{ .name = "Zoe LSP Tests", .tag = "zoe-lsp", .mod = @import("./zoe_lsp_tests.zig") },
        testz.Group{ .name = "Zoe Extension Tests", .tag = "zoe-ext", .mod = @import("./zoe_ext_tests.zig") },
        testz.Group{ .name = "LSP Transport Tests", .tag = "lsp", .mod = @import("./lsp_transport_tests.zig") },
        testz.Group{ .name = "Gmux Tests", .tag = "gmux", .mod = @import("./gmux_tests.zig") },
        testz.Group{ .name = "Read Tests", .tag = "read", .mod = @import("./read_tests.zig") },
        testz.Group{ .name = "View Tests", .tag = "view", .mod = @import("./view_tests.zig") },
        testz.Group{ .name = "Markdown Tests", .tag = "md", .mod = @import("./md_tests.zig") },
        testz.Group{ .name = "Keybind Tests", .tag = "keybind", .mod = @import("./keybind_tests.zig") },
        testz.Group{ .name = "Lua Config Tests", .tag = "luaconf", .mod = @import("./luaconf_tests.zig") },
        testz.Group{ .name = "CLI Tests", .tag = "cli", .mod = @import("./cli_tests.zig") },
        testz.Group{ .name = "Split Tree Tests", .tag = "splittree", .mod = @import("./splittree_tests.zig") },
        testz.Group{ .name = "Tab Strip Tests", .tag = "tabstrip", .mod = @import("./tabstrip_tests.zig") },
        testz.Group{ .name = "Status Message Tests", .tag = "statusmessage", .mod = @import("./statusmessage_tests.zig") },
        testz.Group{ .name = "Walk Tests", .tag = "walk", .mod = @import("./walk_tests.zig") },
        testz.Group{ .name = "Image Folder Tests", .tag = "imagefolder", .mod = @import("./imagefolder_tests.zig") },
        testz.Group{ .name = "List Cursor Tests", .tag = "listcursor", .mod = @import("./listcursor_tests.zig") },
        testz.Group{ .name = "Line Edit Tests", .tag = "lineedit", .mod = @import("./lineedit_tests.zig") },
        testz.Group{ .name = "Finder Popup Tests", .tag = "finderpopup", .mod = @import("./finderpopup_tests.zig") },
        testz.Group{ .name = "File Dialog Tests", .tag = "filedialog", .mod = @import("./filedialog_tests.zig") },
        testz.Group{ .name = "Command Palette Tests", .tag = "palette", .mod = @import("./palette_tests.zig") },
        testz.Group{ .name = "Salacommander Tests", .tag = "salacommander", .mod = @import("./salacommander_tests.zig") },
    }, .{});
};

/// Everything discovered above, minus the groups this build was told to
/// leave out. Filtering here rather than at discovery means the skipped
/// group's file is still compiled into the binary, so a break in it still
/// fails the build -- see build.zig's `skip-e2e` option for why CI skips
/// the end-to-end group.
const tests_to_run = if (build_options.skip_e2e)
    withoutGroup(all_tests, "e2e")
else
    all_tests;

/// The tests in `tests` whose group tag is not `tag`.
fn withoutGroup(
    comptime tests: []const testz.TestFuncInfo,
    comptime tag: []const u8,
) []const testz.TestFuncInfo {
    comptime {
        // One pass over every discovered test, same reason as above.
        @setEvalBranchQuota(20000);
        var kept: [tests.len]testz.TestFuncInfo = undefined;
        var count: usize = 0;
        for (tests) |t| {
            if (std.mem.eql(u8, t.group.tag, tag)) continue;
            kept[count] = t;
            count += 1;
        }
        const final = kept[0..count].*;
        return &final;
    }
}

/// testz's panic handler, after first killing every process this test
/// binary spawned (testz's generated root picks up a `panic` declared
/// here).
///
/// Without this a panic in a test that has a child running hangs the
/// whole run instead of failing it. A panic skips the test's
/// `defer child.kill(io)`, so the child lives on; it inherited the
/// output-capture pipe as its stdout; and testz's handler forwards that
/// pipe until EOF before printing the panic, which never comes while the
/// child holds the write end. The e2e group hung exactly this way on an
/// out-of-range `cellAt`.
pub const panic = std.debug.FullPanic(panicKillingChildren);

fn panicKillingChildren(msg: []const u8, first_trace_addr: ?usize) noreturn {
    killDescendants();
    testz.panic.call(msg, first_trace_addr);
}

/// SIGKILLs every descendant of this process, found by walking `/proc`
/// for parent links: a spawned shell's own jobs too, not just the shell.
/// Allocation-free and best-effort, since it runs inside a panic: any
/// failure just stops the walk.
fn killDescendants() void {
    const linux = std.os.linux;
    var tree: [256]linux.pid_t = undefined;
    tree[0] = linux.getpid();
    var len: usize = 1;

    // Each pass over /proc can only add children of pids already found,
    // so repeat until a pass adds nothing.
    var grew = true;
    while (grew and len < tree.len) {
        grew = false;
        const rc = linux.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) break;
        const dir: linux.fd_t = @intCast(rc);
        defer _ = linux.close(dir);

        var buf: [8192]u8 align(8) = undefined;
        while (len < tree.len) {
            const n = linux.getdents64(dir, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            var off: usize = 0;
            while (off < n and len < tree.len) {
                const ent: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
                const name: [*:0]const u8 = @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")]);
                off += ent.reclen;
                const pid = std.fmt.parseInt(linux.pid_t, std.mem.sliceTo(name, 0), 10) catch continue;
                if (std.mem.indexOfScalar(linux.pid_t, tree[0..len], pid) != null) continue;
                const parent = parentPid(pid) orelse continue;
                if (std.mem.indexOfScalar(linux.pid_t, tree[0..len], parent) == null) continue;
                tree[len] = pid;
                len += 1;
                grew = true;
            }
        }
    }
    for (tree[1..len]) |pid| _ = linux.kill(pid, .KILL);
}

/// The parent pid from `/proc/<pid>/stat`, or null if it can't be read.
/// The fourth field, counted after the last `)`, since the command name
/// before it may itself hold spaces or parentheses.
fn parentPid(pid: std.os.linux.pid_t) ?std.os.linux.pid_t {
    const linux = std.os.linux;
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat\x00", .{pid}) catch return null;
    const rc = linux.open(@ptrCast(path.ptr), .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    var buf: [512]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    const stat = buf[0..n];
    const close_paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close_paren + 1 ..], ' ');
    _ = fields.next() orelse return null; // state
    const ppid = fields.next() orelse return null;
    return std.fmt.parseInt(linux.pid_t, ppid, 10) catch null;
}

pub fn main(init: std.process.Init) !void {
    try testz.testzRunner(tests_to_run, init.minimal.args);
}
