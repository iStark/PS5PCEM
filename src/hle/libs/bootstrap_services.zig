// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Early title-bootstrap services which do not yet have a host presentation or
//! GPU backend. These implementations are intentionally headless, but preserve
//! handles and output structures so a title can pass initialization safely.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("../abi.zig");
const trace = @import("../trace.zig");
const errno = @import("../errno.zig");
const services = @import("services.zig");
const symbols = @import("../symbols.zig");
const kernel_runtime = @import("kernel_runtime.zig");
const kernel_threading = @import("kernel_threading.zig");
const kernel_memory = @import("kernel_memory.zig");
const kernel_event_queue = @import("kernel_event_queue.zig");
const kernel_ioctl = @import("kernel_ioctl.zig");
const agc_submit = @import("agc_submit.zig");
const agc = @import("agc.zig");
const savedata = @import("../savedata.zig");
const agc_register_defaults = @import("agc_register_defaults.zig");
const agc_shader_registry = @import("agc_shader_registry.zig");
const av_player = @import("av_player.zig");
const gpu = @import("gpu");
const apr = @import("../apr.zig");
const filesystem = @import("../filesystem.zig");
const video_out = @import("../video_out.zig");
const host_sleep = @import("../host_sleep.zig");
const guest_memory = @import("memory");

const invalid_argument = errno.KernelError.einval.raw();
const ampr_command_buffer_header_size: u64 = 0x28;
const ampr_command_buffer_maximum_size: u64 = 64 * 1024 * 1024;
const ampr_read_file_record_size: u32 = 0x30;

fn success() callconv(abi.guest) i32 {
    return errno.ok;
}

fn aprError(err: apr.Error) i32 {
    return switch (err) {
        error.FileNotFound, error.UnknownFile => errno.KernelError.enoent.raw(),
        error.FileTableFull, error.CommandBufferTableFull, error.SubmissionTableFull, error.OutOfMemory => errno.KernelError.enomem.raw(),
        error.IoFailed => errno.KernelError.eio.raw(),
        error.InvalidPath, error.InvalidCommandBuffer, error.TooManyCommands, error.InvalidRead, error.UnknownSubmission, error.MappingFailed => errno.KernelError.einval.raw(),
        error.OutOfDirectMemory => errno.KernelError.eagain.raw(),
    };
}

fn amprCommandBufferConstructor(address: u64) callconv(abi.guest) i32 {
    if (address == 0) return errno.ok;
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    apr.constructCommandBuffer(address) catch |err| return aprError(err);
    const header: *[ampr_command_buffer_header_size]u8 = @ptrFromInt(address);
    @memset(header, 0);
    writeGuestU64(address + 0x00, address);
    return errno.ok;
}

fn amprAprCommandBufferConstructor(address: u64, reserved_state_0: u64, reserved_state_1: u64) callconv(abi.guest) i32 {
    if (address == 0) return errno.ok;
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    apr.constructCommandBuffer(address) catch |err| return aprError(err);
    writeGuestU64(address + 0x00, address);
    writeGuestU64(address + 0x18, reserved_state_0);
    writeGuestU64(address + 0x20, reserved_state_1);
    return errno.ok;
}

fn amprCommandBufferSetBuffer(address: u64, storage_address: u64, storage_size: usize) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    if (storage_address == 0 or (storage_address & 3) != 0 or storage_size == 0 or
        storage_size > ampr_command_buffer_maximum_size or (storage_size & 3) != 0)
    {
        return errno.KernelError.einval.raw();
    }
    if (readGuestU64(address + 0x08) != 0) return errno.KernelError.ebusy.raw();
    if (!kernel_memory.isGuestRangeAccessible(storage_address, storage_size)) {
        return errno.KernelError.efault.raw();
    }
    apr.setCommandBufferStorage(address, storage_address, storage_size) catch |err| return aprError(err);
    writeGuestU64(address + 0x00, address);
    writeGuestU64(address + 0x08, storage_address);
    writeGuestU64(address + 0x10, storage_size);
    return errno.ok;
}

fn amprCommandBufferReset(address: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    if (readGuestU64(address + 0x08) == 0 or readGuestU64(address + 0x10) == 0) {
        return errno.KernelError.eperm.raw();
    }
    apr.resetCommandBuffer(address) catch |err| return aprError(err);
    writeGuestU64(address + 0x00, address);
    return errno.ok;
}

fn amprCommandBufferClearBuffer(address: u64) callconv(abi.guest) u64 {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) return 0;
    const storage_address = readGuestU64(address + 0x08);
    apr.clearCommandBuffer(address) catch {};
    writeGuestU64(address + 0x00, address);
    writeGuestU64(address + 0x08, 0);
    writeGuestU64(address + 0x10, 0);
    return storage_address;
}

fn amprCommandBufferDestructor(address: u64) callconv(abi.guest) void {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) return;
    apr.destroyCommandBuffer(address) catch {};
    writeGuestU64(address + 0x00, address);
    writeGuestU64(address + 0x08, 0);
    writeGuestU64(address + 0x10, 0);
}

fn amprAprCommandBufferDestructor(address: u64) callconv(abi.guest) void {
    if (!kernel_memory.isGuestRangeAccessible(address + 0x18, 16)) return;
    writeGuestU64(address + 0x18, 0);
    writeGuestU64(address + 0x20, 0);
}

fn amprCommandBufferGetType(address: u64) callconv(abi.guest) u64 {
    const map = apr.mapActive(address) catch return 0;
    const cursor = apr.gatherScatterCursor(address) catch return 0;
    var bits: u64 = 0;
    if (cursor != null) bits |= ampr_type_gather_scatter_valid;
    if (map) bits |= ampr_type_map_active;
    return bits;
}

fn amprCommandBufferGetSize(address: u64) callconv(abi.guest) u64 {
    if (!kernel_memory.isGuestRangeAccessible(address + 0x10, 8)) return 0;
    return readGuestU64(address + 0x10);
}

fn amprCommandBufferGetBufferBaseAddress(address: u64) callconv(abi.guest) u64 {
    if (!kernel_memory.isGuestRangeAccessible(address + 0x08, 8)) return 0;
    return readGuestU64(address + 0x08);
}

fn amprCommandBufferGetNumCommands(address: u64) callconv(abi.guest) u64 {
    const info = apr.commandBufferInfo(address) catch return 0;
    return info.command_count;
}

fn amprCommandBufferGetCurrentOffset(address: u64) callconv(abi.guest) u64 {
    const info = apr.commandBufferInfo(address) catch return 0;
    return info.write_offset;
}

fn amprAprCommandBufferReadFile(
    address: u64,
    _: u64,
    _: u64,
    file_identifier: u32,
    destination: u64,
    size: u64,
    file_offset: u64,
) callconv(abi.guest) i32 {
    if (size == 0 or size > apr.maximum_read_bytes or file_offset >= apr.maximum_file_offset) {
        return errno.KernelError.einval.raw();
    }
    if (!kernel_memory.isGuestRangeAccessible(destination, size)) return errno.KernelError.efault.raw();
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    const info = apr.commandBufferInfo(address) catch |err| return aprError(err);
    if (info.storage_address == 0 or info.write_offset > info.storage_size or
        ampr_read_file_record_size > info.storage_size - info.write_offset)
    {
        return errno.KernelError.efault.raw();
    }
    const record_address = std.math.add(u64, info.storage_address, info.write_offset) catch {
        return errno.KernelError.efault.raw();
    };
    if (!kernel_memory.isGuestRangeAccessible(record_address, ampr_read_file_record_size)) {
        return errno.KernelError.efault.raw();
    }
    apr.appendRead(address, .{
        .file_identifier = file_identifier,
        .destination = destination,
        .size = @intCast(size),
        .file_offset = file_offset,
        .bytes_read_address = record_address + 0x20,
    }) catch |err| return aprError(err);
    const record: [*]u8 = @ptrFromInt(record_address);
    @memset(record[0..ampr_read_file_record_size], 0);
    writeGuestU32(record_address + 0x00, 1);
    writeGuestU32(record_address + 0x04, file_identifier);
    writeGuestU64(record_address + 0x08, destination);
    writeGuestU64(record_address + 0x10, size);
    writeGuestU64(record_address + 0x18, file_offset);
    writeGuestU64(record_address + 0x20, size);
    return errno.ok;
}

fn amprMeasureCommandSizeReadFile(
    _: u64,
    destination: u64,
    size: u64,
    file_offset: u64,
) callconv(abi.guest) u64 {
    if ((destination == 0 and size != 0) or
        size > apr.maximum_read_bytes or
        file_offset >= apr.maximum_file_offset)
    {
        return @bitCast(@as(i64, errno.KernelError.einval.raw()));
    }
    return ampr_read_file_record_size;
}

fn amprMeasureCommandSizeWriteKernelEventQueue(
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) u64 {
    return 0x30;
}

const ampr_opcode_gather: u32 = 0x18;
const ampr_opcode_scatter: u32 = 0x19;
const ampr_opcode_gather_scatter: u32 = 0x1a;
const ampr_scatter_record_size: u32 = 0x0c;
const ampr_reset_gather_scatter_size: u32 = 0x04;

fn amprGatherRecordSize(file_offset: u64) u32 {
    return if (file_offset > 0x3ffff) 0x0c else 0x08;
}

fn amprGatherScatterRecordSize(file_offset: u64) u32 {
    return if (file_offset >> 32 != 0) 0x14 else 0x10;
}

fn amprInvalidMeasure() u64 {
    return @bitCast(@as(i64, errno.KernelError.einval.raw()));
}

fn amprReserveRecord(address: u64, record_size: u32) apr.Error!u64 {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return error.InvalidCommandBuffer;
    }
    const info = try apr.commandBufferInfo(address);
    if (info.storage_address == 0 or info.write_offset > info.storage_size or
        record_size > info.storage_size - info.write_offset)
    {
        return error.InvalidCommandBuffer;
    }
    const record_address = std.math.add(u64, info.storage_address, info.write_offset) catch
        return error.InvalidCommandBuffer;
    if (!kernel_memory.isGuestRangeAccessible(record_address, record_size)) {
        return error.InvalidCommandBuffer;
    }
    return record_address;
}

fn amprWriteOpcodeRecord(record_address: u64, record_size: u32, opcode: u32) void {
    const record: [*]u8 = @ptrFromInt(record_address);
    @memset(record[0..record_size], 0);
    writeGuestU32(record_address + 0x00, opcode);
}

fn amprAprCommandBufferReadFileGather(
    address: u64,
    _: u64,
    _: u64,
    size: u64,
    file_offset: u64,
) callconv(abi.guest) i32 {
    if (size == 0 or size > apr.maximum_read_bytes or file_offset >= apr.maximum_file_offset) {
        return errno.KernelError.einval.raw();
    }
    const cursor = (apr.gatherScatterCursor(address) catch |err| return aprError(err)) orelse
        return errno.KernelError.einval.raw();
    if (!kernel_memory.isGuestRangeAccessible(cursor.destination, size)) {
        return errno.KernelError.efault.raw();
    }
    const record_size = amprGatherRecordSize(file_offset);
    const record_address = amprReserveRecord(address, record_size) catch |err| return aprError(err);
    apr.appendReadRecord(address, .{
        .file_identifier = cursor.file_identifier,
        .destination = cursor.destination,
        .size = @intCast(size),
        .file_offset = file_offset,
    }, record_size) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, record_size, ampr_opcode_gather);
    return errno.ok;
}

fn amprAprCommandBufferReadFileScatter(
    address: u64,
    _: u64,
    _: u64,
    destination: u64,
    size: u64,
) callconv(abi.guest) i32 {
    if (size == 0 or size > apr.maximum_read_bytes or destination == 0) {
        return errno.KernelError.einval.raw();
    }
    if (!kernel_memory.isGuestRangeAccessible(destination, size)) {
        return errno.KernelError.efault.raw();
    }
    const cursor = (apr.gatherScatterCursor(address) catch |err| return aprError(err)) orelse
        return errno.KernelError.einval.raw();
    if (cursor.file_offset >= apr.maximum_file_offset) return errno.KernelError.einval.raw();
    const record_address = amprReserveRecord(address, ampr_scatter_record_size) catch |err|
        return aprError(err);
    apr.appendReadRecord(address, .{
        .file_identifier = cursor.file_identifier,
        .destination = destination,
        .size = @intCast(size),
        .file_offset = cursor.file_offset,
    }, ampr_scatter_record_size) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, ampr_scatter_record_size, ampr_opcode_scatter);
    return errno.ok;
}

fn amprAprCommandBufferReadFileGatherScatter(
    address: u64,
    _: u64,
    _: u64,
    destination: u64,
    size: u64,
    file_offset: u64,
) callconv(abi.guest) i32 {
    if (size == 0 or size > apr.maximum_read_bytes or destination == 0 or
        file_offset >= apr.maximum_file_offset)
    {
        return errno.KernelError.einval.raw();
    }
    if (!kernel_memory.isGuestRangeAccessible(destination, size)) {
        return errno.KernelError.efault.raw();
    }
    const cursor = (apr.gatherScatterCursor(address) catch |err| return aprError(err)) orelse
        return errno.KernelError.einval.raw();
    const record_size = amprGatherScatterRecordSize(file_offset);
    const record_address = amprReserveRecord(address, record_size) catch |err| return aprError(err);
    apr.appendReadRecord(address, .{
        .file_identifier = cursor.file_identifier,
        .destination = destination,
        .size = @intCast(size),
        .file_offset = file_offset,
    }, record_size) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, record_size, ampr_opcode_gather_scatter);
    return errno.ok;
}

fn amprAprCommandBufferResetGatherScatterState(
    address: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) i32 {
    const record_address = amprReserveRecord(address, ampr_reset_gather_scatter_size) catch |err|
        return aprError(err);
    apr.appendRecordBytes(address, ampr_reset_gather_scatter_size) catch |err| return aprError(err);
    apr.clearGatherScatterCursor(address) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, ampr_reset_gather_scatter_size, 0);
    return errno.ok;
}

fn amprMeasureCommandSizeReadFileGather(size: u64, file_offset: u64) callconv(abi.guest) u64 {
    if (size == 0 or size > apr.maximum_read_bytes or file_offset >= apr.maximum_file_offset) {
        return amprInvalidMeasure();
    }
    return amprGatherRecordSize(file_offset);
}

fn amprMeasureCommandSizeReadFileScatter(destination: u64, size: u64) callconv(abi.guest) u64 {
    if (destination == 0 or size == 0 or size > apr.maximum_read_bytes) {
        return amprInvalidMeasure();
    }
    return ampr_scatter_record_size;
}

fn amprMeasureCommandSizeReadFileGatherScatter(
    destination: u64,
    size: u64,
    file_offset: u64,
) callconv(abi.guest) u64 {
    if (destination == 0 or size == 0 or size > apr.maximum_read_bytes or
        file_offset >= apr.maximum_file_offset)
    {
        return amprInvalidMeasure();
    }
    return amprGatherScatterRecordSize(file_offset);
}

fn amprMeasureCommandSizeResetGatherScatterState(
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) u64 {
    return ampr_reset_gather_scatter_size;
}

const ampr_opcode_write_address: u32 = 3;
const ampr_fixed_record_size: u32 = 0x20;
const ampr_map_begin_record_size: u32 = 0x0c;
const ampr_map_direct_begin_record_size: u32 = 0x10;
const ampr_map_end_record_size: u32 = 0x04;
const ampr_map_page_size: u64 = 0x4000;
const ampr_maximum_nop_words: u32 = 16;
const ampr_type_gather_scatter_valid: u64 = 0x0001_0000;
const ampr_type_map_active: u64 = 0x0002_0000;

fn amprAlignUp4(value: u64) u64 {
    return (value + 3) & ~@as(u64, 3);
}

fn amprGuestCStringBytes(text: ?[*:0]const u8) usize {
    const pointer = text orelse return 0;
    const address = @intFromPtr(pointer);
    var index: usize = 0;
    while (index < 256) : (index += 1) {
        if (!kernel_memory.isGuestRangeAccessible(address + index, 1)) break;
        if (pointer[index] == 0) return index + 1;
    }
    return index;
}

fn amprMarkerRecordSize(text: ?[*:0]const u8, with_color: bool) u32 {
    const header: u64 = if (with_color) 8 else 4;
    return @intCast(amprAlignUp4(header + amprGuestCStringBytes(text)));
}

fn amprAppendNop(address: u64, record_size: u64) i32 {
    if (record_size == 0 or record_size > std.math.maxInt(u32)) return errno.KernelError.einval.raw();
    const size: u32 = @intCast(record_size);
    const record_address = amprReserveRecord(address, size) catch |err| return aprError(err);
    apr.appendRecordBytes(address, size) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, size, 0);
    return errno.ok;
}

fn amprAppendWriteAddress(address: u64, destination: u64, value: u64) i32 {
    if (destination == 0) return errno.KernelError.einval.raw();
    if (!kernel_memory.isGuestRangeAccessible(destination, 8)) return errno.KernelError.efault.raw();
    const record_address = amprReserveRecord(address, ampr_fixed_record_size) catch |err|
        return aprError(err);
    apr.appendWrite(address, .{ .destination = destination, .value = value }, ampr_fixed_record_size) catch |err|
        return aprError(err);
    const record: [*]u8 = @ptrFromInt(record_address);
    @memset(record[0..ampr_fixed_record_size], 0);
    writeGuestU32(record_address + 0x00, ampr_opcode_write_address);
    writeGuestU64(record_address + 0x08, destination);
    writeGuestU64(record_address + 0x10, value);
    return errno.ok;
}

fn amprMapArgsValid(va: u64, size: u64) bool {
    return va != 0 and size != 0 and
        va & (ampr_map_page_size - 1) == 0 and
        size & (ampr_map_page_size - 1) == 0 and
        va +% size >= va;
}

fn amprCommandBufferNop(address: u64, word_count: u32) callconv(abi.guest) i32 {
    if (word_count == 0 or word_count > ampr_maximum_nop_words) return errno.KernelError.einval.raw();
    return amprAppendNop(address, @as(u64, word_count) * 4);
}

fn amprCommandBufferNopWithData(address: u64, word_count: u32, _: ?*const u32) callconv(abi.guest) i32 {
    if (word_count > ampr_maximum_nop_words - 1) return errno.KernelError.einval.raw();
    return amprAppendNop(address, (@as(u64, word_count) + 1) * 4);
}

fn amprCommandBufferConstructNop(
    address: u64,
    _: u32,
    _: ?*const anyopaque,
    bytes: u32,
    _: ?*const u32,
) callconv(abi.guest) i32 {
    return amprAppendNop(address, @as(u64, 4) + bytes);
}

fn amprCommandBufferConstructMarker(
    address: u64,
    _: u32,
    text: ?[*:0]const u8,
    color: ?*const u32,
) callconv(abi.guest) i32 {
    return amprAppendNop(address, amprMarkerRecordSize(text, color != null));
}

fn amprCommandBufferSetMarker(address: u64, text: ?[*:0]const u8) callconv(abi.guest) i32 {
    return amprAppendNop(address, amprMarkerRecordSize(text, false));
}

fn amprCommandBufferSetMarkerWithColor(address: u64, text: ?[*:0]const u8, _: u32) callconv(abi.guest) i32 {
    return amprAppendNop(address, amprMarkerRecordSize(text, true));
}

fn amprCommandBufferPushMarker(address: u64, text: ?[*:0]const u8) callconv(abi.guest) i32 {
    return amprAppendNop(address, amprMarkerRecordSize(text, false));
}

fn amprCommandBufferPushMarkerWithColor(address: u64, text: ?[*:0]const u8, _: u32) callconv(abi.guest) i32 {
    return amprAppendNop(address, amprMarkerRecordSize(text, true));
}

fn amprCommandBufferPopMarker(address: u64) callconv(abi.guest) i32 {
    return amprAppendNop(address, 4);
}

fn amprCommandBufferWaitOnAddress(
    address: u64,
    _: ?*volatile u64,
    _: u64,
    _: u8,
    _: u8,
) callconv(abi.guest) i32 {
    return amprAppendNop(address, ampr_fixed_record_size);
}

fn amprAppendCounter(address: u64, command: apr.CounterCommand) i32 {
    const record_address = amprReserveRecord(address, ampr_fixed_record_size) catch |err| return aprError(err);
    apr.appendCounter(address, command, ampr_fixed_record_size) catch |err| return aprError(err);
    // Emulator-private records, paired with APR's ordered operation list.
    amprWriteOpcodeRecord(record_address, ampr_fixed_record_size, 4 + @as(u32, @intFromEnum(command)));
    switch (command) {
        .write => |c| {
            writeGuestU32(record_address + 4, @as(u32, c.counter) | (@as(u32, @intFromEnum(c.access)) << 8) | (@as(u32, @intFromEnum(c.operation)) << 16));
            writeGuestU64(record_address + 8, c.value);
        },
        .wait => |c| {
            writeGuestU32(record_address + 4, @as(u32, c.counter) | (@as(u32, @intFromEnum(c.access)) << 8) | (@as(u32, @intFromEnum(c.compare)) << 16));
            writeGuestU64(record_address + 8, c.reference);
            writeGuestU64(record_address + 16, c.mask);
        },
        .read => |c| {
            writeGuestU32(record_address + 4, @as(u32, c.counter) | (@as(u32, @intFromEnum(c.source)) << 8));
            writeGuestU64(record_address + 8, c.destination);
        },
    }
    return errno.ok;
}

fn amprCommandBufferWaitOnCounter(
    address: u64,
    counter: u8,
    access: u8,
    reference: u64,
    compare: u8,
    mask_operation: u8,
    mask: u64,
    flush: u8,
) callconv(abi.guest) i32 {
    if (access > 7 or compare > 6 or mask_operation > 1 or flush > 1) return invalid_argument;
    const field: apr.counters.Access = @enumFromInt(access);
    if (!apr.counters.valid(counter, field)) return invalid_argument;
    return amprAppendCounter(address, .{ .wait = .{
        .counter = counter,
        .access = field,
        .reference = reference,
        .compare = @enumFromInt(compare),
        .mask = if (mask_operation == 1) mask else std.math.maxInt(u64),
    } });
}

fn amprCommandBufferWaitOnCounterUnversioned(address: u64, counter: u8, reference: u32, compare: u8, flush: u8) callconv(abi.guest) i32 {
    if (compare > 3) return invalid_argument;
    return amprCommandBufferWaitOnCounter(address, counter, 1, reference, compare, 0, 0, flush);
}

fn amprCommandBufferWriteAddress(
    address: u64,
    destination: ?*volatile u64,
    value: u64,
    _: u32,
) callconv(abi.guest) i32 {
    const target = destination orelse return errno.KernelError.einval.raw();
    return amprAppendWriteAddress(address, @intFromPtr(target), value);
}

fn amprRecordCounterRead(address: u64, destination: ?*volatile u64, counter: u8, source: @FieldType(apr.CounterRead, "source"), at_start: u32) i32 {
    const target = destination orelse return invalid_argument;
    if (@intFromPtr(target) & 7 != 0 or at_start > 1) return invalid_argument;
    if (source != .time and !apr.counters.valid(counter, if (source == .pair) .pair else .word)) return invalid_argument;
    if (!apr.writeDestinationValid(@intFromPtr(target))) return errno.KernelError.efault.raw();
    if (at_start == 0 and (apr.mapActive(address) catch |err| return aprError(err))) return errno.KernelError.eperm.raw();
    return amprAppendCounter(address, .{ .read = .{ .destination = @intFromPtr(target), .counter = counter, .source = source } });
}

fn amprCommandBufferWriteAddressFromTimeCounter(address: u64, destination: ?*volatile u64, at_start: u32) callconv(abi.guest) i32 {
    return amprRecordCounterRead(address, destination, 0, .time, at_start);
}

fn amprCommandBufferWriteAddressFromCounter(address: u64, destination: ?*volatile u64, counter: u8, at_start: u32) callconv(abi.guest) i32 {
    return amprRecordCounterRead(address, destination, counter, .word, at_start);
}

fn amprCommandBufferWriteAddressFromCounterPair(address: u64, destination: ?*volatile u64, counter: u8, at_start: u32) callconv(abi.guest) i32 {
    return amprRecordCounterRead(address, destination, counter, .pair, at_start);
}

fn amprCommandBufferWriteCounter(address: u64, counter: u8, access: u8, value: u64, operation: u8, at_start: u32) callconv(abi.guest) i32 {
    if (access > 7 or operation > 4 or at_start > 1) return invalid_argument;
    const field: apr.counters.Access = @enumFromInt(access);
    if (!apr.counters.valid(counter, field)) return invalid_argument;
    if (at_start == 0 and (apr.mapActive(address) catch |err| return aprError(err))) return errno.KernelError.eperm.raw();
    return amprAppendCounter(address, .{ .write = .{ .counter = counter, .access = field, .value = value, .operation = @enumFromInt(operation) } });
}

// The completion-only ABI omits the legacy flags argument. Keep explicit
// adapters so an unused guest register cannot become an event payload.
fn amprCommandBufferWriteAddressOnCompletion(address: u64, destination: ?*volatile u64, value: u64) callconv(abi.guest) i32 {
    return amprCommandBufferWriteAddress(address, destination, value, 0);
}

fn amprCommandBufferWriteCounterOnCompletion(address: u64, counter: u8, value: u32) callconv(abi.guest) i32 {
    return amprCommandBufferWriteCounter(address, counter, 1, value, 0, 0);
}

fn amprCommandBufferWriteAddressFromTimeCounterOnCompletion(address: u64, destination: ?*volatile u64) callconv(abi.guest) i32 {
    return amprCommandBufferWriteAddressFromTimeCounter(address, destination, 0);
}

fn amprCommandBufferWriteAddressFromCounterOnCompletion(address: u64, destination: ?*volatile u64, counter: u8) callconv(abi.guest) i32 {
    return amprCommandBufferWriteAddressFromCounter(address, destination, counter, 0);
}

fn amprCommandBufferWriteAddressFromCounterPairOnCompletion(address: u64, destination: ?*volatile u64, counter: u8) callconv(abi.guest) i32 {
    return amprCommandBufferWriteAddressFromCounterPair(address, destination, counter, 0);
}

fn amprCommandBufferWriteKernelEventQueueOnCompletion(address: u64, queue_handle: i64, ident: u64, data: u64) callconv(abi.guest) i32 {
    return amprCommandBufferWriteKernelEventQueue(address, queue_handle, ident, data, data);
}

fn amprAprCommandBufferMapBegin(
    address: u64,
    va: u64,
    size: u64,
    _: i32,
    _: i32,
) callconv(abi.guest) i32 {
    if (!amprMapArgsValid(va, size)) return errno.KernelError.einval.raw();
    const status = amprAppendNop(address, ampr_map_begin_record_size);
    if (status != errno.ok) return status;
    apr.setMapActive(address, true) catch |err| return aprError(err);
    return errno.ok;
}

fn amprAprCommandBufferMapDirectBegin(
    address: u64,
    va: u64,
    dmem_offset: u64,
    size: u64,
    _: i32,
    _: i32,
) callconv(abi.guest) i32 {
    if (!amprMapArgsValid(va, size) or dmem_offset & (ampr_map_page_size - 1) != 0) {
        return errno.KernelError.einval.raw();
    }
    const status = amprAppendNop(address, ampr_map_direct_begin_record_size);
    if (status != errno.ok) return status;
    apr.setMapActive(address, true) catch |err| return aprError(err);
    return errno.ok;
}

fn amprAprCommandBufferMapEnd(address: u64) callconv(abi.guest) i32 {
    const active = apr.mapActive(address) catch |err| return aprError(err);
    if (!active) return errno.KernelError.eperm.raw();
    const status = amprAppendNop(address, ampr_map_end_record_size);
    if (status != errno.ok) return status;
    apr.setMapActive(address, false) catch |err| return aprError(err);
    return errno.ok;
}

const amm_map_record_size: u32 = 0x20;
const amm_map_direct_record_size: u32 = 0x30;
const amm_unmap_record_size: u32 = 0x20;
const amm_usage_direct: i32 = 0;
const amm_usage_auto: i32 = 1;
const amm_va_start: u64 = 0x10_0000_0000;
const amm_va_size: u64 = 0x10_0000_0000;
const amm_prot_cpu_read: i32 = 0x01;
const amm_prot_cpu_write: i32 = 0x02;
const amm_prot_cpu_exec: i32 = 0x04;
const amm_prot_gpu_read: i32 = 0x10;
const amm_prot_gpu_write: i32 = 0x20;
const amm_prot_ampr_read: i32 = 0x40;
const amm_prot_ampr_write: i32 = 0x80;
const amm_prot_acp_read: i32 = 0x100;
const amm_prot_acp_write: i32 = 0x200;

const AmmUsageStats = extern struct {
    size_in_bytes: u64 = 0,
    num_page_table_pool_entries: u16 = 0,
    snapshot_allocated_entries: u16 = 0,
    high_watermark_allocated_entries: u16 = 0,
    reserved1: u16 = 0,
    ring_idle_flags: u32 = 0,
};

comptime {
    if (@sizeOf(AmmUsageStats) != 0x18) @compileError("AMM usage stats must be 24 bytes");
}

fn normalizeAmmProtection(prot: i32) i32 {
    const cpu_gpu = amm_prot_cpu_read | amm_prot_cpu_write | amm_prot_cpu_exec |
        amm_prot_gpu_read | amm_prot_gpu_write;
    var bits = prot & cpu_gpu;
    if (prot & amm_prot_ampr_read != 0) bits |= amm_prot_cpu_read;
    if (prot & amm_prot_ampr_write != 0) bits |= amm_prot_cpu_read | amm_prot_cpu_write;
    if (prot & amm_prot_acp_read != 0) bits |= amm_prot_cpu_read;
    if (prot & amm_prot_acp_write != 0) bits |= amm_prot_cpu_read | amm_prot_cpu_write;
    return bits;
}

fn amprAppendAmmMap(address: u64, command: apr.AmmMapCommand, record_size: u32) i32 {
    const record_address = amprReserveRecord(address, record_size) catch |err| return aprError(err);
    apr.appendAmmMap(address, command, record_size) catch |err| return aprError(err);
    amprWriteOpcodeRecord(record_address, record_size, 0);
    return errno.ok;
}

fn amprAmmCommandBufferConstructor(address: u64) callconv(abi.guest) i32 {
    return amprCommandBufferConstructor(address);
}

fn amprAmmCommandBufferDestructor(address: u64) callconv(abi.guest) void {
    amprCommandBufferDestructor(address);
}

fn amprAmmCommandBufferMap(
    address: u64,
    va: u64,
    size: u64,
    memory_type: i32,
    prot: i32,
) callconv(abi.guest) i32 {
    if (!amprMapArgsValid(va, size)) return errno.KernelError.einval.raw();
    return amprAppendAmmMap(address, .{
        .kind = .map_auto,
        .va = va,
        .size = size,
        .memory_type = memory_type,
        .protection = normalizeAmmProtection(prot),
    }, amm_map_record_size);
}

fn amprAmmCommandBufferMapWithGpuMaskId(
    address: u64,
    va: u64,
    size: u64,
    memory_type: i32,
    prot: i32,
    _: u8,
) callconv(abi.guest) i32 {
    return amprAmmCommandBufferMap(address, va, size, memory_type, prot);
}

fn amprAmmCommandBufferMapDirect(
    address: u64,
    va: u64,
    dmem_offset: u64,
    size: u64,
    memory_type: i32,
    prot: i32,
) callconv(abi.guest) i32 {
    if (!amprMapArgsValid(va, size) or dmem_offset & (ampr_map_page_size - 1) != 0) {
        return errno.KernelError.einval.raw();
    }
    return amprAppendAmmMap(address, .{
        .kind = .map_direct,
        .va = va,
        .dmem_offset = dmem_offset,
        .size = size,
        .memory_type = memory_type,
        .protection = normalizeAmmProtection(prot),
    }, amm_map_direct_record_size);
}

fn amprAmmCommandBufferMapDirectWithGpuMaskId(
    address: u64,
    va: u64,
    dmem_offset: u64,
    size: u64,
    memory_type: i32,
    prot: i32,
    _: u8,
) callconv(abi.guest) i32 {
    return amprAmmCommandBufferMapDirect(address, va, dmem_offset, size, memory_type, prot);
}

fn amprAmmCommandBufferUnmap(address: u64, va: u64, size: u64) callconv(abi.guest) i32 {
    if (!amprMapArgsValid(va, size)) return errno.KernelError.einval.raw();
    return amprAppendAmmMap(address, .{
        .kind = .unmap,
        .va = va,
        .size = size,
    }, amm_unmap_record_size);
}

fn amprAmmGiveDirectMemory(
    search_start: i64,
    search_end: i64,
    size: u64,
    alignment: u64,
    usage: i32,
    dmem_offset: ?*i64,
) callconv(abi.guest) i32 {
    const output = dmem_offset orelse return errno.KernelError.einval.raw();
    if (size == 0 or (usage != amm_usage_direct and usage != amm_usage_auto)) {
        return errno.KernelError.einval.raw();
    }
    if (search_start < 0 or search_end < 0) return errno.KernelError.einval.raw();
    var allocated: u64 = 0;
    const status = kernel_memory.hostAllocateDirectMemory(
        @intCast(search_start),
        @intCast(search_end),
        size,
        alignment,
        0,
        &allocated,
    );
    if (status != errno.ok) return status;
    output.* = @intCast(allocated);
    if (usage == amm_usage_auto) {
        apr.giveAutoPool(allocated, size) catch |err| return aprError(err);
    }
    return errno.ok;
}

fn amprAmmGetVirtualAddressRanges(
    va_start: ?*u64,
    va_end: ?*u64,
    multimap_va_start: ?*u64,
    multimap_va_end: ?*u64,
) callconv(abi.guest) void {
    if (va_start) |out| out.* = amm_va_start;
    if (va_end) |out| out.* = amm_va_start + amm_va_size;
    if (multimap_va_start) |out| out.* = amm_va_start + amm_va_size / 2;
    if (multimap_va_end) |out| out.* = amm_va_start + amm_va_size;
}

fn amprAmmGetUsageStatsData(stats: ?*AmmUsageStats) callconv(abi.guest) i32 {
    const output = stats orelse return errno.KernelError.einval.raw();
    if (output.size_in_bytes > @sizeOf(AmmUsageStats)) return errno.KernelError.einval.raw();
    const address = @intFromPtr(output);
    if (!kernel_memory.isGuestRangeAccessible(address, output.size_in_bytes)) {
        return errno.KernelError.efault.raw();
    }
    var filled = AmmUsageStats{
        .size_in_bytes = output.size_in_bytes,
        .num_page_table_pool_entries = 512,
        .ring_idle_flags = 0x7,
    };
    const bytes = output.size_in_bytes;
    if (bytes == 0) return errno.ok;
    const source: [*]const u8 = @ptrCast(&filled);
    const dest: [*]u8 = @ptrFromInt(address);
    @memcpy(dest[0..bytes], source[0..bytes]);
    return errno.ok;
}

fn amprAmmSetPageTablePoolOccupancyNotificationThreshold(_: u32) callconv(abi.guest) i32 {
    return errno.ok;
}

fn amprAmmSubmitCommandBuffer(address: u64, _: u32, _: u32) callconv(abi.guest) i32 {
    if (address == 0) return errno.KernelError.einval.raw();
    _ = apr.submitCommandBuffer(address) catch |err| return aprError(err);
    return errno.ok;
}

fn amprAmmSubmitCommandBufferAndGetId(
    address: u64,
    _: u32,
    _: u32,
    out_identifier: ?*u32,
) callconv(abi.guest) i32 {
    const output = out_identifier orelse return errno.KernelError.einval.raw();
    if (address == 0) return errno.KernelError.einval.raw();
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    output.* = apr.submitCommandBuffer(address) catch |err| return aprError(err);
    return errno.ok;
}

fn amprAmmSubmitCommandBufferAndGetResult(
    address: u64,
    _: u32,
    _: u32,
    result: ?*u64,
    out_identifier: ?*u32,
) callconv(abi.guest) i32 {
    if (address == 0) return errno.KernelError.einval.raw();
    const identifier = apr.submitCommandBuffer(address) catch |err| return aprError(err);
    if (result) |output| {
        if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), 8)) {
            return errno.KernelError.efault.raw();
        }
        output.* = 0;
    }
    if (out_identifier) |output| {
        if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(u32))) {
            return errno.KernelError.efault.raw();
        }
        output.* = identifier;
    }
    return errno.ok;
}

fn amprAmmWaitCommandBufferCompletion(identifier: u32) callconv(abi.guest) i32 {
    apr.waitCommandBuffer(identifier) catch |err| return switch (err) {
        error.UnknownSubmission => errno.KernelError.esrch.raw(),
        else => aprError(err),
    };
    return errno.ok;
}

fn amprMeasureAmmCommandSizeMap(_: u64, _: u64, _: i32, _: i32) callconv(abi.guest) i64 {
    return amm_map_record_size;
}

fn amprMeasureAmmCommandSizeMapWithGpuMaskId(_: u64, _: u64, _: i32, _: i32, _: u8) callconv(abi.guest) i64 {
    return amm_map_record_size;
}

fn amprMeasureAmmCommandSizeMapDirect(_: u64, _: u64, _: u64, _: i32, _: i32) callconv(abi.guest) i64 {
    return amm_map_direct_record_size;
}

fn amprMeasureAmmCommandSizeMapDirectWithGpuMaskId(
    _: u64,
    _: u64,
    _: u64,
    _: i32,
    _: i32,
    _: u8,
) callconv(abi.guest) i64 {
    return amm_map_direct_record_size;
}

fn amprMeasureAmmCommandSizeUnmap(_: u64, _: u64) callconv(abi.guest) i64 {
    return amm_unmap_record_size;
}

fn amprMeasureCommandSizeFixed32(
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) u64 {
    return ampr_fixed_record_size;
}

fn amprMeasureCommandSizeNop(word_count: u32) callconv(abi.guest) u64 {
    if (word_count == 0) return 4;
    return amprAlignUp4(@as(u64, word_count) * 4);
}

fn amprMeasureCounterInvalid() u64 {
    return @as(u32, @bitCast(invalid_argument));
}

fn amprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion(destination: ?*volatile u64) callconv(abi.guest) u64 {
    const target = destination orelse return amprMeasureCounterInvalid();
    if (@intFromPtr(target) & 7 != 0) return amprMeasureCounterInvalid();
    return ampr_fixed_record_size;
}

fn amprMeasureCommandSizeWriteAddressFromCounterOnCompletion(destination: ?*volatile u64, counter: u8) callconv(abi.guest) u64 {
    if (!apr.counters.valid(counter, .word)) return amprMeasureCounterInvalid();
    return amprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion(destination);
}

fn amprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion(destination: ?*volatile u64, counter: u8) callconv(abi.guest) u64 {
    if (!apr.counters.valid(counter, .pair)) return amprMeasureCounterInvalid();
    return amprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion(destination);
}

fn amprMeasureCommandSizeWriteCounter(counter: u8, access: u8, _: u64, operation: u8) callconv(abi.guest) u64 {
    if (access > 7 or operation > 4 or !apr.counters.valid(counter, @enumFromInt(access))) return amprMeasureCounterInvalid();
    return ampr_fixed_record_size;
}

fn amprMeasureCommandSizeWriteCounterOnCompletion(counter: u8, value: u32) callconv(abi.guest) u64 {
    return amprMeasureCommandSizeWriteCounter(counter, 1, value, 0);
}

fn amprMeasureCommandSizeWaitOnCounter(counter: u8, access: u8, _: u64, compare: u8, mask_operation: u8, _: u64, flush: u8) callconv(abi.guest) u64 {
    if (access > 7 or compare > 6 or mask_operation > 1 or flush > 1 or !apr.counters.valid(counter, @enumFromInt(access))) return amprMeasureCounterInvalid();
    return ampr_fixed_record_size;
}

fn amprMeasureCommandSizeWaitOnCounterUnversioned(counter: u8, reference: u32, compare: u8, flush: u8) callconv(abi.guest) u64 {
    if (compare > 3) return amprMeasureCounterInvalid();
    return amprMeasureCommandSizeWaitOnCounter(counter, 1, reference, compare, 0, 0, flush);
}

fn amprMeasureCommandSizeNopWithData(word_count: u32, _: ?*const u32) callconv(abi.guest) u64 {
    return amprAlignUp4((@as(u64, word_count) + 1) * 4);
}

fn amprMeasureCommandSizeSetMarker(text: ?[*:0]const u8) callconv(abi.guest) u64 {
    return amprMarkerRecordSize(text, false);
}

fn amprMeasureCommandSizeSetMarkerWithColor(text: ?[*:0]const u8, _: u32) callconv(abi.guest) u64 {
    return amprMarkerRecordSize(text, true);
}

fn amprMeasureCommandSizePopMarker() callconv(abi.guest) u64 {
    return 4;
}

fn amprMeasureCommandSizeMapBegin(va: u64, size: u64, _: i32, _: i32) callconv(abi.guest) u64 {
    if (!amprMapArgsValid(va, size)) return amprInvalidMeasure();
    return ampr_map_begin_record_size;
}

fn amprMeasureCommandSizeMapDirectBegin(
    va: u64,
    dmem_offset: u64,
    size: u64,
    _: i32,
    _: i32,
) callconv(abi.guest) u64 {
    if (!amprMapArgsValid(va, size) or dmem_offset & (ampr_map_page_size - 1) != 0) {
        return amprInvalidMeasure();
    }
    return ampr_map_direct_begin_record_size;
}

fn amprCommandBufferWriteKernelEventQueue(
    address: u64,
    queue_handle: i64,
    ident: u64,
    completion_token: u64,
    user_data: u64,
) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(address, ampr_command_buffer_header_size)) {
        return errno.KernelError.efault.raw();
    }
    const record_size: u32 = 0x30;
    const info = apr.commandBufferInfo(address) catch |err| return aprError(err);
    if (info.storage_address == 0 or info.write_offset > info.storage_size or
        record_size > info.storage_size - info.write_offset)
    {
        return errno.KernelError.efault.raw();
    }
    const record_address = std.math.add(u64, info.storage_address, info.write_offset) catch
        return errno.KernelError.efault.raw();
    if (!kernel_memory.isGuestRangeAccessible(record_address, record_size)) {
        return errno.KernelError.efault.raw();
    }
    apr.appendCompletion(address, .{
        .queue_handle = queue_handle,
        .ident = ident,
        .completion_token = completion_token,
        .user_data = user_data,
    }) catch |err| return aprError(err);

    const record: [*]u8 = @ptrFromInt(record_address);
    @memset(record[0..record_size], 0);
    writeGuestU32(record_address + 0x00, 2);
    @as(*i16, @ptrFromInt(record_address + 0x04)).* = kernel_event_queue.ampr_filter;
    writeGuestU64(record_address + 0x08, @bitCast(queue_handle));
    writeGuestU64(record_address + 0x10, ident);
    writeGuestU64(record_address + 0x18, user_data);
    writeGuestU64(record_address + 0x20, completion_token);
    return errno.ok;
}

fn readGuestU32(address: u64) u32 {
    const source: *const [4]u8 = @ptrFromInt(address);
    return std.mem.readInt(u32, source, .little);
}

fn readGuestU64(address: u64) u64 {
    const source: *const [8]u8 = @ptrFromInt(address);
    return std.mem.readInt(u64, source, .little);
}

fn writeGuestU32(address: u64, value: u32) void {
    const destination: *[4]u8 = @ptrFromInt(address);
    std.mem.writeInt(u32, destination, value, .little);
}

fn writeGuestU64(address: u64, value: u64) void {
    const destination: *[8]u8 = @ptrFromInt(address);
    std.mem.writeInt(u64, destination, value, .little);
}

// Offline POSIX sockets ----------------------------------------------------

fn posixSocket(family: i32, socket_type: i32, _: i32) callconv(abi.guest) i32 {
    if (family != 2 or socket_type & 0xf == 0) {
        kernel_runtime.setPosixErrno(errno.Posix.einval);
        return -1;
    }
    return filesystem.openVirtualSocket() catch {
        kernel_runtime.setPosixErrno(errno.Posix.emfile);
        return -1;
    };
}

fn posixSocketConnect(descriptor: i32, address: ?[*]const u8, length: u32) callconv(abi.guest) i32 {
    if (!filesystem.isVirtualSocket(descriptor)) {
        kernel_runtime.setPosixErrno(errno.Posix.ebadf);
        return -1;
    }
    const peer = address orelse {
        kernel_runtime.setPosixErrno(errno.Posix.efault);
        return -1;
    };
    if (length >= 8 and peer[1] == 2 and peer[4] == 127 and peer[5] == 0 and peer[6] == 0 and peer[7] == 1) {
        return errno.ok;
    }
    kernel_runtime.setPosixErrno(50); // FreeBSD/Orbis ENETDOWN
    return -1;
}

fn posixSocketNeedsPeer(descriptor: i32, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (!filesystem.isVirtualSocket(descriptor)) {
        kernel_runtime.setPosixErrno(errno.Posix.ebadf);
        return -1;
    }
    kernel_runtime.setPosixErrno(50);
    return -1;
}

fn posixSocketLocalState(descriptor: i32, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    if (filesystem.isVirtualSocket(descriptor)) return errno.ok;
    kernel_runtime.setPosixErrno(errno.Posix.ebadf);
    return -1;
}

fn posixMessageOperation(_: i32, _: ?*anyopaque, _: i32) callconv(abi.guest) i64 {
    kernel_runtime.setPosixErrno(50); // FreeBSD/Orbis ENETDOWN
    return -1;
}

fn posixInetNtopFail(reason: i32) ?[*]u8 {
    kernel_runtime.setPosixErrno(reason);
    return null;
}

/// Converts a binary IP address without opening a host socket. The guest uses
/// this during runtime initialization even when all networking is offline.
pub fn posixInetNtop(
    family: i32,
    source_optional: ?[*]const u8,
    destination_optional: ?[*]u8,
    destination_size: u32,
) callconv(abi.guest) ?[*]u8 {
    const source = source_optional orelse return posixInetNtopFail(errno.Posix.efault);
    const destination = destination_optional orelse return posixInetNtopFail(errno.Posix.efault);
    const source_size: usize = switch (family) {
        2 => 4, // ORBIS_AF_INET
        28 => 16, // ORBIS_AF_INET6
        else => return posixInetNtopFail(errno.Posix.einval),
    };
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(source), source_size)) {
        return posixInetNtopFail(errno.Posix.efault);
    }

    var text_buffer: [40]u8 = undefined;
    const text = if (family == 2)
        std.fmt.bufPrint(
            &text_buffer,
            "{d}.{d}.{d}.{d}",
            .{ source[0], source[1], source[2], source[3] },
        ) catch return posixInetNtopFail(errno.Posix.einval)
    else blk: {
        const bytes = source[0..16];
        var groups: [8]u16 = undefined;
        for (&groups, 0..) |*group, index| {
            group.* = std.mem.readInt(u16, bytes[index * 2 ..][0..2], .big);
        }
        break :blk std.fmt.bufPrint(
            &text_buffer,
            "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}",
            .{ groups[0], groups[1], groups[2], groups[3], groups[4], groups[5], groups[6], groups[7] },
        ) catch return posixInetNtopFail(errno.Posix.einval);
    };
    const required = text.len + 1;
    if (destination_size < required) return posixInetNtopFail(errno.Posix.enospc);
    if (!kernel_memory.isGuestRangeWritable(@intFromPtr(destination), required)) {
        return posixInetNtopFail(errno.Posix.efault);
    }
    @memcpy(destination[0..text.len], text);
    destination[text.len] = 0;
    return destination;
}

fn posixSelect(nfds: i32, read_set: u64, write_set: u64, error_set: u64, timeout: ?*const anyopaque) callconv(abi.guest) i32 {
    _ = timeout;
    const bytes: usize = if (nfds <= 0) 0 else @min(@as(usize, @intCast(nfds + 7)) / 8, 128);
    if (!filesystem.virtualSocketReadable()) {
        _ = kernel_threading.sceKernelUsleep(1_000);
    }
    const readable = filesystem.virtualSocketReadable();
    const first_to_clear: usize = if (readable) 1 else 0;
    for (([_]u64{ read_set, write_set, error_set })[first_to_clear..]) |address| {
        if (address != 0 and bytes != 0 and kernel_memory.isGuestRangeAccessible(address, bytes)) {
            const output: [*]u8 = @ptrFromInt(address);
            @memset(output[0..bytes], 0);
        }
    }
    return if (readable) 1 else 0;
}

const posix_exports = [_]symbols.Export{
    .{ .name = "socket", .function = trace.wrap("socket", &posixSocket), .expect_id = "TU-d9PfIHPM" },
    .{ .name = "connect", .function = trace.wrap("connect", &posixSocketConnect), .expect_id = "XVL8So3QJUk" },
    .{ .name = "shutdown", .function = trace.wrap("shutdown", &posixSocketLocalState), .expect_id = "TUuiYS2kE8s" },
    .{ .name = "setsockopt", .function = trace.wrap("setsockopt", &posixSocketLocalState), .expect_id = "fFxGkxF2bVo" },
    .{ .name = "recv", .function = trace.wrap("recv", &posixSocketNeedsPeer), .expect_id = "Ez8xjo9UF4E" },
    .{ .name = "sendmsg", .function = trace.wrap("sendmsg", &posixMessageOperation), .expect_id = "aNeavPDNKzA" },
    .{ .name = "recvmsg", .function = trace.wrap("recvmsg", &posixMessageOperation), .expect_id = "hI7oVeOluPM" },
    .{ .name = "inet_ntop", .function = trace.wrap("inet_ntop", &posixInetNtop), .expect_id = "5jRCs2axtr4" },
    .{ .name = "select", .function = trace.wrap("select", &posixSelect), .expect_id = "T8fER+tIGgk" },
    .{ .name = "libScePosix:w5IHyvahg-o", .function = trace.wrap("libScePosix:w5IHyvahg-o", &success), .id_override = "w5IHyvahg-o" },
};

// Deterministic random data ------------------------------------------------

var random_state = std.atomic.Value(u64).init(0x9e37_79b9_7f4a_7c15);

fn randomGetRandomNumber(buffer: ?[*]u8, size: usize) callconv(abi.guest) i32 {
    const output = buffer orelse return invalid_argument;
    var state = random_state.load(.monotonic);
    for (output[0..size]) |*byte| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        byte.* = @truncate(state);
    }
    random_state.store(state, .monotonic);
    return errno.ok;
}

const random_exports = [_]symbols.Export{
    .{ .name = "sceRandomGetRandomNumber", .function = trace.wrap("sceRandomGetRandomNumber", &randomGetRandomNumber), .expect_id = "PI7jIZj4pcE" },
};

// VideoOut ---------------------------------------------------------------

const video_out_error_invalid_value: i32 = @bitCast(@as(u32, 0x8029_0001));
const video_out_error_invalid_address: i32 = @bitCast(@as(u32, 0x8029_0002));
const video_out_error_invalid_index: i32 = @bitCast(@as(u32, 0x8029_000a));
const video_out_error_invalid_handle: i32 = @bitCast(@as(u32, 0x8029_000b));
const video_out_error_invalid_event_queue: i32 = @bitCast(@as(u32, 0x8029_000c));
const video_out_error_slot_occupied: i32 = @bitCast(@as(u32, 0x8029_0010));
const video_out_error_invalid_option: i32 = @bitCast(@as(u32, 0x8029_001a));
const video_out_error_invalid_category: i32 = @bitCast(@as(u32, 0x8029_001d));

pub const VideoOutBufferAttribute2 = video_out.BufferAttribute2;
pub const VideoOutBuffer = video_out.Buffer;

const VideoOutFlipStatus = extern struct {
    count: u64 = 0,
    process_time: u64 = 0,
    reserved0: u64 = 0,
    flip_argument: i64 = 0,
    reserved1: u64 = 0,
    process_time_counter: u64 = 0,
    gc_queue_count: i32 = 0,
    flip_pending_count: i32 = 0,
    current_buffer: i32 = -1,
    reserved2: u32 = 0,
    submit_process_time_counter: u64 = 0,
    reserved3: [7]u64 = [_]u64{0} ** 7,
};

const video_out_error_unsupported_output_mode: i32 = @bitCast(@as(u32, 0x8029_0016));
const video_out_error_unavailable_output_mode: i32 = @bitCast(@as(u32, 0x8029_0019));
// SCE_VIDEO_OUT_OUTPUT_MODE_*. Anything else is an unsupported mode, not a
// higher resolution or a ray-tracing display.
const video_out_output_mode_default: u64 = 1;
const video_out_output_mode_119_88hz: u64 = 0xF;
// SCE_VIDEO_OUT_REFRESH_RATE_* codes. The status field is not a frequency.
const video_out_refresh_59_94hz: u64 = 3;
const video_out_output_options_bytes: usize = 64;

const VideoOutOutputStatus = extern struct {
    resolution: u32 = 1,
    dynamic_range: u32 = 1,
    refresh_rate: u64 = video_out_refresh_59_94hz,
    flags: u64 = 0,
    reserved: [3]u64 = .{ 0, 0, 0 },
};

const VideoOutResolutionStatus = extern struct {
    full_width: u32,
    full_height: u32,
    pane_width: u32,
    pane_height: u32,
    refresh_rate: u64 = video_out_refresh_59_94hz,
    screen_size_inches: f32 = 0,
    flags: u16 = 0,
    reserved: [18]u8 = @splat(0),
};

fn videoOutGetResolutionStatus(handle: i32, status: ?*VideoOutResolutionStatus) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const output = status orelse return video_out_error_invalid_address;
    const dimensions = video_out.outputDimensions();
    output.* = .{
        .full_width = dimensions.width,
        .full_height = dimensions.height,
        .pane_width = dimensions.width,
        .pane_height = dimensions.height,
    };
    return errno.ok;
}

fn validVideoHandle(handle: i32) bool {
    return video_out.validHandle(handle);
}

/// Host-side ~60 Hz refresh so WaitEqueue(vblank) keeps waking between flips.
var vblank_ticker_started: std.atomic.Value(bool) = .init(false);

fn hostSleepMilliseconds(ms: u32) void {
    if (comptime builtin.os.tag != .windows) return;
    // Negative 100-ns units = relative delay (not wall-clock sensitive).
    var interval: i64 = -@as(i64, @intCast(ms)) * 10_000;
    _ = std.os.windows.ntdll.NtDelayExecution(.FALSE, &interval);
}

fn vblankTickerMain() void {
    while (!kernel_runtime.guestStopRequested()) {
        // Host sleep: this thread is not a guest pthread, so sceKernelUsleep
        // would return ENOSYS and spin.
        hostSleepMilliseconds(16);
        if (!video_out.validHandle(video_out.primary_handle)) continue;
        _ = video_out.advanceVblank(
            kernel_runtime.processTimeMicroseconds(),
            kernel_runtime.processTimeCounter(),
        );
        // Only the real vblank edge. Re-firing flip/graphics every tick flooded
        // WaitEqueue (~60 Hz spam) and kept the GPU worker busy without new
        // ring content — frame 2 never got encoded past ACQUIRE_MEM kicks.
        _ = kernel_event_queue.triggerVideoOutVblank();
        // Producer may finish filling a short-kicked ring IB between submits;
        // re-scan remembered tails each refresh so multi-draw DCBs land.
        kernel_ioctl.drainPendingTailsPublic();
        // A batch's last AGC submission has no following Submit* call to drain
        // its deferred completion. Publish it from this independent host tick
        // after the short post-submit ring-bookkeeping grace period.
        agc_submit.pumpCompletionNotifications();
    }
}

fn ensureVblankTicker() void {
    if (vblank_ticker_started.swap(true, .monotonic)) return;
    const thread = std.Thread.spawn(.{}, vblankTickerMain, .{}) catch {
        vblank_ticker_started.store(false, .monotonic);
        return;
    };
    thread.detach();
}

fn videoOutOpen(_: i32, _: i32, index: i32, _: ?*const anyopaque) callconv(abi.guest) i32 {
    if (!video_out.open(index)) return video_out_error_invalid_handle;
    video_out.noteOpenProcessTime(kernel_runtime.processTimeMicroseconds());
    ensureVblankTicker();
    return video_out.primary_handle;
}

fn videoOutSetBufferAttribute2(
    attribute: ?*VideoOutBufferAttribute2,
    pixel_format: u64,
    tiling_mode: u32,
    width: u32,
    height: u32,
    option: u64,
    dcc_control: u32,
    dcc_clear_color: u64,
) callconv(abi.guest) void {
    const output = attribute orelse return;
    output.* = .{
        .tiling_mode = tiling_mode,
        .aspect_ratio = 1,
        .width = width,
        .height = height,
        .pitch_in_pixels = width,
        .option = option,
        .pixel_format = pixel_format,
        .dcc_clear_color = dcc_clear_color,
        .dcc_control = dcc_control,
    };
}

fn videoHandleOption(handle: i32, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return if (validVideoHandle(handle)) errno.ok else video_out_error_invalid_handle;
}

fn videoOutClose(handle: i32) callconv(abi.guest) i32 {
    return if (video_out.close(handle)) errno.ok else video_out_error_invalid_handle;
}

fn videoOutError(err: video_out.RegisterError) i32 {
    return switch (err) {
        error.InvalidValue => video_out_error_invalid_value,
        error.InvalidAddress => video_out_error_invalid_address,
        error.InvalidOption => video_out_error_invalid_option,
        error.InvalidCategory => video_out_error_invalid_category,
        error.InvalidIndex => video_out_error_invalid_index,
        error.SlotOccupied => video_out_error_slot_occupied,
    };
}

fn videoOutRegisterBuffers2(
    handle: i32,
    set_index: i32,
    buffer_index_start: i32,
    buffer_pointer: ?[*]const VideoOutBuffer,
    count: i32,
    attribute: ?*const VideoOutBufferAttribute2,
    category: i32,
    option: ?*anyopaque,
) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const input = buffer_pointer orelse return video_out_error_invalid_address;
    const attributes = attribute orelse return video_out_error_invalid_option;
    if (count <= 0) return video_out_error_invalid_value;
    if (option != null) return video_out_error_invalid_option;
    if (trace.announces("sceVideoOutRegisterBuffers2")) {
        std.debug.print(
            "[video out] register set={d} first={d} count={d} category={d} " ++
                "format=0x{x} tile={d} size={d}x{d} pitch={d} option=0x{x}\n",
            .{
                set_index,
                buffer_index_start,
                count,
                category,
                attributes.pixel_format,
                attributes.tiling_mode,
                attributes.width,
                attributes.height,
                attributes.pitch_in_pixels,
                attributes.option,
            },
        );
    }
    video_out.registerBuffers(
        set_index,
        buffer_index_start,
        input[0..@intCast(count)],
        attributes.*,
        category,
    ) catch |err| return videoOutError(err);
    return errno.ok;
}

fn videoOutUnregisterBuffers(handle: i32, set_index: i32) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    video_out.unregisterBuffers(set_index) catch |err| return videoOutError(err);
    return errno.ok;
}

fn videoOutSubmitChangeBufferAttribute2(
    handle: i32,
    set_index: i32,
    attribute: ?*const VideoOutBufferAttribute2,
    option: ?*anyopaque,
) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const value = attribute orelse return video_out_error_invalid_option;
    if (option != null) return video_out_error_invalid_option;
    video_out.changeAttribute(set_index, value.*) catch |err| return videoOutError(err);
    return errno.ok;
}

fn videoOutSubmitFlip(handle: i32, index: i32, mode: i32, argument: i64) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    if (index < -1 or (index >= 0 and video_out.resolve(@intCast(handle), index) == null)) {
        return video_out_error_invalid_index;
    }
    video_out.noteFlipSubmit(argument, kernel_runtime.processTimeCounter());
    _ = agc_submit.presentFlip(.{
        .video_out_handle = @intCast(handle),
        .display_buffer_index = index,
        .mode = @bitCast(mode),
        .argument = argument,
    });
    const delay_us = video_out.reserveFlipDelay(kernel_runtime.processTimeMicroseconds());
    if (delay_us != 0) {
        // A frame cap needs sub-millisecond waits; the guest sleep follows
        // the coarse system tick, which is enough only for the 120 Hz pacing.
        if (video_out.frameLimit() != 0)
            host_sleep.sleepMicroseconds(delay_us)
        else
            _ = kernel_threading.sceKernelUsleep(delay_us);
    }
    return errno.ok;
}

fn videoOutGetFlipStatus(handle: i32, status: ?*VideoOutFlipStatus) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const output = status orelse return video_out_error_invalid_address;
    const current = video_out.status(handle) orelse return video_out_error_invalid_handle;
    // Full PS5 layout: titles poll process-time fields after
    // WaitEqueue(filter=-13) and skip init paths when they look unset/stale.
    // Report the real pending count so the title does not race the next frame
    // encode against an incomplete flip (observed as ACQUIRE_MEM-only #50 kicks
    // after the first full DCB). completeFlip drains the counter.
    output.* = .{
        .count = current.count,
        .process_time = kernel_runtime.processTimeMicroseconds(),
        .reserved0 = 0,
        .flip_argument = current.flip_argument,
        .reserved1 = 0,
        .process_time_counter = kernel_runtime.processTimeCounter(),
        .gc_queue_count = 0,
        .flip_pending_count = current.flip_pending_count,
        .current_buffer = current.current_buffer,
        .reserved2 = 0,
        .submit_process_time_counter = current.submit_process_time_counter,
        .reserved3 = [_]u64{0} ** 7,
    };
    return errno.ok;
}

/// Decodes the flip/vblank payload from a VideoOut equeue event.
/// Event `data` stores `ident | (flip_arg << 16)`; titles read the arg via
/// this helper rather than raw sceKernelGetEventData.
fn videoOutGetEventData(event: ?*const kernel_event_queue.Event, out_data: ?*u64) callconv(abi.guest) i32 {
    const value = event orelse return video_out_error_invalid_address;
    const output = out_data orelse return video_out_error_invalid_address;
    if (value.filter != kernel_event_queue.video_out_filter) {
        return video_out_error_invalid_value;
    }
    if (value.ident != kernel_event_queue.video_out_flip_ident and
        value.ident != kernel_event_queue.video_out_vblank_ident)
    {
        return video_out_error_invalid_value;
    }
    // High 48 bits of data carry the flip argument.
    const packed_data: u64 = @bitCast(value.data);
    output.* = packed_data >> 16;
    return errno.ok;
}

var output_status_logged = false;
var logged_output_modes: [8]u64 = @splat(0xffff_ffff_ffff_ffff);
var logged_output_mode_count: usize = 0;

fn rememberOutputMode(mode: u64, result: i32) void {
    for (logged_output_modes[0..logged_output_mode_count]) |seen| {
        if (seen == mode) return;
    }
    if (logged_output_mode_count == logged_output_modes.len) return;
    logged_output_modes[logged_output_mode_count] = mode;
    logged_output_mode_count += 1;
    std.debug.print("[video out] mode 0x{x} supported={d}\n", .{ mode, result });
}

fn videoOutGetOutputStatus(handle: i32, status: ?*VideoOutOutputStatus) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const output = status orelse return video_out_error_invalid_address;
    // Class 1 is HD. Refresh code 3 is 59.94 Hz, dynamic range 1 is SDR, and
    // flags stay clear so a title does not treat the display as 120 Hz or HDR.
    output.* = .{
        .resolution = video_out.outputResolutionClass(),
        .dynamic_range = 1,
        .refresh_rate = video_out_refresh_59_94hz,
        .flags = 0,
    };
    if (!output_status_logged) {
        output_status_logged = true;
        std.debug.print(
            "[video out] status class={d} range={d} refresh={d} flags={d}\n",
            .{ output.resolution, output.dynamic_range, output.refresh_rate, output.flags },
        );
    }
    return errno.ok;
}

fn outputOptionsAreClear(options: ?*const anyopaque) bool {
    const pointer = options orelse return true;
    const bytes: [*]const u8 = @ptrCast(pointer);
    for (bytes[0..video_out_output_options_bytes]) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

/// `true` is available, `false` is a known mode this display does not offer,
/// and `null` is a mode the firmware does not recognize.
fn outputModeAvailable(mode: u64) ?bool {
    if (mode == video_out_output_mode_default) return true;
    // 119.88 Hz is how titles discover 120 Hz, VRR and the higher-rate graphics
    // modes. The reported output stays 1080p60, so that mode is recognized
    // and unavailable rather than advertised.
    if (mode == video_out_output_mode_119_88hz) return false;
    return null;
}

fn videoOutIsOutputSupported(handle: i32, mode: u64, options: ?*const anyopaque, reserved_pointer: ?*anyopaque, reserved: u64) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    if (reserved_pointer != null or reserved != 0) return video_out_error_invalid_value;
    if (!outputOptionsAreClear(options)) return video_out_error_invalid_option;
    const available = outputModeAvailable(mode) orelse {
        rememberOutputMode(mode, video_out_error_unsupported_output_mode);
        return video_out_error_unsupported_output_mode;
    };
    const result: i32 = if (available) 1 else 0;
    rememberOutputMode(mode, result);
    return result;
}

fn videoOutConfigureOutput(handle: i32, mode: u64, options: ?*const anyopaque, reserved_pointer: ?*anyopaque, reserved: u64) callconv(abi.guest) i32 {
    const supported = videoOutIsOutputSupported(handle, mode, options, reserved_pointer, reserved);
    if (supported < 0) return supported;
    if (supported == 0) return video_out_error_unavailable_output_mode;
    return errno.ok;
}

test "1080p output is SDR 59.94 Hz and does not advertise 120 Hz or unknown modes" {
    video_out.reset();
    defer video_out.reset();
    try std.testing.expect(video_out.open(0));

    var dimensions: VideoOutResolutionStatus = undefined;
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(VideoOutResolutionStatus));
    try std.testing.expectEqual(video_out_error_invalid_address, videoOutGetResolutionStatus(video_out.primary_handle, null));
    try std.testing.expectEqual(video_out_error_invalid_handle, videoOutGetResolutionStatus(0, &dimensions));
    video_out.configureOutputResolution(2560, 1440);
    try std.testing.expectEqual(errno.ok, videoOutGetResolutionStatus(video_out.primary_handle, &dimensions));
    try std.testing.expectEqual(@as(u32, 2560), dimensions.full_width);
    try std.testing.expectEqual(@as(u32, 1440), dimensions.pane_height);
    try std.testing.expectEqual(video_out_refresh_59_94hz, dimensions.refresh_rate);
    video_out.configureOutputResolution(1920, 1080);

    var status: VideoOutOutputStatus = undefined;
    try std.testing.expectEqual(errno.ok, videoOutGetOutputStatus(video_out.primary_handle, &status));
    try std.testing.expectEqual(@as(u32, 1), status.resolution);
    try std.testing.expectEqual(@as(u32, 1), status.dynamic_range);
    try std.testing.expectEqual(video_out_refresh_59_94hz, status.refresh_rate);
    try std.testing.expectEqual(@as(u64, 0), status.flags);

    video_out.configureOutputResolution(3840, 2160);
    try std.testing.expectEqual(errno.ok, videoOutGetOutputStatus(video_out.primary_handle, &status));
    try std.testing.expectEqual(@as(u32, 2), status.resolution);
    try std.testing.expectEqual(video_out_refresh_59_94hz, status.refresh_rate);
    video_out.configureOutputResolution(1920, 1080);

    try std.testing.expectEqual(@as(i32, 1), videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_default, null, null, 0));
    try std.testing.expectEqual(@as(i32, 0), videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_119_88hz, null, null, 0));
    try std.testing.expectEqual(video_out_error_unsupported_output_mode, videoOutIsOutputSupported(video_out.primary_handle, 2, null, null, 0));
    try std.testing.expectEqual(video_out_error_unsupported_output_mode, videoOutIsOutputSupported(video_out.primary_handle, 4, null, null, 0));
    try std.testing.expectEqual(video_out_error_invalid_value, videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_default, null, @ptrFromInt(1), 0));
    try std.testing.expectEqual(video_out_error_invalid_value, videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_default, null, null, 1));
    try std.testing.expectEqual(video_out_error_invalid_handle, videoOutIsOutputSupported(0, video_out_output_mode_default, null, null, 0));

    var options = [_]u8{0} ** video_out_output_options_bytes;
    try std.testing.expectEqual(@as(i32, 1), videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_default, &options, null, 0));
    options[3] = 1;
    try std.testing.expectEqual(video_out_error_invalid_option, videoOutIsOutputSupported(video_out.primary_handle, video_out_output_mode_default, &options, null, 0));

    try std.testing.expectEqual(errno.ok, videoOutConfigureOutput(video_out.primary_handle, video_out_output_mode_default, null, null, 0));
    try std.testing.expectEqual(video_out_error_unavailable_output_mode, videoOutConfigureOutput(video_out.primary_handle, video_out_output_mode_119_88hz, null, null, 0));
    try std.testing.expectEqual(video_out_error_unsupported_output_mode, videoOutConfigureOutput(video_out.primary_handle, 4, null, null, 0));
}

fn videoOutGetEventId(event: ?*const @import("kernel_event_queue.zig").Event) callconv(abi.guest) i32 {
    const value = event orelse return 0;
    if (value.filter != kernel_event_queue.video_out_filter) return 0;
    // 0 = flip, 1 = vblank (console convention).
    if (value.ident == kernel_event_queue.video_out_flip_ident) return 0;
    if (value.ident == kernel_event_queue.video_out_vblank_ident) return 1;
    return @bitCast(@as(u32, @truncate(value.ident)));
}

const VideoOutVblankStatus = extern struct {
    count: u64 = 0,
    process_time: u64 = 0,
    reserved: u64 = 0,
    process_time_counter: u64 = 0,
    flags: u8 = 0,
    phase: u8 = 0,
    pad: [6]u8 = @splat(0),
};

fn videoOutAddVblankEvent(equeue: i64, handle: i32, user_data: u64) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    return if (kernel_event_queue.addVideoOutVblankEvent(equeue, user_data) == errno.ok)
        errno.ok
    else
        video_out_error_invalid_event_queue;
}

fn videoOutDeleteVblankEvent(equeue: i64, handle: i32) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    return if (kernel_event_queue.deleteVideoOutVblankEvent(equeue) == errno.ok)
        errno.ok
    else
        video_out_error_invalid_event_queue;
}

fn videoOutWaitVblank(handle: i32) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    // Pace to ~120 Hz so titles that spin on vblank do not burn a core.
    _ = kernel_threading.sceKernelUsleep(8_333);
    _ = video_out.advanceVblank(
        kernel_runtime.processTimeMicroseconds(),
        kernel_runtime.processTimeCounter(),
    );
    _ = kernel_event_queue.triggerVideoOutVblank();
    return errno.ok;
}

fn videoOutGetVblankStatus(handle: i32, status: ?*VideoOutVblankStatus) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    const output = status orelse return video_out_error_invalid_address;
    const current = video_out.vblankStatus(
        handle,
        kernel_runtime.processTimeMicroseconds(),
        kernel_runtime.processTimeCounter(),
    ) orelse return video_out_error_invalid_handle;
    output.* = .{
        .count = current.count,
        .process_time = current.process_time,
        .reserved = 0,
        .process_time_counter = current.process_time_counter,
        .flags = current.flags,
        .phase = current.phase,
        .pad = @splat(0),
    };
    return errno.ok;
}

fn videoOutAddFlipEvent(equeue: i64, handle: i32, user_data: u64) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    return if (kernel_event_queue.addVideoOutFlipEvent(equeue, user_data) == errno.ok)
        errno.ok
    else
        video_out_error_invalid_event_queue;
}

fn videoOutDeleteFlipEvent(equeue: i64, handle: i32) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    return if (kernel_event_queue.deleteVideoOutFlipEvent(equeue) == errno.ok)
        errno.ok
    else
        video_out_error_invalid_event_queue;
}

fn videoOutIsFlipPending(handle: i32) callconv(abi.guest) i32 {
    const current = video_out.status(handle) orelse return video_out_error_invalid_handle;
    return @intFromBool(current.flip_pending_count > 0);
}

/// The driver appends the label release to the command stream after this call.
fn videoOutSubmitEopFlip(
    handle: i32,
    index: i32,
    mode: u32,
    argument: u64,
    _: u64,
) callconv(abi.guest) i32 {
    if (!validVideoHandle(handle)) return video_out_error_invalid_handle;
    video_out.queueEopFlip(.{
        .video_out_handle = @intCast(handle),
        .display_buffer_index = index,
        .mode = mode,
        .argument = @bitCast(argument),
    }, kernel_runtime.processTimeCounter()) catch |err| return videoOutError(err);
    return errno.ok;
}

/// Which display bus the output is attached to. There is only one.
fn videoOutSysGetBus(handle: i32) callconv(abi.guest) i32 {
    return if (validVideoHandle(handle)) 0 else video_out_error_invalid_handle;
}

/// Returns the base of 16 contiguous 64-bit flip-completion labels.
fn videoOutGetBufferLabelAddress(handle: i32, output_address: u64) callconv(abi.guest) i32 {
    if (output_address == 0 or !kernel_memory.isGuestRangeAccessible(output_address, @sizeOf(u64))) {
        return video_out_error_invalid_address;
    }
    const label_address = video_out.labelAddress(handle) orelse return video_out_error_invalid_handle;
    const output: *[8]u8 = @ptrFromInt(output_address);
    std.mem.writeInt(u64, output, label_address, .little);
    return video_out.maximum_buffers;
}

/// How far the display pipeline has progressed.
///
/// Refused: the answer is a record whose layout is not established here, and
/// writing a guessed one into the caller's buffer would corrupt whatever it
/// keeps alongside.
fn videoOutGetPipelineStatus(_: i32, _: u64) callconv(abi.guest) i32 {
    return video_out_error_invalid_address;
}

const video_out_exports = [_]symbols.Export{
    .{ .name = "sceVideoOutOpen", .function = trace.wrap("sceVideoOutOpen", &videoOutOpen), .expect_id = "Up36PTk687E" },
    .{ .name = "sceVideoOutClose", .function = trace.wrap("sceVideoOutClose", &videoOutClose), .expect_id = "uquVH4-Du78" },
    .{ .name = "sceVideoOutSetBufferAttribute2", .function = trace.wrap("sceVideoOutSetBufferAttribute2", &videoOutSetBufferAttribute2), .expect_id = "PjS5uASwcV8" },
    .{ .name = "sceVideoOutRegisterBuffers2", .function = trace.wrap("sceVideoOutRegisterBuffers2", &videoOutRegisterBuffers2), .expect_id = "rKBUtgRrtbk" },
    .{ .name = "sceVideoOutUnregisterBuffers", .function = trace.wrap("sceVideoOutUnregisterBuffers", &videoOutUnregisterBuffers), .expect_id = "N5KDtkIjjJ4" },
    .{ .name = "sceVideoOutSubmitChangeBufferAttribute2", .function = trace.wrap("sceVideoOutSubmitChangeBufferAttribute2", &videoOutSubmitChangeBufferAttribute2), .expect_id = "HuViW4HnrOw" },
    .{ .name = "sceVideoOutSubmitFlip", .function = trace.wrap("sceVideoOutSubmitFlip", &videoOutSubmitFlip), .expect_id = "U46NwOiJpys" },
    .{ .name = "sceVideoOutGetFlipStatus", .function = trace.wrap("sceVideoOutGetFlipStatus", &videoOutGetFlipStatus), .expect_id = "SbU3dwp80lQ" },
    .{ .name = "sceVideoOutIsFlipPending", .function = trace.wrap("sceVideoOutIsFlipPending", &videoOutIsFlipPending), .expect_id = "zgXifHT9ErY" },
    .{ .name = "sceVideoOutSetFlipRate", .function = trace.wrap("sceVideoOutSetFlipRate", &videoHandleOption), .expect_id = "CBiu4mCE1DA" },
    .{ .name = "sceVideoOutAddFlipEvent", .function = trace.wrap("sceVideoOutAddFlipEvent", &videoOutAddFlipEvent), .expect_id = "HXzjK9yI30k" },
    .{ .name = "sceVideoOutDeleteFlipEvent", .function = trace.wrap("sceVideoOutDeleteFlipEvent", &videoOutDeleteFlipEvent), .expect_id = "-Ozn0F1AFRg" },
    .{ .name = "sceVideoOutAddVblankEvent", .function = trace.wrap("sceVideoOutAddVblankEvent", &videoOutAddVblankEvent), .expect_id = "Xru92wHJRmg" },
    .{ .name = "sceVideoOutDeleteVblankEvent", .function = trace.wrap("sceVideoOutDeleteVblankEvent", &videoOutDeleteVblankEvent), .expect_id = "oNOQn3knW6s" },
    .{ .name = "sceVideoOutWaitVblank", .function = trace.wrap("sceVideoOutWaitVblank", &videoOutWaitVblank), .expect_id = "j6RaAUlaLv0" },
    .{ .name = "sceVideoOutGetVblankStatus", .function = trace.wrap("sceVideoOutGetVblankStatus", &videoOutGetVblankStatus), .expect_id = "1FZBKy8HeNU" },
    .{ .name = "sceVideoOutGetEventId", .function = trace.wrap("sceVideoOutGetEventId", &videoOutGetEventId), .expect_id = "U2JJtSqNKZI" },
    .{ .name = "sceVideoOutGetEventData", .function = trace.wrap("sceVideoOutGetEventData", &videoOutGetEventData), .expect_id = "rWUTcKdkUzQ" },
    .{ .name = "sceVideoOutGetOutputStatus", .function = trace.wrap("sceVideoOutGetOutputStatus", &videoOutGetOutputStatus), .expect_id = "utPrVdxio-8" },
    .{ .name = "sceVideoOutGetResolutionStatus", .function = trace.wrap("sceVideoOutGetResolutionStatus", &videoOutGetResolutionStatus), .expect_id = "6kPnj51T62Y" },
    .{ .name = "sceVideoOutIsOutputSupported", .function = trace.wrap("sceVideoOutIsOutputSupported", &videoOutIsOutputSupported), .expect_id = "Nv8c-Kb+DUM" },
    .{ .name = "sceVideoOutConfigureOutput", .function = trace.wrap("sceVideoOutConfigureOutput", &videoOutConfigureOutput), .expect_id = "w0hLuNarQxY" },
    .{ .name = "sceVideoOutSetWindowModeMargins", .function = trace.wrap("sceVideoOutSetWindowModeMargins", &videoHandleOption), .expect_id = "MTxxrOCeSig" },
    .{ .name = "sceVideoOutVrrPegToFixedRate", .function = trace.wrap("sceVideoOutVrrPegToFixedRate", &videoHandleOption), .expect_id = "5tRaBjtdTzY" },
    .{ .name = "sceVideoOutVrrUnpegFromFixedRate", .function = trace.wrap("sceVideoOutVrrUnpegFromFixedRate", &videoHandleOption), .expect_id = "T4ucGB8CsnM" },
    .{ .name = "sceVideoOutSubmitEopFlip", .function = trace.wrap("sceVideoOutSubmitEopFlip", &videoOutSubmitEopFlip), .expect_id = "j8xl+92A0q4" },
    .{ .name = "sceVideoOutSysGetBus", .function = trace.wrap("sceVideoOutSysGetBus", &videoOutSysGetBus), .expect_id = "7VSZJxxcTL8" },
    .{ .name = "sceVideoOutSysAddSetModeEvent2", .function = trace.wrap("sceVideoOutSysAddSetModeEvent2", &videoHandleOption), .expect_id = "fYWVVDKZOCk" },
    .{ .name = "sceVideoOutGetBufferLabelAddress", .function = trace.wrap("sceVideoOutGetBufferLabelAddress", &videoOutGetBufferLabelAddress), .expect_id = "OcQybQejHEY" },
    .{ .name = "sceVideoOutGetPipelineStatus", .function = trace.wrap("sceVideoOutGetPipelineStatus", &videoOutGetPipelineStatus), .expect_id = "Ygv0S+Hi+hA" },
};

// Offline platform peripherals and account services -----------------------

fn outputZero32(_: i32, output: ?*u32) callconv(abi.guest) i32 {
    if (output) |value| value.* = 0;
    return errno.ok;
}

fn outputZero64(_: i32, output: ?*u64) callconv(abi.guest) i32 {
    if (output) |value| value.* = 0;
    return errno.ok;
}

/// Presents a stable local NP profile. Unity's PlayStation integration treats
/// a successful query with an empty account as a transient state and may keep
/// retrying its startup flow indefinitely.
const np_reachability_unavailable: u32 = 0;

fn npGetAccountId(user_id: i32, output: ?*u64) callconv(abi.guest) i32 {
    if (user_id == -1) return invalid_argument;
    const account_id = output orelse return invalid_argument;
    account_id.* = 1;
    return errno.ok;
}

fn npGetAccountCountry(user_id: i32, output: ?*[4]u8) callconv(abi.guest) i32 {
    if (user_id == -1) return invalid_argument;
    const country = output orelse return invalid_argument;
    country.* = .{ 'U', 'S', 0, 0 };
    return errno.ok;
}

fn npGetState(_: i32, output: ?*u32) callconv(abi.guest) i32 {
    const state = output orelse return invalid_argument;
    // The local account remains signed in even when PSN itself is unreachable.
    // Reporting SIGNED_OUT makes Unity's PSN integration wait for a login event
    // which an offline emulator can never deliver.
    state.* = @intCast(services.np_state_signed_in);
    return errno.ok;
}

fn npGetReachabilityState(user_id: i32, output: ?*u32) callconv(abi.guest) i32 {
    if (user_id == -1) return invalid_argument;
    const state = output orelse return invalid_argument;
    state.* = np_reachability_unavailable;
    return errno.ok;
}

fn npSetNpTitleId(title_id: ?*const anyopaque, secret: ?*const anyopaque) callconv(abi.guest) i32 {
    // Offline registration is a no-op: no PSN session exists to attach the id to.
    if (title_id == null or secret == null) return invalid_argument;
    return errno.ok;
}

const NpUniversalDataSystemMemoryStat = extern struct {
    pool_size: u64,
    max_inuse_size: u64,
    current_inuse_size: u64,
};
const uds_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8055_3102));

fn npUniversalDataSystemMemoryStat(stat: ?*NpUniversalDataSystemMemoryStat) callconv(abi.guest) i32 {
    // No telemetry pool is allocated offline. The ABI has three size_t
    // counters; clearing only the first leaves the usage values uninitialized.
    const output = stat orelse return uds_error_invalid_argument;
    output.* = std.mem.zeroes(NpUniversalDataSystemMemoryStat);
    return errno.ok;
}

fn availableSpace(_: u32, output: ?*u64) callconv(abi.guest) i32 {
    const value = output orelse return invalid_argument;
    value.* = 1024 * 1024;
    return errno.ok;
}

fn mouseOpen(_: i32, _: i32, _: i32, _: ?*const anyopaque) callconv(abi.guest) i32 {
    return @bitCast(@as(u32, 0x8024_0001));
}

fn mouseRead(_: i32, _: ?*anyopaque, _: i32) callconv(abi.guest) i32 {
    return 0;
}

const SaveDataMountResult = extern struct {
    mount_point: [16]u8,
    required_blocks: u64,
    unused: u32,
    mount_status: u32,
    reserved: [28]u8,
    padding: i32,
};

var next_save_data_resource = std.atomic.Value(u32).init(1);

fn saveDataCreateTransactionResource(_: u32) callconv(abi.guest) i32 {
    const resource = next_save_data_resource.fetchAdd(1, .monotonic);
    return @intCast(if (resource == 0) 1 else resource);
}

/// The request a title hands to `sceSaveDataMount3`.
///
/// Only the fields the mount actually turns into a decision are named: which
/// slot, and whether the title is willing to have it created. The block counts
/// describe a quota this host does not impose.
const SaveDataMountRequest = extern struct {
    user_id: i32,
    reserved: u32,
    directory_name: u64,
    blocks: u64,
    system_blocks: u64,
    mount_mode: u32,
    resource: u32,
    mode: u32,
    padding: u32,
};

const SaveDataTransferringMountRequest = extern struct {
    user_id: i32,
    padding: u32,
    title_id: u64,
    directory_name: u64,
    fingerprint: u64,
    reserved: [32]u8,
};

/// Mount-mode bits that say the title accepts a slot being made for it.
///
/// A title probing for an existing save mounts read-only and expects to be told
/// it is not there; answering that probe by creating an empty slot would make
/// it load a save that never existed.
const save_data_mount_create_bits: u32 = 0x04 | 0x20;

const save_data_error_not_found: i32 = @bitCast(@as(u32, 0x809f0008));

const SaveDataDeleteRequest = extern struct {
    user_id: i32,
    padding: u32,
    title_id: u64,
    directory_name: u64,
    unused: u32,
    reserved: [32]u8,
    padding2: u32,
};

fn saveDataDelete(request_address: u64) callconv(abi.guest) i32 {
    const parameter_error: i32 = @bitCast(@as(u32, 0x809f0000));
    if (request_address == 0 or !kernel_memory.isGuestRangeAccessible(request_address, @sizeOf(SaveDataDeleteRequest)))
        return parameter_error;
    const request: *align(1) const SaveDataDeleteRequest = @ptrFromInt(request_address);
    if (request.user_id < 0) return @bitCast(@as(u32, 0x809f0011));
    if (request.title_id != 0) {
        if (!kernel_memory.isGuestRangeAccessible(request.title_id, 10)) return parameter_error;
        const bytes: [*]const u8 = @ptrFromInt(request.title_id);
        const title = savedata.boundedName(bytes[0..10]);
        if (!std.mem.eql(u8, title, filesystem.titleIdentifier())) return parameter_error;
    }
    var slot_storage: [savedata.maximum_slot_name]u8 = undefined;
    const slot = readSlotName(request.directory_name, &slot_storage) orelse return parameter_error;
    filesystem.deleteSaveDataSlot(slot) catch |err| return switch (err) {
        error.Busy => @bitCast(@as(u32, 0x809f0003)),
        error.InvalidArgument => parameter_error,
        else => @bitCast(@as(u32, 0x809f000b)),
    };
    return errno.ok;
}

fn saveDataMount3(request_address: u64, result: ?*SaveDataMountResult) callconv(abi.guest) i32 {
    const output = result orelse return invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(SaveDataMountResult))) {
        return errno.KernelError.efault.raw();
    }
    if (request_address == 0 or
        !kernel_memory.isGuestRangeAccessible(request_address, @sizeOf(SaveDataMountRequest)))
    {
        return invalid_argument;
    }
    const request: *const SaveDataMountRequest = @ptrFromInt(request_address);

    var slot_storage: [savedata.maximum_slot_name]u8 = undefined;
    const slot = readSlotName(request.directory_name, &slot_storage) orelse return invalid_argument;
    const may_create = request.mount_mode & save_data_mount_create_bits != 0;

    const outcome = filesystem.mountSaveDataSlot(slot, may_create) catch {
        return errno.KernelError.eio.raw();
    };
    if (outcome == .missing) return save_data_error_not_found;

    output.* = .{
        .mount_point = [_]u8{0} ** 16,
        .required_blocks = 0,
        .unused = 0,
        // A title reads this to learn whether it is looking at a save it wrote
        // before or at an empty one just made for it. Always claiming the
        // latter made a game overwrite its own profile on every run instead of
        // loading it.
        .mount_status = if (outcome == .created) 1 else 0,
        .reserved = [_]u8{0} ** 28,
        .padding = 0,
    };
    @memcpy(output.mount_point[0.."/savedata0".len], "/savedata0");
    return errno.ok;
}

fn saveDataTransferringMount(
    request_address: u64,
    result: ?*SaveDataMountResult,
) callconv(abi.guest) i32 {
    const output = result orelse return invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(SaveDataMountResult))) {
        return errno.KernelError.efault.raw();
    }
    if (request_address == 0 or
        !kernel_memory.isGuestRangeAccessible(request_address, @sizeOf(SaveDataTransferringMountRequest)))
    {
        return invalid_argument;
    }
    const request: *const SaveDataTransferringMountRequest = @ptrFromInt(request_address);
    var slot_storage: [savedata.maximum_slot_name]u8 = undefined;
    const slot = readSlotName(request.directory_name, &slot_storage) orelse return invalid_argument;
    const outcome = filesystem.mountSaveDataSlot(slot, true) catch return errno.KernelError.eio.raw();
    if (outcome == .missing) return save_data_error_not_found;

    output.* = .{
        .mount_point = [_]u8{0} ** 16,
        .required_blocks = 0,
        .unused = 0,
        .mount_status = if (outcome == .created) 1 else 0,
        .reserved = [_]u8{0} ** 28,
        .padding = 0,
    };
    @memcpy(output.mount_point[0.."/savedata0".len], "/savedata0");
    return errno.ok;
}

/// Copies the fixed-width slot name out of guest memory.
fn readSlotName(address: u64, storage: *[savedata.maximum_slot_name]u8) ?[]const u8 {
    if (address == 0 or !kernel_memory.isGuestRangeAccessible(address, storage.len)) return null;
    const bytes: [*]const u8 = @ptrFromInt(address);
    @memcpy(storage, bytes[0..storage.len]);
    return savedata.boundedName(storage);
}

fn saveDataTwoPointers(first: u64, second: u64) callconv(abi.guest) i32 {
    return if (first == 0 or second == 0) invalid_argument else errno.ok;
}

fn saveDataOnePointer(pointer: u64) callconv(abi.guest) i32 {
    return if (pointer == 0) invalid_argument else errno.ok;
}

fn saveDataUmount(_: u32, mount_point: u64) callconv(abi.guest) i32 {
    if (mount_point == 0) return invalid_argument;
    // Everything written through the mount is already on disk; detaching only
    // stops the path resolving, which is what makes a later mount of another
    // slot land in the right place.
    filesystem.unmountSaveData();
    return errno.ok;
}

/// The block-shaped save API.
///
/// It is the other half of saved games: instead of writing files through a
/// mount, a title hands over one buffer and expects the same bytes back on a
/// later run. There is no slot to name, so the blob belongs to the title as a
/// whole and is kept beside its slots rather than inside one.
const SaveDataMemoryData = extern struct {
    buffer: u64,
    size: u64,
    offset: u64,
};

/// The largest blob that will be held. A title asking for more than this has
/// not understood the API, and reserving it would be a denial of service
/// against the host rather than a save.
const maximum_save_data_memory = 32 * 1024 * 1024;
const save_data_error_memory_not_ready: i32 = @bitCast(@as(u32, 0x809f0012));

var save_data_memory: ?[]u8 = null;
/// A spin lock rather than a general mutex: the critical sections are a memcpy
/// of a save blob, and this module has no `std.Io` instance to hand.
var save_data_memory_lock: std.atomic.Mutex = .unlocked;

fn lockSaveDataMemory() void {
    while (!save_data_memory_lock.tryLock()) std.atomic.spinLoopHint();
}

/// Reads the descriptor a title passes for a memory transfer.
fn readMemoryData(address: u64) ?SaveDataMemoryData {
    if (address == 0 or !kernel_memory.isGuestRangeAccessible(address, @sizeOf(SaveDataMemoryData))) {
        return null;
    }
    const data: *const SaveDataMemoryData = @ptrFromInt(address);
    return data.*;
}

/// Prepares the blob and loads whatever a previous run left in it.
fn saveDataSetupMemory(parameter_address: u64, _: u64) callconv(abi.guest) i32 {
    if (parameter_address == 0 or !kernel_memory.isGuestRangeAccessible(parameter_address, 0x10)) {
        return invalid_argument;
    }
    const requested: u64 = @as(*const u64, @ptrFromInt(parameter_address + 0x08)).*;
    if (requested == 0 or requested > maximum_save_data_memory) return invalid_argument;
    const size: usize = @intCast(requested);

    lockSaveDataMemory();
    defer save_data_memory_lock.unlock();
    if (save_data_memory) |existing| {
        if (existing.len == size) return errno.ok;
        std.heap.page_allocator.free(existing);
        save_data_memory = null;
    }
    const buffer = std.heap.page_allocator.alloc(u8, size) catch return errno.KernelError.enomem.raw();
    @memset(buffer, 0);
    // A title expects the blob it stored last time, so the reserve is filled
    // from disk before it is handed back rather than starting empty.
    filesystem.readSaveDataMemory(buffer);
    save_data_memory = buffer;
    return errno.ok;
}

/// Copies out of the blob into the title's buffer.
fn saveDataGetMemory(request_address: u64) callconv(abi.guest) i32 {
    return transferSaveDataMemory(request_address, false);
}

/// Copies the title's buffer into the blob.
fn saveDataSetMemory(request_address: u64) callconv(abi.guest) i32 {
    return transferSaveDataMemory(request_address, true);
}

fn transferSaveDataMemory(request_address: u64, storing: bool) i32 {
    if (request_address == 0 or !kernel_memory.isGuestRangeAccessible(request_address, 0x10)) {
        return invalid_argument;
    }
    lockSaveDataMemory();
    defer save_data_memory_lock.unlock();
    // GetMemory2 also probes readiness with no transfer descriptor. Unity
    // checks this exact error before SetupMemory2; EINVAL aborts its save
    // initialization and leaves KeyWe's slot cards empty.
    const blob = save_data_memory orelse return save_data_error_memory_not_ready;
    const data_address: u64 = @as(*const u64, @ptrFromInt(request_address + 0x08)).*;
    if (data_address == 0 and !storing) {
        if (!kernel_memory.isGuestRangeAccessible(request_address, 0x20)) return invalid_argument;
        const param_address = @as(*align(1) const u64, @ptrFromInt(request_address + 0x10)).*;
        const icon_address = @as(*align(1) const u64, @ptrFromInt(request_address + 0x18)).*;
        // A no-output probe is valid. Do not accidentally report that a
        // metadata-only request succeeded without filling its destinations.
        if (param_address == 0 and icon_address == 0) return errno.ok;
    }
    const data = readMemoryData(data_address) orelse return invalid_argument;
    if (data.buffer == 0 or data.size == 0) return invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(data.buffer, @intCast(data.size))) {
        return errno.KernelError.efault.raw();
    }

    // A transfer past the end of the reserve is refused rather than clamped: a
    // short read would hand the title a partly stale save and look like one it
    // had written.
    if (data.offset > blob.len or data.size > blob.len - data.offset) return invalid_argument;

    const start: usize = @intCast(data.offset);
    const length: usize = @intCast(data.size);
    const guest: [*]u8 = @ptrFromInt(data.buffer);
    if (storing) {
        @memcpy(blob[start..][0..length], guest[0..length]);
    } else {
        @memcpy(guest[0..length], blob[start..][0..length]);
    }
    return errno.ok;
}

test "save memory readiness probe allows Unity to initialize its save slots" {
    const testing = std.testing;
    // No data descriptor is required for a readiness query.
    var request: [8]u64 = @splat(0);
    const previous = save_data_memory;
    defer save_data_memory = previous;
    save_data_memory = null;
    try testing.expectEqual(save_data_error_memory_not_ready, saveDataGetMemory(@intFromPtr(&request)));
    var bytes: [16]u8 = @splat(0);
    save_data_memory = &bytes;
    try testing.expectEqual(errno.ok, saveDataGetMemory(@intFromPtr(&request)));
    var output: [16]u8 = @splat(0xff);
    var data = SaveDataMemoryData{ .buffer = @intFromPtr(&output), .size = output.len, .offset = 0 };
    request[1] = @intFromPtr(&data);
    try testing.expectEqual(errno.ok, saveDataGetMemory(@intFromPtr(&request)));
    try testing.expectEqualSlices(u8, &bytes, &output);
}

test "save memory setup transfer and sync survive a fresh title session" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    filesystem.attach(testing.io, tmp.dir);
    defer filesystem.detach();
    filesystem.attachSaveDataHome(tmp.dir, "PPSA00001");
    const previous = save_data_memory;
    save_data_memory = null;
    defer {
        if (save_data_memory) |blob| std.heap.page_allocator.free(blob);
        save_data_memory = previous;
    }
    var request: [8]u64 = @splat(0);
    try testing.expectEqual(save_data_error_memory_not_ready, saveDataGetMemory(@intFromPtr(&request)));
    const setup = [_]u64{ 0, 64, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqual(errno.ok, saveDataSetupMemory(@intFromPtr(&setup), 0));
    try testing.expectEqual(errno.ok, saveDataGetMemory(@intFromPtr(&request)));
    var data = SaveDataMemoryData{ .buffer = @intFromPtr("slot payload"), .size = 12, .offset = 4 };
    request[1] = @intFromPtr(&data);
    try testing.expectEqual(errno.ok, saveDataSetMemory(@intFromPtr(&request)));
    // Reject a partial/out-of-range write without damaging the valid data.
    data.offset = 60;
    try testing.expectEqual(invalid_argument, saveDataSetMemory(@intFromPtr(&request)));
    try testing.expectEqual(errno.ok, saveDataSyncMemory(0));
    std.heap.page_allocator.free(save_data_memory.?);
    save_data_memory = null;
    request[1] = 0;
    try testing.expectEqual(save_data_error_memory_not_ready, saveDataGetMemory(@intFromPtr(&request)));
    try testing.expectEqual(errno.ok, saveDataSetupMemory(@intFromPtr(&setup), 0));
    var output: [64]u8 = @splat(0xff);
    data = .{ .buffer = @intFromPtr(&output), .size = output.len, .offset = 0 };
    request[1] = @intFromPtr(&data);
    try testing.expectEqual(errno.ok, saveDataGetMemory(@intFromPtr(&request)));
    try testing.expectEqualStrings("slot payload", output[4..16]);
    try testing.expect(std.mem.allEqual(u8, output[0..4], 0));
    try testing.expect(std.mem.allEqual(u8, output[16..], 0));
}

/// Puts the blob on disk. A title calls this when it wants the save to survive
/// the process, so nothing is written until it does.
fn saveDataSyncMemory(_: u64) callconv(abi.guest) i32 {
    lockSaveDataMemory();
    defer save_data_memory_lock.unlock();
    const blob = save_data_memory orelse return errno.ok;
    filesystem.writeSaveDataMemory(blob) catch return errno.KernelError.eio.raw();
    return errno.ok;
}

/// The answer `sceSaveDataDirNameSearch` fills in.
///
/// The caller supplies the array the names go into and says how long it is; the
/// reply says how many slots exist and how many of them fitted.
const SaveDataDirNameSearchResult = extern struct {
    hit_count: u32,
    reserved: u32,
    names: u64,
    name_capacity: u32,
    set_count: u32,
};

/// Lists the slots the running title has written.
///
/// A title does not know which of its saves exist; asking is how it finds out.
/// Refusing the question made a title with a save already on disk behave as
/// though it had never written one.
fn saveDataDirNameSearch(_: u64, result_address: u64) callconv(abi.guest) i32 {
    if (result_address == 0 or
        !kernel_memory.isGuestRangeAccessible(result_address, @sizeOf(SaveDataDirNameSearchResult)))
    {
        return invalid_argument;
    }
    const result: *SaveDataDirNameSearchResult = @ptrFromInt(result_address);

    var names: [maximum_listed_slots][savedata.maximum_slot_name]u8 = undefined;
    const found = filesystem.listSaveDataSlots(&names);
    result.hit_count = @intCast(found);

    // A caller may ask only how many there are, passing no array for them.
    if (result.names == 0 or result.name_capacity == 0) {
        result.set_count = 0;
        return errno.ok;
    }
    const capacity = @min(@as(usize, result.name_capacity), found);
    const bytes = capacity * savedata.maximum_slot_name;
    if (bytes != 0 and !kernel_memory.isGuestRangeAccessible(result.names, bytes)) {
        return errno.KernelError.efault.raw();
    }
    const destination: [*]u8 = @ptrFromInt(result.names);
    for (0..capacity) |index| {
        @memcpy(destination[index * savedata.maximum_slot_name ..][0..savedata.maximum_slot_name], &names[index]);
    }
    result.set_count = @intCast(capacity);
    return errno.ok;
}

/// How many slots one search will report. A title with more saves than this has
/// written more than a single query is expected to carry.
const maximum_listed_slots = 64;

/// The descriptive parameters of a slot, in the order the API numbers them.
const save_data_param_all: u32 = 0;
const save_data_param_title: u32 = 1;
const save_data_param_subtitle: u32 = 2;
const save_data_param_detail: u32 = 3;
const save_data_param_user: u32 = 4;
const save_data_param_mtime: u32 = 5;

const SaveDataParam = extern struct {
    title: [128]u8 = @splat(0),
    subtitle: [128]u8 = @splat(0),
    detail: [1024]u8 = @splat(0),
    user_parameter: u32 = 0,
    padding: u32 = 0,
    modified_seconds: i64 = 0,
    reserved: [32]u8 = @splat(0),
};

const SaveDataIcon = extern struct {
    buffer: u64,
    buffer_size: u64,
    data_size: u64,
    reserved: [32]u8 = @splat(0),
};

fn saveDataSaveIcon(mount_point: u64, icon_address: u64) callconv(abi.guest) i32 {
    const parameter_error: i32 = @bitCast(@as(u32, 0x809f0000));
    const not_mounted: i32 = @bitCast(@as(u32, 0x809f0004));
    if (mount_point == 0 or icon_address == 0 or
        !kernel_memory.isGuestRangeAccessible(mount_point, 16) or
        !kernel_memory.isGuestRangeAccessible(icon_address, @sizeOf(SaveDataIcon))) return parameter_error;
    const mount: *align(1) const [16]u8 = @ptrFromInt(mount_point);
    if (!std.mem.eql(u8, savedata.boundedName(mount), "/savedata0") or
        filesystem.attachedSaveDataRoot() == null) return not_mounted;
    const icon: *align(1) const SaveDataIcon = @ptrFromInt(icon_address);
    if (icon.buffer == 0 or icon.data_size == 0 or icon.data_size > icon.buffer_size or
        !kernel_memory.isGuestRangeAccessible(icon.buffer, icon.data_size)) return parameter_error;
    const data: [*]const u8 = @ptrFromInt(icon.buffer);
    filesystem.writeSaveDataIcon(data[0..@intCast(icon.data_size)]) catch return @bitCast(@as(u32, 0x809f000b));
    return errno.ok;
}

test "save icon persists only its data bytes in the selected mounted slot" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    filesystem.attach(testing.io, tmp.dir);
    defer filesystem.detach();
    filesystem.attachSaveDataHome(tmp.dir, "PPSA00001");
    defer filesystem.unmountSaveData();
    _ = try filesystem.mountSaveDataSlot("slot0000", true);
    var mount: [16]u8 = @splat(0);
    @memcpy(mount[0..10], "/savedata0");
    const pixels = "\x89PNG\r\n\x1a\nencoded-icon-unused-capacity";
    var icon = SaveDataIcon{ .buffer = @intFromPtr(pixels.ptr), .buffer_size = pixels.len, .data_size = 20 };
    try testing.expectEqual(errno.ok, saveDataSaveIcon(@intFromPtr(&mount), @intFromPtr(&icon)));
    var storage: [64]u8 = undefined;
    const stored = try tmp.dir.readFile(testing.io, "PPSA00001/slot0000/sce_sys/icon0.png", &storage);
    try testing.expectEqualSlices(u8, pixels[0..20], stored);
    icon.data_size = icon.buffer_size + 1;
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x809f0000))), saveDataSaveIcon(@intFromPtr(&mount), @intFromPtr(&icon)));
    // A rejected write must preserve the existing icon.
    try testing.expectEqualSlices(u8, pixels[0..20], try tmp.dir.readFile(testing.io, "PPSA00001/slot0000/sce_sys/icon0.png", &storage));
    icon.data_size = 20;
    filesystem.unmountSaveData();
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x809f0004))), saveDataSaveIcon(@intFromPtr(&mount), @intFromPtr(&icon)));
    _ = try filesystem.mountSaveDataSlot("slot0001", true);
    try testing.expectEqual(errno.ok, saveDataSaveIcon(@intFromPtr(&mount), @intFromPtr(&icon)));
    try testing.expectEqualSlices(u8, pixels[0..20], try tmp.dir.readFile(testing.io, "PPSA00001/slot0001/sce_sys/icon0.png", &storage));
    var names: [4][savedata.maximum_slot_name]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), filesystem.listSaveDataSlots(&names));
}

fn writeParameterString(destination: []u8, value: []const u8) void {
    @memset(destination, 0);
    const count = @min(value.len, destination.len - 1);
    @memcpy(destination[0..count], value[0..count]);
}

test "save parameters round trip the complete firmware structure and individual fields" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    filesystem.attach(testing.io, tmp.dir);
    defer filesystem.detach();
    filesystem.attachSaveDataHome(tmp.dir, "PPSA00001");
    _ = try filesystem.mountSaveDataSlot("slot0000", true);
    var payload: [0x530]u8 align(8) = @splat(0);
    @memcpy(payload[0..5], "title");
    @memcpy(payload[0x80..][0..8], "subtitle");
    @memset(payload[0x100..0x4ff], 'd');
    std.mem.writeInt(u32, payload[0x500..0x504], 0x12345678, .little);
    try testing.expectEqual(errno.ok, saveDataSetParam(0, 0, @intFromPtr(&payload), payload.len, 0));
    // Close and reopen the mount: output must come from persisted metadata.
    filesystem.unmountSaveData();
    _ = try filesystem.mountSaveDataSlot("slot0000", true);
    var output: [0x530]u8 align(8) = @splat(0xaa);
    var written: u64 = 0;
    try testing.expectEqual(errno.ok, saveDataGetParam(0, 0, @intFromPtr(&output), output.len, @intFromPtr(&written)));
    try testing.expectEqual(@as(u64, 0x530), written);
    try testing.expectEqualSlices(u8, payload[0..0x504], output[0..0x504]);
    try testing.expect(std.mem.readInt(i64, output[0x508..0x510], .little) > 0);
    try testing.expect(std.mem.allEqual(u8, output[0x510..], 0));
    try testing.expectEqual(invalid_argument, saveDataGetParam(0, 0, @intFromPtr(&output), output.len - 1, 0));
    try testing.expectEqual(invalid_argument, saveDataSetParam(0, 0, @intFromPtr(&payload), payload.len - 1, 0));
    try testing.expectEqual(errno.ok, saveDataSetParam(0, 2, @intFromPtr("changed"), 8, 0));
    try testing.expectEqual(errno.ok, saveDataGetParam(0, 0, @intFromPtr(&output), output.len, 0));
    try testing.expectEqualStrings("changed", savedata.boundedName(output[0x80..0x100]));
    try testing.expectEqualSlices(u8, payload[0x100..0x504], output[0x100..0x504]);
    var user: u32 = 0;
    try testing.expectEqual(errno.ok, saveDataGetParam(0, 4, @intFromPtr(&user), @sizeOf(u32), @intFromPtr(&written)));
    try testing.expectEqual(@as(u32, 0x12345678), user);
    try testing.expectEqual(@as(u64, 4), written);
    var mtime: i64 = 0;
    try testing.expectEqual(errno.ok, saveDataGetParam(0, 5, @intFromPtr(&mtime), @sizeOf(i64), 0));
    try testing.expect(mtime > 0);
    try testing.expectEqual(invalid_argument, saveDataSetParam(0, 5, @intFromPtr(&mtime), @sizeOf(i64), 0));
}

/// Reads one descriptive parameter of a mounted slot.
fn saveDataGetParam(
    _: u64,
    parameter: u32,
    value_address: u64,
    size: u64,
    written_address: u64,
) callconv(abi.guest) i32 {
    if (value_address == 0 or size == 0) return invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(value_address, @intCast(size))) {
        return errno.KernelError.efault.raw();
    }

    if (written_address != 0 and !kernel_memory.isGuestRangeAccessible(written_address, @sizeOf(u64))) {
        return errno.KernelError.efault.raw();
    }
    var storage: [2048]u8 = undefined;
    const text = filesystem.readSaveDataParameters(filesystem.mountedSaveDataSlot(), &storage) orelse "";
    const decoded = savedata.decodeParameters(text);
    const value = switch (parameter) {
        save_data_param_all => {
            if (size < @sizeOf(SaveDataParam)) return invalid_argument;
            const output: *align(1) SaveDataParam = @ptrFromInt(value_address);
            output.* = .{ .user_parameter = decoded.user_parameter, .modified_seconds = decoded.modified_seconds };
            writeParameterString(&output.title, decoded.title);
            writeParameterString(&output.subtitle, decoded.subtitle);
            writeParameterString(&output.detail, decoded.detail);
            reportParameterLength(written_address, @sizeOf(SaveDataParam));
            return errno.ok;
        },
        save_data_param_title => decoded.title,
        save_data_param_subtitle => decoded.subtitle,
        save_data_param_detail => decoded.detail,
        save_data_param_user => {
            if (size < @sizeOf(u32)) return invalid_argument;
            @as(*align(1) u32, @ptrFromInt(value_address)).* = decoded.user_parameter;
            reportParameterLength(written_address, @sizeOf(u32));
            return errno.ok;
        },
        save_data_param_mtime => {
            if (size < @sizeOf(i64)) return invalid_argument;
            @as(*align(1) i64, @ptrFromInt(value_address)).* = decoded.modified_seconds;
            reportParameterLength(written_address, @sizeOf(i64));
            return errno.ok;
        },
        else => return invalid_argument,
    };

    const destination: [*]u8 = @ptrFromInt(value_address);
    const length = @min(value.len, @as(usize, @intCast(size)) - 1);
    @memcpy(destination[0..length], value[0..length]);
    destination[length] = 0;
    reportParameterLength(written_address, length + 1);
    return errno.ok;
}

fn reportParameterLength(address: u64, length: usize) void {
    if (address == 0 or !kernel_memory.isGuestRangeAccessible(address, @sizeOf(u64))) return;
    @as(*align(1) u64, @ptrFromInt(address)).* = length;
}

/// Records the descriptive parameters a title attaches to the mounted slot.
fn saveDataSetParam(
    _: u64,
    parameter: u32,
    value_address: u64,
    size: u64,
    _: u64,
) callconv(abi.guest) i32 {
    if (value_address == 0 or size == 0) return invalid_argument;
    if (!kernel_memory.isGuestRangeAccessible(value_address, @intCast(size))) {
        return errno.KernelError.efault.raw();
    }
    const slot = filesystem.mountedSaveDataSlot();
    if (slot.len == 0) return invalid_argument;

    var storage: [2048]u8 = undefined;
    const existing = filesystem.readSaveDataParameters(slot, &storage) orelse "";
    var decoded = savedata.decodeParameters(existing);

    const source: [*]const u8 = @ptrFromInt(value_address);
    switch (parameter) {
        save_data_param_all => {
            if (size < @sizeOf(SaveDataParam)) return invalid_argument;
            const input: *align(1) const SaveDataParam = @ptrFromInt(value_address);
            decoded = .{
                .title = savedata.boundedName(&input.title),
                .subtitle = savedata.boundedName(&input.subtitle),
                .detail = savedata.boundedName(&input.detail),
                .user_parameter = input.user_parameter,
            };
        },
        save_data_param_title => decoded.title = savedata.boundedName(source[0..@intCast(size)]),
        save_data_param_subtitle => decoded.subtitle = savedata.boundedName(source[0..@intCast(size)]),
        save_data_param_detail => decoded.detail = savedata.boundedName(source[0..@intCast(size)]),
        save_data_param_user => {
            if (size < @sizeOf(u32)) return invalid_argument;
            decoded.user_parameter = @as(*align(1) const u32, @ptrFromInt(value_address)).*;
        },
        else => return invalid_argument,
    }

    decoded.modified_seconds = @intCast(@divFloor(std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_s));
    // The longest firmware fields total 1280 bytes, before record names and
    // numeric metadata. Keep the input storage alive while encoding separately.
    var encoded_storage: [2048]u8 = undefined;
    const encoded = savedata.encodeParameters(&encoded_storage, decoded) orelse return invalid_argument;
    filesystem.writeSaveDataParameters(slot, encoded) catch return errno.KernelError.eio.raw();
    return errno.ok;
}

const app_content_exports = [_]symbols.Export{
    .{ .name = "sceAppContentAddcontMount", .function = trace.wrap("sceAppContentAddcontMount", &success), .expect_id = "VANhIWcqYak" },
    .{ .name = "sceAppContentAddcontUnmount", .function = trace.wrap("sceAppContentAddcontUnmount", &success), .expect_id = "3rHWaV-1KC4" },
    .{ .name = "sceAppContentTemporaryDataFormat", .function = trace.wrap("sceAppContentTemporaryDataFormat", &success), .expect_id = "a5N7lAG0y2Q" },
    .{ .name = "sceAppContentTemporaryDataUnmount", .function = trace.wrap("sceAppContentTemporaryDataUnmount", &success), .expect_id = "bcolXMmp6qQ" },
    .{ .name = "sceAppContentTemporaryDataGetAvailableSpaceKb", .function = trace.wrap("sceAppContentTemporaryDataGetAvailableSpaceKb", &availableSpace), .expect_id = "SaKib2Ug0yI" },
    .{ .name = "sceAppContentDownloadDataGetAvailableSpaceKb", .function = trace.wrap("sceAppContentDownloadDataGetAvailableSpaceKb", &availableSpace), .expect_id = "Gl6w5i0JokY" },
    .{ .name = "sceAppContentAppParamGetInt", .function = trace.wrap("sceAppContentAppParamGetInt", &outputZero32), .expect_id = "99b82IKXpH4" },
};

const np_manager_exports = [_]symbols.Export{
    .{ .name = "sceNpGetAccountIdA", .function = trace.wrap("sceNpGetAccountIdA", &npGetAccountId), .expect_id = "rbknaUjpqWo" },
    .{ .name = "sceNpGetAccountCountryA", .function = trace.wrap("sceNpGetAccountCountryA", &npGetAccountCountry), .expect_id = "JT+t00a3TxA" },
    .{ .name = "sceNpGetState", .function = trace.wrap("sceNpGetState", &npGetState), .expect_id = "eQH7nWPcAgc" },
    .{ .name = "sceNpGetNpReachabilityState", .function = trace.wrap("sceNpGetNpReachabilityState", &npGetReachabilityState), .expect_id = "e-ZuhGEoeC4" },
    .{ .name = "sceNpSetNpTitleId", .function = trace.wrap("sceNpSetNpTitleId", &npSetNpTitleId), .expect_id = "Ec63y59l9tw" },
    .{ .name = "sceNpCreateAsyncRequest", .function = trace.wrap("sceNpCreateAsyncRequest", &services.npCreateAsyncRequest), .expect_id = "eiqMCt9UshI" },
    .{ .name = "sceNpPollAsync", .function = trace.wrap("sceNpPollAsync", &services.npPollAsync), .expect_id = "uqcPJLWL08M" },
    .{ .name = "sceNpAbortRequest", .function = trace.wrap("sceNpAbortRequest", &services.npAbortRequest), .expect_id = "OzKvTvg3ZYU" },
    // sceNpDeleteRequest is registered once by services_table for both kinds.
    .{ .name = "sceNpGetAccountLanguage2", .function = trace.wrap("sceNpGetAccountLanguage2", &services.npGetAccountLanguage2), .expect_id = "3Tcz5bNCfZQ" },
};

const np_universal_data_system_exports = [_]symbols.Export{
    .{ .name = "sceNpUniversalDataSystemGetMemoryStat", .function = trace.wrap("sceNpUniversalDataSystemGetMemoryStat", &npUniversalDataSystemMemoryStat), .expect_id = "su7jW3VDDb4" },
};

const remoteplay_exports = [_]symbols.Export{
    .{ .name = "sceRemoteplayInitialize", .function = trace.wrap("sceRemoteplayInitialize", &success), .expect_id = "k1SwgkMSOM8" },
    .{ .name = "sceRemoteplayGetConnectionStatus", .function = trace.wrap("sceRemoteplayGetConnectionStatus", &services.remoteplayGetConnectionStatus), .expect_id = "g3PNjYKWqnQ" },
    .{ .name = "sceRemoteplayTerminate", .function = trace.wrap("sceRemoteplayTerminate", &success), .expect_id = "BOwybKVa3Do" },
};

const mouse_exports = [_]symbols.Export{
    .{ .name = "sceMouseInit", .function = trace.wrap("sceMouseInit", &success), .expect_id = "Qs0wWulgl7U" },
    .{ .name = "sceMouseOpen", .function = trace.wrap("sceMouseOpen", &mouseOpen), .expect_id = "RaqxZIf6DvE" },
    .{ .name = "sceMouseRead", .function = trace.wrap("sceMouseRead", &mouseRead), .expect_id = "x8qnXqh-tiM" },
    .{ .name = "sceMouseClose", .function = trace.wrap("sceMouseClose", &success), .expect_id = "cAnT0Rw-IwU" },
};

// Mounting resolves a slot under the host save directory and makes it the
// title's `/savedata0`; its files are then written through the ordinary file
// API, which is how a title stores its progress.
const save_data_exports = [_]symbols.Export{
    .{ .name = "sceSaveDataSaveIcon", .function = trace.wrap("sceSaveDataSaveIcon", &saveDataSaveIcon), .expect_id = "c88Yy54Mx0w" },
    .{ .name = "sceSaveDataDelete", .function = trace.wrap("sceSaveDataDelete", &saveDataDelete), .expect_id = "S1GkePI17zQ" },
    .{ .name = "sceSaveDataInitialize3", .function = trace.wrap("sceSaveDataInitialize3", &success), .expect_id = "TywrFKCoLGY" },
    .{ .name = "sceSaveDataSetupSaveDataMemory2", .function = trace.wrap("sceSaveDataSetupSaveDataMemory2", &saveDataSetupMemory), .expect_id = "oQySEUfgXRA" },
    .{ .name = "sceSaveDataGetSaveDataMemory2", .function = trace.wrap("sceSaveDataGetSaveDataMemory2", &saveDataGetMemory), .expect_id = "QwOO7vegnV8" },
    .{ .name = "sceSaveDataSetSaveDataMemory2", .function = trace.wrap("sceSaveDataSetSaveDataMemory2", &saveDataSetMemory), .expect_id = "cduy9v4YmT4" },
    .{ .name = "sceSaveDataSyncSaveDataMemory", .function = trace.wrap("sceSaveDataSyncSaveDataMemory", &saveDataSyncMemory), .expect_id = "wiT9jeC7xPw" },
    .{ .name = "sceSaveDataCreateTransactionResource", .function = trace.wrap("sceSaveDataCreateTransactionResource", &saveDataCreateTransactionResource), .expect_id = "gjRZNnw0JPE" },
    .{ .name = "sceSaveDataDeleteTransactionResource", .function = trace.wrap("sceSaveDataDeleteTransactionResource", &success), .expect_id = "lJUQuaKqoKY" },
    .{ .name = "sceSaveDataMount3", .function = trace.wrap("sceSaveDataMount3", &saveDataMount3), .expect_id = "ZP4e7rlzOUk" },
    .{ .name = "sceSaveDataTransferringMount", .function = trace.wrap("sceSaveDataTransferringMount", &saveDataTransferringMount), .expect_id = "WAzWTZm1H+I" },
    .{ .name = "sceSaveDataPrepare", .function = trace.wrap("sceSaveDataPrepare", &saveDataTwoPointers), .expect_id = "sDCBrmc61XU" },
    .{ .name = "sceSaveDataCommit", .function = trace.wrap("sceSaveDataCommit", &saveDataOnePointer), .expect_id = "ie7qhZ4X0Cc" },
    .{ .name = "sceSaveDataUmount2", .function = trace.wrap("sceSaveDataUmount2", &saveDataUmount), .expect_id = "uW4vfTwMQVo" },
    .{ .name = "sceSaveDataDirNameSearch", .function = trace.wrap("sceSaveDataDirNameSearch", &saveDataDirNameSearch), .expect_id = "dyIhnXq-0SM" },
    .{ .name = "sceSaveDataGetParam", .function = trace.wrap("sceSaveDataGetParam", &saveDataGetParam), .expect_id = "XgvSuIdnMlw" },
    .{ .name = "sceSaveDataSetParam", .function = trace.wrap("sceSaveDataSetParam", &saveDataSetParam), .expect_id = "85zul--eGXs" },
};

const sysmodule_bootstrap_exports = [_]symbols.Export{
    .{ .name = "sceSysmoduleUnloadModule", .function = trace.wrap("sceSysmoduleUnloadModule", &success), .expect_id = "eR2bZFAAU0Q" },
    .{ .name = "sceSysmoduleIsLoaded", .function = trace.wrap("sceSysmoduleIsLoaded", &success), .expect_id = "fMP5NHUOaMk" },
};

// AGC command construction ------------------------------------------------

const AgcCommandBuffer = agc.CommandBuffer;

fn reserveAgcDwords(buffer: ?*AgcCommandBuffer, dword_count: usize) ?[*]u32 {
    if (dword_count == 0 or dword_count > std.math.maxInt(u32)) return null;
    return agc.reserveDwords(buffer, @intCast(dword_count));
}

fn pm4Header(opcode: u8, body_words: usize) u32 {
    std.debug.assert(body_words > 0 and body_words <= 0x4000);
    return (@as(u32, 3) << 30) |
        (@as(u32, @intCast(body_words - 1)) << 16) |
        (@as(u32, opcode) << 8);
}

fn writeAgcPacket(buffer: ?*AgcCommandBuffer, opcode: u8, body: []const u32) ?[*]u32 {
    if (body.len == 0) return null;
    const cursor = reserveAgcDwords(buffer, body.len + 1) orelse return null;
    cursor[0] = pm4Header(opcode, body.len);
    @memcpy(cursor[1 .. body.len + 1], body);
    return cursor;
}

fn writeExactAgcPacket(buffer: ?*AgcCommandBuffer, opcode: u8, body: []const u32) ?[*]u32 {
    if (body.len == 0) return null;
    const cursor = reserveAgcDwords(buffer, body.len + 1) orelse return null;
    cursor[0] = pm4Header(opcode, body.len);
    @memcpy(cursor[1 .. body.len + 1], body);
    return cursor;
}

fn writeAgcCustomPacket(buffer: ?*AgcCommandBuffer, code: u6, body: []const u32) ?[*]u32 {
    if (body.len == 0) return null;
    const cursor = reserveAgcDwords(buffer, body.len + 1) orelse return null;
    cursor[0] = pm4Header(gpu.pm4.nop, body.len) | (@as(u32, code) << 2);
    @memcpy(cursor[1 .. body.len + 1], body);
    return cursor;
}

// Sizes are reported in BYTES, because that is what a title adds to a cursor
// when it reserves room. Packet widths are counted in DWORDS, because that is
// what a PM4 header encodes. Every GetSize below therefore states a dword
// count taken from the writer beside it and multiplies once, at the end.

/// A no-operation of a width the caller chooses.
///
/// The width is the whole point of this command: a title uses it to pad a
/// buffer to an alignment it needs, so a fixed size would pad by the wrong
/// amount. Two dwords is the narrowest a NOP can be -- a header plus the one
/// body word its length field must describe.
fn agcCbNop(
    buffer: ?*AgcCommandBuffer,
    size_in_dwords: u32,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (size_in_dwords < 2 or size_in_dwords > 0x4000) return null;
    const cursor = reserveAgcDwords(buffer, size_in_dwords) orelse return null;
    cursor[0] = pm4Header(gpu.pm4.nop, size_in_dwords - 1);
    @memset(cursor[1..size_in_dwords], 0);
    return cursor;
}

/// Bytes `agcCbNop` will occupy for the same argument.
///
/// Zero for a width the writer refuses, so that a caller which sizes first and
/// writes second never reserves room for a command that will not appear.
fn agcCbNopGetSize(size_in_dwords: u32) callconv(abi.guest) u32 {
    if (size_in_dwords < 2 or size_in_dwords > 0x4000) return 0;
    return size_in_dwords * @sizeOf(u32);
}

/// Continues a compute queue in another buffer.
///
/// The compute form takes one argument fewer than the graphics form: there is
/// no mode selector, so the packet always carries the same fixed control bits
/// and the cache policy sits above them. Sharing the graphics writer would
/// read the target address out of the size argument.
fn agcAcbJump(
    buffer: ?*AgcCommandBuffer,
    cache_policy: u64,
    target_address: u64,
    size_in_dwords: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (target_address == 0 or target_address & 0x3 != 0) return null;
    const body = [_]u32{
        @as(u32, @truncate(target_address)) & 0xffff_fffc,
        @truncate(target_address >> 32),
        0x0f90_0000 |
            ((@as(u32, @truncate(cache_policy)) & 0x3) << 28) |
            (@as(u32, @truncate(size_in_dwords)) & 0x000f_ffff),
    };
    return writeExactAgcPacket(buffer, gpu.pm4.indirect_buffer, &body);
}

/// Four dwords: header, target low, target high, control. Both jump forms.
fn agcJumpGetSize() callconv(abi.guest) u32 {
    return 4 * @sizeOf(u32);
}

/// Returns the graphics queue to its initial register state.
///
/// CLEAR_STATE is executed: the executor drops the queue register file, so
/// leaving this as a no-operation kept stale registers alive across a reset a
/// title had explicitly asked for.
fn agcDcbResetQueue(
    buffer: ?*AgcCommandBuffer,
    _: u64,
    state: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{@as(u32, @truncate(state)) & 0xf};
    return writeExactAgcPacket(buffer, gpu.pm4.clear_state, &body);
}

/// The compute queue equivalent, which is a marker rather than CLEAR_STATE:
/// a compute queue has no context register file to drop.
fn agcAcbResetQueue(
    buffer: ?*AgcCommandBuffer,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{0};
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.dispatch_reset, &body);
}

fn agcResetQueueGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// Holds the command parser until work already issued has drained.
///
/// The executor runs one packet at a time and does not reorder, so there is
/// nothing for this to wait on and it is counted as an ignored command. That
/// is the correct execution of a barrier on a serialised parser; what matters
/// here is that the two dwords it occupies are the two dwords reserved.
fn agcStallCommandBufferParser(
    buffer: ?*AgcCommandBuffer,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{0};
    return writeExactAgcPacket(buffer, gpu.pm4.pfp_sync_me, &body);
}

fn agcStallCommandBufferParserGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// Debug scope markers. They annotate a capture and carry no GPU effect, so a
/// marker NOP is the whole command rather than a placeholder for one.
fn agcPushMarker(
    buffer: ?*AgcCommandBuffer,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{0};
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.push_marker, &body);
}

fn agcPopMarker(
    buffer: ?*AgcCommandBuffer,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{0};
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.pop_marker, &body);
}

/// Parks the queue until the named display buffer is no longer being scanned.
///
/// The executor treats this as already satisfied, which is what lets a second
/// frame be built during bring-up; the packet is written at its real width so
/// the buffer it sits in stays walkable either way.
fn agcWaitUntilSafeForRendering(
    buffer: ?*AgcCommandBuffer,
    video_out_handle: u32,
    display_buffer_index: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{ video_out_handle, display_buffer_index, 0, 0, 0, 0 };
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.wait_flip_done, &body);
}

// --- Size queries for commands whose writers are already implemented -------

/// DRAW_INDEX_2: header, index count, address low, address high, count, initiator.
fn agcDrawIndexGetSize() callconv(abi.guest) u32 {
    return 6 * @sizeOf(u32);
}

/// DISPATCH_DIRECT: header, three group counts, initiator.
fn agcDispatchGetSize() callconv(abi.guest) u32 {
    return 5 * @sizeOf(u32);
}

/// INDEX_BASE: header, address low, address high.
fn agcSetIndexBufferGetSize() callconv(abi.guest) u32 {
    return 3 * @sizeOf(u32);
}

/// INDEX_BUFFER_SIZE: header, count.
fn agcSetIndexCountGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// INDEX_TYPE: header, type.
fn agcSetIndexSizeGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// NUM_INSTANCES: header, count.
fn agcSetNumInstancesGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// Establishes, or drops, the predicate that guards later packets.
///
/// Four dwords: header, flags, address low, address high. The address is
/// sixteen-byte aligned by the packet format, so its low bits are not stored
/// and a caller that passes an unaligned one is refused rather than quietly
/// pointed somewhere else.
///
/// `op` zero turns predication off and needs no address. `op` three reads a
/// 64-bit value from memory. `condition` zero skips guarded packets when that
/// value is non-zero, one when it is zero.
fn agcDcbSetPredication(
    buffer: ?*AgcCommandBuffer,
    condition: u64,
    op: u64,
    wait_op: u64,
    address: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const operation: u32 = @as(u32, @truncate(op)) & 0x7;
    if (operation != 0 and (address == 0 or address & 0xf != 0)) return null;
    const body = [_]u32{
        ((@as(u32, @truncate(condition)) & 0x1) << 8) |
            ((@as(u32, @truncate(wait_op)) & 0x1) << 12) |
            (operation << 16),
        @as(u32, @truncate(address)) & 0xffff_fff0,
        @truncate(address >> 32),
    };
    return writeExactAgcPacket(buffer, gpu.pm4.set_predication, &body);
}

/// SET_PREDICATION: header, flags, address low, address high.
fn agcSetPredicationGetSize() callconv(abi.guest) u32 {
    return 4 * @sizeOf(u32);
}

/// Marks one already-written packet as guarded by the predicate, or clears
/// the mark.
///
/// Only type-3 commands carry this flag. Register writes and alignment words
/// are left unchanged; a reserved packet type is refused.
fn agcSetPacketPredication(packet: ?[*]u32, predication: u64) callconv(abi.guest) i32 {
    const words = packet orelse return errno.KernelError.einval.raw();
    const address = @intFromPtr(words);
    if (!kernel_memory.isGuestRangeAccessible(address, @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    const marked: u32 = if (@as(u8, @truncate(predication)) == 1) 1 else 0;
    words[0] = agcPredicatedHeader(words[0], marked) orelse return errno.KernelError.einval.raw();
    return errno.ok;
}

/// Marks every packet between two cursors.
///
/// The span is walked packet by packet rather than word by word, so the flag
/// lands on headers and never on payload that happens to look like one. A
/// span that does not divide into whole packets is refused before anything is
/// written, so a caller cannot be left with half a range marked.
fn agcSetRangePredication(
    start: ?[*]u32,
    end: ?[*]const u32,
    predication: u64,
) callconv(abi.guest) i32 {
    const first = start orelse return errno.KernelError.einval.raw();
    const last = end orelse return errno.KernelError.einval.raw();
    const from = @intFromPtr(first);
    const to = @intFromPtr(last);
    if (to < from or (to - from) % @sizeOf(u32) != 0) return errno.KernelError.einval.raw();
    const span = (to - from) / @sizeOf(u32);
    if (span == 0) return errno.ok;
    if (!kernel_memory.isGuestRangeAccessible(from, to - from)) {
        return errno.KernelError.efault.raw();
    }

    // Walk once to check the span is whole, then again to mark it.
    const words = first[0..span];
    var walker = gpu.pm4.Walker.init(words);
    while ((walker.next() catch return errno.KernelError.einval.raw()) != null) {}

    const marked: u32 = if (@as(u8, @truncate(predication)) == 1) 1 else 0;
    walker = gpu.pm4.Walker.init(words);
    while (walker.index < span) {
        const offset = walker.index;
        const packet = (walker.next() catch unreachable).?;
        words[offset] = agcPredicatedHeader(packet.header, marked).?;
    }
    return errno.ok;
}

/// The special one-word NOP has type-3 bits, but changing its low bit destroys
/// its encoding. Type-0 bit zero belongs to the register address instead.
fn agcPredicatedHeader(header: u32, marked: u32) ?u32 {
    const kind: gpu.pm4.Kind = @enumFromInt(@as(u2, @truncate(header >> 30)));
    return switch (kind) {
        .reserved => null,
        .register_write, .filler => header,
        .command => if (header == 0xffff_1000) header else (header & ~@as(u32, 1)) | marked,
    };
}
/// Moves four or eight bytes, from memory or from an immediate the packet
/// carries, into memory.
///
/// Six dwords: header, control, source low, source high, destination low,
/// destination high. The two forms differ only in how the control word spells
/// its selectors, which is why they share everything below it.
fn agcCopyData(
    buffer: ?*AgcCommandBuffer,
    destination: u64,
    destination_cache_policy: u64,
    destination_address: u64,
    source: u64,
    source_cache_policy: u64,
    source_address_or_immediate: u64,
    item_size: u64,
    write_confirm: u64,
    selectors: u32,
) ?[*]u32 {
    const body = [_]u32{
        selectors |
            ((@as(u32, @truncate(source_cache_policy)) & 0x3) << 13) |
            ((@as(u32, @truncate(item_size)) & 0x1) << 16) |
            ((@as(u32, @truncate(write_confirm)) & 0x1) << 20) |
            ((@as(u32, @truncate(destination_cache_policy)) & 0x3) << 25),
        @truncate(source_address_or_immediate),
        @truncate(source_address_or_immediate >> 32),
        @truncate(destination_address),
        @truncate(destination_address >> 32),
    };
    _ = destination;
    _ = source;
    return writeExactAgcPacket(buffer, gpu.pm4.copy_data, &body);
}

/// The graphics form. Its selectors are written shifted right by one, and the
/// bit that falls out of the source selector is parked at bit 30 -- the same
/// split SetUcRegisterDirect and WriteData use to name the parser as well as
/// the hardware destination.
fn agcDcbCopyData(
    buffer: ?*AgcCommandBuffer,
    destination: u64,
    destination_cache_policy: u64,
    destination_address: u64,
    source: u64,
    source_cache_policy: u64,
    source_address_or_immediate: u64,
    item_size: u64,
    write_confirm: u64,
) callconv(abi.guest) ?[*]u32 {
    const source_byte: u32 = @truncate(source);
    const destination_byte: u32 = @truncate(destination);
    const selectors = ((source_byte >> 1) & 0xf) |
        (((destination_byte >> 1) & 0xf) << 8) |
        ((source_byte & 0x1) << 30);
    return agcCopyData(
        buffer,
        destination,
        destination_cache_policy,
        destination_address,
        source,
        source_cache_policy,
        source_address_or_immediate,
        item_size,
        write_confirm,
        selectors,
    );
}

/// The compute form. It has no parser to choose between, so the selectors go
/// in unshifted and bit 30 is unused.
fn agcAcbCopyData(
    buffer: ?*AgcCommandBuffer,
    destination: u64,
    destination_cache_policy: u64,
    destination_address: u64,
    source: u64,
    source_cache_policy: u64,
    source_address_or_immediate: u64,
    item_size: u64,
    write_confirm: u64,
) callconv(abi.guest) ?[*]u32 {
    const selectors = (@as(u32, @truncate(source)) & 0xf) |
        ((@as(u32, @truncate(destination)) & 0xf) << 8);
    return agcCopyData(
        buffer,
        destination,
        destination_cache_policy,
        destination_address,
        source,
        source_cache_policy,
        source_address_or_immediate,
        item_size,
        write_confirm,
        selectors,
    );
}

/// Parks the command processor until someone makes this packet valid.
///
/// Two dwords: the header and one control word whose bit 31 is the valid
/// flag. A title writes the packet with the flag clear, hands the buffer to
/// something that will fill in the work behind it, and that writer sets the
/// bit when the work is there. Until then the queue re-reads this packet.
fn agcDcbRewind(
    buffer: ?*AgcCommandBuffer,
    initial_state: u64,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{(@as(u32, @truncate(initial_state)) & 0x1) << 31};
    return writeExactAgcPacket(buffer, gpu.pm4.rewind, &body);
}

// --- Workload streams ------------------------------------------------------
//
// A title groups its submissions into named streams and, within a stream,
// into numbered workloads. It registers the stream with the driver once, then
// brackets work with packets naming which workloads are running and which have
// finished. The packets are markers -- a no-operation carrying the ids -- so
// what this has to get right is the bookkeeping that decides whether a packet
// may be written at all, and the width of the one that is.

const workload_stream_record_bytes: usize = 32;
const workload_stream_min_id: u32 = 1;
const workload_stream_max_id: u32 = 31;
const workload_id_max: u32 = 63;
const workload_active_count_max: u32 = 63;
const workload_active_packet_dwords: u32 = 18;
const workload_complete_packet_dwords: u32 = 12;

const graphics_driver_error_invalid_value: i32 = @bitCast(@as(u32, 0x8a6c_0033));
const graphics_driver_error_invalid_argument: i32 = @bitCast(@as(u32, 0x8a6c_0035));

var workload_stream_lock = guest_memory.HostMutex{};
/// One bit per registered stream, and the record each one was registered with.
var workload_stream_mask: u32 = 0;
var workload_stream_records: [workload_stream_max_id + 1][workload_stream_record_bytes]u8 =
    @splat(@splat(0));

fn workloadStreamIdValid(stream_id: u32) bool {
    return stream_id >= workload_stream_min_id and stream_id <= workload_stream_max_id;
}

/// Whether a stream has been registered, taken under the lock.
fn workloadStreamRegistered(stream_id: u32) bool {
    workload_stream_lock.lock();
    defer workload_stream_lock.unlock();
    return workload_stream_mask & (@as(u32, 1) << @intCast(stream_id)) != 0;
}

/// Takes a copy of the stream record the title supplies.
///
/// The copy is what makes registering mean anything: the title's own record may
/// be reused the moment this returns, and the id has to stay claimed until it
/// is given back. Registering a stream that is already registered is refused
/// rather than replacing it, because the work already bracketed under that id
/// belongs to the first registration.
fn agcDriverRegisterWorkloadStream(stream_id: u32, stream: ?*const anyopaque) callconv(abi.guest) i32 {
    if (!workloadStreamIdValid(stream_id)) return graphics_driver_error_invalid_value;
    const record = stream orelse return graphics_driver_error_invalid_argument;
    const address = @intFromPtr(record);
    if (!accessible(address, workload_stream_record_bytes)) {
        return errno.KernelError.efault.raw();
    }

    workload_stream_lock.lock();
    defer workload_stream_lock.unlock();
    const bit = @as(u32, 1) << @intCast(stream_id);
    if (workload_stream_mask & bit != 0) return graphics_driver_error_invalid_value;

    const source: [*]const u8 = @ptrFromInt(address);
    @memcpy(&workload_stream_records[stream_id], source[0..workload_stream_record_bytes]);
    workload_stream_mask |= bit;
    return errno.ok;
}

/// Gives a stream id back.
///
/// The inverse of registering, so that an id can be reused. Nothing outside
/// this file describes it, but leaving it accepting would make the registry
/// one-way: every id a title released would stay claimed and the next
/// registration of it would be refused.
fn agcDriverUnregisterWorkloadStream(stream_id: u32) callconv(abi.guest) i32 {
    if (!workloadStreamIdValid(stream_id)) return graphics_driver_error_invalid_value;

    workload_stream_lock.lock();
    defer workload_stream_lock.unlock();
    const bit = @as(u32, 1) << @intCast(stream_id);
    if (workload_stream_mask & bit == 0) return graphics_driver_error_invalid_value;
    workload_stream_mask &= ~bit;
    @memset(&workload_stream_records[stream_id], 0);
    return errno.ok;
}

/// Writes the marker naming the workloads now running in a stream.
///
/// The ids arrive as a list and leave as a mask, so a repeated id is refused:
/// it would fold into the same bit and the packet would claim fewer workloads
/// than the caller asked for, silently. An unregistered stream is refused too,
/// which is the whole reason registering is more than a formality.
fn agcDcbSetWorkloadsActive(
    buffer: ?*AgcCommandBuffer,
    stream_id: u32,
    workload_ids: ?[*]const u32,
    workload_count: u32,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (!workloadStreamIdValid(stream_id)) return null;
    if (workload_count == 0 or workload_count > workload_active_count_max) return null;
    const ids = workload_ids orelse return null;
    if (!accessible(@intFromPtr(ids), @as(usize, workload_count) * @sizeOf(u32))) return null;

    var mask: u64 = 0;
    for (ids[0..workload_count]) |id| {
        if (id > workload_id_max) return null;
        const bit = @as(u64, 1) << @intCast(id);
        if (mask & bit != 0) return null;
        mask |= bit;
    }
    if (!workloadStreamRegistered(stream_id)) return null;

    const cursor = reserveAgcDwords(buffer, workload_active_packet_dwords) orelse return null;
    @memset(cursor[0..workload_active_packet_dwords], 0);
    cursor[0] = pm4Header(gpu.pm4.nop, workload_active_packet_dwords - 1);
    cursor[1] = stream_id;
    cursor[2] = @truncate(mask);
    cursor[3] = @truncate(mask >> 32);
    return cursor;
}

/// Writes the marker retiring one workload from a stream.
///
/// The packet carries the id and the mask with that one bit cleared, which is
/// what a reader of the buffer needs to know which workloads remain.
fn agcDcbSetWorkloadComplete(
    buffer: ?*AgcCommandBuffer,
    stream_id: u32,
    workload_id: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (!workloadStreamIdValid(stream_id)) return null;
    if (workload_id > workload_id_max) return null;
    if (!workloadStreamRegistered(stream_id)) return null;

    const cursor = reserveAgcDwords(buffer, workload_complete_packet_dwords) orelse return null;
    @memset(cursor[0..workload_complete_packet_dwords], 0);
    const remaining = ~(@as(u64, 1) << @intCast(workload_id));
    cursor[0] = pm4Header(gpu.pm4.nop, workload_complete_packet_dwords - 1);
    cursor[1] = stream_id;
    cursor[2] = workload_id;
    cursor[3] = @truncate(remaining);
    cursor[4] = @truncate(remaining >> 32);
    return cursor;
}

/// The width of the level-of-detail statistics request: header and four words.
const lod_stats_packet_dwords: u32 = 5;
/// The address field keeps no bits under a sixty-four byte boundary.
const lod_stats_buffer_alignment: u64 = 64;

/// Asks the command processor to report texture residency statistics.
///
/// A title hands over a buffer and an interval and gets back, from time to
/// time, how the mip levels its shaders sampled compare with the ones it has
/// resident -- the feedback a streaming system decides what to load from.
///
/// Every argument here is narrower in the packet than in the call, and this
/// refuses rather than truncates. The address keeps no bits under a sixty-four
/// byte boundary, so an unaligned buffer would be reported into a different
/// address than the caller named -- and, being lower, into memory belonging to
/// something else. The counts and the interval have eight bits each, so a
/// larger value would silently become a smaller one and the title would
/// believe it asked for a reporting rate it did not get.
fn agcDcbGetLodStats(
    buffer: ?*AgcCommandBuffer,
    cache_policy: u8,
    stats_buffer: ?*anyopaque,
    buffer_size_in_bytes: u32,
    reset_count: u32,
    force_reset: u8,
    report_and_reset: u8,
    reporting_interval_in_100k_clocks: u32,
) callconv(abi.guest) ?[*]u32 {
    if (cache_policy > 3) return null;
    if (force_reset > 1 or report_and_reset > 1) return null;
    if (reset_count > 0xff or reporting_interval_in_100k_clocks > 0xff) return null;

    // No buffer and no size is how a title stops the reporting it started.
    // Either one without the other names a request that cannot be carried out:
    // a size with nowhere to put it, or somewhere to put nothing.
    const address = @intFromPtr(stats_buffer);
    if ((address == 0) != (buffer_size_in_bytes == 0)) return null;
    if (address % lod_stats_buffer_alignment != 0) return null;

    const cursor = reserveAgcDwords(buffer, lod_stats_packet_dwords) orelse return null;
    cursor[0] = pm4Header(gpu.pm4.get_lod_stats, lod_stats_packet_dwords - 1);
    cursor[1] = buffer_size_in_bytes;
    cursor[2] = @as(u32, @truncate(address)) & 0xffff_ffc0;
    cursor[3] = @truncate(address >> 32);
    cursor[4] = (@as(u32, cache_policy & 0x3) << 28) |
        (@as(u32, report_and_reset & 0x1) << 19) |
        (@as(u32, force_reset & 0x1) << 18) |
        ((reset_count & 0xff) << 10) |
        ((reporting_interval_in_100k_clocks & 0xff) << 2);
    return cursor;
}

/// GET_LOD_STATS: header, size, address pair, control.
///
/// One width for every request -- the buffer and the interval are named in the
/// packet, not encoded into its length -- so unlike the widths that follow an
/// argument there is nothing here to refuse.
fn agcDcbGetLodStatsGetSize() callconv(abi.guest) u32 {
    return lod_stats_packet_dwords * @sizeOf(u32);
}

/// Bytes one wait on a memory address occupies.
///
/// The width follows the argument, because the packet does: a 32-bit wait
/// carries one word of mask and one of reference and comes to seven dwords, a
/// 64-bit wait carries two of each and comes to nine. Both forms, graphics and
/// compute, go through the same writer and so have the same widths. Zero for a
/// width the writer refuses, so a caller that sizes first never reserves room
/// for a command that will not appear.
fn agcWaitOnAddressGetSize(size: u64) callconv(abi.guest) u32 {
    return switch (size) {
        0 => 7 * @sizeOf(u32),
        1 => 9 * @sizeOf(u32),
        else => 0,
    };
}

/// REWIND: header and control word.
fn agcDcbRewindGetSize() callconv(abi.guest) u32 {
    return 2 * @sizeOf(u32);
}

/// COPY_DATA: header, control, source pair, destination pair.
fn agcCopyDataGetSize() callconv(abi.guest) u32 {
    return 6 * @sizeOf(u32);
}
/// Saves, restores or drops the context register file.
///
/// The operation is one packet followed by padding, and the padding is not
/// decoration: the library this replaces reserves a fixed span per operation
/// and a title sizes its buffer from GetSize, so the span has to match even
/// though only the first packet carries anything. The segment boundaries are
/// the ones the native helper uses -- five, eight and nine dwords for the
/// save-and-restore block, three and two around it -- because a title that
/// walks its own buffer afterwards sees those boundaries.
///
/// Pop puts its three-dword segment first, which is why the command processor
/// accepts a leading packet of either three or five dwords.
fn agcDcbContextStateOp(
    buffer: ?*AgcCommandBuffer,
    operation: u32,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    // Segment widths, in order. Pop puts its three-dword segment first, which
    // is why the command processor accepts a leading packet of three or five.
    const segments: []const u32 = switch (operation) {
        0 => &[_]u32{5},
        1 => &[_]u32{ 5, 8, 9, 3, 2 },
        2 => &[_]u32{ 3, 5, 8, 9, 2 },
        3 => &[_]u32{ 5, 8, 9, 3, 2, 5 },
        else => return null,
    };

    // The whole span is taken at once, so an arena that runs out cannot leave
    // half an operation behind for the command processor to walk into.
    const total = contextStateOpDwords(operation);
    const cursor = reserveAgcDwords(buffer, total) orelse return null;
    @memset(cursor[0..total], 0);

    var offset: usize = 0;
    for (segments, 0..) |words, index| {
        cursor[offset] = pm4Header(gpu.pm4.nop, words - 1);
        if (index == 0) {
            cursor[offset] |= @as(u32, gpu.pm4.custom.context_state) << 2;
            cursor[offset + 1] = operation;
        }
        offset += words;
    }
    return cursor;
}

/// Dwords one context-state operation occupies, including its padding.
fn contextStateOpDwords(operation: u32) u32 {
    return switch (operation) {
        0 => 5, // clear
        1, 2 => 27, // push, pop
        3 => 32, // push and clear
        else => 0,
    };
}

/// Zero for an operation the constructor refuses, so a caller that sizes
/// first never reserves room for a command that will not appear.
fn agcDcbContextStateOpGetSize(operation: u32) callconv(abi.guest) u32 {
    return contextStateOpDwords(operation) * @sizeOf(u32);
}
/// SET_*_REG_INDIRECT: header, list low, list high, control, count.
fn agcSetRegistersIndirectGetSize() callconv(abi.guest) u32 {
    return 5 * @sizeOf(u32);
}

/// Worst case for a direct register list, whose real width depends on the
/// list itself.
///
/// `agcSetRegistersDirect` emits one packet per run of consecutive register
/// offsets: a list that is one ascending run costs `count + 2` dwords, while a
/// list with no two neighbours adjacent costs three per register. A size query
/// is not given the list, so it cannot tell those apart and must answer the
/// larger one -- a caller that reserves too much wastes buffer, and a caller
/// that reserves too little corrupts it.
///
/// The argument is taken to be the register count, the position it occupies in
/// the constructor. Counts the constructor refuses are answered with zero.
fn agcSetRegistersDirectGetSize(register_count: u32) callconv(abi.guest) u32 {
    if (register_count == 0 or register_count > 0x1000) return 0;
    return register_count * 3 * @sizeOf(u32);
}

/// EVENT_WRITE, whose width depends on the event.
///
/// The timestamp-carrying events take an address and are four dwords wide;
/// every other event is two. The condition is the one `agcEventWrite` itself
/// branches on, so the two cannot drift apart, and a type that writer refuses
/// is answered with zero rather than with a width nothing will occupy.
fn agcEventWriteGetSize(event_type_raw: u64) callconv(abi.guest) u32 {
    if (event_type_raw > 0x3f) return 0;
    const event_type: u32 = @truncate(event_type_raw);
    const dwords: u32 = if ((event_type & 0x3e) == 0x38) 4 else 2;
    return dwords * @sizeOf(u32);
}

fn agcJump(
    buffer: ?*AgcCommandBuffer,
    mode: u64,
    cache_policy: u64,
    target_address: u64,
    size_in_dwords: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (target_address == 0 or target_address & 0x3 != 0) return null;

    const body = [_]u32{
        @as(u32, @truncate(target_address)) & 0xffff_fffc,
        @truncate(target_address >> 32),
        0x0f20_0000 |
            ((@as(u32, @truncate(cache_policy)) & 0x3) << 28) |
            ((@as(u32, @truncate(mode)) & 0x1) << 20) |
            (@as(u32, @truncate(size_in_dwords)) & 0x000f_ffff),
    };
    return writeExactAgcPacket(buffer, gpu.pm4.indirect_buffer, &body);
}

fn agcReleaseMem(
    buffer: ?*AgcCommandBuffer,
    action: u64,
    gcr_control: u64,
    destination: u64,
    cache_policy: u64,
    destination_address: u64,
    data_selection: u64,
    data: u64,
    gds_offset: u64,
    gds_size: u64,
    interrupt: u64,
    interrupt_context_id: u64,
) callconv(abi.guest) ?[*]u32 {
    if (destination > 1 or data_selection > 5 or gds_offset != 0 or gds_size > 2 or interrupt > 4) {
        return null;
    }
    var packet_gcr_control: u32 = @truncate(gcr_control);
    packet_gcr_control &= 0x0fff;
    if (packet_gcr_control & 0x300 == 0x100) packet_gcr_control |= 0x200;
    var packet_address = destination_address;
    var packet_data = data;
    if ((interrupt & 0x7) == 4) {
        packet_address = 0;
        packet_data = 0;
    } else if ((data_selection & 0x7) == 5) {
        packet_data = (gds_offset & 0xffff) | ((gds_size & 0xffff) << 16);
    }
    const packet_action: u32 = @as(u32, @truncate(action)) & 0x3f;
    const event_index: u32 = if (action >= 0x2f) 6 else 5;
    const body = [_]u32{
        packet_action |
            (event_index << 8) |
            (packet_gcr_control << 12) |
            ((@as(u32, @truncate(cache_policy)) & 0x3) << 25),
        ((@as(u32, @truncate(destination)) & 0x3) << 16) |
            ((@as(u32, @truncate(interrupt)) & 0x7) << 24) |
            ((@as(u32, @truncate(data_selection)) & 0x7) << 29),
        @as(u32, @truncate(packet_address)) & 0xffff_fffc,
        @truncate(packet_address >> 32),
        @truncate(packet_data),
        @truncate(packet_data >> 32),
        @as(u32, @truncate(interrupt_context_id)) & 0x07ff_ffff,
    };
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.release_mem, &body);
}

fn agcWaitRegMem(
    buffer: ?*AgcCommandBuffer,
    size: u64,
    compare_function: u64,
    operation: u64,
    cache_policy: u64,
    address: u64,
    reference: u64,
    mask: u64,
    poll_cycles: u64,
) callconv(abi.guest) ?[*]u32 {
    if (size > 1 or compare_function > 7 or operation > 4 or cache_policy > 3) return null;

    if (size == 0) {
        const body = [_]u32{
            @as(u32, @truncate(address)) & 0xffff_fffc,
            @as(u32, @truncate(address >> 32)) & 0x0003_ffff,
            @truncate(mask),
            @truncate(reference),
            0x10 |
                (@as(u32, @truncate(compare_function)) & 0x7) |
                ((@as(u32, @truncate(operation)) & 0x3) << 8) |
                ((@as(u32, @truncate(operation)) & 0xc) << 4) |
                ((@as(u32, @truncate(cache_policy)) & 0x3) << 25),
            @intCast(@min(poll_cycles >> 4, 0xffff)),
        };
        return writeAgcCustomPacket(buffer, gpu.pm4.custom.wait_mem_32, &body);
    }

    const body = [_]u32{
        @as(u32, @truncate(address)) & 0xffff_fff8,
        @as(u32, @truncate(address >> 32)) & 0x0003_ffff,
        @truncate(mask),
        @truncate(mask >> 32),
        @truncate(reference),
        @truncate(reference >> 32),
        0x10 |
            (@as(u32, @truncate(compare_function)) & 0x7) |
            ((@as(u32, @truncate(operation)) & 0x1) << 8) |
            ((@as(u32, @truncate(operation)) & 0x6) << 5) |
            ((@as(u32, @truncate(cache_policy)) & 0x3) << 25),
        @intCast(@min(poll_cycles >> 4, 0xffff)),
    };
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.wait_mem_64, &body);
}

fn agcWaitRegMemPatchAddress(command_address: u64, address: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 12)) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 0x3) != 3 or @as(u8, @truncate(header >> 8)) != gpu.pm4.nop) {
        return errno.KernelError.einval.raw();
    }
    const code: u6 = @truncate(header >> 2);
    const alignment_mask: u32 = switch (code) {
        gpu.pm4.custom.wait_mem_32 => 0xffff_fffc,
        gpu.pm4.custom.wait_mem_64 => 0xffff_fff8,
        else => return errno.KernelError.einval.raw(),
    };
    writeGuestU32(command_address + 4, @as(u32, @truncate(address)) & alignment_mask);
    writeGuestU32(command_address + 8, @as(u32, @truncate(address >> 32)) & 0x0003_ffff);
    return errno.ok;
}

fn agcAcbWaitRegMem(
    buffer: ?*AgcCommandBuffer,
    size: u64,
    compare_function: u64,
    cache_policy: u64,
    address: u64,
    reference: u64,
    mask: u64,
    poll_cycles: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcWaitRegMem(buffer, size, compare_function, 0, cache_policy, address, reference, mask, poll_cycles);
}

fn agcAcbAcquireMem(
    buffer: ?*AgcCommandBuffer,
    gcr_control: u64,
    base_address: u64,
    size_bytes: u64,
    poll_cycles: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcAcquireMem(buffer, 1, 0, gcr_control, base_address, size_bytes, poll_cycles);
}

fn agcAcbDmaData(
    buffer: ?*AgcCommandBuffer,
    destination: u64,
    destination_cache_policy: u64,
    destination_address_or_offset: u64,
    source: u64,
    source_cache_policy: u64,
    source_address_or_offset_or_immediate: u64,
    byte_count: u64,
    wait_for_previous: u64,
    write_confirm: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcDmaData(buffer, 0, destination, destination_cache_policy, destination_address_or_offset, source, source_cache_policy, source_address_or_offset_or_immediate, byte_count, wait_for_previous, write_confirm, 0);
}

fn agcEventWrite(
    buffer: ?*AgcCommandBuffer,
    event_type_raw: u64,
    address: u64,
) callconv(abi.guest) ?[*]u32 {
    if (event_type_raw > 0x3f) return null;
    const event_type: u32 = @truncate(event_type_raw);
    if ((event_type & 0x3e) == 0x38) {
        const body = [_]u32{
            0x100 | event_type,
            @as(u32, @truncate(address)) & 0xffff_fff8,
            @truncate(address >> 32),
        };
        return writeAgcPacket(buffer, gpu.pm4.event_write, &body);
    }

    const body = [_]u32{if (event_type == 7 or event_type == 15 or event_type == 16)
        0x400 | event_type
    else
        event_type};
    return writeAgcPacket(buffer, gpu.pm4.event_write, &body);
}

fn agcAcquireMem(
    buffer: ?*AgcCommandBuffer,
    engine: u64,
    cb_db_control: u64,
    gcr_control: u64,
    base_address: u64,
    size_bytes: u64,
    poll_cycles: u64,
) callconv(abi.guest) ?[*]u32 {
    const no_size = size_bytes == std.math.maxInt(u64);
    const body = [_]u32{
        ((@as(u32, @truncate(engine)) & 1) << 31) | @as(u32, @truncate(cb_db_control)),
        if (no_size) 0 else @as(u32, @truncate(size_bytes >> 8)),
        0,
        @truncate(base_address >> 8),
        0,
        @intCast(@min(poll_cycles / 40, std.math.maxInt(u32))),
        @truncate(gcr_control),
    };
    return writeAgcCustomPacket(buffer, gpu.pm4.custom.acquire_mem, &body);
}

fn agcDmaData(
    buffer: ?*AgcCommandBuffer,
    engine: u64,
    destination: u64,
    destination_cache_policy: u64,
    destination_address_or_offset: u64,
    source: u64,
    source_cache_policy: u64,
    source_address_or_offset_or_immediate: u64,
    byte_count: u64,
    wait_for_previous: u64,
    write_confirm: u64,
    block_engine: u64,
) callconv(abi.guest) ?[*]u32 {
    var source_address = source_address_or_offset_or_immediate;
    source_address = switch (source) {
        0x14 => if (engine == 1) 0x30148 else 0x30174,
        0x24 => if (engine == 1) 0x30150 else 0x3017c,
        0x64 => if (engine == 1) 0x30158 else 0x30184,
        else => source_address,
    };

    const source_u32: u32 = @truncate(source);
    const destination_u32: u32 = @truncate(destination);
    const body = [_]u32{
        (@as(u32, @truncate(engine)) & 1) |
            ((@as(u32, @truncate(source_cache_policy)) & 3) << 13) |
            ((destination_u32 & 3) << 20) |
            ((@as(u32, @truncate(destination_cache_policy)) & 3) << 25) |
            ((source_u32 & 3) << 29) |
            ((@as(u32, @truncate(block_engine)) & 1) << 31),
        @truncate(source_address),
        @truncate(source_address >> 32),
        @truncate(destination_address_or_offset),
        @truncate(destination_address_or_offset >> 32),
        (@as(u32, @truncate(byte_count)) & 0x03ff_ffff) |
            ((source_u32 & 4) << 24) |
            ((destination_u32 & 4) << 25) |
            ((source_u32 & 8) << 25) |
            ((destination_u32 & 8) << 26) |
            ((@as(u32, @truncate(wait_for_previous)) & 1) << 30) |
            ((@as(u32, @truncate(write_confirm)) & 1) << 31),
    };
    return writeAgcPacket(buffer, gpu.pm4.dma_data, &body);
}

/// Fills in the target, cache policy and length of an INDIRECT_BUFFER.
///
/// A title reserves the jump before the buffer it jumps to exists, then comes
/// back here once it does. That is why this touches three words of an existing
/// packet rather than writing one: the packet is already in the stream, and
/// everything in it that is not the target, the policy or the length was
/// decided when it was written.
///
/// What survives is not incidental. The low two bits of the address word and
/// bits 20 to 27 of the control word carry the jump mode and the fixed control
/// bits `sceAgcDcbJump` put there, so the masks below keep them and write only
/// around them.
///
/// The packet is checked whole before any of it is written -- readable, a
/// type-3 header, the right opcode and the right length -- and so are the
/// arguments, because an address with bits under the alignment or a length
/// past the field would otherwise be silently truncated into a jump that runs
/// somewhere else.
fn agcPatchIndirectBufferTarget(
    command: ?[*]u32,
    cache_policy: u64,
    target: u64,
    size_in_dwords: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) i32 {
    const words = command orelse return invalid_argument;
    const address = @intFromPtr(words);
    if (!accessible(address, 4 * @sizeOf(u32))) return errno.KernelError.efault.raw();

    const header = words[0];
    if ((header >> 30) & 3 != 3 or
        @as(u8, @truncate(header >> 8)) != gpu.pm4.indirect_buffer or
        (header >> 16) & 0x3fff != 2)
    {
        return graphics_error_invalid_packet;
    }

    // The address field has no room for the low two bits, and the length field
    // is twenty bits wide. Truncating either would leave a jump that reads as
    // valid and goes somewhere the caller never named.
    if (target & 0x3 != 0) return invalid_argument;
    if (size_in_dwords > 0x000f_ffff) return invalid_argument;

    words[1] = (words[1] & 0x3) | (@as(u32, @truncate(target)) & 0xffff_fffc);
    words[2] = @truncate(target >> 32);
    words[3] = (words[3] & 0xcff0_0000) |
        ((@as(u32, @truncate(cache_policy)) & 0x3) << 28) |
        (@as(u32, @truncate(size_in_dwords)) & 0x000f_ffff);
    return errno.ok;
}

fn agcDmaDataPatchDestination(command_address: u64, address: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 24)) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 3) != 3 or @as(u8, @truncate(header >> 8)) != gpu.pm4.dma_data) {
        return errno.KernelError.einval.raw();
    }
    writeGuestU32(command_address + 16, @truncate(address));
    writeGuestU32(command_address + 20, @truncate(address >> 32));
    return errno.ok;
}

fn agcDmaDataPatchSource(command_address: u64, address: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 16)) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 3) != 3 or @as(u8, @truncate(header >> 8)) != gpu.pm4.dma_data) {
        return errno.KernelError.einval.raw();
    }
    writeGuestU32(command_address + 8, @truncate(address));
    writeGuestU32(command_address + 12, @truncate(address >> 32));
    return errno.ok;
}

fn agcGetDataPacketPayloadAddress(
    out_address: ?*u64,
    command_address: u64,
    payload_type: i32,
) callconv(abi.guest) i32 {
    const output = out_address orelse return errno.KernelError.einval.raw();
    if (command_address == 0 or
        !kernel_memory.isGuestRangeAccessible(@intFromPtr(output), @sizeOf(u64)) or
        !kernel_memory.isGuestRangeAccessible(command_address, @sizeOf(u32)))
    {
        return errno.KernelError.efault.raw();
    }

    if (payload_type != 0) {
        output.* = command_address + 2 * @sizeOf(u32);
        return errno.ok;
    }

    const header = readGuestU32(command_address);
    // The maximal type-3 count represents a packet with no separately
    // addressable payload. Every ordinary packet exposes its first body word.
    output.* = if (header & 0x3fff_0000 == 0x3fff_0000)
        0
    else
        command_address + @sizeOf(u32);
    return errno.ok;
}

fn agcReleaseMemPatchAddress(command_address: u64, address: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 20)) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    const opcode: u8 = @truncate(header >> 8);
    if (((header >> 30) & 3) != 3) return errno.KernelError.einval.raw();

    if (opcode == gpu.pm4.nop and
        @as(u6, @truncate(header >> 2)) == gpu.pm4.custom.release_mem)
    {
        writeGuestU32(command_address + 12, @truncate(address));
        writeGuestU32(command_address + 16, @truncate(address >> 32));
        return errno.ok;
    }
    if (opcode == gpu.pm4.release_mem) {
        writeGuestU32(command_address + 12, @truncate(address));
        writeGuestU32(command_address + 16, @truncate(address >> 32));
        return errno.ok;
    }
    return errno.KernelError.einval.raw();
}

fn agcDispatch(
    buffer: ?*AgcCommandBuffer,
    group_x: u32,
    group_y: u32,
    group_z: u32,
    modifier: u32,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{ group_x, group_y, group_z, (modifier & 0xa038) | 0x41 };
    return writeAgcPacket(buffer, gpu.pm4.dispatch_direct, &body);
}

fn agcSetFlip(
    buffer: ?*AgcCommandBuffer,
    video_out_handle: u32,
    display_buffer_index: i32,
    flip_mode: u32,
    flip_argument: i64,
) callconv(abi.guest) ?[*]u32 {
    const raw_argument: u64 = @bitCast(flip_argument);
    const flip = gpu.state.Flip{
        .video_out_handle = video_out_handle,
        .display_buffer_index = display_buffer_index,
        .mode = flip_mode,
        .argument = flip_argument,
    };
    const body = [_]u32{
        flip.video_out_handle,
        @bitCast(flip.display_buffer_index),
        flip.mode,
        @truncate(raw_argument),
        @truncate(raw_argument >> 32),
    };
    const command = writeAgcCustomPacket(buffer, gpu.pm4.custom.flip, &body) orelse return null;
    var stream_address: u64 = 0;
    var stream_word_count: u32 = 0;
    if (buffer) |command_buffer| {
        if (command_buffer.bottom) |bottom| {
            if (command_buffer.cursor_up) |cursor| {
                const bottom_address = @intFromPtr(bottom);
                const cursor_address = @intFromPtr(cursor);
                if (cursor_address >= bottom_address) {
                    const words = (cursor_address - bottom_address) / @sizeOf(u32);
                    if (words <= std.math.maxInt(u32)) {
                        stream_address = bottom_address;
                        stream_word_count = @intCast(words);
                    }
                }
            }
        }
    }
    agc_submit.noteConstructedFlip(
        @intFromPtr(command),
        stream_address,
        stream_word_count,
        flip,
    );
    return command;
}

fn agcDrawIndex(
    buffer: ?*AgcCommandBuffer,
    index_count: u32,
    index_address: u64,
    modifier: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (index_address == 0 or index_address & 1 != 0) return null;
    const initiator: u32 = if (modifier & (@as(u64, 1) << 32) != 0)
        0
    else
        @as(u32, @truncate(modifier >> 3)) & 0x20;
    const body = [_]u32{
        if (index_count == 0) 1 else index_count,
        @truncate(index_address),
        @truncate(index_address >> 32),
        index_count,
        initiator,
    };
    return writeAgcPacket(buffer, gpu.pm4.draw_index_2, &body);
}

fn agcDrawIndexAuto(
    buffer: ?*AgcCommandBuffer,
    index_count: u32,
    modifier: u64,
) callconv(abi.guest) ?[*]u32 {
    const cursor = reserveAgcDwords(buffer, 3) orelse return null;
    const initiator: u32 = if (modifier & (@as(u64, 1) << 32) != 0)
        0
    else
        @as(u32, @truncate(modifier >> 3)) & 0x20;
    cursor[0] = pm4Header(gpu.pm4.draw_index_auto, 2);
    cursor[1] = index_count;
    cursor[2] = initiator | 0x2;
    return cursor;
}

fn agcDrawIndexAutoGetSize() callconv(abi.guest) u32 {
    return 3 * @sizeOf(u32);
}

fn agcSetIndexBuffer(
    buffer: ?*AgcCommandBuffer,
    index_address: u64,
) callconv(abi.guest) ?[*]u32 {
    if (index_address & 1 != 0) return null;
    const body = [_]u32{ @truncate(index_address), @truncate(index_address >> 32) };
    return writeExactAgcPacket(buffer, gpu.pm4.index_base, &body);
}

fn agcSetIndexCount(
    buffer: ?*AgcCommandBuffer,
    index_count: u32,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{index_count};
    return writeExactAgcPacket(buffer, gpu.pm4.index_buffer_size, &body);
}

fn agcDrawIndexOffset(
    buffer: ?*AgcCommandBuffer,
    index_offset: u32,
    index_count: u32,
    modifier: u64,
) callconv(abi.guest) ?[*]u32 {
    const initiator: u32 = if (modifier & (@as(u64, 1) << 32) != 0)
        0
    else
        @as(u32, @truncate(modifier >> 3)) & 0x20;
    const body = [_]u32{
        if (index_count == 0) 1 else index_count,
        index_offset,
        index_count,
        initiator,
    };
    return writeExactAgcPacket(buffer, gpu.pm4.draw_index_offset_2, &body);
}

fn agcDrawIndexOffsetGetSize() callconv(abi.guest) u32 {
    return 5 * @sizeOf(u32);
}

fn agcSetIndexTypeIndexed(
    buffer: ?*AgcCommandBuffer,
    index_size: u32,
    cache_policy: u32,
    index_swap: u32,
) callconv(abi.guest) ?[*]u32 {
    if (index_size > 2 or cache_policy > 3 or index_swap > 1) return null;
    const body = [_]u32{
        0x2000_0243,
        0x400 | (index_size & 3) | ((cache_policy & 3) << 6) | ((index_swap & 1) << 14),
    };
    return writeExactAgcPacket(buffer, gpu.pm4.set_uconfig_reg_index, &body);
}

fn agcSetNumInstances(
    buffer: ?*AgcCommandBuffer,
    instance_count: u32,
    _: u64,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    const body = [_]u32{instance_count};
    return writeAgcPacket(buffer, gpu.pm4.num_instances, &body);
}

fn agcSetBaseIndirectArgs(
    buffer: ?*AgcCommandBuffer,
    shader_type: u32,
    address: u64,
) callconv(abi.guest) ?[*]u32 {
    return agc.setBaseIndirectArgs(@ptrCast(buffer), shader_type, address);
}

fn agcDrawIndirect(
    buffer: ?*AgcCommandBuffer,
    data_offset: u32,
    modifier: u64,
) callconv(abi.guest) ?[*]u32 {
    return agc.drawIndirect(@ptrCast(buffer), data_offset, modifier);
}

fn agcDrawIndexIndirect(
    buffer: ?*AgcCommandBuffer,
    data_offset: u32,
    modifier: u64,
) callconv(abi.guest) ?[*]u32 {
    return agc.drawIndexIndirect(@ptrCast(buffer), data_offset, modifier);
}

fn agcSetIndexSize(
    buffer: ?*AgcCommandBuffer,
    index_size: u32,
    cache_policy: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (cache_policy != 0 or index_size > 2) return null;
    const body = [_]u32{index_size};
    return writeAgcPacket(buffer, gpu.pm4.index_type, &body);
}

fn agcSetRegistersIndirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    opcode: u8,
) ?[*]u32 {
    const body = [_]u32{
        @as(u32, @truncate(registers_address)) & 0xffff_fffc,
        @truncate(registers_address >> 32),
        0x8000_0000,
        register_count & 0x3fff,
    };
    return writeAgcPacket(buffer, opcode, &body);
}

const graphics_error_invalid_packet: i32 = @bitCast(@as(u32, 0x8a6c_000c));

fn agcWriteDataPatchSetAddressOrOffset(command_address: u64, address_or_offset: u64) callconv(abi.guest) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 4 * @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (header >> 30 != 3 or @as(u8, @truncate(header >> 8)) != gpu.pm4.write_data or
        ((header >> 16) & 0x3fff) < 2)
    {
        return graphics_error_invalid_packet;
    }
    writeGuestU32(command_address + 2 * @sizeOf(u32), @truncate(address_or_offset));
    writeGuestU32(command_address + 3 * @sizeOf(u32), @truncate(address_or_offset >> 32));
    return errno.ok;
}

fn agcRegIndirectPatchSetAddress(command_address: u64, registers_address: u64, opcode: u8) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 3 * @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 3) != 3 or @as(u8, @truncate(header >> 8)) != opcode) {
        return graphics_error_invalid_packet;
    }
    const old_low = readGuestU32(command_address + @sizeOf(u32));
    writeGuestU32(
        command_address + @sizeOf(u32),
        (old_low & 0x3) | (@as(u32, @truncate(registers_address)) & 0xffff_fffc),
    );
    writeGuestU32(command_address + 2 * @sizeOf(u32), @truncate(registers_address >> 32));
    return errno.ok;
}

fn agcRegIndirectPatchSetNumRegisters(command_address: u64, register_count: u32, opcode: u8) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 5 * @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 3) != 3 or @as(u8, @truncate(header >> 8)) != opcode) {
        return graphics_error_invalid_packet;
    }
    const old_count = readGuestU32(command_address + 4 * @sizeOf(u32));
    writeGuestU32(
        command_address + 4 * @sizeOf(u32),
        (old_count & ~@as(u32, 0x3fff)) | (register_count & 0x3fff),
    );
    return errno.ok;
}

fn agcRegIndirectPatchAddRegisters(command_address: u64, register_count: u32, opcode: u8) i32 {
    if (!kernel_memory.isGuestRangeAccessible(command_address, 5 * @sizeOf(u32))) {
        return errno.KernelError.efault.raw();
    }
    const header = readGuestU32(command_address);
    if (((header >> 30) & 3) != 3 or @as(u8, @truncate(header >> 8)) != opcode) {
        return graphics_error_invalid_packet;
    }
    const old_count = readGuestU32(command_address + 4 * @sizeOf(u32));
    const new_count = ((old_count & 0x3fff) +% register_count) & 0x3fff;
    writeGuestU32(
        command_address + 4 * @sizeOf(u32),
        (old_count & ~@as(u32, 0x3fff)) | new_count,
    );
    if (opcode == gpu.pm4.set_sh_reg_indirect and
        trace.announces("sceAgcDcbSetShRegistersIndirect"))
    {
        traceIndirectShaderPrograms(command_address, new_count);
    }
    return errno.ok;
}

/// AGC builds indirect lists incrementally.  When call tracing is enabled,
/// report the program registers visible after each patch so a missing shader
/// can be distinguished from a command-processor decode error without dumping
/// thousands of unrelated state pairs.
fn traceIndirectShaderPrograms(command_address: u64, register_count: u32) void {
    const low = readGuestU32(command_address + @sizeOf(u32)) & 0xffff_fffc;
    const high = readGuestU32(command_address + 2 * @sizeOf(u32));
    const registers_address = (@as(u64, high) << 32) | low;
    const byte_count = @as(usize, register_count) * @sizeOf(ShaderRegister);
    if (register_count == 0 or registers_address == 0 or !accessible(registers_address, byte_count)) return;

    const registers: [*]const ShaderRegister = @ptrFromInt(registers_address);
    var found = false;
    for (registers[0..register_count], 0..) |entry, index| {
        if (entry.offset == std.math.maxInt(u32)) continue;
        var offset = entry.offset & ~@as(u32, 0x7000_0000);
        if (offset >= gpu.pm4.RegisterSpace.shader.base()) {
            offset -%= gpu.pm4.RegisterSpace.shader.base();
        }
        const is_program_word = switch (offset) {
            0x008, 0x009, 0x048, 0x049, 0x088, 0x089, 0x0c8, 0x0c9, 0x108, 0x109, 0x20c, 0x20d => true,
            else => false,
        };
        if (!is_program_word) continue;
        if (!found) {
            std.debug.print(
                "[agc sh indirect] cmd=0x{x} list=0x{x} count={d}\n",
                .{ command_address, registers_address, register_count },
            );
            found = true;
        }
        std.debug.print(
            "  sh[{d}] raw=0x{x} offset=0x{x} value=0x{x}\n",
            .{ index, entry.offset, offset, entry.value },
        );
    }
}

fn agcSetCxRegIndirectPatchSetAddress(command_address: u64, registers_address: u64) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetAddress(command_address, registers_address, gpu.pm4.set_context_reg_indirect);
}

fn agcSetShRegIndirectPatchSetAddress(command_address: u64, registers_address: u64) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetAddress(command_address, registers_address, gpu.pm4.set_sh_reg_indirect);
}

fn agcSetUcRegIndirectPatchSetAddress(command_address: u64, registers_address: u64) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetAddress(command_address, registers_address, gpu.pm4.set_uconfig_reg_indirect);
}

fn agcSetCxRegIndirectPatchSetNumRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetNumRegisters(command_address, register_count, gpu.pm4.set_context_reg_indirect);
}

fn agcSetShRegIndirectPatchSetNumRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetNumRegisters(command_address, register_count, gpu.pm4.set_sh_reg_indirect);
}

fn agcSetUcRegIndirectPatchSetNumRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchSetNumRegisters(command_address, register_count, gpu.pm4.set_uconfig_reg_indirect);
}

fn agcSetCxRegIndirectPatchAddRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchAddRegisters(command_address, register_count, gpu.pm4.set_context_reg_indirect);
}

fn agcSetShRegIndirectPatchAddRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchAddRegisters(command_address, register_count, gpu.pm4.set_sh_reg_indirect);
}

fn agcSetUcRegIndirectPatchAddRegisters(command_address: u64, register_count: u32) callconv(abi.guest) i32 {
    return agcRegIndirectPatchAddRegisters(command_address, register_count, gpu.pm4.set_uconfig_reg_indirect);
}

fn agcSetCxRegistersIndirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcSetRegistersIndirect(buffer, registers_address, register_count, gpu.pm4.set_context_reg_indirect);
}

fn agcSetShRegistersIndirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcSetRegistersIndirect(buffer, registers_address, register_count, gpu.pm4.set_sh_reg_indirect);
}

fn agcSetUcRegistersIndirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcSetRegistersIndirect(buffer, registers_address, register_count, gpu.pm4.set_uconfig_reg_indirect);
}

fn agcSetShRegisterRangeDirect(
    buffer: ?*AgcCommandBuffer,
    first_register: u32,
    values_address: u64,
    value_count: u32,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    if (value_count == 0 or value_count > 0x3fff) return null;
    const byte_count = @as(usize, value_count) * @sizeOf(u32);
    if (values_address != 0 and
        (values_address & (@alignOf(u32) - 1) != 0 or !accessible(values_address, byte_count))) return null;

    const total_dwords = @as(usize, value_count) + 2;
    const cursor = reserveAgcDwords(buffer, total_dwords) orelse return null;
    cursor[0] = pm4Header(gpu.pm4.set_sh_reg, @as(usize, value_count) + 1);
    cursor[1] = first_register & 0xffff;
    if (values_address == 0) {
        @memset(cursor[2..total_dwords], 0);
    } else {
        const values: [*]const u32 = @ptrFromInt(values_address);
        @memcpy(cursor[2..total_dwords], values[0..value_count]);
    }
    return cursor;
}

fn agcSetShRegisterRangeDirectGetSize(value_count: u32) callconv(abi.guest) u32 {
    if (value_count == 0 or value_count > 0x3fff) return 0;
    return (value_count + 2) * @sizeOf(u32);
}

fn agcSetRegistersDirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    opcode: u8,
) ?[*]u32 {
    if (register_count == 0 or register_count > 0x1000 or registers_address == 0) return null;
    const byte_count = std.math.mul(
        usize,
        @as(usize, register_count),
        @sizeOf(agc_register_defaults.ShaderRegister),
    ) catch return null;
    if (registers_address & (@alignOf(agc_register_defaults.ShaderRegister) - 1) != 0 or
        !accessible(registers_address, byte_count)) return null;

    // Snapshot the volatile list before advancing the command cursor. Besides
    // matching the retail API, this keeps an aliased source from being
    // overwritten while several register runs are emitted.
    var local: [0x1000]agc_register_defaults.ShaderRegister = undefined;
    const registers: [*]const agc_register_defaults.ShaderRegister = @ptrFromInt(registers_address);
    @memcpy(local[0..register_count], registers[0..register_count]);

    var first_command: ?[*]u32 = null;
    var run_start: usize = 0;
    while (run_start < register_count) {
        var run_end = run_start + 1;
        while (run_end < register_count and
            local[run_end].offset == local[run_end - 1].offset +% 1) : (run_end += 1)
        {}

        const run_count = run_end - run_start;
        const total_dwords = run_count + 2;
        const cursor = reserveAgcDwords(buffer, total_dwords) orelse return first_command;
        if (first_command == null) first_command = cursor;
        cursor[0] = pm4Header(opcode, run_count + 1);
        cursor[1] = local[run_start].offset & 0xffff;
        for (local[run_start..run_end], 0..) |entry, index| cursor[index + 2] = entry.value;
        run_start = run_end;
    }
    return first_command;
}

fn agcSetShRegistersDirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcSetRegistersDirect(buffer, registers_address, register_count, gpu.pm4.set_sh_reg);
}

fn agcSetUcRegistersDirect(
    buffer: ?*AgcCommandBuffer,
    registers_address: u64,
    register_count: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(abi.guest) ?[*]u32 {
    return agcSetRegistersDirect(buffer, registers_address, register_count, gpu.pm4.set_uconfig_reg);
}

fn agcPatch(_: u64, _: u64, _: u64, _: u64, _: u64, _: u64) callconv(abi.guest) i32 {
    return errno.ok;
}

pub export var adaptive_agc_suspend_pause: bool = true;
pub export var agc_suspend_progress_yields: u64 = 0;
pub export var agc_suspend_idle_sleeps: u64 = 0;
threadlocal var last_agc_suspend_progress: u64 = 0;

/// Drain submitted work and yield to other guest threads. Retain the timed
/// idle backoff for native-driver polling without further queue progress.
fn agcSuspendPoint() callconv(abi.guest) i32 {
    if (kernel_runtime.guestStopRequested()) {
        kernel_threading.scePthreadExit(null);
    }
    // Pump deferred ring tails and soft-unblock WAIT_REG_MEM so the driver
    // sees GPU "progress" between frames. Without this the title can park
    // mid-encode after ACQUIRE_MEM while SuspendPoint spins on a stale view.
    kernel_ioctl.drainPendingTailsPublic();
    const generation = agc_submit.pumpQueues();
    const progressed = generation != last_agc_suspend_progress;
    last_agc_suspend_progress = generation;
    if (@atomicLoad(bool, &adaptive_agc_suspend_pause, .monotonic) and progressed) {
        // Submissions have already advanced since this producer's last suspend.
        // Yield to other guest threads without adding an unconditional timer.
        _ = @atomicRmw(u64, &agc_suspend_progress_yields, .Add, 1, .monotonic);
        kernel_threading.scePthreadYield();
    } else {
        // Repeated idle polls still sleep; they must not consume a CPU core.
        _ = @atomicRmw(u64, &agc_suspend_idle_sleeps, .Add, 1, .monotonic);
        _ = kernel_threading.sceKernelUsleep(1_000);
    }
    return errno.ok;
}

fn agcGetSize(_: u64) callconv(abi.guest) u32 {
    return 64;
}

fn agcGetRegisterDefaults(version: u32) callconv(abi.guest) *anyopaque {
    return agc_register_defaults.get(version, false);
}

fn agcGetRegisterDefaultsInternal(version: u32) callconv(abi.guest) *anyopaque {
    return agc_register_defaults.get(version, true);
}

const shader_file_header: u32 = 0x3433_3231;
const shader_version: u32 = 0x18;
const shader_structure_size: usize = 0x60;
const shader_user_data_offset: usize = 0x08;
const shader_code_offset: usize = 0x10;
const shader_cx_registers_offset: usize = 0x18;
const shader_sh_registers_offset: usize = 0x20;
const shader_specials_offset: usize = 0x28;
const shader_input_semantics_offset: usize = 0x30;
const shader_output_semantics_offset: usize = 0x38;
const shader_type_offset: usize = 0x5a;
const shader_sh_register_count_offset: usize = 0x5c;

const ShaderRegister = extern struct {
    offset: u32,
    value: u32,
};

fn accessible(address: u64, length: usize) bool {
    return kernel_memory.isGuestRangeAccessible(address, length);
}

fn relocateShaderPointer(field_address: u64) bool {
    if (!accessible(field_address, @sizeOf(u64))) return false;
    const value = readGuestU64(field_address);
    if (value != 0) writeGuestU64(field_address, value +% field_address);
    return true;
}

// Prospero ShaderBinaryType: Cs=0 Ps=1 Gs=2 Hs=3 GsFront=4 HsFront=5 GsBack=6 HsBack=7 Fs=8.
// Front halves and fetch shaders publish no program PGM pair; fuse writes the
// front code address into the fused back-half SH table (ES or LS bank).
fn shaderProgramRegisters(shader_type: u8) ?struct { low: u32, high: u32 } {
    return switch (shader_type) {
        0 => .{ .low = 0x20c, .high = 0x20d }, // compute
        1 => .{ .low = 0x008, .high = 0x009 }, // pixel
        2 => .{ .low = 0x0c8, .high = 0x0c9 }, // GS / NGG export (ES bank)
        3 => .{ .low = 0x148, .high = 0x149 }, // HS (LS bank)
        6 => .{ .low = 0x088, .high = 0x089 }, // GS back half
        7 => .{ .low = 0x108, .high = 0x109 }, // HS back half
        else => null, // 4 GsFront, 5 HsFront, 8 Fs: no PGM pair here
    };
}

fn isShaderFrontOrFetch(shader_type: u8) bool {
    return shader_type == 4 or shader_type == 5 or shader_type == 8;
}

fn isFusableShaderPair(front_type: u8, back_type: u8) bool {
    return (front_type == 4 and back_type == 6) or (front_type == 5 and back_type == 7);
}

fn findShaderRegister(registers: [*]align(1) ShaderRegister, count: u8, offset: u32, occurrence: u32) ?*align(1) ShaderRegister {
    var seen: u32 = 0;
    for (registers[0..count]) |*entry| {
        if (entry.offset != offset) continue;
        if (seen == occurrence) return entry;
        seen += 1;
    }
    return null;
}

fn patchShaderRegisterAddress(registers: [*]align(1) ShaderRegister, count: u8, lo_offset: u32, address: u64) void {
    const low = findShaderRegister(registers, count, lo_offset, 0) orelse return;
    const high = findShaderRegister(registers, count, lo_offset + 1, 0) orelse return;
    low.value = @truncate(address >> 8);
    high.value = (high.value & 0xffff_ff00) | @as(u32, @truncate(address >> 40));
}

fn patchShaderProgram(header_address: u64, code_address: u64) ?u64 {
    if (!accessible(header_address, shader_structure_size)) return null;
    const bytes: [*]u8 = @ptrFromInt(header_address);
    const shader_type = bytes[shader_type_offset];
    // Front halves publish their program address when they are fused with the
    // back half. Fetch shaders likewise have no SH program pair in this table.
    const wanted = shaderProgramRegisters(shader_type) orelse
        return if (isShaderFrontOrFetch(shader_type)) code_address else null;
    const count = bytes[shader_sh_register_count_offset];
    const registers_address = readGuestU64(header_address + shader_sh_registers_offset);
    if (registers_address == 0 or !accessible(registers_address, @as(usize, count) * @sizeOf(ShaderRegister))) {
        return null;
    }

    const registers: [*]align(1) ShaderRegister = @ptrFromInt(registers_address);
    var low: ?*align(1) ShaderRegister = null;
    var high: ?*align(1) ShaderRegister = null;
    for (registers[0..count]) |*entry| {
        if (entry.offset == wanted.low) low = entry;
        if (entry.offset == wanted.high) high = entry;
    }
    if (low == null or high == null) return null;

    const shader_offset = (@as(u64, low.?.value) << 8) | (@as(u64, high.?.value & 0xff) << 40);
    const program_address = code_address +% shader_offset;
    low.?.value = @truncate(program_address >> 8);
    high.?.value = (high.?.value & 0xffff_ff00) | @as(u32, @truncate(program_address >> 40));
    return program_address;
}

fn agcCreateShader(
    output: ?*?*anyopaque,
    header: ?*anyopaque,
    code: ?*const volatile anyopaque,
) callconv(abi.guest) i32 {
    const header_pointer = header orelse return invalid_argument;
    const code_pointer = code orelse return invalid_argument;
    const header_address = @intFromPtr(header_pointer);
    const code_address = @intFromPtr(code_pointer);
    if (!accessible(header_address, shader_structure_size)) return errno.KernelError.efault.raw();

    // Shader archives also pack headers at odd byte offsets. The file format
    // supplies relative offsets, not native pointer alignment guarantees.
    if (readGuestU32(header_address) != shader_file_header or readGuestU32(header_address + 4) != shader_version) {
        return invalid_argument;
    }
    const pointer_fields = [_]usize{
        shader_cx_registers_offset,
        shader_sh_registers_offset,
        shader_user_data_offset,
        shader_specials_offset,
        shader_input_semantics_offset,
        shader_output_semantics_offset,
    };
    for (pointer_fields) |offset| {
        if (!relocateShaderPointer(header_address + offset)) return errno.KernelError.efault.raw();
    }
    writeGuestU64(header_address + shader_code_offset, code_address);

    const user_data_address = readGuestU64(header_address + shader_user_data_offset);
    if (user_data_address != 0) {
        for ([_]usize{ 0, 8, 16, 24, 32 }) |offset| {
            if (!relocateShaderPointer(user_data_address + offset)) return errno.KernelError.efault.raw();
        }
    }
    const program_address = patchShaderProgram(header_address, code_address) orelse return invalid_argument;
    // Prefer the front-half header for registry lookups: fused Gs/Hs headers
    // clear user_data, while the export program still runs front code and the
    // attribute / SRT tables live on the front half.
    _ = agc_shader_registry.record(code_address, header_address);
    if (program_address != code_address) _ = agc_shader_registry.record(program_address, header_address);
    if (output) |destination| destination.* = header_pointer;
    return errno.ok;
}

const shader_special_vgt_stages_offset: usize = 0x08;
const spi_shader_pgm_chksum_gs: u32 = 0x80;
const spi_shader_pgm_chksum_hs: u32 = 0x100;
const spi_shader_pgm_rsrc1_gs: u32 = 0x8a;
const spi_shader_pgm_rsrc2_gs: u32 = 0x8b;
const spi_shader_pgm_rsrc1_hs: u32 = 0x10a;
const spi_shader_pgm_rsrc2_hs: u32 = 0x10b;
const spi_shader_pgm_lo_es: u32 = 0x0c8;
const spi_shader_pgm_lo_ls: u32 = 0x148;
const fused_shader_scratch_align: u64 = 4;
const graphics_error_invalid_shader_halves: i32 = @bitCast(@as(u32, 0x8a6c_0008));

const SizeAlign = extern struct {
    size: u64,
    align_bytes: u64,
};

fn agcGetFusedShaderSize(
    destination: ?*SizeAlign,
    front: ?*const anyopaque,
    back: ?*const anyopaque,
) callconv(abi.guest) i32 {
    const out = destination orelse return invalid_argument;
    const front_address = @intFromPtr(front orelse return invalid_argument);
    const back_address = @intFromPtr(back orelse return invalid_argument);
    if (!accessible(front_address, shader_structure_size) or !accessible(back_address, shader_structure_size)) {
        return errno.KernelError.efault.raw();
    }
    const front_bytes: [*]const u8 = @ptrFromInt(front_address);
    const back_bytes: [*]const u8 = @ptrFromInt(back_address);
    if (!isFusableShaderPair(front_bytes[shader_type_offset], back_bytes[shader_type_offset])) {
        return graphics_error_invalid_shader_halves;
    }
    const register_count = back_bytes[shader_sh_register_count_offset];
    out.* = .{
        .size = @as(u64, register_count) * @sizeOf(ShaderRegister),
        .align_bytes = fused_shader_scratch_align,
    };
    return errno.ok;
}

/// Raises `destination`'s field to whichever half asks for more of it.
///
/// The fused shader runs both halves, so every resource field has to satisfy
/// the hungrier one. Only the named bits move: the rest of the word carries
/// float mode, rounding, priority and the debug flags, and a half that asked
/// for more registers has no business changing those.
fn mergeMaxShaderField(
    destination: *align(1) ShaderRegister,
    source: *align(1) const ShaderRegister,
    shift: u5,
    mask: u32,
) void {
    const in_destination = (destination.value >> shift) & mask;
    const in_source = (source.value >> shift) & mask;
    const wanted = @max(in_destination, in_source);
    destination.value = (destination.value & ~(mask << shift)) | (wanted << shift);
}

/// Joins a front and a back shader half into the single object a draw binds.
///
/// `recompute_shared_vgprs` is the whole difference between the two exports
/// that reach this. The newer one reallocates the shared VGPR block from the
/// two halves' totals and hands back an object with no user data, because it
/// expects the caller to supply its own. The older one takes whichever half
/// already asked for more shared VGPRs and keeps the front half's user data, so
/// an object fused by it can still be drawn on its own. A title picks one or
/// the other and depends on which it got; aliasing them would leave the newer
/// callers with a shared VGPR count computed for a different allocation and the
/// older ones with no user data at all.
fn fuseShaderHalves(
    fused: ?*anyopaque,
    front: ?*const anyopaque,
    back: ?*const anyopaque,
    scratch: ?*anyopaque,
    recompute_shared_vgprs: bool,
) i32 {
    const fused_address = @intFromPtr(fused orelse return invalid_argument);
    const front_address = @intFromPtr(front orelse return invalid_argument);
    const back_address = @intFromPtr(back orelse return invalid_argument);
    if (!accessible(fused_address, shader_structure_size) or
        !accessible(front_address, shader_structure_size) or
        !accessible(back_address, shader_structure_size))
    {
        return errno.KernelError.efault.raw();
    }

    const front_bytes: [*]const u8 = @ptrFromInt(front_address);
    const back_bytes: [*]const u8 = @ptrFromInt(back_address);
    const front_type = front_bytes[shader_type_offset];
    const back_type = back_bytes[shader_type_offset];
    if (!isFusableShaderPair(front_type, back_type)) return graphics_error_invalid_shader_halves;

    const is_geometry = front_type == 4;

    // The wave size lives in VGT_SHADER_STAGES_EN, one bit per stage: 22 for
    // the geometry pair, 21 for the hull pair. Two halves compiled for
    // different wave sizes share registers that mean different things, so the
    // pair is refused rather than fused into something neither half expects.
    const front_specials = readGuestU64(front_address + shader_specials_offset);
    const back_specials = readGuestU64(back_address + shader_specials_offset);
    if (front_specials != 0 and back_specials != 0) {
        if (!accessible(front_specials + shader_special_vgt_stages_offset + 4, 4) or
            !accessible(back_specials + shader_special_vgt_stages_offset + 4, 4))
        {
            return errno.KernelError.efault.raw();
        }
        const front_stages = readGuestU32(front_specials + shader_special_vgt_stages_offset + 4);
        const back_stages = readGuestU32(back_specials + shader_special_vgt_stages_offset + 4);
        const wave_bit: u32 = if (is_geometry) (@as(u32, 1) << 22) else (@as(u32, 1) << 21);
        if ((front_stages ^ back_stages) & wave_bit != 0) return graphics_error_invalid_shader_halves;
    }

    // Fused header starts as a copy of the back half, then becomes Gs/Hs.
    const fused_bytes: [*]u8 = @ptrFromInt(fused_address);
    const back_src: [*]const u8 = @ptrFromInt(back_address);
    @memcpy(fused_bytes[0..shader_structure_size], back_src[0..shader_structure_size]);
    fused_bytes[shader_type_offset] = if (is_geometry) 2 else 3;

    // Scratch is where the caller puts a private copy of the back half's
    // register array, sized by GetFusedShaderSize as one entry per back
    // register. Without it the merge below would edit the back half in place,
    // and a back half is shared between every front it is fused with.
    const back_registers_address = readGuestU64(back_address + shader_sh_registers_offset);
    const register_count = back_bytes[shader_sh_register_count_offset];
    var fused_registers_address = back_registers_address;
    if (scratch) |scratch_pointer| {
        if (back_registers_address != 0 and register_count != 0) {
            const byte_count = @as(usize, register_count) * @sizeOf(ShaderRegister);
            const scratch_address = @intFromPtr(scratch_pointer);
            if (!accessible(back_registers_address, byte_count) or !accessible(scratch_address, byte_count)) {
                return errno.KernelError.efault.raw();
            }
            const dst: [*]u8 = @ptrFromInt(scratch_address);
            const src: [*]const u8 = @ptrFromInt(back_registers_address);
            @memcpy(dst[0..byte_count], src[0..byte_count]);
            fused_registers_address = scratch_address;
        }
    }
    writeGuestU64(fused_address + shader_sh_registers_offset, fused_registers_address);

    const front_code = readGuestU64(front_address + shader_code_offset);
    const front_registers_address = readGuestU64(front_address + shader_sh_registers_offset);
    const front_count = front_bytes[shader_sh_register_count_offset];

    if (fused_registers_address != 0 and register_count != 0) {
        if (!accessible(fused_registers_address, @as(usize, register_count) * @sizeOf(ShaderRegister))) {
            return errno.KernelError.efault.raw();
        }
        const fused_regs: [*]align(1) ShaderRegister = @ptrFromInt(fused_registers_address);

        const checksum_offset: u32 = if (is_geometry) spi_shader_pgm_chksum_gs else spi_shader_pgm_chksum_hs;
        const rsrc1_offset: u32 = if (is_geometry) spi_shader_pgm_rsrc1_gs else spi_shader_pgm_rsrc1_hs;
        const rsrc2_offset: u32 = if (is_geometry) spi_shader_pgm_rsrc2_gs else spi_shader_pgm_rsrc2_hs;

        if (front_registers_address != 0 and front_count != 0 and
            accessible(front_registers_address, @as(usize, front_count) * @sizeOf(ShaderRegister)))
        {
            const front_regs: [*]align(1) ShaderRegister = @ptrFromInt(front_registers_address);

            // The checksum identifies the code that will run, and after fusing
            // that is the front half's program. Both occurrences carry it.
            for (0..2) |occurrence| {
                const dst = findShaderRegister(fused_regs, register_count, checksum_offset, @intCast(occurrence));
                const src = findShaderRegister(front_regs, front_count, checksum_offset, @intCast(occurrence));
                if (dst) |d| {
                    if (src) |s| d.value = s.value;
                }
            }

            const front_rsrc1 = findShaderRegister(front_regs, front_count, rsrc1_offset, 0);
            const front_rsrc2 = findShaderRegister(front_regs, front_count, rsrc2_offset, 0);
            const fused_rsrc1 = findShaderRegister(fused_regs, register_count, rsrc1_offset, 0);
            const fused_rsrc2 = findShaderRegister(fused_regs, register_count, rsrc2_offset, 0);

            if (front_rsrc1 != null and front_rsrc2 != null and fused_rsrc1 != null and fused_rsrc2 != null) {
                const f1 = front_rsrc1.?;
                const f2 = front_rsrc2.?;
                const d1 = fused_rsrc1.?;
                const d2 = fused_rsrc2.?;

                if (recompute_shared_vgprs) {
                    // Read before the VGPR count below is merged: the block is
                    // sized from what each half asked for on its own.
                    const front_vgprs = ((f1.value & 0x3f) + 1) * 4;
                    const back_vgprs = ((d1.value & 0x3f) + 1) * 4;
                    const front_total = front_vgprs + (f2.value >> 28) * 8;
                    const back_total = back_vgprs + (d2.value >> 28) * 8;
                    const largest_total = @max(front_total, back_total);
                    // RSRC1 below keeps the larger private allocation. Cover
                    // the remaining registers in eight-register shared blocks.
                    // Subtracting the smaller *total* loses equal nonzero
                    // shared allocations; dividing by 64 mixes wave width
                    // with the register allocation unit.
                    // Shared VGPRs apply to wave64. Valid wave32 halves have
                    // zero shared counts, so their encoded private maximum
                    // is sufficient without converting its granularity here.
                    const private_vgprs = @max(front_vgprs, back_vgprs);
                    const shared = (largest_total - private_vgprs + 7) / 8;
                    d2.value = (d2.value & 0x0fff_ffff) | ((shared & 0xf) << 28);
                } else {
                    mergeMaxShaderField(d2, f2, 28, 0xf);
                }

                // Vector register count, in units of four.
                mergeMaxShaderField(d1, f1, 0, 0x3f);
                if (is_geometry) {
                    mergeMaxShaderField(d1, f1, 29, 0x3); // GS_VGPR_COMP_CNT
                    mergeMaxShaderField(d2, f2, 16, 0x3); // ES_VGPR_COMP_CNT
                    // OC_LDS_EN belongs to the front half outright: it says
                    // whether the export stage reads off-chip LDS, and only
                    // the front half knows.
                    d2.value = (d2.value & 0xfffb_ffff) | (f2.value & 0x0004_0000);
                } else {
                    mergeMaxShaderField(d1, f1, 28, 0x3); // LS_VGPR_COMP_CNT
                }
                // User SGPR count and its high bit come from the front half,
                // because the front half is the one that reads them. Scratch
                // enable and LDS size stay as the back half set them.
                d2.value = (d2.value & 0xf7ff_ffc1) | (f2.value & 0x0800_003e);
            }
        }

        patchShaderRegisterAddress(
            fused_regs,
            register_count,
            if (is_geometry) spi_shader_pgm_lo_es else spi_shader_pgm_lo_ls,
            front_code,
        );
    }

    // The newer export leaves user data to the caller; the older one keeps the
    // front half's, so an object fused by it is complete on its own.
    writeGuestU64(
        fused_address + shader_user_data_offset,
        if (recompute_shared_vgprs) 0 else readGuestU64(front_address + shader_user_data_offset),
    );

    // Draw-time lookup keys off the export program address (front code). The
    // front header still owns user_data / attribute tables whether or not the
    // fused object carries a copy of the pointer.
    if (front_code != 0) _ = agc_shader_registry.record(front_code, front_address);
    return errno.ok;
}

fn agcFuseShaderHalves(
    fused: ?*anyopaque,
    front: ?*const anyopaque,
    back: ?*const anyopaque,
    scratch: ?*anyopaque,
) callconv(abi.guest) i32 {
    return fuseShaderHalves(fused, front, back, scratch, true);
}

fn agcFuseShaderHalvesKeepingUserData(
    fused: ?*anyopaque,
    front: ?*const anyopaque,
    back: ?*const anyopaque,
    scratch: ?*anyopaque,
) callconv(abi.guest) i32 {
    return fuseShaderHalves(fused, front, back, scratch, false);
}

// --- GS oversubscription ---------------------------------------------------
//
// A geometry shader runs in subgroups, and how many of them the hardware may
// keep in flight at once is bounded by two separate resources: parameter cache
// space for the vertices they produce, and export space for the attributes.
// This works out how far past the guaranteed occupancy a title may push, and
// hands back the two registers that say so.

const uc_parameter_oversubscription: u32 = 0x260;
const spi_shader_pgm_rsrc4_gs: u32 = 0x81;
const vgt_gs_onchip_cntl: u32 = 0x291;
const ge_ngg_subgrp_cntl: u32 = 0x2d3;
const spi_vs_out_config: u32 = 0x1b1;
const pa_cl_vs_out_cntl: u32 = 0x207;
const ge_max_output_per_subgroup: u32 = 0x1ff;

/// Every bit of the parameter-cache field, and of the export field.
const full_pc_oversubscription: u32 = 0x7ff;
const full_sh_oversubscription: u32 = 0x007f_0000;

/// Wave32 for the geometry pair, in VGT_SHADER_STAGES_EN.
const gs_wave32_bit: u32 = 0x0040_0000;

const shader_cx_register_count_offset: usize = 0x5b;

const GsOccupancy = struct {
    vertex: u32,
    exports: u32,
};

/// How many subgroups fit, given a parameter-cache and an export budget.
///
/// Both answers are "waves in flight multiplied by how many subgroups of this
/// shape fit in the budget". The wave count itself depends on the wave size:
/// a wave64 covers twice the work of a wave32, so half as many are needed.
fn gsOccupancyLimits(
    cx: [*]align(1) const ShaderRegister,
    count: u8,
    stages: u32,
    vertex_capacity: u32,
    export_capacity: u32,
) GsOccupancy {
    const onchip = registerValue(cx, count, vgt_gs_onchip_cntl);
    const subgroup = registerValue(cx, count, ge_ngg_subgrp_cntl);
    const vs_out = registerValue(cx, count, spi_vs_out_config);
    const cl_out = registerValue(cx, count, pa_cl_vs_out_cntl);
    const max_output = registerValue(cx, count, ge_max_output_per_subgroup);

    // Vertices per subgroup, rounded up to whole waves of 32.
    var output_words = ((max_output & 0x3ff) + 31) >> 5;
    const subgroup_work =
        (((((onchip >> 11) & 0x7ff) * (subgroup & 0x1ff))) + 31) >> 5;
    var waves = @max(subgroup_work, output_words);
    if (stages & gs_wave32_bit == 0) waves >>= 1;
    waves = @max(waves, 1);
    // A shader declaring no output per subgroup would divide by zero below.
    // One is the smallest granularity the field can mean, and it keeps the
    // shape of the calculation rather than inventing a special case.
    output_words = @max(output_words, 1);

    const exports = 1 +
        ((cl_out >> 21) & 1) + ((cl_out >> 22) & 1) + ((cl_out >> 23) & 1);
    const export_limit = (export_capacity / exports) * 4;
    const vertex_limit = if (vs_out & 0x80 != 0)
        2048
    else
        vertex_capacity / (((vs_out >> 2) & 0xf) + 1);

    return .{
        .vertex = saturatingProduct(waves, vertex_limit / output_words),
        .exports = saturatingProduct(waves, export_limit / output_words),
    };
}

fn registerValue(cx: [*]align(1) const ShaderRegister, count: u8, offset: u32) u32 {
    for (cx[0..count]) |entry| {
        if (entry.offset == offset) return entry.value;
    }
    return 0;
}

fn saturatingProduct(a: u32, b: u32) u32 {
    const wide = @as(u64, a) * @as(u64, b);
    return @intCast(@min(wide, std.math.maxInt(u32)));
}

/// Turns the interpolated target back into a whole number of subgroups.
///
/// The factor is a caller-supplied float, so it can be negative, enormous or
/// not a number at all. Anything outside the range clamps instead of trapping.
fn interpolatedTarget(factor: f32, headroom: u32, base: u32) u32 {
    if (std.math.isNan(factor)) return base;
    const scaled = @as(f64, factor) * @as(f64, @floatFromInt(headroom)) +
        @as(f64, @floatFromInt(base));
    if (!(scaled > 0)) return 0;
    if (scaled >= @as(f64, std.math.maxInt(u32))) return std.math.maxInt(u32);
    return @intFromFloat(scaled);
}

const GsOversubscription = struct {
    parameter_cache: u32 = 0,
    exports: u32 = 0,
};

fn gsOversubscriptionValues(
    shader_address: usize,
    budget: u32,
    factor: f32,
) ?GsOversubscription {
    if (!accessible(shader_address, shader_structure_size)) return null;
    const cx_address = readGuestU64(shader_address + shader_cx_registers_offset);
    const count = @as([*]const u8, @ptrFromInt(shader_address))[shader_cx_register_count_offset];
    if (cx_address == 0 or count == 0) return null;
    if (!accessible(cx_address, @as(usize, count) * @sizeOf(ShaderRegister))) return null;
    const specials_address = readGuestU64(shader_address + shader_specials_offset);
    if (specials_address == 0 or !accessible(specials_address, 0x30)) return null;

    const cx: [*]align(1) const ShaderRegister = @ptrFromInt(cx_address);
    const specials: [*]align(1) const ShaderRegister = @ptrFromInt(specials_address);
    const stages = specials[1].value;

    // The guaranteed occupancy, and what the same shader could reach with the
    // larger parameter-cache and export budgets.
    const base = gsOccupancyLimits(cx, count, stages, 1024, 128);
    const expanded = gsOccupancyLimits(cx, count, stages, 2048, 382);
    const base_min = @min(base.vertex, base.exports);

    // A wave32 subgroup is half the work, so the budget buys twice as many.
    const limit_shift: u5 = if (stages & gs_wave32_bit != 0) 5 else 6;
    const expanded_limit = @min(
        @min(expanded.vertex, expanded.exports),
        @min(budget >> limit_shift, @as(u32, 1024)),
    );
    const headroom = if (expanded_limit > base_min) expanded_limit - base_min else 0;
    const target = interpolatedTarget(factor, headroom, base_min);
    if (target <= base_min) return .{};

    var result = GsOversubscription{};
    if (target < base.exports) {
        // Parameter cache is the binding resource: ask for the fraction of the
        // extra vertex space the target needs, and leave exports wide open.
        const range = @max(expanded.vertex -| base.vertex, 1);
        const raw = (@as(u64, target -| base.vertex) << 10) / range;
        const value: u32 = @max(@as(u32, @intCast(@min(raw, 1024))), 1);
        result.parameter_cache = ((value << 1) - 1) & full_pc_oversubscription;
        result.exports = full_sh_oversubscription;
    } else {
        // Exports are the binding resource; the parameter cache is not.
        const range = @max(expanded.exports -| base.exports, 1);
        const raw = (@as(u64, target -| base.exports) * 127) / range;
        const value: u32 = @intCast(@min(raw, 127));
        result.parameter_cache = full_pc_oversubscription;
        result.exports = (value << 16) & full_sh_oversubscription;
    }
    return result;
}

/// Reports how far a geometry shader may be oversubscribed, as two registers.
///
/// The output array is two entries and the call owns both of them outright:
/// each gets its register offset and a value built from zero, because there is
/// nothing of the caller's in an output. Within those values only the two
/// oversubscription fields are ever set, through their masks, and nothing past
/// the second entry is touched.
///
/// A budget of zero asks for no oversubscription and an all-ones budget asks
/// for all of it; neither needs to look at the shader. Anything between is
/// worked out from the shader's own occupancy, so the shader and its register
/// arrays must be readable, and they are checked before either output entry is
/// written -- a caller that passes a shader this process cannot read gets an
/// error and an untouched array rather than one register of an answer.
fn agcGetGsOversubscription(
    registers: ?[*]ShaderRegister,
    geometry_shader: ?*const anyopaque,
    budget: u32,
    factor: f32,
) callconv(abi.guest) i32 {
    const out = registers orelse return invalid_argument;
    if (!accessible(@intFromPtr(out), 2 * @sizeOf(ShaderRegister))) {
        return errno.KernelError.efault.raw();
    }

    var values = GsOversubscription{};
    if (budget == std.math.maxInt(u32)) {
        values = .{
            .parameter_cache = full_pc_oversubscription,
            .exports = full_sh_oversubscription,
        };
    } else if (budget != 0) {
        const shader = geometry_shader orelse return invalid_argument;
        values = gsOversubscriptionValues(@intFromPtr(shader), budget, factor) orelse
            return errno.KernelError.efault.raw();
    }

    out[0] = .{ .offset = uc_parameter_oversubscription, .value = values.parameter_cache };
    out[1] = .{ .offset = spi_shader_pgm_rsrc4_gs, .value = values.exports };
    return errno.ok;
}

/// The topology a geometry stage emits for a given input topology.
///
/// The two are different fields with different encodings, and treating them as
/// the same number is the mistake this table exists to prevent: a point list is
/// input 1 and output 0, a rectangle list is input 7 and output 3, and the
/// legacy rectangle list is input 17 and output 4. Everything that is not a
/// point, a line or a rectangle emits triangles.
fn gsOutputPrimitiveType(primitive_type: u32) u32 {
    return switch (primitive_type) {
        1 => 0, // point list -> points
        // Every line form, adjacent or looped, still emits lines.
        2, 3, 10, 11, 18 => 1,
        7 => 3, // rectangle list -> 2D rectangle
        17 => 4, // legacy rectangle list -> rectangle list
        else => 2, // triangles, patches, quads and polygons
    };
}

/// Whether the hardware has a name for this input topology.
///
/// The field is five bits wide, so an unnamed value would not be rejected by
/// the register write -- it would alias onto a topology the title did not ask
/// for. Refusing it says so instead.
fn isKnownPrimitiveType(primitive_type: u32) bool {
    return switch (primitive_type) {
        0...7, 9...13, 17...21 => true,
        else => false,
    };
}

/// VGT_SHADER_STAGES_EN: HS_EN at bit 2, GS_EN at bit 5.
const shader_stages_owning_output: u32 = 0x24;

/// Re-points an existing primitive state at a different topology.
///
/// The arrays are the ones `sceAgcCreatePrimState` filled: two context
/// registers, VGT_SHADER_STAGES_EN then VGT_GS_OUT_PRIM_TYPE, and three
/// uconfig registers ending in VGT_PRIMITIVE_TYPE. Only the topology fields
/// move; the register offsets and every other bit in those words are what the
/// creating call worked out from the shaders and must survive.
///
/// The output topology is only rewritten when no stage owns it. A geometry
/// shader emits whatever it was compiled to emit, and a hull shader hands the
/// tessellator's output on, so with either enabled the input topology says
/// nothing about what leaves the pipeline.
fn agcUpdatePrimState(
    cx_registers: ?[*]ShaderRegister,
    uc_registers: ?[*]ShaderRegister,
    primitive_type: u32,
) callconv(abi.guest) i32 {
    if (!isKnownPrimitiveType(primitive_type)) return invalid_argument;

    // Both arrays are checked before either is touched, so a caller that
    // passes one good array and one bad one gets an error and an unchanged
    // state rather than half an update.
    if (cx_registers) |cx| {
        if (!accessible(@intFromPtr(cx), 2 * @sizeOf(ShaderRegister))) {
            return errno.KernelError.efault.raw();
        }
    }
    if (uc_registers) |uc| {
        if (!accessible(@intFromPtr(uc), 3 * @sizeOf(ShaderRegister))) {
            return errno.KernelError.efault.raw();
        }
    }

    if (cx_registers) |cx| {
        if (cx[0].value & shader_stages_owning_output == 0) {
            cx[1].value = (cx[1].value & ~@as(u32, 0x7)) | gsOutputPrimitiveType(primitive_type);
        }
    }
    if (uc_registers) |uc| {
        uc[2].value = (uc[2].value & ~@as(u32, 0x1f)) | primitive_type;
    }
    return errno.ok;
}

fn agcCreatePrimState(
    cx_registers: ?[*]ShaderRegister,
    uc_registers: ?[*]ShaderRegister,
    hull_shader: ?*const anyopaque,
    geometry_shader: ?*const anyopaque,
    primitive_type: u32,
    _: u64,
) callconv(abi.guest) i32 {
    if (cx_registers == null and uc_registers == null) return errno.ok;
    const shader = geometry_shader orelse return invalid_argument;
    const shader_address = @intFromPtr(shader);
    if (!accessible(shader_address, shader_structure_size)) return errno.KernelError.efault.raw();
    const specials_address = readGuestU64(shader_address + shader_specials_offset);
    if (specials_address == 0 or !accessible(specials_address, 0x30)) return invalid_argument;
    const specials: [*]align(1) const ShaderRegister = @ptrFromInt(specials_address);

    // The fused hull half contributes LS/HS enable bits and the vertex input
    // layout. Dropping it leaves a domain shader bound with tessellation off.
    const hull_specials: ?[*]align(1) const ShaderRegister = if (hull_shader) |hull| blk: {
        const address = @intFromPtr(hull);
        if (!accessible(address, shader_structure_size)) return errno.KernelError.efault.raw();
        if (@as([*]const u8, @ptrFromInt(address))[shader_type_offset] != 3) return invalid_argument;
        const special_address = readGuestU64(address + shader_specials_offset);
        if (special_address == 0 or !accessible(special_address, 0x30)) return invalid_argument;
        break :blk @ptrFromInt(special_address);
    } else null;

    if (cx_registers) |cx| {
        cx[0] = specials[1]; // VGT_SHADER_STAGES_EN at +0x08
        cx[1] = specials[4]; // VGT_GS_OUT_PRIM_TYPE at +0x20
        if (hull_specials) |hs| {
            cx[0].value |= hs[1].value;
            // An active GS owns its output topology. Otherwise the hull
            // shader selects the tessellator's point/line/triangle output.
            if (cx[0].value & 0x20 == 0) cx[1] = hs[4];
        }
    }
    if (uc_registers) |uc| {
        uc[0] = specials[0]; // GE_CNTL at +0x00
        uc[1] = specials[5]; // GE_USER_VGPR_EN at +0x28
        uc[2] = .{ .offset = 0x242, .value = primitive_type };
        if (hull_specials) |hs| uc[1] = hs[5];
    }
    return errno.ok;
}

/// NID dbOlWdppb4o builds all 32 SPI_PS_INPUT_CNTL registers independently of
/// primitive state. Match semantic IDs, since PS inputs and GS exports need
/// not have the same order or hardware slot.
fn agcCreateInterpolantMapping2(
    output: ?[*]ShaderRegister,
    geometry_shader: ?*const anyopaque,
    pixel_shader: ?*const anyopaque,
) callconv(abi.guest) i32 {
    return createInterpolantMapping(output, geometry_shader, pixel_shader, false);
}

fn agcCreateInterpolantMapping(
    output: ?[*]ShaderRegister,
    geometry_shader: ?*const anyopaque,
    pixel_shader: ?*const anyopaque,
) callconv(abi.guest) i32 {
    return createInterpolantMapping(output, geometry_shader, pixel_shader, true);
}

fn createInterpolantMapping(
    output: ?[*]ShaderRegister,
    geometry_shader: ?*const anyopaque,
    pixel_shader: ?*const anyopaque,
    legacy: bool,
) i32 {
    const registers = output orelse return invalid_argument;
    if (!accessible(@intFromPtr(registers), 32 * @sizeOf(ShaderRegister))) return errno.KernelError.efault.raw();
    var input_count: u32 = 0;
    var inputs: u64 = 0;
    var output_count: u16 = 0;
    var outputs: u64 = 0;
    if (pixel_shader) |ps| {
        const address = @intFromPtr(ps);
        if (!accessible(address, shader_structure_size)) return errno.KernelError.efault.raw();
        input_count = readGuestU32(address + 0x50);
        if (input_count > 32) return invalid_argument;
        inputs = readGuestU64(address + shader_input_semantics_offset);
        if (input_count != 0 and !accessible(inputs, @as(usize, input_count) * 4)) return errno.KernelError.efault.raw();
    }
    if (input_count != 0) {
        const gs = geometry_shader orelse return invalid_argument;
        const address = @intFromPtr(gs);
        if (!accessible(address, shader_structure_size)) return errno.KernelError.efault.raw();
        output_count = @truncate(readGuestU32(address + 0x54) >> 16);
        outputs = readGuestU64(address + shader_output_semantics_offset);
        if (output_count != 0 and !accessible(outputs, @as(usize, output_count) * 4)) return errno.KernelError.efault.raw();
    }
    for (0..32) |index| {
        var value: u32 = @intCast(index);
        if (index < input_count) {
            const input = readGuestU32(inputs + index * 4);
            var matching_output: ?u32 = null;
            for (0..output_count) |j| {
                const semantic = readGuestU32(outputs + j * 4);
                if (@as(u8, @truncate(input)) == @as(u8, @truncate(semantic))) {
                    matching_output = semantic;
                    break;
                }
            }
            value = if (legacy) legacyInterpolantControl(input, matching_output) else interpolantControl(input, matching_output);
        }
        registers[index] = .{ .offset = 0x191 + @as(u32, @intCast(index)), .value = value };
    }
    return errno.ok;
}

fn legacyInterpolantControl(input: u32, output: ?u32) u32 {
    // Both APIs match semantic IDs, but the original API enables both packed
    // halves together. Mapping2 distinguishes the two half-valid modes.
    if (input & 0x0030_0000 == 0) return interpolantControl(input, output);
    const common = input & (output orelse 0);
    var value = ((input >> 20) & 3) << 24;
    value |= 1 << 19;
    if (common & (1 << 20) == 0) value |= 1 << 5;
    if (common & (1 << 21) == 0) value |= 1 << 20;
    value |= ((input >> 28) & 3) << 8;
    value |= ((input >> 30) & 3) << 21;
    if (output) |semantic| {
        value |= (semantic >> 8) & 0x1f;
        if (input & ((1 << 22) | (1 << 24)) != 0) value |= 1 << 10;
    }
    return value;
}

fn interpolantControl(input: u32, output: ?u32) u32 {
    const mode = (input >> 20) & 3;
    const common = input & (output orelse 0);
    var value: u32 = 0;
    if (mode == 0) {
        // OFFSET bit 5 selects the default constant or point-sprite input.
        if (output == null or input & (1 << 24) != 0) value |= 1 << 5;
        value |= ((input >> 28) & 3) << 8;
    } else {
        value = (mode << 24) | (1 << 19); // ATTR0/1_VALID, FP16_INTERP_MODE
        if (mode == 2) {
            if (common & (1 << 21) == 0) value |= 1 << 5;
            value |= ((input >> 30) & 3) << 8;
        } else {
            if (common & (1 << 20) == 0) value |= 1 << 5;
            if (common & (1 << 21) == 0) value |= 1 << 20;
            value |= ((input >> 28) & 3) << 8;
        }
        value |= ((input >> 30) & 3) << 21;
    }
    if (output) |semantic| {
        value |= (semantic >> 8) & 0x1f;
        if (input & ((1 << 22) | (1 << 24)) != 0) value |= 1 << 10;
    }
    return value;
}

const agc_exports = [_]symbols.Export{
    .{ .name = "sceAgcInitialize", .function = trace.wrap("sceAgcInitialize", &agcPatch), .id_override = "23LRUSvYu1M" },
    .{ .name = "sceAgcGetRegisterDefaults2", .function = trace.wrap("sceAgcGetRegisterDefaults2", &agcGetRegisterDefaults), .expect_id = "2JtWUUiYBXs" },
    .{ .name = "sceAgcGetRegisterDefaults2Internal", .function = trace.wrap("sceAgcGetRegisterDefaults2Internal", &agcGetRegisterDefaultsInternal), .expect_id = "wRbq6ZjNop4" },
    .{ .name = "sceAgcCreateShader", .function = trace.wrap("sceAgcCreateShader", &agcCreateShader), .expect_id = "f3dg2CSgRKY" },
    .{ .name = "sceAgcUnknownGetFusedShaderSize", .function = trace.wrap("sceAgcUnknownGetFusedShaderSize", &agcGetFusedShaderSize), .id_override = "dolOmWH+huQ" },
    .{ .name = "sceAgcUnknownFuseShaderHalves", .function = trace.wrap("sceAgcUnknownFuseShaderHalves", &agcFuseShaderHalves), .id_override = "fd5Bp5tGTgo" },
    .{ .name = "sceAgcUnknownFuseShaderHalvesKeepingUserData", .function = trace.wrap("sceAgcUnknownFuseShaderHalvesKeepingUserData", &agcFuseShaderHalvesKeepingUserData), .id_override = "nApJjpKNBl4" },
    .{ .name = "sceAgcSetCxRegIndirectPatchSetAddress", .function = trace.wrap("sceAgcSetCxRegIndirectPatchSetAddress", &agcSetCxRegIndirectPatchSetAddress), .expect_id = "vcmNN+AAXnY" },
    .{ .name = "sceAgcSetShRegIndirectPatchSetAddress", .function = trace.wrap("sceAgcSetShRegIndirectPatchSetAddress", &agcSetShRegIndirectPatchSetAddress), .expect_id = "Qrj4c+61z4A" },
    .{ .name = "sceAgcSetUcRegIndirectPatchSetAddress", .function = trace.wrap("sceAgcSetUcRegIndirectPatchSetAddress", &agcSetUcRegIndirectPatchSetAddress), .expect_id = "6lNcCp+fxi4" },
    .{ .name = "sceAgcSetCxRegIndirectPatchSetNumRegisters", .function = trace.wrap("sceAgcSetCxRegIndirectPatchSetNumRegisters", &agcSetCxRegIndirectPatchSetNumRegisters), .expect_id = "whb1RL7K4Ss" },
    .{ .name = "sceAgcSetShRegIndirectPatchSetNumRegisters", .function = trace.wrap("sceAgcSetShRegIndirectPatchSetNumRegisters", &agcSetShRegIndirectPatchSetNumRegisters), .expect_id = "nCUgItdN2ms" },
    .{ .name = "sceAgcSetUcRegIndirectPatchSetNumRegisters", .function = trace.wrap("sceAgcSetUcRegIndirectPatchSetNumRegisters", &agcSetUcRegIndirectPatchSetNumRegisters), .expect_id = "fRG-JOH5+sI" },
    .{ .name = "sceAgcSetCxRegIndirectPatchAddRegisters", .function = trace.wrap("sceAgcSetCxRegIndirectPatchAddRegisters", &agcSetCxRegIndirectPatchAddRegisters), .expect_id = "d-6uF9sZDIU" },
    .{ .name = "sceAgcSetShRegIndirectPatchAddRegisters", .function = trace.wrap("sceAgcSetShRegIndirectPatchAddRegisters", &agcSetShRegIndirectPatchAddRegisters), .expect_id = "z2duB-hHQSM" },
    .{ .name = "sceAgcSetUcRegIndirectPatchAddRegisters", .function = trace.wrap("sceAgcSetUcRegIndirectPatchAddRegisters", &agcSetUcRegIndirectPatchAddRegisters), .expect_id = "vRoArM9zaIk" },
    .{ .name = "sceAgcCreatePrimState", .function = trace.wrap("sceAgcCreatePrimState", &agcCreatePrimState), .expect_id = "D9sr1xGUriE" },
    .{ .name = "sceAgcWriteDataPatchSetAddressOrOffset", .function = trace.wrap("sceAgcWriteDataPatchSetAddressOrOffset", &agcWriteDataPatchSetAddressOrOffset), .expect_id = "fPSCdQxgpSw" },
    .{ .name = "sceAgcDmaDataPatchSetDstAddressOrOffset", .function = trace.wrap("sceAgcDmaDataPatchSetDstAddressOrOffset", &agcDmaDataPatchDestination), .expect_id = "IxYiarKlXxM" },
    .{ .name = "sceAgcDmaDataPatchSetSrcAddressOrOffsetOrImmediate", .function = trace.wrap("sceAgcDmaDataPatchSetSrcAddressOrOffsetOrImmediate", &agcDmaDataPatchSource), .expect_id = "cdDRpqcFGbU" },
    .{ .name = "sceAgcQueueEndOfPipeActionPatchAddress", .function = trace.wrap("sceAgcQueueEndOfPipeActionPatchAddress", &agcReleaseMemPatchAddress), .expect_id = "0fWWK5uG9rQ" },
    .{ .name = "sceAgcWaitRegMemPatchAddress", .function = trace.wrap("sceAgcWaitRegMemPatchAddress", &agcWaitRegMemPatchAddress), .expect_id = "3KDcnM3lrcU" },
    .{ .name = "sceAgcSetNop", .function = trace.wrap("sceAgcSetNop", &agcPatch), .expect_id = "K2mciNVxUCE" },
    .{ .name = "sceAgcSuspendPoint", .function = trace.wrap("sceAgcSuspendPoint", &agcSuspendPoint), .expect_id = "h9z6+0hEydk" },
    .{ .name = "sceAgcGetIsTrinityMode", .function = trace.wrap("sceAgcGetIsTrinityMode", &agcPatch), .expect_id = "BfBDZGbti7A" },
    .{ .name = "sceAgcDebugRaiseException", .function = trace.wrap("sceAgcDebugRaiseException", &agcPatch), .expect_id = "T6xuVw0KUJo" },
    .{ .name = "sceAgcCbSetShRegisterRangeDirectGetSize", .function = trace.wrap("sceAgcCbSetShRegisterRangeDirectGetSize", &agcSetShRegisterRangeDirectGetSize), .expect_id = "bxGoVxpdSPQ" },
    .{ .name = "sceAgcCreateInterpolantMapping", .function = trace.wrap("sceAgcCreateInterpolantMapping", &agcCreateInterpolantMapping), .id_override = "HV4j+E0MBHE" },
    .{ .name = "sceAgcCreateInterpolantMapping2", .function = trace.wrap("sceAgcCreateInterpolantMapping2", &agcCreateInterpolantMapping2), .id_override = "dbOlWdppb4o" },
    .{ .name = "sceAgcUnknownKRzWekV120", .function = trace.wrap("sceAgcUnknownKRzWekV120", &agcSetIndexTypeIndexed), .id_override = "-KRzWekV120" },
    .{ .name = "sceAgcUnknownIkfdtRIqCE", .function = trace.wrap("sceAgcUnknownIkfdtRIqCE", &agcPatchIndirectBufferTarget), .id_override = "Ikfdt-rIqCE" },
    .{ .name = "sceAgcGetDataPacketPayloadAddress", .function = trace.wrap("sceAgcGetDataPacketPayloadAddress", &agcGetDataPacketPayloadAddress), .id_override = "V++UgBtQhn0" },

    .{ .name = "sceAgcCbNop", .function = trace.wrap("sceAgcCbNop", &agcCbNop), .expect_id = "LtTouSCZjHM" },
    .{ .name = "sceAgcCbDispatch", .function = trace.wrap("sceAgcCbDispatch", &agcDispatch), .expect_id = "k3GhuSNmBLU" },
    .{ .name = "sceAgcCbSetShRegisterRangeDirect", .function = trace.wrap("sceAgcCbSetShRegisterRangeDirect", &agcSetShRegisterRangeDirect), .expect_id = "n2fD4A+pb+g" },
    .{ .name = "sceAgcCbSetShRegistersDirect", .function = trace.wrap("sceAgcCbSetShRegistersDirect", &agcSetShRegistersDirect), .expect_id = "UZbQjYAwwXM" },
    .{ .name = "sceAgcCbSetUcRegistersDirect", .function = trace.wrap("sceAgcCbSetUcRegistersDirect", &agcSetUcRegistersDirect), .expect_id = "03RZmELWWzw" },
    .{ .name = "sceAgcCbReleaseMem", .function = trace.wrap("sceAgcCbReleaseMem", &agcReleaseMem), .expect_id = "wr23dPKyWc0" },

    .{ .name = "sceAgcAcbResetQueue", .function = trace.wrap("sceAgcAcbResetQueue", &agcAcbResetQueue), .expect_id = "JrtiDtKeS38" },
    .{ .name = "sceAgcAcbDispatchIndirect", .function = trace.wrap("sceAgcAcbDispatchIndirect", &agc.dispatchIndirectAbsolute), .expect_id = "j3EtxFkSIhQ" },
    .{ .name = "sceAgcAcbWaitUntilSafeForRendering", .function = trace.wrap("sceAgcAcbWaitUntilSafeForRendering", &agcWaitUntilSafeForRendering), .expect_id = "GPbUp9jXQa8" },
    .{ .name = "sceAgcAcbWaitRegMem", .function = trace.wrap("sceAgcAcbWaitRegMem", &agcAcbWaitRegMem), .expect_id = "htn36gPnBk4" },
    .{ .name = "sceAgcAcbAcquireMem", .function = trace.wrap("sceAgcAcbAcquireMem", &agcAcbAcquireMem), .expect_id = "KT-hTp-Ch14" },
    .{ .name = "sceAgcAcbDmaData", .function = trace.wrap("sceAgcAcbDmaData", &agcAcbDmaData), .expect_id = "-RnpfpxIhec" },
    .{ .name = "sceAgcAcbCopyData", .function = trace.wrap("sceAgcAcbCopyData", &agcAcbCopyData), .expect_id = "qzMN2XKGA4k" },
    .{ .name = "sceAgcAcbWriteData", .function = trace.wrap("sceAgcAcbWriteData", &agc.writeDataAcb), .expect_id = "eZ4+17OQz4Q" },
    .{ .name = "sceAgcAcbEventWrite", .function = trace.wrap("sceAgcAcbEventWrite", &agcEventWrite), .expect_id = "cFazmnXpJOE" },
    .{ .name = "sceAgcAcbJump", .function = trace.wrap("sceAgcAcbJump", &agcAcbJump), .expect_id = "e1DFTg+Sd8U" },
    .{ .name = "sceAgcAcbPushMarker", .function = trace.wrap("sceAgcAcbPushMarker", &agcPushMarker), .expect_id = "cpCILPya5Zk" },
    .{ .name = "sceAgcAcbPopMarker", .function = trace.wrap("sceAgcAcbPopMarker", &agcPopMarker), .expect_id = "6mFxkVqdmbQ" },

    .{ .name = "sceAgcDcbResetQueue", .function = trace.wrap("sceAgcDcbResetQueue", &agcDcbResetQueue), .expect_id = "TRO721eVt4g" },
    .{ .name = "sceAgcDcbWaitUntilSafeForRendering", .function = trace.wrap("sceAgcDcbWaitUntilSafeForRendering", &agcWaitUntilSafeForRendering), .expect_id = "MWiElSNE8j8" },
    .{ .name = "sceAgcDcbSetIndexBuffer", .function = trace.wrap("sceAgcDcbSetIndexBuffer", &agcSetIndexBuffer), .expect_id = "l4fM9K-Lyks" },
    .{ .name = "sceAgcDcbSetIndexCount", .function = trace.wrap("sceAgcDcbSetIndexCount", &agcSetIndexCount), .expect_id = "8N2tmT3jmC8" },
    .{ .name = "sceAgcDcbSetIndexSize", .function = trace.wrap("sceAgcDcbSetIndexSize", &agcSetIndexSize), .expect_id = "GIIW2J37e70" },
    .{ .name = "sceAgcDcbDrawIndex", .function = trace.wrap("sceAgcDcbDrawIndex", &agcDrawIndex), .expect_id = "q88lQ+GP5Yk" },
    .{ .name = "sceAgcDcbDrawIndexAuto", .function = trace.wrap("sceAgcDcbDrawIndexAuto", &agcDrawIndexAuto), .expect_id = "Yw0jKSqop+E" },
    .{ .name = "sceAgcDcbDrawIndexAutoGetSize", .function = trace.wrap("sceAgcDcbDrawIndexAutoGetSize", &agcDrawIndexAutoGetSize), .expect_id = "WrdP9Zxx3lQ" },
    .{ .name = "sceAgcCbNopGetSize", .function = trace.wrap("sceAgcCbNopGetSize", &agcCbNopGetSize), .expect_id = "t7PlZ9nt5Lc" },
    .{ .name = "sceAgcCbDispatchGetSize", .function = trace.wrap("sceAgcCbDispatchGetSize", &agcDispatchGetSize), .expect_id = "Abendgtz+3o" },
    .{ .name = "sceAgcDcbDrawIndexGetSize", .function = trace.wrap("sceAgcDcbDrawIndexGetSize", &agcDrawIndexGetSize), .expect_id = "6ee9Hd3EWXQ" },
    .{ .name = "sceAgcDcbEventWriteGetSize", .function = trace.wrap("sceAgcDcbEventWriteGetSize", &agcEventWriteGetSize), .expect_id = "C4l9fB17t8w" },
    .{ .name = "sceAgcAcbEventWriteGetSize", .function = trace.wrap("sceAgcAcbEventWriteGetSize", &agcEventWriteGetSize), .expect_id = "Y-5vneiBtzk" },
    .{ .name = "sceAgcDcbSetIndexBufferGetSize", .function = trace.wrap("sceAgcDcbSetIndexBufferGetSize", &agcSetIndexBufferGetSize), .expect_id = "j4emHHndCPY" },
    .{ .name = "sceAgcDcbSetIndexCountGetSize", .function = trace.wrap("sceAgcDcbSetIndexCountGetSize", &agcSetIndexCountGetSize), .expect_id = "mljzuGDZRQ4" },
    .{ .name = "sceAgcDcbSetIndexSizeGetSize", .function = trace.wrap("sceAgcDcbSetIndexSizeGetSize", &agcSetIndexSizeGetSize), .expect_id = "ca4KPvp0qLQ" },
    .{ .name = "sceAgcDcbSetNumInstancesGetSize", .function = trace.wrap("sceAgcDcbSetNumInstancesGetSize", &agcSetNumInstancesGetSize), .expect_id = "6DFuRKT4C9w" },
    .{ .name = "sceAgcDcbSetCxRegistersIndirectGetSize", .function = trace.wrap("sceAgcDcbSetCxRegistersIndirectGetSize", &agcSetRegistersIndirectGetSize), .expect_id = "GBCh3zCihoU" },
    .{ .name = "sceAgcDcbSetShRegistersIndirectGetSize", .function = trace.wrap("sceAgcDcbSetShRegistersIndirectGetSize", &agcSetRegistersIndirectGetSize), .expect_id = "nNlUtdDDvZ0" },
    .{ .name = "sceAgcDcbSetUcRegistersIndirectGetSize", .function = trace.wrap("sceAgcDcbSetUcRegistersIndirectGetSize", &agcSetRegistersIndirectGetSize), .expect_id = "UQGTw4xRlcM" },
    .{ .name = "sceAgcDcbJumpGetSize", .function = trace.wrap("sceAgcDcbJumpGetSize", &agcJumpGetSize), .expect_id = "VEGu4dixjUg" },
    .{ .name = "sceAgcAcbJumpGetSize", .function = trace.wrap("sceAgcAcbJumpGetSize", &agcJumpGetSize), .expect_id = "b-oySn+G2tE" },
    .{ .name = "sceAgcDcbStallCommandBufferParserGetSize", .function = trace.wrap("sceAgcDcbStallCommandBufferParserGetSize", &agcStallCommandBufferParserGetSize), .expect_id = "+u6dKSLWM2o" },
    .{ .name = "sceAgcSetPacketPredication", .function = trace.wrap("sceAgcSetPacketPredication", &agcSetPacketPredication), .expect_id = "w6Dj1VJt5qY" },
    .{ .name = "sceAgcSetRangePredication", .function = trace.wrap("sceAgcSetRangePredication", &agcSetRangePredication), .expect_id = "n8vgpaQg6dA" },
    .{ .name = "sceAgcDcbSetPredication", .function = trace.wrap("sceAgcDcbSetPredication", &agcDcbSetPredication), .expect_id = "bbFueFP+J4k" },
    // The size query hashes to its published name; the constructor does not,
    // so its public spelling is still unknown and the identifier is stated
    // outright rather than derived from a guess at the name.
    .{ .name = "sceAgcDcbContextStateOp", .function = trace.wrap("sceAgcDcbContextStateOp", &agcDcbContextStateOp), .id_override = "qj7QZpgr9Uw" },
    .{ .name = "sceAgcDcbContextStateOpGetSize", .function = trace.wrap("sceAgcDcbContextStateOpGetSize", &agcDcbContextStateOpGetSize), .expect_id = "H6vHS5cidSA" },
    .{ .name = "sceAgcUpdatePrimState", .function = trace.wrap("sceAgcUpdatePrimState", &agcUpdatePrimState), .expect_id = "Y3ymLfZ1384" },
    .{ .name = "sceAgcGetGsOversubscription", .function = trace.wrap("sceAgcGetGsOversubscription", &agcGetGsOversubscription), .expect_id = "NKIzURsgV7I" },
    .{ .name = "sceAgcDcbRewind", .function = trace.wrap("sceAgcDcbRewind", &agcDcbRewind), .expect_id = "zfcxg-ewMK8" },
    .{ .name = "sceAgcDcbSetWorkloadsActive", .function = trace.wrap("sceAgcDcbSetWorkloadsActive", &agcDcbSetWorkloadsActive), .expect_id = "LFSPFmGc9Hg" },
    .{ .name = "sceAgcDcbSetWorkloadComplete", .function = trace.wrap("sceAgcDcbSetWorkloadComplete", &agcDcbSetWorkloadComplete), .expect_id = "hEK26Wdny6s" },
    .{ .name = "sceAgcDcbGetLodStats", .function = trace.wrap("sceAgcDcbGetLodStats", &agcDcbGetLodStats), .expect_id = "vuSXe69VILM" },
    .{ .name = "sceAgcDcbGetLodStatsGetSize", .function = trace.wrap("sceAgcDcbGetLodStatsGetSize", &agcDcbGetLodStatsGetSize), .expect_id = "rUuVjyR+Rd4" },
    .{ .name = "sceAgcDcbRewindGetSize", .function = trace.wrap("sceAgcDcbRewindGetSize", &agcDcbRewindGetSize), .expect_id = "QIXCsbipds0" },
    .{ .name = "sceAgcDcbWaitOnAddressGetSize", .function = trace.wrap("sceAgcDcbWaitOnAddressGetSize", &agcWaitOnAddressGetSize), .expect_id = "43WJ08sSugE" },
    .{ .name = "sceAgcAcbWaitOnAddressGetSize", .function = trace.wrap("sceAgcAcbWaitOnAddressGetSize", &agcWaitOnAddressGetSize), .expect_id = "idlaArvdXEs" },
    .{ .name = "sceAgcDcbCopyDataGetSize", .function = trace.wrap("sceAgcDcbCopyDataGetSize", &agcCopyDataGetSize), .expect_id = "b5u0Jzm8TF8" },
    .{ .name = "sceAgcAcbCopyDataGetSize", .function = trace.wrap("sceAgcAcbCopyDataGetSize", &agcCopyDataGetSize), .expect_id = "CbQh3DKMSno" },
    .{ .name = "sceAgcCbSetShRegistersDirectGetSize", .function = trace.wrap("sceAgcCbSetShRegistersDirectGetSize", &agcSetRegistersDirectGetSize), .expect_id = "yUBESvCCJ4I" },
    .{ .name = "sceAgcCbSetUcRegistersDirectGetSize", .function = trace.wrap("sceAgcCbSetUcRegistersDirectGetSize", &agcSetRegistersDirectGetSize), .expect_id = "TGEZzUWLbrc" },
    .{ .name = "sceAgcDcbDrawIndexOffset", .function = trace.wrap("sceAgcDcbDrawIndexOffset", &agcDrawIndexOffset), .expect_id = "B+aG9DUnTKA" },
    .{ .name = "sceAgcDcbDrawIndexOffsetGetSize", .function = trace.wrap("sceAgcDcbDrawIndexOffsetGetSize", &agcDrawIndexOffsetGetSize), .expect_id = "qMlfB1ZhMDc" },
    .{ .name = "sceAgcDcbDrawIndexIndirect", .function = trace.wrap("sceAgcDcbDrawIndexIndirect", &agcDrawIndexIndirect), .expect_id = "t1vNu082-jM" },
    .{ .name = "sceAgcDcbDrawIndirect", .function = trace.wrap("sceAgcDcbDrawIndirect", &agcDrawIndirect), .expect_id = "1q1titRBL6o" },
    .{ .name = "sceAgcDcbDispatchIndirect", .function = trace.wrap("sceAgcDcbDispatchIndirect", &agc.dispatchIndirect), .expect_id = "CtB+A9-VxO0" },
    .{ .name = "sceAgcDcbSetNumInstances", .function = trace.wrap("sceAgcDcbSetNumInstances", &agcSetNumInstances), .expect_id = "tSBxhAPyytQ" },
    .{ .name = "sceAgcDcbStallCommandBufferParser", .function = trace.wrap("sceAgcDcbStallCommandBufferParser", &agcStallCommandBufferParser), .expect_id = "u2T2DiA5hRI" },
    .{ .name = "sceAgcDcbSetBaseIndirectArgs", .function = trace.wrap("sceAgcDcbSetBaseIndirectArgs", &agcSetBaseIndirectArgs), .expect_id = "RmaJwLtc8rY" },
    .{ .name = "sceAgcDcbSetShRegistersIndirect", .function = trace.wrap("sceAgcDcbSetShRegistersIndirect", &agcSetShRegistersIndirect), .expect_id = "-HOOCn0JY48" },
    .{ .name = "sceAgcDcbSetUcRegistersIndirect", .function = trace.wrap("sceAgcDcbSetUcRegistersIndirect", &agcSetUcRegistersIndirect), .expect_id = "hvUfkUIQcOE" },
    .{ .name = "sceAgcDcbSetCxRegistersIndirect", .function = trace.wrap("sceAgcDcbSetCxRegistersIndirect", &agcSetCxRegistersIndirect), .expect_id = "ZvwO9euwYzc" },
    .{ .name = "sceAgcDcbWaitRegMem", .function = trace.wrap("sceAgcDcbWaitRegMem", &agcWaitRegMem), .expect_id = "VmW0Tdpy420" },
    .{ .name = "sceAgcDcbAcquireMem", .function = trace.wrap("sceAgcDcbAcquireMem", &agcAcquireMem), .expect_id = "57labkp+rSQ" },
    .{ .name = "sceAgcDcbDmaData", .function = trace.wrap("sceAgcDcbDmaData", &agcDmaData), .expect_id = "WmAc2MEj6Io" },
    .{ .name = "sceAgcDcbCopyData", .function = trace.wrap("sceAgcDcbCopyData", &agcDcbCopyData), .expect_id = "1rZSWUv1IRc" },
    .{ .name = "sceAgcDcbWriteData", .function = trace.wrap("sceAgcDcbWriteData", &agc.writeData), .expect_id = "i1jyy49AjXU" },
    .{ .name = "sceAgcDcbEventWrite", .function = trace.wrap("sceAgcDcbEventWrite", &agcEventWrite), .expect_id = "aJf+j5yntiU" },
    .{ .name = "sceAgcDcbJump", .function = trace.wrap("sceAgcDcbJump", &agcJump), .expect_id = "xSAR0LTcRKM" },
    .{ .name = "sceAgcDcbPushMarker", .function = trace.wrap("sceAgcDcbPushMarker", &agcPushMarker), .expect_id = "+kSrjIVxKFE" },
    .{ .name = "sceAgcDcbPopMarker", .function = trace.wrap("sceAgcDcbPopMarker", &agcPopMarker), .expect_id = "H7uZqCoNuWk" },
    .{ .name = "sceAgcDcbSetFlip", .function = trace.wrap("sceAgcDcbSetFlip", &agcSetFlip), .expect_id = "YUeqkyT7mEQ" },
};

const agc_driver_exports = [_]symbols.Export{
    .{ .name = "sceAgcDriverRegisterWorkloadStream", .function = trace.wrap("sceAgcDriverRegisterWorkloadStream", &agcDriverRegisterWorkloadStream), .expect_id = "3AyTaWcF-H8" },
    .{ .name = "sceAgcDriverUnregisterWorkloadStream", .function = trace.wrap("sceAgcDriverUnregisterWorkloadStream", &agcDriverUnregisterWorkloadStream), .expect_id = "n5ElQVYsU1A" },
    .{ .name = "sceAgcDriverRegisterOwner", .function = trace.wrap("sceAgcDriverRegisterOwner", &success), .expect_id = "X-Nm5KLREeg" },
    .{ .name = "sceAgcDriverSetHsOffchipParam", .function = trace.wrap("sceAgcDriverSetHsOffchipParam", &success), .expect_id = "MM4IZSEYytQ" },
    .{ .name = "sceAgcDriverRegisterResource", .function = trace.wrap("sceAgcDriverRegisterResource", &success), .expect_id = "W5z4eZrjEas" },
    .{ .name = "sceAgcDriverAddEqEvent", .function = trace.wrap("sceAgcDriverAddEqEvent", &agc.driverAddEqEvent), .expect_id = "w2rJhmD+dsE" },
    .{ .name = "sceAgcDriverGetEqContextId", .function = trace.wrap("sceAgcDriverGetEqContextId", &agc.driverGetEqContextId), .expect_id = "Zw7uUVPulbw" },
    .{ .name = "sceAgcDriverSetTFRing", .function = trace.wrap("sceAgcDriverSetTFRing", &success), .expect_id = "XlNp7jzGiPo" },
};

const ampr_exports = [_]symbols.Export{
    .{ .name = "sceAmprCommandBufferWaitOnAddress", .function = trace.wrap("sceAmprCommandBufferWaitOnAddress", &amprCommandBufferWaitOnAddress), .expect_id = "V7GQTEeUfhw" },
    .{ .name = "sceAmprCommandBufferWaitOnCounter", .function = trace.wrap("sceAmprCommandBufferWaitOnCounter", &amprCommandBufferWaitOnCounterUnversioned), .expect_id = "FrCNL9TQ8ms" },
    .{ .name = "sceAmprCommandBufferWriteAddressOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteAddressOnCompletion", &amprCommandBufferWriteAddressOnCompletion), .expect_id = "sJXyWHjP-F8" },
    .{ .name = "sceAmprCommandBufferWriteCounterOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteCounterOnCompletion", &amprCommandBufferWriteCounterOnCompletion), .expect_id = "3wn42MWTzTs" },
    .{ .name = "sceAmprCommandBufferWriteKernelEventQueueOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteKernelEventQueueOnCompletion", &amprCommandBufferWriteKernelEventQueueOnCompletion), .expect_id = "o67gODLFpls" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromTimeCounterOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromTimeCounterOnCompletion", &amprCommandBufferWriteAddressFromTimeCounterOnCompletion), .expect_id = "FI2JD0jAHCs" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromCounterOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromCounterOnCompletion", &amprCommandBufferWriteAddressFromCounterOnCompletion), .expect_id = "gSF5OsXdfIg" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromCounterPairOnCompletion", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromCounterPairOnCompletion", &amprCommandBufferWriteAddressFromCounterPairOnCompletion), .expect_id = "ZLWtNUP6R5E" },
    .{ .name = "sceAmprMeasureCommandSizeWaitOnAddress", .function = trace.wrap("sceAmprMeasureCommandSizeWaitOnAddress", &amprMeasureCommandSizeFixed32), .expect_id = "jIlc4p5dSD0" },
    .{ .name = "sceAmprMeasureCommandSizeWaitOnCounter", .function = trace.wrap("sceAmprMeasureCommandSizeWaitOnCounter", &amprMeasureCommandSizeWaitOnCounterUnversioned), .expect_id = "6jLL5BIZ88U" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressOnCompletion", &amprMeasureCommandSizeFixed32), .expect_id = "C+IEj+BsAFM" },
    .{ .name = "sceAmprMeasureCommandSizeWriteCounterOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteCounterOnCompletion", &amprMeasureCommandSizeWriteCounterOnCompletion), .expect_id = "4muPEJ-x5N8" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion", &amprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion), .expect_id = "x7SQEXfeovg" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromCounterOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromCounterOnCompletion", &amprMeasureCommandSizeWriteAddressFromCounterOnCompletion), .expect_id = "32AcaTaBPSY" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion", &amprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion), .expect_id = "vxC58+DRk-U" },
    .{ .name = "sceAmprMeasureCommandSizeWriteKernelEventQueueOnCompletion", .function = trace.wrap("sceAmprMeasureCommandSizeWriteKernelEventQueueOnCompletion", &amprMeasureCommandSizeWriteKernelEventQueue), .expect_id = "Zi3dBUjgyXI" },
    .{ .name = "sceAmprCommandBufferConstructor", .function = trace.wrap("sceAmprCommandBufferConstructor", &amprCommandBufferConstructor), .expect_id = "8aI7R7WaOlc" },
    .{ .name = "sceAmprAprCommandBufferConstructor", .function = trace.wrap("sceAmprAprCommandBufferConstructor", &amprAprCommandBufferConstructor), .expect_id = "a8uLzYY--tM" },
    .{ .name = "sceAmprCommandBufferDestructor", .function = trace.wrap("sceAmprCommandBufferDestructor", &amprCommandBufferDestructor), .expect_id = "GuchCTefuZw" },
    .{ .name = "sceAmprAprCommandBufferDestructor", .function = trace.wrap("sceAmprAprCommandBufferDestructor", &amprAprCommandBufferDestructor), .expect_id = "Qs1xtplKo0U" },
    .{ .name = "sceAmprCommandBufferReset", .function = trace.wrap("sceAmprCommandBufferReset", &amprCommandBufferReset), .expect_id = "baQO9ez2gL4" },
    .{ .name = "sceAmprCommandBufferSetBuffer", .function = trace.wrap("sceAmprCommandBufferSetBuffer", &amprCommandBufferSetBuffer), .expect_id = "N-FSPA4S3nI" },
    .{ .name = "sceAmprCommandBufferClearBuffer", .function = trace.wrap("sceAmprCommandBufferClearBuffer", &amprCommandBufferClearBuffer), .expect_id = "ULvXMDz56po" },
    .{ .name = "sceAmprCommandBufferGetType", .function = trace.wrap("sceAmprCommandBufferGetType", &amprCommandBufferGetType), .expect_id = "VEDMaQmJZng" },
    .{ .name = "sceAmprCommandBufferGetSize", .function = trace.wrap("sceAmprCommandBufferGetSize", &amprCommandBufferGetSize), .expect_id = "tZDDEo2tE5k" },
    .{ .name = "sceAmprCommandBufferGetBufferBaseAddress", .function = trace.wrap("sceAmprCommandBufferGetBufferBaseAddress", &amprCommandBufferGetBufferBaseAddress), .expect_id = "RPCAhx-aabE" },
    .{ .name = "sceAmprCommandBufferGetNumCommands", .function = trace.wrap("sceAmprCommandBufferGetNumCommands", &amprCommandBufferGetNumCommands), .expect_id = "gzndltBEzWc" },
    .{ .name = "sceAmprCommandBufferGetCurrentOffset", .function = trace.wrap("sceAmprCommandBufferGetCurrentOffset", &amprCommandBufferGetCurrentOffset), .expect_id = "GnxKOHEawhk" },
    .{ .name = "sceAmprAprCommandBufferReadFile", .function = trace.wrap("sceAmprAprCommandBufferReadFile", &amprAprCommandBufferReadFile), .expect_id = "mQ16-QdKv7k" },
    .{ .name = "sceAmprAprCommandBufferReadFileGather", .function = trace.wrap("sceAmprAprCommandBufferReadFileGather", &amprAprCommandBufferReadFileGather), .expect_id = "mZSbNJVJpV8" },
    .{ .name = "sceAmprAprCommandBufferReadFileScatter", .function = trace.wrap("sceAmprAprCommandBufferReadFileScatter", &amprAprCommandBufferReadFileScatter), .expect_id = "Jg-AgkdJHkk" },
    .{ .name = "sceAmprAprCommandBufferReadFileGatherScatter", .function = trace.wrap("sceAmprAprCommandBufferReadFileGatherScatter", &amprAprCommandBufferReadFileGatherScatter), .expect_id = "BVmR1H8l+XI" },
    .{ .name = "sceAmprAprCommandBufferResetGatherScatterState", .function = trace.wrap("sceAmprAprCommandBufferResetGatherScatterState", &amprAprCommandBufferResetGatherScatterState), .expect_id = "YPxkUDhgoNI" },
    .{ .name = "sceAmprMeasureCommandSizeReadFile", .function = trace.wrap("sceAmprMeasureCommandSizeReadFile", &amprMeasureCommandSizeReadFile), .expect_id = "vWU-odnS+fU" },
    .{ .name = "sceAmprMeasureCommandSizeReadFileGather", .function = trace.wrap("sceAmprMeasureCommandSizeReadFileGather", &amprMeasureCommandSizeReadFileGather), .expect_id = "qesF88X4DRg" },
    .{ .name = "sceAmprMeasureCommandSizeReadFileScatter", .function = trace.wrap("sceAmprMeasureCommandSizeReadFileScatter", &amprMeasureCommandSizeReadFileScatter), .expect_id = "7nXGDGMXSqo" },
    .{ .name = "sceAmprMeasureCommandSizeReadFileGatherScatter", .function = trace.wrap("sceAmprMeasureCommandSizeReadFileGatherScatter", &amprMeasureCommandSizeReadFileGatherScatter), .expect_id = "DXmgc5op8Yw" },
    .{ .name = "sceAmprMeasureCommandSizeResetGatherScatterState", .function = trace.wrap("sceAmprMeasureCommandSizeResetGatherScatterState", &amprMeasureCommandSizeResetGatherScatterState), .expect_id = "rddQYXM0CjM" },
    .{ .name = "sceAmprMeasureCommandSizeWriteKernelEventQueue_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteKernelEventQueue_04_00", &amprMeasureCommandSizeWriteKernelEventQueue), .expect_id = "sSAUCCU1dv4" },
    .{ .name = "sceAmprCommandBufferWriteKernelEventQueue_04_00", .function = trace.wrap("sceAmprCommandBufferWriteKernelEventQueue_04_00", &amprCommandBufferWriteKernelEventQueue), .expect_id = "H896Pt-yB4I" },
    .{ .name = "sceAmprCommandBufferWaitOnAddress_04_00", .function = trace.wrap("sceAmprCommandBufferWaitOnAddress_04_00", &amprCommandBufferWaitOnAddress), .expect_id = "DLfoNxTFNVk" },
    .{ .name = "sceAmprCommandBufferWaitOnCounter_04_00", .function = trace.wrap("sceAmprCommandBufferWaitOnCounter_04_00", &amprCommandBufferWaitOnCounter), .expect_id = "cQb8Zr8Q0Y0" },
    .{ .name = "sceAmprCommandBufferWriteAddress_04_00", .function = trace.wrap("sceAmprCommandBufferWriteAddress_04_00", &amprCommandBufferWriteAddress), .expect_id = "j0+3uJMxYJY" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromTimeCounter_04_00", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromTimeCounter_04_00", &amprCommandBufferWriteAddressFromTimeCounter), .expect_id = "bt3LHR9xjK4" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromCounter_04_00", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromCounter_04_00", &amprCommandBufferWriteAddressFromCounter), .expect_id = "t4ExS+SwLjs" },
    .{ .name = "sceAmprCommandBufferWriteAddressFromCounterPair_04_00", .function = trace.wrap("sceAmprCommandBufferWriteAddressFromCounterPair_04_00", &amprCommandBufferWriteAddressFromCounterPair), .expect_id = "enZm-6GjWqw" },
    .{ .name = "sceAmprCommandBufferWriteCounter_04_00", .function = trace.wrap("sceAmprCommandBufferWriteCounter_04_00", &amprCommandBufferWriteCounter), .expect_id = "jK+yuYCI7MA" },
    .{ .name = "sceAmprCommandBufferConstructNop", .function = trace.wrap("sceAmprCommandBufferConstructNop", &amprCommandBufferConstructNop), .expect_id = "GmOguNIsuKk" },
    .{ .name = "sceAmprCommandBufferNop", .function = trace.wrap("sceAmprCommandBufferNop", &amprCommandBufferNop), .expect_id = "tNn5WBkta60" },
    .{ .name = "sceAmprCommandBufferNopWithData", .function = trace.wrap("sceAmprCommandBufferNopWithData", &amprCommandBufferNopWithData), .expect_id = "pFQ9UHpO52s" },
    .{ .name = "sceAmprCommandBufferConstructMarker", .function = trace.wrap("sceAmprCommandBufferConstructMarker", &amprCommandBufferConstructMarker), .expect_id = "4UkZbYKVF7c" },
    .{ .name = "sceAmprCommandBufferSetMarkerWithColor", .function = trace.wrap("sceAmprCommandBufferSetMarkerWithColor", &amprCommandBufferSetMarkerWithColor), .expect_id = "sWbST0oQKsc" },
    .{ .name = "sceAmprCommandBufferSetMarker", .function = trace.wrap("sceAmprCommandBufferSetMarker", &amprCommandBufferSetMarker), .expect_id = "4quckD2y7Pg" },
    .{ .name = "sceAmprCommandBufferPushMarkerWithColor", .function = trace.wrap("sceAmprCommandBufferPushMarkerWithColor", &amprCommandBufferPushMarkerWithColor), .expect_id = "f12ObAMEi9A" },
    .{ .name = "sceAmprCommandBufferPushMarker", .function = trace.wrap("sceAmprCommandBufferPushMarker", &amprCommandBufferPushMarker), .expect_id = "dXPaz65HNmk" },
    .{ .name = "sceAmprCommandBufferPopMarker", .function = trace.wrap("sceAmprCommandBufferPopMarker", &amprCommandBufferPopMarker), .expect_id = "mv0O8Zg0woU" },
    .{ .name = "sceAmprAprCommandBufferMapBegin", .function = trace.wrap("sceAmprAprCommandBufferMapBegin", &amprAprCommandBufferMapBegin), .expect_id = "Eul7AGEpjLo" },
    .{ .name = "sceAmprAprCommandBufferMapDirectBegin", .function = trace.wrap("sceAmprAprCommandBufferMapDirectBegin", &amprAprCommandBufferMapDirectBegin), .expect_id = "bFEs0Gs6D2A" },
    .{ .name = "sceAmprAprCommandBufferMapEnd", .function = trace.wrap("sceAmprAprCommandBufferMapEnd", &amprAprCommandBufferMapEnd), .expect_id = "X169CE6G3Y4" },
    .{ .name = "sceAmprMeasureCommandSizeWaitOnAddress_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWaitOnAddress_04_00", &amprMeasureCommandSizeFixed32), .expect_id = "0BMj1hgG+kE" },
    .{ .name = "sceAmprMeasureCommandSizeWaitOnCounter_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWaitOnCounter_04_00", &amprMeasureCommandSizeWaitOnCounter), .expect_id = "ClnsFLLLcss" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddress_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddress_04_00", &amprMeasureCommandSizeFixed32), .expect_id = "4fgtGfXDrFc" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromTimeCounter_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromTimeCounter_04_00", &amprMeasureCommandSizeWriteAddressFromTimeCounterOnCompletion), .expect_id = "gAtc79UTt5E" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromCounter_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromCounter_04_00", &amprMeasureCommandSizeWriteAddressFromCounterOnCompletion), .expect_id = "JYd9g9L+TmE" },
    .{ .name = "sceAmprMeasureCommandSizeWriteAddressFromCounterPair_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteAddressFromCounterPair_04_00", &amprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion), .expect_id = "2Hw8gjMdwSY" },
    .{ .name = "sceAmprMeasureCommandSizeWriteCounter_04_00", .function = trace.wrap("sceAmprMeasureCommandSizeWriteCounter_04_00", &amprMeasureCommandSizeWriteCounter), .expect_id = "I-Qm+MEso5c" },
    .{ .name = "sceAmprMeasureCommandSizeNop", .function = trace.wrap("sceAmprMeasureCommandSizeNop", &amprMeasureCommandSizeNop), .expect_id = "NNIZ-FMyz3M" },
    .{ .name = "sceAmprMeasureCommandSizeNopWithData", .function = trace.wrap("sceAmprMeasureCommandSizeNopWithData", &amprMeasureCommandSizeNopWithData), .expect_id = "Xp85BP3+BBI" },
    .{ .name = "sceAmprMeasureCommandSizeMapBegin", .function = trace.wrap("sceAmprMeasureCommandSizeMapBegin", &amprMeasureCommandSizeMapBegin), .expect_id = "kdFImtTD0hc" },
    .{ .name = "sceAmprMeasureCommandSizeMapDirectBegin", .function = trace.wrap("sceAmprMeasureCommandSizeMapDirectBegin", &amprMeasureCommandSizeMapDirectBegin), .expect_id = "qvbdJc7bG+s" },
    .{ .name = "sceAmprMeasureCommandSizeMapEnd", .function = trace.wrap("sceAmprMeasureCommandSizeMapEnd", &amprMeasureCommandSizePopMarker), .expect_id = "iwTNhyaemnw" },
    .{ .name = "sceAmprMeasureCommandSizeSetMarkerWithColor", .function = trace.wrap("sceAmprMeasureCommandSizeSetMarkerWithColor", &amprMeasureCommandSizeSetMarkerWithColor), .expect_id = "tmfr97+ED5I" },
    .{ .name = "sceAmprMeasureCommandSizeSetMarker", .function = trace.wrap("sceAmprMeasureCommandSizeSetMarker", &amprMeasureCommandSizeSetMarker), .expect_id = "VGkEj4d6-Kg" },
    .{ .name = "sceAmprMeasureCommandSizePushMarkerWithColor", .function = trace.wrap("sceAmprMeasureCommandSizePushMarkerWithColor", &amprMeasureCommandSizeSetMarkerWithColor), .expect_id = "3OfeY4pzDV0" },
    .{ .name = "sceAmprMeasureCommandSizePushMarker", .function = trace.wrap("sceAmprMeasureCommandSizePushMarker", &amprMeasureCommandSizeSetMarker), .expect_id = "0RdLmAh7WVo" },
    .{ .name = "sceAmprMeasureCommandSizePopMarker", .function = trace.wrap("sceAmprMeasureCommandSizePopMarker", &amprMeasureCommandSizePopMarker), .expect_id = "pbnNnahE8vk" },
    .{ .name = "sceAmprAmmMeasureAmmCommandSizeMap", .function = trace.wrap("sceAmprAmmMeasureAmmCommandSizeMap", &amprMeasureAmmCommandSizeMap), .expect_id = "6hbai6KIXkk" },
    .{ .name = "sceAmprAmmMeasureAmmCommandSizeMapWithGpuMaskId", .function = trace.wrap("sceAmprAmmMeasureAmmCommandSizeMapWithGpuMaskId", &amprMeasureAmmCommandSizeMapWithGpuMaskId), .expect_id = "m+fYyX8oFqw" },
    .{ .name = "sceAmprAmmMeasureAmmCommandSizeMapDirect", .function = trace.wrap("sceAmprAmmMeasureAmmCommandSizeMapDirect", &amprMeasureAmmCommandSizeMapDirect), .expect_id = "ZFDZoN9IbVU" },
    .{ .name = "sceAmprAmmMeasureAmmCommandSizeMapDirectWithGpuMaskId", .function = trace.wrap("sceAmprAmmMeasureAmmCommandSizeMapDirectWithGpuMaskId", &amprMeasureAmmCommandSizeMapDirectWithGpuMaskId), .expect_id = "KUjtdPZJo5I" },
    .{ .name = "sceAmprAmmMeasureAmmCommandSizeUnmap", .function = trace.wrap("sceAmprAmmMeasureAmmCommandSizeUnmap", &amprMeasureAmmCommandSizeUnmap), .expect_id = "Ayg6PIon2wA" },
    .{ .name = "sceAmprAmmGiveDirectMemory", .function = trace.wrap("sceAmprAmmGiveDirectMemory", &amprAmmGiveDirectMemory), .expect_id = "Q07J7XpvhrU" },
    .{ .name = "sceAmprAmmGetVirtualAddressRanges", .function = trace.wrap("sceAmprAmmGetVirtualAddressRanges", &amprAmmGetVirtualAddressRanges), .expect_id = "wkQR9+xTFKY" },
    .{ .name = "sceAmprAmmGetUsageStatsData", .function = trace.wrap("sceAmprAmmGetUsageStatsData", &amprAmmGetUsageStatsData), .expect_id = "KqiWXLgCVe0" },
    .{ .name = "sceAmprAmmSetPageTablePoolOccupancyNotificationThreshold", .function = trace.wrap("sceAmprAmmSetPageTablePoolOccupancyNotificationThreshold", &amprAmmSetPageTablePoolOccupancyNotificationThreshold), .expect_id = "touqMEt6qXQ" },
    .{ .name = "sceAmprAmmCommandBufferConstructor", .function = trace.wrap("sceAmprAmmCommandBufferConstructor", &amprAmmCommandBufferConstructor), .expect_id = "EDq5bqCqYpA" },
    .{ .name = "sceAmprAmmCommandBufferDestructor", .function = trace.wrap("sceAmprAmmCommandBufferDestructor", &amprAmmCommandBufferDestructor), .expect_id = "pvUFDOHilnE" },
    .{ .name = "sceAmprAmmCommandBufferMap", .function = trace.wrap("sceAmprAmmCommandBufferMap", &amprAmmCommandBufferMap), .expect_id = "JEVYGhDc97M" },
    .{ .name = "sceAmprAmmCommandBufferMapWithGpuMaskId", .function = trace.wrap("sceAmprAmmCommandBufferMapWithGpuMaskId", &amprAmmCommandBufferMapWithGpuMaskId), .expect_id = "ojBkmG7+CgE" },
    .{ .name = "sceAmprAmmCommandBufferMapDirect", .function = trace.wrap("sceAmprAmmCommandBufferMapDirect", &amprAmmCommandBufferMapDirect), .expect_id = "8TBE+9XCZbI" },
    .{ .name = "sceAmprAmmCommandBufferMapDirectWithGpuMaskId", .function = trace.wrap("sceAmprAmmCommandBufferMapDirectWithGpuMaskId", &amprAmmCommandBufferMapDirectWithGpuMaskId), .expect_id = "kOfZlhbVAkc" },
    .{ .name = "sceAmprAmmCommandBufferUnmap", .function = trace.wrap("sceAmprAmmCommandBufferUnmap", &amprAmmCommandBufferUnmap), .expect_id = "M-VFI2DJWQA" },
    .{ .name = "sceAmprAmmSubmitCommandBuffer", .function = trace.wrap("sceAmprAmmSubmitCommandBuffer", &amprAmmSubmitCommandBuffer), .expect_id = "lwS-7y3jcBI" },
    .{ .name = "sceAmprAmmSubmitCommandBuffer3", .function = trace.wrap("sceAmprAmmSubmitCommandBuffer3", &amprAmmSubmitCommandBufferAndGetId), .expect_id = "NnKhlMJtIsI" },
    .{ .name = "sceAmprAmmSubmitCommandBuffer2", .function = trace.wrap("sceAmprAmmSubmitCommandBuffer2", &amprAmmSubmitCommandBufferAndGetResult), .expect_id = "OJf3vCckPAM" },
    .{ .name = "sceAmprAmmWaitCommandBufferCompletion", .function = trace.wrap("sceAmprAmmWaitCommandBufferCompletion", &amprAmmWaitCommandBufferCompletion), .expect_id = "HXymib4T8gc" },
};

pub fn reset() void {
    agc_shader_registry.reset();
    agc_submit.reset();
    video_out.reset();
    random_state.store(0x9e37_79b9_7f4a_7c15, .monotonic);
    next_save_data_resource.store(1, .monotonic);
}

pub fn register(db: *symbols.Database, gpa: std.mem.Allocator) symbols.Error!void {
    try db.addLibrary(gpa, .{ .name = "libScePosix" }, .{ .name = "libkernel" }, &posix_exports);
    try db.addLibrary(gpa, .{ .name = "libSceRandom" }, .{ .name = "libSceRandom" }, &random_exports);
    try db.addLibrary(gpa, .{ .name = "libSceVideoOut" }, .{ .name = "libSceVideoOut" }, &video_out_exports);
    try db.addLibrary(gpa, .{ .name = "libSceAvPlayer" }, .{ .name = "libSceAvPlayer", .version_minor = 0 }, &av_player.exports);
    try db.addLibrary(gpa, .{ .name = "libSceAppContent" }, .{ .name = "libSceAppContentUtil" }, &app_content_exports);
    try db.addLibrary(gpa, .{ .name = "libSceNpManager" }, .{ .name = "libSceNpManager" }, &np_manager_exports);
    try db.addLibrary(gpa, .{ .name = "libSceNpUniversalDataSystem" }, .{ .name = "libSceNpUniversalDataSystem" }, &np_universal_data_system_exports);
    try db.addLibrary(gpa, .{ .name = "libSceRemoteplay" }, .{ .name = "libSceRemoteplay" }, &remoteplay_exports);
    try db.addLibrary(gpa, .{ .name = "libSceMouse" }, .{ .name = "libSceMouse" }, &mouse_exports);
    try db.addLibrary(gpa, .{ .name = "libSceSaveData_native" }, .{ .name = "libSceSaveData_native" }, &save_data_exports);
    try db.addLibrary(gpa, .{ .name = "libSceSysmodule" }, .{ .name = "libSceSysmodule" }, &sysmodule_bootstrap_exports);
    try db.addLibrary(gpa, .{ .name = "libSceAgc" }, .{ .name = "libSceAgc" }, &agc_exports);
    try db.addLibrary(gpa, .{ .name = "libSceAgcDriver" }, .{ .name = "libSceAgcDriver" }, &agc_driver_exports);
    // The submission entry points live apart from these, because unlike the
    // rest of this surface they read what the title passes rather than only
    // acknowledging it.
    try db.addLibrary(gpa, .{ .name = "libSceAgcDriver" }, .{ .name = "libSceAgcDriver" }, &agc_submit.exports);
    try db.addLibrary(gpa, .{ .name = "libSceAmpr" }, .{ .name = "libSceAmpr" }, &ampr_exports);
}

test "bootstrap AGC nop occupies exactly the width it was asked for" {
    for ([_]u32{ 2, 3, 16, 31 }) |requested| {
        var words: [32]u32 = @splat(0xdead_beef);
        var command_buffer = AgcCommandBuffer{
            .bottom = words[0..].ptr,
            .top = words[0..].ptr + words.len,
            .cursor_up = words[0..].ptr,
            .cursor_down = null,
            .callback = null,
            .user_data = null,
            .reserved_dwords = 0,
        };
        try std.testing.expectEqual(requested * @sizeOf(u32), agcCbNopGetSize(requested));
        try std.testing.expect(agcCbNop(&command_buffer, requested, 0, 0, 0, 0) != null);
        try std.testing.expectEqual(words[0..].ptr + requested, command_buffer.cursor_up.?);

        var walker = gpu.pm4.Walker.init(words[0..requested]);
        const packet = (try walker.next()).?;
        try std.testing.expectEqual(gpu.pm4.nop, packet.opcode);
        try std.testing.expectEqual(@as(usize, requested), packet.wordCount());
        try std.testing.expect((try walker.next()) == null);
    }

    // A width the writer refuses must be sized at zero, not at some default.
    try std.testing.expectEqual(@as(u32, 0), agcCbNopGetSize(1));
    try std.testing.expectEqual(@as(u32, 0), agcCbNopGetSize(0x4001));
}

test "bootstrap AGC jump emits the four-dword indirect-buffer packet" {
    var words: [4]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const target_address: u64 = 0x1234_5678_9abc_def0;
    try std.testing.expect(agcJump(&command_buffer, 1, 2, target_address, 0x184, 0) != null);
    try std.testing.expectEqual(words[0..].ptr + words.len, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(&words);
    const jump = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.indirect_buffer, jump.opcode);
    try std.testing.expectEqual(@as(usize, 4), jump.wordCount());
    try std.testing.expectEqual(@as(u32, @truncate(target_address)), jump.body[0]);
    try std.testing.expectEqual(@as(u32, @truncate(target_address >> 32)), jump.body[1]);
    try std.testing.expectEqual(@as(u32, 0x2f30_0184), jump.body[2]);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC release publishes a walkable custom fence packet" {
    var words: [8]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const address: u64 = 0x1234_5678_9abc_def0;
    const data: u64 = 0xfedc_ba98_7654_3210;
    try std.testing.expect(agcReleaseMem(
        &command_buffer,
        0x28,
        0x345,
        1,
        2,
        address,
        2,
        data,
        0,
        0,
        1,
        7,
    ) != null);

    var walker = gpu.pm4.Walker.init(&words);
    const release = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.custom.release_mem, gpu.pm4.customCode(release).?);
    try std.testing.expectEqual(@as(usize, 8), release.wordCount());
    try std.testing.expectEqual(@as(u32, @truncate(address)), release.body[2]);
    try std.testing.expectEqual(@as(u32, @truncate(address >> 32)), release.body[3]);
    try std.testing.expectEqual(@as(u32, @truncate(data)), release.body[4]);
    try std.testing.expectEqual(@as(u32, @truncate(data >> 32)), release.body[5]);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC wait packet keeps its copied address patchable" {
    var words: [7]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expect(agcWaitRegMem(&command_buffer, 0, 3, 0, 0, 0, 1, 0xffff_ffff, 16) != null);
    const patched_address: u64 = 0x0000_8833_0c05_00;
    try std.testing.expectEqual(errno.ok, agcWaitRegMemPatchAddress(@intFromPtr(&words), patched_address));

    var walker = gpu.pm4.Walker.init(&words);
    const wait = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.custom.wait_mem_32, gpu.pm4.customCode(wait).?);
    try std.testing.expectEqual(@as(u32, @truncate(patched_address)), wait.body[0]);
    try std.testing.expectEqual(@as(u32, @truncate(patched_address >> 32)), wait.body[1]);
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), wait.body[2]);
    try std.testing.expectEqual(@as(u32, 1), wait.body[3]);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC emits event acquire and patchable DMA packets" {
    var words: [48]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expect(agcEventWrite(&command_buffer, 16, 0) != null);
    const dma_command = agcDmaData(
        &command_buffer,
        0,
        3,
        0,
        0,
        2,
        0,
        0x1122_3344,
        256,
        1,
        1,
        0,
    ).?;
    try std.testing.expect(agcAcquireMem(&command_buffer, 1, 0, 0x9000, 0, 0x20, 40) != null);

    const used = (@intFromPtr(command_buffer.cursor_up.?) - @intFromPtr(words[0..].ptr)) / @sizeOf(u32);
    var walker = gpu.pm4.Walker.init(words[0..used]);
    const event = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.event_write, event.opcode);
    try std.testing.expectEqual(@as(u32, 0x410), event.body[0]);

    const dma = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.dma_data, dma.opcode);
    const dma_address = @intFromPtr(dma_command);
    try std.testing.expectEqual(errno.ok, agcDmaDataPatchDestination(dma_address, 0x1234_5678_9abc_def0));
    try std.testing.expectEqual(errno.ok, agcDmaDataPatchSource(dma_address, 0xfedc_ba98_7654_3210));
    try std.testing.expectEqual(@as(u32, 0x9abc_def0), dma.body[3]);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), dma.body[4]);
    try std.testing.expectEqual(@as(u32, 0x7654_3210), dma.body[1]);
    try std.testing.expectEqual(@as(u32, 0xfedc_ba98), dma.body[2]);

    const acquire = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.custom.acquire_mem, gpu.pm4.customCode(acquire).?);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), acquire.body[0]);
    try std.testing.expectEqual(@as(u32, 1), acquire.body[5]);
    try std.testing.expectEqual(@as(u32, 0x9000), acquire.body[6]);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC async transfer waits for published data before copying it" {
    const Host = struct {
        bytes: [256]u8 = @splat(0),
        const base: u64 = 0x2000_000400;
        fn read(context: ?*anyopaque, address: u64, destination: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address < base or address - base > self.bytes.len or destination.len > self.bytes.len - (address - base)) return false;
            @memcpy(destination, self.bytes[@intCast(address - base)..][0..destination.len]);
            return true;
        }
        fn write(context: ?*anyopaque, address: u64, source: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address < base or address - base > self.bytes.len or source.len > self.bytes.len - (address - base)) return false;
            @memcpy(self.bytes[@intCast(address - base)..][0..source.len], source);
            return true;
        }
        fn buffer(words: []u32) AgcCommandBuffer {
            return .{ .bottom = words.ptr, .top = words.ptr + words.len, .cursor_up = words.ptr, .cursor_down = null, .callback = null, .user_data = null, .reserved_dwords = 0 };
        }
    };
    var host = Host{};
    const backend = gpu.DcbBackend{ .context = &host, .vtable = &.{ .read = Host.read, .write = Host.write } };
    var consumer_words: [24]u32 = @splat(0xdead_beef);
    var consumer_buffer = Host.buffer(&consumer_words);
    try std.testing.expect(agcAcbAcquireMem(&consumer_buffer, 0x280, Host.base, 0x100, 400) != null);
    try std.testing.expect(agcAcbWaitRegMem(&consumer_buffer, 0, 3, 0, Host.base, 3, 0xffff_ffff, 400) != null);
    try std.testing.expect(agcAcbDmaData(&consumer_buffer, 3, 2, Host.base + 0x20, 3, 1, Host.base + 0x10, 8, 1, 1) != null);
    try std.testing.expect(agcEventWrite(&consumer_buffer, 7, 0) != null);
    try std.testing.expectEqual(consumer_words[0..].ptr + 24, consumer_buffer.cursor_up.?);
    var state = gpu.State{};
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = std.testing.allocator };
    const blocked = try executor.execute(&consumer_words);
    try std.testing.expectEqual(gpu.executor.Status.blocked, blocked.status);
    try std.testing.expectEqual(@as(u64, 0), state.dma_data_count);
    try std.testing.expectEqual(@as(u32, 0x280), state.last_acquire.?.gcr_control);
    try std.testing.expectEqual(@as(u8, 1), state.last_acquire.?.engine);

    var producer_words: [11]u32 = @splat(0xdead_beef);
    var producer_buffer = Host.buffer(&producer_words);
    var values = [_]u32{ 0x1122_3344, 0xaabb_ccdd };
    try std.testing.expect(agc.writeDataAcb(@ptrCast(&producer_buffer), 2, 2, Host.base + 0x10, &values, 2, 0, 1) != null);
    const signal = [_]u32{3};
    try std.testing.expect(agc.writeData(@ptrCast(&producer_buffer), 4, 2, Host.base, &signal, 1, 0, 1) != null);
    @memset(&values, 0); // Commands own the copied payload, not its source pointer.
    var producer_state = gpu.State{};
    var producer = gpu.DcbExecutor{ .state = &producer_state, .backend = backend, .allocator = std.testing.allocator };
    _ = try producer.execute(&producer_words);
    const completed = try executor.resumeFrom(&consumer_words, blocked.continuation.?);
    try std.testing.expectEqual(gpu.executor.Status.complete, completed.status);
    try std.testing.expectEqual(@as(u64, 1), state.dma_data_count);
    try std.testing.expectEqual(@as(u64, 1), state.event_count);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, host.bytes[0x20..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xaabb_ccdd), std.mem.readInt(u32, host.bytes[0x24..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 24), agc.writeDataGetSize(2));
    try std.testing.expectEqual(@as(u32, 28), agc.dmaDataGetSize());
    try std.testing.expectEqual(@as(u32, 32), agc.acquireMemGetSize());
    // Address-increment disable writes every payload word to the same word.
    producer_buffer = Host.buffer(&producer_words);
    const repeated = [_]u32{ 5, 6, 7 };
    try std.testing.expect(agc.writeData(@ptrCast(&producer_buffer), 4, 0, Host.base + 0x30, &repeated, 3, 1, 1) != null);
    _ = try producer.execute(producer_words[0..7]);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, host.bytes[0x30..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, host.bytes[0x34..][0..4], .little));

    // Commands can be constructed before their destination is known. Patch
    // the retained packet, preserving its control and payload, then execute it.
    producer_buffer = Host.buffer(&producer_words);
    const embedded = agc.writeData(@ptrCast(&producer_buffer), 4, 0, 0, &repeated, 3, 0, 0).?;
    const old_control = embedded[1];
    try std.testing.expectEqual(errno.ok, agcWriteDataPatchSetAddressOrOffset(@intFromPtr(embedded), Host.base + 0x40));
    try std.testing.expectEqual(old_control, embedded[1]);
    try std.testing.expectEqualSlices(u32, &repeated, embedded[4..7]);
    _ = try producer.execute(producer_words[0..7]);
    for (repeated, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(u32, host.bytes[0x40 + i * 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, host.bytes[0x4c..][0..4], .little));
    embedded[0] = 0xc003_1000;
    const invalid = producer_words;
    try std.testing.expectEqual(graphics_error_invalid_packet, agcWriteDataPatchSetAddressOrOffset(@intFromPtr(embedded), 0));
    try std.testing.expectEqualSlices(u32, &invalid, &producer_words);
    try std.testing.expectEqual(errno.KernelError.efault.raw(), agcWriteDataPatchSetAddressOrOffset(0, Host.base));
}

test "bootstrap AGC emits exact dispatch draw and instance packets" {
    var words: [48]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expect(agcDispatch(&command_buffer, 3, 5, 7, 0, 0) != null);
    try std.testing.expect(agcDrawIndex(&command_buffer, 6, 0x1234_5600, 0x4000_0000, 0, 0) != null);
    try std.testing.expect(agcSetNumInstances(&command_buffer, 2, 0, 0, 0, 0) != null);
    try std.testing.expectEqual(words[0..].ptr + 13, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(words[0..13]);
    const dispatch = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.dispatch_direct, dispatch.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 3, 5, 7, 0x41 }, dispatch.body);

    const draw = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.draw_index_2, draw.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 6, 0x1234_5600, 0, 6, 0 }, draw.body);

    const instances = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.num_instances, instances.opcode);
    try std.testing.expectEqualSlices(u32, &.{2}, instances.body);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC emits exact draw-index-auto packet" {
    var words: [3]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expectEqual(@as(u32, 12), agcDrawIndexAutoGetSize());
    try std.testing.expect(agcDrawIndexAuto(&command_buffer, 3, 0x4000_0000) != null);
    try std.testing.expectEqual(words[0..].ptr + words.len, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(&words);
    const draw = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.draw_index_auto, draw.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 3, 0x2 }, draw.body);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC emits indexed-buffer state and offset draw packets" {
    var words: [13]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const address: u64 = 0x1234_5678_9abc_def0;
    try std.testing.expect(agcSetIndexBuffer(&command_buffer, address) != null);
    try std.testing.expect(agcSetIndexCount(&command_buffer, 0x200) != null);
    try std.testing.expect(agcSetIndexTypeIndexed(&command_buffer, 2, 1, 1) != null);
    try std.testing.expectEqual(@as(u32, 20), agcDrawIndexOffsetGetSize());
    try std.testing.expect(agcDrawIndexOffset(&command_buffer, 5, 12, 0) != null);
    try std.testing.expectEqual(words[0..].ptr + words.len, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(&words);
    const base = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.index_base, base.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 0x9abc_def0, 0x1234_5678 }, base.body);

    const count = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.index_buffer_size, count.opcode);
    try std.testing.expectEqualSlices(u32, &.{0x200}, count.body);

    const index_type = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.set_uconfig_reg_index, index_type.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 0x2000_0243, 0x4442 }, index_type.body);

    const draw = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.draw_index_offset_2, draw.opcode);
    try std.testing.expectEqualSlices(u32, &.{ 12, 5, 12, 0 }, draw.body);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC emits set-base and indirect draw packets" {
    var words: [14]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expectEqual(@as(u32, 16), agc.setBaseDrawIndirectArgsGetSize());
    try std.testing.expectEqual(@as(u32, 20), agc.drawIndirectGetSize());
    try std.testing.expectEqual(@as(u32, 40), agc.drawIndexIndirectMultiGetSize());
    try std.testing.expect(agcSetBaseIndirectArgs(&command_buffer, 0, 0x1234_5678_9abc_def0) != null);
    try std.testing.expect(agcDrawIndirect(&command_buffer, 0x40, 0) != null);
    try std.testing.expect(agcDrawIndexIndirect(&command_buffer, 0x80, 0) != null);
    try std.testing.expectEqual(words[0..].ptr + words.len, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(&words);
    const base = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.set_base, base.opcode);
    try std.testing.expect(!base.compute);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0x9abc_def0, 0x1234_5678 }, base.body);

    const draw = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.draw_indirect, draw.opcode);
    const draw_spec = gpu.pm4.decodeIndirectDrawSpec(draw).?;
    try std.testing.expect(!draw_spec.indexed);
    try std.testing.expectEqual(@as(u32, 0x40), draw_spec.data_offset);

    const indexed = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.draw_index_indirect, indexed.opcode);
    const indexed_spec = gpu.pm4.decodeIndirectDrawSpec(indexed).?;
    try std.testing.expect(indexed_spec.indexed);
    try std.testing.expectEqual(@as(u32, 0x80), indexed_spec.data_offset);
    try std.testing.expect((try walker.next()) == null);
}

test "bootstrap AGC emits exact native indirect register packets" {
    var words: [48]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const address: u64 = 0x1234_5678_9abc_def0;
    try std.testing.expect(agcSetCxRegistersIndirect(&command_buffer, address, 7, 0, 0, 0) != null);
    try std.testing.expect(agcSetShRegistersIndirect(&command_buffer, address + 8, 11, 0, 0, 0) != null);
    try std.testing.expect(agcSetUcRegistersIndirect(&command_buffer, address + 16, 3, 0, 0, 0) != null);
    try std.testing.expectEqual(words[0..].ptr + 15, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(words[0..15]);
    const expected = [_]u8{
        gpu.pm4.set_context_reg_indirect,
        gpu.pm4.set_sh_reg_indirect,
        gpu.pm4.set_uconfig_reg_indirect,
    };
    for (expected) |opcode| try std.testing.expectEqual(opcode, (try walker.next()).?.opcode);
    try std.testing.expect((try walker.next()) == null);
    try std.testing.expectEqual(@as(u32, @truncate(address)) & 0xffff_fffc, words[1]);
    try std.testing.expectEqual(@as(u32, @truncate(address >> 32)), words[2]);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), words[3]);
    try std.testing.expectEqual(@as(u32, 7), words[4]);
}

test "bootstrap AGC patches native indirect register packets" {
    var words: [48]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const cx_command = agcSetCxRegistersIndirect(&command_buffer, 8, 0, 0, 0, 0).?;
    const sh_command = agcSetShRegistersIndirect(&command_buffer, 8, 0, 0, 0, 0).?;
    const uc_command = agcSetUcRegistersIndirect(&command_buffer, 8, 0, 0, 0, 0).?;

    const cx_address: u64 = 0x1234_5678_9abc_def1;
    const sh_address: u64 = 0x2234_5678_8765_4322;
    const uc_address: u64 = 0x3234_5678_1020_3043;
    try std.testing.expectEqual(errno.ok, agcSetCxRegIndirectPatchSetAddress(@intFromPtr(cx_command), cx_address));
    try std.testing.expectEqual(errno.ok, agcSetShRegIndirectPatchSetAddress(@intFromPtr(sh_command), sh_address));
    try std.testing.expectEqual(errno.ok, agcSetUcRegIndirectPatchSetAddress(@intFromPtr(uc_command), uc_address));
    try std.testing.expectEqual(errno.ok, agcSetCxRegIndirectPatchAddRegisters(@intFromPtr(cx_command), 10));
    try std.testing.expectEqual(errno.ok, agcSetCxRegIndirectPatchAddRegisters(@intFromPtr(cx_command), 5));
    try std.testing.expectEqual(errno.ok, agcSetShRegIndirectPatchSetNumRegisters(@intFromPtr(sh_command), 0x400b));
    try std.testing.expectEqual(errno.ok, agcSetUcRegIndirectPatchAddRegisters(@intFromPtr(uc_command), 3));

    try std.testing.expectEqual(@as(u32, @truncate(cx_address)) & 0xffff_fffc, cx_command[1]);
    try std.testing.expectEqual(@as(u32, @truncate(cx_address >> 32)), cx_command[2]);
    try std.testing.expectEqual(@as(u32, 15), cx_command[4] & 0x3fff);
    try std.testing.expectEqual(@as(u32, @truncate(sh_address)) & 0xffff_fffc, sh_command[1]);
    try std.testing.expectEqual(@as(u32, 11), sh_command[4] & 0x3fff);
    try std.testing.expectEqual(@as(u32, @truncate(uc_address)) & 0xffff_fffc, uc_command[1]);
    try std.testing.expectEqual(@as(u32, 3), uc_command[4] & 0x3fff);
    try std.testing.expectEqual(
        graphics_error_invalid_packet,
        agcSetShRegIndirectPatchAddRegisters(@intFromPtr(cx_command), 1),
    );
}

test "VideoOut EOP flip waits for its own AGC label and retires once" {
    agc_submit.reset();
    video_out.reset();
    defer agc_submit.reset();
    defer video_out.reset();
    try std.testing.expect(video_out.open(0));
    var pixels: [2]u32 = @splat(0);
    const buffers = [_]video_out.Buffer{
        .{ .data = &pixels[0], .metadata = null, .reserved = .{ null, null } },
        .{ .data = &pixels[1], .metadata = null, .reserved = .{ null, null } },
    };
    try video_out.registerBuffers(0, 0, &buffers, .{ .width = 1, .height = 1 }, 0);
    const base = video_out.labelAddress(1).?;
    const label = base + @sizeOf(u64);
    try std.testing.expectEqual(video_out_error_invalid_index, videoOutSubmitEopFlip(1, 2, 1, 99, 0));
    try std.testing.expectEqual(errno.ok, videoOutSubmitEopFlip(1, 1, 1, 123, 0));
    try std.testing.expectEqual(video_out_error_slot_occupied, videoOutSubmitEopFlip(1, 1, 1, 456, 0));
    try std.testing.expectEqual(@as(i32, 1), videoOutIsFlipPending(1));
    try std.testing.expectEqual(@as(u64, 0), video_out.status(1).?.count);
    try std.testing.expectEqual(@as(?i64, null), video_out.lastFlipArgument());

    // The native driver writes a 64-bit one with an interrupt. A different
    // slot and an ordinary write to this slot must both leave the flip queued.
    const unrelated = [_]u32{
        0xc006_4900, 0x620_0504, 0x4201_0000, @truncate(base),  @truncate(base >> 32),  1, 0, 0,
        0xc006_4900, 0x620_0504, 0x4001_0000, @truncate(label), @truncate(label >> 32), 1, 0, 0,
    };
    try std.testing.expect(agc_submit.submitDeviceStream(&unrelated).completed);
    try std.testing.expectEqual(@as(u64, 0), video_out.status(1).?.count);
    try std.testing.expectEqual(@as(i32, 1), video_out.status(1).?.flip_pending_count);
    const release = [_]u32{ 0xc006_4900, 0x620_0504, 0x4201_0000, @truncate(label), @truncate(label >> 32), 1, 0, 0 };
    try std.testing.expect(agc_submit.submitDeviceStream(&release).completed);
    try std.testing.expectEqual(@as(i32, 0), videoOutIsFlipPending(1));
    try std.testing.expectEqual(@as(i32, 1), video_out.status(1).?.current_buffer);
    try std.testing.expectEqual(@as(?i64, 123), video_out.lastFlipArgument());
    try std.testing.expect(agc_submit.submitDeviceStream(&release).completed);
    try std.testing.expectEqual(@as(u64, 1), video_out.status(1).?.count);

    // A replacement registration must not inherit the previous request.
    try std.testing.expectEqual(errno.ok, videoOutSubmitEopFlip(1, 1, 1, 789, 0));
    try video_out.unregisterBuffers(0);
    try video_out.registerBuffers(0, 0, &buffers, .{ .width = 1, .height = 1 }, 0);
    try std.testing.expectEqual(@as(i32, 0), videoOutIsFlipPending(1));
    try std.testing.expect(agc_submit.submitDeviceStream(&release).completed);
    try std.testing.expectEqual(@as(u64, 1), video_out.status(1).?.count);
}

test "bootstrap AGC emits a backend-visible flip packet" {
    var words: [6]u32 = @splat(0xdead_beef);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    const argument: i64 = @bitCast(@as(u64, 0x0123_4567_89ab_cdef));
    try std.testing.expect(agcSetFlip(&command_buffer, 4, -2, 1, argument) != null);

    var walker = gpu.pm4.Walker.init(&words);
    const flip = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.nop, flip.opcode);
    try std.testing.expectEqual(@as(?u6, gpu.pm4.custom.flip), gpu.pm4.customCode(flip));
    try std.testing.expectEqualSlices(u32, &.{
        4,
        @bitCast(@as(i32, -2)),
        1,
        0x89ab_cdef,
        0x0123_4567,
    }, flip.body);
    try std.testing.expect((try walker.next()) == null);
}

test "recording the next AGC flip does not submit it with the previous frame" {
    // The native SDK probes retirement metadata after the public descriptor.
    // Provide an empty envelope instead of unrelated unit-test stack values.
    const Descriptor = extern struct {
        submission: agc_submit.Submission,
        padding: [0x50]u8 = @splat(0),
    };
    const Probe = struct {
        arguments: [2]i64 = @splat(0),
        count: usize = 0,
        events: usize = 0,

        fn read(_: ?*anyopaque, _: u64, _: []u8) bool {
            return false;
        }
        fn write(_: ?*anyopaque, _: u64, _: []const u8) bool {
            return false;
        }
        fn event(context: ?*anyopaque, _: gpu.state.EventWrite) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.events += 1;
            return true;
        }
        fn flip(context: ?*anyopaque, value: gpu.state.Flip) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.count >= self.arguments.len) return false;
            self.arguments[self.count] = value.argument;
            self.count += 1;
            return true;
        }
    };
    const vtable = gpu.DcbBackend.VTable{ .read = Probe.read, .write = Probe.write, .flip = Probe.flip, .event = Probe.event };
    const submit: *const fn (?*const agc_submit.Submission) callconv(abi.guest) i32 = comptime blk: {
        for (agc_submit.exports) |entry| {
            if (std.mem.eql(u8, entry.name, "sceAgcDriverSubmitDcb")) break :blk @ptrCast(entry.function);
        }
        @compileError("missing SubmitDcb export");
    };
    agc_submit.reset();
    video_out.reset();
    defer agc_submit.reset();
    defer video_out.reset();
    try std.testing.expect(video_out.open(0));
    var display: [64]u8 = @splat(0);
    const buffers = [_]video_out.Buffer{.{ .data = &display, .metadata = null, .reserved = .{ null, null } }};
    try video_out.registerBuffers(0, 0, &buffers, .{ .width = 4, .height = 4, .pitch_in_pixels = 4 }, 0);
    var probe = Probe{};
    agc_submit.attachBackend(.{ .context = &probe, .vtable = &vtable });

    var frames: [2][6]u32 = @splat(@splat(0));
    for (&frames, 0..) |*words, index| {
        var command_buffer = AgcCommandBuffer{
            .bottom = words[0..].ptr,
            .top = words[0..].ptr + words.len,
            .cursor_up = words[0..].ptr,
            .cursor_down = null,
            .callback = null,
            .user_data = null,
            .reserved_dwords = 0,
        };
        try std.testing.expect(agcSetFlip(&command_buffer, 1, 0, 1, @intCast(index + 40)) != null);
    }
    try std.testing.expectEqual(@as(usize, 0), probe.count);
    // The producer has recorded frame 41 before the consumer submits 40.
    // Completing 40 must neither execute nor present the unsubmitted 41.
    for (&frames, 0..) |*words, index| {
        var descriptor: Descriptor = .{ .submission = .{ .address = words[0..].ptr, .word_count = words.len, .reserved = 0 } };
        try std.testing.expectEqual(errno.ok, submit(&descriptor.submission));
        try std.testing.expectEqual(index + 1, probe.count);
        try std.testing.expectEqual(@as(i64, @intCast(index + 40)), probe.arguments[index]);
        try std.testing.expectEqual(@as(u64, @intCast(index + 1)), video_out.status(1).?.count);
    }
    // Two frames may also share one arena. A flip already consumed by the
    // submitted prefix forbids recovery of the next frame in that allocation.
    probe.count = 0;
    var shared: [12]u32 = @splat(0);
    var shared_builder = AgcCommandBuffer{
        .bottom = &shared,
        .top = shared[0..].ptr + shared.len,
        .cursor_up = &shared,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expect(agcSetFlip(&shared_builder, 1, 0, 1, 50) != null);
    try std.testing.expect(agcSetFlip(&shared_builder, 1, 0, 1, 51) != null);
    var first: Descriptor = .{ .submission = .{ .address = &shared, .word_count = 6, .reserved = 0 } };
    try std.testing.expectEqual(errno.ok, submit(&first.submission));
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    var second: Descriptor = .{ .submission = .{ .address = shared[0..].ptr + 6, .word_count = 6, .reserved = 0 } };
    try std.testing.expectEqual(errno.ok, submit(&second.submission));
    try std.testing.expectEqualSlices(i64, &.{ 50, 51 }, &probe.arguments);
    try std.testing.expectEqual(@as(usize, 2), probe.count);

    // Keep the SDK workaround for a descriptor frozen before its appended
    // flip, and execute the prefix event exactly once rather than replaying it.
    probe.count = 0;
    var appended: [8]u32 = @splat(0);
    appended[0] = pm4Header(gpu.pm4.event_write, 1);
    appended[1] = 0x20;
    var appended_builder = AgcCommandBuffer{
        .bottom = &appended,
        .top = appended[0..].ptr + appended.len,
        .cursor_up = appended[0..].ptr + 2,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expect(agcSetFlip(&appended_builder, 1, 0, 1, 60) != null);
    var prefix: Descriptor = .{ .submission = .{ .address = &appended, .word_count = 2, .reserved = 0 } };
    try std.testing.expectEqual(errno.ok, submit(&prefix.submission));
    try std.testing.expectEqual(@as(usize, 1), probe.events);
    try std.testing.expectEqual(@as(usize, 1), probe.count);
    try std.testing.expectEqual(@as(i64, 60), probe.arguments[0]);
}

test "bootstrap AGC shader range uses its exact variable packet size" {
    var words: [24]u32 = @splat(0xdead_beef);
    var values: [16]u32 = undefined;
    for (&values, 0..) |*value, index| value.* = @intCast(0x100 + index);
    var command_buffer = AgcCommandBuffer{
        .bottom = words[0..].ptr,
        .top = words[0..].ptr + words.len,
        .cursor_up = words[0..].ptr,
        .cursor_down = null,
        .callback = null,
        .user_data = null,
        .reserved_dwords = 0,
    };
    try std.testing.expectEqual(@as(u32, 72), agcSetShRegisterRangeDirectGetSize(values.len));
    try std.testing.expect(agcSetShRegisterRangeDirect(
        &command_buffer,
        0x240,
        @intFromPtr(&values),
        values.len,
        0,
        0,
    ) != null);
    try std.testing.expectEqual(words[0..].ptr + 18, command_buffer.cursor_up.?);

    var walker = gpu.pm4.Walker.init(words[0..18]);
    const packet = (try walker.next()).?;
    try std.testing.expectEqual(gpu.pm4.set_sh_reg, packet.opcode);
    try std.testing.expectEqual(@as(usize, 18), packet.wordCount());
    try std.testing.expectEqual(@as(u32, 0x240), packet.body[0]);
    try std.testing.expectEqualSlices(u32, &values, packet.body[1..]);
    try std.testing.expect((try walker.next()) == null);
}

test "shader creation relocates its header and builds primitive state" {
    var header: [shader_structure_size]u8 align(8) = @splat(0);
    var registers = [_]ShaderRegister{
        .{ .offset = 0x0c8, .value = 0x100 },
        .{ .offset = 0x0c9, .value = 0xabcd_ef00 },
    };
    var specials = [_]ShaderRegister{
        .{ .offset = 0x100, .value = 1 },
        .{ .offset = 0x101, .value = 2 },
        .{ .offset = 0x102, .value = 3 },
        .{ .offset = 0x103, .value = 4 },
        .{ .offset = 0x104, .value = 5 },
        .{ .offset = 0x105, .value = 6 },
    };
    var code: [16]u8 align(256) = @splat(0);

    std.mem.writeInt(u32, header[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, header[4..8], shader_version, .little);
    header[shader_type_offset] = 2;
    header[shader_sh_register_count_offset] = registers.len;

    const header_address = @intFromPtr(&header);
    const register_field = header_address + shader_sh_registers_offset;
    const specials_field = header_address + shader_specials_offset;
    @as(*u64, @ptrFromInt(register_field)).* = @intFromPtr(&registers) -% register_field;
    @as(*u64, @ptrFromInt(specials_field)).* = @intFromPtr(&specials) -% specials_field;

    var shader: ?*anyopaque = null;
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreateShader(&shader, &header, @ptrCast(&code)),
    );
    try std.testing.expectEqual(@intFromPtr(&header), @intFromPtr(shader.?));
    try std.testing.expectEqual(@intFromPtr(&registers), @as(*const u64, @ptrFromInt(register_field)).*);
    try std.testing.expectEqual(@intFromPtr(&specials), @as(*const u64, @ptrFromInt(specials_field)).*);
    try std.testing.expectEqual(@intFromPtr(&code), @as(*const u64, @ptrFromInt(header_address + shader_code_offset)).*);
    const expected_program_address = @intFromPtr(&code) + 0x1_0000;
    try std.testing.expectEqual(@as(u32, @truncate(expected_program_address >> 8)), registers[0].value);
    try std.testing.expectEqual(
        @as(u32, 0xabcd_ef00) | @as(u32, @truncate(expected_program_address >> 40)),
        registers[1].value,
    );
    try std.testing.expectEqual(@as(?u64, header_address), agc_shader_registry.find(@intFromPtr(&code)));
    try std.testing.expectEqual(@as(?u64, header_address), agc_shader_registry.find(expected_program_address));

    var cx: [2]ShaderRegister = undefined;
    var uc: [0x20]ShaderRegister = @splat(.{
        .offset = 0xdead_beef,
        .value = 0xdead_beef,
    });
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreatePrimState(&cx, &uc, null, @ptrCast(&header), 4, 0),
    );
    try std.testing.expectEqual(specials[1], cx[0]);
    try std.testing.expectEqual(specials[4], cx[1]);
    try std.testing.expectEqual(specials[0], uc[0]);
    try std.testing.expectEqual(specials[5], uc[1]);
    try std.testing.expectEqual(@as(u32, 0x242), uc[2].offset);
    try std.testing.expectEqual(@as(u32, 4), uc[2].value);
    for (uc[3..]) |entry| {
        try std.testing.expectEqual(ShaderRegister{ .offset = 0xdead_beef, .value = 0xdead_beef }, entry);
    }
}

test "AGC primitive state preserves fused hull stages and tessellator input layout" {
    var gs: [shader_structure_size]u8 align(8) = @splat(0);
    var hs: [shader_structure_size]u8 align(8) = @splat(0);
    hs[shader_type_offset] = 3;
    var gs_specials = [_]ShaderRegister{
        .{ .offset = 0x25b, .value = 0x12345 },
        .{ .offset = 0x2d5, .value = 0x0200_2008 }, // NGG domain shader
        .{ .offset = 0, .value = 0 },
        .{ .offset = 0, .value = 0 },
        .{ .offset = 0x29b, .value = 0 },
        .{ .offset = 0x25c, .value = 0x11 },
    };
    var hs_specials = gs_specials;
    hs_specials[1].value = 0x0020_0005; // LS + HS + HS_W32_EN
    hs_specials[4].value = 2; // triangles produced by the tessellator
    hs_specials[5].value = 0x22;
    writeGuestU64(@intFromPtr(&gs) + shader_specials_offset, @intFromPtr(&gs_specials));
    writeGuestU64(@intFromPtr(&hs) + shader_specials_offset, @intFromPtr(&hs_specials));
    const sentinel = ShaderRegister{ .offset = 0xdead_beef, .value = 0xdead_beef };
    var cx: [3]ShaderRegister = @splat(sentinel);
    var uc: [4]ShaderRegister = @splat(sentinel);
    try std.testing.expectEqual(errno.ok, agcCreatePrimState(&cx, &uc, &hs, &gs, 9, 0));
    try std.testing.expectEqual(ShaderRegister{ .offset = 0x2d5, .value = 0x0220_200d }, cx[0]);
    try std.testing.expectEqual(ShaderRegister{ .offset = 0x29b, .value = 2 }, cx[1]);
    try std.testing.expectEqual(gs_specials[0], uc[0]);
    try std.testing.expectEqual(ShaderRegister{ .offset = 0x25c, .value = 0x22 }, uc[1]);
    try std.testing.expectEqual(ShaderRegister{ .offset = 0x242, .value = 9 }, uc[2]);
    try std.testing.expectEqual(sentinel, cx[2]);
    try std.testing.expectEqual(sentinel, uc[3]);

    // With a geometry stage after TES, its output topology takes precedence.
    gs_specials[1].value |= 0x20;
    gs_specials[4].value = 1;
    try std.testing.expectEqual(errno.ok, agcCreatePrimState(&cx, null, &hs, &gs, 9, 0));
    try std.testing.expectEqual(@as(u32, 0x0220_202d), cx[0].value);
    try std.testing.expectEqual(gs_specials[4], cx[1]);
    try std.testing.expectEqual(errno.ok, agcCreatePrimState(null, &uc, &hs, &gs, 9, 0));
    try std.testing.expectEqual(hs_specials[5], uc[1]);

    cx = @splat(sentinel);
    uc = @splat(sentinel);
    hs[shader_type_offset] = 2;
    try std.testing.expectEqual(invalid_argument, agcCreatePrimState(&cx, &uc, &hs, &gs, 9, 0));
    for (cx) |entry| try std.testing.expectEqual(sentinel, entry);
    for (uc) |entry| try std.testing.expectEqual(sentinel, entry);
}

test "AGC interpolant mapping initializes all entries and matches shader semantics" {
    var ps: [shader_structure_size]u8 align(4) = @splat(0);
    var gs: [shader_structure_size]u8 align(4) = @splat(0);
    const inputs = [_]u32{ 0, 1, 2, 3, 4, 0x0040_0005 };
    const outputs = [_]u32{ 0x505, 0x404, 0x303, 0x202, 0x101, 0 };
    writeGuestU64(@intFromPtr(&ps) + shader_input_semantics_offset, @intFromPtr(&inputs));
    writeGuestU64(@intFromPtr(&gs) + shader_output_semantics_offset, @intFromPtr(&outputs));
    std.mem.writeInt(u32, ps[0x50..0x54], inputs.len, .little);
    std.mem.writeInt(u16, gs[0x56..0x58], outputs.len, .little);
    var registers: [32]ShaderRegister = @splat(.{ .offset = 0xdead_beef, .value = 0xdead_beef });
    try std.testing.expectEqual(errno.ok, agcCreateInterpolantMapping2(&registers, &gs, &ps));
    for (registers, 0..) |entry, index| {
        try std.testing.expectEqual(@as(u32, @intCast(0x191 + index)), entry.offset);
        try std.testing.expectEqual(@as(u32, @intCast(index)) | @as(u32, if (index == 5) 0x400 else 0), entry.value);
    }
    try std.testing.expectEqual(errno.ok, agcCreateInterpolantMapping2(&registers, null, null));
    for (registers, 0..) |entry, index| try std.testing.expectEqual(@as(u32, @intCast(index)), entry.value);
    std.mem.writeInt(u32, ps[0x50..0x54], 33, .little);
    try std.testing.expectEqual(invalid_argument, agcCreateInterpolantMapping2(&registers, &gs, &ps));
    std.mem.writeInt(u32, ps[0x50..0x54], 1, .little);
    writeGuestU64(@intFromPtr(&ps) + shader_input_semantics_offset, 0);
    try std.testing.expectEqual(errno.KernelError.efault.raw(), agcCreateInterpolantMapping2(&registers, &gs, &ps));
}

test "legacy AGC interpolants skip unused exports when linking clipped UI" {
    var ps: [shader_structure_size]u8 align(8) = @splat(0);
    var gs: [shader_structure_size]u8 align(8) = @splat(0);
    // POSITION is still exported as PARAM2; the clipping mask is PARAM3.
    const inputs = [_]u32{ 0xf, 0x10, 0x12 };
    const outputs = [_]u32{ 0xf, 0x110, 0x211, 0x312 };
    writeGuestU64(@intFromPtr(&ps) + shader_input_semantics_offset, @intFromPtr(&inputs));
    writeGuestU64(@intFromPtr(&gs) + shader_output_semantics_offset, @intFromPtr(&outputs));
    std.mem.writeInt(u32, ps[0x50..0x54], inputs.len, .little);
    std.mem.writeInt(u16, gs[0x56..0x58], outputs.len, .little);
    var registers: [32]ShaderRegister = @splat(.{ .offset = 0, .value = 0 });
    try std.testing.expectEqual(errno.ok, agcCreateInterpolantMapping(&registers, &gs, &ps));
    try std.testing.expectEqual(@as(u32, 0), registers[0].value);
    try std.testing.expectEqual(@as(u32, 1), registers[1].value);
    try std.testing.expectEqual(@as(u32, 3), registers[2].value);
    for (registers, 0..) |entry, index| try std.testing.expectEqual(@as(u32, @intCast(0x191 + index)), entry.offset);
    try std.testing.expectEqual(@as(u32, 0x0138_0407), legacyInterpolantControl(0x4110_0012, 0x0010_0712));
    try std.testing.expectEqual(@as(u32, 0x320), legacyInterpolantControl(0x3000_0012, null));
}

test "AGC interpolants encode defaults flat shading and packed halves" {
    try std.testing.expectEqual(@as(u32, 7), interpolantControl(0x12, 0x712));
    try std.testing.expectEqual(@as(u32, 0x407), interpolantControl(0x0040_0012, 0x712));
    try std.testing.expectEqual(@as(u32, 0x627), interpolantControl(0x2100_0012, 0x712));
    try std.testing.expectEqual(@as(u32, 0x320), interpolantControl(0x3040_0012, null));
    try std.testing.expectEqual(@as(u32, 0x0118_0007), interpolantControl(0x0010_0012, 0x0010_0712));
    try std.testing.expectEqual(@as(u32, 0x0228_0107), interpolantControl(0x4020_0012, 0x0020_0712));
    try std.testing.expectEqual(@as(u32, 0x0358_0320), interpolantControl(0xb030_0012, null));
}

test "shader creation accepts a fused front half without program registers" {
    var header: [shader_structure_size]u8 align(8) = @splat(0);
    var code: [16]u8 align(256) = @splat(0);
    std.mem.writeInt(u32, header[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, header[4..8], shader_version, .little);
    header[shader_type_offset] = 4;

    var shader: ?*anyopaque = null;
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreateShader(&shader, &header, @ptrCast(&code)),
    );
    try std.testing.expectEqual(@intFromPtr(&header), @intFromPtr(shader.?));
    try std.testing.expectEqual(
        @as(?u64, @intFromPtr(&header)),
        agc_shader_registry.find(@intFromPtr(&code)),
    );
}

test "shader creation accepts four-byte-aligned AGC headers" {
    agc_shader_registry.reset();
    defer agc_shader_registry.reset();

    var storage: [shader_structure_size + 4]u8 align(8) = @splat(0);
    var specials = [_]ShaderRegister{
        .{ .offset = 0x100, .value = 1 },
        .{ .offset = 0x101, .value = 2 },
        .{ .offset = 0x102, .value = 3 },
        .{ .offset = 0x103, .value = 4 },
        .{ .offset = 0x104, .value = 5 },
        .{ .offset = 0x105, .value = 6 },
    };
    var code: [16]u8 align(256) = @splat(0);
    const header = storage[4..][0..shader_structure_size];
    std.mem.writeInt(u32, header[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, header[4..8], shader_version, .little);
    header[shader_type_offset] = 4;

    const header_address = @intFromPtr(header.ptr);
    try std.testing.expectEqual(@as(u64, 4), header_address & 7);
    const specials_field = header_address + shader_specials_offset;
    writeGuestU64(specials_field, @intFromPtr(&specials) -% specials_field);

    var shader: ?*anyopaque = null;
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreateShader(&shader, @ptrFromInt(header_address), @ptrCast(&code)),
    );
    try std.testing.expectEqual(header_address, @intFromPtr(shader.?));
    try std.testing.expectEqual(@intFromPtr(&specials), readGuestU64(specials_field));
    try std.testing.expectEqual(@intFromPtr(&code), readGuestU64(header_address + shader_code_offset));

    var cx: [2]ShaderRegister = undefined;
    var uc: [3]ShaderRegister = undefined;
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreatePrimState(&cx, &uc, null, @ptrFromInt(header_address), 4, 0),
    );
    try std.testing.expectEqual(specials[1], cx[0]);
    try std.testing.expectEqual(specials[4], cx[1]);
}

test "shader creation accepts byte-packed headers and register tables" {
    agc_shader_registry.reset();
    defer agc_shader_registry.reset();
    var bytes: [shader_structure_size + 1 + 16]u8 align(8) = @splat(0);
    const header = bytes[1..][0..shader_structure_size];
    const address = @intFromPtr(header.ptr);
    const registers = address + shader_structure_size;
    std.mem.writeInt(u32, header[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, header[4..8], shader_version, .little);
    header[shader_type_offset] = 1;
    header[shader_sh_register_count_offset] = 2;
    writeGuestU64(address + shader_sh_registers_offset, registers - (address + shader_sh_registers_offset));
    writeGuestU32(registers, 8);
    writeGuestU32(registers + 8, 9);
    var code: [16]u8 align(256) = @splat(0);
    var shader: ?*anyopaque = null;
    try std.testing.expectEqual(errno.ok, agcCreateShader(&shader, header.ptr, &code));
    try std.testing.expectEqual(address, @intFromPtr(shader.?));
    try std.testing.expectEqual(registers, readGuestU64(address + shader_sh_registers_offset));
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&code) >> 8)), readGuestU32(registers + 4));
}

test "fuse shader halves patches ES program and keeps front header lookup" {
    agc_shader_registry.reset();
    defer agc_shader_registry.reset();

    var front: [shader_structure_size]u8 align(8) = @splat(0);
    var back: [shader_structure_size]u8 align(8) = @splat(0);
    var fused: [shader_structure_size]u8 align(8) = @splat(0);
    var front_registers = [_]ShaderRegister{
        .{ .offset = spi_shader_pgm_chksum_gs, .value = 0x1111_1111 },
        .{ .offset = spi_shader_pgm_chksum_gs, .value = 0x2222_2222 },
    };
    var back_registers = [_]ShaderRegister{
        .{ .offset = 0x088, .value = 0 }, // GS PGM for CreateShader(type=6)
        .{ .offset = 0x089, .value = 0 },
        .{ .offset = spi_shader_pgm_lo_es, .value = 0 },
        .{ .offset = spi_shader_pgm_lo_es + 1, .value = 0 },
        .{ .offset = spi_shader_pgm_chksum_gs, .value = 0 },
        .{ .offset = spi_shader_pgm_chksum_gs, .value = 0 },
    };
    var scratch: [6]ShaderRegister = undefined;
    var front_code: [16]u8 align(256) = @splat(0);
    var back_code: [16]u8 align(256) = @splat(0);

    std.mem.writeInt(u32, front[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, front[4..8], shader_version, .little);
    front[shader_type_offset] = 4;
    front[shader_sh_register_count_offset] = front_registers.len;
    const front_address = @intFromPtr(&front);
    @as(*u64, @ptrFromInt(front_address + shader_sh_registers_offset)).* =
        @intFromPtr(&front_registers) -% (front_address + shader_sh_registers_offset);

    std.mem.writeInt(u32, back[0..4], shader_file_header, .little);
    std.mem.writeInt(u32, back[4..8], shader_version, .little);
    back[shader_type_offset] = 6;
    back[shader_sh_register_count_offset] = back_registers.len;
    const back_address = @intFromPtr(&back);
    @as(*u64, @ptrFromInt(back_address + shader_sh_registers_offset)).* =
        @intFromPtr(&back_registers) -% (back_address + shader_sh_registers_offset);

    var front_shader: ?*anyopaque = null;
    var back_shader: ?*anyopaque = null;
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreateShader(&front_shader, &front, @ptrCast(&front_code)),
    );
    try std.testing.expectEqual(
        @as(i32, 0),
        agcCreateShader(&back_shader, &back, @ptrCast(&back_code)),
    );

    var size_align: SizeAlign = .{ .size = 0, .align_bytes = 0 };
    try std.testing.expectEqual(
        @as(i32, 0),
        agcGetFusedShaderSize(&size_align, &front, &back),
    );
    try std.testing.expectEqual(@as(u64, back_registers.len * @sizeOf(ShaderRegister)), size_align.size);
    try std.testing.expectEqual(fused_shader_scratch_align, size_align.align_bytes);

    try std.testing.expectEqual(
        @as(i32, 0),
        agcFuseShaderHalves(&fused, &front, &back, &scratch),
    );
    try std.testing.expectEqual(@as(u8, 2), fused[shader_type_offset]);
    try std.testing.expectEqual(@as(u64, 0), @as(*const u64, @ptrFromInt(@intFromPtr(&fused) + shader_user_data_offset)).*);
    try std.testing.expectEqual(@intFromPtr(&scratch), @as(*const u64, @ptrFromInt(@intFromPtr(&fused) + shader_sh_registers_offset)).*);

    const front_code_address = @intFromPtr(&front_code);
    // Scratch is a copy of back_registers; ES PGM pair is at indices 2/3.
    try std.testing.expectEqual(@as(u32, @truncate(front_code_address >> 8)), scratch[2].value);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), scratch[4].value);
    try std.testing.expectEqual(@as(u32, 0x2222_2222), scratch[5].value);
    try std.testing.expectEqual(
        @as(?u64, front_address),
        agc_shader_registry.find(front_code_address),
    );
}

test "offline NP telemetry memory statistics fill the complete ABI structure" {
    var guarded = [_]u64{0xfeed_face_cafe_beef} ** 5;
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(NpUniversalDataSystemMemoryStat));
    const stat: *NpUniversalDataSystemMemoryStat = @ptrCast(&guarded[1]);
    try std.testing.expectEqual(errno.ok, npUniversalDataSystemMemoryStat(stat));
    try std.testing.expectEqualSlices(u64, &.{ 0, 0, 0 }, guarded[1..4]);
    try std.testing.expectEqual(@as(u64, 0xfeed_face_cafe_beef), guarded[0]);
    try std.testing.expectEqual(@as(u64, 0xfeed_face_cafe_beef), guarded[4]);
    try std.testing.expectEqual(uds_error_invalid_argument, npUniversalDataSystemMemoryStat(null));
}

test "NP manager exposes a consistent local offline profile" {
    var account_id: u64 = 0;
    var country: [4]u8 = @splat(0);
    var state: u32 = 0;
    var reachability: u32 = 1;

    try std.testing.expectEqual(errno.ok, npGetAccountId(1, &account_id));
    try std.testing.expectEqual(@as(u64, 1), account_id);
    try std.testing.expectEqual(errno.ok, npGetAccountCountry(1, &country));
    try std.testing.expectEqualSlices(u8, &.{ 'U', 'S', 0, 0 }, &country);
    try std.testing.expectEqual(errno.ok, npGetState(1, &state));
    try std.testing.expectEqual(@as(u32, @intCast(services.np_state_signed_in)), state);
    try std.testing.expectEqual(errno.ok, npGetReachabilityState(1, &reachability));
    try std.testing.expectEqual(np_reachability_unavailable, reachability);

    try std.testing.expectEqual(invalid_argument, npGetAccountId(1, null));
    try std.testing.expectEqual(invalid_argument, npGetAccountCountry(-1, &country));
    try std.testing.expectEqual(invalid_argument, npGetState(1, null));
    try std.testing.expectEqual(invalid_argument, npGetReachabilityState(-1, &reachability));
    var title_id: u8 = 0;
    var secret: u8 = 0;
    try std.testing.expectEqual(errno.ok, npSetNpTitleId(&title_id, &secret));
    try std.testing.expectEqual(invalid_argument, npSetNpTitleId(null, &secret));
    try std.testing.expectEqual(invalid_argument, npSetNpTitleId(&title_id, null));
}

test "bootstrap service libraries register the title link surface" {
    var db = symbols.Database{};
    defer db.deinit(std.testing.allocator);
    try register(&db, std.testing.allocator);
    try std.testing.expect(db.findById("Up36PTk687E", .function) != null);
    try std.testing.expect(db.findById("PI7jIZj4pcE", .function) != null);
    try std.testing.expect(db.findById("YUeqkyT7mEQ", .function) != null);
    try std.testing.expect(db.findByName("sceAgcDcbDrawIndexOffset", .function) != null);
    try std.testing.expect(db.findById("mZSbNJVJpV8", .function) != null);
    try std.testing.expect(db.findById("Jg-AgkdJHkk", .function) != null);
    try std.testing.expect(db.findById("BVmR1H8l+XI", .function) != null);
    try std.testing.expect(db.findById("YPxkUDhgoNI", .function) != null);
    try std.testing.expect(db.findById("DLfoNxTFNVk", .function) != null);
    try std.testing.expect(db.findById("j0+3uJMxYJY", .function) != null);
    try std.testing.expect(db.findById("Eul7AGEpjLo", .function) != null);
    try std.testing.expect(db.findById("4quckD2y7Pg", .function) != null);
    try std.testing.expect(db.findById("JEVYGhDc97M", .function) != null);
    try std.testing.expect(db.findById("8TBE+9XCZbI", .function) != null);
    try std.testing.expect(db.findById("M-VFI2DJWQA", .function) != null);
    try std.testing.expect(db.findById("Q07J7XpvhrU", .function) != null);
}

test "AMPR gather and scatter sizes match the recorded command stream" {
    try std.testing.expectEqual(@as(u64, 0x08), amprMeasureCommandSizeReadFileGather(16, 0));
    try std.testing.expectEqual(@as(u64, 0x0c), amprMeasureCommandSizeReadFileGather(16, 0x40000));
    try std.testing.expectEqual(@as(u64, 0x0c), amprMeasureCommandSizeReadFileScatter(1, 16));
    try std.testing.expectEqual(@as(u64, 0x10), amprMeasureCommandSizeReadFileGatherScatter(1, 16, 0));
    try std.testing.expectEqual(@as(u64, 0x14), amprMeasureCommandSizeReadFileGatherScatter(1, 16, 1 << 32));
    try std.testing.expectEqual(@as(u64, 0x04), amprMeasureCommandSizeResetGatherScatterState(0, 0, 0));
    try std.testing.expect(amprMeasureCommandSizeReadFileGather(0, 0) != 0x08);
}

test "AMPR kernel event records retain completion user data" {
    apr.reset();
    defer apr.reset();
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x100]u8 align(8) = @splat(0);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(
        errno.ok,
        amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len),
    );
    try std.testing.expectEqual(
        errno.ok,
        amprCommandBufferWriteKernelEventQueue(
            address,
            7,
            0x1111_2222_3333_4444,
            0x5555_6666_7777_8888,
            0x9999_aaaa_bbbb_cccc,
        ),
    );

    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, storage[0x00..0x04], .little));
    try std.testing.expectEqual(kernel_event_queue.ampr_filter, std.mem.readInt(i16, storage[0x04..0x06], .little));
    try std.testing.expectEqual(@as(u64, 7), std.mem.readInt(u64, storage[0x08..0x10], .little));
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), std.mem.readInt(u64, storage[0x10..0x18], .little));
    try std.testing.expectEqual(@as(u64, 0x9999_aaaa_bbbb_cccc), std.mem.readInt(u64, storage[0x18..0x20], .little));
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), std.mem.readInt(u64, storage[0x20..0x28], .little));
    try std.testing.expectEqual(@as(u64, 0x30), amprCommandBufferGetCurrentOffset(address));
}

test "AMPR completion ABI links and publishes writes before its event" {
    var db = symbols.Database{};
    defer db.deinit(std.testing.allocator);
    try register(&db, std.testing.allocator);
    // Import identifiers from the GTA III executable, independent of names
    // in our export table. Registration also verifies each name's NID hash.
    for ([_][]const u8{
        "V7GQTEeUfhw", "FrCNL9TQ8ms", "sJXyWHjP-F8", "3wn42MWTzTs",
        "o67gODLFpls", "FI2JD0jAHCs", "gSF5OsXdfIg", "ZLWtNUP6R5E",
        "jIlc4p5dSD0", "6jLL5BIZ88U", "C+IEj+BsAFM", "4muPEJ-x5N8",
        "Zi3dBUjgyXI", "x7SQEXfeovg", "32AcaTaBPSY", "vxC58+DRk-U",
    }) |id| {
        const symbol = db.findById(id, .function) orelse return error.TestExpectedSymbol;
        try std.testing.expectEqualStrings("libSceAmpr", symbol.key.library.name);
    }

    const Sink = struct {
        var label: u64 = 0;
        var event: ?apr.CompletionCommand = null;
        var label_at_event: u64 = 0;
        fn publish(command: apr.CompletionCommand) bool {
            event = command;
            label_at_event = label;
            return true;
        }
    };
    Sink.label = 0;
    Sink.event = null;
    Sink.label_at_event = 0;
    apr.reset();
    defer apr.reset();
    apr.attachCompletionSink(Sink.publish);
    defer apr.attachCompletionSink(null);
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x50]u8 align(8) = @splat(0);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len));
    const write: *const fn (u64, ?*volatile u64, u64) callconv(abi.guest) i32 =
        @ptrFromInt(db.findById("sJXyWHjP-F8", .function).?.address);
    const event: *const fn (u64, i64, u64, u64) callconv(abi.guest) i32 =
        @ptrFromInt(db.findById("o67gODLFpls", .function).?.address);
    const value: u64 = 0x1234_5678_9abc_def0;
    const data: u64 = 0xfedc_ba98_7654_3210;
    try std.testing.expectEqual(errno.KernelError.einval.raw(), write(address, null, value));
    try std.testing.expectEqual(errno.ok, write(address, &Sink.label, value));
    try std.testing.expectEqual(errno.ok, event(address, 7, 11, data));
    try std.testing.expectEqual(@as(u64, 0), Sink.label);
    try std.testing.expect(Sink.event == null);
    try std.testing.expectEqual(@as(u64, storage.len), amprCommandBufferGetCurrentOffset(address));
    const submission = try apr.submitCommandBuffer(address);
    try apr.waitCommandBuffer(submission);
    try std.testing.expectEqual(value, Sink.label_at_event);
    try std.testing.expectEqual(@as(i64, 7), Sink.event.?.queue_handle);
    try std.testing.expectEqual(@as(u64, 11), Sink.event.?.ident);
    try std.testing.expectEqual(data, Sink.event.?.completion_token);
    try std.testing.expectEqual(data, Sink.event.?.user_data);
}

test "AMPR completion counter measurement exports match their recorded packets" {
    var db = symbols.Database{};
    defer db.deinit(std.testing.allocator);
    try register(&db, std.testing.allocator);
    const MeasureTime = *const fn (?*volatile u64) callconv(abi.guest) u64;
    const MeasureCounter = *const fn (?*volatile u64, u8) callconv(abi.guest) u64;
    const measure_time: MeasureTime = @ptrFromInt(db.findById("x7SQEXfeovg", .function).?.address);
    const measure_counter: MeasureCounter = @ptrFromInt(db.findById("32AcaTaBPSY", .function).?.address);
    const measure_pair: MeasureCounter = @ptrFromInt(db.findById("vxC58+DRk-U", .function).?.address);
    apr.reset();
    defer apr.reset();
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x60]u8 align(8) = @splat(0);
    var destination: u64 = 0x1234;
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromTimeCounterOnCompletion(address, &destination));
    try std.testing.expectEqual(measure_time(&destination), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromCounterOnCompletion(address, &destination, 7));
    try std.testing.expectEqual(measure_time(&destination) + measure_counter(&destination, 7), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromCounterPairOnCompletion(address, &destination, 126));
    try std.testing.expectEqual(measure_time(&destination) + measure_counter(&destination, 7) + measure_pair(&destination, 126), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(@as(u64, storage.len), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(@as(u64, 0x1234), destination);
    try std.testing.expectEqual(amprMeasureCounterInvalid(), measure_time(null));
}

test "AMPR counter exports use distinct short and versioned guest ABIs" {
    var db = symbols.Database{};
    defer db.deinit(std.testing.allocator);
    try register(&db, std.testing.allocator);
    const write: *const fn (u64, u8, u32) callconv(abi.guest) i32 = @ptrFromInt(db.findById("3wn42MWTzTs", .function).?.address);
    const wait: *const fn (u64, u8, u32, u8, u8) callconv(abi.guest) i32 = @ptrFromInt(db.findById("FrCNL9TQ8ms", .function).?.address);
    const extended_write: *const fn (u64, u8, u8, u64, u8, u32) callconv(abi.guest) i32 = @ptrFromInt(db.findById("jK+yuYCI7MA", .function).?.address);
    const extended_wait: *const fn (u64, u8, u8, u64, u8, u8, u64, u8) callconv(abi.guest) i32 = @ptrFromInt(db.findById("cQb8Zr8Q0Y0", .function).?.address);
    apr.reset();
    defer apr.reset();
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x400]u8 align(8) = @splat(0);
    var single: u64 = 0;
    var pair: u64 = 0;
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len));
    // Bits above the old mistaken u8 argument must reach the counter intact.
    try std.testing.expectEqual(errno.ok, write(address, 6, 0x12345678));
    try std.testing.expectEqual(errno.ok, write(address, 7, 0x9abcdef0));
    try std.testing.expectEqual(errno.ok, wait(address, 6, 0x12345678, 0, 1));
    try std.testing.expectEqual(errno.ok, extended_write(address, 6, 6, 0xaa, 0, 1));
    // Mask and flush are stack arguments under the guest System V ABI.
    try std.testing.expectEqual(errno.ok, extended_wait(address, 6, 1, 0xaa0000, 0, 1, 0xff0000, 1));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromCounterOnCompletion(address, &single, 6));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromCounterPairOnCompletion(address, &pair, 6));
    try std.testing.expectEqual(@as(u64, 0), single);
    const id = try apr.submitCommandBuffer(address);
    try apr.waitCommandBuffer(id);
    try std.testing.expectEqual(@as(u64, 0x12aa5678), single);
    try std.testing.expectEqual(@as(u64, 0x9abcdef012aa5678), pair);
}

test "AMPR invalid counter commands do not advance the recording cursor" {
    apr.reset();
    defer apr.reset();
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x20]u8 align(8) = @splat(0);
    var value: u64 = 0;
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteCounterOnCompletion(address, 128, 1));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteCounter(address, 0, 8, 1, 0, 0));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteCounter(address, 0, 1, 1, 5, 0));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteCounter(address, 0, 1, 1, 0, 2));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWaitOnCounter(address, 0, 1, 1, 7, 0, 0, 0));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWaitOnCounter(address, 0, 1, 1, 0, 2, 0, 0));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWaitOnCounter(address, 0, 1, 1, 0, 0, 0, 2));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWaitOnCounterUnversioned(address, 0, 1, 4, 0));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteAddressFromCounterPairOnCompletion(address, &value, 127));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteAddressFromCounterOnCompletion(address, null, 0));
    try std.testing.expectEqual(errno.KernelError.efault.raw(), amprCommandBufferWriteAddressFromCounterOnCompletion(address, @ptrFromInt(8), 0));
    try std.testing.expectEqual(@as(u64, 0), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(@as(u64, 0), amprCommandBufferGetNumCommands(address));
    try std.testing.expectEqual(amprMeasureCounterInvalid(), amprMeasureCommandSizeWriteCounter(0, 8, 0, 0));
    try std.testing.expectEqual(amprMeasureCounterInvalid(), amprMeasureCommandSizeWaitOnCounter(0, 1, 0, 7, 0, 0, 0));
    try std.testing.expectEqual(amprMeasureCounterInvalid(), amprMeasureCommandSizeWriteAddressFromCounterPairOnCompletion(&value, 1));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteCounterOnCompletion(address, 0, 1));
    try std.testing.expectEqual(invalid_argument, amprCommandBufferWriteCounterOnCompletion(address, 0, 2));
    try std.testing.expectEqual(@as(u64, 32), amprCommandBufferGetCurrentOffset(address));
}

test "AMPR timestamp is sampled during execution in process counter units" {
    apr.reset();
    defer apr.reset();
    kernel_runtime.attachIo(std.testing.io);
    defer kernel_runtime.attachIo(null);
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x20]u8 align(8) = @splat(0);
    var time: u64 = std.math.maxInt(u64);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddressFromTimeCounterOnCompletion(address, &time));
    try std.testing.expectEqual(std.math.maxInt(u64), time);
    try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    const before = kernel_runtime.processTimeCounter();
    const id = try apr.submitCommandBuffer(address);
    try apr.waitCommandBuffer(id);
    const after = kernel_runtime.processTimeCounter();
    try std.testing.expect(time >= before and time <= after and time > 0);
}

test "AMPR counter reads reject read-only guest destinations" {
    var space = try guest_memory.AddressSpace.initWithDirectMemory(std.testing.allocator, guest_memory.page_size);
    defer space.deinit();
    kernel_memory.init(std.testing.allocator);
    defer kernel_memory.deinit();
    kernel_memory.attachAddressSpace(&space);
    try space.mapFixed(guest_memory.user.start, guest_memory.page_size, .read_only, .direct_memory, 0);
    try std.testing.expectEqual(errno.KernelError.efault.raw(), amprCommandBufferWriteAddressFromCounterOnCompletion(1, @ptrFromInt(guest_memory.user.start), 0));
}

test "AMPR gather and scatter continue a recorded file read" {
    apr.reset();
    defer apr.reset();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    const file = try temporary.dir.createFile(io, "stream.bin", .{});
    try file.writeStreamingAll(io, "abcdefghijkl");
    file.close(io);
    filesystem.attach(io, temporary.dir);
    defer filesystem.detach();

    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x100]u8 align(4) = @splat(0);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(
        errno.ok,
        amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len),
    );
    const resolved = try apr.resolve("/app0/stream.bin");
    var destination: [12]u8 = undefined;
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferReadFile(
        address,
        0,
        0,
        resolved.identifier,
        @intFromPtr(&destination),
        4,
        0,
    ));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferReadFileGather(address, 0, 0, 4, 4));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferReadFileScatter(
        address,
        0,
        0,
        @intFromPtr(&destination) + 8,
        4,
    ));
    _ = try apr.submitCommandBuffer(address);
    try std.testing.expectEqualStrings("abcdefghijkl", &destination);
    try std.testing.expectEqual(@as(u64, 0x30 + 0x08 + 0x0c), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferResetGatherScatterState(address, 0, 0));
    try std.testing.expectEqual(
        errno.KernelError.einval.raw(),
        amprAprCommandBufferReadFileGather(address, 0, 0, 4, 0),
    );
}

test "AMPR map wait write and markers record the measured sizes" {
    apr.reset();
    defer apr.reset();
    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x200]u8 align(4) = @splat(0);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprCommandBufferConstructor(address));
    try std.testing.expectEqual(
        errno.ok,
        amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len),
    );

    try std.testing.expectEqual(@as(u64, 0x20), amprMeasureCommandSizeFixed32(0, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 4), amprMeasureCommandSizeNop(0));
    try std.testing.expectEqual(@as(u64, 12), amprMeasureCommandSizeNop(3));
    try std.testing.expectEqual(@as(u64, 8), amprMeasureCommandSizeSetMarker("hi"));
    try std.testing.expectEqual(@as(u64, 12), amprMeasureCommandSizeSetMarkerWithColor("hi", 0));
    try std.testing.expectEqual(@as(u64, 4), amprMeasureCommandSizePopMarker());
    try std.testing.expectEqual(@as(u64, 0x0c), amprMeasureCommandSizeMapBegin(0x10000, 0x4000, 0, 0));
    try std.testing.expect(amprMeasureCommandSizeMapBegin(1, 0x4000, 0, 0) != 0x0c);
    try std.testing.expectEqual(@as(u64, 0x10), amprMeasureCommandSizeMapDirectBegin(0x10000, 0, 0x4000, 0, 0));
    try std.testing.expect(amprMeasureCommandSizeMapDirectBegin(0x10000, 1, 0x4000, 0, 0) != 0x10);

    try std.testing.expectEqual(errno.KernelError.einval.raw(), amprAprCommandBufferMapBegin(address, 1, 0x4000, 0, 0));
    try std.testing.expectEqual(
        errno.KernelError.einval.raw(),
        amprAprCommandBufferMapDirectBegin(address, 0x10000, 1, 0x4000, 0, 0),
    );
    try std.testing.expectEqual(errno.KernelError.eperm.raw(), amprAprCommandBufferMapEnd(address));
    try std.testing.expectEqual(@as(u64, 0), amprCommandBufferGetType(address));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferMapBegin(address, 0x10000, 0x4000, 0, 0));
    try std.testing.expectEqual(ampr_type_map_active, amprCommandBufferGetType(address));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferMapEnd(address));
    try std.testing.expectEqual(@as(u64, 0), amprCommandBufferGetType(address));
    try std.testing.expectEqual(errno.KernelError.eperm.raw(), amprAprCommandBufferMapEnd(address));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferMapDirectBegin(address, 0x10000, 0, 0x4000, 0, 0));
    try std.testing.expectEqual(ampr_type_map_active, amprCommandBufferGetType(address));
    try std.testing.expectEqual(errno.ok, amprAprCommandBufferMapEnd(address));

    try std.testing.expectEqual(errno.KernelError.einval.raw(), amprCommandBufferNop(address, 0));
    try std.testing.expectEqual(errno.KernelError.einval.raw(), amprCommandBufferNop(address, 17));
    try std.testing.expectEqual(errno.KernelError.einval.raw(), amprCommandBufferWriteAddress(address, null, 1, 0));

    var label: u64 = 0;
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteAddress(address, &label, 0x55aa_55aa_55aa_55aa, 0));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWaitOnAddress(address, &label, 0, 0, 0));
    try std.testing.expectEqual(errno.ok, amprCommandBufferWriteCounter(address, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(errno.ok, amprCommandBufferSetMarker(address, "draw"));
    try std.testing.expectEqual(errno.ok, amprCommandBufferPopMarker(address));
    try std.testing.expectEqual(errno.ok, amprCommandBufferNop(address, 1));
    try std.testing.expectEqual(
        @as(u64, 0x0c + 0x04 + 0x10 + 0x04 + 0x20 + 0x20 + 0x20 + 0x0c + 0x04 + 0x04),
        amprCommandBufferGetCurrentOffset(address),
    );
    _ = try apr.submitCommandBuffer(address);
    try std.testing.expectEqual(@as(u64, 0x55aa_55aa_55aa_55aa), label);
}

test "AMM map and unmap commit direct memory at the requested VA" {
    apr.reset();
    defer apr.reset();

    var address_space = try guest_memory.AddressSpace.initWithDirectMemory(
        std.testing.allocator,
        16 * kernel_memory.page_size,
    );
    defer address_space.deinit();
    kernel_memory.init(std.testing.allocator);
    defer kernel_memory.deinit();
    kernel_memory.attachAddressSpace(&address_space);

    try std.testing.expectEqual(@as(i64, amm_map_record_size), amprMeasureAmmCommandSizeMap(0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, amm_map_direct_record_size), amprMeasureAmmCommandSizeMapDirect(0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, amm_unmap_record_size), amprMeasureAmmCommandSizeUnmap(0, 0));

    var va_start: u64 = 0;
    var va_end: u64 = 0;
    amprAmmGetVirtualAddressRanges(&va_start, &va_end, null, null);
    try std.testing.expectEqual(amm_va_start, va_start);
    try std.testing.expectEqual(amm_va_start + amm_va_size, va_end);

    var stats = AmmUsageStats{ .size_in_bytes = @sizeOf(AmmUsageStats) };
    try std.testing.expectEqual(errno.ok, amprAmmGetUsageStatsData(&stats));
    try std.testing.expectEqual(@as(u16, 512), stats.num_page_table_pool_entries);
    try std.testing.expectEqual(@as(u32, 0x7), stats.ring_idle_flags);

    const map_size = kernel_memory.page_size;
    const va = guest_memory.user.start;
    try address_space.reserveFixed(va, map_size * 2);

    var dmem: i64 = -1;
    try std.testing.expectEqual(
        errno.ok,
        amprAmmGiveDirectMemory(0, @intCast(kernel_memory.direct_memory_size), map_size, map_size, amm_usage_direct, &dmem),
    );
    try std.testing.expect(dmem >= 0);

    var header: [ampr_command_buffer_header_size]u8 align(8) = @splat(0);
    var storage: [0x80]u8 align(4) = @splat(0);
    const address = @intFromPtr(&header);
    try std.testing.expectEqual(errno.ok, amprAmmCommandBufferConstructor(address));
    try std.testing.expectEqual(
        errno.ok,
        amprCommandBufferSetBuffer(address, @intFromPtr(&storage), storage.len),
    );
    try std.testing.expectEqual(
        errno.KernelError.einval.raw(),
        amprAmmCommandBufferMapDirect(address, 1, @intCast(dmem), map_size, 0, 0),
    );
    try std.testing.expectEqual(
        errno.ok,
        amprAmmCommandBufferMapDirect(
            address,
            va,
            @intCast(dmem),
            map_size,
            0,
            amm_prot_ampr_read | amm_prot_ampr_write,
        ),
    );
    try std.testing.expectEqual(@as(u64, amm_map_direct_record_size), amprCommandBufferGetCurrentOffset(address));
    try std.testing.expectEqual(errno.ok, amprAmmSubmitCommandBuffer(address, 0, 0));
    try std.testing.expect(address_space.isMapped(va, map_size));

    const mapped: *u64 = @ptrFromInt(va);
    mapped.* = 0x1122_3344_5566_7788;
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), mapped.*);

    try std.testing.expectEqual(errno.ok, amprCommandBufferReset(address));
    try std.testing.expectEqual(errno.ok, amprAmmCommandBufferUnmap(address, va, map_size));
    var submission: u32 = 0;
    try std.testing.expectEqual(errno.ok, amprAmmSubmitCommandBufferAndGetId(address, 0, 0, &submission));
    try std.testing.expect(submission != 0);
    try std.testing.expectEqual(errno.ok, amprAmmWaitCommandBufferCompletion(submission));
    try std.testing.expect(!address_space.isMapped(va, map_size));

    try std.testing.expectEqual(errno.ok, amprCommandBufferReset(address));
    try std.testing.expectEqual(
        errno.ok,
        amprAmmGiveDirectMemory(0, @intCast(kernel_memory.direct_memory_size), map_size, map_size, amm_usage_auto, &dmem),
    );
    try std.testing.expectEqual(
        errno.ok,
        amprAmmCommandBufferMap(address, va + map_size, map_size, 0, amm_prot_ampr_read | amm_prot_ampr_write),
    );
    try std.testing.expectEqual(errno.ok, amprAmmSubmitCommandBuffer(address, 0, 0));
    try std.testing.expect(address_space.isMapped(va + map_size, map_size));
}
