// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The last font fallback: asking fontconfig for a font that has a
//! character no configured font has (`font_face`, `font_fallback`, the
//! bundled powerline subset), the way other terminals find one. It
//! should be rare: a user who lists the fallbacks they like never gets
//! here, and `font_system_fallback = false` turns it off.
//!
//! The render thread hands over codepoints the glyph atlas drew as tofu
//! (`FontAtlas.takeMissing` -> `request`). A worker thread runs `fc-match`
//! for each and reads the font it names, so a screenful of unknown
//! characters (`cat` on a binary file) never stalls a frame on hundreds
//! of `fc-match` runs. The render thread takes the answers (`takeFound`),
//! adds them (`FontAtlas.addFallbackFaceIfCovers`) and redraws: the tofu is there for
//! a frame or two, then the glyph.
//!
//! Bounded on purpose: each codepoint is asked about once, the queue
//! drops past `max_pending`, the worker stops after `max_lookups` runs,
//! and no more than `max_added` fonts are added (a CJK collection alone
//! is tens of megabytes).
//!
//! Engine-free: the lookup itself is a `Source`, `fc-match` in the host
//! and a fake in `tests/host_tests.zig`. Whether a found font really has
//! the character is checked twice: here from fontconfig's charset
//! (`system_font.resolveCodepoint`), so a miss costs no file read, and by
//! the atlas from the font itself.

const std = @import("std");
const system_font = @import("system_font.zig");

/// Codepoints waiting for the worker at most. Past this `request` drops
/// them (they stay tofu, and are not asked about again).
pub const max_pending = 64;
/// `fc-match` runs for the life of the host at most.
pub const max_lookups = 1024;
/// Fonts added through this fallback at most.
pub const max_added = 8;

/// A font the worker found for `cp`: its bytes (the lookup's `gpa`) and
/// the face index inside a collection. `release` frees it.
pub const Found = struct {
    cp: u21,
    data: []u8,
    index: i32,
};

/// A font `Source.locate` named for a codepoint: its file (`gpa`'s, the
/// worker frees it) and face index inside a collection.
pub const Located = struct {
    path: [:0]u8,
    index: i32,
};

/// Where answers come from: `systemSource` in the host. Both run on the
/// worker thread. `locate` names a font that has `cp`, or null; `load`
/// reads one, into `gpa`. Split so a font already handed back is not
/// read again for the next codepoint it has.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    locate: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, cp: u21) ?Located,
    load: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, path: [:0]const u8) ?[]u8,
};

/// Whether `cp` is worth asking about. Variation selectors, zero-width
/// joiners and marks, tag characters and surrogates are not drawn by
/// any font, so asking would only cost an `fc-match` run.
pub fn worthAsking(cp: u21) bool {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return false;
    if (cp >= 0x200b and cp <= 0x200f) return false; // zero-width space, ZWNJ, ZWJ, marks
    if (cp >= 0x2060 and cp <= 0x2064) return false; // word joiner, invisible operators
    if (cp >= 0xd800 and cp <= 0xdfff) return false; // surrogates
    if (cp >= 0xfe00 and cp <= 0xfe0f) return false; // variation selectors
    if (cp >= 0xe0000 and cp <= 0xe007f) return false; // tags
    if (cp >= 0xe0100 and cp <= 0xe01ef) return false; // variation selectors supplement
    return true;
}

pub const Lookup = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    source: Source,
    /// Called from the worker when an answer is ready, so an idle window
    /// wakes and draws it (`Server.wake` in the host). Null in tests.
    wake_ctx: ?*anyopaque = null,
    wake_fn: ?*const fn (?*anyopaque) void = null,

    mutex: std.Io.Mutex = .init,
    /// Every codepoint ever queued, so none is asked about twice.
    asked: std.AutoHashMapUnmanaged(u21, void) = .empty,
    pending: std.ArrayListUnmanaged(u21) = .empty,
    found: std.ArrayListUnmanaged(Found) = .empty,
    /// A worker is draining `pending`. One at a time.
    running: bool = false,
    stopping: bool = false,
    lookups: u32 = 0,
    /// Fonts the render thread has added (`noteAdded`).
    added: u32 = 0,
    /// Something is in `found`: read without the lock by `hasFound`.
    has_found: std.atomic.Value(bool) = .init(false),
    /// The last worker, joined before the next one starts and in `deinit`.
    thread: ?std.Thread = null,
    /// `fontId`s of fonts already handed back.
    /// Worker-only, and only one worker runs at a time.
    returned: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, source: Source) Lookup {
        return .{ .gpa = gpa, .io = io, .source = source };
    }

    /// Stops the worker after its current lookup and frees everything.
    pub fn deinit(self: *Lookup) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.mutex.unlock(self.io);
        if (self.thread) |t| t.join();
        self.thread = null;
        for (self.found.items) |f| self.gpa.free(f.data);
        self.found.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.asked.deinit(self.gpa);
        self.returned.deinit(self.gpa);
    }

    /// Queues the codepoints in `cps` that haven't been asked about and
    /// are worth asking (`worthAsking`), and starts a worker if none is
    /// running. Render thread.
    pub fn request(self: *Lookup, cps: []const u32) void {
        if (cps.len == 0) return;
        var start = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping or self.added >= max_added or self.lookups >= max_lookups) return;
            for (cps) |raw| {
                if (raw > std.math.maxInt(u21)) continue;
                const cp: u21 = @intCast(raw);
                if (!worthAsking(cp)) continue;
                const gop = self.asked.getOrPut(self.gpa, cp) catch continue;
                if (gop.found_existing) continue;
                if (self.pending.items.len >= max_pending) continue;
                self.pending.append(self.gpa, cp) catch continue;
            }
            if (self.pending.items.len > 0 and !self.running) {
                self.running = true;
                start = true;
            }
        }
        if (start) self.startWorker();
    }

    fn startWorker(self: *Lookup) void {
        // The last worker has cleared `running`, so it is returning.
        if (self.thread) |t| t.join();
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            std.log.warn("glyphwire-host: system font lookup could not start ({t})", .{err});
            self.mutex.lockUncancelable(self.io);
            self.running = false;
            self.pending.clearRetainingCapacity();
            self.mutex.unlock(self.io);
            self.thread = null;
            return;
        };
    }

    fn run(self: *Lookup) void {
        while (true) {
            const cp = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.stopping or self.pending.items.len == 0 or self.lookups >= max_lookups) {
                    self.pending.clearRetainingCapacity();
                    self.running = false;
                    return;
                }
                self.lookups += 1;
                break :blk self.pending.orderedRemove(0);
            };
            const loc = self.source.locate(self.source.ctx, self.gpa, self.io, cp) orelse continue;
            defer self.gpa.free(loc.path);
            const gop = self.returned.getOrPut(self.gpa, fontId(loc)) catch continue;
            // Already handed back for an earlier codepoint: added then
            // (and this one is drawn from it once the atlas re-scans), or
            // refused (a colour font, one stb_truetype can't open).
            if (gop.found_existing) continue;
            const data = self.source.load(self.source.ctx, self.gpa, self.io, loc.path) orelse continue;
            const f: Found = .{ .cp = cp, .data = data, .index = loc.index };
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.found.append(self.gpa, f) catch {
                    self.gpa.free(f.data);
                    continue;
                };
                self.has_found.store(true, .release);
            }
            if (self.wake_fn) |w| w(self.wake_ctx);
        }
    }

    /// Whether an answer waits for `takeFound`. Any thread.
    pub fn hasFound(self: *const Lookup) bool {
        return self.has_found.load(.acquire);
    }

    /// The oldest answer, the caller's to `release`. Render thread.
    pub fn takeFound(self: *Lookup) ?Found {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.found.items.len == 0) return null;
        const f = self.found.orderedRemove(0);
        if (self.found.items.len == 0) self.has_found.store(false, .release);
        return f;
    }

    pub fn release(self: *Lookup, f: Found) void {
        self.gpa.free(f.data);
    }

    /// The render thread added a font from an answer. Past `max_added`
    /// nothing more is asked about.
    pub fn noteAdded(self: *Lookup) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.added += 1;
    }
};

/// A font file and face, as one key for `Lookup.returned`.
fn fontId(loc: Located) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(loc.path);
    h.update(std.mem.asBytes(&loc.index));
    return h.final();
}

/// The `Source` for the host: `fc-match` (`system_font.resolveCodepoint`),
/// then the file it names read whole. `environ_map` is what `fc-match`
/// runs with (see `system_font.resolve` on why it is passed explicitly).
pub fn systemSource(environ_map: *const std.process.Environ.Map) Source {
    return .{ .ctx = @constCast(environ_map), .locate = systemLocate, .load = systemLoad };
}

/// Font files past this are not read: no font worth a fallback is.
const max_font_bytes = 64 * 1024 * 1024;

fn systemLocate(ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, cp: u21) ?Located {
    const environ_map: *const std.process.Environ.Map = @ptrCast(@alignCast(ctx.?));
    const m = system_font.resolveCodepoint(gpa, io, environ_map, cp) orelse return null;
    return .{ .path = @constCast(m.path), .index = m.index };
}

fn systemLoad(_: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, path: [:0]const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_font_bytes)) catch |err| {
        std.log.warn("glyphwire-host: system fallback font '{s}' could not be read: {t}", .{ path, err });
        return null;
    };
}
