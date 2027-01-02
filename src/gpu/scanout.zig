// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Guest VideoOut layout and SDR pixel conversion shared by host renderers.
const std = @import("std");
const Layout = @import("tiling.zig").Layout;
const resources = @import("resources.zig");
const parallel_copy = @import("parallel_copy.zig");

pub fn layoutFor(width: u32, height: u32, pitch: u32, tiling_mode: u32) !Layout {
    const mode: resources.TileMode = switch (tiling_mode) {
        0 => .render_target,
        1 => .linear,
        else => return error.UnsupportedScanoutLayout,
    };
    if (pitch < width or pitch > 16384) return error.InvalidPitch;
    const layout = try Layout.init(.{
        .tile_mode = mode,
        .width = width,
        .height = height,
        .row_pitch_elements = pitch,
    }, 4);
    if (width > 16384 or height > 16384 or layout.required_source_bytes > 256 * 1024 * 1024 or
        layout.staging_bytes > 256 * 1024 * 1024) return error.SurfaceBudgetExceeded;
    return layout;
}

pub fn swapsRedBlue(pixel_format: u64) !bool {
    return switch (pixel_format) {
        0, 0x8000_0000_2200_0000 => false, // RGBA8 (zero retains the legacy internal default).
        0x8000_0000_0000_0000 => true, // BGRA8.
        0x8100_0000_2200_0000 => false, // RGB10A2 SDR.
        0x8100_0000_0000_0000 => true, // BGR10A2 SDR.
        else => error.UnsupportedScanoutFormat,
    };
}

pub fn convert(pixels: []u8, pixel_format: u64) !void {
    const swap = try swapsRedBlue(pixel_format);
    if (pixels.len % 4 != 0) return error.InvalidPixelSize;
    const packed_sdr = pixel_format >> 56 == 0x81;
    if (!packed_sdr and !swap) return;
    if (pixels.len >= parallel_copy.Pool.minimum_bytes) {
        const Work = struct {
            data: []u8,
            packed_sdr: bool,
            swap: bool,
            fn run(raw: *anyopaque, first: usize, end: usize, _: usize) void {
                const work: *@This() = @ptrCast(@alignCast(raw));
                convertPixels(work.data[first * 4 .. end * 4], work.packed_sdr, work.swap);
            }
        };
        var work = Work{ .data = pixels, .packed_sdr = packed_sdr, .swap = swap };
        parallel_copy.guest_copy_pool.forRanges(pixels.len / 4, &work, Work.run);
    } else convertPixels(pixels, packed_sdr, swap);
}

fn convertPixels(pixels: []u8, packed_sdr: bool, swap: bool) void {
    var offset: usize = 0;
    while (offset < pixels.len) : (offset += 4) {
        if (packed_sdr) {
            const word = std.mem.readInt(u32, pixels[offset..][0..4], .little);
            pixels[offset] = @intCast(((word & 1023) * 255 + 511) / 1023);
            pixels[offset + 1] = @intCast((((word >> 10) & 1023) * 255 + 511) / 1023);
            pixels[offset + 2] = @intCast((((word >> 20) & 1023) * 255 + 511) / 1023);
            pixels[offset + 3] = @intCast((word >> 30) * 85);
        }
        if (swap) std.mem.swap(u8, &pixels[offset], &pixels[offset + 2]);
    }
}

test "VideoOut RGBA8, BGRA8 and packed SDR select channels without accepting PQ HDR" {
    try std.testing.expect(!try swapsRedBlue(0x8000_0000_2200_0000));
    try std.testing.expect(try swapsRedBlue(0x8000_0000_0000_0000));
    try std.testing.expect(!try swapsRedBlue(0));
    try std.testing.expectError(error.UnsupportedScanoutFormat, swapsRedBlue(0x8100_0704_2200_0000));
    for (0..1024) |code| {
        const r: u32 = @intCast(code);
        const g = (r * 7) % 1024;
        const b = 1023 - r;
        const a = r % 4;
        const packed_word = r | (g << 10) | (b << 20) | (a << 30);
        for ([_]bool{ false, true }) |swap| {
            var bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, packed_word));
            try convert(&bytes, if (swap) 0x8100_0000_0000_0000 else 0x8100_0000_2200_0000);
            const expected = [_]u8{
                @intFromFloat(@round(@as(f64, @floatFromInt(if (swap) b else r)) * 255.0 / 1023.0)),
                @intFromFloat(@round(@as(f64, @floatFromInt(g)) * 255.0 / 1023.0)),
                @intFromFloat(@round(@as(f64, @floatFromInt(if (swap) r else b)) * 255.0 / 1023.0)),
                @intCast(a * 85),
            };
            try std.testing.expectEqualSlices(u8, &expected, &bytes);
        }
    }
}

/// Read a guest allocation into tight rows. The caller owns the destination.
pub fn read(
    allocator: std.mem.Allocator,
    layout: Layout,
    context: ?*anyopaque,
    read_memory: *const fn (?*anyopaque, u64, []u8) bool,
    address: u64,
    pixels: []u8,
) !void {
    if (pixels.len != layout.staging_bytes) return error.InvalidPixelSize;
    _ = try layout.sourceRange(address);
    if (layout.block.tile_mode.isLinear() and layout.row_pitch_elements == layout.width) {
        if (!read_memory(context, address, pixels)) return error.InvalidBuffer;
        return;
    }
    const source = try allocator.alloc(u8, layout.required_source_bytes);
    defer allocator.free(source);
    if (!read_memory(context, address, source)) return error.InvalidBuffer;
    try layout.detile(source, pixels);
}

test "VideoOut removes pitch padding and decodes display tiles before converting BGRA" {
    const Memory = struct {
        fn load(context: ?*anyopaque, _: u64, dest: []u8) bool {
            const bytes: *[]u8 = @ptrCast(@alignCast(context.?));
            if (dest.len != bytes.len) return false;
            @memcpy(dest, bytes.*);
            return true;
        }
    };
    const t = std.testing;
    const bgra = [_]u8{ 0, 0, 255, 255, 255, 0, 0, 255 };
    for ([_]u32{ 0, 1, 1 }, [_]u32{ 1, 3, 1 }) |mode, pitch| {
        const layout = try layoutFor(1, 2, pitch, mode);
        var source = try t.allocator.alloc(u8, layout.required_source_bytes);
        defer t.allocator.free(source);
        @memset(source, 0xab);
        try layout.tile(&bgra, source);
        var pixels: [8]u8 = undefined;
        try read(t.allocator, layout, @ptrCast(&source), Memory.load, 0, &pixels);
        try convert(&pixels, 0x8000_0000_0000_0000);
        try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, &pixels);
    }
}
