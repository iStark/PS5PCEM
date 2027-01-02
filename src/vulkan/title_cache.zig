// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Only credit titles included in a successful driver snapshot. Discard
//! attribution for the shared blob if it is removed or replaced.
const std = @import("std");
const Dir = std.Io.Dir;
// SPIR-V compiled for combined samplers is incompatible with the Metal layout.
pub const device_suffix = if (@import("builtin").os.tag == .macos) "-separate-samplers" else "";
pub const driver_path = "vulkan_pipeline_cache.bin";
const index_path = "vulkan_pipeline_titles.bin";
pub const maximum_module_bytes = 16 * 1024 * 1024;
pub const maximum_driver_bytes = 4 * 1024 * 1024 * 1024;
pub const raiden_path = "out/shader-cache/PPSA08832/" ++ driver_path;

pub fn usesPrivateDriver(id: []const u8) bool {
    return std.ascii.eqlIgnoreCase(id, "PPSA08832");
}

fn number(id: []const u8) ?usize {
    if (id.len != 9 or !std.ascii.eqlIgnoreCase(id[0..4], "PPSA")) return null;
    var n: usize = 0;
    for (id[4..]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn stamp(stat: Dir.Stat) [40]u8 {
    var bytes: [40]u8 = undefined;
    bytes[0..8].* = "PS5PCEM1".*;
    std.mem.writeInt(u64, bytes[8..16], @bitCast(stat.inode), .little);
    std.mem.writeInt(u64, bytes[16..24], stat.size, .little);
    std.mem.writeInt(i128, bytes[24..40], stat.mtime.nanoseconds, .little);
    return bytes;
}

pub const Index = struct {
    // One bit per possible five-digit PPSA suffix, fixed at 12.5 kB.
    bits: [100000 / 8]u8 = @splat(0),

    pub fn add(self: *Index, id: []const u8) void {
        const n = number(id) orelse return;
        self.bits[n / 8] |= @as(u8, 1) << @intCast(n % 8);
    }

    pub fn contains(self: *const Index, id: []const u8) bool {
        const n = number(id) orelse return false;
        return self.bits[n / 8] & (@as(u8, 1) << @intCast(n % 8)) != 0;
    }

    pub fn load(dir: Dir, io: std.Io, stat: Dir.Stat) Index {
        if (stat.kind != .file or stat.size <= 32 or stat.size > maximum_driver_bytes) return .{};
        const file = dir.openFile(io, index_path, .{}) catch return .{};
        defer file.close(io);
        const expected = stamp(stat);
        var header: [40]u8 = undefined;
        if ((file.readPositionalAll(io, &header, 0) catch return .{}) != header.len or
            !std.mem.eql(u8, &expected, &header)) return .{};
        var index: Index = undefined;
        if ((file.readPositionalAll(io, &index.bits, header.len) catch return .{}) != index.bits.len) return .{};
        return index;
    }

    pub fn save(self: *const Index, dir: Dir, io: std.Io, stat: Dir.Stat) !void {
        const header = stamp(stat);
        var file = try dir.createFileAtomic(io, index_path, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writePositionalAll(io, &header, 0);
        try file.file.writePositionalAll(io, &self.bits, header.len);
        try file.replace(io);
    }
};

pub fn hasPrivateDriver(dir: Dir, io: std.Io, id: []const u8) bool {
    if (!usesPrivateDriver(id)) return false;
    const file = dir.openFile(io, raiden_path, .{}) catch return false;
    defer file.close(io);
    const len = file.length(io) catch return false;
    var header: [32]u8 = undefined;
    return len > header.len and len <= maximum_driver_bytes and
        (file.readPositionalAll(io, &header, 0) catch return false) == header.len and
        std.mem.readInt(u32, header[0..4], .little) == header.len and
        std.mem.readInt(u32, header[4..8], .little) == 1;
}

/// Older installations have no driver index. A nonempty compute catalog
/// still gives us independent evidence for a specific title.
pub fn hasCompute(dir: Dir, io: std.Io, id: []const u8) bool {
    _ = number(id) orelse return false;
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "out/shader-cache/{s}/compute-v1", .{id}) catch return false;
    var root = dir.openDir(io, path, .{ .iterate = true }) catch return false;
    defer root.close(io);
    var devices = root.iterate();
    while (devices.next(io) catch null) |device| {
        if (device.kind != .directory or device.name.len != 50 + device_suffix.len or !std.mem.endsWith(u8, device.name, device_suffix) or device.name[8] != '-' or device.name[17] != '-') continue;
        var catalog = root.openDir(io, device.name, .{ .iterate = true }) catch continue;
        defer catalog.close(io);
        var entries = catalog.iterate();
        while (entries.next(io) catch null) |entry| {
            if (entry.kind != .file or entry.name.len != 20 or !std.mem.endsWith(u8, entry.name, ".spv")) continue;
            _ = std.fmt.parseInt(u64, entry.name[0..16], 16) catch continue;
            const file = catalog.openFile(io, entry.name, .{}) catch continue;
            defer file.close(io);
            const len = file.length(io) catch continue;
            if (len < 20 or len % 4 != 0 or len > maximum_module_bytes) continue;
            var magic: [4]u8 = undefined;
            if ((file.readPositionalAll(io, &magic, 0) catch continue) == magic.len and
                std.mem.readInt(u32, &magic, .little) == 0x07230203) return true;
        }
    }
    return false;
}

test "library credits a title only for the matching driver snapshot or a compute module" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = driver_path, .data = "x" ** 64 });
    const stat = try dir.statFile(io, driver_path, .{});
    var index = Index.load(dir, io, stat);
    try std.testing.expect(!index.contains("PPSA08832"));
    index.add("PPSA08832");
    index.add("PPSA99999");
    try index.save(dir, io, stat);
    const loaded = Index.load(dir, io, stat);
    try std.testing.expect(loaded.contains("PPSA08832") and loaded.contains("PPSA99999"));
    try std.testing.expect(!loaded.contains("PPSA08833") and !loaded.contains("PPSA../.."));
    index.add("PPSA08833");
    try index.save(dir, io, stat);
    try std.testing.expect(Index.load(dir, io, stat).contains("PPSA08833"));
    try dir.writeFile(io, .{ .sub_path = driver_path, .data = "y" ** 80 });
    try std.testing.expect(!Index.load(dir, io, try dir.statFile(io, driver_path, .{})).contains("PPSA08832"));
    const folder = "out/shader-cache/PPSA08832/compute-v1/000010de-00002482-603091e4ca7c7d15ef670dc3bf805afd" ++ device_suffix;
    try dir.createDirPath(io, folder);
    try dir.writeFile(io, .{ .sub_path = raiden_path, .data = "x" ** 64 });
    try std.testing.expect(!hasPrivateDriver(dir, io, "PPSA08832"));
    try dir.writeFile(io, .{ .sub_path = raiden_path, .data = "\x20\x00\x00\x00\x01\x00\x00\x00" ++ ("x" ** 48) });
    try std.testing.expect(hasPrivateDriver(dir, io, "PPSA08832"));
    try std.testing.expect(!hasPrivateDriver(dir, io, "PPSA08833"));
    try std.testing.expect(!hasCompute(dir, io, "PPSA08832"));
    const path = folder ++ "/0000000000000123.spv";
    try dir.writeFile(io, .{ .sub_path = path, .data = "x" ** 20 });
    try std.testing.expect(!hasCompute(dir, io, "PPSA08832"));
    try dir.writeFile(io, .{ .sub_path = path, .data = "\x03\x02\x23\x07" ++ ("\x00" ** 16) });
    try std.testing.expect(hasCompute(dir, io, "PPSA08832"));
}
