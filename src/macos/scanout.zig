// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Present rendered and guest-written VideoOut buffers in the SwiftUI launcher. Only the
//! bundled runner receives a dedicated local socket as descriptor zero.
//! stdout and stderr remain available for guest output and diagnostics.

const std = @import("std");
const gpu = @import("gpu");
const firmware = @import("runtime").firmware;
const submit = firmware.libs.agc_submit;

var presenting: std.atomic.Value(bool) = .init(false);
var failed: std.atomic.Value(bool) = .init(false);

pub fn attach(space: *anyopaque) void {
    submit.attachBackend(.{
        .context = space,
        .vtable = &.{
            .read = submit.readGuestMemory,
            .write = submit.writeGuestMemory,
            .flip = flip,
        },
    });
}

fn flip(context: ?*anyopaque, value: gpu.state.Flip) bool {
    const buffer = firmware.video_out.resolveFlip(value) orelse return true;
    if (presenting.swap(true, .acquire)) return true;
    defer presenting.store(false, .release);
    present(context, buffer) catch |err| {
        if (!failed.swap(true, .monotonic))
            std.debug.print("[VideoOut] Cannot present guest buffer: {s}\n", .{@errorName(err)});
    };
    // A skipped frame must still release the guest's pending flip.
    return true;
}

fn present(context: ?*anyopaque, buffer: firmware.video_out.Registration) !void {
    const attr = buffer.attribute;
    if (attr.width > 7680 or attr.height > 4320) return error.InvalidExtent;
    const pitch = if (attr.pitch_in_pixels == 0) attr.width else attr.pitch_in_pixels;
    const layout = try gpu.scanout.layoutFor(attr.width, attr.height, pitch, attr.tiling_mode);
    _ = try gpu.scanout.swapsRedBlue(attr.pixel_format);
    const allocator = std.heap.smp_allocator;
    const pixels = try allocator.alloc(u8, layout.staging_bytes);
    defer allocator.free(pixels);
    try gpu.scanout.read(allocator, layout, context, submit.readGuestMemory, buffer.data_address, pixels);
    try gpu.scanout.convert(pixels, attr.pixel_format);
    try sendRgba(attr.width, attr.height, attr.width * 4, pixels);
}

/// Pixels are borrowed for this call. Drop concurrent flips before writing a
/// header, so the stream never contains interleaved frames.
pub fn presentRgba(width: u32, height: u32, pitch: u32, pixels: []const u8) bool {
    if (presenting.swap(true, .acquire)) return true;
    defer presenting.store(false, .release);
    sendRgba(width, height, pitch, pixels) catch |err| {
        if (!failed.swap(true, .monotonic))
            std.debug.print("[VideoOut] Cannot present rendered frame: {s}\n", .{@errorName(err)});
        return false;
    };
    return true;
}

fn sendRgba(width: u32, height: u32, pitch: u32, pixels: []const u8) !void {
    if (width == 0 or height == 0 or width > 7680 or height > 4320) return error.InvalidExtent;
    const row = width * 4;
    if (pitch < row or pixels.len < @as(usize, height - 1) * pitch + row) return error.InvalidBuffer;
    // Two little-endian u32 dimensions followed by tightly packed RGBA8.
    const header = [2]u32{ width, height };
    try send(std.mem.asBytes(&header));
    if (pitch == row) return send(pixels[0 .. @as(usize, row) * height]);
    for (0..height) |y| try send(pixels[y * pitch ..][0..row]);
}

fn send(bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(0, bytes[offset..].ptr, bytes.len - offset);
        if (n < 0 and std.c.errno(n) == .INTR) continue;
        if (n <= 0) return error.LauncherDisconnected;
        offset += @intCast(n);
    }
}
