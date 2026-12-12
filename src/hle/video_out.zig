// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Process-wide VideoOut buffer registry shared by the firmware entry points
//! and the GPU submission bridge.
//!
//! The guest registers display allocations through libSceVideoOut, then names
//! one of those slots in either a CPU flip or a PM4 `SetFlip`. Keeping the
//! registry API-neutral lets HLE validate that relationship without depending
//! on Vulkan or a host window system.

const std = @import("std");
const gpu = @import("gpu");

pub const maximum_buffers: usize = 16;
pub const maximum_attribute_groups: usize = 4;
pub const primary_handle: i32 = 1;

pub const BufferAttribute2 = extern struct {
    reserved0: u32 = 0,
    tiling_mode: u32 = 0,
    aspect_ratio: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pitch_in_pixels: u32 = 0,
    option: u64 = 0,
    pixel_format: u64 = 0,
    dcc_clear_color: u64 = 0,
    dcc_control: u32 = 0,
    padding: u32 = 0,
    reserved1: [3]u64 = .{ 0, 0, 0 },
};

pub const Buffer = extern struct {
    data: ?*const anyopaque,
    metadata: ?*const anyopaque,
    reserved: [2]?*const anyopaque,
};

pub const Registration = struct {
    index: i32,
    set_index: i32,
    data_address: u64,
    metadata_address: u64,
    category: i32,
    attribute: BufferAttribute2,
};

/// Host-side flip status. Guest `sceVideoOutGetFlipStatus` maps this into the
/// full PS5 `SceVideoOutFlipStatus` layout (see bootstrap VideoOutFlipStatus).
pub const FlipStatus = struct {
    count: u64 = 0,
    process_time: u64 = 0,
    flip_argument: i64 = 0,
    process_time_counter: u64 = 0,
    flip_pending_count: i32 = 0,
    /// -1 until the first completed flip (matches console init).
    current_buffer: i32 = -1,
    submit_process_time_counter: u64 = 0,
};

/// Guest `SceVideoOutVblankStatus` (0x28 bytes).
pub const VblankStatus = struct {
    count: u64 = 0,
    process_time: u64 = 0,
    process_time_counter: u64 = 0,
    flags: u8 = 0,
    phase: u8 = 0,
};

pub const RegisterError = error{
    InvalidValue,
    InvalidAddress,
    InvalidOption,
    InvalidCategory,
    InvalidIndex,
    SlotOccupied,
};

const AttributeGroup = struct {
    occupied: bool = false,
    category: i32 = 0,
    attribute: BufferAttribute2 = .{},
};

const BufferSlot = struct {
    occupied: bool = false,
    set_index: i32 = -1,
    data_address: u64 = 0,
    metadata_address: u64 = 0,
    pending_eop: ?gpu.state.Flip = null,
};

const Lock = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *Lock) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Lock) void {
        self.inner.unlock();
    }
};

var lock = Lock{};
var opened = false;
var groups: [maximum_attribute_groups]AttributeGroup = [_]AttributeGroup{.{}} ** maximum_attribute_groups;
var buffers: [maximum_buffers]BufferSlot = [_]BufferSlot{.{}} ** maximum_buffers;
var buffer_labels: [maximum_buffers]u64 align(8) = [_]u64{0} ** maximum_buffers;
var flip_status = FlipStatus{};
var previous_buffer: i32 = -1;
var vblank_count: u64 = 0;
var open_process_time_us: u64 = 0;
var last_flip_argument: i64 = 0;
var has_last_flip_argument: bool = false;
var next_flip_time_us: u64 = 0;
/// Cap from PS5_FPS_LIMIT in frames per second; zero leaves flips uncapped.
var frame_limit_hz: u32 = 0;
/// CPU flips are paced to the emulated 120 Hz refresh even without a cap.
const cpu_flip_interval_us: u64 = 8_333;
// The currently modeled VideoOut ABI distinguishes HD (1) and UHD (2).
// Keep this independent of registered buffers: games may render internally at
// a higher resolution than the selected output. Do not invent 1440p/8K ABI IDs.
const OutputDimensions = struct { width: u32, height: u32 };
var output_dimensions: OutputDimensions = .{ .width = 1920, .height = 1080 };

pub fn configureOutputResolution(width: u32, height: u32) void {
    lock.lock();
    defer lock.unlock();
    output_dimensions = .{ .width = width, .height = height };
}

pub fn outputResolutionClass() u32 {
    const dimensions = outputDimensions();
    return if (dimensions.width >= 3840 or dimensions.height >= 2160) 2 else 1;
}

pub fn outputDimensions() OutputDimensions {
    lock.lock();
    defer lock.unlock();
    return output_dimensions;
}

pub fn reset() void {
    lock.lock();
    defer lock.unlock();
    opened = false;
    groups = [_]AttributeGroup{.{}} ** maximum_attribute_groups;
    buffers = [_]BufferSlot{.{}} ** maximum_buffers;
    buffer_labels = [_]u64{0} ** maximum_buffers;
    flip_status = .{};
    previous_buffer = -1;
    vblank_count = 0;
    open_process_time_us = 0;
    last_flip_argument = 0;
    has_last_flip_argument = false;
    next_flip_time_us = 0;
    frame_limit_hz = 0;
    output_dimensions = .{ .width = 1920, .height = 1080 };
}

/// Sets the launcher's frame cap; zero removes it.
pub fn setFrameLimit(hz: u32) void {
    lock.lock();
    defer lock.unlock();
    frame_limit_hz = hz;
}

pub fn frameLimit() u32 {
    lock.lock();
    defer lock.unlock();
    return frame_limit_hz;
}

pub fn open(index: i32) bool {
    if (index != 0) return false;
    lock.lock();
    defer lock.unlock();
    if (opened) return false;
    opened = true;
    vblank_count = 0;
    open_process_time_us = 0;
    next_flip_time_us = 0;
    return true;
}

/// Pace completed flips without adding a full refresh interval to slow frames.
/// Reserve under the VideoOut lock; the caller sleeps after releasing it.
/// CPU flips keep the 120 Hz refresh, or the frame cap when it is slower.
pub fn reserveFlipDelay(process_time_us: u64) u32 {
    lock.lock();
    defer lock.unlock();
    if (!opened) return 0;
    // A finished frame no longer waits out a 60 Hz slot.
    return reserveSlotLocked(process_time_us, @max(cpu_flip_interval_us, frameIntervalLocked()));
}

/// Pacing for flips completed from a GPU command stream: zero unless the
/// launcher set a cap. Shares the deadline with CPU flips, so a title that
/// mixes both still gets one frame per slot.
pub fn reserveFrameLimitDelay(process_time_us: u64) u32 {
    lock.lock();
    defer lock.unlock();
    if (!opened) return 0;
    const interval_us = frameIntervalLocked();
    if (interval_us == 0) return 0;
    return reserveSlotLocked(process_time_us, interval_us);
}

fn frameIntervalLocked() u64 {
    if (frame_limit_hz == 0) return 0;
    return std.time.us_per_s / frame_limit_hz;
}

/// A frame that arrives late starts the next slot from now: missed slots are
/// not caught up with a burst of undelayed flips.
fn reserveSlotLocked(process_time_us: u64, interval_us: u64) u32 {
    const deadline = @max(next_flip_time_us, process_time_us);
    const delay = deadline - process_time_us;
    next_flip_time_us = deadline +| interval_us;
    return @intCast(@min(delay, std.math.maxInt(u32)));
}

test "flip pacing credits rendering time and does not catch up missed frames" {
    reset();
    defer reset();
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(1_000));
    try std.testing.expect(open(0));
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(1_000));
    try std.testing.expectEqual(@as(u32, 5_333), reserveFlipDelay(4_000));
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(18_333));
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(100_000));
    try std.testing.expectEqual(@as(u32, 7_333), reserveFlipDelay(101_000));
    try std.testing.expect(close(primary_handle));
    try std.testing.expect(open(0));
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(102_000));
}

test "a frame cap paces command-stream flips and slows CPU flips below 120 Hz" {
    reset();
    defer reset();
    try std.testing.expect(open(0));
    // Without a cap, command-stream flips are never delayed.
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(1_000));
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(1_100));

    setFrameLimit(60);
    try std.testing.expectEqual(@as(u32, 60), frameLimit());
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(10_000));
    // The next slot opens 16,666 us later; a frame finished after 4 ms waits.
    try std.testing.expectEqual(@as(u32, 12_666), reserveFrameLimitDelay(14_000));
    // A slow frame is not delayed further and does not earn a catch-up burst.
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(80_000));
    try std.testing.expectEqual(@as(u32, 16_666), reserveFrameLimitDelay(80_000));

    // CPU flips follow the cap when it is slower than the 120 Hz refresh.
    setFrameLimit(30);
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(200_000));
    try std.testing.expectEqual(@as(u32, 33_333), reserveFlipDelay(200_000));
    setFrameLimit(120);
    try std.testing.expectEqual(@as(u32, 0), reserveFlipDelay(400_000));
    try std.testing.expectEqual(@as(u32, 8_333), reserveFlipDelay(400_000));

    setFrameLimit(0);
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(500_000));
    try std.testing.expectEqual(@as(u32, 0), reserveFrameLimitDelay(500_000));
}

/// Records process time at open so GetVblankStatus can report elapsed time.
pub fn noteOpenProcessTime(process_time_us: u64) void {
    lock.lock();
    defer lock.unlock();
    open_process_time_us = process_time_us;
}

/// Advances the emulated display refresh once (~8.3 ms at 120 Hz).
pub fn advanceVblank(process_time_us: u64, process_time_counter: u64) VblankStatus {
    lock.lock();
    defer lock.unlock();
    if (!opened) return .{};
    vblank_count += 1;
    const elapsed = if (process_time_us >= open_process_time_us)
        process_time_us - open_process_time_us
    else
        0;
    return .{
        .count = vblank_count,
        .process_time = elapsed,
        .process_time_counter = process_time_counter,
        .flags = 0,
        .phase = 0,
    };
}

pub fn vblankStatus(handle: i32, process_time_us: u64, process_time_counter: u64) ?VblankStatus {
    lock.lock();
    defer lock.unlock();
    if (handle != primary_handle or !opened) return null;
    // Advance count with wall time so a title that only polls still sees progress.
    const elapsed = if (process_time_us >= open_process_time_us)
        process_time_us - open_process_time_us
    else
        0;
    const expected = elapsed / 8_333;
    if (expected > vblank_count) vblank_count = expected;
    return .{
        .count = vblank_count,
        .process_time = elapsed,
        .process_time_counter = process_time_counter,
        .flags = 0,
        .phase = 0,
    };
}

pub fn close(handle: i32) bool {
    lock.lock();
    defer lock.unlock();
    if (handle != primary_handle or !opened) return false;
    opened = false;
    groups = [_]AttributeGroup{.{}} ** maximum_attribute_groups;
    buffers = [_]BufferSlot{.{}} ** maximum_buffers;
    buffer_labels = [_]u64{0} ** maximum_buffers;
    previous_buffer = -1;
    return true;
}

pub fn validHandle(handle: i32) bool {
    lock.lock();
    defer lock.unlock();
    return handle == primary_handle and opened;
}

pub fn registerBuffers(
    set_index: i32,
    buffer_index_start: i32,
    input: []const Buffer,
    attribute: BufferAttribute2,
    category: i32,
) RegisterError!void {
    if (set_index < 0 or set_index >= maximum_attribute_groups or
        buffer_index_start < 0 or buffer_index_start >= maximum_buffers or
        input.len == 0 or input.len > maximum_buffers or
        @as(usize, @intCast(buffer_index_start)) + input.len > maximum_buffers)
    {
        return error.InvalidValue;
    }
    if (category != 0 and category != 1) return error.InvalidCategory;
    for (input) |entry| {
        if (entry.data == null) return error.InvalidAddress;
    }

    lock.lock();
    defer lock.unlock();
    const group_index: usize = @intCast(set_index);
    if (groups[group_index].occupied) return error.InvalidIndex;
    const first: usize = @intCast(buffer_index_start);
    for (buffers[first .. first + input.len]) |slot| {
        if (slot.occupied) return error.SlotOccupied;
    }

    groups[group_index] = .{
        .occupied = true,
        .category = category,
        .attribute = attribute,
    };
    for (input, 0..) |entry, index| {
        const slot_index = first + index;
        buffers[slot_index] = .{
            .occupied = true,
            .set_index = set_index,
            .data_address = @intFromPtr(entry.data.?),
            .metadata_address = if (entry.metadata) |address| @intFromPtr(address) else 0,
        };
        buffer_labels[slot_index] = 0;
    }
}

pub fn changeAttribute(set_index: i32, attribute: BufferAttribute2) RegisterError!void {
    if (set_index < 0 or set_index >= maximum_attribute_groups) return error.InvalidValue;
    lock.lock();
    defer lock.unlock();
    const index: usize = @intCast(set_index);
    if (!groups[index].occupied) return error.InvalidIndex;
    groups[index].attribute = attribute;
}

pub fn unregisterBuffers(set_index: i32) RegisterError!void {
    if (set_index < 0 or set_index >= maximum_attribute_groups) return error.InvalidValue;
    lock.lock();
    defer lock.unlock();
    const group_index: usize = @intCast(set_index);
    if (!groups[group_index].occupied) return error.InvalidIndex;
    groups[group_index] = .{};
    for (&buffers) |*slot| {
        if (slot.occupied and slot.set_index == set_index) {
            const slot_index = (@intFromPtr(slot) - @intFromPtr(&buffers)) / @sizeOf(BufferSlot);
            slot.* = .{};
            buffer_labels[slot_index] = 0;
        }
    }
}

/// Base of the 16 contiguous 64-bit labels used by AGC flip packets.
pub fn labelAddress(handle: i32) ?u64 {
    lock.lock();
    defer lock.unlock();
    if (handle != primary_handle or !opened) return null;
    return @intFromPtr(&buffer_labels);
}

/// Gives the command processor access to labels even though they live in HLE
/// state rather than in a title-owned virtual-memory allocation.
pub fn readLabelMemory(address: u64, output: []u8) bool {
    const range = labelByteRange(address, output.len) orelse return false;
    lock.lock();
    defer lock.unlock();
    const bytes = std.mem.asBytes(&buffer_labels);
    @memcpy(output, bytes[range.start..range.end]);
    return true;
}

pub fn writeLabelMemory(address: u64, input: []const u8) bool {
    const range = labelByteRange(address, input.len) orelse return false;
    lock.lock();
    defer lock.unlock();
    const bytes = std.mem.asBytes(&buffer_labels);
    @memcpy(bytes[range.start..range.end], input);
    return true;
}

fn labelByteRange(address: u64, length: usize) ?struct { start: usize, end: usize } {
    const base = @intFromPtr(&buffer_labels);
    if (address < base) return null;
    const offset = address - base;
    const byte_length = @sizeOf(@TypeOf(buffer_labels));
    if (offset > byte_length or length > byte_length - offset) return null;
    return .{ .start = @intCast(offset), .end = @intCast(offset + length) };
}

/// Occupied display-buffer virtual addresses, in slot order.
///
/// Presentation consults the whole registered set when choosing a channel
/// order, because titles rotate through these allocations and they must all
/// be read the same way.
pub fn copyRegisteredAddresses(out: []u64) usize {
    lock.lock();
    defer lock.unlock();
    var count: usize = 0;
    for (buffers) |slot| {
        if (!slot.occupied or slot.data_address == 0) continue;
        if (count == out.len) break;
        out[count] = slot.data_address;
        count += 1;
    }
    return count;
}

pub fn resolve(handle: u32, buffer_index: i32) ?Registration {
    lock.lock();
    defer lock.unlock();
    if (handle != primary_handle or !opened or buffer_index < 0 or buffer_index >= maximum_buffers) {
        return null;
    }
    const slot = buffers[@intCast(buffer_index)];
    if (!slot.occupied or slot.set_index < 0 or slot.set_index >= maximum_attribute_groups) return null;
    const group = groups[@intCast(slot.set_index)];
    if (!group.occupied) return null;
    return .{
        .index = buffer_index,
        .set_index = slot.set_index,
        .data_address = slot.data_address,
        .metadata_address = slot.metadata_address,
        .category = group.category,
        .attribute = group.attribute,
    };
}

pub fn resolveFlip(flip: gpu.state.Flip) ?Registration {
    return resolve(flip.video_out_handle, flip.display_buffer_index);
}

/// The native AGC driver reserves the flip before it submits the DCB that
/// finishes drawing the buffer. Its RELEASE_MEM identifies the slot by label.
pub fn queueEopFlip(flip: gpu.state.Flip, process_time_counter: u64) RegisterError!void {
    lock.lock();
    defer lock.unlock();
    const index = flip.display_buffer_index;
    if (!opened or flip.video_out_handle != primary_handle or index < 0 or index >= maximum_buffers)
        return error.InvalidIndex;
    const slot = &buffers[@intCast(index)];
    if (!slot.occupied) return error.InvalidIndex;
    if (slot.pending_eop != null) return error.SlotOccupied;
    slot.pending_eop = flip;
    flip_status.submit_process_time_counter = process_time_counter;
}

pub fn pendingEopFlip(release: gpu.state.ReleaseMem) ?gpu.state.Flip {
    if (release.destination > 1 or release.data_selection != 2 or release.data != 1 or
        release.interrupt != 2) return null;
    const range = labelByteRange(release.address, @sizeOf(u64)) orelse return null;
    if (range.start % @sizeOf(u64) != 0) return null;
    lock.lock();
    defer lock.unlock();
    return buffers[range.start / @sizeOf(u64)].pending_eop;
}

pub const FlipSource = enum { direct, eop };

pub fn completeFlip(flip: gpu.state.Flip, source: FlipSource) bool {
    lock.lock();
    defer lock.unlock();
    if (flip.video_out_handle != primary_handle or !opened or
        flip.display_buffer_index < -1 or flip.display_buffer_index >= maximum_buffers or
        (flip.display_buffer_index >= 0 and !buffers[@intCast(flip.display_buffer_index)].occupied))
    {
        return false;
    }
    if (source == .eop) {
        if (flip.display_buffer_index < 0) return false;
        const slot = &buffers[@intCast(flip.display_buffer_index)];
        if (!std.meta.eql(slot.pending_eop orelse return false, flip)) return false;
        slot.pending_eop = null;
    } else if (flip_status.flip_pending_count > 0) {
        flip_status.flip_pending_count -= 1;
    }
    flip_status.count += 1;
    flip_status.flip_argument = flip.argument;
    flip_status.current_buffer = flip.display_buffer_index;
    last_flip_argument = flip.argument;
    has_last_flip_argument = true;
    // process_time / process_time_counter filled at GetFlipStatus time so they
    // stay current when the title polls after the equeue wakes.
    // Publish a rising generation on every registered buffer label. Titles
    // that CPU-poll WaitUntilSafe-style labels after flip often wait for a
    // non-zero / increasing value; zeroing slots parked encode after the
    // first full DCB (only ACQUIRE_MEM ring kicks followed).
    const gen = flip_status.count;
    const kernel_runtime = @import("libs/kernel_runtime.zig");
    for (&buffer_labels, 0..) |*label, i| {
        if (buffers[i].occupied or label.* != 0) {
            label.* = gen;
            kernel_runtime.wakeSyncAddress(@intFromPtr(label), std.math.maxInt(usize));
        }
    }
    if (flip.display_buffer_index >= 0 and flip.display_buffer_index < maximum_buffers) {
        buffer_labels[@intCast(flip.display_buffer_index)] = gen;
        kernel_runtime.wakeSyncAddress(@intFromPtr(&buffer_labels[@intCast(flip.display_buffer_index)]), std.math.maxInt(usize));
    }
    if (previous_buffer >= 0 and previous_buffer < maximum_buffers) {
        buffer_labels[@intCast(previous_buffer)] = gen;
        kernel_runtime.wakeSyncAddress(@intFromPtr(&buffer_labels[@intCast(previous_buffer)]), std.math.maxInt(usize));
    }
    previous_buffer = flip.display_buffer_index;
    // Arm host audio on the second completed flip. The first is often a clear
    // / swap before the first real draw; waiting one frame keeps SFX from
    // leading the picture during load.
    if (flip_status.count == 2) {
        @import("audio_fs.zig").noteFirstPresent();
    }
    return true;
}

/// Argument of the most recent completed flip, for vblank-edge re-delivery.
pub fn lastFlipArgument() ?i64 {
    lock.lock();
    defer lock.unlock();
    if (!opened or !has_last_flip_argument) return null;
    return last_flip_argument;
}

/// Records that a flip was submitted and is waiting to complete. Titles poll
/// `flip_pending_count` / `submit_process_time_counter` between SubmitFlip and
/// the equeue wake; leaving them zero can skip post-flip init paths.
pub fn noteFlipSubmit(argument: i64, process_time_counter: u64) void {
    lock.lock();
    defer lock.unlock();
    if (!opened) return;
    flip_status.flip_argument = argument;
    flip_status.flip_pending_count += 1;
    flip_status.submit_process_time_counter = process_time_counter;
}

pub fn status(handle: i32) ?FlipStatus {
    lock.lock();
    defer lock.unlock();
    if (handle != primary_handle or !opened) return null;
    var current = flip_status;
    for (&buffers) |*slot| {
        if (slot.pending_eop != null) current.flip_pending_count += 1;
    }
    return current;
}

test "copyRegisteredAddresses lists occupied slots in order" {
    reset();
    defer reset();
    try std.testing.expect(open(0));
    var first: [4]u8 = @splat(0);
    var second: [4]u8 = @splat(0);
    const input = [_]Buffer{
        .{ .data = &first, .metadata = null, .reserved = .{ null, null } },
        .{ .data = &second, .metadata = null, .reserved = .{ null, null } },
    };
    try registerBuffers(0, 1, &input, .{ .width = 1, .height = 1 }, 0);
    var addresses: [maximum_buffers]u64 = undefined;
    const count = copyRegisteredAddresses(&addresses);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&first)), addresses[0]);
    try std.testing.expectEqual(@as(u64, @intFromPtr(&second)), addresses[1]);
}

test "registered buffers resolve through a completed SetFlip" {
    reset();
    defer reset();
    try std.testing.expect(open(0));
    var pixels: [64]u8 = @splat(0);
    const input = [_]Buffer{.{ .data = &pixels, .metadata = null, .reserved = .{ null, null } }};
    try registerBuffers(0, 3, &input, .{ .width = 4, .height = 4, .pitch_in_pixels = 4 }, 0);

    const flip = gpu.state.Flip{
        .video_out_handle = primary_handle,
        .display_buffer_index = 3,
        .mode = 1,
        .argument = 77,
    };
    const registration = resolveFlip(flip).?;
    try std.testing.expectEqual(@as(u64, @intFromPtr(&pixels)), registration.data_address);
    try std.testing.expectEqual(@as(u32, 4), registration.attribute.width);
    try std.testing.expect(completeFlip(flip, .direct));
    try std.testing.expectEqual(@as(u64, 1), status(primary_handle).?.count);
    try std.testing.expectEqual(@as(i64, 77), status(primary_handle).?.flip_argument);
}

test "output profile does not resize guest buffers and resets to 1080p" {
    reset();
    defer reset();
    try std.testing.expectEqual(@as(u32, 1), outputResolutionClass());
    try std.testing.expect(open(0));
    var pixel: [4]u8 = @splat(0);
    const input = [_]Buffer{.{ .data = &pixel, .metadata = null, .reserved = .{ null, null } }};
    try registerBuffers(0, 0, &input, .{ .width = 3840, .height = 2160, .pitch_in_pixels = 4096 }, 0);
    try std.testing.expectEqual(@as(u32, 1), outputResolutionClass());
    configureOutputResolution(2560, 1440);
    try std.testing.expectEqual(@as(u32, 1), outputResolutionClass());
    configureOutputResolution(3840, 2160);
    try std.testing.expectEqual(@as(u32, 2), outputResolutionClass());
    configureOutputResolution(7680, 4320);
    try std.testing.expectEqual(@as(u32, 2), outputResolutionClass());
    const registration = resolveFlip(.{ .video_out_handle = primary_handle, .display_buffer_index = 0, .mode = 1, .argument = 0 }).?;
    try std.testing.expectEqual(@as(u32, 3840), registration.attribute.width);
    try std.testing.expectEqual(@as(u32, 4096), registration.attribute.pitch_in_pixels);
    reset();
    try std.testing.expectEqual(@as(u32, 1), outputResolutionClass());
}

test "attribute groups and buffer slots cannot overlap" {
    reset();
    defer reset();
    try std.testing.expect(open(0));
    var first: [4]u8 = @splat(0);
    var second: [4]u8 = @splat(0);
    const a = [_]Buffer{.{ .data = &first, .metadata = null, .reserved = .{ null, null } }};
    const b = [_]Buffer{.{ .data = &second, .metadata = null, .reserved = .{ null, null } }};
    try registerBuffers(1, 2, &a, .{ .width = 1, .height = 1 }, 0);
    try std.testing.expectError(error.InvalidIndex, registerBuffers(1, 4, &b, .{}, 0));
    try std.testing.expectError(error.SlotOccupied, registerBuffers(2, 2, &b, .{}, 0));
    try unregisterBuffers(1);
    try registerBuffers(2, 2, &b, .{}, 0);
}

test "VideoOut labels advance with flip generation" {
    reset();
    defer reset();
    try std.testing.expect(open(0));
    const address = labelAddress(primary_handle).?;

    var pixels: [8]u8 = @splat(0);
    const input = [_]Buffer{
        .{ .data = &pixels, .metadata = null, .reserved = .{ null, null } },
        .{ .data = &pixels, .metadata = null, .reserved = .{ null, null } },
    };
    try registerBuffers(0, 3, &input, .{ .width = 1, .height = 1 }, 0);
    try std.testing.expect(completeFlip(.{
        .video_out_handle = 1,
        .display_buffer_index = 3,
        .mode = 1,
        .argument = 0,
    }, .direct));
    var label3: [8]u8 = undefined;
    try std.testing.expect(readLabelMemory(address + 3 * @sizeOf(u64), &label3));
    try std.testing.expectEqual(@as(u64, 1), std.mem.readInt(u64, &label3, .little));

    try std.testing.expect(completeFlip(.{
        .video_out_handle = 1,
        .display_buffer_index = 4,
        .mode = 1,
        .argument = 0,
    }, .direct));
    try std.testing.expect(readLabelMemory(address + 3 * @sizeOf(u64), &label3));
    // Previous buffer keeps the latest generation (not zeroed).
    try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, &label3, .little));
    var label4: [8]u8 = undefined;
    try std.testing.expect(readLabelMemory(address + 4 * @sizeOf(u64), &label4));
    try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, &label4, .little));
}
