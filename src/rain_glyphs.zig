//! The glyphs of the rain of Matrix.zig, compiled into waylock: the rain needs
//! no font and no fontconfig at run time. rain_glyphs.hex has them, from GNU
//! Unifont (its license is in rain_glyphs.OFL.txt): 8x16 pixels, one bit per
//! pixel. A scale of the output gives each pixel as a square of scale x scale
//! pixels, thus the glyphs are sharp at each scale.
//!
//! No Wayland objects or fonts here. `zig build test` runs the tests below.

const std = @import("std");
const fmt = std.fmt;
const mem = std.mem;
const testing = std.testing;

/// The size of a glyph in rain_glyphs.hex, in pixels at scale 1.
pub const width = 8;
pub const height = 16;

/// The rows of a glyph, top row first. The most significant bit of a row is
/// its left pixel.
pub const Bitmap = [height]u8;

/// The characters of the rain, as in the film: the half-width katakana
/// (U+FF66 to U+FF9D), mirrored, then digits and some symbols.
const katakana_first = 0xff66;
const katakana_last = 0xff9d;
/// The first `mirrored` characters of charset are mirrored.
pub const mirrored = katakana_last - katakana_first + 1;
const others = "0123456789Z:.\"=*+-<>|";
pub const charset: [mirrored + others.len]u21 = blk: {
    var chars: [mirrored + others.len]u21 = undefined;
    for (0..mirrored) |i| chars[i] = katakana_first + i;
    for (others, mirrored..) |c, i| chars[i] = c;
    break :blk chars;
};

/// The bitmap of each character of charset, the katakana mirrored.
pub const bitmaps: [charset.len]Bitmap = blk: {
    @setEvalBranchQuota(1_000_000);
    const found = parse(@embedFile("rain_glyphs.hex"));
    var result: [charset.len]Bitmap = undefined;
    for (found, charset, &result, 0..) |maybe_glyph, c, *bitmap, i| {
        const glyph = maybe_glyph orelse
            @compileError(fmt.comptimePrint("rain_glyphs.hex has no 8x16 glyph for U+{X:0>4}", .{c}));
        bitmap.* = if (i < mirrored) mirror(glyph) else glyph;
    }
    break :blk result;
};

/// The glyph of each character of charset in `text`, in the .hex format of
/// Unifont: a line "XXXX:" + 32 hex digits for an 8x16 glyph. A line with
/// '#' first is a comment. Null for a character without an 8x16 glyph.
fn parse(text: []const u8) [charset.len]?Bitmap {
    var result: [charset.len]?Bitmap = @splat(null);
    var lines = mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        const colon = mem.indexOfScalar(u8, line, ':') orelse continue;
        const code = fmt.parseInt(u21, line[0..colon], 16) catch continue;
        const index = mem.indexOfScalar(u21, &charset, code) orelse continue;
        const digits = line[colon + 1 ..];
        if (digits.len != 2 * height) continue;
        var bitmap: Bitmap = undefined;
        for (&bitmap, 0..) |*row, r| {
            row.* = fmt.parseInt(u8, digits[2 * r ..][0..2], 16) catch break;
        } else result[index] = bitmap;
    }
    return result;
}

/// `bitmap`, mirrored left to right.
fn mirror(bitmap: Bitmap) Bitmap {
    var result: Bitmap = undefined;
    for (bitmap, &result) |row, *out| out.* = @bitReverse(row);
    return result;
}

/// The rows with ink of the katakana and the digits: from `top` to before
/// `bottom`. A symbol that is taller (for example '|') is cut at these rows.
pub const ink: struct { top: u8, bottom: u8 } = blk: {
    @setEvalBranchQuota(100_000);
    var top: u8 = height;
    var bottom: u8 = 0;
    for (bitmaps[0 .. mirrored + 10]) |bitmap| {
        for (bitmap, 0..) |row, r| if (row != 0) {
            top = @min(top, r);
            bottom = @max(bottom, r + 1);
        };
    }
    break :blk .{ .top = top, .bottom = bottom };
};

/// The cell of a glyph, in pixels at scale 1. As in the film, the glyphs of
/// a column are close, and there is space between the columns.
pub const cell: struct {
    width: u8,
    height: u8,
    /// The place of the mask of a glyph (the ink rows) in its cell.
    glyph_x: u8,
    glyph_y: u8,
} = blk: {
    const rows: u8 = ink.bottom - ink.top;
    const gap: u8 = @max(1, rows / 8);
    const cell_width: u8 = width + width / 2;
    break :blk .{
        .width = cell_width,
        .height = rows + gap,
        .glyph_x = (cell_width - width) / 2,
        .glyph_y = gap / 2,
    };
};

/// The size of the mask of a glyph at `scale`: the ink rows only.
pub fn mask_width(scale: u8) usize {
    return @as(usize, width) * scale;
}

pub fn mask_height(scale: u8) usize {
    return @as(usize, ink.bottom - ink.top) * scale;
}

/// Writes the ink rows of `bitmap` at `scale` into the a8 mask `out`, with
/// `stride` bytes per row: 0xff for ink, 0 for the other pixels.
pub fn write_mask(bitmap: Bitmap, scale: u8, out: []u8, stride: usize) void {
    std.debug.assert(stride >= mask_width(scale));
    std.debug.assert(out.len >= stride * mask_height(scale));
    for (bitmap[ink.top..ink.bottom], 0..) |bits, r| {
        for (0..scale) |sy| {
            const line = out[(r * scale + sy) * stride ..][0..mask_width(scale)];
            for (0..width) |x| {
                const on = bits & (@as(u8, 0x80) >> @intCast(x)) != 0;
                @memset(line[x * scale ..][0..scale], if (on) 0xff else 0);
            }
        }
    }
}

test "bitmaps: each character has a glyph with ink" {
    for (bitmaps) |bitmap| {
        var any: u8 = 0;
        for (bitmap) |row| any |= row;
        try testing.expect(any != 0);
    }
}

test "bitmaps: the katakana are mirrored, the others are not" {
    const found = parse(@embedFile("rain_glyphs.hex"));
    // U+FF76 (half-width ka) is not symmetric.
    const ka = 0xff76 - katakana_first;
    try testing.expectEqual(mirror(found[ka].?), bitmaps[ka]);
    try testing.expect(!mem.eql(u8, &found[ka].?, &bitmaps[ka]));
    const seven = mirrored + mem.indexOfScalar(u8, others, '7').?;
    try testing.expectEqual(found[seven].?, bitmaps[seven]);
}

test "parse: a comment, a missing glyph and a 16x16 glyph give no glyph" {
    const text =
        \\# 0030:00000000000000000000000000000000
        \\0031:0000000000000000000000000000000000000000000000000000000000000000
        \\0032:000000000000000000000000000000FF
        \\0041:000000000000000000000000000000FF
    ;
    const found = parse(text);
    const digit = mirrored + mem.indexOfScalar(u8, others, '0').?;
    try testing.expectEqual(null, found[digit]);
    try testing.expectEqual(null, found[digit + 1]);
    try testing.expectEqual(null, found[digit + 3]);
    const two = found[digit + 2].?;
    try testing.expectEqual(@as(u8, 0xff), two[15]);
    try testing.expectEqual(@as(u8, 0), two[0]);
}

test "mirror: the left pixel goes to the right" {
    var bitmap: Bitmap = @splat(0);
    bitmap[3] = 0b1100_0001;
    try testing.expectEqual(@as(u8, 0b1000_0011), mirror(bitmap)[3]);
    try testing.expectEqual(bitmap, mirror(mirror(bitmap)));
}

test "cell: the ink rows fit, with space between the columns" {
    try testing.expect(ink.top < ink.bottom);
    try testing.expect(cell.height > ink.bottom - ink.top);
    try testing.expect(cell.width > width);
    try testing.expect(cell.glyph_y + (ink.bottom - ink.top) <= cell.height);
}

test "write_mask: each pixel is a square of scale x scale" {
    var bitmap: Bitmap = @splat(0);
    bitmap[ink.top] = 0b1000_0001;
    const scale = 2;
    const stride = comptime mask_width(scale) + 3;
    var out: [stride * height * scale]u8 = @splat(0xaa);
    write_mask(bitmap, scale, &out, stride);
    for (0..scale) |sy| {
        const line = out[sy * stride ..];
        try testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0, 0 }, line[0..4]);
        try testing.expectEqualSlices(u8, &.{ 0, 0, 0xff, 0xff }, line[mask_width(scale) - 4 .. mask_width(scale)]);
        // The padding of the stride stays.
        try testing.expectEqual(@as(u8, 0xaa), line[mask_width(scale)]);
    }
    // The next ink row is empty.
    if (ink.bottom - ink.top > 1) {
        try testing.expectEqual(@as(u8, 0), out[scale * stride]);
    }
}
