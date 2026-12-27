const Output = @This();

const std = @import("std");
const log = std.log;
const math = std.math;
const mem = std.mem;
const os = std.os;

const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const ext = wayland.client.ext;

const Lock = @import("Lock.zig");
const Prompt = @import("Prompt.zig");
const Matrix = @import("Matrix.zig");

lock: *Lock,
name: u32,
wl_output: *wl.Output,
surface: ?*wl.Surface = null,
viewport: ?*wp.Viewport = null,
lock_surface: ?*ext.SessionLockSurfaceV1 = null,
prompt: ?Prompt = null,
/// The rain below the prompt, with -matrix.
matrix: ?Matrix = null,
/// The scale of wl_output. The prompt draws its text at this scale.
scale: i32 = 1,

configured: bool = false,
// These fields are not used before the first configure is received.
width: u31 = undefined,
height: u31 = undefined,

link: wl.list.Link,

pub fn create_surface(output: *Output) !void {
    const surface = try output.lock.compositor.?.createSurface();
    output.surface = surface;

    const lock_surface = try output.lock.session_lock.?.getLockSurface(surface, output.wl_output);
    lock_surface.setListener(*Output, lock_surface_listener, output);
    output.lock_surface = lock_surface;

    output.viewport = try output.lock.viewporter.?.getViewport(surface);

    // Before the prompt, thus the rain is below the prompt.
    if (output.lock.matrix) {
        output.matrix = @as(Matrix, undefined);
        output.matrix.?.init(
            output.lock.gpa,
            output.lock.matrix_font,
            output.name ^ @as(u64, @truncate(@as(u96, @bitCast(std.Io.Clock.awake.now(output.lock.io).nanoseconds)))),
            output.lock.compositor.?,
            output.lock.subcompositor.?,
            output.lock.shm.?,
            surface,
        ) catch |err| {
            // The lock works without the rain.
            log.err("failed to create the rain: {s}", .{@errorName(err)});
            output.matrix = null;
        };
    }

    output.prompt = @as(Prompt, undefined);
    output.prompt.?.init(
        output.lock.prompt_options,
        output.lock.compositor.?,
        output.lock.subcompositor.?,
        output.lock.shm.?,
        surface,
    ) catch |err| {
        // The lock works without the prompt.
        log.err("failed to create the password prompt: {s}", .{@errorName(err)});
        output.prompt = null;
    };
}

pub fn listen(output: *Output) void {
    output.wl_output.setListener(*Output, output_listener, output);
}

fn output_listener(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
    switch (event) {
        .scale => |ev| output.scale = @max(1, ev.factor),
        .done => output.render_prompt(),
        else => {},
    }
}

/// Draws the prompt with the current password. It does nothing before the
/// first configure.
pub fn render_prompt(output: *Output) void {
    if (!output.configured) return;
    const prompt = &(output.prompt orelse return);
    prompt.render(.{
        .output_width = output.width,
        .output_height = output.height,
        .scale = output.scale,
        .codepoints = output.lock.password.codepoints(),
        .status = output.lock.status.text(),
        .status_bright = output.lock.status_bright,
        .background = output.lock.prompt_background(),
    });
}

/// Does `steps` steps of the rain and draws it. It does nothing before the
/// first configure.
pub fn step_matrix(output: *Output, load: f32, steps: u32) void {
    if (!output.configured) return;
    const matrix = &(output.matrix orelse return);
    const box = if (output.prompt) |prompt| prompt.box else null;
    matrix.step(.{
        .output_width = output.width,
        .output_height = output.height,
        .scale = output.scale,
        .load = load,
        .steps = steps,
        .keep_clear = if (box) |b| .{
            .x = b.x,
            .y = b.y,
            .width = @divFloor(b.buffer_width + output.scale - 1, output.scale),
            .height = @divFloor(b.buffer_height + output.scale - 1, output.scale),
        } else null,
    });
}

pub fn destroy(output: *Output) void {
    output.wl_output.release();
    if (output.prompt) |*prompt| prompt.deinit();
    if (output.matrix) |*matrix| matrix.deinit();
    if (output.viewport) |viewport| viewport.destroy();
    if (output.lock_surface) |lock_surface| lock_surface.destroy();
    if (output.surface) |surface| surface.destroy();

    output.link.remove();
    output.lock.gpa.destroy(output);
}

fn lock_surface_listener(
    _: *ext.SessionLockSurfaceV1,
    event: ext.SessionLockSurfaceV1.Event,
    output: *Output,
) void {
    const lock = output.lock;
    switch (event) {
        .configure => |ev| {
            output.configured = true;
            output.width = @min(std.math.maxInt(u31), ev.width);
            output.height = @min(std.math.maxInt(u31), ev.height);
            output.lock_surface.?.ackConfigure(ev.serial);
            // The commit of the new size comes first. The prompt can commit
            // the lock surface for its position, and a commit before the
            // new size would not match the configure.
            output.attach_buffer(lock.surface_buffer());
            output.render_prompt();
        },
    }
}

pub fn attach_buffer(output: *Output, buffer: *wl.Buffer) void {
    if (!output.configured) return;
    output.surface.?.attach(buffer, 0, 0);
    output.surface.?.damageBuffer(0, 0, math.maxInt(i32), math.maxInt(i32));
    output.viewport.?.setDestination(output.width, output.height);
    output.surface.?.commit();
}
