// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz
const std = @import("std");
const cache = @import("vulkan/title_cache.zig");

/// Check only newly visible games. Both launchers invalidate the results
/// on activation, so returning from game-run picks up completed snapshots.
pub fn refresh(io: std.Io, home: []const u8, games: anytype, visible: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io, home, .{}) catch return;
    defer dir.close(io);
    refreshDir(io, dir, games, visible);
}

fn refreshDir(io: std.Io, dir: std.Io.Dir, games: anytype, visible: []const u8) void {
    const index = if (dir.statFile(io, cache.driver_path, .{})) |stat|
        cache.Index.load(dir, io, stat)
    else |_|
        cache.Index{};
    for (visible) |i| {
        const game = &games[i];
        if (game.cached != null) continue;
        game.cached = false;
        if (game.identifier_length != 9) continue;
        var id: [9]u8 = undefined;
        for (&id, game.identifier[0..9]) |*byte, c| byte.* = std.math.cast(u8, c) orelse 0;
        game.cached = cache.hasPrivateDriver(dir, io, &id) or
            (!cache.usesPrivateDriver(&id) and index.contains(&id)) or cache.hasCompute(dir, io, &id);
    }
}

test "library checks only visible slots and refreshes after activation" {
    const Game = struct {
        identifier: [9]u8,
        identifier_length: usize = 9,
        cached: ?bool = null,
    };
    var games = [_]Game{ .{ .identifier = "PPSA12345".* }, .{ .identifier = "PPSA99999".* } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = cache.driver_path, .data = "x" ** 64 });
    refreshDir(io, tmp.dir, &games, &.{1});
    try std.testing.expect(games[0].cached == null and games[1].cached == false);
    var index = cache.Index{};
    index.add(&games[1].identifier);
    try index.save(tmp.dir, io, try tmp.dir.statFile(io, cache.driver_path, .{}));
    games[1].cached = null;
    refreshDir(io, tmp.dir, &games, &.{ 1, 0 });
    try std.testing.expect(games[0].cached == false and games[1].cached == true);
}

/// Three stacked disks with a check or a dash. The two states differ in
/// shape as well as colour. GDI and cairo share the same pixel geometry.
pub fn badge(dc: anytype, comptime rounded: anytype, x: i32, y: i32, cached: bool) void {
    const bg = 0x00251f1b;
    const ink: u32 = if (cached) 0x00a4e36b else 0x009d928a;
    rounded(dc, .{ .left = x, .top = y, .right = x + 24, .bottom = y + 24 }, 12, bg);
    for ([_]i32{ 5, 10, 15 }) |dy| {
        rounded(dc, .{ .left = x + 5, .top = y + dy, .right = x + 18, .bottom = y + dy + 4 }, 4, ink);
    }
    rounded(dc, .{ .left = x + 11, .top = y + 11, .right = x + 25, .bottom = y + 25 }, 14, bg);
    if (cached) {
        for ([_]i32{ 17, 18, 19, 18, 17, 16, 15 }, 0..) |dy, i| {
            const dx: i32 = 14 + @as(i32, @intCast(i));
            rounded(dc, .{ .left = x + dx, .top = y + dy, .right = x + dx + 3, .bottom = y + dy + 3 }, 2, ink);
        }
    } else rounded(dc, .{ .left = x + 14, .top = y + 17, .right = x + 23, .bottom = y + 20 }, 2, ink);
}
