// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Read-only metadata probe for the macOS library. Keep archive parsing in
//! a helper process and use the exact same reader as game-run.
const std = @import("std");
const Reader = @import("zarchive").Reader;

fn optionalFile(reader: *Reader, allocator: std.mem.Allocator, path: []const u8, limit: usize) []const u8 {
    const node = reader.lookup(path) orelse return "";
    if (!reader.isFile(node)) return "";
    return reader.readAlloc(node, allocator, limit) catch "";
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.InvalidUsage;
    const reader = try Reader.open(init.io, .cwd(), args[1], std.heap.page_allocator);
    defer reader.close();
    if (!reader.isFile(reader.lookup("eboot.bin") orelse return error.NoExecutable)) return error.NoExecutable;

    const param = optionalFile(reader, arena, "sce_sys/param.json", 1024 * 1024);
    const icon = optionalFile(reader, arena, "sce_sys/icon0.png", 8 * 1024 * 1024);
    // Library.swift reads a little-endian JSON length, JSON and remaining PNG.
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try stdout.interface.writeInt(u32, @intCast(param.len), .little);
    try stdout.interface.writeAll(param);
    try stdout.interface.writeAll(icon);
    try stdout.interface.flush();
}
