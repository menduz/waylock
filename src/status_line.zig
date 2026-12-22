//! The status line of the prompt: a third line below the password line. Its
//! text comes from the file descriptor of -status-fd, one line of text at a
//! time. The last complete line shows, and an empty line removes the status.
//! The status blinks: its color changes between the text color and the dim
//! color each 500 ms. No Wayland objects or fonts here. `zig build test` runs
//! the tests below.
//!
//!     Locked. Type your password:
//!     *******_
//!     Sleep is blocked by: firefox

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const unicode = std.unicode;

/// The maximum number of code points of the status. The rest of a longer line
/// does not show.
pub const max_codepoints = 128;

/// The maximum number of bytes of a line that the reader keeps.
const max_bytes = 4 * max_codepoints;

/// The time of one color of the blink.
pub const blink_ns = 500 * std.time.ns_per_ms;

/// Collects the bytes from the file descriptor and keeps the code points of
/// the last complete line.
pub const Reader = struct {
    /// The bytes of the line that has no newline yet.
    partial: [max_bytes]u8 = undefined,
    partial_len: usize = 0,
    codepoints: [max_codepoints]u32 = undefined,
    len: usize = 0,

    /// The code points of the status. Empty when there is no status.
    pub fn text(reader: *const Reader) []const u32 {
        return reader.codepoints[0..reader.len];
    }

    /// Adds the bytes of one read. Returns true when the status changed.
    pub fn feed(reader: *Reader, bytes: []const u8) bool {
        var changed = false;
        var rest = bytes;
        while (mem.indexOfScalar(u8, rest, '\n')) |i| {
            reader.append(rest[0..i]);
            if (reader.set(reader.partial[0..reader.partial_len])) changed = true;
            reader.partial_len = 0;
            rest = rest[i + 1 ..];
        }
        reader.append(rest);
        return changed;
    }

    /// Removes the status, for example at the end of the file. Returns true
    /// when there was a status.
    pub fn clear(reader: *Reader) bool {
        const changed = reader.len != 0;
        reader.len = 0;
        reader.partial_len = 0;
        return changed;
    }

    /// Keeps the bytes that fit. The bytes after them until the newline do
    /// not show.
    fn append(reader: *Reader, bytes: []const u8) void {
        const count = @min(bytes.len, reader.partial.len - reader.partial_len);
        @memcpy(reader.partial[reader.partial_len..][0..count], bytes[0..count]);
        reader.partial_len += count;
    }

    fn set(reader: *Reader, line: []const u8) bool {
        var new: [max_codepoints]u32 = undefined;
        const count = decode(&new, line);
        if (mem.eql(u32, new[0..count], reader.text())) return false;
        @memcpy(reader.codepoints[0..count], new[0..count]);
        reader.len = count;
        return true;
    }
};

/// Writes the code points of the UTF-8 `bytes` into `out` and returns their
/// number. An incorrect byte gives U+FFFD. A control character gives a space,
/// thus the status is always one line.
pub fn decode(out: []u32, bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and count < out.len) : (count += 1) {
        const length = unicode.utf8ByteSequenceLength(bytes[i]) catch {
            out[count] = unicode.replacement_character;
            i += 1;
            continue;
        };
        if (i + length > bytes.len) {
            // The line stops in a sequence, for example after a cut.
            out[count] = unicode.replacement_character;
            return count + 1;
        }
        const codepoint = unicode.utf8Decode(bytes[i..][0..length]) catch {
            out[count] = unicode.replacement_character;
            i += 1;
            continue;
        };
        out[count] = if (codepoint < 0x20 or codepoint == 0x7f) ' ' else codepoint;
        i += length;
    }
    return count;
}

/// True when the status has the text color at the time `now_ns` (nanoseconds
/// of a monotonic clock). Else it has the dim color.
pub fn bright(now_ns: i96) bool {
    return @mod(@divFloor(now_ns, blink_ns), 2) == 0;
}

/// The milliseconds from `now_ns` to the next change of the color, the
/// timeout of poll(). At least 1, thus poll() returns after the change.
pub fn ms_to_next_change(now_ns: i96) i32 {
    const rest = blink_ns - @mod(now_ns, blink_ns);
    return @intCast(@max(1, @divFloor(rest + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
}

fn expect_text(expected: []const u8, reader: *const Reader) !void {
    var codepoints: [max_codepoints]u32 = undefined;
    const count = decode(&codepoints, expected);
    try testing.expectEqualSlices(u32, codepoints[0..count], reader.text());
}

test "Reader: the last complete line shows" {
    var reader: Reader = .{};
    try testing.expect(reader.feed("first\nsecond\n"));
    try expect_text("second", &reader);
}

test "Reader: a line without a newline does not show yet" {
    var reader: Reader = .{};
    try testing.expect(!reader.feed("Sleep is blo"));
    try testing.expectEqual(@as(usize, 0), reader.text().len);
    try testing.expect(reader.feed("cked\n"));
    try expect_text("Sleep is blocked", &reader);
}

test "Reader: the same line again is no change" {
    var reader: Reader = .{};
    try testing.expect(reader.feed("blocked\n"));
    try testing.expect(!reader.feed("blocked\n"));
}

test "Reader: an empty line removes the status" {
    var reader: Reader = .{};
    _ = reader.feed("blocked\n");
    try testing.expect(reader.feed("\n"));
    try testing.expectEqual(@as(usize, 0), reader.text().len);
    try testing.expect(!reader.feed("\n"));
}

test "Reader: clear removes the status and the partial line" {
    var reader: Reader = .{};
    _ = reader.feed("blocked\nhalf");
    try testing.expect(reader.clear());
    try testing.expect(!reader.clear());
    try testing.expect(reader.feed("new\n"));
    try expect_text("new", &reader);
}

test "Reader: a long line is cut" {
    var reader: Reader = .{};
    const long: [2 * max_bytes]u8 = @splat('x');
    _ = reader.feed(&long);
    try testing.expect(reader.feed(&long ++ "\n"));
    try testing.expectEqual(@as(usize, max_codepoints), reader.text().len);
    try testing.expect(reader.feed("short\n"));
    try expect_text("short", &reader);
}

test "decode: UTF-8 gives code points" {
    var out: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 'a', 0xe9, 0x1f600 }, out[0..decode(&out, "a\xc3\xa9\xf0\x9f\x98\x80")]);
}

test "decode: an incorrect byte gives U+FFFD" {
    var out: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 'a', 0xfffd, 'b' }, out[0..decode(&out, "a\xffb")]);
    try testing.expectEqualSlices(u32, &.{ 'a', 0xfffd }, out[0..decode(&out, "a\xc3")]);
}

test "decode: a control character gives a space" {
    var out: [8]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 'a', ' ', 'b', ' ' }, out[0..decode(&out, "a\tb\r")]);
}

test "decode: the code points stop at the end of out" {
    var out: [2]u32 = undefined;
    try testing.expectEqual(@as(usize, 2), decode(&out, "abcdef"));
}

test "bright: the color changes each 500 ms" {
    try testing.expect(bright(0));
    try testing.expect(bright(499 * std.time.ns_per_ms));
    try testing.expect(!bright(500 * std.time.ns_per_ms));
    try testing.expect(!bright(999 * std.time.ns_per_ms));
    try testing.expect(bright(1000 * std.time.ns_per_ms));
}

test "ms_to_next_change: poll returns after the change" {
    try testing.expectEqual(@as(i32, 500), ms_to_next_change(0));
    try testing.expectEqual(@as(i32, 1), ms_to_next_change(499 * std.time.ns_per_ms + 1));
    try testing.expectEqual(@as(i32, 250), ms_to_next_change(750 * std.time.ns_per_ms));
    const now = 1234 * std.time.ns_per_ms + 5;
    const later = now + @as(i96, ms_to_next_change(now)) * std.time.ns_per_ms;
    try testing.expect(bright(now) != bright(later));
}
