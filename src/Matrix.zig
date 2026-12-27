//! The digital rain of tmatrix (github.com/M4444/tmatrix) behind the password
//! prompt, with -matrix, in the glyphs of the film: mirrored half-width
//! katakana, digits and some symbols. The load of the CPUs controls the rain:
//! an idle system gives few drops, a busy system gives many drops.
//!
//! Each output has a Matrix: a subsurface of the lock surface, below the
//! prompt. Its buffer is transparent except for the glyphs, thus the color of
//! the lock surface shows around them. With the rain, the lock surface keeps
//! the -init-color, and the box of the prompt shows the color of the state. Lock.zig has one Driver for all
//! outputs: it gives the time of the next step and the load of the CPUs.
//!
//! Rain has the drops and the cells, without Wayland objects or fonts. Each
//! buffer keeps the cells that it shows, thus a frame draws only the cells
//! that changed. A frame waits for the frame callback of the last frame, thus
//! an output that is off draws nothing.
//!
//! The load is the CPU use of the kwm bar: the "cpu" line of /proc/stat,
//! each second. It includes the CPU time of waylock.
//!
//! An error here must never stop the lock. Thus each error is logged, and the
//! output then shows no rain.
const Matrix = @This();

const std = @import("std");
const fmt = std.fmt;
const log = std.log;
const math = std.math;
const mem = std.mem;
const posix = std.posix;
const system = posix.system;
const testing = std.testing;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const pixman = @import("pixman");
const fcft = @import("fcft");

/// The steps of the rain in one second.
pub const steps_per_second = 20;
const step_ns = std.time.ns_per_s / steps_per_second;
/// The time between two samples of the load: the interval of the CPU widget
/// of the kwm bar.
const sample_ns = 1000 * std.time.ns_per_ms;

/// The font of the rain: a monospace font with the half-width katakana in a
/// half-width cell, thus the katakana and the digits make even columns.
/// Unifont has all of them. Its glyphs have 16 pixels at 12 points and 96
/// DPI, thus each scale gives sharp glyphs. "style=Regular" selects its
/// OpenType file, which scales; the bitmap files have only 16 pixels.
pub const default_font = "Unifont:style=Regular:size=12";
const fallback_font = "monospace:size=12";

/// The characters of the rain, as in the film: the half-width katakana
/// (U+FF66 to U+FF9D), mirrored, then digits and some symbols.
const katakana_first = 0xff66;
const katakana_last = 0xff9d;
/// The first `mirrored` characters of charset are mirrored.
const mirrored = katakana_last - katakana_first + 1;
const others = "0123456789Z:.\"=*+-<>|";
const charset: [mirrored + others.len]u21 = blk: {
    var chars: [mirrored + others.len]u21 = undefined;
    for (0..mirrored) |i| chars[i] = katakana_first + i;
    for (others, mirrored..) |c, i| chars[i] = c;
    break :blk chars;
};

/// The chance of a new drop in a free column in one step: from `spawn_idle`
/// at load 0 to `spawn_busy` at load 1.
const spawn_idle: f32 = 0.0008;
const spawn_busy: f32 = 0.06;
/// The rows of a drop in one step, before the load makes it faster.
const speed_min: f32 = 0.3;
const speed_max: f32 = 1.0;
/// At load 1, the drops are this much faster.
const speed_busy: f32 = 0.6;
/// The chance that a glyph in a trail changes in one step.
const glitch_chance: f32 = 0.02;
/// The chance of a bold glyph: brighter green.
const bold_chance: f32 = 0.3;

const head_color: u24 = 0xe8ffe8;
const bright_color: u24 = 0x5cff5c;
const normal_color: u24 = 0x00c000;
const dim_color: u24 = 0x006400;

// The load of the CPUs, as the CPU widget of the kwm bar (src/wm/widgets/cpu.zig
// of kwm): the "cpu" line of /proc/stat, each second.

/// The counters of the "cpu" line of /proc/stat.
const Counters = struct {
    total: u64 = 0,
    idle: u64 = 0,

    /// The use since `last`, in percent.
    fn percent(self: Counters, last: Counters) u8 {
        const delta_total = self.total -| last.total;
        const delta_idle = self.idle -| last.idle;
        return if (delta_total == 0) 0 else @intCast(@min(100, (delta_total -| delta_idle) * 100 / delta_total));
    }
};

/// The counters of the "cpu" line of `stat` (the text of /proc/stat):
///     cpu  user nice system idle iowait irq softirq steal ...
/// A line without '\n' at its end is not complete: null.
fn parse_stat(stat: []const u8) ?Counters {
    const line_end = mem.indexOfScalar(u8, stat, '\n') orelse return null;
    var fields = mem.tokenizeScalar(u8, stat[0..line_end], ' ');
    if (!mem.eql(u8, fields.next() orelse return null, "cpu")) return null;
    var values: [8]u64 = @splat(0);
    for (&values) |*v| {
        v.* = fmt.parseInt(u64, fields.next() orelse break, 10) catch 0;
    }
    var counters: Counters = .{ .idle = values[3] + values[4] };
    for (values) |v| counters.total += v;
    return counters;
}

fn read_stat() ?Counters {
    // The "cpu" line is the first line of /proc/stat.
    var buffer: [512]u8 = undefined;
    const fd = posix.openatZ(posix.AT.FDCWD, "/proc/stat", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = system.close(fd);
    const count = posix.read(fd, &buffer) catch return null;
    return parse_stat(buffer[0..count]);
}

/// One for all outputs: the time of the next step and the load of the CPUs.
pub const Driver = struct {
    /// The load of all CPUs, from 0 to 1.
    load: f32 = 0,
    last: ?Counters = null,
    next_sample_ns: i96 = 0,
    next_step_ns: ?i96 = null,

    /// The timeout of poll(), in milliseconds, to the next step. At least 1.
    pub fn timeout(driver: *const Driver, now_ns: i96) i32 {
        const next = driver.next_step_ns orelse return 1;
        if (next <= now_ns) return 1;
        return @intCast(@max(1, @divFloor(next - now_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));
    }

    /// The number of steps to do now. After a long time without steps (for
    /// example a suspend), at most a few steps, thus the rain does not jump.
    pub fn tick(driver: *Driver, now_ns: i96) u32 {
        if (now_ns >= driver.next_sample_ns) {
            driver.next_sample_ns = now_ns + sample_ns;
            driver.sample();
        }
        const next = driver.next_step_ns orelse {
            driver.next_step_ns = now_ns + step_ns;
            return 1;
        };
        if (now_ns < next) return 0;
        const late: u64 = @intCast(@divFloor(now_ns - next, step_ns));
        if (late >= 3) {
            driver.next_step_ns = now_ns + step_ns;
            return 3;
        }
        driver.next_step_ns = next + @as(i96, @intCast(late + 1)) * step_ns;
        return @intCast(late + 1);
    }

    fn sample(driver: *Driver) void {
        const counters = read_stat() orelse return;
        defer driver.last = counters;
        const last = driver.last orelse return;
        driver.load = @as(f32, @floatFromInt(counters.percent(last))) / 100;
    }
};

// The rain, without Wayland objects or fonts.

pub const Shade = enum(u8) {
    none,
    /// The end of a tail.
    dim,
    normal,
    /// A bold glyph in a trail.
    bright,
    /// The first glyph of a drop.
    head,
};

/// What a cell shows. A cell with the shade none shows nothing, and its glyph
/// is 0.
pub const Cell = struct {
    glyph: u8 = 0,
    shade: Shade = .none,

    fn eql(a: Cell, b: Cell) bool {
        return a.glyph == b.glyph and a.shade == b.shade;
    }
};

const Drop = struct {
    col: u16,
    /// The row of the head. It moves `speed` rows in each step.
    head: f32,
    speed: f32,
    length: u16,

    fn head_row(drop: Drop) i32 {
        return @intFromFloat(@floor(drop.head));
    }

    /// The glyphs at the end of the tail have the dim shade.
    fn dim_length(drop: Drop) u16 {
        return @max(1, drop.length / 4);
    }
};

/// The bit of a mark for a bold glyph. The other bits are an index in charset.
const bold_bit: u8 = 0x80;
comptime {
    std.debug.assert(charset.len < bold_bit);
}

pub const Rain = struct {
    cols: u16 = 0,
    rows: u16 = 0,
    /// The glyph of each cell, row by row: an index in charset, with
    /// bold_bit. A head writes a new mark in each cell that it enters.
    marks: []u8 = &.{},
    /// The cells after the last step, row by row.
    cells: []Cell = &.{},
    drops: std.ArrayList(Drop) = .empty,
    /// For each column, the row of the highest tail end and the speed of the
    /// slowest drop. A new drop waits for the tail end, and it is not faster
    /// than the drops below it, thus the drops of a column do not overlap.
    tops: []f32 = &.{},
    slowest: []f32 = &.{},
    prng: std.Random.DefaultPrng,

    pub fn init(seed: u64) Rain {
        return .{ .prng = .init(seed) };
    }

    pub fn deinit(rain: *Rain, gpa: mem.Allocator) void {
        rain.free(gpa);
        rain.drops.deinit(gpa);
    }

    fn free(rain: *Rain, gpa: mem.Allocator) void {
        gpa.free(rain.marks);
        gpa.free(rain.cells);
        gpa.free(rain.tops);
        gpa.free(rain.slowest);
        rain.marks = &.{};
        rain.cells = &.{};
        rain.tops = &.{};
        rain.slowest = &.{};
        rain.cols = 0;
        rain.rows = 0;
    }

    /// A new size removes all drops.
    pub fn resize(rain: *Rain, gpa: mem.Allocator, cols: u16, rows: u16) !void {
        if (cols == rain.cols and rows == rain.rows) return;
        rain.free(gpa);
        rain.drops.clearRetainingCapacity();
        const count = @as(usize, cols) * rows;
        rain.marks = try gpa.alloc(u8, count);
        @memset(rain.marks, 0);
        rain.cells = try gpa.alloc(Cell, count);
        @memset(rain.cells, .{});
        rain.tops = try gpa.alloc(f32, cols);
        rain.slowest = try gpa.alloc(f32, cols);
        rain.cols = cols;
        rain.rows = rows;
    }

    pub fn cell(rain: *const Rain, col: u16, row: u16) Cell {
        return rain.cells[@as(usize, row) * rain.cols + col];
    }

    /// Moves the drops, changes some glyphs, adds new drops for `load` (0 to
    /// 1) and sets the cells.
    pub fn step(rain: *Rain, gpa: mem.Allocator, load: f32) void {
        if (rain.cols == 0 or rain.rows == 0) return;
        const random = rain.prng.random();
        const rows: f32 = @floatFromInt(rain.rows);

        // Move the drops. A drop goes when its tail is below the last row.
        var i: usize = 0;
        while (i < rain.drops.items.len) {
            const drop = &rain.drops.items[i];
            const old_row = drop.head_row();
            drop.head += drop.speed;
            var row = old_row + 1;
            while (row <= drop.head_row()) : (row += 1) rain.write(drop.col, row, random);
            if (drop.head - @as(f32, @floatFromInt(drop.length)) >= rows) {
                _ = rain.drops.swapRemove(i);
                continue;
            }
            i += 1;
        }

        // The glitches: some glyphs of the trails change, as in tmatrix.
        for (rain.drops.items) |drop| {
            const head = drop.head_row();
            var row = head - @as(i32, drop.length) + 1;
            while (row < head) : (row += 1) {
                if (random.float(f32) < glitch_chance) rain.write(drop.col, row, random);
            }
        }

        // New drops. A busy system gives many.
        @memset(rain.tops, math.inf(f32));
        @memset(rain.slowest, math.inf(f32));
        for (rain.drops.items) |drop| {
            const top = drop.head - @as(f32, @floatFromInt(drop.length));
            rain.tops[drop.col] = @min(rain.tops[drop.col], top);
            rain.slowest[drop.col] = @min(rain.slowest[drop.col], drop.speed);
        }
        const load_clamped = math.clamp(load, 0, 1);
        const chance = spawn_idle + (spawn_busy - spawn_idle) * load_clamped;
        const faster = 1 + speed_busy * load_clamped;
        for (0..rain.cols) |col| {
            // One empty row between two drops of a column.
            if (rain.tops[col] < 1) continue;
            if (random.float(f32) >= chance) continue;
            const speed = @min(
                rain.slowest[col],
                (speed_min + (speed_max - speed_min) * random.float(f32)) * faster,
            );
            const length_max = @max(4, rain.rows * 2 / 3);
            const drop: Drop = .{
                .col = @intCast(col),
                .head = 0,
                .speed = speed,
                .length = random.intRangeAtMost(u16, 3, length_max),
            };
            rain.drops.append(gpa, drop) catch break;
            rain.write(drop.col, 0, random);
        }

        // The cells. Where drops overlap, the brighter shade shows.
        @memset(rain.cells, .{});
        for (rain.drops.items) |drop| {
            const head = drop.head_row();
            const tail = head - @as(i32, drop.length) + 1;
            const dim_from = tail + drop.dim_length();
            var row = @max(0, tail);
            while (row <= @min(head, @as(i32, rain.rows) - 1)) : (row += 1) {
                const index = @as(usize, @intCast(row)) * rain.cols + drop.col;
                const mark = rain.marks[index];
                const shade: Shade = if (row == head)
                    .head
                else if (row < dim_from)
                    .dim
                else if (mark & bold_bit != 0)
                    .bright
                else
                    .normal;
                const old = &rain.cells[index];
                if (@backingInt(shade) > @backingInt(old.shade)) {
                    old.* = .{ .glyph = mark & ~bold_bit, .shade = shade };
                }
            }
        }
    }

    fn write(rain: *Rain, col: u16, row: i32, random: std.Random) void {
        if (row < 0 or row >= rain.rows) return;
        var mark = random.uintLessThan(u8, charset.len);
        if (random.float(f32) < bold_chance) mark |= bold_bit;
        rain.marks[@as(usize, @intCast(row)) * rain.cols + col] = mark;
    }

    fn lit(rain: *const Rain) usize {
        var count: usize = 0;
        for (rain.cells) |c| count += @intFromBool(c.shade != .none);
        return count;
    }
};

// The subsurface.

/// A wl_buffer in shared memory, with a pixman image of the same memory, and
/// the cells that it shows.
const Buffer = struct {
    matrix: *Matrix,
    wl_buffer: ?*wl.Buffer = null,
    image: ?*pixman.Image = null,
    data: []align(std.heap.page_size_min) u8 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    shown: []Cell = &.{},
    busy: bool = false,

    fn init(buffer: *Buffer, width: i32, height: i32, cells: usize) !void {
        buffer.deinit();
        const matrix = buffer.matrix;

        const stride = width * 4;
        const size: usize = @intCast(stride * height);

        const shown = try matrix.gpa.alloc(Cell, cells);
        errdefer matrix.gpa.free(shown);
        @memset(shown, .{});

        const fd = try posix.memfd_create("waylock-matrix", std.os.linux.MFD.CLOEXEC);
        defer _ = system.close(fd);
        switch (posix.errno(system.ftruncate(fd, @intCast(size)))) {
            .SUCCESS => {},
            else => return error.Truncate,
        }

        // A new memfd has only zero bytes: transparent.
        const data = try posix.mmap(
            null,
            size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(data);

        const pool = try matrix.shm.createPool(fd, @intCast(size));
        defer pool.destroy();

        const wl_buffer = try pool.createBuffer(0, width, height, stride, .argb8888);
        errdefer wl_buffer.destroy();
        wl_buffer.setListener(*Buffer, buffer_listener, buffer);

        const image = pixman.Image.createBitsNoClear(
            .a8r8g8b8,
            width,
            height,
            @ptrCast(data.ptr),
            stride,
        ) orelse return error.OutOfMemory;

        buffer.* = .{
            .matrix = matrix,
            .wl_buffer = wl_buffer,
            .image = image,
            .data = data,
            .width = width,
            .height = height,
            .shown = shown,
        };
    }

    fn deinit(buffer: *Buffer) void {
        if (buffer.wl_buffer) |wl_buffer| wl_buffer.destroy();
        if (buffer.image) |image| _ = image.unref();
        if (buffer.data.len > 0) posix.munmap(buffer.data);
        buffer.matrix.gpa.free(buffer.shown);
        buffer.* = .{ .matrix = buffer.matrix };
    }

    fn buffer_listener(_: *wl.Buffer, event: wl.Buffer.Event, buffer: *Buffer) void {
        switch (event) {
            .release => buffer.busy = false,
        }
    }

    /// Makes the pixels of a cell transparent.
    fn clear(buffer: *Buffer, x: i32, y: i32, width: i32, height: i32) void {
        const stride: usize = @intCast(buffer.width * 4);
        const start: usize = @intCast(x * 4);
        const len: usize = @intCast(width * 4);
        var row = y;
        while (row < y + height) : (row += 1) {
            const offset = @as(usize, @intCast(row)) * stride + start;
            @memset(buffer.data[offset..][0..len], 0);
        }
    }
};

/// The values of a step, from Output.zig.
pub const State = struct {
    output_width: u31,
    output_height: u31,
    scale: i32,
    load: f32,
    /// The number of steps from Driver.tick().
    steps: u32,
    /// The rain does not show in this rectangle (the prompt), in the
    /// coordinates of the surface (logical pixels).
    keep_clear: ?struct { x: i32, y: i32, width: i32, height: i32 } = null,
};

gpa: mem.Allocator,
font_name: [:0]const u8,
shm: *wl.Shm,
surface: *wl.Surface,
subsurface: *wl.Subsurface,
font: ?*fcft.Font = null,
font_scale: i32 = 0,
/// The glyph of each character of charset in `font`.
glyphs: [charset.len]?Glyph = @splat(null),
/// The solid fill of each shade, except none.
fills: [4]?*pixman.Image = @splat(null),
cell_width: i32 = 1,
cell_height: i32 = 1,
rain: Rain,
buffers: [2]Buffer,
/// The callback of the last frame. The next frame waits for it.
frame: ?*wl.Callback = null,
/// The buffer of the last commit. A buffer with the same cells needs no new
/// commit.
attached: ?*Buffer = null,
/// The rain is broken after an error. It stays empty.
failed: bool = false,

/// Makes the subsurface of the rain above `parent`. Make it before the
/// subsurface of the prompt, thus it is below the prompt. The caller must not
/// move the Matrix after this call: the buffers point to it.
pub fn init(
    matrix: *Matrix,
    gpa: mem.Allocator,
    font_name: [:0]const u8,
    seed: u64,
    compositor: *wl.Compositor,
    subcompositor: *wl.Subcompositor,
    shm: *wl.Shm,
    parent: *wl.Surface,
) !void {
    const surface = try compositor.createSurface();
    errdefer surface.destroy();
    const subsurface = try subcompositor.getSubsurface(surface, parent);
    errdefer subsurface.destroy();
    // A frame shows at once, without a commit of the parent.
    subsurface.setDesync();

    // The input goes to the lock surface below.
    const region = try compositor.createRegion();
    defer region.destroy();
    surface.setInputRegion(region);

    matrix.* = .{
        .gpa = gpa,
        .font_name = font_name,
        .shm = shm,
        .surface = surface,
        .subsurface = subsurface,
        .rain = .init(seed),
        .buffers = .{ .{ .matrix = matrix }, .{ .matrix = matrix } },
    };
    for (&matrix.fills, [_]u24{ dim_color, normal_color, bright_color, head_color }) |*fill, rgb| {
        fill.* = pixman.Image.createSolidFill(&pixman_color(rgb)) orelse return error.OutOfMemory;
    }
}

pub fn deinit(matrix: *Matrix) void {
    for (&matrix.buffers) |*buffer| buffer.deinit();
    for (matrix.fills) |fill| if (fill) |image| {
        _ = image.unref();
    };
    matrix.free_glyphs();
    if (matrix.font) |font| font.destroy();
    if (matrix.frame) |frame| frame.destroy();
    matrix.rain.deinit(matrix.gpa);
    matrix.subsurface.destroy();
    matrix.surface.destroy();
}

/// Does the steps of the rain, then draws a frame when the compositor showed
/// the last one.
pub fn step(matrix: *Matrix, state: State) void {
    if (matrix.failed) return;
    matrix.step_or_fail(state) catch |err| {
        log.err("failed to draw the rain: {s}", .{@errorName(err)});
        matrix.failed = true;
        // No rain: an empty surface.
        matrix.surface.attach(null, 0, 0);
        matrix.surface.commit();
    };
}

fn step_or_fail(matrix: *Matrix, state: State) !void {
    try matrix.load_font(state.scale);

    const width: i32 = @as(i32, state.output_width) * state.scale;
    const height: i32 = @as(i32, state.output_height) * state.scale;
    const cols: u16 = @intCast(math.clamp(@divFloor(width, matrix.cell_width), 1, math.maxInt(u16)));
    const rows: u16 = @intCast(math.clamp(@divFloor(height, matrix.cell_height), 1, math.maxInt(u16)));
    try matrix.rain.resize(matrix.gpa, cols, rows);

    for (0..state.steps) |_| matrix.rain.step(matrix.gpa, state.load);

    if (matrix.frame != null) return;
    const buffer = for (&matrix.buffers) |*buffer| {
        if (!buffer.busy) break buffer;
    } else return;

    if (buffer.width != width or buffer.height != height or buffer.shown.len != matrix.rain.cells.len) {
        try buffer.init(width, height, matrix.rain.cells.len);
    }

    // The cells below the prompt, with one cell around it.
    var clear: struct { col0: i32 = 0, col1: i32 = -1, row0: i32 = 0, row1: i32 = -1 } = .{};
    if (state.keep_clear) |box| {
        clear = .{
            .col0 = @divFloor(box.x * state.scale, matrix.cell_width) - 1,
            .col1 = @divFloor((box.x + box.width) * state.scale, matrix.cell_width) + 1,
            .row0 = @divFloor(box.y * state.scale, matrix.cell_height) - 1,
            .row1 = @divFloor((box.y + box.height) * state.scale, matrix.cell_height) + 1,
        };
    }

    // Draw the cells that changed since this buffer showed. The damage is
    // one rectangle for each run of changed cells in a column.
    var changed = false;
    for (0..cols) |col| {
        var run_start: ?u16 = null;
        for (0..rows) |row| {
            const in_clear = col >= clear.col0 and col <= clear.col1 and
                row >= clear.row0 and row <= clear.row1;
            const target: Cell = if (in_clear) .{} else matrix.rain.cell(@intCast(col), @intCast(row));
            const index = row * cols + col;
            const differs = !target.eql(buffer.shown[index]);
            if (differs) {
                matrix.draw_cell(buffer, @intCast(col), @intCast(row), target);
                buffer.shown[index] = target;
                changed = true;
                if (run_start == null) run_start = @intCast(row);
            } else if (run_start) |start| {
                matrix.damage_run(@intCast(col), start, @intCast(row));
                run_start = null;
            }
        }
        if (run_start) |start| matrix.damage_run(@intCast(col), start, rows);
    }
    if (!changed and matrix.surface_has(buffer)) return;

    matrix.surface.setBufferScale(state.scale);
    matrix.surface.attach(buffer.wl_buffer.?, 0, 0);
    const frame = try matrix.surface.frame();
    frame.setListener(*Matrix, frame_listener, matrix);
    matrix.frame = frame;
    matrix.surface.commit();
    buffer.busy = true;
    matrix.attached = buffer;
}

fn surface_has(matrix: *const Matrix, buffer: *const Buffer) bool {
    return matrix.attached == buffer;
}

fn damage_run(matrix: *Matrix, col: u16, row0: u16, row1: u16) void {
    matrix.surface.damageBuffer(
        @as(i32, col) * matrix.cell_width,
        @as(i32, row0) * matrix.cell_height,
        matrix.cell_width,
        @as(i32, row1 - row0) * matrix.cell_height,
    );
}

fn draw_cell(matrix: *Matrix, buffer: *Buffer, col: u16, row: u16, target: Cell) void {
    const x = @as(i32, col) * matrix.cell_width;
    const y = @as(i32, row) * matrix.cell_height;
    buffer.clear(x, y, matrix.cell_width, matrix.cell_height);
    if (target.shade == .none) return;
    const glyph = matrix.glyphs[target.glyph] orelse return;

    // The glyph stays in its cell: a cell clears only its own pixels.
    const glyph_x = x + glyph.x;
    const glyph_y = y + glyph.y;
    const x0 = @max(x, glyph_x);
    const y0 = @max(y, glyph_y);
    const x1 = @min(x + matrix.cell_width, glyph_x + glyph.width);
    const y1 = @min(y + matrix.cell_height, glyph_y + glyph.height);
    if (x1 <= x0 or y1 <= y0) return;

    // A color glyph (an emoji) has its own colors. Other glyphs are a mask
    // for the color of the shade.
    const fill = matrix.fills[@backingInt(target.shade) - 1].?;
    pixman.Image.composite32(
        .over,
        if (glyph.color) glyph.pix else fill,
        if (glyph.color) null else glyph.pix,
        buffer.image.?,
        @intCast(x0 - glyph_x),
        @intCast(y0 - glyph_y),
        @intCast(x0 - glyph_x),
        @intCast(y0 - glyph_y),
        @intCast(x0),
        @intCast(y0),
        @intCast(x1 - x0),
        @intCast(y1 - y0),
    );
}

fn frame_listener(callback: *wl.Callback, event: wl.Callback.Event, matrix: *Matrix) void {
    switch (event) {
        .done => {
            callback.destroy();
            matrix.frame = null;
        },
    }
}

/// A glyph of charset, ready to draw.
const Glyph = struct {
    /// The mask for the color of the shade, or the colors of a color glyph
    /// (an emoji).
    pix: *pixman.Image,
    color: bool,
    /// A mirrored glyph has its own image. Else fcft keeps the image.
    owned: bool,
    /// The place of the image in its cell.
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

/// The font at `scale`, its glyphs and the size of a cell. A new scale loads
/// the font again.
fn load_font(matrix: *Matrix, scale: i32) !void {
    if (matrix.font != null and matrix.font_scale == scale) return;
    matrix.free_glyphs();
    if (matrix.font) |font| font.destroy();
    matrix.font = null;

    var names = [_][*:0]const u8{ matrix.font_name.ptr, fallback_font };
    var attributes: [16]u8 = undefined;
    const dpi = try fmt.bufPrintSentinel(&attributes, "dpi={d}", .{96 * scale}, 0);
    const font = try fcft.Font.fromName(&names, dpi.ptr);
    matrix.font = font;
    matrix.font_scale = scale;

    // The cell comes from the glyphs, not from the line height of the font
    // (a CJK font has much space between lines). As in the film, the glyphs
    // of a column are close, and there is space between the columns.
    var raw: [charset.len]?*const fcft.Glyph = @splat(null);
    var advance: i32 = 1;
    var top: i32 = 1;
    var bottom: i32 = 0;
    for (charset, &raw, 0..) |c, *slot, i| {
        const glyph = font.rasterizeCharUtf32(c, .default) catch continue;
        slot.* = glyph;
        advance = @max(advance, glyph.advance.x);
        // The height comes from the katakana and the digits. A symbol that
        // is taller (for example '|') is cut at the edges of its cell.
        if (glyph.height == 0 or i >= mirrored + 10) continue;
        top = @max(top, glyph.y);
        bottom = @max(bottom, glyph.height - glyph.y);
    }
    const width = advance + @divFloor(advance, 2);
    const gap = @max(1, @divFloor(top + bottom, 8));
    matrix.cell_width = width;
    matrix.cell_height = top + bottom + gap;
    const baseline = @divFloor(gap, 2) + top;
    log.debug("rain: cells of {d}x{d} pixels", .{ width, matrix.cell_height });

    for (raw, 0..) |maybe_glyph, i| {
        const glyph = maybe_glyph orelse continue;
        const color = glyph.pix.getFormat() == .a8r8g8b8;
        // A glyph narrower than the cell is in the center of the cell.
        const left = @divFloor(width - glyph.advance.x, 2);
        var result: Glyph = .{
            .pix = glyph.pix,
            .color = color,
            .owned = false,
            .x = left + glyph.x,
            .y = baseline - glyph.y,
            .width = glyph.width,
            .height = glyph.height,
        };
        if (i < mirrored and !color and glyph.width > 0 and glyph.height > 0) {
            result.pix = try mirror(glyph);
            result.owned = true;
            result.x = left + glyph.advance.x - glyph.x - glyph.width;
        }
        matrix.glyphs[i] = result;
    }
}

fn free_glyphs(matrix: *Matrix) void {
    for (matrix.glyphs) |maybe_glyph| {
        const glyph = maybe_glyph orelse continue;
        if (glyph.owned) _ = glyph.pix.unref();
    }
    matrix.glyphs = @splat(null);
}

/// A new a8 image with the mask of `glyph`, mirrored left to right.
fn mirror(glyph: *const fcft.Glyph) !*pixman.Image {
    const image = pixman.Image.createBits(.a8, glyph.width, glyph.height, null, 0) orelse
        return error.OutOfMemory;
    pixman.Image.composite32(.src, glyph.pix, null, image, 0, 0, 0, 0, 0, 0, glyph.width, glyph.height);
    const data: [*]u8 = @ptrCast(image.getData().?);
    const stride: usize = @intCast(image.getStride());
    for (0..@intCast(glyph.height)) |row| {
        mem.reverse(u8, data[row * stride ..][0..@intCast(glyph.width)]);
    }
    return image;
}

fn pixman_color(rgb: u24) pixman.Color {
    return .{
        .red = @as(u16, @as(u8, @truncate(rgb >> 16))) * 0x101,
        .green = @as(u16, @as(u8, @truncate(rgb >> 8))) * 0x101,
        .blue = @as(u16, @as(u8, @truncate(rgb))) * 0x101,
        .alpha = 0xffff,
    };
}

test "parse_stat: the counters of the cpu line, as the kwm bar" {
    const first = parse_stat("cpu  100 0 100 800 0 0 0 0 0 0\ncpu0 1 2 3 4 5 6 7 8 0 0\n").?;
    try testing.expectEqual(@as(u64, 1000), first.total);
    try testing.expectEqual(@as(u64, 800), first.idle);
    // 100 busy of 200: idle and iowait are not busy.
    const second = parse_stat("cpu  200 0 100 850 50 0 0 0 0 0\n").?;
    try testing.expectEqual(@as(u8, 50), second.percent(first));
    try testing.expectEqual(@as(u8, 0), second.percent(second));
    try testing.expectEqual(null, parse_stat("intr 1 2 3\n"));
    try testing.expectEqual(null, parse_stat("cpu  200 0 1"));
}

test "Driver: a step each 50 ms, at most 3 after a long time" {
    var driver: Driver = .{ .next_sample_ns = math.maxInt(i96) };
    try testing.expectEqual(@as(u32, 1), driver.tick(0));
    try testing.expectEqual(@as(u32, 0), driver.tick(10 * std.time.ns_per_ms));
    try testing.expectEqual(@as(i32, 40), driver.timeout(10 * std.time.ns_per_ms));
    try testing.expectEqual(@as(u32, 1), driver.tick(50 * std.time.ns_per_ms));
    try testing.expectEqual(@as(u32, 2), driver.tick(150 * std.time.ns_per_ms));
    try testing.expectEqual(@as(u32, 3), driver.tick(10 * std.time.ns_per_s));
}

fn lit_after(load: f32, steps: usize) !usize {
    var rain: Rain = .init(1);
    defer rain.deinit(testing.allocator);
    try rain.resize(testing.allocator, 200, 60);
    for (0..steps) |_| rain.step(testing.allocator, load);
    return rain.lit();
}

test "Rain: a busy system gives more glyphs" {
    const idle = try lit_after(0, 200);
    const busy = try lit_after(1, 200);
    try testing.expect(busy > 5 * @max(1, idle));
}

test "Rain: a drop has a head below its trail, and goes after the last row" {
    var rain: Rain = .init(1);
    defer rain.deinit(testing.allocator);
    try rain.resize(testing.allocator, 1, 10);
    try rain.drops.append(testing.allocator, .{ .col = 0, .head = 3, .speed = 1, .length = 4 });
    rain.write(0, 3, rain.prng.random());
    // Load 0 and one column: almost never a new drop.
    rain.step(testing.allocator, 0);
    try testing.expectEqual(Shade.head, rain.cell(0, 4).shade);
    try testing.expectEqual(Shade.none, rain.cell(0, 5).shade);
    try testing.expectEqual(Shade.dim, rain.cell(0, 1).shade);
    try testing.expect(rain.cell(0, 2).shade == .normal or rain.cell(0, 2).shade == .bright);
    try testing.expectEqual(Shade.none, rain.cell(0, 0).shade);
    for (0..10) |_| rain.step(testing.allocator, 0);
    try testing.expectEqual(@as(usize, 0), rain.drops.items.len);
}

test "Rain: the drops of a column do not overlap" {
    var rain: Rain = .init(7);
    defer rain.deinit(testing.allocator);
    try rain.resize(testing.allocator, 4, 40);
    for (0..2000) |_| {
        rain.step(testing.allocator, 1);
        for (rain.drops.items, 0..) |a, i| for (rain.drops.items[i + 1 ..]) |b| {
            if (a.col != b.col) continue;
            const upper, const lower = if (a.head < b.head) .{ a, b } else .{ b, a };
            try testing.expect(upper.head < lower.head - @as(f32, @floatFromInt(lower.length)));
        };
    }
}
