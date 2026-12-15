// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! The runner and the launcher share a local, per-title set of unlocks.
//! Exclusive creation keeps the original unlock time even across processes.
const std = @import("std");

pub const Id = [9]u8;
pub const capacity = 10000;
pub const Set = std.StaticBitSet(capacity);

pub fn titleId(text: anytype) ?Id {
    if (text.len != 9) return null;
    var id: Id = undefined;
    for (text, 0..) |c, i| {
        if (c > 127 or !std.ascii.isAlphanumeric(@intCast(c))) return null;
        id[i] = std.ascii.toUpper(@intCast(c));
    }
    return id;
}

pub fn record(io: std.Io, home: std.Io.Dir, id: Id, number: u16) !bool {
    if (number >= capacity or titleId(&id) == null) return error.InvalidTrophy;
    var storage: [48]u8 = undefined;
    const directory = try std.fmt.bufPrint(&storage, "trophies/{s}", .{id});
    try home.createDirPath(io, directory);
    const path = try std.fmt.bufPrint(&storage, "trophies/{s}/{d:0>4}.unlocked", .{ id, number });
    const file = home.createFile(io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return false,
        else => return err,
    };
    file.close(io);
    return true;
}

pub fn load(io: std.Io, home: std.Io.Dir, id: Id) Set {
    var unlocked = Set.initEmpty();
    if (titleId(&id) == null) return unlocked;
    var storage: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&storage, "trophies/{s}", .{id}) catch unreachable;
    var directory = home.openDir(io, path, .{ .iterate = true }) catch return unlocked;
    defer directory.close(io);
    var iterator = directory.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or entry.name.len != "0000.unlocked".len or
            !std.mem.eql(u8, entry.name[4..], ".unlocked")) continue;
        const number = std.fmt.parseUnsigned(u16, entry.name[0..4], 10) catch continue;
        if (number < capacity) unlocked.set(number);
    }
    return unlocked;
}

test "local trophies are isolated by title and cannot be awarded twice" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const id = titleId("PPSA26050").?;
    try std.testing.expect(titleId("../escape") == null);
    try std.testing.expect(try record(io, temp.dir, id, 42));
    try std.testing.expect(!try record(io, temp.dir, id, 42));
    try std.testing.expect(load(io, temp.dir, id).isSet(42));
    try std.testing.expectEqual(@as(usize, 0), load(io, temp.dir, "PPSA00000".*).count());
}
