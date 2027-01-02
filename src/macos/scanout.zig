// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Present guest-written VideoOut buffers in the SwiftUI launcher. Only the
//! bundled runner receives a dedicated local socket as descriptor zero.
//! stdout and stderr remain available for guest output and diagnostics.

const std = @import("std");
const gpu = @import("gpu");
const firmware = @import("runtime").firmware;
const surfaces = @import("d3d12").surfaces;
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
    const layout = try surfaces.scanoutLayout(attr.width, attr.height, pitch, attr.tiling_mode);
    _ = try surfaces.scanoutSwapsRedBlue(attr.pixel_format);
    const allocator = std.heap.smp_allocator;
    const pixels = try allocator.alloc(u8, layout.staging_bytes);
    defer allocator.free(pixels);
    if (attr.tiling_mode == 1 and pitch == attr.width) {
        if (!submit.readGuestMemory(context, buffer.data_address, pixels)) return error.InvalidBuffer;
    } else {
        const source = try allocator.alloc(u8, layout.required_source_bytes);
        defer allocator.free(source);
        if (!submit.readGuestMemory(context, buffer.data_address, source)) return error.InvalidBuffer;
        try layout.detile(source, pixels);
    }
    try surfaces.convertScanout(pixels, attr.pixel_format);
    // Two little-endian u32 dimensions followed by tightly packed RGBA8.
    const header = [2]u32{ attr.width, attr.height };
    try send(std.mem.asBytes(&header));
    try send(pixels);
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
