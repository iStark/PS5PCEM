// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! The local trophy sink only consumes explicit, posted _UnlockTrophy events.
//! Other UDS telemetry remains offline. Never retain a guest pointer.
const std = @import("std");
const abi = @import("../abi.zig");
const errno = @import("../errno.zig");
const memory = @import("kernel_memory.zig");
const progress = @import("../trophy_progress.zig");

const Target = struct { io: std.Io, home: std.Io.Dir, id: progress.Id };
const Event = struct { token: u64 = 0, number: ?u16 = null };
var mutex: @import("memory").HostMutex = .{};
var target: ?Target = null;
var events: [256]Event = @splat(.{});
var next_token: u64 = 2;

pub fn attach(io: std.Io, home: std.Io.Dir, title: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    @memset(&events, .{});
    target = if (progress.titleId(title)) |id| .{ .io = io, .home = home, .id = id } else null;
}

pub fn detach() void {
    mutex.lock();
    defer mutex.unlock();
    target = null;
    @memset(&events, .{});
}

fn matches(address: u64, comptime name: []const u8) bool {
    if (address < 0x10000) return false;
    const expected = name ++ "\x00";
    if (memory.attachedAddressSpace()) |space| {
        var lease = space.borrowReadable(address, expected.len) orelse return false;
        defer lease.release();
        return std.mem.eql(u8, lease.bytes, expected);
    }
    if (!@import("memory").isHostRangeReadable(address, expected.len)) return false;
    const ptr: [*]const u8 = @ptrFromInt(address);
    return std.mem.eql(u8, ptr[0..expected.len], expected);
}

fn writeToken(output: u64, token: u64) void {
    if (memory.attachedAddressSpace()) |space| space.notifyGuestWrite(output, @sizeOf(u64));
    const pointer: *align(1) u64 = @ptrFromInt(output);
    pointer.* = token;
}

pub fn create(name: u64, _: u64, event_out: u64, properties_out: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (event_out == 0 and properties_out == 0) return errno.KernelError.efault.raw();
    for ([_]u64{ event_out, properties_out }) |ptr| {
        if (ptr != 0 and !memory.isGuestRangeWritable(ptr, @sizeOf(u64))) return errno.KernelError.efault.raw();
    }
    const unlock = matches(name, "_UnlockTrophy");
    mutex.lock();
    const token = next_token;
    next_token +%= 2;
    if (next_token == 0) next_token = 2;
    if (unlock and target != null and event_out != 0) {
        for (&events) |*event| {
            if (event.token != 0) continue;
            event.* = .{ .token = token };
            break;
        } else {
            mutex.unlock();
            return errno.KernelError.enomem.raw();
        }
    }
    mutex.unlock();
    // Event and root property object are opaque, pointer-sized ABI outputs.
    if (event_out != 0) writeToken(event_out, token);
    if (properties_out != 0) writeToken(properties_out, token + 1);
    return errno.ok;
}

fn findLocked(token: u64) ?*Event {
    if (token == 0) return null;
    for (&events) |*event| if (event.token == token) return event;
    return null;
}

pub fn setInt(object: u64, key: u64, value: u32) callconv(abi.guest) i32 {
    if (object & 1 == 0 or !matches(key, "_trophy_id")) return errno.ok;
    mutex.lock();
    defer mutex.unlock();
    if (findLocked(object - 1)) |event| {
        event.number = if (value < progress.capacity) @intCast(value) else null;
    }
    return errno.ok;
}

pub fn post(_: u64, _: u64, token: u64, _: u64) callconv(abi.guest) i32 {
    const sink, const number = snapshot: {
        mutex.lock();
        defer mutex.unlock();
        const event = findLocked(token) orelse return errno.ok;
        break :snapshot .{ target orelse return errno.ok, event.number orelse return errno.ok };
    };
    const fresh = progress.record(sink.io, sink.home, sink.id, number) catch |err| {
        std.debug.print("[trophy] {s} #{d} save failed: {s}\n", .{ sink.id, number, @errorName(err) });
        return errno.ok;
    };
    if (fresh) std.debug.print("[trophy] {s} unlocked #{d}\n", .{ sink.id, number });
    return errno.ok;
}

pub fn destroy(token: u64) callconv(abi.guest) i32 {
    mutex.lock();
    defer mutex.unlock();
    if (findLocked(token)) |event| event.* = .{};
    return errno.ok;
}

test "only an explicit posted UDS unlock awards a local trophy" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const id = "PPSA26050".*;
    attach(t.io, tmp.dir, &id);
    defer detach();
    var event: u64 = 0;
    var property: u64 = 0;
    const key = @intFromPtr("_trophy_id".ptr);
    try t.expectEqual(errno.ok, create(@intFromPtr("_UnlockTrophy".ptr), 0, @intFromPtr(&event), @intFromPtr(&property), 0, 0));
    try t.expect(event != 0 and property != event);
    try t.expectEqual(errno.ok, setInt(property, key, 7));
    try t.expectEqual(@as(usize, 0), progress.load(t.io, tmp.dir, id).count());
    try t.expectEqual(errno.ok, post(1, 1, event, 0));
    try t.expectEqual(errno.ok, post(1, 1, event, 0));
    try t.expectEqual(errno.ok, destroy(event));
    try t.expectEqual(errno.ok, setInt(property, key, 8));
    try t.expectEqual(errno.ok, post(1, 1, event, 0));
    try t.expectEqual(errno.ok, create(@intFromPtr("_Other".ptr), 0, @intFromPtr(&event), @intFromPtr(&property), 0, 0));
    try t.expectEqual(errno.ok, setInt(property, key, 9));
    try t.expectEqual(errno.ok, post(1, 1, event, 0));
    const unlocked = progress.load(t.io, tmp.dir, id);
    try t.expectEqual(@as(usize, 1), unlocked.count());
    try t.expect(unlocked.isSet(7));
}
