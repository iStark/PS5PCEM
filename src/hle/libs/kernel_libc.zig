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
const modules = @import("../modules.zig");
const filesystem = @import("../filesystem.zig");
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
    dl_message = null;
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

threadlocal var dl_message: ?[*:0]const u8 = null;

fn dlError() callconv(abi.guest) ?[*:0]const u8 {
    const message = dl_message;
    dl_message = null;
    return message;
}

fn dlOpen(path: ?[*:0]const u8, mode: i32) callconv(abi.guest) usize {
    // The guest graph is eagerly relocated. Both binding modes use that graph.
    if (mode != 1 and mode != 2) {
        dl_message = "Unsupported binding mode";
        return 0;
    }
    var storage: [filesystem.maximum_path + 1]u8 = undefined;
    const found = if (path) |raw| blk: {
        const name = kernel.readGuestCString(@intFromPtr(raw), &storage) orelse break :blk null;
        break :blk modules.findByPath(name);
    } else modules.findByHandle(modules.executable_handle);
    const module = found orelse {
        dl_message = "Module is not mapped in the guest";
        return 0;
    };
    if (module.handle < 0 or (module.deferred_start and module.start_state.load(.acquire) != 2)) {
        dl_message = "Module has not been initialized";
        return 0;
    }
    var refs = module.dl_references.load(.acquire);
    while (refs != std.math.maxInt(u32)) {
        refs = module.dl_references.cmpxchgWeak(refs, refs + 1, .acq_rel, .acquire) orelse
            return @as(usize, @intCast(module.handle)) + 1;
    }
    dl_message = "Too many open module handles";
    return 0;
}

fn dlModule(handle: usize) ?*modules.Module {
    if (handle == 0) return null;
    return modules.findByHandle(std.math.cast(i32, handle - 1) orelse return null);
}

fn dlClose(handle: usize) callconv(abi.guest) i32 {
    if (dlModule(handle)) |module| {
        var refs = module.dl_references.load(.acquire);
        while (refs != 0) {
            refs = module.dl_references.cmpxchgWeak(refs, refs - 1, .acq_rel, .acquire) orelse return 0;
        }
    }
    dl_message = "Invalid module handle";
    return -1;
}

fn dlSym(handle: usize, symbol: ?[*:0]const u8) callconv(abi.guest) usize {
    const module = dlModule(handle) orelse {
        dl_message = "Invalid module handle";
        return 0;
    };
    if (module.dl_references.load(.acquire) == 0) {
        dl_message = "Invalid module handle";
        return 0;
    }
    var storage: [512]u8 = undefined;
    const name = kernel.readGuestCString(@intFromPtr(symbol), &storage) orelse {
        dl_message = "Invalid symbol name";
        return 0;
    };
    const address = if (module.handle == modules.executable_handle)
        modules.resolveProcessExport(name)
    else
        modules.resolveExport(module.handle, name);
    return address orelse {
        dl_message = "Symbol is not exported by the guest module";
        return 0;
    };
}

fn system(command: ?[*:0]const u8) callconv(abi.guest) i32 {
    return if (command == null) 0 else unsupported();
}

fn kill(pid: i32, signal: i32) callconv(abi.guest) i32 {
    if (signal < 0 or signal > 128) return fail(Posix.einval);
    if (pid != info.process_id and pid != 0 and pid != -info.process_id) return fail(Posix.esrch);
    return if (signal == 0) 0 else unsupported();
}

const open_max = filesystem.maximum_open_files + 3;

fn sysconf(selector: i32) callconv(abi.guest) i64 {
    return switch (selector) {
        2 => 1, // _SC_CHILD_MAX / RLIMIT_NPROC
        3 => 128, // _SC_CLK_TCK
        5 => open_max,
        47 => memory.page_size,
        57, 58 => @popCount(threading.default_affinity_mask),
        121 => memory.total_memory_size / memory.page_size,
        else => fail(Posix.einval),
    };
}

const ResourceLimit = extern struct { current: u64, maximum: u64 };

fn getrlimit(resource: i32, out: ?*ResourceLimit) callconv(abi.guest) i32 {
    const limit: u64 = switch (resource) {
        6 => 0, // No lockable guest memory.
        7 => 1, // Single guest process.
        8 => open_max,
        else => return fail(Posix.einval),
    };
    const p = out orelse return fail(Posix.efault);
    if (!memory.isGuestRangeWritable(@intFromPtr(p), @sizeOf(ResourceLimit))) return fail(Posix.efault);
    p.* = .{ .current = limit, .maximum = limit };
    return 0;
}

fn madvise(address: usize, length: usize, advice: i32) callconv(abi.guest) i32 {
    if (address % memory.page_size != 0 or advice < 0) return fail(Posix.einval);
    if (advice > 3) return fail(Posix.enotsup);
    if (length == 0) return 0;
    const space = memory.attachedAddressSpace() orelse return fail(Posix.enomem);
    if (!space.isMapped(address, length)) return fail(Posix.enomem);
    // NORMAL, RANDOM, SEQUENTIAL and WILLNEED are optional paging hints.
    return 0;
}

fn tcGetAttr(fd: i32, _: ?*anyopaque) callconv(abi.guest) i32 {
    if (fd < 0) return fail(Posix.ebadf);
    if (fd > 2) _ = filesystem.descriptorFlags(fd, null) catch return fail(Posix.ebadf);
    return fail(Posix.enotty);
}

fn tcSetAttr(fd: i32, _: i32, _: ?*const anyopaque) callconv(abi.guest) i32 {
    return tcGetAttr(fd, null);
}

fn guestString(pointer: ?[*:0]const u8, limit: usize) error{ BadAddress, TooLong }![]const u8 {
    const p = pointer orelse return error.BadAddress;
    const bytes: [*]const u8 = @ptrCast(p);
    if (limit > std.math.maxInt(usize) - @intFromPtr(p)) return error.BadAddress;
    var offset: usize = 0;
    while (offset < limit) {
        const address = @intFromPtr(p) + offset;
        const count = @min(4096 - address % 4096, limit - offset);
        if (!memory.isGuestRangeAccessible(address, count)) return error.BadAddress;
        if (std.mem.indexOfScalar(u8, bytes[offset..][0..count], 0)) |end| return bytes[0 .. offset + end];
        offset += count;
    }
    return error.TooLong;
}

pub fn inetPton(family: i32, source: ?[*:0]const u8, destination: ?[*]u8) callconv(abi.guest) i32 {
    const length: usize = switch (family) {
        2 => 4,
        28 => 16,
        else => return fail(Posix.eafnosupport),
    };
    const text = guestString(source, 46) catch |err| return if (err == error.TooLong) 0 else fail(Posix.efault);
    var bytes: [16]u8 = undefined;
    if (length == 4) {
        bytes[0..4].* = (std.Io.net.Ip4Address.parse(text, 0) catch return 0).bytes;
    } else {
        bytes = (std.Io.net.Ip6Address.parse(text, 0) catch return 0).bytes;
    }
    const dest = destination orelse return fail(Posix.efault);
    if (!memory.isGuestRangeWritable(@intFromPtr(dest), length)) return fail(Posix.efault);
    @memcpy(dest[0..length], bytes[0..length]);
    return 1;
}

const SoftwareVersion = extern struct { size: u64, text: [28]u8, version: u32 };

fn getSystemSwVersion(out: ?*SoftwareVersion) callconv(abi.guest) i32 {
    const p = out orelse return 0;
    if (!memory.isGuestRangeWritable(@intFromPtr(p), @sizeOf(SoftwareVersion))) return errno.KernelError.efault.raw();
    p.text = @splat(0);
    _ = std.fmt.bufPrint(&p.text, "{X:0>2}.{X:0>3}.{X:0>3}", .{
        info.sdk_version >> 24, (info.sdk_version >> 16) & 0xff, info.sdk_version & 0xffff,
    }) catch unreachable;
    p.version = info.sdk_version;
    return 0;
}

fn debugOutText(channel: i32, raw: ?[*:0]const u8) callconv(abi.guest) i32 {
    if (channel < 0) return errno.KernelError.einval.raw();
    const message = guestString(raw, 65536) catch |err| return switch (err) {
        error.BadAddress => errno.KernelError.efault.raw(),
        error.TooLong => errno.KernelError.enametoolong.raw(),
    };
    std.log.info("guest debug[{d}] {f}", .{ channel, std.zig.fmtString(message) });
    return 0;
}

fn notification(device: i32, request: ?[*]const u8, size: usize, flags: i32) callconv(abi.guest) i32 {
    if (device < 0 or size != 3120) return errno.KernelError.einval.raw();
    const p = request orelse return errno.KernelError.efault.raw();
    if (!memory.isGuestRangeAccessible(@intFromPtr(p), size)) return errno.KernelError.efault.raw();
    const kind = std.mem.readInt(u32, p[0..4], .little);
    if (device != 0 or flags != 0 or (kind != 0 and kind != 5) or p[44] != 0) return errno.KernelError.enotsup.raw();
    const message = p[45..][0..1024];
    const end = std.mem.indexOfScalar(u8, message, 0) orelse return errno.KernelError.einval.raw();
    std.log.info("guest notification: {f}", .{std.zig.fmtString(message[0..end])});
    return 0;
}

fn entry(comptime name: []const u8, comptime id: []const u8, comptime function: anytype) symbols.Export {
    return .{ .name = name, .expect_id = id, .function = trace.wrap(name, function) };
}

const exports = [_]symbols.Export{
    entry("__inet_pton", "fyPeCKJ94Hg", &inetPton),
    entry("sceKernelGetSystemSwVersion", "Mv1zUObHvXI", &getSystemSwVersion),
    entry("sceKernelSendNotificationRequest", "zl7hupSO0C0", &notification),
    entry("sceKernelDebugOutText", "9JYNqN6jAKI", &debugOutText),
    entry("dlopen", "UteVS6B1ZrU", &dlOpen),
    entry("dlclose", "oiT0vgzmW0M", &dlClose),
    entry("dlsym", "biY+kcVB5D4", &dlSym),
    entry("dlerror", "ucFJiTO1EUw", &dlError),
    entry("system", "Jc6E7N+dHz0", &system),
    entry("kill", "W0xkN0+ZkCE", &kill),
    entry("geteuid", "tvpHe5kBO4E", &getGroup),
    entry("getegid", "72rYuYoDTWk", &getGroup),
    entry("issetugid", "AxUhC3zNrhk", &retailMode),
    entry("sysconf", "mkawd0NA9ts", &sysconf),
    entry("getrlimit", "Wh7HbV7JFqc", &getrlimit),
    entry("tcgetattr", "5kBfZ40bAuk", &tcGetAttr),
    entry("tcsetattr", "La7xW-jcZwQ", &tcSetAttr),
    entry("madvise", "Jahsnh4KKkg", &madvise),
    entry("mlock", "mTBZfEal2Bw", &unsupported),
    entry("sigaction", "KiJEPEWRyUY", &unsupported),
    entry("getcontext", "dar03AOn+nM", &unsupported),
    entry("pipe", "-Jp7F+pXxNg", &unsupported),
    entry("socketpair", "MZb0GKT3mo8", &unsupported),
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

test "guest software version and resource queries respect the output bounds" {
    const expect = std.testing.expectEqual;
    var versions: [2]SoftwareVersion = undefined;
    @memset(std.mem.asBytes(&versions), 0xaa);
    versions[0].size = @sizeOf(SoftwareVersion);
    try expect(@as(i32, 0), getSystemSwVersion(&versions[0]));
    try expect(@as(u64, 40), versions[0].size);
    try expect(info.sdk_version, versions[0].version);
    try std.testing.expectEqualStrings("05.000.000", std.mem.sliceTo(&versions[0].text, 0));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&versions[1]), 0xaa));
    var limit: ResourceLimit = undefined;
    try expect(@as(i32, 0), getrlimit(8, &limit));
    try expect(sysconf(5), @as(i64, @intCast(limit.current)));
    try expect(@as(i64, memory.page_size), sysconf(47));
    try expect(@as(i32, 0), system(null));
    try expect(@as(i32, 0), kill(info.process_id, 0));
    try expect(@as(i32, -1), kill(info.process_id + 1, 0));
    try expect(@as(i32, -1), tcGetAttr(1, null));
    try expect(errno.KernelError.einval.raw(), notification(0, null, 4, 0));
}

test "guest inet_pton writes network byte order only for valid literals" {
    var bytes: [17]u8 = @splat(0xaa);
    try std.testing.expectEqual(@as(i32, 0), inetPton(2, "192.0.2.999", &bytes));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 0xaa));
    try std.testing.expectEqual(@as(i32, 1), inetPton(2, "192.0.2.1", &bytes));
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 1 }, bytes[0..4]);
    try std.testing.expect(std.mem.allEqual(u8, bytes[4..], 0xaa));
    try std.testing.expectEqual(@as(i32, 1), inetPton(28, "::ffff:192.0.2.1", &bytes));
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 192, 0, 2, 1, 0xaa }, bytes[10..]);
    try std.testing.expectEqual(@as(i32, -1), inetPton(999, "::1", &bytes));
    try std.testing.expectEqual(@as(i32, -1), inetPton(28, "::1", null));
}

test "POSIX module handles refer to mapped guest exports and track opens" {
    const lookup = struct {
        fn resolve(_: *anyopaque, id: u64, name: []const u8) ?u64 {
            return if (id == 2 and std.mem.eql(u8, name, "example")) 0x2100 else null;
        }
    };
    var images = [_]modules.Module{
        .{ .handle = 0, .path = "eboot.bin", .load_bias = 0x1000, .start = 0x1000, .end = 0x2000 },
        .{ .handle = 7, .path = "module.prx", .load_bias = 0x2000, .start = 0x2000, .end = 0x3000, .export_module_id = 2 },
    };
    modules.attach(&images);
    defer modules.detach();
    defer reset();
    modules.attachExportResolver(&images, lookup.resolve);
    try std.testing.expectEqual(@as(usize, 0), dlOpen("missing.prx", 2));
    try std.testing.expect(dlError() != null);
    try std.testing.expect(dlError() == null);
    const main_image = dlOpen(null, 2);
    try std.testing.expect(main_image != 0);
    try std.testing.expectEqual(@as(usize, 0x2100), dlSym(main_image, "example"));
    try std.testing.expectEqual(@as(i32, 0), dlClose(main_image));
    const handle = dlOpen("/app0/module.prx", 1);
    try std.testing.expect(handle != 0);
    try std.testing.expectEqual(handle, dlOpen("module.prx", 2));
    try std.testing.expectEqual(@as(i32, 0), dlClose(handle));
    try std.testing.expectEqual(@as(usize, 0x2100), dlSym(handle, "example"));
    try std.testing.expectEqual(@as(i32, 0), dlClose(handle));
    try std.testing.expectEqual(@as(usize, 0), dlSym(handle, "example"));
    try std.testing.expectEqual(@as(i32, -1), dlClose(handle));
}
