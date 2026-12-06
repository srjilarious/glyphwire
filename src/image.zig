// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Image container formats as the headless core sees them: which of the
//! four formats a byte stream is (`detectImageFormat`), and its natural
//! size read from the header alone (`imageDimensions`), never a pixel
//! decode. Moved out of `core.zig` (review B8), which re-exports it.

const std = @import("std");

pub const ImageInfo = struct {
    width: u32,
    height: u32,
};

/// The container formats `load_image` accepts. The headless core never
/// decodes pixels -- it only measures each one's natural width/height from
/// a fixed-offset header read (`imageDimensions`) -- but it still needs to
/// know which header shape to read, so the wire `format` field is now
/// parsed (`fromName`) rather than "accepted but unchecked". Full pixel
/// decoding stays the renderer's job (glyphwire-host's zstbi/stb_image,
/// which auto-detects all four from the same bytes).
pub const ImageFormat = enum {
    png,
    jpeg,
    bmp,
    gif,

    /// Maps a wire `format` string to a variant, or null for a format the
    /// core can't measure. Accepts `"jpg"` as an alias for `jpeg`;
    /// otherwise the canonical lowercase name clients send.
    pub fn fromName(name_str: []const u8) ?ImageFormat {
        if (std.mem.eql(u8, name_str, "png")) return .png;
        if (std.mem.eql(u8, name_str, "jpeg") or std.mem.eql(u8, name_str, "jpg")) return .jpeg;
        if (std.mem.eql(u8, name_str, "bmp")) return .bmp;
        if (std.mem.eql(u8, name_str, "gif")) return .gif;
        return null;
    }

    /// The canonical wire name (always `"jpeg"`, never `"jpg"`).
    pub fn name(self: ImageFormat) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpeg",
            .bmp => "bmp",
            .gif => "gif",
        };
    }

    /// Maps an image `mimetype` (the form `glyphwire-ls` tags entries
    /// with) to a variant, or null for an image type this can't
    /// measure/display -- `image/svg+xml`, `image/webp`. Lets a client
    /// (glyphwire-shell's click-to-view) decide "is this something
    /// glyphwire-view can open?" without keeping its own list. `image/jpg`
    /// is accepted alongside the correct `image/jpeg`.
    pub fn fromMimetype(mime: []const u8) ?ImageFormat {
        if (std.mem.eql(u8, mime, "image/png")) return .png;
        if (std.mem.eql(u8, mime, "image/jpeg") or std.mem.eql(u8, mime, "image/jpg")) return .jpeg;
        if (std.mem.eql(u8, mime, "image/bmp")) return .bmp;
        if (std.mem.eql(u8, mime, "image/gif")) return .gif;
        return null;
    }
};

pub const ImageError = error{
    InvalidPng,
    InvalidJpeg,
    InvalidBmp,
    InvalidGif,
};

/// The largest image a program may hand the host (review S4). The host
/// decodes every image it is sent (stb_image, on the render thread) into
/// `width * height * 4` bytes, and a header can claim any size: a 100 KB
/// PNG saying 60000x60000 asks for 14 GiB. `load_image` / `update_image`
/// read the size from the header anyway (`imageDimensions`), so one past
/// these limits is refused there (`ImageTooLarge`) before anything is
/// stored or decoded.
///
/// The defaults fit a 61-megapixel camera's photo (9504x6336) or any
/// comic page, and cap one decode at 256 MiB; a 100-megapixel photo
/// needs `max_image_pixels` raised. `host.conf.lua`'s
/// `max_image_side` / `max_image_pixels` change them, up to the ceilings.
pub const ImageLimits = struct {
    max_side: u32 = 16384,
    max_pixels: u64 = 64 * 1024 * 1024,

    /// The most a config may raise `max_side` to. glyphwire-host builds
    /// stb_image with `STBI_MAX_DIMENSIONS` set to this, so a header
    /// that lies about its size still stops in the decoder.
    pub const ceiling_side: u32 = 32768;
    /// The most a config may raise `max_pixels` to: 1 GiB decoded.
    pub const ceiling_pixels: u64 = 256 * 1024 * 1024;

    /// `self` with each limit brought within its ceiling, and at least 1.
    pub fn clamped(self: ImageLimits) ImageLimits {
        return .{
            .max_side = std.math.clamp(self.max_side, 1, ceiling_side),
            .max_pixels = std.math.clamp(self.max_pixels, 1, ceiling_pixels),
        };
    }

    /// Whether an image of `info`'s size is within the limits.
    pub fn allows(self: ImageLimits, info: ImageInfo) bool {
        if (info.width > self.max_side or info.height > self.max_side) return false;
        return @as(u64, info.width) * info.height <= self.max_pixels;
    }
};

/// Sniffs a container format from an image's leading magic bytes -- enough
/// for a client to fill `load_image`'s `format` field from the file
/// contents rather than trusting its extension. Null for bytes matching
/// none of the four formats the core can measure.
pub fn detectImageFormat(bytes: []const u8) ?ImageFormat {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' }))
        return .png;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF)
        return .jpeg;
    if (bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M')
        return .bmp;
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a")))
        return .gif;
    return null;
}

/// Natural pixel dimensions of an image, read from `format`'s header
/// without decoding pixels. A byte stream that doesn't actually match the
/// declared `format` fails here -- that's how a wrong `load_image` hint
/// surfaces (see `Context.loadImage`).
pub fn imageDimensions(format: ImageFormat, bytes: []const u8) ImageError!ImageInfo {
    return switch (format) {
        .png => pngDimensions(bytes),
        .jpeg => jpegDimensions(bytes),
        .bmp => bmpDimensions(bytes),
        .gif => gifDimensions(bytes),
    };
}

/// Parses just the IHDR chunk's width/height from a PNG byte stream -- not
/// a decoder. Per the PNG spec, the 8-byte signature is always followed
/// immediately by the IHDR chunk (4-byte length, 4-byte "IHDR" tag, then
/// big-endian u32 width and height), so this is a fixed-offset read, not a
/// real parse.
pub fn pngDimensions(bytes: []const u8) ImageError!ImageInfo {
    const sig = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], &sig)) return ImageError.InvalidPng;
    if (!std.mem.eql(u8, bytes[12..16], "IHDR")) return ImageError.InvalidPng;
    return .{
        .width = std.mem.readInt(u32, bytes[16..20], .big),
        .height = std.mem.readInt(u32, bytes[20..24], .big),
    };
}

/// Walks a JPEG's marker segments looking for the frame header (SOFn) and
/// reads its 16-bit height/width -- not a decoder. After the `FF D8` start
/// marker, JPEG is a sequence of `FF <marker>` segments, each (bar a
/// handful of standalone markers) carrying a big-endian 2-byte length that
/// covers itself. The first SOFn segment (`FF C0`-`FF CF`, excluding the
/// non-frame `C4`/`C8`/`CC`) holds `precision(1) height(2) width(2)`.
pub fn jpegDimensions(bytes: []const u8) ImageError!ImageInfo {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return ImageError.InvalidJpeg;
    var i: usize = 2;
    while (i + 4 <= bytes.len) {
        if (bytes[i] != 0xFF) {
            i += 1;
            continue;
        }
        // A run of 0xFF bytes before the marker id is legal fill.
        var marker = bytes[i + 1];
        while (marker == 0xFF) {
            i += 1;
            if (i + 1 >= bytes.len) return ImageError.InvalidJpeg;
            marker = bytes[i + 1];
        }
        i += 2;
        // Standalone markers (no length, no payload): padding (00), TEM
        // (01), and RST0-RST7 / SOI / EOI (D0-D9).
        if (marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD9)) continue;
        if (i + 2 > bytes.len) return ImageError.InvalidJpeg;
        const seg_len = std.mem.readInt(u16, bytes[i..][0..2], .big);
        if (seg_len < 2 or i + seg_len > bytes.len) return ImageError.InvalidJpeg;
        const is_sof = marker >= 0xC0 and marker <= 0xCF and
            marker != 0xC4 and marker != 0xC8 and marker != 0xCC;
        if (is_sof) {
            if (seg_len < 7) return ImageError.InvalidJpeg;
            const p = i + 2; // past the length bytes, at `precision`
            return .{
                .height = std.mem.readInt(u16, bytes[p + 1 ..][0..2], .big),
                .width = std.mem.readInt(u16, bytes[p + 3 ..][0..2], .big),
            };
        }
        i += seg_len;
        // SOS: entropy-coded scan data follows with no further SOFn.
        if (marker == 0xDA) break;
    }
    return ImageError.InvalidJpeg;
}

/// Reads width/height from a BMP's DIB header -- not a decoder. The 14-byte
/// file header ("BM" + sizes) is followed by a DIB header whose leading
/// u32 is its own byte length: 12 for the old BITMAPCOREHEADER (u16 w/h),
/// 40 or more for BITMAPINFOHEADER and its successors (i32 w/h, where a
/// negative height just means a top-down row order). All little-endian.
pub fn bmpDimensions(bytes: []const u8) ImageError!ImageInfo {
    if (bytes.len < 26 or bytes[0] != 'B' or bytes[1] != 'M') return ImageError.InvalidBmp;
    const dib_size = std.mem.readInt(u32, bytes[14..18], .little);
    if (dib_size == 12) {
        return .{
            .width = std.mem.readInt(u16, bytes[18..20], .little),
            .height = std.mem.readInt(u16, bytes[20..22], .little),
        };
    }
    if (dib_size >= 40) {
        const w = std.mem.readInt(i32, bytes[18..22], .little);
        const h = std.mem.readInt(i32, bytes[22..26], .little);
        if (w <= 0 or h == 0) return ImageError.InvalidBmp;
        const abs_h: i64 = if (h < 0) -@as(i64, h) else h;
        return .{ .width = @intCast(w), .height = @intCast(abs_h) };
    }
    return ImageError.InvalidBmp;
}

/// Reads the logical screen width/height from a GIF header -- not a
/// decoder. The 6-byte signature ("GIF87a" / "GIF89a") is followed
/// immediately by the Logical Screen Descriptor, whose first two fields
/// are little-endian u16 width and height.
pub fn gifDimensions(bytes: []const u8) ImageError!ImageInfo {
    if (bytes.len < 10) return ImageError.InvalidGif;
    if (!std.mem.eql(u8, bytes[0..6], "GIF87a") and !std.mem.eql(u8, bytes[0..6], "GIF89a"))
        return ImageError.InvalidGif;
    return .{
        .width = std.mem.readInt(u16, bytes[6..8], .little),
        .height = std.mem.readInt(u16, bytes[8..10], .little),
    };
}

/// How an image's stored pixels have to be turned to show it upright: the
/// eight values of the EXIF/TIFF `Orientation` tag (0x0112), numbered as
/// EXIF numbers them so the wire value is the tag value unchanged. A
/// camera held sideways writes the sensor's rows as-is and records `6`
/// or `8` here instead of rotating the pixels.
///
/// The eight form the symmetry group of a rectangle, so every one is a
/// mirror (or not) followed by some clockwise quarter turns -- `parts`
/// and `fromParts` are that split, and `rotated` adds or removes a
/// quarter turn by doing arithmetic on it rather than with a table.
///
/// `draw_image` takes one of these (`orientation`, default `.normal`);
/// the renderer applies it when sampling, so the stored bytes are never
/// rewritten and the server never decodes. See `sourcePoint`.
pub const ImageOrientation = enum(u8) {
    normal = 1,
    mirror_horizontal = 2,
    rotate_180 = 3,
    mirror_vertical = 4,
    /// Mirrored across the top-left to bottom-right diagonal.
    transpose = 5,
    /// Shown turned 90 degrees clockwise.
    rotate_90_cw = 6,
    /// Mirrored across the top-right to bottom-left diagonal.
    transverse = 7,
    /// Shown turned 90 degrees counter-clockwise.
    rotate_90_ccw = 8,

    /// An EXIF tag value, or null for one outside 1-8 (a malformed tag
    /// is treated as "no orientation" by the reader, not an error).
    pub fn fromExif(value: u32) ?ImageOrientation {
        if (value < 1 or value > 8) return null;
        return @enumFromInt(@as(u8, @intCast(value)));
    }

    /// `mirror` (a horizontal flip of the stored pixels, applied first)
    /// then `quarter_turns` clockwise.
    pub const Parts = struct { mirror: bool, quarter_turns: u2 };

    pub fn parts(self: ImageOrientation) Parts {
        return switch (self) {
            .normal => .{ .mirror = false, .quarter_turns = 0 },
            .rotate_90_cw => .{ .mirror = false, .quarter_turns = 1 },
            .rotate_180 => .{ .mirror = false, .quarter_turns = 2 },
            .rotate_90_ccw => .{ .mirror = false, .quarter_turns = 3 },
            .mirror_horizontal => .{ .mirror = true, .quarter_turns = 0 },
            .transverse => .{ .mirror = true, .quarter_turns = 1 },
            .mirror_vertical => .{ .mirror = true, .quarter_turns = 2 },
            .transpose => .{ .mirror = true, .quarter_turns = 3 },
        };
    }

    pub fn fromParts(p: Parts) ImageOrientation {
        return switch (p.quarter_turns) {
            0 => if (p.mirror) .mirror_horizontal else .normal,
            1 => if (p.mirror) .transverse else .rotate_90_cw,
            2 => if (p.mirror) .mirror_vertical else .rotate_180,
            3 => if (p.mirror) .transpose else .rotate_90_ccw,
        };
    }

    pub const Turn = enum { cw, ccw };

    /// This orientation turned one more quarter clockwise or
    /// counter-clockwise: what gw-view's `r` / `Shift+R` do on top of
    /// whatever the file asked for. The mirror (if any) stays, since it
    /// is applied to the stored pixels before the turns.
    pub fn rotated(self: ImageOrientation, dir: Turn) ImageOrientation {
        var p = self.parts();
        p.quarter_turns = switch (dir) {
            .cw => p.quarter_turns +% 1,
            .ccw => p.quarter_turns -% 1,
        };
        return fromParts(p);
    }

    /// True when the image is shown on its side: its displayed width is
    /// the stored height and vice versa.
    pub fn swapsAxes(self: ImageOrientation) bool {
        return self.parts().quarter_turns % 2 == 1;
    }

    /// The image's size as shown, from its stored size.
    pub fn displayedSize(self: ImageOrientation, w: u32, h: u32) ImageInfo {
        return if (self.swapsAxes()) .{ .width = h, .height = w } else .{ .width = w, .height = h };
    }

    /// The stored-image point under displayed point `(x, y)`, for an image
    /// stored `w` x `h`. Continuous coordinates (a pixel's corners, not its
    /// centre), so mapping a displayed rectangle's four corners gives the
    /// stored rectangle's four corners exactly. The renderer does this for
    /// each image cell's texture coordinates.
    pub fn sourcePoint(self: ImageOrientation, x: f32, y: f32, w: f32, h: f32) [2]f32 {
        return switch (self) {
            .normal => .{ x, y },
            .mirror_horizontal => .{ w - x, y },
            .rotate_180 => .{ w - x, h - y },
            .mirror_vertical => .{ x, h - y },
            .transpose => .{ y, x },
            .rotate_90_cw => .{ y, h - x },
            .transverse => .{ w - y, h - x },
            .rotate_90_ccw => .{ w - y, x },
        };
    }
};

/// The EXIF orientation recorded in an image, or null when there is none
/// (or it can't be read: this never fails, since a missing or broken tag
/// just means "show it as stored"). Looks in a JPEG's APP1 `Exif` segment
/// and a PNG's `eXIf` chunk; BMP and GIF carry no EXIF. Only IFD0's
/// `Orientation` tag is read, nothing else in the block.
pub fn imageOrientation(format: ImageFormat, bytes: []const u8) ?ImageOrientation {
    const tiff = switch (format) {
        .jpeg => jpegExif(bytes),
        .png => pngExif(bytes),
        .bmp, .gif => null,
    } orelse return null;
    return tiffOrientation(tiff);
}

/// The TIFF block inside a JPEG's first `Exif` APP1 segment. Stops at the
/// start of scan: metadata segments all come before the image data.
fn jpegExif(bytes: []const u8) ?[]const u8 {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return null;
    var i: usize = 2;
    while (i + 4 <= bytes.len) {
        if (bytes[i] != 0xFF) return null;
        const marker = bytes[i + 1];
        if (marker == 0xFF) {
            i += 1; // fill byte
            continue;
        }
        i += 2;
        if (marker == 0x00 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD9)) continue;
        if (marker == 0xDA) return null;
        const seg_len = std.mem.readInt(u16, bytes[i..][0..2], .big);
        if (seg_len < 2 or i + seg_len > bytes.len) return null;
        const payload = bytes[i + 2 .. i + seg_len];
        if (marker == 0xE1 and payload.len > 6 and std.mem.eql(u8, payload[0..6], "Exif\x00\x00"))
            return payload[6..];
        i += seg_len;
    }
    return null;
}

/// The TIFF block in a PNG's `eXIf` chunk (PNG third edition), which holds
/// it with no prefix. Chunk CRCs aren't checked: a damaged chunk at worst
/// yields a wrong orientation.
fn pngExif(bytes: []const u8) ?[]const u8 {
    if (bytes.len < 8) return null;
    var i: usize = 8;
    while (i + 8 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[i..][0..4], .big);
        const kind = bytes[i + 4 .. i + 8];
        const data_start = i + 8;
        if (len > bytes.len - data_start) return null;
        if (std.mem.eql(u8, kind, "eXIf")) return bytes[data_start .. data_start + len];
        if (std.mem.eql(u8, kind, "IEND")) return null;
        i = data_start + len + 4; // + CRC
    }
    return null;
}

/// Reads tag 0x0112 (Orientation, a SHORT) from a TIFF block's first IFD.
fn tiffOrientation(tiff: []const u8) ?ImageOrientation {
    if (tiff.len < 8) return null;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, tiff[0..2], "II"))
        .little
    else if (std.mem.eql(u8, tiff[0..2], "MM"))
        .big
    else
        return null;
    if (std.mem.readInt(u16, tiff[2..4], endian) != 42) return null;
    const ifd = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd > tiff.len or tiff.len - ifd < 2) return null;
    const count = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
    var e: usize = 0;
    while (e < count) : (e += 1) {
        const at = ifd + 2 + e * 12;
        if (at + 12 > tiff.len) return null;
        if (std.mem.readInt(u16, tiff[at..][0..2], endian) != 0x0112) continue;
        // Type 3 (SHORT), count 1: the value sits in the first two bytes
        // of the value field.
        if (std.mem.readInt(u16, tiff[at + 2 ..][0..2], endian) != 3) return null;
        return ImageOrientation.fromExif(std.mem.readInt(u16, tiff[at + 8 ..][0..2], endian));
    }
    return null;
}
