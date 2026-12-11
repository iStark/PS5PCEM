// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! libkernel entry points used by the system C runtime.

const std = @import("std");
const abi = @import("../abi.zig");
const errno = @import("../errno.zig");
const symbols = @import("../symbols.zig");
const trace = @import("../trace.zig");
const info = @import("kernel_info.zig");
const kernel = @import("kernel_runtime.zig");
const memory = @import("kernel_memory.zig");
const threading = @import("kernel_threading.zig");
const net = @import("bootstrap_services.zig");
const Posix = errno.Posix;

fn fail(reason: i32) i32 {
    kernel.setPosixErrno(reason);
    return -1;
}

// The emulator runs a single guest process and has no process-image
// replacement or signal-context restoration backend.
fn unsupported() callconv(abi.guest) i32 {
    return fail(Posix.enosys);
}

fn unsupportedKernel() callconv(abi.guest) i32 {
    return errno.KernelError.enosys.raw();
}

fn getGroup() callconv(abi.guest) i32 {
    return info.user_id;
}

fn setEffectiveId(id: u32) callconv(abi.guest) i32 {
    return if (id == info.user_id) 0 else fail(Posix.eperm);
}

fn setProcessGroup(pid: i32, group: i32) callconv(abi.guest) i32 {
    if (group < 0) return fail(Posix.einval);
    if (pid != 0 and pid != info.process_id) return fail(Posix.esrch);
    return if (group == 0 or group == info.process_id) 0 else fail(Posix.eperm);
}

fn newSession() callconv(abi.guest) i32 {
    // The title is already its process-group leader.
    return fail(Posix.eperm);
}

fn setSchedule(pid: i32, policy: ?i32, param: ?*const threading.SchedParam) i32 {
    if (pid != 0 and pid != info.process_id) return fail(Posix.esrch);
    const p = param orelse return fail(Posix.efault);
    if (!memory.isGuestRangeAccessible(@intFromPtr(p), @sizeOf(threading.SchedParam))) return fail(Posix.efault);
    const handle = threading.pthread_self();
    var current: threading.SchedParam = undefined;
    var current_policy: i32 = undefined;
    const read = threading.pthread_getschedparam(handle, &current_policy, &current);
    if (read != 0) return fail(read);
    const status = threading.pthread_setschedparam(handle, policy orelse current_policy, p);
    return if (status == 0) 0 else fail(status);
}

fn schedSetParam(pid: i32, p: ?*const threading.SchedParam) callconv(abi.guest) i32 {
    return setSchedule(pid, null, p);
}

fn schedSetScheduler(pid: i32, policy: i32, p: ?*const threading.SchedParam) callconv(abi.guest) i32 {
    return setSchedule(pid, policy, p);
}

// This libc uses a 32-bit process-local counter for each selector (0 and 1).
// The setter takes the value by register; the getter writes through RSI.
var libc_data: [2]std.atomic.Value(i32) = @splat(.init(0));

pub fn reset() void {
    for (&libc_data) |*item| item.store(0, .release);
}

fn getLibcData(which: u32, out: ?*i32) callconv(abi.guest) i32 {
    if (which >= libc_data.len) return errno.KernelError.einval.raw();
    const p = out orelse return errno.KernelError.efault.raw();
    if (!memory.isGuestRangeWritable(@intFromPtr(p), @sizeOf(i32))) return errno.KernelError.efault.raw();
    p.* = libc_data[which].load(.acquire);
    return 0;
}

fn setLibcData(which: u32, value: i32) callconv(abi.guest) i32 {
    if (which >= libc_data.len) return errno.KernelError.einval.raw();
    libc_data[which].store(value, .release);
    return 0;
}

// These internal getters are optional. The caller tests RAX before looking
// for allocation callbacks. The *External APIs have a different contract.
fn sanitizerHooks() callconv(abi.guest) ?*anyopaque {
    return null;
}

fn retailMode() callconv(abi.guest) i32 {
    return 0;
}

// FR0odl35yQY reads a flag initially cleared by libkernel. Its corresponding
// setter (1WXQlxMpnNA) is not used by this runtime.

fn readLibcFlag() callconv(abi.guest) u64 {
    return 0;
}

const Control = enum {
    pagesize,
    ncpu,
    machine,
    sdk_version,
    retail_mode,

    fn fromName(name: []const u8) ?Control {
        return std.StaticStringMap(Control).initComptime(.{
            .{ "hw.pagesize", .pagesize },            .{ "hw.ncpu", .ncpu },                                       .{ "hw.machine", .machine },
            .{ "machdep.upd_version", .sdk_version }, .{ "machdep.rcmgr_intdev_for_internal_libc", .retail_mode },
        }).get(name);
    }
};

fn readControl(control: Control, output: ?[*]u8, old_len: ?*usize) i32 {
    const length = old_len orelse return if (output == null) 0 else fail(Posix.efault);
    if (!memory.isGuestRangeWritable(@intFromPtr(length), @sizeOf(usize))) return fail(Posix.efault);
    const number: u32 = switch (control) {
        .pagesize => memory.page_size,
        .ncpu => @popCount(threading.default_affinity_mask),
        .sdk_version => info.sdk_version,
        .machine, .retail_mode => 0,
    };
    const value: []const u8 = if (control == .machine) "amd64\x00" else std.mem.asBytes(&number);
    const dest = output orelse {
        length.* = value.len;
        return 0;
    };
    const count = @min(length.*, value.len);
    if (!memory.isGuestRangeWritable(@intFromPtr(dest), count)) return fail(Posix.efault);
    @memcpy(dest[0..count], value[0..count]);
    length.* = count;
    return if (count < value.len) fail(Posix.enomem) else 0;
}

fn sysctlByName(name: ?[*:0]const u8, output: ?[*]u8, old_len: ?*usize, new: ?*const anyopaque, new_len: usize) callconv(abi.guest) i32 {
    if (new != null or new_len != 0) return fail(Posix.eperm);
    const key = name orelse return fail(Posix.efault);
    var buffer: [128]u8 = undefined;
    const text = kernel.readGuestCString(@intFromPtr(key), &buffer) orelse return fail(Posix.einval);
    return readControl(Control.fromName(text) orelse return fail(Posix.enoent), output, old_len);
}

fn sysctl(mib: ?[*]const i32, count: u32, output: ?[*]u8, old_len: ?*usize, new: ?*const anyopaque, new_len: usize) callconv(abi.guest) i32 {
    if (new != null or new_len != 0) return fail(Posix.eperm);
    if (count < 2 or count > 24) return fail(Posix.einval);
    const key = mib orelse return fail(Posix.efault);
    if (!memory.isGuestRangeAccessible(@intFromPtr(key), count * @sizeOf(i32))) return fail(Posix.efault);
    if (count != 2 or key[0] != 6) return fail(Posix.enoent);
    const control: Control = switch (key[1]) {
        1 => .machine,
        3 => .ncpu,
        7 => .pagesize,
        else => return fail(Posix.enoent),
    };
    return readControl(control, output, old_len);
}

const Timeval = extern struct { seconds: i64, microseconds: i64 };
const IntervalTimer = extern struct { interval: Timeval, value: Timeval };

fn setIntervalTimer(which: i32, requested: ?*const IntervalTimer, previous: ?*IntervalTimer) callconv(abi.guest) i32 {
    if (which < 0 or which > 2) return fail(Posix.einval);
    if (requested) |p| {
        if (!memory.isGuestRangeAccessible(@intFromPtr(p), @sizeOf(IntervalTimer))) return fail(Posix.efault);
        for ([2]Timeval{ p.value, p.interval }) |time| {
            if (time.seconds < 0 or time.microseconds < 0 or time.microseconds >= 1000000) return fail(Posix.einval);
        }
        if (p.value.seconds != 0 or p.value.microseconds != 0) return fail(Posix.enotsup);
    }
    if (previous) |p| {
        if (!memory.isGuestRangeWritable(@intFromPtr(p), @sizeOf(IntervalTimer))) return fail(Posix.efault);
        p.* = std.mem.zeroes(IntervalTimer);
    }
    return 0;
}

fn entry(comptime name: []const u8, comptime id: []const u8, comptime function: anytype) symbols.Export {
    return .{ .name = name, .expect_id = id, .function = trace.wrap(name, function) };
}

const exports = [_]symbols.Export{
    entry("_execve", "-3nj+K1elI0", &unsupported),
    entry("_execvpe", "ScfDTOqLOMw", &unsupported),
    entry("fork", "cjt-4ySmYTs", &unsupported),
    entry("vfork", "9jJTRrWCWK0", &unsupported),
    entry("setcontext", "2VRU7xiqLO8", &unsupported),
    entry("_sigsuspend", "9zpLsLESzTs", &unsupported),
    entry("_sigaction", "UDCI-WazohQ", &unsupported),
    entry("setitimer", "hPWDGx8ioXQ", &setIntervalTimer),
    entry("getgid", "AfuS23bX6kg", &getGroup),
    entry("seteuid", "HTxb6gmexa0", &setEffectiveId),
    entry("setegid", "4oKwKmeOKjM", &setEffectiveId),
    entry("setpgid", "8fryvN6BDtY", &setProcessGroup),
    entry("setsid", "edJoqV2FIWs", &newSession),
    entry("sched_setparam", "yawdym+zDvw", &schedSetParam),
    entry("sched_setscheduler", "puT82CSQzDE", &schedSetScheduler),
    entry("sysctl", "DFmMT80xcNI", &sysctl),
    entry("sysctlbyname", "MhC53TKmjVA", &sysctlByName),
    entry("__inet_ntop", "4pYihoPggn8", &net.posixInetNtop),
    entry("sceKernelGetAppLibcData", "-QipytgE4x0", &getLibcData),
    entry("sceKernelSetAppLibcData", "pn68p6w2eK0", &setLibcData),
    entry("sceKernelGetSanitizerMallocReplace", "bt0POEUZddE", &sanitizerHooks),
    entry("sceKernelGetSanitizerNewReplace", "F4Kib3Mb0wI", &sanitizerHooks),
    entry("sysKernelGetIntdevModeForInternalLibc", "Q-8duzyUNn0", &retailMode),
    entry("sceKernelGetAppInfo2", "d7xu4QDJw8Q", &unsupportedKernel),
    entry("sceKernelPrintBacktraceWithModuleInfo", "Wl2o5hOVZdw", &unsupportedKernel),
    entry("__sys_regmgr_call", "7NwggrWJ5cA", &unsupported),
    .{ .name = "libkernel:FR0odl35yQY", .id_override = "FR0odl35yQY", .function = trace.wrap("libkernel:FR0odl35yQY", &readLibcFlag) },
};

pub fn register(db: *symbols.Database, gpa: std.mem.Allocator) symbols.Error!void {
    try db.addLibrary(gpa, .{ .name = "libkernel" }, .{ .name = "libkernel" }, &exports);
}

test "libc process data is per selector and sysctl respects the caller buffer" {
    defer reset();
    var value: i32 = -1;
    try std.testing.expectEqual(@as(i32, 0), setLibcData(1, 123));
    try std.testing.expectEqual(@as(i32, 0), getLibcData(1, &value));
    try std.testing.expectEqual(@as(i32, 123), value);
    try std.testing.expectEqual(@as(i32, 0), getLibcData(0, &value));
    try std.testing.expectEqual(@as(i32, 0), value);
    var len: usize = 0;
    try std.testing.expectEqual(@as(i32, 0), sysctlByName("hw.pagesize", null, &len, null, 0));
    try std.testing.expectEqual(@as(usize, 4), len);
    const key = [2]i32{ 6, 7 };
    try std.testing.expectEqual(@as(i32, 0), sysctl(&key, 2, @ptrCast(&value), &len, null, 0));
    try std.testing.expectEqual(@as(i32, memory.page_size), value);
    len = 2;
    var bytes = [_]u8{0xaa} ** 4;
    try std.testing.expectEqual(@as(i32, -1), sysctl(&key, 2, &bytes, &len, null, 0));
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xaa }, bytes[2..]);
    try std.testing.expectEqual(@as(i32, -1), setEffectiveId(0));
}
