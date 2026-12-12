// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's end of the learner model: gw-yomi's `learn` log and model,
//! opened where `read.conf.lua` says, plus the per-bubble word scan study
//! mode underlines from.
//!
//! The UI owns one `Study` (when `learn` is on) and calls `record` for
//! everything worth remembering -- a lookup, a known/unknown mark, a quiz
//! answer, an Anki card. Each event goes to this machine's log file and
//! straight into the in-memory model, so the dialog's underlines change
//! the moment a word is looked up or marked.

const std = @import("std");
const gw_yomi = @import("gw_yomi");
const learn = gw_yomi.learn;
const dict = gw_yomi.dict;
const config = @import("config.zig");

/// The log directory `conf` names: `learn_dir`, or `learn/` under the
/// config directory. Null when neither is available. Owned.
pub fn logDir(alloc: std.mem.Allocator, conf: *const config.ReadConfig, config_dir: ?[]const u8) !?[]u8 {
    if (conf.learn_dir.len > 0) return try alloc.dupe(u8, conf.learn_dir);
    const dir = config_dir orelse return null;
    return try std.fs.path.join(alloc, &.{ dir, "learn" });
}

/// `learn_device`, else the hostname, else "desktop". Borrows `buf`.
pub fn deviceName(conf: *const config.ReadConfig, buf: *[std.posix.HOST_NAME_MAX]u8) []const u8 {
    if (conf.learn_device.len > 0) return conf.learn_device;
    return std.posix.gethostname(buf) catch "desktop";
}

/// Folds every event in `dir` into a fresh model at `level`.
pub fn loadModel(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, level: learn.Level) !learn.Model {
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const events = try learn.loadDir(arena.allocator(), io, dir);
    var model = learn.Model.init(alloc, level);
    errdefer model.deinit();
    for (events) |ev| try model.apply(ev);
    return model;
}

pub const Study = struct {
    alloc: std.mem.Allocator,
    log: learn.Log,
    model: learn.Model,
    order: dict.FrequencyOrder,
    /// The words of the bubble last scanned, so a redraw of the same
    /// bubble doesn't run a dictionary lookup per word again. Keyed by
    /// the bubble's text, since that is what the scan depends on.
    scanned: ?struct { text: []u8, tokens: []learn.Token } = null,

    pub fn open(alloc: std.mem.Allocator, io: std.Io, conf: *const config.ReadConfig, config_dir: ?[]const u8) !?Study {
        if (!conf.learn) return null;
        const dir = (try logDir(alloc, conf, config_dir)) orelse return null;
        defer alloc.free(dir);
        var host: [std.posix.HOST_NAME_MAX]u8 = undefined;
        var log = try learn.Log.init(alloc, io, dir, deviceName(conf, &host));
        errdefer log.deinit();
        const model = try loadModel(alloc, io, dir, conf.learn_level);
        return .{ .alloc = alloc, .log = log, .model = model, .order = conf.frequency_order };
    }

    pub fn deinit(self: *Study) void {
        self.dropScan();
        self.model.deinit();
        self.log.deinit();
    }

    fn dropScan(self: *Study) void {
        const s = self.scanned orelse return;
        self.alloc.free(s.text);
        learn.freeTokens(self.alloc, s.tokens);
        self.scanned = null;
    }

    /// Stamps `ev` (id, time, device), appends it to the log and folds it
    /// into the model. A failed write is logged, not returned: losing one
    /// event is no reason to interrupt reading.
    pub fn record(self: *Study, ev: learn.Event) void {
        var e = ev;
        var id_buf: [33]u8 = undefined;
        e.ts = self.log.now();
        e.id = self.log.newId(&id_buf, e.ts);
        e.device = self.log.device;
        self.log.append(e) catch |err| std.log.warn("gw-read: couldn't write the learner log '{s}' ({t})", .{ self.log.path, err });
        self.model.apply(e) catch {};
    }

    /// The words in `text`, scanned once per distinct bubble. Borrowed
    /// until the next call with different text.
    pub fn tokens(self: *Study, d: *dict.Dict, freq: ?*dict.Dict, text: []const u8) []const learn.Token {
        if (self.scanned) |s| if (std.mem.eql(u8, s.text, text)) return s.tokens;
        self.dropScan();
        const toks = learn.scan(self.alloc, d, freq, self.order, text) catch return &.{};
        const copy = self.alloc.dupe(u8, text) catch {
            learn.freeTokens(self.alloc, toks);
            return &.{};
        };
        self.scanned = .{ .text = copy, .tokens = toks };
        return toks;
    }

    pub fn status(self: *const Study, t: learn.Token) learn.Status {
        return self.model.status(t.key, t.frequency, self.order);
    }
};
