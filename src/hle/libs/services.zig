// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! The services a shipped title asks for that this machine does not have.
//!
//! A large title links against a great deal it will happily run without: an
//! online account system, a headset, a store, a voice channel, an accelerator.
//! None of it exists here. But a missing import stops a module from linking at
//! all, so until each one is answered the title cannot start far enough to reach
//! the parts that do work.
//!
//! What every answer here has in common is that it tells the title the facility
//! is not available, rather than that the operation succeeded. That distinction
//! is the whole point. A title told its request succeeded goes looking for a
//! result nothing produced — a session it can join, a headset pose to read, a
//! file the accelerator was to have fetched — and fails somewhere with nothing
//! pointing back here. A title told the facility is absent takes the path it
//! already has for a console with no network, no peripheral and no entitlement,
//! which is a path its own authors wrote and tested.
//!
//! The differences below are only in what "not here" looks like from the
//! caller's side.

const std = @import("std");
const abi = @import("../abi.zig");
const trace = @import("../trace.zig");
const errno = @import("../errno.zig");
const symbols = @import("../symbols.zig");
const kernel_memory = @import("kernel_memory.zig");
const kernel_threading = @import("kernel_threading.zig");

/// Status a service library returns when it has not been, and cannot be,
/// brought up.
///
/// The platform gives each library its own numbering, and inventing a code
/// inside one of those spaces would be a guess a title might act on. This is
/// the kernel's own "not implemented", which is outside every library's space
/// and therefore cannot be mistaken for one of its documented outcomes: a
/// caller sees a failure it does not recognise, which is exactly what it is.
const unavailable: i32 = @intFromEnum(errno.KernelError.enosys);

/// A service that is not present on this machine.
pub fn absent(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return unavailable;
}

/// Anything that needs a network connection.
///
/// Answered the same way as an absent service rather than as a transient
/// network error, because a transient one invites a title to retry forever.
pub fn offline(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return unavailable;
}

/// IPMI is console service IPC, which is unavailable on the host. Keep its
/// configuration opaque: the observed caller supplies its own fields, and
/// client creation refuses the request without inspecting the configuration.
/// Do not guess an SDK-dependent object extent or manufacture a client/vtable.
pub fn ipmiClientConfigInit(_: ?*anyopaque) callconv(abi.guest) void {}

pub fn ipmiClientCreate(_: ?*?*anyopaque, _: ?*const anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(abi.guest) i32 {
    return unavailable;
}

/// Hardware that is not attached — a headset, a tracker, an extra pad.
pub fn noDevice(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return unavailable;
}

// The device bus has no guest keyboard endpoints. It can be initialized
// repeatedly; it never creates a binding that could later be removed.
pub fn mbusInit() callconv(abi.guest) i32 {
    return errno.ok;
}

pub fn mbusAddHandle(_: u32, _: i32, _: u64, _: u32, _: u32, _: u32) callconv(abi.guest) i32 {
    return errno.KernelError.enodev.raw();
}

pub fn mbusRemoveHandle(_: u32, _: i32) callconv(abi.guest) i32 {
    return errno.KernelError.ebadf.raw();
}

test "initializing the device bus does not create guest keyboard handles" {
    try std.testing.expectEqual(errno.ok, mbusInit());
    try std.testing.expectEqual(errno.ok, mbusInit());
    try std.testing.expectEqual(errno.KernelError.enodev.raw(), mbusAddHandle(6, 1, 1, 0, 0, 0));
    try std.testing.expectEqual(errno.KernelError.ebadf.raw(), mbusRemoveHandle(6, 1));
}

/// Boolean device probes return false without manufacturing an error path.
pub fn notAttached(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return 0;
}

/// A count of events that never arrive.
///
/// Kept apart from `accept` despite the identical zero: this one is a value the
/// caller reads and loops over, not an acknowledgement it discards.
pub fn noEvents(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return 0;
}

/// Bookkeeping that changes nothing observable and has nothing to report back.
///
/// Kept apart from the refusals on purpose: refusing a title's attempt to, say,
/// release something it allocated would leave it believing the thing is still
/// live. Nothing here hands back a value a caller then follows.
pub fn accept(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return errno.ok;
}

/// Returns the stable local identity that accompanies the offline NP account.
///
/// `sceNpGetState` and `sceNpGetAccountIdA` report a signed-in local user. An
/// ENOSYS response here makes that profile internally inconsistent and leaves
/// Unreal's platform bootstrap waiting for an identity transition that will
/// never arrive. `SceNpOnlineId` is 16 data bytes followed by a terminator and
/// three reserved bytes.
pub fn npGetOnlineId(user_id: i32, output: ?*[20]u8) callconv(abi.guest) i32 {
    if (user_id == -1) return errno.KernelError.einval.raw();
    const online_id = output orelse return errno.KernelError.einval.raw();
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(online_id), 20)) {
        return errno.KernelError.einval.raw();
    }
    @memset(online_id, 0);
    @memcpy(online_id[0..7], "PS5PCEM");
    return errno.ok;
}

const game_update_error_not_initialized: i32 = @bitCast(@as(u32, 0x8041_2801));
const game_update_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8041_2803));
const disc_map_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8093_0002));

/// How a connection status block is reported: the whole documented extent,
/// not just its first word.
const remoteplay_status_bytes: usize = 0x10;

/// Reports whether a streaming session is attached, which it never is.
///
/// The block is cleared in full before the state is written. Filling only the
/// first word left the rest of the title's structure holding whatever the
/// memory held before, and a field it happens to read from there is read as a
/// session detail rather than as the leftover it is.
pub fn remoteplayGetConnectionStatus(_: i32, status: ?*[remoteplay_status_bytes]u8) callconv(abi.guest) i32 {
    const output = status orelse return errno.ok;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), remoteplay_status_bytes)) {
        return errno.ok;
    }
    @memset(output, 0);
    return errno.ok;
}

/// Answers whether a byte range of a title's own file is already on the
/// drive rather than still on a disc.
///
/// Everything here is installed locally, so nothing is ever waiting behind a
/// disc read and the answer is always yes. A title asks this to decide
/// whether to stream a resource now or defer it, so the answer it gets is one
/// it can act on rather than a refusal.
pub fn discMapIsRequestOnHDD(
    path: ?[*:0]const u8,
    _: u64,
    _: u64,
    result: ?*u32,
) callconv(abi.guest) i32 {
    if (path == null) return disc_map_error_invalid_argument;
    const output = result orelse return disc_map_error_invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(u32))) {
        return disc_map_error_invalid_argument;
    }
    output.* = 1;
    return errno.ok;
}

const game_update_error_invalid_size: i32 = @bitCast(@as(u32, 0x8041_2804));
const game_update_error_request_not_found: i32 = @bitCast(@as(u32, 0x8041_2805));

const GameUpdateCheckParam = extern struct {
    size: u64,
    option: u32,
    reserved: [9]u32,
};

const GameUpdateCheckResult = extern struct {
    size: u64,
    found: u8,
    addcont_found: u8,
    padding: [2]u8,
    content_version: [11]u8,
    padding2: u8,
    reserved: [6]u32,
};

const GameUpdateAddcontVersionInfo = extern struct {
    size: u64,
    found: u8,
    content_version: [11]u8,
    reserved: [6]u32,
};

var game_update_initialized = std.atomic.Value(bool).init(false);
var game_update_next_request = std.atomic.Value(u32).init(1);
var game_update_requests = std.atomic.Value(u64).init(0);

fn gameUpdateRequestBit(request_id: i32) ?u64 {
    if (request_id < 1 or request_id >= 64) return null;
    return @as(u64, 1) << @intCast(request_id);
}

/// Offline consoles still expose GameUpdate successfully; a check simply says
/// that no newer content is available. Treating the whole service as ENOSYS
/// aborts Unity's platform bootstrap before it can create the first scene.
pub fn gameUpdateInitialize() callconv(abi.guest) i32 {
    game_update_requests.store(0, .release);
    game_update_next_request.store(1, .release);
    game_update_initialized.store(true, .release);
    return errno.ok;
}

pub fn gameUpdateTerminate() callconv(abi.guest) i32 {
    game_update_initialized.store(false, .release);
    game_update_requests.store(0, .release);
    return errno.ok;
}

pub fn gameUpdateCreateRequest() callconv(abi.guest) i32 {
    if (!game_update_initialized.load(.acquire)) return game_update_error_not_initialized;
    var attempts: usize = 0;
    while (attempts < 63) : (attempts += 1) {
        const raw = game_update_next_request.fetchAdd(1, .acq_rel);
        const request_id: u32 = (raw -% 1) % 63 + 1;
        const bit = @as(u64, 1) << @intCast(request_id);
        const old = game_update_requests.fetchOr(bit, .acq_rel);
        if (old & bit == 0) return @intCast(request_id);
    }
    return errno.KernelError.enospc.raw();
}

fn validGameUpdateRequest(request_id: i32) bool {
    const bit = gameUpdateRequestBit(request_id) orelse return false;
    return game_update_requests.load(.acquire) & bit != 0;
}

pub fn gameUpdateCheck(
    request_id: i32,
    parameters: ?*const GameUpdateCheckParam,
    result: ?*GameUpdateCheckResult,
) callconv(abi.guest) i32 {
    if (!game_update_initialized.load(.acquire)) return game_update_error_not_initialized;
    if (!validGameUpdateRequest(request_id)) return game_update_error_request_not_found;
    const input = parameters orelse return game_update_error_invalid_argument;
    const output = result orelse return game_update_error_invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(input), @sizeOf(GameUpdateCheckParam)) or
        !kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(GameUpdateCheckResult)))
    {
        return game_update_error_invalid_argument;
    }
    if (input.size < @sizeOf(GameUpdateCheckParam) or output.size < @sizeOf(GameUpdateCheckResult)) {
        return game_update_error_invalid_size;
    }
    const size = output.size;
    output.* = std.mem.zeroes(GameUpdateCheckResult);
    output.size = size;
    return errno.ok;
}

pub fn gameUpdateAbortRequest(request_id: i32) callconv(abi.guest) i32 {
    if (!game_update_initialized.load(.acquire)) return game_update_error_not_initialized;
    return if (validGameUpdateRequest(request_id)) errno.ok else game_update_error_request_not_found;
}

pub fn gameUpdateDeleteRequest(request_id: i32) callconv(abi.guest) i32 {
    if (!game_update_initialized.load(.acquire)) return game_update_error_not_initialized;
    const bit = gameUpdateRequestBit(request_id) orelse return game_update_error_request_not_found;
    const old = game_update_requests.fetchAnd(~bit, .acq_rel);
    return if (old & bit != 0) errno.ok else game_update_error_request_not_found;
}

pub fn gameUpdateGetAddcontLatestVersion(
    _: u32,
    _: ?*const anyopaque,
    info: ?*GameUpdateAddcontVersionInfo,
) callconv(abi.guest) i32 {
    if (!game_update_initialized.load(.acquire)) return game_update_error_not_initialized;
    const output = info orelse return game_update_error_invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(GameUpdateAddcontVersionInfo))) {
        return game_update_error_invalid_argument;
    }
    if (output.size < @sizeOf(GameUpdateAddcontVersionInfo)) return game_update_error_invalid_size;
    const size = output.size;
    output.* = std.mem.zeroes(GameUpdateAddcontVersionInfo);
    output.size = size;
    return errno.ok;
}

const np_entitlement_error_parameter: i32 = @bitCast(@as(u32, 0x817d_0002));
pub const np_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8055_0003));
pub const np_error_out_of_memory: i32 = @bitCast(@as(u32, 0x8055_0005));
pub const np_error_signed_out: i32 = @bitCast(@as(u32, 0x8055_0006));
pub const np_error_request_not_found: i32 = @bitCast(@as(u32, 0x8055_0014));

// Sync and async requests share sceNpDeleteRequest and therefore one registry.
// Keep IDs positive, serialize allocation/deletion, and do not immediately
// reuse a deleted ID when its slot is allocated again.
const NpRequests = struct {
    lock: @import("memory").HostMutex = .{},
    next_id: i32 = 1,
    slots: [64]i32 = @splat(0),

    fn create(self: *NpRequests) i32 {
        self.lock.lock();
        defer self.lock.unlock();
        for (&self.slots) |*slot| {
            if (slot.* != 0) continue;
            while (std.mem.indexOfScalar(i32, &self.slots, self.next_id) != null) self.advance();
            slot.* = self.next_id;
            self.advance();
            return slot.*;
        }
        return np_error_out_of_memory;
    }

    fn advance(self: *NpRequests) void {
        self.next_id = if (self.next_id == std.math.maxInt(i32)) 1 else self.next_id + 1;
    }

    fn check(self: *NpRequests, request_id: i32, remove: bool) i32 {
        self.lock.lock();
        defer self.lock.unlock();
        if (request_id <= 0) return np_error_request_not_found;
        const index = std.mem.indexOfScalar(i32, &self.slots, request_id) orelse return np_error_request_not_found;
        if (remove) self.slots[index] = 0;
        return errno.ok;
    }
};
var np_requests: NpRequests = .{};
var np_trophy_next_context = std.atomic.Value(i32).init(1);
var np_trophy_next_handle = std.atomic.Value(i32).init(1);
var np_webapi_next_push_handle = std.atomic.Value(i32).init(1);

/// The offline account remains signed in, matching what `sceNpGetState`
/// reports even when PSN itself is unreachable.
pub const np_state_signed_in: u64 = 2;
/// The console's initial local user, the only identity the offline profile models.
pub const np_state_user_id: u64 = 1;

/// NP state notification. Real firmware delivers the current NP state through
/// the registered callback when the title pumps sceNpCheckCallback; a title
/// that never hears back never finishes bringing its online services up. The
/// one pending notification carries signed-in, then the pump goes quiet.
var np_state_mutex: @import("memory").HostMutex = .{};
var np_state_callback: u64 = 0;
var np_state_userdata: u64 = 0;
var np_state_pending: bool = false;
var np_state_delivering: bool = false;
var np_state_generation: u32 = 0;

pub fn reset() void {
    np_state_mutex.lock();
    defer np_state_mutex.unlock();
    np_state_callback = 0;
    np_state_userdata = 0;
    np_state_pending = false;
    np_state_delivering = false;
    np_state_generation +%= 1;
}

pub fn npRegisterStateCallback(callback: u64, userdata: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    np_state_mutex.lock();
    defer np_state_mutex.unlock();
    np_state_callback = callback;
    np_state_userdata = userdata;
    np_state_pending = callback != 0;
    np_state_generation +%= 1;
    return errno.ok;
}

pub fn npCheckCallback(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    np_state_mutex.lock();
    const callback = np_state_callback;
    const userdata = np_state_userdata;
    const generation = np_state_generation;
    if (!np_state_pending or callback == 0 or np_state_delivering) {
        np_state_mutex.unlock();
        return errno.ok;
    }
    np_state_delivering = true;
    np_state_mutex.unlock();

    // The pump runs on the title's own polling thread, which is exactly where
    // firmware invokes the callback. A failed delivery must not fail the pump
    // itself; the title would stop polling. The notification also stays
    // pending so the next pump can retry once the guest thread is available.
    _ = kernel_threading.callGuestCurrent(callback, &.{ np_state_user_id, np_state_signed_in, userdata }) catch |err| {
        std.debug.print("[np] state callback 0x{x} failed: {s}\n", .{ callback, @errorName(err) });
        np_state_mutex.lock();
        np_state_delivering = false;
        np_state_mutex.unlock();
        return errno.ok;
    };

    np_state_mutex.lock();
    defer np_state_mutex.unlock();
    np_state_delivering = false;
    // A registration that happened while the callback ran owns the pending
    // notification; do not let the completed delivery clear it.
    if (np_state_generation == generation) np_state_pending = false;
    return errno.ok;
}

/// NP requests are local bookkeeping objects. Creating one does not contact
/// PSN, so an offline console still returns a usable request identifier.
pub fn npCreateRequest() callconv(abi.guest) i32 {
    return np_requests.create();
}

pub fn npDeleteRequest(request_id: i32) callconv(abi.guest) i32 {
    return np_requests.check(request_id, true);
}

pub fn npCreateAsyncRequest(_: ?*const anyopaque) callconv(abi.guest) i32 {
    // No worker is needed for immediately completed offline operations. Like
    // the reference implementations, accept absent optional worker parameters.
    return npCreateRequest();
}

pub fn npPollAsync(request_id: i32, result: ?*i32) callconv(abi.guest) i32 {
    const output = result orelse return np_error_invalid_argument;
    const status = np_requests.check(request_id, false);
    if (status != errno.ok) return status;
    // Zero means polling has finished, NOT that a PSN operation succeeded.
    output.* = np_error_signed_out;
    return errno.ok;
}

pub fn npAbortRequest(request_id: i32) callconv(abi.guest) i32 {
    // All offline requests are already complete; abort still validates the ID.
    return np_requests.check(request_id, false);
}

pub fn npGetAccountLanguage2(request_id: i32, user_id: i32, output: ?*anyopaque) callconv(abi.guest) i32 {
    if (user_id == -1 or output == null) return np_error_invalid_argument;
    const status = np_requests.check(request_id, false);
    if (status != errno.ok) return status;
    // Account language is server-backed. Do not fabricate a successful result
    // or write through the second argument, which is a user ID, not a pointer.
    return np_error_signed_out;
}

/// Entitlement and signaling libraries have useful offline bootstrap states.
/// Network-backed requests may fail later, but constructing these contexts is
/// local and is required before Unity can finish its platform initialization.
pub fn npEntitlementAccessInitialize(
    init_parameters: u64,
    boot_parameters: u64,
) callconv(abi.guest) i32 {
    if (init_parameters == 0 or boot_parameters == 0) return np_entitlement_error_parameter;
    if (!kernel_memory.isGuestRangeAccessible(init_parameters, 32) or
        !kernel_memory.isGuestRangeAccessible(boot_parameters, 32))
    {
        return errno.KernelError.efault.raw();
    }
    const output: *[32]u8 = @ptrFromInt(boot_parameters);
    @memset(output, 0);
    return errno.ok;
}

pub fn npSessionSignalingInitialize(_: u64) callconv(abi.guest) i32 {
    return errno.ok;
}

fn writeServiceHandle(output: ?*i32, counter: *std.atomic.Value(i32)) i32 {
    const destination = output orelse return errno.KernelError.einval.raw();
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(destination), @sizeOf(i32))) {
        return errno.KernelError.efault.raw();
    }
    destination.* = counter.fetchAdd(1, .acq_rel);
    return errno.ok;
}

pub fn npTrophy2CreateContext(
    output: ?*i32,
    _: i32,
    _: u32,
    _: u64,
) callconv(abi.guest) i32 {
    return writeServiceHandle(output, &np_trophy_next_context);
}

pub fn npTrophy2CreateHandle(output: ?*i32) callconv(abi.guest) i32 {
    return writeServiceHandle(output, &np_trophy_next_handle);
}

const NpTrophy2GameDetails = extern struct {
    num_groups: u32 = 0,
    num_trophies: u32 = 0,
    num_platinum: u32 = 0,
    num_gold: u32 = 0,
    num_silver: u32 = 0,
    num_bronze: u32 = 0,
    title: [128]u8 = [_]u8{0} ** 128,
};

const NpTrophy2GameData = extern struct {
    unlocked_trophies: u32 = 0,
    unlocked_platinum: u32 = 0,
    unlocked_gold: u32 = 0,
    unlocked_silver: u32 = 0,
    unlocked_bronze: u32 = 0,
    progress_percentage: u32 = 0,
};

comptime {
    if (@sizeOf(NpTrophy2GameDetails) != 152) @compileError("SceNpTrophy2GameDetails ABI size mismatch");
    if (@sizeOf(NpTrophy2GameData) != 24) @compileError("SceNpTrophy2GameData ABI size mismatch");
}

/// Trophy metadata remains available to an offline local user. Returning
/// ENOSYS after successfully creating and registering the context leaves
/// Unreal's trophy bootstrap waiting for a result that will never arrive.
pub fn npTrophy2GetGameInfo(
    context: i32,
    handle: i32,
    details: ?*NpTrophy2GameDetails,
    data: ?*NpTrophy2GameData,
) callconv(abi.guest) i32 {
    if (context <= 0 or handle <= 0) return errno.KernelError.einval.raw();
    if (details) |output| {
        if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(NpTrophy2GameDetails))) {
            return errno.KernelError.efault.raw();
        }
        output.* = .{};
        @memcpy(output.title[0..7], "PS5PCEM");
    }
    if (data) |output| {
        if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(NpTrophy2GameData))) {
            return errno.KernelError.efault.raw();
        }
        output.* = .{};
    }
    return errno.ok;
}

pub fn npWebApi2PushEventCreateHandle(library_context: i32) callconv(abi.guest) i32 {
    if (library_context <= 0) return errno.KernelError.einval.raw();
    return np_webapi_next_push_handle.fetchAdd(1, .acq_rel);
}

/// UDS is an offline telemetry sink here, but its bootstrap objects are still
/// real from the title's point of view. Initialisation validates the parameter
/// record and context creation supplies the handle later calls carry around.
pub fn udsInitialize(parameters: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (parameters == 0) return @bitCast(@as(u32, 0x8055_3102));
    if (!kernel_memory.isGuestRangeAccessible(parameters, 16)) return errno.KernelError.efault.raw();
    return errno.ok;
}

pub fn udsCreateContext(output: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (output == 0) return errno.ok;
    if (!kernel_memory.isGuestRangeAccessible(output, @sizeOf(i32))) {
        return errno.KernelError.efault.raw();
    }
    const handle: *i32 = @ptrFromInt(output);
    handle.* = 1;
    return errno.ok;
}

var uds_next_handle = std.atomic.Value(i32).init(1);

/// SDK revisions place the created UDS handle in either the first or second
/// argument. Write the first accessible output, matching the firmware's
/// compatibility behaviour without uploading any telemetry.
pub fn udsCreateHandle(first: u64, second: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    const output = if (first != 0 and kernel_memory.isGuestRangeAccessible(first, @sizeOf(i32)))
        first
    else if (second != 0 and kernel_memory.isGuestRangeAccessible(second, @sizeOf(i32)))
        second
    else
        return errno.KernelError.efault.raw();
    const handle: *i32 = @ptrFromInt(output);
    handle.* = uds_next_handle.fetchAdd(1, .acq_rel);
    return errno.ok;
}

pub fn udsCreateEvent(_: u64, _: u64, third: u64, fourth: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    const output = if (third != 0 and kernel_memory.isGuestRangeAccessible(third, @sizeOf(i32)))
        third
    else if (fourth != 0 and kernel_memory.isGuestRangeAccessible(fourth, @sizeOf(i32)))
        fourth
    else
        return errno.KernelError.efault.raw();
    const handle: *i32 = @ptrFromInt(output);
    handle.* = uds_next_handle.fetchAdd(1, .acq_rel);
    return errno.ok;
}

/// There is no host save-data dialog yet, so an opened dialog is considered
/// dismissed by the time the title polls it.  Returning FINISHED avoids the
/// Unity save plug-in waiting forever for UI that cannot be displayed.
pub fn saveDataDialogFinished(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return 3;
}

/// A headless dialog can always be serviced immediately.
pub fn saveDataDialogReady(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return 1;
}

/// Save-data event queues are empty until persistent storage is implemented.
/// This is the platform's normal NOT_FOUND/no-event result, not ENOSYS, and is
/// therefore safe for polling workers.
pub fn saveDataNoEvent(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return @bitCast(@as(u32, 0x809f0008));
}

const np_game_intent_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8055_3804));
const np_game_intent_error_intent_not_found: i32 = @bitCast(@as(u32, 0x8055_3806));
const np_game_intent_error_value_not_found: i32 = @bitCast(@as(u32, 0x8055_3807));

const NpGameIntentData = extern struct {
    data: [16 * 1024 + 1]u8,
    padding: [7]u8,
};

const NpGameIntentInfo = extern struct {
    size: usize,
    user_id: i32,
    intent_type: [33]u8,
    padding: [7]u8,
    reserved: [256]u8,
    intent_data: NpGameIntentData,
};

/// Game Intent is available even when PlayStation Network is offline.  There
/// simply is no launch intent to deliver for a title started from this runner.
pub fn npGameIntentInitialize(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return errno.ok;
}

pub fn npGameIntentTerminate(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return errno.ok;
}

pub fn npGameIntentReceiveIntent(info_address: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (info_address == 0) return np_game_intent_error_invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(info_address, @sizeOf(NpGameIntentInfo))) {
        return errno.KernelError.efault.raw();
    }

    const info: *NpGameIntentInfo = @ptrFromInt(info_address);
    info.user_id = -1;
    @memset(&info.intent_type, 0);
    @memset(&info.intent_data.data, 0);
    @memset(&info.intent_data.padding, 0);
    return np_game_intent_error_intent_not_found;
}

pub fn npGameIntentGetPropertyValueString(
    intent_data_address: u64,
    key_address: u64,
    value_address: u64,
    value_size: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) i32 {
    if (intent_data_address == 0 or key_address == 0 or value_address == 0 or value_size == 0) {
        return np_game_intent_error_invalid_argument;
    }
    if (!kernel_memory.isGuestRangeAccessible(intent_data_address, @sizeOf(NpGameIntentData)) or
        !kernel_memory.isGuestRangeAccessible(key_address, 1) or
        !kernel_memory.isGuestRangeAccessible(value_address, 1))
    {
        return errno.KernelError.efault.raw();
    }

    const value: *u8 = @ptrFromInt(value_address);
    value.* = 0;
    return np_game_intent_error_value_not_found;
}

const table = @import("services_table.zig");

pub fn register(db: *symbols.Database, gpa: std.mem.Allocator) symbols.Error!void {
    inline for (table.all) |entry| {
        try db.addLibrary(
            gpa,
            .{ .name = entry.library, .version = 1 },
            .{ .name = entry.module, .version_major = 1, .version_minor = 1 },
            entry.exports,
        );
    }
}

/// How many entry points this module answers, across every library.
pub fn count() usize {
    var total: usize = 0;
    inline for (table.all) |entry| total += entry.exports.len;
    return total;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "an absent service reports absence rather than success" {
    // A title told its request succeeded goes looking for a result nothing
    // produced, and fails somewhere with nothing pointing back here.
    try testing.expect(absent(0, 0, 0, 0, 0, 0) < 0);
    try testing.expect(offline(0, 0, 0, 0, 0, 0) < 0);
    try testing.expect(noDevice(0, 0, 0, 0, 0, 0) < 0);
    try testing.expectEqual(errno.ok, accept(0, 0, 0, 0, 0, 0));
}

test "JpegEnc imports link without reporting nonexistent encoder contexts" {
    var db = symbols.Database{};
    defer db.deinit(testing.allocator);
    try register(&db, testing.allocator);
    for ([_]*const [11:0]u8{ "o6ZgXfFdWXQ", "K+rocojkr-I", "j1LyMdaM+C0", "QbrU0cUghEM" }) |id| {
        const symbol = db.findById(id, .function) orelse return error.MissingJpegEncExport;
        try testing.expectEqualStrings("libSceJpegEnc", symbol.key.library.name);
        try testing.expectEqualStrings("libSceJpegEnc", symbol.key.module.name);
        const entry: *const @TypeOf(accept) = @ptrFromInt(symbol.address);
        try testing.expect(entry(0, 0, 0, 0, 0, 0) < 0);
    }
}

test "VoiceQoS connection attributes link and preserve caller memory while offline" {
    var db = symbols.Database{};
    defer db.deinit(testing.allocator);
    try register(&db, testing.allocator);
    const entry = db.findById("KCGOxg8iX7s", .function) orelse return error.MissingVoiceQoSAttribute;
    try testing.expectEqualStrings("libSceVoiceQoS", entry.key.library.name);
    try testing.expectEqualStrings("libSceVoiceQoS", entry.key.module.name);
    const configure: *const @TypeOf(offline) = @ptrFromInt(entry.address);
    var attribute: [16]u8 = @splat(0xa5);
    try testing.expectEqual(unavailable, configure(1, 0, @intFromPtr(&attribute), attribute.len, 0, 0));
    try testing.expectEqualSlices(u8, &([_]u8{0xa5} ** 16), &attribute);
    // Failed initialization cannot leave a usable connection, even if a caller
    // keeps configuring it. No parameter is dereferenced on this error path.
    const initialize = db.findById("U8IfNl6-Css", .function) orelse return error.MissingVoiceQoSInit;
    const init: *const @TypeOf(offline) = @ptrFromInt(initialize.address);
    try testing.expectEqual(unavailable, init(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(unavailable, configure(0, 0, 0, 0, 0, 0));
}

test "IPMI imports resolve and refuse client creation without fabricating an object" {
    var db = symbols.Database{};
    defer db.deinit(testing.allocator);
    try register(&db, testing.allocator);
    const config_symbol = db.findById("O1lQ2+do5r4", .function) orelse return error.MissingIpmiConfig;
    const create_symbol = db.findById("0zsTiDhM0nU", .function) orelse return error.MissingIpmiCreate;
    try testing.expectEqualStrings("libSceIpmi", config_symbol.key.library.name);
    try testing.expectEqualStrings("libSceIpmi", create_symbol.key.module.name);
    const init_config: *const @TypeOf(ipmiClientConfigInit) = @ptrFromInt(config_symbol.address);
    const create: *const @TypeOf(ipmiClientCreate) = @ptrFromInt(create_symbol.address);
    var config: [256]u8 = @splat(0xa5);
    var output: ?*anyopaque = null;
    init_config(&config);
    try testing.expectEqual(unavailable, create(&output, &config, null, null));
    try testing.expect(output == null);
    try testing.expectEqualSlices(u8, &([_]u8{0xa5} ** 256), &config);
}

test "offline NP state callback retries a failed delivery" {
    reset();
    defer reset();
    try testing.expectEqual(errno.ok, npRegisterStateCallback(0x1234, 0x5678, 0, 0, 0, 0));
    // No executor is attached in a unit test, so delivery fails. The pending
    // notification must survive so a later pump can try again.
    try testing.expectEqual(errno.ok, npCheckCallback(0, 0, 0, 0, 0, 0));
    try testing.expect(np_state_pending);
    try testing.expect(!np_state_delivering);
    try testing.expectEqual(@as(u64, 0x1234), np_state_callback);
    try testing.expectEqual(@as(u64, 0x5678), np_state_userdata);
    // Clearing the registration cancels the notification.
    try testing.expectEqual(errno.ok, npRegisterStateCallback(0, 0x5678, 0, 0, 0, 0));
    try testing.expect(!np_state_pending);
    try testing.expectEqual(errno.ok, npCheckCallback(0, 0, 0, 0, 0, 0));
}

test "offline NP callback preserves its ABI and reentrant registration" {
    const Probe = struct {
        calls: usize = 0,
        last_call: ?kernel_threading.GuestCall = null,

        fn start(_: ?*anyopaque, _: kernel_threading.StartRequest) kernel_threading.BackendError!void {
            return error.StartFailed;
        }

        fn call(raw: ?*anyopaque, request: kernel_threading.GuestCall) kernel_threading.BackendError!u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.last_call = request;
            if (self.calls == 1) {
                // Guest callbacks can replace their registration and pump
                // recursively. Neither may lose or duplicate the new event.
                _ = npRegisterStateCallback(0x5678, 0xabcd, 0, 0, 0, 0);
                _ = npCheckCallback(0, 0, 0, 0, 0, 0);
            }
            return 0;
        }
    };
    var space = try @import("memory").AddressSpace.init(testing.allocator);
    defer space.deinit();
    var registry = @import("loader").TlsRegistry{};
    defer registry.deinit(testing.allocator);
    var manager = kernel_threading.Manager{};
    manager.init(testing.allocator, &space, &registry);
    defer manager.deinit();
    var probe = Probe{};
    manager.setBackend(.{ .context = &probe, .start_fn = Probe.start, .call_fn = Probe.call });
    kernel_threading.attachManager(&manager);
    defer kernel_threading.attachManager(null);
    reset();
    defer reset();

    try testing.expectEqual(errno.ok, npRegisterStateCallback(0x1234, 0x9876, 0, 0, 0, 0));
    try testing.expectEqual(errno.ok, npCheckCallback(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expectEqual(@as(u64, 0x1234), probe.last_call.?.entry_point);
    try testing.expectEqual(@as(u8, 3), probe.last_call.?.argument_count);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 0x9876 }, probe.last_call.?.arguments[0..3]);

    try testing.expectEqual(errno.ok, npCheckCallback(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(@as(usize, 2), probe.calls);
    try testing.expectEqual(@as(u64, 0x5678), probe.last_call.?.entry_point);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 0xabcd }, probe.last_call.?.arguments[0..3]);
    try testing.expectEqual(errno.ok, npCheckCallback(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(@as(usize, 2), probe.calls);
}

test "offline NP profile exposes a stable online id" {
    var online_id: [20]u8 = @splat(0xa5);
    try testing.expectEqual(errno.ok, npGetOnlineId(0x1000_0000, &online_id));
    try testing.expectEqualSlices(u8, "PS5PCEM", online_id[0..7]);
    try testing.expectEqualSlices(u8, &([_]u8{0} ** 13), online_id[7..]);
    try testing.expectEqual(errno.KernelError.einval.raw(), npGetOnlineId(-1, &online_id));
    try testing.expectEqual(errno.KernelError.einval.raw(), npGetOnlineId(0x1000_0000, null));
}

test "offline NP requests have a local lifecycle" {
    const first = npCreateRequest();
    const second = npCreateRequest();
    try testing.expect(first > 0 and second > 0 and first != second);
    try testing.expectEqual(errno.ok, npDeleteRequest(first));
    try testing.expectEqual(np_error_request_not_found, npDeleteRequest(first));
    try testing.expectEqual(np_error_request_not_found, npDeleteRequest(0));
    try testing.expectEqual(errno.ok, npDeleteRequest(second));
}

test "offline NP async requests share lifecycle and report a failed operation" {
    const sync_id = npCreateRequest();
    defer _ = npDeleteRequest(sync_id);
    var parameters: [64]u8 = @splat(0);
    const async_id = npCreateAsyncRequest(&parameters);
    try testing.expect(async_id > 0 and async_id != sync_id);
    var result: i32 = 123;
    try testing.expectEqual(errno.ok, npPollAsync(async_id, &result));
    try testing.expectEqual(np_error_signed_out, result);
    try testing.expectEqual(np_error_invalid_argument, npPollAsync(async_id, null));
    try testing.expectEqual(errno.ok, npAbortRequest(async_id));
    var language: [16]u8 = @splat(0xa5);
    try testing.expectEqual(np_error_signed_out, npGetAccountLanguage2(async_id, 1, &language));
    try testing.expectEqualSlices(u8, &([_]u8{0xa5} ** 16), &language);
    try testing.expectEqual(np_error_invalid_argument, npGetAccountLanguage2(async_id, -1, &language));
    try testing.expectEqual(np_error_invalid_argument, npGetAccountLanguage2(async_id, 1, null));
    try testing.expectEqual(errno.ok, npDeleteRequest(async_id));
    result = 123;
    try testing.expectEqual(np_error_request_not_found, npPollAsync(async_id, &result));
    try testing.expectEqual(@as(i32, 123), result);
    try testing.expectEqual(np_error_request_not_found, npAbortRequest(async_id));
    try testing.expectEqual(np_error_request_not_found, npGetAccountLanguage2(async_id, 1, &language));
    try testing.expectEqual(np_error_request_not_found, npPollAsync(-1, &result));
    const default_id = npCreateAsyncRequest(null);
    try testing.expect(default_id > 0 and default_id != sync_id and default_id != async_id);
    try testing.expectEqual(errno.ok, npDeleteRequest(default_id));
}

test "offline NP request pool handles capacity and positive ID wrap" {
    var requests: NpRequests = .{};
    var ids: [64]i32 = undefined;
    for (&ids) |*id| id.* = requests.create();
    try testing.expectEqual(np_error_out_of_memory, requests.create());
    try testing.expectEqual(errno.ok, requests.check(ids[0], true));
    requests.next_id = std.math.maxInt(i32);
    const high = requests.create();
    try testing.expectEqual(std.math.maxInt(i32), high);
    try testing.expectEqual(errno.ok, requests.check(high, true));
    const wrapped = requests.create();
    try testing.expectEqual(@as(i32, 1), wrapped);
    try testing.expectEqual(errno.ok, requests.check(ids[1], true));
    const reused_slot = requests.create();
    try testing.expect(reused_slot > 0 and reused_slot != wrapped);
    try testing.expectEqual(np_error_out_of_memory, requests.create());
}

test "offline trophy profile returns initialized game metadata" {
    var details: NpTrophy2GameDetails = undefined;
    var data: NpTrophy2GameData = undefined;
    try testing.expectEqual(errno.ok, npTrophy2GetGameInfo(1, 1, &details, &data));
    try testing.expectEqualSlices(u8, "PS5PCEM", details.title[0..7]);
    try testing.expectEqual(@as(u32, 0), details.num_trophies);
    try testing.expectEqual(@as(u32, 0), data.progress_percentage);
    try testing.expectEqual(errno.KernelError.einval.raw(), npTrophy2GetGameInfo(0, 1, &details, &data));
}

test "the refusal sits outside every library's own numbering" {
    // Each service library numbers its errors in a space of its own. A code
    // invented inside one of those spaces could be mistaken for a documented
    // outcome and acted on; this one cannot.
    const status: u32 = @bitCast(unavailable);
    try testing.expectEqual(@as(u32, 0x8002_004e), status);
}

test "game intent ABI and offline outcomes match the platform" {
    try testing.expectEqual(@as(usize, 16_392), @sizeOf(NpGameIntentData));
    try testing.expectEqual(@as(usize, 16_704), @sizeOf(NpGameIntentInfo));
    try testing.expectEqual(errno.ok, npGameIntentInitialize(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(errno.ok, npGameIntentTerminate(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(np_game_intent_error_invalid_argument, npGameIntentReceiveIntent(0, 0, 0, 0, 0, 0));
    try testing.expectEqual(np_game_intent_error_invalid_argument, npGameIntentGetPropertyValueString(0, 0, 0, 0, 0, 0));
}

test "game update reports a successful offline check" {
    try testing.expectEqual(@as(usize, 48), @sizeOf(GameUpdateCheckParam));
    try testing.expectEqual(@as(usize, 48), @sizeOf(GameUpdateCheckResult));
    try testing.expectEqual(@as(usize, 48), @sizeOf(GameUpdateAddcontVersionInfo));
    try testing.expectEqual(errno.ok, gameUpdateInitialize());
    const request = gameUpdateCreateRequest();
    try testing.expectEqual(@as(i32, 1), request);
    const parameters = GameUpdateCheckParam{
        .size = @sizeOf(GameUpdateCheckParam),
        .option = 0,
        .reserved = @splat(0),
    };
    var result = std.mem.zeroes(GameUpdateCheckResult);
    result.size = @sizeOf(GameUpdateCheckResult);
    result.found = 1;
    result.addcont_found = 1;
    try testing.expectEqual(errno.ok, gameUpdateCheck(request, &parameters, &result));
    try testing.expectEqual(@as(u8, 0), result.found);
    try testing.expectEqual(@as(u8, 0), result.addcont_found);
    try testing.expectEqual(errno.ok, gameUpdateDeleteRequest(request));
    try testing.expectEqual(game_update_error_request_not_found, gameUpdateDeleteRequest(request));
    try testing.expectEqual(errno.ok, gameUpdateTerminate());
}

test "offline NP bootstrap creates local contexts" {
    var init_parameters: [32]u8 = @splat(0xa5);
    var boot_parameters: [32]u8 = @splat(0xa5);
    try testing.expectEqual(
        errno.ok,
        npEntitlementAccessInitialize(@intFromPtr(&init_parameters), @intFromPtr(&boot_parameters)),
    );
    try testing.expectEqualSlices(u8, &([_]u8{0} ** 32), &boot_parameters);
    try testing.expectEqual(errno.ok, npSessionSignalingInitialize(0));

    np_trophy_next_context.store(1, .release);
    np_trophy_next_handle.store(1, .release);
    np_webapi_next_push_handle.store(1, .release);
    var context: i32 = 0;
    var handle: i32 = 0;
    try testing.expectEqual(errno.ok, npTrophy2CreateContext(&context, 0x1000_0000, 0, 0));
    try testing.expectEqual(errno.ok, npTrophy2CreateHandle(&handle));
    try testing.expectEqual(@as(i32, 1), context);
    try testing.expectEqual(@as(i32, 1), handle);
    try testing.expectEqual(@as(i32, 1), npWebApi2PushEventCreateHandle(4));
}

test "every service entry point registers under its published identifier" {
    var db = symbols.Database{};
    defer db.deinit(testing.allocator);
    try register(&db, testing.allocator);
    try testing.expectEqual(count(), db.count());
    try testing.expect(count() > 300);
}

test "a streaming session reports itself absent across its whole block" {
    // The block is the title's, and every byte of it must describe the
    // session rather than whatever the memory held before.
    var status: [remoteplay_status_bytes]u8 = @splat(0xa7);
    try testing.expectEqual(errno.ok, remoteplayGetConnectionStatus(0, &status));
    for (status) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(errno.ok, remoteplayGetConnectionStatus(0, null));
}

test "installed content is answered as being on the drive" {
    var on_drive: u32 = 0;
    try testing.expectEqual(errno.ok, discMapIsRequestOnHDD("/app0/data.pak", 0, 4096, &on_drive));
    try testing.expectEqual(@as(u32, 1), on_drive);

    // A question with nowhere to put the answer is refused rather than
    // reported as answered.
    try testing.expectEqual(
        disc_map_error_invalid_argument,
        discMapIsRequestOnHDD("/app0/data.pak", 0, 4096, null),
    );
    try testing.expectEqual(disc_map_error_invalid_argument, discMapIsRequestOnHDD(null, 0, 0, &on_drive));
}

test "JSON2 initializer diagnostic hooks accept registration" {
    var db = symbols.Database{};
    defer db.deinit(testing.allocator);
    try register(&db, testing.allocator);
    inline for (&.{ "+drDFyAS6u4", "00oCq0RwSAY", "i1393UBWu1U", "tck9g-yOqPg", "GvGvswb0v34", "W72B9ylU2JA" }) |id| {
        const symbol = db.findById(id, .function) orelse return error.MissingJson2Hook;
        const hook: *const @TypeOf(accept) = @ptrFromInt(symbol.address);
        try testing.expectEqual(errno.ok, hook(0, 0, 0, 0, 0, 0));
    }
}
