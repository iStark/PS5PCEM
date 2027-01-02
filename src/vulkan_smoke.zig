// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Runs the host-only Vulkan compute/staging/readback probe.

const std = @import("std");
const vulkan = @import("vulkan");
const gpu = @import("gpu");

comptime {
    @import("host_memory.zig").exportRuntime();
}

const GuestMemory = SizedGuestMemory(131072);

fn SizedGuestMemory(comptime size: usize) type {
    return struct {
        const Self = @This();
        bytes: [size]u8 = @splat(0),
        watch_generation: u64 = 0,
        mapping_identity: u64 = 1,
        watch_armed: bool = false,
        write_after_fingerprint: ?usize = null,
        write_on_generation: ?usize = null,
        generation_reads_before_write: u32 = 0,
        write_calls: usize = 0,

        fn changed(self: *Self) void {
            if (self.watch_generation == 0) return;
            self.watch_generation += 1;
            self.watch_armed = false;
        }

        fn mappingIdentity(context: ?*anyopaque, address: u64, length: usize) u64 {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (address > self.bytes.len or length > self.bytes.len - address) return 0;
            return self.mapping_identity;
        }

        fn track(context: ?*anyopaque, _: u64, _: usize) u64 {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.watch_armed = true;
            return self.watch_generation;
        }

        fn generation(context: ?*anyopaque, _: u64, _: usize) u64 {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (self.write_on_generation) |destination| {
                if (self.generation_reads_before_write != 0) {
                    self.generation_reads_before_write -= 1;
                } else {
                    self.write_on_generation = null;
                    self.word(destination, 0x1234_abcd);
                }
            }
            return if (self.watch_armed) self.watch_generation else 0;
        }

        fn read(context: ?*anyopaque, address: u64, destination: []u8) bool {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const start: usize = @intCast(address);
            if (start + destination.len > self.bytes.len) return false;
            @memcpy(destination, self.bytes[start..][0..destination.len]);
            return true;
        }

        fn write(context: ?*anyopaque, address: u64, source: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(context.?));
            const start: usize = @intCast(address);
            if (start + source.len > self.bytes.len) return false;
            self.write_calls += 1;
            self.changed();
            @memcpy(self.bytes[start..][0..source.len], source);
            return true;
        }

        pub fn word(self: *Self, address: usize, value: u32) void {
            self.changed();
            std.mem.writeInt(u32, self.bytes[address..][0..4], value, .little);
        }

        fn fingerprint(context: ?*anyopaque, address: u64, length: usize) ?u64 {
            const self: *Self = @ptrCast(@alignCast(context.?));
            if (address > self.bytes.len or length > self.bytes.len - address) return null;
            const result = gpu.parallel_copy.fingerprint(self.bytes[@intCast(address)..][0..length]);
            if (self.write_after_fingerprint) |destination| {
                if (destination >= address and destination - address < length) {
                    self.write_after_fingerprint = null;
                    self.word(destination, 0x1234_abcd);
                }
            }
            return result;
        }

        pub fn interface(self: *Self) vulkan.GuestMemory {
            return .{ .context = self, .read = read, .write = write };
        }
    };
}

/// Produces COPY_DATA sources on the GPU and consumes the copies on the GPU.
/// Deferred readback and an already cached destination exercise both sides of
/// the renderer's memory visibility boundary.
fn runCopyDataProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .defer_small_storage_writes = true,
        .retain_clean_storage_buffers = true,
    });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());

    const source: usize = 0x2000;
    const destination: usize = 0x3000;
    const immediate_destination: usize = 0x4000;
    const consumed: usize = 0x5000;

    // Write two different scalar values through a translated compute shader.
    const producer = [_]u32{ vop1(1, 0, 4), vop1(1, 1, 5), 0xe0740000, 0x80000000, 0xbf810000 };
    const consumer = [_]u32{ 0xe0340000, 0x80000000, 0xe0740000, 0x80010000, 0xbf810000 };
    for (producer, 0..) |word, i| guest.word(0x100 + i * 4, word);
    for (consumer, 0..) |word, i| guest.word(0x200 + i * 4, word);

    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for ([_]u32{ 0, 1 }) |wide| {
        const width: usize = if (wide == 0) 4 else 8;
        const expected: [2]u32 = .{ 0x1122_3344 + wide, 0x5566_7788 + wide };
        for ([_]usize{ source, destination, consumed }) |slot| {
            guest.word(slot, 0xdead_beef);
            guest.word(slot + 4, 0xdead_beef);
            guest.word(slot + 8, 0xdead_beef);
        }
        // A dependent shader must not reuse these old destination bytes.
        _ = try renderer.stageGuestStorageBufferAt(1, destination, 8);
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 6 << 1);
        for ([_]u32{ source, 0, 8, 0, expected[0], expected[1] }, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        const produced = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(produced.spirv_words > 0);
        try std.testing.expectEqual(@as(u32, 0xdead_beef), std.mem.readInt(u32, guest.bytes[source..][0..4], .little));

        // TC source via PFP, with the alternate TC destination selector.
        _ = try executor.execute(&.{ command(gpu.pm4.copy_data, 5), 1 | (5 << 8) | (wide << 16) | (1 << 30), source, 0, destination, 0 });
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&expected)[0..width], guest.bytes[destination..][0..width]);
        try std.testing.expectEqual(@as(u32, 0xdead_beef), std.mem.readInt(u32, guest.bytes[destination + width ..][0..4], .little));

        try state.writeRegister(.shader, compute.programRegisterBase(), 2);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        for ([_]u32{ destination, 0, 8, 0, consumed, 0, 8, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        const consumed_report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(consumed_report.spirv_words > 0);
        var output: [8]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(consumed, &output);
        try std.testing.expectEqualSlices(u8, guest.bytes[destination..][0..8], &output);
        try std.testing.expectEqual(@as(u32, 0xdead_beef), std.mem.readInt(u32, guest.bytes[consumed + 8 ..][0..4], .little));
    }

    guest.word(source, 0x1122_3344);
    guest.word(source + 4, 0x5566_7788);
    for ([_]usize{ destination, immediate_destination }) |slot| {
        guest.word(slot, 0xdead_beef);
        guest.word(slot + 4, 0xdead_beef);
    }

    // Eight bytes of memory, then a 64-bit immediate: the two shapes the
    // packet can take that move a full quadword.
    const immediate: u64 = 0x0123_4567_89ab_cdef;
    const memory_selectors: u32 = 2 | (2 << 8);
    const immediate_selectors: u32 = 5 | (2 << 8);
    const item_size_64: u32 = 1 << 16;

    const stream = [_]u32{
        command(gpu.pm4.copy_data, 5),
        memory_selectors | item_size_64,
        source,
        0,
        destination,
        0,
        command(gpu.pm4.copy_data, 5),
        immediate_selectors | item_size_64,
        @truncate(immediate),
        @truncate(immediate >> 32),
        immediate_destination,
        0,
    };

    _ = try executor.execute(&stream);
    try renderer.flushPendingGuestWrites();

    try std.testing.expectEqualSlices(
        u8,
        guest.bytes[source..][0..8],
        guest.bytes[destination..][0..8],
    );
    try std.testing.expectEqual(
        immediate,
        std.mem.readInt(u64, guest.bytes[immediate_destination..][0..8], .little),
    );
    try std.testing.expectEqual(@as(u64, 4), state.copy_data_count);
    try std.testing.expectEqual(@as(u64, 0), state.copy_data_unsupported_count);
    std.debug.print(
        "COPY_DATA passed: deferred GPU sources, cached GPU consumers, 4/8-byte copies and 64-bit immediate\n",
        .{},
    );
}
fn runExpandedBufferCacheProbe(allocator: std.mem.Allocator) !void {
    const count = 4096;
    const base: usize = 0x4000;
    const ProbeMemory = SizedGuestMemory(base + (count + 1) * 64);
    const renderer = try allocator.create(vulkan.Renderer);
    defer allocator.destroy(renderer);
    renderer.* = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .storage_buffer_cache_entries = count,
        .cache_storage_buffer_contents = true,
    });
    defer renderer.deinit();
    var guest = ProbeMemory{};
    var memory = guest.interface();
    memory.fingerprint = ProbeMemory.fingerprint;
    _ = renderer.dcbBackend(memory);
    renderer.storage_fingerprint_min_bytes = 16;
    var original: u64 = 0;
    for (0..count) |index| {
        guest.word(base + index * 64, @intCast(0x12340000 + index));
        const staged = try renderer.stageGuestStorageBufferAt(0, base + index * 64, 64);
        if (index == 0) original = staged.buffer;
    }
    try std.testing.expectEqual(@as(usize, count), renderer.guest_buffers.items.len);
    var rebound = try renderer.stageGuestStorageBufferAt(0, base, 64);
    try std.testing.expect(rebound.allocation_cache_hit);
    try std.testing.expectEqual(original, rebound.buffer);
    var bytes: [64]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(base, &bytes);
    try std.testing.expectEqualSlices(u8, guest.bytes[base..][0..64], &bytes);

    // Native CPU replacement must invalidate contents at full cache capacity.
    // Slot pressure then preserves the recently used range.
    guest.word(base, 0xaabbccdd);
    rebound = try renderer.stageGuestStorageBufferAt(0, base, 64);
    try std.testing.expect(rebound.allocation_cache_hit);
    try renderer.readbackGuestStorageBuffer(base, &bytes);
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), std.mem.readInt(u32, bytes[0..4], .little));
    const evictions = renderer.frame_profile.buffer_cache_evictions;
    const victim_steps = renderer.frame_profile.buffer_cache_victim_steps;
    _ = try renderer.stageGuestStorageBufferAt(0, base + count * 64, 64);
    try std.testing.expectEqual(victim_steps + 1, renderer.frame_profile.buffer_cache_victim_steps);
    try std.testing.expectEqual(evictions + 1, renderer.frame_profile.buffer_cache_evictions);
    try std.testing.expectEqual(@as(usize, count), renderer.guest_buffers.items.len);
    rebound = try renderer.stageGuestStorageBufferAt(0, base, 64);
    try std.testing.expect(rebound.allocation_cache_hit);
    try std.testing.expectEqual(original, rebound.buffer);
    // Rebind the highest original slot, including its CPU update.
    const high_address = base + (count - 1) * 64;
    guest.word(high_address, 0x55667788);
    rebound = try renderer.stageGuestStorageBufferAt(0, high_address, 64);
    try std.testing.expect(rebound.allocation_cache_hit);
    try renderer.readbackGuestStorageBuffer(high_address, &bytes);
    try std.testing.expectEqual(@as(u32, 0x55667788), std.mem.readInt(u32, bytes[0..4], .little));
    std.debug.print("expanded buffer cache passed: {d} resident ranges, CPU replacement, indexed lookup and LRU eviction\n", .{count});
}

fn command(opcode: u8, body_words: u14) u32 {
    return (@as(u32, 3) << 30) |
        (@as(u32, body_words - 1) << 16) |
        (@as(u32, opcode) << 8);
}

fn customCommand(code: u6, body_words: u14) u32 {
    return command(gpu.pm4.nop, body_words) | (@as(u32, code) << 2);
}

const PresentProbe = struct {
    calls: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    center: [4]u8 = @splat(0),
    argument: i64 = 0,

    fn present(context: ?*anyopaque, frame: vulkan.PresentedFrame) bool {
        const self: *PresentProbe = @ptrCast(@alignCast(context.?));
        if (frame.pixels.len != @as(usize, frame.width) * frame.height * 4) return false;
        const center = (@as(usize, frame.height / 2) * frame.width + frame.width / 2) * 4;
        self.calls += 1;
        self.width = frame.width;
        self.height = frame.height;
        @memcpy(&self.center, frame.pixels[center..][0..4]);
        self.argument = frame.flip.argument;
        return true;
    }
};

fn vop1(opcode: u8, destination: u8, source: u9) u32 {
    return (@as(u32, 0x3f) << 25) |
        (@as(u32, destination) << 17) |
        (@as(u32, opcode) << 9) |
        source;
}

fn vop2(opcode: u8, destination: u8, source0: u8, source1: u8) u32 {
    return vop2Source(opcode, destination, 256 + @as(u9, source0), source1);
}

fn vop2Source(opcode: u8, destination: u8, source0: u9, source1: u8) u32 {
    return (@as(u32, opcode) << 25) |
        (@as(u32, destination) << 17) |
        (@as(u32, source1) << 9) |
        source0;
}

fn sop1(opcode: u8, destination: u8, source: u9) u32 {
    return 0xbe80_0000 | (@as(u32, destination) << 16) | (@as(u32, opcode) << 8) | source;
}

fn sop2(opcode: u7, destination: u7, source0: u8, source1: u8) u32 {
    return 0x8000_0000 | (@as(u32, opcode) << 23) | (@as(u32, destination) << 16) |
        (@as(u32, source1) << 8) | source0;
}

/// One indexed buffer access, encoded the way the hardware spells it.
///
/// The resource names its descriptor by the first scalar register divided by
/// four, and the scalar offset is the inline zero.
fn mubuf(opcode: u7, byte_offset: u12, data: u8, address: u8, resource: u8) [2]u32 {
    return .{
        0xe000_0000 | (@as(u32, opcode) << 18) | (1 << 13) | byte_offset,
        (0x80 << 24) | (@as(u32, resource / 4) << 16) | (@as(u32, data) << 8) | address,
    };
}

/// A fourteen-instruction indexed copy, run for its bounds and its mask.
///
/// Each lane copies the element its own index names, which is the shape of
/// nearly every compute kernel a title dispatches. What this establishes is the
/// two rules around that: a lane reading past the end of its source is given
/// zero, a lane writing past the end of its destination is ignored, and lanes
/// the execution mask has switched off do neither.
///
/// Written as encoded instructions rather than assembled from a source, because
/// what is under test is the path from those very words to a running pipeline —
/// an assembler in between would be one more thing that could be the reason it
/// worked.
fn runIndexedCopyKernel(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
) !void {
    const program = 0x800;
    const source = 0x2000;
    const destination = 0x2100;
    const source_records = 4;
    const destination_records = 16;
    const guard = destination + destination_records * 4;
    const sentinel: u32 = 0xdead_beef;
    const enabled_lanes = 4;
    const dispatched_lanes = 16;

    var cursor: usize = program;
    const emit = struct {
        fn one(memory: *GuestMemory, at: *usize, value: u32) void {
            memory.word(at.*, value);
            at.* += 4;
        }
        fn pair(memory: *GuestMemory, at: *usize, values: [2]u32) void {
            one(memory, at, values[0]);
            one(memory, at, values[1]);
        }
    };

    emit.pair(guest, &cursor, .{ 0xf40c_0200, 125 << 25 }); //  1 s_load_dwordx8 s8:s15, s0:s1
    emit.one(guest, &cursor, 0xbf80_0000); //                    2 s_nop
    emit.one(guest, &cursor, sop1(0x04, 126, 128 + enabled_lanes * 4 - 1)); // 3 exec = lanes 0..3
    emit.one(guest, &cursor, 0xbf80_0000); //                    4 s_nop
    emit.pair(guest, &cursor, mubuf(0x0c, 0, 1, 0, 8)); //       5 v1 <- source[lane]
    emit.one(guest, &cursor, 0xbf80_0000); //                    6 s_nop
    emit.pair(guest, &cursor, mubuf(0x1c, 0, 1, 0, 12)); //      7 destination[lane] <- v1
    emit.one(guest, &cursor, 0xbf80_0000); //                    8 s_nop
    emit.pair(guest, &cursor, mubuf(0x0c, 16, 2, 0, 8)); //      9 v2 <- past the source's end
    emit.one(guest, &cursor, 0xbf80_0000); //                   10 s_nop
    emit.pair(guest, &cursor, mubuf(0x1c, 32, 2, 0, 12)); //    11 destination[8..] <- v2
    emit.pair(guest, &cursor, mubuf(0x1c, 64, 1, 0, 12)); //    12 past the destination's end
    emit.one(guest, &cursor, 0xbf80_0000); //                   13 s_nop
    emit.one(guest, &cursor, 0xbf81_0000); //                   14 s_endpgm

    const input = [_]u32{ 0x0a0b_0c0d, 0x1a1b_1c1d, 0x2a2b_2c2d, 0x3a3b_3c3d };
    for (input, 0..) |value, index| guest.word(source + index * 4, value);
    for (0..destination_records + 4) |index| guest.word(destination + index * 4, sentinel);

    const table = 0x900;
    const descriptors = [_][4]u32{
        .{ source, 4 << 16, source_records, 0 },
        .{ destination, 4 << 16, destination_records, 0 },
    };
    for (descriptors, 0..) |descriptor, slot| {
        for (descriptor, 0..) |value, index| guest.word(table + slot * 16 + index * 4, value);
    }

    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 2 << 1);
    try state.writeRegister(.shader, 0x207, dispatched_lanes);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    try state.writeRegister(.shader, compute.userDataBase(), table);
    try state.writeRegister(.shader, compute.userDataBase() + 1, 0);

    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    _ = executor.execute(&stream) catch |err| {
        // The renderer knows why it refused; the executor only knows that it
        // did, and "rejected" on its own names nothing that can be acted on.
        std.debug.print("indexed copy refused: {s} (renderer: {s})\n", .{
            @errorName(err),
            if (renderer.last_dispatch_error) |reason| @errorName(reason) else "none",
        });
        return err;
    };

    const read = struct {
        fn at(memory: *GuestMemory, address: usize) u32 {
            return std.mem.readInt(u32, memory.bytes[address..][0..4], .little);
        }
    };

    for (input, 0..) |expected, index| {
        if (read.at(guest, destination + index * 4) != expected) return error.IndexedCopyMismatch;
    }
    // Lanes the mask switched off wrote nothing, though their elements sit well
    // inside the destination.
    for (enabled_lanes..8) |index| {
        if (read.at(guest, destination + index * 4) != sentinel) return error.ExecutionMaskIgnored;
    }
    // Reads past the end of the source produced zero rather than whatever lies
    // beyond it.
    for (0..enabled_lanes) |index| {
        if (read.at(guest, destination + (8 + index) * 4) != 0) {
            return error.BufferBoundsReadMismatch;
        }
    }
    // Writes past the end of the destination were dropped.
    for (0..4) |index| {
        if (read.at(guest, guard + index * 4) != sentinel) return error.BufferBoundsWriteMismatch;
    }
}

fn imageDescriptorWords(address: u32, width: u32, height: u32) [8]u32 {
    const encoded = address >> 8;
    const width_minus_one = width - 1;
    return .{
        encoded,
        (@as(u32, 60) << 20) | ((width_minus_one & 3) << 30), // RGBA8_UINT
        (width_minus_one >> 2) | ((height - 1) << 14),
        0x0000_0fac | (@as(u32, 9) << 28), // identity dst_sel, linear 2D
        width - 1, // explicit pitch
        0,
        0,
        0,
    };
}

fn sampledImageDescriptorWords(address: u32, width: u32, height: u32) [8]u32 {
    var words = imageDescriptorWords(address, width, height);
    words[1] &= ~(@as(u32, 0xff) << 20);
    words[1] |= @as(u32, 56) << 20; // RGBA8_UNORM
    return words;
}

fn runStorageImageCopyKernel(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
) !void {
    for ([_]u16{ 60, 128, 129, 130 }) |format| {
        try runStorageImageCopyCase(allocator, renderer, guest, backend, false, format);
        try runStorageImageCopyCase(allocator, renderer, guest, backend, true, format);
    }
}

noinline fn runLinearImageCompletionProbe(allocator: std.mem.Allocator) !void {
    const Audit = struct {
        guest: GuestMemory = .{},
        labels: usize = 0,
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return GuestMemory.read(&self.guest, address, bytes);
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (address == 0x7000) {
                for (0..4) |row| {
                    if (!std.mem.eql(u8, self.guest.bytes[0x5000 + row * 256 ..][0..64], self.guest.bytes[0x6000 + row * 256 ..][0..64])) return false;
                }
                self.labels += 1;
            }
            return GuestMemory.write(&self.guest, address, bytes);
        }
    };
    for ([_]bool{ false, true }) |timeline| {
        var renderer = try vulkan.Renderer.init(allocator, .{
            .enable_timeline_scheduler = timeline,
            .defer_internal_releases = timeline,
            .defer_small_storage_writes = true,
        });
        defer renderer.deinit();
        var audit = Audit{};
        const backend = renderer.dcbBackend(.{ .context = &audit, .read = Audit.read, .write = Audit.write });
        for (0..3) |_| {
            try runStorageImageCopyCase(allocator, &renderer, &audit.guest, backend, false, 77);
        }
        try std.testing.expectEqual(@as(usize, 3), audit.labels);
    }
    std.debug.print("linear image completion passed: FP32 GPU copies visible to direct CPU reads before labels, repeated allocation reuse, preserved row padding, synchronous/queued releases\n", .{});
    try runLinearImageBatchProbe(allocator);
}

noinline fn runLinearReleaseReadbackProbe(allocator: std.mem.Allocator) !void {
    const previous = vulkan.backend.coalesce_linear_release_readbacks;
    defer vulkan.backend.coalesce_linear_release_readbacks = previous;
    const Audit = struct {
        guest: GuestMemory = .{},
        labels: usize = 0,
        reject_output: bool = false,
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return GuestMemory.read(&self.guest, address, bytes);
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (address == 0x8000 and self.reject_output) return false;
            if (address == 0x7000) {
                if (std.mem.readInt(u32, self.guest.bytes[0x8000..][0..4], .little) != 41 or
                    !std.mem.allEqual(u8, self.guest.bytes[0x8004..][0..508], 0x5a)) return false;
                self.labels += 1;
            }
            return GuestMemory.write(&self.guest, address, bytes);
        }
    };
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .defer_internal_releases = true });
    defer renderer.deinit();
    var baseline_submits: u64 = 0;
    for ([_]bool{ false, true }) |coalesced| {
        vulkan.backend.coalesce_linear_release_readbacks = coalesced;
        var audit = Audit{};
        @memset(audit.guest.bytes[0x8000..0x8200], 0x5a);
        const backend = renderer.dcbBackend(.{ .context = &audit, .read = Audit.read, .write = Audit.write });
        const code = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 8), 0xf020_0108, 0x0000_0200, 0xbf81_0000 };
        for (code, 0..) |word, i| audit.guest.word(0x100 + i * 4, word);
        const compute = gpu.resources.ShaderStage.compute;
        var state = gpu.State{};
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 9 << 1);
        var descriptor = imageDescriptorWords(0x8000, 4, 2);
        descriptor[1] = (descriptor[1] & ~(@as(u32, 0xff) << 20)) | (20 << 20);
        descriptor[4] = 63;
        for (descriptor, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        try state.writeRegister(.shader, compute.userDataBase() + 8, 41);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        const before = renderer.frame_profile.submits;
        var release = std.mem.zeroes(gpu.state.ReleaseMem);
        release.destination = 1;
        release.data_selection = 1;
        release.address = 0x7000;
        release.data = 42;
        try std.testing.expect(backend.vtable.release.?(backend.context, release));
        try std.testing.expectEqual(@as(usize, 1), audit.labels);
        const submits = renderer.frame_profile.submits - before;
        if (!coalesced) {
            baseline_submits = submits;
        } else {
            try std.testing.expect(submits < baseline_submits);
            std.debug.print("linear release readback: submits {d}->{d}, identical texels/padding before CPU label\n", .{ baseline_submits, submits });
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            audit.reject_output = true;
            try std.testing.expect(!backend.vtable.release.?(backend.context, release));
            try std.testing.expectEqual(@as(usize, 1), audit.labels);
            audit.reject_output = false;
            try std.testing.expect(backend.vtable.release.?(backend.context, release));
            try std.testing.expectEqual(@as(usize, 2), audit.labels);
        }
    }
}

noinline fn runLinearImageBatchProbe(allocator: std.mem.Allocator) !void {
    const previous = vulkan.backend.batch_linear_image_readbacks;
    defer vulkan.backend.batch_linear_image_readbacks = previous;
    const Audit = struct {
        guest: GuestMemory = .{},
        replaced: bool = false,
        overlapping: bool = false,
        replace_after_first: bool = false,
        labels: usize = 0,
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return GuestMemory.read(&self.guest, address, bytes);
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (address == 0x8000 and self.replace_after_first) {
                // A CPU writer replaces a later output after the shared GPU
                // readback, while earlier outputs are being published.
                self.guest.word(0x9000, 0xdead_beef);
                self.replaced = true;
                self.replace_after_first = false;
            }
            if (address == 0x7000) {
                if (!self.overlapping) for (0..3) |i| {
                    const base = 0x8000 + i * 0x1000;
                    const expected: u32 = if (self.replaced and i == 1) 0xdead_beef else @intCast(41 + i);
                    if (std.mem.readInt(u32, self.guest.bytes[base..][0..4], .little) != expected) return false;
                    // Only the first texel was stored; retain the other row,
                    // untouched texels and padding before publishing the label.
                    if (!std.mem.allEqual(u8, self.guest.bytes[base + 4 ..][0..508], 0x5a)) return false;
                };
                self.labels += 1;
            }
            return GuestMemory.write(&self.guest, address, bytes);
        }
    };
    for ([_]bool{ false, true }) |timeline| {
        for (0..4) |scenario| {
            var baseline: [0x3000]u8 = undefined;
            var baseline_submits: u64 = 0;
            for ([_]bool{ false, true }) |batched| {
                vulkan.backend.batch_linear_image_readbacks = batched;
                var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline, .defer_internal_releases = timeline, .defer_small_storage_writes = true });
                defer renderer.deinit();
                var audit = Audit{ .replaced = scenario == 1, .overlapping = scenario == 2, .replace_after_first = scenario == 3 };
                @memset(audit.guest.bytes[0x8000..0xb000], 0x5a);
                const backend = renderer.dcbBackend(.{ .context = &audit, .read = Audit.read, .write = Audit.write });
                const code = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 8), 0xf020_0108, 0x0000_0200, 0xbf81_0000 };
                for (code, 0..) |word, i| audit.guest.word(0x100 + i * 4, word);
                var state = gpu.State{};
                const compute = gpu.resources.ShaderStage.compute;
                try state.writeRegister(.shader, compute.programRegisterBase(), 1);
                try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
                try state.writeRegister(.shader, 0x213, 9 << 1);
                for (0..3) |i| {
                    const base: u32 = @intCast(0x8000 + i * @as(usize, if (audit.overlapping) 0x100 else 0x1000));
                    var descriptor = imageDescriptorWords(base, 4, 2);
                    descriptor[1] = (descriptor[1] & ~(@as(u32, 0xff) << 20)) | (20 << 20); // R32_UINT
                    descriptor[4] = 63; // 256-byte rows, with 240 bytes of padding
                    for (descriptor, 0..) |word, j| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(j)), word);
                    try state.writeRegister(.shader, compute.userDataBase() + 8, @intCast(41 + i));
                    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                }
                if (audit.replaced) audit.guest.word(0x9000, 0xdead_beef);
                const before = renderer.frame_profile.submits;
                var release = std.mem.zeroes(gpu.state.ReleaseMem);
                release.destination = 1;
                release.data_selection = 1;
                release.address = 0x7000;
                release.data = 42;
                try std.testing.expect(backend.vtable.release.?(backend.context, release));
                try std.testing.expectEqual(@as(usize, 1), audit.labels);
                const submits = renderer.frame_profile.submits - before;
                if (!batched) {
                    @memcpy(&baseline, audit.guest.bytes[0x8000..0xb000]);
                    baseline_submits = submits;
                } else {
                    try std.testing.expectEqualSlices(u8, &baseline, audit.guest.bytes[0x8000..0xb000]);
                    if (scenario == 0) try std.testing.expect(submits < baseline_submits);
                    std.debug.print("linear image batch timeline={any} case={d}: submits {d}->{d}, identical CPU bytes before label\n", .{ timeline, scenario, baseline_submits, submits });
                }
            }
        }
    }
}

fn runStorageImageCopyCase(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
    packed_coordinates: bool,
    format: u16,
) !void {
    const program: u32 = if (packed_coordinates) 0x1400 else 0x1800;
    const width = 4;
    const height = 4;
    const texel_bytes: usize = if (format == 77) 16 else if (format == 128) 1 else if (format == 129) 2 else 4;
    var program_cursor: usize = program;
    for (0..height) |y| {
        for (0..width) |x| {
            if (packed_coordinates) {
                guest.word(program_cursor, vop1(1, 0, 255));
                guest.word(program_cursor + 4, @intCast(x | (y << 16)));
                // The next VGPR is deliberately outside this 4x4 image.
                guest.word(program_cursor + 8, vop1(1, 1, 192));
                program_cursor += 12;
            } else {
                guest.word(program_cursor, vop1(1, 0, @intCast(128 + x)));
                guest.word(program_cursor + 4, vop1(1, 1, @intCast(128 + y)));
                program_cursor += 8;
            }
            const a16: u32 = if (packed_coordinates) 1 << 30 else 0;
            guest.word(program_cursor, 0xf000_0f08); // image_load v4:v7, v[0:1], s[0:7]
            guest.word(program_cursor + 4, 0x0000_0400 | a16);
            guest.word(program_cursor + 8, 0xf020_0f0a); // image_store v4:v7, v0, s[8:15], NSA v1
            guest.word(program_cursor + 12, 0x0002_0400 | a16);
            guest.word(program_cursor + 16, 0x0000_0001);
            program_cursor += 20;
        }
    }
    guest.word(program_cursor, 0xbf81_0000);

    const source = 0x5000;
    const destination = 0x6000;
    const row_pitch_bytes = 256;
    const allocation_bytes = row_pitch_bytes * height;
    @memset(guest.bytes[source .. source + allocation_bytes], 0);
    @memset(guest.bytes[destination .. destination + allocation_bytes], 0);
    for (0..height) |y| {
        for (0..width * texel_bytes) |byte| {
            guest.bytes[source + y * row_pitch_bytes + byte] = @intCast(((y * width * texel_bytes + byte) * 13 + 7) & 0xff);
        }
        if (format == 77) for (0..width * 4) |component| {
            guest.word(source + y * row_pitch_bytes + component * 4, @bitCast(@as(f32, @floatFromInt(y * 16 + component + 1)) / 16.0));
        };
        @memset(guest.bytes[destination + y * row_pitch_bytes + width * texel_bytes .. destination + (y + 1) * row_pitch_bytes], 0xcd);
    }

    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    try state.writeRegister(.shader, 0x207, 1);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    var descriptors = [_][8]u32{
        imageDescriptorWords(source, width, height),
        imageDescriptorWords(destination, width, height),
    };
    for (&descriptors) |*descriptor| descriptor[1] = (descriptor[1] & ~@as(u32, 0x1ff << 20)) | (@as(u32, format) << 20);
    for (descriptors, 0..) |descriptor, descriptor_index| {
        for (descriptor, 0..) |word, word_index| {
            try state.writeRegister(
                .shader,
                compute.userDataBase() + @as(u32, @intCast(descriptor_index * 8 + word_index)),
                word,
            );
        }
    }
    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    _ = executor.execute(&stream) catch |err| {
        std.debug.print("storage image copy refused: {s} (renderer: {s})\n", .{
            @errorName(err),
            if (renderer.last_dispatch_error) |reason| @errorName(reason) else "none",
        });
        return err;
    };
    // Read guest memory directly, as a native CPU thread does after its GPU
    // completion label. A backend read/flush here would hide stale image data.
    guest.word(0x7000, 0);
    var release = std.mem.zeroes(gpu.state.ReleaseMem);
    release.destination = 1;
    release.data_selection = 1;
    release.address = 0x7000;
    release.data = 42;
    try std.testing.expect(backend.vtable.release.?(backend.context, release));
    try std.testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, guest.bytes[0x7000..][0..4], .little));
    for (0..height) |y| {
        for (0..width * texel_bytes) |byte| {
            const source_byte = guest.bytes[source + y * row_pitch_bytes + byte];
            const destination_byte = guest.bytes[destination + y * row_pitch_bytes + byte];
            if (source_byte != destination_byte) {
                return error.StorageImageCopyMismatch;
            }
        }
        try std.testing.expect(std.mem.allEqual(u8, guest.bytes[destination + y * row_pitch_bytes + width * texel_bytes .. destination + (y + 1) * row_pitch_bytes], 0xcd));
    }
    std.debug.print("storage image coordinate copy passed: format={d} {s}\n", .{ format, if (packed_coordinates) "A16 packed X/Y with poisoned adjacent VGPR" else "32-bit X/Y" });
}

fn runSpilledImageDescriptorProbe(allocator: std.mem.Allocator, compact: bool, empty_index: bool) !void {
    for ([_]bool{ false, true }) |skip_spill| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        const guest = try allocator.create(GuestMemory);
        defer allocator.destroy(guest);
        guest.* = .{};
        const program = 0x2000;
        const source = 0x5000;
        const destination = 0x6000;
        const source_words = imageDescriptorWords(source, 4, 4);
        const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(source_words[0..@as(usize, if (compact) 4 else 8)]));
        const surface = try texture.base();
        for ([_][8]u32{ imageDescriptorWords(source, 4, 4), imageDescriptorWords(destination, 4, 4) }, 0..) |descriptor, image_index|
            for (descriptor, 0..) |word, component| guest.word(0x1000 + image_index * 32 + component * 4, word);
        for ([_]u32{ 0xdead0000, 4 << 16, 0, 0 }, 0..) |word, component| guest.word(0x1040 + component * 4, word);
        const indirection = [_]u32{
            0xf408_1400, 0xfa00_0040, // V#s80:s83 has NUM_RECORDS=0
            0xf420_00e8, 2 << 25, // s_buffer_load_dword s3, V#s80, workgroup s2
            0x8703_ff03, 255, // s_and_b32 s3,s3,255
            0x8f03_8503, // s_lshl_b32 s3,s3,5
        };
        const prefix_words: usize = if (empty_index) indirection.len else 0;
        if (empty_index) for (indirection, 0..) |word, index| guest.word(program + index * 4, word);
        const prolog = [_]u32{
            if (compact) 0xf408_0500 else 0xf40c_0500, if (empty_index) 3 << 25 else 0xfa00_0000, // load source T#
            if (compact) 0xf408_1100 else 0xf40c_1100, 0xfa00_0020, // load destination T#
            vop1(1, 0, if (skip_spill) 128 else 129),
            0x7d84_0080, // VCC depends on a VGPR: host scalar walk cannot choose the branch
            0xbf87_000f, // skip all three saves, clobbers and restores
            0xd761_0027, 0x0001_0044, // save s68 in v39 lane 0
            0xd761_0027, 0x0001_0245, // save s69 in v39 lane 1
            0xd761_0027, 0x0001_0446, // save s70 in v39 lane 2
            0xbec4_0380, 0xbec5_0380, 0xbec6_0380, // borrow s68:s70
            0xd760_0044, 0x0001_0127, 0xd760_0045,
            0x0001_0327, 0xd760_0046, 0x0001_0527,
        };
        for (prolog, 0..) |word, index| guest.word(program + (prefix_words + index) * 4, word);
        var cursor: usize = program + (prefix_words + prolog.len) * 4;
        for (0..4) |y| for (0..4) |x| {
            const r128: u32 = if (compact) 1 << 15 else 0;
            const pixel = [_]u32{ vop1(1, 0, @intCast(128 + x)), vop1(1, 1, @intCast(128 + y)), 0xf000_0f08 | r128, 0x0005_0400, 0xf020_0f08 | r128, 0x0011_0400 };
            for (pixel) |word| {
                guest.word(cursor, word);
                cursor += 4;
            }
            const byte: usize = @intCast(try surface.sourceByteOffset(@intCast(x), @intCast(y), 0, 0));
            for (0..4) |component| guest.bytes[source + byte + component] = @intCast(7 + y * 37 + x * 11 + component);
        };
        guest.word(cursor, 0xbf81_0000);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, (2 << 1) | (if (empty_index) @as(u32, 1 << 7) else 0));
        for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
        try state.writeRegister(.shader, compute.userDataBase(), 0x1000);
        try state.writeRegister(.shader, compute.userDataBase() + 1, 0);
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
        _ = try executor.execute(&stream);
        if (renderer.last_dispatch_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..4) |y| {
            const byte: usize = @intCast(try surface.sourceByteOffset(0, @intCast(y), 0, 0));
            try std.testing.expectEqualSlices(u8, guest.bytes[source + byte ..][0..16], guest.bytes[destination + byte ..][0..16]);
        }
        std.debug.print("spilled image descriptor passed: R128={}, empty_index={}, {s}, RGBA8 copy verified\n", .{ compact, empty_index, if (skip_spill) "original load path" else "save/borrow/restore path" });
    }
}

fn runSampledStorageRefreshProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |timeline| {
        for ([_]bool{ false, true }) |buffer_writer| try runSampledStorageRefreshCase(allocator, buffer_writer, timeline);
    }
}

fn runSampledStorageRefreshCase(allocator: std.mem.Allocator, buffer_writer: bool, timeline: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline });
    defer renderer.deinit();
    const guest = try allocator.create(SizedGuestMemory(524288));
    defer allocator.destroy(guest);
    guest.* = .{};
    const backend = renderer.dcbBackend(guest.interface());
    const source = 0x6000;
    const output = 0x50000;
    const consumer_program = 0x1400;
    const producer_program = 0x1800;
    const readonly_program = 0x1c00;
    const readonly_output = output + 64;
    const consumer_code = [_]u32{
        vop1(1, 0, 255), @bitCast(@as(f32, 32.5 / 64.0)),
        vop1(1, 1, 255), @bitCast(@as(f32, 32.5 / 64.0)),
        0xf09c_0f0a, 0x0040_0400, 0x0000_0001, // sample RGBA, S#s8
        0xe078_0000, 0x8003_0400, // store four floats through V#s12
        0xbf81_0000,
    };
    const image_code = [_]u32{
        vop1(1, 0, 160), // x=32 in the 128-wide writer
        vop1(1, 1, 144), // y=16: same byte as (32,32) in the 64-wide reader
        vop1(1, 4, 8), // packed RGBA byte value from s8
        0xf020_0108, 0x0000_0400, // image_store R32_UINT
        0xbf81_0000,
    };
    const buffer_code = [_]u32{
        vop1(1, 0, 255), 2080, // dword index of the same texel
        vop1(1, 4, 8), // packed RGBA byte value from s8
        mubuf(0x1c, 0, 4, 0, 0)[0],
        mubuf(0x1c, 0, 4, 0, 0)[1],
        0xbf81_0000,
    };
    const readonly_code = [_]u32{
        vop1(1, 0, 160), vop1(1, 1, 144), // same texel as the image writer
        0xf000_0108, 0x0000_0400, // image_load R32_UINT, T#s0
        0xe070_0000, 0x8002_0400, // buffer_store_dword v4, V#s8
        0xbf81_0000,
    };
    const producer_code = if (buffer_writer) &buffer_code else &image_code;
    for (consumer_code, 0..) |word, i| guest.word(consumer_program + i * 4, word);
    for (producer_code, 0..) |word, i| guest.word(producer_program + i * 4, word);
    for (readonly_code, 0..) |word, i| guest.word(readonly_program + i * 4, word);
    const compute = gpu.resources.ShaderStage.compute;
    var consumer = gpu.State{};
    var producer = gpu.State{};
    for ([_]*gpu.State{ &consumer, &producer }, 0..) |state, i| {
        try state.writeRegister(.shader, compute.programRegisterBase(), (if (i == 0) @as(u32, consumer_program) else producer_program) >> 8);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, (if (i == 0) @as(u32, 16) else 9) << 1);
        for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
        var descriptor = if (i == 0) sampledImageDescriptorWords(source, 64, 64) else imageDescriptorWords(source, 128, 32);
        if (i == 1) {
            descriptor[1] = (descriptor[1] & ~(@as(u32, 0x1ff) << 20)) | (20 << 20);
            descriptor[3] = (descriptor[3] & ~@as(u32, 0xfff)) | 4;
            // The default backend defers buffers of at least 256 KiB.
            if (buffer_writer) descriptor = .{ source, 4 << 16, 65536, 0, 0, 0, 0, 0 };
        }
        for (descriptor, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    for (0..4) |i| try consumer.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(i)), 0);
    for ([_]u32{ output, 4 << 16, 4, 0 }, 0..) |word, i| try consumer.writeRegister(.shader, compute.userDataBase() + 12 + @as(u32, @intCast(i)), word);
    var readonly = producer;
    try readonly.writeRegister(.shader, compute.programRegisterBase(), readonly_program >> 8);
    try readonly.writeRegister(.shader, 0x213, 12 << 1);
    for ([_]u32{ readonly_output, 4 << 16, 1, 0 }, 0..) |word, i| try readonly.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(i)), word);
    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var reader = gpu.DcbExecutor{ .state = &consumer, .backend = backend, .allocator = allocator };
    var writer = gpu.DcbExecutor{ .state = &producer, .backend = backend, .allocator = allocator };
    var image_reader = gpu.DcbExecutor{ .state = &readonly, .backend = backend, .allocator = allocator };
    for ([_]u32{ 0, 0x80c0_6020, 0xff19_73e1 }, 0..) |packed_value, phase| {
        if (phase != 0) {
            try producer.writeRegister(.shader, compute.userDataBase() + 8, packed_value);
            _ = try writer.execute(&stream);
            // The first update stays pending; the second is already published.
            // Both must invalidate the old view, even outside its sparse probe.
            try std.testing.expect(std.mem.readInt(u32, guest.bytes[source + 8320 ..][0..4], .little) != packed_value);
            if (phase == 2) {
                try renderer.flushPendingGuestWrites();
                try consumer.writeRegister(.shader, compute.userDataBase() + 8, 2); // another sampler, same view
            }
        }
        for (0..2) |repeat| {
            const misses_before = renderer.texture_cache_misses;
            if (repeat != 0 and phase != 0) {
                // Reading the unchanged allocation must not invalidate its
                // sampled snapshot, for either SSBOs or storage images.
                if (buffer_writer) {
                    _ = try renderer.stageGuestStorageBufferAt(31, source, 65536 * 4);
                } else {
                    _ = try image_reader.execute(&stream);
                    var loaded: [4]u8 = undefined;
                    try renderer.readbackGuestStorageBuffer(readonly_output, &loaded);
                    try std.testing.expectEqual(packed_value, std.mem.readInt(u32, &loaded, .little));
                }
            }
            _ = try reader.execute(&stream);
            var data: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(output, &data);
            for (0..4) |component| {
                const value: f32 = @bitCast(std.mem.readInt(u32, data[component * 4 ..][0..4], .little));
                const expected = @as(f32, @floatFromInt((packed_value >> @intCast(component * 8)) & 255)) / 255.0;
                try std.testing.expectApproxEqAbs(expected, value, 0.0001);
            }
            if (repeat != 0) try std.testing.expectEqual(misses_before, renderer.texture_cache_misses);
        }
    }
    {
        // Native CPU stores can bypass the command-processor write callback.
        // A later storage upload observes this changed byte outside the
        // texture's sparse probe and must invalidate the sampled view.
        const cpu_value: u32 = 0xff80_c040;
        guest.word(source + 8320, cpu_value);
        if (buffer_writer) {
            _ = try renderer.stageGuestStorageBufferAt(31, source, 65536 * 4);
        } else {
            _ = try image_reader.execute(&stream);
            var loaded: [4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(readonly_output, &loaded);
            try std.testing.expectEqual(cpu_value, std.mem.readInt(u32, &loaded, .little));
        }
        _ = try reader.execute(&stream);
        var data: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(output, &data);
        for (0..4) |component| {
            const value: f32 = @bitCast(std.mem.readInt(u32, data[component * 4 ..][0..4], .little));
            const expected = @as(f32, @floatFromInt((cpu_value >> @intCast(component * 8)) & 255)) / 255.0;
            try std.testing.expectApproxEqAbs(expected, value, 0.0001);
        }
    }
    std.debug.print("sampled storage refresh passed: {s} writer, timeline={}, cached UNORM view, pending/published writes, sampler change, read-only reuse and CPU upload\n", .{ if (buffer_writer) "buffer" else "image", timeline });
}

fn runPackedUnormStorageProbe(allocator: std.mem.Allocator, timeline: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xf000_0f08, 0x0000_0400, // load RGBA, T#s0
        0xf020_0f08, 0x0002_0400, // store RGBA, T#s8
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x1000 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 0x10);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (16 << 1) | (1 << 11));
    for ([_]u32{ 4, 16, 1 }, 0..) |size, axis| try state.writeRegister(.shader, 0x207 + @as(u32, @intCast(axis)), size);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const packed_cases = [_]u32{ 0, 0xffffffff, 1, 0x800, 0x400000, 0x200 | (1024 << 11) | (767 << 22), 0x12345678, 0x87654321 };
    for (0..3) |pass| {
        const storing = pass == 2;
        for (0..16) |y| for (0..4) |x| {
            if (storing) {
                for ([_]f32{ -1, 0.5, 2, 1 }, 0..) |value, channel|
                    guest.word(0x5000 + y * 256 + x * 16 + channel * 4, @bitCast(value));
            } else guest.word(0x5000 + y * 256 + x * 4, packed_cases[(y * 4 + x + pass) % packed_cases.len]);
        };
        @memset(guest.bytes[0x9000..0xa000], 0xcc);
        for ([_]u32{ 0x5000, 0x9000 }, 0..) |address, slot| {
            var descriptor = imageDescriptorWords(address, 4, 16);
            const format: u32 = if ((slot == 0) == storing) 77 else 30;
            descriptor[1] = (descriptor[1] & ~@as(u32, 0x1ff00000)) | (format << 20);
            // The second read changes selectors, including constant alpha.
            if (slot == 0 and pass == 1) descriptor[3] = (descriptor[3] & ~@as(u32, 0xfff)) | 0x032e; // Z,Y,X,1
            for (descriptor, 0..) |word, component|
                try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(slot * 8 + component)), word);
        }
        _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
        if (renderer.last_dispatch_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..16) |y| for (0..4) |x| {
            if (storing) {
                try std.testing.expectEqual(@as(u32, (1024 << 11) | (1023 << 22)), std.mem.readInt(u32, guest.bytes[0x9000 + y * 256 + x * 4 ..][0..4], .little));
            } else {
                const packed_word = packed_cases[(y * 4 + x + pass) % packed_cases.len];
                var values = [_]f32{ @as(f32, @floatFromInt(packed_word & 2047)) / 2047, @as(f32, @floatFromInt((packed_word >> 11) & 2047)) / 2047, @as(f32, @floatFromInt(packed_word >> 22)) / 1023, 1 };
                if (pass == 1) std.mem.swap(f32, &values[0], &values[2]);
                for (values, 0..) |expected, channel| {
                    const actual: f32 = @bitCast(std.mem.readInt(u32, guest.bytes[0x9000 + y * 256 + x * 16 + channel * 4 ..][0..4], .little));
                    try std.testing.expectApproxEqAbs(expected, actual, 0.000001);
                }
            }
        };
    }
    std.debug.print("packed 11/11/10 UNORM passed: load, selectors, refreshed input, clamped store and round-to-even; timeline={}\n", .{timeline});
}

fn runPredicatedImageLoadProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const program = 0x1000;
    const source = 0x5000;
    const destination = 0x7000;
    const width = 4;
    const height = 16;
    const pitch = 256;
    const words = [_]u32{
        0x7daa_0080, // v_cmpx_ne_u32 EXEC, 0, v0
        0xbf88_0004, // s_cbranch_execz clear branch
        0xf000_0f08, 0x0000_0400, // image_load v4:v7, v0:v1, T#s0
        0xf020_0f08, 0x0002_0400, // image_store v4:v7, v0:v1, T#s8
        0xbefe_087e, // s_not_b64 EXEC, EXEC
        0xbf88_0006, // s_cbranch_execz end
        vop1(1, 4, 128),
        vop1(1, 5, 128),
        vop1(1, 6, 128),
        vop1(1, 7, 128),
        0xf020_0f08,
        0x0002_0400,
        0xbf81_0000,
    };
    for (words, 0..) |word, index| guest.word(program + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (16 << 1) | (1 << 11)); // USER_SGPR=16, local X/Y
    try state.writeRegister(.shader, 0x207, width);
    try state.writeRegister(.shader, 0x208, height);
    try state.writeRegister(.shader, 0x209, 1);
    const descriptors = [_][8]u32{
        imageDescriptorWords(source, width, height),
        imageDescriptorWords(destination, width, height),
    };
    for (descriptors, 0..) |descriptor, index| {
        for (descriptor, 0..) |word, component| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index * 8 + component)), word);
        }
    }
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    // Reuse the translated shader and image views with different input bytes.
    for (0..2) |pass| {
        for (0..height) |y| {
            for (0..width * 4) |byte| {
                guest.bytes[source + y * pitch + byte] = @intCast(((y * width * 4 + byte) * 13 + 7 + pass * 41) & 0xff);
            }
        }
        @memset(guest.bytes[destination .. destination + pitch * height], 0xa5);
        _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
        if (renderer.last_dispatch_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..height) |y| {
            for (0..width * 4) |byte| {
                const expected: u8 = if (byte < 4) 0 else guest.bytes[source + y * pitch + byte];
                try std.testing.expectEqual(expected, guest.bytes[destination + y * pitch + byte]);
            }
        }
    }
    std.debug.print("predicated image loads passed: 64 lanes, CMPX copy, complementary clear, and refreshed input\n", .{});
}

fn runFloatRoundingProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const lanes = 64;
    // Cancellation distinguishes two roundings (MAD/MAC/MUL+ADD) from FMA.
    // Load operands from memory so the host cannot fold the expressions.
    const cases = [_][3]f32{
        .{ 0x1.000002p0, 0x1.fffffcp-1, -1 },
        .{ 4097, 4097, -16785408 },
        .{ -4097, 4097, 16785408 },
        .{ 1.5, 2, 0.25 },
    };
    const separate = [_]f32{ 0, 0, 0, 3.25 };
    const fused = [_]f32{ -0x1p-46, 1, -1, 3.25 };
    const load = mubuf(0x0e, 0, 1, 0, 0);
    const store = mubuf(0x1e, 0, 8, 0, 4);
    const sources = 257 | (258 << 9) | (259 << 18);
    const words = [_]u32{
        load[0], load[1],
        0xd5410008, sources, // MAD v8, v1, v2, v3
        vop1(1, 9, 259), vop2(0x1f, 9, 1, 2), // MAC v9, v1, v2
        vop2(0x08, 10, 1, 2), vop2(0x03, 10, 10, 3), // MUL then ADD
        0xd54b000b, sources, // explicit FMA v11, v1, v2, v3
        store[0],   store[1],
        0xbf810000,
    };
    for (words, 0..) |word, index| guest.word(0x1000 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 0x10);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x5000, 16 << 16, lanes, 0, 0x6000, 16 << 16, lanes, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    for (0..2) |pass| {
        for (0..lanes) |lane| for (cases[(lane + pass) % cases.len], 0..) |value, component|
            guest.word(0x5000 + lane * 16 + component * 4, @bitCast(value));
        _ = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        var output: [lanes * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x6000, &output);
        for (0..lanes) |lane| for (0..4) |component| {
            const index = (lane + pass) % cases.len;
            const expected: u32 = @bitCast(if (component == 3) fused[index] else separate[index]);
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little));
        };
    }
    std.debug.print("float rounding passed: MAD, MAC, MUL+ADD and FMA, 64 lanes and changed inputs\n", .{});

    // Exercise both register operands and the literal +infinity encoding.
    const load_pair = mubuf(0x0d, 0, 17, 0, 0);
    const store_pair = mubuf(0x1d, 0, 17, 0, 4);
    const legacy = [_]u32{
        load_pair[0],           load_pair[1],
        vop2(0x07, 17, 17, 18),
        0x0e24_24ff,   0x7f80_0000, // v_mul_legacy_f32 v18, +infinity, v18
        store_pair[0], store_pair[1],
        0xbf81_0000,
    };
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    const Case = struct { a: f32, b: f32, product: f32, inf_times_b: f32 };
    const products = [_]Case{
        .{ .a = -0.0, .b = inf, .product = 0, .inf_times_b = inf },
        .{ .a = inf, .b = -0.0, .product = 0, .inf_times_b = 0 },
        .{ .a = nan, .b = 0, .product = 0, .inf_times_b = 0 },
        .{ .a = 0, .b = nan, .product = 0, .inf_times_b = nan },
        .{ .a = 2, .b = nan, .product = nan, .inf_times_b = nan },
        .{ .a = 2, .b = -3, .product = -6, .inf_times_b = -inf },
    };
    for (legacy, 0..) |word, i| guest.word(0x2000 + i * 4, word);
    try state.writeRegister(.shader, 0x20c, 0x20);
    for (0..lanes) |lane| {
        const case = products[lane % products.len];
        guest.word(0x5000 + lane * 16, @bitCast(case.a));
        guest.word(0x5004 + lane * 16, @bitCast(case.b));
    }
    _ = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
    var output: [lanes * 16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x6000, &output);
    for (0..lanes) |lane| {
        const case = products[lane % products.len];
        for ([_]f32{ case.product, case.inf_times_b }, 0..) |expected, i| {
            const bits = std.mem.readInt(u32, output[lane * 16 + i * 4 ..][0..4], .little);
            if (std.math.isNan(expected)) {
                try std.testing.expect(std.math.isNan(@as(f32, @bitCast(bits))));
            } else try std.testing.expectEqual(@as(u32, @bitCast(expected)), bits);
        }
    }
    std.debug.print("legacy multiply passed for finite values, signed zero, infinity and NaN\n", .{});
}

fn runTrigonometricProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const inputs = [_]f32{
        0,                 -0.0,               0.25,              -0.25,   0.5,      -0.5,      0.75,                   -0.75,
        1,                 -1,                 0.125,             -0.125,  0.375,    -0.375,    0.1375,                 -0.1375,
        17.125,            -17.125,            255.25,            -255.25, 4096.375, -4096.375, std.math.floatMax(f32), -std.math.floatMax(f32),
        std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32),
    };
    const load = mubuf(0x0c, 0, 1, 0, 0);
    const store = mubuf(0x1d, 0, 2, 0, 4);
    const words = [_]u32{
        load[0], load[1],
        vop1(53, 2, 257), // v_sin_f32 v2, v1
        vop1(54, 3, 257), // v_cos_f32 v3, v1
        store[0],
        store[1],
        0xbf81_0000,
    };
    for (words, 0..) |word, index| guest.word(0x1000 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 0x10);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    try state.writeRegister(.shader, 0x207, inputs.len);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    const descriptors = [_][4]u32{
        .{ 0x5000, 4 << 16, inputs.len, 0 },
        .{ 0x6000, 8 << 16, inputs.len, 0 },
    };
    for (descriptors, 0..) |descriptor, index| {
        for (descriptor, 0..) |word, component| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index * 4 + component)), word);
        }
    }
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for (0..2) |pass| {
        for (inputs, 0..) |input, index| guest.word(0x5000 + index * 4, @bitCast(if (pass == 0) input else -input));
        _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
        if (renderer.last_dispatch_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (inputs, 0..) |input, index| {
            const value = if (pass == 0) input else -input;
            const actual = [2]f32{
                @bitCast(std.mem.readInt(u32, guest.bytes[0x6000 + index * 8 ..][0..4], .little)),
                @bitCast(std.mem.readInt(u32, guest.bytes[0x6004 + index * 8 ..][0..4], .little)),
            };
            if (!std.math.isFinite(value)) {
                try std.testing.expect(std.math.isNan(actual[0]) and std.math.isNan(actual[1]));
                continue;
            }
            const turns: f64 = value - @trunc(value);
            const angle = turns * (2 * std.math.pi);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@sin(angle))), actual[0], 0.000003);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@cos(angle))), actual[1], 0.000003);
            if (value == 0) try std.testing.expectEqual(@as(u32, @bitCast(value)), @as(u32, @bitCast(actual[0])));
            if (@abs(turns) == 0.25 or @abs(turns) == 0.75) try std.testing.expectEqual(@as(f32, 0), actual[1]);
            if (@abs(value) == std.math.floatMax(f32)) try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(actual[0])));
        }
    }
    std.debug.print("trigonometry passed: turns, exact quadrants, signed zero, large finite inputs, NaN/Inf and changed inputs\n", .{});
}

fn runComputeSampledImageKernel(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
) !void {
    const program = 0x1c00;
    var cursor: usize = program;
    guest.word(cursor, vop1(0x01, 0, 255)); // v0 = 0.25
    guest.word(cursor + 4, 0x3e80_0000);
    cursor += 8;
    guest.word(cursor, vop1(0x01, 1, 255)); // v1 = 0.25
    guest.word(cursor + 4, 0x3e80_0000);
    cursor += 8;
    guest.word(cursor, 0xf09c_010a); // image_sample_lz dmask:x, dim:2d, one NSA dword
    guest.word(cursor + 4, 0x0040_0200); // v2, v0 + NSA, s[0:7], s[8:11]
    guest.word(cursor + 8, 0x0000_0001); // NSA coordinate 1 is v1
    cursor += 12;
    guest.word(cursor, 0xe070_0000); // buffer_store_dword v2, v0, s[12:15], 0
    guest.word(cursor + 4, 0x8003_0200);
    guest.word(cursor + 8, 0xbf81_0000);

    const width = 4;
    const height = 4;
    const source = 0x7000;
    const destination = 0x10000;
    const row_pitch_bytes = 256;
    const allocation_bytes = row_pitch_bytes * height;
    @memset(guest.bytes[source .. source + allocation_bytes], 0);
    @memset(guest.bytes[destination .. destination + 4], 0);
    for (0..height) |y| {
        for (0..width) |x| {
            const pixel = source + y * row_pitch_bytes + x * 4;
            guest.bytes[pixel] = 255;
            guest.bytes[pixel + 1] = @intCast(x * 17);
            guest.bytes[pixel + 2] = @intCast(y * 19);
            guest.bytes[pixel + 3] = 255;
        }
    }

    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    try state.writeRegister(.shader, 0x207, 1);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    const image = sampledImageDescriptorWords(source, width, height);
    for (image, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    for (0..4) |index| {
        try state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(index)), 0);
    }
    const output_descriptor = [_]u32{ destination, 4 << 16, 1, 0 };
    for (output_descriptor, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + 12 + @as(u32, @intCast(index)), word);
    }

    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    _ = executor.execute(&stream) catch |err| {
        std.debug.print("compute sampled image refused: {s} (renderer: {s})\n", .{
            @errorName(err),
            if (renderer.last_dispatch_error) |reason| @errorName(reason) else "none",
        });
        return err;
    };
    const sampled = std.mem.readInt(u32, guest.bytes[destination..][0..4], .little);
    if (sampled != 0x3f80_0000) {
        std.debug.print("compute sampled image mismatch: got 0x{x:0>8}, want 0x3f800000\n", .{sampled});
        return error.ComputeSampledImageMismatch;
    }
}

fn runCompressedArrayCopyKernel(allocator: std.mem.Allocator, renderer: *vulkan.Renderer, guest: *GuestMemory, backend: gpu.DcbBackend, gather: bool) !void {
    const program: u32 = if (gather) 0x3000 else 0x2000;
    const table = 0x4000;
    const source = 0x8000;
    const destination = 0xa000;
    var input = sampledImageDescriptorWords(source, 4, 4);
    input[1] = (input[1] & ~(@as(u32, 0x1ff) << 20)) | (@as(u32, 169) << 20); // BC1_UNORM
    input[3] = (input[3] & 0x0fff_ffff) | (@as(u32, 13) << 28);
    input[4] = 1; // two layers
    var output = sampledImageDescriptorWords(destination, 4, 4);
    output[3] = (output[3] & 0x0fff_ffff) | (@as(u32, 13) << 28);
    output[4] = 1;
    const source_layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&input));
    const source_view = try source_layout.subresource(0, 0, 2);
    const output_layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&output));
    const output_view = try output_layout.subresource(0, 0, 2);
    @memset(guest.bytes[source .. source + 4096], 0);
    @memset(guest.bytes[destination .. destination + 4096], 0);
    guest.word(source, 0xf800); // red BC1 block on slice zero
    guest.word(source + @as(usize, @intCast(source_view.source_layer_bytes)), 0x07e0); // green on slice one
    for ([_][8]u32{ input, output }, 0..) |descriptor, index| {
        for (descriptor, 0..) |word, slot| guest.word(table + index * 32 + slot * 4, word);
    }
    for (0..4) |index| guest.word(table + 64 + index * 4, 0); // nearest sampler
    const marker = 0xc000;
    for ([_]u32{ marker, 4 << 16, 4, 0 }, 0..) |word, index| guest.word(table + 80 + index * 4, word);
    const fetch_code = [_]u32{
        0xf40c_0200, 125 << 25, // T# s8:s15 = compressed input
        0xf408_0600, (125 << 25) | 80, // V# s24:s27 = completion marker
        vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 129), // texel (0,0,1)
        0xf000_0f28, 0x0002_0400, // array load v4:v7
        0xe070_0000, 0x8006_0500, // unconditional marker = green (1.0)
        0xf400_1a80, (125 << 25) | 64, // s_load_dword vcc_lo, output enabled
        0xbefe_04c1, // s_mov_b64 exec, -1
        0xbf8c_007f, // s_waitcnt
        0xbf07_6a80, // s_cmp_lg_u32 0, vcc_lo
        0xbf84_0004, // skip output descriptor setup AND store when disabled
        0xf40c_0200, (125 << 25) | 32, // same SGPRs now name the output
        0xf020_0f28, 0x0002_0400, // array store v4:v7
        0xbf81_0000,
    };
    const gather_code = [_]u32{
        0xf40c_0200, 125 << 25, // T# s8:s15 = compressed input
        0xf408_0400, (125 << 25) | 64, // S# s16:s19
        vop1(1, 0, 255), 0x3f00_0000, // normalized u = 0.5
        vop1(1, 1, 255), 0x3f00_0000, // normalized v = 0.5
        vop1(1, 2, 255), 0x3f80_0000, // array layer = 1.0
        0xf11c_0228, 0x0082_0400, // gather green from slice one into v4:v7
        0xf40c_0200, (125 << 25) | 32, // T# now names the output
        vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 129), // integer texel (0,0,1)
        0xf020_0f28, 0x0002_0400, // store all four gathered values
        0xbf81_0000,
    };
    const code: []const u32 = if (gather) &gather_code else &fetch_code;
    for (code, 0..) |word, index| guest.word(program + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, compute.userDataBase(), table);
    try state.writeRegister(.shader, compute.userDataBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    try state.writeRegister(.shader, 0x207, 1);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const result = destination + @as(usize, @intCast(output_view.source_layer_bytes));
    const expected: [4]u8 = if (gather) .{ 255, 255, 255, 255 } else .{ 0, 255, 0, 255 };
    const flags: []const u32 = if (gather) &.{0} else &.{ 0, 1, 0, 1 };
    for (flags, 0..) |enabled, index| {
        guest.word(table + 64, enabled);
        guest.word(marker, 0);
        _ = try executor.execute(&stream);
        try renderer.flushPendingGuestWrites();
        if (!gather) {
            try std.testing.expectEqual(@as(u32, 0x3f80_0000), std.mem.readInt(u32, guest.bytes[marker..][0..4], .little));
        }
        const pixel: []const u8 = if (!gather and index == 0) &.{ 0, 0, 0, 0 } else &expected;
        try std.testing.expectEqualSlices(u8, pixel, guest.bytes[result..][0..4]);
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, guest.bytes[destination..][0..4]);
}

fn multiplyScalar(destination: u8, scalar: u8, vector: u8) u32 {
    return (8 << 25) | (@as(u32, destination) << 17) |
        (@as(u32, vector) << 9) | @as(u32, scalar);
}

fn runFragmentScalarReuseProbe(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
    state: *gpu.State,
    color_address: usize,
) !void {
    const program = 0xc000;
    const table = 0xc400;
    const source = 0xc800;
    const buffer = 0xc700;
    guest.word(source, 0xffff_ffff);
    guest.word(buffer, 0x3f00_0000);
    for (sampledImageDescriptorWords(source, 1, 1), 0..) |word, index| guest.word(table + index * 4, word);
    for (0..4) |index| guest.word(table + 32 + index * 4, 0);
    for ([_]u32{ buffer, 4 << 16, 1, 0 }, 0..) |word, index| guest.word(table + 96 + index * 4, word);
    for (0..8) |index| guest.word(table + 48 + index * 4, 0x3f80_0000);
    for (0..4) |index| {
        guest.word(table + 80 + index * 4, 0x3f80_0000);
        guest.word(table + 112 + index * 4, 0x3f80_0000);
    }
    guest.word(table + 52, 0x3f00_0000);
    guest.word(table + 56, 0x3f40_0000);
    const code = [_]u32{
        0xf40c_0200, 125 << 25, // T# s8:s15
        0xf408_0400, (125 << 25) | 32, // S# s16:s19
        0xf408_0600,     (125 << 25) | 96, // V# s24:s27
        vop1(1, 0, 240), vop1(1, 1, 240),
        0xf09c_0f08, 0x0082_0400, // sample white into v4:v7
        0xe030_0000, 0x8006_0800, // load multiplier v8 from V#s24
        0xf40c_0200, (125 << 25) | 48, // same T# registers now hold color constants
        0xf408_0400, (125 << 25) | 80, // same S# registers now hold scale
        0xf408_0600,              (125 << 25) | 112, // same V# registers now hold scale
        0xbf8c_007f,              multiplyScalar(4, 8, 4),
        multiplyScalar(5, 9, 5),  multiplyScalar(6, 10, 6),
        multiplyScalar(7, 11, 7), multiplyScalar(4, 16, 4),
        multiplyScalar(5, 17, 5), multiplyScalar(6, 18, 6),
        multiplyScalar(7, 19, 7), multiplyScalar(4, 24, 4),
        multiplyScalar(5, 25, 5), multiplyScalar(6, 26, 6),
        multiplyScalar(7, 27, 7),
        vop2(8, 4, 4, 8), // red also consumes the real buffer load
        0xf800_080f,
        0x0706_0504,
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(program + index * 4, word);
    const pixel = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, pixel.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel.userDataBase() - 1, 2 << 1);
    try state.writeRegister(.shader, pixel.userDataBase(), table);
    try state.writeRegister(.shader, pixel.userDataBase() + 1, 0);
    var executor = gpu.DcbExecutor{ .state = state, .backend = backend, .allocator = allocator };
    var first_misses: u64 = 0;
    for ([_]u32{ 0x3e80_0000, 0x3f40_0000 }, 0..) |red, iteration| {
        // Streaming a different guest texture must also reuse the pipeline.
        const texture_address = source + iteration * 256;
        guest.word(texture_address, 0xffff_ffff);
        guest.word(table, @intCast(texture_address >> 8));
        guest.word(table + 48, red);
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error != null) return error.FragmentScalarReuseRejected;
        try renderer.flushPendingGuestWrites();
        const result = guest.bytes[color_address + (32 * 64 + 32) * 4 ..][0..4];
        const expected: [4]u8 = .{ if (iteration == 0) 32 else 96, 128, 191, 255 };
        std.debug.print("fragment reused scalar registers: {any}\n", .{result});
        for (result, expected) |actual, wanted| try std.testing.expect(@abs(@as(i32, actual) - @as(i32, wanted)) <= 1);
        if (iteration == 0) first_misses = renderer.graphics_pipeline_cache_misses else try std.testing.expectEqual(first_misses, renderer.graphics_pipeline_cache_misses);
    }
    std.debug.print("fragment scalar reuse passed: T#/S#/V# lifetimes, streamed textures, dynamic colors and stable pipeline\n", .{});
}

fn runFragmentStorageProbe(
    allocator: std.mem.Allocator,
    renderer: *vulkan.Renderer,
    guest: *GuestMemory,
    backend: gpu.DcbBackend,
    state: *gpu.State,
    color_address: usize,
) !void {
    const program = 0xd000;
    const destination = 0xe000;
    const extent = 64;
    var descriptor = sampledImageDescriptorWords(destination, extent, extent);
    descriptor[1] = (descriptor[1] & ~(@as(u32, 0x1ff) << 20)) | (23 << 20); // RG16_UNORM
    descriptor[3] = (descriptor[3] & 0x0fff_ffff) | (13 << 28);
    descriptor[4] = 1; // two array layers
    const layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&descriptor));
    const view = try layout.subresource(0, 0, 2);
    const layer_bytes: usize = @intCast(view.source_layer_bytes);
    for (0..layer_bytes * 2 / 4) |index| guest.word(destination + index * 4, 0x2222_1111);
    const code = [_]u32{
        0xc801_0000, 0xc805_0100, // interpolated UV fallback = FragCoord / extent
        vop1(1, 5, 255),  0x4280_0000, // 64.0
        vop2(8, 2, 0, 5), vop2(8, 3, 1, 5),
        vop1(7, 2, 258), vop1(7, 3, 259), // integer texel coordinates
        vop1(1, 4, 129), // array slice 1
        vop1(1, 10, 8), vop1(1, 11, 9), // RG from live USER_DATA
        vop1(1, 6, 255), 0x3f00_0000, // left half: u < 0.5
        0xbe94_047e, // s_mov_b64 s20, exec
        0x7c22_0d00, // v_cmpx_lt_f32 v0, v6
        0xf020_0328, 0x0000_0a02, // image_store v10:v11, v2:v4, s0 dmask:rg array
        0xbefe_0414, // restore EXEC before the color export
        vop1(1, 12, 128),
        vop1(1, 13, 128),
        vop1(1, 14, 242),
        vop1(1, 15, 242),
        0xf800_080f, 0x0f0e_0d0c, // blue MRT0 on both halves
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(program + index * 4, word);
    const pixel = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, pixel.programRegisterBase(), program >> 8);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel.userDataBase() - 1, 10 << 1);
    for (descriptor, 0..) |word, index| try state.writeRegister(.shader, pixel.userDataBase() + @as(u32, @intCast(index)), word);
    try state.writeRegister(.shader, pixel.userDataBase() + 9, 0x3f40_0000); // G = .75
    const stream = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    var executor = gpu.DcbExecutor{ .state = state, .backend = backend, .allocator = allocator };
    // Queue two writers, then consume the resident result as both a storage
    // image and a sampled image, without first materializing it on the CPU.
    for ([_]bool{ false, true }) |sampled| {
        const final_red: u32 = if (sampled) 0x3e80_0000 else 0x3f40_0000;
        for ([_]u32{ 0x3f00_0000, final_red }) |red| {
            try state.writeRegister(.shader, pixel.userDataBase() + 8, red);
            _ = try executor.execute(&stream);
            if (renderer.last_draw_error != null) return error.FragmentStorageDrawFailed;
        }
        const consumer_program: u32 = if (sampled) 0xca00 else 0xc000;
        const buffer = 0x18000;
        const load_code = [_]u32{
            vop1(1, 0, 152), vop1(1, 1, 160), vop1(1, 2, 129), // (24,32,1)
            0xf000_0328, 0x0000_0400, // array image_load RG -> v4:v5
            0xe074_0000, 0x8002_0400, // buffer_store_dwordx2 -> V#s8
            0xbf81_0000,
        };
        const sample_code = [_]u32{
            vop1(1, 0, 255), @bitCast(@as(f32, 24.5 / 64.0)),
            vop1(1, 1, 255), @bitCast(@as(f32, 32.5 / 64.0)),
            vop1(1, 2, 242), // array slice 1.0
            0xf09c_0328, 0x0040_0400, // array image_sample_lz RG, S#s8
            0xe074_0000, 0x8003_0400, // buffer_store_dwordx2 -> V#s12
            0xbf81_0000,
        };
        const consumer_code: []const u32 = if (sampled) &sample_code else &load_code;
        for (consumer_code, 0..) |word, index| guest.word(consumer_program + index * 4, word);
        var consumer_state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try consumer_state.writeRegister(.shader, compute.programRegisterBase(), consumer_program >> 8);
        try consumer_state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try consumer_state.writeRegister(.shader, 0x213, (if (sampled) @as(u32, 16) else 12) << 1);
        for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try consumer_state.writeRegister(.shader, reg, 1);
        for (descriptor, 0..) |word, index| try consumer_state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        for (0..4) |index| try consumer_state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(index)), 0);
        const buffer_sgpr: u32 = if (sampled) 12 else 8;
        for ([_]u32{ buffer, 4 << 16, 2, 0 }, 0..) |word, index| {
            try consumer_state.writeRegister(.shader, compute.userDataBase() + buffer_sgpr + @as(u32, @intCast(index)), word);
        }
        guest.word(buffer, 0);
        guest.word(buffer + 4, 0);
        var consumer = gpu.DcbExecutor{ .state = &consumer_state, .backend = backend, .allocator = allocator };
        const translated_before = renderer.translated_dispatches;
        _ = try consumer.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
        if (renderer.translated_dispatches != translated_before + 1) {
            std.debug.print("fragment consumer did not execute on GPU: sampled={any} error={any}\n", .{ sampled, renderer.last_dispatch_error });
            return error.FragmentStorageConsumerSkipped;
        }
        var readback: [8]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(buffer, &readback);
        const red: f32 = @bitCast(std.mem.readInt(u32, readback[0..4], .little));
        const green: f32 = @bitCast(std.mem.readInt(u32, readback[4..8], .little));
        try std.testing.expectApproxEqAbs(@as(f32, @bitCast(final_red)), red, 0.0001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.75), green, 0.0001);
    }
    try renderer.flushPendingGuestWrites();
    for ([_]usize{ 24, 40 }) |x| {
        const offset = (32 * extent + x) * 4;
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, guest.bytes[color_address + offset ..][0..4]);
        try std.testing.expectEqual(@as(u32, 0x2222_1111), std.mem.readInt(u32, guest.bytes[destination + offset ..][0..4], .little));
        const written = guest.bytes[destination + layer_bytes + offset ..][0..4];
        if (x < 32) {
            for ([_]usize{ 0, 2 }) |component| {
                const value = std.mem.readInt(u16, written[component..][0..2], .little);
                const expected: u16 = if (component == 0) 16384 else 49151;
                try std.testing.expect(value >= expected - 1 and value <= expected + 1);
            }
        } else try std.testing.expectEqual(@as(u32, 0x2222_1111), std.mem.readInt(u32, written, .little));
    }
    std.debug.print("fragment storage passed: RG array slice, per-pixel EXEC, color export, queued reuse, storage/sample consumers and writeback\n", .{});

    const feedback_descriptor = sampledImageDescriptorWords(@intCast(color_address), extent, extent);
    const feedback_code = [_]u32{
        0xc801_0000,      0xc805_0100,
        vop1(1, 5, 255),  0x4280_0000,
        vop2(8, 2, 0, 5), vop2(8, 3, 1, 5),
        vop1(7, 2, 258),  vop1(7, 3, 259),
        0xf000_0f08, 0x0000_0402, // read the prior RGBA attachment texel
        0xbf8c_3f70,
        vop1(1, 8, 8), vop2(3, 4, 4, 8), // add .25 to its red channel
        0xf800_080f,   0x0706_0504,
        0xbf81_0000,
    };
    const feedback_program = 0xd400;
    for (feedback_code, 0..) |word, index| guest.word(feedback_program + index * 4, word);
    try state.writeRegister(.shader, pixel.programRegisterBase(), feedback_program >> 8);
    for (feedback_descriptor, 0..) |word, index| try state.writeRegister(.shader, pixel.userDataBase() + @as(u32, @intCast(index)), word);
    try state.writeRegister(.shader, pixel.userDataBase() + 8, 0x3e80_0000);
    // Each queued draw must snapshot the output of the preceding draw, without
    // aliasing the active attachment or reading a stale guest-memory copy.
    for (0..3) |_| {
        _ = try executor.execute(&stream);
        if (renderer.last_draw_error != null) return error.FragmentStorageFeedbackRejected;
    }
    try renderer.flushPendingGuestWrites();
    for ([_]usize{ 24, 40 }) |x| {
        const value = guest.bytes[color_address + (32 * extent + x) * 4 ..][0..4];
        std.debug.print("fragment attachment snapshot result x={d}: {any}\n", .{ x, value });
        try std.testing.expect(value[0] >= 190 and value[0] <= 193);
        try std.testing.expectEqualSlices(u8, &.{ 0, 255, 255 }, value[1..4]);
    }
    std.debug.print("fragment attachment snapshots passed: three queued reads and exports consume each preceding GPU result\n", .{});

    // Keep the old 64x64 blue attachment resident, then render red into a
    // smaller view of the same guest allocation. Storage reads must see the
    // latest raster output, including when the consumer requests the old extent.
    const resized_program = 0xd800;
    const red_code = [_]u32{
        vop1(1, 0, 242), vop1(1, 1, 128),
        vop1(1, 2, 128), vop1(1, 3, 242),
        0xf800_080f,     0x0302_0100,
        0xbf81_0000,
    };
    for (red_code, 0..) |word, index| guest.word(resized_program + index * 4, word);
    try state.writeRegister(.shader, pixel.programRegisterBase(), resized_program >> 8);
    try state.writeRegister(.context, 0x319, 3);
    try state.writeRegister(.context, 0x3b0, (31 << 14) | 31);
    try state.writeRegister(.context, 0x00d, 32 | (32 << 16));
    try state.writeRegister(.context, 0x095, 32 | (32 << 16));
    _ = try executor.execute(&stream);
    if (renderer.last_draw_error != null) return error.ResizedStorageSourceDrawFailed;

    const consumer_program = 0xdc00;
    const buffer = 0x18000;
    const load_code = [_]u32{
        vop1(1, 0, 144), vop1(1, 1, 144), // (16,16)
        0xf000_0f08, 0x0000_0400, // image_load RGBA -> v4:v7
        0xe078_0000, 0x8002_0400, // buffer_store_dwordx4 -> V#s8
        0xbf81_0000,
    };
    for (load_code, 0..) |word, index| guest.word(consumer_program + index * 4, word);
    var consumer_state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try consumer_state.writeRegister(.shader, compute.programRegisterBase(), consumer_program >> 8);
    try consumer_state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try consumer_state.writeRegister(.shader, 0x213, 12 << 1);
    for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try consumer_state.writeRegister(.shader, reg, 1);
    for ([_]u32{ buffer, 4 << 16, 4, 0 }, 0..) |word, index|
        try consumer_state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(index)), word);
    var consumer = gpu.DcbExecutor{ .state = &consumer_state, .backend = backend, .allocator = allocator };
    for ([_]u32{ 32, 64 }) |consumer_extent| {
        const image = sampledImageDescriptorWords(@intCast(color_address), consumer_extent, consumer_extent);
        for (image, 0..) |word, index|
            try consumer_state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        const translated_before = renderer.translated_dispatches;
        _ = try consumer.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
        try std.testing.expectEqual(translated_before + 1, renderer.translated_dispatches);
        var readback: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(buffer, &readback);
        for ([_]f32{ 1, 0, 0, 1 }, 0..) |expected, component| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, readback[component * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.0001);
        }
        std.debug.print("resized storage attachment passed: newest 32x32 raster output, {d}x{d} consumer\n", .{ consumer_extent, consumer_extent });
    }
}

fn runInlineMetadataBufferProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    var memory = guest.interface();
    memory.shader_header = struct {
        fn header(_: ?*anyopaque, program: u64) ?u64 {
            return if (program == 0x100) 0x600 else null;
        }
    }.header;
    _ = renderer.dcbBackend(memory);
    // The captured scene layout has an SRT declaration of two words, with
    // its actual input V# at USER_DATA[6:9]. Resolving metadata offset 6 as an
    // SRT access used to abort this dispatch before its inline buffer read.
    guest.word(0x608, 0x700);
    guest.word(0x700, 0x740);
    guest.word(0x720, 0x750);
    guest.word(0x728, 2 << 16); // eud=0, srt=2
    guest.word(0x72c, 2); // two direct entries
    guest.word(0x734, 2); // two constant-buffer entries
    guest.word(0x740, 0x0000_ffff); // SRT pointer at USER_DATA[0]
    guest.word(0x750, 0x8006_7fff); // unused slot 0; buffer slot 1 offset 6
    const code = [_]u32{
        sop1(4, 12, 2), sop1(4, 14, 4), // output V# from USER_DATA[2:5]
        0xf420_0003, 125 << 25, // s_buffer_load_dword s0, s6:s9, 0
        vop1(1, 0, 0), // v0 = loaded scalar
        0xe070_0000, 0x8003_0000, // buffer_store_dword v0, s12:s15
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 10 << 1);
    const userdata = [_]u32{ 0x400, 0, 0x11000, 4 << 16, 1, 0x5204, 0x10000, 4 << 16, 1, 0x5204 };
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for ([_]u32{ 0x1234_5678, 0xaabb_ccdd }) |expected| {
        guest.word(0x10000, expected);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var result: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &result);
        try std.testing.expectEqual(expected, std.mem.readInt(u32, &result, .little));
    }
    std.debug.print("inline metadata buffer probe passed: USER_DATA buffer offsets are independent of SRT size\n", .{});
}

fn runVectorImageProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{
        0xf40c_0400, 125 << 25, // first T# in s16:s23
        0xf408_0600, (125 << 25) | 64, // output V# in s24:s27
        0xf408_0300, (125 << 25) | 80, // sampler s12:s15
        0xbea0_047e, // save initial EXEC in s32:s33
        vop1(1, 1, 240), vop1(1, 2, 240), // normalized coordinates
    });
    for (0..8) |i| try code.append(allocator, vop1(1, @intCast(8 + i), @intCast(16 + i)));
    try code.appendSlice(allocator, &.{
        (0x3e << 25) | (0xd4 << 17) | 130, // v_cmpx_gt_u32 2, v0: first two lanes
        0xf40c_0400, (125 << 25) | 32, // second T# replaces s16:s23
    });
    for (0..8) |i| try code.append(allocator, vop1(1, @intCast(8 + i), @intCast(16 + i)));
    try code.appendSlice(allocator, &.{0xbefe_0420}); // restore EXEC
    const waterfall = code.items.len;
    for (0..8) |i| try code.append(allocator, vop1(2, @intCast(4 + i), @intCast(256 + 8 + i)));
    try code.append(allocator, 0xbeea_047e); // preserve remaining lanes in VCC
    for (0..8) |i| try code.append(allocator, (0x3e << 25) | (0xd2 << 17) | (@as(u32, @intCast(8 + i)) << 9) | @as(u32, @intCast(4 + i)));
    try code.appendSlice(allocator, &.{
        0xf09c_0108, 0x0061_1001, // sample red at LOD zero into v16, using T#s4/S#s12
        0x8afe_7e6a, // s_andn2_b64 exec, vcc, exec
    });
    const displacement: i16 = @intCast(@as(isize, @intCast(waterfall)) - @as(isize, @intCast(code.items.len + 1)));
    try code.append(allocator, 0xbf89_0000 | @as(u32, @as(u16, @bitCast(displacement))));
    try code.appendSlice(allocator, &.{
        0xbefe_0420, // restore EXEC for output
        0xe070_2000, 0x8006_1000, // indexed store v16, v0, V#s24
        0xbf81_0000,
    });
    for (code.items, 0..) |word, i| guest.word(0x100 + i * 4, word);
    for ([_]u32{ 0x8000, 0x9000 }, 0..) |address, i| {
        const image = sampledImageDescriptorWords(address, 1, 1);
        for (image, 0..) |word, j| guest.word(0x1000 + i * 32 + j * 4, word);
        guest.word(address, if (i == 0) 0xff00_00ff else 0xff00_0040);
    }
    for ([_]u32{ 0x3000, 4 << 16, 4, 0 }, 0..) |word, i| guest.word(0x1040 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 2 << 1);
    try state.writeRegister(.shader, compute.userDataBase(), 0x1000);
    try state.writeRegister(.shader, compute.userDataBase() + 1, 0);
    const result = try renderer.dispatchRdna2State(&state, .{ 4, 1, 1 }, .{ 1, 1, 1 });
    try std.testing.expect(result.spirv_words != 0);
    var pixels: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x3000, &pixels);
    for (0..4) |i| {
        const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[i * 4 ..][0..4], .little));
        const expected: f32 = if (i < 2) 64.0 / 255.0 else 1;
        std.debug.print("vector resource lane {d}: {d}\n", .{ i, actual });
        try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
    }
    try std.testing.expectEqual(@as(u64, 2), renderer.sampled_image_uploads);
    const saved_descriptors: [64]u8 = guest.bytes[0x1000..0x1040].*;
    @memset(guest.bytes[0x1000..0x1040], 0);
    _ = try renderer.dispatchRdna2State(&state, .{ 4, 1, 1 }, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(0x3000, &pixels);
    try std.testing.expect(std.mem.allEqual(u8, &pixels, 0));
    @memcpy(guest.bytes[0x1000..0x1040], &saved_descriptors);
    _ = try renderer.dispatchRdna2State(&state, .{ 4, 1, 1 }, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(0x3000, &pixels);
    for (0..4) |i| {
        const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[i * 4 ..][0..4], .little));
        try std.testing.expectApproxEqAbs(@as(f32, if (i < 2) 64.0 / 255.0 else 1), actual, 0.00001);
    }
    try std.testing.expectEqual(@as(u64, 2), renderer.sampled_image_uploads);
    // Replacing the first resident view shifts the second view's cache index.
    // Both changed texels must be uploaded, then found without another upload.
    try std.testing.expect(backend.vtable.write(backend.context, 0x8000, &.{ 128, 0, 0, 255 }));
    try std.testing.expect(backend.vtable.write(backend.context, 0x9000, &.{ 192, 0, 0, 255 }));
    for (0..2) |_| {
        _ = try renderer.dispatchRdna2State(&state, .{ 4, 1, 1 }, .{ 1, 1, 1 });
        try renderer.readbackGuestStorageBuffer(0x3000, &pixels);
        for (0..4) |i| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[i * 4 ..][0..4], .little));
            const expected: f32 = if (i < 2) 192.0 / 255.0 else 128.0 / 255.0;
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
        try std.testing.expectEqual(@as(u64, 4), renderer.sampled_image_uploads);
    }
    std.debug.print("vector image resources passed: masked descriptor tuples and readfirstlane waterfall\n", .{});
}

/// Use only immediately after renderer creation, before any GPU command can
/// reference the ring. Native scalar probes must not depend on zeroed tails.
fn poisonFreshScalarRing(renderer: *vulkan.Renderer) void {
    const buffer = renderer.dynamic_scalar_buffer.?;
    const words = renderer.dynamic_scalar_mapping_base.?[0 .. buffer.size / @sizeOf(u32)];
    @memset(words, 0x7fcb_aadd);
}

fn runScalarLoopProbe(allocator: std.mem.Allocator) !void {
    for (0..2) |case_index| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        poisonFreshScalarRing(&renderer);
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const code = [_]u32{
            if (case_index == 0) 0xbe8c_047e else 0xbeff_0380, // save EXEC, or clear EXEC_HI only
            vop1(1, 1, 128),
            0xbe88_0380, // counter = 0
            0xbe89_0384, // limit = 4
            0xd746_0001, 129 | (128 << 9) | (257 << 18), // v1 += 1
            0x8108_8108, // counter += 1
            0xbf0a_0908, // counter < limit
            0xbf85_fffb, // loop to the vector increment
            0xe070_2000,
            0x8000_0100,
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        for (0..64) |index| guest.word(0x10000 + index * 4, 0x1234_5678);
        var state = gpu.State{};
        const stage = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, stage.programRegisterBase(), 1);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 4 << 1);
        for ([_]u32{ 0x10000, 4 << 16, 64, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for (0..64) |lane| {
            const expected: u32 = if (case_index == 0 or lane < 32) 4 else 0x1234_5678;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 4 ..][0..4], .little));
        }
    }
    try runRepeatedScalarLoadProbe(allocator);
    std.debug.print("scalar loops passed: EXEC masks, inactive lanes and post-loop loads after repeated SMEM reads\n", .{});
}

fn runRepeatedScalarLoadProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    poisonFreshScalarRing(&renderer);
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xb008_0000,
        0xf400_0300,
        125 << 25,
        0xf400_0340,
        (125 << 25) | 4,
        0xf400_0380,
        (125 << 25) | 8,
        0xf400_03c0,
        (125 << 25) | 12,
        0x8008_8108, 0xbf0a_b208, 0xbf85_fff5, // 50 iterations, 200 SMEM observations
        0xf400_0300,    (125 << 25) | 16, // late value must replace the loop's s12
        vop1(1, 1, 12), vop1(1, 2, 8),
        0xe074_2000, 0x8001_0100, // store value and completed iteration count
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x9000, 0, 0, 0, 0x10000, 8 << 16, 64, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    for (0..4) |i| guest.word(0x9000 + i * 4, @intCast(11 + i));
    for ([_]u32{ 0x12345678, 0x87654321 }) |expected| {
        guest.word(0x9010, expected);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [512]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for (0..64) |lane| {
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 8 ..][0..4], .little));
            try std.testing.expectEqual(@as(u32, 50), std.mem.readInt(u32, output[lane * 8 + 4 ..][0..4], .little));
        }
    }
}

fn runDistinctScalarLoadProbe(allocator: std.mem.Allocator) !void {
    const count = 320;
    const lanes = 64;
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    poisonFreshScalarRing(&renderer);
    const guest = try allocator.create(SizedGuestMemory(262144));
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    for (0..count) |index| {
        try code.appendSlice(allocator, &.{
            0xf400_0300,             (125 << 25) | @as(u32, @intCast(index * 4)), // distinct load into s12
            vop1(1, 1, 12),          vop1(1, 2, 255),
            @intCast(index * lanes),
            vop2(0x25, 2, 0, 2), // v2 = lane + index * 64
        });
        try code.appendSlice(allocator, &mubuf(0x1c, 0, 1, 2, 4));
    }
    try code.append(allocator, 0xbf81_0000);
    for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x9000, 0, 0, 0, 0x10000, 4 << 16, count * lanes, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    const output = try allocator.alloc(u8, count * lanes * 4);
    defer allocator.free(output);
    for ([_]u32{ 0x12340000, 0x89ab0000 }, 0..) |seed, pass| {
        for (0..count) |index| guest.word(0x9000 + index * 4, seed + @as(u32, @intCast(index * 257 + 1)));
        const report = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        if (pass != 0) try std.testing.expect(report.pipeline_cache_hit);
        try renderer.readbackGuestStorageBuffer(0x10000, output);
        for (0..count) |index| {
            const expected = seed + @as(u32, @intCast(index * 257 + 1));
            for (0..lanes) |lane| {
                const actual = std.mem.readInt(u32, output[(index * lanes + lane) * 4 ..][0..4], .little);
                if (actual != expected) std.debug.print("distinct scalar load {d} lane {d}: expected={x} actual={x}\n", .{ index, lane, expected, actual });
                try std.testing.expectEqual(expected, actual);
            }
        }
    }
    std.debug.print("distinct scalar loads passed: 320 reused-SGPR loads, 64 lanes and changed input through one pipeline\n", .{});
}

fn runWholeQuadModeProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        sop1(3, 106, 255), 0x1234_5678, // preserve VCC low
        0xf400_0282, 125 << 25, // load s10 from input pointer s4:s5
        0xbeeb_090a, // captured s_wqm_b32 vcc_hi, s10
        (0x8000_0000 | (0x0a << 23) | (11 << 16) | (128 << 8) | 129), // s_cselect_b32 s11, 1, 0
        vop1(1, 1, 107),
        vop1(1, 2, 106),
        vop1(1, 3, 11),
        0xe07c_0000, 0x8000_0100, // buffer_store_dwordx3 v1:v3, V#s0
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase(), 1);
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 6 << 1);
    for ([_]u32{ 0x10000, 0, 12, 0, 0x9000, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
    for ([_][2]u32{ .{ 0x1020_4800, 0xf0f0_ff00 }, .{ 0, 0 }, .{ 0x8000_0001, 0xf000_000f } }) |test_case| {
        guest.word(0x9000, test_case[0]);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [12]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        try std.testing.expectEqual(test_case[1], std.mem.readInt(u32, output[0..4], .little));
        try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, output[4..8], .little));
        try std.testing.expectEqual(@as(u32, @intFromBool(test_case[0] != 0)), std.mem.readInt(u32, output[8..12], .little));
    }
    std.debug.print("whole quad mode passed: captured VCC high destination, preserved low word, SCC and changing input\n", .{});
}

fn runPackHalfRtzProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    const guest = try allocator.create(SizedGuestMemory(2 * 1024 * 1024));
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    // Three samples in every finite positive half interval, with the negative
    // counterpart in the other packed component. Values above each midpoint
    // distinguish RTZ from the driver's usual nearest-even packing.
    const count = 0x7bff * 3 + 64;
    const expected = try allocator.alloc(u32, count);
    defer allocator.free(expected);
    var index: usize = 0;
    for (0..0x7bff) |half| {
        const lo: f32 = @floatCast(@as(f16, @bitCast(@as(u16, @intCast(half)))));
        const hi: f32 = @floatCast(@as(f16, @bitCast(@as(u16, @intCast(half + 1)))));
        for ([_]f32{ 0, 0.5, 0.75 }) |fraction| {
            const bits: u32 = @bitCast(lo + (hi - lo) * fraction);
            guest.word(0x10000 + index * 8, bits);
            guest.word(0x10004 + index * 8, bits | 0x80000000);
            expected[index] = @as(u32, @intCast(half)) | ((@as(u32, @intCast(half)) | 0x8000) << 16);
            index += 1;
        }
    }
    const edges = [_][2]u32{
        .{ 0x477fe000, 0x7bff }, .{ 0x477ff000, 0x7bff }, .{ 0x47800000, 0x7bff },
        .{ 0x7f7fffff, 0x7bff }, .{ 0x7f800000, 0x7c00 }, .{ 0x00000001, 0 },
        .{ 0x007fffff, 0 },      .{ 0x337fffff, 0 },      .{ 0x33800000, 1 },
        .{ 0x387fffff, 0x3ff },
    };
    while (index < count) : (index += 1) {
        const edge = edges[(index - 0x7bff * 3) % edges.len];
        guest.word(0x10000 + index * 8, edge[0]);
        guest.word(0x10004 + index * 8, edge[0] | 0x80000000);
        expected[index] = edge[1] | ((edge[1] | 0x8000) << 16);
    }
    const code = [_]u32{
        vop1(1, 3, 8), vop2Source(0x1a, 3, 134, 3), vop2(0x25, 0, 3, 0), // workgroup.x * 64 + local.x
        0xe034_2000, 0x8000_0100, // indexed pair from V#s0
        vop2(0x2f, 1, 1, 2), // aliased destination: both inputs must be read before packing
        0xe070_2000, 0x8001_0100, // packed result to V#s4
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase(), 1);
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x10000, 8 << 16, count, 0, 0x100000, 4 << 16, count, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ (count + 63) / 64, 1, 1 });
    const output = try allocator.alloc(u8, count * 4);
    defer allocator.free(output);
    try renderer.readbackGuestStorageBuffer(0x100000, output);
    for (expected, 0..) |value, i| {
        const actual = std.mem.readInt(u32, output[i * 4 ..][0..4], .little);
        if (value != actual) std.debug.print("half RTZ case={d}: expected={x} actual={x}\n", .{ i, value, actual });
        try std.testing.expectEqual(value, actual);
    }
    std.debug.print("half RTZ passed: {d} pairs, every finite interval, both signs, signed zero, subnormals, overflow, infinities and destination aliasing\n", .{count});
}

fn runScalarLogicalSccProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const operations = [_]u7{ 14, 16, 18, 20, 22, 24, 26, 28, 127 };
    const inputs = [_][2]u32{ .{ 0, 0 }, .{ 0xffffffff, 0xffffffff }, .{ 0x80000000, 1 }, .{ 0x12345678, 0x87654321 } };
    for (operations) |op| for ([_]u7{ 20, 106, 107, 126, 127, 125 }) |destination| {
        const paired: u8 = if (destination == 106 or destination == 107) destination ^ 1 else if (destination == 126 or destination == 127) destination ^ 1 else 128;
        const code = [_]u32{
            sop1(3, 106, 255), 0x13572468,
            sop1(3, 107, 255), 0x24681357,
            0xf408_0202, 125 << 25, // load a, b and the previous SCC seed through s4:s5
            0xbf06_810a, // s_cmp_eq_u32 s10, 1
            if (op == 127) sop1(7, destination, 8) else sop2(op, destination, 8, 9),
            sop2(10, 12, 129, 128), // capture SCC before restoring EXEC
            sop1(3, 13, if (destination == 125) 128 else destination),
            sop1(3, 14, paired), // preserve the other half of VCC/EXEC
            sop1(4, 126, 193), // restore all EXEC lanes; MOV must preserve SCC
            vop1(1, 1, 13),
            vop1(1, 2, 12),
            vop1(1, 4, 14),
            0xbf84_0002, // SCC0 selects the second marker
            vop1(1, 3, 129),
            0xbf82_0001, // s_branch over the SCC0 marker
            vop1(1, 3, 130),
            0xe078_0000, 0x8000_0100, // store result, SCC, branch marker and preserved half
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var state = gpu.State{};
        const stage = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, stage.programRegisterBase(), 1);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 6 << 1);
        for ([_]u32{ 0x10000, 0, 16, 0, 0x9000, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
        for (inputs) |input| for (0..2) |seed| {
            guest.word(0x9000, input[0]);
            guest.word(0x9004, input[1]);
            guest.word(0x9008, @intCast(seed));
            const a = input[0];
            const b = input[1];
            const result = switch (op) {
                14 => a & b,
                16 => a | b,
                18 => a ^ b,
                20 => a & ~b,
                22 => a | ~b,
                24 => ~(a & b),
                26 => ~(a | b),
                28 => ~(a ^ b),
                127 => ~a,
                else => unreachable,
            };
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &output);
            const expected = [_]u32{
                if (destination == 125) 0 else result,
                @intFromBool(result != 0),
                if (result != 0) 1 else 2,
                if (destination == 106) 0x24681357 else if (destination == 107) 0x13572468 else if (destination == 126 or destination == 127) 0xffffffff else 0,
            };
            for (expected, 0..) |value, component| {
                const actual = std.mem.readInt(u32, output[component * 4 ..][0..4], .little);
                if (actual != value) std.debug.print("logical SCC op={d} destination={d} input={x}/{x} seed={d} component={d}: expected={x} actual={x}\n", .{ op, destination, a, b, seed, component, value, actual });
                try std.testing.expectEqual(value, actual);
            }
        };
    };
    std.debug.print("scalar logical SCC passed: all 32-bit Boolean operations, zero/nonzero results, both old flags, SGPR/VCC/EXEC/NULL destinations and branch/select consumers\n", .{});
}

fn runGatherLodProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 6, 18), vop1(1, 7, 16), vop1(1, 8, 17), vop1(1, 9, 19),
        0xf130_0108, 0x0040_0006, // gather_c_l: reference, x, y, lod
        0xe078_0000, 0x8003_0000, // output four floats through V#s12
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var image = sampledImageDescriptorWords(0x8000, 4, 4);
    image[3] |= (1 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
    image[5] = 1 << 4;
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    const red = [2][4]u8{ .{ 32, 224, 96, 192 }, .{ 224, 32, 192, 96 } };
    for (0..2) |level| {
        const view = try texture.subresource(@intCast(level), 0, 1);
        for (0..view.height) |y| for (0..view.width) |x| {
            const selected = if (level == 0 and x >= 1 and x <= 2 and y >= 1 and y <= 2)
                red[0][(y - 1) * 2 + x - 1]
            else if (level == 1) red[1][y * 2 + x] else 0;
            const offset: usize = @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0));
            guest.word(0x8000 + offset, 0xff00_0000 | @as(u32, selected));
        };
    }
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase(), 1);
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 20 << 1);
    var userdata: [20]u32 = @splat(0);
    @memcpy(userdata[0..8], &image);
    userdata[9] = 0xfff << 12;
    userdata[10] = (1 << 20) | (1 << 22) | (2 << 26); // linear sampler must still gather individual texels
    @memcpy(userdata[12..16], &[_]u32{ 0x6000, 0, 16, 0 });
    userdata[16] = @bitCast(@as(f32, 0.5));
    userdata[17] = @bitCast(@as(f32, 0.5));
    for (0..8) |comparison| {
        userdata[8] = @as(u32, @intCast(comparison)) << 12;
        for ([_]f32{ -1, 0, 0.6, 1, 9 }) |lod| {
            userdata[18] = @bitCast(@as(f32, 96.0 / 255.0));
            userdata[19] = @bitCast(lod);
            for (userdata, 0..) |word, index| try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x6000, &output);
            const mip: usize = if (lod < 0.5) 0 else 1;
            for ([_]usize{ 2, 3, 1, 0 }, 0..) |texel, index| {
                const reference: f32 = 96.0 / 255.0;
                const depth = @as(f32, @floatFromInt(red[mip][texel])) / 255.0;
                const passes = switch (comparison) {
                    0 => false,
                    1 => reference < depth,
                    2 => reference == depth,
                    3 => reference <= depth,
                    4 => reference > depth,
                    5 => reference != depth,
                    6 => reference >= depth,
                    7 => true,
                    else => unreachable,
                };
                const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
                try std.testing.expectEqual(@as(f32, if (passes) 1 else 0), actual);
            }
        }
    }
    var plain_code = code;
    plain_code[4] = 0xf110_0108; // gather_l: x, y, lod
    plain_code[5] = 0x0040_0007;
    for (plain_code, 0..) |word, index| guest.word(0x200 + index * 4, word);
    try state.writeRegister(.shader, stage.programRegisterBase(), 2);
    for ([_][3]f32{ .{ 0, 0, 16 }, .{ 1, 0, 16 }, .{ 0, 1, 16 }, .{ 1, 0, 0 }, .{ 0, 0.25, 16 }, .{ 1, 0, 0.75 } }) |test_case| {
        userdata[9] = @as(u32, @intFromFloat(test_case[1] * 256)) | (@as(u32, @min(4095, @as(u32, @intFromFloat(test_case[2] * 256)))) << 12);
        userdata[19] = @bitCast(test_case[0]);
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x6000, &output);
        const mip: usize = if (std.math.clamp(test_case[0], test_case[1], test_case[2]) < 0.5) 0 else 1;
        for ([_]usize{ 2, 3, 1, 0 }, 0..) |texel, index| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(red[mip][texel])) / 255.0, actual, 0.00001);
        }
    }
    std.debug.print("gather LOD passed: four texel order, two mips, sampler/view LOD bounds, linear filtering and all eight comparisons\n", .{});
}

fn runVectorCarryProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const inputs = [_][2]u32{
        .{ 0x0307_7900, 0xa8 },        .{ 0xffff_ffff, 1 }, .{ 0x8000_0000, 0x8000_0000 },
        .{ 0, 1 },                     .{ 1, 0 },           .{ 0x8000_0000, 0 },
        .{ 0xffff_ffff, 0xffff_ffff }, .{ 0, 0 },
    };
    var case: u32 = 0;
    for ([_]u32{ 64, 512 }) |lanes| for ([_]u32{ 0x30f, 0x310, 0x319 }) |opcode| for ([_]u32{ 106, 12 }) |sdst| for ([_]u64{ 0xffff_ffff_ffff_ffff, 0xaaaa_aaaa_5555_5555 }) |exec| {
        const program = 0x100 + case * 0x100;
        case += 1;
        const code = [_]u32{
            mubuf(0x0d, 0, 2, 0, 0)[0],                    mubuf(0x0d, 0, 2, 0, 0)[1],
            if (lanes == 64) 0xd760_000a else 0xbf80_0000,
            if (lanes == 64) 258 | (191 << 9) else 0xbf80_0000, // require a complete cross-half wave mask
            vop1(1, 7, 256), // preserve local index while destinations overlap v2:v3
            sop1(4, 106, 193), // stale all-one VCC must not survive a carry-out instruction
            sop1(4, 126, 20),
            0xd400_0002 | (opcode << 16) | (sdst << 8),
            258 | (259 << 9),
            0xd528_1003,                    128 | (8 << 9) | (sdst << 18), // high = 0x20 + carry/borrow
            sop1(4, 126, 193),              vop1(1, 4, @intCast(sdst)),
            vop1(1, 5, @intCast(sdst + 1)), mubuf(0x1e, 0, 2, 7, 4)[0],
            mubuf(0x1e, 0, 2, 7, 4)[1],     0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(program + index * 4, word);
        for (0..lanes) |lane| for (inputs[lane % inputs.len], 0..) |word, component|
            guest.word(0x10000 + lane * 8 + component * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, program >> 8);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 24 << 1);
        var ud: [24]u32 = @splat(0);
        @memcpy(ud[0..9], &[_]u32{ 0x10000, 8 << 16, lanes, 0, 0x12000, 16 << 16, lanes, 0, 0x20 });
        ud[20] = @truncate(exec);
        ud[21] = @truncate(exec >> 32);
        for (ud, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        var output: [512 * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x12000, output[0 .. lanes * 16]);
        var mask: u64 = 0;
        for (0..64) |lane| {
            const a, const b = inputs[lane % inputs.len];
            const carry = if (opcode == 0x30f) @as(u64, a) + b > 0xffff_ffff else if (opcode == 0x310) a < b else b < a;
            if (carry and exec & (@as(u64, 1) << @intCast(lane)) != 0) mask |= @as(u64, 1) << @intCast(lane);
        }
        for (0..lanes) |lane| {
            const a, const b = inputs[lane % inputs.len];
            const active = exec & (@as(u64, 1) << @intCast(lane % 64)) != 0;
            const low = if (!active) a else if (opcode == 0x30f) a +% b else if (opcode == 0x310) a -% b else b -% a;
            const high = if (!active) b else 0x20 + @as(u32, @intCast((mask >> @intCast(lane % 64)) & 1));
            const lane_mask: u32 = if (mask & (@as(u64, 1) << @intCast(lane % 64)) != 0) 0xffff_ffff else 0;
            const expected = [_]u32{ low, high, if (lanes == 64) @truncate(mask) else lane_mask, if (lanes == 64) @truncate(mask >> 32) else lane_mask };
            for (expected, 0..) |word, component| {
                const actual = std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little);
                if (word != actual) std.debug.print("carry case={d} lanes={d} opcode={x} SDST={d} lane={d} component={d}\n", .{ case, lanes, opcode, sdst, lane, component });
                try std.testing.expectEqual(word, actual);
            }
        }
    };
    std.debug.print("vector carry-out passed: add/sub/subrev, VCC/SGPR masks, stale carry, unsigned overflow/borrow, overlapping operands and 64/512 lanes\n", .{});
}

fn runWave32MaskProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    var case: u32 = 0;
    for ([_]u32{ 32, 64, 512 }) |lanes| for ([_]u8{ 107, 12, 13 }) |sdst| {
        case += 1;
        const neighbor: u8 = if (sdst == 107) 106 else sdst + 1;
        const code = [_]u32{
            0x3602_009f, // v1 = v0 & 31
            vop1(1, 2, 144),
            vop1(1, 3, 170),
            sop1(3, neighbor, 255),
            777,
            sop1(3, 126, 255),
            0x5555_5555,
            sop1(3, 127, 255),          0xaaaa_aaaa, // ignored by wave32 lane selection
            0x7d82_04f9,                0x0606_8001 | (@as(u32, sdst) << 8),
            sop1(0x3c, 20, sdst),       vop1(1, 3, 129),
            sop1(3, 126, 193),          vop1(1, 4, sdst),
            vop1(1, 5, neighbor),       mubuf(0x1f, 0, 3, 0, 0)[0],
            mubuf(0x1f, 0, 3, 0, 0)[1], 0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(case * 256 + index * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, case);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x207, lanes);
        try state.writeRegister(.shader, 0x208, 1);
        try state.writeRegister(.shader, 0x209, 1);
        try state.writeRegister(.shader, 0x213, 4 << 1);
        for ([_]u32{ 0x10000, 12 << 16, lanes, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        const packet_words = [_]u32{ 0xc003_1502, 1, 1, 1, 0x8041 };
        var walker = gpu.pm4.Walker.init(&packet_words);
        try std.testing.expect(backend.vtable.dispatch.?(backend.context, &state, (try walker.next()).?));
        if (renderer.last_dispatch_error) |err| return err;
        var output: [512 * 12]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, output[0 .. lanes * 12]);
        for (0..lanes) |lane| {
            const active = lane % 32 < 16 and lane % 2 == 0;
            const expected = [_]u32{ if (active) 1 else 42, if (active) 0xffff_ffff else 0, 777 };
            for (expected, 0..) |word, component| {
                const actual = std.mem.readInt(u32, output[lane * 12 + component * 4 ..][0..4], .little);
                if (actual != word) std.debug.print("wave32 case={d} SDST={d} lane={d} component={d}\n", .{ case, sdst, lane, component });
                try std.testing.expectEqual(word, actual);
            }
        }
    };
    std.debug.print("wave32 masks passed: dispatch initiator, VCC_HI, odd SGPRs, neighboring words and repeated low EXEC across 32/64/512 invocations\n", .{});
}

fn runPartialRegisterMergeProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const load = mubuf(0x0c, 0, 1, 0, 8);
    const store = mubuf(0x1c, 0, 1, 0, 0);
    const code = [_]u32{
        load[0] & ~@as(u32, 1 << 13), load[1],
        vop1(2, 4, 257), // s4 = readfirstlane(v1), only known on the GPU
        0xbf06_8004, // s_cmp_eq_u32 s4, 0
        0xbf85_0001,
        vop1(1, 70, 170), // v70 = 42 when s4 != 0
        0xbf06_8004,
        0xbf84_0001,
        vop1(1, 70, 145), // v70 = 17 when s4 == 0
        vop1(1, 1, 326), // use v70 after both merges
        store[0],
        store[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decodeWithOptions(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 64, .{ .enable_typed_ir = false });
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
        .compute_inputs = .{ .local_invocation_id_components = 1 },
        .allow_control_flow_fallback = false,
        .storage_buffers = &.{
            .{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 256, .stride = 4 },
            .{ .resource_sgpr = 8, .descriptor_index = 1, .extent_bytes = 4 },
        },
    });
    defer module.deinit(allocator);
    try std.testing.expect(!module.used_control_flow_fallback);
    try std.testing.expect(!module.used_dispatcher);
    for ([_]u32{ 1, 0, 7, 0 }) |predicate| {
        @memset(guest.bytes[0x10000..0x10100], 0xaa);
        guest.word(0x11000, predicate);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 256);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 4);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for (0..64) |lane| try std.testing.expectEqual(@as(u32, if (predicate == 0) 17 else 42), std.mem.readInt(u32, output[lane * 4 ..][0..4], .little));
    }
    std.debug.print("partial register merges passed: correlated GPU predicates preserve both defined paths across uninitialized incoming arms\n", .{});
}

fn runUnobservedVectorProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var output_base: usize = 0x8000;
    for ([_]bool{ false, true }) |cross_lane| for ([_]u64{ 0, 0xffffffff, 0xaaaaaaaa55555555, 0xffffffffffffffff }) |mask| {
        var code: std.ArrayList(u32) = .empty;
        defer code.deinit(allocator);
        try code.appendSlice(allocator, &.{
            vop1(1, 1, 170), // v1=42, preserve inactive values after restoring EXEC.
            vop1(1, 32, 147), // v32=19 for the cross-lane observer.
            sop1(4, 126, 8),
            vop1(1, 1, 129),
            vop1(1, 32, 135), // v32=7, used by a masked store before restoration.
        });
        if (cross_lane) try code.appendSlice(allocator, &.{ 0xd7600010, (256 + 32) | (191 << 9) }); // s16=readlane(v32,63)
        try code.appendSlice(allocator, &mubuf(0x1c, 0, 32, 0, 0));
        try code.append(allocator, sop1(4, 126, 193));
        try code.appendSlice(allocator, &mubuf(0x1c, 0, 1, 0, 4));
        if (cross_lane) {
            try code.append(allocator, vop1(1, 33, 16));
            try code.appendSlice(allocator, &mubuf(0x1c, 0, 33, 0, 12));
        }
        try code.append(allocator, 0xbf810000);
        for (code.items, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var analysis = try gpu.shader_analysis.decodeWithOptions(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.items.len, .{ .enable_typed_ir = false });
        defer analysis.deinit(allocator);
        var baseline: [3][256]u8 = undefined;
        var baseline_words: usize = 0;
        for ([_]bool{ false, true }) |optimized| {
            defer output_base += 0xc00;
            var module = try analysis.translateSpirv(allocator, .{
                .stage = .compute,
                .local_size = .{ 64, 1, 1 },
                .compute_inputs = .{ .local_invocation_id_components = 1 },
                .uses_execution_mask = true,
                .uses_lane_identity = true,
                .omit_unobserved_exec_selects = optimized,
                .scalar_registers = &.{ .{ .register = 8, .value = @truncate(mask) }, .{ .register = 9, .value = @truncate(mask >> 32) } },
                .storage_buffers = &.{
                    .{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 256, .stride = 4 },
                    .{ .resource_sgpr = 4, .descriptor_index = 1, .extent_bytes = 256, .stride = 4 },
                    .{ .resource_sgpr = 12, .descriptor_index = 2, .extent_bytes = 256, .stride = 4 },
                },
            });
            defer module.deinit(allocator);
            if (!optimized) baseline_words = module.words.len else if (!cross_lane) try std.testing.expect(module.words.len < baseline_words);
            for (0..3) |slot| {
                @memset(guest.bytes[output_base + slot * 0x400 ..][0..256], 0xa5);
                _ = try renderer.stageGuestStorageBufferAt(@intCast(slot), output_base + slot * 0x400, 256);
            }
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            for (0..if (cross_lane) @as(usize, 3) else 2) |slot| {
                var output: [256]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(output_base + slot * 0x400, &output);
                if (optimized) try std.testing.expectEqualSlices(u8, &baseline[slot], &output) else baseline[slot] = output;
                for (0..64) |lane| {
                    const active = mask & (@as(u64, 1) << @intCast(lane)) != 0;
                    const expected: u32 = switch (slot) {
                        0 => if (active) 7 else 0xa5a5a5a5,
                        1 => if (active) 1 else 42,
                        else => if (mask >> 63 != 0) 7 else 19,
                    };
                    const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
                    if (expected != actual) std.debug.print("unobserved case optimized={} cross={} mask={x} slot={d} lane={d}\n", .{ optimized, cross_lane, mask, slot, lane });
                    try std.testing.expectEqual(expected, actual);
                }
            }
        }
    };
    std.debug.print("unobserved vector values passed: baseline/optimized outputs, empty/full/sparse masks, restored inactive lanes and lane-63 observers\n", .{});
}

fn runSaveExecProbe(allocator: std.mem.Allocator) !void {
    const pairs = [_][2]u64{
        .{ 0xaaaa_aaaa_5555_5555, 0xcccc_cccc_3333_3333 },
        .{ 0xffff_ffff_ffff_ffff, 0 },
        .{ 0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff },
        .{ 0, 0xffff_ffff_ffff_ffff },
        .{ 0xffff_ffff_0000_0000, 0 },
    };
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var case: u32 = 0;
    for ([_]u32{ 64, 512 }) |lanes| for ([_]u8{ 0x24, 0x28, 0x37, 0x3c, 0x40, 0x44 }) |opcode| for (pairs) |pair| {
        case += 1;
        const narrow = opcode == 0x3c or opcode == 0x40 or opcode == 0x44;
        const code = [_]u32{
            if (lanes == 64) 0xd760_0018 else 0xbf80_0000,
            if (lanes == 64) 256 | (191 << 9) else 0xbf80_0000,
            vop1(1, 2, 170),
            sop1(4, 126, 8),
            sop1(opcode, 10, 10), // destination overlaps the source pair
            0xbf8f0000 | (case % 4), // priority leaves EXEC, SCC and SGPRs intact
            0x8514_8081, // capture SCC before restoring EXEC
            vop1(1, 2, 129),
            sop1(4, 126, 193),
            vop1(1, 3, 10),
            vop1(1, 4, 11),
            vop1(1, 5, 20),
            mubuf(0x1e, 0, 2, 0, 0)[0],
            mubuf(0x1e, 0, 2, 0, 0)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(case * 256 + index * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, case);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 12 << 1);
        const userdata = [_]u32{ 0x10000, 16 << 16, lanes, 0, 0, 0, 0, 0, @truncate(pair[0]), @truncate(pair[0] >> 32), @truncate(pair[1]), @truncate(pair[1] >> 32) };
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        var output: [512 * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, output[0 .. lanes * 16]);
        const combined = if (opcode == 0x28 or opcode == 0x40) pair[1] | ~pair[0] else if (opcode == 0x37 or opcode == 0x44) ~pair[1] & pair[0] else pair[1] & pair[0];
        const active = if (narrow) (pair[0] & 0xffff_ffff_0000_0000) | (combined & 0xffff_ffff) else combined;
        const scc: u32 = @intFromBool(if (narrow) combined & 0xffff_ffff != 0 else combined != 0);
        for (0..lanes) |lane| {
            const expected = [_]u32{
                if (active & (@as(u64, 1) << @intCast(lane % 64)) != 0) 1 else 42,
                @truncate(pair[0]),
                @truncate((if (narrow) pair[1] else pair[0]) >> 32),
                scc,
            };
            for (expected, 0..) |word, component| {
                const actual = std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little);
                if (word != actual) std.debug.print("saveexec case={d} lanes={d} opcode={x} lane={d} component={d}\n", .{ case, lanes, opcode, lane, component });
                try std.testing.expectEqual(word, actual);
            }
        }
    };
    std.debug.print("SAVEEXEC passed: AND/ANDN1/ORN2 operand order, saved masks, overlapping destinations, SCC and preserved EXEC_HI for 32-bit operations\n", .{});
}

fn runImage1dStorageProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const image_address = 0x6000;
    const output_address = 0x7000;
    for (0..16) |i| guest.word(image_address + i * 4, 0xcccccccc);
    // Poison the VGPR following every X coordinate. A 1D operation must not
    // consume it as Y in the height-one Vulkan representation.
    const store_code = [_]u32{
        vop1(1, 1, 255), 0xdeadbeef,
        vop1(1, 2, 255), 1000,
        0xf0200100, 0x00000200, // image_store v2, v0, T#s0, DIM=1D
        0xbf810000,
    };
    const atomic_code = [_]u32{
        vop1(1, 4, 256), // preserve lane index
        vop2Source(0x1b, 5, 135, 0), // x = lane & 7
        vop1(1, 6, 255),
        0xdeadbeef,
        vop1(1, 2, 129),
        0xf0442100, 0x00000205, // returning atomic add, DIM=1D
        0xe0702000, 0x80020204, // store returned value by lane, V#s8
        0xbf810000,
    };
    const load_code = [_]u32{
        vop1(1, 1, 255), 0xdeadbeef,
        0xf0000100, 0x00000200, // image_load v2, v0, T#s0, DIM=1D
        0xe0702000, 0x80020200,
        0xbf810000,
    };
    const programs = [_][]const u32{ &store_code, &atomic_code, &load_code };
    var returned: [128 * 4]u8 = undefined;
    var loaded: [8 * 4]u8 = undefined;
    for (programs, 0..) |code, phase| {
        const address = 0x100 + @as(u32, @intCast(phase)) * 0x100;
        for (code, 0..) |word, i| guest.word(address + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, address >> 8);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 12 << 1);
        var descriptor = imageDescriptorWords(image_address, 16, 1);
        descriptor[1] = (descriptor[1] & ~(@as(u32, 0x1ff) << 20)) | (20 << 20); // R32_UINT
        descriptor[3] = 0x80000004; // 1D, linear, X destination select
        for (descriptor, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        const output: u32 = output_address + (if (phase == 2) @as(u32, 512) else 0);
        for ([_]u32{ output, 4 << 16, if (phase == 2) 8 else 128, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x248 + @as(u32, @intCast(i)), word);
        const report = try renderer.dispatchRdna2State(&state, .{ if (phase == 1) 128 else 8, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        if (phase == 1) try renderer.readbackGuestStorageBuffer(output, &returned);
        if (phase == 2) try renderer.readbackGuestStorageBuffer(output, &loaded);
    }
    var observed: [8]u16 = @splat(0);
    for (0..128) |lane| {
        const previous = std.mem.readInt(u32, returned[lane * 4 ..][0..4], .little);
        try std.testing.expect(previous >= 1000 and previous < 1016);
        const bit = @as(u16, 1) << @as(u4, @intCast(previous - 1000));
        try std.testing.expect(observed[lane % 8] & bit == 0);
        observed[lane % 8] |= bit;
    }
    for (observed) |mask| try std.testing.expectEqual(@as(u16, 0xffff), mask);
    for (0..8) |i| try std.testing.expectEqual(@as(u32, 1016), std.mem.readInt(u32, loaded[i * 4 ..][0..4], .little));
    try renderer.flushPendingGuestWrites();
    for (0..16) |i| try std.testing.expectEqual(@as(u32, if (i < 8) 1016 else 0xcccccccc), std.mem.readInt(u32, guest.bytes[image_address + i * 4 ..][0..4], .little));
    std.debug.print("1D storage passed: store/load, 128 contending atomic adds, unique returned values, poisoned adjacent coordinates and untouched trailing texels\n", .{});
}

fn runSetprioProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    // Captured clear kernel: one 8-byte record per lane, with a wave priority
    // hint before its writes. Previously the entire dispatch was discarded.
    for (0..4) |priority| {
        const code = [_]u32{
            0xbf8f0000 | @as(u32, @intCast(priority)),
            0xd7460002,
            0x04010a04,
            0x7e0002c1,
            0x7e0270c2,
            0xe0742000,
            0x80000002,
            0xbf810000,
        };
        const program: u32 = 0x100 + @as(u32, @intCast(priority)) * 0x100;
        const output_address: u32 = 0x10000 + @as(u32, @intCast(priority)) * 0x1000;
        for (code, 0..) |word, i| guest.word(program + i * 4, word);
        for (0..130 * 2) |i| guest.word(output_address + i * 4, 0xcccccccc);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, program >> 8);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (4 << 1) | (1 << 7));
        for ([_]u32{ output_address, 8 << 16, 130, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        const report = try renderer.dispatchRdna2State(&state, .{ 32, 1, 1 }, .{ 4, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        var output: [130 * 8]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(output_address, &output);
        for (0..130) |i| {
            try std.testing.expectEqual(@as(u32, if (i < 128) 0xffffffff else 0xcccccccc), std.mem.readInt(u32, output[i * 8 ..][0..4], .little));
            try std.testing.expectEqual(@as(u32, if (i < 128) 0x7fffffff else 0xcccccccc), std.mem.readInt(u32, output[i * 8 + 4 ..][0..4], .little));
        }
    }
    std.debug.print("SETPRIO passed: four priorities, captured buffer clear, four workgroups and untouched trailing records\n", .{});
}

fn runBufferCompactionProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const atomic = mubuf(0x32, 0, 2, 0, 4);
    const store = mubuf(0x1c, 0, 0, 3, 8);
    // Reserve one dense range per guest wave, then distribute it among its
    // active lanes. The cutoff and parity produce sparse and high-only masks.
    const code = [_]u32{
        vop2Source(0x1b, 1, 129, 0), // parity = lane & 1
        0x7da6_0000, // CMPX LE s0, v0
        0x7da4_0280, // CMPX EQ 0, v1
        sop1(4, 12, 126), // save EXEC
        sop1(0x10, 14, 126), // population of both EXEC halves
        0xd766_0003, 127 | (128 << 9), // rank high
        0xd765_0003,     126 | (259 << 9), // rank low
        vop1(1, 2, 128),
        0x7da4_0680, // only rank zero performs the atomic
        vop1(1, 2, 14),
        (atomic[0] & ~@as(u32, 1 << 13)) | (1 << 14),
        atomic[1],
        sop1(4, 126, 12), // restore participating lanes
        vop1(2, 15, 258), // broadcast the returned base
        vop2Source(0x25, 3, 15, 3), // output index = base + rank
        store[0],
        store[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 12 << 1);
    for ([_]u32{ 0, 1, 35, 62, 64 }) |cutoff| for ([_]u32{ 1, 3 }) |groups| {
        const counter_address = 0x10000;
        const output_address = 0x11000;
        guest.word(counter_address, 7);
        for (0..256) |word| guest.word(output_address + word * 4, 0xcccc_cccc);
        for ([_]u32{ cutoff, 0, 0, 0, counter_address, 4 << 16, 1, 0, output_address, 4 << 16, 256, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ groups, 1, 1 });
        var counter: [4]u8 = undefined;
        var output: [1024]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(counter_address, &counter);
        try renderer.readbackGuestStorageBuffer(output_address, &output);
        const first = (cutoff + 1) & ~@as(u32, 1);
        const count = (64 - first) / 2 * groups;
        const actual_count = std.mem.readInt(u32, &counter, .little);
        if (actual_count != 7 + count) std.debug.print("compaction cutoff={d} groups={d}: expected count={d}, actual={d}\n", .{ cutoff, groups, 7 + count, actual_count });
        try std.testing.expectEqual(7 + count, actual_count);
        var occurrences: [64]u32 = @splat(0);
        for (0..256) |index| {
            const value = std.mem.readInt(u32, output[index * 4 ..][0..4], .little);
            if (index < 7 or index >= 7 + count) {
                try std.testing.expectEqual(@as(u32, 0xcccc_cccc), value);
            } else {
                try std.testing.expect(value < 64 and value >= cutoff and value % 2 == 0);
                occurrences[value] += 1;
            }
        }
        for (occurrences, 0..) |actual, lane| {
            try std.testing.expectEqual(if (lane >= cutoff and lane % 2 == 0) groups else @as(u32, 0), actual);
        }
    };
    std.debug.print("buffer compaction passed: sparse/high-only/empty wave64 masks, exact counts, dense indices, concurrent waves and preserved padding\n", .{});
}

/// Exercise native resource discovery and effect classification too. The
/// instruction-only atomic probe below supplies its bindings explicitly.
fn runBufferAtomicResourcesProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |typed_ir| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_shader_ir = typed_ir });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        for ([_]u7{ 0x3f, 0x40 }, [_]f32{ -20, 20 }, 0..) |opcode, value, index| {
            const program: u32 = 0x100 + @as(u32, @intCast(index)) * 0x100;
            const destination: u32 = 0x10000 + @as(u32, @intCast(index)) * 0x100;
            const atomic = mubuf(opcode, 0, 1, 0, 4);
            const code = [_]u32{
                0xf408_0100,               0xfa00_0000, // s_load_dwordx4 s4, s[0:1]
                0xbf8c_007f,               vop1(1, 1, 255),
                @as(u32, @bitCast(value)), atomic[0] & ~@as(u32, 1 << 13),
                atomic[1],                 0xbf81_0000,
            };
            for (code, 0..) |word, i| guest.word(program + i * 4, word);
            guest.word(destination, @bitCast(@as(f32, 10)));
            guest.word(destination + 4, 0x1234_5678);
            var state = gpu.State{};
            try state.writeRegister(.shader, 0x20c, program >> 8);
            try state.writeRegister(.shader, 0x20d, 0);
            try state.writeRegister(.shader, 0x213, 2 << 1);
            try state.writeRegister(.shader, 0x240, 0x800);
            try state.writeRegister(.shader, 0x241, 0);
            const words = [_]u32{ destination, 0, 8, 0 };
            for (words, 0..) |word, i| guest.word(0x800 + i * 4, word);
            const report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try std.testing.expect(report.spirv_words != 0);
            try renderer.flushPendingGuestWrites();
            try std.testing.expectEqual(@as(u32, @bitCast(value)), std.mem.readInt(u32, guest.bytes[destination..][0..4], .little));
            try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, guest.bytes[destination + 4 ..][0..4], .little));
        }
    }
    std.debug.print("floating buffer atomic resources passed: min/max, decoded/typed IR, automatic staging and published writes\n", .{});
}

fn runBufferRangePublicationProbe(allocator: std.mem.Allocator, incoming_eviction: bool) !void {
    for (0..@as(usize, if (incoming_eviction) 4 else 20)) |scenario| {
        const read_order = if (incoming_eviction) 5 else scenario % 5;
        const device_backing = if (incoming_eviction) scenario % 2 != 0 else (scenario / 5) % 2 != 0;
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        renderer.device_storage_budget_bytes = if (device_backing) 1024 * 1024 else 0;
        renderer.device_storage_min_bytes = 4;
        var guest = GuestMemory{ .watch_generation = 1 };
        var memory = guest.interface();
        if (scenario >= @as(usize, if (incoming_eviction) 2 else 10)) {
            memory.track_gpu_read = GuestMemory.track;
            memory.gpu_generation = GuestMemory.generation;
        }
        const backend = renderer.dcbBackend(memory);
        for (0..32) |i| guest.word(0x1000 + i * 4, 0x3f72_603a);
        for ([_][2]u12{ .{ 0, 124 }, .{ 32, 60 } }, 0..) |offsets, index| {
            const first = mubuf(0x1c, offsets[0], 0, 0, 0);
            const last = mubuf(0x1c, offsets[1], 0, 0, 0);
            // Keep the earlier alias suite on whole-buffer publication. IDXEN
            // with zero descriptor stride addresses the same two words, but
            // deliberately takes the conservative footprint path. Otherwise
            // sparse writes would stop exercising newer-alias clipping here.
            const clear_index: u32 = if (incoming_eviction) 1 << 13 else 0;
            const code = [_]u32{ vop1(1, 0, 4), first[0] & ~clear_index, first[1], vop1(1, 0, 5), last[0] & ~clear_index, last[1], 0xbf81_0000 };
            const program: u32 = 0x100 + @as(u32, @intCast(index)) * 0x100;
            for (code, 0..) |word, i| guest.word(program + i * 4, word);
            if (index == 1) {
                @memset(guest.bytes[0x1020..0x1060], 0);
                guest.changed();
                // Allocating the incoming header must not let eviction of the
                // old wide backing replace its already initialized CPU bytes.
                if (incoming_eviction) renderer.storage_buffer_cache_budget_bytes = 0;
            }
            var state = gpu.State{};
            try state.writeRegister(.shader, 0x20c, program >> 8);
            try state.writeRegister(.shader, 0x20d, 0);
            try state.writeRegister(.shader, 0x213, 6 << 1);
            const descriptor = if (index == 0) [_]u32{ 0x1000, 0, 128, 0, 0x11223344, 0x55667788 } else [_]u32{ 0x1020, 0, 64, 0, 487, 0x12345678 };
            for (descriptor, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            for (renderer.guest_buffers.items) |entry|
                try std.testing.expectEqual(device_backing, entry.host_transfer != null);
        }
        var expected: [64]u8 = @splat(0);
        std.mem.writeInt(u32, expected[32..36], 487, .little);
        std.mem.writeInt(u32, expected[60..64], 0x12345678, .little);
        if (read_order == 3 or read_order == 4) {
            if (read_order == 4) {
                var header: [64]u8 = undefined;
                try std.testing.expect(backend.vtable.read(backend.context, 0x1020, &header));
                try std.testing.expectEqualSlices(u8, &expected, &header);
            }
            // Reusing the wide allocation for another partial write must first
            // incorporate the newer nested header, including a published one.
            var state = gpu.State{};
            try state.writeRegister(.shader, 0x20c, 1);
            try state.writeRegister(.shader, 0x20d, 0);
            try state.writeRegister(.shader, 0x213, 6 << 1);
            for ([_]u32{ 0x1000, 0, 128, 0, 0x11223344, 0x55667788 }, 0..) |word, i|
                try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        }
        if (read_order == 1) {
            // The wide view is observed while the newer header is still dirty.
            var wide: [128]u8 = undefined;
            try std.testing.expect(backend.vtable.read(backend.context, 0x1000, &wide));
            try std.testing.expectEqualSlices(u8, &expected, wide[32..96]);
        } else {
            var header: [64]u8 = undefined;
            try std.testing.expect(backend.vtable.read(backend.context, 0x1020, &header));
            try std.testing.expectEqualSlices(u8, &expected, &header);
            if (read_order == 2) {
                // Keep the old dirty range bound while forcing the clean newer
                // header out of the cache. Its publication authority must survive
                // long enough to prevent the old snapshot from replacing it.
                _ = try renderer.stageGuestStorageBufferAt(1, 0x1000, 128);
                renderer.storage_buffer_cache_budget_bytes = 0;
                _ = try renderer.stageGuestStorageBufferAt(0, 0x2000, 64);
                for (renderer.guest_buffers.items) |entry| try std.testing.expect(entry.guest_address != 0x1020);
            }
        }
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqualSlices(u8, &expected, guest.bytes[0x1020..0x1060]);
        try std.testing.expectEqual(@as(u32, 0x11223344), std.mem.readInt(u32, guest.bytes[0x1000..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0x55667788), std.mem.readInt(u32, guest.bytes[0x107c..][0..4], .little));
        // A clipped old backing is now clean but must re-upload the merged bytes.
        _ = try renderer.stageGuestStorageBufferAt(1, 0x1000, 128);
        var merged: [128]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x1000, &merged);
        try std.testing.expectEqualSlices(u8, guest.bytes[0x1000..0x1080], &merged);
    }
    if (incoming_eviction) {
        std.debug.print("incoming buffer initialization survives eviction: both backings and tracking modes\n", .{});
    } else {
        std.debug.print("buffer range publication passed: both backings, tracked/untracked pages, both read orders, clean newer eviction, dirty/clean nested writer rebinds and disjoint writes\n", .{});
    }
}

fn runBufferMappingLifetimeProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |local| for (0..3) |scenario| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        renderer.device_storage_budget_bytes = if (local) 1024 * 1024 else 0;
        renderer.device_storage_min_bytes = 4;
        var guest = GuestMemory{};
        var memory = guest.interface();
        memory.mapping_identity = GuestMemory.mappingIdentity;
        _ = renderer.dcbBackend(memory);
        @memset(guest.bytes[0x10000..0x10080], 0xa5);
        const store = mubuf(0x1c, 0, 0, 0, 0);
        const code = [_]u32{ vop1(1, 0, 4), store[0], store[1], 0xbf810000 };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 5 << 1);
        for ([_]u32{ 0x10000, 0, 128, 0, 0x11223344 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        if (scenario != 0) {
            guest.mapping_identity += 1;
            @memset(guest.bytes[0x10000..0x10080], 0x6d);
        }
        if (scenario == 2) _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 128);
        try renderer.flushPendingGuestWrites();
        if (scenario == 0) {
            try std.testing.expectEqual(@as(u32, 0x11223344), std.mem.readInt(u32, guest.bytes[0x10000..][0..4], .little));
            try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x10004..0x10080], 0xa5));
        } else {
            try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x10000..0x10080], 0x6d));
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 128);
            var observed: [128]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &observed);
            try std.testing.expect(std.mem.allEqual(u8, &observed, 0x6d));
        }
    };
    std.debug.print("buffer mapping lifetimes passed: original publication, remapped readback rejection and rebind across both backings\n", .{});
}

fn runBufferCommandWriteProbe(allocator: std.mem.Allocator) !void {
    for (0..40) |scenario| {
        const order = scenario / 8;
        const dma = scenario % 2 != 0;
        const local = (scenario / 2) % 2 != 0;
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        renderer.device_storage_budget_bytes = if (local) 1024 * 1024 else 0;
        renderer.device_storage_min_bytes = 4;
        var guest = SizedGuestMemory(0x20000){ .watch_generation = 1 };
        var memory = guest.interface();
        if (scenario % 8 >= 4) {
            memory.track_gpu_read = @TypeOf(guest).track;
            memory.gpu_generation = @TypeOf(guest).generation;
        }
        const backend = renderer.dcbBackend(memory);
        for (0..32) |i| guest.word(0x10000 + i * 4, 0xdeadbeef);
        // Unknown indexed footprint retains whole-buffer publication. A later
        // command-processor write still owns its exact overlapping bytes.
        const first = mubuf(0x1c, 0, 0, 0, 0);
        const last = mubuf(0x1c, 124, 0, 0, 0);
        const code = [_]u32{ vop1(1, 0, 4), first[0], first[1], vop1(1, 0, 5), last[0], last[1], 0xbf810000 };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 6 << 1);
        for ([_]u32{ 0x10000, 0, 128, 0, 0x11223344, 0x55667788 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        const before = renderer.frame_profile.storage_readback_bytes;
        const replacement = [_]u8{ 0x71, 0x92, 0x35, 0xab, 0x71, 0x92, 0x35 };
        if (dma) {
            var command_info = std.mem.zeroes(gpu.state.DmaData);
            command_info.source = 2;
            command_info.source_address = 0xab359271;
            command_info.destination = 0;
            command_info.destination_address = 0x10035;
            command_info.byte_count = replacement.len;
            try std.testing.expect(backend.vtable.dma_data.?(backend.context, command_info));
        } else try std.testing.expect(backend.vtable.write(backend.context, 0x10035, &replacement));
        try std.testing.expectEqual(before, renderer.frame_profile.storage_readback_bytes);
        var expected: [128]u8 = undefined;
        for (0..32) |i| std.mem.writeInt(u32, expected[i * 4 ..][0..4], 0xdeadbeef, .little);
        std.mem.writeInt(u32, expected[0..4], 0x11223344, .little);
        std.mem.writeInt(u32, expected[124..128], 0x55667788, .little);
        @memcpy(expected[0x35..][0..replacement.len], &replacement);
        if (order == 1) {
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 128);
        } else if (order == 2) {
            var prefix: [32]u8 = undefined;
            try std.testing.expect(backend.vtable.read(backend.context, 0x10000, &prefix));
            try std.testing.expectEqualSlices(u8, expected[0..32], &prefix);
        } else if (order == 3) {
            // Nine separate holes overflow the bounded exclusion list. Drain
            // the old result before losing any exclusions or GPU-written tail.
            for ([_]usize{ 4, 12, 20, 28, 36, 64, 72, 80, 88 }) |offset| {
                const value = [_]u8{0x6d};
                try std.testing.expect(backend.vtable.write(backend.context, 0x10000 + offset, &value));
                expected[offset] = value[0];
            }
        } else if (order == 4) {
            const overwrite = mubuf(0x1c, 56, 0, 0, 0);
            const later = [_]u32{ vop1(1, 0, 4), overwrite[0] & ~@as(u32, 1 << 13), overwrite[1], 0xbf810000 };
            for (later, 0..) |word, i| guest.word(0x200 + i * 4, word);
            try state.writeRegister(.shader, 0x20c, 2);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            std.mem.writeInt(u32, expected[56..60], 0x11223344, .little);
        }
        try renderer.flushPendingGuestWrites();
        std.debug.print("command buffer write scenario={d} dma={any} device_local={any} order={d}\n", .{ scenario, dma, local, order });
        try std.testing.expectEqualSlices(u8, &expected, guest.bytes[0x10000..0x10080]);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 128);
        var observed: [128]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &observed);
        try std.testing.expectEqualSlices(u8, &expected, &observed);
    }
    std.debug.print("command writes passed: exact bytes, both backings/tracking modes, rebind, partial readback, span overflow and subsequent GPU overwrite\n", .{});
}

fn runBufferWriteFootprintProbe(allocator: std.mem.Allocator) !void {
    for (0..20) |scenario| {
        const kind = scenario % 5;
        const conservative = kind == 1 or kind == 2 or kind == 4;
        const local = (scenario / 5) % 2 != 0;
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        renderer.device_storage_budget_bytes = if (local) 1024 * 1024 else 0;
        renderer.device_storage_min_bytes = 4;
        var guest = GuestMemory{ .watch_generation = 1 };
        var memory = guest.interface();
        if (scenario >= 10) {
            memory.track_gpu_read = GuestMemory.track;
            memory.gpu_generation = GuestMemory.generation;
        }
        _ = renderer.dcbBackend(memory);
        for (0..32) |i| guest.word(0x1000 + i * 4, 0xdeadbeef);
        const first = mubuf(0x1c, 64, 1, 0, 0);
        // A missing second V# invalidates the dispatch-wide write proof even
        // though its first store has a fully resolved literal address.
        var second = mubuf(0x1c, if (kind == 1 or kind == 2) 0 else 124, 1, 0, if (kind == 4) 8 else 0);
        if (kind != 1) second[0] &= ~@as(u32, 1 << 13);
        if (kind == 2) second[1] = (second[1] & 0x00ffffff) | (6 << 24); // SOFFSET=s6
        const code = [_]u32{
            vop1(1, 0, 136), // v0=8; indexed store addresses byte 32
            vop1(1, 1, 4),
            first[0] & ~@as(u32, 1 << 13),
            first[1],
            if (kind == 3) 0xbf81_0000 else 0xbf80_0000,
            vop1(1, 1, 5),
            second[0],
            second[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        const later = [_]u32{ vop1(1, 1, 5), second[0], second[1], 0xbf81_0000 };
        for (later, 0..) |word, i| guest.word(0x200 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 7 << 1);
        for ([_]u32{ 0x1000, 4 << 16, 32, 0, 487, 0x12345678, 32 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        if (kind == 3) {
            try state.writeRegister(.shader, 0x20c, 2);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        }
        try std.testing.expectEqual(conservative, renderer.guest_buffers.items[0].pending_writes.whole);
        const before = renderer.frame_profile.storage_readback_bytes;
        renderer.storage_buffer_cache_budget_bytes = 0;
        // The incoming narrow view must receive real GPU output from the
        // evicted wider producer, even though guest RAM still holds sentinels.
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1020, 64);
        const transferred = renderer.frame_profile.storage_readback_bytes - before;
        try std.testing.expectEqual(@as(u64, if (conservative) 128 else 8), transferred);
        var header: [64]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x1020, &header);
        for (0..16) |i| {
            const expected: u32 = if (i == 8) 487 else if (i == 0 and (kind == 1 or kind == 2)) 0x12345678 else 0xdeadbeef;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, header[i * 4 ..][0..4], .little));
        }
        if (kind == 0 or kind == 3) try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, guest.bytes[0x107c..][0..4], .little));
    }
    std.debug.print("buffer write footprints passed: literal and accumulated stores, indexed/SGPR/missing-resource fallbacks, incoming GPU results and exact readback sizes across both backings/tracking modes\n", .{});
}

/// The same SGPR quartet and allocation may describe different record layouts
/// at successive accesses. Reusing the first stride writes a different word.
fn runBufferLayoutRebindProbe(allocator: std.mem.Allocator) !void {
    for (0..8) |scenario| {
        const local = scenario & 1 != 0;
        var renderer = try vulkan.Renderer.init(allocator, .{
            .enable_timeline_scheduler = true,
            .defer_small_storage_writes = true,
            .retain_clean_storage_buffers = true,
            .enable_shader_ir = scenario & 2 != 0,
        });
        defer renderer.deinit();
        renderer.device_storage_budget_bytes = if (local) 1024 * 1024 else 0;
        renderer.device_storage_min_bytes = 4;
        var guest = GuestMemory{ .watch_generation = 1 };
        var memory = guest.interface();
        if (scenario & 4 != 0) {
            memory.track_gpu_read = GuestMemory.track;
            memory.gpu_generation = GuestMemory.generation;
        }
        _ = renderer.dcbBackend(memory);
        for (0..32) |i| guest.word(0x1000 + i * 4, 0xdeadbeef);
        const store = mubuf(0x1c, 0, 1, 0, 0);
        const code = [_]u32{
            vop1(1, 0, 129), vop1(1, 1, 4), // index 1, first value
            store[0], store[1], // byte 8 using stride 8
            sop1(3, 1, 255), 4 << 16, // stride 4
            sop1(3, 2, 160), // 32 records: still 128 bytes
            vop1(1, 1, 5), store[0], store[1], // byte 4
            sop1(3, 1, 255), 8 << 16, // restore stride 8
            sop1(3, 2, 144), // restore 16 records
            vop1(1, 1, 6), store[0], store[1], // byte 8 again
            0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 7 << 1);
        for ([_]u32{ 0x1000, 8 << 16, 16, 0, 0x11223344, 0x55667788, 0x12345678 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        const report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        try std.testing.expectEqual(@as(usize, 1), renderer.guest_buffers.items.len);
        try std.testing.expectEqual(local, renderer.guest_buffers.items[0].host_transfer != null);
        try renderer.flushPendingGuestWrites();
        for (0..32) |i| {
            const expected: u32 = switch (i) {
                1 => 0x55667788,
                2 => 0x12345678,
                else => 0xdeadbeef,
            };
            const actual = std.mem.readInt(u32, guest.bytes[0x1000 + i * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("buffer layout rebind scenario={d} word={d}: expected=0x{x} actual=0x{x}\n", .{ scenario, i, expected, actual });
            try std.testing.expectEqual(expected, actual);
        }
    }
    std.debug.print("buffer layout rebind passed: stride 8/4/8 on one allocation, both backings, decoded/typed IR and tracked/untracked pages\n", .{});
}

fn runBufferAtomicProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const types = [_]gpu.shader_analysis.Opcode{ .buffer_atomic_add, .buffer_atomic_fmin, .buffer_atomic_fmax };
    for ([_]bool{ false, true }) |typed_ir| for (types) |opcode| for ([_]bool{ false, true }) |wave32| for ([_]u32{ 0, 35, 128 }) |selected| for ([_]u16{ 32, 64 }) |offset| for ([_]bool{ false, true }) |returns| {
        const initial: u32 = if (opcode == .buffer_atomic_add) 10 else @bitCast(@as(f32, 10));
        const input: u32 = switch (opcode) {
            .buffer_atomic_add => 1,
            .buffer_atomic_fmin => @bitCast(@as(f32, -20)),
            .buffer_atomic_fmax => @bitCast(@as(f32, 20)),
            else => unreachable,
        };
        // Inactive invocations keep an unrelated value, as in Yotei's masked
        // counter update. Predicating the returned VGPR alone cannot protect
        // the shared counter from their side effects.
        const poison: u32 = 0xb7e9_3b83;
        const atomic = mubuf(switch (opcode) {
            .buffer_atomic_add => 0x32,
            .buffer_atomic_fmin => 0x3f,
            .buffer_atomic_fmax => 0x40,
            else => unreachable,
        }, @intCast(offset), 1, 0, 4);
        const output = mubuf(0x1c, 0, 1, 0, 8);
        const code = [_]u32{
            vop1(1, 1, 255), poison,
            0x7d84_00ff,       selected, // v_cmp_eq_u32 vcc, selected, v0
            sop1(4, 126, 106), vop1(1, 1, 255),
            input,             (atomic[0] & ~@as(u32, 1 << 13)) | (if (returns) @as(u32, 1 << 14) else 0),
            atomic[1],         sop1(4, 126, 193),
            output[0],         output[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decodeWithOptions(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 64, .{ .enable_typed_ir = typed_ir });
        defer analysis.deinit(allocator);
        try std.testing.expectEqual(opcode, analysis.program.instructions.items[4].opcode);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .wave32 = wave32,
            .local_size = .{ 128, 1, 1 },
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .storage_buffers = &.{
                .{ .resource_sgpr = 4, .descriptor_index = 0, .extent_bytes = 64 },
                .{ .resource_sgpr = 8, .descriptor_index = 1, .extent_bytes = 512, .stride = 4 },
            },
        });
        defer module.deinit(allocator);
        @memset(guest.bytes[0x10000..0x10040], 0);
        guest.word(0x10000, 0x1234_5678);
        guest.word(0x10020, initial);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 64);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 512);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var counter: [64]u8 = undefined;
        var values: [512]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &counter);
        try renderer.readbackGuestStorageBuffer(0x11000, &values);
        const expected = if (selected >= 128 or offset == 64) initial else if (opcode == .buffer_atomic_add) initial + 1 else input;
        if (std.mem.readInt(u32, counter[32..36], .little) != expected) std.debug.print("atomic counter: {s} wave32={any} lane={d} offset={d} return={any}\n", .{ @tagName(opcode), wave32, selected, offset, returns });
        try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, counter[0..4], .little));
        try std.testing.expectEqual(expected, std.mem.readInt(u32, counter[32..36], .little));
        for (0..128) |lane| {
            const expected_value = if (lane != selected) poison else if (!returns) input else if (offset == 64) 0 else initial;
            if (std.mem.readInt(u32, values[lane * 4 ..][0..4], .little) != expected_value) std.debug.print("atomic return: {s} wave32={any} selected={d} lane={d} offset={d} return={any}\n", .{ @tagName(opcode), wave32, selected, lane, offset, returns });
            try std.testing.expectEqual(expected_value, std.mem.readInt(u32, values[lane * 4 ..][0..4], .little));
        }
    };
    // All workgroups update the same word. Float min/max must be a single
    // atomic RMW; separate atomic loads and stores can lose another lane's
    // extremum even when every invocation has EXEC enabled.
    for (types) |opcode| {
        const initial: u32 = switch (opcode) {
            .buffer_atomic_add => 0,
            .buffer_atomic_fmin => @bitCast(@as(f32, 10000)),
            .buffer_atomic_fmax => @bitCast(@as(f32, -10000)),
            else => unreachable,
        };
        const atomic = mubuf(switch (opcode) {
            .buffer_atomic_add => 0x32,
            .buffer_atomic_fmin => 0x3f,
            .buffer_atomic_fmax => 0x40,
            else => unreachable,
        }, 0, 1, 0, 4);
        const code = [_]u32{
            if (opcode == .buffer_atomic_add) vop1(1, 1, 129) else vop1(6, 1, 256),
            atomic[0] & ~@as(u32, 1 << 13),
            atomic[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ 128, 1, 1 },
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .storage_buffers = &.{.{ .resource_sgpr = 4, .descriptor_index = 0, .extent_bytes = 4 }},
        });
        defer module.deinit(allocator);
        guest.word(0x10000, initial);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 4);
        _ = try renderer.dispatchSpirv(module.words, .{ 8, 1, 1 });
        var counter: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &counter);
        const expected: u32 = switch (opcode) {
            .buffer_atomic_add => 1024,
            .buffer_atomic_fmin => @bitCast(@as(f32, 0)),
            .buffer_atomic_fmax => @bitCast(@as(f32, 127)),
            else => unreachable,
        };
        try std.testing.expectEqual(expected, std.mem.readInt(u32, &counter, .little));
    }
    std.debug.print("buffer atomics passed: masked poison values, wave32/wave64, high lanes, empty EXEC, OOB, returned values and concurrent integer/float RMW\n", .{});
}

fn runWideMaskProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var case: u32 = 0;
    for ([_]u32{ 64, 512 }) |lanes| for ([_]u8{ 106, 12 }) |sdst| for ([_]u8{ 0, 16, 32, 48, 64 }) |threshold| for (0..3) |encoding| {
        case += 1;
        const code = [_]u32{
            0x3602_00bf, // v1 = v0 & 63
            vop1(1, 2, 128 + @as(u9, threshold)),
            vop1(1, 3, 170), // sentinel 42
            sop1(4, sdst, 193), // stale high mask must be replaced by the comparison
            if (encoding == 1) 0xd4c1_0000 | @as(u32, sdst) else 0x7d82_04f9,
            if (encoding == 1) 257 | (258 << 9) else 0x0606_8001 | (@as(u32, sdst) << 8),
            // The scene classifier compares a saved 64-bit mask into another
            // SGPR pair, then intersects that result with the current EXEC.
            if (encoding == 2) 0xd4e4_001c else 0xbf80_0000,
            if (encoding == 2) @as(u32, sdst) | (128 << 9) else 0xbf80_0000,
            sop1(0x24, 20, if (encoding == 2) 28 else sdst), // save EXEC, enter the true lanes
            vop1(1, 3, 129),
            0x8afe_7e14, // exec = saved & ~exec: the complementary lanes
            vop1(1, 3, 130),
            sop1(4, 126, 20),
            mubuf(0x1c, 0, 3, 0, 0)[0],
            mubuf(0x1c, 0, 3, 0, 0)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(case * 256 + index * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, case);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 4 << 1);
        for ([_]u32{ 0x10000, 4 << 16, lanes, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        var output: [512 * 4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, output[0 .. lanes * 4]);
        for (0..lanes) |lane| {
            const expected: u32 = if (lane % 64 < threshold) 1 else 2;
            const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("mask case={d} encoding={d} lanes={d} SDST={d} threshold={d} lane={d}\n", .{ case, encoding, lanes, sdst, threshold, lane });
            try std.testing.expectEqual(expected, actual);
        }
    };
    std.debug.print("wide masks passed: SDWA/VOP3/U64 comparisons, VCC/SGPR pairs, saved EXEC, complementary lanes and 64/512 invocations\n", .{});
}

fn runPairedLds64Probe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const expected = [_]u32{ 0x1234_5678, 0xdead_beef, 0x7654_3210, 0x8765_4321 };
    for ([_]bool{ false, true }) |stride64| {
        const scale: u32 = if (stride64) 512 else 8;
        const write_opcode: u32 = if (stride64) 0x4f else 0x4e;
        const read_opcode: u32 = if (stride64) 0x78 else 0x77;
        const code = [_]u32{
            vop1(1, 1, 128),
            vop1(1, 2, 255),
            expected[0],
            vop1(1, 3, 255),
            expected[1],
            vop1(1, 8, 255),
            expected[2],
            vop1(1, 9, 255),
            expected[3],
            // Paired stores must agree with independent single-value loads.
            0xd800_0000 | (write_opcode << 18) | (7 << 8) | 3,
            0x0008_0201,
            0xbf8a_0000,
            0xd800_0000 | (0x76 << 18) | (3 * scale),
            0x0a00_0001,
            0xd800_0000 | (0x76 << 18) | (7 * scale),
            0x0c00_0001,
            mubuf(0x1e, 0, 10, 0, 0)[0],
            mubuf(0x1e, 0, 10, 0, 0)[1],
            vop1(1, 1, 255),
            256,
            // The reverse direction also prevents wrong offsets cancelling out.
            0xd800_0000 | (0x4d << 18) | (3 * scale),
            0x0000_0201,
            0xd800_0000 | (0x4d << 18) | (7 * scale),
            0x0000_0801,
            0xbf8a_0000,
            0xd800_0000 | (read_opcode << 18) | (7 << 8) | 3,
            0x0e00_0001,
            mubuf(0x1e, 16, 14, 0, 0)[0],
            mubuf(0x1e, 16, 14, 0, 0)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 128);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ 1, 1, 1 },
            .workgroup_memory_size_bytes = 8192,
            .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 32 }},
        });
        defer module.deinit(allocator);
        @memset(guest.bytes[0x10000..0x10020], 0xaa);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 32);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [32]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for (0..8) |index| {
            const actual = std.mem.readInt(u32, output[index * 4 ..][0..4], .little);
            if (actual != expected[index % 4]) std.debug.print("paired LDS64 stride64={any} word={d}\n", .{ stride64, index });
            try std.testing.expectEqual(expected[index % 4], actual);
        }
    }
    std.debug.print("paired LDS64 passed: independent single/paired reads and writes, all four words, ordinary and stride64 offsets\n", .{});
    // ADDTID also needs lane identity when the shader has no EXEC operations.
    const addtid = [_]u32{
        sop1(3, 124, 144), // M0 = 16.
        0xdac0_0100, 0, // ds_write_addtid_b32 v0 offset:256
        0xbf8a_0000,
        0xdac4_0100,                0x0100_0000, // ds_read_addtid_b32 v1 offset:256
        mubuf(0x1c, 0, 1, 0, 0)[0], mubuf(0x1c, 0, 1, 0, 0)[1],
        0xbf81_0000,
    };
    for (addtid, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 32);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
        .workgroup_memory_size_bytes = 1024,
        .compute_inputs = .{ .local_invocation_id_components = 1 },
        .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 256, .stride = 4 }},
    });
    defer module.deinit(allocator);
    @memset(guest.bytes[0x10000..0x10100], 0xaa);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 256);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var output: [256]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x10000, &output);
    for (0..64) |lane| try std.testing.expectEqual(@as(u32, @intCast(lane)), std.mem.readInt(u32, output[lane * 4 ..][0..4], .little));
    std.debug.print("LDS ADDTID passed: 64 independent lanes, M0 base and instruction byte offset without explicit EXEC access\n", .{});
    try runLdsReadAliasProbe(allocator);
}

fn runLdsReadAliasProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const expected = [_]u32{ 0x1234_5678, 0xdead_beef, 0x7654_3210, 0x8765_4321 };
    for ([_]u32{ 0x37, 0x38, 0x76, 0x77, 0x78, 0xfe, 0xff }) |opcode| {
        const paired = opcode == 0x37 or opcode == 0x38 or opcode == 0x77 or opcode == 0x78;
        const wide_pair = opcode == 0x77 or opcode == 0x78;
        const words_per_value: u32 = if (wide_pair) 2 else 1;
        const count: usize = switch (opcode) {
            0x37, 0x38, 0x76 => 2,
            0xfe => 3,
            else => 4,
        };
        const scale: u32 = switch (opcode) {
            0x38 => 256,
            0x78 => 512,
            0x77 => 8,
            else => 4,
        };
        for ([_]u8{ 4, 5 }) |address_register| {
            var code: std.ArrayList(u32) = .empty;
            defer code.deinit(allocator);
            try code.appendSlice(allocator, &.{ vop1(1, 0, 128), vop1(1, address_register, 255), 64 });
            for (0..count) |index| {
                const value_register: u8 = @intCast(10 + index);
                const offset: u32 = if (paired)
                    @as(u32, if (index / words_per_value == 0) 3 else 7) * scale + @as(u32, @intCast(index % words_per_value)) * 4
                else
                    16 + @as(u32, @intCast(index)) * 4;
                try code.appendSlice(allocator, &.{
                    vop1(1, value_register, 255),        expected[index],
                    0xd800_0000 | (0x0d << 18) | offset, (@as(u32, value_register) << 8) | address_register,
                });
            }
            try code.appendSlice(allocator, &.{
                0xbf8a_0000,
                0xd800_0000 | (opcode << 18) | @as(u32, if (paired) (7 << 8) | 3 else 16),
                (4 << 24) | @as(u32, address_register),
            });
            for (0..count) |index| {
                const store = mubuf(0x1c, @intCast(index * 4), @intCast(4 + index), 0, 0);
                try code.appendSlice(allocator, &store);
            }
            try code.append(allocator, 0xbf81_0000);
            for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
            var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 128);
            defer analysis.deinit(allocator);
            var module = try analysis.translateSpirv(allocator, .{
                .stage = .compute,
                .local_size = .{ 1, 1, 1 },
                .workgroup_memory_size_bytes = 8192,
                .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 16 }},
            });
            defer module.deinit(allocator);
            @memset(guest.bytes[0x10000..0x10010], 0xaa);
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 16);
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &output);
            for (0..count) |index| {
                const actual = std.mem.readInt(u32, output[index * 4 ..][0..4], .little);
                if (actual != expected[index]) std.debug.print("LDS alias opcode=0x{x} address=v{d} word={d}\n", .{ opcode, address_register, index });
                try std.testing.expectEqual(expected[index], actual);
            }
        }
    }
    std.debug.print("LDS address aliases passed: single and paired B32/B64/B96/B128 reads with first/interior destination overlap\n", .{});
}

fn runLdsWaveMemoryProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const lanes = 64;
    const groups = 64;
    const bytes = lanes * groups * 8;
    for (0..3) |mode| {
        const explicit_barrier = mode == 1;
        const branched = mode == 2;
        const load = mubuf(0x0d, 0, 4, 8, 0);
        const store = mubuf(0x1d, 0, 6, 8, 4);
        const code = [_]u32{
            vop1(1, 8, 8),
            (0x1a << 25) | (8 << 17) | (8 << 9) | 134, // Group * 64.
            vop2(0x25, 8, 0, 8),
            (0x1a << 25) | (1 << 17) | 131, // LDS address = lane * 8.
            (0x1d << 25) | (2 << 17) | 160, // Exchange with the other half.
            (0x1a << 25) | (3 << 17) | (2 << 9) | 131,
            load[0],
            load[1],
            0xbf8c_0000,
            0xd934_0000,
            0x0000_0401,
            if (explicit_barrier) 0xbf8a_0000 else 0xbf8c_0000,
            0xd9d8_0000,
            0x0600_0003,
            store[0],
            store[1],
            0xbf81_0000,
        };
        // Half the workgroups take a scalar branch around the LDS exchange.
        // The remaining wave64 groups still require cross-half ordering even
        // though the guest program now has more than one control-flow block.
        guest.word(0x100, if (branched) 0xbf09_a008 else 0xbf80_0000); // s_cmp_ge_u32 s8, 32
        guest.word(0x104, if (branched) 0xbf85_0000 | @as(u32, code.len - 1) else 0xbf80_0000);
        for (code, 0..) |word, index| guest.word(0x108 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 64);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ lanes, 1, 1 },
            // Wave32 requires its explicit cross-wave barrier; wave64 orders
            // these accesses within one guest wave without S_BARRIER.
            .wave32 = explicit_barrier,
            .compute_inputs = .{ .local_invocation_id_components = 1, .workgroup_id_sgprs = .{ 8, null, null } },
            .workgroup_memory_size_bytes = 512,
            .storage_buffers = &.{
                .{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = bytes, .stride = 8 },
                .{ .resource_sgpr = 4, .descriptor_index = 1, .extent_bytes = bytes, .stride = 8 },
            },
        });
        defer module.deinit(allocator);
        for (0..8) |iteration| {
            for (0..lanes * groups * 2) |index| guest.word(0x10000 + index * 4, @intCast(1 + index + iteration * 100000));
            @memset(guest.bytes[0x18000..0x20000], 0xaa);
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, bytes);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x18000, bytes);
            _ = try renderer.dispatchSpirv(module.words, .{ groups, 1, 1 });
            var output: [bytes]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x18000, &output);
            for (0..lanes * groups) |index| {
                for (0..2) |word| {
                    const expected: u32 = if (branched and index / lanes >= 32)
                        0xaaaa_aaaa
                    else
                        @intCast(1 + (index ^ 32) * 2 + word + iteration * 100000);
                    const actual = std.mem.readInt(u32, output[index * 8 + word * 4 ..][0..4], .little);
                    if (actual != expected) std.debug.print("LDS wave memory barrier={} iteration={d} lane={d} word={d}\n", .{ explicit_barrier, iteration, index, word });
                    try std.testing.expectEqual(expected, actual);
                }
            }
        }
    }
    std.debug.print("LDS wave memory passed: 64 workgroups, cross-half B64 exchange, scalar branches, changed inputs and explicit wave32 barrier\n", .{});
}

fn runSpilledLdsProbe(allocator: std.mem.Allocator) !void {
    try runSpilledLdsWaveProbe(allocator, true);
    try runSpilledLdsWaveProbe(allocator, false);
}

fn runSpilledLdsWaveProbe(allocator: std.mem.Allocator, wave32: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    const Memory = SizedGuestMemory(1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 8, 10), vop2Source(0x1a, 8, 129, 8), vop2Source(0x25, 8, 9, 8),
        vop2Source(0x1a, 8, 129, 8), vop2Source(0x25, 8, 8, 8), // ((z * 2 + y) * 2 + x)
        vop2Source(0x1a, 8, 134, 8), vop2Source(0x25, 8, 256, 8),
        vop2Source(0x1a, 1, 131, 0), vop2Source(0x25, 1, 255, 1),
        0xfe00,                      vop2Source(0x1d, 2, 160, 0),
        vop2Source(0x1a, 3, 131, 2), vop2Source(0x25, 3, 255, 3),
        0xfe00,                      mubuf(0x0d, 0, 4, 8, 0)[0],
        mubuf(0x0d, 0, 4, 8, 0)[1],  0xd934_0000,
        0x0000_0401,                 0xbf8a_0000,
        0xd9d8_0000,                 0x0600_0003,
        mubuf(0x1d, 0, 6, 8, 4)[0],  mubuf(0x1d, 0, 6, 8, 4)[1],
        vop1(1, 4, 255),             0x80000000,
        0xdc34_0000,                 0x0a00_0003, // same LDS bytes through FLAT
        mubuf(0x1d, 8, 10, 8, 4)[0], mubuf(0x1d, 8, 10, 8, 4)[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = Memory.read }, 0x100, code.len);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
        .wave32 = wave32,
        .wave64_workgroup = !wave32,
        .compute_inputs = .{ .local_invocation_id_components = 1, .workgroup_id_sgprs = .{ 8, 9, 10 } },
        .workgroup_memory_size_bytes = 65536,
        .workgroup_memory_storage_slot = 2,
        .flat_apertures = .{ .shared = 0x80000000 },
        .flat_memories = &.{.{ .descriptor_index = 3, .fault_record_word = 8 }},
        .storage_buffers = &.{ .{ .resource_sgpr = 0, .descriptor_index = 0, .stride = 8 }, .{ .resource_sgpr = 4, .descriptor_index = 1, .stride = 16 } },
    });
    defer module.deinit(allocator);
    for (0..2) |iteration| {
        for (0..512 * 2) |index| guest.word(0x10000 + index * 4, @intCast(1 + index + iteration * 100000));
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 512 * 8);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x18000, 512 * 16);
        _ = try renderer.stageGuestStorageBufferAt(2, 0x20000, 8 * 65536);
        _ = try renderer.stageGuestStorageBufferAt(3, 0xa0000, 48);
        _ = try renderer.dispatchSpirv(module.words, .{ 2, 2, 2 });
        var output: [512 * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x18000, &output);
        for (0..512) |lane| for (0..4) |word| {
            const expected: u32 = @intCast(1 + (lane ^ 32) * 2 + word % 2 + iteration * 100000);
            const actual = std.mem.readInt(u32, output[lane * 16 + word * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("Spilled LDS iteration={d} lane={d} word={d} expected={x} actual={x}\n", .{ iteration, lane, word, expected, actual });
            try std.testing.expectEqual(expected, actual);
        };
        var fault: [48]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0xa0000, &fault);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, fault[8..12], .little));
    }
    std.debug.print("Spilled LDS passed (wave32={any}): 64 KiB per group, 2x2x2 isolation, cross-half DS/FLAT exchange, barriers and refreshed inputs\n", .{wave32});
}

fn runDispatcherBudgetProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const store = mubuf(0x1c, 0, 0, 1, 4);
    const base_code = [_]u32{
        sop1(3, 0, 128), vop1(1, 1, 128), // Counter and output offset.
        0xbf0a_ff00, 512, // s_cmp_lt_u32 s0, 512
        0xbf84_0008, // Exit at pc 52.
        0x8000_8100, // s_add_u32 s0, s0, 1
        0xbf06_8100, // s_cmp_eq_u32 s0, 1
        0xbf84_0001, // Inner selection forces dispatcher lowering.
        0xbf80_0000,
        vop1(1, 0, 0),
        store[0],
        store[1],
        0xbf82_fff5, // Back to pc 8.
        0xbf81_0000,
    };
    // Loop iterations, dispatcher block budget, completed stores, selections.
    // The nested selection visits three blocks per iteration. Real particle
    // initialization also has more block visits than elements to initialize.
    for ([_][4]u32{
        .{ 512, 8, 2, 1 },
        .{ 512, 256, 84, 1 },
        .{ 512, 2048, 512, 1 },
        .{ 2048, 4096, 1364, 1 },
        .{ 2048, vulkan.backend.compute_dispatcher_budget, 2048, 1 },
        .{ 5000, vulkan.backend.compute_dispatcher_budget, 5000, 1 },
        .{ 5550, 65536, std.math.maxInt(u32), 16 },
        .{ 5550, vulkan.backend.compute_dispatcher_budget, 5550, 16 },
        .{ 512, 8, 2, 1 },
    }) |test_case| {
        var code: std.ArrayList(u32) = .empty;
        defer code.deinit(allocator);
        try code.appendSlice(allocator, base_code[0..7]);
        for (0..test_case[3]) |_| try code.appendSlice(allocator, base_code[7..9]);
        try code.appendSlice(allocator, base_code[9..]);
        code.items[3] = test_case[0];
        code.items[4] = 0xbf84_0000 | @as(u32, @intCast(code.items.len - 6));
        const back: i16 = @intCast(3 - @as(i32, @intCast(code.items.len)));
        code.items[code.items.len - 2] = 0xbf82_0000 | @as(u32, @as(u16, @bitCast(back)));
        for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 256);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .maximum_dispatcher_iterations = test_case[1],
            .report_dispatcher_exhaustion = true,
            .storage_buffers = &.{.{ .resource_sgpr = 4, .descriptor_index = 0, .extent_bytes = 4 }},
            .flat_memories = &.{.{ .descriptor_index = 1, .fault_record_word = 8 }},
        });
        defer module.deinit(allocator);
        try std.testing.expect(module.used_dispatcher);
        guest.word(0x10000, 0);
        guest.word(0x12008, 0);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 4);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x12000, 48);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        const completed = std.mem.readInt(u32, &output, .little);
        if (test_case[2] == std.math.maxInt(u32)) {
            try std.testing.expect(completed > 0 and completed < test_case[0]);
        } else try std.testing.expectEqual(test_case[2], completed);
        var fault: [48]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x12000, &fault);
        const truncated = test_case[2] != test_case[0];
        try std.testing.expectEqual(@as(u32, if (truncated) 1 else 0), std.mem.readInt(u32, fault[8..12], .little));
        if (truncated) {
            try std.testing.expectEqual(@as(u32, 0xffffffff), std.mem.readInt(u32, fault[32..36], .little));
            try std.testing.expectEqual(test_case[1], std.mem.readInt(u32, fault[40..44], .little));
        }
    }
    std.debug.print("dispatcher budgets passed: bounded early exit, 512/2048/5000/5550 complete iterations, wide loop bodies and pipeline reuse\n", .{});
}

fn runWave64BallotsProbe(allocator: std.mem.Allocator) !void {
    inline for (.{ 64, 128, 512 }) |lanes| for ([_]bool{ false, true }) |double_buffer| {
        try runWave64BallotsCase(allocator, double_buffer, lanes);
    };
}

fn runWave64BallotsCase(allocator: std.mem.Allocator, double_buffer: bool, comptime lanes: usize) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    const groups = 64;
    const output_bytes = groups * lanes * 4;
    const Memory = SizedGuestMemory(output_bytes + 0x10000);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{
        vop1(1, 7, 8),   vop2Source(0x1a, 7, 128 + @as(u9, std.math.log2_int(usize, lanes)), 7), vop2(0x25, 7, 0, 7),
        vop1(1, 1, 8),   vop2Source(0x1b, 1, 191, 1),                                            vop2(0x1d, 1, 0, 1),
        vop1(1, 2, 128), vop1(1, 4, 135),
    });
    for (0..32) |round| {
        const cutoff: u32 = @intCast((round * 7 + 5) % 65);
        try code.appendSlice(allocator, &.{
            0x7d88_0200 | (128 + cutoff),
            vop2Source(1, 3, 129, 4), // Lane-local VCC selection: false=1, true=7.
            vop2(0x25, 2, 3, 2),
            0x7d88_0200 | (128 + cutoff), // CMP_GT cutoff, v1; full VCC pair.
            vop2Source(0x25, 2, 106, 2),
            vop2Source(0x1d, 2, 107, 2),
            vop1(2, 10, 257), // Interleave a full mask with two cross-half exchanges.
            0xd760_000b,                257 | (191 << 9), // READLANE s11, v1, 63.
            vop2Source(0x25, 2, 10, 2), vop2Source(0x1d, 2, 11, 2),
        });
    }
    try code.appendSlice(allocator, &mubuf(0x1c, 0, 2, 7, 0));
    try code.append(allocator, 0xbf81_0000);
    for (code.items, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = Memory.read }, 0x100, code.items.len);
    defer analysis.deinit(allocator);
    var baseline = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .wave64_workgroup = true,
        .wave_exchange_double_buffer = double_buffer,
        .local_size = .{ lanes, 1, 1 },
        .compute_inputs = .{ .local_invocation_id_components = 1, .workgroup_id_sgprs = .{ 8, null, null } },
        .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = output_bytes, .stride = 4 }},
    });
    defer baseline.deinit(allocator);
    const expected = try allocator.alloc(u32, groups * lanes);
    defer allocator.free(expected);
    @memset(expected, 0);
    for (expected, 0..) |*value, invocation| for (0..32) |round| {
        const group = invocation / lanes;
        const local_lane = invocation % lanes;
        const wave_base = local_lane & ~@as(usize, 63);
        const cutoff = (round * 7 + 5) % 65;
        var mask: u64 = 0;
        for (0..64) |lane| {
            if ((wave_base + lane) ^ (group & 63) < cutoff) mask |= @as(u64, 1) << @intCast(lane);
        }
        const selected: u32 = if (local_lane ^ (group & 63) < cutoff) 7 else 1;
        value.* = (value.* +% selected +% @as(u32, @truncate(mask))) ^ @as(u32, @truncate(mask >> 32));
        value.* = (value.* +% @as(u32, @intCast(wave_base ^ (group & 63)))) ^ @as(u32, @intCast((wave_base + 63) ^ (group & 63)));
    };
    const output = try allocator.alloc(u8, output_bytes);
    defer allocator.free(output);
    @memset(guest.bytes[0x10000..], 0xa5);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, output_bytes);
    _ = try renderer.dispatchSpirv(baseline.words, .{ groups, 1, 1 });
    try renderer.readbackGuestStorageBuffer(0x10000, output);
    for (0..groups * lanes) |lane| {
        const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
        try std.testing.expectEqual(expected[lane], actual);
    }
    std.debug.print("explicit wave64 ballots passed: lanes={d} double_buffer={} 32 interleaved masks and cross-half exchanges across 64 groups\n", .{ lanes, double_buffer });
}

fn runWave64Probe(allocator: std.mem.Allocator) !void {
    for ([_][3]u32{ .{ 64, 1, 1 }, .{ 4, 4, 4 } }) |local_size| try runWave64Case(allocator, local_size);
    std.debug.print("wave64 passed: lane 63, full masks, carry bits and uniform EXEC branches across workgroup shapes\n", .{});
}

fn runMultiWave64Probe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 1, 256), // Retain the workgroup-local index.
        0xd760_0008,   257 | (191 << 9), // READLANE s8, v1, 63.
        vop1(1, 2, 8), 0xe070_2000,
        0x8000_0201,   0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 32);
    defer analysis.deinit(allocator);
    for ([_]u32{ 64, 128, 256 }) |lanes| {
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ lanes, 1, 1 },
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = lanes * 4, .stride = 4 }},
        });
        defer module.deinit(allocator);
        @memset(guest.bytes[0x10000..][0 .. lanes * 4], 0xa5);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, lanes * 4);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [1024]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, output[0 .. lanes * 4]);
        for (0..lanes) |lane| {
            const expected: u32 = @intCast((lane / 64) * 64 + 63);
            const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("multi-wave64 lanes={d} lane={d}: expected={d} actual={d}\n", .{ lanes, lane, expected, actual });
            try std.testing.expectEqual(expected, actual);
        }
    }
    for ([_][3]u32{ .{ 128, 1, 1 }, .{ 16, 16, 1 } }) |shape| try runMultiWave64DivergenceCase(allocator, shape, false);
    std.debug.print("multi-wave64 passed: cross-half reads, independent loops, LDS rendezvous, partial EXEC and early wave termination\n", .{});
}

fn runWave32ScalarRendezvousProbe(allocator: std.mem.Allocator) !void {
    try runScalarRendezvousCase(allocator, true);
    try runScalarRendezvousCase(allocator, false);
    try runMultiWave64DivergenceCase(allocator, .{ 16, 16, 1 }, true);
}

fn runScalarRendezvousCase(allocator: std.mem.Allocator, wave32: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xd746_0007, 257 | (132 << 9) | (256 << 18), // v7 = y * 16 + x.
        sop1(3, 8, 135), // All waves start with s8 = 7.
        0x7d94_0e80, // v_cmp_eq_u32 vcc, 0, v7.
        sop1(4, 126, 106), // EXEC = VCC: only workgroup lane zero.
        0xbf88_0005, // Empty waves skip the scalar assignment and LDS write.
        sop1(3, 8, 170), // Scalar assignment must reach every lane in wave zero.
        vop1(1, 4, 8),
        vop1(1, 5, 128),
        0xd834_0000,
        0x0000_0405,
        sop1(4, 126, 193), // Restore EXEC in every wave.
        0xbf8a_0000, // All waves must see lane zero's LDS write.
        vop1(1, 5, 128),
        0xd8d8_0000,
        0x0400_0005,
        0xbf8c_0000,
        vop1(1, 2, 8),
        0xe070_2000,
        0x8000_0207,
        0xe070_2004,
        0x8000_0407,
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 64);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .wave32 = wave32,
        .local_size = .{ 16, 16, 1 },
        .compute_inputs = .{ .local_invocation_id_components = 2 },
        .workgroup_memory_size_bytes = 256,
        .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 2048, .stride = 8 }},
    });
    defer module.deinit(allocator);
    @memset(guest.bytes[0x10000..][0..2048], 0xa5);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 2048);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var output: [2048]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x10000, &output);
    for (0..256) |lane| {
        const expected: u32 = if (lane < @as(usize, if (wave32) 32 else 64)) 42 else 7;
        const actual = std.mem.readInt(u32, output[lane * 8 ..][0..4], .little);
        if (actual != expected) std.debug.print("scalar rendezvous wave32={} lane={d}: expected={d} actual={d}\n", .{ wave32, lane, expected, actual });
        try std.testing.expectEqual(expected, actual);
        try std.testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, output[lane * 8 + 4 ..][0..4], .little));
    }
    std.debug.print("scalar rendezvous wave32={} passed: scalar state belongs to the wave, LDS rendezvous spans all 256 lanes\n", .{wave32});
}

fn runMultiWave64DivergenceCase(allocator: std.mem.Allocator, shape: [3]u32, wave32: bool) !void {
    const lanes = shape[0] * shape[1];
    const wave_size: u32 = if (wave32) 32 else 64;
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{
        0xd746_0007, 257 | (132 << 9) | (256 << 18), // v7 = local y * 16 + x.
        (0x16 << 25) | (3 << 17) | (7 << 9) | @as(u32, if (wave32) 133 else 134), // v3 = wave index.
        0xd760_0009, 259 | (128 << 9), // READLANE s9, v3, 0.
        0x800a_8109, // s10 = wave index + 1.
        sop1(3, 11, 128),
    });
    const loop = code.items.len;
    try code.appendSlice(allocator, &.{
        0x800b_810b, // Each wave takes a different number of iterations.
        0xd760_000c, 263 | ((127 + wave_size) << 9), // READLANE inside the divergent loop.
        0xbf0a_0a0b, // s_cmp_lt_u32 s11, s10.
    });
    const back: i16 = @intCast(@as(i64, @intCast(loop)) - @as(i64, @intCast(code.items.len)) - 1);
    try code.append(allocator, 0xbf85_0000 | @as(u32, @as(u16, @bitCast(back))));
    try code.appendSlice(allocator, &.{
        vop1(1, 4, 11),
        (0x1a << 25) | (5 << 17) | (7 << 9) | 130,
        0xd834_0000, 0x0000_0405, // LDS[local index] = loop count.
        0xbf8a_0000,
        (0x25 << 25) | (6 << 17) | (7 << 9) | (128 + wave_size), // Other wave's index.
        (0x1b << 25) | (6 << 17) | (6 << 9) | 255,
        lanes - 1,
        (0x1a << 25) | (6 << 17) | (6 << 9) | 130,
        0xd8d8_0000, 0x0400_0006, // LDS read after all waves arrive.
        0xbf8c_0000,
    });
    try code.appendSlice(allocator, &mubuf(0x1c, 0, 4, 7, 0));
    try code.append(allocator, vop1(1, 2, 12));
    try code.appendSlice(allocator, &mubuf(0x1c, 4, 2, 7, 0));
    try code.append(allocator, 0xbf06_8009); // Only wave zero continues.
    const early_end = code.items.len;
    try code.append(allocator, 0);
    try code.appendSlice(allocator, &.{
        if (wave32) @as(u32, 0x7da6_0e83) else 0x7da6_0ea3, // CMPX: guest lanes 3..31 or 35..63.
        0xbf88_0003, // EXECZ must keep the full guest wave together.
        vop1(2, 10, 263), // READFIRSTLANE gives 35 despite native subgroup32.
        0xd760_000c,
        263 | ((127 + wave_size) << 9),
        sop1(4, 126, 193), // Restore EXEC before writing all lanes.
        vop1(1, 2, 12),
        vop1(1, 3, 10),
    });
    try code.appendSlice(allocator, &mubuf(0x1c, 8, 2, 7, 0));
    try code.appendSlice(allocator, &mubuf(0x1c, 12, 3, 7, 0));
    code.items[early_end] = 0xbf84_0000 | @as(u32, @intCast(code.items.len - early_end - 1));
    try code.append(allocator, 0xbf81_0000);
    for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 128);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .wave32 = wave32,
        .local_size = shape,
        .compute_inputs = .{ .local_invocation_id_components = 2 },
        .workgroup_memory_size_bytes = lanes * 4,
        .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = lanes * 16, .stride = 16 }},
    });
    defer module.deinit(allocator);
    try std.testing.expect(module.used_dispatcher);
    @memset(guest.bytes[0x10000..][0 .. lanes * 16], 0xa5);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, lanes * 16);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var output: [4096]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x10000, output[0 .. lanes * 16]);
    for (0..lanes) |lane| {
        const expected = [_]u32{
            @intCast(((lane + wave_size) % lanes) / wave_size + 1),
            @intCast((lane / wave_size) * wave_size + wave_size - 1),
            if (lane < wave_size) wave_size - 1 else 0xa5a5_a5a5,
            if (lane < wave_size) (if (wave32) @as(u32, 3) else 35) else 0xa5a5_a5a5,
        };
        for (expected, 0..) |value, component| {
            const actual = std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little);
            if (value != actual) std.debug.print("wave divergence wave32={} shape={any} lane={d} component={d}: expected={d} actual={d}\n", .{ wave32, shape, lane, component, value, actual });
            try std.testing.expectEqual(value, actual);
        }
    }
    if (wave32) std.debug.print("multi-wave32 divergence passed: per-wave loops, LDS rendezvous, masked lanes and early wave termination\n", .{});
}

fn runWave64Case(allocator: std.mem.Allocator, local_size: [3]u32) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    for (0..128) |lane| guest.word(0x10000 + lane * 4, @intCast(100 + lane));
    const code = [_]u32{
        0xd765_0000, 193 | (128 << 9),
        0xd766_0000,     193 | (256 << 9), // flatten LocalInvocationId
        vop1(1, 7, 256),
        0xd746_0000, 8 | (134 << 9) | (256 << 18), // separate two guest waves' buffers
        0xe030_2000, 0x8000_0100,
        0xd760_0008,   257 | (191 << 9), // READLANE from guest lane 63
        vop1(1, 2, 8),
        0x7d88_0ea8, // V_CMP_GT_U32 40, v7
        vop1(1, 3, 106),
        vop1(1, 4, 107),
        vop1(1, 6, 129),
        0x020a_0c80,
        0xe078_2000,
        0x8001_0200,
        0x500c_0c80, // ADDC selects this lane's carry bit from the complete VCC
        0xe070_2014,
        0x8001_0600,
        0x7da6_0ea3, // CMPX: only guest lanes 35..63 remain
        0xbf88_0001, // wave-wide EXECZ must keep every invocation together
        vop1(2, 10, 257),
        sop1(4, 126, 193),
        vop1(1, 2, 10),
        0xe070_2010,
        0x8001_0200,
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase(), 1);
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x10000, 4 << 16, 128, 0, 0x11000, 24 << 16, 128, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, local_size, .{ 2, 1, 1 });
    var output: [3072]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x11000, &output);
    for (0..128) |lane| {
        const base: u32 = @intCast((lane / 64) * 64);
        const expected = [_]u32{ 163 + base, 0xffff_ffff, 0xff, @intFromBool(lane % 64 < 40), 135 + base, if (lane % 64 < 40) 2 else 1 };
        for (expected, 0..) |word, component| {
            const actual = std.mem.readInt(u32, output[lane * 24 + component * 4 ..][0..4], .little);
            if (actual != word) std.debug.print("wave64 lane={d} component={d}: expected={d} actual={d}\n", .{ lane, component, word, actual });
            try std.testing.expectEqual(word, actual);
        }
    }
}

fn runDppProbe(allocator: std.mem.Allocator) !void {
    const controls = [_]u16{ 0x103, 0x113, 0x123, 0x140, 0x141, 0x1b };
    for (0..20) |case| {
        const permute = case == 12 or case == 13 or case >= 16;
        const exchange = case == 13 or case >= 18;
        const inactive = case >= 14;
        const fetch_inactive = inactive and case & 1 != 0;
        const control = if (inactive) 0x1b else controls[case % controls.len];
        const bounded = case < controls.len;
        const row_mask: u32 = if (bounded or permute or inactive) 15 else 5;
        const bank_mask: u32 = if (bounded or permute or inactive) 15 else 5;
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        for (0..64) |lane| guest.word(0x10000 + lane * 4, @intCast(100 + lane));
        const code = [_]u32{
            0xe030_2000,                                                                                                                                                                                                 0x8000_0100, // load v1, indexed V#s0
            vop1(1, 2, 255),                                                                                                                                                                                             0xdead_beef,
            sop1(3, 8, 255),                                                                                                                                                                                             0x8765_4321,
            sop1(3, 9, 255),                                                                                                                                                                                             0x0fed_cba9,
            sop1(3, 10, 255),                                                                                                                                                                                            0xaaaa_aaaa,
            sop1(3, 11, 255),                                                                                                                                                                                            0xaaaa_aaaa,
            if (inactive) sop1(4, 126, 10) else 0xbf80_0000,                                                                                                                                                             if (permute) (if (exchange) @as(u32, 0xd778_0002) else 0xd777_0002) | (@as(u32, @intFromBool(fetch_inactive)) << 11) else vop1(1, 2, 250),
            if (permute) 257 | (8 << 9) | (9 << 18) else 1 | (@as(u32, control) << 8) | (@as(u32, @intFromBool(fetch_inactive)) << 18) | (@as(u32, @intFromBool(bounded)) << 19) | (bank_mask << 24) | (row_mask << 28),
            sop1(4, 126, 193), // restore every lane before reading results
            0xe070_2000,
            0x8001_0200,
            0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        const stage = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, stage.programRegisterBase(), 1);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        for ([_]u32{ 0x10000, 4 << 16, 64, 0, 0x11000, 4 << 16, 64, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for (0..64) |lane| {
            const row: usize = lane & ~@as(usize, 15);
            const column = lane & 15;
            var source: ?usize = if (permute)
                (if (exchange) row ^ 16 else row) + ((column + 1) & 15)
            else switch (control) {
                0x103 => if (column < 13) lane + 3 else null,
                0x113 => if (column >= 3) lane - 3 else null,
                0x123 => row + ((column + 13) & 15),
                0x140 => row + (15 - column),
                0x141 => lane ^ 7,
                0x1b => (lane & ~@as(usize, 3)) + (3 - (lane & 3)),
                else => unreachable,
            };
            const enabled = (!inactive or lane & 1 != 0) and (row_mask >> @as(u5, @intCast(lane / 16))) & 1 != 0 and
                (bank_mask >> @as(u5, @intCast(column / 4))) & 1 != 0;
            if (!enabled) source = null;
            const expected: u32 = if (source) |index|
                (if (inactive and !fetch_inactive and index & 1 == 0) 0 else @intCast(100 + index))
            else if (bounded and enabled) 0 else 0xdead_beef;
            const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("DPP case={d} lane={d}: expected=0x{x} actual=0x{x}\n", .{ case, lane, expected, actual });
            try std.testing.expectEqual(expected, actual);
        }
    }
    std.debug.print("DPP passed: row shifts, rotation, swizzles, masks and both permutation selectors across 64 lanes\n", .{});
}

fn runDeferredShaderMetadataProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |indexed| for ([_]bool{ false, true }) |deferred| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = deferred });
        defer renderer.deinit();
        renderer.indexed_buffer_alias_queries = indexed;
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        // One GPU dispatch generates a V# inside a small output buffer. The
        // following dispatch loads it with SMEM before using the resource.
        const producer = [_]u32{
            vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7),
            0xe0780010,    0x80000000,    0xbf810000,
        };
        const consumer = [_]u32{
            0xf4080200, (125 << 25) | 16, // s8:s11 = generated descriptor at root+16
            0xe0300000, 0x80020000, // load through V#s8
            0xe0700000, 0x80010000, // store through V#s4
            0xbf810000,
        };
        for (producer, 0..) |word, i| guest.word(0x100 + i * 4, word);
        for (consumer, 0..) |word, i| guest.word(0x200 + i * 4, word);
        guest.word(0x6000, 0x12345678);
        var state = gpu.State{};
        const stage = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, stage.programRegisterBase(), 1);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        for ([_]u32{ 0x1000, 0, 32, 0, 0x6000, 0, 4, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expectEqual(@as(u32, if (deferred) 0 else 0x6000), std.mem.readInt(u32, guest.bytes[0x1010..][0..4], .little));
        // Add unrelated small producers to exercise descriptor discovery with
        // a populated range index. Check their final contents too: publication
        // can occur at another synchronization point before the consumer.
        for (0..64) |i| {
            try state.writeRegister(.shader, stage.userDataBase(), 0x4000 + @as(u32, @intCast(i * 32)));
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        }
        try state.writeRegister(.shader, stage.programRegisterBase(), 2);
        for ([_]u32{ 0x1000, 0, 0, 0, 0x3000, 0, 4, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x3000, &output);
        const actual = std.mem.readInt(u32, &output, .little);
        if (actual != 0x12345678) {
            std.debug.print("GPU-generated shader metadata mismatch deferred={any}: expected=0x12345678 actual=0x{x}\n", .{ deferred, actual });
            return error.DeferredShaderMetadataMismatch;
        }
        // Generate a different descriptor before a graphics draw. Reading
        // the previous CPU copy would bind the black source instead of red.
        guest.word(0x6000, 0);
        guest.word(0x6100, 0x3f800000);
        try state.writeRegister(.shader, stage.programRegisterBase(), 1);
        for ([_]u32{ 0x1000, 0, 32, 0, 0x6100, 0, 4, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        const vertex = [_]u32{
            0x34020a81,      0x36040a82, 0x36020282, 0x7e040d02, 0x7e060d01,
            0xd5410001,      0x03ce04f4, 0xd5410002, 0x03ce06f4, vop1(1, 0, 242),
            vop1(1, 3, 240), 0xf80008cf, 0x00030102, 0xbf810000,
        };
        const fragment = [_]u32{
            0xf4080200,      (125 << 25) | 16, 0xe0300000, 0x80020000,
            vop1(1, 1, 128), vop1(1, 2, 242),  0xf800180f, 0x02010100,
            0xbf810000,
        };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |graphics_stage, program| {
            try state.writeRegister(.shader, graphics_stage.programRegisterBase(), program);
            try state.writeRegister(.shader, graphics_stage.programRegisterBase() + 1, 0);
        }
        try state.writeRegister(.shader, 0xb, 2 << 1);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase(), 0x1000);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase() + 1, 0);
        const context = [_][2]u32{
            .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
            .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
            .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
            .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        for ([_]f32{ 4, 4, -4, 4, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..64) |pixel| try std.testing.expectEqual(@as(u32, 0xff0000ff), std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 4 ..][0..4], .little));
        for (0..64) |i| try std.testing.expectEqual(@as(u32, 0x6000), std.mem.readInt(u32, guest.bytes[0x4010 + i * 32 ..][0..4], .little));
        std.debug.print("  metadata indexed={any} deferred={any} candidates={d}\n", .{ indexed, deferred, renderer.frame_profile.shader_metadata_candidates });
    };
    std.debug.print("GPU-generated shader metadata passed: interior descriptor reads before dependent compute and graphics, eager/deferred and indexed/linear paths, contents of 64 unrelated producers preserved\n", .{});
}

/// Exercise both command processors against the actual renderer: a blocked
/// graphics consumer must see compute results only after the release label,
/// and lookahead must retain each dispatch's changing register contents.
fn runParallelCommandsProbe(allocator: std.mem.Allocator) !void {
    const saved_waits = gpu.command_workers.queued_satisfied_waits;
    defer gpu.command_workers.queued_satisfied_waits = saved_waits;
    for ([_]bool{ false, true }) |queued_waits| {
        gpu.command_workers.queued_satisfied_waits = queued_waits;
        for ([_]bool{ false, true }) |parallel| {
            var renderer = try vulkan.Renderer.init(allocator, .{
                .enable_timeline_scheduler = true,
                .defer_small_storage_writes = true,
            });
            defer renderer.deinit();
            var guest = GuestMemory{};
            const producer = [_]u32{ vop1(1, 0, 4), 0xe0700000, 0x80000000, 0xbf810000 };
            const consumer = [_]u32{ 0xe0300000, 0x80000000, 0xe0700000, 0x80010000, 0xbf810000 };
            for (producer, 0..) |word, index| guest.word(0x100 + index * 4, word);
            for (consumer, 0..) |word, index| guest.word(0x200 + index * 4, word);
            var scheduler = gpu.QueueScheduler.init(allocator, renderer.dcbBackend(guest.interface()));
            defer scheduler.deinit();
            scheduler.parallel_commands = parallel;
            const compute = gpu.resources.ShaderStage.compute;
            for ([_]gpu.QueueKind{ .graphics, .compute }) |queue| {
                const registers = scheduler.state(queue);
                try registers.writeRegister(.shader, compute.programRegisterBase(), if (queue == .compute) 1 else 2);
                try registers.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
                try registers.writeRegister(.shader, 0x213, (if (queue == .compute) @as(u32, 5) else 8) << 1);
                for (0..3) |axis| try registers.writeRegister(.shader, 0x207 + @as(u32, @intCast(axis)), 1);
            }
            for (1..5) |round| {
                var graphics: std.ArrayList(u32) = .empty;
                defer graphics.deinit(allocator);
                var compute_words: std.ArrayList(u32) = .empty;
                defer compute_words.deinit(allocator);
                const label: u32 = @intCast(round);
                try graphics.appendSlice(allocator, &.{
                    command(gpu.pm4.wait_reg_mem, 6), 0x13, 0x8000, 0, label, 0xffffffff, 1,
                });
                for (0..12) |index| {
                    const source: u32 = @intCast(0x2000 + index * 16);
                    const destination: u32 = @intCast(0x4000 + index * 16);
                    const expected: u32 = @intCast(round * 100 + index);
                    try compute_words.appendSlice(allocator, &.{
                        command(gpu.pm4.set_sh_reg, 6),      compute.userDataBase(), source, 4 << 16, 1,    0, expected,
                        command(gpu.pm4.dispatch_direct, 4), 1,                      1,      1,       0x41,
                    });
                    try graphics.appendSlice(allocator, &.{
                        command(gpu.pm4.set_sh_reg, 9),      compute.userDataBase(), source, 4 << 16, 1,    0,                             destination,  4 << 16,     1, 0,
                        command(gpu.pm4.dispatch_direct, 4), 1,                      1,      1,       0x41, command(gpu.pm4.copy_data, 5), 1 | (5 << 8), destination, 0, destination + 4,
                        0,
                    });
                }
                try compute_words.appendSlice(allocator, &.{
                    command(gpu.pm4.release_mem, 7), 0x28 | (5 << 8) | (0x200 << 12),
                    (1 << 16) | (1 << 29),           0x8000,
                    0,                               label,
                    0,                               0,
                });
                _ = try scheduler.submit(.graphics, graphics.items);
                try std.testing.expect(scheduler.isBlocked(.graphics));
                const released = try scheduler.submit(.compute, compute_words.items);
                try std.testing.expectEqual(@as(usize, 2), released.completed_submissions);
                try std.testing.expect(!scheduler.isBlocked(.graphics));
                for (0..12) |index| {
                    const destination = 0x4000 + index * 16;
                    const expected: u32 = @intCast(round * 100 + index);
                    var bytes: [4]u8 = undefined;
                    try std.testing.expect(scheduler.backend.vtable.read(scheduler.backend.context, destination, &bytes));
                    try std.testing.expectEqual(expected, std.mem.readInt(u32, &bytes, .little));
                    try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[destination + 4 ..][0..4], .little));
                }
            }
            if (parallel) {
                try std.testing.expect(scheduler.command_pool.paired_batches >= 4);
                try std.testing.expectEqual(@as(u64, 96), scheduler.command_pool.prepared_draws);
            }
        }
    }
    std.debug.print("Parallel command processors passed: serial/parallel agreement with synchronous/queued satisfied waits, 96 dispatches each, changing snapshots, cross-queue release/wait and GPU-produced COPY_DATA\n", .{});
}

fn runInternalReleaseQueueProbe(allocator: std.mem.Allocator) !void {
    const Audit = struct {
        guest: SizedGuestMemory(512 * 1024) = .{},
        reject: bool = false,
        writes: usize = 0,
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return SizedGuestMemory(512 * 1024).read(&self.guest, address, bytes);
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (address == 0x9000 and self.reject) return false;
            self.writes += 1;
            return SizedGuestMemory(512 * 1024).write(&self.guest, address, bytes);
        }
    };
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .defer_small_storage_writes = true,
        .defer_internal_releases = true,
    });
    defer renderer.deinit();
    var audit = Audit{};
    const backend = renderer.dcbBackend(.{ .context = &audit, .read = Audit.read, .write = Audit.write });
    const code = [_]u32{ vop1(1, 0, 4), 0xe0700000, 0x80000000, 0xbf810000 };
    for (code, 0..) |word, i| audit.guest.word(0x100 + i * 4, word);
    const compute = gpu.resources.ShaderStage.compute;
    var state = gpu.State{};
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 5 << 1);
    for ([_]u32{ 0x10000, 4 << 16, 256 * 1024 / 4, 0, 42 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    var release = gpu.state.ReleaseMem{
        .event_type = 40,
        .event_index = 5,
        .gcr_control = 0,
        .cache_policy = 0,
        .destination = 1,
        .interrupt = 0,
        .data_selection = 1,
        .address = 0x8000,
        .data = 11,
        .interrupt_context_id = 0,
        .standard_packet = true,
    };
    const first_tick = renderer.submitted_tick;
    try std.testing.expect(backend.vtable.release.?(backend.context, release));
    try std.testing.expectEqual(first_tick, renderer.submitted_tick);
    release.address = 0x8010;
    release.data = 22;
    try std.testing.expect(backend.vtable.release.?(backend.context, release));
    try std.testing.expectEqual(@as(usize, 2), renderer.deferred_internal_release_count);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, audit.guest.bytes[0x8000..][0..4], .little));
    var bytes: [4]u8 = undefined;
    try std.testing.expect(backend.vtable.read(backend.context, 0x7000, &bytes));
    try std.testing.expectEqual(@as(usize, 2), renderer.deferred_internal_release_count);
    try std.testing.expect(backend.vtable.read(backend.context, 0x8000, &bytes));
    try std.testing.expectEqual(@as(u32, 11), std.mem.readInt(u32, &bytes, .little));
    try std.testing.expect(renderer.completed_tick >= first_tick);
    try std.testing.expectEqual(@as(usize, 1), renderer.deferred_internal_release_count);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, audit.guest.bytes[0x8010..][0..4], .little));
    // A newer CP write drains its earlier overlapping label before overwriting.
    std.mem.writeInt(u32, &bytes, 33, .little);
    try std.testing.expect(backend.vtable.write(backend.context, 0x8010, &bytes));
    try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
    try std.testing.expectEqual(@as(u32, 33), std.mem.readInt(u32, audit.guest.bytes[0x8010..][0..4], .little));
    const output = try allocator.alloc(u8, 256 * 1024);
    defer allocator.free(output);
    try renderer.readbackGuestStorageBuffer(0x10000, output);
    try std.testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, output[0..4], .little));
    // Bound the queue and preserve every write across capacity rollover.
    for (0..260) |i| {
        release.address = 0x2000 + i * 4;
        release.data = i + 100;
        try std.testing.expect(backend.vtable.release.?(backend.context, release));
    }
    // Completed ticks may publish inline; only the queue bound and final
    // values are invariant, not the number still pending on a fast GPU.
    try std.testing.expect(renderer.deferred_internal_release_count <= 256);
    try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
    for (0..260) |i| try std.testing.expectEqual(@as(u32, @intCast(i + 100)), std.mem.readInt(u32, audit.guest.bytes[0x2000 + i * 4 ..][0..4], .little));
    release.address = 0x9000;
    release.data = 123;
    audit.reject = true;
    // Publication can fail inside release itself or at the later drain.
    // Either path must retain the label so the next consumer can retry it.
    _ = backend.vtable.release.?(backend.context, release);
    try std.testing.expect(!backend.vtable.drain_releases.?(backend.context));
    try std.testing.expectEqual(@as(usize, 1), renderer.deferred_internal_release_count);
    audit.reject = false;
    // Resource staging is also a consumer of the pending CPU label.
    _ = try renderer.stageGuestStorageBufferAt(1, 0x9000, 4);
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    try std.testing.expectEqual(@as(u32, 123), std.mem.readInt(u32, audit.guest.bytes[0x9000..][0..4], .little));
    // Small compute output must precede an immediate completion label.
    for ([_]u32{ 0x6000, 4 << 16, 1, 0, 77 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    release.address = 0xa000;
    try std.testing.expect(backend.vtable.release.?(backend.context, release));
    try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    try std.testing.expectEqual(@as(u32, 77), std.mem.readInt(u32, audit.guest.bytes[0x6000..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 123), std.mem.readInt(u32, audit.guest.bytes[0xa000..][0..4], .little));
    release.address = 0xb000;
    release.interrupt = 2;
    release.data_selection = 2;
    release.data = 0x1122334455667788;
    try std.testing.expect(backend.vtable.release.?(backend.context, release));
    try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    try std.testing.expectEqual(release.data, std.mem.readInt(u64, audit.guest.bytes[0xb000..][0..8], .little));
    // Several producers and their immediate labels stay in one GPU batch.
    // A projected CP wait sees ordering without publishing CPU completion;
    // the final CPU read submits the batch and preserves a later DMA write.
    release.interrupt = 0;
    release.data_selection = 1;
    for ([_]u32{ 0x10000, 4 << 16, 256 * 1024 / 4, 0, 88 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    const batch_tick = renderer.submitted_tick;
    for (0..8) |i| {
        if (i != 0) _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        release.address = 0x60000 + i * 4;
        release.data = i + 1;
        try std.testing.expect(backend.vtable.release.?(backend.context, release));
        try std.testing.expectEqual(batch_tick, renderer.submitted_tick);
    }
    var dma = std.mem.zeroes(gpu.state.DmaData);
    dma.source = 2; // immediate DWORD
    dma.source_address = 99;
    dma.destination_address = release.address;
    dma.byte_count = 4;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    try std.testing.expect(backend.vtable.read_wait.?(backend.context, release.address, &bytes));
    try std.testing.expectEqual(@as(u32, 99), std.mem.readInt(u32, &bytes, .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, audit.guest.bytes[@intCast(release.address)..][0..4], .little));
    try std.testing.expect(backend.vtable.read(backend.context, release.address, &bytes));
    try std.testing.expectEqual(@as(u32, 99), std.mem.readInt(u32, &bytes, .little));
    try std.testing.expect(renderer.submitted_tick > batch_tick);
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    for (0..7) |i| try std.testing.expectEqual(@as(u32, @intCast(i + 1)), std.mem.readInt(u32, audit.guest.bytes[0x60000 + i * 4 ..][0..4], .little));
    try renderer.readbackGuestStorageBuffer(0x10000, output);
    try std.testing.expectEqual(@as(u32, 88), std.mem.readInt(u32, output[0..4], .little));
    // Begin/end query counters interleave eight-byte payloads. Publishing
    // either event must never overwrite the other's words from a stale copy.
    const query_address = 0x61000;
    const query_seed = [_]u8{0xa5} ** 256;
    try std.testing.expect(Audit.write(&audit, query_address, &query_seed));
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    const query_tick = renderer.submitted_tick;
    const first_counter = renderer.occlusion_dump_counter;
    for ([_]u64{ query_address, query_address + 8 }) |address|
        try std.testing.expect(backend.vtable.event.?(backend.context, .{ .event_type = 0x39, .event_index = 1, .address = address }));
    try std.testing.expectEqual(query_tick, renderer.submitted_tick);
    try std.testing.expectEqualSlices(u8, &query_seed, audit.guest.bytes[query_address..][0..256]);
    var query_word: [8]u8 = undefined;
    try std.testing.expect(backend.vtable.read(backend.context, query_address + 248, &query_word));
    for (0..16) |db| for (0..2) |edge| {
        const offset = query_address + db * 16 + edge * 8;
        try std.testing.expectEqual((@as(u64, 1) << 63) | (first_counter + edge), std.mem.readInt(u64, audit.guest.bytes[offset..][0..8], .little));
    };
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    try renderer.probeCommandBatchAge();
    std.debug.print("Internal release queue passed: GPU producer, FIFO reads, unrelated reads, overlapping writes, bounded rollover, failed publication, staging consumer, small-output/interrupt publication, batched producers, projected waits, DMA overwrite and asynchronous batch age limit\n", .{});
}

fn runDeferredReleaseProbe(allocator: std.mem.Allocator) !void {
    const saved_index = vulkan.backend.indexed_completion_buffers;
    defer vulkan.backend.indexed_completion_buffers = saved_index;
    for ([_]bool{ false, true }) |indexed| {
        vulkan.backend.indexed_completion_buffers = indexed;
        for ([_]bool{ false, true }) |device_backing| try runDeferredReleaseCase(allocator, device_backing);
    }
    std.debug.print("Deferred releases passed: host/device buffers precede interrupt labels, internal labels retain large outputs, failed writes withhold completion, CPU reuse survives later cache drains\n", .{});
}

fn runDeferredReleaseCase(allocator: std.mem.Allocator, device_backing: bool) !void {
    const Audit = struct {
        guest: SizedGuestMemory(512 * 1024) = .{},
        expected: u32 = 0,
        label_observed_correct_data: bool = false,
        reject_second_output: bool = false,
        fn read(context: ?*anyopaque, address: u64, destination: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return SizedGuestMemory(512 * 1024).read(&self.guest, address, destination);
        }
        fn write(context: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address == 0x2000 and self.reject_second_output) return false;
            if (address == 0x8000) {
                self.label_observed_correct_data = true;
                for (0..3) |i| {
                    const at = 0x1000 + i * 0x1000;
                    self.label_observed_correct_data = self.label_observed_correct_data and
                        std.mem.readInt(u32, self.guest.bytes[at..][0..4], .little) == self.expected + i;
                }
                self.label_observed_correct_data = self.label_observed_correct_data and
                    std.mem.readInt(u32, self.guest.bytes[0x10000..][0..4], .little) == self.expected + 3;
            }
            return SizedGuestMemory(512 * 1024).write(&self.guest, address, bytes);
        }
    };
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .defer_internal_releases = true });
    defer renderer.deinit();
    renderer.device_storage_budget_bytes = if (device_backing) 16 * 1024 * 1024 else 0;
    renderer.device_storage_min_bytes = 4;
    var audit = Audit{};
    const backend = renderer.dcbBackend(.{ .context = &audit, .read = Audit.read, .write = Audit.write });
    const code = [_]u32{ vop1(1, 0, 4), 0xe0700000, 0x80000000, 0xbf810000 };
    for (code, 0..) |word, i| audit.guest.word(0x100 + i * 4, word);
    const compute = gpu.resources.ShaderStage.compute;
    var state = gpu.State{};
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 5 << 1);
    for (0..4) |round| {
        audit.expected = @intCast(100 * (round + 1));
        audit.label_observed_correct_data = false;
        for (0..4) |i| {
            const address: u32 = if (i < 3) @intCast(0x1000 + i * 0x1000) else 0x10000;
            const size: u32 = if (i < 3) 4 else 256 * 1024;
            const words = [_]u32{ address, 4 << 16, size / 4, 0, audit.expected + @as(u32, @intCast(i)) };
            for (words, 0..) |word, j|
                try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(j)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            const before: u32 = if (round != 0) @intCast(100 * round + i) else 0;
            try std.testing.expectEqual(before, std.mem.readInt(u32, audit.guest.bytes[address..][0..4], .little));
        }
        const release = gpu.state.ReleaseMem{
            .event_type = 40,
            .event_index = 5,
            .gcr_control = 0x200,
            .cache_policy = 0,
            .destination = 1,
            .interrupt = 2,
            .data_selection = 2,
            .address = 0x8000,
            .data = round + 1,
            .interrupt_context_id = 0,
            .standard_packet = true,
        };
        if (round == 0) {
            var internal = release;
            internal.interrupt = 0;
            internal.address = 0x8100;
            try std.testing.expect(backend.vtable.release.?(backend.context, internal));
            try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, audit.guest.bytes[0x10000..][0..4], .little));
        }
        if (round == 2) {
            // A cache event without a payload keeps the work resident; an
            // addressed event is a host-visible completion boundary.
            try std.testing.expect(backend.vtable.event.?(backend.context, .{
                .event_type = 7,
                .event_index = 4,
                .address = null,
            }));
            try std.testing.expectEqual(@as(u32, 200), std.mem.readInt(u32, audit.guest.bytes[0x1000..][0..4], .little));
            try std.testing.expect(backend.vtable.event.?(backend.context, .{
                .event_type = 0x38,
                .event_index = 4,
                .address = 0x8000,
            }));
            for (0..3) |i| {
                const at = 0x1000 + i * 0x1000;
                try std.testing.expectEqual(audit.expected + @as(u32, @intCast(i)), std.mem.readInt(u32, audit.guest.bytes[at..][0..4], .little));
            }
        }
        if (round == 3) {
            // A failed output write must not expose the completion label.
            audit.reject_second_output = true;
            _ = backend.vtable.release.?(backend.context, release);
            try std.testing.expect(!backend.vtable.drain_releases.?(backend.context));
            try std.testing.expect(!audit.label_observed_correct_data);
            try std.testing.expectEqual(@as(u64, round), std.mem.readInt(u64, audit.guest.bytes[0x8000..][0..8], .little));
            audit.reject_second_output = false;
        }
        const before_completion = renderer.submitted_tick;
        try std.testing.expect(backend.vtable.release.?(backend.context, release));
        try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
        if (device_backing and round == 1) {
            // One producer submission and one shared readback, rather than
            // one transfer/wait per independent output.
            try std.testing.expect(renderer.submitted_tick - before_completion <= 2);
        }
        try std.testing.expect(audit.label_observed_correct_data);
        try std.testing.expectEqual(@as(u64, round + 1), std.mem.readInt(u64, audit.guest.bytes[0x8000..][0..8], .little));
        try std.testing.expectEqual(audit.expected + 3, std.mem.readInt(u32, audit.guest.bytes[0x10000..][0..4], .little));
    }
    // The CPU may recycle this allocation as soon as it sees completion.
    // A later cache drain must not publish an obsolete GPU snapshot over it.
    audit.guest.word(0x10000, 0xc001cafe);
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 0xc001cafe), std.mem.readInt(u32, audit.guest.bytes[0x10000..][0..4], .little));
}

fn runImageResinfoProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const stage = gpu.resources.ShaderStage.compute;
    var state = gpu.State{};
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 13 << 1);
    for ([_]u32{ 0x10000, 16 << 16, 1, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, stage.userDataBase() + 8 + @as(u32, @intCast(i)), word);
    // No sampler is supplied. Each query must bind the T# at its own PC,
    // including new extents on a previously translated program.
    for ([_]u32{ 9, 10, 13 }, 0..) |image_type, case| {
        const dimension: u32 = if (image_type == 9) 1 else if (image_type == 10) 2 else 5;
        const code = [_]u32{
            vop1(1, 0, 12), 0xf0380f00 | (dimension << 3), 0x00000400,
            0xe0780000,     0x80020400,                    0xbf810000,
        };
        const program: u32 = 0x100 + @as(u32, @intCast(case)) * 0x100;
        for (code, 0..) |word, i| guest.word(program + i * 4, word);
        try state.writeRegister(.shader, stage.programRegisterBase(), program >> 8);
        for ([_]u32{ 32, 16, 32 }) |width| for (0..2) |base_mip| {
            var descriptor = sampledImageDescriptorWords(0x4000, width, 8);
            descriptor[3] = (descriptor[3] & 0x0fffffff) | (image_type << 28) | (2 << 16) | (@as(u32, @intCast(base_mip)) << 12);
            descriptor[4] = if (image_type == 9) width - 1 else 3;
            descriptor[5] = 2 << 4;
            for (descriptor, 0..) |word, i|
                try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
            for (0..3 - base_mip) |mip| {
                try state.writeRegister(.shader, stage.userDataBase() + 12, @intCast(mip));
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                var bytes: [16]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x10000, &bytes);
                const level = mip + base_mip;
                const expected = [_]u32{ width >> @intCast(level), @as(u32, 8) >> @intCast(level), if (image_type == 9) 1 else if (image_type == 10) @as(u32, 4) >> @intCast(level) else 4, @intCast(3 - base_mip) };
                for (expected, 0..) |value, i|
                    try std.testing.expectEqual(value, std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
            }
        };
    }
    try std.testing.expectEqual(@as(u64, 0), renderer.sampled_image_uploads);
    std.debug.print("Image resource queries passed: 2D/3D/array mip extents, no sampler and cached descriptor changes\n", .{});
}

fn runImageD16Probe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const stage = gpu.resources.ShaderStage.compute;
    var state = gpu.State{};
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    var image = sampledImageDescriptorWords(0x8000, 1, 1);
    image[1] = (image[1] & ~(@as(u32, 0x1ff) << 20)) | (77 << 20); // RGBA32_FLOAT
    for (image, 0..) |word, i| try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
    for (0..4) |i| try state.writeRegister(.shader, stage.userDataBase() + 8 + @as(u32, @intCast(i)), 0);
    for ([_]u32{ 0x10000, 16 << 16, 1, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, stage.userDataBase() + 12 + @as(u32, @intCast(i)), word);
    for ([_][4]f32{
        .{ 0.375, -0.25, 2, 0.5 },
        .{ 1, 0.125, -4, 0.25 },
        .{ -0.5, 2, 0.25, 1 },
        .{ -0.5, -0.75, 0.25, 1 },
        .{ -0.5, -0.75, 0.25, 1 },
    }, 0..) |texel, input_index| {
        var case_index: u32 = 0;
        // Reuse the IMAGE_LOAD allocation after a full write, a partial write,
        // and no write. All consumers keep the same T# and compiled programs.
        const address: u32 = 0x8000 + @as(u32, @intCast(@min(input_index, 1))) * 0x1000;
        try state.writeRegister(.shader, stage.userDataBase(), address >> 8);
        const input: [4]u32 = @bitCast(texel);
        if (input_index == 3) {
            try std.testing.expect(backend.vtable.write(backend.context, address + 4, std.mem.asBytes(&input)[4..8]));
        } else if (input_index != 4) {
            try std.testing.expect(backend.vtable.write(backend.context, address, std.mem.asBytes(&input)));
        }
        const uploads_before = renderer.sampled_image_uploads;
        for (0..3) |operation| for ([_]u4{ 1, 3, 5, 7, 15 }) |mask| for ([_]bool{ false, true }) |d16| {
            if (operation == 2 and mask != 1) continue; // gather selects one channel
            const program = 0x100 + case_index * 0x100;
            case_index += 1;
            const opcode: u32 = switch (operation) {
                0 => 0xf09c_0008,
                1 => 0xf000_0008,
                else => 0xf11c_0008,
            };
            var code: std.ArrayList(u32) = .empty;
            defer code.deinit(allocator);
            try code.appendSlice(allocator, &.{ vop1(1, 0, 128), vop1(1, 1, 128) });
            for (4..8) |reg| try code.appendSlice(allocator, &.{ vop1(1, @intCast(reg), 255), 0xdead_beef });
            try code.appendSlice(allocator, &.{ opcode | (@as(u32, mask) << 8), 0x0040_0400 | (@as(u32, @intFromBool(d16)) << 31), 0xe078_0000, 0x8003_0400, 0xbf81_0000 });
            for (code.items, 0..) |word, i| guest.word(program + i * 4, word);
            try state.writeRegister(.shader, stage.programRegisterBase(), program >> 8);
            const result = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try std.testing.expect(result.spirv_words != 0);
            var actual: [4]u32 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, std.mem.asBytes(&actual));
            var expected: [4]u32 = @splat(0xdead_beef);
            var index: usize = 0;
            for (0..4) |component| {
                if (operation != 2 and mask & (@as(u4, 1) << @intCast(component)) == 0) continue;
                const value = texel[if (operation == 2) 0 else component];
                if (d16) {
                    const half: u32 = @as(u16, @bitCast(@as(f16, @floatCast(value))));
                    if (index % 2 == 0) expected[index / 2] = half else expected[index / 2] |= half << 16;
                } else expected[index] = @bitCast(value);
                index += 1;
            }
            std.debug.print("MIMG result case {d}: operation={d} mask={x} d16={} actual={any}\n", .{ case_index, operation, mask, d16, actual });
            try std.testing.expectEqualSlices(u32, &expected, &actual);
        };
        if (input_index == 4) try std.testing.expectEqual(uploads_before, renderer.sampled_image_uploads);
    }
    // Store half components into 32-bit images, including sign extension of
    // integer data, then inspect the full-width image readback.
    for ([_]u32{ 77, 75, 76 }, 0..) |format, format_index| {
        const address: u32 = 0xa000 + @as(u32, @intCast(format_index)) * 0x1000;
        image[0] = address >> 8;
        image[1] = (image[1] & ~(@as(u32, 0x1ff) << 20)) | (format << 20);
        for (image, 0..) |word, i| try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
        const inputs: [2]u32 = if (format == 77) .{ 0xb400_3600, 0x3800_4000 } else .{ 0xff01_0123, 0x8000_7fff };
        const code = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128),
            vop1(1, 4, 255), inputs[0],
            vop1(1, 5, 255), inputs[1],
            0xf020_0f08, 0x8000_0400, // image_store D16, four components from v4:v5
            0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x7000 + i * 4, word);
        try state.writeRegister(.shader, stage.programRegisterBase(), 0x70);
        const result = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(result.spirv_words != 0);
        try renderer.flushPendingGuestWrites();
        const expected: [4]u32 = switch (format) {
            77 => @bitCast([4]f32{ 0.375, -0.25, 2, 0.5 }),
            75 => .{ 0x123, 0xff01, 0x7fff, 0x8000 },
            else => .{ 0x123, 0xffff_ff01, 0x7fff, 0xffff_8000 },
        };
        var actual: [4]u32 = undefined;
        @memcpy(std.mem.asBytes(&actual), guest.bytes[address..][0..16]);
        std.debug.print("MIMG D16 store format={d}: actual={any}\n", .{ format, actual });
        try std.testing.expectEqualSlices(u32, &expected, &actual);
    }
    std.debug.print("MIMG D16 passed: sample/load/gather/store, float and integer data, sparse masks, register guards, changed descriptors and guest writes\n", .{});
}

fn runPackedFloatProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 7 << 1);
    for ([_]u32{ 0x10000, 4 << 16, 1, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
    const half = struct {
        fn pair(low: f32, high: f32) u32 {
            return @as(u16, @bitCast(@as(f16, @floatCast(low)))) |
                (@as(u32, @as(u16, @bitCast(@as(f16, @floatCast(high))))) << 16);
        }
    }.pair;
    const Case = struct { opcode: u32 = 0x20, sel: u32 = 0, hi: u32 = 0, neg: u32 = 0, abs_or_hi_neg: u32 = 0, inline_one: bool = false, clamp: bool = false, inputs: [3]u32, expected: u32 };
    const mixed = [3]u32{ @bitCast(@as(f32, 2)), half(3, -4), @bitCast(@as(f32, 0.5)) };
    const packed_inputs = [3]u32{ half(1.5, -2), half(0.5, 4), half(-1, 2) };
    const cases = [_]Case{
        .{ .hi = 2, .inputs = mixed, .expected = @bitCast(@as(f32, 6.5)) },
        .{ .sel = 3, .hi = 2, .inputs = mixed, .expected = @bitCast(@as(f32, -7.5)) }, // FP32 ignores OP_SEL
        .{ .sel = 2, .hi = 2, .abs_or_hi_neg = 2, .inputs = mixed, .expected = @bitCast(@as(f32, 8.5)) },
        .{ .sel = 2, .hi = 2, .neg = 2, .abs_or_hi_neg = 2, .inputs = mixed, .expected = @bitCast(@as(f32, -7.5)) },
        .{ .opcode = 0x21, .hi = 2, .inputs = mixed, .expected = 0x3555_0000 | (half(6.5, 0) & 0xffff) },
        .{ .opcode = 0x22, .sel = 2, .hi = 2, .inputs = mixed, .expected = 0xb800 | (half(0, -7.5) & 0xffff_0000) },
        // A clamped MIX saturates only the selected half. The untouched low
        // half is -0.5 and would be zeroed by a packed clamp on MIXHI.
        .{ .opcode = 0x21, .hi = 2, .clamp = true, .inputs = mixed, .expected = 0x3555_3c00 },
        .{ .opcode = 0x22, .sel = 2, .hi = 2, .clamp = true, .inputs = mixed, .expected = 0x0000_b800 },
        .{ .opcode = 0x22, .hi = 2, .clamp = true, .inputs = mixed, .expected = 0x3c00_b800 },
        .{ .opcode = 0x21, .sel = 2, .hi = 2, .clamp = true, .inputs = mixed, .expected = 0x3555_0000 },
        .{ .opcode = 0x0f, .sel = 3, .hi = 5, .neg = 1, .abs_or_hi_neg = 2, .inputs = packed_inputs, .expected = half(6, -2.5) },
        .{ .opcode = 0x10, .sel = 3, .hi = 5, .neg = 1, .abs_or_hi_neg = 2, .inputs = packed_inputs, .expected = half(8, 1) },
        .{ .opcode = 0x0e, .sel = 3, .hi = 5, .neg = 1, .abs_or_hi_neg = 2, .inputs = packed_inputs, .expected = half(7, 3) },
        .{ .opcode = 0x11, .sel = 3, .hi = 5, .neg = 1, .abs_or_hi_neg = 2, .inputs = packed_inputs, .expected = half(2, -2) },
        .{ .opcode = 0x12, .sel = 3, .hi = 5, .neg = 1, .abs_or_hi_neg = 2, .inputs = packed_inputs, .expected = half(4, -0.5) },
        .{ .opcode = 0x0f, .hi = 2, .inline_one = true, .inputs = packed_inputs, .expected = half(1.5, 5) },
        .{ .opcode = 0x0f, .hi = 3, .inline_one = true, .inputs = packed_inputs, .expected = half(1.5, 4) }, // inline high half is zero
    };
    for (cases, 0..) |case, index| {
        const program: u32 = 0x100 + @as(u32, @intCast(index)) * 0x100;
        const code = [_]u32{
            vop1(1, 0, 255),                                                                                                                                       0x3555_b800,
            0xcc00_0000 | (case.opcode << 16) | (@as(u32, @intFromBool(case.clamp)) << 15) | (case.sel << 11) | ((case.hi & 4) << 12) | (case.abs_or_hi_neg << 8), @as(u32, if (case.inline_one) 242 else 4) | (5 << 9) | (6 << 18) | ((case.hi & 3) << 27) | (case.neg << 29),
            0xe070_0000,                                                                                                                                           0x8000_0000,
            0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(program + i * 4, word);
        for (case.inputs, 0..) |word, i| try state.writeRegister(.shader, stage.userDataBase() + 4 + @as(u32, @intCast(i)), word);
        try state.writeRegister(.shader, stage.programRegisterBase(), program >> 8);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        const actual = std.mem.readInt(u32, &output, .little);
        std.debug.print("packed float case {d}: actual=0x{x} expected=0x{x}\n", .{ index, actual, case.expected });
        try std.testing.expectEqual(case.expected, actual);
    }
    std.debug.print("packed float passed: MIX precision, half selection, ABS/NEG, CLAMP, preserved halves, packed arithmetic and inline constants\n", .{});
}

fn runSdwaProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var state = gpu.State{};
    const stage = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 7 << 1);
    for ([_]u32{ 0x10000, 4 << 16, 1, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
    const Runner = struct {
        fn check(r: *vulkan.Renderer, g: *GuestMemory, s: *gpu.State, index: usize, inputs: [3]u32, instructions: []const u32, expected: u32) !void {
            const program: u32 = 0x100 + @as(u32, @intCast(index)) * 0x100;
            for (inputs, 0..) |value, reg| {
                try s.writeRegister(.shader, stage.userDataBase() + 4 + @as(u32, @intCast(reg)), value);
                g.word(program + reg * 4, vop1(1, @intCast(reg), @intCast(4 + reg)));
            }
            for (instructions, 0..) |word, offset| g.word(program + 12 + offset * 4, word);
            const end = program + 12 + instructions.len * 4;
            g.word(end, 0xe070_0000);
            g.word(end + 4, 0x8000_0000);
            g.word(end + 8, 0xbf81_0000);
            try s.writeRegister(.shader, stage.programRegisterBase(), program >> 8);
            _ = try r.dispatchRdna2State(s, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [4]u8 = undefined;
            try r.readbackGuestStorageBuffer(0x10000, &output);
            const actual = std.mem.readInt(u32, &output, .little);
            std.debug.print("SDWA case {d}: actual=0x{x} expected=0x{x}\n", .{ index, actual, expected });
            try std.testing.expectEqual(expected, actual);
        }
    };
    const expected = [_][3]u32{
        .{ 0x000000e1, 0xffffffe1, 0xaabbcce1 },
        .{ 0x0000e100, 0xffffe100, 0xaabbe1dd },
        .{ 0x00e10000, 0xffe10000, 0xaae1ccdd },
        .{ 0xe1000000, 0xe1000000, 0xe1bbccdd },
        .{ 0x000080e1, 0xffff80e1, 0xaabb80e1 },
        .{ 0x80e10000, 0x80e10000, 0x80e1ccdd },
    };
    for (expected, 0..) |modes, selection| for (modes, 0..) |value, mode| {
        const modifier: u32 = 1 | (@as(u32, @intCast(selection)) << 8) | (@as(u32, @intCast(mode)) << 11) | (6 << 16);
        try Runner.check(&renderer, &guest, &state, selection * 3 + mode, .{ 0xaabbccdd, 0x987680e1, 0 }, &.{ vop1(1, 0, 249), modifier }, value);
    };
    const Case = struct { inputs: [3]u32, code: []const u32, expected: u32 };
    const cases = [_]Case{
        .{ .inputs = .{ 0xaabbccdd, 0x40400000, 0x40a00000 }, .code = &.{ vop1(8, 0, 249), 0x00061401, vop1(8, 0, 249), 0x00061502 }, .expected = 0x00050003 },
        .{ .inputs = .{ 0x3c003800, 0x40003c00, 0x44004200 }, .code = &.{ (0x32 << 25) | (2 << 9) | 249, 0x05041501 }, .expected = 0x45003800 },
        .{ .inputs = .{ 0x3c003800, 0xc0003c00, 0x44004200 }, .code = &.{ (0x32 << 25) | (2 << 9) | 249, 0x05351501 }, .expected = 0x40003800 },
        .{ .inputs = .{ 0xaabbccdd, 0, 0x44004200 }, .code = &.{ (0x35 << 25) | (2 << 9) | 249, 0x058614f0 }, .expected = 0xaabb4000 },
        .{ .inputs = .{ 0xaabbccdd, 0, 0x44004200 }, .code = &.{ (0x35 << 25) | (2 << 9) | 249, 0x0586b5f0 }, .expected = 0x3c00ccdd }, // omod x4 then clamp
        .{ .inputs = .{ 0xaabbccdd, 0x40003800, 0 }, .code = &.{ vop1(0x54, 0, 249), 0x00051501 }, .expected = 0x3800ccdd },
        .{ .inputs = .{ 0xaabbccdd, 0x40003800, 0 }, .code = &.{ vop1(0x58, 0, 249), 0x00051501 }, .expected = 0x4400ccdd },
        .{ .inputs = .{ 0xaabbccdd, 0x3fc00000, 0 }, .code = &.{ vop1(0x0a, 0, 249), 0x00061501 }, .expected = 0x3e00ccdd },
        .{ .inputs = .{ 0xaabbccdd, 0xc0003800, 0 }, .code = &.{ vop1(0x0b, 0, 249), 0x00350601 }, .expected = 0xc0000000 },
        .{ .inputs = .{ 0xaabbccdd, 0x987680e1, 0 }, .code = &.{ 0xbefe0480, vop1(1, 0, 249), 0x00061501, 0xbefe04c1 }, .expected = 0xaabbccdd },
        .{ .inputs = .{ 0x00003c00, 0, 0 }, .code = &.{ 0xcc204000, 0x0401e4f2 }, .expected = 0x40000000 }, // MIX: f32(1) * f32(1) + f16(1)
        .{ .inputs = .{ 0x00003c00, 0, 0 }, .code = &.{ 0xcc204000, 0x1c01e4f2 }, .expected = 0x40000000 }, // MIX: all inputs f16, including inline ones
        .{ .inputs = .{ 0x3c00, 0x4000, 0x4200 }, .code = &.{ 0xd7540000, 0x040a0300 }, .expected = 0x4200 }, // max(1,2,3)
        .{ .inputs = .{ 0x3c00, 0x4000, 0x3800 }, .code = &.{ 0xd7510000, 0x040a0300 }, .expected = 0x3800 }, // min(1,2,.5)
        .{ .inputs = .{ 0x3c00, 0x4200, 0x4000 }, .code = &.{ 0xd7570000, 0x040a0300 }, .expected = 0x4000 }, // median(1,3,2)
        .{ .inputs = .{ 0x38003400, 0x3c003400, 0x40003000 }, .code = &.{ 0xd7542800, 0x040a0300 }, .expected = 0x38004000 }, // max(.5,.25,2), preserve high half
        .{ .inputs = .{ 0x38003400, 0x3c003400, 0x40003000 }, .code = &.{ 0xd7546800, 0x040a0300 }, .expected = 0x40003400 }, // same result into high half
        .{ .inputs = .{ 0x38003400, 0x3c003400, 0x40003000 }, .code = &.{ 0xd7511000, 0x040a0300 }, .expected = 0x38003000 }, // min(.25,1,.125)
        .{ .inputs = .{ 0x38003400, 0x3c003400, 0x40003000 }, .code = &.{ 0xd7573800, 0x040a0300 }, .expected = 0x38003c00 }, // median(.5,1,2)
        .{ .inputs = .{ 0x42003800, 0, 0 }, .code = &.{vop1(0x58, 0, 128)}, .expected = 0x42003c00 }, // native exp preserves a previously packed high half
        .{ .inputs = .{ 0x42003800, 0x3c00, 0x4000 }, .code = &.{(0x35 << 25) | (2 << 9) | 257}, .expected = 0x42004000 }, // native mul preserves the other weight
    };
    for (cases, 0..) |case, index| try Runner.check(&renderer, &guest, &state, 18 + index, case.inputs, case.code, case.expected);
    // VOP3 CNDMASK is a bit copy with floating-point ABS/NEG semantics.
    // Test each source's modifiers independently, including zero and NaN
    // payloads which numeric conversions must leave intact.
    for ([_]u32{ 0x8000_0000, 0xbf20_0000, 0x7fc1_2345, 0xdead_beef }, 0..) |payload, payload_index| {
        for (0..16) |modifiers| {
            for (0..2) |selected| {
                const absolute = (modifiers >> @intCast(selected * 2)) & 1 != 0;
                const negate = (modifiers >> @intCast(selected * 2 + 1)) & 1 != 0;
                var expected_bits = payload;
                if (absolute) expected_bits &= 0x7fff_ffff;
                if (negate) expected_bits ^= 0x8000_0000;
                const abs_bits: u32 = @intCast(((modifiers & 1) << 8) | (((modifiers >> 2) & 1) << 9));
                const neg_bits: u32 = @intCast((((modifiers >> 1) & 1) << 29) | (((modifiers >> 3) & 1) << 30));
                const code = [_]u32{
                    sop1(4, 6, if (selected == 0) 128 else 193),
                    0xd501_0000 | abs_bits,
                    257 | (258 << 9) | (6 << 18) | neg_bits,
                };
                try Runner.check(&renderer, &guest, &state, 80 + payload_index * 32 + modifiers * 2 + selected, .{ 0, payload, payload }, &code, expected_bits);
            }
        }
    }
    // Full-width SDWA V_MOV is how fullscreen vertex shaders negate clip Y.
    // Check the payload exactly: arithmetic negation and float conversions
    // both corrupt some of these values (including signed zero and NaNs).
    for ([_]u32{ 0x3f80_0000, 0xc040_0000, 0, 0x8000_0000, 0x7fc1_2345, 0xffc1_2345, 0xdead_beef }, 0..) |payload, payload_index| {
        for (0..4) |modifiers| {
            var expected_bits = payload;
            if (modifiers & 2 != 0) expected_bits &= 0x7fff_ffff;
            if (modifiers & 1 != 0) expected_bits ^= 0x8000_0000;
            try Runner.check(&renderer, &guest, &state, 210 + payload_index * 4 + modifiers, .{ 0, payload, 0 }, &.{ vop1(1, 0, 249), 0x0006_0601 | (@as(u32, @intCast(modifiers)) << 20) }, expected_bits);
        }
    }
    std.debug.print("SDWA passed: byte/word destinations, padding/sign/preservation, A16 coordinate packing, F16 math/modifiers, V_MOV float sign bits and inactive EXEC\n", .{});
    std.debug.print("conditional float selection passed: both sources, ABS/NEG combinations and exact zero/NaN/integer payload bits\n", .{});
}

fn runSceneMaskProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const inputs = [_][2]u32{
        .{ 0, 0 },           .{ 0, 1 },           .{ 1, 0 },           .{ 0xabcd_0001, 0 },
        .{ 0x1234_ffff, 0 }, .{ 0x8000_0000, 0 }, .{ 0xffff_8000, 0 }, .{ 0xabcd_0000, 1 },
    };
    for (0..64) |lane| {
        guest.word(0x10000 + lane * 8, inputs[lane % inputs.len][0]);
        guest.word(0x10004 + lane * 8, inputs[lane % inputs.len][1]);
    }
    @memset(guest.bytes[0x11000..0x11400], 0xcc);
    const code = [_]u32{
        0xe034_2000, 0x8000_0200, // load v2:v3, indexed V#s0
        0x7dc4_0480, // v_cmp_eq_u64 0, v2:v3
        vop1(1, 5, 129),
        0x0208_0a80, // v_cndmask_b32 v4, 0, v5
        0xe070_2000,
        0x8001_0400,
        0x7d3d_00f9, 0x8606_0002, // v_cmpx_ge_i16 v2, 0 (SDWA)
        0xe06c_2007, 0x8001_0200, // high half of v2, crossing a dword at byte 7
        0xbefe_04c1, // restore EXEC
        vop1(1, 5, 106),
        0xe070_200c, 0x8001_0500, // CMPX must preserve the equality result in VCC
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x10000, 8 << 16, 64, 0, 0x11000, 16 << 16, 64, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
    try std.testing.expect(report.spirv_words != 0);
    var output: [1024]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x11000, &output);
    for (0..64) |lane| {
        const input = inputs[lane % inputs.len];
        const equal = input[0] == 0 and input[1] == 0;
        var expected: [16]u8 = @splat(0xcc);
        std.mem.writeInt(u32, expected[0..4], @intFromBool(equal), .little);
        if (input[0] & 0x8000 == 0) std.mem.writeInt(u16, expected[7..9], @truncate(input[0] >> 16), .little);
        std.mem.writeInt(u32, expected[12..16], if (equal) 0xffff_ffff else 0, .little);
        try std.testing.expectEqualSlices(u8, &expected, output[lane * 16 ..][0..16]);
    }
    std.debug.print("scene masks passed: u64 equality, signed i16 CMPX, preserved VCC and masked high-half stores across 64 lanes\n", .{});

    // The ray traversal stack tests v60.w1 against s52.w1. Opposite-sign
    // low halves catch accidental dword comparisons or ignored SDWA selectors.
    const stack_values = [_]i16{ -32768, -1, 0, 1, 211, 212, 213, 32767 };
    for (0..64) |lane| {
        const high: u16 = @bitCast(stack_values[(lane / 2) % stack_values.len]);
        guest.word(0x12000 + lane * 4, (@as(u32, high) << 16) | ~high);
    }
    for ([_]i16{ -1, 0, 212 }) |limit| {
        @memset(guest.bytes[0x13000..0x13400], 0xcc);
        const high: u16 = @bitCast(limit);
        const stack_code = [_]u32{
            0xe030_2000,      0x8000_3c00, // load v60, indexed V#s0
            sop1(3, 52, 255), (@as(u32, high) << 16) | ~high,
            0x7d84_0080, // v_cmp_eq_u32 0, v0: establish VCC
            (0x1b << 25) | (1 << 17) | 129, // v_and_b32 v1, 1, v0
            0x7daa_0280, // v_cmpx_ne_u32 0, v1: only odd lanes
            0x7d32_68f9, 0x8505_003c, // v_cmpx_lt_i16 v60.w1, s52.w1
            0xe070_2000, 0x8001_3c00,
            0xbefe_04c1, // restore EXEC
            vop1(1, 5, 106),
            0xe070_200c, 0x8001_0500, // both CMPX instructions preserve VCC
            0xbf81_0000,
        };
        for (stack_code, 0..) |word, i| guest.word(0x200 + i * 4, word);
        try state.writeRegister(.shader, compute.programRegisterBase(), 2);
        for ([_]u32{ 0x12000, 4 << 16, 64, 0, 0x13000, 16 << 16, 64, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        try renderer.readbackGuestStorageBuffer(0x13000, &output);
        for (0..64) |lane| {
            var expected: [16]u8 = @splat(0xcc);
            if (lane % 2 == 1 and stack_values[(lane / 2) % stack_values.len] < limit)
                @memcpy(expected[0..4], guest.bytes[0x12000 + lane * 4 ..][0..4]);
            std.mem.writeInt(u32, expected[12..16], if (lane == 0) 0xffff_ffff else 0, .little);
            try std.testing.expectEqualSlices(u8, &expected, output[lane * 16 ..][0..16]);
        }
    }
    std.debug.print("signed stack masks passed: high-word VGPR/SGPR LT, negative limits, inactive lanes and preserved VCC\n", .{});
    try runUnsigned64ExecProbe(allocator);
}

fn runUnsigned64ExecProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const values = [_][2]u64{
        .{ 0, 0 },                       .{ 1, 0 },                                         .{ 0, 1 },                     .{ 0x1_0000_0000, 0xffff_ffff },
        .{ 0xffff_ffff, 0x1_0000_0000 }, .{ 0x8000_0000_0000_0000, 0x7fff_ffff_ffff_ffff }, .{ 0x7fff_ffff, 0x7fff_ffff }, .{ 0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_ffff },
    };
    for ([_]u32{ 64, 256 }) |lanes| for (0..4) |encoding| {
        for (0..lanes) |lane| {
            const pair = values[(lane / 2) % values.len];
            std.mem.writeInt(u64, guest.bytes[0x10000 + lane * 16 ..][0..8], pair[0], .little);
            std.mem.writeInt(u64, guest.bytes[0x10008 + lane * 16 ..][0..8], pair[1], .little);
        }
        @memset(guest.bytes[0x12000..0x12800], 0xcc);
        const code = [_]u32{
            mubuf(0x0e, 0, 2, 0, 0)[0], mubuf(0x0e, 0, 2, 0, 0)[1], // v2:v5 = paired u64 inputs
            0x7d84_0080, // establish VCC = lane == 0
            vop2Source(0x1b, 1, 129, 0),                     0x7daa_0280, // only odd lanes before CMPX
            if (encoding == 0) 0x7de8_0902 else 0xd4f4_007e, if (encoding == 0) 0xbf80_0000 else @as(u32, if (encoding == 3) 8 else 258) | (@as(u32, if (encoding >= 2) 255 else 260) << 9),
            if (encoding >= 2) 0x7fff_ffff else 0xbf80_0000, vop1(1, 6, 255),
            0x1234_5678,                                     mubuf(0x1c, 0, 6, 0, 4)[0],
            mubuf(0x1c, 0, 6, 0, 4)[1],
            sop1(4, 126, 193),          vop1(1, 6, 106), // restore EXEC, preserve previous VCC
            mubuf(0x1c, 4, 6, 0, 4)[0], mubuf(0x1c, 4, 6, 0, 4)[1],
            0xbf81_0000,
        };
        const program: u32 = 0x100 + @as(u32, @intCast(encoding)) * 0x100;
        for (code, 0..) |word, index| guest.word(program + index * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, program >> 8);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 10 << 1);
        for ([_]u32{ 0x10000, 16 << 16, lanes, 0, 0x12000, 8 << 16, lanes, 0, 0, 1 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        const report = try renderer.dispatchRdna2State(&state, .{ lanes, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        var output: [256 * 8]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x12000, output[0 .. lanes * 8]);
        for (0..lanes) |lane| {
            const pair = values[(lane / 2) % values.len];
            const left: u64 = if (encoding == 3) 0x1_0000_0000 else pair[0];
            const right: u64 = if (encoding >= 2) 0x7fff_ffff else pair[1];
            const expected: u32 = if (lane % 2 == 1 and left > right) 0x1234_5678 else 0xcccc_cccc;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 8 ..][0..4], .little));
            try std.testing.expectEqual(@as(u32, if (lane == 0) 0xffff_ffff else 0), std.mem.readInt(u32, output[lane * 8 + 4 ..][0..4], .little));
        }
    };
    std.debug.print("u64 greater CMPX passed: both encodings, high-word ordering, equality, literal/SGPR inputs, inactive lanes and preserved VCC at 64/256 lanes\n", .{});
}

fn runImageScratchProbe(allocator: std.mem.Allocator) !void {
    const Memory = SizedGuestMemory(24 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 8), vop1(1, 1, 9), vop1(1, 2, 10),
        0xf020_0108, 0x0000_0200, // write one RGBA8_UINT pixel through T#s0
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 11 << 1);
    var descriptors = [_][8]u32{
        imageDescriptorWords(0x40000, 257, 129),
        imageDescriptorWords(0x100000, 385, 97),
        // Exceed the parallel fingerprint threshold on both staging and
        // writeback; cache digests must agree when worker counts change.
        imageDescriptorWords(0x400000, 2049, 1025),
    };
    descriptors[1][3] |= @as(u32, @intFromEnum(gpu.resources.TileMode.render_target)) << 20;
    const previous_participants = gpu.parallel_copy.guest_copy_pool.participants.load(.acquire);
    defer gpu.parallel_copy.guest_copy_pool.participants.store(previous_participants, .release);
    for ([_]bool{ false, true, true, false, true }, 0..) |enabled, pass| {
        gpu.parallel_copy.guest_copy_pool.participants.store(if (pass % 2 == 0) 4 else 1, .release);
        renderer.image_scratch.enabled = enabled;
        for (descriptors, 0..) |words, index| {
            const descriptor = try gpu.resources.decodeImageDescriptor(&words);
            const texture = try gpu.TextureLayout.fromImage(descriptor);
            const view = try texture.subresource(0, 0, 1);
            const address: usize = @intCast(descriptor.address);
            const size: usize = @intCast(texture.required_source_bytes);
            const sentinel: u8 = @intCast(50 + pass * 13 + index);
            @memset(guest.bytes[address..][0..size], sentinel);
            for (words, 0..) |word, component| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(component)), word);
            const x: u32 = if (pass % 2 == 0) descriptor.width - 1 else 0;
            const y: u32 = if (pass % 2 == 0) descriptor.height - 1 else 0;
            const value: u8 = @intCast(171 + pass + index);
            try state.writeRegister(.shader, compute.userDataBase() + 8, x);
            try state.writeRegister(.shader, compute.userDataBase() + 9, y);
            try state.writeRegister(.shader, compute.userDataBase() + 10, value);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            if (pass == 2) {
                const Failure = struct {
                    fn write(_: ?*anyopaque, _: u64, _: []const u8) bool {
                        return false;
                    }
                };
                renderer.guest_memory.?.write = Failure.write;
                try std.testing.expectError(error.GuestMemoryWriteFailed, renderer.flushPendingGuestWrites());
                renderer.guest_memory.?.write = Memory.write;
            }
            try renderer.flushPendingGuestWrites();
            const pixel: usize = @intCast(try view.sourceByteOffset(x, y, 0, 0));
            try std.testing.expectEqualSlices(u8, &.{ value, 0, 0, 0 }, guest.bytes[address + pixel ..][0..4]);
            // Every other logical pixel and all tiled/row padding must survive
            // pooling, CPU updates, partial GPU writes and callback failures.
            try std.testing.expect(std.mem.allEqual(u8, guest.bytes[address..][0..pixel], sentinel));
            try std.testing.expect(std.mem.allEqual(u8, guest.bytes[address + pixel + 4 ..][0 .. size - pixel - 4], sentinel));
            if (index == 2) {
                gpu.parallel_copy.guest_copy_pool.participants.store(if (pass % 2 == 0) 1 else 4, .release);
                const uploaded = renderer.frame_profile.texture_upload_bytes;
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                // Publishing a partial write and switching hash workers must
                // still reuse the image when the guest bytes did not change.
                try std.testing.expectEqual(uploaded, renderer.frame_profile.texture_upload_bytes);
                try renderer.flushPendingGuestWrites();
            }
        }
    }
    try std.testing.expect(renderer.image_scratch.entries[0].len != 0);
    std.debug.print("image scratch passed: alternating pooled/unpooled extents, linear/RB+ padding, native updates, partial GPU writes and failed-write retry\n", .{});
}

fn runSampledDccClearProbe(allocator: std.mem.Allocator) !void {
    const Memory = SizedGuestMemory(2 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 255), 0x3e80_0000, vop1(1, 1, 255), 0x3f40_0000,
        0xf09c_0f0a, 0x0040_0200, 1, // Sample RGBA into v2:v5.
        0xe078_0000, 0x8003_0200, 0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    const source = 0x20000;
    const metadata = 0x120000;
    for ([_]u16{ 56, 71 }) |format| {
        var words = sampledImageDescriptorWords(source, 256, 128);
        words[1] = (words[1] & ~@as(u32, 0x1ff00000)) | (@as(u32, format) << 20);
        words[3] |= @as(u32, @intFromEnum(gpu.resources.TileMode.render_target)) << 20;
        words[7] = metadata >> 16;
        const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&words));
        const surface_bytes: usize = @intCast(texture.required_source_bytes);
        const key_bytes = std.math.divCeil(usize, surface_bytes, 256) catch unreachable;
        // The unchanged base contains real texels different from every clear.
        if (format == 56) @memset(guest.bytes[source..][0..surface_bytes], 64) else {
            var offset: usize = 0;
            while (offset < surface_bytes) : (offset += 2)
                std.mem.writeInt(u16, guest.bytes[source + offset ..][0..2], 0x3400, .little);
        }
        for ([_]bool{ true, false }) |alpha_msb| {
            words[6] = (1 << 21) | (@as(u32, @intFromBool(alpha_msb)) << 22) | (((metadata >> 8) & 255) << 24);
            const userdata = words ++ [_]u32{ 0, 0, 0, 0, 0x10000, 16 << 16, 1, 0 };
            for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
            for ([_]u8{ 0x40, 0x80, 0xc0, 0x00, 0x40, 0xff, 0x20 }) |key| {
                @memset(guest.bytes[metadata..][0..key_bytes], key);
                const before_upload = renderer.frame_profile.texture_upload_bytes;
                const before_clear = renderer.sampled_native_clear_count;
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                if (key != 0xff and key != 0x20) {
                    try std.testing.expectEqual(before_upload, renderer.frame_profile.texture_upload_bytes);
                    try std.testing.expectEqual(before_clear + 1, renderer.sampled_native_clear_count);
                }
                var output: [16]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x10000, &output);
                for (0..4) |channel| {
                    const expected: f32 = if (key == 0xff or key == 0x20)
                        (if (format == 56) 64.0 / 255.0 else 0.25)
                    else if (key & @as(u8, if (channel == (if (alpha_msb) @as(usize, 3) else 0)) 0x40 else 0x80) != 0) 1 else 0;
                    std.testing.expectApproxEqAbs(expected, @as(f32, @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little))), 0.00001) catch |err| {
                        std.debug.print("DCC sample mismatch format={d} alpha_msb={any} key=0x{x} channel={d}\n", .{ format, alpha_msb, key, channel });
                        return err;
                    };
                }
                const uploaded = renderer.frame_profile.texture_upload_bytes;
                // A fixed clear is defined entirely by metadata. Changing the
                // hidden base pixels must neither affect it nor upload again.
                const fixed_clear = key != 0xff and key != 0x20;
                if (fixed_clear) guest.bytes[source] ^= 1;
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                if (fixed_clear) guest.bytes[source] ^= 1;
                try std.testing.expectEqual(uploaded, renderer.frame_profile.texture_upload_bytes);
            }
        }
    }
    std.debug.print("sampled DCC clears passed: RGBA8/RGBA16F fixed clears, alpha placement, metadata-only updates, cache hits and raw fallback\n", .{});
}

fn runSampledViewReuseProbe(allocator: std.mem.Allocator) !void {
    try runSampledViewReuseCase(allocator, false, false);
    try runSampledViewReuseCase(allocator, true, false);
}

fn runSampledCacheBudgetProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |timeline| {
        try runSampledCacheBudgetCase(allocator, .one_byte, timeline);
        try runSampledCacheBudgetCase(allocator, .bounded_sync, timeline);
        try runSampledCacheBudgetCase(allocator, .bounded_async, timeline);
        try runSampledCacheBudgetCase(allocator, .replace_sync, timeline);
        try runSampledCacheBudgetCase(allocator, .replace_reuse, timeline);
        try runSampledCacheBudgetCase(allocator, .bounded_reuse, timeline);
        try runSampledCacheBudgetCase(allocator, .bounded_reuse_revision, timeline);
        try runSampledCacheBudgetCase(allocator, .bounded_reuse_mismatch, timeline);
    }
}

const SampledAllocationFailure = struct {
    const vk = vulkan.api;
    var allocate: vk.PfnAllocateMemory = undefined;
    var free: vk.PfnFreeMemory = undefined;
    var local_types: u32 = 0;
    var armed: bool = false;
    var successful_allocations: usize = 0;
    var failures: usize = 0;
    var release_memory: vk.DeviceMemory = 0;

    fn allocateMemory(device: vk.Device, info: *const vk.MemoryAllocateInfo, callbacks: ?*const anyopaque, memory: *vk.DeviceMemory) callconv(vk.call) vk.Result {
        if (armed and local_types & (@as(u32, 1) << @intCast(info.memory_type_index)) != 0) {
            if (successful_allocations == 0) {
                failures += 1;
                return vk.error_out_of_device_memory;
            }
            successful_allocations -= 1;
        }
        return allocate(device, info, callbacks, memory);
    }

    fn freeMemory(device: vk.Device, memory: vk.DeviceMemory, callbacks: ?*const anyopaque) callconv(vk.call) void {
        free(device, memory, callbacks);
        if (memory == release_memory) armed = false;
    }
};

fn runPipelineWarmupProbe(allocator: std.mem.Allocator, directory: []const u8, workers: usize, adaptive: bool) !void {
    const Observer = struct {
        const vk = vulkan.api;
        var original: vk.PfnCreateComputePipelines = undefined;
        var destroy: vk.PfnDestroyPipeline = undefined;
        var active = std.atomic.Value(u32).init(0);
        var peak = std.atomic.Value(u32).init(0);
        var live_pipelines = std.atomic.Value(u32).init(0);
        fn create(device: vk.Device, cache: vk.PipelineCache, count: u32, infos: [*]const vk.ComputePipelineCreateInfo, callbacks: ?*const anyopaque, pipelines: [*]vk.Pipeline) callconv(vk.call) vk.Result {
            const current = active.fetchAdd(1, .acq_rel) + 1;
            defer _ = active.fetchSub(1, .release);
            _ = peak.fetchMax(current, .monotonic);
            const result = original(device, cache, count, infos, callbacks, pipelines);
            for (pipelines[0..count]) |pipeline| if (pipeline != 0) {
                _ = live_pipelines.fetchAdd(1, .monotonic);
            };
            return result;
        }
        fn destroyPipeline(device: vk.Device, pipeline: vk.Pipeline, callbacks: ?*const anyopaque) callconv(vk.call) void {
            destroy(device, pipeline, callbacks);
            if (pipeline != 0) _ = live_pipelines.fetchSub(1, .monotonic);
        }
    };
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_async_pipeline_compilation = true,
        .pipeline_compiler_workers = workers,
        .adaptive_compiler_workers = adaptive,
        .compute_warmup_directory = directory,
    });
    defer renderer.deinit();
    Observer.original = renderer.device_functions.create_compute_pipelines;
    Observer.destroy = renderer.device_functions.destroy_pipeline;
    Observer.active.store(0, .release);
    Observer.peak.store(0, .release);
    Observer.live_pipelines.store(0, .release);
    renderer.device_functions.create_compute_pipelines = Observer.create;
    renderer.device_functions.destroy_pipeline = Observer.destroyPipeline;
    // Keep the observer installed until every worker has left the driver call.
    defer {
        renderer.pipeline_compile_queue.waitIdle();
        renderer.device_functions.create_compute_pipelines = Observer.original;
        renderer.device_functions.destroy_pipeline = Observer.destroy;
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    const start = std.Io.Clock.awake.now(io).nanoseconds;
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    renderer.pipeline_compile_queue.waitIdle();
    const elapsed = std.Io.Clock.awake.now(io).nanoseconds - start;
    const warmup = renderer.compute_warmup orelse return error.WarmupUnavailable;
    try std.testing.expect(warmup.jobs.items.len >= 2);
    try std.testing.expectEqual(@as(u32, @intCast(warmup.jobs.items.len)), warmup.warmed.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), warmup.failed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), renderer.compute_pipelines.items.len);
    try std.testing.expectEqual(@as(u32, 0), Observer.live_pipelines.load(.acquire));
    try std.testing.expect(Observer.peak.load(.acquire) <= workers);
    if (workers > 1 and !adaptive) try std.testing.expect(Observer.peak.load(.acquire) > 1);
    std.debug.print("pipeline warmup passed: jobs={d} workers={d} adaptive={any} concurrent_driver_calls={d} elapsed_ms={d} retained_pipelines=0\n", .{
        warmup.jobs.items.len, workers, adaptive, Observer.peak.load(.acquire), @divTrunc(elapsed, std.time.ns_per_ms),
    });
}

fn runSampledAllocationPressureProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |timeline| {
        try runSampledCacheBudgetCase(allocator, .allocation_pressure, timeline);
        try runSampledCacheBudgetCase(allocator, .allocation_pinned, timeline);
    }
}

fn runSampledCacheBudgetCase(allocator: std.mem.Allocator, mode: enum { one_byte, bounded_sync, bounded_async, replace_sync, replace_reuse, bounded_reuse, bounded_reuse_revision, bounded_reuse_mismatch, allocation_pressure, allocation_pinned }, timeline: bool) !void {
    const pressure = mode == .allocation_pressure or mode == .allocation_pinned;
    const reuse = mode == .bounded_reuse or mode == .bounded_reuse_revision or mode == .bounded_reuse_mismatch or mode == .replace_reuse;
    const bounded_case = mode == .bounded_sync or mode == .bounded_async or (reuse and mode != .replace_reuse);
    const previous_reuse = vulkan.backend.sampled_backing_reuse;
    defer vulkan.backend.sampled_backing_reuse = previous_reuse;
    vulkan.backend.sampled_backing_reuse = reuse;
    const deferred_retirement = mode == .bounded_async;
    const replace_contents = mode == .replace_sync or mode == .replace_reuse;
    const previous_slack = vulkan.backend.sampled_retirement_slack_bytes;
    defer vulkan.backend.sampled_retirement_slack_bytes = previous_slack;
    vulkan.backend.sampled_retirement_slack_bytes = if (deferred_retirement) 64 * 1024 * 1024 else 0;
    const Memory = SizedGuestMemory(512 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{ .defer_small_storage_writes = true, .enable_timeline_scheduler = timeline, .enable_async_pipeline_compilation = timeline, .enable_canonical_image_aliases = mode == .bounded_reuse_revision });
    defer renderer.deinit();
    if (pressure) {
        SampledAllocationFailure.allocate = renderer.device_functions.allocate_memory;
        SampledAllocationFailure.free = renderer.device_functions.free_memory;
        SampledAllocationFailure.local_types = 0;
        SampledAllocationFailure.armed = false;
        SampledAllocationFailure.failures = 0;
        SampledAllocationFailure.release_memory = 0;
        for (renderer.memory_properties.memory_types[0..renderer.memory_properties.memory_type_count], 0..) |memory_type, i| {
            if (memory_type.property_flags & vulkan.api.memory_property_device_local_bit != 0)
                SampledAllocationFailure.local_types |= @as(u32, 1) << @intCast(i);
        }
        renderer.device_functions.allocate_memory = SampledAllocationFailure.allocateMemory;
        renderer.device_functions.free_memory = SampledAllocationFailure.freeMemory;
    }
    defer if (pressure) {
        renderer.device_functions.allocate_memory = SampledAllocationFailure.allocate;
        renderer.device_functions.free_memory = SampledAllocationFailure.free;
    };
    const Context = struct {
        guest: *Memory,
        renderer: *vulkan.Renderer,
        advance_at: u64 = 0,
        advances: usize = 0,
        spill_at: u64 = 0,
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.advance_at != 0 and address <= self.advance_at and self.advance_at - address < bytes.len) {
                self.renderer.frame_sequence += 1;
                self.advance_at = 0;
                self.advances += 1;
            }
            if (self.spill_at != 0 and address <= self.spill_at and self.spill_at - address < bytes.len) {
                self.renderer.draw_upload_offset = 256 * 1024 * 1024 - 8;
                self.spill_at = 0;
            }
            return Memory.read(self.guest, address, bytes);
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return Memory.write(self.guest, address, bytes);
        }
    };
    var context = Context{ .guest = guest, .renderer = &renderer };
    const backend = renderer.dcbBackend(.{ .context = &context, .read = Context.read, .write = Context.write });
    // Two images prepared by one dispatch must survive even a one-byte soft
    // budget. Advancing the publication counter between them is not a batch end.
    renderer.sampled_image_cache_budget_bytes = if (replace_contents or pressure) 1024 * 1024 else 1;
    const store_a = mubuf(0x1e, 0, 2, 0, 20);
    const store_b = mubuf(0x1e, 16, 6, 0, 20);
    const code = [_]u32{
        vop1(1, 0, 240),                 vop1(1, 1, 240),
        0xf09c_0f0a,                     0x0080_0200,
        1,                               0xf09c_0f0a,
        0x0082_0600,                     1,
        store_a[0] & ~@as(u32, 1 << 13), store_a[1],
        store_b[0] & ~@as(u32, 1 << 13), store_b[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 24 << 1);
    const rounds: usize = if (bounded_case) 12 else 3;
    for (0..rounds) |round| {
        const source: u32 = @intCast(0x20000 + (if (replace_contents) @as(usize, 0) else if (mode == .bounded_reuse_revision) round % 8 else round) * 0x200);
        // Force a spill while the first texture of this batch is prepared.
        // Both its ring bytes and earlier sampled revisions must survive.
        if (mode == .replace_reuse and round == 1) context.spill_at = source + 0x100;
        guest.word(source, 0xff60_4020 + @as(u32, @intCast(round)));
        guest.word(source + 0x100, 0xffc0_a080 + @as(u32, @intCast(round)));
        const width: u16 = if (mode == .bounded_reuse_mismatch and round >= 8) 2 else 1;
        if (width == 2) {
            guest.word(source + 4, 0xff60_4020 + @as(u32, @intCast(round)));
            guest.word(source + 0x104, 0xffc0_a080 + @as(u32, @intCast(round)));
        }
        if (replace_contents or (mode == .bounded_reuse_revision and round >= 8)) {
            const first = guest.bytes[source..][0..4].*;
            const second = guest.bytes[source + 0x100 ..][0..4].*;
            try std.testing.expect(backend.vtable.write(backend.context, source, &first));
            try std.testing.expect(backend.vtable.write(backend.context, source + 0x100, &second));
        }
        context.advance_at = source + 0x100;
        const source_epoch = renderer.image_aliases.generationForRange(.{ .address = source, .size = 4 });
        const userdata = sampledImageDescriptorWords(source, width, 1) ++
            sampledImageDescriptorWords(source + 0x100, width, 1) ++ [_]u32{ 0, 0, 0, 0, @intCast(0x10000 + round * 0x100), 0, 32, 0 };
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        if (mode == .allocation_pressure and round == 2) {
            // Advance the recovery deadline without sleeping. The allocation
            // failure must have scheduled it, and a later allocation must grow
            // the soft budget without discarding the protected descriptors.
            try std.testing.expect(renderer.sampled_image_budget_recovery.next_recovery_ns != 0);
            renderer.sampled_image_budget_recovery.next_recovery_ns = 1;
        }
        if ((mode == .allocation_pressure and round == 1) or (mode == .allocation_pinned and round == 0)) {
            // Fail the second image after the first has been selected for this
            // dispatch. Only freeing an actual older backing ends pressure.
            // With no older image, failure must preserve the prepared first one.
            SampledAllocationFailure.release_memory = if (mode == .allocation_pressure) renderer.sampled_image_cache.items[0].image.memory else 0;
            SampledAllocationFailure.successful_allocations = 1;
            SampledAllocationFailure.armed = true;
            if (mode == .allocation_pinned) {
                try std.testing.expectError(error.MemoryAllocationFailed, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
                try std.testing.expectEqual(@as(usize, 1), renderer.sampled_image_cache.items.len);
                try std.testing.expectEqual(renderer.sampled_image_batch, renderer.sampled_image_cache.items[0].last_used_batch);
                try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.texture_evictions);
                SampledAllocationFailure.armed = false;
            }
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        if (mode == .allocation_pressure and round == 2) {
            try std.testing.expect(renderer.sampled_image_cache_budget_bytes > 1024 * 1024);
            try std.testing.expect(renderer.sampled_image_cache_budget_bytes <= renderer.sampled_image_cache_configured_budget_bytes);
        }
        if (mode == .bounded_reuse_revision and round >= 8) {
            try std.testing.expect(source_epoch != 0);
            try std.testing.expectEqual(source_epoch, renderer.image_aliases.generationForRange(.{ .address = source, .size = 4 }));
        }
        const expected_images: usize = if (pressure)
            (round + 1) * 2 - (if (mode == .allocation_pressure and round >= 1) @as(usize, 2) else 0)
        else if (bounded_case)
            @min((round + 1) * 2, 16)
        else
            2;
        try std.testing.expectEqual(expected_images, renderer.sampled_image_cache.items.len);
        var total: u64 = 0;
        for (renderer.sampled_image_cache.items) |entry| {
            try std.testing.expect(entry.image.allocation_bytes != 0);
            total += entry.image.allocation_bytes;
            if (entry.guest_address == source or entry.guest_address == source + 0x100) try std.testing.expectEqual(renderer.sampled_image_batch, entry.last_used_batch);
        }
        try std.testing.expectEqual(total, renderer.sampled_image_cache_bytes);
        try std.testing.expectEqual(total, renderer.sampled_image_device_bytes);
        try std.testing.expect(renderer.recording_command_buffer != null or renderer.pending_command_buffers.items.len != 0);
        // Size both comparison cases from real allocation requirements: sixteen
        // resident images plus at most two retired images awaiting consumers.
        if (bounded_case and round == 0) renderer.sampled_image_cache_budget_bytes = total * 8;
        if (!replace_contents) try std.testing.expect(renderer.pending_sampled_image_bytes <= renderer.sampled_image_cache_budget_bytes / 8);
        if (reuse) {
            // Queue an alternate view before its backing is recycled. Both
            // views must retain their original texels for earlier consumers.
            var swapped = userdata;
            for ([_]usize{ 3, 11 }) |word| swapped[word] = (swapped[word] & ~@as(u32, 0xfff)) | 6 | (5 << 3) | (4 << 6) | (7 << 9);
            swapped[20] = @intCast(0x14000 + round * 0x100);
            for (swapped, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try std.testing.expectEqual(@as(u64, (round + 1) * 2), renderer.sampled_image_uploads);
            try std.testing.expect(renderer.resident_image_views.items.len >= 2);
        }
    }
    try std.testing.expectEqual(rounds, context.advances);
    try std.testing.expectEqual(@as(u64, if (mode == .allocation_pressure) 2 else if (mode == .allocation_pinned or replace_contents or mode == .bounded_reuse_revision) 0 else if (bounded_case) 8 else 4), renderer.frame_profile.texture_evictions);
    if (pressure) try std.testing.expect(SampledAllocationFailure.failures != 0);
    // Updating texture contents below the budget never forced retirement waits
    // in the baseline, even when the old images still have queued consumers.
    if (replace_contents) try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.sampled_retire_wait_calls);
    if (deferred_retirement) try std.testing.expect(renderer.frame_profile.sampled_retire_wait_calls < renderer.frame_profile.texture_evictions);
    if (reuse) {
        try std.testing.expectEqual(@as(u64, if (mode == .bounded_reuse_mismatch) 0 else if (mode == .replace_reuse) 4 else 8), renderer.frame_profile.sampled_backing_reuses);
        try std.testing.expectEqual(@as(u64, if (mode == .bounded_reuse_mismatch) 24 else if (mode == .replace_reuse) 2 else 16), renderer.frame_profile.sampled_allocate_calls);
        try std.testing.expectEqual(@as(u64, if (mode == .bounded_reuse_mismatch) 8 else 0), renderer.frame_profile.sampled_retire_wait_calls);
        if (mode == .replace_reuse) try std.testing.expect(renderer.frame_profile.draw_upload_spills != 0);
    }
    for (0..rounds) |round| {
        var output: [32]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000 + round * 0x100, &output);
        for (0..8) |component| {
            const channel = component % 4;
            const expected: f32 = if (channel == 3) 1 else @as(f32, @floatFromInt(
                (if (component < 4) @as(usize, 32) else 128) + channel * 32 + (if (channel == 0) round else 0),
            )) / 255.0;
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[component * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.0001);
        }
        if (reuse) {
            var swapped: [32]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x14000 + round * 0x100, &swapped);
            for (0..8) |component| {
                const channel = component % 4;
                const original = component / 4 * 4 + (if (channel == 3) @as(usize, 3) else 2 - channel);
                try std.testing.expectEqualSlices(u8, output[original * 4 ..][0..4], swapped[component * 4 ..][0..4]);
            }
        }
    }
    try std.testing.expectEqual(@as(u64, 0), renderer.pending_sampled_image_bytes);
    std.debug.print("sampled cache budget passed: mode={s} timeline={any}, queued consumers, batch protection, exact allocation accounting, evictions={d} retirement waits={d} backing reuses={d}\n", .{ @tagName(mode), timeline, renderer.frame_profile.texture_evictions, renderer.frame_profile.sampled_retire_wait_calls, renderer.frame_profile.sampled_backing_reuses });
}

fn runSampledViewReuseCase(allocator: std.mem.Allocator, canonical_aliases: bool, nonlocal: bool) !void {
    const Memory = SizedGuestMemory(2 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_canonical_image_aliases = canonical_aliases, .prefer_nonlocal_sampled_images = nonlocal, .sampled_image_device_budget_bytes = 0 });
    defer renderer.deinit();
    const backend = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 255), 0x3e80_0000, vop1(1, 1, 255), 0x3f40_0000,
        0xf09c_0f0a,     0x0040_0200, 1,               0xe078_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    for ([_]u16{ 56, 169, 173 }, 0..) |format, format_index| {
        const source: u32 = @intCast(0x20000 + format_index * 0x40000);
        var words = sampledImageDescriptorWords(source, 32, 32);
        words[1] = (words[1] & ~@as(u32, 0x1ff00000)) | (@as(u32, format) << 20);
        words[3] |= (2 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
        words[5] = 2 << 4;
        const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&words));
        for (0..2) |revision| {
            // Distinct mip colours expose views accidentally restricted to LOD 0.
            for (0..3) |lod| {
                const view = try texture.subresource(@intCast(lod), 0, 1);
                const extent: u32 = @as(u32, 32) >> @as(u5, @intCast(lod));
                const elements = if (format == 56) extent else extent / 4;
                for (0..elements) |y| for (0..elements) |x| {
                    const offset: usize = source + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0)));
                    if (format == 56) {
                        @memcpy(guest.bytes[offset..][0..4], &[_]u8{ @intCast(32 + revision * 32 + lod * 32), 128, 192, 255 });
                    } else {
                        const color_offset = offset + @as(usize, if (format == 173) 8 else 0);
                        if (format == 173) @memcpy(guest.bytes[offset..][0..8], &[_]u8{ 255, 255, 0, 0, 0, 0, 0, 0 });
                        const rgb565: u16 = (@as(u16, @intCast(4 + revision * 4 + lod * 4)) << 11) | (32 << 5) | 24;
                        std.mem.writeInt(u16, guest.bytes[color_offset..][0..2], rgb565, .little);
                        std.mem.writeInt(u16, guest.bytes[color_offset + 2 ..][0..2], rgb565, .little);
                        @memset(guest.bytes[color_offset + 4 ..][0..4], 0);
                    }
                };
            }
            const authored = try allocator.dupe(u8, guest.bytes[source..][0..@intCast(texture.required_source_bytes)]);
            defer allocator.free(authored);
            try std.testing.expect(backend.vtable.write(backend.context, source, authored));
            const before_uploads = renderer.sampled_image_uploads;
            for (0..8) |variant| {
                var image = words;
                const srgb = variant % 3 != 0;
                const swap = variant >= 3;
                const lod: u32 = if (variant >= 6) 2 else 0;
                if (variant % 3 == 2) image[1] = (image[1] & ~@as(u32, 0x1ff00000)) | (@as(u32, if (format == 56) 130 else format + 1) << 20);
                if (swap) image[3] = (image[3] & ~@as(u32, 0xfff)) | 6 | (5 << 3) | (4 << 6) | (7 << 9);
                const sampler = [_]u32{ if (variant % 3 == 1) 1 << 20 else 0, (lod * 256) | ((lod * 256) << 12), 0, 0 };
                const userdata = image ++ sampler ++ [_]u32{ 0x10000, 16 << 16, 1, 0 };
                for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                var output: [16]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x10000, &output);
                const r: f32 = if (format == 56) @as(f32, @floatFromInt(32 + revision * 32 + lod * 32)) / 255.0 else @as(f32, @floatFromInt(4 + revision * 4 + lod * 4)) / 31.0;
                const rgb: [3]f32 = if (format == 56) .{ r, 128.0 / 255.0, 192.0 / 255.0 } else .{ r, 32.0 / 63.0, 24.0 / 31.0 };
                for (0..4) |channel| {
                    var expected: f32 = if (channel == 3) 1 else rgb[if (swap) 2 - channel else channel];
                    if (srgb and channel != 3) expected = if (expected <= 0.04045) expected / 12.92 else std.math.pow(f32, (expected + 0.055) / 1.055, 2.4);
                    const actual: f32 = @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little));
                    std.testing.expectApproxEqAbs(expected, actual, 0.008) catch |err| {
                        std.debug.print("sampled view mismatch format={d} revision={d} variant={d} channel={d}\n", .{ format, revision, variant, channel });
                        std.debug.print("source head={any} bytes={d} uploads={d}->{d} probes={d}\n", .{ guest.bytes[source..][0..8].*, texture.required_source_bytes, before_uploads, renderer.sampled_image_uploads, renderer.texture_probe_count });
                        for (renderer.sampled_image_cache.items) |cached| std.debug.print("cached @0x{x} hash={x} generation={d}\n", .{ cached.guest_address, cached.content_hash, cached.source_generation });
                        return err;
                    };
                }
                try std.testing.expectEqual(before_uploads + 1, renderer.sampled_image_uploads);
                try std.testing.expectEqual(format_index + 1, renderer.sampled_image_cache.items.len);
            }
        }
    }
    var total_bytes: u64 = 0;
    var local_bytes: u64 = 0;
    for (renderer.sampled_image_cache.items) |entry| {
        total_bytes += entry.image.allocation_bytes;
        if (entry.image.device_local) local_bytes += entry.image.allocation_bytes;
        const heap = renderer.memory_properties.memory_heaps[entry.image.memory_heap_index];
        try std.testing.expectEqual(entry.image.device_local, heap.flags & vulkan.api.memory_heap_device_local_bit != 0);
    }
    try std.testing.expectEqual(total_bytes, renderer.sampled_image_cache_bytes);
    try std.testing.expectEqual(local_bytes, renderer.sampled_image_device_bytes);
    if (!nonlocal) try std.testing.expectEqual(total_bytes, local_bytes);
    if (nonlocal and renderer.sampled_nonlocal_allocations != 0) try std.testing.expectEqual(@as(u64, 0), local_bytes);
    if (nonlocal) std.debug.print("nonlocal sampled allocations={d}; unsupported heaps use device fallback\n", .{renderer.sampled_nonlocal_allocations});
    std.debug.print("sampled view reuse passed: RGBA8/BC1/BC3 linear/sRGB, channel swizzles, mip selection, CPU updates and one allocation per source\n", .{});
}

fn runResidentMipChainProbe(allocator: std.mem.Allocator) !void {
    const previous = vulkan.backend.assemble_resident_mip_chains;
    vulkan.backend.assemble_resident_mip_chains = true;
    defer vulkan.backend.assemble_resident_mip_chains = previous;
    for ([_]bool{ false, true }) |volume| for ([_]bool{ false, true }) |tracked| for ([_]u32{ 16, 17 }) |extent| {
        var phase: []const u8 = "GPU revisions";
        errdefer std.debug.print("resident mip probe failed: volume={any} tracked={any} extent={d} phase={s}\n", .{ volume, tracked, extent, phase });
        const depth: u32 = if (volume) extent - 8 else 1;
        const Memory = SizedGuestMemory(2 * 1024 * 1024);
        const guest = try allocator.create(Memory);
        defer allocator.destroy(guest);
        guest.* = .{};
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        var memory = guest.interface();
        memory.fingerprint = Memory.fingerprint;
        if (tracked) {
            guest.watch_generation = 1;
            memory.track_gpu_read = Memory.track;
            memory.gpu_generation = Memory.generation;
        }
        const backend = renderer.dcbBackend(memory);
        const store_2d = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128),
            vop1(1, 2, 8),   vop1(1, 3, 9),
            vop1(1, 4, 10),  vop1(1, 5, 11),
            0xf020_0f08,     0x0000_0200,
            0xbf81_0000,
        };
        const sample_2d = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128),
            0xf09c_0f0a,     0x0040_0200,
            1,               0xe078_0000,
            0x8003_0200,     0xbf81_0000,
        };
        // Write and sample the final Vulkan-visible Z slice of each mip.
        // A copy that accidentally keeps depth=1 must fail this probe.
        const store_3d = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 12),
            vop1(1, 4, 8),   vop1(1, 5, 9),   vop1(1, 6, 10),
            vop1(1, 7, 11),  0xf020_0f10,     0x0000_0400,
            0xbf81_0000,
        };
        const sample_3d = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 16),
            0xf09c_0f12,     0x0040_0400,     0x0201,
            0xe078_0000,     0x8003_0400,     0xbf81_0000,
        };
        const store: []const u32 = if (volume) &store_3d else &store_2d;
        const sample: []const u32 = if (volume) &sample_3d else &sample_2d;
        for (store, 0..) |word, i| guest.word(0x100 + i * 4, word);
        for (sample, 0..) |word, i| guest.word(0x200 + i * 4, word);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        var chain = sampledImageDescriptorWords(0x20000, extent, extent);
        if (volume) {
            chain[3] = (chain[3] & 0x0fff_ffff) | 0xa000_0000;
            chain[4] = depth - 1;
        }
        chain[3] |= (2 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
        chain[5] = 2 << 4;
        const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&chain));
        var colors = [_][4]f32{ .{ 0.25, 0.5, 0.75, 1 }, .{ 0.5, 0.75, 0.25, 1 }, .{ 0.75, 0.25, 0.5, 1 } };
        const frame = renderer.frame_sequence;
        var expected_samples: [24][4]f32 = undefined;
        var backing_images: [2]?u64 = @splat(null);
        for (0..2) |revision| {
            // Rewrite only mip 1 on the second pass, within the SAME frame.
            // A frame-number cache key would keep its old red component.
            if (revision == 1) colors[1][0] = 1;
            for (0..3) |lod| {
                if (revision == 1 and lod != 1) continue;
                var image = chain;
                image[3] = (image[3] & ~@as(u32, 0xff000)) | (@as(u32, @intCast(lod)) << 12) | (@as(u32, @intCast(lod)) << 16);
                try state.writeRegister(.shader, compute.programRegisterBase(), 1);
                try state.writeRegister(.shader, 0x213, (if (volume) @as(u32, 13) else 12) << 1);
                for (image, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                for (colors[lod], 0..) |value, channel| try state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(channel)), @bitCast(value));
                if (volume) try state.writeRegister(.shader, compute.userDataBase() + 12, @max(depth >> @as(u5, @intCast(lod)), 1) - 1);
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            }
            // Producing the next mip must not publish earlier disjoint mips,
            // including the small views packed into one shared swizzle block.
            try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_image_readbacks);
            const uploads = renderer.sampled_image_uploads;
            const published = try allocator.dupe(u8, guest.bytes[0x20000..][0..@intCast(texture.required_source_bytes)]);
            defer allocator.free(published);
            for (0..3) |lod| for (0..4) |variant| {
                var image = chain;
                const swap = variant % 2 != 0;
                const srgb = variant >= 2;
                if (swap) image[3] = (image[3] & ~@as(u32, 0xfff)) | 6 | (5 << 3) | (4 << 6) | (7 << 9);
                const sampler = [_]u32{ if (srgb) 1 << 20 else 0, @as(u32, @intCast(lod * 256)) | (@as(u32, @intCast(lod * 256)) << 12), 0, 0 };
                const sample_index = revision * 12 + lod * 4 + variant;
                const output_address: u32 = @intCast(0x10000 + sample_index * 256);
                const userdata = image ++ sampler ++ [_]u32{ output_address, 16 << 16, 1, 0 };
                try state.writeRegister(.shader, compute.programRegisterBase(), 2);
                try state.writeRegister(.shader, 0x213, (if (volume) @as(u32, 17) else 16) << 1);
                for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                if (volume) {
                    const mip_depth: f32 = @floatFromInt(@max(depth >> @as(u5, @intCast(lod)), 1));
                    try state.writeRegister(.shader, compute.userDataBase() + 16, @bitCast(1.0 - 0.5 / mip_depth));
                }
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                for (0..4) |channel| {
                    var expected = colors[lod][if (swap and channel != 3) 2 - channel else channel];
                    if (srgb and channel != 3) expected = if (expected <= 0.04045) expected / 12.92 else std.math.pow(f32, (expected + 0.055) / 1.055, 2.4);
                    expected_samples[sample_index][channel] = expected;
                }
                try std.testing.expectEqual(uploads, renderer.sampled_image_uploads);
                const format: u32 = if (srgb) vulkan.api.format_r8g8b8a8_srgb else vulkan.api.format_r8g8b8a8_unorm;
                const handle = for (renderer.assembled_mip_chains.items) |cached| {
                    if (cached.image_format == format) break cached.image.handle;
                } else return error.ExpectedResidentMipChain;
                const original = &backing_images[@intFromBool(srgb)];
                if (original.*) |old| try std.testing.expectEqual(old, handle) else original.* = handle;
            };
            try std.testing.expectEqual(@as(usize, 2), renderer.assembled_mip_chains.items.len);
            try std.testing.expectEqualSlices(u8, published, guest.bytes[0x20000..][0..published.len]);
        }
        // Read only after both revisions have queued all their consumers.
        // Reusing the backing must preserve the first revision's samples.
        phase = "queued sample readback";
        for (expected_samples, 0..) |expected, index| {
            var output: [16]u8 = undefined;
            try std.testing.expect(backend.vtable.read(backend.context, 0x10000 + index * 256, &output));
            for (expected, 0..) |value, channel| try std.testing.expectApproxEqAbs(value, @as(f32, @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little))), 0.008);
        }
        try std.testing.expectEqual(@as(u64, 2), renderer.frame_profile.mip_chain_creates);
        try std.testing.expectEqual(@as(u64, 2), renderer.frame_profile.mip_chain_reuses);
        try std.testing.expectEqual(@as(u64, 8), renderer.frame_profile.mip_chain_level_copies);
        try std.testing.expectEqual(frame, renderer.frame_sequence);
        // CPU replacement of one packed-tail mip must not discard the newer
        // GPU output of its neighbours. Padding belongs to the guest too.
        const allocation = guest.bytes[0x20000..][0..@intCast(texture.required_source_bytes)];
        phase = "CPU mip edit";
        const texel_bytes = try allocator.alloc(u8, allocation.len);
        defer allocator.free(texel_bytes);
        @memset(texel_bytes, 0);
        for (0..3) |lod| {
            const view = try texture.subresource(@intCast(lod), 0, 1);
            for (0..view.depth_or_layers) |z| for (0..view.height) |y| for (0..view.width) |x| {
                const offset: usize = @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), @intCast(z), 0));
                @memset(texel_bytes[offset..][0..4], 1);
            };
        }
        // A volume's final allocation byte can be a live texel. Find padding
        // outside every mip and Z slice instead of assuming it is at the end.
        const padding = std.mem.indexOfScalar(u8, texel_bytes, 0) orelse return error.ExpectedGuestPadding;
        allocation[padding] = 0x5b;
        if (extent == 17) {
            const view = try texture.subresource(1, 0, 1);
            const offset: usize = @intCast(try view.sourceByteOffset(0, 0, @max(depth >> 1, 1) - 1, 0));
            @memset(allocation[offset..][0..4], 64);
            colors[1] = @splat(64.0 / 255.0);
        }
        guest.changed();
        if (tracked) {
            // Reproduce a tail mip whose previous GPU contents were discarded
            // by publication after a CPU replacement. Its Vulkan allocation
            // still exists, but generation zero must never be sampled as-is.
            const tail = try texture.subresource(2, 0, 1);
            const tail_offset: usize = @intCast(try tail.sourceByteOffset(0, 0, @max(depth >> 2, 1) - 1, 0));
            @memset(allocation[tail_offset..][0..4], 51);
            colors[2] = @splat(51.0 / 255.0);
            guest.changed();
            try renderer.probeCpuReplacedStorageMip(try gpu.resources.decodeImageDescriptor(&chain), 2);
            // Read the mixed CPU/GPU pyramid before publishing it. Only the
            // edited/invalidated mips may upload; neighbours keep GPU texels.
            const readbacks = renderer.frame_profile.storage_image_readbacks;
            const uploads = renderer.sampled_image_uploads;
            for (0..3) |lod| {
                const lod_fixed: u32 = @intCast(lod * 256);
                const userdata = chain ++ [_]u32{ 0, lod_fixed | (lod_fixed << 12), 0, 0, 0x10000, 16 << 16, 1, 0 };
                for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                if (volume) {
                    const mip_depth: f32 = @floatFromInt(@max(depth >> @as(u5, @intCast(lod)), 1));
                    try state.writeRegister(.shader, compute.userDataBase() + 16, @bitCast(1.0 - 0.5 / mip_depth));
                }
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                var output: [16]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x10000, &output);
                for (0..4) |channel| try std.testing.expectApproxEqAbs(colors[lod][channel], @as(f32, @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little))), 0.004);
            }
            try std.testing.expectEqual(readbacks, renderer.frame_profile.storage_image_readbacks);
            try std.testing.expectEqual(uploads, renderer.sampled_image_uploads);
            try std.testing.expectEqual(@as(u8, 0x5b), allocation[padding]);
        }
        const before_writes = guest.write_calls;
        phase = "mip publication";
        try renderer.probeStorageMipPublication(0x20000);
        try std.testing.expectEqual(before_writes + 1, guest.write_calls);
        try std.testing.expectEqual(@as(u8, 0x5b), allocation[padding]);
        try std.testing.expect(backend.vtable.release.?(backend.context, std.mem.zeroes(gpu.state.ReleaseMem)));
        try renderer.flushPendingGuestWrites();
        for (0..3) |lod| {
            const view = try texture.subresource(@intCast(lod), 0, 1);
            const z = @max(depth >> @as(u5, @intCast(lod)), 1) - 1;
            const offset: usize = 0x20000 + @as(usize, @intCast(try view.sourceByteOffset(0, 0, z, 0)));
            for (0..4) |channel| try std.testing.expectApproxEqAbs(colors[lod][channel], @as(f32, @floatFromInt(guest.bytes[offset + channel])) / 255.0, 0.004);
            const untouched: usize = 0x20000 + @as(usize, @intCast(try view.sourceByteOffset(1, 0, z, 0)));
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, guest.bytes[untouched..][0..4]);
        }
        // CPU allocation reuse without an explicit renderer write callback.
        // Reject the old resident chain and sample the newly authored bytes.
        phase = "CPU allocation reuse";
        @memset(guest.bytes[0x20000..][0..@intCast(texture.required_source_bytes)], 128);
        guest.changed();
        const userdata = chain ++ [_]u32{ 0, 0, 0, 0, 0x10000, 16 << 16, 1, 0 };
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for (0..4) |channel| try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), @as(f32, @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little))), 0.0001);
        try std.testing.expect(renderer.storage_cpu_invalidations != 0);
        if (volume and tracked and extent == 17) {
            phase = "cache pressure and queued consumers";
            // Two existing backings plus sixteen new volumes overflow the
            // cache twice. The first overflow's fresh entry must survive the
            // second; replacing slot zero repeatedly used to evict it while
            // retaining loading-screen pyramids indefinitely.
            const pyramid_stride = std.mem.alignForward(u64, texture.required_source_bytes, 0x1000);
            try std.testing.expect(0x40000 + 16 * pyramid_stride <= guest.bytes.len);
            for (0..16) |resource| {
                var pyramid = chain;
                pyramid[0] = @intCast((0x40000 + resource * pyramid_stride) >> 8);
                const color = [_]f32{ @as(f32, @floatFromInt(resource + 1)) / 32.0, 0.25, 0.5, 1 };
                for (0..3) |lod| {
                    var image = pyramid;
                    image[3] = (image[3] & ~@as(u32, 0xff000)) | (@as(u32, @intCast(lod)) << 12) | (@as(u32, @intCast(lod)) << 16);
                    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
                    try state.writeRegister(.shader, 0x213, 13 << 1);
                    for (image, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                    for (color, 0..) |value, channel| try state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(channel)), @bitCast(value));
                    try state.writeRegister(.shader, compute.userDataBase() + 12, @max(depth >> @as(u5, @intCast(lod)), 1) - 1);
                    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                }
                const output_address: u32 = @intCast(0x14000 + resource * 256);
                const values = pyramid ++ [_]u32{ 0, 0, 0, 0, output_address, 16 << 16, 1, 0 };
                try state.writeRegister(.shader, compute.programRegisterBase(), 2);
                try state.writeRegister(.shader, 0x213, 17 << 1);
                for (values, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                try state.writeRegister(.shader, compute.userDataBase() + 16, @bitCast(@as(f32, 1.0 - 0.5 / @as(f32, @floatFromInt(depth)))));
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            }
            try std.testing.expectEqual(@as(usize, 16), renderer.assembled_mip_chains.items.len);
            phase = "recent chain retention";
            const recent_address = 0x40000 + 14 * pyramid_stride;
            const retained = for (renderer.assembled_mip_chains.items) |cached| {
                if (cached.address == recent_address) break true;
            } else false;
            try std.testing.expect(retained);
            // Eviction must not invalidate the consumers recorded earlier.
            // Their color distinguishes every source; read them only now.
            phase = "evicted chain queued consumers";
            for (0..16) |resource| {
                try renderer.readbackGuestStorageBuffer(0x14000 + resource * 256, &output);
                const red: f32 = @as(f32, @floatFromInt(resource + 1)) / 32.0;
                try std.testing.expectApproxEqAbs(red, @as(f32, @bitCast(std.mem.readInt(u32, output[0..4], .little))), 0.004);
                try std.testing.expectApproxEqAbs(@as(f32, 0.25), @as(f32, @bitCast(std.mem.readInt(u32, output[4..8], .little))), 0.004);
            }
        }
    };
    std.debug.print("resident 2D/3D mip chains passed: GPU producers, same-frame updates, odd extents, LODs, sRGB/swizzles, cache reuse and CPU replacement\n", .{});
}

fn runSampledScratchProbe(allocator: std.mem.Allocator) !void {
    const Memory = SizedGuestMemory(8 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 255), 0x3e80_0000,
        vop1(1, 1, 255), 0x3f40_0000,
        0xf09c_010a,     0x0040_0200,
        1,               0xe070_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    var images = [_][8]u32{
        sampledImageDescriptorWords(0x200000, 257, 129),
        sampledImageDescriptorWords(0x200000, 385, 97),
        sampledImageDescriptorWords(0x200000, 512, 512),
    };
    images[1][3] |= @as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20;
    images[2][3] |= (3 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
    images[2][5] = 3 << 4;
    for ([_]bool{ false, true, true, false, true }, 0..) |enabled, pass| {
        renderer.image_scratch.enabled = enabled;
        for (images, 0..) |words, index| {
            const descriptor = try gpu.resources.decodeImageDescriptor(&words);
            const texture = try gpu.TextureLayout.fromImage(descriptor);
            const value: u8 = @intCast(30 + pass * 31 + index * 7);
            @memset(guest.bytes[0x200000..][0..@intCast(texture.required_source_bytes)], value);
            var userdata: [16]u32 = @splat(0);
            @memcpy(userdata[0..8], &words);
            @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 1, 0 });
            for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &output);
            try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(value)) / 255.0, @as(f32, @bitCast(std.mem.readInt(u32, &output, .little))), 0.00001);
            const uploaded = renderer.frame_profile.texture_upload_bytes;
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try std.testing.expectEqual(uploaded, renderer.frame_profile.texture_upload_bytes);
        }
    }
    try std.testing.expect(renderer.image_scratch.entries[0].len + renderer.image_scratch.entries[1].len >= 1024 * 1024);
    std.debug.print("sampled scratch passed: pooled/unpooled linear/tiled/mip uploads, changing sizes and CPU content, unchanged cache reuse\n", .{});
}

fn runZeroDepthSampleProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = SizedGuestMemory(262144){};
    const backend = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 255), 0x3f000000,
        vop1(1, 1, 255), 0x3f000000,
        0xf09c_010a, 0x0040_0200, 0x0000_0001, // Sample depth with s8 sampler.
        0xe070_0000, 0x8003_0200, 0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    for ([_]u16{ 7, 22 }) |format| {
        var image = sampledImageDescriptorWords(0x10000, 32, 32);
        image[1] = (image[1] & ~@as(u32, 0x1ff00000)) | (@as(u32, format) << 20);
        image[3] |= @as(u32, @intFromEnum(gpu.resources.TileMode.depth)) << 20;
        const view = try (try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image))).subresource(0, 0, 1);
        const userdata = image ++ [_]u32{ 0, 0, 0, 0, 0x8000, 4 << 16, 1, 0 };
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, @intCast(0x240 + index), word);
        for ([_]u32{ 0, 1, 0 }) |value| {
            @memset(guest.bytes[0x10000..0x30000], 0);
            for (0..32) |y| for (0..32) |x| {
                const offset: usize = 0x10000 + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0)));
                if (format == 7) {
                    std.mem.writeInt(u16, guest.bytes[offset..][0..2], if (value == 0) 0 else 65535, .little);
                } else guest.word(offset, if (value == 0) 0 else 0x3f800000);
            };
            // Publish the authored texture update through the renderer boundary.
            const authored = try allocator.dupe(u8, guest.bytes[0x10000..0x30000]);
            defer allocator.free(authored);
            try std.testing.expect(backend.vtable.write(backend.context, 0x10000, authored));
            guest.word(0x8000, 0xdeadbeef);
            const report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try std.testing.expect(report.spirv_words != 0);
            var output: [4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x8000, &output);
            try std.testing.expectEqual(@as(u32, if (value == 0) 0 else 0x3f800000), std.mem.readInt(u32, &output, .little));
        }
    }
    std.debug.print("zero depth samples passed: D16/D32 tiled uploads, zero/one/zero updates and cached views without resident attachments\n", .{});
}

fn runDepthStorageProbe(allocator: std.mem.Allocator) !void {
    for ([_]u32{ 22, 20 }) |format| try runDepth32StorageProbe(allocator, format);
    for ([_]u32{ 7, 11 }) |format| {
        for ([_]bool{ false, true }) |array_view| try runDepth16StorageProbe(allocator, format, array_view);
    }
}

fn runDepth32StorageProbe(allocator: std.mem.Allocator, format: u32) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const load = [_]u32{
        vop1(1, 0, 128), vop1(1, 1, 128),
        0xbfa1_0001, // s_clause 1: issue both image loads in a clause
        0xf000_0108, 0x0000_0200, // image_load depth v2, T#s0
        0xf000_0108, 0x0002_0300, // image_load stencil v3, T#s8
        0xe074_0000, 0x8004_0200, // buffer_store_dwordx2 v2:v3, V#s16
        0xbf81_0000,
    };
    const store = [_]u32{
        vop1(1, 0, 128), vop1(1, 1, 128),
        vop1(1, 2, 255), 0x3f00_0000,
        0xf020_0108,     0x0000_0200,
        vop1(1, 2, 255), 0x23,
        0xf020_0108,     0x0002_0200,
        0xbf81_0000,
    };
    for (load, 0..) |word, index| guest.word(0x100 + index * 4, word);
    for (store, 0..) |word, index| guest.word(0x400 + index * 4, word);
    var depth = sampledImageDescriptorWords(0x1000, 32, 32);
    depth[1] = (depth[1] & ~@as(u32, 0x1ff00000)) | (format << 20);
    var stencil = sampledImageDescriptorWords(0x3000, 32, 32);
    stencil[1] = (stencil[1] & ~@as(u32, 0x1ff00000)) | (5 << 20);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 20 << 1);
    const userdata = depth ++ stencil ++ [_]u32{ 0x8000, 8 << 16, 1, 0 };
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for ([_]f32{ 0.25, 0.75 }) |value| {
        try renderer.probeDepthStencilClear(value, 0x48);
        for (0..2) |_| {
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var bytes: [8]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x8000, &bytes);
            try std.testing.expectEqual(@as(u32, @bitCast(value)), std.mem.readInt(u32, bytes[0..4], .little));
            try std.testing.expectEqual(@as(u32, 0x48), std.mem.readInt(u32, bytes[4..8], .little));
        }
        // The hand-off works with CPU depth transfer and canonical aliases off.
        try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x1000..0x2000], 0));
        try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x3000..0x3400], 0));
    }
    try state.writeRegister(.shader, compute.programRegisterBase(), 4);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    const result = try renderer.probeDepthStencilValues();
    try std.testing.expectEqual(@as(f32, 0.5), result.depth);
    try std.testing.expectEqual(@as(u8, 0x23), result.stencil);
    // A color snapshot of stencil survives a depth-only raster write (and
    // vice versa). Read-only and empty draws must preserve both snapshots.
    var center_load = load;
    center_load[0] = vop1(1, 0, 144);
    center_load[1] = vop1(1, 1, 144);
    for (center_load, 0..) |word, index| guest.word(0x600 + index * 4, word);
    try state.writeRegister(.shader, compute.programRegisterBase(), 6);
    try renderer.probeDepthStencilClear(0.25, 0x48);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    for (0..4) |mode| {
        try renderer.probeDepthPlaneDraw(mode == 2, mode == 0, mode == 3);
        const copies = renderer.frame_profile.depth_storage_copies;
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expectEqual(copies + @as(u64, if (mode == 1 or mode == 2) 1 else 0), renderer.frame_profile.depth_storage_copies);
        var bytes: [8]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x8000, &bytes);
        try std.testing.expectEqual(@as(u32, @bitCast(@as(f32, if (mode == 0) 0.25 else 0.5))), std.mem.readInt(u32, bytes[0..4], .little));
        try std.testing.expectEqual(@as(u32, if (mode < 2) 0x48 else 0x35), std.mem.readInt(u32, bytes[4..8], .little));
    }
    try renderer.probeIndependentDepthStencilPlanes();
    std.debug.print("depth storage passed: D32 color format={d}/S8 reads, repeated clears and compute writes returned to the attachment\n", .{format});
}

fn runDepth16StorageProbe(allocator: std.mem.Allocator, format: u32, array_view: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const load = [_]u32{
        vop1(1, 0, 128),                                                  vop1(1, 1, 128), vop1(1, 2, 128),
        if (array_view) @as(u32, 0xf000_0128) else @as(u32, 0xf000_0108),
        0x0000_0300, // image_load depth v3, T#s0, layer v2=0 for an array
        0xe070_0000, 0x8002_0300, // buffer_store_dword v3, V#s8
        0xbf81_0000,
    };
    const store = [_]u32{
        vop1(1, 0, 128), vop1(1, 1, 128),                                               vop1(1, 2, 128),
        vop1(1, 3, 255), if (format == 11) @as(u32, 0x1234) else @as(u32, 0x3f00_0000), if (array_view) @as(u32, 0xf020_0128) else @as(u32, 0xf020_0108),
        0x0000_0300,     0xbf81_0000,
    };
    for (load, 0..) |word, index| guest.word(0x100 + index * 4, word);
    for (store, 0..) |word, index| guest.word(0x400 + index * 4, word);
    var depth = sampledImageDescriptorWords(0x1000, 32, 32);
    depth[1] = (depth[1] & ~@as(u32, 0x1ff00000)) | (format << 20);
    if (array_view) {
        depth[3] = (depth[3] & 0x0fff_ffff) | (13 << 28);
        depth[4] = 0; // Array DEPTH is last layer, not the 2D pitch field.
    }
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 12 << 1);
    const userdata = depth ++ [_]u32{ 0x8000, 4 << 16, 1, 0 };
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for ([_]f32{ 0.25, 0.75 }) |value| {
        try renderer.probeDepth16Clear(value);
        const bits = try renderer.probeDepth16Bits();
        for (0..2) |_| {
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var bytes: [4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x8000, &bytes);
            const raw = std.mem.readInt(u32, &bytes, .little);
            if (format == 11) {
                try std.testing.expectEqual(@as(u32, bits), raw);
            } else {
                try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(bits)) / 65535.0, @as(f32, @bitCast(raw)), 0.000001);
            }
        }
        try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x1000..0x1800], 0));
    }
    try state.writeRegister(.shader, compute.programRegisterBase(), 4);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    const stored = try renderer.probeDepth16Bits();
    if (format == 11) {
        try std.testing.expectEqual(@as(u16, 0x1234), stored);
    } else {
        try std.testing.expect(stored == 32767 or stored == 32768);
    }
    std.debug.print("depth storage passed: D16 color format={d} array={} loads, repeated clears and storage writes preserve attachment bits\n", .{ format, array_view });
}

fn runLayeredVolumeProbe(allocator: std.mem.Allocator) !void {
    for ([_]u5{ 0, 27 }) |tile_mode| {
        for ([_]bool{ false, true }) |ngg| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
            defer renderer.deinit();
            const guest = try allocator.create(SizedGuestMemory(4 * 1024 * 1024));
            defer allocator.destroy(guest);
            guest.* = .{};
            // A fullscreen triangle, with the instance ID exported as POS1.z.
            const vertex: []const u32 = if (ngg) &.{
                0x34020a81,      0x36040a82,      0x36020282, 0x7e040d02, 0x7e060d01,
                0xd5410001,      0x03ce04f4,      0xd5410002, 0x03ce06f4, vop1(1, 0, 128),
                vop1(1, 3, 242), vop1(1, 4, 128),
                // Save Z/W and layer before those VGPRs are reused. POS.xy is
                // written last, as in a merged shader's LDS export record.
                0xd8380302, 0x00030004, // LDS[8,12] = v0,v3
                0xd8340010,      0x00000804, // LDS[16] = instance v8
                vop1(1, 0, 242), vop1(1, 3, 128),
                vop1(1, 8, 128),
                0xd8380100, 0x00010204, // LDS[0,4] = v2,v1
                0xbe802006, // hardware NGG exporter
            } else &.{
                0x34020a81,      0x36040a82, 0x36020282, 0x7e040d02, 0x7e060d01,
                0xd5410001,      0x03ce04f4, 0xd5410002, 0x03ce06f4, vop1(1, 0, 128),
                vop1(1, 3, 242),
                0xf80000d4, 0x00080000, // EXP POS1.z = instance v8
                0xf80008cf, 0x03000102,
                0xbf810000,
            };
            const fragment = [_]u32{
                vop2Source(0x16, 2, 144, 2), // ancillary >> 16
                vop1(6, 2, 258),  vop1(1, 3, 255),  0x3d000000, // 1/32
                vop2(8, 0, 0, 3), vop2(8, 1, 1, 3), vop2(8, 2, 2, 3),
                vop1(1, 3, 242),  0xf800080f,       0x03020100,
                0xbf810000,
            };
            for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
            for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
            var state = gpu.State{};
            for ([_]gpu.resources.ShaderStage{ if (ngg) .export_shader else .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
                try state.writeRegister(.shader, stage.programRegisterBase(), program);
                try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
            }
            const inputs = (1 << 8) | (1 << 9) | (1 << 13);
            const context = [_][2]u32{
                .{ 0x08e, 0xf },             .{ 0x200, 0 },                                            .{ 0x204, 1 << 19 },               .{ 0x205, 0 },               .{ 0x202, 0xcc0010 },
                .{ 0x318, 0x100 },           .{ 0x390, 0 },                                            .{ 0x31c, (10 << 2) | (1 << 28) }, .{ 0x325, 0x3f00 },          .{ 0x3a8, 0 },
                .{ 0x3b0, (31 << 14) | 31 }, .{ 0x3b8, (2 << 24) | (@as(u32, tile_mode) << 14) | 31 }, .{ 0x1b4, inputs },                .{ 0x1b3, inputs },          .{ 0x1e0, 0 },
                .{ 0x00c, 0 },               .{ 0x00d, 32 | (32 << 16) },                              .{ 0x094, 1 << 31 },               .{ 0x095, 32 | (32 << 16) },
            };
            for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
            for ([_]f32{ 16, 16, -16, 16, 1, 0 }, 0..) |value, i|
                try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
            var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
            _ = try executor.execute(&.{ command(gpu.pm4.num_instances, 1), 32, command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            if (renderer.last_draw_error) |err| return err;
            try std.testing.expectEqual(@as(usize, 1), renderer.render_targets.items.len);
            const target = renderer.render_targets.items[0].target;
            try std.testing.expectEqual(@as(u32, 32), target.layout.layers);
            const linear = try allocator.alloc(u8, @intCast(target.layout.staging_bytes));
            defer allocator.free(linear);
            var sampled_volume = std.mem.zeroInit(gpu.ImageDescriptor, .{ .image_type = .color_3d });
            sampled_volume.address = 0x10000;
            sampled_volume.width = 32;
            sampled_volume.height = 32;
            sampled_volume.depth_or_layers = 32;
            sampled_volume.pitch = 32;
            sampled_volume.tile_mode = @enumFromInt(tile_mode);
            sampled_volume.unified_format = 56;
            sampled_volume.extended = true;
            sampled_volume.dst_select = .{ 4, 5, 6, 7 };
            try renderer.probeResidentColorVolume(sampled_volume, linear);
            for (0..32) |z| for (0..32) |y| for (0..32) |x| {
                const pixel = linear[((z * 32 + y) * 32 + x) * 4 ..][0..4];
                const expected = [4]u8{ @intFromFloat(@round((@as(f32, @floatFromInt(x)) + 0.5) * 255 / 32)), @intFromFloat(@round((@as(f32, @floatFromInt(y)) + 0.5) * 255 / 32)), @intFromFloat(@round(@as(f32, @floatFromInt(z)) * 255 / 32)), 255 };
                for (expected, pixel) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 1);
            };
            try renderer.flushPendingGuestWrites();
            const published = try allocator.alloc(u8, linear.len);
            defer allocator.free(published);
            try target.layout.detile(guest.bytes[0x10000..], published);
            try std.testing.expectEqualSlices(u8, linear, published);
            {
                var reverse = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
                defer reverse.deinit();
                _ = reverse.dcbBackend(guest.interface());
                try reverse.probeStorageVolumeInitialization(sampled_volume, target.descriptor, linear);
            }
            {
                var reverse = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
                defer reverse.deinit();
                _ = reverse.dcbBackend(guest.interface());
                try reverse.probeCachedStorageVolumeCommit(sampled_volume, target.descriptor, linear);
            }
            try renderer.probeStorageColorVolume(sampled_volume, linear);
            // DCC clears recur every frame without writing the base surface.
            // They must clear every resident layer before additive volume draws.
            const metadata = try allocator.alloc(u8, @intCast((target.layout.required_source_bytes + 255) / 256));
            defer allocator.free(metadata);
            @memset(metadata, 0);
            try std.testing.expect(executor.backend.vtable.write(executor.backend.context, 0x3f0000, metadata));
            try renderer.probeResidentColorVolume(sampled_volume, linear);
            try std.testing.expect(std.mem.allEqual(u8, linear, 0));
            try renderer.flushPendingGuestWrites();
            try target.layout.detile(guest.bytes[0x10000..], linear);
            try std.testing.expect(std.mem.allEqual(u8, linear, 0));
            _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            const native_clear = [_]u32{
                0xd7460004, 8 | (134 << 9) | (256 << 18),
                0x7e000204, 0x7e020205,
                0x7e040206, 0x7e060207,
                0xe01c2000, 0x80000004,
                0xbf800000, 0xbf810000,
            };
            for (native_clear, 0..) |word, i| guest.word(0xb00 + i * 4, word);
            var compute = gpu.State{};
            try compute.writeRegister(.shader, 0x20c, 0xb);
            try compute.writeRegister(.shader, 0x20d, 0);
            try compute.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
            const clear_data = [_]u32{ 0x3f0000, 16 << 16, @intCast(metadata.len / 16), (75 << 12) | 0xfac, 0, 0, 0, 0 };
            for (clear_data, 0..) |word, i| try compute.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            renderer.defer_small_storage_writes_enabled = true;
            const fills_before = renderer.emulated_buffer_clear_dispatches;
            _ = try renderer.dispatchRdna2State(&compute, .{ 64, 1, 1 }, .{ @intCast((metadata.len + 1023) / 1024), 1, 1 });
            try std.testing.expectEqual(fills_before, renderer.emulated_buffer_clear_dispatches);
            try renderer.flushPendingGuestWrites();
            try target.layout.detile(guest.bytes[0x10000..], linear);
            try std.testing.expect(std.mem.allEqual(u8, linear, 0));
        }
    }
    std.debug.print("layered volume passed: 32 distinct layers, ancillary input, full raster coverage, 3D guest swizzle and NGG register reuse\n", .{});
}

fn runResetDepthExtentProbe(allocator: std.mem.Allocator) !void {
    try runResetDepthExtentCase(allocator, false, false);
    try runResetDepthExtentCase(allocator, true, false);
    try runResetDepthExtentCase(allocator, false, true);
    std.debug.print("Reset depth-only extents passed: viewport/scissor recovery, raster/MRTZ depth, absent/stale PS with stale color, changing scalars and depth samples across the attachment\n", .{});
}

fn runResetDepthExtentCase(allocator: std.mem.Allocator, fragment_depth: bool, no_fragment: bool) !void {
    for ([_]bool{ true, false }) |with_viewport| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        // Cover the target with W=2 and Z from USER_DATA. Changing Z between
        // draws also checks scalar uploads in the depth-only path.
        const vertex = [_]u32{
            0x34020a81,       0x36040a82,       0x36020282,    0x7e040d02, 0x7e060d01,
            0xd5410001,       0x03ce04f4,       0xd5410002,    0x03ce06f4, vop1(1, 0, 244),
            vop2(8, 1, 1, 0), vop2(8, 2, 2, 0), vop1(1, 3, 0), 0xf80008cf, 0x00030102,
            0xbf810000,
        };
        const fragment = if (fragment_depth)
            [_]u32{ vop1(1, 0, 0), 0xf8000881, 0, 0xbf810000 } // EXP MRTZ.x from USER_DATA, no color export.
        else
            [_]u32{ vop1(1, 0, 242), 0xf800080f, 0, 0xbf810000 };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        var state = gpu.State{};
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
            try state.writeRegister(.shader, stage.programRegisterBase(), program);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        }
        const context = [_][2]u32{
            .{ 0x08e, 0 },               .{ 0x007, 0 },    .{ 0x010, 3 },               .{ 0x011, 0 },
            .{ 0x012, 0x10 },            .{ 0x014, 0x10 }, .{ 0x00b, 0x3f800000 },      .{ 0x200, 6 | (1 << 4) },
            .{ 0x204, 1 << 19 },         .{ 0x205, 0 },    .{ 0x202, 0xcc0010 },        .{ 0x000, 0 },
            .{ 0x1e0, 0 },               .{ 0x00c, 0 },    .{ 0x00d, 32 | (32 << 16) }, .{ 0x094, 1 << 31 },
            .{ 0x095, 32 | (32 << 16) },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        if (no_fragment) {
            // A stale, unreadable PS must not be fetched when DB says none of
            // its outputs or side effects are enabled. Raster depth survives.
            try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), if (with_viewport) 0xdead else 0);
            try state.writeRegister(.context, 0x203, 0);
            // A larger attachment and a live target mask retained from a prior
            // pass must not change the extent or receive this depth draw.
            const stale_color = [_][2]u32{
                .{ 0x202, 0 },       .{ 0x08e, 0xf },             .{ 0x318, 0xa0 },    .{ 0x319, 7 },
                .{ 0x31c, 10 << 2 }, .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },
            };
            for (stale_color) |entry| try state.writeRegister(.context, entry[0], entry[1]);
            @memset(guest.bytes[0xa000..0xe000], 0xa5);
        }
        if (fragment_depth) {
            try state.writeRegister(.context, 0x200, 6 | (7 << 4)); // ALWAYS permits rising and falling depth.
            try state.writeRegister(.context, 0x203, 1); // Z_EXPORT_ENABLE retains the real PS.
        }
        if (with_viewport) {
            for ([_]f32{ 16, 16, -16, 16, 1, 0 }, 0..) |value, i|
                try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        }
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        const points = [_][2]u8{ .{ 0, 0 }, .{ 31, 0 }, .{ 16, 16 }, .{ 0, 31 }, .{ 31, 31 } };
        for (points, 0..) |point, i| {
            const code = [_]u32{
                vop1(1, 0, 128 + @as(u9, point[0])),    vop1(1, 1, 128 + @as(u9, point[1])),
                0xf0000108,                             0x00000200,
                0xe0700000 | @as(u32, @intCast(i * 4)), 0x80020200,
            };
            for (code, 0..) |word, j| guest.word(0x100 + (i * code.len + j) * 4, word);
        }
        guest.word(0x100 + points.len * 24, 0xbf810000);
        var depth = sampledImageDescriptorWords(0x1000, 32, 32);
        depth[1] = (depth[1] & ~@as(u32, 0x1ff00000)) | (22 << 20);
        const userdata = depth ++ [_]u32{ 0x8000, 4 << 16, points.len, 0 };
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 12 << 1);
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        const depths: []const f32 = if (fragment_depth) &.{ 0.75, 0.25, 0.5, 0, 0.75 } else &.{ 0.5, 0.25 };
        for (depths) |z| {
            const query_address = 0x9000;
            if (no_fragment) {
                @memset(guest.bytes[query_address .. query_address + 256], 0);
                _ = try executor.execute(&.{ command(gpu.pm4.event_write, 3), 0x139, query_address, 0 });
                for (0..16) |db| {
                    const pair = guest.bytes[query_address + db * 16 ..][0..16];
                    try std.testing.expect(std.mem.readInt(u64, pair[0..8], .little) >> 63 == 1);
                    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, pair[8..16], .little));
                }
            }
            // MRTZ must replace the triangle's fixed zero depth. Cached
            // pipelines must see current scalar data, including authored zero.
            try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.userDataBase(), @bitCast(if (fragment_depth) @as(f32, 0) else z));
            try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase(), @bitCast(z));
            _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            if (renderer.last_draw_error) |err| return err;
            if (no_fragment) {
                _ = try executor.execute(&.{ command(gpu.pm4.event_write, 3), 0x139, query_address + 8, 0 });
                for (0..16) |db| {
                    const pair = guest.bytes[query_address + db * 16 ..][0..16];
                    const begin = std.mem.readInt(u64, pair[0..8], .little);
                    const end = std.mem.readInt(u64, pair[8..16], .little);
                    try std.testing.expect(end >> 63 == 1);
                    try std.testing.expectEqual(@as(u64, 1), end - begin);
                }
            }
            try std.testing.expectEqual(@as(usize, 1), renderer.depth_targets.items.len);
            try std.testing.expectEqual(@as(u32, 32), renderer.depth_targets.items[0].target.width);
            try std.testing.expectEqual(@as(u32, 32), renderer.depth_targets.items[0].target.height);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var bytes: [points.len * 4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x8000, &bytes);
            for (points, 0..) |_, i| try std.testing.expectEqual(@as(u32, @bitCast(if (fragment_depth) z else z / 2)), std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
            if (no_fragment) {
                try renderer.flushPendingGuestWrites();
                try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0xa000..0xe000], 0xa5));
            }
        }
    }
}

fn runStorageColorInitializationProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    const guest = try allocator.create(SizedGuestMemory(1024 * 1024));
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    for ([_]gpu.resources.TileMode{ .linear, .standard_4kb, .render_target }, 0..) |mode, index| {
        var color = std.mem.zeroes(gpu.resources.ColorTarget);
        color.address = 0x10000 + index * 0x40000;
        color.resource_type = 1;
        color.width = 37;
        color.height = 23;
        color.format = 10;
        color.tile_mode = mode;
        var descriptor = std.mem.zeroInit(gpu.ImageDescriptor, .{ .image_type = .color_2d });
        descriptor.address = color.address;
        descriptor.width = color.width;
        descriptor.height = color.height;
        descriptor.depth_or_layers = 1;
        descriptor.pitch = color.width;
        descriptor.tile_mode = mode;
        descriptor.unified_format = 56;
        descriptor.extended = true;
        descriptor.dst_select = .{ 4, 5, 6, 7 };
        var pixels: [37 * 23 * 4]u8 = undefined;
        for (&pixels, 0..) |*byte, offset| byte.* = @truncate(offset * 37 + index * 13);
        // Guest bytes remain zero while the compute image owns this pattern.
        // The probe verifies native pixels and zero upload/readback traffic
        // during the ownership hand-off, then materializes the final result.
        try renderer.probeStorageVolumeInitialization(descriptor, color, &pixels);
    }
    std.debug.print("storage-to-color initialization passed: exact linear, 4 KiB and R_X views, odd extents and native pixel readback\n", .{});
}

noinline fn runComputedDccInitializationProbe(allocator: std.mem.Allocator) !void {
    const Fixture = struct {
        guest: SizedGuestMemory(1024 * 1024) = .{ .watch_generation = 1 },
        metadata_generation: u64 = 1,

        fn read(context: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return @TypeOf(self.guest).read(&self.guest, address, bytes);
        }
        fn write(context: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address < 0x90000 and address + bytes.len > 0x80000) self.metadata_generation += 1;
            return @TypeOf(self.guest).write(&self.guest, address, bytes);
        }
        fn generation(context: ?*anyopaque, address: u64, size: usize) u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address >= 0x80000 and address + size <= 0x90000) return self.metadata_generation;
            return self.guest.watch_generation;
        }
    };
    const saved = vulkan.backend.native_storage_color_initialization;
    defer vulkan.backend.native_storage_color_initialization = saved;
    for ([_]bool{ false, true }) |native| for (0..9) |scenario| {
        vulkan.backend.native_storage_color_initialization = native;
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true });
        defer renderer.deinit();
        const fixture = try allocator.create(Fixture);
        defer allocator.destroy(fixture);
        fixture.* = .{};
        _ = renderer.dcbBackend(.{
            .context = fixture,
            .read = Fixture.read,
            .write = Fixture.write,
            .track_gpu_read = if (scenario == 5) null else Fixture.generation,
            .gpu_generation = if (scenario == 5) null else Fixture.generation,
        });
        try renderer.probeComputedDccInitialization(@intCast(scenario));
        std.debug.print("computed DCC initialization passed: native={} scenario={d}\n", .{ native, scenario });
    };
}

noinline fn runStorageImageCpuReuseProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |fingerprint| try runStorageImageCpuReuseCase(allocator, fingerprint, false);
    try runStorageImageCpuReuseCase(allocator, true, true);
    try runStorageImageCpuClearCase(allocator);
    for ([_]bool{ false, true }) |discard| {
        for ([_]bool{ false, true }) |pending| {
            try runStorageImageOverwriteCase(allocator, discard, false, pending);
            try runStorageImageOverwriteCase(allocator, discard, true, pending);
        }
    }
    std.debug.print("storage CPU reuse passed: deferred writes, CPU replacement, padding, and rebind\n", .{});
}

fn retireStorageProbeCommands(backend: gpu.DcbBackend) !void {
    // Retire device commands without a guest-visible RELEASE_MEM. These
    // ownership probes deliberately inspect an unpublished image snapshot.
    var ticket: u64 = 0;
    try std.testing.expect(backend.vtable.seal_submission.?(backend.context, &ticket));
    try std.testing.expectEqual(gpu.DcbBackend.CompletionStatus.complete, backend.vtable.poll_submission.?(backend.context, ticket, true));
}

noinline fn runStorageImageOverwriteCase(allocator: std.mem.Allocator, discard: bool, partial: bool, pending: bool) !void {
    const previous = @atomicLoad(bool, &vulkan.backend.discard_overwritten_storage_images, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.discard_overwritten_storage_images, previous, .monotonic);
    @atomicStore(bool, &vulkan.backend.discard_overwritten_storage_images, discard, .monotonic);
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    // Write one texel outside a half-allocation clear. R32_UINT deliberately
    // takes the generic packed fill path, not the native color-clear shortcut.
    const store = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 136), vop1(1, 2, 8), 0xf020_0108, 0x0000_0200, 0xbf81_0000 };
    const clear = [_]u32{ 0xd746_0004, 0x0401_0c08, vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7), 0xe01c_2000, 0x8000_0004, 0xbf81_0000 };
    for (store, 0..) |word, i| guest.word(0x100 + i * 4, word);
    for (clear, 0..) |word, i| guest.word(0x200 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    var descriptor = imageDescriptorWords(0x8000, 64, 16);
    descriptor[1] = (descriptor[1] & ~(@as(u32, 0xff) << 20)) | (@as(u32, 20) << 20);
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&descriptor));
    try std.testing.expectEqual(@as(u64, 4096), texture.required_source_bytes);
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 9 << 1);
    for (descriptor, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    try state.writeRegister(.shader, compute.userDataBase() + 8, 42);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    if (!pending) try retireStorageProbeCommands(backend);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[0x8800..][0..4], .little));
    const before = renderer.frame_profile.storage_image_readbacks;
    const records: u32 = if (partial) 128 else 256;
    try state.writeRegister(.shader, compute.programRegisterBase(), 2);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x8000, 16 << 16, records, (75 << 12) | 0xfac, 0x12345678, 0x12345678, 0x12345678, 0x12345678 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ records / 64, 1, 1 });
    try std.testing.expectEqual(before + @as(u64, if (discard and !partial and !pending) 0 else 1), renderer.frame_profile.storage_image_readbacks);
    for (0..records * 4) |i| try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, guest.bytes[0x8000 + i * 4 ..][0..4], .little));
    if (partial) try std.testing.expectEqual(@as(u32, 42), std.mem.readInt(u32, guest.bytes[0x8800..][0..4], .little));
    // A subsequent GPU write must reload the cleared backing, including texels
    // untouched by this shader. Invalidating only the dirty flag would fail.
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, 0x213, 9 << 1);
    for (descriptor, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    try state.writeRegister(.shader, compute.userDataBase() + 8, 43);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 43), std.mem.readInt(u32, guest.bytes[0x8800..][0..4], .little));
    for (0..records * 4) |i| {
        const expected: u32 = if (i == 512) 43 else 0x12345678;
        try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[0x8000 + i * 4 ..][0..4], .little));
    }
}

noinline fn runStorageImageCpuReuseCase(allocator: std.mem.Allocator, fingerprint: bool, tracked: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    if (tracked) guest.watch_generation = 1;
    var memory = guest.interface();
    if (fingerprint) memory.fingerprint = GuestMemory.fingerprint;
    if (tracked) {
        memory.track_gpu_read = GuestMemory.track;
        memory.gpu_generation = GuestMemory.generation;
    }
    const backend = renderer.dcbBackend(memory);
    const code = [_]u32{
        vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 8),
        0xf020_0108, 0x0000_0200, // image_store red v2 at v0/v1, T#s0
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 9 << 1);
    for (0..@as(usize, if (tracked) 8 else 6)) |case| {
        const address = 0x4000 + case * 0x1000;
        var descriptor = imageDescriptorWords(@intCast(address), 1, 2);
        descriptor[4] = 63; // Row padding must not count as a texel change.
        for (descriptor, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        try state.writeRegister(.shader, compute.userDataBase() + 8, 42);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try retireStorageProbeCommands(backend);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[address..][0..4], .little));
        if (case == 7) {
            // Change guest pixels between the preflight copy and the page
            // proof after GPU completion. The old GPU result must be dropped.
            guest.write_on_generation = address + 256;
            guest.generation_reads_before_write = 1;
            const copies_before = renderer.frame_profile.storage_image_readbacks;
            try renderer.flushPendingGuestWrites();
            try std.testing.expectEqual(copies_before + 1, renderer.frame_profile.storage_image_readbacks);
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[address..][0..4], .little));
            try std.testing.expectEqual(@as(u32, 0x1234_abcd), std.mem.readInt(u32, guest.bytes[address + 256 ..][0..4], .little));
            continue;
        }
        if (case == 1 or case == 3) {
            guest.word(address, 0xdead_beef); // CPU repurposes the allocation.
            guest.word(address + 256, 0x1234_abcd); // Second row, untouched by the shader.
        }
        if (case == 2) guest.word(address + 4, 0x1234_5678); // Only padding changes.
        if (case == 4) guest.word(address, 0); // An identical write still disarms the page.
        if (case == 5) guest.word(address + 4, 0x1234_5678);
        if (case == 6) {
            guest.word(address, 0);
            guest.write_after_fingerprint = address + 256;
        }
        // An overlapping resource has rearmed this page since the CPU write.
        // Image validation may reuse that watch, but must not create its own.
        if (tracked and (case == 1 or case >= 4)) _ = GuestMemory.track(&guest, address, 512);
        // Case 3 rebinds CPU-updated memory directly, without a host readback.
        const readbacks_before = renderer.frame_profile.storage_image_readbacks;
        if (case < 3) try renderer.flushPendingGuestWrites();
        if (case == 1 and tracked) try std.testing.expectEqual(readbacks_before, renderer.frame_profile.storage_image_readbacks);
        try std.testing.expectEqual(@as(u32, if (case == 1 or case == 3) 0xdead_beef else if (case >= 4) 0 else 42), std.mem.readInt(u32, guest.bytes[address..][0..4], .little));
        if (case == 2) try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, guest.bytes[address + 4 ..][0..4], .little));
        // Reusing the image after either publication or invalidation must allow
        // a new GPU write to become visible again.
        const uploaded_before = renderer.frame_profile.texture_upload_bytes;
        if (case == 2) guest.word(address + 8, 0x8765_4321);
        try state.writeRegister(.shader, compute.userDataBase() + 8, 43);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        if (case == 2) try std.testing.expectEqual(uploaded_before, renderer.frame_profile.texture_upload_bytes);
        if (tracked and case >= 4) {
            try retireStorageProbeCommands(backend);
            const checked_before = renderer.frame_profile.storage_guest_hash_bytes;
            const hits_before = renderer.frame_profile.storage_guest_page_hits;
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            if (case == 6) {
                // A write after hashing must invalidate the earlier proof,
                // upload the CPU replacement and preserve its untouched row.
                try std.testing.expect(renderer.frame_profile.storage_guest_hash_bytes > checked_before);
            } else {
                try std.testing.expectEqual(checked_before, renderer.frame_profile.storage_guest_hash_bytes);
                try std.testing.expect(renderer.frame_profile.storage_guest_page_hits > hits_before);
            }
        }
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 43), std.mem.readInt(u32, guest.bytes[address..][0..4], .little));
        if (case == 1 or case == 3 or case == 6) try std.testing.expectEqual(@as(u32, 0x1234_abcd), std.mem.readInt(u32, guest.bytes[address + 256 ..][0..4], .little));
    }
    try std.testing.expectEqual(@as(u64, if (tracked) 4 else 2), renderer.storage_cpu_invalidations);
    try std.testing.expectEqual(@as(u64, if (tracked) 1 else 0), renderer.frame_profile.storage_discarded_readbacks);
}

noinline fn runStorageImageCpuClearCase(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const store = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 242), 0xf020_0108, 0x0000_0200, 0xbf81_0000 };
    const clear = [_]u32{ 0xd746_0004, 0x0401_0c08, vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7), 0xe01c_2000, 0x8000_0004, 0xbf81_0000 };
    for (store, 0..) |word, i| guest.word(0x100 + i * 4, word);
    for (clear, 0..) |word, i| guest.word(0x200 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    const descriptor = sampledImageDescriptorWords(0x8000, 16, 16);
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&descriptor));
    const subresource = try texture.subresource(0, 0, 1);
    const records: u32 = @intCast(texture.required_source_bytes / 16);
    for (descriptor, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try retireStorageProbeCommands(backend);
    guest.word(0x8000, 0xdead_beef);
    try state.writeRegister(.shader, compute.programRegisterBase(), 2);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x8000, 16 << 16, records, (75 << 12) | 0xfac, 0x40302010, 0x40302010, 0x40302010, 0x40302010 }, 0..) |word, i|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ records / 64, 1, 1 });
    try std.testing.expectEqual(@as(usize, 0), report.spirv_words);
    try std.testing.expect(renderer.storage_image_cache.items[0].gpu_dirty);
    try renderer.flushPendingGuestWrites();
    for (0..16) |y| for (0..16) |x| {
        const offset: usize = @intCast(try subresource.sourceByteOffset(@intCast(x), @intCast(y), 0, 0));
        try std.testing.expectEqual(@as(u32, 0x40302010), std.mem.readInt(u32, guest.bytes[0x8000 + offset ..][0..4], .little));
    };
}

fn runStorageFormatAliasProbe(allocator: std.mem.Allocator) !void {
    const Case = struct { write_format: u32, read_format: u32, value: u32, expected: u32 };
    const cases = [_]Case{
        .{ .write_format = 20, .read_format = 36, .value = 0x781e03c0, .expected = 0x3f800000 },
        .{ .write_format = 36, .read_format = 20, .value = 0x3f800000, .expected = 0x781e03c0 },
        .{ .write_format = 22, .read_format = 20, .value = 0x3f000000, .expected = 0x3f000000 },
        .{ .write_format = 20, .read_format = 22, .value = 0x3f000000, .expected = 0x3f000000 },
        .{ .write_format = 1, .read_format = 5, .value = 0x3f800000, .expected = 255 },
        .{ .write_format = 5, .read_format = 1, .value = 255, .expected = 0x3f800000 },
    };
    for (cases) |case| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .defer_small_storage_writes = true, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        guest.watch_generation = 1;
        var memory = guest.interface();
        memory.track_gpu_read = GuestMemory.track;
        memory.gpu_generation = GuestMemory.generation;
        memory.fingerprint = GuestMemory.fingerprint;
        const backend = renderer.dcbBackend(memory);
        const store = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128),
            vop1(1, 2, 8),   vop1(1, 3, 8),
            vop1(1, 4, 8),   vop1(1, 5, 8),
            0xf020_0f08,     0x0000_0200,
            0xbf81_0000,
        };
        const load = [_]u32{
            vop1(1, 0, 128), vop1(1, 1, 128),
            0xf000_0108,     0x0000_0200,
            0xe070_0000,     0x8002_0200,
            0xbf81_0000,
        };
        const sample = [_]u32{
            vop1(1, 0, 255), 0x3f000000,  vop1(1, 1, 255), 0x3f000000,
            0xf09c_010a,     0x0040_0200, 1,               0xe070_0000,
            0x8003_0200,     0xbf81_0000,
        };
        for (store, 0..) |word, i| guest.word(0x100 + i * 4, word);
        for (load, 0..) |word, i| guest.word(0x200 + i * 4, word);
        for (sample, 0..) |word, i| guest.word(0x300 + i * 4, word);
        var writer = imageDescriptorWords(0x4000, 1, 1);
        writer[1] = (writer[1] & ~@as(u32, 0x1ff00000)) | (case.write_format << 20);
        var reader = writer;
        reader[1] = (reader[1] & ~@as(u32, 0x1ff00000)) | (case.read_format << 20);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 16 << 1);
        for (0..3) |phase| {
            if (phase == 0) {
                try state.writeRegister(.shader, compute.programRegisterBase(), 1);
                for (writer ++ [_]u32{case.value}, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            } else if (phase == 1) {
                try renderer.flushPendingGuestWrites();
            } else {
                @memset(guest.bytes[0x4000..0x4100], 0);
                guest.changed();
            }
            const readbacks = renderer.frame_profile.storage_image_readbacks;
            const uploads = renderer.frame_profile.texture_upload_bytes;
            const sampled_uploads = renderer.sampled_image_uploads;
            for ([_]u32{ 2, 3 }) |program| {
                try state.writeRegister(.shader, compute.programRegisterBase(), program);
                var userdata: [16]u32 = @splat(0);
                @memcpy(userdata[0..8], &reader);
                const output_sgpr: usize = if (program == 2) 8 else 12;
                @memcpy(userdata[output_sgpr..][0..4], &[_]u32{ 0x8000, 4 << 16, 1, 0 });
                for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
                _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
                var output: [4]u8 = undefined;
                try std.testing.expect(backend.vtable.read(backend.context, 0x8000, &output));
                std.testing.expectEqual(if (phase == 2) @as(u32, 0) else case.expected, std.mem.readInt(u32, &output, .little)) catch |err| {
                    std.debug.print("storage alias mismatch {d}->{d} phase={d} program={d}\n", .{ case.write_format, case.read_format, phase, program });
                    return err;
                };
            }
            try std.testing.expectEqual(@as(usize, 1), renderer.storage_image_cache.items.len);
            try std.testing.expectEqual(readbacks, renderer.frame_profile.storage_image_readbacks);
            try std.testing.expectEqual(sampled_uploads, renderer.sampled_image_uploads);
            if (phase != 2) try std.testing.expectEqual(uploads, renderer.frame_profile.texture_upload_bytes);
        }
    }
    std.debug.print("storage format aliases passed: packed/float/integer views, GPU-only handoff, published contents and CPU replacement\n", .{});
}

fn runStorageImageReuseProbe(allocator: std.mem.Allocator) !void {
    {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const words = imageDescriptorWords(0x4000, 1, 1);
        try renderer.probeQueuedStorageUploads(try gpu.resources.decodeImageDescriptor(&words));
    }
    for ([_]usize{ 320, 1152 }) |count| try runStorageImageReuseCase(allocator, count, 1280 * 1024 * 1024);
    try runStorageImageReuseCase(allocator, 320, 64 * 4);
    std.debug.print("storage image reuse passed: 320 resident views, 1152 queued writes, and byte-budget eviction\n", .{});
}

fn runStorageImageReuseCase(allocator: std.mem.Allocator, count: usize, byte_budget: usize) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .storage_image_cache_limit = byte_budget });
    defer renderer.deinit();
    var guest = SizedGuestMemory(512 * 1024){};
    const backend = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 128), vop1(1, 1, 128), vop1(1, 2, 16),
        0xf020_0108, 0x0000_0200, // image_store red v2 at v0/v1, T#s0
        0xf020_0108, 0x0002_0200, // image_store red v2 at v0/v1, T#s8
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 17 << 1);
    // Two images per dispatch exhaust the image cache before the command pool
    // can flush the batch on its own.
    for (0..count / 2) |pair| {
        for (0..2) |member| {
            const descriptor = imageDescriptorWords(@intCast(0x4000 + (pair * 2 + member) * 256), 1, 1);
            for (descriptor, 0..) |word, component| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(member * 8 + component)), word);
        }
        try state.writeRegister(.shader, compute.userDataBase() + 16, @intCast(42 + pair % 200));
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    }
    // Earlier dirty views must remain on the GPU until a CPU consumer asks.
    try std.testing.expectEqual(@min(@as(usize, 1024), count, byte_budget / 4), renderer.storage_image_cache.items.len);
    try std.testing.expect(renderer.storage_image_cache_bytes <= byte_budget);
    if (count == 320 and count * 4 <= byte_budget)
        try std.testing.expect(renderer.storage_image_transfer == null);
    if (count == 320 and count * 4 <= byte_budget) try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x4000 .. 0x4000 + count * 256], 0));
    if (count == 320 and count * 4 <= byte_budget) {
        // Device-memory recovery cannot discard GPU-only contents. Complete
        // their consumers, age the entries, then reclaim most while protecting
        // one pinned image and one recently used image.
        try std.testing.expect(backend.vtable.release.?(backend.context, std.mem.zeroes(gpu.state.ReleaseMem)));
        renderer.storage_image_sequence += 8192;
        renderer.storage_image_cache.items[0].pin_count += 1;
        renderer.storage_image_cache.items[1].last_used_sequence = renderer.storage_image_sequence;
        const reclaimed = try renderer.reclaimColdStorageImageMemory(std.math.maxInt(u64));
        try std.testing.expect(reclaimed != 0);
        for (renderer.storage_image_cache.items, 0..) |cached, index|
            try std.testing.expectEqual(index < 2, cached.valid);
        try std.testing.expect(renderer.storage_image_cache.items[0].gpu_dirty);
        renderer.storage_image_cache.items[0].pin_count -= 1;
    }
    var pixel: [4]u8 = undefined;
    // Check every dispatch, including views evicted while later commands were
    // still being prepared. A capacity fallback must not silently drop writes.
    for (0..count) |i| {
        try std.testing.expect(backend.vtable.read(backend.context, 0x4000 + i * 256, &pixel));
        try std.testing.expectEqualSlices(u8, &.{ @intCast(42 + (i / 2) % 200), 0, 0, 0 }, &pixel);
    }
    for (renderer.storage_image_cache.items) |cached| try std.testing.expectEqual(@as(usize, 0), cached.pin_count);
    // Hundreds of independently dirty images use only one readback buffer.
    try std.testing.expectEqual(@as(u64, 4), renderer.storage_image_transfer.?.size);
}

fn runFragmentCoverageProbe(allocator: std.mem.Allocator) !void {
    for (0..3) |case| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        // The guest depth plane starts at the far value for LESS. An all-zero
        // plane is a real near-depth clear, even with general depth upload off.
        for (0..64 * 64) |i| guest.word(0x8000 + i * 4, @bitCast(@as(f32, 1)));
        const vertex = [_]u32{
            vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
            vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
            vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
            0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 255),  0x3e80_0000,
            vop1(1, 8, 242), 0xf800_08cf,      0x0807_0605,      0xf800_0201,
            0x0000_0005,     0xbf81_0000,
        };
        // The text alpha-test idiom saves EXEC, removes rejected lanes,
        // resumes WQM for derivatives, then publishes the saved mask via EXP.VM.
        var fragment = [_]u32{
            0xbea4_047e,     0xbefe_0a7e,     0xc808_0000,     0xc809_0001,
            vop1(1, 3, 128), 0x7c02_0702,     0x8aa4_6a24,     0xbf84_0007,
            0xbefe_0a24,     vop1(1, 0, 242), vop1(1, 1, 128), 0xbefe_0424,
            0xf800_180f,     0x0001_0100,     0xbf81_0000,     0xbefe_0480,
            0xf800_1800,     0,               0xbf81_0000,
        };
        if (case == 0) fragment[7] = 0xbf80_0000; // straight-line mixed coverage
        if (case == 2) fragment[3] = vop1(1, 2, 243); // all fragments rejected
        const blue = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 242), 0xf800_180f, 0x0101_0000, 0xbf81_0000 };
        for (vertex, 0..) |word, i| {
            guest.word(0x700 + i * 4, word);
            guest.word(0xc00 + i * 4, if (i == 15) 0x3f40_0000 else word);
        }
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        for (blue, 0..) |word, i| guest.word(0xb00 + i * 4, word);
        var state = gpu.State{};
        const vs = gpu.resources.ShaderStage.vertex.programRegisterBase();
        const ps = gpu.resources.ShaderStage.pixel.programRegisterBase();
        try state.writeRegister(.shader, vs, 7);
        try state.writeRegister(.shader, vs + 1, 0);
        try state.writeRegister(.shader, ps, 9);
        try state.writeRegister(.shader, ps + 1, 0);
        const context = [_][2]u32{
            .{ 0x318, 0x20 },            .{ 0x319, 7 },               .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 },         .{ 0x31d, 0 },
            .{ 0x390, 0 },               .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 0xf },             .{ 0x00c, 0 },
            .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },         .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },               .{ 0x205, 0 },
            .{ 0x204, 1 << 19 },         .{ 0x202, 0xcc0010 },        .{ 0x000, 0 },               .{ 0x007, 63 | (63 << 16) }, .{ 0x012, 0x80 },
            .{ 0x014, 0x80 },            .{ 0x01a, 0 },               .{ 0x01c, 0 },               .{ 0x011, 1 << 29 },         .{ 0x010, 0x183 },
            .{ 0x200, 0x16 },            .{ 0x00b, 0x3f800000 },      .{ 0x191, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        for ([_]f32{ 32, 32, -32, 32, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        const draw = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        // Rejecting alpha-tested fragments must preserve the target's old color.
        const left = 0x2000 + (32 * 64 + 24) * 4;
        const right = 0x2000 + (32 * 64 + 40) * 4;
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[left..][0..4], .little));
        try std.testing.expectEqual(@as(u32, if (case == 2) 0 else 0xff0000ff), std.mem.readInt(u32, guest.bytes[right..][0..4], .little));
        // A later triangle behind the text proves rejected pixels also left
        // depth untouched; writing transparent black would fail this check.
        try state.writeRegister(.shader, vs, 0xc);
        try state.writeRegister(.shader, ps, 0xb);
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0xffff0000), std.mem.readInt(u32, guest.bytes[left..][0..4], .little));
        try std.testing.expectEqual(@as(u32, if (case == 2) 0xffff0000 else 0xff0000ff), std.mem.readInt(u32, guest.bytes[right..][0..4], .little));
    }
    std.debug.print("Fragment coverage passed: straight/branched alpha test, null export, retained color and depth\n", .{});
}

fn runStencilOnlyUiProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_depth_transfer = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 255),  0x3e80_0000,
        vop1(1, 8, 242), 0xf800_08cf,      0x0807_0605,      0xf800_0201,
        0x0000_0005,     0xbf81_0000,
    };
    // The text alpha-test idiom saves EXEC, removes rejected lanes,
    // resumes WQM for derivatives, then publishes the saved mask via EXP.VM.
    const fragment = [_]u32{
        0xbea4_047e,     0xbefe_0a7e,     0xc808_0000,     0xc809_0001,
        vop1(1, 3, 128), 0x7c02_0702,     0x8aa4_6a24,     0xbf84_0007,
        0xbefe_0a24,     vop1(1, 0, 242), vop1(1, 1, 128), 0xbefe_0424,
        0xf800_180f,     0x0001_0100,     0xbf81_0000,     0xbefe_0480,
        0xf800_1800,     0,               0xbf81_0000,
    };

    const blue = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 242), 0xf800_180f, 0x0101_0000, 0xbf81_0000 };
    const red = [_]u32{ vop1(1, 0, 128), vop1(1, 1, 242), 0xf800_180f, 0x0100_0001, 0xbf81_0000 };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    for (blue, 0..) |word, i| guest.word(0xb00 + i * 4, word);
    for (red, 0..) |word, i| guest.word(0xc00 + i * 4, word);
    @memset(guest.bytes[0x10000..0x14000], 0xa5); // stale disabled Z allocation
    var state = gpu.State{};
    const vs = gpu.resources.ShaderStage.vertex.programRegisterBase();
    const ps = gpu.resources.ShaderStage.pixel.programRegisterBase();
    try state.writeRegister(.shader, vs, 7);
    try state.writeRegister(.shader, vs + 1, 0);
    try state.writeRegister(.shader, ps, 9);
    try state.writeRegister(.shader, ps + 1, 0);
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 },               .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 },    .{ 0x31d, 0 },
        .{ 0x390, 0 },               .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 0 },          .{ 0x00c, 0 },
        .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },         .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },          .{ 0x204, 1 << 19 },
        .{ 0x205, 0 },               .{ 0x202, 0xcc0010 },        .{ 0x191, 0 },               .{ 0x000, 2 },          .{ 0x007, 63 | (63 << 16) },
        .{ 0x010, 0 },               .{ 0x011, 0x20000181 },      .{ 0x012, 0x100 },           .{ 0x014, 0 },          .{ 0x013, 0x80 },
        .{ 0x015, 0x80 },            .{ 0x200, 3 | (7 << 8) },    .{ 0x10b, 3 << 4 },          .{ 0x10c, 0x01ffff01 }, .{ 0x00a, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, -32, 32, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    const backend = renderer.dcbBackend(guest.interface());
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const draw = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    // Clear S8 independently, then push the mask with all color writes off.
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try state.writeRegister(.context, 0x000, 0);
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try state.writeRegister(.shader, ps, 0xb);
    try state.writeRegister(.context, 0x08e, 0xf);
    try state.writeRegister(.context, 0x200, 3 | (2 << 8)); // stencil EQUAL; Z is disabled by its format
    try state.writeRegister(.context, 0x10b, 0);
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    const left = 0x2000 + (32 * 64 + 24) * 4;
    const right = 0x2000 + (32 * 64 + 40) * 4;
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[left..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xffff0000), std.mem.readInt(u32, guest.bytes[right..][0..4], .little));
    // The pop draw must remove the mask without erasing the UI's colors.
    try state.writeRegister(.context, 0x08e, 0);
    try state.writeRegister(.context, 0x200, 3 | (7 << 8));
    try state.writeRegister(.context, 0x10b, 3 << 4);
    try state.writeRegister(.context, 0x10c, 0x00ffff00);
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try state.writeRegister(.shader, ps, 0xc);
    try state.writeRegister(.context, 0x08e, 0xf);
    try state.writeRegister(.context, 0x200, 3 | (2 << 8));
    try state.writeRegister(.context, 0x10b, 0);
    try state.writeRegister(.context, 0x10c, 0x01ffff01);
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[left..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xffff0000), std.mem.readInt(u32, guest.bytes[right..][0..4], .little));
    try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x10000..0x14000], 0xa5));
    std.debug.print("Stencil-only UI passed: masked push/pop, clipped color, S8 transfers and untouched disabled Z\n", .{});

    const replacements = [_]struct { compare: u32, reference: u8, compare_mask: u8, write_mask: u8, op_value: u8, operation: u32, result: u8 }{
        .{ .compare = 7, .reference = 0, .compare_mask = 0xff, .write_mask = 0xff, .op_value = 0x48, .operation = 4, .result = 0x48 },
        .{ .compare = 2, .reference = 8, .compare_mask = 0x0f, .write_mask = 0xf0, .op_value = 0x88, .operation = 4, .result = 0x88 },
        .{ .compare = 1, .reference = 7, .compare_mask = 0x0f, .write_mask = 0xf0, .op_value = 0x27, .operation = 4, .result = 0x28 },
        .{ .compare = 7, .reference = 0x11, .compare_mask = 0xff, .write_mask = 0xff, .op_value = 0xaa, .operation = 3, .result = 0x11 },
    };
    for (replacements, 0..) |replacement, pass| {
        try state.writeRegister(.shader, ps, 9); // same clipped stencil geometry
        try state.writeRegister(.context, 0x08e, 0);
        try state.writeRegister(.context, 0x200, 3 | (replacement.compare << 8) | (replacement.compare << 20) | (1 << 7));
        try state.writeRegister(.context, 0x10b, (replacement.operation << 4) | (replacement.operation << 16));
        const mask: u32 = @as(u32, replacement.reference) | (@as(u32, replacement.compare_mask) << 8) |
            (@as(u32, replacement.write_mask) << 16) | (@as(u32, replacement.op_value) << 24);
        try state.writeRegister(.context, 0x10c, mask);
        try state.writeRegister(.context, 0x10d, mask);
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        try state.writeRegister(.shader, ps, if (pass % 2 == 0) 0xc else 0xb);
        try state.writeRegister(.context, 0x08e, 0xf);
        try state.writeRegister(.context, 0x200, 3 | (2 << 8));
        try state.writeRegister(.context, 0x10b, 0);
        try state.writeRegister(.context, 0x10c, 0x00ffff00 | @as(u32, replacement.result));
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[left..][0..4], .little));
        try std.testing.expectEqual(@as(u32, if (pass % 2 == 0) 0xff0000ff else 0xffff0000), std.mem.readInt(u32, guest.bytes[right..][0..4], .little));
    }
    std.debug.print("stencil operation values passed: distinct REPLACE_OP/TEST, masked EQUAL/LESS, both face states and subsequent stencil consumers\n", .{});

    // A depth reconstruction can keep both color attachments and a color
    // export bound without enabling stencil. TARGET_MASK=0 must still keep
    // every existing color byte while the depth plane receives the draw.
    const saved_colors = guest.bytes[0x2000..0x6000].*;
    for (0..64 * 64) |pixel| guest.word(0x10000 + pixel * 4, 0x3f800000);
    try state.writeRegister(.shader, ps, 0xc); // red export would erase the blue UI
    try state.writeRegister(.context, 0x08e, 0);
    try state.writeRegister(.context, 0x08f, 0xf);
    try state.writeRegister(.context, 0x010, 3); // linear D32
    try state.writeRegister(.context, 0x011, 0);
    try state.writeRegister(.context, 0x014, 0x100);
    try state.writeRegister(.context, 0x200, (1 << 1) | (1 << 2) | (7 << 4)); // depth ALWAYS, writes on, stencil off
    _ = try executor.execute(&draw);
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqualSlices(u8, &saved_colors, guest.bytes[0x2000..0x6000]);
    const depth_value: f32 = @bitCast(std.mem.readInt(u32, guest.bytes[0x10000 + (32 * 64 + 32) * 4 ..][0..4], .little));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), depth_value, 0.0001);
    std.debug.print("Zero-mask depth draw passed: color retained byte-for-byte, depth updated to {d}, stencil disabled\n", .{depth_value});
}

fn runIndirectDispatchProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    const guest = try allocator.create(SizedGuestMemory(524288));
    defer allocator.destroy(guest);
    guest.* = .{};
    const backend = renderer.dcbBackend(guest.interface());
    const arguments = 0x10000;
    const output = 0x60000;
    const producer_program = 0x1400;
    const consumer_program = 0x1800;
    const producer_code = [_]u32{
        vop1(1, 0, 128),            vop1(1, 1, 4),              vop1(1, 2, 129),
        mubuf(0x1c, 0, 1, 0, 0)[0], mubuf(0x1c, 0, 1, 0, 0)[1], mubuf(0x1c, 4, 2, 0, 0)[0],
        mubuf(0x1c, 4, 2, 0, 0)[1], mubuf(0x1c, 8, 2, 0, 0)[0], mubuf(0x1c, 8, 2, 0, 0)[1],
        0xbf81_0000,
    };
    const consumer_code = [_]u32{
        vop1(1, 0, 4), // Workgroup X follows the four user SGPRs.
        vop1(1, 1, 135),
        mubuf(0x1c, 0, 1, 0, 0)[0],
        mubuf(0x1c, 0, 1, 0, 0)[1],
        0xbf81_0000,
    };
    for (producer_code, 0..) |word, i| guest.word(producer_program + i * 4, word);
    for (consumer_code, 0..) |word, i| guest.word(consumer_program + i * 4, word);
    var producer = gpu.State{};
    var consumer = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    for ([_]*gpu.State{ &producer, &consumer }, 0..) |state, i| {
        try state.writeRegister(.shader, compute.programRegisterBase(), (if (i == 0) @as(u32, producer_program) else consumer_program) >> 8);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, if (i == 0) 5 << 1 else (4 << 1) | (1 << 7));
        for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
        // A large producer range keeps its GPU writes deferred until the
        // indirect command requests these twelve argument bytes.
        const descriptor = if (i == 0) [_]u32{ arguments, 4 << 16, 65536, 0 } else [_]u32{ output, 4 << 16, 16, 0 };
        for (descriptor, 0..) |word, n| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(n)), word);
    }
    var writer = gpu.DcbExecutor{ .state = &producer, .backend = backend, .allocator = allocator };
    var reader = gpu.DcbExecutor{ .state = &consumer, .backend = backend, .allocator = allocator };
    const direct = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    const relative = [_]u32{
        command(gpu.pm4.set_base, 3) | 2,      1,    arguments - 0x20, 0,
        command(gpu.pm4.dispatch_indirect, 2), 0x20, 0x41,
    };
    const absolute = [_]u32{ command(gpu.pm4.dispatch_indirect, 3), arguments, 0, 0x41 };
    for ([_]bool{ false, true }) |absolute_address| {
        for ([_]u32{ 3, 0, 5 }) |count| {
            @memset(guest.bytes[output..][0..64], 0xcd);
            try producer.writeRegister(.shader, compute.userDataBase() + 4, count);
            const previous_count = std.mem.readInt(u32, guest.bytes[arguments..][0..4], .little);
            _ = try writer.execute(&direct);
            try std.testing.expectEqual(previous_count, std.mem.readInt(u32, guest.bytes[arguments..][0..4], .little));
            if (absolute_address) {
                // ACB scene work copies counters through GDS before issuing
                // the indirect dispatch. Destroy the memory copy in between
                // so ignoring either DMA transfer cannot pass this check.
                const counters = [_]u32{
                    command(gpu.pm4.dma_data, 6), (3 << 29) | (1 << 20), arguments, 0, 0x100,     0, 12 | (1 << 31),
                    command(gpu.pm4.dma_data, 6), (2 << 29) | (3 << 20), 0,         0, arguments, 0, 12 | (1 << 31),
                    command(gpu.pm4.dma_data, 6), (1 << 29) | (3 << 20), 0x100,     0, arguments, 0, 12 | (1 << 31),
                };
                _ = try writer.execute(&counters);
            }
            _ = try reader.execute(if (absolute_address) &absolute else &relative);
            try renderer.flushPendingGuestWrites();
            try std.testing.expectEqual(count, std.mem.readInt(u32, guest.bytes[arguments..][0..4], .little));
            for (0..16) |lane| {
                const expected: u32 = if (lane < count) 7 else 0xcdcd_cdcd;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[output + lane * 4 ..][0..4], .little));
            }
        }
    }
    std.debug.print("indirect dispatch passed: GPU-produced dimensions, GDS counter transfers, relative/absolute addresses, nonzero offsets, zero work and changing counts\n", .{});
}

fn runUiAttachmentProbe(allocator: std.mem.Allocator) !void {
    for (0..8) |case| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        var vertex = [_]u32{
            vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
            vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
            vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
            0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
            0xf800_08cf,     0x0807_0605,      0xbf81_0000,
        };
        if (case >= 5) vertex[14] = vop1(1, 7, 241); // negative clip Z
        const fragment = [_]u32{ vop1(1, 0, 242), vop1(1, 1, 128), 0xf800_080f, 0x0001_0100, 0xbf81_0000 };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 7);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 9);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase() + 1, 0);
        const htile = case >= 2 and case < 5;
        const disable_color = case == 1 or case == 4;
        // Jurassic's stale reset binding has no HTILE. The HTILE cases
        // model Yotei's active depth surface and must retain depth tests.
        const context = [_][2]u32{
            .{ 0x318, 0x20 },            .{ 0x319, 7 },               .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
            .{ 0x390, 0 },               .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 0xf },     .{ 0x00c, 0 },
            .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },         .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },       .{ 0x205, 0 },
            .{ 0x000, 0 },               .{ 0x007, 0 },               .{ 0x012, 0x80 },            .{ 0x014, 0x80 },    .{ 0x01a, 0 },
            .{ 0x01c, 0 },               .{ 0x01e, 0 },               .{ 0x011, 1 << 29 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        try state.writeRegister(.context, 0x010, 0x183 | (if (htile) @as(u32, 1) << 29 else 0));
        try state.writeRegister(.context, 0x005, if (htile) 0x1c0 else 0);
        try state.writeRegister(.context, 0x200, 6 | (if (case == 3) @as(u32, 6) << 4 else @as(u32, 1) << 4));
        if (case != 5) try state.writeRegister(.context, 0x204, if (case == 6) 1 << 19 else 0);
        // Leave CB_COLOR_CONTROL absent in case zero, as in Jurassic.
        try state.writeRegister(.context, 0x00b, 0); // initial depth = 0
        if (case != 0) try state.writeRegister(.context, 0x202, 0xcc0000 | (if (disable_color) @as(u32, 0) else 0x10));
        for ([_]f32{ 32, 32, -32, 32, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        const expected: u32 = if (case == 0 or case == 3 or case == 5 or case == 7) 0xff0000ff else 0;
        const center = 0x2000 + (32 * 64 + 32) * 4;
        const actual = std.mem.readInt(u32, guest.bytes[center..][0..4], .little);
        if (actual != expected) std.debug.print("UI attachment case={d}: expected={x} actual={x}\n", .{ case, expected, actual });
        try std.testing.expectEqual(expected, actual);
        // With color explicitly disabled this is an active depth-only
        // writer, so the reset extent is recovered even without HTILE.
        const active_depth = htile or disable_color;
        try std.testing.expectEqual(@as(usize, if (active_depth) 1 else 0), renderer.depth_targets.items.len);
        if (active_depth) {
            try std.testing.expectEqual(@as(u32, 64), renderer.depth_targets.items[0].target.width);
            try std.testing.expectEqual(@as(u32, 64), renderer.depth_targets.items[0].target.height);
        }
    }
    std.debug.print("UI attachments passed: missing color/clip defaults, explicit disable/DX clip, stale depth and HTILE comparisons\n", .{});
}

fn runFragmentFirstActiveLaneProbe(allocator: std.mem.Allocator, scan_mask: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const vertex = [_]u32{
        0x34020a81,      0x36040a82, 0x36020282, 0x7e040d02, 0x7e060d01,
        0xd5410001,      0x03ce04f4, 0xd5410002, 0x03ce06f4, vop1(1, 0, 242),
        vop1(1, 3, 240), 0xf80008cf, 0x00030102, 0xbf810000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
        try state.writeRegister(.shader, stage.programRegisterBase(), program);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
        .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
        .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },             .{ 0x1b3, 0xf02 },   .{ 0x1b4, 0xf02 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 4, 4, -4, 4, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    for (0..@as(usize, if (scan_mask) 5 else 1)) |mode| for ([_]u9{ 129, 128, 129 }) |selected| {
        var fragment = std.ArrayList(u32).empty;
        defer fragment.deinit(allocator);
        try fragment.appendSlice(allocator, &.{
            vop1(7, 6, 258), vop2Source(0x1b, 6, 129, 6), // pixel X parity
            sop1(4, 20, 126), // preserve full EXEC
            0x7c000000 | (0xc2 << 17) | (6 << 9) | @as(u32, selected), // CMP_EQ_U32
            sop1(0x24, 22, 106), // select alternating columns in EXEC
        });
        if (scan_mask) {
            try fragment.append(allocator, sop1(4, 24, 126)); // copy EXEC to a saved scalar mask
            if (mode == 1) try fragment.append(allocator, 0x87808000 | (24 << 16) | 24); // saved &= 0
            if (mode == 2) {
                // Reusing a saved-mask SGPR for an integer must discard its
                // mask provenance, including a partial pair overwrite.
                try fragment.append(allocator, sop1(3, 24, 144)); // low=16; high retains saved mask
            }
            if (mode == 4) try fragment.appendSlice(allocator, &.{
                0xd7610010, 24 | (135 << 9), // spill mask low in v16 lane7
                0xd7610010, 25 | (136 << 9), // spill high in lane8
                sop1(4, 24, 128), // discard the scalar copy
                0xd7600018,
                272 | (135 << 9),
                0xd7600019,
                272 | (136 << 9),
            });
            if (mode == 3 or mode == 4) try fragment.append(allocator, sop1(3, 30, 128));
            const loop_start = fragment.items.len;
            try fragment.append(allocator, sop1(0x14, 12, 24)); // FF1 s12, saved mask
            if (mode == 1 or mode == 2) {
                const expected_bit: u32 = if (mode == 1) 193 else 132; // -1 or 4
                try fragment.append(allocator, 0xbf060000 | (expected_bit << 8) | 12);
                try fragment.append(allocator, 0x850c8081); // s12 = (scan == expected) ? 1 : 0
            } else try fragment.appendSlice(allocator, &.{ 0xd760000c, 262 | (12 << 9) }); // READLANE s12, v6, s12
            if (mode == 3 or mode == 4) {
                if (mode == 4) try fragment.appendSlice(allocator, &.{
                    0xd7610010, 126 | (135 << 9),
                    0xd7610010, 127 | (136 << 9),
                    0xd760001a, 272 | (135 << 9), // restore EXEC in s26:s27
                    0xd760001b, 272 | (136 << 9),
                });
                try fragment.appendSlice(allocator, &.{
                    if (mode == 4) 0x87981a18 else 0x87987e18, // saved &= restored EXEC on the back edge
                    0x801e811e, // counter++
                    0xbf06821e, // counter == 2
                });
                const branch: i32 = @as(i32, @intCast(loop_start)) - @as(i32, @intCast(fragment.items.len)) - 1;
                try fragment.append(allocator, 0xbf840000 | @as(u32, @as(u16, @bitCast(@as(i16, @intCast(branch))))));
            }
        } else try fragment.append(allocator, vop1(2, 12, 262));
        try fragment.appendSlice(allocator, &.{
            sop1(4, 126, 20), // restore all pixels before displaying the result
            vop1(6, 0, 12),
            vop1(1, 1, 128),
            vop1(1, 2, 242),
            0xf800180f,
            0x02010100,
            0xbf810000,
        });
        for (fragment.items, 0..) |word, i| guest.word(0x900 + i * 4, word);
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..64) |pixel| {
            const actual = std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 4 ..][0..4], .little);
            const expected: u32 = if (mode == 1 or mode == 2 or selected == 129) 0xff0000ff else 0xff000000;
            if (actual != expected) {
                std.debug.print("Fragment first-active mismatch mode={d} selection={d} pixel={d}: expected=0x{x} actual=0x{x}\n", .{ mode, selected - 128, pixel, expected, actual });
                return error.FragmentFirstActiveLaneMismatch;
            }
        }
    };
    std.debug.print("Fragment first active lane passed: alternating masks, saved-mask scans, empty masks, integer overwrites, lane spills and loop back edges\n", .{});
}

fn runFragmentPositionProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    // A covering triangle with clip W=1, 2 or 4 and Z=.5. SPI supplies
    // window-space XY and clip W, unlike Vulkan FragCoord.w=1/W.
    const vertex = [_]u32{
        0x34020a81,       0x36040a82,       0x36020282,      0x7e040d02, 0x7e060d01,
        0xd5410001,       0x03ce04f4,       0xd5410002,      0x03ce06f4, vop1(1, 0, 244),
        vop2(8, 1, 1, 0), vop2(8, 2, 2, 0), vop1(1, 3, 240), 0xf80008cf, 0x00030102,
        0xbf810000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
        try state.writeRegister(.shader, stage.programRegisterBase(), program);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
        .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
        .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    const Case = struct { allocated: u16, enabled: u16, first: u8 };
    const cases = [_]Case{
        .{ .allocated = 0xf02, .enabled = 0xf02, .first = 2 },
        .{ .allocated = 0xf8f, .enabled = 0xf02, .first = 10 },
        .{ .allocated = 0xf8f, .enabled = 0xb02, .first = 10 },
        .{ .allocated = 0xf8f, .enabled = 0x902, .first = 10 },
        .{ .allocated = 0xf02, .enabled = 0xf02, .first = 2 },
    };
    for ([_]u9{ 242, 244, 246 }, [_]f32{ 1, 2, 4 }) |clip_word, clip_w| for (0..4) |mode| for (cases, 0..) |case, case_index| {
        guest.word(0x700 + 9 * 4, vop1(1, 0, clip_word));
        const negative = mode & 1 != 0;
        const zero_to_one = mode & 2 != 0;
        const first: u9 = 256 + @as(u9, case.first);
        const fragment = [_]u32{
            // Preserve entry VGPRs across a loop before reading position.
            0xbe940380,                0x80148114,              0xbf0a8214,                   0xbf85fffd,
            // A masked write joins the original entry value on the other
            // half. Both incoming register values must have the same type.
            vop1(1, 28, 246),          0xbe96047e,              0x7c223800 | @as(u32, first), 0xbf880002,
            vop1(1, case.first, 255),  @bitCast(@as(f32, 1.5)), 0xbefe0416,                   vop1(1, 24, first),
            vop1(1, 25, first + 1),    vop1(1, 26, first + 2),  vop1(1, 27, first + 3),       vop1(1, 28, 255),
            @bitCast(@as(f32, 0.125)), vop2(8, 24, 24, 28),     vop2(8, 25, 25, 28),          vop2(8, 27, 27, 28),
            0xf800180f,                0x1b1a1918,              0xbf810000,
        };
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        try state.writeRegister(.context, 0x1b4, case.allocated);
        try state.writeRegister(.context, 0x1b3, case.enabled);
        try state.writeRegister(.context, 0x204, if (zero_to_one) 1 << 19 else 0);
        for ([_]f32{ 4, 4, if (negative) -4 else 4, 4, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..8) |y| for (0..8) |x| {
            const expected = [_]u8{
                if (x < 4) 48 else @intCast((x * 2 + 1) * 255 / 16),
                if (case.enabled & 0x200 != 0) @intCast((y * 2 + 1) * 255 / 16) else 0,
                if (case.enabled & 0x400 != 0) @intFromFloat((if (zero_to_one) 0.5 / clip_w else 0.5 + 0.25 / clip_w) * 255) else 0,
                @intFromFloat(clip_w * 255 / 8),
            };
            for (expected, guest.bytes[0x2000 + (y * 8 + x) * 4 ..][0..4], 0..) |want, actual, channel| {
                if (@abs(@as(i16, actual) - want) > 1) {
                    std.debug.print("fragment position case={d} negative={any} xy={d},{d} channel={d}: expected={d} actual={d}\n", .{ case_index, negative, x, y, channel, want, actual });
                    return error.FragmentPositionMismatch;
                }
            }
        };
    };
    std.debug.print("Fragment position inputs preserve allocation holes, viewport orientation, depth and clip W\n", .{});
}

fn runFragmentFaceProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    // A covering triangle used in both winding orders and viewport signs.
    const vertex = [_]u32{
        0x34020a81,       0x36040a82,       0x36020282,      0x7e040d02, 0x7e060d01,
        0xd5410001,       0x03ce04f4,       0xd5410002,      0x03ce06f4, vop1(1, 0, 244),
        vop2(8, 1, 1, 0), vop2(8, 2, 2, 0), vop1(1, 3, 240), 0xf80008cf, 0x00030102,
        0xbf810000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
        try state.writeRegister(.shader, stage.programRegisterBase(), program);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
        .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
        .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    const Case = struct { allocated: u16, enabled: u16, face: u8 };
    const cases = [_]Case{
        .{ .allocated = 0x1302, .enabled = 0x1302, .face = 4 },
        .{ .allocated = 0x1f8f, .enabled = 0x1302, .face = 14 },
        .{ .allocated = 0x1f8f, .enabled = 0x0302, .face = 14 },
    };
    for (0..16) |mode| for (cases, 0..) |case, case_index| {
        const negative = mode & 1 != 0;
        const clockwise = mode & 2 != 0;
        const reverse = mode & 4 != 0;
        const all_bits = mode & 8 != 0;
        const first: u9 = 256 + @as(u9, case.face);
        // Same geometry, reversed index order, so both faces are observable.
        guest.word(0x700 + 14 * 4, if (reverse) 0x00030201 else 0x00030102);
        const fragment = [_]u32{
            // Preserve the system value through a loop before exporting it.
            0xbe940380,                              0x80148114, 0xbf0a8214, 0xbf85fffd,
            vop1(if (all_bits) 6 else 1, 24, first),
            vop1(1, 25, 240), // .5
            if (all_bits) vop1(1, 24, 280) else vop2(8, 24, 24, 25),
            if (all_bits) vop1(1, 24, 280) else vop2(3, 24, 24, 25),
            vop1(1, 25, 242),
            vop1(1, 26, 128),
            vop1(1, 27, 242),
            0xf800180f,
            0x1b1a1918,
            0xbf810000,
        };
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        try state.writeRegister(.context, 0x1b4, case.allocated);
        try state.writeRegister(.context, 0x1b3, case.enabled);
        try state.writeRegister(.context, 0x1b8, if (all_bits) 1 << 24 else 0);
        try state.writeRegister(.context, 0x205, if (clockwise) 1 << 2 else 0);
        for ([_]f32{ 4, 4, if (negative) -4 else 4, 4, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        // POS vertices are (-2,-2), (6,-2), (-2,6). Vulkan's framebuffer
        // signed area is negative for this order with a positive viewport.
        const front = (clockwise != negative) != reverse;
        const expected: u8 = if (case.enabled & 0x1000 == 0) (if (all_bits) @as(u8, 0) else 128) else if (front) 255 else 0;
        for (0..8) |y| for (0..8) |x| {
            const pixel = guest.bytes[0x2000 + (y * 8 + x) * 4 ..][0..4];
            if (@abs(@as(i16, pixel[0]) - expected) > 1 or pixel[1] != 255 or pixel[2] != 0 or pixel[3] != 255) {
                std.debug.print("fragment face case={d} mode={d} xy={d},{d}: expected={d} actual={any}\n", .{ case_index, mode, x, y, expected, pixel.* });
                return error.FragmentFaceMismatch;
            }
        };
    };
    std.debug.print("Fragment face inputs preserve allocation holes, disabled inputs, signed/integer encodings, winding and viewport orientation\n", .{});
}

fn runGuestCullingProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |honor| for (0..4) |cull| for (0..8) |mode| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        renderer.honor_guest_culling = honor;
        var guest = GuestMemory{};
        // A covering triangle used in both winding orders and viewport signs.
        const vertex = [_]u32{
            0x34020a81,       0x36040a82,       0x36020282,      0x7e040d02, 0x7e060d01,
            0xd5410001,       0x03ce04f4,       0xd5410002,      0x03ce06f4, vop1(1, 0, 244),
            vop2(8, 1, 1, 0), vop2(8, 2, 2, 0), vop1(1, 3, 240), 0xf80008cf, 0x00030102,
            0xbf810000,
        };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        var state = gpu.State{};
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
            try state.writeRegister(.shader, stage.programRegisterBase(), program);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        }
        const context = [_][2]u32{
            .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
            .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
            .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
            .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        const case = .{ .allocated = @as(u16, 0x1302), .enabled = @as(u16, 0x1302), .face = @as(u8, 4) };
        const case_index = cull;
        const negative = mode & 1 != 0;
        const clockwise = mode & 2 != 0;
        const reverse = mode & 4 != 0;
        const all_bits = true;
        const first: u9 = 256 + @as(u9, case.face);
        // Same geometry, reversed index order, so both faces are observable.
        guest.word(0x700 + 14 * 4, if (reverse) 0x00030201 else 0x00030102);
        const fragment = [_]u32{
            // Preserve the system value through a loop before exporting it.
            0xbe940380,                              0x80148114, 0xbf0a8214, 0xbf85fffd,
            vop1(if (all_bits) 6 else 1, 24, first),
            vop1(1, 25, 240), // .5
            if (all_bits) vop1(1, 24, 280) else vop2(8, 24, 24, 25),
            if (all_bits) vop1(1, 24, 280) else vop2(3, 24, 24, 25),
            vop1(1, 25, 242),
            vop1(1, 26, 128),
            vop1(1, 27, 242),
            0xf800180f,
            0x1b1a1918,
            0xbf810000,
        };
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        try state.writeRegister(.context, 0x1b4, case.allocated);
        try state.writeRegister(.context, 0x1b3, case.enabled);
        try state.writeRegister(.context, 0x1b8, if (all_bits) 1 << 24 else 0);
        try state.writeRegister(.context, 0x205, @as(u32, @intCast(cull)) | (if (clockwise) @as(u32, 1) << 2 else 0));
        for ([_]f32{ 4, 4, if (negative) -4 else 4, 4, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        // Same signed-area oracle as the face-input probe, independent of
        // the backend's conversion of the guest FACE register.
        const front = (clockwise != negative) != reverse;
        const culled = honor and cull & (if (front) @as(usize, 1) else 2) != 0;
        const expected: u8 = if (!culled and front) 255 else 0;
        for (0..8) |y| for (0..8) |x| {
            const pixel = guest.bytes[0x2000 + (y * 8 + x) * 4 ..][0..4];
            if (@abs(@as(i16, pixel[0]) - expected) > 1 or pixel[1] != (if (culled) @as(u8, 0) else 255) or pixel[2] != 0 or pixel[3] != (if (culled) @as(u8, 0) else 255)) {
                std.debug.print("guest culling case={d} mode={d} xy={d},{d}: expected={d} actual={any}\n", .{ case_index, mode, x, y, expected, pixel.* });
                return error.GuestCullingMismatch;
            }
        };
    };
    std.debug.print("Guest face culling passed: none/front/back/both, both windings and viewport signs, diagnostic opt-out\n", .{});
}

fn runFullscreenOrientationProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |indexed| try runFullscreenOrientationCase(allocator, indexed);
    std.debug.print("fullscreen orientation passed: procedural triangle and buffered indexed quad, both viewport signs, runtime UV scale/bias, guest-memory/resident sources and masked draws\n", .{});
}

/// OXIDE resolves a scaled scene from a 4K allocation with three indexed
/// corners. Matching those corners must not bypass the VS's UV transform.
fn runFullscreenCornerScaleProbe(allocator: std.mem.Allocator) !void {
    const width = 3840;
    const height = 2160;
    const source = 0x2200000;
    const destination = 0x20000;
    const Memory = SizedGuestMemory(72 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var memory = guest.interface();
    memory.shader_header = struct {
        fn header(_: ?*anyopaque, program: u64) ?u64 {
            return if (program == 0x700) 0xe000 else null;
        }
    }.header;
    // Position metadata makes this the same resource-backed corner path as
    // a title's AGC vertex table, including rectangle completion.
    guest.word(0xe008, 0xe100);
    guest.word(0xe030, 0xe200);
    guest.word(0xe050, 1);
    guest.word(0xe100, 0xe180);
    guest.word(0xe12c, 11);
    @memset(guest.bytes[0xe180..0xe196], 0xff);
    std.mem.writeInt(u16, guest.bytes[0xe190..][0..2], 8, .little);
    std.mem.writeInt(u16, guest.bytes[0xe194..][0..2], 10, .little);
    guest.word(0xe200, 4 << 16);
    guest.word(0xe800, 77 << 5);
    for ([_]u32{ 0x14000, 32 << 16, 3, (77 << 12) | 0xfac }, 0..) |word, i|
        guest.word(0xf000 + i * 4, word);
    const renderer = try allocator.create(vulkan.Renderer);
    defer allocator.destroy(renderer);
    renderer.* = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();

    const position = mubuf(0x0e, 0, 0, 5, 12);
    const uv = mubuf(0x0d, 16, 8, 5, 12);
    const vertex = [_]u32{
        position[0], position[1], uv[0], uv[1],
        0xf4280004, 0xfa000000, // runtime scale.xy, bias.xy from V#s8
        0xbf8c0070,
        0xd5410008, 0x00080108, // u = u*s0+s2
        0xd5410009, 0x000c0309, // v = v*s1+s3
        0xf80008cf, 0x03020100,
        0xf8000203, 0x00000908,
        0xbf810000,
    };
    const fragment = [_]u32{ 0xbfa00001, 0xbefc0310, 0xc8100000, 0xc8140100, 0xc8110001, 0xc8150101, 0xf0900f08, 0x00400004, 0xbf8c3f70, 0x5e000300, 0x5e020702, 0xf8001c0f, 0x00000100, 0xbf810000 };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    const vertices = [_][8]f32{
        .{ -1, -1, 0, 1, 0, 1, 0, 0 },
        .{ -1, 1, 0, 1, 0, 0, 0, 0 },
        .{ 1, -1, 0, 1, 1, 1, 0, 0 },
    };
    for (vertices, 0..) |values, i| for (values, 0..) |value, component|
        guest.word(0x14000 + i * 32 + component * 4, @bitCast(value));
    guest.word(0x15000, 0x00010000);
    guest.word(0x15004, 2);

    const image = sampledImageDescriptorWords(source, width, height);
    const layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    const surface = try layout.base();
    for (0..height) |y| for (0..width) |x| {
        // Coarse cells avoid floating-point nearest-sampling boundary ties.
        const color: u32 = 0xff330000 | (@as(u32, @intCast(x / 240)) << 8) | @as(u32, @intCast(y / 135));
        guest.word(source + @as(usize, @intCast(try surface.sourceByteOffset(@intCast(x), @intCast(y), 0, 0))), color);
    };
    var state = gpu.State{};
    const vertex_stage = gpu.resources.ShaderStage.export_shader;
    const user_base = gpu.resources.ShaderStage.geometry.userDataBase();
    const pixel_stage = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, vertex_stage.programRegisterBase(), 7);
    try state.writeRegister(.shader, vertex_stage.programRegisterBase() + 1, 0);
    // NGG reserves s0:s7; GS USER_DATA[0] is the shader's s8.
    try state.writeRegister(.shader, user_base - 1, 12 << 1);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase(), 9);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase() + 3, 12 << 1);
    for ([_]u32{ 0x12000, 0, 16, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, user_base + @as(u32, @intCast(i)), word);
    for ([_]u32{ 0x14000, 32 << 16, 3, (77 << 12) | 0xfac }, 0..) |word, i|
        try state.writeRegister(.shader, user_base + 4 + @as(u32, @intCast(i)), word);
    for ([_]u32{ 0xf000, 0, 0xe800, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, user_base + 8 + @as(u32, @intCast(i)), word);
    for (image, 0..) |word, i| try state.writeRegister(.shader, pixel_stage.userDataBase() + @as(u32, @intCast(i)), word);
    for (0..4) |i| try state.writeRegister(.shader, pixel_stage.userDataBase() + 8 + @as(u32, @intCast(i)), 0);
    const context = [_][2]u32{
        .{ 0x318, destination >> 8 },        .{ 0x319, 0 },                                  .{ 0x31b, 0 },                      .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
        .{ 0x390, 0 },                       .{ 0x3b0, ((width - 1) << 14) | (height - 1) }, .{ 0x3b8, 1 << 24 },                .{ 0x08e, 0xf },     .{ 0x00c, 0 },
        .{ 0x00d, width | (height << 16) },  .{ 0x094, 1 << 31 },                            .{ 0x095, width | (height << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },                                  .{ 0x205, 0 },                      .{ 0x191, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(memory), .allocator = allocator };
    const transforms = [_][4]f32{
        .{ 0.75, 0.75, 0, 0 }, // 2880x1620 -> 3840x2160
        .{ 0.5, 0.5, 0.25, 0.25 },
        .{ 0.75, -0.75, 0, 0.75 },
        .{ 1, 1, 0, 0 },
    };
    for (transforms, 0..) |transform, case| {
        for ([_]f32{ width / 2, width / 2, -height / 2, height / 2, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        for (transform, 0..) |value, i| guest.word(0x12000 + i * 4, @bitCast(value));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_2, 5), 3, 0x15000, 0, 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        for (renderer.reported_shader_failures) |failure| try std.testing.expect(failure == null);
        try renderer.flushPendingGuestWrites();
        for (0..height) |y| for (0..width) |x| {
            const sx: usize = @intFromFloat((@as(f64, @floatFromInt(x)) + 0.5) * transform[0] + width * transform[2]);
            const sy: usize = @intFromFloat((@as(f64, @floatFromInt(y)) + 0.5) * transform[1] + height * transform[3]);
            const expected: u32 = 0xff330000 | (@as(u32, @intCast(sx / 240)) << 8) | @as(u32, @intCast(sy / 135));
            const actual = std.mem.readInt(u32, guest.bytes[destination + (y * width + x) * 4 ..][0..4], .little);
            if (actual != expected) {
                std.debug.print("4K corner resolve case={d} pixel={d},{d}: expected={x} actual={x}\n", .{ case, x, y, expected, actual });
                return error.FullscreenCornerScaleMismatch;
            }
        };
    }
    std.debug.print("4K indexed corner resolves preserve runtime UV scaling, cropping and inversion: four complete frames verified\n", .{});
}

noinline fn runFullscreenOrientationCase(allocator: std.mem.Allocator, indexed: bool) !void {
    const renderer = try allocator.create(vulkan.Renderer);
    defer allocator.destroy(renderer);
    renderer.* = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    try checkFullscreenDraw(allocator, renderer, indexed);
}

fn checkFullscreenDraw(allocator: std.mem.Allocator, renderer: *vulkan.Renderer, indexed: bool) !void {
    var guest = GuestMemory{};
    // Procedural triangle: POS.y = 2*y-1, PARAM0.y = (1-y)*scale+bias.
    // A negative viewport therefore does not imply flipped texture rows.
    const procedural_vertex = [_]u32{ 0x34020a81, 0x36040a82, 0x7e0002f2, 0xf4280004, 0xfa000000, 0x36020282, 0x7e040d02, 0x7e060d01, 0xd5410001, 0x03ce04f4, 0x080804f2, 0xd5410002, 0x03ce06f4, 0xbf8cc07f, 0xd5410003, 0x00080103, 0xd5410004, 0x000c0304, 0xf80008cf, 0x00000102, 0xf8000203, 0x00000403, 0xbf810000 };
    const fetch = mubuf(0x0e, 0, 0, 5, 12);
    const buffered_vertex = [_]u32{
        fetch[0], fetch[1], // V#s12: clip x/y and UV, indexed by the guest vertex ID
        0xf4280004, 0xfa000000, // runtime UV scale/bias from V#s8
        0xbf8c0070,
        0xd5410002, 0x00080102, // u = u*s0+s2
        0xd5410003, 0x000c0303, // v = v*s1+s3
        vop1(1, 4, 128), vop1(1, 6, 242), // z=0, w=1
        0xf80008cf,      0x06040100,
        0xf8000203,      0x00000302,
        0xbf810000,
    };
    const vertex: []const u32 = if (indexed) &buffered_vertex else &procedural_vertex;
    const fragment = [_]u32{ 0xbfa00001, 0xbefc0310, 0xc8100000, 0xc8140100, 0xc8110001, 0xc8150101, 0xf0900f08, 0x00400004, 0xbf8c3f70, 0x5e000300, 0x5e020702, 0xf8001c0f, 0x00000100, 0xbf810000 };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    const image = sampledImageDescriptorWords(0x8000, 8, 8);
    const layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    const surface = try layout.base();
    for (0..8) |y| for (0..8) |x| {
        guest.word(0x8000 + @as(usize, @intCast(try surface.sourceByteOffset(@intCast(x), @intCast(y), 0, 0))), 0xff110000 | (@as(u32, @intCast(x * 30)) << 8) | @as(u32, @intCast(10 + y * 30)));
    };
    var state = gpu.State{};
    const vertex_stage = gpu.resources.ShaderStage.vertex;
    const pixel_stage = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, vertex_stage.programRegisterBase(), 7);
    try state.writeRegister(.shader, vertex_stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, vertex_stage.programRegisterBase() + 3, (if (indexed) @as(u32, 16) else 12) << 1);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase(), 9);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel_stage.programRegisterBase() + 3, 12 << 1);
    for ([_]u32{ 0x12000, 0, 16, 0 }, 0..) |word, i|
        try state.writeRegister(.shader, vertex_stage.userDataBase() + 8 + @as(u32, @intCast(i)), word);
    if (indexed) {
        for ([_]u32{ 0x14000, 16 << 16, 4, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, vertex_stage.userDataBase() + 12 + @as(u32, @intCast(i)), word);
        const vertices = [_][4]f32{
            .{ -1, -1, 0, 1 }, .{ -1, 1, 0, 0 },
            .{ 1, 1, 1, 0 },   .{ 1, -1, 1, 1 },
        };
        for (vertices, 0..) |values, i| for (values, 0..) |value, component|
            guest.word(0x14000 + i * 16 + component * 4, @bitCast(value));
        guest.word(0x15000, 0x00010000);
        guest.word(0x15004, 0x00020002);
        guest.word(0x15008, 0x00000003);
    }
    for (image, 0..) |word, i| try state.writeRegister(.shader, pixel_stage.userDataBase() + @as(u32, @intCast(i)), word);
    for (0..4) |i| try state.writeRegister(.shader, pixel_stage.userDataBase() + 8 + @as(u32, @intCast(i)), 0);
    const context = [_][2]u32{
        .{ 0x319, 0 }, .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 },                 .{ 0x31d, 0 },
        .{ 0x390, 0 }, .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },                 .{ 0x08e, 0xf },
        .{ 0x00c, 0 }, .{ 0x00d, 8 | (8 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 8 | (8 << 16) },
        .{ 0x1e0, 0 }, .{ 0x200, 0 },             .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 }, .{ 0x191, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    const procedural_stream = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    const indexed_stream = [_]u32{ command(gpu.pm4.draw_index_2, 5), 4, 0x15000, 0, 6, 0 };
    const stream: []const u32 = if (indexed) &indexed_stream else &procedural_stream;
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    for (0..8) |case| {
        // Repeat through a resident render target, as in a multipass UI.
        if (case == 4) for (sampledImageDescriptorWords(0x2000, 8, 8), 0..) |word, i|
            try state.writeRegister(.shader, pixel_stage.userDataBase() + @as(u32, @intCast(i)), word);
        const negative_viewport = case % 4 < 2;
        const reverse_uv = case % 2 != 0;
        const destination = 0x2000 + case * 0x400;
        try state.writeRegister(.context, 0x318, @intCast(destination >> 8));
        for ([_]f32{ 4, 4, if (negative_viewport) -4 else 4, 4, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        for ([_]f32{ 1, if (reverse_uv) -1 else 1, 0, if (reverse_uv) 1 else 0 }, 0..) |value, i|
            guest.word(0x12000 + i * 4, @bitCast(value));
        _ = try executor.execute(stream);
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (0..8) |y| for (0..8) |x| {
            const source_y = if (negative_viewport != reverse_uv) y else 7 - y;
            const expected: u32 = 0xff110000 | (@as(u32, @intCast(x * 30)) << 8) | @as(u32, @intCast(10 + source_y * 30));
            const actual = std.mem.readInt(u32, guest.bytes[destination + (y * 8 + x) * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("fullscreen orientation indexed={any} case={d} pixel={d},{d}: expected={x} actual={x}\n", .{ indexed, case, x, y, expected, actual });
            try std.testing.expectEqual(expected, actual);
        };
        if (case == 6) {
            // A later stencil-only quad can keep this copy PS and source
            // bound. The indexed fullscreen shortcut must honor MASK=0.
            guest.word(0x13000, 0x00010000);
            guest.word(0x13004, 0x00000002);
            guest.word(0x13008, 0x00020001);
            try state.writeRegister(.context, 0x08e, 0);
            try state.writeRegister(.context, 0x200, 1);
            const masked = [_]u32{ command(gpu.pm4.draw_index_2, 5), 6, 0x13000, 0, 6, 0 };
            _ = try executor.execute(&masked);
            if (renderer.last_draw_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            for (0..8) |y| for (0..8) |x| {
                const expected: u32 = 0xff110000 | (@as(u32, @intCast(x * 30)) << 8) | @as(u32, @intCast(10 + (7 - y) * 30));
                try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[destination + (y * 8 + x) * 4 ..][0..4], .little));
            };
            try state.writeRegister(.context, 0x08e, 0xf);
            try state.writeRegister(.context, 0x200, 0);
        }
    }
}

fn runConstantBufferFillProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |timeline| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline, .defer_small_storage_writes = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        try renderer.probeFillOverwrite();
    }
    const linear = [_]u32{ 0xd7460000, 0x04010c08, 0xf4201a82, 0xfa000000, 0xbf8cc07f, 0x7e02026a, 0xe0102000, 0x80000100, 0xbf810000 };
    const bounded = [_]u32{ 0x8f6a8608, 0xf42c0202, 0xfa000010, 0xbf8cc07f, 0xd76d0000, 0x0400d408, 0x7da8000c, 0xbf880006, 0xf4201a82, 0xfa000000, 0xbf8cc07f, 0x7e02026a, 0xe0102000, 0x80000100, 0xbf810000 };
    for ([_][]const u32{ &linear, &bounded }, 0..) |code, shape| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        const backend = renderer.dcbBackend(guest.interface());
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        // A harmless leading NOP keeps the reference on the SPIR-V path.
        guest.word(0x200, 0xbf800000);
        for (code, 0..) |word, i| guest.word(0x204 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
        const userdata = [_]u32{ 0x2000, 4 << 16, 128, (20 << 12) | 4, 0x1000, 16 << 16, 3, (77 << 12) | 0xfac };
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
        for ([_][3]u32{ .{ 0, 128, 2 }, .{ 7, 90, 1 }, .{ 125, 160, 1 }, .{ 200, 220, 1 }, .{ 0, 0, 1 } }, 0..) |bounds, case| {
            const value: u32 = if (case == 0) 0 else 0xa17b392d;
            var reference: [512]u8 = undefined;
            for ([_]u32{ 2, 1 }) |program| {
                const seed = [_]u8{0xab} ** 512;
                try std.testing.expect(backend.vtable.write(backend.context, 0x2000, &seed));
                var controls: [48]u8 = @splat(0);
                std.mem.writeInt(u32, controls[0..4], value, .little);
                std.mem.writeInt(u32, controls[16..20], bounds[0], .little);
                std.mem.writeInt(u32, controls[32..36], bounds[1], .little);
                try std.testing.expect(backend.vtable.write(backend.context, 0x1000, &controls));
                try state.writeRegister(.shader, 0x20c, program);
                const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ bounds[2], 1, 1 });
                try std.testing.expectEqual(program == 1, report.spirv_words == 0);
                try renderer.flushPendingGuestWrites();
                const actual = guest.bytes[0x2000..0x2200];
                if (program == 2) @memcpy(&reference, actual) else try std.testing.expectEqualSlices(u8, &reference, actual);
                const first = if (shape == 0) 0 else bounds[0];
                const end = @min(128, @min(first + bounds[2] * 64, if (shape == 0) 128 else bounds[1]));
                for (0..128) |i| try std.testing.expectEqual(if (i >= first and i < end) value else @as(u32, 0xabababab), std.mem.readInt(u32, actual[i * 4 ..][0..4], .little));
            }
        }
    }
    std.debug.print("constant buffer fills passed: zero/nonzero, bounded prefix, offsets, descriptor limits, empty dispatches and SPIR-V agreement\n", .{});
}

fn runBufferTargetCoherenceProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |deferred| for ([_]u32{ 8, 256 }) |extent| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = deferred });
        defer renderer.deinit();
        var guest = SizedGuestMemory(512 * 1024){};
        const center = 0x2000 + (extent / 2 * extent + extent / 2) * 4;
        const vertex = [_]u32{
            vop1(6, 1, 261), vop1(1, 2, 255),  0x3f800000,       vop2(4, 3, 1, 2),
            vop1(1, 4, 255), 0x3f400000,       vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
            vop1(1, 7, 255), 0xbfc00000,       vop2(8, 6, 6, 7), vop1(1, 8, 255),
            0x3f400000,      vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
            0xf80008cf,      0x08070605,       0xbf810000,
        };
        const fragment = [_]u32{ vop1(1, 0, 242), vop1(1, 1, 128), vop1(1, 2, 128), vop1(1, 3, 242), 0xf800080f, 0x03020100, 0xbf810000 };
        const store = mubuf(0x1c, 0, 1, 0, 0);
        const fill = [_]u32{ 0xd7460000, 0x04010c05, vop1(1, 1, 4), store[0], store[1], 0xbf810000 };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        for (fill, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel, .compute }, [_]u32{ 7, 9, 1 }) |stage, program| {
            try state.writeRegister(.shader, stage.programRegisterBase(), program);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        }
        try state.writeRegister(.shader, 0x213, (5 << 1) | (1 << 7));
        const context = [_][2]u32{
            .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
            .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
            .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
            .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        try state.writeRegister(.context, 0x3b0, ((extent - 1) << 14) | (extent - 1));
        try state.writeRegister(.context, 0x00d, extent | (extent << 16));
        try state.writeRegister(.context, 0x095, extent | (extent << 16));
        const half_extent: f32 = @floatFromInt(extent / 2);
        for ([_]f32{ half_extent, half_extent, half_extent, half_extent, 1, 0 }, 0..) |value, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        const draw = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        // The compute fill overwrites an already resident attachment. The
        // following triangle must keep the new fill outside its coverage.
        for ([_]u32{ 0xff563412, 0xffab8967, 0xff563412 }) |color| {
            for ([_]u32{ 0x2000, 4 << 16, extent * extent, 0, color }, 0..) |word, i|
                try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ extent * extent / 64, 1, 1 });
            _ = try executor.execute(&draw);
            if (renderer.last_draw_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            const actual = std.mem.readInt(u32, guest.bytes[0x2000..][0..4], .little);
            std.debug.print("buffer target coherence deferred={any} extent={d}: expected=0x{x} actual=0x{x}\n", .{ deferred, extent, color, actual });
            try std.testing.expectEqual(color, actual);
            try std.testing.expectEqual(@as(u32, 0xff0000ff), std.mem.readInt(u32, guest.bytes[center..][0..4], .little));
        }
        // Leave a new green triangle only on the GPU, then write one pixel
        // through the same full-buffer view. The other invocations are
        // absent, so the untouched centre must come from that latest draw.
        guest.word(0x900, vop1(1, 0, 128));
        guest.word(0x904, vop1(1, 1, 242));
        _ = try executor.execute(&draw);
        if (renderer.last_draw_error) |err| return err;
        try std.testing.expectEqual(@as(u32, 0xff0000ff), std.mem.readInt(u32, guest.bytes[center..][0..4], .little));
        try state.writeRegister(.shader, 0x244, 0xff765432);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0xff765432), std.mem.readInt(u32, guest.bytes[0x2000..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xff00ff00), std.mem.readInt(u32, guest.bytes[center..][0..4], .little));
    };
    std.debug.print("buffer target coherence passed: eager/deferred fills survive attachment reuse, partial stores retain latest GPU pixels\n", .{});
}

fn runResidentTargetReuseProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |timeline| {
        for ([_]usize{ 64, 128 }) |limit| try runResidentTargetReuseAtLimit(allocator, limit, timeline);
    }
}

fn runResidentTargetReuseAtLimit(allocator: std.mem.Allocator, limit: usize, timeline: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline, .render_target_cache_limit = limit });
    defer renderer.deinit();
    var guest = SizedGuestMemory(256 * 1024){};
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        0xf800_08cf,     0x0807_0605,      0xbf81_0000,
    };
    const fragment = [_]u32{
        vop1(1, 0, 242), vop1(1, 1, 128), vop1(1, 2, 128), vop1(1, 3, 242),
        0xf800_080f,     0x0302_0100,     0xbf81_0000,
    };
    const sample = [_]u32{
        vop1(1, 4, 240), vop1(1, 5, 240), // sample the center of the old target
        0xf080_0f08, 0x0061_0004, // image_sample v0:v3, v4:v5, s4:s11, s12:s15
        0xf800_080f, 0x0302_0100,
        0xbf81_0000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    for (sample, 0..) |word, i| guest.word(0xa00 + i * 4, word);
    var state = gpu.State{};
    const pixel = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 7);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel.programRegisterBase(), 9);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 1, 0);
    const context = [_][2]u32{
        .{ 0x319, 0 }, .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 },                 .{ 0x31d, 0 },
        .{ 0x390, 0 }, .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },                 .{ 0x08e, 0xf },
        .{ 0x00c, 0 }, .{ 0x00d, 8 | (8 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 8 | (8 << 16) },
        .{ 0x1e0, 0 }, .{ 0x200, 0 },             .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 4, 4, 4, 4, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    const stream = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    // Fill the cache with independent attachments. The source becomes its oldest
    // entry, then the next draw samples it while allocating a new destination.
    for (0..limit) |i| {
        try state.writeRegister(.context, 0x318, @intCast((0x2000 + i * 0x400) >> 8));
        _ = try executor.execute(&stream);
        if (renderer.last_draw_error) |err| return err;
    }
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(limit, renderer.render_targets.items.len);
    const original = renderer.render_targets.items[0].image.handle;
    // A second frame's working set must fit without any allocation misses,
    // including attachments beyond the old 64-entry ceiling.
    const misses = renderer.frame_profile.render_target_misses;
    for (0..limit) |i| {
        const handle = renderer.render_targets.items[i].image.handle;
        try state.writeRegister(.context, 0x318, @intCast((0x2000 + i * 0x400) >> 8));
        _ = try executor.execute(&stream);
        if (renderer.last_draw_error) |err| return err;
        try std.testing.expectEqual(handle, renderer.render_targets.items[i].image.handle);
    }
    try std.testing.expectEqual(misses, renderer.frame_profile.render_target_misses);
    const descriptors = [_]u32{ 0x20, (56 << 20) | (3 << 30), 1 | (7 << 14), 0x9000_0fac, 0, 0, 0, 0, 0, 0, 0, 0 };
    for (descriptors, 0..) |word, i|
        try state.writeRegister(.shader, pixel.userDataBase() + 4 + @as(u32, @intCast(i)), word);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 3, 16 << 1);
    try state.writeRegister(.shader, pixel.programRegisterBase(), 0xa);
    for (limit..limit + 4) |i| {
        const destination = 0x2000 + i * 0x400;
        try state.writeRegister(.context, 0x318, @intCast(destination >> 8));
        _ = try executor.execute(&stream);
        if (renderer.last_draw_error) |err| return err;
        try std.testing.expectEqual(limit, renderer.render_targets.items.len);
        var retained = false;
        for (renderer.render_targets.items) |target| {
            if (target.image.handle == original) retained = true;
            try std.testing.expectEqual(@as(usize, 0), target.pin_count);
        }
        try std.testing.expect(retained);
        try renderer.flushPendingGuestWrites();
        const center = destination + (4 * 8 + 4) * 4;
        try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, guest.bytes[center..][0..4]);
    }
    // Seed a previously used attachment again while its preceding draw is
    // queued. Ring slices must preserve every upload until its draw; compare
    // every pixel with the independent transient-buffer path, including pixels
    // outside the triangle that must retain their new CPU-authored values.
    const destination = 0x2000 + (limit + 3) * 0x400;
    const destination_index = for (renderer.render_targets.items, 0..) |target, index| {
        if (target.target.descriptor.address == destination) break index;
    } else return error.MissingReuseTarget;
    const transfer = renderer.storage_image_transfer.?.handle;
    try std.testing.expectEqual(@as(u64, 8 * 8 * 4), renderer.storage_image_transfer.?.size);
    var expected: [8 * 8 * 4]u8 = undefined;
    for ([_]bool{ false, true, true }, 0..) |reuse, pass| {
        renderer.reuse_color_target_transfer = reuse;
        for (0..2) |queued| {
            for (0..64) |pixel_index|
                guest.word(destination + pixel_index * 4, 0xff674523 + @as(u32, @intCast(pixel_index + queued)));
            renderer.render_targets.items[destination_index].initialized = false;
            _ = try executor.execute(&stream);
            if (renderer.last_draw_error) |err| return err;
        }
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(transfer, renderer.storage_image_transfer.?.handle);
        const actual = guest.bytes[destination..][0..expected.len];
        if (pass == 0) {
            @memcpy(&expected, actual);
            // A triangle must draw its centre and preserve the uncovered seed.
            try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, actual[(4 * 8 + 4) * 4 ..][0..4]);
            try std.testing.expect(!std.mem.eql(u8, actual[0..4], &.{ 255, 0, 0, 255 }));
        } else try std.testing.expectEqualSlices(u8, &expected, actual);
    }
    std.debug.print("resident target reuse passed: {d} entries, timeline={}, warm working set, sampled source, shared 256-byte readback, released pins, queued ring reseeding\n", .{ limit, timeline });
}

fn expectStorageBufferAccounting(renderer: *const vulkan.Renderer) !void {
    var backing_bytes: u64 = 0;
    var device_bytes: u64 = 0;
    for (renderer.guest_buffers.items) |entry| {
        backing_bytes += entry.device_local.size;
        if (entry.host_transfer) |transfer| {
            backing_bytes += transfer.size;
            device_bytes += entry.device_local.size;
        }
    }
    try std.testing.expectEqual(backing_bytes, renderer.guest_buffer_backing_bytes);
    try std.testing.expectEqual(device_bytes, renderer.guest_buffer_device_bytes);
}

fn runQueuedBufferReuseProbe(allocator: std.mem.Allocator, use_waits: bool, retain: bool, device_budget: usize, rename_budget: usize) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .storage_buffer_use_waits = use_waits,
        .retain_clean_storage_buffers = retain,
        .storage_buffer_cache_budget_bytes = 64 * 16,
        .device_storage_budget_bytes = device_budget,
        .storage_buffer_rename_budget_bytes = rename_budget,
    });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xe030_0000, 0x8002_0000, // buffer_load_dword v0, s8:s11
        0xe070_0000, 0x8003_0000, // buffer_store_dword v0, s12:s15
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    for ([_]bool{ false, true }) |recycle| {
        const source = 0x1000;
        const destination = 0x1100;
        const replacement: usize = if (recycle) 0x1200 else source;
        guest.word(source, 0x1122_3344);
        guest.word(destination, 0);
        _ = try renderer.stageGuestStorageBufferAt(0, source, 16);
        _ = try renderer.stageGuestStorageBufferAt(1, destination, 16);
        // Keep the read queued, making early CPU overwrites deterministic.
        renderer.draw_batch_active = true;
        renderer.current_descriptor_slot = 0;
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        // The normal runner reserves a fresh descriptor set for the next draw.
        renderer.current_descriptor_slot = 1;
        renderer.descriptor_set = renderer.descriptor_sets[1];
        guest.word(replacement, 0xaabb_ccdd);
        _ = try renderer.stageGuestStorageBufferAt(0, replacement, 16);
        var result: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &result);
        renderer.draw_batch_active = false;
        // The replacement was only staged, never consumed. Match the runner's
        // reservation reset before manually switching descriptor sets.
        renderer.pending_storage_descriptors = 0;
        renderer.current_descriptor_slot = null;
        renderer.descriptor_set = renderer.descriptor_sets[0];
        const actual = std.mem.readInt(u32, result[0..4], .little);
        if (actual != 0x1122_3344) {
            std.debug.print("queued buffer read mismatch (recycle={any}): 0x{x}\n", .{ recycle, actual });
            return error.QueuedBufferInputOverwritten;
        }
    }
    // Updating an allocation that no queued command uses must not submit an
    // unrelated copy. The older global wait flushed that copy unconditionally.
    renderer.draw_batch_active = false;
    @memset(&renderer.active_storage_buffers, 0);
    guest.word(0x2000, 0x1122_3344);
    _ = try renderer.stageGuestStorageBufferAt(2, 0x2000, 16);
    guest.word(0x2100, 0x5566_7788);
    guest.word(0x2200, 0);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x2100, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x2200, 16);
    // Slot 2 was prepared but is absent from this command's descriptor snapshot.
    renderer.active_storage_buffers[2] = 0;
    renderer.draw_batch_active = true;
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    const pending_before = (renderer.pending_command_buffers.items.len + @as(usize, @intFromBool(renderer.open_batch_commands)));
    const submitted_before = renderer.submitted_tick;
    try std.testing.expect(pending_before != 0);
    // PM4 reads of CPU-authored memory must leave unrelated queued GPU work
    // alone. The same callback still publishes GPU-authored results below.
    const command_backend = renderer.dcbBackend(guest.interface());
    var command_bytes: [4]u8 = undefined;
    try std.testing.expect(command_backend.vtable.read(command_backend.context, 0x2000, &command_bytes));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, &command_bytes, .little));
    try std.testing.expectEqual(submitted_before, renderer.submitted_tick);
    try std.testing.expectEqual(pending_before, (renderer.pending_command_buffers.items.len + @as(usize, @intFromBool(renderer.open_batch_commands))));
    // CP-owned labels and updates to a snapshotted input need no global GPU
    // completion. The queued copy must still consume its original input.
    try std.testing.expect(command_backend.vtable.write(command_backend.context, 0x3000, &.{ 1, 2, 3, 4 }));
    try std.testing.expect(command_backend.vtable.write_data.?(command_backend.context, .{
        .destination = 5,
        .cache_policy = 0,
        .increment_address = false,
        .write_confirm = true,
        .address = 0x2100,
        .word_count = 2,
        .standard_packet = true,
    }, &.{ 0xaabb_ccdd, 0x9876_5432 }));
    try std.testing.expectEqual(@as(u32, 0x9876_5432), std.mem.readInt(u32, guest.bytes[0x2100..][0..4], .little));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, guest.bytes[0x3000..][0..4]);
    try std.testing.expectEqual(submitted_before, renderer.submitted_tick);
    try std.testing.expectEqual(pending_before, (renderer.pending_command_buffers.items.len + @as(usize, @intFromBool(renderer.open_batch_commands))));
    if (device_budget == 0) {
        // A host-visible buffer with no queued users can be read without
        // submitting the unrelated source/destination copy. This also covers
        // reads outside a rotating descriptor slot; no descriptor is updated.
        var ready_result: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x2000, &ready_result);
        try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, ready_result[0..4], .little));
        if (use_waits) {
            try std.testing.expectEqual(submitted_before, renderer.submitted_tick);
            try std.testing.expectEqual(pending_before, (renderer.pending_command_buffers.items.len + @as(usize, @intFromBool(renderer.open_batch_commands))));
        }
    }
    renderer.current_descriptor_slot = 1;
    renderer.descriptor_set = renderer.descriptor_sets[1];
    guest.word(0x2000, 0xdead_beef);
    _ = try renderer.stageGuestStorageBufferAt(2, 0x2000, 16);
    // A fresh device upload needs no CPU overwrite even when the direct
    // host-visible path is configured to use the conservative global wait.
    if (use_waits or device_budget != 0) {
        try std.testing.expectEqual(submitted_before, renderer.submitted_tick);
        try std.testing.expectEqual(pending_before, (renderer.pending_command_buffers.items.len + @as(usize, @intFromBool(renderer.open_batch_commands))));
    } else try std.testing.expect(renderer.submitted_tick > submitted_before);
    var independent_result: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x2200, &independent_result);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), std.mem.readInt(u32, independent_result[0..4], .little));
    renderer.draw_batch_active = false;
    renderer.pending_storage_descriptors = 0;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    @memset(&renderer.active_storage_buffers, 0);
    // A cache hit can move an allocation to another descriptor slot. Rebinding
    // its former slot must not overwrite the input still bound at the new one.
    guest.word(0x1500, 0x1234_5678);
    guest.word(0x1600, 0xdead_beef);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x1500, 16);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1500, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x1600, 16);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var rebound_result: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x1600, &rebound_result);
    const rebound_value = std.mem.readInt(u32, rebound_result[0..4], .little);
    if (rebound_value != 0x1234_5678) {
        std.debug.print("descriptor migration lost its input: 0x{x}\n", .{rebound_value});
        return error.ReboundBufferInputOverwritten;
    }
    // Exhaust the allocation cache, then grow the destination. Neither the
    // old slot preference nor the LRU fallback may evict another live input.
    for (2..vulkan.backend.maximum_storage_descriptors) |slot| {
        const address = 0x4000 + slot * 16;
        guest.word(address, @intCast(slot));
        _ = try renderer.stageGuestStorageBufferAt(@intCast(slot), address, 16);
    }
    _ = try renderer.stageGuestStorageBufferAt(1, 0x1700, 64);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var grown_result: [64]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x1700, &grown_result);
    if (std.mem.readInt(u32, grown_result[0..4], .little) != 0x1234_5678) {
        return error.LiveBufferEvicted;
    }
    for (2..vulkan.backend.maximum_storage_descriptors) |slot| {
        try renderer.readbackGuestStorageBuffer(0x4000 + slot * 16, &rebound_result);
        if (std.mem.readInt(u32, rebound_result[0..4], .little) != slot) return error.LiveBufferEvicted;
    }
    // Reusing a large allocation for a shorter guest range must also shrink
    // the descriptor range used by the shader's dynamic bounds checks.
    guest.word(0x1800 + 16, 0xdead_beef);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1800, 64);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1800, 16);
    guest.word(0x100, 0xe030_0010); // load one dword beyond the new range
    var bounds_analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
    defer bounds_analysis.deinit(allocator);
    var bounds_module = try bounds_analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 64 },
        },
    });
    defer bounds_module.deinit(allocator);
    _ = try renderer.dispatchSpirv(bounds_module.words, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(0x1700, &grown_result);
    if (std.mem.readInt(u32, grown_result[0..4], .little) != 0) return error.RecycledBufferBoundsMismatch;
    try expectStorageBufferAccounting(&renderer);
    std.debug.print("queued compute buffer reuse passed: exact range, recycling, descriptor migration, full cache, bounds, backing accounting\n", .{});

    // Scene kernels can exceed the old 4096-instruction headerless limit.
    // Drive the normal shader-analysis path and verify the work after it.
    const large_program = 0x8000;
    const large_source = 0x10000;
    const large_destination = 0x11000;
    for (0..4200) |index| guest.word(large_program + index * 4, 0xbf80_0000); // s_nop
    for (code, 0..) |word, index| guest.word(large_program + (4200 + index) * 4, word);
    guest.word(large_source, 0x1357_2468);
    guest.word(large_destination, 0);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), large_program >> 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
    const descriptors = [_]u32{ large_source, 4 << 16, 4, 0, large_destination, 4 << 16, 4, 0 };
    for (descriptors, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(index)), word);
    }
    const stream = [_]u32{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    _ = try executor.execute(&stream);
    try renderer.readbackGuestStorageBuffer(large_destination, &rebound_result);
    if (std.mem.readInt(u32, rebound_result[0..4], .little) != 0x1357_2468) return error.LargeComputeShaderMismatch;
    std.debug.print("large headerless compute shader passed: 4203 instructions\n", .{});

    const pipeline_count = renderer.compute_pipelines.items.len;
    for ([_]u32{ 0x2468_1357, 0x789a_bcde, 0xdead_beef, 0x7654_3210 }, 0..) |value, pass| {
        if (pass != 0) {
            // The pipeline outlives its translation-cache entry. Recreating
            // identical words must reuse it and release the old module owner.
            renderer.compute_translations.deinit(allocator);
            if (pass > 1) renderer.compute_translations.maximum_bytes = 0;
        }
        guest.word(large_source, value);
        const hits = renderer.pipeline_cache_hits;
        _ = try executor.execute(&stream);
        try std.testing.expectEqual(hits + 1, renderer.pipeline_cache_hits);
        try std.testing.expectEqual(pipeline_count, renderer.compute_pipelines.items.len);
        try renderer.readbackGuestStorageBuffer(large_destination, &rebound_result);
        try std.testing.expectEqual(value, std.mem.readInt(u32, rebound_result[0..4], .little));
    }
    std.debug.print("compute module lifetime passed: cached/uncached translations, eviction, pipeline reuse and changing input bytes\n", .{});
}

fn runPartialStorageUploadProbe(allocator: std.mem.Allocator, host_backing: bool) !void {
    const source = 0x10000;
    const size = 4 * 1024 * 1024;
    const chunk = 256 * 1024;
    const Memory = struct {
        base: SizedGuestMemory(source + size) = .{},
        generations: [16]u64 = @splat(1),
        armed: bool = false,
        race: bool = false,

        fn word(self: *@This(), address: usize, value: u32) void {
            self.base.word(address, value);
            if (address >= source) {
                self.generations[(address - source) / chunk] += 1;
                self.armed = false;
            }
        }
        fn read(raw: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const result = SizedGuestMemory(source + size).read(&self.base, address, bytes);
            if (self.race and address >= source and bytes.len < size) {
                self.race = false;
                self.word(source + 7 * chunk, 0xdead_beef);
            }
            return result;
        }
        fn write(raw: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!SizedGuestMemory(source + size).write(&self.base, address, bytes)) return false;
            if (bytes.len != 0 and address + bytes.len > source) {
                const first = (@max(address, source) - source) / chunk;
                const last = (address + bytes.len - 1 - source) / chunk;
                for (self.generations[first .. last + 1]) |*value| value.* += 1;
                self.armed = false;
            }
            return true;
        }
        fn fingerprint(raw: ?*anyopaque, address: u64, bytes: usize) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            // Keep the output descriptors resident as well. Untracked inputs
            // otherwise bind transient draw-upload slices, not their backing.
            if (address >= source) return null;
            return SizedGuestMemory(source + size).fingerprint(&self.base, address, bytes);
        }
        fn track(raw: ?*anyopaque, address: u64, bytes: usize) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.armed = true;
            return generation(raw, address, bytes);
        }
        fn generation(raw: ?*anyopaque, address: u64, bytes: usize) u64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (address < source or address + bytes > source + size) return 0;
            if (!self.armed or bytes == 0) return 0;
            var hash: u64 = 0xcbf29ce484222325;
            const first = (address - source) / chunk;
            const last = (address - source + bytes - 1) / chunk;
            for (self.generations[first .. last + 1]) |value| hash = (hash ^ value) *% 0x100000001b3;
            return hash;
        }
    };
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    @memset(guest.base.bytes[source..], 0x5a);
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .device_storage_budget_bytes = if (host_backing) 0 else 8 * 1024 * 1024,
        .queued_host_storage_uploads = true,
    });
    defer renderer.deinit();
    _ = renderer.dcbBackend(.{ .context = guest, .read = Memory.read, .write = Memory.write, .fingerprint = Memory.fingerprint, .track_gpu_read = Memory.track, .gpu_generation = Memory.generation });
    renderer.storage_fingerprint_min_bytes = 16;
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = Memory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = size },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    for (0..8) |i| _ = try renderer.stageGuestStorageBufferAt(@intCast(i + 2), 0x2000 + i * 0x100, 16);
    const backing = try renderer.stageGuestStorageBufferAt(0, source, size);
    renderer.draw_uploads_enabled = true;
    for (0..2) |pass| {
        renderer.draw_batch_active = true;
        const submitted = renderer.submitted_tick;
        const uploaded = renderer.frame_profile.storage_upload_bytes;
        for (0..8) |i| {
            renderer.current_descriptor_slot = i;
            renderer.descriptor_set = renderer.descriptor_sets[i];
            @memset(&renderer.active_storage_buffers, 0);
            if (pass == 1 and i == 4) renderer.draw_upload_offset = 256 * 1024 * 1024 - 8;
            guest.word(source, @intCast(0x12340000 + pass * 16 + i));
            guest.word(source + size - 4, @intCast(0x98760000 + pass * 16 + i));
            const staged = try renderer.stageGuestStorageBufferAt(0, source, size);
            try std.testing.expectEqual(backing.buffer, staged.buffer);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x2000 + i * 0x100, 16);
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            try std.testing.expectEqual(submitted, renderer.submitted_tick);
        }
        try std.testing.expect(renderer.frame_profile.storage_upload_bytes - uploaded < 5 * 1024 * 1024);
        for (0..8) |i| {
            var result: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x2000 + i * 0x100, &result);
            try std.testing.expectEqual(@as(u32, @intCast(0x12340000 + pass * 16 + i)), std.mem.readInt(u32, result[0..4], .little));
        }
    }
    try std.testing.expectEqual(@as(u64, 16), renderer.frame_profile.partial_storage_uploads);
    const result = try allocator.alloc(u8, size);
    defer allocator.free(result);
    try renderer.readbackGuestStorageBuffer(source, result);
    try std.testing.expectEqualSlices(u8, guest.base.bytes[source..], result);
    // Rearm a full baseline after readback, then mutate a previously clean
    // chunk during the next partial copy. The fallback must include that word.
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    guest.word(source, 0xabcd1234);
    guest.race = true;
    const partial_before = renderer.frame_profile.partial_storage_uploads;
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expect(!guest.race);
    try std.testing.expectEqual(partial_before, renderer.frame_profile.partial_storage_uploads);
    try renderer.readbackGuestStorageBuffer(source, result);
    try std.testing.expectEqualSlices(u8, guest.base.bytes[source..], result);
    // Test actual GPU writes plus a simultaneous CPU edit in a clean chunk.
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try renderer.probeSparseUploadPublication(source, size);
    try renderer.readbackGuestStorageBuffer(source, result);
    try std.testing.expectEqualSlices(u8, guest.base.bytes[source..], result);
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    std.debug.print("partial storage uploads passed (host_backing={}): 16 ordered snapshots, preserved gaps/tail, ring spill and racing-write fallback\n", .{host_backing});
}

fn runTransientStorageProbe(allocator: std.mem.Allocator, timeline: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_validation = true,
        .enable_timeline_scheduler = timeline,
        .retain_clean_storage_buffers = true,
        .defer_small_storage_writes = true,
    });
    defer renderer.deinit();
    renderer.reuse_graphics_resources = true;
    const old_capture = vulkan.backend.avoid_unusable_draw_capture;
    defer vulkan.backend.avoid_unusable_draw_capture = old_capture;
    vulkan.backend.avoid_unusable_draw_capture = true;
    var guest = GuestMemory{ .watch_generation = 1 };
    var memory = guest.interface();
    memory.track_gpu_read = GuestMemory.track;
    memory.gpu_generation = GuestMemory.generation;
    _ = renderer.dcbBackend(memory);
    const source = 0x1007;
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    const writer_code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0004, 0x8003_0000, 0xbf81_0000 };
    for (writer_code, 0..) |word, i| guest.word(0x200 + i * 4, word);
    var writer_analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x200, 16);
    defer writer_analysis.deinit(allocator);
    var writer_module = try writer_analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 32 },
        },
    });
    defer writer_module.deinit(allocator);
    // Cache the old index data before the GPU overwrites an interior view.
    try renderer.probeVertexIndexBounds(.{ .index_address = source, .index_count = 1, .index_uint32 = true }, .{ 0, 0 });
    // A GPU-produced input must be published before taking the first snapshot.
    guest.word(0x1800, 0x98760000);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1800, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, source - 4, 32);
    _ = try renderer.dispatchSpirv(writer_module.words, .{ 1, 1, 1 });
    // The raw SPIR-V probe entry point has no guest write metadata. Supply
    // the same conservative dirty range the normal RDNA2 dispatch records.
    for (renderer.guest_buffers.items) |*entry| if (entry.guest_address == source - 4) {
        renderer.markGuestBufferWritten(entry);
        entry.last_gpu_use = renderer.submitted_tick;
    };
    for (0..8) |i| _ = try renderer.stageGuestStorageBufferAt(@intCast(i + 2), 0x2000 + i * 0x100, 16);
    const entries = renderer.guest_buffers.items.len;
    renderer.draw_uploads_enabled = true;
    renderer.draw_batch_active = true;
    for (0..8) |i| {
        renderer.current_descriptor_slot = i;
        renderer.descriptor_set = renderer.descriptor_sets[i];
        @memset(&renderer.active_storage_buffers, 0);
        renderer.draw_reuse_recording = i % 2 == 0;
        renderer.draw_reuse_reads_complete = i != 6;
        if (i != 0) guest.word(source, @intCast(0x98760000 + i));
        if (i == 4) renderer.draw_upload_offset = 256 * 1024 * 1024 - 8;
        try std.testing.expect(try renderer.tryStageTransientStorageBuffer(0, source, 16));
        if (i < 4) {
            // Equal bytes reuse an immutable ring slice. Marking it in-use is
            // required even when this draw made no new ring allocation.
            const offset = renderer.active_storage_offsets[0];
            const uploads = renderer.frame_profile.transient_buffer_uploads;
            const hits = renderer.frame_profile.transient_buffer_reuses;
            renderer.draw_upload_batch_uses_ring = false;
            try std.testing.expect(try renderer.tryStageTransientStorageBuffer(0, source, 16));
            try std.testing.expect(renderer.draw_upload_batch_uses_ring);
            try std.testing.expectEqual(offset, renderer.active_storage_offsets[0]);
            try std.testing.expectEqual(uploads, renderer.frame_profile.transient_buffer_uploads);
            try std.testing.expectEqual(hits + 1, renderer.frame_profile.transient_buffer_reuses);
        }
        try std.testing.expect(renderer.active_storage_cache_indices[0] == null);
        const uploaded_hash = renderer.active_storage_source_hashes[0];
        if (renderer.draw_reuse_recording and renderer.draw_reuse_reads_complete) {
            try std.testing.expectEqual(@as(?u64, gpu.parallel_copy.fingerprint(guest.bytes[source..][0..16])), uploaded_hash);
        } else try std.testing.expectEqual(@as(?u64, null), uploaded_hash);
        // A later guest write must not replace the proof of the queued bytes.
        const saved_word = std.mem.readInt(u32, guest.bytes[source..][0..4], .little);
        guest.word(source, saved_word ^ 0x101);
        if (uploaded_hash) |hash| try std.testing.expect(gpu.parallel_copy.fingerprint(guest.bytes[source..][0..16]) != hash);
        try std.testing.expectEqual(uploaded_hash, renderer.active_storage_source_hashes[0]);
        guest.word(source, saved_word);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x2000 + i * 0x100, 16);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        if (i == 0) {
            try renderer.probeVertexIndexBounds(.{ .index_address = source, .index_count = 1, .index_uint32 = true }, .{ 0x98760000, 0x98760000 });
            const hits = renderer.frame_profile.index_bounds_hits;
            try renderer.probeVertexIndexBounds(.{ .index_address = source, .index_count = 1, .index_uint32 = true, .vertex_offset = -9 }, .{ 0x98760000 - 9, 0x98760000 - 9 });
            try std.testing.expectEqual(hits + 1, renderer.frame_profile.index_bounds_hits);
            guest.word(source, 17);
            try renderer.probeVertexIndexBounds(.{ .index_address = source, .index_count = 1, .index_uint32 = true }, .{ 17, 17 });
            try std.testing.expectEqual(hits + 1, renderer.frame_profile.index_bounds_hits);
        }
    }
    try std.testing.expectEqual(entries, renderer.guest_buffers.items.len);
    try std.testing.expect(renderer.frame_profile.draw_upload_spills != 0);
    try std.testing.expectEqual(@as(u64, 8), renderer.frame_profile.transient_buffer_uploads);
    for (0..8) |i| {
        var result: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x2000 + i * 0x100, &result);
        try std.testing.expectEqual(@as(u32, @intCast(0x98760000 + i)), std.mem.readInt(u32, result[0..4], .little));
    }
    try std.testing.expect(!try renderer.tryStageTransientStorageBuffer(0, source, 4097));
    renderer.current_descriptor_slot = null;
    try std.testing.expect(!try renderer.tryStageTransientStorageBuffer(0, source, 16));
    renderer.draw_batch_active = false;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    for ([_]bool{ false, true }) |retained| {
        const previous = vulkan.backend.retain_transient_snapshots;
        defer vulkan.backend.retain_transient_snapshots = previous;
        vulkan.backend.retain_transient_snapshots = retained;
        try renderer.probeTransientSnapshotRetention(source, 16);
    }
    std.debug.print("transient storage passed (timeline={any}): GPU input, unaligned address, eight independent queued reads, cross-submission reuse, pinned ring spill/recycling, no persistent allocations\n", .{timeline});
}

fn runQueuedDeviceUploadProbe(allocator: std.mem.Allocator, fingerprint: bool, draw_uploads: bool, large: bool, host_backing: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .device_storage_budget_bytes = if (host_backing) 0 else 4 * 1024 * 1024,
        .queued_host_storage_uploads = host_backing,
    });
    defer renderer.deinit();
    var guest = GuestMemory{};
    var memory = guest.interface();
    if (fingerprint) memory.fingerprint = GuestMemory.fingerprint;
    _ = renderer.dcbBackend(memory);
    renderer.storage_fingerprint_min_bytes = 16;
    const source_address: usize = if (large) 0x10000 else 0x1000;
    const source_bytes: usize = if (large) 64 * 1024 else 16;
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    for (0..8) |i| _ = try renderer.stageGuestStorageBufferAt(@intCast(i + 2), 0x2000 + i * 0x100, 16);
    const source = try renderer.stageGuestStorageBufferAt(0, source_address, source_bytes);
    renderer.draw_uploads_enabled = draw_uploads;
    for (0..2) |pass| {
        renderer.draw_batch_active = true;
        const submitted = renderer.submitted_tick;
        const waits = renderer.frame_profile.storage_buffer_waits;
        for (0..8) |i| {
            renderer.current_descriptor_slot = i;
            renderer.descriptor_set = renderer.descriptor_sets[i];
            @memset(&renderer.active_storage_buffers, 0);
            // Force a spill with queued ring readers; their sources must stay
            // live without submitting them to make room for the new snapshot.
            if (pass == 1 and i == 4) renderer.draw_upload_offset = 256 * 1024 * 1024 - 8;
            guest.word(source_address, @intCast(0x98760000 + pass * 0x100 + i));
            guest.word(source_address + source_bytes - 4, @intCast(0xabcd0000 + pass * 0x100 + i));
            const staged = try renderer.stageGuestStorageBufferAt(0, source_address, source_bytes);
            try std.testing.expectEqual(source.buffer, staged.buffer);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x2000 + i * 0x100, 16);
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            try std.testing.expectEqual(submitted, renderer.submitted_tick);
            try std.testing.expectEqual(waits, renderer.frame_profile.storage_buffer_waits);
        }
        if (pass == 1) try std.testing.expect(renderer.frame_profile.draw_upload_spills > 0);
        for (0..8) |i| {
            var result: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x2000 + i * 0x100, &result);
            try std.testing.expectEqual(@as(u32, @intCast(0x98760000 + pass * 0x100 + i)), std.mem.readInt(u32, result[0..4], .little));
        }
        const result = try allocator.alloc(u8, source_bytes);
        defer allocator.free(result);
        const entry = for (renderer.guest_buffers.items) |entry| {
            if (entry.guest_address == source_address) break entry;
        } else return error.MissingDeviceSource;
        // Explicit readback invalidates the cache's hash; retain the value
        // produced by the upload before checking its complete GPU snapshot.
        const uploaded_hash = entry.content_hash;
        try renderer.readbackGuestStorageBuffer(source_address, result);
        try std.testing.expectEqualSlices(u8, guest.bytes[source_address..][0..source_bytes], result);
        const expected_hash = gpu.parallel_copy.fingerprint(result);
        try std.testing.expectEqual(@as(?u64, expected_hash), uploaded_hash);
    }
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_buffer_renames);
    try expectStorageBufferAccounting(&renderer);
    std.debug.print("queued storage uploads passed (host_backing={any}, fingerprint={any}, draw_uploads={any}, bytes={d}): 16 ordered values, same backing, zero upload waits/submissions, ring spill and complete GPU snapshot/hash\n", .{ host_backing, fingerprint, draw_uploads, source_bytes });
}

fn runStorageBufferRenameProbe(allocator: std.mem.Allocator, fingerprint: bool, draw_uploads: bool, comptime oversized: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .storage_buffer_rename_budget_bytes = 4 * 1024 * 1024,
    });
    defer renderer.deinit();
    const ProbeMemory = SizedGuestMemory(if (oversized) 2 * 1024 * 1024 + 131072 else 131072);
    const guest = try allocator.create(ProbeMemory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var memory = guest.interface();
    if (fingerprint) memory.fingerprint = ProbeMemory.fingerprint;
    _ = renderer.dcbBackend(memory);
    renderer.storage_fingerprint_min_bytes = 16;
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = ProbeMemory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    for (0..8) |index| _ = try renderer.stageGuestStorageBufferAt(@intCast(index + 2), 0x2000 + index * 0x100, 16);
    if (oversized) {
        // Real descriptor slots retain capacity from a previous large range.
        // A tiny subsequent upload must not be excluded from renaming merely
        // because that old allocation exceeds the small-upload threshold.
        _ = try renderer.stageGuestStorageBufferAt(0, 0x4000, 2 * 1024 * 1024);
        renderer.retain_clean_storage_buffers = false;
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
        renderer.retain_clean_storage_buffers = true;
        const entry = for (renderer.guest_buffers.items) |entry| {
            if (entry.guest_address == 0x1000) break entry;
        } else return error.MissingRecycledBuffer;
        try std.testing.expectEqual(@as(usize, 16), entry.size);
        try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), entry.device_local.size);
        // Budget the allocation still used by queued readers, even though
        // the new range needs only 16 bytes. A 1 MiB pool cannot retire 2 MiB.
        renderer.draw_batch_active = true;
        renderer.current_descriptor_slot = 0;
        renderer.descriptor_set = renderer.descriptor_sets[0];
        @memset(&renderer.active_storage_buffers, 0);
        guest.word(0x1000, 0xabcddcba);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x2000, 16);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        const submitted = renderer.submitted_tick;
        renderer.current_descriptor_slot = 1;
        renderer.descriptor_set = renderer.descriptor_sets[1];
        @memset(&renderer.active_storage_buffers, 0);
        renderer.storage_buffer_rename_budget_bytes = 1024 * 1024;
        guest.word(0x1000, 0x12345678);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
        try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_buffer_renames);
        try std.testing.expectEqual(@as(u64, 0), renderer.retired_storage_buffer_bytes);
        try std.testing.expect(renderer.submitted_tick > submitted);
        var result: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x2000, &result);
        try std.testing.expectEqual(@as(u32, 0xabcddcba), std.mem.readInt(u32, result[0..4], .little));
        renderer.storage_buffer_rename_budget_bytes = 4 * 1024 * 1024;
        renderer.draw_batch_active = false;
        renderer.current_descriptor_slot = null;
        renderer.descriptor_set = renderer.descriptor_sets[0];
        @memset(&renderer.active_storage_buffers, 0);
    }
    // Seed a persistent fingerprinted hit before enabling draw uploads.
    // That path now orders ring copies on the GPU instead of renaming a
    // host-written allocation, but must preserve the same queued snapshots.
    if (draw_uploads) {
        std.debug.assert(fingerprint);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
        renderer.draw_uploads_enabled = true;
    }
    // Leave every reader queued while updating the same guest source eight
    // times. Each command must observe its own upload, with no intervening
    // submission or wait. The second batch must reuse the completed spares.
    for (0..2) |pass| {
        renderer.draw_batch_active = true;
        const submitted = renderer.submitted_tick;
        const renames = renderer.frame_profile.storage_buffer_renames;
        const reuses = renderer.frame_profile.storage_buffer_rename_reuses;
        for (0..8) |index| {
            renderer.current_descriptor_slot = index;
            renderer.descriptor_set = renderer.descriptor_sets[index];
            @memset(&renderer.active_storage_buffers, 0);
            guest.word(0x1000, @intCast(0x12340000 + pass * 0x100 + index));
            _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x2000 + index * 0x100, 16);
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            try std.testing.expectEqual(submitted, renderer.submitted_tick);
            try std.testing.expect(renderer.recording_command_buffer != null or renderer.pending_command_buffers.items.len != 0);
        }
        try std.testing.expectEqual(renames + @as(u64, if (draw_uploads) 0 else 7), renderer.frame_profile.storage_buffer_renames);
        // The completed oversized original is released, leaving six small
        // spares from the first batch. One additional small spare is needed.
        if (pass != 0) try std.testing.expectEqual(reuses + @as(u64, if (draw_uploads) 0 else if (oversized) 6 else 7), renderer.frame_profile.storage_buffer_rename_reuses);
        try std.testing.expect(renderer.retired_storage_buffer_bytes <= renderer.storage_buffer_rename_budget_bytes);
        if (oversized and !draw_uploads) {
            if (pass == 0) {
                try std.testing.expect(renderer.retired_storage_buffer_bytes >= 2 * 1024 * 1024);
            } else {
                for (renderer.retired_storage_buffers.items) |retired|
                    try std.testing.expect(retired.buffer.size <= 1024 * 1024);
            }
        }
        for (0..8) |index| {
            var result: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x2000 + index * 0x100, &result);
            try std.testing.expectEqual(@as(u32, @intCast(0x12340000 + pass * 0x100 + index)), std.mem.readInt(u32, result[0..4], .little));
        }
    }
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    @memset(&renderer.active_storage_buffers, 0);
    guest.word(0x1000, 0x76543210);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x2000, 16);
    renderer.draw_batch_active = true;
    renderer.current_descriptor_slot = 0;
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    renderer.current_descriptor_slot = 1;
    renderer.descriptor_set = renderer.descriptor_sets[1];
    // Another binding in this same descriptor snapshot still names the
    // allocation. Renaming only slot 0 must not split these two aliases.
    renderer.active_storage_buffers[2] = renderer.active_storage_buffers[0];
    const renames = renderer.frame_profile.storage_buffer_renames;
    const submitted = renderer.submitted_tick;
    guest.word(0x1000, 0xfedcba98);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
    try std.testing.expectEqual(renames, renderer.frame_profile.storage_buffer_renames);
    if (draw_uploads) {
        try std.testing.expectEqual(submitted, renderer.submitted_tick);
    } else try std.testing.expect(renderer.submitted_tick > submitted);
    var result: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x2000, &result);
    try std.testing.expectEqual(@as(u32, 0x76543210), std.mem.readInt(u32, result[0..4], .little));
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    try expectStorageBufferAccounting(&renderer);
    std.debug.print("storage buffer rename passed (fingerprint={any}, draw_uploads={any}, oversized={any}): 16 queued snapshots, no upload submissions, completed spare reuse, bounded allocations, descriptor aliases\n", .{ fingerprint, draw_uploads, oversized });
}

fn runStorageRenamePoolPressureProbe(allocator: std.mem.Allocator, byte_pressure: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .storage_buffer_rename_budget_bytes = 4 * 1024 * 1024,
    });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    // Seed completed Vulkan allocations from old size classes. Transfer
    // ownership out of the guest cache; none has an outstanding reader.
    try renderer.retired_storage_buffers.ensureTotalCapacity(allocator, 256);
    for (0..256) |index| {
        const size: usize = if (byte_pressure and index == 255) 16 else 1024 + index * 16;
        _ = try renderer.stageGuestStorageBufferAt(0, 0x4000, size);
        try std.testing.expectEqual(@as(usize, 1), renderer.guest_buffers.items.len);
        const entry = renderer.guest_buffers.pop().?;
        try std.testing.expect(entry.host_transfer == null);
        renderer.guest_buffer_backing_bytes -= entry.device_local.size;
        renderer.guest_buffer_address_index.invalidate();
        @memset(&renderer.active_storage_buffers, 0);
        var requirements: vulkan.api.MemoryRequirements = undefined;
        renderer.device_functions.get_buffer_memory_requirements(renderer.device, entry.device_local.handle, &requirements);
        renderer.retired_storage_buffers.appendAssumeCapacity(.{
            .buffer = entry.device_local,
            .retire_tick = renderer.completed_tick,
            .allocation_bytes = requirements.size,
        });
        renderer.retired_storage_buffer_bytes += requirements.size;
    }
    const matching_handle = renderer.retired_storage_buffers.items[255].buffer.handle;
    if (byte_pressure) renderer.storage_buffer_rename_budget_bytes = 16 * 1024;
    for (0..8) |index| _ = try renderer.stageGuestStorageBufferAt(@intCast(index + 2), 0x2000 + index * 0x100, 16);
    const submitted = renderer.submitted_tick;
    const waits = renderer.frame_profile.storage_buffer_waits;
    renderer.draw_batch_active = true;
    for (0..8) |index| {
        renderer.current_descriptor_slot = index;
        renderer.descriptor_set = renderer.descriptor_sets[index];
        @memset(&renderer.active_storage_buffers, 0);
        guest.word(0x1000, @intCast(0x12340000 + index));
        _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 16);
        if (byte_pressure and index == 1) try std.testing.expectEqual(matching_handle, renderer.active_storage_buffers[0]);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x2000 + index * 0x100, 16);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        try std.testing.expectEqual(submitted, renderer.submitted_tick);
        try std.testing.expectEqual(waits, renderer.frame_profile.storage_buffer_waits);
        // Dispatches may share the open command buffer. They still have to
        // remain queued until readback, with every original input preserved.
        try std.testing.expect(renderer.recording_command_buffer != null or renderer.pending_command_buffers.items.len != 0);
        try std.testing.expectEqual(@as(u64, @intCast(index)), renderer.frame_profile.storage_buffer_renames);
        try std.testing.expect(renderer.retired_storage_buffers.items.len <= 256);
        if (index != 0) try std.testing.expect(renderer.retired_storage_buffer_bytes <= renderer.storage_buffer_rename_budget_bytes);
    }
    // Later evictions must not destroy any of the seven still-queued
    // readers, even as swapRemove changes their pool positions.
    for (0..8) |index| {
        var result: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x2000 + index * 0x100, &result);
        try std.testing.expectEqual(@as(u32, @intCast(0x12340000 + index)), std.mem.readInt(u32, result[0..4], .little));
    }
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    try expectStorageBufferAccounting(&renderer);
    std.debug.print("storage rename pool pressure passed (bytes={any}): full 256-entry pool, matching spare preserved, eight exact queued reads, no upload waits/submissions\n", .{byte_pressure});
}

fn runDeviceStorageBudgetProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .device_storage_budget_bytes = 32 });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    try renderer.probeDeviceStoragePrefix(0x1000);
    for (1..4) |slot| _ = try renderer.stageGuestStorageBufferAt(@intCast(slot), 0x1000 + slot * 0x100, 16);
    var local_bytes: u64 = 0;
    for (renderer.guest_buffers.items) |entry| {
        if (entry.host_transfer != null) local_bytes += entry.device_local.size;
    }
    try std.testing.expectEqual(@as(u64, 32), local_bytes);
    // Recycle a local allocation into an odd byte view, then grow it beyond
    // the device budget. Both must use the direct CPU-visible backing.
    _ = try renderer.stageGuestStorageBufferAt(0, 0x2000, 15);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x2100, 64);
    for (renderer.guest_buffers.items) |entry| {
        if (entry.guest_address == 0x2100) try std.testing.expect(entry.host_transfer == null);
    }
    var bytes: [64]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x2100, &bytes);
    try std.testing.expectEqualSlices(u8, guest.bytes[0x2100..][0..64], &bytes);
    // Disabling the budget changes recycled backings without disturbing
    // still-bound descriptor aliases or losing their completed GPU writes.
    renderer.device_storage_budget_bytes = 0;
    _ = try renderer.stageGuestStorageBufferAt(1, 0x2200, 16);
    for (renderer.guest_buffers.items) |entry| {
        if (entry.guest_address == 0x2200) try std.testing.expect(entry.host_transfer == null);
    }
    // Control words should stay CPU-readable even when recycling a previously
    // large device allocation. Larger ranges remain eligible within the budget.
    renderer.device_storage_budget_bytes = 256;
    renderer.device_storage_min_bytes = 64;
    _ = try renderer.stageGuestStorageBufferAt(0, 0x2300, 128);
    for (renderer.guest_buffers.items) |entry| {
        if (entry.guest_address == 0x2300) try std.testing.expect(entry.host_transfer != null);
    }
    _ = try renderer.stageGuestStorageBufferAt(0, 0x2400, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x2500, 64);
    for (renderer.guest_buffers.items) |entry| {
        if (entry.guest_address == 0x2400) try std.testing.expect(entry.host_transfer == null);
        if (entry.guest_address == 0x2500) try std.testing.expect(entry.host_transfer != null);
    }
    std.debug.print("device storage transfers passed: partial GPU writeback, retained dirty suffix, budget, odd range, growth, minimum-size placement and opt-out recycling\n", .{});
}

fn runGdsAtomicProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xbefc_0300, // s_mov_b32 m0, s0 (base / size)
        vop1(1, 1, 1), // increment from s1
        vop1(1, 2, 4), // relative address from s4
        0xbefe_0402, // EXEC = s2:s3
        0xd802_0004, 0x0000_0102, // ds_add_u32 v2, v1 offset:4 gds
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 5 << 1);
    const cases = [_]struct { m0: u32 = 0x0100_000c, value: u32, mask: u64, address: u32 = 4, expected: u32 }{
        .{ .value = 2, .mask = 1, .expected = 6 },
        .{ .value = 3, .mask = @as(u64, 1) << 40, .expected = 15 },
        .{ .value = 99, .mask = 0, .expected = 15 },
        .{ .value = 99, .mask = 1, .address = 8, .expected = 15 }, // segment overflow
        .{ .value = 99, .mask = 1, .address = 0xffff_fffc, .expected = 15 }, // wrapping offset
        .{ .m0 = 0xfffc_0008, .value = 99, .mask = 1, .address = 0, .expected = 15 }, // physical overflow
        .{ .m0 = 0x0100_0000, .value = 99, .mask = 1, .expected = 15 }, // empty segment
    };
    for (cases) |case| {
        for ([_]u32{ case.m0, case.value, @truncate(case.mask), @truncate(case.mask >> 32), case.address }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        for (0..(try renderer.readbackGdsStorage()).len / 4) |index| {
            const expected: u32 = if (index == 0x108 / 4) case.expected else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, (try renderer.readbackGdsStorage())[index * 4 ..][0..4], .little));
        }
    }
    const return_code = [_]u32{
        0xbefc_0300, vop1(1, 1, 1), vop1(1, 2, 4),
        0xd882_0004, 0x0300_0102, // ds_add_rtn_u32 v3, v2, v1 offset:4 gds
        0xe070_0000, 0x8002_0300, // buffer_store_dword v3, V#s8
        0xbf81_0000,
    };
    for (return_code, 0..) |word, index| guest.word(0x200 + index * 4, word);
    try state.writeRegister(.shader, compute.programRegisterBase(), 2);
    try state.writeRegister(.shader, 0x213, 12 << 1);
    for ([_]u32{ 0x0100_000c, 2, 0, 0, 4, 0, 0, 0, 0x18000, 4 << 16, 1, 0 }, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    const returned = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try std.testing.expect(returned.spirv_words != 0);
    var previous: [4]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x18000, &previous);
    try std.testing.expectEqual(@as(u32, 15), std.mem.readInt(u32, &previous, .little));
    try std.testing.expectEqual(@as(u32, 17), std.mem.readInt(u32, (try renderer.readbackGdsStorage())[0x108..][0..4], .little));
    const prefix_code = [_]u32{
        0xbefc_0300,
        0xd766_0003, 0x0001_0002, // mbcnt high(s2, 0)
        0xd765_0003, 0x0002_0601, // mbcnt low(s1, v3)
        0xe070_2000, 0x8001_0300, // save per-lane prefix
        0xbefe_0401, // EXEC = mask s1:s2
        0x7da4_0680, // CMPX EQ 0, v3 selects first active lane
        0xbe83_1001, // s_bcnt1_i32_b64 s3, s1:s2
        vop1(1, 4, 3),
        vop1(1, 5, 128),
        0xd802_0000,
        0x0000_0405,
        0xbf81_0000,
    };
    for (prefix_code, 0..) |word, index| guest.word(0x300 + index * 4, word);
    try state.writeRegister(.shader, compute.programRegisterBase(), 3);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    var prefix_total: u32 = 0;
    for ([_]u64{ 0xffff_ffff_ffff_ffff, 0xaaaa_aaaa_5555_5555, 0x8000_0000_0000_0000 }, 0..) |mask, case_index| {
        const destination: u32 = 0x19000 + @as(u32, @intCast(case_index)) * 0x1000;
        for ([_]u32{ 0x0120_0004, @truncate(mask), @truncate(mask >> 32), 0, destination, 4 << 16, 64, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var prefixes: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &prefixes);
        for (0..64) |lane| {
            const before = (@as(u64, 1) << @intCast(lane)) - 1;
            try std.testing.expectEqual(@as(u32, @popCount(mask & before)), std.mem.readInt(u32, prefixes[lane * 4 ..][0..4], .little));
        }
        prefix_total += @popCount(mask);
        try std.testing.expectEqual(prefix_total, std.mem.readInt(u32, (try renderer.readbackGdsStorage())[0x120..][0..4], .little));
    }
    std.debug.print("GDS atomic passed: persistent counter, cross-workgroup updates, EXEC low/high, segment and physical bounds, returned value\n", .{});
}

fn runGdsWave64AppendProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xbefc_0300, // M0 = s0: GDS base and size
        vop2Source(0x1b, 1, 129, 0), // v1 = lane & 1
        0x7da6_0001, // CMPX LE s1, v0: exclude lanes below the cutoff
        0x7da4_0280, // CMPX EQ 0, v1: keep only even lanes
        0xbe8c_107e, // s12 = popcount(EXEC), including both halves
        vop1(1, 5, 12),
        0xd8fa_0004, 0x0200_0000, // APPEND v2: one shared base for the wave
        0xd766_0003, 127 | (128 << 9), // MBCNT high(EXEC_HI, 0)
        0xd765_0003, 126 | (259 << 9), // MBCNT low(EXEC_LO, v3)
        0xd8f6_0004, 0x0400_0000, // CONSUME v4: returns base + active count
        0xe078_2000, 0x8001_0200, // Store [base, rank, consumed, count] at lane
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0, 35, 1, 64 }, 0..) |cutoff, case_index| {
        const destination: u32 = 0x10000 + @as(u32, @intCast(case_index)) * 0x1000;
        for (0..256) |word| guest.word(destination + word * 4, 0xcccc_cccc);
        for ([_]u32{ 0x0100_0008, cutoff, 0, 0, destination, 16 << 16, 64, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [1024]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        const first = (cutoff + 1) & ~@as(u32, 1);
        const count = (64 - first) / 2;
        for (0..64) |lane| {
            const active = lane >= cutoff and lane % 2 == 0;
            const expected: [4]u32 = if (active) .{ 0, @intCast((lane - first) / 2), count, count } else @splat(0xcccc_cccc);
            for (expected, 0..) |word, component| {
                const actual = std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little);
                if (actual != word) std.debug.print("GDS wave64 cutoff={d} lane={d} component={d}: expected={x} actual={x}\n", .{ cutoff, lane, component, word, actual });
                try std.testing.expectEqual(word, actual);
            }
        }
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, (try renderer.readbackGdsStorage())[0x104..][0..4], .little));
    }
    std.debug.print("GDS wave64 append passed: dynamic sparse masks, high-only/empty EXEC, compact ranks and shared append/consume return values\n", .{});
}

fn runGdsOrderedCountProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    const Case = struct {
        offset1: u32,
        mask: u64,
        counter: u32 = 0x104,
        // The value written to active lanes, and the counter afterwards.
        returned: u32,
        after: u32,
    };
    // M0 = 0x0103_0003: GDS base 0x100 (the low two bits are dropped), wave
    // ID 3. OFFSET0 = 7 names dword 1, so the counter lives at 0x104. Each
    // update uses ADDR = lane + 1 from the first active lane; DATA0 holds a
    // marker that must not be counted.
    const cases = [_]Case{
        .{ .offset1 = 0x00, .mask = ~@as(u64, 0), .returned = 0, .after = 1 },
        .{ .offset1 = 0x00, .mask = @as(u64, 1) << 40, .returned = 1, .after = 42 },
        .{ .offset1 = 0x00, .mask = 0, .returned = 42, .after = 42 },
        .{ .offset1 = 0x10, .mask = 0xffff_ffff_0000_0000, .returned = 42, .after = 33 },
        .{ .offset1 = 0x13, .mask = 0, .returned = 33, .after = 33 },
        .{ .offset1 = 0x00, .mask = (@as(u64, 1) << 3) | (@as(u64, 1) << 50), .returned = 33, .after = 37 },
        // Shader type 1 (pixel) banks the counter by the packer in M0[3:0].
        .{ .offset1 = 0x04, .mask = ~@as(u64, 0), .counter = 0x110, .returned = 0, .after = 1 },
    };
    const marker: u32 = 0xdead_beef;
    var counters = [_]u32{ 0, 0 };
    for (cases, 0..) |case, case_index| {
        // COMPUTE_PGM_LO holds the address in 256-byte units.
        const program: u32 = 0x1000 + @as(u32, @intCast(case_index)) * 0x100;
        const code = [_]u32{
            0xbefc_0300, // s_mov_b32 m0, s0
            vop1(1, 3, 1), // v3 = marker, kept by lanes outside EXEC
            vop2Source(0x25, 2, 129, 0), // v2 = lane + 1
            0xbefe_0402, // EXEC = s2:s3
            0xd8fe_0000 | (case.offset1 << 8) | 7, 0x0300_0302, // ds_ordered_count v3, v2 gds
            0xbefe_04c1, // EXEC = all lanes, to store every lane's v3
            0xe070_2000, 0x8001_0300, // buffer_store_dword v3, v0 idxen, s[4:7]
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(program + @as(u32, @intCast(index)) * 4, word);
        try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
        const destination: u32 = 0x10000 + @as(u32, @intCast(case_index)) * 0x1000;
        for (0..64) |word| guest.word(destination + @as(u32, @intCast(word)) * 4, 0xcccc_cccc);
        for ([_]u32{ 0x0103_0003, marker, @truncate(case.mask), @truncate(case.mask >> 32), destination, 4 << 16, 64, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);

        var output: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (0..64) |lane| {
            const active = case.mask & (@as(u64, 1) << @intCast(lane)) != 0;
            const expected = if (active) case.returned else marker;
            const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("ordered count case={d} lane={d}: expected={x} actual={x}\n", .{ case_index, lane, expected, actual });
            try std.testing.expectEqual(expected, actual);
        }
        counters[if (case.counter == 0x104) 0 else 1] = case.after;
        const gds = try renderer.readbackGdsStorage();
        for (0..gds.len / 4) |index| {
            const expected: u32 = switch (index * 4) {
                0x104 => counters[0],
                0x110 => counters[1],
                else => 0,
            };
            try std.testing.expectEqual(expected, std.mem.readInt(u32, gds[index * 4 ..][0..4], .little));
        }
    }
    try runGdsOrderedCountWave32(allocator);
    std.debug.print("GDS ordered count passed: one add/swap per wave32/wave64 from the first active lane's ADDR, full/high/sparse/empty EXEC, inactive lanes kept, pixel packer bank\n", .{});
}

/// The same updates from a guest wave32, which lowers through one host
/// subgroup ballot instead of the wave64 pair. Only DISPATCH_DIRECT carries
/// the initiator's CS_W32_EN bit.
fn runGdsOrderedCountWave32(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const Case = struct { offset1: u32, mask: u32, returned: u32, after: u32 };
    const cases = [_]Case{
        .{ .offset1 = 0x00, .mask = 0xffff_ffff, .returned = 0, .after = 1 },
        .{ .offset1 = 0x00, .mask = 1 << 20, .returned = 1, .after = 22 },
        .{ .offset1 = 0x00, .mask = 0, .returned = 22, .after = 22 },
        .{ .offset1 = 0x10, .mask = 0xffff_0000, .returned = 22, .after = 17 },
        .{ .offset1 = 0x00, .mask = (1 << 3) | (1 << 29), .returned = 17, .after = 21 },
    };
    const marker: u32 = 0xdead_beef;
    for (cases, 0..) |case, case_index| {
        const program: u32 = 0x1000 + @as(u32, @intCast(case_index)) * 0x100;
        const code = [_]u32{
            0xbefc_0300, // s_mov_b32 m0, s0
            vop1(1, 3, 1), // v3 = marker
            vop2Source(0x25, 2, 129, 0), // v2 = lane + 1
            0xbefe_0402, // EXEC = s2:s3 (EXEC_LO in wave32)
            0xd8fe_0000 | (case.offset1 << 8) | 7, 0x0300_0302, // ds_ordered_count v3, v2 gds
            0xbefe_04c1, // EXEC = all lanes
            0xe070_2000, 0x8001_0300, // buffer_store_dword v3, v0 idxen, s[4:7]
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(program + @as(u32, @intCast(index)) * 4, word);
        const destination: u32 = 0x10000 + @as(u32, @intCast(case_index)) * 0x1000;
        for (0..32) |word| guest.word(destination + @as(u32, @intCast(word)) * 4, 0xcccc_cccc);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, program >> 8);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x207, 32);
        try state.writeRegister(.shader, 0x208, 1);
        try state.writeRegister(.shader, 0x209, 1);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        for ([_]u32{ 0x0103_0003, marker, case.mask, 0, destination, 4 << 16, 32, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        }
        const packet_words = [_]u32{ 0xc003_1502, 1, 1, 1, 0x8041 };
        var walker = gpu.pm4.Walker.init(&packet_words);
        try std.testing.expect(backend.vtable.dispatch.?(backend.context, &state, (try walker.next()).?));
        if (renderer.last_dispatch_error) |err| return err;

        var output: [128]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (0..32) |lane| {
            const active = case.mask & (@as(u32, 1) << @intCast(lane)) != 0;
            const expected = if (active) case.returned else marker;
            const actual = std.mem.readInt(u32, output[lane * 4 ..][0..4], .little);
            if (actual != expected) std.debug.print("ordered count wave32 case={d} lane={d}: expected={x} actual={x}\n", .{ case_index, lane, expected, actual });
            try std.testing.expectEqual(expected, actual);
        }
        try std.testing.expectEqual(case.after, std.mem.readInt(u32, (try renderer.readbackGdsStorage())[0x104..][0..4], .little));
    }
}

fn runGdsResidentProbe(allocator: std.mem.Allocator) !void {
    const previous = @atomicLoad(bool, &vulkan.backend.native_gds_dma, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.native_gds_dma, previous, .monotonic);
    const previous_snapshots = @atomicLoad(bool, &vulkan.backend.deferred_gds_snapshots, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.deferred_gds_snapshots, previous_snapshots, .monotonic);
    @atomicStore(bool, &vulkan.backend.deferred_gds_snapshots, true, .monotonic);
    for ([_]bool{ false, true }) |native| {
        @atomicStore(bool, &vulkan.backend.native_gds_dma, native, .monotonic);
        try runGdsResidentMode(allocator, native);
    }
    const previous_batch = @atomicLoad(bool, &vulkan.backend.batch_gds_transfers, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.batch_gds_transfers, previous_batch, .monotonic);
    for ([_]bool{ false, true }) |batch| {
        @atomicStore(bool, &vulkan.backend.batch_gds_transfers, batch, .monotonic);
        try runStandaloneGdsTransfers(allocator, batch);
    }
    try runGdsSnapshotRecordingFailure(allocator);
}

fn runGdsSnapshotRecordingFailure(allocator: std.mem.Allocator) !void {
    const vk = vulkan.api;
    const Failure = struct {
        fn end(_: vk.CommandBuffer) callconv(vk.call) vk.Result {
            return vk.error_out_of_host_memory;
        }
    };
    const previous_batch = @atomicLoad(bool, &vulkan.backend.batch_gds_transfers, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.batch_gds_transfers, previous_batch, .monotonic);
    @atomicStore(bool, &vulkan.backend.batch_gds_transfers, false, .monotonic);
    const previous_ready = @atomicLoad(bool, &vulkan.backend.avoid_completed_gds_snapshots, .monotonic);
    defer @atomicStore(bool, &vulkan.backend.avoid_completed_gds_snapshots, previous_ready, .monotonic);
    @atomicStore(bool, &vulkan.backend.avoid_completed_gds_snapshots, false, .monotonic);
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_internal_releases = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    var dma = std.mem.zeroes(gpu.state.DmaData);
    dma.source = 2;
    dma.source_address = 0x12345678;
    dma.destination = 1;
    dma.destination_address = 0x100;
    dma.byte_count = 8;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    dma.source = 1;
    dma.source_address = 0x100;
    dma.destination = 0;
    dma.destination_address = 0x18000;
    {
        const original = renderer.device_functions.end_command_buffer;
        defer renderer.device_functions.end_command_buffer = original;
        renderer.device_functions.end_command_buffer = Failure.end;
        try std.testing.expect(!backend.vtable.dma_data.?(backend.context, dma));
    }
    try std.testing.expectEqual(@as(usize, 0), renderer.deferred_internal_release_count);
    try std.testing.expect(renderer.recording_command_buffer == null);
    try std.testing.expectEqual(@as(u64, 0), renderer.gds_dma_snapshots);
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, guest.bytes[0x18000..][0..8], .little));
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    var observed: [8]u8 = undefined;
    try std.testing.expect(backend.vtable.read_wait.?(backend.context, dma.destination_address, &observed));
    try std.testing.expectEqual(@as(u64, 0x1234567812345678), std.mem.readInt(u64, &observed, .little));
    std.debug.print("GDS snapshot recording failure passed: no orphan publication; retry preserves the value\n", .{});
}

fn runStandaloneGdsTransfers(allocator: std.mem.Allocator, batch: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_internal_releases = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    var fill = std.mem.zeroes(gpu.state.DmaData);
    fill.source = 2;
    fill.source_address = 0x12345678;
    fill.destination = 1;
    fill.destination_address = 0x100;
    fill.byte_count = 8;
    var copy = fill;
    copy.source = 1;
    copy.source_address = 0x100;
    copy.destination = 0;
    copy.destination_address = 0x18000;
    const before = renderer.submitted_tick;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, fill));
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, copy));
    fill.source_address = 0xaabbccdd;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, fill));
    try std.testing.expect(!renderer.draw_batch_active);
    if (batch) {
        try std.testing.expectEqual(before, renderer.submitted_tick);
        try std.testing.expect(renderer.open_batch_commands);
    } else try std.testing.expect(renderer.submitted_tick >= before + 2);
    var observed: [8]u8 = undefined;
    try std.testing.expect(backend.vtable.read_wait.?(backend.context, copy.destination_address, &observed));
    try std.testing.expectEqual(@as(u64, 0x1234567812345678), std.mem.readInt(u64, &observed, .little));
    const gds = try renderer.readbackGdsStorage();
    try std.testing.expectEqual(@as(u64, 0xaabbccddaabbccdd), std.mem.readInt(u64, gds[0x100..][0..8], .little));
    // Submission sealing also flushes a transfer-only batch with no label read.
    fill.source_address = 9;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, fill));
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, copy));
    var ticket: u64 = 0;
    try std.testing.expect(backend.vtable.seal_submission.?(backend.context, &ticket));
    try std.testing.expect(ticket != 0 and !renderer.open_batch_commands);
    try std.testing.expectEqual(gpu.DcbBackend.CompletionStatus.complete, backend.vtable.poll_submission.?(backend.context, ticket, true));
    try std.testing.expectEqual(@as(u64, 0x0000000900000009), std.mem.readInt(u64, guest.bytes[0x18000..][0..8], .little));
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, fill));
    try std.testing.expect(backend.vtable.seal_submission.?(backend.context, &ticket));
    try std.testing.expectEqual(gpu.DcbBackend.CompletionStatus.complete, backend.vtable.poll_submission.?(backend.context, ticket, true));
    const snapshots_before_ready = renderer.gds_dma_snapshots;
    const ready_before = renderer.gds_snapshot_ready_reads;
    const submitted_before_ready = renderer.submitted_tick;
    copy.destination_address = 0x19000;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, copy));
    try std.testing.expectEqual(snapshots_before_ready, renderer.gds_dma_snapshots);
    try std.testing.expectEqual(ready_before + 1, renderer.gds_snapshot_ready_reads);
    try std.testing.expectEqual(submitted_before_ready, renderer.submitted_tick);
    try std.testing.expectEqual(@as(u64, 0x0000000900000009), std.mem.readInt(u64, guest.bytes[0x19000..][0..8], .little));
    std.debug.print("standalone GDS transfers passed (batch={}): ordered snapshots, CPU reads and submission completion\n", .{batch});
}

fn runGdsResidentMode(allocator: std.mem.Allocator, native: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_internal_releases = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    // Registered images bracket the label allocations but do not overlap them.
    // Treating the registry's coarse bounds as an exact hit disables every copy.
    _ = try renderer.image_aliases.register(allocator, .sampled_image, .{ .address = 0x10000, .size = 16 }, .{ .format = 1, .width = 2, .height = 2 });
    _ = try renderer.image_aliases.register(allocator, .sampled_image, .{ .address = 0x1f000, .size = 16 }, .{ .format = 1, .width = 2, .height = 2 });
    const code = [_]u32{
        0xbefc_0300, vop1(1, 1, 1), vop1(1, 2, 4),
        0xbefe_0402, 0xd802_0004,   0x0000_0102,
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 5 << 1);
    for ([_]u32{ 0x0100_0010, 1, 0, 0x100, 4 }, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    // Cross the descriptor ring boundary while one active high lane in each
    // workgroup updates the same counter. No CPU reads between dispatches.
    for (0..520) |index| {
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
        // Open command batching can hold all ten dispatches in one buffer.
        if (index == 9) try std.testing.expect(renderer.recording_command_buffer != null or renderer.pending_command_buffers.items.len != 0);
    }
    try std.testing.expect(renderer.gds_gpu_dirty);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, renderer.gds_storage.items[0x108..][0..4], .little));
    const dma = gpu.state.DmaData{
        .engine = 0,
        .source = 1,
        .source_cache_policy = 0,
        .source_address = 0x108,
        .destination = 0,
        .destination_cache_policy = 0,
        .destination_address = 0x18000,
        .byte_count = 8,
        .wait_for_previous = true,
        .write_confirm = true,
        .block_engine = true,
    };
    var dma_result: [8]u8 = undefined;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    try std.testing.expect(backend.vtable.read(backend.context, dma.destination_address, &dma_result));
    try std.testing.expectEqual(@as(u32, 1560), std.mem.readInt(u32, guest.bytes[0x18000..][0..4], .little));
    try state.writeRegister(.shader, compute.userDataBase() + 1, 2);
    for (0..8) |_| _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
    var partial = dma;
    partial.source = 2;
    partial.source_address = 7;
    partial.destination = 1;
    partial.destination_address = 0x10c;
    partial.byte_count = 4;
    var unrelated = std.mem.zeroes(gpu.state.ReleaseMem);
    unrelated.address = 0x1a000;
    unrelated.data_selection = 1;
    unrelated.data = 0xaabbccdd;
    try std.testing.expect(backend.vtable.release.?(backend.context, unrelated));
    const before_fill = renderer.submitted_tick;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
    if (native) {
        try std.testing.expectEqual(before_fill, renderer.submitted_tick);
        try std.testing.expectEqual(@as(u64, 1), renderer.gds_dma_fills);
        try std.testing.expect(renderer.gds_gpu_dirty and !renderer.gds_host_dirty);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[0x1a000..][0..4], .little));
        try std.testing.expect(renderer.deferred_internal_release_count != 0);
    }
    try state.writeRegister(.shader, compute.userDataBase() + 1, 3);
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    try std.testing.expect(backend.vtable.read(backend.context, dma.destination_address, &dma_result));
    try std.testing.expectEqual(@as(u32, 1617), std.mem.readInt(u32, guest.bytes[0x18000..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, guest.bytes[0x18004..][0..4], .little));
    guest.word(0x19000, 19);
    partial.source = 0;
    partial.source_address = 0x19000;
    partial.destination_address = 0x108;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    try std.testing.expect(backend.vtable.read(backend.context, dma.destination_address, &dma_result));
    try std.testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, guest.bytes[0x18000..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, guest.bytes[0x18004..][0..4], .little));
    renderer.retain_gds_on_gpu = false;
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 3, 1, 1 });
    try std.testing.expect(!renderer.gds_gpu_dirty);
    try std.testing.expectEqual(@as(u32, 37), std.mem.readInt(u32, (try renderer.readbackGdsStorage())[0x108..][0..4], .little));
    // Byte-granular packets retain the host path and preserve adjacent bytes.
    partial.source = 2;
    partial.source_address = 0x12121212;
    partial.destination_address = 0x10d;
    partial.byte_count = 2;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
    const before_host_copy = renderer.gds_dma_snapshots;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
    try std.testing.expectEqual(before_host_copy, renderer.gds_dma_snapshots);
    try std.testing.expect(backend.vtable.read(backend.context, dma.destination_address, &dma_result));
    try std.testing.expectEqual(@as(u32, 0x00121207), std.mem.readInt(u32, guest.bytes[0x18004..][0..4], .little));
    // A following GPU fill must upload this newer CPU shadow first.
    partial.destination_address = 0x110;
    partial.byte_count = 8;
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
    const final_gds = try renderer.readbackGdsStorage();
    try std.testing.expectEqual(@as(u32, 37), std.mem.readInt(u32, final_gds[0x108..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x00121207), std.mem.readInt(u32, final_gds[0x10c..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x12121212), std.mem.readInt(u32, final_gds[0x110..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x12121212), std.mem.readInt(u32, final_gds[0x114..][0..4], .little));
    try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), std.mem.readInt(u32, guest.bytes[0x1a000..][0..4], .little));
    if (native) {
        // Capture a value, reset GDS, then read the old copy through WAIT.
        // Projecting a release's zero payload or rereading current GDS fails.
        partial.source_address = 41;
        partial.destination_address = 0x108;
        partial.byte_count = 8;
        try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
        const before_copy = renderer.submitted_tick;
        try std.testing.expect(backend.vtable.dma_data.?(backend.context, dma));
        try std.testing.expectEqual(before_copy, renderer.submitted_tick);
        try std.testing.expectEqual(@as(u32, 37), std.mem.readInt(u32, guest.bytes[0x18000..][0..4], .little));
        partial.source_address = 0x52525252;
        try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
        try std.testing.expect(backend.vtable.read_wait.?(backend.context, dma.destination_address, &dma_result));
        try std.testing.expectEqual(@as(u64, 0x0000002900000029), std.mem.readInt(u64, &dma_result, .little));
        // A byte-sized CPU GDS mutation must wait for the earlier copy's read.
        var later = dma;
        later.destination_address = 0x19000;
        try std.testing.expect(backend.vtable.dma_data.?(backend.context, later));
        partial.source_address = 0xaa;
        partial.byte_count = 1;
        try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
        try std.testing.expect(backend.vtable.read(backend.context, later.destination_address, &dma_result));
        try std.testing.expectEqual(@as(u64, 0x5252525252525252), std.mem.readInt(u64, &dma_result, .little));
        const host_modified = try renderer.readbackGdsStorage();
        try std.testing.expectEqual(@as(u32, 0x525252aa), std.mem.readInt(u32, host_modified[0x108..][0..4], .little));
        // Cross the deferred FIFO capacity, verifying every independent copy.
        for (0..270) |i| {
            partial.source_address = @intCast(i + 1);
            partial.byte_count = 8;
            try std.testing.expect(backend.vtable.dma_data.?(backend.context, partial));
            later.destination_address = 0x1b000 + i * 8;
            try std.testing.expect(backend.vtable.dma_data.?(backend.context, later));
        }
        try std.testing.expect(backend.vtable.drain_releases.?(backend.context));
        for (0..270) |i| {
            const pair = guest.bytes[0x1b000 + i * 8 ..][0..8];
            const expected: u64 = @intCast(i + 1);
            try std.testing.expectEqual(expected | (expected << 32), std.mem.readInt(u64, pair, .little));
        }
        // Earlier copies may already be CPU-ready. The 270 queued fill/copy
        // pairs above still require independent snapshots across FIFO reuse.
        try std.testing.expect(renderer.gds_dma_snapshots >= 270);
    }
    std.debug.print("resident GDS passed (native DMA={}): 520 queued producers, partial fills, unrelated release ordering, unaligned writes and resumed atomics\n", .{native});
}

fn runGdsMemoryProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xbefc_0300, // M0 = base / size
        vop1(1, 1, 1),
        vop1(1, 2, 4),
        vop1(1, 3, 5),
        0xbefe_0402, // EXEC = s2:s3, one writer or no writer
        0xd936_0004, 0x0000_0201, // ds_write_b64 v1, v2:v3 offset:4 gds
        0xbf81_0000,
    };
    const read_code = [_]u32{
        0xbefc_0300,
        vop1(1, 1, 6),
        0xd9da_0004, 0x0400_0001, // ds_read_b64 v4:v5, v1 offset:4 gds
        0xd8da_0004, 0x0400_0001, // same first word through ds_read_b32
        0xe074_2000, 0x8002_0400, // all lanes store the pair through V#s8
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    for (read_code, 0..) |word, index| guest.word(0x200 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 12 << 1);
    const Case = struct { m0: u32 = 0x0100_0010, address: u32 = 4, mask: u64 = 1, values: [2]u32 = .{ 11, 22 }, expected: [2]u32 };
    const cases = [_]Case{
        .{ .expected = .{ 11, 22 } },
        .{ .address = 8, .values = .{ 33, 44 }, .expected = .{ 33, 0 } }, // second word outside segment
        .{ .mask = 0, .values = .{ 99, 99 }, .expected = .{ 11, 33 } },
        .{ .address = 0xffff_fffc, .expected = .{ 0, 0 } }, // relative offset wraps
        .{ .m0 = 0xfffc_0010, .address = 0, .expected = .{ 0, 0 } }, // physical 64 KiB boundary
        .{ .m0 = 0x0100_0000, .expected = .{ 0, 0 } },
        .{ .m0 = 0x0200_0010, .mask = @as(u64, 1) << 40, .values = .{ 55, 66 }, .expected = .{ 55, 66 } },
    };
    var expected_gds: [64 * 1024]u8 = @splat(0);
    for (cases, 0..) |case, pass| {
        const destination: u32 = 0x18000 + @as(u32, @intCast(pass)) * 0x1000;
        const userdata = [_]u32{ case.m0, case.address, @truncate(case.mask), @truncate(case.mask >> 32), case.values[0], case.values[1], case.address, 0, destination, 8 << 16, 64, 0 };
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        try state.writeRegister(.shader, compute.programRegisterBase(), 2);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [512]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (0..64) |lane| for (case.expected, 0..) |expected, component| {
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 8 + component * 4 ..][0..4], .little));
        };
        switch (pass) {
            0 => {
                std.mem.writeInt(u32, expected_gds[0x108..][0..4], 11, .little);
                std.mem.writeInt(u32, expected_gds[0x10c..][0..4], 22, .little);
            },
            1 => std.mem.writeInt(u32, expected_gds[0x10c..][0..4], 33, .little),
            6 => {
                std.mem.writeInt(u32, expected_gds[0x208..][0..4], 55, .little);
                std.mem.writeInt(u32, expected_gds[0x20c..][0..4], 66, .little);
            },
            else => {},
        }
        try std.testing.expectEqualSlices(u8, &expected_gds, (try renderer.readbackGdsStorage()));
    }
    std.debug.print("GDS memory passed: persistent word pairs, low/high EXEC, per-word segment bounds, address wrap and physical bounds\n", .{});
}

fn runIntegerFormatStoreProbe(allocator: std.mem.Allocator) !void {
    var guest = GuestMemory{};
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    _ = renderer.dcbBackend(guest.interface());
    const cases = [_]struct { format: u32, width: u8, components: u8 }{
        .{ .format = 5, .width = 1, .components = 1 }, // R8_UINT
        .{ .format = 18, .width = 1, .components = 2 }, // R8G8_UINT
        .{ .format = 60, .width = 1, .components = 4 }, // R8G8B8A8_UINT light counts
        .{ .format = 6, .width = 1, .components = 1 },
        .{ .format = 19, .width = 1, .components = 2 },
        .{ .format = 61, .width = 1, .components = 4 },
        .{ .format = 11, .width = 2, .components = 1 }, // R16_UINT light indices
        .{ .format = 12, .width = 2, .components = 1 },
        .{ .format = 20, .width = 4, .components = 1 }, // unchanged R32_UINT
    };
    const stage = gpu.resources.ShaderStage.compute;
    for (cases, 0..) |case, case_index| {
        for ([_]bool{ false, true }, 0..) |inactive, phase| {
            const code_address: u32 = 0x100 + @as(u32, @intCast(case_index * 2 + phase)) * 0x100;
            const target: u32 = 0x4000 + @as(u32, @intCast(case_index * 2 + phase)) * 0x400;
            const stride: u32 = @as(u32, case.width) * case.components;
            const length: usize = 60 * stride;
            @memset(guest.bytes[target..][0..length], 0xa5);
            var code: std.ArrayList(u32) = .empty;
            defer code.deinit(allocator);
            const signed = case.format == 6 or case.format == 19 or case.format == 61 or case.format == 12;
            // Each lane has its own first component. The other components
            // distinguish a packed record from repeated scalar stores.
            try code.append(allocator, vop1(1, 1, 256));
            for ([_]u32{ if (signed) 0xffff_ffff else 7, if (signed) 0xffff_fffe else 11, if (signed) 0xffff_fffd else 13 }, 0..) |value, index| {
                try code.appendSlice(allocator, &.{ vop1(1, @intCast(index + 2), 255), value });
            }
            if (inactive) try code.append(allocator, 0xbefe_0480); // EXEC = 0
            try code.appendSlice(allocator, &mubuf(@as(u7, 4) + @as(u7, @intCast(case.components - 1)), 0, 1, 0, 0));
            try code.append(allocator, 0xbf81_0000);
            for (code.items, 0..) |word, index| guest.word(code_address + index * 4, word);
            var state = gpu.State{};
            try state.writeRegister(.shader, stage.programRegisterBase(), code_address >> 8);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
            try state.writeRegister(.shader, 0x213, 4 << 1);
            const descriptor = [_]u32{ target, stride << 16, 60, (case.format << 12) | 4 | (5 << 3) | (6 << 6) | (7 << 9) };
            for (descriptor, 0..) |word, index| try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(index)), word);
            // Four extra lanes exercise the descriptor boundary. Sixty
            // adjacent records exercise byte/halfword sharing in one SSBO.
            _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
            var result: [240]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(target, result[0..length]);
            for (0..60) |lane| {
                const values = [_]u32{ @intCast(lane), if (signed) 0xffff_ffff else 7, if (signed) 0xffff_fffe else 11, if (signed) 0xffff_fffd else 13 };
                for (0..case.components) |component| for (0..case.width) |byte| {
                    const expected: u8 = if (inactive) 0xa5 else @truncate(values[component] >> @as(u5, @intCast(byte * 8)));
                    try std.testing.expectEqual(expected, result[lane * stride + component * case.width + byte]);
                };
            }
        }
    }
    std.debug.print("integer format stores passed: packed byte/halfword records, signed components, R32, EXEC and bounds\n", .{});
}

fn runPackedChannelOrderProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{ 0xe00c_0000, 0x8000_0400, 0xe078_0000, 0x8001_0400, 0xbf81_0000 };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    // Independent packed words, including a captured tree normal. The two
    // 10-bit layouts and both mini-float layouts must not exchange channels.
    const cases = [_]struct { format: u32, bits: u32, expected: [4]f32 }{
        // Yotei animation V#s use the GFX10 packed SNORM format omitted from
        // the public RDNA2 format table. X/Y have 11 bits and Z has 10 bits.
        .{ .format = 31, .bits = (511 << 22) | (2047 << 11) | 1024, .expected = .{ -1, -1.0 / 1023.0, 1, 1 } },
        .{ .format = 31, .bits = (512 << 22) | (1023 << 11) | 513, .expected = .{ 513.0 / 1023.0, 1, -1, 1 } },
        .{ .format = 31, .bits = (767 << 22) | (1535 << 11) | 2047, .expected = .{ -1.0 / 1023.0, -513.0 / 1023.0, -257.0 / 511.0, 1 } },
        .{ .format = 51, .bits = 0x3df8_74a2, .expected = .{ 162.0 / 511.0, -483.0 / 511.0, -33.0 / 511.0, 0 } },
        .{ .format = 51, .bits = (2 << 30) | (511 << 20) | (1023 << 10) | 512, .expected = .{ -1, -1.0 / 511.0, 1, -1 } },
        .{ .format = 50, .bits = (3 << 30) | (512 << 20) | (256 << 10) | 1023, .expected = .{ 1, 256.0 / 1023.0, 512.0 / 1023.0, 1 } },
        .{ .format = 45, .bits = (511 << 22) | (1023 << 12) | (512 << 2) | 2, .expected = .{ -1, -1, -1.0 / 511.0, 1 } },
        .{ .format = 44, .bits = (512 << 22) | (256 << 12) | (1023 << 2) | 3, .expected = .{ 1, 1, 256.0 / 1023.0, 512.0 / 1023.0 } },
        .{ .format = 36, .bits = (0x200 << 22) | (0x3c0 << 11) | 0x380, .expected = .{ 0.5, 1, 2, 1 } },
        .{ .format = 43, .bits = (0x400 << 21) | (0x3c0 << 10) | 0x1c0, .expected = .{ 0.5, 1, 2, 1 } },
    };
    for (cases, 0..) |case, index| {
        const source: u32 = 0x4000 + @as(u32, @intCast(index)) * 0x100;
        const destination = source + 0x1000;
        guest.word(source, case.bits);
        for ([_]u32{ source, 0, 4, (case.format << 12) | 4 | (5 << 3) | (6 << 6) | (7 << 9), destination, 0, 16, 0 }, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (case.expected, 0..) |expected, channel| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little));
            if (@abs(expected - actual) > 0.00001) std.debug.print("packed format={d} channel={d} expected={d} actual={d}\n", .{ case.format, channel, expected, actual });
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
    }
    std.debug.print("Packed channel order passed: animation and tree SNORM, signed endpoints, UNORM and both mini-float layouts\n", .{});
}

fn runConstantBufferFetchProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = SizedGuestMemory(256 * 1024){};
    _ = renderer.dcbBackend(guest.interface());
    guest.word(0x10000, 0x8123_2979);
    guest.word(0x10004, 0x7654_3210);
    const compute = gpu.resources.ShaderStage.compute;
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x213, 8 << 1);
    const code = [_]u32{
        0xe000_2000, 0x8000_0100, // format_x, v0 index (stride zero), v1 result
        0xe070_2000, 0x8001_0100, // output[v0] = v1
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    for ([_]u32{ 0, 2, 3 }, 0..) |bounds, case_index| {
        const destination: u32 = 0x11000 + @as(u32, @intCast(case_index)) * 0x1000;
        for ([_]u32{ 0x10000, 0, 1, (bounds << 28) | (20 << 12) | 4, destination, 4 << 16, 64, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var output: [256]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (0..64) |lane|
            try std.testing.expectEqual(@as(u32, if (bounds == 2) 0x8123_2979 else 0), std.mem.readInt(u32, output[lane * 4 ..][0..4], .little));
    }
    std.debug.print("constant buffer fetch: disabled bounds preserve all 32 primitive-ID bits\n", .{});
}

fn runPackedBufferProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = SizedGuestMemory(256 * 1024){};
    _ = renderer.dcbBackend(guest.interface());
    guest.word(0x10000, 0x01ff_807f);
    guest.word(0x10004, 0x0000_0080);
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    for (0..6) |index| {
        try code.appendSlice(allocator, &.{
            vop1(1, 1, 255),                                                                            0xa5a5_1234,
            0xe000_0000 | (@as(u32, @intCast(0x20 + index)) << 18) | @as(u32, if (index < 4) 1 else 3),
            0x8000_0100, // D16 load from V#s0 to v1
            0xe070_0000 | @as(u32, @intCast(index * 4)), 0x8001_0100, // result to V#s4
        });
    }
    // A fresh VGPR may receive its two halves in separate loads. Only the
    // loaded half is defined after the first instruction; both are defined
    // after the complementary load, which must preserve the first half.
    for (0..6) |index| {
        const opcode: u32 = @intCast(0x20 + index);
        const destination = ([_]u32{ 64, 65, 109, 127, 128, 255 })[index];
        const offset: u32 = if (index < 4) 1 else 3;
        const output: u32 = @intCast(28 + index * 8);
        try code.appendSlice(allocator, &.{
            0xe000_0000 | (opcode << 18) | offset,       0x8000_0000 | (destination << 8),
            0xe070_0000 | output,                        0x8001_0000 | (destination << 8),
            0xe000_0000 | ((opcode ^ 1) << 18) | offset, 0x8000_0000 | (destination << 8),
            0xe070_0000 | (output + 4),                  0x8001_0000 | (destination << 8),
        });
    }
    // An out-of-bounds half load zeros only the selected half.
    try code.appendSlice(allocator, &.{ vop1(1, 1, 255), 0xa5a5_1234, 0xe084_0010, 0x8000_0100, 0xe070_0018, 0x8001_0100, 0xbf81_0000 });
    for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x10000, 0, 8, 0, 0x11000, 0, 256, 0 }, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    var output: [256]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x11000, &output);
    const expected = [_]u32{ 0xa5a5_0080, 0x0080_1234, 0xa5a5_ff80, 0xff80_1234, 0xa5a5_8001, 0x8001_1234, 0x0000_1234 };
    for (expected, 0..) |value, index| try std.testing.expectEqual(value, std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
    for ([_]u32{ 0x80, 0x80, 0xff80, 0xff80, 0x8001, 0x8001 }, 0..) |value, index| {
        const first = std.mem.readInt(u32, output[28 + index * 8 ..][0..4], .little);
        try std.testing.expectEqual(value, if (index % 2 == 0) first & 0xffff else first >> 16);
        try std.testing.expectEqual(value | (value << 16), std.mem.readInt(u32, output[32 + index * 8 ..][0..4], .little));
    }

    // CMPX compares only the low half, preserves VCC, and disables matching
    // lanes in both halves of a wave. A disabled lane retains its sentinel.
    const compare_code = [_]u32{
        vop1(1, 1, 255), 0xa5a5_1234,
        0x3606_009f, // v_and_b32 v3, 31, v0
        0x3806_06ff, 0x1234_0000, // v_or_b32 v3, high-half sentinel, v3
        0xbeea_04c1, // VCC = all ones
        0xbefe_04c1, // EXEC = all ones
        0x7d7a_0680, // v_cmpx_ne_u16 0, v3
        0xe070_2000, 0x8001_0100, // indexed store v1
        0xbefe_04c1, // restore EXEC
        vop1(1, 2, 106),
        0xe070_2100, 0x8001_0200, // indexed VCC sentinel in second half
        0xbf81_0000,
    };
    for (compare_code, 0..) |word, index| guest.word(0x300 + index * 4, word);
    // A second output avoids stale CPU data in the resident first buffer.
    for (0..128) |index| guest.word(0x12000 + index * 4, 0x1234_5678);
    try state.writeRegister(.shader, compute.programRegisterBase(), 3);
    try state.writeRegister(.shader, compute.userDataBase() + 4, 0x12000);
    try state.writeRegister(.shader, compute.userDataBase() + 5, 4 << 16);
    try state.writeRegister(.shader, compute.userDataBase() + 6, 128);
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
    var compared: [512]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x12000, &compared);
    for (0..64) |lane| {
        try std.testing.expectEqual(@as(u32, if (lane % 32 == 0) 0x1234_5678 else 0xa5a5_1234), std.mem.readInt(u32, compared[lane * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xffff_ffff), std.mem.readInt(u32, compared[256 + lane * 4 ..][0..4], .little));
    }
    const format_code = [_]u32{
        0xe20c_0000, 0x8000_0400, // format D16 xyzw -> v4:v5
        0xe074_0000, 0x8001_0400,
        0xe208_0000, 0x8000_0400, // xyz -> v4:v5
        0xe074_0008, 0x8001_0400,
        0xe204_0000, 0x8000_0400, // xy -> v4
        0xe070_0010, 0x8001_0400,
        0xe200_0000, 0x8000_0400, // x -> v4
        0xe070_0014, 0x8001_0400,
        0xbf81_0000,
    };
    for (format_code, 0..) |word, index| guest.word(0x500 + index * 4, word);
    guest.word(0x14000, 0xff00_ff00);
    try state.writeRegister(.shader, compute.programRegisterBase(), 5);
    const formats = [_]struct { format: u32, pair: u32 }{
        .{ .format = 56, .pair = 0x3c00_0000 }, // UNORM -> half floats
        .{ .format = 60, .pair = 0x00ff_0000 }, // UINT -> unsigned halfwords
        .{ .format = 61, .pair = 0xffff_0000 }, // SINT -> signed halfwords
    };
    for (formats, 0..) |case, case_index| {
        const destination: u32 = 0x15000 + @as(u32, @intCast(case_index)) * 0x1000;
        for ([_]u32{ 0x14000, 0, 4, (case.format << 12) | 4 | (5 << 3) | (6 << 6) | (7 << 9), destination, 0, 256, 0 }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for ([_]u32{ case.pair, case.pair, case.pair, 0, case.pair, 0 }, 0..) |value, index| {
            try std.testing.expectEqual(value, std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
        }
    }
    const store_formats = [_]struct { format: u32, count: u32, width: u32, high: bool = false }{
        .{ .format = 13, .count = 1, .width = 2 },
        .{ .format = 29, .count = 2, .width = 2 },
        .{ .format = 74, .count = 3, .width = 4 },
        .{ .format = 71, .count = 4, .width = 2 },
        .{ .format = 77, .count = 4, .width = 4 },
        .{ .format = 11, .count = 1, .width = 2, .high = true },
        .{ .format = 12, .count = 1, .width = 2, .high = true },
        .{ .format = 13, .count = 1, .width = 2, .high = true },
        .{ .format = 20, .count = 1, .width = 4, .high = true },
        .{ .format = 21, .count = 1, .width = 4, .high = true },
        .{ .format = 22, .count = 1, .width = 4, .high = true },
    };
    for (store_formats, 0..) |case, case_index| {
        const program: u32 = 7 + @as(u32, @intCast(case_index));
        const destination: u32 = 0x18000 + @as(u32, @intCast(case_index)) * 0x1000;
        const stride = case.count * case.width;
        const store_word: u32 = if (case.high) 0xe09c_6000 else 0xe200_2000 | ((0x83 + case.count) << 18);
        const store_code = [_]u32{
            vop1(1, 1, 255), 0xc000_3c00,
            vop1(1, 2, 255), 0x8000_3800,
            0x3606_009f, 0x7d7a_0680, // disable lanes 0 and 32
            store_word,  0x8001_0100,
            0xbefe_04c1, // restore EXEC; an OOB store must preserve word zero
            vop1(1, 0, 192), // index 64
            store_word,
            0x8001_0100,
            0xbf81_0000,
        };
        for (store_code, 0..) |word, index| guest.word(program * 256 + index * 4, word);
        for (0..stride * 16) |index| guest.word(destination + index * 4, 0x1234_5678);
        try state.writeRegister(.shader, compute.programRegisterBase(), program);
        for ([_]u32{ destination, stride << 16, 64, (case.format << 12) | 4 | (5 << 3) | (6 << 6) | (7 << 9) }, 0..) |word, index| {
            try state.writeRegister(.shader, compute.userDataBase() + 4 + @as(u32, @intCast(index)), word);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        var stored: [1024]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, stored[0 .. stride * 64]);
        const half_values = [_]u16{ 0x3c00, 0xc000, 0x3800, 0x8000 };
        const float_values = [_]u32{ 0x3f80_0000, 0xc000_0000, 0x3f00_0000, 0x8000_0000 };
        for (0..64) |lane| {
            for (0..case.count) |component| {
                const offset = lane * stride + component * case.width;
                if (case.width == 2) {
                    const expected_half: u16 = if (lane % 32 == 0) (if (offset % 4 == 0) 0x5678 else 0x1234) else half_values[if (case.high) 1 else component];
                    try std.testing.expectEqual(expected_half, std.mem.readInt(u16, stored[offset..][0..2], .little));
                } else {
                    const expected_word: u32 = if (case.high) switch (case.format) {
                        20 => 0xc000,
                        21 => 0xffff_c000,
                        else => float_values[1],
                    } else float_values[component];
                    try std.testing.expectEqual(if (lane % 32 == 0) @as(u32, 0x1234_5678) else expected_word, std.mem.readInt(u32, stored[offset..][0..4], .little));
                }
            }
        }
    }
    const class_code = [_]u32{
        0xe030_2000,     0x8000_1500,
        vop1(1, 1, 255), 0xa5a5_1234,
        0xbeea_04c1,     0xbefe_04c1,
        0x7d31_70f9, 0x8636_0015, // actual scene CMPX CLASS -abs(v21), negative finite/zero
        0xe070_2000, 0x8001_0100,
        0xbefe_04c1, vop1(1, 2, 106),
        0xe070_2040, 0x8001_0200,
        0xbf81_0000,
    };
    for (class_code, 0..) |word, index| guest.word(0xd00 + index * 4, word);
    const class_values = [_]u32{ 0, 0x8000_0000, 1, 0x8000_0001, 0x3f80_0000, 0xbf80_0000, 0x7f80_0000, 0xff80_0000, 0x7fc0_0000, 0x7f80_0001 };
    for (class_values, 0..) |word, index| guest.word(0x1d000 + index * 4, word);
    for (0..32) |index| guest.word(0x1e000 + index * 4, 0x1234_5678);
    for ([_]u32{ 0x1d000, 4 << 16, class_values.len, 0, 0x1e000, 4 << 16, 32, 0 }, 0..) |word, index| {
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    }
    try state.writeRegister(.shader, compute.programRegisterBase(), 13);
    _ = try renderer.dispatchRdna2State(&state, .{ class_values.len, 1, 1 }, .{ 1, 1, 1 });
    var classified: [128]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x1e000, &classified);
    for (0..class_values.len) |lane| {
        try std.testing.expectEqual(@as(u32, if (lane < 6) 0xa5a5_1234 else 0x1234_5678), std.mem.readInt(u32, classified[lane * 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xffff_ffff), std.mem.readInt(u32, classified[64 + lane * 4 ..][0..4], .little));
    }
    std.debug.print("packed buffer probe passed: D16 loads/stores, adjacent halfwords, bounds, half/float packing, CMPX U16 and CLASS F32\n", .{});
}

fn runPackedHalfClearProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        vop1(6, 1, 261),  vop1(1, 2, 242), vop2(4, 3, 1, 2),
        vop1(1, 4, 255),  0x3f40_0000,     vop2(8, 5, 3, 4),
        vop2(8, 6, 3, 3), vop1(1, 7, 255), 0xbfc0_0000,
        vop2(8, 6, 6, 7), vop1(1, 8, 255), 0x3f40_0000,
        vop2(3, 6, 6, 8), vop1(1, 7, 128), vop1(1, 8, 242),
        0xf800_08cf,      0x0807_0605,     0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    const fragment = [_]u32{ vop1(1, 0, 255), 0x3800_3400, vop1(1, 1, 255), 0x3c00_3a00, 0xf800_0c0f, 0x0100, 0xbf81_0000 };
    for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
    const clear = [_]u32{ 0xd746_0004, 0x0401_0c08, vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7), 0xe01c_2000, 0x8000_0004, 0xbf81_0000 };
    for (clear, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 },                       .{ 0x31b, 0 },               .{ 0x31c, (12 << 2) | (7 << 8) },
        .{ 0x31d, 0 },               .{ 0x390, 0 },                       .{ 0x3a8, 0 },               .{ 0x3b0, (63 << 14) | 63 },
        .{ 0x3b8, 1 << 24 },         .{ 0x08e, 15 },                      .{ 0x1c5, 4 },               .{ 0x00c, 0 },
        .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },
        .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },               .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x2000, 16 << 16, 2048, (75 << 12) | 0xfac }, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const patterns = [_][2]u32{ .{ 0, 0x3c00_0000 }, .{ 0xb400_3800, 0x4000_3a00 }, .{ 0x3c00_3c00, 0x3800_3400 } };
    for ([_]bool{ false, true }) |unbound| {
        for (patterns) |pattern| {
            try state.writeRegister(.context, 0x318, 0x20);
            _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            if (renderer.last_draw_error) |err| return err;
            // The preceding colour write stays GPU-resident. Neither its old
            // texels nor the clear should cross to the CPU before observation.
            if (unbound) try state.writeRegister(.context, 0x318, 0);
            for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), pattern[i % 2]);
            const before = renderer.frame_profile.readback_bytes;
            const report = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 32, 1, 1 });
            try std.testing.expectEqual(@as(usize, 0), report.spirv_words);
            try std.testing.expectEqual(before, renderer.frame_profile.readback_bytes);
            try renderer.flushPendingGuestWrites();
            for (0..64 * 64) |pixel| for (pattern, 0..) |word, i| {
                try std.testing.expectEqual(word, std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 8 + i * 4 ..][0..4], .little));
            };
        }
    }
    // A prefix fill must preserve all bytes outside the described allocation.
    var preserved: [64 * 64 * 8]u8 = undefined;
    @memcpy(&preserved, guest.bytes[0x2000..0xa000]);
    try state.writeRegister(.shader, 0x242, 1024);
    for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), patterns[0][i % 2]);
    const partial = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 16, 1, 1 });
    try std.testing.expect(partial.spirv_words != 0);
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqualSlices(u8, preserved[16384..], guest.bytes[0x6000..0xa000]);
    for (0..2048) |pixel| try std.testing.expectEqual(@as(u64, 0x3c00_0000_0000_0000), std.mem.readInt(u64, guest.bytes[0x2000 + pixel * 8 ..][0..8], .little));
    // A full clear after a pending raw store must supersede that buffer too.
    _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 16, 1, 1 });
    try state.writeRegister(.shader, 0x242, 2048);
    for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), patterns[1][i % 2]);
    const pending = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 32, 1, 1 });
    try std.testing.expect(pending.spirv_words != 0);
    try renderer.flushPendingGuestWrites();
    for (0..4096) |pixel| for (patterns[1], 0..) |word, i| {
        try std.testing.expectEqual(word, std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 8 + i * 4 ..][0..4], .little));
    };
    // Uniform whole-buffer fills can replace the general kernel even when
    // an earlier typed store still owns the resident buffer. Keep all writes
    // queued, so missing transfer/shader dependencies are visible here.
    for ([_]u32{ 0, 0x3c003c00, 0xdeadbeef }) |value| {
        for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), patterns[1][i % 2]);
        // Half coverage bypasses the whole-image clear shortcut and leaves
        // the exact full-sized SSBO dirty for the following uniform fill.
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 16, 1, 1 });
        for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), value);
        const before = renderer.frame_profile.readback_bytes;
        const filled = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 32, 1, 1 });
        try std.testing.expectEqual(@as(usize, 0), filled.spirv_words);
        try std.testing.expectEqual(before, renderer.frame_profile.readback_bytes);
        try renderer.flushPendingGuestWrites();
        for (0..8192) |i| try std.testing.expectEqual(value, std.mem.readInt(u32, guest.bytes[0x2000 + i * 4 ..][0..4], .little));
    }
    // Four-byte G-buffer targets use the same 16-byte raw store. Exercise
    // both RG16F and signed normal bytes with actual GPU attachment writes,
    // including the compute clear before graphics rebinds the attachment.
    for ([_]struct { format: u32, number: u32, patterns: [3]u32 }{
        .{ .format = 5, .number = 7, .patterns = .{ 0, 0xb4003800, 0x40003a00 } },
        .{ .format = 10, .number = 1, .patterns = .{ 0x7f000000, 0x7f817f00, 0x3f1fc15f } },
    }, 0..) |target, target_index| {
        const address: u32 = @intCast(0x10000 + target_index * 0x4000);
        try state.writeRegister(.context, 0x31c, (target.format << 2) | (target.number << 8));
        try state.writeRegister(.shader, 0x240, address);
        try state.writeRegister(.shader, 0x242, 1024);
        for ([_]bool{ false, true }) |unbound| {
            for (target.patterns) |pattern| {
                try state.writeRegister(.context, 0x318, address >> 8);
                _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
                if (renderer.last_draw_error) |err| return err;
                if (unbound) try state.writeRegister(.context, 0x318, 0);
                for (0..4) |i| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(i)), pattern);
                const before = renderer.frame_profile.readback_bytes;
                const cleared = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 16, 1, 1 });
                try std.testing.expectEqual(@as(usize, 0), cleared.spirv_words);
                try std.testing.expectEqual(before, renderer.frame_profile.readback_bytes);
                try renderer.flushPendingGuestWrites();
                for (0..64 * 64) |pixel| {
                    try std.testing.expectEqual(pattern, std.mem.readInt(u32, guest.bytes[address + pixel * 4 ..][0..4], .little));
                }
            }
        }
    }
    std.debug.print("packed clears passed: RGBA16F/RG16F/RGBA8_SNORM patterns, active/unbound targets, partial fill guards and queued resident-buffer fills\n", .{});
}

fn runDccSingleClearProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        vop1(6, 1, 261),  vop1(1, 2, 242), vop2(4, 3, 1, 2),
        vop1(1, 4, 255),  0x3f40_0000,     vop2(8, 5, 3, 4),
        vop2(8, 6, 3, 3), vop1(1, 7, 255), 0xbfc0_0000,
        vop2(8, 6, 6, 7), vop1(1, 8, 255), 0x3f40_0000,
        vop2(3, 6, 6, 8), vop1(1, 7, 128), vop1(1, 8, 242),
        0xf800_08cf,      0x0807_0605,     0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    const fragment = [_]u32{ vop1(1, 0, 255), 0x3800_3400, 0xf800_0c03, 0, 0xbf81_0000 };
    for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
    const clear = [_]u32{ 0xd746_0004, 0x0401_0c08, vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7), 0xe01c_2000, 0x8000_0004, 0xbf81_0000 };
    for (clear, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 },               .{ 0x31b, 0 },                       .{ 0x31c, (5 << 2) | (7 << 8) | (1 << 28) },
        .{ 0x31d, 0 },               .{ 0x325, 0x80 },            .{ 0x390, 0 },                       .{ 0x3a8, 0 },
        .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 3 },                       .{ 0x1c5, 4 },
        .{ 0x00c, 0 },               .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 64 | (64 << 16) },
        .{ 0x1e0, 0 },               .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x2000, 256 << 16, 64, (20 << 12) | 4, 0, 0, 0, 0 }, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for ([_]u32{ 0x7e00_7e00, 0x3400_3800, 0x7c00_fc00 }) |value| {
        @memset(guest.bytes[0x8000..0x8040], 0xff);
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0x3800_3400), std.mem.readInt(u32, guest.bytes[0x2000 + (32 * 64 + 32) * 4 ..][0..4], .little));
        // Each DCC byte covers 256 source bytes. The typed buffer kernel
        // writes only the representative texel, not a linear pixel fill.
        @memset(guest.bytes[0x8000..0x8040], 0x10);
        try state.writeRegister(.shader, 0x244, value);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        for (0..64 * 64) |pixel| {
            const actual = std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 4 ..][0..4], .little);
            if (value == 0x7e00_7e00) {
                try std.testing.expect(std.math.isNan(@as(f16, @bitCast(@as(u16, @truncate(actual))))));
                try std.testing.expect(std.math.isNan(@as(f16, @bitCast(@as(u16, @truncate(actual >> 16))))));
            } else try std.testing.expectEqual(value, actual);
        }
    }
    std.debug.print("DCC single-texel clears passed: resident RG16F, repeated rendering, finite values, NaNs and infinities\n", .{});
}

fn runDccMetadataClearProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        vop1(6, 1, 261),  vop1(1, 2, 242), vop2(4, 3, 1, 2),
        vop1(1, 4, 255),  0x3f40_0000,     vop2(8, 5, 3, 4),
        vop2(8, 6, 3, 3), vop1(1, 7, 255), 0xbfc0_0000,
        vop2(8, 6, 6, 7), vop1(1, 8, 255), 0x3f40_0000,
        vop2(3, 6, 6, 8), vop1(1, 7, 128), vop1(1, 8, 242),
        0xf800_08cf,      0x0807_0605,     0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    const fragment = [_]u32{ vop1(1, 0, 255), 0x3800_3400, vop1(1, 1, 255), 0x3c00_3a00, 0xf800_0c0f, 0x0100, 0xbf81_0000 };
    for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
    const clear = [_]u32{ 0xd746_0004, 0x0401_0c08, vop1(1, 0, 4), vop1(1, 1, 5), vop1(1, 2, 6), vop1(1, 3, 7), 0xe01c_2000, 0x8000_0004, 0xbf81_0000 };
    for (clear, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 },               .{ 0x31b, 0 },                       .{ 0x31c, (12 << 2) | (7 << 8) | (1 << 28) },
        .{ 0x31d, 0 },               .{ 0x325, 0x1c0 },           .{ 0x390, 0 },                       .{ 0x3a8, 0 },
        .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 15 },                      .{ 0x1c5, 4 },
        .{ 0x00c, 0 },               .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 64 | (64 << 16) },
        .{ 0x1e0, 0 },               .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for ([_]u32{ 0x1c000, 16 << 16, 64, (75 << 12) | 0xfac, 0, 0, 0, 0 }, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for ([_]u32{ 0, 0x4040_4040, 0x8080_8080, 0xc0c0_c0c0, 0 }) |value| {
        @memset(guest.bytes[0x1c000..0x1c400], 0xff);
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0x3800_3400), std.mem.readInt(u32, guest.bytes[0x2000 + (32 * 64 + 32) * 8 ..][0..4], .little));
        for (0..4) |word| try state.writeRegister(.shader, 0x244 + @as(u32, @intCast(word)), value);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        for (0..64 * 64) |pixel| for (0..4) |channel| {
            const expected: u16 = if (value & (if (channel == 3) @as(u32, 0x40) else 0x80) != 0) 0x3c00 else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u16, guest.bytes[0x2000 + pixel * 8 + channel * 2 ..][0..2], .little));
        };
    }
    // Tetris clears DCC through the four-instruction R32 fill as well as
    // the packed RGBA fill above. Repaint between clears so an unchanged
    // metadata value must still invalidate the previous resident colour.
    const linear_clear = [_]u32{ 0xd746_0000, 0x0401_0c04, vop1(1, 1, 255), 0, 0xe010_2000, 0x8000_0100, 0xbf81_0000 };
    for (linear_clear, 0..) |word, index| guest.word(0x100 + index * 4, word);
    try state.writeRegister(.shader, 0x213, (4 << 1) | (1 << 7));
    for ([_]u32{ 0x1c000, 4 << 16, 256, (20 << 12) | 0xfac }, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
    for ([_]u32{ 0, 0x4040_4040, 0x8080_8080, 0xc0c0_c0c0, 0 }) |value| {
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        guest.word(0x10c, value);
        _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 4, 1, 1 });
        try renderer.flushPendingGuestWrites();
        for (0..64 * 64) |pixel| for (0..4) |channel| {
            const expected: u16 = if (value & (if (channel == 3) @as(u32, 0x40) else 0x80) != 0) 0x3c00 else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u16, guest.bytes[0x2000 + pixel * 8 + channel * 2 ..][0..2], .little));
        };
    }
    @memset(guest.bytes[0x1c000..0x1c400], 0xff);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    try renderer.flushPendingGuestWrites();
    var preserved: [64 * 64 * 8]u8 = undefined;
    @memcpy(&preserved, guest.bytes[0x2000..0xa000]);
    // Partial metadata, mixed keys and the uncompressed key must not clear
    // the whole attachment. Exercise the direct PM4 write path separately.
    try std.testing.expect(backend.vtable.write(backend.context, 0x1c000, &.{ 0, 0, 0, 0 }));
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqualSlices(u8, &preserved, guest.bytes[0x2000..0xa000]);
    var metadata: [1024]u8 = @splat(0xff);
    for ([_]bool{ true, false }) |mixed| {
        metadata[0] = if (mixed) 0 else 0xff;
        try std.testing.expect(backend.vtable.write(backend.context, 0x1c000, &metadata));
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqualSlices(u8, &preserved, guest.bytes[0x2000..0xa000]);
    }
    @memset(&metadata, 0x40);
    try std.testing.expect(backend.vtable.write(backend.context, 0x1c000, &metadata));
    try renderer.flushPendingGuestWrites();
    for (0..64 * 64) |pixel| try std.testing.expectEqual(@as(u64, 0x3c00_0000_0000_0000), std.mem.readInt(u64, guest.bytes[0x2000 + pixel * 8 ..][0..8], .little));
    try std.testing.expect(backend.vtable.dma_data.?(backend.context, .{
        .engine = 0,
        .source = 2,
        .source_cache_policy = 0,
        .destination = 0,
        .destination_cache_policy = 0,
        .source_address = 0xc0c0_c0c0,
        .destination_address = 0x1c000,
        .byte_count = 1024,
        .wait_for_previous = false,
        .write_confirm = true,
        .block_engine = false,
    }));
    try renderer.flushPendingGuestWrites();
    for (0..64 * 64) |pixel| try std.testing.expectEqual(@as(u64, 0x3c00_3c00_3c00_3c00), std.mem.readInt(u64, guest.bytes[0x2000 + pixel * 8 ..][0..8], .little));
    // Journey Mode clears its packed HDR scene and normal planes through
    // the same metadata fill. Neither may retain earlier UI draws.
    for ([_]u32{ 6, 9 }, 0..) |format, index| {
        const address: u32 = 0x10000 + @as(u32, @intCast(index)) * 0x4000;
        const metadata_address: u32 = 0x1c400 + @as(u32, @intCast(index)) * 0x400;
        try state.writeRegister(.context, 0x318, address >> 8);
        try state.writeRegister(.context, 0x31c, (format << 2) | (@as(u32, if (format == 6) 7 else 0) << 8) | (1 << 28));
        try state.writeRegister(.context, 0x325, metadata_address >> 8);
        try state.writeRegister(.shader, 0x240, metadata_address);
        for ([_]u32{ 0, 0x4040_4040, 0x8080_8080, 0xc0c0_c0c0, 0 }) |value| {
            @memset(guest.bytes[metadata_address..][0..1024], 0xff);
            _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            if (renderer.last_draw_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            const painted = std.mem.readInt(u32, guest.bytes[address + (32 * 64 + 32) * 4 ..][0..4], .little);
            try std.testing.expect(painted != 0);
            guest.word(0x10c, value);
            _ = try renderer.dispatchRdna2State(&state, .{ 64, 1, 1 }, .{ 4, 1, 1 });
            try renderer.flushPendingGuestWrites();
            const expected: u32 = if (format == 6)
                (if (value & 0x80 != 0) @as(u32, 0x781e_03c0) else 0)
            else
                (if (value & 0x80 != 0) @as(u32, 0x3fff_ffff) else 0) |
                    (if (value & 0x40 != 0) @as(u32, 0xc000_0000) else 0);
            for (0..64 * 64) |pixel| {
                try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[address + pixel * 4 ..][0..4], .little));
            }
        }
    }
    std.debug.print("DCC metadata clears passed: repeated RGBA16F/R11G11B10/RGB10A2 compute/PM4/DMA clears, partial and mixed metadata preservation\n", .{});
}

fn runNormalizedColorProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        vop1(1, 5, 250), 0xff00_e405, // identity DPP must work without vertex subgroup support
        0xf800_08cf,     0x0807_0605,
        0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    const fragment = [_]u32{
        vop1(1, 0, 255), 0x3800_3400, vop1(1, 1, 255), 0x3c00_3a00,
        vop1(1, 2, 255), 0x1234_5678, vop1(1, 3, 255), 0xc000_4000,
        vop1(1, 4, 255), 0x4000_8000, vop1(1, 5, 255), 0x7fff_0000,
        vop1(1, 0, 250), 0xff00_e400, // same identity DPP in the fragment stage
        0xf800_140f, 0x0100, // FP16 ABGR, valid mask
        0xf800_0011, 0x0002, // UINT32 R
        0xf800_0423, 0x0003, // UNORM16 GR
        0xf800_0c3f, 0x0504, // SNORM16 ABGR, done
        0xbf81_0000,
    };
    for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
    var state = gpu.State{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    for ([_]u32{ 10 << 2, (4 << 2) | (4 << 8), 5 << 2, (12 << 2) | (7 << 8) }, 0..) |info, slot| {
        const base: u32 = @intCast(0x318 + slot * 15);
        try state.writeRegister(.context, base, @intCast(0x20 + slot * 0x30));
        try state.writeRegister(.context, base + 1, 3);
        try state.writeRegister(.context, base + 3, 0);
        try state.writeRegister(.context, base + 4, info);
        try state.writeRegister(.context, base + 5, 0);
        try state.writeRegister(.context, 0x390 + @as(u32, @intCast(slot)), 0);
        try state.writeRegister(.context, 0x3b0 + @as(u32, @intCast(slot)), (31 << 14) | 31);
        try state.writeRegister(.context, 0x3b8 + @as(u32, @intCast(slot)), 1 << 24);
    }
    const context = [_][2]u32{
        .{ 0x08e, 0xf31f },                  .{ 0x1c5, 0x6514 },          .{ 0x00c, 0 }, .{ 0x00d, 32 | (32 << 16) },
        .{ 0x094, 1 << 31 },                 .{ 0x095, 32 | (32 << 16) }, .{ 0x1e0, 0 }, .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },               .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 16, 16, 16, 16, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    // Distinct untouched MRT pixels expose overlapping upload slices or a
    // missing source offset. Place the first seed at the end of the ring so
    // subsequent attachments must spill without overwriting that seed.
    for ([_]usize{ 4, 4, 4, 8 }, 0..) |stride, slot| {
        const address = 0x2000 + slot * 0x3000;
        for (0..32 * 32 * stride / 4) |word|
            guest.word(address + word * 4, 0x2345_6700 + @as(u32, @intCast(slot)));
    }
    renderer.draw_upload_offset = renderer.draw_upload_buffer.?.size - 32 * 32 * 4;
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    try renderer.flushPendingGuestWrites();
    if (renderer.last_draw_error) |err| return err;
    try std.testing.expect(renderer.frame_profile.draw_upload_spills > 0);
    for (0..4) |slot| {
        const address = 0x2000 + slot * 0x3000;
        try std.testing.expectEqual(0x2345_6700 + @as(u32, @intCast(slot)), std.mem.readInt(u32, guest.bytes[address..][0..4], .little));
    }
    const pixel = 16 * 32 + 16;
    for ([_]u8{ 64, 128, 191, 255 }, guest.bytes[0x2000 + pixel * 4 ..][0..4]) |expected, actual| {
        try std.testing.expect(@abs(@as(i16, actual) - expected) <= 1);
    }
    try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, guest.bytes[0x5000 + pixel * 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xc000_4000), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    for ([_]f16{ -1, 0.5, 0, 1 }, 0..) |expected, channel| {
        const raw = std.mem.readInt(u16, guest.bytes[0xb000 + pixel * 8 + channel * 2 ..][0..2], .little);
        try std.testing.expectEqual(expected, @as(f16, @bitCast(raw)));
    }
    // Only the export format changes: the same halfwords now represent +2/-2.
    // This also checks that translation/pipeline reuse includes the selector.
    try state.writeRegister(.context, 0x1c5, 0x6414);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 0x0000_ffff), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    try state.writeRegister(.context, 0x1c5, 0x6514);
    const misses = renderer.graphics_pipeline_cache_misses;
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 0xc000_4000), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    try std.testing.expectEqual(misses, renderer.graphics_pipeline_cache_misses);
    std.debug.print("normalized color exports passed: FP16, UINT32, UNORM16 and SNORM16 in separate MRTs\n", .{});

    // A real MRT draw still writes its other attachments while slot zero's
    // mask is disabled. Its changed shader must not dirty or alter slot zero.
    const masked_index = renderer.latest_render_target_index.?;
    const masked_epoch = renderer.render_targets.items[masked_index].content_generation;
    const masked_generation = renderer.render_targets.items[masked_index].gpu_generation;
    var masked_fragment = fragment;
    masked_fragment[1] = 0x0000_3c00;
    masked_fragment[3] = 0x3c00_0000;
    for (masked_fragment, 0..) |word, index| guest.word(0xd00 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 13);
    try state.writeRegister(.context, 0x08e, 0xf310);
    const draws_before_mask = renderer.translated_draws;
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expect(renderer.translated_draws > draws_before_mask);
    try std.testing.expectEqual(masked_epoch, renderer.render_targets.items[masked_index].content_generation);
    try std.testing.expectEqual(masked_generation, renderer.render_targets.items[masked_index].gpu_generation);
    for ([_]u8{ 64, 128, 191, 255 }, guest.bytes[0x2000 + pixel * 4 ..][0..4]) |expected, actual|
        try std.testing.expect(@abs(@as(i16, actual) - expected) <= 1);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 9);
    try state.writeRegister(.context, 0x08e, 0xf31f);
    std.debug.print("masked color attachment passed: other MRTs draw, retained pixels and unchanged content epoch\n", .{});

    try state.writeRegister(.context, 0x31c, 6 << 2);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 512 | (1024 << 11) | (767 << 22)), std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 4 ..][0..4], .little));
    try state.writeRegister(.context, 0x31c, 10 << 2);
    std.debug.print("packed UNORM attachment passed: FP16 export quantized to exact 11/11/10 guest bits\n", .{});

    // CB_TARGET_MASK can retain a blended packed surface even when the pixel
    // program disables that slot through CB_SHADER_MASK. Other MRTs still
    // write, and the disabled surface must retain both pixels and its epoch.
    try state.writeRegister(.context, 0x31c, 6 << 2);
    try state.writeRegister(.context, 0x1e0, (1 << 30) | 4 | (5 << 8));
    try state.writeRegister(.context, 0x08f, 0xf310);
    var masked_packed_index: ?usize = null;
    for (renderer.render_targets.items, 0..) |entry, index| {
        if (entry.target.descriptor.address == 0x2000 and entry.target.descriptor.format == 6) masked_packed_index = index;
    }
    const packed_before = guest.bytes[0x2000 + pixel * 4 ..][0..4].*;
    const packed_epoch = renderer.render_targets.items[masked_packed_index.?].content_generation;
    var masked_packed_fragment = fragment;
    masked_packed_fragment[5] = 0x9abc_def0;
    for (masked_packed_fragment, 0..) |word, index| guest.word(0xe00 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 14);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqualSlices(u8, &packed_before, guest.bytes[0x2000 + pixel * 4 ..][0..4]);
    try std.testing.expectEqual(packed_epoch, renderer.render_targets.items[masked_packed_index.?].content_generation);
    try std.testing.expectEqual(@as(u32, 0x9abc_def0), std.mem.readInt(u32, guest.bytes[0x5000 + pixel * 4 ..][0..4], .little));

    // Source (1, 1, 1, 0.5) against the preserved 512/1024/767 word. Alpha 1
    // would make src-alpha identical to a replace, so this export uses 0.5.
    var blended_fragment = fragment;
    blended_fragment[1] = 0x3c00_3c00;
    blended_fragment[3] = 0x3800_3c00;
    for (blended_fragment, 0..) |word, index| guest.word(0xf00 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 15);
    try state.writeRegister(.context, 0x08f, 0xf31f);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    const expected_blend: u32 = 1280 | (1536 << 11) | (895 << 22);
    try std.testing.expectEqual(expected_blend, std.mem.readInt(u32, guest.bytes[0x2000 + pixel * 4 ..][0..4], .little));
    try state.writeRegister(.context, 0x1e0, 0);
    try state.writeRegister(.context, 0x31c, 10 << 2);
    std.debug.print("packed UNORM blend passed: feedback buffer word=0x{x}\n", .{expected_blend});

    // Mask individual channels with a full target mask, then disable every
    // color export. A later shader-mask change must not reuse the wrong PSO.
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 13);
    try state.writeRegister(.context, 0x08f, 0xf312);
    try state.writeRegister(.context, 0x318, 0x120);
    for (0..32 * 32) |word| guest.word(0x12000 + word * 4, 0x6655_4433);
    const partial_before = guest.bytes[0x12000 + pixel * 4 ..][0..4].*;
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    const partial_after = guest.bytes[0x12000 + pixel * 4 ..][0..4].*;
    try std.testing.expectEqual(@as(u8, 0), partial_after[1]);
    for ([_]usize{ 0, 2, 3 }) |channel| try std.testing.expectEqual(partial_before[channel], partial_after[channel]);
    try state.writeRegister(.context, 0x08f, 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 9);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqualSlices(u8, &partial_after, guest.bytes[0x12000 + pixel * 4 ..][0..4]);
    try state.writeRegister(.context, 0x08f, 0xffff_ffff);
    try state.writeRegister(.context, 0x318, 0x20);
    std.debug.print("shader color mask passed: disabled packed blend, partial channels, explicit zero, preserved pixels and epoch\n", .{});

    // A later Yotei pass renders directly into a two-channel signed-normalized
    // attachment before sampling it as RG16_SNORM. Keep both signs intact.
    var signed_fragment = fragment;
    signed_fragment[7] = 0xa000_2000;
    for (signed_fragment, 0..) |word, index| guest.word(0xc00 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 12);
    try state.writeRegister(.context, 0x33a, (5 << 2) | (1 << 8));
    try state.writeRegister(.context, 0x1c5, 0x6614);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(@as(u32, 0xa000_2000), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 9);
    try state.writeRegister(.context, 0x33a, 5 << 2);
    try state.writeRegister(.context, 0x1c5, 0x6514);
    std.debug.print("RG16_SNORM attachment passed: positive/negative exports and UNORM/SNORM target reuse\n", .{});

    // Subnautica's reduction passes use RG32F attachments. Exercise actual
    // exports and readback after reusing the preceding two-channel target.
    try state.writeRegister(.context, 0x33a, (11 << 2) | (7 << 8));
    try state.writeRegister(.context, 0x1c5, 0x6414);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    for ([_]f32{ 2, -2 }, 0..) |expected, channel| {
        const raw = std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 8 + channel * 4 ..][0..4], .little);
        try std.testing.expectEqual(expected, @as(f32, @bitCast(raw)));
    }
    try state.writeRegister(.context, 0x33a, 5 << 2);
    try state.writeRegister(.context, 0x1c5, 0x6514);
    std.debug.print("RG32F attachment passed: positive/negative exports, target reuse and guest readback\n", .{});

    // Two compact exports feed physical slots 0 and 2. The second format is
    // UNORM16, and must follow export 1 even though its target is slot 2.
    const routed_fragment = [_]u32{
        vop1(1, 0, 255), 0x3800_3400, vop1(1, 1, 255), 0x3c00_3a00,
        vop1(1, 2, 255), 0xc000_4000, 0xf800_140f,     0x0100,
        0xf800_0c13,     0x0002,      0xbf81_0000,
    };
    for (routed_fragment, 0..) |word, index| guest.word(0x1100 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 0x11);
    try state.writeRegister(.context, 0x1c5, 0x54);
    try state.writeRegister(.context, 0x08f, 0x030f);
    const untouched_integer = guest.bytes[0x5000 + pixel * 4 ..][0..4].*;
    const untouched_half = guest.bytes[0xb000 + pixel * 8 ..][0..8].*;
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    for ([_]u8{ 64, 128, 191, 255 }, guest.bytes[0x2000 + pixel * 4 ..][0..4]) |expected, actual|
        try std.testing.expect(@abs(@as(i16, actual) - expected) <= 1);
    try std.testing.expectEqual(@as(u32, 0xc000_4000), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    try std.testing.expectEqualSlices(u8, &untouched_integer, guest.bytes[0x5000 + pixel * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &untouched_half, guest.bytes[0xb000 + pixel * 8 ..][0..8]);

    // Move the same export to a different float attachment using only the
    // shader mask, then restore the prior mapping and reuse its pipeline.
    try state.writeRegister(.context, 0x08f, 0xf00f);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    for ([_]f32{ 16384.0 / 65535.0, 49152.0 / 65535.0 }, 0..) |expected, channel| {
        const actual: f16 = @bitCast(std.mem.readInt(u16, guest.bytes[0xb000 + pixel * 8 + channel * 2 ..][0..2], .little));
        try std.testing.expectApproxEqAbs(expected, @as(f32, actual), 0.001);
    }
    const routed_misses = renderer.graphics_pipeline_cache_misses;
    try state.writeRegister(.context, 0x08f, 0x030f);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    try std.testing.expectEqual(routed_misses, renderer.graphics_pipeline_cache_misses);
    try std.testing.expectEqual(@as(u32, 0xc000_4000), std.mem.readInt(u32, guest.bytes[0x8000 + pixel * 4 ..][0..4], .little));
    try state.writeRegister(.context, 0x08f, 0xffff_ffff);
    try state.writeRegister(.context, 0x1c5, 0x6514);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 9);
    std.debug.print("compact color exports passed: MRT holes, packed format routing, retained disabled targets and changed-mask pipeline reuse\n", .{});

    // AGC attributes name s0:s3 at a later fetch. They must not replace the
    // NGG wave-count input in s3 before the guest loads that descriptor.
    var memory = guest.interface();
    memory.shader_header = struct {
        fn header(_: ?*anyopaque, program: u64) ?u64 {
            return if (program == 0x1000) 0xe000 else null;
        }
    }.header;
    _ = renderer.dcbBackend(memory);
    guest.word(0xe008, 0xe100);
    guest.word(0xe030, 0xe200);
    guest.word(0xe050, 1);
    guest.word(0xe100, 0xe180);
    guest.word(0xe12c, 11);
    @memset(guest.bytes[0xe180..0xe196], 0xff);
    std.mem.writeInt(u16, guest.bytes[0xe190..][0..2], 0, .little); // buffer table in USER_DATA[0:1]
    std.mem.writeInt(u16, guest.bytes[0xe194..][0..2], 2, .little); // attributes in USER_DATA[2:3]
    guest.word(0xe200, 1 << 16); // semantic 0, one element
    guest.word(0xe800, 29 << 5);
    for ([_]u32{ 0x17000, 4 << 16, 1, 0x24fac }, 0..) |word, index| guest.word(0xf000 + index * 4, word);
    guest.word(0x17000, 0x3f800000);
    const merged_vertex = [_]u32{
        vop1(1, 9, 3), // preserve the actual entry s3 before its later V# lifetime
        0xf408_0004, 0xfa00_0000, // s_load_dwordx4 s0, s8, 0
        0xe000_0000, 0x8000_1000, // buffer_load_format_x v16, s0:s3
    } ++ vertex[0 .. vertex.len - 3].* ++ [_]u32{
        0x7d84_12ff,      0x0000_4040, // v_cmp_eq_u32 vcc, 64/64, v9
        vop1(1, 10, 255), 0x4000_0000,
        vop2(1, 7, 10, 7), // Z=2, W=1 rejects a corrupted entry ABI (v7 = 0)
        0xf800_08cf,
        0x0807_0605,
        0xbf81_0000,
    };
    for (merged_vertex, 0..) |word, index| guest.word(0x1000 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.export_shader.programRegisterBase(), 0x10);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.export_shader.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.geometry.userDataBase() - 1, 4 << 1);
    for ([_]u32{ 0xf000, 0, 0xe800, 0 }, 0..) |word, index| {
        try state.writeRegister(.shader, gpu.resources.ShaderStage.geometry.userDataBase() + @as(u32, @intCast(index)), word);
    }
    try state.writeRegister(.context, 0x318, 0x180);
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    try renderer.flushPendingGuestWrites();
    for (renderer.reported_shader_failures) |failure| try std.testing.expect(failure == null);
    for ([_]u8{ 64, 128, 191, 255 }, guest.bytes[0x18000 + pixel * 4 ..][0..4]) |expected, actual| {
        try std.testing.expect(@abs(@as(i16, actual) - expected) <= 1);
    }
    std.debug.print("vertex entry ABI passed: attribute descriptors preserve NGG wave counts before SGPR reuse\n", .{});
}

fn pipelineCacheTimestamp(io: std.Io) !i96 {
    const file = try std.Io.Dir.cwd().openFile(io, "vulkan_pipeline_cache.bin", .{});
    defer file.close(io);
    return (try file.stat(io)).mtime.nanoseconds;
}

fn runPipelineCacheProbe(allocator: std.mem.Allocator) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const flip = gpu.state.Flip{ .video_out_handle = 1, .display_buffer_index = 0, .mode = 1, .argument = 0 };
    _ = try renderer.smokeTest();
    renderer.flip_callbacks = 1;
    try std.testing.expect(backend.vtable.flip.?(backend.context, flip));
    const first_generation = renderer.pipeline_cache_generation.load(.acquire);
    // Pipeline creation remains valid while the independent writer extracts
    // the default, internally synchronized driver cache.
    _ = try renderer.smokeTest();
    renderer.pipeline_cache_saver.join();
    try std.testing.expectEqual(first_generation, renderer.pipeline_cache_saver.persisted_generation);
    const first_write = try pipelineCacheTimestamp(io);
    // The newer generation must still be dirty after joining the older save.
    // Checkpoints are time-based. Expire the interval without a 30 s sleep.
    renderer.pipeline_cache_saver.last_checkpoint_ns = null;
    try std.testing.expect(backend.vtable.flip.?(backend.context, flip));
    renderer.pipeline_cache_saver.join();
    try std.testing.expectEqual(renderer.pipeline_cache_generation.load(.acquire), renderer.pipeline_cache_saver.persisted_generation);
    const second_write = try pipelineCacheTimestamp(io);
    try std.testing.expect(first_write != second_write);
    // A periodic request must not rewrite the now unchanged cache.
    renderer.pipeline_cache_saver.last_checkpoint_ns = null;
    try std.testing.expect(backend.vtable.flip.?(backend.context, flip));
    renderer.pipeline_cache_saver.join();
    try std.testing.expectEqual(second_write, try pipelineCacheTimestamp(io));
    std.debug.print("pipeline cache persistence passed: background snapshot, concurrent compilation, later generation saved and unchanged cache preserved\n", .{});
}

fn runSrgbColorProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        0xf800_08cf,     0x0807_0605,      0xbf81_0000,
    };
    const fragment = [_]u32{
        vop1(1, 0, 255), 0x3e800000,  vop1(1, 1, 255), 0x3f000000,
        vop1(1, 2, 255), 0x3f400000,  vop1(1, 3, 255), 0x3f000000,
        0xf800_080f,     0x0302_0100, 0xbf81_0000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x048, 7);
    try state.writeRegister(.shader, 0x049, 0);
    try state.writeRegister(.shader, 0x008, 9);
    try state.writeRegister(.shader, 0x009, 0);
    for ([_][2]u32{
        .{ 0x319, 3 }, .{ 0x390, 0 },                       .{ 0x3b0, (31 << 14) | 31 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 15 },
        .{ 0x00c, 0 }, .{ 0x00d, 32 | (32 << 16) },         .{ 0x094, 1 << 31 },         .{ 0x095, 32 | (32 << 16) }, .{ 0x1e0, 0 },
        .{ 0x200, 0 }, .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },               .{ 0x205, 0 },
    }) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 16, 16, 16, 16, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const sample = [_]u32{
        vop1(1, 0, 255), 0x3ec00000,  vop1(1, 1, 255), 0x3ec00000,
        0xf09c_0f0a,     0x0040_0200, 1,               0xe078_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (sample, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var compute_state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try compute_state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try compute_state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try compute_state.writeRegister(.shader, 0x213, 16 << 1);
    for ([_]bool{ false, true }) |srgb| {
        const address: u32 = if (srgb) 0x8000 else 0x4000;
        try state.writeRegister(.context, 0x318, address >> 8);
        try state.writeRegister(.context, 0x31c, (10 << 2) | (if (srgb) @as(u32, 6 << 8) else 0));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        var image = sampledImageDescriptorWords(address, 32, 32);
        image[1] = (image[1] & ~(@as(u32, 0xff) << 20)) | (@as(u32, if (srgb) 130 else 56) << 20);
        const userdata = image ++ [_]u32{ 0x92, 0, 0, 0, 0x1c000, 16 << 16, 1, 0 };
        for (userdata, 0..) |word, i|
            try compute_state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        const uploads = renderer.sampled_image_uploads;
        const readbacks = renderer.frame_profile.target_readbacks;
        _ = try renderer.dispatchRdna2State(&compute_state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x1c000, &output);
        for ([_]f32{ 0.25, 0.5, 0.75, 0.5 }, 0..) |expected, channel| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.005);
        }
        try std.testing.expectEqual(uploads, renderer.sampled_image_uploads);
        try std.testing.expectEqual(readbacks, renderer.frame_profile.target_readbacks);
        try renderer.flushPendingGuestWrites();
        const pixel = (12 * 32 + 12) * 4;
        const expected: [4]u8 = if (srgb) .{ 137, 188, 225, 128 } else .{ 64, 128, 191, 128 };
        for (expected, guest.bytes[address + pixel ..][0..4]) |want, actual|
            try std.testing.expect(@abs(@as(i16, actual) - want) <= 1);
        try renderer.probeColorTargetTransfer(address, expected);
    }
    std.debug.print("sRGB colour attachments passed: encoded RGB, linear alpha, resident sampled round trip, raw scanout transfer and UNORM control\n", .{});
}

fn runMippedColorProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |tracked| for ([_]bool{ false, true }) |tiled|
        try runMippedColorCase(allocator, tracked, tiled);
}

fn runColorCubePublicationProbe(allocator: std.mem.Allocator) !void {
    const Memory = SizedGuestMemory(4 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    for ([_]usize{ 8, 64 }) |target_limit| {
        for ([_]bool{ true, false }) |sampled| {
            for ([_]gpu.resources.TileMode{ .standard_4kb, .render_target }) |mode| {
                guest.* = .{};
                var renderer = try vulkan.Renderer.init(allocator, .{ .render_target_cache_limit = target_limit, .enable_timeline_scheduler = true });
                defer renderer.deinit();
                var memory = guest.interface();
                guest.watch_generation = 1;
                memory.fingerprint = Memory.fingerprint;
                memory.track_gpu_read = Memory.track;
                memory.gpu_generation = Memory.generation;
                _ = renderer.dcbBackend(memory);
                try renderer.probeColorCubePublication(0x10000, mode, sampled);
            }
        }
    }
    std.debug.print("colour cube publication passed: GPU producers, sampled cubes and UINT consumers, six faces, eight mips, two revisions, 4/64 KiB tiles and watched backing\n", .{});
}

fn runMippedColorCase(allocator: std.mem.Allocator, tracked: bool, tiled: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    var memory = guest.interface();
    if (tracked) {
        guest.watch_generation = 1;
        memory.fingerprint = GuestMemory.fingerprint;
        memory.track_gpu_read = GuestMemory.track;
        memory.gpu_generation = GuestMemory.generation;
    }
    const backend = renderer.dcbBackend(memory);
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        0xf800_08cf,     0x0807_0605,      0xbf81_0000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x048, 7);
    try state.writeRegister(.shader, 0x049, 0);
    try state.writeRegister(.shader, 0x009, 0);
    for ([_][2]u32{
        .{ 0x318, 0x80 },                        .{ 0x390, 0 },                       .{ 0x31c, (11 << 2) | (7 << 8) },
        .{ 0x3b0, (5 << 28) | (31 << 14) | 31 }, .{ 0x3b8, 1 << 24 },                 .{ 0x08e, 3 },
        .{ 0x00c, 0 },                           .{ 0x094, 1 << 31 },                 .{ 0x1e0, 0 },
        .{ 0x200, 0 },                           .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 },
    }) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    if (tiled) try state.writeRegister(.context, 0x3b8, (1 << 24) | (0x1b << 14));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for (0..6) |level| {
        const value: f32 = @floatFromInt(level + 2);
        const address: u32 = @intCast(0x900 + level * 0x100);
        const fragment = [_]u32{ vop1(1, 0, 255), @bitCast(value), vop1(1, 1, 255), @bitCast(-value), 0xf800_0803, 0x0000_0100, 0xbf81_0000 };
        for (fragment, 0..) |word, i| guest.word(address + i * 4, word);
        try state.writeRegister(.shader, 0x008, address >> 8);
        try state.writeRegister(.context, 0x31b, @as(u32, @intCast(level)) << 26);
        const extent = @as(u32, 32) >> @as(u5, @intCast(level));
        const half: f32 = @as(f32, @floatFromInt(extent)) / 2;
        try state.writeRegister(.context, 0x00d, extent | (extent << 16));
        try state.writeRegister(.context, 0x095, extent | (extent << 16));
        for ([_]f32{ half, half, half, half, 1, 0 }, 0..) |value_, i|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value_));
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
    }
    // Sample all levels while their guest allocation still contains zeros.
    // First use individual views, then the complete pyramid. The newest
    // attachment is the 1x1 tail and must not replace another mip's contents.
    const sample = [_]u32{
        vop1(1, 0, 255), 0x3ec00000,  vop1(1, 1, 255), 0x3ec00000,
        0xf09c_0f0a,     0x0040_0200, 1,               0xe078_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (sample, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var compute_state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try compute_state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try compute_state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try compute_state.writeRegister(.shader, 0x213, 16 << 1);
    var chain = sampledImageDescriptorWords(0x8000, 32, 32);
    chain[1] = (chain[1] & ~(@as(u32, 0xff) << 20)) | (64 << 20);
    chain[3] |= 5 << 16;
    chain[5] = 5 << 4;
    if (tiled) chain[3] = (chain[3] & ~@as(u32, 0x1f00000)) | (0x1b << 20);
    const uploads = renderer.sampled_image_uploads;
    const readbacks = renderer.frame_profile.target_readbacks;
    for ([_]bool{ false, true }) |full_chain| {
        for (0..6) |level| {
            var image = chain;
            if (!full_chain) image[3] = (image[3] & ~@as(u32, 0xff000)) | (@as(u32, @intCast(level)) << 12) | (@as(u32, @intCast(level)) << 16);
            const lod: u32 = if (full_chain) @intCast(level * 256) else 0;
            const userdata = image ++ [_]u32{ 0x92, lod | (lod << 12), 0, 0, 0x1c000, 16 << 16, 1, 0 };
            for (userdata, 0..) |word, i| try compute_state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
            _ = try renderer.dispatchRdna2State(&compute_state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x1c000, &output);
            const value: f32 = @floatFromInt(level + 2);
            for ([_]f32{ value, -value }, 0..) |expected, channel| {
                const actual: f32 = @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little));
                std.testing.expectApproxEqAbs(expected, actual, 0.0001) catch |err| {
                    std.debug.print("colour mip sample mismatch full={any} mip={d} channel={d} expected={d} actual={d}\n", .{ full_chain, level, channel, expected, actual });
                    return err;
                };
            }
            try std.testing.expectEqual(uploads, renderer.sampled_image_uploads);
            try std.testing.expectEqual(readbacks, renderer.frame_profile.target_readbacks);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), renderer.assembled_mip_chains.items.len);
    try renderer.flushPendingGuestWrites();
    const descriptor = gpu.resources.decodeColorTarget(&state, 0, 3).?;
    const texture = try gpu.TextureLayout.fromColorTarget(descriptor);
    for (0..6) |level| {
        const view = try texture.subresource(@intCast(level), 0, 1);
        // At 4x4 the upper centre sample lies exactly on the triangle's
        // excluded edge. The lower centre stays inside, including at 1x1.
        const offset: usize = @intCast(try view.sourceByteOffset((view.width - 1) / 2, (view.height - 1) / 2, 0, 0));
        const value: f32 = @floatFromInt(level + 2);
        for ([_]f32{ value, -value }, 0..) |expected, channel| {
            const raw = std.mem.readInt(u32, guest.bytes[0x8000 + offset + channel * 4 ..][0..4], .little);
            try std.testing.expectEqual(expected, @as(f32, @bitCast(raw)));
        }
    }
    // Update only one producer without a flip; the assembled image must be
    // rebuilt from write generations while every untouched mip is preserved.
    const previous_chain = renderer.assembled_mip_chains.items[0].image.handle;
    const replacement = [_]u32{ vop1(1, 0, 255), @bitCast(@as(f32, 42)), vop1(1, 1, 255), @bitCast(@as(f32, -42)), 0xf800_0803, 0x0000_0100, 0xbf81_0000 };
    for (replacement, 0..) |word, i| guest.word(0x1100 + i * 4, word);
    try state.writeRegister(.shader, 0x008, 0x11);
    try state.writeRegister(.context, 0x31b, 2 << 26);
    try state.writeRegister(.context, 0x00d, 8 | (8 << 16));
    try state.writeRegister(.context, 0x095, 8 | (8 << 16));
    for ([_]f32{ 4, 4, 4, 4, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    for (0..6) |level| {
        const lod: u32 = @intCast(level * 256);
        const userdata = chain ++ [_]u32{ 0x92, lod | (lod << 12), 0, 0, 0x1c000, 16 << 16, 1, 0 };
        for (userdata, 0..) |word, i| try compute_state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        _ = try renderer.dispatchRdna2State(&compute_state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x1c000, &output);
        const value: f32 = if (level == 2) 42 else @floatFromInt(level + 2);
        for ([_]f32{ value, -value }, 0..) |expected, channel|
            try std.testing.expectApproxEqAbs(expected, @as(f32, @bitCast(std.mem.readInt(u32, output[channel * 4 ..][0..4], .little))), 0.0001);
    }
    try std.testing.expect(previous_chain != renderer.assembled_mip_chains.items[0].image.handle);
    std.debug.print("mipped RG32F attachments passed: six rendered levels through 1x1, separate sampled views, resident chain and same-frame rewrite, no target readbacks or texture uploads\n", .{});
}

fn setupColorProbe(guest: *GuestMemory, state: *gpu.State, second_format: ?u32, second_mask: u32, comptime instanced: bool) !void {
    const count: usize = if (second_format != null) 2 else 1;
    const count_lanes = if (@import("builtin").os.tag == .macos) [_]u32{
        vop1(1, 5, 128), // clobber the ABI input before reconstructing it
        0xd765_0005, 0x0001_00c1, // mbcnt_lo(-1, 0)
        0xd766_0005, 0x0002_0ac1, // mbcnt_hi(-1, v5)
    } else [_]u32{};
    // Only the last four lanes in each guest wave can cover the center.
    // XOR maps lanes 60..63 to vertex numbers 0..3. An implementation that
    // ignores InstanceIndex never reaches those lanes and draws nothing.
    const select_instance = if (instanced) [_]u32{vop2Source(0x1d, 5, 128 + 60, 5)} else [_]u32{};
    const vertex = count_lanes ++ select_instance ++ [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        0xf800_08cf,     0x0807_0605,      0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);

    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    for (0..count) |slot| {
        const base: u32 = @intCast(0x318 + slot * 15);
        try state.writeRegister(.context, base, if (slot == 0) 0x20 else 0x80);
        try state.writeRegister(.context, base + 1, 7);
        try state.writeRegister(.context, base + 3, 0);
        try state.writeRegister(.context, base + 4, if (slot == 0) 10 << 2 else second_format.?);
        try state.writeRegister(.context, base + 5, 0);
        try state.writeRegister(.context, 0x390 + @as(u32, @intCast(slot)), 0);
        try state.writeRegister(.context, 0x3b0 + @as(u32, @intCast(slot)), (63 << 14) | 63);
        try state.writeRegister(.context, 0x3b8 + @as(u32, @intCast(slot)), 1 << 24);
    }
    const context = [_][2]u32{
        .{ 0x08e, 0xf | (second_mask << 4) }, .{ 0x00c, 0 }, .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },
        .{ 0x095, 64 | (64 << 16) },          .{ 0x1e0, 0 }, .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) },
        .{ 0x204, 0 },                        .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
}

fn runDualSourceBlendProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    if (!renderer.dual_src_blend) return error.DualSourceBlendUnavailable;
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    var state = gpu.State{};
    const instanced = @import("builtin").os.tag == .macos;
    try setupColorProbe(&guest, &state, null, 0, instanced);
    const fragment = [_]u32{
        vop1(1, 0, 242), // primary = white
        vop1(1, 1, 255), 0x3e80_0000, // secondary = (0.25, 0.5, 0.75, 0.25)
        vop1(1, 2, 240), vop1(1, 3, 255),
        0x3f40_0000,     0xf800_000f,
        0x0000_0000,     0xf800_081f,
        0x0103_0201,     0xbf81_0000,
    };
    for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
    try state.writeRegister(.context, 0x08f, 0xf);
    try state.writeRegister(.context, 0x1c5, 9);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    const center = 0x2000 + (32 * 64 + 32) * 4;
    if (instanced) {
        _ = try executor.execute(&.{ command(gpu.pm4.num_instances, 1), 15, command(gpu.pm4.draw_index_auto, 2), 4, 0 });
        try renderer.flushPendingGuestWrites();
        if (renderer.last_draw_error) |err| return err;
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, guest.bytes[center..][0..4], .little));
    }
    // Exercise SRC1_COLOR and SRC1_ALPHA with the same pair of EXPs.
    for ([_]u32{ 15, 16, 17, 18 }, [_][4]u8{
        .{ 64, 128, 191, 64 }, .{ 191, 128, 64, 191 }, .{ 64, 64, 64, 64 }, .{ 191, 191, 191, 191 },
    }) |factor, expected| {
        try state.writeRegister(.context, 0x1e0, (1 << 30) | factor);
        _ = try executor.execute(&.{
            command(gpu.pm4.num_instances, 1),   if (instanced) 64 else 1,
            command(gpu.pm4.draw_index_auto, 2), if (instanced) 4 else 3,
            0,
        });
        try renderer.flushPendingGuestWrites();
        if (renderer.last_draw_error) |err| return err;
        const actual = guest.bytes[center..][0..4];
        std.debug.print("dual source factor {d} RGBA={any}\n", .{ factor, actual });
        for (expected, actual) |want, got| try std.testing.expect(@abs(@as(i16, got) - want) <= 1);
    }
}

fn runIntegerColorProbe(allocator: std.mem.Allocator) !void {
    const Case = struct { format: u32, compressed: bool, words: usize, mask: u32 };
    const cases = [_]Case{
        .{ .format = 4, .compressed = false, .words = 1, .mask = 1 },
        .{ .format = 4, .compressed = true, .words = 1, .mask = 1 },
        .{ .format = 5, .compressed = true, .words = 1, .mask = 3 },
        .{ .format = 11, .compressed = false, .words = 2, .mask = 3 },
        .{ .format = 14, .compressed = false, .words = 4, .mask = 15 },
    };
    for (cases) |case| for ([_]bool{ false, true }) |signed| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        const backend = renderer.dcbBackend(guest.interface());
        const raw: u32 = if (case.compressed) (if (signed) 0x1234_ff85 else 0x1234_fedc) else if (signed) @bitCast(@as(i32, -1234567)) else 0xff81_2345;
        const first: u32 = if (case.compressed and case.format == 4) (if (signed) @bitCast(@as(i32, -123)) else 0xfedc) else raw;
        const expected = [_]u32{ first, 0x1234_5678, 0xffff_ffff, 0x8000_0000 };
        const fragment = [_]u32{
            vop1(1, 0, 242), vop1(1, 1, 128), vop1(1, 2, 128), vop1(1, 3, 242),
            0xf800_000f,                                                               0x0302_0100, // float MRT0 remains a different numeric type
            vop1(1, 4, 255),                                                           raw,
            vop1(1, 5, 255),                                                           expected[1],
            vop1(1, 6, 255),                                                           expected[2],
            vop1(1, 7, 255),                                                           expected[3],
            (if (case.compressed) @as(u32, 0xf800_0c10) else 0xf800_0810) | case.mask, 0x0706_0504,
            0xbf81_0000,
        };
        for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
        var state = gpu.State{};
        try setupColorProbe(&guest, &state, (case.format << 2) | (@as(u32, if (signed) 5 else 4) << 8), case.mask, false);
        var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        try renderer.flushPendingGuestWrites();
        const center = (32 * 64 + 32) * 4;
        if (renderer.last_draw_error) |err| return err;
        for (expected[0..case.words], 0..) |word, channel| {
            const offset = 0x8000 + center * case.words + channel * 4;
            try std.testing.expectEqual(word, std.mem.readInt(u32, guest.bytes[offset..][0..4], .little));
        }
        try std.testing.expectEqual(@as(u32, 0xff00_00ff), std.mem.readInt(u32, guest.bytes[0x2000 + center ..][0..4], .little));
    };
    std.debug.print("integer color exports passed: mixed float/integer MRTs, full 32-bit payloads and signed/unsigned packed halfwords\n", .{});
}

fn runBarycentricProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    if (!renderer.fragment_barycentric_available) return error.SkipZigTest;
    var guest = GuestMemory{};
    var memory = guest.interface();
    memory.shader_header = struct {
        fn header(_: ?*anyopaque, program: u64) ?u64 {
            return if (program == 0x900 or program == 0xa00 or program == 0xb00) 0xe000 else null;
        }
    }.header;
    guest.word(0xe008, 0xe100);
    guest.word(0xe030, 0xe200);
    guest.word(0xe050, 1);
    guest.word(0xe200, 1 << 24); // AGC custom interpolation, raw packed FP16 pairs.
    const vertex = [_]u32{
        vop1(6, 1, 261),  vop1(1, 2, 255),  0x3f80_0000,         vop2(4, 3, 1, 2),
        vop1(1, 4, 255),  0x3f40_0000,      vop2(8, 5, 3, 4),    vop2(8, 6, 3, 3),
        vop1(1, 7, 255),  0xbfc0_0000,      vop2(8, 6, 6, 7),    vop1(1, 8, 255),
        0x3f40_0000,      vop2(3, 6, 6, 8), vop1(1, 7, 128),     vop1(1, 8, 242),
        vop1(1, 9, 255),  0x3e80_0000,      vop2(8, 10, 1, 9),   vop2(3, 12, 10, 9),
        vop1(1, 11, 255), 0x3e00_0000,      vop2(3, 10, 10, 11), vop2(0x2f, 13, 10, 12),
        0xf800_0201,      0x0000_000d,      0xf800_08cf,         0x0807_0605,
        0xbf81_0000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 7);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase() + 1, 0);
    const context = [_][2]u32{
        .{ 0x318, 0x20 },                    .{ 0x319, 0 },             .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
        .{ 0x390, 0 },                       .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },       .{ 0x08e, 0xf },     .{ 0x00c, 0 },
        .{ 0x00d, 8 | (8 << 16) },           .{ 0x094, 1 << 31 },       .{ 0x095, 8 | (8 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
        .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },             .{ 0x205, 0 },             .{ 0x191, 0x420 },   .{ 0x1b3, 2 },
        .{ 0x1b4, 0xf8f },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 4, 4, 4, 4, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(memory), .allocator = allocator };
    const Mix = struct {
        fn encode(dst: u8, select: u3, half: u3, negate: u3, sources: [3]u9) [2]u32 {
            return .{
                0xcc20_0000 | @as(u32, dst) | (@as(u32, select) << 11) | (@as(u32, half & 4) << 12),
                @as(u32, sources[0]) | (@as(u32, sources[1]) << 9) | (@as(u32, sources[2]) << 18) |
                    (@as(u32, half & 3) << 27) | (@as(u32, negate) << 29),
            };
        }
    };
    for (0..3) |pass| {
        const basic_fragment = [_]u32{
            0xc802_0002 | (4 << 18),                          0xc802_0000 | (5 << 18),                          0xc802_0001 | (6 << 18),
            vop1(0xb, 4, 260),                                vop1(0xb, 5, 261),                                vop1(0xb, 6, 262),
            vop1(1, 7, 242),
            // Interpolation inputs occupy v2:v3 after the allocated sample pair.
                                             if (pass == 0) 0xbf80_0000 else vop2(4, 8, 5, 4), if (pass == 0) 0xbf80_0000 else vop2(4, 9, 6, 4),
            if (pass == 0) 0xbf80_0000 else vop2(8, 8, 8, 2), if (pass == 0) 0xbf80_0000 else vop2(8, 9, 9, 3), if (pass == 0) 0xbf80_0000 else vop2(3, 4, 4, 8),
            if (pass == 0) 0xbf80_0000 else vop2(3, 4, 4, 9), if (pass == 0) 0xbf80_0000 else vop1(1, 5, 258),  if (pass == 0) 0xbf80_0000 else vop1(1, 6, 259),
            0xf800_080f,                                      0x0706_0504,                                      0xbf81_0000,
        };
        // The tree material unpacks both halves only after fetching each
        // vertex, then combines FP16 endpoints with FP32 barycentric weights.
        const mixed_fragment = [_]u32{
            0xc802_0002 | (4 << 18), 0xc802_0000 | (5 << 18), 0xc802_0001 | (6 << 18),
        } ++ Mix.encode(8, 0, 6, 4, .{ 242, 261, 260 }) ++
            Mix.encode(9, 0, 6, 4, .{ 242, 262, 260 }) ++
            Mix.encode(10, 6, 6, 4, .{ 242, 261, 260 }) ++
            Mix.encode(11, 6, 6, 4, .{ 242, 262, 260 }) ++
            Mix.encode(12, 0, 4, 0, .{ 258, 264, 260 }) ++
            Mix.encode(13, 4, 4, 0, .{ 258, 266, 260 }) ++ [_]u32{
            vop2(0x1f, 12, 9, 3), vop2(0x1f, 13, 11, 3), vop1(1, 14, 258), vop1(1, 7, 242),
            0xf800_080f,          0x070e_0d0c,           0xbf81_0000,
        };
        const fragment: []const u32 = if (pass == 2) &mixed_fragment else &basic_fragment;
        const program: u32 = 0x900 + @as(u32, @intCast(pass)) * 0x100;
        for (fragment, 0..) |word, i| guest.word(program + i * 4, word);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), program >> 8);
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        for (1..6) |y| for (1..7) |x| {
            const i = (@as(f32, @floatFromInt(y)) + 0.5 - 1) / 6;
            const j = (@as(f32, @floatFromInt(x)) + 0.5 - 1 - 3 * i) / 6;
            if (j < 0.03 or 1 - i - j < 0.03) continue;
            const expected: [3]f32 = switch (pass) {
                0 => .{ 0.125, 0.375, 0.625 },
                1 => .{ 0.125 + 0.25 * i + 0.5 * j, i, j },
                else => .{ 0.125 + 0.25 * i + 0.5 * j, 0.25 + 0.25 * i + 0.5 * j, i },
            };
            const pixel = guest.bytes[0x2000 + (y * 8 + x) * 4 ..][0..4];
            for (expected, 0..) |value, channel| {
                const want: i32 = @intFromFloat(@round(value * 255));
                if (@abs(@as(i32, pixel[channel]) - want) > 1) {
                    std.debug.print("barycentric pass={d} xy={d},{d} channel={d} want={d} got={d}\n", .{ pass, x, y, channel, want, pixel[channel] });
                    return error.BarycentricMismatch;
                }
            }
        };
    }
    std.debug.print("Barycentric probe passed: distinct packed vertex values, both FP16 halves through MIX, manual interpolation and input allocation holes\n", .{});
}

fn runShaderInterfaceProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    const vertex = [_]u32{
        (0x3e << 25) | (0xc2 << 17) | (5 << 9) | 128, // compare VertexIndex with zero
        0xbf86_0001,      vop1(1, 5, 128), // one branch rewrites the ABI VGPR before its Phi
        vop1(6, 1, 261),  vop1(1, 2, 255),
        0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255),  0x3f40_0000,
        vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255),  0xbfc0_0000,
        vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,      vop2(3, 6, 6, 8),
        vop1(1, 7, 128),  vop1(1, 8, 242),
        vop1(1, 10, 240), vop2(8, 9, 1, 10), // PARAM1 = VertexIndex * .5
        0xf800_021f, 0x0807_0a09, // PARAM1 = { VertexIndex * .5, .5, 0, 1 }
        0xf800_08cf, 0x0807_0605,
        0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 7);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase() + 1, 0);
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 }, .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 },
        .{ 0x31d, 0 },               .{ 0x390, 0 }, .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },
        .{ 0x08e, 0xf },             .{ 0x00c, 0 }, .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },
        .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 }, .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) },
        .{ 0x204, 0 },               .{ 0x205, 0 },
        .{ 0x191, 1 }, .{ 0x192, 0x401 }, // smooth ATTR0 and flat ATTR1 both use PARAM1
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    const stream = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    for (0..2) |pass| {
        const fragment = [_]u32{
            0xc800_0000 | (4 << 18), 0xc801_0001 | (4 << 18),
            0xc800_0400 | (5 << 18), 0xc801_0401 | (5 << 18),
            sop1(3, 6, 255),         0x3f80_0000,
            sop1(3, 7, 255),         0x3e80_0000,
            0xd761_0012, 6 | (128 << 9), // spill s6 to v18 lane 0
            0xd761_0012, 7 | (129 << 9), // spill s7 to v18 lane 1
            if (pass == 0) 0xbf80_0000 else vop1(1, 18, 240), // optional ordinary overwrite invalidates both
            0xd760_000a,
            (256 + 18) | (128 << 9),
            0xd760_000b,
            (256 + 18) | (129 << 9),
            vop1(1, 6, 10),
            vop1(1, 7, 11),
            0xf800_080f,
            0x0706_0504,
            0xbf81_0000,
        };
        const address: u32 = 0x900 + @as(u32, @intCast(pass)) * 0x100;
        for (fragment, 0..) |word, index| guest.word(address + index * 4, word);
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), address >> 8);
        _ = try executor.execute(&stream);
        try renderer.flushPendingGuestWrites();
        if (renderer.last_draw_error) |err| return err;
        const center = 0x2000 + (32 * 64 + 32) * 4;
        const pixel = guest.bytes[center..][0..4];
        std.debug.print("shader interface probe pass={d} center={any}\n", .{ pass, pixel.* });
        try std.testing.expect(pixel[0] >= 110 and pixel[0] <= 150);
        try std.testing.expectEqual(@as(u8, 0), pixel[1]);
        const expected_blue: i32 = if (pass == 0) 255 else 128;
        const expected_alpha: i32 = if (pass == 0) 64 else 128;
        try std.testing.expect(@abs(@as(i32, pixel[2]) - expected_blue) <= 1);
        try std.testing.expect(@abs(@as(i32, pixel[3]) - expected_alpha) <= 1);
    }
    // VSRC=2 selects P0; ATTRCHAN selects X/Y/Z/W independently. The title's
    // icon/font selector is ATTR3.X, while ATTR3.Z carries the SDF width.
    const flat_fragment = [_]u32{
        0xc802_0402 | (4 << 18),
        0xc802_0502 | (5 << 18),
        0xc802_0602 | (6 << 18),
        0xc802_0702 | (7 << 18),
        0xf800_080f,
        0x0706_0504,
        0xbf81_0000,
    };
    for (flat_fragment, 0..) |word, index| guest.word(0xb00 + index * 4, word);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), 0xb);
    _ = try executor.execute(&stream);
    try renderer.flushPendingGuestWrites();
    if (renderer.last_draw_error) |err| return err;
    const flat_pixel = guest.bytes[0x2000 + (32 * 64 + 32) * 4 ..][0..4];
    std.debug.print("P0 attribute channels center={any}\n", .{flat_pixel.*});
    try std.testing.expectEqual(@as(u8, 0), flat_pixel[0]);
    try std.testing.expect(@abs(@as(i32, flat_pixel[1]) - 128) <= 1);
    try std.testing.expectEqual(@as(u8, 0), flat_pixel[2]);
    try std.testing.expectEqual(@as(u8, 255), flat_pixel[3]);
    std.debug.print("shader interface probe passed: ABI Phi, smooth/flat aliases, lane spills and P0 attribute channels\n", .{});
}

fn runCubeArrayProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |gradients| for ([_]bool{ false, true }) |mips| {
        try runCubeArrayCase(allocator, gradients, mips, false);
    };
    try runCubeArrayCase(allocator, false, true, true);
}

fn runCubeArrayCase(allocator: std.mem.Allocator, gradients: bool, mips: bool, large: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = SizedGuestMemory(2 * 1024 * 1024){};
    _ = renderer.dcbBackend(guest.interface());
    // Runtime coordinates and LOD share the output buffer. No shader literals
    // change between faces, cubes, mip levels or rebased descriptor views.
    const lod_code = [_]u32{
        0xe038_0000, 0x8003_0000, // buffer_load_dwordx4 v0:v3, s12:s15
        0xbf8c_0f70,
        0xf090_0f18, 0x0040_0800, // image_sample_l cube v8:v11, v0:v3, T#s0, S#s8
        0xbf8c_0f70,
        0xe078_0020, 0x8003_0800, // buffer_store_dwordx4 v8:v11, offset 32
        0xbf81_0000,
    };
    const gradient_code = [_]u32{
        0xe038_0000, 0x8003_0000, // derivatives v0:v3
        0xe038_0010, 0x8003_0400, // coordinates v4:v6
        0xbf8c_0f70,
        0xf088_0f18, 0x0040_0800, // image_sample_d cube
        0xbf8c_0f70, 0xe078_0020,
        0x8003_0800, 0xbf81_0000,
    };
    const code: []const u32 = if (gradients) &gradient_code else &lod_code;
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    const cube_count: u32 = if (large) 17 else 3;
    const face_count = cube_count * 6;
    const width: u32 = if (large) 32 else 4;
    const level_count: usize = if (large) 6 else if (mips) 2 else 1;
    var image = sampledImageDescriptorWords(0x10000, width, width);
    image[3] = (image[3] & 0x0fff_ffff) | (11 << 28) | (@as(u32, @intCast(level_count - 1)) << 16);
    image[4] = face_count - 1;
    image[5] = @as(u32, @intCast(level_count - 1)) << 4;
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    try std.testing.expectEqual(face_count, texture.layers);
    for (0..level_count) |level| {
        const view = try texture.subresource(@intCast(level), 0, face_count);
        for (0..face_count) |layer| for (0..view.height) |y| for (0..view.width) |x| {
            const at = 0x10000 + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), @intCast(layer), 0)));
            const red: u32 = @intCast(32 + (layer / 6) * 9 + (layer % 6) + level * 2);
            const green: u32 = @intCast(11 + x * 7);
            const blue: u32 = @intCast(7 + y * 7);
            guest.word(at, red | (green << 8) | (blue << 16) | 0xff00_0000);
        };
    }
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    var userdata: [16]u32 = @splat(0);
    userdata[8] = 0x92; // clamp to edge, point filtering
    userdata[9] = 0xfff000;
    userdata[10] = 1 << 26; // nearest mip
    @memcpy(userdata[12..16], &[_]u32{ 0x8000, 4 << 16, 16, 0 });
    var cases: usize = 0;
    for ([_]u32{ 0, 6, face_count - 6 }) |base_layer| {
        image[4] = (face_count - 1) | (base_layer << 16);
        userdata[8] = if (base_layer == 6) 0 else 0x92; // also exercise view reuse with another sampler
        @memcpy(userdata[0..8], &image);
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        for (0..(face_count - base_layer) / 6) |cube| for (0..6) |face| for (0..level_count) |level| for (0..2) |corner| {
            const extent: usize = @as(usize, width) >> @as(u6, @intCast(level));
            const x: usize = if (corner == 0) 0 else extent - 1;
            const y: usize = if (corner == 0) extent - 1 else 0;
            const coordinates = [_]f32{
                1.0 + (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(extent)),
                1.0 + (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(extent)),
                @floatFromInt(cube * 8 + face),
                @floatFromInt(level),
            };
            for (coordinates, 0..) |value, i| guest.word(0x8000 + @as(usize, if (gradients) 16 else 0) + i * 4, @bitCast(value));
            if (gradients) {
                const footprint = 1.0 / @as(f32, @floatFromInt(extent));
                for ([_]f32{ footprint, 0, 0, footprint }, 0..) |value, i| guest.word(0x8000 + i * 4, @bitCast(value));
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var bytes: [64]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x8000, &bytes);
            const expected = [_]u32{ @intCast(32 + (base_layer / 6 + cube) * 9 + face + level * 2), @intCast(11 + x * 7), @intCast(7 + y * 7), 255 };
            for (expected, 0..) |channel, i| {
                const actual: f32 = @bitCast(std.mem.readInt(u32, bytes[32 + i * 4 ..][0..4], .little));
                const want = @as(f32, @floatFromInt(channel)) / 255.0;
                if (@abs(actual - want) > 0.00001) {
                    std.debug.print("cube mismatch base={d} cube={d} face={d} mip={d} xy={d},{d} channel={d}: actual={d} expected={d}\n", .{ base_layer, cube, face, level, x, y, i, actual, want });
                    return error.CubeArraySampleMismatch;
                }
            }
            cases += 1;
        };
    }
    std.debug.print("Cube sampling passed: {d} cases, six face orientations, {d} cubes, mips={d}, gradients={any}, rebased views\n", .{ cases, cube_count, level_count, gradients });
}

fn runStreamedMipProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    const Memory = struct {
        guest: GuestMemory = .{},
        resident_end: u64 = 0,
        fn read(context: ?*anyopaque, address: u64, destination: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address < 0x100000 and address + destination.len > self.resident_end) return false;
            return GuestMemory.read(&self.guest, address, destination);
        }
        fn write(context: ?*anyopaque, address: u64, source: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return GuestMemory.write(&self.guest, address, source);
        }
    };
    var memory = Memory{};
    const guest = &memory.guest;
    _ = renderer.dcbBackend(.{ .context = &memory, .read = Memory.read, .write = Memory.write });
    const code = [_]u32{
        vop1(1, 0, 255), 0x3e80_0000,
        vop1(1, 1, 255), 0x3e80_0000,
        0xf09c_010a,     0x0040_0200,
        1,               0xe070_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var image = sampledImageDescriptorWords(0x12000, 256, 256);
    image[3] |= (2 << 12) | (8 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
    image[5] = 8 << 4; // resource includes all nine mip levels
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    const view = try texture.subresource(2, 0, 1);
    memory.resident_end = 0x12000 + view.required_source_bytes;
    try std.testing.expect(memory.resident_end < guest.bytes.len);
    try std.testing.expect(0x12000 + texture.required_source_bytes > guest.bytes.len);
    for (0..view.height) |y| for (0..view.width) |x| {
        guest.word(0x12000 + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0))), 0xff00_0040);
    };
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    var userdata: [16]u32 = @splat(0);
    @memcpy(userdata[0..8], &image);
    @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 1, 0 });
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    var bytes: [4]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x10000, &bytes);
    const actual: f32 = @bitCast(std.mem.readInt(u32, &bytes, .little));
    try std.testing.expectApproxEqAbs(@as(f32, 64.0 / 255.0), actual, 0.00001);
    std.debug.print("streamed mip probe passed: absent high mips and visible base-level sampling\n", .{});
}

fn runImageMinLodProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    if (!renderer.image_view_min_lod_available) return error.ImageViewMinLodUnavailable;
    const Memory = struct {
        guest: GuestMemory = .{},
        resident_end: u64 = 0,
        fn read(context: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address >= 0x12000 and address + bytes.len > self.resident_end) return false;
            return GuestMemory.read(&self.guest, address, bytes);
        }
        fn write(context: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return GuestMemory.write(&self.guest, address, bytes);
        }
    };
    var memory = Memory{};
    const guest = &memory.guest;
    _ = renderer.dcbBackend(.{ .context = &memory, .read = Memory.read, .write = Memory.write });
    // Sample LOD zero: the image clamp must win even when S# MAX_LOD is zero.
    const code = [_]u32{
        vop1(1, 0, 255), 0x3e80_0000, vop1(1, 1, 255), 0x3e80_0000,
        0xf09c_010a,     0x0040_0200, 1,               0xe070_0000,
        0x8003_0200,     0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var image = sampledImageDescriptorWords(0x12000, 256, 256);
    image[3] |= (8 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
    image[5] = 8 << 4;
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
    memory.resident_end = 0x12000 + (try texture.subresource(2, 0, 1)).required_source_bytes;
    // Mips zero and one are deliberately absent, not silently zero-filled RAM.
    try std.testing.expect(memory.resident_end < 0x12000 + texture.required_source_bytes);
    for (2..texture.mip_levels) |level| {
        const view = try texture.subresource(@intCast(level), 0, 1);
        for (0..view.height) |y| for (0..view.width) |x| {
            const address = 0x12000 + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0)));
            guest.word(address, 0xff00_0000 | (@as(u32, @intCast(level)) * 24));
        };
    }
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    // Repeat a descriptor after changing both its clamp and BASE_LEVEL. This
    // exercises the exact hit, alternate-view and re-upload cache paths.
    const Case = struct { base: u32, min_lod: u32, expected: f32 };
    for ([_]Case{
        .{ .base = 0, .min_lod = 0x200, .expected = 48 },
        .{ .base = 0, .min_lod = 0x200, .expected = 48 },
        .{ .base = 0, .min_lod = 0x240, .expected = 54 },
        .{ .base = 0, .min_lod = 0x300, .expected = 72 },
        .{ .base = 1, .min_lod = 0x200, .expected = 48 },
        .{ .base = 2, .min_lod = 0x100, .expected = 48 },
        .{ .base = 0, .min_lod = 0xfff, .expected = 192 },
        .{ .base = 0, .min_lod = 0x200, .expected = 48 },
    }) |case| {
        image[1] = (image[1] & ~@as(u32, 0xfff00)) | (case.min_lod << 8);
        image[3] = (image[3] & ~@as(u32, 0xf000)) | (case.base << 12);
        var userdata: [16]u32 = @splat(0);
        @memcpy(userdata[0..8], &image);
        userdata[8] = 0x92;
        userdata[10] = 2 << 26; // linear mip interpolation
        @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 1, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var bytes: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &bytes);
        const actual: f32 = @bitCast(std.mem.readInt(u32, &bytes, .little));
        try std.testing.expectApproxEqAbs(case.expected / 255.0, actual, 0.0001);
    }
    std.debug.print("image MIN_LOD passed: missing high mips, fractional clamp, sampler maximum, rebased views and cache reuse\n", .{});
}

fn runBc4Probe(allocator: std.mem.Allocator) !void {
    for ([_]u16{ 175, 176 }) |format| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        const Memory = struct {
            guest: GuestMemory = .{},
            fn read(context: ?*anyopaque, address: u64, bytes: []u8) bool {
                const self: *@This() = @ptrCast(@alignCast(context.?));
                if (address >= 0x12000 and address + bytes.len > 0x15000) return false;
                return GuestMemory.read(&self.guest, address, bytes);
            }
            fn write(context: ?*anyopaque, address: u64, bytes: []const u8) bool {
                const self: *@This() = @ptrCast(@alignCast(context.?));
                return GuestMemory.write(&self.guest, address, bytes);
            }
        };
        var memory = Memory{};
        const guest = &memory.guest;
        _ = renderer.dcbBackend(.{ .context = &memory, .read = Memory.read, .write = Memory.write });
        const code = [_]u32{
            vop1(1, 0, 255), 0x3e80_0000, vop1(1, 1, 255), 0x3e80_0000,
            0xf09c_010a,     0x0040_0200, 1,               0xe070_0000,
            0x8003_0200,     0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var image = sampledImageDescriptorWords(0x12000, 128, 128);
        image[1] = (image[1] & ~@as(u32, 0x1ff00000)) | (@as(u32, format) << 20);
        image[3] |= (7 << 16) | (@as(u32, @intFromEnum(gpu.resources.TileMode.standard_4kb)) << 20);
        image[5] = 7 << 4;
        const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
        try std.testing.expectEqual(@as(u64, 0x3000), texture.required_source_bytes);
        for (0..texture.mip_levels) |level| {
            const view = try texture.subresource(@intCast(level), 0, 1);
            for (0..view.height) |y| for (0..view.width) |x| {
                const address = 0x12000 + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0)));
                guest.word(address, 64); // endpoints 64/0, all texels select endpoint 0
                guest.word(address + 4, 0);
            };
        }
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 16 << 1);
        var userdata: [16]u32 = @splat(0);
        @memcpy(userdata[0..8], &image);
        @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 1, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var bytes: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &bytes);
        const actual: f32 = @bitCast(std.mem.readInt(u32, &bytes, .little));
        // Allow one 16-bit normalized step in hardware BC endpoint conversion.
        try std.testing.expectApproxEqAbs(@as(f32, 64.0) / (if (format == 175) @as(f32, 255) else 127), actual, 1.0 / 32767.0);
    }
    std.debug.print("BC4 probe passed: eight-byte blocks, mip tails, UNORM and SNORM sampling\n", .{});
}

fn runArrayGradientProbe(allocator: std.mem.Allocator) !void {
    for ([_]u32{ 56, 24 }) |format| for (0..3) |first_layer| {
        try runArrayGradientCase(allocator, format, @intCast(first_layer));
    };
    std.debug.print("array gradients passed: coordinate ordering, rebased array views and RG16 SNORM sampling\n", .{});
}

fn runArrayGradientCase(allocator: std.mem.Allocator, format: u32, first_layer: u32) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    // GFX10 packs derivatives before the coordinate body. Distinct layers
    // make swapping the two payloads observably wrong even at mip zero.
    const inputs = [_]f32{ 0.25, 0, 0, 0.25, 0.25, 0.75, if (first_layer == 0) 1 else 0 };
    for (inputs, 0..) |value, index| {
        guest.word(0x100 + index * 8, vop1(1, @intCast(index), 255));
        guest.word(0x104 + index * 8, @bitCast(value));
    }
    const tail = [_]u32{ 0xf088_0128, 0x0040_0700, 0xe070_0000, 0x8003_0700, 0xbf81_0000 };
    for (tail, 0..) |word, index| guest.word(0x100 + inputs.len * 8 + index * 4, word);
    var descriptor = sampledImageDescriptorWords(0x12000, 4, 4);
    descriptor[1] = (descriptor[1] & ~@as(u32, 0x1ff0_0000)) | (format << 20);
    descriptor[3] = (descriptor[3] & 0x0fff_ffff) | 0xd000_0000;
    descriptor[4] = @max(first_layer, 1); // physical last layer, inclusive
    const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&descriptor));
    for (0..descriptor[4] + 1) |layer| {
        const view = try texture.subresource(0, @intCast(layer), 1);
        for (0..4) |y| for (0..4) |x| {
            const offset = try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0);
            guest.word(0x12000 + @as(usize, @intCast(offset)), if (format == 24)
                (if (layer == 0) @as(u32, 0x4000_7fff) else 0x4000_c000)
            else if (layer == 0) 0xff00_00ff else 0xff00_0040);
        };
    }
    // A base-only view stages just its visible slices, even though the T#
    // still records the physical last slice. Vulkan copies must use that span.
    descriptor[4] |= first_layer << 16;
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    var userdata: [16]u32 = @splat(0);
    @memcpy(userdata[0..8], &descriptor);
    @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 1, 0 });
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    var output: [4]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x10000, &output);
    const actual: f32 = @bitCast(std.mem.readInt(u32, &output, .little));
    const expected: f32 = if (format == 24) -16384.0 / 32767.0 else 64.0 / 255.0;
    try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
}

fn runFlatWaveSnapshotProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 4, 256),
        mubuf(0x0d, 0, 0, 4, 8)[0],
        mubuf(0x0d, 0, 0, 4, 8)[1],
        0xdc38_8000,
        0x007d_0000,
        mubuf(0x1e, 0, 0, 4, 12)[0],
        mubuf(0x1e, 0, 0, 4, 12)[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
    defer analysis.deinit(allocator);
    const regions = [_]@import("rdna2").spirv.FlatMemoryBinding{ .{ .descriptor_index = 2, .fault_record_word = 20 }, .{ .descriptor_index = 4 }, .{ .descriptor_index = 5 }, .{ .descriptor_index = 3 } } ** 4;
    for ([_]bool{ false, true }) |compact_lookup| for ([_]bool{ false, true }) |bvh_mode1| for ([_]bool{ false, true }) |lookup_helper| {
        if (!compact_lookup and lookup_helper) continue;
        if (bvh_mode1 and !renderer.storage_buffer_nonuniform_indexing) continue;
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ 64, 1, 1 },
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .storage_buffers = &.{
                .{ .resource_sgpr = 8, .descriptor_index = 0, .stride = 8 },
                .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 16 },
            },
            .flat_memories = if (compact_lookup)
                &regions
            else
                &.{ .{ .descriptor_index = 2, .fault_record_word = 20 }, .{ .descriptor_index = 3 } },
            .snapshot_unbound_reads = compact_lookup,
            .snapshot_lookup_helper = lookup_helper,
            .bvh_intersection_mode1 = bvh_mode1,
        });
        defer module.deinit(allocator);
        for (0..2) |pass| {
            const base: u64 = 0x20_ffff_fff0 + (@as(u64, @intCast(pass)) << 36);
            const offsets = [_]i64{ 0, 17, 24, 44, 60, 64, -4, 0x1_0000_0000 };
            for (0..64) |lane| {
                const pointer: u64 = @intCast(@as(i64, @intCast(base)) + offsets[lane % offsets.len]);
                guest.word(0x10000 + lane * 8, @truncate(pointer));
                guest.word(0x10004 + lane * 8, @truncate(pointer >> 32));
            }
            var first: [64]u8 = undefined;
            var last: [32]u8 = undefined;
            for (&first, 0..) |*byte, index| byte.* = @intCast(0x10 + index + pass);
            for (&last, 0..) |*byte, index| byte.* = @intCast(0xa0 + index + pass);
            for (0..2) |region| {
                const at = 0x12000 + region * 0x100;
                const address = base + region * 16;
                const data: []const u8 = if (region == 0) &first else &last;
                guest.word(at, @truncate(address));
                guest.word(at + 4, @truncate(address >> 32));
                guest.word(at + 8, 0);
                guest.word(at + 12, @intCast(data.len));
                @memcpy(guest.bytes[at + 16 ..][0..data.len], data);
            }
            @memset(guest.bytes[0x12050..0x12060], 0);
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 64 * 8);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 64 * 16);
            _ = try renderer.stageGuestStorageBufferAt(2, 0x12000, 96);
            _ = try renderer.stageGuestStorageBufferAt(3, 0x12100, 48);
            if (compact_lookup) {
                @memset(guest.bytes[0x12200..0x12220], 0);
                _ = try renderer.stageGuestStorageBufferAt(4, 0x12200, 16);
                _ = try renderer.stageGuestStorageBufferAt(5, 0x12210, 16);
            }
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            var output: [64 * 16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x11000, &output);
            var faults: u32 = 0;
            for (0..64) |lane| for (0..4) |word| {
                const relative = offsets[lane % offsets.len] + @as(i64, @intCast(word * 4));
                const expected = if (relative >= 16 and relative + 4 <= 48)
                    std.mem.readInt(u32, last[@intCast(relative - 16)..][0..4], .little)
                else if (relative >= 0 and relative + 4 <= 64)
                    std.mem.readInt(u32, first[@intCast(relative)..][0..4], .little)
                else blk: {
                    faults += 1;
                    break :blk @as(u32, 0);
                };
                try std.testing.expectEqual(expected, std.mem.readInt(u32, output[lane * 16 + word * 4 ..][0..4], .little));
            };
            var header: [96]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x12000, &header);
            try std.testing.expectEqual(faults, std.mem.readInt(u32, header[8..12], .little));
            try std.testing.expectEqual(@as(u32, 12), std.mem.readInt(u32, header[80..84], .little));
        }
    };
    std.debug.print("FLAT wave snapshots passed: divergent descriptors, last overlapping region wins, unaligned loads, relocation, partial vector bounds and faults; inline and shared lookup\n", .{});
}

fn runFlatPointerProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    for ([_]bool{ false, true }) |compact_lookup| for ([_]bool{ false, true }) |bvh_mode1| for ([_]bool{ false, true }) |repeat| for ([_]u32{ 125, 0, 106 }) |saddr| for ([_]i32{ -4, 0, 4 }) |offset| {
        if (bvh_mode1 and !renderer.storage_buffer_nonuniform_indexing) continue;
        const scalar_base = saddr != 125;
        const code = [_]u32{
            if (repeat) 0xbe9e_0382 else 0xbf80_0000, // two iterations, or a straight-line probe
            vop1(1, 4, 20),
            0xb814_0008,
            0xf424_0004 | (if (saddr == 106) @as(u32, 106 << 6) else 0), 20 << 25, // pointer table -> s0:s1 or VCC
            vop1(1, 0, if (scalar_base) 136 else 0),                     vop1(1, 1, 1),
            0xdc38_8000 | (@as(u32, @bitCast(offset)) & 0xfff),
            saddr << 16, // x4 -> v0:v3, overlapping address
            mubuf(0x1e, 0, 0, 4, 12)[0],
            mubuf(0x1e, 0, 0, 4, 12)[1],
            if (repeat) 0x811e_c11e else 0xbf80_0000, // s30 -= 1
            if (repeat) 0xbf06_801e else 0xbf80_0000, // s30 == 0
            if (repeat) 0xbf84_fff5 else 0xbf80_0000, // SCC0 -> pointer load, preserving the original workgroup index
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .compute_inputs = .{ .workgroup_id_sgprs = .{ 20, null, null } },
            .storage_buffers = &.{
                .{ .resource_sgpr = 8, .descriptor_index = 0, .stride = 8 },
                .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 16 },
            },
            .flat_memories = if (compact_lookup)
                &.{ .{ .descriptor_index = 2, .fault_record_word = 12 }, .{ .descriptor_index = 4 }, .{ .descriptor_index = 5 }, .{ .descriptor_index = 3 } }
            else
                &.{ .{ .descriptor_index = 2, .fault_record_word = 12 }, .{ .descriptor_index = 3 } },
            .snapshot_unbound_reads = compact_lookup,
            .bvh_intersection_mode1 = bvh_mode1,
        });
        defer module.deinit(allocator);
        for (0..2) |pass| {
            const base: u64 = 0x20_ffff_fff0 + (@as(u64, @intCast(pass)) << 36);
            const pointers = [_]u64{ base, base + 1, base + 24, base - 4, base + 64, base + 0x1_0000_0000 };
            var source: [64]u8 = undefined;
            for (&source, 0..) |*byte, index| byte.* = @intCast(index + 1);
            for (pointers, 0..) |pointer, index| {
                guest.word(0x10000 + index * 8, @truncate(pointer));
                guest.word(0x10004 + index * 8, @truncate(pointer >> 32));
            }
            for (0..2) |region| {
                const at = 0x12000 + region * 0x100;
                const address = base + region * 32;
                guest.word(at, @truncate(address));
                guest.word(at + 4, @truncate(address >> 32));
                guest.word(at + 8, 0);
                guest.word(at + 12, 32);
                for (0..8) |word| guest.word(at + 16 + word * 4, std.mem.readInt(u32, source[region * 32 + word * 4 ..][0..4], .little));
            }
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, pointers.len * 8);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, pointers.len * 16);
            for (0..4) |word| guest.word(0x12030 + word * 4, 0);
            _ = try renderer.stageGuestStorageBufferAt(2, 0x12000, 64);
            _ = try renderer.stageGuestStorageBufferAt(3, 0x12100, 48);
            if (compact_lookup) {
                @memset(guest.bytes[0x12200..0x12220], 0);
                _ = try renderer.stageGuestStorageBufferAt(4, 0x12200, 16);
                _ = try renderer.stageGuestStorageBufferAt(5, 0x12210, 16);
            }
            _ = try renderer.dispatchSpirv(module.words, .{ pointers.len, 1, 1 });
            var output: [pointers.len * 16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x11000, &output);
            var faults: u32 = 0;
            for (pointers, 0..) |pointer, index| for (0..4) |word| {
                const address: i64 = @as(i64, @intCast(pointer)) + (if (scalar_base) @as(i64, 8) else 0) + offset + @as(i64, @intCast(word * 4));
                const relative = address - @as(i64, @intCast(base));
                const valid = relative >= 0 and relative + 4 <= 64 and @mod(relative, 32) <= 28;
                const expected = if (valid) std.mem.readInt(u32, source[@intCast(relative)..][0..4], .little) else blk: {
                    faults += 1;
                    break :blk @as(u32, 0);
                };
                try std.testing.expectEqual(expected, std.mem.readInt(u32, output[index * 16 + word * 4 ..][0..4], .little));
            };
            var header: [64]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x12000, &header);
            try std.testing.expectEqual(faults * @as(u32, if (repeat) 2 else 1), std.mem.readInt(u32, header[8..12], .little));
            try std.testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, header[48..52], .little));
            const failed_address = std.mem.readInt(u64, header[52..60], .little);
            const failed_component = std.mem.readInt(u32, header[60..64], .little);
            try std.testing.expect(failed_component < 4);
            const failed_relative = @as(i64, @intCast(failed_address)) - @as(i64, @intCast(base));
            try std.testing.expect(!(failed_relative >= 0 and failed_relative + 4 <= 64 and @mod(failed_relative, 32) <= 28));
            var matches_failed_read = false;
            for (pointers) |pointer| {
                const address = @as(i64, @intCast(pointer)) + (if (scalar_base) @as(i64, 8) else 0) + offset + @as(i64, failed_component) * 4;
                matches_failed_read = matches_failed_read or address == failed_address;
            }
            try std.testing.expect(matches_failed_read);
        }
    };
    std.debug.print("FLAT pointers passed: absolute/SGPR/VCC bases, signed offsets, overlapping destinations, unaligned reads, 4-GiB carry, relocation, repeated loop reads and fault counts\n", .{});
}

fn runCleanBufferRetentionProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |use_waits| try runQueuedBufferReuseProbe(allocator, use_waits, true, 0, 0);
    for ([_]bool{ false, true }) |retain| {
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{
            .enable_timeline_scheduler = true,
            .retain_clean_storage_buffers = retain,
            .storage_buffer_cache_budget_bytes = 128 * 16,
        });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        var handles: [96]u64 = undefined;
        for (&handles, 0..) |*handle, index| {
            const address = 0x10000 + index * 16;
            guest.word(address, @intCast(0x1234 + index));
            handle.* = (try renderer.stageGuestStorageBufferAt(0, address, 16)).buffer;
        }
        const misses = renderer.buffer_cache_misses;
        for (handles, 0..) |handle, index| {
            const address = 0x10000 + index * 16;
            const buffer = try renderer.stageGuestStorageBufferAt(0, address, 16);
            if (retain) try std.testing.expectEqual(handle, buffer.buffer);
            var actual: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(address, &actual);
            try std.testing.expectEqual(@as(u32, @intCast(0x1234 + index)), std.mem.readInt(u32, actual[0..4], .little));
        }
        try std.testing.expectEqual(@as(u64, if (retain) 0 else 96), renderer.buffer_cache_misses - misses);
        // A changed source must refresh even when the allocation is retained.
        guest.word(0x10000, 0xaabb_ccdd);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 16);
        var changed: [16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &changed);
        try std.testing.expectEqual(@as(u32, 0xaabb_ccdd), std.mem.readInt(u32, changed[0..4], .little));
        // Once the byte budget is full, changing the slot keeps recycling.
        for (96..256) |index| _ = try renderer.stageGuestStorageBufferAt(0, 0x10000 + index * 16, 16);
        if (retain) try std.testing.expectEqual(@as(usize, 128), renderer.guest_buffers.items.len);
    }
    std.debug.print("Clean buffer retention passed: 96 ranges through one descriptor, refreshed CPU writes, byte-budget recycling\n", .{});
}

fn runBufferCacheBudgetProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |retain| {
        for ([_]bool{ false, true }) |local| {
            var renderer = try vulkan.Renderer.init(allocator, .{
                .enable_timeline_scheduler = true,
                .retain_clean_storage_buffers = retain,
                .storage_buffer_cache_budget_bytes = 8192,
                .device_storage_budget_bytes = if (local) 8192 else 0,
            });
            defer renderer.deinit();
            var guest = GuestMemory{};
            _ = renderer.dcbBackend(guest.interface());
            const code = [_]u32{ 0xe0300000, 0x80020000, 0xe0700000, 0x80030000, 0xbf810000 };
            for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
            var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
            defer analysis.deinit(allocator);
            var module = try analysis.translateSpirv(allocator, .{
                .stage = .compute,
                .local_size = .{ 1, 1, 1 },
                .storage_buffers = &.{
                    .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 512 },
                    .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 512 },
                },
            });
            defer module.deinit(allocator);
            guest.word(0x1000, 0x12345678);
            guest.word(0x3000, 0xabcdef01);
            _ = try renderer.stageGuestStorageBufferAt(0, 0x1000, 512);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x2000, 512);
            const protected = try renderer.stageGuestStorageBufferAt(2, 0x3000, 512);
            renderer.draw_batch_active = true;
            renderer.current_descriptor_slot = 0;
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            for (renderer.guest_buffers.items) |*entry|
                if (entry.guest_address == 0x2000) {
                    renderer.markGuestBufferWritten(entry);
                };
            renderer.current_descriptor_slot = 1;
            renderer.descriptor_set = renderer.descriptor_sets[1];
            renderer.active_storage_buffers[0] = 0;
            renderer.active_storage_buffers[1] = 0;
            // Recycling 512 bytes for a 16-byte range keeps its old capacity
            // in the default mode. The subsequent trim must count that space.
            _ = try renderer.stageGuestStorageBufferAt(0, 0x4000, 16);
            renderer.active_storage_buffers[0] = 0;
            renderer.storage_buffer_cache_budget_bytes = if (local) 1200 else 600;
            guest.word(0x5000, 0x87654321);
            _ = try renderer.stageGuestStorageBufferAt(0, 0x5000, 16);
            try std.testing.expectEqual(@as(u32, 0x12345678), std.mem.readInt(u32, guest.bytes[0x2000..][0..4], .little));
            var allocated: u64 = 0;
            var found_protected = false;
            for (renderer.guest_buffers.items) |entry| {
                allocated += entry.device_local.size;
                if (entry.host_transfer) |transfer| allocated += transfer.size;
                if (entry.guest_address == 0x3000) {
                    found_protected = true;
                    try std.testing.expectEqual(protected.buffer, entry.device_local.handle);
                }
            }
            try std.testing.expect(found_protected);
            try std.testing.expect(allocated <= renderer.storage_buffer_cache_budget_bytes);
            try expectStorageBufferAccounting(&renderer);
            var actual: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x5000, &actual);
            try std.testing.expectEqual(@as(u32, 0x87654321), std.mem.readInt(u32, actual[0..4], .little));
            renderer.draw_batch_active = false;
            renderer.current_descriptor_slot = null;
        }
    }
    std.debug.print("buffer cache budget passed: oversized capacity, both retention modes, transfer mirrors, pending GPU writes and protected bindings\n", .{});
}

fn runScratchMemoryProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    try code.appendSlice(allocator, &.{
        vop1(1, 1, 255), 0xaabbccdd,
        vop1(1, 2, 128), vop1(1, 3, 255),
        0x70000000,
        0xdc74_0000, 0x0000_0002, // FLAT private store x2 from v0:v1
        0xdc34_4000,     0x107d_0002, // SCRATCH load x2 -> v16:v17
        vop1(1, 4, 255), 0x11223344,
        vop1(1, 5, 255), 0x55667788,
        vop1(1, 2, 136), 0xdc74_4000, 0x007d_0402, // scratch store at 8
        0xdc34_0000,     0x1200_0002, // FLAT load -> v18:v19
        vop1(1, 4, 255), 0x01020304,
        vop1(1, 2, 129),
        0xdc70_4000,     0x007d_0402, // misaligned store at 1
        vop1(1, 2, 128), 0xdc34_4000,
        0x147d_0002,
        vop1(1, 2, 133), 0xdc30_4ffc,     0x167d_0002, // signed immediate: 5 - 4
        sop1(3, 6, 136), vop1(1, 2, 128),
        0xdc30_4000, 0x1706_0002, // scalar offset 8 ignores vector offset 0
        vop1(1, 2, 140), 0xdc30_4000, 0x187f_0002, // alternate NULL SADDR
        vop1(1, 2, 144), 0xdc30_4000, 0x197d_0002,
        0xdc70_4000,     0x007d_0402, // out-of-bounds write must not alias offset 0
        vop1(1, 2, 128), 0xdc30_4000,
        0x1a7d_0002,
        vop1(1, 2, 142), 0xdc30_4000, 0x1b7d_0002, // partially outside dword
        vop1(1, 2, 136),  0xdc34_4000,      0x027d_0002, // destination overlaps address
        vop1(1, 28, 258), vop1(1, 29, 259),
        vop1(1, 2, 140), 0xdc34_4000, 0x1e7d_0002, // x2 crosses allocation end
    });
    for (0..4) |group| try code.appendSlice(allocator, &mubuf(0x1e, @intCast(group * 16), @intCast(16 + group * 4), 0, 12));
    try code.append(allocator, 0xbf81_0000);
    for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.items.len);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 32, 1, 1 },
        .wave32 = true,
        .compute_inputs = .{ .local_invocation_id_components = 1 },
        .private_memory_size_bytes = 16,
        .flat_apertures = .{ .private = 0x70000000 },
        .storage_buffers = &.{.{ .resource_sgpr = 12, .descriptor_index = 0, .stride = 64 }},
        .flat_memories = &.{.{ .descriptor_index = 1, .fault_record_word = 8 }},
    });
    defer module.deinit(allocator);
    guest.word(0x12000, 0x1230);
    guest.word(0x12004, 0x20);
    guest.word(0x1200c, 4);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x11000, 32 * 64);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x12000, 48);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    var output: [32 * 64]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x11000, &output);
    for (0..32) |lane| {
        const altered: u32 = 0x02030400 | @as(u32, @intCast(lane));
        const expected = [_]u32{ @intCast(lane), 0xaabbccdd, 0x11223344, 0x55667788, altered, 0xaabbcc01, 0x01020304, 0x11223344, 0x55667788, 0, altered, 0, 0x11223344, 0x55667788, 0x55667788, 0 };
        for (expected, 0..) |value, word| {
            const actual = std.mem.readInt(u32, output[lane * 64 + word * 4 ..][0..4], .little);
            if (actual != value) std.debug.print("SCRATCH lane={d} word={d} expected={x} actual={x}\n", .{ lane, word, value, actual });
            try std.testing.expectEqual(value, actual);
        }
    }
    var header: [48]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x12000, &header);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, header[8..12], .little));
    std.debug.print("SCRATCH passed: FLAT aliasing, lane isolation, scalar/vector offsets, signed offsets, misalignment, overlapping destinations and bounds\n", .{});
}

fn runUnboundSnapshotProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const regions = [_]@import("rdna2").spirv.FlatMemoryBinding{ .{ .descriptor_index = 1, .fault_record_word = 132 }, .{ .descriptor_index = 2 }, .{ .descriptor_index = 3 }, .{ .descriptor_index = 4 } } ** 4;
    for ([_]bool{ false, true }) |repeat| for ([_]bool{ false, true }) |unused_fields| {
        const body = [_]u32{
            sop1(3, 0, 255), 0x1000, sop1(3, 1, 255), 0x20,
            0xf408_0200,                0xfa00_0000, // runtime V# s8 <- pointer s0
            mubuf(0x0d, 0, 2, 0, 8)[0], mubuf(0x0d, 0, 2, 0, 8)[1],
            // Keep MUBUF's valid descriptor, then poison fields SMEM ignores.
            sop1(3, 9, 255),            if (unused_fields) 0xc0080020 else 0x00080020,
            sop1(3, 11, 255),           if (unused_fields) 0xffffffff else 0x16204,
            sop1(3, 106, 134), // VCC is a scalar byte offset of 6, aligned to 4 by SMEM
            0xf424_0504,                 106 << 25, // s_buffer_load_dwordx2 s20, V#s8, VCC
            vop1(1, 4, 20),              vop1(1, 5, 21),
            mubuf(0x1e, 0, 2, 0, 12)[0], mubuf(0x1e, 0, 2, 0, 12)[1],
        };
        const code = [_]u32{if (repeat) 0xbe9e_0382 else 0xbf80_0000} ++ body ++ [_]u32{
            if (repeat) 0x811e_c11e else 0xbf80_0000,
            if (repeat) 0xbf06_801e else 0xbf80_0000,
            if (repeat) 0xbf84_0000 | (@as(u32, @bitCast(-@as(i32, body.len + 3))) & 0xffff) else 0xbf80_0000,
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
        defer analysis.deinit(allocator);
        for ([_]bool{ false, true }) |compact_lookup| {
            var module = try analysis.translateSpirv(allocator, .{
                .stage = .compute,
                .local_size = .{ 8, 1, 1 },
                .wave32 = true,
                .compute_inputs = .{ .local_invocation_id_components = 1 },
                .snapshot_unbound_reads = true,
                .storage_buffers = &.{.{ .resource_sgpr = 12, .descriptor_index = 0, .stride = 16 }},
                .flat_memories = if (compact_lookup)
                    &regions
                else
                    &.{.{ .descriptor_index = 1, .fault_record_word = 132 }},
            });
            defer module.deinit(allocator);
            guest.word(0x12000, 0x1000);
            guest.word(0x12004, 0x20);
            guest.word(0x1200c, 512);
            for ([_]u32{ 0x1080, 0x80020, 4, 0x16204 }, 0..) |word, index| guest.word(0x12010 + index * 4, word);
            for (0..8) |index| guest.word(0x12090 + index * 4, @intCast(0xabc00000 + index));
            for (0..2) |missing| {
                guest.word(0x12004, if (missing == 0) 0x20 else 0x21);
                guest.word(0x12008, 0);
                _ = try renderer.stageGuestStorageBufferAt(0, 0x11000, 8 * 16);
                _ = try renderer.stageGuestStorageBufferAt(1, 0x12000, 544);
                if (compact_lookup) {
                    @memset(guest.bytes[0x12300..0x12330], 0);
                    for (0..2) |region| _ = try renderer.stageGuestStorageBufferAt(@intCast(2 + region), 0x12300 + region * 16, 16);
                    // A later region overlaps the data only, leaving the descriptor
                    // in the first region. This must win for both SMEM and MUBUF.
                    guest.word(0x12400, 0x1080);
                    guest.word(0x12404, if (missing == 0) 0x20 else 0x21);
                    guest.word(0x1240c, 32);
                    for (0..8) |index| guest.word(0x12410 + index * 4, @intCast(0xabc10000 + index));
                    _ = try renderer.stageGuestStorageBufferAt(4, 0x12400, 48);
                }
                _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
                var output: [8 * 16]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x11000, &output);
                for (0..8) |lane| for (0..4) |word| {
                    const data_base: u32 = if (compact_lookup) 0xabc10000 else 0xabc00000;
                    const expected: u32 = if (missing != 0 or (word < 2 and lane >= 4)) 0 else if (word < 2) data_base + @as(u32, @intCast(lane * 2 + word)) else data_base + @as(u32, @intCast(word - 1));
                    const actual = std.mem.readInt(u32, output[lane * 16 + word * 4 ..][0..4], .little);
                    if (actual != expected) std.debug.print("snapshot case={d} lane={d} word={d} expected={x} actual={x}\n", .{ missing, lane, word, expected, actual });
                    try std.testing.expectEqual(expected, actual);
                };
                var header: [544]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x12000, &header);
                try std.testing.expectEqual(@as(u32, if (missing == 0) 0 else if (repeat) 64 else 32), std.mem.readInt(u32, header[8..12], .little));
            }
        }
    };
    std.debug.print("Unbound snapshot reads passed: runtime SMEM descriptor, unused vector fields, indexed MUBUF, scalar VCC offsets, bounds and missing-pointer faults\n", .{});
}

fn runBvhIntersectionProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const regions = [_]@import("rdna2").spirv.FlatMemoryBinding{ .{ .descriptor_index = 2, .fault_record_word = 148 }, .{ .descriptor_index = 3 }, .{ .descriptor_index = 4 }, .{ .descriptor_index = 5 } } ** 4;
    var code: std.ArrayList(u32) = .empty;
    defer code.deinit(allocator);
    // The captured instruction uses NSA operands and overwrites v2:v5.
    const registers = [_]u8{ 43, 55, 57, 34, 56, 37, 36, 54, 62, 63, 25 };
    for (registers, 0..) |reg, component| try code.appendSlice(allocator, &mubuf(0x0c, @intCast(component * 4), reg, 0, 0));
    for ([_]u32{ 0x20000010, 0x80000000, 8, 0x81000000 }, 24..) |word, reg|
        try code.appendSlice(allocator, &.{ sop1(3, @intCast(reg), 255), word });
    try code.appendSlice(allocator, &.{ 0xf198_9f07, 0x0006_022b, 0x3822_3937, 0x3e36_2425, 0x0000_193f });
    try code.appendSlice(allocator, &mubuf(0x1e, 0, 2, 0, 12));
    try code.append(allocator, 0xbf81_0000);
    for (code.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.items.len);
    defer analysis.deinit(allocator);
    for ([_]bool{ false, true }) |compact_lookup| for ([_]bool{ false, true }) |opaque_children| for ([_]bool{ false, true }) |last_full_box| {
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ 16, 1, 1 },
            .wave32 = true,
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .bvh_intersection_mode1 = true,
            .storage_buffers = &.{ .{ .resource_sgpr = 0, .descriptor_index = 0, .stride = 44 }, .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 16 } },
            .snapshot_unbound_reads = compact_lookup,
            .flat_memories = if (compact_lookup)
                &regions
            else
                &.{.{ .descriptor_index = 2, .fault_record_word = 148 }},
        });
        defer module.deinit(allocator);
        const snapshot = 0x12000;
        guest.word(snapshot, 0x1000);
        guest.word(snapshot + 4, 0x20);
        guest.word(snapshot + 8, 0);
        guest.word(snapshot + 12, 576);
        const vertices = [5][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 0, 1 }, .{ 2, 1 }, .{ -2, 2 } };
        const triangles = [4][3]usize{ .{ 0, 1, 2 }, .{ 1, 3, 2 }, .{ 2, 3, 4 }, .{ 2, 4, 0 } };
        for (0..4) |kind| {
            const at = snapshot + 16 + (kind + 1) * 64;
            for (vertices, 0..) |vertex, index| {
                guest.word(at + index * 12, @bitCast(vertex[0]));
                guest.word(at + index * 12 + 4, @bitCast(vertex[1]));
                guest.word(at + index * 12 + 8, @bitCast(@as(f32, @floatFromInt(2 + kind * 2))));
            }
            // Identity barycentric swizzle (I=1, J=2) for each of four triangles.
            guest.word(at + 60, 0x09090909);
        }
        for ([_]bool{ false, true }) |half| {
            const at = snapshot + 16 + @as(usize, if (half) 8 else 6) * 64;
            for ([_]u32{ 3, 1, 0, 2 }, 0..) |kind, child| {
                guest.word(at + child * 4, (kind + 1) * 8 + if (opaque_children and child < 2) @as(u32, @intCast(6 + child)) else kind);
                const z: f32 = @floatFromInt(2 + kind * 2);
                const bounds = [_]f32{ -10, -10, z, 10, 10, z + 0.5 };
                if (half) {
                    for (0..3) |pair| {
                        const a: u16 = @bitCast(@as(f16, @floatCast(bounds[pair * 2])));
                        const b: u16 = @bitCast(@as(f16, @floatCast(bounds[pair * 2 + 1])));
                        guest.word(at + 16 + child * 12 + pair * 4, @as(u32, a) | (@as(u32, b) << 16));
                    }
                } else for (bounds, 0..) |value, component| guest.word(at + 16 + child * 24 + component * 4, @bitCast(value));
            }
        }
        for (0..16) |lane| {
            const kind = lane % 4;
            const tri = triangles[kind];
            const x = (vertices[tri[0]][0] + vertices[tri[1]][0] + vertices[tri[2]][0]) / 3;
            const y = (vertices[tri[0]][1] + vertices[tri[1]][1] + vertices[tri[2]][1]) / 3;
            const ray = [_]u32{
                // An FP32 box spans two 64-byte nodes. Its first node being
                // within the descriptor does not make the second one valid.
                if (lane == 12) 6 * 8 + 5 else if (lane == 13) 8 * 8 + 4 else if (lane == 14) (if (last_full_box) @as(u32, 8 * 8 + 5) else 9 * 8) else if (lane == 15) 0x1e else @intCast((kind + 1) * 8 + kind),
                @bitCast(@as(f32, 20)),
                @bitCast(@as(f32, if (lane >= 12) 0 else if (lane >= 4 and lane < 8) 100 else x)),
                @bitCast(@as(f32, if (lane >= 12) 0 else y)),
                @bitCast(@as(f32, if (lane >= 8 and lane < 12) 10 else 0)),
                0,
                0,
                if (lane >= 8 and lane < 12) 0xbf800000 else 0x3f800000,
                0x7f800000,
                0x7f800000,
                if (lane >= 8 and lane < 12) 0xbf800000 else 0x3f800000,
            };
            for (ray, 0..) |word, component| guest.word(0x10000 + lane * 44 + component * 4, word);
        }
        _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, 16 * 44);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 16 * 16);
        _ = try renderer.stageGuestStorageBufferAt(2, snapshot, 608);
        if (compact_lookup) {
            @memset(guest.bytes[0x12400..0x12430], 0);
            for (0..3) |i| _ = try renderer.stageGuestStorageBufferAt(@intCast(3 + i), 0x12400 + i * 16, 16);
        }
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [16 * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for (0..16) |lane| {
            var words: [4]u32 = undefined;
            for (&words, 0..) |*word, component| word.* = std.mem.readInt(u32, output[lane * 16 + component * 4 ..][0..4], .little);
            std.debug.print("BVH lane={d} result={x}/{x}/{x}/{x}\n", .{ lane, words[0], words[1], words[2], words[3] });
            if (lane >= 14) {
                try std.testing.expectEqualSlices(u32, &.{ 0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff }, &words);
            } else if (lane >= 12) {
                try std.testing.expectEqualSlices(u32, if (opaque_children) &.{ 8, 23, 26, 38 } else &.{ 8, 17, 26, 35 }, &words);
            } else if (lane >= 4 and lane < 8) {
                try std.testing.expectEqual(@as(u32, 0x7f800000), words[0]);
            } else {
                const denom: f32 = @bitCast(words[1]);
                const distance: f32 = @as(f32, @bitCast(words[0])) / denom;
                const z: f32 = @floatFromInt(2 + (lane % 4) * 2);
                try std.testing.expectApproxEqAbs(if (lane >= 8) 10 - z else z, distance, 0.0001);
                for (words[2..]) |word| try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 3.0), @as(f32, @bitCast(word)) / denom, 0.0001);
            }
        }
        var header: [608]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(snapshot, &header);
        try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, header[8..12], .little));
        // A missing snapshot is a recorded failure, whereas hardware node bounds
        // and reserved node types above were ordinary misses without faults.
        guest.word(snapshot + 4, 0x21);
        _ = try renderer.stageGuestStorageBufferAt(2, snapshot, 608);
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        try renderer.readbackGuestStorageBuffer(snapshot, &header);
        try std.testing.expectEqual(@as(u32, 14), std.mem.readInt(u32, header[8..12], .little));
        try std.testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, header[600..604], .little));
    };
    std.debug.print("BVH intersections passed: four triangle types, two sides, misses, FP32/FP16 sorted boxes, two-node bounds, opaque child pointers, reserved direct nodes and missing-memory faults\n", .{});
}

fn runFlatApertureProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |compact_lookup| for (0..4) |failure| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const code = [_]u32{
            0x3402_0082, // v1 = local ID * 4
            0xd834_0000, 0x0000_0001, // DS write [v1] = local ID
            0xbf8a_0000, // barrier before a different lane reads
            0x3a04_00bf, // v2 = local ID XOR 63
            0x3404_0482,
            vop1(1, 3, 255),
            0x8000_0000,
            0xdc30_0000,     0x0800_0002, // LDS FLAT load -> v8
            vop1(1, 2, 257),
            0xdc70_0100, 0x0000_0002, // FLAT store [v2:v3+256] = v0
            0xd8d8_0100,     0x0900_0001, // DS read same address -> v9
            vop1(1, 2, 128), vop1(1, 3, 255),
            0x7000_0000,
            0xdc70_0000, 0x0000_0002, // private store; all lanes use offset 0
            0xbf8a_0000,
            0xdc30_0000,     0x0a00_0002, // private load -> v10
            vop1(1, 2, 255), if (failure == 1) 512 else if (failure == 2) 16 else 0x1230,
            vop1(1, 3, 255), if (failure == 1) 0x8000_0000 else if (failure == 2) 0x7000_0000 else if (failure == 3) 0x9000_0000 else 0x20,
            0xdc30_0000,                 0x0b00_0002, // global snapshot or deliberately unmapped load
            mubuf(0x1e, 0, 8, 0, 12)[0], mubuf(0x1e, 0, 8, 0, 12)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .local_size = .{ 64, 1, 1 },
            .wave32 = true,
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .workgroup_memory_size_bytes = 512,
            .private_memory_size_bytes = 16,
            .flat_apertures = .{ .shared = 0x8000_0000, .private = 0x7000_0000 },
            .storage_buffers = &.{.{ .resource_sgpr = 12, .descriptor_index = 0, .stride = 16 }},
            .snapshot_unbound_reads = compact_lookup,
            .flat_memories = if (compact_lookup)
                &.{ .{ .descriptor_index = 1, .fault_record_word = 8 }, .{ .descriptor_index = 2 }, .{ .descriptor_index = 3 }, .{ .descriptor_index = 4 } }
            else
                &.{.{ .descriptor_index = 1, .fault_record_word = 8 }},
        });
        defer module.deinit(allocator);
        guest.word(0x12000, 0x1230);
        guest.word(0x12004, 0x20);
        guest.word(0x12008, 0);
        guest.word(0x1200c, 4);
        guest.word(0x12010, 0xaabb_ccdd);
        _ = try renderer.stageGuestStorageBufferAt(0, 0x11000, 64 * 16);
        _ = try renderer.stageGuestStorageBufferAt(1, 0x12000, 48);
        if (compact_lookup) {
            @memset(guest.bytes[0x12400..0x12430], 0);
            for (0..3) |i| _ = try renderer.stageGuestStorageBufferAt(@intCast(2 + i), 0x12400 + i * 16, 16);
        }
        _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
        var output: [64 * 16]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for (0..64) |lane| {
            const expected = [_]u32{ @intCast(lane ^ 63), @intCast(lane), @intCast(lane), if (failure == 0) 0xaabb_ccdd else 0 };
            for (expected, 0..) |value, word| {
                const actual = std.mem.readInt(u32, output[lane * 16 + word * 4 ..][0..4], .little);
                if (actual != value) std.debug.print("FLAT aperture case={d} lane={d} word={d} expected={x} actual={x}\n", .{ failure, lane, word, value, actual });
                try std.testing.expectEqual(value, actual);
            }
        }
        var header: [48]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x12000, &header);
        try std.testing.expectEqual(@as(u32, if (failure == 3) 64 else 0), std.mem.readInt(u32, header[8..12], .little));
        if (failure == 3) {
            try std.testing.expectEqual(@as(u32, if (failure == 1) 0x8000_0000 else if (failure == 2) 0x7000_0000 else 0x9000_0000), std.mem.readInt(u32, header[40..44], .little));
        }
    };
    std.debug.print("FLAT apertures passed: DS/FLAT aliasing across lanes, private isolation, global snapshots and precise unmapped aperture faults\n", .{});
}

fn runSceneFlatPointerProbe(allocator: std.mem.Allocator) !void {
    for (0..4) |variant| {
        const scene_bounds = variant == 1;
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        // Preserve the captured pointer-walk sites, with NOPs in place of its
        // culling math. All memory discovery, upload and fault checks are live.
        var code: [0x3b6c / 4]u32 = @splat(0xbf80_0000);
        code[0] = vop1(1, 4, 128);
        code[0x3ad4 / 4] = 0xdc34_8018;
        code[0x3ad8 / 4] = 0x0400_0004;
        code[0x3ae0 / 4] = 0xdc30_8098;
        code[0x3ae4 / 4] = 0x067d_0004;
        code[0x3b3c / 4] = 0xdc34_8088;
        code[0x3b40 / 4] = 0x0e7d_0004;
        if (scene_bounds) {
            code[0] = vop1(1, 0, 128);
            @memset(code[0x3ad4 / 4 .. 0x3b44 / 4], 0xbf80_0000);
            code[0x65c / 4] = 0xdc34_8018;
            code[0x660 / 4] = 0x0000_0000;
            code[0x668 / 4] = 0xdc30_8098;
            code[0x66c / 4] = 0x027d_0000;
            code[0x6c4 / 4] = 0xdc34_8088;
            code[0x6c8 / 4] = 0x087d_0000;
            code[0x6cc / 4] = vop1(1, 14, 264);
            code[0x6d0 / 4] = vop1(1, 15, 265);
        }
        if (variant >= 2) {
            @memset(code[0x3ad4 / 4 .. 0x3b44 / 4], 0xbf80_0000);
            code[0] = vop1(1, 2, 128);
            const pc: usize = if (variant == 2) 0x6ac else 0x6a0;
            @memcpy(code[pc / 4 ..][0..2], &[_]u32{ 0xdc34_8018, 0x0200_0002 });
            @memcpy(code[(pc + 12) / 4 ..][0..2], &[_]u32{ 0xdc30_8098, 0x047d_0002 });
            @memcpy(code[(pc + 104) / 4 ..][0..2], &[_]u32{ 0xdc34_8088, 0x0a7d_0002 });
            code[(pc + 112) / 4] = vop1(1, 14, 266);
            code[(pc + 116) / 4] = vop1(1, 15, 267);
        }
        // The real culling shaders form 64-bit record addresses with VOP3B
        // carry-out followed by VOP2 ADDC. A stale VCC must not add 4 GiB.
        code[0x3b44 / 4] = sop1(4, 106, 193);
        code[0x3b48 / 4] = 0xd70f_6a0e;
        code[0x3b4c / 4] = 270 | (128 << 9);
        code[0x3b50 / 4] = 0x501e_1e80;
        code[0x3b54 / 4] = 0xdc38_8000;
        code[0x3b58 / 4] = 0x007d_000e;
        code[0x3b5c / 4] = vop1(1, 8, 128);
        code[0x3b60 / 4] = mubuf(0x1e, 0, 0, 8, 4)[0];
        code[0x3b64 / 4] = mubuf(0x1e, 0, 0, 8, 4)[1];
        code[0x3b68 / 4] = 0xbf81_0000;
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        guest.word(0x10010, 1);
        guest.word(0x10018, 0x11000);
        guest.word(0x11000 + 140, 168 << 16);
        guest.word(0x11000 + 144, 1);
        guest.word(0x11000 + 148, 0x5204);
        guest.word(0x11000 + 152, 1);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        const user_data = [_]u32{ 0x10000, 0, 0, 0, 0x13000, 16 << 16, 1, (20 << 12) | 0xfac };
        for (user_data, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        for (0..2) |pass| {
            const records = 0x12000 + pass * 0x2000;
            guest.word(0x11000 + 136, @intCast(records));
            for (0..42) |word| guest.word(records + word * 4, @intCast(pass * 100 + word + 1));
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x13000, &output);
            for (0..4) |word| try std.testing.expectEqual(@as(u32, @intCast(pass * 100 + word + 1)), std.mem.readInt(u32, output[word * 4 ..][0..4], .little));
        }
        guest.word(0x11000 + 152, 2);
        try std.testing.expectError(error.InvalidStorageDescriptor, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
        guest.word(0x11000 + 152, 1);
        // Use another program address so the immutable program cache is valid.
        code[0x3b54 / 4] |= 168;
        for (code, 0..) |word, index| guest.word(0x5000 + index * 4, word);
        try state.writeRegister(.shader, 0x20c, 0x50);
        try std.testing.expectError(error.GuestMemoryReadFailed, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
    }
    std.debug.print("Scene FLAT snapshots passed: nested descriptor walk, carry-out address chain, relocated records, count bounds and live unmapped-read rejection\n", .{});
}

const FragmentShadowProbeShape = struct {
    extract_pc: usize,
    extract: u32,
    source_sgpr: u8,
    index_sgpr: u8,
    index_vgpr: u8,
    cube_pc: usize,
    cube_sources: u32,
    multiply_pc: usize,
    multiply: [3]u32,
    load_pc: usize,
    read_pc: usize,
    read_sources: u32,
};

fn runFragmentShadowPointerProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    for ([_]FragmentShadowProbeShape{
        .{ .extract_pc = 0x374c, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 84, .cube_pc = 0x385c, .cube_sources = 0x040a0300, .multiply_pc = 0x3870, .multiply = .{ 0xd5690057, 0x0002a8ff, 116 }, .load_pc = 0x387c, .read_pc = 0x3894, .read_sources = 0x006a0057 },
        .{ .extract_pc = 0x3304, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 96, .cube_pc = 0x340c, .cube_sources = 0x040a0300, .multiply_pc = 0x3420, .multiply = .{ 0xd5690063, 0x0002c0ff, 116 }, .load_pc = 0x342c, .read_pc = 0x3444, .read_sources = 0x006a0063 },
        .{ .extract_pc = 0x2d18, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 74, .cube_pc = 0x2e28, .cube_sources = 0x040a0300, .multiply_pc = 0x2e3c, .multiply = .{ 0xd569004d, 0x000294ff, 116 }, .load_pc = 0x2e48, .read_pc = 0x2e60, .read_sources = 0x006a004d },
        .{ .extract_pc = 0x3d14, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 97, .cube_pc = 0x3e1c, .cube_sources = 0x040a0300, .multiply_pc = 0x3e30, .multiply = .{ 0xd5690064, 0x0002c2ff, 116 }, .load_pc = 0x3e3c, .read_pc = 0x3e54, .read_sources = 0x006a0064 },
        .{ .extract_pc = 0x2dd4, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 83, .cube_pc = 0x2ee4, .cube_sources = 0x040a0300, .multiply_pc = 0x2ef8, .multiply = .{ 0xd5690056, 0x0002a6ff, 116 }, .load_pc = 0x2f04, .read_pc = 0x2f1c, .read_sources = 0x006a0056 },
        .{ .extract_pc = 0x1194, .extract = 0x943bff04, .source_sgpr = 4, .index_sgpr = 59, .index_vgpr = 47, .cube_pc = 0x1288, .cube_sources = 0x04060500, .multiply_pc = 0x129c, .multiply = .{ 0xd5690033, 0x00025eff, 116 }, .load_pc = 0x12a8, .read_pc = 0x12c0, .read_sources = 0x006a0033 },
        // Captured material variants first used after the heroine lifts her
        // head. Their signed index moves through different SGPR/VGPR pairs.
        .{ .extract_pc = 0x3334, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 96, .cube_pc = 0x343c, .cube_sources = 0x040a0300, .multiply_pc = 0x3450, .multiply = .{ 0xd5690063, 0x0002c0ff, 116 }, .load_pc = 0x345c, .read_pc = 0x3474, .read_sources = 0x006a0063 },
        .{ .extract_pc = 0x33c0, .extract = 0x9457ff51, .source_sgpr = 81, .index_sgpr = 87, .index_vgpr = 96, .cube_pc = 0x34c8, .cube_sources = 0x040a0300, .multiply_pc = 0x34dc, .multiply = .{ 0xd5690063, 0x0002c0ff, 116 }, .load_pc = 0x34e8, .read_pc = 0x3500, .read_sources = 0x006a0063 },
        .{ .extract_pc = 0x3474, .extract = 0x9402ff0c, .source_sgpr = 12, .index_sgpr = 2, .index_vgpr = 88, .cube_pc = 0x3664, .cube_sources = 0x040a0300, .multiply_pc = 0x3678, .multiply = .{ 0xd569005c, 0x0002b0ff, 116 }, .load_pc = 0x3684, .read_pc = 0x369c, .read_sources = 0x006a005c },
    }) |shape| try runFragmentShadowPointerCase(allocator, &renderer, shape);
}

fn runFragmentShadowPointerCase(allocator: std.mem.Allocator, renderer: *vulkan.Renderer, shape: FragmentShadowProbeShape) !void {
    var guest = SizedGuestMemory(512 * 1024){};
    const vertex = [_]u32{
        vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
        vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
        vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
        0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
        0xf800_08cf,     0x0807_0605,      0xbf81_0000,
    };
    for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
    const code = try allocator.alloc(u32, (shape.read_pc + 20) / 4);
    defer allocator.free(code);
    @memset(code, 0xbf800000);
    code[0] = sop1(3, shape.source_sgpr, 4);
    const Site = struct { pc: usize, words: []const u32 };
    for ([_]Site{
        .{ .pc = shape.extract_pc, .words = &.{ shape.extract, 0x00080010 } },
        // Keep the real signed-index and CUBEID sites. The test supplies the
        // face explicitly so both ends of the recorded window are exercised.
        .{ .pc = shape.cube_pc - 4, .words = &.{0xbf820002} },
        .{ .pc = shape.cube_pc, .words = &.{ 0xd5440000, shape.cube_sources } },
        .{ .pc = shape.cube_pc + 8, .words = &.{vop1(1, 1, 6)} },
        .{ .pc = shape.cube_pc + 12, .words = &.{vop2Source(0x25, shape.index_vgpr, shape.index_sgpr, 1)} },
        .{ .pc = shape.multiply_pc, .words = &shape.multiply },
        .{ .pc = shape.load_pc, .words = &.{ 0xf4041a80, 0xfa000040 } },
        .{ .pc = shape.read_pc, .words = &.{ 0xdc3887b8, shape.read_sources } },
        .{ .pc = shape.read_pc + 8, .words = &.{ 0xf800080f, 0x03020100, 0xbf810000 } },
    }) |site| @memcpy(code[site.pc / 4 ..][0..site.words.len], site.words);
    // Longer material programs must not overlap the color target at 0x4000.
    for (code, 0..) |word, i| guest.word(0x50000 + i * 4, word);
    var state = gpu.State{};
    const pixel = gpu.resources.ShaderStage.pixel;
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), 7);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel.programRegisterBase(), 0x500);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, pixel.programRegisterBase() + 3, 8 << 1);
    try state.writeRegister(.shader, pixel.userDataBase(), 0x10000);
    try state.writeRegister(.context, 0x318, 0x40);
    const context = [_][2]u32{
        .{ 0x319, 0 }, .{ 0x31b, 0 },             .{ 0x31c, 10 << 2 },                 .{ 0x31d, 0 },
        .{ 0x390, 0 }, .{ 0x3b0, (7 << 14) | 7 }, .{ 0x3b8, 1 << 24 },                 .{ 0x08e, 0xf },
        .{ 0x00c, 0 }, .{ 0x00d, 8 | (8 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 8 | (8 << 16) },
        .{ 0x1e0, 0 }, .{ 0x200, 0 },             .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
        .{ 0x205, 0 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 4, 4, 4, 4, 1, 0 }, 0..) |value, i|
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    const stream = [_]u32{ command(gpu.pm4.draw_index_auto, 2), 3, 0 };
    for (0..2) |pass| {
        const base: u32 = @intCast(0x18000 + pass * 0x8000);
        guest.word(0x10040, base);
        for ([_][2]u32{ .{ 0, 0 }, .{ 127, 5 } }) |selection| {
            const red: f32 = if (pass == 0) 0.25 else 0.75;
            const values = [_]f32{ red, 0.5, 1.0, 1.0 };
            for (values, 0..) |value, i| guest.word(base + 1976 + (selection[0] + selection[1]) * 116 + i * 4, @bitCast(value));
            try state.writeRegister(.shader, pixel.userDataBase() + 4, selection[0] << 16);
            try state.writeRegister(.shader, pixel.userDataBase() + 6, selection[1]);
            _ = try executor.execute(&stream);
            if (renderer.last_draw_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            const center = guest.bytes[0x4000 + (4 * 8 + 4) * 4 ..][0..4];
            const expected = [_]u8{ if (pass == 0) 64 else 191, 128, 255, 255 };
            for (center, expected) |actual, wanted|
                try std.testing.expect(@abs(@as(i16, actual) - wanted) <= 1);
        }
    }
    try state.writeRegister(.shader, pixel.userDataBase() + 4, 128 << 16);
    try state.writeRegister(.shader, pixel.userDataBase() + 6, 0);
    _ = try executor.execute(&stream);
    try std.testing.expectEqual(@as(?anyerror, error.GuestMemoryReadFailed), renderer.last_draw_error);
    std.debug.print("fragment shadow records pc=0x{x} passed: rendered RGBA, live relocation, signed index, cube face range and unmapped-read rejection\n", .{shape.read_pc});
}

fn runShadowRecordPointerProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var code: [0x4bbc / 4]u32 = @splat(0xbf80_0000);
    code[0] = vop1(1, 74, 2); // packed signed byte index
    code[1] = vop1(1, 52, 3); // selected cube face
    const Site = struct { pc: usize, words: []const u32 };
    for ([_]Site{
        .{ .pc = 0x4a68, .words = &.{ 0xd5490041, 0x0221214a } },
        .{ .pc = 0x4a70, .words = &.{ 0xf4041a80, 0xfa001a38 } },
        .{ .pc = 0x4a88, .words = &.{ 0xd5690047, 0x000282ff, 0x00000074 } },
        .{ .pc = 0x4a94, .words = &.{0x7f480341} },
        .{ .pc = 0x4a9c, .words = &.{ 0xdc3087b4, 0x4c6a0047 } },
        .{ .pc = 0x4abc, .words = &.{ 0xdc3487e8, 0x476a0047 } },
        // Keep the captured CUBEID site, bypassing its coordinate math so
        // the probe can choose both ends of the valid face range explicitly.
        .{ .pc = 0x4b00, .words = &.{0xbf820006} },
        .{ .pc = 0x4b0c, .words = &.{ 0xd5440034, 0x051e6b34 } },
        .{ .pc = 0x4b1c, .words = &.{0x4b486941} },
        .{ .pc = 0x4b24, .words = &.{ 0xf4041a80, 0xfa001a38 } },
        .{ .pc = 0x4b2c, .words = &.{ 0xd5690034, 0x000348ff, 0x00000074 } },
        .{ .pc = 0x4b40, .words = &.{ 0xdc3887b8, 0x476a0034 } },
        .{ .pc = 0x4b48, .words = &.{ 0xdc3887a8, 0x4b6a0034 } },
        .{ .pc = 0x4b74, .words = &.{ 0xdc388798, 0x476a0034 } },
        .{ .pc = 0x4ba0, .words = &.{ 0xdc388788, 0x476a0034 } },
    }) |site| @memcpy(code[site.pc / 4 ..][0..site.words.len], site.words);
    code[0x4ba8 / 4] = vop1(1, 0, 128);
    code[0x4bac / 4] = mubuf(0x1e, 0, 71, 0, 4)[0];
    code[0x4bb0 / 4] = mubuf(0x1e, 0, 71, 0, 4)[1];
    code[0x4bb8 / 4] = 0xbf810000;
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x10000, 0, 0, 0, 0x1f000, 16 << 16, 1, (20 << 12) | 0xfac }, 0..) |word, i|
        try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
    for (0..2) |pass| {
        const base: u32 = @intCast(0x14000 + pass * 0x4000);
        guest.word(0x10000 + 6712, base);
        for (0..133) |record| for (0..4) |component|
            guest.word(base + 1928 + record * 116 + component * 4, @intCast(0xa0000000 + pass * 0x10000 + record * 100 + component));
        for ([_][2]u32{ .{ 0, 0 }, .{ 127, 5 } }) |selection| {
            try state.writeRegister(.shader, 0x242, selection[0] << 16);
            try state.writeRegister(.shader, 0x243, selection[1]);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x1f000, &output);
            for (0..4) |component| try std.testing.expectEqual(@as(u32, @intCast(0xa0000000 + pass * 0x10000 + (selection[0] + selection[1]) * 100 + component)), std.mem.readInt(u32, output[component * 4 ..][0..4], .little));
        }
    }
    try state.writeRegister(.shader, 0x242, 128 << 16);
    try state.writeRegister(.shader, 0x243, 0);
    try std.testing.expectError(error.GuestMemoryReadFailed, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
    std.debug.print("Shadow FLAT records passed: VCC base, signed byte index, cube-face extent, relocation and active unmapped-page rejection\n", .{});
}

fn runSceneBitsetPointerProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = SizedGuestMemory(512 * 1024){};
    _ = renderer.dcbBackend(guest.interface());
    // Preserve the real pointer/stride extraction sites while selecting the
    // level and word through user data. The backend discovers every bitset.
    var code: [0x1e8 / 4]u32 = @splat(0xbf80_0000);
    code[0] = vop1(1, 0, 2);
    code[1] = vop1(1, 17, 3);
    for ([_]u32{ 0xdc34_8038, 0x0000_0000 }, 0..) |word, i| code[0x15c / 4 + i] = word;
    for ([_]u32{ 0xd70f_6a00, 0x0002_2300, 0x5002_02f9, 0x0c86_0680, 0xdc30_8000, 0x007d_0000 }, 0..) |word, i| code[0x1c0 / 4 + i] = word;
    code[0x1d8 / 4] = vop1(1, 2, 128);
    code[0x1dc / 4] = mubuf(0x1c, 0, 0, 2, 4)[0];
    code[0x1e0 / 4] = mubuf(0x1c, 0, 0, 2, 4)[1];
    code[0x1e4 / 4] = 0xbf81_0000;
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, 8 << 1);
    for ([_]u32{ 0x10000, 0, 0, 0, 0x13000, 4 << 16, 1, 0x5204 }, 0..) |word, i|
        try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
    for (0..2) |pass| {
        for (0..9) |level| {
            const count = @max(@as(u32, 1), (@as(u32, 1) << @as(u5, @intCast(level * 2))) / 32);
            const address = 0x20000 + level * 0x3000 + pass * 0x20000;
            for ([_]u32{ @intCast(address), 4 << 16, count, 0x5204 }, 0..) |word, i|
                guest.word(0x10038 + level * 16 + i * 4, word);
            for (0..count) |i| guest.word(address + i * 4, @intCast(0xa0000000 + pass * 0x10000 + level * 0x1000 + i));
        }
        for ([_]u32{ 0, 3, 8 }) |level| {
            const count = @max(@as(u32, 1), (@as(u32, 1) << @as(u5, @intCast(level * 2))) / 32);
            try state.writeRegister(.shader, 0x242, level * 16);
            try state.writeRegister(.shader, 0x243, (count - 1) * 4);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x13000, &output);
            try std.testing.expectEqual(@as(u32, @intCast(0xa0000000 + pass * 0x10000 + level * 0x1000 + count - 1)), std.mem.readInt(u32, &output, .little));
        }
    }
    guest.word(0x10038 + 8 * 16 + 8, 2049);
    try std.testing.expectError(error.InvalidStorageDescriptor, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
    guest.word(0x10038 + 8 * 16 + 8, 2048);
    try state.writeRegister(.shader, 0x243, 2048 * 4);
    try std.testing.expectError(error.GuestMemoryReadFailed, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }));
    std.debug.print("Scene bitset FLAT snapshots passed: runtime levels, stride extraction, last valid words, relocation, descriptor bounds and unmapped-read rejection\n", .{});
}

// Keep the independent probes' large renderer frames off main's stack.
noinline fn runBufferTableProbe(allocator: std.mem.Allocator) !void {
    try runBufferLookupProbe(allocator);
    try runBufferTableCase(allocator, false, false);
    try runBufferTableCase(allocator, false, true);
    try runBufferTableCase(allocator, true, true);
    try runScalarBufferTableProbe(allocator);
}

fn runEntryScalarDrawProbe(allocator: std.mem.Allocator) !void {
    const saved = gpu.scalar_snapshots.entry_scalar_buffer_snapshots;
    defer gpu.scalar_snapshots.entry_scalar_buffer_snapshots = saved;
    var reference: [3]u32 = undefined;
    for ([_]bool{ false, true }) |enabled| {
        gpu.scalar_snapshots.entry_scalar_buffer_snapshots = enabled;
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        const backend = renderer.dcbBackend(guest.interface());
        const prefix = [_]u32{
            0xf420_0300, 0xfa00_0000, // s12 = first V#s0 constant
            sop1(4, 0, 4), sop1(4, 2, 6), // reuse s0:s3 for the second V#
            0xe030_0000, 0x8000_0a00, // v10 = second V#s0 constant
        };
        const vertex = prefix ++ [_]u32{
            vop1(6, 1, 261),  vop1(1, 2, 242), vop2(4, 3, 1, 2),
            vop1(1, 4, 255),  0x3f40_0000,     vop2(8, 5, 3, 4),
            vop2(8, 6, 3, 3), vop1(1, 7, 255), 0xbfc0_0000,
            vop2(8, 6, 6, 7), vop1(1, 8, 255), 0x3f40_0000,
            vop2(3, 6, 6, 8), vop1(1, 9, 12),  vop2(8, 5, 9, 5),
            vop2(8, 6, 9, 6), vop1(1, 7, 266), vop1(1, 8, 242),
            0xf800_08cf,      0x0807_0605,     0xbf81_0000,
        };
        const fragment = prefix ++ [_]u32{
            vop1(1, 0, 12), vop1(1, 1, 266), vop1(1, 2, 128), vop1(1, 3, 242),
            0xf800_080f,    0x0302_0100,     0xbf81_0000,
        };
        for (vertex, 0..) |word, i| guest.word(0x700 + i * 4, word);
        for (fragment, 0..) |word, i| guest.word(0x900 + i * 4, word);
        var state = gpu.State{};
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, program| {
            try state.writeRegister(.shader, stage.programRegisterBase(), program);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
            try state.writeRegister(.shader, stage.programRegisterBase() + 3, 8 << 1);
        }
        const context = [_][2]u32{
            .{ 0x319, 7 }, .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 },                 .{ 0x31d, 0 },
            .{ 0x390, 0 }, .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },                 .{ 0x08e, 0xf },
            .{ 0x00c, 0 }, .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },                 .{ 0x095, 64 | (64 << 16) },
            .{ 0x1e0, 0 }, .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },
            .{ 0x205, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, i| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(i)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
        const before = gpu.scalar_snapshots.entry_scalar_buffer_snapshots_used;
        for (0..3) |pass| {
            const source: u32 = 0x10000 + @as(u32, @intCast(pass)) * 0x100;
            guest.word(source, @bitCast(@as(f32, 1)));
            guest.word(source + 4, @bitCast(@as(f32, @floatFromInt(pass + 1)) * 0.25));
            guest.word(source + 8, 0);
            for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, 0..) |stage, index| {
                for ([_]u32{ source + @as(u32, @intCast(index)) * 4, 0, 4, 0, source + 8, 0, 4, 0 }, 0..) |word, i|
                    try state.writeRegister(.shader, stage.userDataBase() + @as(u32, @intCast(i)), word);
            }
            const target = 0x2000 + pass * 0x4000;
            try state.writeRegister(.context, 0x318, @intCast(target >> 8));
            _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
            if (renderer.last_draw_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            const center = (32 * 64 + 32) * 4;
            const expected: u32 = 0xff000000 | @as(u32, switch (pass) {
                0 => 64,
                1 => 128,
                else => 191,
            });
            const actual = std.mem.readInt(u32, guest.bytes[target + center ..][0..4], .little);
            if (enabled) {
                try std.testing.expectEqual(reference[pass], actual);
            } else {
                try std.testing.expectEqual(expected & 0xffffff00, actual & 0xffffff00);
                const delta = @as(i32, @intCast(actual & 255)) - @as(i32, @intCast(expected & 255));
                try std.testing.expect(@abs(delta) <= 1);
                reference[pass] = actual;
            }
        }
        try std.testing.expectEqual(@as(u64, if (enabled) 6 else 0), gpu.scalar_snapshots.entry_scalar_buffer_snapshots_used - before);
    }
    std.debug.print("Entry scalar graphics passed: vertex/fragment prepared lists, reused V# registers, changed constants and relocated sources\n", .{});
}

fn runEntryScalarSnapshotProbe(allocator: std.mem.Allocator) !void {
    const rdna2 = @import("rdna2");
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    poisonFreshScalarRing(&renderer);
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0xf428_0200,                 0xfa00_0000, // s_buffer_load_dwordx4 s8, V#s0, 0
        vop1(1, 0, 8),               vop1(1, 1, 9),
        vop1(1, 2, 10),              vop1(1, 3, 11),
        mubuf(0x1e, 0, 0, 0, 4)[0],  mubuf(0x1e, 0, 0, 0, 4)[1],
        mubuf(0x0c, 0, 4, 0, 0)[0],  mubuf(0x0c, 0, 4, 0, 0)[1],
        mubuf(0x1c, 16, 4, 0, 4)[0], mubuf(0x1c, 16, 4, 0, 4)[1],
        0xbf81_0000,
    };
    var program = try rdna2.decodeProgram(allocator, &code);
    defer program.deinit(allocator);
    var scalars: [4]rdna2.spirv.ScalarRegister = undefined;
    for (0..3) |proof| {
        for (&scalars, 0..) |*value, index| value.* = .{
            .register = @intCast(8 + index),
            .value = 0,
            .producer_pc = 0,
            .entry_buffer_snapshot = proof == 2 or (proof == 1 and index == 0),
        };
        var module = try rdna2.translateProgramSpirv(allocator, &program, .{
            .stage = .compute,
            .local_size = .{ 1, 1, 1 },
            .scalar_registers = &scalars,
            .specialized_scalar_prefix_end = 8,
            .dynamic_scalar_binding = .{ .binding = 2 + rdna2.spirv.maximum_storage_images },
            .storage_buffers = &.{ .{ .resource_sgpr = 0, .descriptor_index = 0 }, .{ .resource_sgpr = 4, .descriptor_index = 1 } },
        });
        defer module.deinit(allocator);
        for (0..3) |pass| {
            const source = 0x10000 + pass * 0x100;
            for (0..4) |word| {
                guest.word(source + word * 4, @intCast(0xa000 + pass * 16 + word));
            }
            _ = try renderer.stageGuestStorageBufferAt(0, source, if (pass == 2) 6 else 16);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 20);
            for (0..4) |word| renderer.dynamic_scalar_mapping.?[word] = if (pass == 2 and word != 0) 0 else @intCast(0xb000 + pass * 16 + word);
            _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
            var output: [20]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x11000, &output);
            for (0..5) |word| {
                const expected: u32 = if (word == 4) @intCast(0xa000 + pass * 16) else if (pass == 2 and word != 0) 0 else @intCast((if (proof == 2) @as(usize, 0xb000) else 0xa000) + pass * 16 + word);
                try std.testing.expectEqual(expected, std.mem.readInt(u32, output[word * 4 ..][0..4], .little));
            }
        }
    }
    std.debug.print("Entry scalar snapshots passed: full and partial proof, dynamic updates, relocation, partial-dword bounds and live MUBUF on the same V#\n", .{});
}

fn runScalarBufferFieldsProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    var cases: usize = 0;
    for ([_]u32{ 1, 4 }) |width| {
        for ([_]u32{ 0, 4 }) |stride| {
            for ([_]u32{ 0, 0xffff_ffff }) |unused| {
                for ([_]bool{ false, true }) |unknown_fourth| {
                    const program: u32 = 0x100 + @as(u32, @intCast(cases)) * 0x100;
                    var code: std.ArrayList(u32) = .empty;
                    defer code.deinit(allocator);
                    try code.appendSlice(allocator, &.{
                        vop1(1, 0, 8), // Workgroup index; source offset cannot be folded on the CPU.
                        sop2(0x1e, 9, 8, 130), // s9 = workgroup * 4 bytes
                    });
                    if (unknown_fourth) try code.append(allocator, vop1(2, 3, 256));
                    try code.appendSlice(allocator, &.{
                        (if (width == 1) @as(u32, 0xf420_0000) else @as(u32, 0xf428_0000)) | (12 << 6),
                        9 << 25,
                    });
                    for (0..width) |i| try code.append(allocator, vop1(1, @intCast(4 + i), @intCast(12 + i)));
                    try code.appendSlice(allocator, &mubuf(if (width == 1) 0x1c else 0x1e, 0, 4, 0, 4));
                    try code.append(allocator, 0xbf81_0000);
                    for (code.items, 0..) |word, i| guest.word(program + i * 4, word);
                    for (0..16) |i| guest.word(0x10000 + i * 4, @as(u32, 0x7654_3200) + @as(u32, @intCast(i)));
                    for (0..32) |i| guest.word(0x11000 + i * 4, 0xcccc_cccc);
                    var state = gpu.State{};
                    try state.writeRegister(.shader, 0x20c, program >> 8);
                    try state.writeRegister(.shader, 0x20d, 0);
                    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
                    // The source ends with an incomplete dword in byte mode.
                    const source_bytes: u32 = if (stride == 0) 10 else 12;
                    const userdata = [_]u32{ 0x10000, (stride << 16) | (if (unused != 0) @as(u32, 0xc000_0000) else 0), if (stride == 0) source_bytes else 3, unused, 0x11000, (width * 4) << 16, 8, 0x5204 };
                    for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
                    const unresolved = renderer.frame_profile.unresolved_storage_resources;
                    const report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 8, 1, 1 });
                    try std.testing.expectEqual(unresolved, renderer.frame_profile.unresolved_storage_resources);
                    try std.testing.expect(report.spirv_words != 0);
                    var output: [128]u8 = undefined;
                    try renderer.readbackGuestStorageBuffer(0x11000, output[0 .. 8 * width * 4]);
                    for (0..8) |group| for (0..width) |component| {
                        const offset = (group + component) * 4;
                        const expected: u32 = if (offset + 4 <= source_bytes) 0x7654_3200 + @as(u32, @intCast(group + component)) else 0;
                        const at = (group * width + component) * 4;
                        try std.testing.expectEqual(expected, std.mem.readInt(u32, output[at..][0..4], .little));
                    };
                    cases += 1;
                }
            }
        }
    }
    std.debug.print("scalar buffer fields passed: {d} dispatches, unused vector fields, unknown fourth SGPR, runtime offsets and partial-dword bounds\n", .{cases});
}

noinline fn runScalarBufferTableProbe(allocator: std.mem.Allocator) !void {
    for ([_]u32{ 2, 64 }) |records| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const code = [_]u32{
            vop1(1, 0, 16), // Workgroup index survives the runtime descriptor load.
            vop2Source(0x1b, 1, 191, 0), // v1 = group & 63
            vop1(2, 20, 257), // v_readfirstlane_b32 s20, v1
            sop2(0x26, 20, 20, 255), 592, // s_mul_i32 s20, s20, record stride
            0xf428_0104,                 (20 << 25) | 0x178, // s_buffer_load_dwordx4 s4, V#s8, s20 + field
            vop1(1, 4, 255),             100,
            vop2(0x25, 4, 0, 4),         mubuf(0x1c, 0, 4, 0, 4)[0],
            mubuf(0x1c, 0, 4, 0, 4)[1],  mubuf(0x0c, 0, 5, 0, 4)[0],
            mubuf(0x0c, 0, 5, 0, 4)[1],  mubuf(0x1c, 0, 5, 0, 12)[0],
            mubuf(0x1c, 0, 5, 0, 12)[1], 0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (16 << 1) | (1 << 7));
        for ([_]u32{ 0x10000, 592 << 16, records, 0x5204 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x248 + @as(u32, @intCast(i)), word);
        for ([_]u32{ 0x8000, 4 << 16, 8, 0x5204 }, 0..) |word, i|
            try state.writeRegister(.shader, 0x24c + @as(u32, @intCast(i)), word);
        for (0..2) |pass| {
            const first: u32 = 0x4000 + @as(u32, @intCast(pass)) * 0x1000;
            const second: u32 = 0x6000 + @as(u32, @intCast(pass)) * 0x1000;
            for (0..records) |record| {
                const words: [4]u32 = if (record == 2 or record == 5) @splat(0) else .{ if (record % 2 == 0) first else second, 4 << 16, if (record % 2 == 0) 4 else 6, 0x5204 };
                for (words, 0..) |word, i| guest.word(0x10000 + record * 592 + 0x178 + i * 4, word);
            }
            for (0..8) |i| {
                guest.word(first + i * 4, 0xdeadbeef);
                guest.word(second + i * 4, 0xdeadbeef);
                guest.word(0x8000 + i * 4, 0xcccccccc);
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 8, 1, 1 });
            try renderer.flushPendingGuestWrites();
            for (0..8) |i| {
                const valid = i < records and i != 2 and i != 5 and i < (if (i % 2 == 0) @as(usize, 4) else 6);
                const expected: u32 = if (valid) @intCast(100 + i) else 0;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[0x8000 + i * 4 ..][0..4], .little));
                try std.testing.expectEqual(if (valid and i % 2 == 0) @as(u32, @intCast(100 + i)) else 0xdeadbeef, std.mem.readInt(u32, guest.bytes[first + i * 4 ..][0..4], .little));
                try std.testing.expectEqual(if (valid and i % 2 == 1) @as(u32, @intCast(100 + i)) else 0xdeadbeef, std.mem.readInt(u32, guest.bytes[second + i * 4 ..][0..4], .little));
            }
        }
        try std.testing.expectEqual(@as(u64, 1), renderer.pipeline_cache_misses);
        try std.testing.expectEqual(@as(u64, 1), renderer.pipeline_cache_hits);
    }
    std.debug.print("scalar-buffer descriptor tables passed: lane-selected 592-byte records, duplicate/null entries, table and payload bounds, writes and relocation\n", .{});
}

noinline fn runBufferLookupProbe(allocator: std.mem.Allocator) !void {
    const lookup = gpu.shader_analysis.SpirvBufferLookup;
    const candidates = 128;
    const rows = candidates + 4;
    const capacity = comptime lookup.capacity(candidates);
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 20), 0xb814_0010, // group index and byte offset into the V# table
        0xf428_0104, 20 << 25, // s_buffer_load_dwordx4 s4, V#s8, s20
        vop2Source(0x1b, 1, 131, 0), // source element = group & 3
        mubuf(0x0c, 0, 5, 1, 4)[0],
        mubuf(0x0c, 0, 5, 1, 4)[1],
        mubuf(0x1c, 0, 5, 0, 12)[0],
        mubuf(0x1c, 0, 5, 0, 12)[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
    defer analysis.deinit(allocator);
    for ([_]bool{ false, true }) |dynamic_header| {
        var bindings: [candidates + 2]gpu.ShaderSpirvStorageBufferBinding = undefined;
        bindings[0] = .{ .resource_sgpr = 8, .descriptor_index = 0 };
        bindings[1] = .{ .resource_sgpr = 12, .descriptor_index = 3, .stride = 4 };
        for (bindings[2..], 0..) |*binding, i| binding.* = .{
            .resource_sgpr = 4,
            .descriptor_index = @intCast(1 + i % 2),
            .stride = 4,
            .candidate_words = .{ @intCast(0x2000 + i * 256), 0x40000, @intCast(2 + i % 2), 0x5204 },
            .lookup = if (dynamic_header)
                .{ .descriptor_index = 4, .word_offset = 7, .mask = 0, .probes = 0, .runtime_header = true }
            else
                .{ .descriptor_index = 4, .word_offset = 0, .mask = @intCast(capacity - 1), .probes = @intCast(capacity) },
        };
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .wave32 = true,
            .compute_inputs = .{ .workgroup_id_sgprs = .{ 20, null, null } },
            .storage_buffers = &bindings,
        });
        defer module.deinit(allocator);
        var table: [64 + capacity * lookup.entry_words]u32 = undefined;
        for (0..@as(usize, if (dynamic_header) 10 else 2)) |pass| {
            @memset(&table, 0);
            const populated = if (dynamic_header and pass < 4) ([_]usize{ 128, 7, 1, 64 })[pass] else candidates;
            const entries = lookup.capacity(populated);
            const payload_word = if (dynamic_header) 16 + pass * 4 else 0;
            const table_words = payload_word + entries * lookup.entry_words;
            const payload = table[payload_word..table_words];
            if (dynamic_header) {
                table[7] = @intCast(payload_word);
                table[8] = @intCast(entries - 1);
                table[9] = @intCast(entries);
                switch (pass) {
                    4 => table[8] = 2, // capacity must be a power of two
                    5 => table[9] += 1, // bounded probe count
                    6 => table[7] = std.math.maxInt(u32), // wrapped payload offset
                    7 => table[8] = 65535, // table does not fit the SSBO
                    9 => table[8] = std.math.maxInt(u32), // wrapped capacity
                    else => {},
                }
            }
            for (bindings[2..], 0..) |binding, i| {
                var words = binding.candidate_words.?;
                for (&words, 0..) |*word, component| word.* ^= @as(u32, @intCast(pass)) << @intCast(20 + component);
                if (i < populated) lookup.insert(payload, words, binding.descriptor_index);
                for (words, 0..) |word, component| guest.word(0x10000 + i * 16 + component * 4, word);
            }
            for (0..4) |mismatch| {
                for (0..4) |component| {
                    var word = std.mem.readInt(u32, guest.bytes[0x10000 + component * 4 ..][0..4], .little);
                    if (component == mismatch) word ^= 0x80000000;
                    guest.word(0x10000 + (candidates + mismatch) * 16 + component * 4, word);
                }
            }
            for (table[0..table_words], 0..) |word, i| guest.word(0x14000 + i * 4, word);
            for (0..3) |i| {
                guest.word(0x12000 + i * 4, @intCast(100 + i + pass * 1000));
                guest.word(0x13000 + i * 4, @intCast(200 + i + pass * 1000));
            }
            for (0..rows) |i| guest.word(0x16000 + i * 4, 0xcccccccc);
            const table_bytes = if (dynamic_header and pass == 8) 32 else table_words * 4; // truncated header
            for ([_][3]u64{ .{ 0, 0x10000, rows * 16 }, .{ 1, 0x12000, 8 }, .{ 2, 0x13000, 12 }, .{ 3, 0x16000, rows * 4 }, .{ 4, 0x14000, table_bytes } }) |buffer|
                _ = try renderer.stageGuestStorageBufferAt(@intCast(buffer[0]), buffer[1], @intCast(buffer[2]));
            _ = try renderer.dispatchSpirv(module.words, .{ rows, 1, 1 });
            var output: [rows * 4]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x16000, &output);
            for (0..rows) |i| {
                const valid = (!dynamic_header or pass < 4) and i < populated and i % 4 < 2 + i % 2;
                const expected: u32 = if (valid) @intCast(100 + (i % 2) * 100 + i % 4 + pass * 1000) else 0;
                try std.testing.expectEqual(expected, std.mem.readInt(u32, output[i * 4 ..][0..4], .little));
            }
        }
    }
    std.debug.print("runtime buffer hash lookup passed: collisions, exact misses, unequal bounds, changing capacities and offsets, malformed/truncated runtime headers\n", .{});
}

noinline fn runBufferTableCase(allocator: std.mem.Allocator, large: bool, stable_slots: bool) !void {
    const previous = vulkan.backend.stable_direct_buffer_slots;
    defer vulkan.backend.stable_direct_buffer_slots = previous;
    vulkan.backend.stable_direct_buffer_slots = stable_slots;
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 16), // preserve group index before loading the selected V#
        (0x1b << 25) | (1 << 17) | 129, // v1 = group & 1
        0x7d84_0280, // compare v1 == 0
        vop1(1, 2, 128),
        (1 << 25) | (3 << 17) | (2 << 9) | 129, // select 1 or 0
        vop1(2, 107, 259), // first active lane's choice -> VCC_HI
        0x8000_0000 | (0x31 << 23) | (107 << 16) | (160 << 8) | 107,
        0xf408_0100,                 107 << 25, // s4:s7 = *(SRT + 32 + choice * 16)
        vop1(1, 4, 255),             100,
        vop2(0x25, 4, 0, 4),         mubuf(0x1c, 0, 4, 0, 4)[0],
        mubuf(0x1c, 0, 4, 0, 4)[1],  mubuf(0x0c, 0, 5, 0, 4)[0],
        mubuf(0x0c, 0, 5, 0, 4)[1],  mubuf(0x1c, 0, 5, 0, 12)[0],
        mubuf(0x1c, 0, 5, 0, 12)[1], 0xbf81_0000,
    };
    var expanded: std.ArrayList(u32) = .empty;
    defer expanded.deinit(allocator);
    try expanded.appendSlice(allocator, code[0 .. code.len - 3]);
    if (large) for (0..40) |_| try expanded.appendSlice(allocator, &mubuf(0x0c, 0, 5, 0, 4));
    try expanded.appendSlice(allocator, code[code.len - 3 ..]);
    for (expanded.items, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (16 << 1) | (1 << 7));
    try state.writeRegister(.shader, 0x240, 0x1000);
    try state.writeRegister(.shader, 0x241, 0);
    for ([_]u32{ 0x18000, 4 << 16, 8, 0x5204 }, 0..) |word, i| try state.writeRegister(.shader, 0x24c + @as(u32, @intCast(i)), word);
    for (0..3) |pass| {
        const aliased = pass == 1;
        const first: u32 = 0x4000 + @as(u32, @intCast(pass)) * 0x1000;
        const second: u32 = if (aliased) first else 0x6000 + @as(u32, @intCast(pass)) * 0x1000;
        for ([_]u32{ first, 4 << 16, if (aliased) 6 else 4, 0x5204, second, 4 << 16, 6, 0x5204 }, 0..) |word, i| guest.word(0x1020 + i * 4, word);
        for (0..8) |i| {
            guest.word(first + i * 4, 0xdeadbeef);
            guest.word(second + i * 4, 0xdeadbeef);
            guest.word(0x18000 + i * 4, 0xcccccccc);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 8, 1, 1 });
        try renderer.flushPendingGuestWrites();
        for (0..8) |i| {
            const valid = if (aliased or i % 2 != 0) i < 6 else i < 4;
            const expected: u32 = if (valid) @intCast(100 + i) else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, guest.bytes[0x18000 + i * 4 ..][0..4], .little));
            try std.testing.expectEqual(if (valid and (aliased or i % 2 == 0)) @as(u32, @intCast(100 + i)) else 0xdeadbeef, std.mem.readInt(u32, guest.bytes[first + i * 4 ..][0..4], .little));
            try std.testing.expectEqual(if (valid and (aliased or i % 2 != 0)) @as(u32, @intCast(100 + i)) else 0xdeadbeef, std.mem.readInt(u32, guest.bytes[second + i * 4 ..][0..4], .little));
        }
    }
    try std.testing.expectEqual(@as(u64, if (stable_slots) 1 else 2), renderer.pipeline_cache_misses);
    try std.testing.expectEqual(@as(u64, if (stable_slots) 2 else 1), renderer.pipeline_cache_hits);
    std.debug.print("buffer table selection passed (large={any}, stable_slots={any}): active-lane index, VCC_HI offset, changing candidate populations, aliased reads/writes, unequal bounds, untouched neighbours and pipeline reuse\n", .{ large, stable_slots });
}

fn runVectorBufferAddressProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    for ([_]bool{ false, true }) |swizzled| {
        for ([_]u32{ 0, 0xffff_fff8 }) |offset| {
            const load = mubuf(0x0e, 0, 0, 0, 0);
            const code = [_]u32{
                vop1(1, 0, 8),              vop1(1, 4, 8),
                load[0],                    (load[1] & 0x00ff_ffff) | (12 << 24),
                mubuf(0x1e, 0, 0, 4, 4)[0], mubuf(0x1e, 0, 0, 4, 4)[1],
                0xbf81_0000,
            };
            for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
            var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
            defer analysis.deinit(allocator);
            var module = try analysis.translateSpirv(allocator, .{
                .stage = .compute,
                .compute_inputs = .{ .workgroup_id_sgprs = .{ 8, null, null } },
                .scalar_registers = &.{.{ .register = 12, .value = offset }},
                .storage_buffers = &.{
                    .{ .resource_sgpr = 0, .descriptor_index = 0, .stride = 16, .swizzled = swizzled },
                    .{ .resource_sgpr = 4, .descriptor_index = 1, .stride = 16 },
                },
            });
            defer module.deinit(allocator);
            for ([_]usize{ 200, 40 }) |extent| {
                for (0..64) |i| guest.word(0x10000 + i * 4, @as(u32, @intCast(i)) * 101 + 7);
                @memset(guest.bytes[0x11000..][0..128], 0xa5);
                _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, extent);
                _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, 128);
                _ = try renderer.dispatchSpirv(module.words, .{ 8, 1, 1 });
                var output: [128]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(0x11000, &output);
                for (0..8) |group| for (0..4) |component| {
                    const element: u32 = @intCast(if (swizzled) component * 32 + group * 4 else group * 16 + component * 4);
                    const address = element +% offset;
                    const expected: u32 = if (address < extent) address / 4 * 101 + 7 else 0;
                    const actual = std.mem.readInt(u32, output[group * 16 + component * 4 ..][0..4], .little);
                    try std.testing.expectEqual(expected, actual);
                };
            }
        }
    }
    std.debug.print("vector buffer addresses passed: overlapping destination/index, linear and swizzled loads, offset wrap and shrinking live bounds\n", .{});
}

fn runBranchedPointerConstantProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    for (0..4) |variant| {
        const wide = variant % 2;
        const pointer_register: u8 = if (variant < 2) 0 else 106;
        const code = [_]u32{
            vop1(1, 1, 8), // Workgroup index is not a CPU scalar constant.
            0x7d84_0280, // v_cmp_eq_u32 VCC, 0, v1
            0xbf87_0005, // Runtime branch to the second coefficient.
            sop1(4, pointer_register, 0), // The compare clobbered VCC; restore the pointer in each arm.
            @as(u32, 0xf400_1a80) | (pointer_register / 2),
            125 << 25,
            vop1(1, 2, 106),
            0xbf82_0004,
            sop1(4, pointer_register, 0),
            (if (wide == 0) @as(u32, 0xf400_1a80) else 0xf410_0400) | (pointer_register / 2),
            (125 << 25) | 4,
            vop1(1, 2, if (wide == 0) 106 else 31),
            mubuf(0x1c, 0, 2, 1, 4)[0],
            mubuf(0x1c, 0, 2, 1, 4)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
        for ([_]u32{ 0x9000, 0, 0, 0, 0x10000, 4 << 16, 2, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        for ([_][2]u32{ .{ 0x3f800000, 0x3e800000 }, .{ 0x3f000000, 0x3fc00000 } }) |coefficients| {
            guest.word(0x9000, coefficients[0]);
            for (0..16) |index| guest.word(0x9004 + index * 4, coefficients[1] + @as(u32, @intCast(index)));
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 2, 1, 1 });
            var output: [8]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &output);
            try std.testing.expectEqual(coefficients[1] + @as(u32, if (wide == 0) 0 else 15), std.mem.readInt(u32, output[0..4], .little));
            try std.testing.expectEqual(coefficients[0], std.mem.readInt(u32, output[4..8], .little));
        }
    }
    std.debug.print("branched pointer constants passed: SGPR/VCC bases, overlapping VCC destination, 1/16 words and changed dispatch data\n", .{});
}

fn runScalarPointerProbe(allocator: std.mem.Allocator) !void {
    try runBranchedPointerConstantProbe(allocator);
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    for ([_]u32{ 0, 106 }) |pointer_register| {
        const code = [_]u32{
            vop1(1, 4, 20), 0xb814_0008, // preserve group index, then multiply by pointer size
            0xf424_0004 | (pointer_register << 6), 20 << 25, // s_buffer_load_dwordx2 pointer, V#s8, s20
            0xf408_0100 | (pointer_register / 2), (125 << 25) | 4, // s_load_dwordx4 s4, pointer, 4
            vop1(1, 0, 4),                        vop1(1, 1, 5),
            vop1(1, 2, 6),                        vop1(1, 3, 7),
            mubuf(0x1e, 0, 0, 4, 12)[0],          mubuf(0x1e, 0, 0, 4, 12)[1],
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x100, code.len);
        defer analysis.deinit(allocator);
        var module = try analysis.translateSpirv(allocator, .{
            .stage = .compute,
            .compute_inputs = .{ .workgroup_id_sgprs = .{ 20, null, null } },
            .scalar_registers = &.{
                .{ .register = 4, .value = 0xdeadbeef, .producer_pc = 16 },
                .{ .register = 5, .value = 0xdeadbeef, .producer_pc = 16 },
                .{ .register = 6, .value = 0xdeadbeef, .producer_pc = 16 },
                .{ .register = 7, .value = 0xdeadbeef, .producer_pc = 16 },
            },
            .storage_buffers = &.{
                .{ .resource_sgpr = 8, .descriptor_index = 0, .stride = 8 },
                .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 16 },
            },
            .scalar_memories = &.{
                .{ .resource_sgpr = pointer_register, .instruction_pc = 16, .descriptor_index = 2 },
                .{ .resource_sgpr = pointer_register, .instruction_pc = 16, .descriptor_index = 3 },
            },
        });
        defer module.deinit(allocator);
        const pointers = [_]u64{ 0x1fffffff0, 0x1fffffff8, 0x2fffffff0, 0x200000004, 0x100000000, 0 };
        const expected = [_][4]u32{
            .{ 11, 12, 13, 20 }, .{ 13, 20, 21, 22 }, .{ 0, 0, 0, 0 },
            .{ 22, 23, 0, 0 },   .{ 0, 0, 0, 0 },     .{ 0, 0, 0, 0 },
        };
        const truncated = [_][4]u32{
            .{ 11, 0, 0, 20 }, .{ 0, 20, 21, 0 }, .{ 0, 0, 0, 0 },
            .{ 0, 0, 0, 0 },   .{ 0, 0, 0, 0 },   .{ 0, 0, 0, 0 },
        };
        for (0..4) |pass| {
            const relocation = @as(u64, @intCast(pass / 2)) << 36;
            const short = pass % 2 != 0;
            for (pointers, 0..) |pointer, index| {
                const value = pointer + relocation;
                guest.word(0x10000 + index * 8, @truncate(value));
                guest.word(0x10004 + index * 8, @truncate(value >> 32));
            }
            for ([_]u64{ 0x1fffffff0, 0x200000000 }, 0..) |base, region| {
                const at = 0x12000 + region * 0x100;
                guest.word(at, @truncate(base + relocation));
                guest.word(at + 4, @truncate((base + relocation) >> 32));
                for (0..4) |word| guest.word(at + 8 + word * 4, @intCast(10 + region * 10 + word));
            }
            _ = try renderer.stageGuestStorageBufferAt(0, 0x10000, pointers.len * 8);
            _ = try renderer.stageGuestStorageBufferAt(1, 0x11000, pointers.len * 16);
            _ = try renderer.stageGuestStorageBufferAt(2, 0x12000, if (short) 16 else 24);
            _ = try renderer.stageGuestStorageBufferAt(3, 0x12100, if (short) 16 else 24);
            _ = try renderer.dispatchSpirv(module.words, .{ pointers.len, 1, 1 });
            var output: [pointers.len * 16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x11000, &output);
            for (if (short) truncated else expected, 0..) |words, index| for (words, 0..) |word, component| {
                try std.testing.expectEqual(word, std.mem.readInt(u32, output[index * 16 + component * 4 ..][0..4], .little));
            };
        }
        // Exercise the renderer's candidate-page preparation as well as lowering.
        // Each workgroup selects a different pointer; the second read crosses 4 KiB.
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (20 << 1) | (1 << 7));
        for ([_]u32{ 0x10000, 8 << 16, 2, 0, 0x11000, 16 << 16, 2, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x248 + @as(u32, @intCast(index)), word);
        for (0..2) |pass| {
            for ([_]u32{ 0x18008, 0x1eff8 }, 0..) |pointer, group| {
                guest.word(0x10000 + group * 8, pointer);
                guest.word(0x10004 + group * 8, 0);
                for (0..4) |word| guest.word(pointer + 4 + word * 4, @intCast(100 + pass * 100 + group * 10 + word));
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 2, 1, 1 });
            var output: [32]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x11000, &output);
            for (0..2) |group| for (0..4) |word| {
                try std.testing.expectEqual(@as(u32, @intCast(100 + pass * 100 + group * 10 + word)), std.mem.readInt(u32, output[group * 16 + word * 4 ..][0..4], .little));
            };
        }
    }
    // SOFFSET remains a real register even when it names a word of the V#.
    // The SSBO binding already represents V#'s base; s0 supplies byte offset 8.
    const overlapping_code = [_]u32{
        sop1(3, 0, 136),             0xf428_0100,     0,
        vop1(1, 0, 4),               vop1(1, 1, 5),   vop1(1, 2, 6),
        vop1(1, 3, 7),               vop1(1, 4, 128), mubuf(0x1e, 0, 0, 4, 12)[0],
        mubuf(0x1e, 0, 0, 4, 12)[1], 0xbf81_0000,
    };
    for (overlapping_code, 0..) |word, index| guest.word(0x200 + index * 4, word);
    var overlapping = try gpu.shader_analysis.decode(allocator, .{ .context = &guest, .read_fn = GuestMemory.read }, 0x200, overlapping_code.len);
    defer overlapping.deinit(allocator);
    var overlapping_module = try overlapping.translateSpirv(allocator, .{
        .stage = .compute,
        .storage_buffers = &.{
            .{ .resource_sgpr = 0, .descriptor_index = 0, .stride = 0 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 0 },
        },
    });
    defer overlapping_module.deinit(allocator);
    for (0..8) |index| guest.word(0x14000 + index * 4, @intCast(11 + index));
    _ = try renderer.stageGuestStorageBufferAt(0, 0x14000, 16);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x15000, 16);
    _ = try renderer.dispatchSpirv(overlapping_module.words, .{ 1, 1, 1 });
    var overlapping_output: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x15000, &overlapping_output);
    for ([_]u32{ 13, 14, 0, 0 }, 0..) |expected_word, index| {
        try std.testing.expectEqual(expected_word, std.mem.readInt(u32, overlapping_output[index * 4 ..][0..4], .little));
    }
    std.debug.print("scalar pointer loads passed: runtime pointers, split regions, 32-bit carry, shrinking live bounds, overlapping SOFFSET and relocated bases\n", .{});
}

fn runIndexedImageProbe(allocator: std.mem.Allocator) !void {
    for (0..6) |case| {
        const wrapping = case % 2;
        const index_register: u32 = switch (case / 2) {
            0 => 20,
            1 => 106,
            else => 107,
        };
        const offset_register: u32 = if (case < 2) 20 else 106;
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        const guest = try allocator.create(SizedGuestMemory(512 * 1024));
        defer allocator.destroy(guest);
        guest.* = .{};
        _ = renderer.dcbBackend(guest.interface());
        const records: u32 = 0x10000 + @as(u32, @intCast(wrapping)) * 0x1000;
        const textures: u32 = 0x48000 + @as(u32, @intCast(wrapping)) * 0x1000;
        const code = [_]u32{
            vop1(1, 1, 28),
            0xbf06_851c, // workgroup 5 reads beyond the material table
            0x8514_1cff,
            1754,
            0x8014_ff14,                                            if (wrapping == 0) 0 else 0x0f72_c235, // 116 * wrapping index == 4 mod 2^32
            0x9300_ff14 | (offset_register << 16),                  116,
            0xf420_0004 | (index_register << 6),                    (offset_register << 25) | 60,
            // Material indices may occupy either VCC word independently.
            0x8f00_8500 | (offset_register << 16) | index_register,
            0xf42c_000c,                 offset_register << 25, // T#s0 = global[V#s24][index << 5]
            vop1(1, 2, 255),             0x3e80_0000,
            vop1(1, 3, 255),             0x3e80_0000,
            vop1(1, 4, 255),             0x3f40_0000,
            0xf09c_0112,                 0x0080_0202,
            0x0403,                      mubuf(0x1c, 0, 2, 1, 12)[0],
            mubuf(0x1c, 0, 2, 1, 12)[1], 0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        // An unbounded stride-116 product reaches over 50,000 word windows;
        // only their referenced T# entries belong in the Vulkan table.
        const indices = [_]u32{ 2, 1, 0x0800_0003, 4, 0xffff_ffff };
        for (indices, 0..) |value, index| guest.word(records + index * 116 + 60 + wrapping * 4, value);
        for (0..4) |index| {
            const address: u32 = if (index == 0) 0xa000 else if (index == 1) 0x9000 else 0x8000;
            var descriptor = sampledImageDescriptorWords(address, 1, 1);
            if (index == 1) {
                descriptor[3] = (descriptor[3] & 0x0fff_ffff) | 0xa000_0000;
                descriptor[4] = 1;
            } else if (index == 3) descriptor[3] = (descriptor[3] & ~@as(u32, 7)) | 6;
            for (descriptor, 0..) |word, component| guest.word(textures + index * 32 + component * 4, word);
            const layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&descriptor));
            const surface = try layout.base();
            for (0..if (index == 1) @as(usize, 2) else 1) |z| {
                const pixel = address + @as(usize, @intCast(try surface.sourceByteOffset(0, 0, @intCast(z), 0)));
                guest.word(pixel, if (index == 0) 0xff00_0020 else if (index != 1) 0xff80_00ff else if (z == 0) 0xff00_00aa else 0xff00_0040);
            }
        }
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (28 << 1) | (1 << 7));
        var userdata: [28]u32 = @splat(0);
        @memcpy(userdata[8..12], &[_]u32{ records, 116 << 16, 1754, 0 });
        @memcpy(userdata[12..16], &[_]u32{ 0x50000, 4 << 16, 6, 0 });
        @memcpy(userdata[24..28], &[_]u32{ textures, 32 << 16, 4, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 6, 1, 1 });
        var output: [24]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x50000, &output);
        for ([_]f32{ 1, 64.0 / 255.0, 128.0 / 255.0, 0, 0, 32.0 / 255.0 }, 0..) |expected, index| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
    }
    std.debug.print("indexed images passed: material-to-global tables, SGPR/VCC_LO/VCC_HI indices, large record scan, wrapping multiply/shift, mixed views, exact aliases and both bounds\n", .{});
}

fn runUniformNullImageProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |compact| for ([_]bool{ false, true }) |pointer| for ([_]bool{ false, true }) |fetch| for ([_]bool{ false, true }) |nonuniform| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        renderer.sampled_image_nonuniform_indexing = nonuniform;
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        var code: std.ArrayList(u32) = .empty;
        defer code.deinit(allocator);
        if (pointer) {
            // Coalesced load after five pointer links, with the final pointer
            // sharing SGPRs that were used by an earlier link.
            for (0..5) |i| {
                const destination: u32 = @intCast(20 + i * 2);
                const source: u32 = @intCast(if (i == 0) 0 else 18 + i * 2);
                try code.appendSlice(allocator, &.{ 0xf404_0000 | (destination << 6) | (source >> 1), 125 << 25 });
                guest.word(0x1000 + i * 128, @intCast(0x1000 + (i + 1) * 128));
            }
            try code.appendSlice(allocator, &.{ 0xf410_0000 | (20 << 6) | 14, 125 << 25 }); // s_load_dwordx16 s20,s28
        }
        try code.appendSlice(allocator, &.{ vop1(1, 0, 128), vop1(1, 1, 128) });
        const r128: u32 = if (compact) 1 << 15 else 0;
        if (fetch) try code.appendSlice(allocator, &.{ 0xf000_0f08 | r128, 0x0005_0400 }) else try code.appendSlice(allocator, &.{ 0xf09c_0f0a | r128, 0x0045_0400, 1 });
        try code.appendSlice(allocator, &mubuf(0x1e, 0, 4, 0, 12));
        try code.append(allocator, 0xbf81_0000);
        for (code.items, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, 28 << 1);
        var userdata: [28]u32 = @splat(0);
        userdata[0] = 0x1000;
        @memcpy(userdata[12..16], &[_]u32{ 0x13000, 16 << 16, 1, 0 });
        guest.word(0x8000, 0xff0000ff);
        // Null -> valid -> null must refresh the same program and SGPRs.
        // Nonzero malformed data must still fail, not become another null.
        for (0..4) |pass| {
            var descriptor: [8]u32 = @splat(0);
            if (pass == 1) descriptor = sampledImageDescriptorWords(0x8000, 1, 1);
            if (pass == 3) descriptor[0] = 0xdeadbeef;
            if (pointer) {
                for (descriptor, 0..) |word, i| guest.word(0x1280 + i * 4, word);
            } else @memcpy(userdata[20..28], &descriptor);
            for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            @memset(guest.bytes[0x13000..][0..32], 0xa5);
            if (pass == 3) {
                _ = renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 }) catch |err| {
                    try std.testing.expect(err == error.UnsupportedSampledImage or err == error.UnsupportedStorageImage);
                    continue;
                };
                return error.MalformedImageAccepted;
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x13000, &output);
            for (0..4) |i| try std.testing.expectEqual(@as(u32, if (pass == 1 and (i == 0 or i == 3)) 0x3f800000 else 0), std.mem.readInt(u32, output[i * 4 ..][0..4], .little));
            try std.testing.expect(std.mem.allEqual(u8, guest.bytes[0x13010..][0..16], 0xa5));
        }
        std.debug.print("uniform null image passed compact={} pointer={} fetch={} nonuniform={}\n", .{ compact, pointer, fetch, nonuniform });
    };
}

fn runInactiveImageTableProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 28),
        vop1(2, 106, 256),
        0x936a_ff6a, 96, // waterfall index * 96
        0xf42c_000c,     106 << 25, // T#s0 = V#s24[index * 96]
        vop1(1, 2, 255), 0x3e800000,
        vop1(1, 3, 255), 0x3e800000,
        vop1(1, 4, 255), 0x3f000000,
        sop1(4, 22, 126), // save EXEC
        0x7da4_0014, // CMPX EQ s20, v0
        0xf09c_010a,
        0x0080_0402,
        3,
        sop1(4, 126, 22),
        mubuf(0x1c, 0, 4, 0, 12)[0],
        mubuf(0x1c, 0, 4, 0, 12)[1],
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 1);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (28 << 1) | (1 << 7));
    var userdata: [28]u32 = @splat(0);
    @memcpy(userdata[12..16], &[_]u32{ 0x13000, 4 << 16, 3, 0 });
    for (0..2) |pass| {
        const table: u32 = @intCast(0x10000 + pass * 0x1000);
        @memcpy(userdata[24..28], &[_]u32{ table, 96 << 16, 2, 0 });
        // An unused record holds non-descriptor data. It must not cancel
        // work done by other lanes, or become a silently substituted image.
        guest.word(table + 96 + 12, 0x38530000);
        for ([_]u32{ 3, 0, 2, 1, 0 }) |selected| {
            userdata[20] = selected;
            for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            if (selected == 1) {
                try std.testing.expectError(error.UnsupportedSampledImage, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 3, 1, 1 }));
                continue;
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 3, 1, 1 });
            var output: [12]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x13000, &output);
            for (0..3) |i| {
                const actual: f32 = @bitCast(std.mem.readInt(u32, output[i * 4 ..][0..4], .little));
                try std.testing.expectEqual(@as(f32, if (i == selected) 0 else 0.5), actual);
            }
        }
    }
    std.debug.print("inactive image tables passed: masked invalid records, active null and OOB tuples, active invalid rejection, relocation and fault reset\n", .{});
}

fn runShiftedImageProbe(allocator: std.mem.Allocator) !void {
    for ([_]u32{ 106, 107 }) |selector| for ([_]u32{ 5, 37 }) |shift| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const code = [_]u32{
            vop1(1, 0, 28), // retain group/output index
            vop1(1, 1, 255),
            0x08000000,
            vop2(0x25, 1, 0, 1), // high bits wrap out of index << 5
            vop1(2, @intCast(selector), 257), // dynamic first active lane -> VCC word
            0x8f00_ff00 | (selector << 16) | selector,
            shift,
            0xf42c_000c,                 selector << 25, // T#s0 = V#s24[index << 5]
            vop1(1, 2, 255),             0x3e800000,
            vop1(1, 3, 255),             0x3e800000,
            0xf09c_010a,                 0x0080_0202,
            3,                           mubuf(0x1c, 0, 2, 0, 12)[0],
            mubuf(0x1c, 0, 2, 0, 12)[1], 0xbf81_0000,
        };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (28 << 1) | (1 << 7));
        var userdata: [28]u32 = @splat(0);
        @memcpy(userdata[12..16], &[_]u32{ 0x13000, 4 << 16, 4, 0 });
        for (0..2) |pass| {
            const table: u32 = @intCast(0x10000 + pass * 0x1000);
            @memcpy(userdata[24..28], &[_]u32{ table, 32 << 16, 3, 0 });
            for (userdata, 0..) |word, i| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(i)), word);
            for (0..2) |entry| {
                const address: u32 = @intCast(0x8000 + ((entry + pass) % 2) * 0x1000);
                const descriptor = sampledImageDescriptorWords(address, 1, 1);
                for (descriptor, 0..) |word, i| guest.word(table + entry * 32 + i * 4, word);
                guest.word(address, if (address == 0x8000) 0xff0000ff else 0xff000040);
            }
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 4, 1, 1 });
            var output: [16]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x13000, &output);
            for ([_]f32{ if (pass == 0) 1 else 64.0 / 255.0, if (pass == 0) 64.0 / 255.0 else 1, 0, 0 }, 0..) |expected, i| {
                const actual: f32 = @bitCast(std.mem.readInt(u32, output[i * 4 ..][0..4], .little));
                try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
            }
        }
    };
    std.debug.print("shifted sampled images passed: active-lane VCC selection, masked shift amount, 32-bit wrap, relocated tables, null descriptors and bounds\n", .{});
}

fn runNestedImageProbe(allocator: std.mem.Allocator) !void {
    try runNestedImageCase(allocator, false, false);
    try runNestedImageCase(allocator, true, false);
    try runNestedImageCase(allocator, true, true);
    std.debug.print("nested sampled images passed: record pointers, bounded lane selection, reused table SGPRs, runtime T#/S# loads, null bounds and relocated object pages\n", .{});
}

fn runNestedImageCase(allocator: std.mem.Allocator, bounded: bool, reuse_table: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        vop1(1, 0, 28), // workgroup index survives the scalar descriptor loads
        if (bounded) (0x1a << 25) | (12 << 17) | 144 else 0xbf80_0000, // v12 = group << 16
        if (bounded) (0x16 << 25) | (12 << 17) | (12 << 9) | 144 else 0xbf80_0000,
        if (bounded) sop1(4, 20, 126) else 0xbf80_0000, // save the lanes which received v12
        if (bounded) sop1(0x14, 106, 20) else 0xbf80_0000,
        if (bounded) 0xd760_001e else 0xbf80_0000,
        if (bounded) 268 | (106 << 9) else 0xbf80_0000, // s30 = first active lane of v12
        0x936a_ff00 | @as(u32, if (bounded) 30 else 28),
        592,
        0xf424_000c,                                        106 << 25, // pointer = s_buffer_load_dwordx2 s0, V#s24, vcc_lo
        // The original V# remains relevant to the pointer load even after
        // this SGPR window is reused before the texture operation.
        if (reuse_table) sop1(3, 24, 128) else 0xbf80_0000, if (reuse_table) sop1(3, 25, 128) else 0xbf80_0000,
        if (reuse_table) sop1(3, 26, 128) else 0xbf80_0000, if (reuse_table) sop1(3, 27, 128) else 0xbf80_0000,
        0xf40c_0100, (125 << 25) | 64, // T#s4 = pointer + 64
        0xf408_0300,                 (125 << 25) | 96, // S#s12 = pointer + 96
        vop1(1, 1, 255),             0x3e80_0000,
        vop1(1, 2, 255),             0x3e80_0000,
        0xf09c_010a,                 0x0061_0301,
        2,                           mubuf(0x1c, 0, 3, 0, 16)[0],
        mubuf(0x1c, 0, 3, 0, 16)[1], 0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (28 << 1) | (1 << 7));
    var userdata: [28]u32 = @splat(0);
    @memcpy(userdata[16..20], &[_]u32{ 0x11000, 4 << 16, 3, 0 });
    @memcpy(userdata[24..28], &[_]u32{ 0x10000, 592 << 16, 2, 0 });
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for (0..2) |pass| {
        if (bounded) {
            // A valid but unreachable pointer in the next record field must
            // not contribute its different sampler through wrap enumeration.
            guest.word(0x10010, 0x16000);
            const decoy = sampledImageDescriptorWords(0x8000, 1, 1);
            for (decoy, 0..) |word, index| guest.word(0x16040 + index * 4, word);
            guest.word(0x16060, 1);
        }
        for (0..2) |object| {
            const address: u32 = @intCast(0x12000 + pass * 0x2000 + object * 0x1000);
            guest.word(0x10000 + object * 592, address);
            guest.word(0x10004 + object * 592, 0);
            const texture: u32 = @intCast(0x8000 + object * 0x1000);
            const descriptor = sampledImageDescriptorWords(texture, 1, 1);
            for (descriptor, 0..) |word, index| guest.word(address + 64 + index * 4, word);
            guest.word(texture, if (object == 0) 0xff00_00ff else 0xff00_0040);
        }
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 3, 1, 1 });
        var output: [12]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for ([_]f32{ 1, 64.0 / 255.0, 0 }, 0..) |expected, index| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
    }
    try std.testing.expectEqual(@as(u64, 1), renderer.pipeline_cache_misses);
    try std.testing.expectEqual(@as(u64, 1), renderer.pipeline_cache_hits);
}

fn runTypedIndexProbe(allocator: std.mem.Allocator) !void {
    try runTypedIndexSelectionProbe(allocator, false);
}

fn runTypedIndexSelectionProbe(allocator: std.mem.Allocator, selection: bool) !void {
    for (0..@as(usize, if (selection) 16 else 28)) |case_index| {
        const format = ([_]u32{ 5, 6, 11, 12 })[case_index % 4];
        const mask_case = if (selection) 0 else case_index / 4;
        const gather = selection and case_index % 8 >= 4;
        const partial_selection = selection and case_index >= 8;
        const saved_after_fetch = mask_case == 1 or mask_case == 3;
        var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const code = [_]u32{
            vop1(1, 0, 28), vop1(1, 1, 128),
            if (selection) sop1(4, 32, 126) else if (mask_case == 4) sop1(0x24, 106, 128) else if (saved_after_fetch) 0xbf80_0000 else sop1(4, 106, 126), // preserve EXEC before fetching the index
            if (mask_case == 2) 0x7daa_0280 else 0xbf80_0000, // CMPX NE 0, v1 disables lanes
            if (mask_case == 2 or mask_case == 4) 0xbf88_0001 else 0xbf80_0000, // skip into the restore block
            0xbf80_0000,
            if (mask_case == 2 or mask_case == 4) sop1(4, 126, 106) else 0xbf80_0000,
            if (gather) 0xf11c_0108 else 0xf000_0108,
            if (gather) 0x0085_0f00 else 0x0005_0f00,
            if (selection) sop1(4, 106, 193) else 0xbf80_0000,
            if (selection) 0x0228_0080 | ((15 + @as(u32, @intCast(if (gather) case_index % 4 else 0))) << 9) else 0xbf80_0000,
            if (selection) 0x022a_2880 else 0xbf80_0000,
            if (selection and !partial_selection) vop1(1, 15, 277) else 0xbf80_0000,
            if (partial_selection) 0x7da4_0081 else if (saved_after_fetch) sop1(0x24, 106, 128) else 0xbf80_0000, // CMPX EQ 1, v0 / s_and_saveexec_b64 vcc, 0
            if (partial_selection or mask_case == 3) 0xbf88_0001 else 0xbf80_0000,
            if (partial_selection) vop1(1, 15, 128) else 0xbf80_0000, // replace only the selected lanes; others keep the fetched index
            if (partial_selection) sop1(4, 126, 32) else if (saved_after_fetch) sop1(4, 126, 106) else 0xbf80_0000, // restore lanes after the conditional
            if (mask_case == 3) sop1(0x24, 32, 193) else 0xbf80_0000, // another snapshot in the restored block
            sop1(4, 28, if (selection or mask_case == 3) 32 else 106),
            sop1(0x14, 30, 28),
            if (mask_case == 5) vop1(2, 31, 271) else if (mask_case == 6) 0xd760_006b else 0xd760_001f,
            if (mask_case == 5) 0xbf80_0000 else 271 | (30 << 9), // read the first active/saved lane's typed index
            if (mask_case == 6) 0x936b_ff6b else 0x936b_ff1f,
            440,
            0xf42c_0004,
            (107 << 25) | 32,
            vop1(1, 2, 255),
            0x3e80_0000,
            vop1(1, 3, 255),
            0x3e80_0000,
            0xf09c_010a,
            0x0080_0402,
            3,
            0xe070_2000,
            0x8003_0400,
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        for (0..2) |index| {
            const address: u32 = @intCast(0x8000 + index * 0x1000);
            const descriptor = sampledImageDescriptorWords(address, 1, 1);
            for (descriptor, 0..) |word, component| guest.word(0x11000 + index * 440 + 32 + component * 4, word);
            guest.word(address, if (index == 0) 0xff00_00ff else 0xff00_0040);
        }
        // Ordinary float fields can decode as a syntactically valid T#. They
        // belong to another field, outside the typed index's possible loads.
        const decoy = [_]u32{ 0xc973c000, 0xc95ac000, 0xc82f0000, 0xc7960000, 0x3a7f8040, 0x3a7f8040, 0x3f7f8040, 0x80000000 };
        for (decoy, 0..) |word, index| guest.word(0x11000 + 96 + index * 4, word);
        if (selection) {
            var other_field = sampledImageDescriptorWords(0xb000, 1, 1);
            other_field[3] = (other_field[3] & 0x0fff_ffff) | 0xc000_0000;
            for (other_field, 0..) |word, index| guest.word(0x11000 + 96 + index * 4, word);
        }
        var indices = sampledImageDescriptorWords(0xa000, if (gather) 1 else 6, 1);
        indices[1] = (indices[1] & ~@as(u32, 0x1ff0_0000)) | (format << 20);
        const signed = format == 6 or format == 12;
        const bits: u5 = if (format <= 6) 8 else 16;
        const sign_bit = @as(u32, 1) << (bits - 1);
        const mask = (@as(u32, 1) << bits) - 1;
        const values = [_]u32{ 0, 1, 2, if (signed) sign_bit - 1 else mask, if (signed) sign_bit else mask - 1, mask };
        // Linear single-channel rows begin at the allocation base.
        for (values, 0..) |value, index| {
            const byte = 0xa000 + index * (bits / 8);
            if (bits == 8) guest.bytes[byte] = @intCast(value) else std.mem.writeInt(u16, guest.bytes[byte..][0..2], @intCast(value), .little);
        }
        if (gather) guest.word(0xa000, 1);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, (28 << 1) | (1 << 7));
        var userdata: [28]u32 = @splat(0);
        @memcpy(userdata[8..12], &[_]u32{ 0x11000, 440 << 16, 31, 0 });
        @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 6, 0 });
        @memcpy(userdata[20..28], &indices);
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 6, 1, 1 });
        var output: [24]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x10000, &output);
        for ([_]f32{ 1, 64.0 / 255.0, 0, 0, 0, 0 }, 0..) |expected, index| {
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
            const selected_expected = if (partial_selection and index == 1) 1.0 else if (gather) 64.0 / 255.0 else expected;
            try std.testing.expectApproxEqAbs(selected_expected, actual, 0.00001);
        }
        try std.testing.expectEqual(@as(u64, if (gather) 3 else 2), renderer.texture_cache_misses);
    }
    std.debug.print("typed index images passed: UINT/SINT byte and short indices, negative bounds and decoy fields\n", .{});
}

const ImageLoopMode = enum { counted, uniform_limit, masked_pointer, masked_buffer };

fn runCountedImageLoopProbe(allocator: std.mem.Allocator, mode: ImageLoopMode) !void {
    const uniform_limit = mode != .counted;
    const masked = mode == .masked_pointer or mode == .masked_buffer;
    const record_stride: u32 = if (mode == .masked_buffer) 440 else 32;
    var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const counted_code = [_]u32{
        0xbe90_0380, // s_mov_b32 s16, 0
        vop1(1, 0, 128),
        vop1(1, 1, 128),
        0x8f6a_8510, // s_lshl_b32 VCC_LO, s16, 5
        0xf40c_0100, 0xd400_0000, // s_load_dwordx8 s4, s0, VCC_LO
        0xf000_0108,    0x0001_0200, // image_load v2, v0:v1, T#s4
        vop1(1, 4, 16), 0xe070_2000,
        0x8003_0204,
        0x8110_8110, // increment / signed bound / back edge
        0xbf04_8610,
        0xbf85_fff5,
        0xbf81_0000,
    };
    const uniform_code = [_]u32{
        0xbe90_0380, // zero-based counter s16
        0xf400_0440,     0xfa00_0100, // runtime limit s17 from root + 256
        vop1(1, 0, 128), vop1(1, 1, 128),
        0xbf04_1110, 0xbf84_000f, // while (s16 < s17), signed
        0x8f6a_8510, 0xf40c_0100,
        0xd400_0000, 0xf000_0108,
        0x0001_0200,
        0x97eb_ff10, 4096, // s_lshl2_add VCC_HI, s16, coefficient displacement
        0xf400_0480, 0xd600_0000, // coefficient s18 from another captured page
        0x1004_0412, // v_mul_f32 v2, s18, v2
        vop1(1, 4, 16),
        0xe070_2000,
        0x8003_0204,
        0x8110_8110,
        0xbf82_ffef,
        0xbf81_0000,
    };
    const masked_code = [_]u32{
        0xbe90_0380, // 0: counter s16 = 0
        0xf400_0440, 0xfa00_0100, // 1: limit s17 from root + 256
        0xbe98_047e, // 3: preserve EXEC in s24:s25
        0xf408_0500, 0xfa00_0110, // 4: table V# s20:s23 from root + 272
        vop1(1, 0, 128), vop1(1, 1, 128), // 6: coordinates
        0xbf0a_1110, // 8: s_cmp_lt_u32 s16, s17
        0xbf80_0000,
        0x859a_807e, // 10: s_cselect_b64 s26, EXEC, 0
        0xbeea_041a, // 11: VCC = selected mask
        0xbefe_041a, // 12: EXEC = selected mask
        0xbf86_0010, // 13: VCCZ -> word 30
        0x936a_ff10, record_stride, // 14: VCC_LO = counter * stride
        if (mode == .masked_buffer) 0xf42c_010a else 0xf40c_0100, 0xd400_0000, // 16: T# s4
        0xf000_0108, 0x0001_0200, // 18: image_load v2
        0x97eb_ff10, 4096, // 20: coefficient offset
        0xf400_0480, 0xd600_0000, // 22: coefficient s18
        0x1004_0412, // 24: multiply
        vop1(1, 4, 16), // 25: output index
        0xe070_2000, 0x8003_0204, // 26: output store
        0x8110_8110, // 28: increment
        0xbf82_ffea, // 29: back to word 8
        0xbefe_0418, // 30: restore EXEC
        0xbf81_0000,
    };
    const code: []const u32 = if (masked) &masked_code else if (uniform_limit) &uniform_code else &counted_code;
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    const limits = [_]u32{ 3, 1, 6 };
    for (0..@as(usize, if (uniform_limit) limits.len else 2)) |pass| {
        const table: u32 = if (pass == 1) 0x12fc0 else 0x10fc0;
        const limit: u32 = if (uniform_limit) limits[pass] else 6;
        const destination: u32 = 0x6000 + @as(u32, @intCast(pass)) * 256;
        // Invalid descriptors between material fields must never become
        // candidates once the counter's guard proves its reachable range.
        if (masked) @memset(guest.bytes[table..][0 .. 6 * record_stride], 0xcd);
        for (0..6) |index| {
            const texture = if (pass == 0) index else 5 - index;
            const address: u32 = 0x8000 + @as(u32, @intCast(texture)) * 256;
            var image = sampledImageDescriptorWords(address, 4, 4);
            image[1] = (image[1] & ~@as(u32, 0x1ff00000)) | (175 << 20); // BC4 UNORM
            for (image, 0..) |word, component| guest.word(table + index * record_stride + component * 4, word);
            guest.word(address, @intCast((texture + 1) * 20)); // all texels select the first endpoint
            guest.word(table + 4096 + index * 4, @bitCast(@as(f32, @floatFromInt(index + 1)) / 8.0));
        }
        if (pass == 1) @memset(guest.bytes[table + 2 * record_stride ..][0..32], 0);
        guest.word(table + 256, limit);
        if (masked) for ([_]u32{ table, record_stride << 16, 6, 0 }, 0..) |word, component|
            guest.word(table + 272 + component * 4, word);
        for (0..6) |index| guest.word(destination + index * 4, 0x42c6_0000); // 99.0, unwritten tail
        var userdata: [16]u32 = @splat(0);
        userdata[0] = table;
        @memcpy(userdata[12..16], &[_]u32{ destination, 4 << 16, 6, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var output: [24]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(destination, &output);
        for (0..6) |index| {
            const texture = if (pass == 0) index else 5 - index;
            const coefficient: f32 = if (uniform_limit) @as(f32, @floatFromInt(index + 1)) / 8.0 else 1;
            const expected: f32 = if (index >= limit) 99.0 else if (pass == 1 and index == 2) 0 else coefficient * @as(f32, @floatFromInt((texture + 1) * 20)) / 255.0;
            const actual: f32 = @bitCast(std.mem.readInt(u32, output[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 1.0 / 32767.0);
        }
    }
    std.debug.print("{s} image loop passed: BC4 images, dynamic SMEM offsets, page crossing and relocation\n", .{@tagName(mode)});
}

fn runHostImportProbe(allocator: std.mem.Allocator, retain: bool) !void {
    const Memory = struct {
        bytes: []u8,
        relocated: bool = false,
        relocated_output: bool = false,
        decline: bool = false,
        publications: usize = 0,
        var active_views: usize = 0;
        fn selfFrom(context: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(context.?));
        }
        fn offset(self: *@This(), address: u64) usize {
            if (address >= 0x40000 and address < 0x50000 and self.relocated_output) return @intCast(address + 0x60000);
            if (address >= 0x10000 and address < 0x20000 and self.relocated) return @intCast(address + 0x70000);
            if (address >= 0x50000 and address < 0x60000) return @intCast(address - 0x40000);
            return @intCast(address);
        }
        fn read(context: ?*anyopaque, address: u64, bytes: []u8) bool {
            const self = selfFrom(context);
            const at = self.offset(address);
            if (at > self.bytes.len or bytes.len > self.bytes.len - at) return false;
            @memcpy(bytes, self.bytes[at..][0..bytes.len]);
            return true;
        }
        fn write(context: ?*anyopaque, address: u64, bytes: []const u8) bool {
            const self = selfFrom(context);
            const at = self.offset(address);
            if (at > self.bytes.len or bytes.len > self.bytes.len - at) return false;
            @memcpy(self.bytes[at..][0..bytes.len], bytes);
            return true;
        }
        fn identity(context: ?*anyopaque, address: u64, size: usize) ?u64 {
            const self = selfFrom(context);
            const at = self.offset(address);
            if (self.decline or at % 4096 != 0 or at > self.bytes.len or size > self.bytes.len - at) return null;
            return at;
        }
        fn acquire(context: ?*anyopaque, address: u64, size: usize, expected: u64) ?vulkan.GuestMemory.HostMapping {
            const self = selfFrom(context);
            const at = identity(context, address, size) orelse return null;
            if (at != expected) return null;
            active_views += 1;
            return .{ .bytes = self.bytes[@intCast(at)..][0..std.mem.alignForward(usize, size, 4096)], .offset = 0, .identity = at, .release = release };
        }
        fn release(_: []u8) void {
            active_views -= 1;
        }
        fn publish(context: ?*anyopaque, _: u64, _: usize) bool {
            selfFrom(context).publications += 1;
            return true;
        }
        fn word(self: *@This(), address: u64, value: u32) void {
            std.mem.writeInt(u32, self.bytes[self.offset(address)..][0..4], value, .little);
        }
    };
    const bytes = try std.heap.page_allocator.alloc(u8, 12 * 1024 * 1024);
    defer std.heap.page_allocator.free(bytes);
    @memset(bytes, 0x5a);
    var guest = Memory{ .bytes = bytes };
    {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_host_import = true, .defer_small_storage_writes = true, .enable_timeline_scheduler = true });
        defer renderer.deinit();
        renderer.retain_clean_storage_buffers = retain;
        renderer.storage_buffer_cache_budget_bytes = 512 * 1024 * 1024;
        try std.testing.expect(renderer.host_import_properties != null);
        _ = renderer.dcbBackend(.{ .context = &guest, .read = Memory.read, .write = Memory.write, .host_source = .{ .context = &guest, .identity = Memory.identity, .acquire = Memory.acquire, .publish = Memory.publish } });
        const code = [_]u32{ vop1(1, 0, 8), 0xe030_1000, 0x8000_0100, 0xbf8c_0f70, 0xe070_1000, 0x8001_0100, 0xbf81_0000 };
        for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), 1);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 9 << 1);
        const userdata = [_]u32{ 0x10000, 4 << 16, 16384, 0, 0x40000, 4 << 16, 16384, 0, 65532 };
        for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        for (0..5) |pass| {
            if (pass == 2) guest.relocated = true;
            const source: u32 = if (pass == 3) 0x50000 else 0x10000;
            const expected = 0x12340000 + @as(u32, @intCast(pass));
            guest.word(source + 65532, expected);
            try state.writeRegister(.shader, compute.userDataBase(), source);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            try renderer.flushPendingGuestWrites();
            try std.testing.expectEqual(expected, std.mem.readInt(u32, bytes[0x4fffc..][0..4], .little));
            for (bytes[0x40000..0x4fffc]) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
            try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_upload_bytes);
            try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_readback_bytes);
        }
        try std.testing.expect(guest.publications >= 5);
        // Different guest aliases of the original source share one import.
        try std.testing.expectEqual(@as(usize, 3), Memory.active_views);
        // Remap a dirty output while its old allocation is still referenced by
        // submitted work. Retiring it must finish the old physical write and
        // leave the replacement pages untouched until their own dispatch.
        guest.word(0x1fffc, 0xabcdef01);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        guest.relocated_output = true;
        _ = try renderer.stageGuestStorageBufferAt(1, 0x40000, 65536);
        try std.testing.expectEqual(@as(u32, 0xabcdef01), std.mem.readInt(u32, bytes[0x4fffc..][0..4], .little));
        for (bytes[0xa0000..0xb0000]) |byte| try std.testing.expectEqual(@as(u8, 0x5a), byte);
        guest.word(0x1fffc, 0xabcdef02);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0xabcdef02), std.mem.readInt(u32, bytes[0xafffc..][0..4], .little));
        try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_upload_bytes);
        try std.testing.expectEqual(@as(u64, 0), renderer.frame_profile.storage_readback_bytes);
        // Declined imports must still use the normal coherent copy path.
        guest.decline = true;
        guest.word(0x10000 + 65532, 0x98765432);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0x98765432), std.mem.readInt(u32, bytes[0xafffc..][0..4], .little));
        try std.testing.expect(renderer.frame_profile.storage_upload_bytes >= 65536);
        guest.decline = false;
        for (0..132) |i| {
            _ = try renderer.stageGuestStorageBufferAt(0, 0x100000 + i * 65536, 65536);
        }
        // Cache pressure can retire idle imports, but buffers retaining a
        // memory object must keep its mapping alive. A full live pool falls
        // back to ordinary staging instead of releasing referenced pages.
        try std.testing.expectEqual(@as(usize, 128), Memory.active_views);
        try std.testing.expectEqual(@as(usize, 128), renderer.imported_allocations.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), Memory.active_views);
    std.debug.print("host import passed: native CPU edits, GPU partial writes, aliasing, VA remap, coherent publication, fallback and retained-view cleanup\n", .{});
}

fn runBufferContentCacheProbe(allocator: std.mem.Allocator, device_budget: usize) !void {
    try runBufferContentCacheSizeProbe(allocator, device_budget, 256);
    try runBufferContentCacheSizeProbe(allocator, device_budget, 4 * 1024 * 1024 + 256);
}

fn runBufferViewCoherenceProbe(allocator: std.mem.Allocator) !void {
    try runBufferViewCoherenceSizeProbe(allocator, 0);
    try runBufferViewCoherenceSizeProbe(allocator, 4 * 1024 * 1024);
    for ([_]usize{ 0, 32 * 1024 * 1024 }) |budget| try runRetainedBufferCapacityProbe(allocator, budget);
}

fn runRetainedBufferCapacityProbe(allocator: std.mem.Allocator, device_budget: usize) !void {
    const source_bytes = 8 * 1024 * 1024;
    const Memory = SizedGuestMemory(source_bytes + 0x10000);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    var renderer = try vulkan.Renderer.init(allocator, .{
        .enable_timeline_scheduler = true,
        .retain_clean_storage_buffers = true,
        .storage_buffer_cache_entries = 512,
        .device_storage_budget_bytes = device_budget,
    });
    defer renderer.deinit();
    _ = renderer.dcbBackend(guest.interface());
    const code = [_]u32{ 0xe030_0000, 0x8002_0000, 0xe070_0000, 0x8003_0000, 0xbf81_0000 };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = Memory.read }, 0x100, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = 16 },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    guest.word(0x10000, 0x1357_9bdf);
    const old = try renderer.stageGuestStorageBufferAt(0, 0x10000, source_bytes);
    _ = try renderer.stageGuestStorageBufferAt(1, 0x2000, 16);
    for (0..510) |i| _ = try renderer.stageGuestStorageBufferAt(2, 0x4000 + i * 16, 4);
    try std.testing.expectEqual(@as(usize, 512), renderer.guest_buffers.items.len);
    renderer.draw_batch_active = true;
    renderer.current_descriptor_slot = 0;
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    const submitted = renderer.submitted_tick;
    renderer.current_descriptor_slot = 1;
    renderer.descriptor_set = renderer.descriptor_sets[1];
    @memset(&renderer.active_storage_buffers, 0);
    guest.word(0x9000, 0x2468_ace0);
    const replacement = try renderer.stageGuestStorageBufferAt(0, 0x9000, 4);
    try std.testing.expect(old.buffer != replacement.buffer);
    try std.testing.expectEqual(submitted, renderer.submitted_tick);
    const entry = for (renderer.guest_buffers.items) |entry| {
        if (entry.guest_address == 0x9000) break entry;
    } else return error.MissingShrunkBacking;
    try std.testing.expectEqual(@as(u64, 4), entry.device_local.size);
    if (entry.host_transfer) |transfer| try std.testing.expectEqual(@as(u64, 4), transfer.size);
    var observed: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(0x2000, &observed);
    try std.testing.expectEqual(@as(u32, 0x1357_9bdf), std.mem.readInt(u32, observed[0..4], .little));
    renderer.draw_batch_active = false;
    renderer.current_descriptor_slot = null;
    renderer.descriptor_set = renderer.descriptor_sets[0];
    @memset(&renderer.active_storage_buffers, 0);
    // Once full, retained mode must evict the oldest eligible range, not
    // whichever hot allocation used the destination descriptor slot first.
    // Rewarm the large source and replace that slot with another small range;
    // cold constants must be discarded before this frequently used source.
    const hot = try renderer.stageGuestStorageBufferAt(0, 0x10000, source_bytes);
    _ = try renderer.stageGuestStorageBufferAt(0, 0x9800, 4);
    const retained_hot = for (renderer.guest_buffers.items) |cached| {
        if (cached.guest_address == 0x10000 and cached.size == source_bytes) break cached;
    } else return error.EvictedHotRetainedBuffer;
    try std.testing.expectEqual(hot.buffer, retained_hot.device_local.handle);
    try expectStorageBufferAccounting(&renderer);
    std.debug.print("retained backing capacity passed: 8 MiB -> 4 bytes, queued old reader preserved, device_budget={d}\n", .{device_budget});
}

fn runBufferViewCoherenceSizeProbe(allocator: std.mem.Allocator, comptime padding: u32) !void {
    const Memory = SizedGuestMemory(padding + 0x30000);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    for ([_]bool{ false, true }) |retain| {
        guest.* = .{};
        var renderer = try vulkan.Renderer.init(allocator, .{
            .enable_timeline_scheduler = true,
            .defer_small_storage_writes = padding == 0,
            .retain_clean_storage_buffers = retain,
        });
        defer renderer.deinit();
        var memory = guest.interface();
        memory.fingerprint = Memory.fingerprint;
        _ = renderer.dcbBackend(memory);
        const source = 0x10000;
        const output = padding + 0x20000;
        const read_code = [_]u32{
            vop1(1, 0, 8),
            0xe030_1000,
            0x8000_0100,
            0xbf8c_0f70,
            0xe070_0000,
            0x8001_0100,
            0xbf81_0000,
        };
        const write_code = [_]u32{
            vop1(1, 0, 8), vop1(1, 1, 9),
            0xe070_1000,   0x8000_0100,
            0xbf81_0000,
        };
        for (read_code, 0..) |word, i| guest.word(0x100 + i * 4, word);
        for (write_code, 0..) |word, i| guest.word(0x400 + i * 4, word);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 10 << 1);
        const userdata = [_]u32{ source, 4 << 16, 32, 0, output, 4 << 16, 1, 0, 0, 0 };
        for (userdata, 0..) |word, i|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
        guest.word(source, 0x0102_0304);
        // Keep both range sizes alive while alternating GPU authorship. A
        // narrower write must reach the wider reader without losing its tail.
        const steps = [_]struct { write: bool, bytes: u32, offset: u32, value: u32 }{
            .{ .write = false, .bytes = 128, .offset = 0, .value = 0x0102_0304 },
            .{ .write = true, .bytes = 64, .offset = 0, .value = 0xdead_beef },
            .{ .write = false, .bytes = 128, .offset = 0, .value = 0xdead_beef },
            .{ .write = true, .bytes = 128, .offset = 96, .value = 0xcafe_f00d },
            .{ .write = false, .bytes = 64, .offset = 0, .value = 0xdead_beef },
            .{ .write = true, .bytes = 64, .offset = 4, .value = 0xaabb_ccdd },
            .{ .write = false, .bytes = 128, .offset = 4, .value = 0xaabb_ccdd },
            .{ .write = false, .bytes = 128, .offset = 96, .value = 0xcafe_f00d },
        };
        for (steps, 0..) |step, index| {
            try state.writeRegister(.shader, compute.programRegisterBase(), if (step.write) 4 else 1);
            try state.writeRegister(.shader, compute.userDataBase() + 2, (padding + step.bytes) / 4);
            try state.writeRegister(.shader, compute.userDataBase() + 8, if (step.offset == 96) padding + step.offset else step.offset);
            try state.writeRegister(.shader, compute.userDataBase() + 9, step.value);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
            if (!step.write) {
                var result: [4]u8 = undefined;
                try renderer.readbackGuestStorageBuffer(output, &result);
                const actual = std.mem.readInt(u32, &result, .little);
                if (actual != step.value)
                    std.debug.print("buffer view padding={d} retain={any} step={d}: expected=0x{x} actual=0x{x}\n", .{ padding, retain, index, step.value, actual });
                try std.testing.expectEqual(step.value, actual);
            }
        }
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0xdead_beef), std.mem.readInt(u32, guest.bytes[source..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xaabb_ccdd), std.mem.readInt(u32, guest.bytes[source + 4 ..][0..4], .little));
        try std.testing.expectEqual(@as(u32, 0xcafe_f00d), std.mem.readInt(u32, guest.bytes[source + padding + 96 ..][0..4], .little));
    }
    std.debug.print("buffer view coherence passed: GPU writes across {d}/{d}-byte views, preserved tail, both cache modes\n", .{ padding + 64, padding + 128 });
}

fn runBufferContentCacheSizeProbe(allocator: std.mem.Allocator, device_budget: usize, comptime size: usize) !void {
    const Memory = SizedGuestMemory(8 * 1024 * 1024);
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    const old_participants = gpu.parallel_copy.guest_copy_pool.participants.load(.acquire);
    defer {
        gpu.parallel_copy.guest_copy_pool.deinit();
        gpu.parallel_copy.guest_copy_pool.participants.store(old_participants, .release);
    }
    var renderer = try vulkan.Renderer.init(allocator, .{ .defer_small_storage_writes = true, .enable_timeline_scheduler = true, .device_storage_budget_bytes = device_budget });
    defer renderer.deinit();
    var memory = guest.interface();
    memory.fingerprint = Memory.fingerprint;
    _ = renderer.dcbBackend(memory);
    const source = 0x10000;
    const output = 0x500000;
    const offset: usize = @min(35000, size - 8);
    const code = [_]u32{
        vop1(1, 0, 8),
        0xe030_1000, 0x8000_0100, // load at v0 from source V#s0
        0xbf8c_0f70,
        0xe070_0000, 0x8001_0100, // store v1 to output V#s4
        0xbf81_0000,
    };
    for (code, 0..) |word, i| guest.word(0x100 + i * 4, word);
    const write_code = [_]u32{
        vop1(1, 0, 8), vop1(1, 1, 255), 0x0bad_f00d,
        0xe070_1000, 0x8000_0100, // GPU overwrites the previously cached source
        0xbf81_0000,
    };
    for (write_code, 0..) |word, i| guest.word(0x400 + i * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 9 << 1);
    const userdata = [_]u32{ source, 4 << 16, size / 4, 0, output, 4 << 16, 1, 0, offset };
    for (userdata, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    guest.word(source + offset, 0x1234_5678);
    var previous_uploads: u64 = 0;
    for (0..5) |pass| {
        gpu.parallel_copy.guest_copy_pool.participants.store(([_]u8{ 1, 4, 2, 4, 1 })[pass], .release);
        if (pass == 2) guest.word(source + offset, 0x8765_4321);
        // A native write outside the texel currently fetched must still
        // invalidate the full buffer; sparse content probes would miss it.
        if (pass == 3) guest.word(source + size - 4, 0xaabb_ccdd);
        if (pass == 4) try state.writeRegister(.shader, compute.userDataBase() + 8, size - 4);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        var result: [4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(output, &result);
        const expected: u32 = if (pass < 2) 0x1234_5678 else if (pass < 4) 0x8765_4321 else 0xaabb_ccdd;
        try std.testing.expectEqual(expected, std.mem.readInt(u32, &result, .little));
        if (pass == 1 or pass == 4) try std.testing.expectEqual(previous_uploads, renderer.buffer_uploads);
        if (pass == 2 or pass == 3) try std.testing.expectEqual(previous_uploads + 1, renderer.buffer_uploads);
        previous_uploads = renderer.buffer_uploads;
    }
    try state.writeRegister(.shader, compute.programRegisterBase(), 4);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    var result: [4]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(output, &result);
    try std.testing.expectEqual(@as(u32, 0x0bad_f00d), std.mem.readInt(u32, &result, .little));
    try renderer.flushPendingGuestWrites();
    // Publication invalidates CPU watches even when the published GPU bytes
    // are bound unchanged. Rearm and compare the entire resident snapshot;
    // equal CPU stores can reuse it, but a racing store must upload new data.
    guest.watch_generation = 1;
    renderer.guest_memory.?.track_gpu_read = Memory.track;
    renderer.guest_memory.?.gpu_generation = Memory.generation;
    const published_uploads = renderer.buffer_uploads;
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expectEqual(published_uploads, renderer.buffer_uploads);
    guest.word(source + size - 4, 0x0bad_f00d);
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expectEqual(published_uploads, renderer.buffer_uploads);
    guest.changed();
    guest.write_after_fingerprint = source + size - 4;
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expect(renderer.buffer_uploads > published_uploads);
    const resident = try allocator.alloc(u8, size);
    defer allocator.free(resident);
    try renderer.readbackGuestStorageBuffer(source, resident);
    try std.testing.expectEqual(@as(u32, 0x1234_abcd), std.mem.readInt(u32, resident[size - 4 ..][0..4], .little));
    renderer.guest_memory.?.track_gpu_read = null;
    renderer.guest_memory.?.gpu_generation = null;
    guest.watch_generation = 0;
    renderer.guest_memory.?.fingerprint = null;
    guest.word(source + size - 4, 0x0102_0304);
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(output, &result);
    try std.testing.expectEqual(@as(u32, 0x0102_0304), std.mem.readInt(u32, &result, .little));
    renderer.guest_memory.?.fingerprint = Memory.fingerprint;
    _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(output, &result);
    try std.testing.expectEqual(@as(u32, 0x0102_0304), std.mem.readInt(u32, &result, .little));
    try renderer.flushPendingGuestWrites();
    // A clean cached input can still have readers queued on the GPU. An
    // unchanged lookup must preserve those commands without another upload;
    // a native change must finish the old readers before replacing their data.
    const queued_code = [_]u32{
        0xe030_0000, 0x8002_0000, // buffer_load_dword v0, s8:s11
        0xe070_0000, 0x8003_0000, // buffer_store_dword v0, s12:s15
        0xbf81_0000,
    };
    for (queued_code, 0..) |word, i| guest.word(0x500 + i * 4, word);
    var analysis = try gpu.shader_analysis.decode(allocator, .{ .context = guest, .read_fn = Memory.read }, 0x500, 16);
    defer analysis.deinit(allocator);
    var module = try analysis.translateSpirv(allocator, .{
        .stage = .compute,
        .local_size = .{ 1, 1, 1 },
        .storage_buffers = &.{
            .{ .resource_sgpr = 8, .descriptor_index = 0, .extent_bytes = size },
            .{ .resource_sgpr = 12, .descriptor_index = 1, .extent_bytes = 16 },
        },
    });
    defer module.deinit(allocator);
    guest.word(source, 0x1122_3344);
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    _ = try renderer.stageGuestStorageBufferAt(1, output, 16);
    renderer.draw_batch_active = true;
    defer renderer.draw_batch_active = false;
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    try std.testing.expect(renderer.open_batch_commands or renderer.pending_command_buffers.items.len != 0);
    // Mirror normal draw/dispatch preparation: use a fresh descriptor set
    // while the preceding set remains referenced by an executable command.
    const next_set = renderer.descriptor_sets[renderer.descriptor_sets.len - 1];
    try std.testing.expect(next_set != renderer.descriptor_set);
    renderer.descriptor_set = next_set;
    const queued_uploads = renderer.buffer_uploads;
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expectEqual(queued_uploads, renderer.buffer_uploads);
    try std.testing.expect(renderer.open_batch_commands or renderer.pending_command_buffers.items.len != 0);
    guest.word(source, 0xaabb_ccdd);
    _ = try renderer.stageGuestStorageBufferAt(0, source, size);
    try std.testing.expectEqual(queued_uploads + 1, renderer.buffer_uploads);
    var queued_result: [16]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(output, &queued_result);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), std.mem.readInt(u32, queued_result[0..4], .little));
    _ = try renderer.stageGuestStorageBufferAt(1, output, 16);
    _ = try renderer.dispatchSpirv(module.words, .{ 1, 1, 1 });
    try renderer.readbackGuestStorageBuffer(output, &queued_result);
    try std.testing.expectEqual(@as(u32, 0xaabb_ccdd), std.mem.readInt(u32, queued_result[0..4], .little));
    std.debug.print("buffer content cache passed ({d} bytes): unchanged reuse, full-range native writes, GPU overwrites, unavailable-fingerprint fallback and queued readers\n", .{size});
}

fn runParallelCopyProbe(allocator: std.mem.Allocator) !void {
    const size = 16 * 1024 * 1024;
    const base = 0x10000;
    const Memory = struct {
        bytes: [base + size]u8 = undefined,
        pool: gpu.parallel_copy.Pool = .{ .participants = .init(4) },
        fn read(context: ?*anyopaque, address: u64, destination: []u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address > self.bytes.len or destination.len > self.bytes.len - address) return false;
            self.pool.copy(destination, self.bytes[@intCast(address)..][0..destination.len]);
            return true;
        }
        fn write(context: ?*anyopaque, address: u64, source: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (address > self.bytes.len or source.len > self.bytes.len - address) return false;
            self.pool.copy(self.bytes[@intCast(address)..][0..source.len], source);
            return true;
        }
    };
    const guest = try allocator.create(Memory);
    defer allocator.destroy(guest);
    guest.* = .{};
    defer guest.pool.deinit();
    @memset(&guest.bytes, 0);
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_small_storage_writes = true });
    defer renderer.deinit();
    _ = renderer.dcbBackend(.{ .context = guest, .read = Memory.read, .write = Memory.write });
    const code = [_]u32{
        vop1(1, 0, 8), vop1(1, 1, 255), 0x1234_5678,
        0xe070_1000, 0x8000_0100, // write one dword inside the large V#s0
        0xbf81_0000,
    };
    for (code, 0..) |word, i| std.mem.writeInt(u32, guest.bytes[0x100 + i * 4 ..][0..4], word, .little);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 9 << 1);
    for ([_]u32{ base, 4 << 16, size / 4, 0 }, 0..) |word, i| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(i)), word);
    for ([_]u8{ 4, 1, 2, 4 }, 0..) |participants, pass| {
        guest.pool.participants.store(participants, .release);
        const bytes = guest.bytes[base..];
        for (bytes, 0..) |*byte, i| byte.* = @truncate(i *% 17 +% (i >> 12) +% pass);
        const offset: u32 = @intCast(if (pass == 3) size - 4 else pass * size / 4);
        try state.writeRegister(.shader, compute.userDataBase() + 8, offset);
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 1, 1, 1 });
        try renderer.flushPendingGuestWrites();
        try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, bytes[offset..][0..4], .little));
        for (bytes, 0..) |byte, i| {
            if (i >= offset and i < offset + 4) continue;
            try std.testing.expectEqual(@as(u8, @truncate(i *% 17 +% (i >> 12) +% pass)), byte);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), guest.pool.worker_count);
    std.debug.print("parallel copy passed: 16 MiB Vulkan uploads/readbacks, 1/2/4 participants, CPU updates and partial GPU writes\n", .{});
}

fn runLargeIndirectImageProbe(allocator: std.mem.Allocator) !void {
    const count = 4352;
    const groups = count + 1;
    var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
    defer renderer.deinit();
    if (!renderer.sampled_image_nonuniform_indexing or renderer.device_info.sampled_image_capacity < count)
        return error.LargeSampledImageTableUnavailable;
    const guest = try allocator.create(SizedGuestMemory(2 * 1024 * 1024));
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    const table = 0x10000;
    const output = 0x40000;
    const textures = 0x80000;
    const code = [_]u32{
        0x9314_a018, // s_mul_i32 s20, s24 (workgroup X), 32
        0xf42c_0004,    20 << 25, // s_buffer_load_dwordx8 s0, V#s8, s20
        vop1(1, 1, 24), vop1(1, 2, 255),
        0x3e80_0000,    vop1(1, 3, 255),
        0x3e80_0000,    0xf09c_010a,
        0x0080_0402,    3,
        0xe070_2000,    0x8003_0401,
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (24 << 1) | (1 << 7));
    var userdata: [24]u32 = @splat(0);
    @memcpy(userdata[8..12], &[_]u32{ table, 32 << 16, count, 0 });
    @memcpy(userdata[12..16], &[_]u32{ output, 4 << 16, groups, 0 });
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for (0..3) |relocation| {
        for (0..count) |index| {
            // A real material table contains 1320 copies of its fallback T#.
            // Keep a long run of exact aliases alongside distinct 2D/3D views.
            const texture = if (relocation == 0) index else if (relocation == 2 and index < 1320) count - 1 else count - index - 1;
            var image = sampledImageDescriptorWords(textures + @as(u32, @intCast(texture)) * 256, 1, 1);
            // A distinct view of the first allocation must still select blue,
            // even though its address word matches another candidate exactly.
            if (texture == count - 1) {
                image = sampledImageDescriptorWords(textures, 1, 1);
                image[3] = (image[3] & ~@as(u32, 7)) | 6;
            } else if (texture % 2 != 0) {
                image[3] = (image[3] & 0x0fff_ffff) | 0xa000_0000;
            }
            for (image, 0..) |word, component| guest.word(table + index * 32 + component * 4, word);
            guest.word(textures + texture * 256, 0xff80_0000 | @as(u32, @intCast(texture % 251 + 1)));
        }
        const result = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ groups, 1, 1 });
        try std.testing.expect(result.spirv_words != 0);
        var pixels: [groups * 4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(output, &pixels);
        for (0..groups) |index| {
            const texture = if (index == count) count else if (relocation == 0) index else if (relocation == 2 and index < 1320) count - 1 else count - index - 1;
            const expected: f32 = if (texture == count) 0 else if (texture == count - 1) 128.0 / 255.0 else @as(f32, @floatFromInt(texture % 251 + 1)) / 255.0;
            const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
        try std.testing.expectEqual(@as(usize, 1), renderer.resident_samplers.items.len);
    }
    // Exercise the independent graphics resource/upload path as well. A flat
    // vertex export selects entry zero at runtime; after relocation this is
    // the blue view of the first allocation, not its ordinary red view.
    const vertex = [_]u32{
        vop1(6, 1, 261),
        vop1(1, 2, 255),
        0x3f80_0000,
        vop2(4, 3, 1, 2),
        vop1(1, 4, 255),
        0x3f40_0000,
        vop2(8, 5, 3, 4),
        vop2(8, 6, 3, 3),
        vop1(1, 7, 255),
        0xbfc0_0000,
        vop2(8, 6, 6, 7),
        vop1(1, 8, 255),
        0x3f40_0000,
        vop2(3, 6, 6, 8),
        vop1(1, 7, 128),
        vop1(1, 8, 242),
        0xf800_021f,
        0x0707_0707,
        0xf800_08cf,
        0x0807_0605,
        0xbf81_0000,
    };
    const fragment = [_]u32{
        0xc802_0002 | (18 << 18), // V_INTERP_MOV P0, ATTR0.x
        vop1(2, 20, 256 + 18), // V_READFIRSTLANE s20, v18
        0x9314_a014,
        0xf42c_0004,
        20 << 25,
        vop1(1, 2, 240),
        vop1(1, 3, 240),
        0xf080_0f0a, // implicit LOD remains valid across both view banks
        0x0080_0402,
        3,
        0xf800_080f,
        0x0706_0504,
        0xbf81_0000,
    };
    for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
    for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
    for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
        try state.writeRegister(.shader, stage.programRegisterBase(), address);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase() + 3, 24 << 1);
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase() + @as(u32, @intCast(index)), word);
    const context = [_][2]u32{
        .{ 0x318, 0x20 },            .{ 0x319, 7 }, .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 },
        .{ 0x31d, 0 },               .{ 0x390, 0 }, .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },
        .{ 0x08e, 0xf },             .{ 0x00c, 0 }, .{ 0x00d, 64 | (64 << 16) }, .{ 0x094, 1 << 31 },
        .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 }, .{ 0x200, 0 },               .{ 0x202, (0xcc << 16) | (1 << 4) },
        .{ 0x204, 0 },               .{ 0x205, 0 }, .{ 0x191, 0x401 },
    };
    for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
    for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index| try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
    if (renderer.last_draw_error) |err| return err;
    try renderer.flushPendingGuestWrites();
    const center = 0x2000 + (32 * 64 + 32) * 4;
    std.debug.print("large sampled fragment center={any}\n", .{guest.bytes[center..][0..4].*});
    try std.testing.expectEqual(@as(u8, 128), guest.bytes[center]);
    std.debug.print("large indirect sampled images passed: compute/fragment lookup, 4352 mixed 2D/3D views, exact aliases, null bounds, relocated table and shared sampler\n", .{});
}

noinline fn runRendererProbe(allocator: std.mem.Allocator, comptime probe: fn (*vulkan.Renderer) anyerror!void) !void {
    const renderer = try allocator.create(vulkan.Renderer);
    defer allocator.destroy(renderer);
    renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true });
    defer renderer.deinit();
    try probe(renderer);
}

noinline fn runGpuStorageDetileProbe(allocator: std.mem.Allocator, gpu_layout: bool) !void {
    const StorageMemory = SizedGuestMemory(8 * 1024 * 1024);
    for ([_]bool{ false, true }) |batch| {
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true });
        defer renderer.deinit();
        const guest = try allocator.create(StorageMemory);
        defer allocator.destroy(guest);
        guest.* = .{};
        guest.watch_generation = 1;
        var memory = guest.interface();
        memory.track_gpu_read = StorageMemory.track;
        memory.gpu_generation = StorageMemory.generation;
        memory.fingerprint = StorageMemory.fingerprint;
        _ = renderer.dcbBackend(memory);
        renderer.draw_batch_active = batch;
        const arm = struct {
            fn arm(context: ?*anyopaque, address: u64) void {
                const fixture: *StorageMemory = @ptrCast(@alignCast(context.?));
                fixture.write_on_generation = @intCast(address);
                fixture.generation_reads_before_write = 1;
            }
        }.arm;
        if (gpu_layout) try renderer.probeGpuStorageDetile(arm) else try renderer.probeCpuStorageTexelHashes(arm);
        std.debug.print("storage coherence passed: gpu_layout={}, batch={}, queued uploads, byte-exact publication, padding races, CPU replacement and baseline retirement\n", .{ gpu_layout, batch });
    }
}

noinline fn runBufferReadbackProbe(allocator: std.mem.Allocator, comptime probe: fn (*vulkan.Renderer, u64) anyerror!void, comptime label: []const u8) !void {
    for ([_]bool{ false, true }) |batch| {
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .device_storage_budget_bytes = 1024 * 1024, .retain_clean_storage_buffers = true });
        defer renderer.deinit();
        var guest = SizedGuestMemory(1024 * 1024){};
        _ = renderer.dcbBackend(guest.interface());
        renderer.draw_batch_active = batch;
        try probe(renderer, 0x1000);
        std.debug.print("{s} buffer readbacks passed: batch={}\n", .{ label, batch });
    }
}

noinline fn runRectangularImageOverwriteProbe(allocator: std.mem.Allocator) !void {
    const saved = gpu.image_write_coverage.rectangular_image_write_coverage;
    defer gpu.image_write_coverage.rectangular_image_write_coverage = saved;
    for ([_]bool{ false, true }) |enabled| for ([_]bool{ false, true }) |batch| {
        gpu.image_write_coverage.rectangular_image_write_coverage = enabled;
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{ .watch_generation = 1 };
        var memory = guest.interface();
        memory.fingerprint = GuestMemory.fingerprint;
        memory.track_gpu_read = GuestMemory.track;
        memory.gpu_generation = GuestMemory.generation;
        const backend = renderer.dcbBackend(memory);
        renderer.draw_batch_active = batch;
        for (0..4) |phase| {
            const aliases = phase & 1 != 0;
            const partial = phase & 2 != 0;
            const source: u32 = @intCast(0x10000 + phase * 0x2000);
            const destination = if (aliases) source else source + 0x1000;
            const program: u32 = @intCast(0x1000 + phase * 0x100);
            // Workgroup X/Y enter s20/s21, local X/Y enter v0/v1.
            // A sampled read makes the alias guard observable: its source
            // must survive even though every output coordinate is covered.
            const code = [_]u32{
                0xd746_0002,     20 | (131 << 9) | (256 << 18),
                0xd746_0003,     21 | (131 << 9) | (257 << 18),
                vop1(1, 4, 128), vop1(1, 5, 128),
                0xf09c_0f08, 0x0080_0804, // sample_lz v8:v11, v4:v5, T#s0, S#s16
                0xf020_0f08, 0x0002_0802, // store v8:v11, v2:v3, T#s8
                0xbf81_0000,
            };
            for (code, 0..) |word, i| guest.word(program + i * 4, word);
            var initial: [4096]u8 = @splat(0xa5);
            try std.testing.expect(memory.write(memory.context, source, &initial));
            try std.testing.expect(memory.write(memory.context, destination, &initial));
            const color = [_]u8{ 17, 51, 85, 255 };
            try std.testing.expect(memory.write(memory.context, source, &color));
            var state = gpu.State{};
            const compute = gpu.resources.ShaderStage.compute;
            try state.writeRegister(.shader, compute.programRegisterBase(), program >> 8);
            try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
            try state.writeRegister(.shader, 0x213, (20 << 1) | (1 << 7) | (1 << 8) | (1 << 11));
            try state.writeRegister(.shader, 0x207, 8);
            try state.writeRegister(.shader, 0x208, 8);
            try state.writeRegister(.shader, 0x209, 1);
            const descriptors = [_][8]u32{ sampledImageDescriptorWords(source, 23, 15), sampledImageDescriptorWords(destination, 23, 15) };
            for (descriptors, 0..) |descriptor, index| for (descriptor, 0..) |word, component| {
                try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index * 8 + component)), word);
            };
            for (0..4) |component| try state.writeRegister(.shader, compute.userDataBase() + 16 + @as(u32, @intCast(component)), 0);
            const before = renderer.storage_initial_uploads_avoided;
            var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
            _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), if (partial) @as(u32, 2) else 3, 2, 1, 0x41 });
            if (renderer.last_dispatch_error) |err| return err;
            try std.testing.expectEqual(before + @as(u64, if (enabled and !aliases and !partial) 1 else 0), renderer.storage_initial_uploads_avoided);
            try renderer.flushPendingGuestWrites();
            try std.testing.expect(memory.read(memory.context, destination, &initial));
            for (0..15) |y| for (0..64) |x| {
                const written = x < (if (partial) @as(usize, 16) else 23);
                const expected = if (written) color else [_]u8{0xa5} ** 4;
                try std.testing.expectEqualSlices(u8, &expected, initial[y * 256 + x * 4 ..][0..4]);
            };
        }
        std.debug.print("rectangular image overwrite passed: enabled={} batch={}, sampled input aliases, partial dispatch, full coverage and row padding\n", .{ enabled, batch });
    };
}

noinline fn runFullImageOverwriteProbe(allocator: std.mem.Allocator) !void {
    const Memory = SizedGuestMemory(1024 * 1024);
    const original_lean = vulkan.backend.lean_storage_overwrite_baselines;
    defer vulkan.backend.lean_storage_overwrite_baselines = original_lean;
    const original_digest = vulkan.backend.digest_storage_overwrite_baseline;
    defer vulkan.backend.digest_storage_overwrite_baseline = original_digest;
    const original_direct = vulkan.backend.direct_storage_overwrite_digest;
    defer vulkan.backend.direct_storage_overwrite_digest = original_direct;
    for ([_]bool{ false, true }) |lean| {
        vulkan.backend.lean_storage_overwrite_baselines = lean;
        for ([_]bool{ false, true }) |batch| {
            for (0..4) |tracking| {
                for ([_]bool{ false, true }) |digest| {
                    for ([_]bool{ false, true }) |direct| {
                        const renderer = try allocator.create(vulkan.Renderer);
                        defer allocator.destroy(renderer);
                        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true });
                        defer renderer.deinit();
                        var guest = Memory{};
                        var memory = guest.interface();
                        if (tracking != 0) memory.fingerprint = Memory.fingerprint;
                        if (tracking == 3) memory.fingerprint = struct {
                            fn decline(_: ?*anyopaque, _: u64, _: usize) ?u64 {
                                return null;
                            }
                        }.decline;
                        if (tracking == 2) {
                            guest.watch_generation = 1;
                            memory.track_gpu_read = Memory.track;
                            memory.gpu_generation = Memory.generation;
                            memory.fingerprint = Memory.fingerprint;
                        }
                        _ = renderer.dcbBackend(memory);
                        renderer.draw_batch_active = batch;
                        vulkan.backend.digest_storage_overwrite_baseline = digest;
                        vulkan.backend.direct_storage_overwrite_digest = direct;
                        try renderer.probeFullImageOverwrite(0x1000);
                        std.debug.print("full image overwrite passed: batch={} tracking={d} digest={} direct={} lean={}\n", .{ batch, tracking, digest, direct, lean });
                    }
                }
            }
        }
    }
}

noinline fn runColorStorageLayoutProbe(allocator: std.mem.Allocator) !void {
    const LayoutMemory = SizedGuestMemory(1024 * 1024);
    for ([_]bool{ false, true }) |batch| {
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .defer_internal_releases = true });
        defer renderer.deinit();
        var guest = LayoutMemory{};
        guest.watch_generation = 1;
        var memory = guest.interface();
        memory.track_gpu_read = LayoutMemory.track;
        memory.gpu_generation = LayoutMemory.generation;
        memory.fingerprint = LayoutMemory.fingerprint;
        _ = renderer.dcbBackend(memory);
        // These transfers use their own descriptor sets. Also exercise an
        // open batch without an intervening submission between conversions.
        renderer.draw_batch_active = batch;
        try renderer.probeColorStorageLayout();
        std.debug.print("color/storage layout batch={} passed\n", .{batch});
    }
}

noinline fn runStorageLayoutConversionProbe(allocator: std.mem.Allocator) !void {
    const LayoutMemory = SizedGuestMemory(1024 * 1024);
    for ([_]bool{ false, true }) |batch| {
        const renderer = try allocator.create(vulkan.Renderer);
        defer allocator.destroy(renderer);
        renderer.* = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = true, .defer_internal_releases = true });
        defer renderer.deinit();
        var guest = LayoutMemory{};
        guest.watch_generation = 1;
        var memory = guest.interface();
        memory.track_gpu_read = LayoutMemory.track;
        memory.gpu_generation = LayoutMemory.generation;
        memory.fingerprint = LayoutMemory.fingerprint;
        _ = renderer.dcbBackend(memory);
        renderer.draw_batch_active = batch;
        try renderer.probeStorageLayoutConversion();
        std.debug.print("storage layout conversion batch={} passed\n", .{batch});
    }
}

noinline fn runStorageSrgbProbe(allocator: std.mem.Allocator) !void {
    const renderer = try allocator.create(vulkan.Renderer);
    defer allocator.destroy(renderer);
    renderer.* = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const backend = renderer.dcbBackend(guest.interface());
    try runStorageImageCopyKernel(allocator, renderer, &guest, backend);
}

fn runQueuedDetileProbe(allocator: std.mem.Allocator) !void {
    const count = 70; // exceed the detile descriptor pool before readback
    const texture_stride = 512 * 1024;
    const textures = 0x100000;
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
    defer renderer.deinit();
    const guest = try allocator.create(SizedGuestMemory(textures + count * texture_stride));
    defer allocator.destroy(guest);
    @memset(&guest.bytes, 0);
    const backend = renderer.dcbBackend(guest.interface());
    const code = [_]u32{
        0x9314_a018, // s20 = workgroup X * 32
        0xf42c_0004,    20 << 25, // s[0:7] = table[s20]
        vop1(1, 1, 24), vop1(1, 2, 255),
        0x3e80_0000,    vop1(1, 3, 255),
        0x3e80_0000,    0xf09c_010a,
        0x0080_0402,    3,
        0xe070_2000,    0x8003_0401,
        0xbf81_0000,
    };
    for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 1);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (24 << 1) | (1 << 7));
    var userdata: [24]u32 = @splat(0);
    @memcpy(userdata[8..12], &[_]u32{ 0x10000, 32 << 16, count, 0 });
    @memcpy(userdata[12..16], &[_]u32{ 0x20000, 4 << 16, count + 1, 0 });
    for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for (0..18) |round| {
        // Compare both shaders with host/device input and direct/CPU outputs.
        const single_level = round >= 12;
        const mode: gpu.resources.TileMode = if (single_level) (if (round % 2 == 0) .render_target else .depth) else .standard_4kb;
        const last_level: u32 = if (single_level) 0 else 3;
        renderer.specialize_detile = round >= 6;
        renderer.device_detile_sources = round % 6 >= 3;
        renderer.direct_detile_uploads = round % 3 != 2;
        const base_level: u32 = if (!single_level and round % 3 == 1) 1 else 0;
        for (0..count) |index| {
            const address: u32 = @intCast(textures + index * texture_stride);
            var image = sampledImageDescriptorWords(address, 256, 256);
            image[3] |= (base_level << 12) | (last_level << 16) | (@as(u32, @intFromEnum(mode)) << 20);
            image[5] = last_level << 4;
            for (image, 0..) |word, component| guest.word(0x10000 + index * 32 + component * 4, word);
            const texture = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
            try std.testing.expect(texture.required_source_bytes <= texture_stride);
            for (0..last_level + 1) |level| {
                const view = try texture.subresource(@intCast(level), 0, 1);
                const value: u32 = @intCast(1 + index + level * 40 + (round % 6) * 7);
                for (0..view.height) |y| for (0..view.width) |x| {
                    const at = address + @as(usize, @intCast(try view.sourceByteOffset(@intCast(x), @intCast(y), 0, 0)));
                    guest.word(at, 0xff00_0000 | value);
                };
            }
        }
        // Publish CPU updates between submissions. This standalone probe has
        // no presentation boundary to expire the per-frame content probes.
        const authored = try allocator.dupe(u8, guest.bytes[textures..]);
        defer allocator.free(authored);
        try std.testing.expect(backend.vtable.write(backend.context, textures, authored));
        const before = renderer.direct_detile_upload_count;
        const started = gpu.frame_timing.timestampNs();
        _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ count + 1, 1, 1 });
        var pixels: [(count + 1) * 4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x20000, &pixels);
        std.debug.print("queued detile round={d} specialized={any} device_source={any} direct={any} elapsed_us={d}\n", .{ round, renderer.specialize_detile, renderer.device_detile_sources, renderer.direct_detile_uploads, gpu.frame_timing.elapsedNs(started) / 1000 });
        for (0..count + 1) |index| {
            const expected: f32 = if (index == count) 0 else @as(f32, @floatFromInt(1 + index + base_level * 40 + (round % 6) * 7)) / 255.0;
            const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
        try std.testing.expectEqual(before + @as(u64, if (round % 3 == 2) 0 else count), renderer.direct_detile_upload_count);
    }
    std.debug.print("queued detile uploads passed: 70 distinct textures, descriptor reuse, four mip levels, rebased views, single-level R_X/Z_X, updates, OOB and CPU-path agreement\n", .{});
}

fn runIndirectImageProbe(allocator: std.mem.Allocator) !void {
    for (0..10) |case_index| {
        var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
        defer renderer.deinit();
        if (!renderer.sampled_image_nonuniform_indexing) return error.NonuniformSampledImagesUnavailable;
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const wrapping = case_index == 1;
        const guarded = case_index == 2 or case_index == 4 or case_index == 5;
        const compact = case_index >= 8;
        const wide = case_index == 3 or case_index == 9;
        const material_constants = case_index == 6;
        const mixed_views = case_index == 7;
        const offset_register: u32 = if (case_index == 4 or case_index == 5) 106 + @as(u32, @intCast(case_index - 4)) else 20;
        if (wide and renderer.device_info.sampled_image_capacity < 128) {
            std.debug.print("128-texture case unavailable: device capacity={d}\n", .{renderer.device_info.sampled_image_capacity});
            continue;
        }
        const stride: u32 = if (material_constants) 388 else if (guarded) 368 else if (wrapping) 48 else 32;
        const table: u32 = 0x11000 + @as(u32, @intCast(case_index)) * 0x1000;
        const output: u32 = 0x10000 + @as(u32, @intCast(case_index)) * 0x100;
        const code = [_]u32{
            0x8014_ff18,                               if (wrapping) 0xaaaa_aaab else 0, // workgroup X + wrapping selector
            if (guarded) 0xd761_0012 else 0xbf80_0000,
            if (guarded) 20 | (132 << 9) else 0xbf80_0000, // spill index into v18 lane 4
            if (guarded) 0xb614_0005 else 0xbf80_0000, // s_cmp_ge_u32 s20, 5
            if (guarded) 0xbf85_0012 else 0xbf80_0000, // reject large indices before multiplication
            if (guarded) 0xd760_0014 else 0xbf80_0000,
            if (guarded) (256 + 18) | (132 << 9) else 0xbf80_0000,
            0x9300_ff14 | (offset_register << 16), stride, // s_mul_i32 SOFFSET, s20, stride
            if (case_index == 5) 0x816a_ff6b else 0xbf80_0000, // low-half address arithmetic preserves the high-half table offset
            if (case_index == 5) 0x118 else 0xbf80_0000,
            0xf42c_0004, offset_register << 25, // s_buffer_load_dwordx8 s0, V#s8, SOFFSET
            vop1(1, 1, 24), // preserve workgroup index for output
            vop1(1, 2, 255),
            0x3e80_0000,
            vop1(1, 3, 255),
            0x3e80_0000,
            if (mixed_views) vop1(1, 4, 255) else 0xbf80_0000,
            if (mixed_views) 0x3f40_0000 else 0xbf80_0000,
            if (mixed_views) 0xf09c_0112 else if (compact) 0xf09c_810a else 0xf09c_010a,
            if (mixed_views) 0x0080_0202 else if (compact) 0x0081_0402 else 0x0080_0402,
            if (mixed_views) 0x0403 else 3, // overlapping destination checks coordinate preservation across view banks
            0xe070_2000,
            if (mixed_views) 0x8003_0201 else 0x8003_0401,
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + case_index * 0x100 + index * 4, word);
        if (guarded) {
            // These are real descriptors in another material field. Full
            // 32-bit residue enumeration exceeds the image limit; the proven
            // guard must retain only the selected field of reachable records.
            for (0..70) |index| {
                const decoy = sampledImageDescriptorWords(0xa000 + @as(u32, @intCast(index)) * 256, 4, 4);
                for (decoy, 0..) |word, component| guest.word(table + index * stride + 32 + component * 4, word);
            }
        }
        if (material_constants) {
            // The unbounded product visits every word-aligned table window.
            // Material floats can resemble 1D-array/cube T#s, but their
            // reserved dimension bit or channel selectors make them invalid.
            const constants = [_][8]u32{
                .{ 0x40a0_0000, 0x4120_0000, 0x4120_0000, 0xc110_0000, 0, 0, 0, 0x3f80_0000 },
                .{ 0x100, 56 << 20, 0, 0xb000_0fae, 0, 0, 0, 0 },
            };
            for (constants, 0..) |words, record| for (words, 0..) |word, component|
                guest.word(table + record * stride + 160 + component * 4, word);
        }
        const ordinary_addresses = [_]u32{ 0x8000, 0x9000, 0x8000 };
        // A linear guest row has 256-byte alignment. One texel per image
        // keeps the wide fixture's adjacent 256-byte allocations disjoint.
        const extent: u32 = if (wide) 1 else 4;
        for (0..if (wide) @as(usize, 128) else 3) |index| {
            const address = if (wide) 0x8000 + @as(u32, @intCast(index)) * 256 else ordinary_addresses[index];
            var image = sampledImageDescriptorWords(address, extent, extent);
            if (mixed_views and index == 1) {
                image[3] = (image[3] & 0x0fff_ffff) | 0xa000_0000;
                image[4] = 1; // two volume slices; v4 selects the second
            }
            if (!wide and index == 2) image[3] = (image[3] & ~@as(u32, 7)) | 6; // same allocation, blue in red channel
            if (compact) {
                // One coalesced eight-word load carries four unrelated words
                // followed by a compact T#. Adjacent s8:s11 hold the V# and
                // must not participate in the GPU's texture lookup key.
                for (image[0..4], 0..) |word, component| guest.word(table + index * stride + 16 + component * 4, word);
                guest.word(table + index * stride, 146);
            } else for (image, 0..) |word, component| guest.word(table + (if (wrapping) @as(usize, 16) else 0) + index * stride + component * 4, word);
            const layout = try gpu.TextureLayout.fromImage(try gpu.resources.decodeImageDescriptor(&image));
            const surface = try layout.base();
            for (0..if (mixed_views and index == 1) @as(usize, 2) else 1) |z| for (0..extent) |y| for (0..extent) |x| {
                const pixel = address + @as(usize, @intCast(try surface.sourceByteOffset(@intCast(x), @intCast(y), @intCast(z), 0)));
                guest.word(pixel, if (mixed_views and index == 1 and z == 0) 0xff00_00aa else if (wide) 0xff00_0000 | @as(u32, @intCast(index + 1)) else if (index != 1) 0xff80_00ff else 0xff00_0040);
            };
        }
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), @intCast(case_index + 1));
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, (24 << 1) | (1 << 7));
        var userdata: [24]u32 = @splat(0);
        const groups: u32 = if (wide) 129 else 5;
        @memcpy(userdata[8..12], &[_]u32{ table, stride << 16, if (wide) 128 else if (guarded) 70 else 4, 0 });
        @memcpy(userdata[12..16], &[_]u32{ output, 4 << 16, groups, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        const result = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ groups, 1, 1 });
        try std.testing.expect(result.spirv_words != 0);
        var pixels: [129 * 4]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(output, pixels[0 .. groups * 4]);
        const ordinary_expected = [_]f32{ 1, 64.0 / 255.0, 128.0 / 255.0, 0, 0 };
        for (0..groups) |index| {
            const expected: f32 = if (wide) (if (index < 128) @as(f32, @floatFromInt(index + 1)) / 255.0 else 0) else ordinary_expected[index];
            const actual: f32 = @bitCast(std.mem.readInt(u32, pixels[index * 4 ..][0..4], .little));
            try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
        }
        if (case_index == 0) {
            @memset(guest.bytes[table..][0 .. 4 * stride], 0);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ groups, 1, 1 });
            try renderer.readbackGuestStorageBuffer(output, pixels[0 .. groups * 4]);
            try std.testing.expect(std.mem.allEqual(u8, pixels[0 .. groups * 4], 0));
            // A malformed nonzero T# is not proof that the resource is unbound.
            guest.word(table, 0xdead);
            try std.testing.expectError(error.UnsupportedSampledImage, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ groups, 1, 1 }));
        }
    }
    try runMaskedPointerImageProbe(allocator);
    std.debug.print("indirect sampled images passed: runtime selection, aliases, bounds, wrapping, guarded SGPR/VCC offsets, 128 textures and mixed 2D/3D views\n", .{});
}

fn runMaskedPointerImageProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |spill| {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        const store = mubuf(0x1c, 0, 4, 1, 12);
        const code = [_]u32{
            vop1(1, 1, 20), // preserve workgroup ID for output
            0x8f18_8214, // byte offset = workgroup * 4
            0xf420_0602,                             24 << 25, // scalar index from V#s4
            if (spill) 0xd761_0027 else 0xbf80_0000,
            if (spill) 24 | (136 << 9) else 0xbf80_0000, // save index in v39 lane8
            if (spill) 0xbe98_03ff else 0xbf80_0000,
            if (spill) 0xffff_ffff else 0xbf80_0000, // borrow s24
            if (spill) 0xd760_0018 else 0xbf80_0000,
            if (spill) 295 | (136 << 9) else 0xbf80_0000, // restore index
            0x9318_ff18, 816, // material record offset
            0xf42c_0404, (24 << 25) | 136, // shared sampler s16:s19 in a coalesced material load
            0xf424_0604, (24 << 25) | 556, // two material words, first holds texture selector
            0x876a_ff18, 255, // VCC_LO = selector & 255
            0x8f6a_856a, // byte offset = VCC_LO << 5
            0xf40c_0600,     (106 << 25) | 544, // full T#s24 from pointer SRT
            vop1(1, 2, 255), 0x3e80_0000,
            vop1(1, 3, 255), 0x3e80_0000,
            0xf09c_010a,     0x0086_0402,
            3,               store[0],
            store[1],        0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(0x100 + index * 4, word);
        for (0..2) |index| {
            const address: u32 = 0x8000 + @as(u32, @intCast(index)) * 0x1000;
            const image = sampledImageDescriptorWords(address, 1, 1);
            for (image, 0..) |word, component| guest.word(0x2000 + 544 + index * 32 + component * 4, word);
            guest.word(address, if (index == 0) 0xff00_00ff else 0xff00_0040);
        }
        // The root contains exactly two T#s. Later bytes are unrelated data,
        // so enumerating all 256 values of the mask must not be necessary.
        guest.word(0x2000 + 544 + 64, 0xdead_beef);
        var state = gpu.State{};
        try state.writeRegister(.shader, 0x20c, 1);
        try state.writeRegister(.shader, 0x20d, 0);
        try state.writeRegister(.shader, 0x213, (20 << 1) | (1 << 7));
        var userdata: [20]u32 = @splat(0);
        userdata[0] = 0x2000;
        @memcpy(userdata[4..8], &[_]u32{ 0x3000, 4 << 16, 4, 0 });
        @memcpy(userdata[8..12], &[_]u32{ 0x4000, 816 << 16, 2, 0 });
        @memcpy(userdata[12..16], &[_]u32{ 0x10000, 4 << 16, 6, 0 });
        for (userdata, 0..) |word, index| try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        for (0..2) |round| {
            for ([_]u32{ 0, 1, 0, 1 }, 0..) |value, index| guest.word(0x3000 + index * 4, value);
            if (round != 0) guest.word(0x3000 + 12, 0);
            guest.word(0x4000 + 556, if (round == 0) 0x3f80_0000 else 0xabcd_ef01);
            guest.word(0x4000 + 816 + 556, if (round == 0) 0xabcd_ef01 else 0x3f80_0000);
            _ = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 6, 1, 1 });
            var output: [24]u8 = undefined;
            try renderer.readbackGuestStorageBuffer(0x10000, &output);
            for (0..6) |group| {
                const record: usize = if (group >= 4 or (round != 0 and group == 3)) 0 else group % 2;
                const expected: f32 = if (record == round) 1 else 64.0 / 255.0;
                const actual: f32 = @bitCast(std.mem.readInt(u32, output[group * 4 ..][0..4], .little));
                try std.testing.expectApproxEqAbs(expected, actual, 0.00001);
            }
        }
        guest.word(0x4000 + 816 + 136, 0x400);
        try std.testing.expectError(error.UnsupportedSampledImage, renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 6, 1, 1 }));
        std.debug.print("masked pointer images passed: spill={}, indexed materials, VCC mask, bounded SRT, OOB and refreshed indices\n", .{spill});
    }
}

fn runGraphicsDescriptorReuseProbe(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |update_after_bind| for (0..7) |case_index| {
        const array_first = case_index == 1;
        const query_lod = case_index == 2 or case_index == 3;
        const null_first = case_index == 4 or case_index == 6;
        const null_second = case_index >= 5;
        var renderer = try vulkan.Renderer.init(allocator, .{ .sampled_update_after_bind = update_after_bind, .enable_validation = true });
        defer renderer.deinit();
        if (case_index >= 4) renderer.sampled_image_nonuniform_indexing = false;
        var guest = GuestMemory{};
        const vertex = [_]u32{
            vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
            vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
            vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
            0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
            0xf800_08cf,     0x0807_0605,      0xbf81_0000,
        };
        const sample_fragment = [_]u32{
            0xf40c_0006,     125 << 25, // T#s0 from pointer s12:s13
            vop1(1, 0, 240), vop1(1, 1, 240),
            vop1(1, 2, 128), if (array_first) 0xf09c_0f28 else 0xf09c_0f08,
            0x0040_0400,
            0xf40c_0006, (125 << 25) | 32, // same SGPRs, different 2D image
            0xbfa1_0001, // s_clause 1: both gathers use the new descriptor
            0xf11c_0408, 0x0040_0800, // gather blue into v8:v11
            0xf11c_0408,      0x0040_0c00, // same descriptor, another instruction
            vop1(1, 15, 242), 0xf800_080f,
            0x0f0c_0504,      0xbf81_0000,
        };
        // A query-only shader needs its own texture binding. UV gradients over
        // a 64-pixel target and a 4-texel image give unclamped LOD -4; dmask=2
        // packs that second query component into the first destination VGPR.
        const lod_fragment = [_]u32{
            0xf40c_0006,                                       125 << 25,
            0xc801_0000,                                       0xc805_0100,
            if (case_index == 2) 0xf180_0208 else 0xf180_0308, 0x0040_0400,
            vop1(1, 8, 255),                                   0xbe80_0000,
            vop2(8, 9, if (case_index == 2) 4 else 5, 8),      vop1(1, 10, 128),
            vop1(1, 15, 242),                                  0xf800_080f,
            if (case_index == 2) 0x0f0a_0a09 else 0x0f0a_0409, 0xbf81_0000,
        };
        const fragment: []const u32 = if (query_lod) &lod_fragment else &sample_fragment;
        for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
        for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
        const extent: u32 = if (query_lod) 4 else 1;
        var first: [8]u32 = if (null_first) @splat(0) else sampledImageDescriptorWords(0x10000, extent, extent);
        if (array_first) first[3] = (first[3] & 0x0fff_ffff) | (13 << 28);
        const second: [8]u32 = if (null_second) @splat(0) else sampledImageDescriptorWords(0x11000, 1, 1);
        for (first, 0..) |word, index| guest.word(0x18000 + index * 4, word);
        for (second, 0..) |word, index| guest.word(0x18020 + index * 4, word);
        guest.word(0x10000, 0xff00_00ff);
        guest.word(0x11000, 0xffff_0000);
        var state = gpu.State{};
        for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
            try state.writeRegister(.shader, stage.programRegisterBase(), address);
            try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
        }
        const pixel = gpu.resources.ShaderStage.pixel;
        try state.writeRegister(.shader, pixel.userDataBase() - 1, 14 << 1);
        for ([_]u32{ 0, 0, 0, 0, 0x18000, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, pixel.userDataBase() + 8 + @as(u32, @intCast(index)), word);
        const context = [_][2]u32{
            .{ 0x318, 0x20 },                    .{ 0x319, 7 },               .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
            .{ 0x390, 0 },                       .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 0xf },     .{ 0x00c, 0 },
            .{ 0x00d, 64 | (64 << 16) },         .{ 0x094, 1 << 31 },         .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
            .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },               .{ 0x205, 0 },
        };
        for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
        for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index|
            try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
        if (renderer.last_draw_error) |err| return err;
        try renderer.flushPendingGuestWrites();
        const center = 0x2000 + (32 * 64 + 32) * 4;
        const expected_color: u32 = 0xff00_0000 | (if (null_first) @as(u32, 0) else 0xff) | (if (query_lod or null_second) @as(u32, 0) else 0xff0000);
        try std.testing.expectEqual(expected_color, std.mem.readInt(u32, guest.bytes[center..][0..4], .little));
        const expected_images: u64 = @intFromBool(!null_first) + @as(u64, @intFromBool(!query_lod and !null_second));
        try std.testing.expectEqual(expected_images, renderer.texture_cache_misses);
    };
    std.debug.print("graphics descriptor reuse passed: 2D/array sample followed by 2D gather, distinct images, repeated physical binding, query-only LOD masks and uniform null sample/gather without nonuniform indexing\n", .{});
}

fn runSparsePointerFragmentProbe(allocator: std.mem.Allocator, flat_reads: bool) !void {
    for ([_]bool{ false, true }) |dynamic_sampler| {
        if (flat_reads and dynamic_sampler) continue;
        for ([_]bool{ false, true }) |wide| {
            for (0..@as(usize, if (dynamic_sampler) 8 else if (flat_reads) 6 else 5)) |selection| {
                var renderer = try vulkan.Renderer.init(allocator, .{ .trace_resource_failures = true });
                defer renderer.deinit();
                var guest = GuestMemory{};
                const vertex = [_]u32{
                    vop1(6, 1, 261), vop1(1, 2, 255),  0x3f80_0000,      vop2(4, 3, 1, 2),
                    vop1(1, 4, 255), 0x3f40_0000,      vop2(8, 5, 3, 4), vop2(8, 6, 3, 3),
                    vop1(1, 7, 255), 0xbfc0_0000,      vop2(8, 6, 6, 7), vop1(1, 8, 255),
                    0x3f40_0000,     vop2(3, 6, 6, 8), vop1(1, 7, 128),  vop1(1, 8, 242),
                    0xf800_08cf,     0x0807_0605,      0xbf81_0000,
                };
                const pointer_load = mubuf(0x0d, 0, 20, 0, 20);
                const records: u32 = if (wide) 256 else 4;
                const valid_records: u32 = if (wide) 128 else 2;
                const selected: u32 = if (flat_reads) 0 else switch (selection) {
                    0 => 0,
                    1 => 1,
                    2 => records - 2,
                    3, 4 => records - 1,
                    7 => 1,
                    else => 0,
                };
                const inactive = if (flat_reads) selection == 3 else selection == 4 or selection == 6;
                const fragment = [_]u32{
                    vop1(1, 0, 128), pointer_load[0], pointer_load[1],
                    vop1(2, 12, 276), vop1(2, 13, 277), // correlated pointer words from one vector fetch
                    vop1(1, 30, 16),  vop1(2, 24, 286),
                    0x8718_ff18, records - 1, // bound the material index
                    0x931a_ff18, 32,
                    0xf40c_0006,                                                                                                                  26 << 25, // T#s0 from pointer s12:s13 plus s26
                    // A two-record S# table, with possible out-of-bounds selectors.
                    if (dynamic_sampler) vop1(1, 31, 17) else 0xbf80_0000,                                                                        if (dynamic_sampler) vop1(2, 26, 287) else 0xbf80_0000,
                    if (dynamic_sampler) sop2(0x0e, 26, 26, 131) else 0xbf80_0000,                                                                if (dynamic_sampler) sop2(0x26, 26, 26, 160) else 0xbf80_0000,
                    if (dynamic_sampler) 0xf428_020a else 0xbf80_0000,                                                                            if (dynamic_sampler) (26 << 25) | 16 else 0xbf80_0000,
                    vop1(1, 0, 240),                                                                                                              vop1(1, 1, 240),
                    vop1(1, 2, 240),                                                                                                              vop1(1, 4, 128),
                    vop1(1, 5, 128),                                                                                                              vop1(1, 6, 128),
                    if (inactive) sop1(4, 126, 128) else 0xbf80_0000,                                                                             0xf09c_0f08,
                    0x0040_0400,                                                                                                                  if (inactive) sop1(4, 126, 193) else 0xbf80_0000,
                    // FLAT and pointer-form SMEM use the same captured page.
                    // An unrelated mapped guest address must still fault if
                    // it is absent from that bounded shader snapshot.
                    if (flat_reads) vop1(1, 8, if (selection == 2 or selection == 3 or selection == 5) 255 else 276) else 0xbf80_0000,            if (flat_reads and selection == 5) 0x19000 else if (flat_reads and (selection == 2 or selection == 3)) 0x40000 else 0xbf80_0000,
                    if (flat_reads) vop1(1, 9, 277) else 0xbf80_0000,                                                                             if (flat_reads and inactive) sop1(4, 126, 128) else 0xbf80_0000,
                    if (flat_reads) 0xdc30_8000 | @as(u32, if (selection == 5) 0xffd else if (selection == 4) 0x701 else 0x700) else 0xbf80_0000, if (flat_reads) 0x047d_0008 else 0xbf80_0000,
                    if (flat_reads and inactive) sop1(4, 126, 193) else 0xbf80_0000,                                                              if (flat_reads) vop1(1, 5, 128) else 0xbf80_0000,
                    if (flat_reads) vop1(1, 6, 128) else 0xbf80_0000,                                                                             vop1(1, 7, 242),
                    0xf800_080f,                                                                                                                  0x0706_0504,
                    0xbf81_0000,
                };
                for (vertex, 0..) |word, index| guest.word(0x700 + index * 4, word);
                for (fragment, 0..) |word, index| guest.word(0x900 + index * 4, word);
                for (0..2) |record| {
                    guest.word(0x6000 + record * 32, 0x18000);
                    for ([_]u32{ 0x600, 0xfff000, 0xaf00000, 0 }, 0..) |word, component|
                        guest.word(0x6010 + record * 32 + component * 4, word);
                }
                for (0..valid_records) |index| {
                    const address: u32 = 0x8000 + @as(u32, @intCast(index)) * 256;
                    var image = sampledImageDescriptorWords(address, 1, 1);
                    if (index == 1) image[3] = (image[3] & 0x0fff_ffff) | 0xa000_0000; // a second view bank
                    for (image, 0..) |word, component| guest.word(0x18000 + index * 32 + component * 4, word);
                    guest.word(address, if (index == 1) 0xffff_0000 else 0xff00_00ff);
                }
                guest.word(0x18000 + (records - 1) * 32, 0xdead_beef); // unused unless selected explicitly
                if (flat_reads) {
                    // Replace a complete unused descriptor record with data,
                    // so its remaining words cannot describe a false image.
                    for (0..8) |word| guest.word(0x18700 + word * 4, 0);
                    guest.word(0x18700 + @as(usize, if (selection == 4) 1 else 0), @bitCast(@as(f32, if (selection == 1) 1 else if (selection == 4) 0.25 else 0.5)));
                    if (selection == 5) {
                        // An unaligned word spans adjacent captured pages.
                        // The narrow table captures only the first page, so
                        // the same access must still report a missing read.
                        for (0..16) |word| guest.word(0x18fe0 + word * 4, 0);
                        guest.word(0x18ffd, @bitCast(@as(f32, 0.25)));
                    }
                }
                var state = gpu.State{};
                for ([_]gpu.resources.ShaderStage{ .vertex, .pixel }, [_]u32{ 7, 9 }) |stage, address| {
                    try state.writeRegister(.shader, stage.programRegisterBase(), address);
                    try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
                }
                const pixel = gpu.resources.ShaderStage.pixel;
                try state.writeRegister(.shader, pixel.userDataBase() - 1, 24 << 1);
                try state.writeRegister(.shader, pixel.userDataBase() + 16, selected);
                try state.writeRegister(.shader, pixel.userDataBase() + 17, if (selection == 2 or selection >= 5) 2 else 1);
                for ([_]u32{ 0x6000, 32 << 16, 2, 0 }, 0..) |word, index|
                    try state.writeRegister(.shader, pixel.userDataBase() + 20 + @as(u32, @intCast(index)), word);
                const context = [_][2]u32{
                    .{ 0x318, 0x20 },                    .{ 0x319, 7 },               .{ 0x31b, 0 },               .{ 0x31c, 10 << 2 }, .{ 0x31d, 0 },
                    .{ 0x390, 0 },                       .{ 0x3b0, (63 << 14) | 63 }, .{ 0x3b8, 1 << 24 },         .{ 0x08e, 0xf },     .{ 0x00c, 0 },
                    .{ 0x00d, 64 | (64 << 16) },         .{ 0x094, 1 << 31 },         .{ 0x095, 64 | (64 << 16) }, .{ 0x1e0, 0 },       .{ 0x200, 0 },
                    .{ 0x202, (0xcc << 16) | (1 << 4) }, .{ 0x204, 0 },               .{ 0x205, 0 },
                };
                for (context) |entry| try state.writeRegister(.context, entry[0], entry[1]);
                for ([_]f32{ 32, 32, 32, 32, 1, 0 }, 0..) |value, index|
                    try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
                var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
                _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
                if (flat_reads and (selection == 2 or (selection == 5 and !wide))) {
                    try std.testing.expectEqual(error.GuestMemoryReadFailed, renderer.last_draw_error.?);
                } else if (!flat_reads and (selection == 3 or selection == 5 or selection == 7)) {
                    try std.testing.expectEqual(error.UnsupportedSampledImage, renderer.last_draw_error.?);
                } else {
                    if (renderer.last_draw_error) |err| return err;
                    try renderer.flushPendingGuestWrites();
                    const center = 0x2000 + (32 * 64 + 32) * 4;
                    const expected: u32 = if (flat_reads)
                        0xff00_0000 | @as(u32, switch (selection) {
                            0 => 128,
                            1 => 255,
                            4, 5 => 64,
                            else => 0,
                        })
                    else if (selection == 0) 0xff00_00ff else if (selection == 1) 0xffff_0000 else 0xff00_0000;
                    const observed = std.mem.readInt(u32, guest.bytes[center..][0..4], .little);
                    if (flat_reads) {
                        try std.testing.expectEqual(expected & 0xffffff00, observed & 0xffffff00);
                        try std.testing.expect(@abs(@as(i32, @intCast(expected & 255)) - @as(i32, @intCast(observed & 255))) <= 1);
                    } else try std.testing.expectEqual(expected, observed);
                    if (flat_reads and selection == 0) {
                        guest.word(0x18700, @bitCast(@as(f32, 0.25)));
                        _ = try executor.execute(&.{ command(gpu.pm4.draw_index_auto, 2), 3, 0 });
                        if (renderer.last_draw_error) |err| return err;
                        try renderer.flushPendingGuestWrites();
                        const refreshed = std.mem.readInt(u32, guest.bytes[center..][0..4], .little);
                        try std.testing.expectEqual(@as(u32, 0xff000000), refreshed & 0xffffff00);
                        try std.testing.expect(@abs(@as(i32, 64) - @as(i32, @intCast(refreshed & 255))) <= 1);
                    }
                }
                std.debug.print("sparse pointer fragment: flat={} dynamic_sampler={} wide={} selection={d} verified\n", .{ flat_reads, dynamic_sampler, wide, selection });
            }
        }
    }
}

fn runUnsupportedTextureContinuationProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const program = [_]u32{
        vop1(1, 0, 240), vop1(1, 1, 240),
        0xf09c_0f08, 0x0040_0400, // sample T#s0, S#s8
        0xe078_0000, 0x8003_0400, // store v4:v7 through V#s12
        0xbf81_0000,
    };
    for (program, 0..) |word, index| guest.word(0x800 + index * 4, word);
    var descriptor = sampledImageDescriptorWords(0x10000, 1, 1);
    descriptor[3] |= 7 << 20; // unsupported guest tile mode
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 16 << 1);
    for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
    for (descriptor, 0..) |word, index|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    for ([_]u32{ 0, 0, 0, 0, 0x11000, 4 << 16, 4, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, compute.userDataBase() + 8 + @as(u32, @intCast(index)), word);
    guest.word(0x11000, 0xdead_beef);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    const result = try executor.execute(&.{
        command(gpu.pm4.dispatch_direct, 4),          1,               1,       1,      0x41,
        customCommand(gpu.pm4.custom.release_mem, 7), 0x28 | (5 << 8), 2 << 29, 0x7000, 0,
        98,                                           0,               0,
    });
    try std.testing.expectEqual(gpu.executor.Status.complete, result.status);
    try std.testing.expectEqual(error.UnsupportedTileMode, renderer.last_dispatch_error.?);
    try std.testing.expectEqual(@as(u64, 98), std.mem.readInt(u64, guest.bytes[0x7000..][0..8], .little));
    try std.testing.expectEqual(@as(u32, 0xdead_beef), std.mem.readInt(u32, guest.bytes[0x11000..][0..4], .little));
    // A skipped pass must leave the renderer usable for subsequent valid work.
    try runIndexedCopyKernel(allocator, &renderer, &guest, renderer.dcbBackend(guest.interface()));
    std.debug.print("unsupported texture continuation passed: release retained, output untouched, following compute verified\n", .{});
}

fn runSplitImageTableProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    _ = renderer.dcbBackend(guest.interface());
    const store = mubuf(0x1e, 0, 4, 2, 4);
    const program = [_]u32{
        vop1(1, 2, 8), // Retain the workgroup ID for the output.
        sop2(0x0e, 12, 8, 129), // Two material records selected at runtime.
        sop2(0x26, 14, 12, 255),
        136,
        0xf430_0800, 14 << 25, // Load a 16-dword record prefix into s32:s47.
        sop2(0, 15, 14, 176), // The second load uses the same record + 48.
        0xf428_0b00,      15 << 25, // Replace s44:s47 with the final four T# words.
        sop1(4, 24, 128), sop1(4, 26, 128),
        vop1(1, 0, 240),  vop1(1, 1, 240),
        0xf09c_0f08, 0x00ca_0400, // T#s40:s47 / S#s24:s27.
        store[0],    store[1],
        0xbf81_0000,
    };
    for (program, 0..) |word, index| guest.word(0x800 + index * 4, word);
    var state = gpu.State{};
    try state.writeRegister(.shader, 0x20c, 8);
    try state.writeRegister(.shader, 0x20d, 0);
    try state.writeRegister(.shader, 0x213, (8 << 1) | (1 << 7));
    for (0..2) |pass| {
        const table: u32 = @intCast(0x2000 + pass * 0x1000);
        for ([_]u32{ table, 136 << 16, 2, 0xffff_ffff, 0x11000, 16 << 16, 4, 0 }, 0..) |word, index|
            try state.writeRegister(.shader, 0x240 + @as(u32, @intCast(index)), word);
        for (0..2) |record| {
            const address: u32 = @intCast(0x14000 + pass * 0x1000 + record * 256);
            const tuple = sampledImageDescriptorWords(address, 1, 1);
            for (tuple, 0..) |word, index| guest.word(table + record * 136 + 32 + index * 4, word);
            guest.word(address, if ((record + pass) % 2 == 0) 0xff00_00ff else 0xffff_0000);
        }
        for (0..16) |word| guest.word(0x11000 + word * 4, 0xcccc_cccc);
        const unresolved = renderer.frame_profile.unresolved_storage_resources;
        const report = try renderer.dispatchRdna2State(&state, .{ 1, 1, 1 }, .{ 4, 1, 1 });
        try std.testing.expect(report.spirv_words != 0);
        try std.testing.expectEqual(unresolved, renderer.frame_profile.unresolved_storage_resources);
        var output: [64]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for (0..4) |group| for (0..4) |channel| {
            const color: usize = if ((group + pass) % 2 == 0) 0 else 2;
            const expected: u32 = if (channel == 3 or channel == color) 0x3f80_0000 else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[(group * 4 + channel) * 4 ..][0..4], .little));
        };
    }
    std.debug.print("split image tables passed: runtime record selection, two SMEM loads, immediate addend, relocated tables and changed colors\n", .{});
}

fn runWorkgroupImageTableProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    const store = mubuf(0x1e, 0, 4, 2, 4);
    const program = [_]u32{
        vop1(1, 2, 3), // retain the original workgroup ID for the output
        0x9003_8103, // s3 >>= 1: two workgroups share each texture
        0x936b_ff03, 440, // VCC_HI = s3 * record stride
        0xf408_0500, 0xfa00_0000, // table V#s20 from pointer s0
        0xf42c_030a, 0xd600_0000, // T#s12 from table + VCC_HI
        0xf408_0100,      0xfa00_0010, // output V#s4 from pointer s0 + 16
        sop1(4, 24, 128), sop1(4, 26, 128),
        vop1(1, 0, 240),  vop1(1, 1, 240),
        0xf09c_0f08,      0x00c3_0400,
        store[0],         store[1],
        0xbf81_0000,
    };
    for (program, 0..) |word, index| guest.word(0x800 + index * 4, word);
    for ([_]u32{ 0x2000, 440 << 16, 2, 0, 0x11000, 16 << 16, 4, 0 }, 0..) |word, index|
        guest.word(0x1800 + index * 4, word);
    for (0..2) |record| {
        const image_words = sampledImageDescriptorWords(@intCast(0x10000 + record * 256), 1, 1);
        for (image_words, 0..) |word, index| guest.word(0x2000 + record * 440 + index * 4, word);
        // Ordinary record fields can look like a decodable descriptor. They
        // are unreachable for these group IDs and must never be staged.
        var poison = image_words;
        poison[3] |= 7 << 20;
        for (poison, 0..) |word, index| guest.word(0x2020 + record * 440 + index * 4, word);
        guest.word(0x10000 + record * 256, if (record == 0) 0xff00_00ff else 0xffff_0000);
    }
    var state = gpu.State{};
    const compute = gpu.resources.ShaderStage.compute;
    try state.writeRegister(.shader, compute.programRegisterBase(), 8);
    try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, (3 << 1) | (1 << 7));
    for ([_]u32{ 0x207, 0x208, 0x209 }) |reg| try state.writeRegister(.shader, reg, 1);
    for ([_]u32{ 0x1800, 0, 0 }, 0..) |word, index|
        try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
    var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
    // Relocation and a different collision chain must change runtime table
    // data, not the pipeline. Use opposite colors to catch stale image slots.
    const lookup = gpu.shader_analysis.SpirvSampledLookup;
    for (0..3) |pass| {
        var first_hash: u32 = 0;
        for (0..2) |record| {
            var address: u32 = @intCast(0x14000 + pass * 0x1000 + record * 256);
            var words = sampledImageDescriptorWords(address, 1, 1);
            if (record == 0) {
                first_hash = lookup.hash(words) & 3;
            } else {
                const collide = pass == 1;
                while ((lookup.hash(words) & 3 == first_hash) != collide) {
                    address += 256;
                    try std.testing.expect(address < 0x17000);
                    words = sampledImageDescriptorWords(address, 1, 1);
                }
            }
            for (words, 0..) |word, index| guest.word(0x2000 + record * 440 + index * 4, word);
            guest.word(address, if ((record + pass) % 2 == 0) 0xff00_00ff else 0xffff_0000);
        }
        _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 4, 1, 1, 0x41 });
        if (renderer.last_dispatch_error) |err| return err;
        var output: [64]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x11000, &output);
        for (0..4) |group| for (0..4) |channel| {
            const color: usize = if ((group / 2 + pass) % 2 == 0) 0 else 2;
            const expected: u32 = if (channel == 3 or channel == color) 0x3f80_0000 else 0;
            try std.testing.expectEqual(expected, std.mem.readInt(u32, output[(group * 4 + channel) * 4 ..][0..4], .little));
        };
    }
    try std.testing.expectEqual(@as(u64, 3), renderer.translated_dispatches);
    try std.testing.expectEqual(@as(u64, 1), renderer.pipeline_cache_misses);
    try std.testing.expectEqual(@as(u64, 2), renderer.pipeline_cache_hits);
    try std.testing.expectEqual(@as(u64, 6), renderer.texture_cache_misses);
    std.debug.print("workgroup image table passed: shifted group IDs, 440-byte records, unreachable fields, relocated colors and changing collisions reuse one pipeline\n", .{});
}

fn runHighHalfStoreProbe(allocator: std.mem.Allocator) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    var guest = GuestMemory{};
    for ([_]usize{ 1, 2 }, 0..) |width, case_index| {
        const program_address: u32 = @intCast(0x800 + case_index * 256);
        const code = [_]u32{
            0xe030_2000,                                  0x8000_0100, // load input[lane] into v1
            if (width == 1) 0xe064_2001 else 0xe06c_2001,
            0x8001_0100, // store v1 high byte/halfword at output[lane] + 1
            0xbf81_0000,
        };
        for (code, 0..) |word, index| guest.word(program_address + index * 4, word);
        var state = gpu.State{};
        const compute = gpu.resources.ShaderStage.compute;
        try state.writeRegister(.shader, compute.programRegisterBase(), program_address >> 8);
        try state.writeRegister(.shader, compute.programRegisterBase() + 1, 0);
        try state.writeRegister(.shader, 0x213, 8 << 1);
        try state.writeRegister(.shader, 0x207, 64);
        try state.writeRegister(.shader, 0x208, 1);
        try state.writeRegister(.shader, 0x209, 1);
        const descriptors = [_]u32{ 0x4000, 4 << 16, 64, 0, 0x5000, @as(u32, @intCast(width)) << 16, @intCast(256 / width), 0 };
        for (descriptors, 0..) |word, index|
            try state.writeRegister(.shader, compute.userDataBase() + @as(u32, @intCast(index)), word);
        var executor = gpu.DcbExecutor{ .state = &state, .backend = renderer.dcbBackend(guest.interface()), .allocator = allocator };
        for (0..2) |pass| {
            @memset(guest.bytes[0x5000..0x5100], 0x5a);
            var expected: [256]u8 = @splat(0x5a);
            for (0..64) |lane| {
                const value = @as(u32, 0x89ab_cdef) +% (@as(u32, @intCast(lane + pass * 71)) *% 0x0103_070b);
                guest.word(0x4000 + lane * 4, value);
                for (0..width) |byte|
                    expected[1 + lane * width + byte] = @truncate(value >> @as(u5, @intCast(16 + byte * 8)));
            }
            const before = renderer.translated_dispatches;
            const cache_hits = renderer.pipeline_cache_hits;
            _ = try executor.execute(&.{ command(gpu.pm4.dispatch_direct, 4), 1, 1, 1, 0x41 });
            if (renderer.last_dispatch_error) |err| return err;
            try renderer.flushPendingGuestWrites();
            try std.testing.expectEqual(before + 1, renderer.translated_dispatches);
            if (pass != 0) try std.testing.expectEqual(cache_hits + 1, renderer.pipeline_cache_hits);
            try std.testing.expectEqualSlices(u8, &expected, guest.bytes[0x5000..0x5100]);
        }
    }
    std.debug.print("high-half stores passed: 64 adjacent lanes, unaligned byte/halfword writes, guards and changed inputs on cache hits\n", .{});
}

// Exercise the hardware values supplied to an indexed LS and consumed by its
// HS. Three-vertex patches cross wave boundaries; the final group has only
// nine vertices. Data lives above 16 KiB in LDS and must survive the barrier.
fn runIndexedTessellationProbe(allocator: std.mem.Allocator) !void {
    try runNativeLsHsProbe(allocator, true);
    try runNativeLsHsProbe(allocator, false);
}

fn runNativeLsHsProbe(allocator: std.mem.Allocator, triangles: bool) !void {
    var renderer = try vulkan.Renderer.init(allocator, .{});
    defer renderer.deinit();
    const guest = try allocator.create(GuestMemory);
    defer allocator.destroy(guest);
    guest.* = .{};
    _ = renderer.dcbBackend(guest.interface());
    const local_code = [_]u32{
        sop2(0x1e, 96, 3, 144), // active LS lanes in s3[7:0]
        sop2(0x29, 126, 193, 96), // EXEC = low active bits of -1
        vop1(1, 4, if (triangles) 20 else 13), // high user SGPR, alongside v2/v3/v5
        vop2Source(0x1a, 10, 132, 0), // local ID * 16
        0xd800_0000 | (if (triangles) @as(u32, 0x4000) else 0) | (0xdf << 18),
        (2 << 8) | 10,
        0xbefd_2106, // hardware LS -> HS continuation
    };
    const hull_code = [_]u32{
        0xf408_0200, 0xfa00_0000, // s[8:11] = root-table output descriptor
        sop1(4, 126, 193), // restore EXEC before the stage's barrier
        0xbf8a_0000,
        sop2(0x1e, 96, 3, 144),
        sop2(0x29, 126, 193, 96),
        vop2Source(0x1b, 10, 255, 1), 255, // relative patch in v1[7:0]
        vop2Source(0x0b, 10, if (triangles) 131 else 132, 10), // patch * control points
        vop2Source(0x16, 11, 136, 1), // control point in v1[15:8]
        vop2(0x25, 10, 11, 10),
        vop2Source(0x1a, 10, 132, 10),
        0xd800_0000 | (if (triangles) @as(u32, 0x4000) else 0) | (0xff << 18),
        (20 << 24) | 10,
        sop2(0x20, 12, 2, 131), // group output = offchip offset / 8
        0xbf8c_3f70,
        0xe000_1000 | (0x1e << 18),
        (12 << 24) | (2 << 16) | (20 << 8) | 10,
        0xbf81_0000,
    };
    for (local_code, 0..) |word, i| guest.word(0x800 + i * 4, word);
    for (hull_code, 0..) |word, i| guest.word(0x1000 + i * 4, word);
    const reader = gpu.ShaderMemoryReader{ .context = guest, .read_fn = GuestMemory.read };
    var local = try gpu.shader_analysis.decodeBounded(allocator, reader, 0x800, local_code.len, local_code.len * 4);
    defer local.deinit(allocator);
    var hull = try gpu.shader_analysis.decodeBounded(allocator, reader, 0x1000, hull_code.len, hull_code.len * 4);
    defer hull.deinit(allocator);
    for ([_]gpu.tessellation.Config.IndexFormat{ .uint16, .uint32 }) |format| {
        if (!triangles and format == .uint32) continue;
        var state = gpu.State{};
        try state.writeRegister(.uconfig, 0x242, 9);
        try state.writeRegister(.context, 0x2d6, if (triangles) 0xc355 else 0x1043f);
        try state.writeRegister(.context, 0x2db, if (triangles) 0x40049 else 0x4006a);
        try state.writeRegister(.shader, 0x10b, 40 << 18);
        try state.writeRegister(.shader, 0x148, 8);
        try state.writeRegister(.shader, 0x102, 0x2000);
        try state.writeRegister(.shader, 0x103, 0);
        for (0..6) |i| try state.writeRegister(.shader, @intCast(0x10c + i), 0);
        try state.writeRegister(.shader, 0x111, 0xdead_beef);
        try state.writeRegister(.shader, 0x118, 0xdead_beef);
        var config = (try gpu.tessellation.Config.decode(&state)).?;
        config.index_format = if (triangles) format else null;
        var entry = try gpu.tessellation.Entry.init(allocator, config, &local, &hull);
        defer entry.deinit(allocator);
        for (entry.merged.code.items, 0..) |word, i| guest.word(0x10000 + i * 4, word);
        for ([_]u32{ 0x4000, 0, 8192, 0xfac }, 0..) |word, i| guest.word(0x2000 + i * 4, word);
        @memset(guest.bytes[0x4000..0x6000], 0xcd);
        const index_bytes: usize = if (format == .uint16) 2 else 4;
        for (0..264) |i| {
            const index: u32 = @intCast(31 + (i * 73) % 264 + (if (format == .uint32) @as(usize, 100000) else 0));
            if (format == .uint16)
                std.mem.writeInt(u16, guest.bytes[0x3000 + i * index_bytes ..][0..2], @intCast(index), .little)
            else
                guest.word(0x3000 + i * index_bytes, index);
        }
        if (triangles)
            try config.prepareIndexedState(&state, 11, 88, -7, 0x3000)
        else
            try config.prepareState(&state, 11, 66);
        try state.writeRegister(.shader, 0x20c, 0x100);
        _ = try renderer.dispatchRdna2State(&state, .{ config.localSize(), 1, 1 }, .{ 2, 1, 1 });
        var output: [8192]u8 = undefined;
        try renderer.readbackGuestStorageBuffer(0x4000, &output);
        for (0..2) |group| for (0..256) |lane| {
            const vertices: usize = if (triangles) 255 else 252;
            const i = group * vertices + lane;
            const active = lane < vertices and i < 264;
            const index: u32 = @intCast(if (triangles) 24 + (i * 73) % 264 + (if (format == .uint32) @as(usize, 100000) else 0) else lane % 4);
            const instance: u32 = @intCast(if (triangles) 11 else 11 + i / 4);
            const expected: [4]u32 = if (active) .{ index, @intCast(lane), 0xdead_beef, instance } else @splat(0xcdcd_cdcd);
            for (expected, 0..) |value, channel| {
                const actual = std.mem.readInt(u32, output[(group * 256 + lane) * 16 + channel * 4 ..][0..4], .little);
                if (value != actual) std.debug.print("native LS/HS triangles={any} {s}: group={d} lane={d} channel={d}\n", .{ triangles, @tagName(format), group, lane, channel });
                try std.testing.expectEqual(value, actual);
            }
        };
    }
    std.debug.print("native LS/HS triangles={any} passed: indices/control points, base vertex, instance, high user SGPR, wave boundaries, LDS and partial group\n", .{triangles});
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--basic")) {
        const integrated = init.minimal.environ.containsUnempty(allocator, "PS5_VULKAN_PREFER_INTEGRATED") catch false;
        var renderer = try vulkan.Renderer.init(allocator, .{ .prefer_integrated_gpu = integrated });
        defer renderer.deinit();
        const report = try renderer.smokeTest();
        try checkFullscreenDraw(allocator, &renderer, false);
        std.debug.print("Vulkan on {s}: dispatches={d}, bytes verified={d}, textured triangle passed\n", .{ renderer.device_info.name(), report.compute_dispatches, report.bytes_copied });
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--relative-moves")) {
        try @import("relative_move_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--half-writes")) {
        try @import("half_write_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--first-bit")) {
        try @import("first_bit_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--mad-u64")) {
        try @import("mad_u64_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-calls")) {
        try @import("scalar_call_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gather4h")) {
        try @import("gather4h_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--mimg-multi-texel")) {
        try @import("mimg_multi_probe.zig").run(allocator, GuestMemory);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--indexed-tessellation")) {
        try runIndexedTessellationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-first-active")) {
        try runFragmentFirstActiveLaneProbe(allocator, false);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-mask-first-lane")) {
        try runFragmentFirstActiveLaneProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--deferred-shader-metadata")) {
        try runDeferredShaderMetadataProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--zero-position-clip")) {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        try renderer.probeZeroPositionClip();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--tessellation-inputs")) {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        try renderer.probeTessellationInputs();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--copy-data")) {
        try runCopyDataProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--high-half-stores")) {
        try runHighHalfStoreProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dispatcher-budget")) {
        try runDispatcherBudgetProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--spilled-lds")) {
        try runSpilledLdsProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--split-image-table")) {
        try runSplitImageTableProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--workgroup-image-table")) {
        try runWorkgroupImageTableProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--unsupported-texture-continuation")) {
        try runUnsupportedTextureContinuationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sparse-pointer-fragment")) {
        try runSparsePointerFragmentProbe(allocator, false);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--flat-material-fragment")) {
        try runSparsePointerFragmentProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--graphics-descriptor-reuse")) {
        try runGraphicsDescriptorReuseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dynamic-viewport-scissor")) {
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_depth_passes = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            try renderer.probeDynamicViewportScissor();
            std.debug.print("dynamic viewport/scissor passed: persistent_depth={any}, clipping, translation, flipped Y, extent reuse, depth ranges and static-state separation\n", .{persistent});
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-array-refresh")) {
        for ([_]bool{ false, true }) |timeline| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline });
            defer renderer.deinit();
            var guest = GuestMemory{};
            guest.watch_generation = 1;
            var memory = guest.interface();
            memory.track_gpu_read = GuestMemory.track;
            memory.gpu_generation = GuestMemory.generation;
            memory.fingerprint = GuestMemory.fingerprint;
            _ = renderer.dcbBackend(memory);
            try renderer.probeSampledArrayRefresh();
            std.debug.print("sampled array refresh passed: timeline={any}, preserved layers, queued/materialized/evicted revisions, unknown-version/CPU-write/prepared-binding rejection, no extra texture upload/readback\n", .{timeline});
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dynamic-depth-stencil")) {
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_depth_passes = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            try renderer.probeDynamicDepthStencil();
            std.debug.print("dynamic depth/stencil passed: persistent_depth={any}, signed bias, restored zero, independent front/back references, reversed winding and pipeline reuse\n", .{persistent});
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--release-timestamps")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .defer_internal_releases = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        try renderer.probeReleaseTimestamps();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gpu-timestamps")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        try renderer.probeGpuTimestamps();
        std.debug.print("GPU timestamp probe passed: completed slot reuse, cancelled recording and runtime disable\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--vector-carry")) {
        try runVectorCarryProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--wide-masks")) {
        try runWideMaskProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--indexed-images")) {
        try runIndexedImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--shifted-images")) {
        try runShiftedImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--uniform-null-images")) {
        try runUniformNullImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inactive-image-tables")) {
        try runInactiveImageTableProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--integer-format-stores")) {
        try runIntegerFormatStoreProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--save-exec")) {
        try runSaveExecProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--unobserved-vector")) {
        try runUnobservedVectorProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-color-initialization")) {
        try runStorageColorInitializationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--computed-dcc-initialization")) {
        try runComputedDccInitializationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-raster-replacement")) {
        for ([_]bool{ false, true }) |timeline| for ([_]bool{ false, true }) |published| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline });
            defer renderer.deinit();
            var guest = GuestMemory{};
            _ = renderer.dcbBackend(guest.interface());
            var descriptor = imageDescriptorWords(0x6000, 16, 16);
            descriptor[1] = (descriptor[1] & ~(@as(u32, 0x1ff) << 20)) | (56 << 20);
            try renderer.probeStorageRasterReplacement(try gpu.resources.decodeImageDescriptor(&descriptor), published);
        };
        std.debug.print("storage/raster replacement passed: resized compute output survives sampled lookup and guest publication, synchronous/timeline, pending/published\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-1d-storage")) {
        try runImage1dStorageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--setprio")) {
        try runSetprioProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--partial-register-merges")) {
        try runPartialRegisterMergeProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--wave32-masks")) {
        try runWave32MaskProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--selected-indices")) {
        try runTypedIndexSelectionProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--counted-image-loop")) {
        try runCountedImageLoopProbe(allocator, .counted);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--uniform-image-loop")) {
        try runCountedImageLoopProbe(allocator, .uniform_limit);
        try runCountedImageLoopProbe(allocator, .masked_pointer);
        try runCountedImageLoopProbe(allocator, .masked_buffer);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--large-indirect-images")) {
        try runLargeIndirectImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-content-cache")) {
        try runBufferContentCacheProbe(allocator, 0);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--expanded-buffer-cache")) {
        try runExpandedBufferCacheProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--compute-workgroup-shape")) {
        var guest = GuestMemory{};
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        _ = renderer.dcbBackend(guest.interface());
        for ([_][3]u32{ .{ 8, 4, 2 }, .{ 1, 1, 256 }, .{ 2, 1, 128 }, .{ 4, 2, 128 } }) |size| {
            if (size[0] * size[1] * size[2] > renderer.device_info.max_compute_work_group_invocations) continue;
            try renderer.probeComputeWorkgroupShape(0x2000, size);
            std.debug.print("compute shape passed: guest={d}x{d}x{d}, six workgroups, exact xyz and group size\n", .{ size[0], size[1], size[2] });
        }
        return;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--deferred-flat-faults") or std.mem.eql(u8, args[1], "--deferred-sampled-faults"))) {
        const sampled = std.mem.eql(u8, args[1], "--deferred-sampled-faults");
        for ([_]bool{ false, true }) |persistent| for ([_]bool{ false, true }) |deferred| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_host_mappings = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            if (sampled) try renderer.probeDeferredSampledFaults(deferred) else try renderer.probeDeferredFlatFaults(deferred);
            std.debug.print("{s} checks passed: GPU-written records, slot reuse, spill retirement and observed faults; persistent={} deferred={}\n", .{ if (sampled) "sampled image" else "FLAT", persistent, deferred });
        };
        return;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--draw-upload-rollover") or std.mem.eql(u8, args[1], "--draw-capture-resources"))) {
        const capture_resources = std.mem.eql(u8, args[1], "--draw-capture-resources");
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_host_mappings = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            try renderer.probeDrawUploadRollover(capture_resources);
            std.debug.print("draw upload rollover passed: new/rebound inputs and queued spill retirement, persistent={} capture={}\n", .{ persistent, capture_resources });
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-view-coherence")) {
        try runBufferViewCoherenceProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--zero-depth-samples")) {
        try runZeroDepthSampleProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--depth-storage")) {
        try runDepthStorageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--constant-buffer-fetch")) {
        try runConstantBufferFetchProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--resident-blit-orientation")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeResidentBlitOrientation);
        std.debug.print("resident blit orientation passed: alternating Y flips, later overlays and chained copies preserve pixel orientation\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-scanout")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        try renderer.probePackedScanout();
        std.debug.print("packed scanout passed: GPU RGB10A2/R11G11B10 conversion matches CPU including black, channels and alpha\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inferred-depth-resize")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        try renderer.probeInferredDepthResize();
        std.debug.print("inferred depth resize passed: depth/stencil preserved through viewport/allocation extent changes\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--layered-volume")) {
        try runLayeredVolumeProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--reset-depth-extent")) {
        try runResetDepthExtentProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--host-readback")) {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        const elapsed = try renderer.probeHostReadback();
        std.debug.print("host readback passed: four 64 MiB reads of GPU-written data verified, CPU reads={d} us\n", .{elapsed / 1000});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-read-placement")) {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        const elapsed = try renderer.probeStorageReadPlacement();
        std.debug.print("storage read placement passed: 16 dispatches per placement, 1 GiB input reads; host_cached={d}us device_local={d}us; changed-input sums verified\n", .{ elapsed[0] / 1000, elapsed[1] / 1000 });
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--eager-compute-readbacks")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true, .device_storage_budget_bytes = 1024 * 1024 });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        try renderer.probeEagerComputeReadbacks(0x1000);
        std.debug.print("eager compute readbacks passed: two GPU outputs, one transfer, immediate guest visibility and intact neighbours\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--tracked-buffer-writes")) {
        for ([_]bool{ false, true }) |timeline| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true, .enable_timeline_scheduler = timeline, .device_storage_budget_bytes = 1024 * 1024 });
            defer renderer.deinit();
            var guest = GuestMemory{};
            _ = renderer.dcbBackend(guest.interface());
            try renderer.probeTrackedBufferWrites(0x1000);
        }
        std.debug.print("tracked buffer writes passed: cumulative stores, EXEC masks, OOB lanes, counter reset, prefix retirement and untouched CPU tail\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--device-storage")) {
        for ([_]bool{ false, true }) |use_waits| try runQueuedBufferReuseProbe(allocator, use_waits, false, 64 * 1024 * 1024, 0);
        try runBufferContentCacheProbe(allocator, 64 * 1024 * 1024);
        try runDeviceStorageBudgetProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--persistent-mapping")) {
        for ([_]bool{ false, true, false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_host_mappings = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            const elapsed = try renderer.probeBufferMappings();
            std.debug.print("buffer mapping passed: persistent={any} 512 subrange writes={d} us, GPU copy and readback verified\n", .{ persistent, elapsed / 1000 });
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--rgb-alpha-preserve")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true });
        defer renderer.deinit();
        try renderer.probeRgbPreserveAlpha();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dual-source-blend")) {
        try runDualSourceBlendProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--blend-constants")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_validation = true });
        defer renderer.deinit();
        try renderer.probeBlendConstants();
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--retained-render-pass")) {
        const original = vulkan.backend.retain_compatible_render_passes;
        defer vulkan.backend.retain_compatible_render_passes = original;
        var expected: ?u64 = null;
        for ([_]bool{ false, true }) |timeline| for ([_]bool{ false, true }) |retained| for ([_]bool{ false, true }) |update_after_bind| {
            vulkan.backend.retain_compatible_render_passes = retained;
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline, .enable_validation = true, .sampled_update_after_bind = update_after_bind });
            defer renderer.deinit();
            var guest = GuestMemory{};
            _ = renderer.dcbBackend(guest.interface());
            const actual = try renderer.probeRetainedGraphicsPass();
            if (expected) |hash| try std.testing.expectEqual(hash, actual) else expected = actual;
            std.debug.print("retained render pass passed: timeline={any} retained={any} update_after_bind={any}, depth ordering, explicit clear, smaller area and color readback agree\n", .{ timeline, retained, update_after_bind });
        };
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--depth-cache-pressure")) {
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_depth_passes = persistent, .enable_timeline_scheduler = true, .enable_validation = true });
            defer renderer.deinit();
            try renderer.probeDepthCachePressure();
            std.debug.print("depth cache pressure passed: persistent={any}, depth/stencil survive 32 shadow attachments and repeated frames reuse allocations\n", .{persistent});
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--depth-pass-cache")) {
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_depth_passes = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            try renderer.probeDepthPassCache();
            std.debug.print("depth pass cache passed: persistent={any}, indexed depth/stencil, empty draw and smaller render area\n", .{persistent});
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--multisample-depth-pass")) {
        for ([_]bool{ false, true }) |persistent| {
            for ([_]u8{ 1, 2 }) |samples_log2| {
                var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_depth_passes = persistent, .enable_timeline_scheduler = true, .enable_validation = true });
                defer renderer.deinit();
                try renderer.probeMultisampleDepthPass(samples_log2);
                std.debug.print("multisample depth pass passed: persistent={any}, samples={d}, retained depth/stencil, matching/rejected colour consumers and no diagnostic readback\n", .{ persistent, @as(u32, 1) << @intCast(samples_log2) });
            }
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--feedback-snapshot")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        try renderer.probeFeedbackSnapshots();
        std.debug.print("feedback snapshots passed: queued GPU source changes, sRGB views, distinct preserved copies, retirement and no guest readback\n", .{});
        return;
    }
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--depth-only") or std.mem.eql(u8, args[1], "--depth-bias"))) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        renderer.graphics_probe_colored_pixels = 123;
        const biased = std.mem.eql(u8, args[1], "--depth-bias");
        const depth = try renderer.probeDepthOnlyDraws(biased);
        try std.testing.expectEqual(@as(f32, 1), depth[0]);
        try std.testing.expectEqual(@as(f32, if (biased) 0.4990234375 else 0), depth[1]);
        try std.testing.expectEqual(@as(u32, 123), renderer.graphics_probe_colored_pixels);
        std.debug.print("depth-only draws passed: bias={any}, depth={any}, retained attachment and no colour readback\n", .{ biased, depth });
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-loops")) {
        try runScalarLoopProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--distinct-scalar-loads")) {
        try runDistinctScalarLoadProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--paired-lds64")) {
        try runPairedLds64Probe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dcc-metadata-clear")) {
        try runDccMetadataClearProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--lds-wave-memory")) {
        try runLdsWaveMemoryProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-storage-refresh")) {
        try runSampledStorageRefreshProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-exec")) {
        try runPredicatedImageLoadProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--spilled-image-descriptor")) {
        for ([_]bool{ false, true }) |empty_index| {
            try runSpilledImageDescriptorProbe(allocator, false, empty_index);
            try runSpilledImageDescriptorProbe(allocator, true, empty_index);
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--trigonometry")) {
        try runTrigonometricProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--float-rounding")) {
        try runFloatRoundingProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--quad-mode")) {
        try runWholeQuadModeProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--indirect-dispatch")) {
        try runIndirectDispatchProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gather-lod")) {
        try runGatherLodProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--cube-arrays")) {
        try runCubeArrayProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--raw-depth-clears")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = SizedGuestMemory(0xa0000){};
        _ = renderer.dcbBackend(guest.interface());
        try renderer.probeRawDepthClears();
        std.debug.print("Raw depth clears passed: initial bytes, raster depth, partial guards, emulated/native compute and stencil preservation\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--htile-clears")) {
        var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = true });
        defer renderer.deinit();
        var guest = GuestMemory{};
        _ = renderer.dcbBackend(guest.interface());
        try renderer.probeHtileDepthClears();
        std.debug.print("HTILE clears passed: initial metadata, retained raster depth, repeated clears and partial/mixed guards\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--wave64")) {
        try runWave64Probe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--wave64-ballots")) {
        try runWave64BallotsProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--wave32-scalar-rendezvous")) {
        try runWave32ScalarRendezvousProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--multi-wave64")) {
        try runMultiWave64Probe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dpp")) {
        try runDppProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-compaction")) {
        try runBufferCompactionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-atomics")) {
        try runBufferAtomicProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-atomic-resources")) {
        try runBufferAtomicResourcesProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-range-publication")) {
        try runBufferRangePublicationProbe(allocator, false);
        return;
    }
    // Regression for incoming CPU initialization between statically addressed
    // writes in an old wider backing, evicted before the new view is staged.
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-incoming-eviction")) {
        try runBufferRangePublicationProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-write-footprints")) {
        try runBufferWriteFootprintProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-command-writes")) {
        try runBufferCommandWriteProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-mapping-lifetime")) {
        try runBufferMappingLifetimeProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-layout-rebind")) {
        try runBufferLayoutRebindProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-logical-scc")) {
        try runScalarLogicalSccProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--pack-half-rtz")) {
        try runPackHalfRtzProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scene-masks")) {
        try runSceneMaskProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-floats")) {
        try runPackedFloatProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--parallel-commands")) {
        try runParallelCommandsProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--deferred-release")) {
        try runDeferredReleaseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--linear-image-completion")) {
        try runLinearImageCompletionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--linear-release-readback")) {
        try runLinearReleaseReadbackProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-srgb")) {
        try runStorageSrgbProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--branch-loops")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeBranchLoops);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-minimum")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeFragmentMinimum);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-quad-broadcasts")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeFragmentQuadBroadcasts);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--bounded-vertex-fetches")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeBoundedVertexFetches);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--vector-only-buffer-loads")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeVectorOnlyBufferLoads);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--private-spills")) {
        try runRendererProbe(allocator, vulkan.Renderer.probePrivateSpills);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--internal-release-queue")) {
        try runInternalReleaseQueueProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-resinfo")) {
        try runImageResinfoProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-d16")) {
        try runImageD16Probe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sdwa")) {
        try runSdwaProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-cpu-reuse")) {
        try runStorageImageCpuReuseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-reuse")) {
        try runStorageImageReuseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-format-alias")) {
        try runStorageFormatAliasProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-unorm")) {
        try runPackedUnormStorageProbe(allocator, false);
        try runPackedUnormStorageProbe(allocator, true);
        try runNormalizedColorProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--host-import")) {
        try runHostImportProbe(allocator, false);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--host-import-retain")) {
        try runHostImportProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-dcc-clears")) {
        try runSampledDccClearProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--resident-mip-chain")) {
        try runResidentMipChainProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-view-reuse")) {
        try runSampledViewReuseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--nonlocal-sampled-images")) {
        try runSampledViewReuseCase(allocator, false, true);
        try runSampledViewReuseCase(allocator, true, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-cache-budget")) {
        try runSampledCacheBudgetProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-allocation-pressure")) {
        try runSampledAllocationPressureProbe(allocator);
        return;
    }
    if (args.len == 3 and (std.mem.eql(u8, args[1], "--pipeline-warmup") or std.mem.eql(u8, args[1], "--pipeline-warmup-serial") or std.mem.eql(u8, args[1], "--pipeline-warmup-adaptive"))) {
        const adaptive = std.mem.eql(u8, args[1], "--pipeline-warmup-adaptive");
        try runPipelineWarmupProbe(allocator, args[2], if (adaptive) 4 else if (std.mem.eql(u8, args[1], "--pipeline-warmup-serial")) 1 else 2, adaptive);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--sampled-scratch")) {
        try runSampledScratchProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-scratch")) {
        try runImageScratchProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--bc4")) {
        try runBc4Probe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--shader-interface")) {
        try runShaderInterfaceProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--barycentric")) {
        try runBarycentricProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--streamed-mips")) {
        try runStreamedMipProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--image-min-lod")) {
        try runImageMinLodProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--indirect-images")) {
        try runIndirectImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--queued-detile")) {
        try runQueuedDetileProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--specialized-detile")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeSpecializedDetile);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gpu-storage-detile")) {
        try runGpuStorageDetileProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--cpu-storage-texel-hashes")) {
        try runGpuStorageDetileProbe(allocator, false);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--parallel-host-uploads")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeParallelHostUploads);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--prefetched-buffer-readbacks")) {
        try runBufferReadbackProbe(allocator, vulkan.Renderer.probePrefetchedBufferReadbacks, "prefetched");
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--interior-buffer-readbacks")) {
        try runBufferReadbackProbe(allocator, vulkan.Renderer.probeInteriorBufferReadbacks, "interior");
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--full-image-overwrite")) {
        try runFullImageOverwriteProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--rectangular-image-overwrite")) {
        try runRectangularImageOverwriteProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--covered-raster-initialization")) {
        try runBufferReadbackProbe(allocator, vulkan.Renderer.probeCoveredRasterInitialization, "covered raster initialization");
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gpu-retile")) {
        try runRendererProbe(allocator, vulkan.Renderer.probeGpuRetile);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--color-storage-layout")) {
        try runColorStorageLayoutProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--storage-layout-conversion")) {
        try runStorageLayoutConversionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--typed-indices")) {
        try runTypedIndexProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--vector-buffer-addresses")) {
        try runVectorBufferAddressProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-pointers")) {
        try runScalarPointerProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--flat-pointers")) {
        try runFlatPointerProbe(allocator);
        try runFlatWaveSnapshotProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--clean-buffer-retention")) {
        try runCleanBufferRetentionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-cache-budget")) {
        try runBufferCacheBudgetProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scratch-memory")) {
        try runScratchMemoryProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--unbound-snapshots")) {
        try runUnboundSnapshotProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--bvh-intersections")) {
        try runBvhIntersectionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--flat-apertures")) {
        try runFlatApertureProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scene-flat-pointers")) {
        try runSceneFlatPointerProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scene-bitset-pointers")) {
        try runSceneBitsetPointerProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-shadow-pointers")) {
        try runFragmentShadowPointerProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--shadow-record-pointers")) {
        try runShadowRecordPointerProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-half-clears")) {
        try runPackedHalfClearProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--dcc-single-clears")) {
        try runDccSingleClearProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--nested-images")) {
        try runNestedImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--integer-colors")) {
        // Both probes keep a renderer and guest memory on the stack.
        try runNormalizedColorProbe(allocator);
        try runIntegerColorProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--mipped-color")) {
        try runMippedColorProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--color-cube-publication")) {
        try runColorCubePublicationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--srgb-color")) {
        try runSrgbColorProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-tables")) {
        try runBufferTableProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-buffer-tables")) {
        try runScalarBufferTableProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scalar-buffer-fields")) {
        try runScalarBufferFieldsProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--entry-scalar-snapshots")) {
        try runEntryScalarSnapshotProbe(allocator);
        try runEntryScalarDrawProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--pipeline-cache")) {
        try runPipelineCacheProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--array-gradients")) {
        try runArrayGradientProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--vector-images")) {
        try runVectorImageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--stencil-only-ui")) {
        try runStencilOnlyUiProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--scanout-channels")) {
        var renderer = try vulkan.Renderer.init(allocator, .{});
        defer renderer.deinit();
        try renderer.probeScanoutChannelOrder();
        std.debug.print("VideoOut BGRA scanout preserves guest bytes and displays RGBA colours\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-coverage")) {
        try runFragmentCoverageProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--ui-attachments")) {
        try runUiAttachmentProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fullscreen-orientation")) {
        try runFullscreenOrientationProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fullscreen-corner-scale")) {
        try runFullscreenCornerScaleProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--guest-culling")) {
        try runGuestCullingProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-face")) {
        try runFragmentFaceProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--fragment-position")) {
        try runFragmentPositionProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--color-initialization-alias")) {
        for ([_]bool{ false, true }) |timeline| for ([_]bool{ false, true }) |tracked| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .enable_timeline_scheduler = timeline });
            defer renderer.deinit();
            var guest = GuestMemory{};
            guest.watch_generation = if (tracked) 1 else 0;
            var memory = guest.interface();
            memory.fingerprint = GuestMemory.fingerprint;
            if (tracked) {
                memory.track_gpu_read = GuestMemory.track;
                memory.gpu_generation = GuestMemory.generation;
            }
            _ = renderer.dcbBackend(memory);
            try renderer.probeColorInitializationAlias();
            try renderer.probeColorDccNativeClears();
            try renderer.probePublishedColorClears();
            try renderer.probeColorInitializationPadded();
            try renderer.probeColorZeroFills();
        };
        std.debug.print("colour initialization passed: alias publication, padded-pitch GPU producers, retained pixels, CPU replacement and exact RGBA8/RG16F/RGBA16F/UNORM16 initial and resident DCC clears with tracked/untracked pages and synchronous/timeline submissions\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-target-coherence")) {
        try runBufferTargetCoherenceProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--constant-buffer-fills")) {
        try runConstantBufferFillProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--target-reuse")) {
        try runResidentTargetReuseProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-recycle")) {
        for ([_]bool{ false, true }) |persistent| {
            var renderer = try vulkan.Renderer.init(allocator, .{ .persistent_host_mappings = persistent, .enable_timeline_scheduler = true });
            defer renderer.deinit();
            try renderer.probeBufferRecycling();
        }
        std.debug.print("Completed buffer recycling preserves queued copies, exact requests, mappings and pool limits\n", .{});
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-reuse")) {
        for ([_]bool{ false, true }) |use_waits| try runQueuedBufferReuseProbe(allocator, use_waits, false, 0, 0);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--buffer-rename")) {
        for ([_]bool{ false, true }) |byte_pressure| try runStorageRenamePoolPressureProbe(allocator, byte_pressure);
        inline for ([_]bool{ false, true }) |oversized| {
            for ([_]bool{ false, true }) |fingerprint| try runStorageBufferRenameProbe(allocator, fingerprint, false, oversized);
            try runStorageBufferRenameProbe(allocator, true, true, oversized);
        }
        for ([_]usize{ 1, 4 * 1024 * 1024 }) |budget|
            try runQueuedBufferReuseProbe(allocator, true, false, 0, budget);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--partial-storage-uploads")) {
        try runPartialStorageUploadProbe(allocator, false);
        try runPartialStorageUploadProbe(allocator, true);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--transient-storage")) {
        const previous = vulkan.backend.transient_snapshot_entries;
        defer vulkan.backend.transient_snapshot_entries = previous;
        for ([_]u32{ 512, 4096 }) |entries| {
            vulkan.backend.transient_snapshot_entries = entries;
            for ([_]bool{ false, true }) |timeline| try runTransientStorageProbe(allocator, timeline);
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--queued-device-uploads")) {
        for ([_]bool{ false, true }) |large| {
            for ([_]bool{ false, true }) |host_backing| {
                for ([_]bool{ false, true }) |fingerprint| try runQueuedDeviceUploadProbe(allocator, fingerprint, false, large, host_backing);
                try runQueuedDeviceUploadProbe(allocator, true, true, large, host_backing);
            }
        }
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--parallel-copy")) {
        try runParallelCopyProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inline-metadata")) {
        try runInlineMetadataBufferProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gds")) {
        try runGdsAtomicProbe(allocator);
        try runGdsWave64AppendProbe(allocator);
        try runGdsOrderedCountProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gds-memory")) {
        try runGdsMemoryProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gds-resident")) {
        try runGdsResidentProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-buffer")) {
        try runPackedBufferProbe(allocator);
        return;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--packed-channel-order")) {
        try runPackedChannelOrderProbe(allocator);
        return;
    }
    if (args.len == 1) {
        try runDepthStorageProbe(allocator);
        try runNormalizedColorProbe(allocator);
        try runPackedFloatProbe(allocator);
        try runSdwaProbe(allocator);
        try runCopyDataProbe(allocator);
    }
    var renderer = try vulkan.Renderer.init(allocator, .{ .enable_graphics_probe = true });
    defer renderer.deinit();
    if (args.len == 2 and std.mem.eql(u8, args[1], "--resource-workers"))
        poisonFreshScalarRing(&renderer);
    if (args.len == 3 and (std.mem.eql(u8, args[1], "--probe-spv") or std.mem.eql(u8, args[1], "--probe-spv-cached") or std.mem.eql(u8, args[1], "--probe-spv-no-opt"))) {
        const bytes = try std.Io.Dir.cwd().readFileAllocOptions(
            init.io,
            args[2],
            allocator,
            .limited(16 * 1024 * 1024),
            .of(u32),
            null,
        );
        defer allocator.free(bytes);
        if (bytes.len % @sizeOf(u32) != 0) return error.MisalignedSpirv;
        const cached = std.mem.eql(u8, args[1], "--probe-spv-cached");
        const disable_optimization = std.mem.eql(u8, args[1], "--probe-spv-no-opt");
        const started = std.Io.Clock.awake.now(init.io);
        if (cached) {
            try renderer.probeCachedComputeSpirv(std.mem.bytesAsSlice(u32, bytes));
        } else {
            try renderer.probeComputeSpirvCompilation(std.mem.bytesAsSlice(u32, bytes), disable_optimization);
        }
        const elapsed_ns = std.Io.Clock.awake.now(init.io).nanoseconds - started.nanoseconds;
        std.debug.print("compute SPIR-V pipeline compiled: {s} ({d} words, cache={s}, disable_optimization={any}, compile_ms={d})\n", .{
            args[2],
            bytes.len / @sizeOf(u32),
            if (cached) "loaded" else "none",
            disable_optimization,
            @divTrunc(elapsed_ns, std.time.ns_per_ms),
        });
        return;
    }
    var guest = GuestMemory{};
    // Later kernels reuse earlier attachment addresses for CPU-written input.
    // Expose those changes just as the game runner does, instead of leaving
    // the renderer with no way to distinguish them from retained GPU output.
    var memory = guest.interface();
    memory.fingerprint = GuestMemory.fingerprint;
    const backend = renderer.dcbBackend(memory);
    if (init.minimal.environ.containsUnempty(allocator, "PS5_IMAGE_SMOKE_ONLY") catch false) {
        try runStorageImageCopyKernel(allocator, &renderer, &guest, backend);
        try runComputeSampledImageKernel(allocator, &renderer, &guest, backend);
        try runCompressedArrayCopyKernel(allocator, &renderer, &guest, backend, false);
        try runCompressedArrayCopyKernel(allocator, &renderer, &guest, backend, true);
        std.debug.print(
            "images passed: storage copy, compute sample, compressed array fetch/gather, uniform output guard 0/1/0/1 with descriptor SGPR reuse\n",
            .{},
        );
        return;
    }
    const report = try renderer.smokeTest();

    const program_address = 0x100;
    guest.word(program_address, 0xf40c_0200); // s_load_dwordx8 s8:s15, s0:s1, 0
    guest.word(program_address + 4, 125 << 25);
    guest.word(program_address + 8, 0xe038_0000); // buffer_load_dwordx4 v0:v3, v0, s8:s11, 0
    guest.word(program_address + 12, 0x8002_0000);
    guest.word(program_address + 16, 0xe078_0000); // buffer_store_dwordx4 v0:v3, v0, s12:s15, 0
    guest.word(program_address + 20, 0x8003_0000);
    guest.word(program_address + 24, (@as(u32, 0x3f) << 25) | (@as(u32, 4) << 17) | (@as(u32, 1) << 9) | 255);
    guest.word(program_address + 28, 0x0000_00a5); // v_mov_b32 v4, 0xa5
    guest.word(program_address + 32, 0xe060_0010); // buffer_store_byte v4, offset:16
    guest.word(program_address + 36, 0x8003_0400);
    guest.word(program_address + 40, 0xe020_0010); // buffer_load_ubyte v5, offset:16
    guest.word(program_address + 44, 0x8003_0500);
    guest.word(program_address + 48, 0xe070_0014); // buffer_store_dword v5, offset:20
    guest.word(program_address + 52, 0x8003_0500);
    guest.word(program_address + 56, (@as(u32, 0x3f) << 25) | (@as(u32, 6) << 17) | (@as(u32, 1) << 9) | 255);
    guest.word(program_address + 60, 0xffff_ff80); // v_mov_b32 v6, -128
    guest.word(program_address + 64, 0xe060_0011); // buffer_store_byte v6, offset:17
    guest.word(program_address + 68, 0x8003_0600);
    guest.word(program_address + 72, 0xe024_0011); // buffer_load_sbyte v7, offset:17
    guest.word(program_address + 76, 0x8003_0700);
    guest.word(program_address + 80, 0xe070_0018); // buffer_store_dword v7, offset:24
    guest.word(program_address + 84, 0x8003_0700);
    guest.word(program_address + 88, (@as(u32, 0x3f) << 25) | (@as(u32, 8) << 17) | (@as(u32, 1) << 9) | 255);
    guest.word(program_address + 92, 0xffff_8001); // v_mov_b32 v8, -32767
    guest.word(program_address + 96, 0xe068_0012); // buffer_store_short v8, offset:18
    guest.word(program_address + 100, 0x8003_0800);
    guest.word(program_address + 104, 0xe02c_0012); // buffer_load_sshort v9, offset:18
    guest.word(program_address + 108, 0x8003_0900);
    guest.word(program_address + 112, 0xe070_001c); // buffer_store_dword v9, offset:28
    guest.word(program_address + 116, 0x8003_0900);
    guest.word(program_address + 120, (@as(u32, 0x3f) << 25) | (@as(u32, 10) << 17) | (@as(u32, 1) << 9) | 255);
    guest.word(program_address + 124, 2); // v_mov_b32 v10, index=2
    guest.word(program_address + 128, (@as(u32, 0x3f) << 25) | (@as(u32, 11) << 17) | (@as(u32, 1) << 9) | 255);
    guest.word(program_address + 132, 4); // v_mov_b32 v11, offset=4
    guest.word(program_address + 136, 0xe030_3000); // buffer_load_dword idxen offen v12, v[10:11], s8:s11
    guest.word(program_address + 140, 0x8002_0c0a);
    guest.word(program_address + 144, 0xe070_0020); // buffer_store_dword v12, offset:32
    guest.word(program_address + 148, 0x8003_0c00);
    guest.word(program_address + 152, 0xbf81_0000); // s_endpgm

    const first_storage_address = 0x1000;
    const second_storage_address = 0x1100;
    const storage_size = 64;
    @memset(guest.bytes[first_storage_address .. first_storage_address + storage_size], 0);
    @memset(guest.bytes[second_storage_address .. second_storage_address + storage_size], 0);
    const input_words = [_]u32{ 0x1122_3344, 0x5566_7788, 0x99aa_bbcc, 0xddee_ff00 };
    for (input_words, 0..) |word, index| guest.word(first_storage_address + index * 4, word);

    const descriptor_table = 0x300;
    const descriptors = [_][4]u32{
        .{ @intCast(first_storage_address), 4 << 16, storage_size / 4, 0 },
        .{ @intCast(second_storage_address), 4 << 16, storage_size / 4, 0 },
    };
    for (descriptors, 0..) |descriptor, descriptor_index| {
        for (descriptor, 0..) |word, word_index| {
            guest.word(descriptor_table + descriptor_index * 16 + word_index * 4, word);
        }
    }

    var state = gpu.State{};
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.programRegisterBase(), program_address >> 8);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, 0x213, 2 << 1);
    try state.writeRegister(.shader, 0x207, 1);
    try state.writeRegister(.shader, 0x208, 1);
    try state.writeRegister(.shader, 0x209, 1);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.userDataBase(), descriptor_table);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.userDataBase() + 1, 0);
    const stream = [_]u32{
        command(gpu.pm4.dispatch_direct, 4),
        1,
        1,
        1,
        0x41,
    };
    var executor = gpu.DcbExecutor{ .state = &state, .backend = backend, .allocator = allocator };
    _ = try executor.execute(&stream);
    _ = try executor.execute(&stream);
    if (renderer.translated_dispatches != 2 or renderer.pipeline_cache_misses != 1 or renderer.pipeline_cache_hits != 1) {
        return error.InvalidPipelineCacheResult;
    }

    for (input_words, 0..) |expected, index| {
        if (std.mem.readInt(u32, guest.bytes[second_storage_address + index * 4 ..][0..4], .little) != expected) {
            return error.TranslatedVectorWriteMismatch;
        }
    }
    const subword_results = [_]struct { offset: usize, expected: u32 }{
        .{ .offset = 20, .expected = 0x0000_00a5 },
        .{ .offset = 24, .expected = 0xffff_ff80 },
        .{ .offset = 28, .expected = 0xffff_8001 },
    };
    for (subword_results) |result| {
        if (std.mem.readInt(u32, guest.bytes[second_storage_address + result.offset ..][0..4], .little) != result.expected) {
            return error.TranslatedSubwordWriteMismatch;
        }
    }
    if (std.mem.readInt(u32, guest.bytes[second_storage_address + 32 ..][0..4], .little) != input_words[3]) {
        return error.TranslatedIndexedAddressMismatch;
    }
    var first_readback: [storage_size]u8 = undefined;
    var second_readback: [storage_size]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(first_storage_address, &first_readback);
    try renderer.readbackGuestStorageBuffer(second_storage_address, &second_readback);
    if (!std.mem.eql(u8, guest.bytes[first_storage_address .. first_storage_address + storage_size], &first_readback) or
        !std.mem.eql(u8, guest.bytes[second_storage_address .. second_storage_address + storage_size], &second_readback))
    {
        return error.StagedBufferMismatch;
    }

    const atomic_program_address = 0x200;
    guest.word(atomic_program_address, 0xf40c_0200); // s_load_dwordx8 s8:s15, s0:s1, 0
    guest.word(atomic_program_address + 4, 125 << 25);
    const atomic_steps = [_]struct { opcode: u32, value: u32 }{
        .{ .opcode = 0xe0c0_4000, .value = 5 }, // swap
        .{ .opcode = 0xe0c8_4000, .value = 2 }, // add -> 7
        .{ .opcode = 0xe0cc_4000, .value = 1 }, // sub -> 6
        .{ .opcode = 0xe0d4_4000, .value = 0xffff_fffd }, // smin -> -3
        .{ .opcode = 0xe0d8_4000, .value = 2 }, // umin -> 2
        .{ .opcode = 0xe0dc_4000, .value = 0xffff_fffc }, // smax -> 2
        .{ .opcode = 0xe0e0_4000, .value = 6 }, // umax -> 6
        .{ .opcode = 0xe0e4_4000, .value = 3 }, // and -> 2
        .{ .opcode = 0xe0e8_4000, .value = 8 }, // or -> 10
        .{ .opcode = 0xe0ec_4000, .value = 3 }, // xor -> 9, returns 10
    };
    var atomic_pc: usize = atomic_program_address + 8;
    for (atomic_steps) |step| {
        guest.word(atomic_pc, (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255); // v_mov_b32 v0, literal
        guest.word(atomic_pc + 4, step.value);
        guest.word(atomic_pc + 8, step.opcode);
        guest.word(atomic_pc + 12, 0x8002_0000);
        atomic_pc += 16;
    }
    guest.word(atomic_pc, 0xe070_0000); // buffer_store_dword v0, s12:s15
    guest.word(atomic_pc + 4, 0x8003_0000);
    guest.word(atomic_pc + 8, 0xbf81_0000);

    const atomic_storage_address = 0x1200;
    const atomic_return_address = 0x1300;
    const atomic_storage_size = 16;
    const atomic_initial = [_]u32{ 10, 20, 30, 40 };
    for (atomic_initial, 0..) |word, index| guest.word(atomic_storage_address + index * 4, word);
    @memset(guest.bytes[atomic_return_address .. atomic_return_address + atomic_storage_size], 0);

    const atomic_descriptor_table = 0x400;
    const add_thread_id: u32 = 1 << 23;
    const atomic_descriptors = [_][4]u32{
        .{ @intCast(atomic_storage_address), 4 << 16, atomic_storage_size / 4, add_thread_id },
        .{ @intCast(atomic_return_address), 4 << 16, atomic_storage_size / 4, add_thread_id },
    };
    for (atomic_descriptors, 0..) |descriptor, descriptor_index| {
        for (descriptor, 0..) |word, word_index| {
            guest.word(atomic_descriptor_table + descriptor_index * 16 + word_index * 4, word);
        }
    }

    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.programRegisterBase(), atomic_program_address >> 8);
    try state.writeRegister(.shader, 0x207, 4);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.userDataBase(), atomic_descriptor_table);
    _ = try executor.execute(&stream);
    _ = try executor.execute(&stream);
    if (renderer.translated_dispatches != 4 or renderer.pipeline_cache_misses != 2 or renderer.pipeline_cache_hits != 2) {
        return error.InvalidAtomicPipelineCacheResult;
    }
    for (atomic_initial, 0..) |_, index| {
        const atomic_value = std.mem.readInt(u32, guest.bytes[atomic_storage_address + index * 4 ..][0..4], .little);
        const returned_value = std.mem.readInt(u32, guest.bytes[atomic_return_address + index * 4 ..][0..4], .little);
        if (atomic_value != 9) return error.TranslatedAtomicWriteMismatch;
        if (returned_value != 10) return error.TranslatedAtomicReturnMismatch;
    }
    var atomic_readback: [atomic_storage_size]u8 = undefined;
    var return_readback: [atomic_storage_size]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(atomic_storage_address, &atomic_readback);
    try renderer.readbackGuestStorageBuffer(atomic_return_address, &return_readback);
    if (!std.mem.eql(u8, guest.bytes[atomic_storage_address .. atomic_storage_address + atomic_storage_size], &atomic_readback) or
        !std.mem.eql(u8, guest.bytes[atomic_return_address .. atomic_return_address + atomic_storage_size], &return_readback))
    {
        return error.AtomicStagedBufferMismatch;
    }

    const swizzle_program_address = 0x500;
    guest.word(swizzle_program_address, 0xf40c_0200); // s_load_dwordx8 s8:s15, s0:s1, 0
    guest.word(swizzle_program_address + 4, 125 << 25);
    guest.word(swizzle_program_address + 8, (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255);
    guest.word(swizzle_program_address + 12, 1); // v_mov_b32 v0, index 1
    guest.word(swizzle_program_address + 16, 0xe030_2004); // buffer_load_dword idxen v1, offset:4
    guest.word(swizzle_program_address + 20, 0x8002_0100);
    guest.word(swizzle_program_address + 24, 0xe070_2004); // buffer_store_dword idxen v1, offset:4
    guest.word(swizzle_program_address + 28, 0x8003_0100);
    guest.word(swizzle_program_address + 32, 0xe02c_0003); // buffer_load_sshort v2, offset:3
    guest.word(swizzle_program_address + 36, 0x8002_0200);
    guest.word(swizzle_program_address + 40, 0xe068_0003); // buffer_store_short v2, offset:3
    guest.word(swizzle_program_address + 44, 0x8003_0200);
    guest.word(swizzle_program_address + 48, 0xbf81_0000);

    const swizzle_input_address = 0x1400;
    const swizzle_output_address = 0x1500;
    const swizzle_storage_size = 64;
    const swizzle_marker: u32 = 0x1234_abcd;
    @memset(guest.bytes[swizzle_input_address .. swizzle_input_address + swizzle_storage_size], 0);
    @memset(guest.bytes[swizzle_output_address .. swizzle_output_address + swizzle_storage_size], 0);
    guest.bytes[swizzle_input_address + 3] = 0x80;
    guest.bytes[swizzle_input_address + 32] = 0xff;
    guest.word(swizzle_input_address + 36, swizzle_marker);

    const swizzle_descriptor_table = 0x600;
    const swizzled_stride_16: u32 = 0x8000_0000 | (16 << 16);
    const swizzle_descriptors = [_][4]u32{
        .{ @intCast(swizzle_input_address), swizzled_stride_16, swizzle_storage_size / 16, 0 },
        .{ @intCast(swizzle_output_address), swizzled_stride_16, swizzle_storage_size / 16, 0 },
    };
    for (swizzle_descriptors, 0..) |descriptor, descriptor_index| {
        for (descriptor, 0..) |word, word_index| {
            guest.word(swizzle_descriptor_table + descriptor_index * 16 + word_index * 4, word);
        }
    }

    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.programRegisterBase(), swizzle_program_address >> 8);
    try state.writeRegister(.shader, 0x207, 1);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.compute.userDataBase(), swizzle_descriptor_table);
    _ = try executor.execute(&stream);
    _ = try executor.execute(&stream);
    if (renderer.translated_dispatches != 6 or renderer.pipeline_cache_misses != 3 or renderer.pipeline_cache_hits != 3) {
        return error.InvalidSwizzlePipelineCacheResult;
    }
    if (guest.bytes[swizzle_output_address + 3] != 0x80 or
        guest.bytes[swizzle_output_address + 32] != 0xff)
    {
        return error.TranslatedCrossDwordShortMismatch;
    }
    if (std.mem.readInt(u32, guest.bytes[swizzle_output_address + 36 ..][0..4], .little) != swizzle_marker) {
        return error.TranslatedSwizzleAddressMismatch;
    }
    var swizzle_readback: [swizzle_storage_size]u8 = undefined;
    try renderer.readbackGuestStorageBuffer(swizzle_output_address, &swizzle_readback);
    if (!std.mem.eql(u8, guest.bytes[swizzle_output_address .. swizzle_output_address + swizzle_storage_size], &swizzle_readback)) {
        return error.SwizzleStagedBufferMismatch;
    }

    const draw_stream = [_]u32{
        command(gpu.pm4.draw_index_auto, 2),
        3,
        0,
    };
    const draw_result = try executor.execute(&draw_stream);
    if (draw_result.draws != 1 or renderer.draw_callbacks != 1 or renderer.translated_draws != 1) {
        return error.InvalidGraphicsProbeDrawResult;
    }
    if (renderer.graphics_probe_colored_pixels == 0 or renderer.last_draw_error != null) {
        return error.InvalidGraphicsProbeFrame;
    }

    const vertex_program_address = 0x700;
    var vertex_pc: usize = vertex_program_address;
    guest.word(vertex_pc, vop1(0x06, 1, 261)); // v_cvt_f32_u32 v1, v5 (Prospero VertexIndex)
    vertex_pc += 4;
    guest.word(vertex_pc, vop1(0x01, 2, 255)); // v_mov_b32 v2, 1.0
    guest.word(vertex_pc + 4, 0x3f80_0000);
    vertex_pc += 8;
    guest.word(vertex_pc, vop2(0x04, 3, 1, 2)); // v_sub_f32 v3, v1, v2
    vertex_pc += 4;
    guest.word(vertex_pc, vop1(0x01, 4, 255)); // v_mov_b32 v4, 0.75
    guest.word(vertex_pc + 4, 0x3f40_0000);
    vertex_pc += 8;
    guest.word(vertex_pc, vop2(0x08, 5, 3, 4)); // x = (index - 1) * 0.75
    vertex_pc += 4;
    guest.word(vertex_pc, vop2(0x08, 6, 3, 3)); // square(index - 1)
    vertex_pc += 4;
    guest.word(vertex_pc, vop1(0x01, 7, 255)); // v_mov_b32 v7, -1.5
    guest.word(vertex_pc + 4, 0xbfc0_0000);
    vertex_pc += 8;
    guest.word(vertex_pc, vop2(0x08, 6, 6, 7));
    vertex_pc += 4;
    guest.word(vertex_pc, vop1(0x01, 8, 255)); // v_mov_b32 v8, 0.75
    guest.word(vertex_pc + 4, 0x3f40_0000);
    vertex_pc += 8;
    guest.word(vertex_pc, vop2(0x03, 6, 6, 8)); // y = 0.75 - 1.5 * square
    vertex_pc += 4;
    guest.word(vertex_pc, vop1(0x01, 7, 255)); // v_mov_b32 v7, 0.0
    guest.word(vertex_pc + 4, 0);
    vertex_pc += 8;
    guest.word(vertex_pc, vop1(0x01, 8, 255)); // v_mov_b32 v8, 1.0
    guest.word(vertex_pc + 4, 0x3f80_0000);
    vertex_pc += 8;
    guest.word(vertex_pc, 0xf800_08cf); // exp pos0, v5, v6, v7, v8 done
    guest.word(vertex_pc + 4, 0x0807_0605);
    guest.word(vertex_pc + 8, 0xbf81_0000); // s_endpgm

    const fragment_program_address = 0x900;
    const fragment_colors = [_]u32{ 0x3f80_0000, 0x3e80_0000, 0x3dcc_cccd, 0x3f80_0000 };
    var fragment_pc: usize = fragment_program_address;
    for (fragment_colors, 0..) |color, register| {
        guest.word(fragment_pc, vop1(0x01, @intCast(register), 255));
        guest.word(fragment_pc + 4, color);
        fragment_pc += 8;
    }
    guest.word(fragment_pc, 0xf800_080f); // exp mrt0, v0, v1, v2, v3 done
    guest.word(fragment_pc + 4, 0x0302_0100);
    guest.word(fragment_pc + 8, 0xbf81_0000);

    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase(), vertex_program_address >> 8);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.vertex.programRegisterBase() + 1, 0);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase(), fragment_program_address >> 8);
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.programRegisterBase() + 1, 0);
    const color_target_address = 0x2000;
    @memset(guest.bytes[color_target_address .. color_target_address + vulkan.graphics_probe_width * vulkan.graphics_probe_height * 4], 0);
    try state.writeRegister(.context, 0x318, color_target_address >> 8);
    try state.writeRegister(.context, 0x319, vulkan.graphics_probe_width / 8 - 1);
    try state.writeRegister(.context, 0x31b, 0);
    try state.writeRegister(.context, 0x31c, 10 << 2); // COLOR_8_8_8_8, unorm, no compression
    try state.writeRegister(.context, 0x31d, 0);
    try state.writeRegister(.context, 0x390, 0);
    try state.writeRegister(.context, 0x3b0, ((vulkan.graphics_probe_width - 1) << 14) | (vulkan.graphics_probe_height - 1));
    try state.writeRegister(.context, 0x3b8, 1 << 24); // one layer, linear tile mode
    try state.writeRegister(.context, 0x08e, 0xf);
    try state.writeRegister(.context, 0x00c, 0);
    try state.writeRegister(.context, 0x00d, vulkan.graphics_probe_width | (vulkan.graphics_probe_height << 16));
    try state.writeRegister(.context, 0x094, 1 << 31);
    try state.writeRegister(.context, 0x095, vulkan.graphics_probe_width | (vulkan.graphics_probe_height << 16));
    const viewport = [_]f32{ 32, 32, 32, 32, 1, 0 };
    for (viewport, 0..) |value, index| {
        try state.writeRegister(.context, 0x10f + @as(u32, @intCast(index)), @bitCast(value));
    }
    try state.writeRegister(.context, 0x1e0, 0);
    try state.writeRegister(.context, 0x200, 0);
    try state.writeRegister(.context, 0x202, (0xcc << 16) | (1 << 4)); // normal color mode, copy ROP
    try state.writeRegister(.context, 0x204, 0);
    try state.writeRegister(.context, 0x205, 0);
    _ = try executor.execute(&draw_stream);
    _ = try executor.execute(&draw_stream);
    // Direct executor smoke streams have no RELEASE_MEM/flip boundary between
    // these draws and the host assertion. Materialize explicitly: production
    // command streams reach the same fence through their ordering packets.
    try renderer.flushPendingGuestWrites();
    if (renderer.draw_callbacks != 3 or renderer.translated_draws != 3 or renderer.guest_graphics_draws != 2) {
        return error.InvalidGuestGraphicsDrawResult;
    }
    if (renderer.graphics_pipeline_cache_misses != 2 or renderer.graphics_pipeline_cache_hits != 1) {
        return error.InvalidGraphicsPipelineCacheResult;
    }
    if (renderer.graphics_probe_colored_pixels == 0 or renderer.last_draw_error != null) {
        return error.InvalidGuestGraphicsFrame;
    }
    const target_center = color_target_address +
        (vulkan.graphics_probe_height / 2 * vulkan.graphics_probe_width + vulkan.graphics_probe_width / 2) * 4;
    const target_pixel = guest.bytes[target_center..][0..4];
    if (target_pixel[0] < 200 or target_pixel[1] < 40 or target_pixel[1] > 100 or
        target_pixel[2] > 80 or target_pixel[3] != 255)
    {
        std.debug.print(
            "guest color target mismatch: rgba=({d},{d},{d},{d})\n",
            .{ target_pixel[0], target_pixel[1], target_pixel[2], target_pixel[3] },
        );
        return error.InvalidGuestColorTargetWriteback;
    }

    const texture_address = 0x9000;
    const texture_width = 4;
    const texture_height = 4;
    const texture_pitch = 64;
    const texture_color = [4]u8{ 16, 220, 40, 255 };
    @memset(guest.bytes[texture_address .. texture_address + texture_pitch * texture_height * 4], 0);
    for (0..texture_height) |y| {
        for (0..texture_width) |x| {
            const offset = texture_address + (y * texture_pitch + x) * 4;
            @memcpy(guest.bytes[offset..][0..4], &texture_color);
        }
    }
    const encoded_texture_address = texture_address >> 8;
    const image_descriptor = [_]u32{
        encoded_texture_address,
        (56 << 20) | ((texture_width - 1) << 30),
        (texture_height - 1) << 14,
        0x9000_0fac, // 2D, linear, RGBA destination select
        texture_pitch - 1,
        0,
        0,
        0,
    };
    for (image_descriptor, 0..) |word, index| {
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase() + @as(u32, @intCast(index)), word);
    }
    for (0..4) |index| {
        try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase() + 8 + @as(u32, @intCast(index)), 0);
    }
    try state.writeRegister(.shader, gpu.resources.ShaderStage.pixel.userDataBase() - 1, 12 << 1);
    fragment_pc = fragment_program_address;
    guest.word(fragment_pc, vop1(0x01, 0, 255)); // u = 0.5
    guest.word(fragment_pc + 4, 0x3f00_0000);
    fragment_pc += 8;
    guest.word(fragment_pc, vop1(0x01, 1, 255)); // v = 0.5
    guest.word(fragment_pc + 4, 0x3f00_0000);
    fragment_pc += 8;
    guest.word(fragment_pc, 0xf080_0f08); // image_sample dim:2d dmask:xyzw
    guest.word(fragment_pc + 4, 0x0040_0200); // v2:v5, v0:v1, s0:s7, s8:s11
    fragment_pc += 8;
    guest.word(fragment_pc, 0xf800_080f); // exp mrt0, v2, v3, v4, v5 done
    guest.word(fragment_pc + 4, 0x0504_0302);
    guest.word(fragment_pc + 8, 0xbf81_0000);
    _ = try executor.execute(&draw_stream);
    try renderer.flushPendingGuestWrites();
    // The first two resident draws materialize as one latest-target writeback;
    // the textured draw adds the second. Per-draw synchronous submission used
    // to produce three redundant guest copies here.
    if (renderer.guest_graphics_draws != 3 or renderer.translated_draws != 4 or
        renderer.graphics_pipeline_cache_misses != 3 or renderer.guest_color_target_writes != 2 or
        renderer.sampled_image_uploads != 1)
    {
        return error.InvalidTexturedGraphicsDrawResult;
    }
    if (!std.mem.eql(u8, target_pixel, &texture_color)) return error.InvalidSampledTextureColor;

    var present_probe = PresentProbe{};
    renderer.setPresentationSink(.{ .context = &present_probe, .present = PresentProbe.present });
    const label_address = 0x7000;
    const sync_and_flip = [_]u32{
        customCommand(gpu.pm4.custom.acquire_mem, 7),
        0x8000_0001,
        0x20,
        0,
        0x10,
        0,
        3,
        0x388,
        customCommand(gpu.pm4.custom.write_data, 4),
        5,
        label_address,
        0,
        0x1122_3344,
        customCommand(gpu.pm4.custom.wait_mem_32, 6),
        label_address,
        0,
        0xffff_ffff,
        0x1122_3344,
        0x13,
        1,
        customCommand(gpu.pm4.custom.release_mem, 7),
        0x28 | (5 << 8),
        1 << 29,
        label_address + 0x10,
        0,
        0xaabb_ccdd,
        0,
        0,
        customCommand(gpu.pm4.custom.release_mem, 7),
        0x28 | (5 << 8),
        3 << 29,
        label_address + 0x18,
        0,
        0,
        0,
        0,
        command(gpu.pm4.event_write, 1),
        0x20,
        customCommand(gpu.pm4.custom.flip, 5),
        1,
        0,
        1,
        0x89ab_cdef,
        0x0123_4567,
    };
    const sync_result = try executor.execute(&sync_and_flip);
    if (sync_result.status != .complete or renderer.acquire_callbacks != 1 or
        renderer.write_data_callbacks != 1 or renderer.wait_callbacks != 1 or
        renderer.release_callbacks != 2 or renderer.event_callbacks != 1 or
        renderer.flip_callbacks != 1 or renderer.presented_frames != 1)
    {
        return error.InvalidVulkanSynchronizationCallbacks;
    }
    if (std.mem.readInt(u32, guest.bytes[label_address..][0..4], .little) != 0x1122_3344 or
        std.mem.readInt(u32, guest.bytes[label_address + 0x10 ..][0..4], .little) != 0xaabb_ccdd)
    {
        return error.InvalidVulkanLabelWrite;
    }
    if (std.mem.readInt(u64, guest.bytes[label_address + 0x18 ..][0..8], .little) == 0) {
        return error.InvalidVulkanTimestampWrite;
    }
    if (present_probe.calls != 1 or present_probe.width != vulkan.graphics_probe_width or
        present_probe.height != vulkan.graphics_probe_height or
        present_probe.argument != 0x0123_4567_89ab_cdef or
        !std.mem.eql(u8, &present_probe.center, target_pixel))
    {
        return error.InvalidPresentedFrame;
    }

    if (args.len == 2 and std.mem.eql(u8, args[1], "--resource-workers")) {
        // Force the worker implementation for its worker-count assertions.
        // The default shared owner walk legitimately submits no worker jobs.
        renderer.resource_preparation.share_scalar_walks = false;
        for ([_]usize{ 0, 1, 2, 4, 4 }, 0..) |workers, mode| {
            renderer.resource_preparation.worker_limit = workers;
            renderer.resource_preparation.adaptive = mode == 4;
            // Exercise the worker path even for this deliberately tiny shader.
            renderer.resource_preparation.minimum_steps = 0;
            const before = renderer.resource_preparation.stats;
            try runFragmentScalarReuseProbe(allocator, &renderer, &guest, backend, &state, color_target_address);
            if (workers != 0) {
                try std.testing.expect(renderer.resource_preparation.stats.submitted >= before.submitted + 2);
                try std.testing.expect(renderer.resource_preparation.stats.used >= before.used + 4);
                try std.testing.expectEqual(before.fallback, renderer.resource_preparation.stats.fallback);
            }
        }
        renderer.resource_preparation.share_scalar_walks = true;
        renderer.resource_preparation.worker_limit = 0;
        const before_shared = renderer.resource_preparation.stats.shared_walks;
        try runFragmentScalarReuseProbe(allocator, &renderer, &guest, backend, &state, color_target_address);
        try std.testing.expect(renderer.resource_preparation.stats.shared_walks >= before_shared + 2);
        std.debug.print("resource workers passed: serial/1/2/4/adaptive/shared Vulkan pixels, changed textures and scalar values, T#/S#/V# register lifetimes\n", .{});
    } else try runFragmentScalarReuseProbe(allocator, &renderer, &guest, backend, &state, color_target_address);
    try runFragmentStorageProbe(allocator, &renderer, &guest, backend, &state, color_target_address);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--resource-workers")) return;
    try runIndexedCopyKernel(allocator, &renderer, &guest, backend);
    try runStorageImageCopyKernel(allocator, &renderer, &guest, backend);

    try runQueuedBufferReuseProbe(allocator, true, false, 0, 0);

    var output_buffer: [1024]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &output_buffer);
    const writer = &output.interface;
    try writer.print(
        "Vulkan {d}.{d}.{d}: {s}\n" ++
            "device API {d}.{d}.{d}, queue family {d}, validation {s}\n" ++
            "headless smoke passed: {d} compute dispatch, {d} staging bytes copied and verified\n" ++
            "translated RDNA2 passed: {d} dispatches, pipelines {d}/{d} miss/hit, buffers {d}/{d} miss/hit\n" ++
            "graphics DCB probe passed: 1 diagnostic + {d} guest draws, pipelines {d}/{d} miss/hit\n" ++
            "guest RDNA2 frame passed: {d} colored pixels in {d}x{d} RGBA8 target\n" ++
            "sampled image passed: {d} guest texture upload\n" ++
            "storage image passed: 4x4 RGBA8_UINT load/store and guest writeback\n" ++
            "PM4 synchronization + SetFlip passed: {d} presented frame\n",
        .{
            vulkan.api.apiMajor(renderer.loader_api_version),
            vulkan.api.apiMinor(renderer.loader_api_version),
            vulkan.api.apiPatch(renderer.loader_api_version),
            renderer.device_info.name(),
            vulkan.api.apiMajor(renderer.device_info.api_version),
            vulkan.api.apiMinor(renderer.device_info.api_version),
            vulkan.api.apiPatch(renderer.device_info.api_version),
            report.queue_family_index,
            if (renderer.validation_enabled) "on" else "off",
            report.compute_dispatches,
            report.bytes_copied,
            renderer.translated_dispatches,
            renderer.pipeline_cache_misses,
            renderer.pipeline_cache_hits,
            renderer.buffer_cache_misses,
            renderer.buffer_cache_hits,
            renderer.guest_graphics_draws,
            renderer.graphics_pipeline_cache_misses,
            renderer.graphics_pipeline_cache_hits,
            renderer.graphics_probe_colored_pixels,
            vulkan.graphics_probe_width,
            vulkan.graphics_probe_height,
            renderer.sampled_image_uploads,
            renderer.presented_frames,
        },
    );
    try writer.flush();
}
