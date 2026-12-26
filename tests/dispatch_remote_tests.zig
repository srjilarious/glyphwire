// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Remote connections over the wire: `start_remote` / `stop_remote`,
//! and what a connection from a remote origin may and may not do
//! (review S1).

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const helpers = @import("session_helpers.zig");
const dispatch = glyphwire.dispatch;
const dispatch_helpers = @import("dispatch_helpers.zig");
const SplitResponse = dispatch_helpers.SplitResponse;
const attachContextMsg = dispatch_helpers.attachContextMsg;

// ─── start_remote / stop_remote ──────────────────────────────────────

/// A `RemoteStarter` that spawns nothing and just records what it was
/// asked for -- enough to check the wiring without an `ssh` anywhere.
const FakeRemotes = struct {
    started: usize = 0,
    stopped: ?u64 = null,
    stopped_pane: ?glyphwire.PaneHandle = null,
    last_dest: [64]u8 = undefined,
    last_dest_len: usize = 0,
    last_pane: glyphwire.PaneHandle = @enumFromInt(0),
    last_ctx: glyphwire.ContextHandle = @enumFromInt(0),
    last_ssh_args: usize = 0,
    last_remote_command_given: bool = false,
    last_origin: dispatch.Origin = .local,
    /// `stop_fn`'s `only_pane`, from the last stop.
    stop_only_pane: ?glyphwire.PaneHandle = null,
    fail: bool = false,

    fn starter(self: *FakeRemotes) dispatch.RemoteStarter {
        return .{
            .ctx = self,
            .start_fn = startFn,
            .stop_fn = stopFn,
            .stop_for_pane_fn = stopForPaneFn,
        };
    }

    fn dest(self: *const FakeRemotes) []const u8 {
        return self.last_dest[0..self.last_dest_len];
    }

    fn startFn(
        ctx: ?*anyopaque,
        d: []const u8,
        ssh_args: []const []const u8,
        remote_command: ?[]const u8,
        pane: glyphwire.PaneHandle,
        context: glyphwire.ContextHandle,
        origin: dispatch.Origin,
    ) anyerror!u64 {
        const self: *FakeRemotes = @ptrCast(@alignCast(ctx.?));
        if (self.fail) return error.RemoteStartFailed;
        self.last_origin = origin;
        self.started += 1;
        self.last_dest_len = @min(d.len, self.last_dest.len);
        @memcpy(self.last_dest[0..self.last_dest_len], d[0..self.last_dest_len]);
        self.last_ssh_args = ssh_args.len;
        self.last_remote_command_given = remote_command != null;
        self.last_pane = pane;
        self.last_ctx = context;
        return 42;
    }

    fn stopFn(ctx: ?*anyopaque, session: u64, only_pane: ?glyphwire.PaneHandle) void {
        const self: *FakeRemotes = @ptrCast(@alignCast(ctx.?));
        self.stopped = session;
        self.stop_only_pane = only_pane;
    }

    fn stopForPaneFn(ctx: ?*anyopaque, pane: glyphwire.PaneHandle) void {
        const self: *FakeRemotes = @ptrCast(@alignCast(ctx.?));
        self.stopped_pane = pane;
    }
};

/// `start_remote` seats the session in the *caller's own* pane, with no
/// pane parameter to name someone else's and no manager role to claim.
pub fn startRemoteUsesTheCallersOwnPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();

    // A second pane exists, and the shell connection is seated in it.
    try testz.expectTrue(session.claimManager(4, 0) != null);
    const made = try session.createPane(4, 0);
    const pane = made.pane;

    var shell = dispatch.Dispatcher.initForConnection(&session, 5, null, &starter);
    const attach = try attachContextMsg(alloc, made.context, &session.contextToken(made.context).?);
    defer alloc.free(attach);
    _ = try shell.handle(alloc, attach);

    const res = try shell.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":"build-box"}}
    );
    defer if (res.response) |r| alloc.free(r);

    try testz.expectEqual(fake.started, 1);
    try testz.expectEqualStr("build-box", fake.dest());
    try testz.expectEqual(fake.last_pane, pane);
    try testz.expectTrue(!fake.last_remote_command_given);
    try testz.expectTrue(res.response != null);
    try testz.expectTrue(std.mem.indexOf(u8, res.response.?, "\"session\":42") != null);
}

pub fn startRemoteCarriesSshArgsAndRemoteCommandTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try helpers.attachedConnection(&session, 5);
    d.remote_starter = &starter;

    const res = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":"box","ssh_args":["-p","2222"],"remote_command":"/opt/gw-agent"}}
    );
    defer if (res.response) |r| alloc.free(r);

    try testz.expectEqual(fake.last_ssh_args, 2);
    try testz.expectTrue(fake.last_remote_command_given);
}

pub fn startRemoteWithAnEmptyDestFailsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try helpers.attachedConnection(&session, 5);
    d.remote_starter = &starter;

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":""}}
    ), error.RemoteStartFailed);
    try testz.expectEqual(fake.started, 0);
}

/// The headless server has no window for a remote session to draw into
/// and no business spawning `ssh` -- same stance as `spawn_in_pane`.
pub fn startRemoteWithoutAStarterIsUnsupportedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 5);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":"box"}}
    ), error.RemoteUnsupported);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"stop_remote","params":{"session":1}}
    ), error.RemoteUnsupported);
}

// ─── Remote origin (review S1) ──────────────────────────────────────────

/// A connection that came over a remote session's trunk, attached to the
/// focused context the way `servePreconnected` grants it.
fn remoteConnection(session: *glyphwire.Session, cid: glyphwire.ConnId) !dispatch.Dispatcher {
    var d = try helpers.attachedConnection(session, cid);
    d.origin = .{ .remote = 7 };
    return d;
}

/// Every catalog row only this machine may send refuses a remote
/// connection, and the list holds the rows S1 named, so the test can't
/// pass by the list going empty.
pub fn remoteConnectionIsRefusedEveryLocalRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var local_rows: usize = 0;
    var saw_request_role = false;
    var saw_join_role = false;
    for (dispatch.Dispatcher.methodNames()) |name| {
        const entry = dispatch.Dispatcher.catalogEntry(name).?;
        if (entry.access != .local) continue;
        local_rows += 1;
        if (std.mem.eql(u8, name, "request_role")) saw_request_role = true;
        if (std.mem.eql(u8, name, "join_role")) saw_join_role = true;

        var remote = try remoteConnection(&session, 5);
        const msg = try std.fmt.allocPrint(alloc,
            \\{{"jsonrpc":"2.0","id":1,"method":"{s}","params":{{"role":"window_manager"}}}}
        , .{name});
        defer alloc.free(msg);
        if (remote.handle(alloc, msg)) |res| {
            if (res.response) |r| alloc.free(r);
            std.log.err("`{s}` let a remote connection through", .{name});
            return error.TestUnexpectedResult;
        } else |err| try testz.expectEqual(err, error.RemoteNotAllowed);
    }
    try testz.expectTrue(saw_request_role);
    try testz.expectTrue(saw_join_role);
    try testz.expectEqual(local_rows, 2);
}

/// The same role request from this machine is not refused for its origin:
/// it gets the role.
pub fn localConnectionStillTakesTheManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var local = try helpers.attachedConnection(&session, 5);
    const res = try local.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    defer if (res.response) |r| alloc.free(r);
    try testz.expectTrue(session.isManager(5));
}

/// Review S2: the role token can't be worked out from what another
/// program can see. Every token the old formula (a hash of the holder's
/// connection id) could give for the first thousand ids is refused, and
/// only the token the claim returned joins.
pub fn managerTokenIsNotDerivedFromTheConnectionIdTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const token = session.claimManager(5, 0).?;
    var id: glyphwire.ConnId = 1;
    while (id <= 1000) : (id += 1) {
        const guess = std.hash.Wyhash.hash(0x9177, std.mem.asBytes(&id)) | 1;
        if (guess == token) continue; // a 1-in-2^63 coincidence, not a leak
        try testz.expectTrue(session.claimManager(9, guess) == null);
    }
    try testz.expectFalse(session.isManager(9));
    try testz.expectEqual(session.claimManager(9, token).?, token);
    try testz.expectTrue(session.isManager(9));
}

pub fn remoteStartRemoteRefusesSshArgsAndRemoteCommandTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try remoteConnection(&session, 5);
    d.remote_starter = &starter;

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":"box","ssh_args":["-oProxyCommand=touch /tmp/x"]}}
    ), error.RemoteNotAllowed);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"start_remote","params":{"dest":"box","remote_command":"sh -c id"}}
    ), error.RemoteNotAllowed);
    try testz.expectEqual(fake.started, 0);

    // A bare destination goes through, carrying where it came from so
    // the host asks the user first.
    const res = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"start_remote","params":{"dest":"box"}}
    );
    defer if (res.response) |r| alloc.free(r);
    try testz.expectEqual(fake.started, 1);
    try testz.expectEqual(fake.last_origin.remote, 7);
}

/// A destination `ssh` would read as an option is refused from anywhere,
/// this machine included.
pub fn startRemoteRefusesAnOptionLikeDestTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try helpers.attachedConnection(&session, 5);
    d.remote_starter = &starter;

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"start_remote","params":{"dest":"-oProxyCommand=touch /tmp/x"}}
    ), error.InvalidRemoteDest);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"start_remote","params":{"dest":"box other"}}
    ), error.InvalidRemoteDest);
    try testz.expectEqual(fake.started, 0);
}

pub fn validRemoteDestTest() !void {
    try testz.expectTrue(dispatch.validRemoteDest("box"));
    try testz.expectTrue(dispatch.validRemoteDest("user@build-box.example.com"));
    try testz.expectTrue(dispatch.validRemoteDest("[::1]"));
    try testz.expectFalse(dispatch.validRemoteDest(""));
    try testz.expectFalse(dispatch.validRemoteDest("-p"));
    try testz.expectFalse(dispatch.validRemoteDest("a\tb"));
    try testz.expectFalse(dispatch.validRemoteDest("a\nb"));
    try testz.expectFalse(dispatch.validRemoteDest("box\x7f"));
}

/// A remote `stop_remote` reaches the starter limited to its own pane; a
/// local one is not limited.
pub fn remoteStopRemoteIsLimitedToItsOwnPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();

    var remote = try remoteConnection(&session, 5);
    remote.remote_starter = &starter;
    _ = try remote.handle(alloc,
        \\{"jsonrpc":"2.0","method":"stop_remote","params":{"session":3}}
    );
    try testz.expectEqual(fake.stopped.?, 3);
    try testz.expectEqual(fake.stop_only_pane.?, remote.active_pane);

    var local = try helpers.attachedConnection(&session, 6);
    local.remote_starter = &starter;
    _ = try local.handle(alloc,
        \\{"jsonrpc":"2.0","method":"stop_remote","params":{"session":4}}
    );
    try testz.expectEqual(fake.stopped.?, 4);
    try testz.expectTrue(fake.stop_only_pane == null);
}

/// The name setting reaches programs in a remote session too.
pub fn getDisplayOptionsReportsTheHostSettingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var remote = try remoteConnection(&session, 5);

    const get =
        \\{"jsonrpc":"2.0","id":1,"method":"get_display_options"}
    ;
    for ([_]glyphwire.NameEllipsis{ .middle, .end }, [_][]const u8{ "\"middle\"", "\"end\"" }) |mode, want| {
        session.name_ellipsis = mode;
        const res = try remote.handle(alloc, get);
        defer if (res.response) |r| alloc.free(r);
        try testz.expectTrue(std.mem.indexOf(u8, res.response.?, want) != null);
    }
}

/// Remote clipboard reads follow `remote_clipboard_read`; local ones
/// don't.
pub fn remoteGetClipboardFollowsTheHostSettingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    try session.setClipboard("secret");

    const get =
        \\{"jsonrpc":"2.0","id":1,"method":"get_clipboard"}
    ;
    var remote = try remoteConnection(&session, 5);
    {
        const res = try remote.handle(alloc, get);
        defer if (res.response) |r| alloc.free(r);
        try testz.expectTrue(std.mem.indexOf(u8, res.response.?, "secret") != null);
    }

    session.remote_clipboard_read = false;
    try testz.expectError(remote.handle(alloc, get), error.RemoteNotAllowed);

    var local = try helpers.attachedConnection(&session, 6);
    const res = try local.handle(alloc, get);
    defer if (res.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, res.response.?, "secret") != null);
}

pub fn stopRemoteNamesTheSessionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try helpers.attachedConnection(&session, 5);
    d.remote_starter = &starter;

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"stop_remote","params":{"session":7}}
    );
    try testz.expectEqual(fake.stopped.?, 7);
}

/// A remote session outlives the pane's own program, so destroying the
/// pane has to end the `ssh` too -- otherwise the trunk stays up feeding
/// clients with nowhere left to draw.
pub fn destroyPaneEndsItsRemoteSessionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeRemotes = .{};
    const starter = fake.starter();
    var d = try helpers.attachedConnection(&session, 4);
    d.remote_starter = &starter;
    try testz.expectTrue(session.claimManager(4, 0) != null);
    const pane = (try session.createPane(4, 0)).pane;

    const destroy = try std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"destroy_pane\",\"params\":{{\"pane\":{d}}}}}",
        .{pane},
    );
    defer alloc.free(destroy);
    _ = try d.handle(alloc, destroy);
    try testz.expectEqual(fake.stopped_pane.?, pane);
}

pub fn windowSplitChildNamingBothTargetsIsRejectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);
    try testz.expectTrue(session.claimManager(4, 0) != null);

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"scope":"window","axis":"row"}}
    );
    defer if (created.response) |r| alloc.free(r);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"scope":"window","split":1,"children":[{"pane":0,"split":1}]}}
    ), error.InvalidSplitChild);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"scope":"window","split":1,"children":[{}]}}
    ), error.InvalidSplitChild);
}

/// The window-manager path gmux takes: a pane swapped into a split's slot
/// keeps the slot's size, and a window-scope `get_split` reads it back.
pub fn replaceAndGetWindowSplitTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);
    try testz.expectTrue(session.claimManager(4, 0) != null);
    const a = (try session.createPane(4, 0)).pane;
    const b = (try session.createPane(4, 0)).pane;
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 3 } },
        .{ .target = .{ .pane = a }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);

    const replace = try std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"replace_split_child\",\"params\":{{\"scope\":\"window\",\"split\":{d},\"index\":1,\"child\":{{\"pane\":{d}}}}}}}",
        .{ split, b },
    );
    defer alloc.free(replace);
    _ = try d.handle(alloc, replace);
    try session.layoutPanes(null, null);

    const get = try std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"get_split\",\"params\":{{\"scope\":\"window\",\"split\":{d}}}}}",
        .{split},
    );
    defer alloc.free(get);
    const res = try d.handle(alloc, get);
    const body = res.response.?;
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(SplitResponse, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const v = parsed.value.result;
    try testz.expectEqualStr(v.axis, "row");
    try testz.expectEqual(v.children.len, 2);
    try testz.expectEqual(v.children[1].pane.?, b);
    try testz.expectEqual(v.children[0].weight.?, 3);
    try testz.expectEqual(v.children[1].weight.?, 1);
    try testz.expectEqual(v.children[0].extent, 30);
    try testz.expectEqual(v.children[1].extent, 10);

    const past = try std.fmt.allocPrint(
        alloc,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"replace_split_child\",\"params\":{{\"scope\":\"window\",\"split\":{d},\"index\":2,\"child\":{{\"pane\":{d}}}}}}}",
        .{ split, b },
    );
    defer alloc.free(past);
    try testz.expectError(d.handle(alloc, past), error.SplitChildOutOfRange);
}

pub fn createWindowSplitRejectsABadAxisTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);
    try testz.expectTrue(session.claimManager(4, 0) != null);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"scope":"window","axis":"diagonal"}}
    ), error.InvalidSplitAxis);
}

/// Window scope is the window manager's: an attached connection without
/// the role may edit its own context's splits but not the pane tree.
pub fn windowSplitNeedsTheManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"scope":"window","axis":"row"}}
    ), error.NotWindowManager);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":null}}
    ), error.NotWindowManager);

    const made = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"axis":"row"}}
    );
    alloc.free(made.response.?);
    try testz.expectTrue(root.split_tree.node(@enumFromInt(1)) != null);
}

/// A `scope` other than `"context"` / `"window"` is refused, not read as
/// the default.
pub fn splitRejectsAnUnknownScopeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"scope":"panes","axis":"row"}}
    ), error.InvalidSplitScope);
}

/// A child's leaf has to match the scope: a `pane` in a context split, or
/// a `layer` in a window split, is a malformed child.
pub fn splitChildLeafMustMatchTheScopeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.managerConnection(&session, 4);

    const made_ctx = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"axis":"row"}}
    );
    alloc.free(made_ctx.response.?);
    const made_win = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"scope":"window","axis":"row"}}
    );
    alloc.free(made_win.response.?);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"pane":0}]}}
    ), error.InvalidSplitChild);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"scope":"window","split":1,"children":[{"layer":1}]}}
    ), error.InvalidSplitChild);
}

/// Each scope allocates its own handles, so split 1 can exist in both
/// trees at once, and `scope` alone says which one a message means.
pub fn splitScopesKeepSeparateHandlesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.managerConnection(&session, 4);

    const Created = struct { result: struct { split: glyphwire.SplitHandle } };
    const bodies = [_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"axis":"row"}}
        ,
        \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"scope":"window","axis":"column"}}
    };
    for (bodies) |msg| {
        const res = try d.handle(alloc, msg);
        defer alloc.free(res.response.?);
        const parsed = try std.json.parseFromSlice(Created, alloc, res.response.?, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqual(@intFromEnum(parsed.value.result.split), 1);
    }

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_split","params":{"scope":"window","split":1}}
    );
    try testz.expectTrue(session.pane_tree.node(@enumFromInt(1)) == null);
    try testz.expectEqual(root.split_tree.node(@enumFromInt(1)).?.axis, .row);
}
