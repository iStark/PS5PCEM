// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Rebind an interleaved mesh without interpreting the same four V# loads
//! again. The two verified Raiden IV prologs use USER_DATA[4:5] only as the
//! base of a five-entry AGC table. Attribute offsets come from a different,
//! unchanged table. Every new draw still reads and stages its own vertices.
const std = @import("std");
const gpu = @import("gpu");
const Register = gpu.ShaderSpirvScalarRegister;
pub const Table = [5][4]u32;

pub fn tableAddress(bindings: *const gpu.ShaderBindings) ?u64 {
    if (bindings.user_data_count != 8 or bindings.scalar_user_data_base != 8 or
        bindings.user_data[5] > 0xffff or bindings.user_data[4] & 15 != 0) return null;
    return @as(u64, bindings.user_data[5]) << 32 | bindings.user_data[4];
}

pub fn verified(vs: []const u32, ps: []const u32) bool {
    // Restrict relocation to the shader pairs audited for direct SMEM,
    // dynamic scalar uploads and no address-dependent flow or other reads.
    const fragment: u64 = switch (std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(vs))) {
        0x8f19a3b0f6869914 => 0x3220d092598c9fda,
        0xa331ca9275471c58 => 0x8725e883b299803e,
        else => return false,
    };
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(ps)) == fragment;
}

pub const Plan = struct {
    const Attribute = struct {
        entry: u8,
        scalar: u8,
        stride_high: u32,
        format: u32,
    };
    attributes: [4]Attribute,

    pub fn capture(base: u64, scalar: *const gpu.ScalarEvaluation, registers: []const Register, storage: anytype) ?Plan {
        var plan: Plan = undefined;
        var found: u8 = 0;
        var first: usize = 0;
        for (scalar.loadSlice()) |*load| {
            defer first += load.word_count;
            if (load.address < base or load.address - base >= @sizeOf(Table)) continue;
            if (load.word_count != 4 or load.address & 15 != 0 or first + 4 > registers.len or first > 252) return null;
            const words = load.values[0..4];
            for (registers[first..][0..4], 0..) |reg, i| {
                if (reg.producer_pc != load.pc or reg.register != load.destination + i or reg.value != words[i]) return null;
            }
            const desc = gpu.resources.decodeBufferDescriptor(words) catch return null;
            if (desc.stride != 40 or desc.size_bytes == 0 or desc.size_bytes > 4096) return null;
            const slot = for (1..5) |i| {
                if (storage.occupied[i] and storage.addresses[i] == desc.address and storage.sizes[i] == desc.size_bytes) break i;
            } else return null;
            const bit = @as(u8, 1) << @intCast(slot - 1);
            if (found & bit != 0) return null;
            found |= bit;
            plan.attributes[slot - 1] = .{
                .entry = @intCast((load.address - base) / 16),
                .scalar = @intCast(first),
                .stride_high = words[1],
                .format = words[3],
            };
        }
        if (found != 15) return null;
        var indexed: u8 = 0;
        for (storage.mappings[0..storage.mapping_count]) |mapping| {
            if (mapping.descriptor_index == 0) continue;
            if (mapping.descriptor_index > 4 or !mapping.use_vertex_index or mapping.stride != 40 or
                mapping.soffset_value != 0 or mapping.lookup != null or mapping.candidate_words != null) return null;
            indexed |= @as(u8, 1) << @intCast(mapping.descriptor_index - 1);
        }
        return if (indexed == 15) plan else null;
    }

    pub const Mesh = struct {
        table: Table,
        base: u64,
        offsets: [4]u8,
        size: usize,
        span: usize,
    };

    pub fn resolve(self: *const Plan, table: *const Table, maximum_index: u64) ?Mesh {
        var addresses: [4]u64 = undefined;
        const records = table[self.attributes[0].entry][2];
        if (records <= maximum_index or records > 4096 / 40) return null;
        const size = @as(usize, records) * 40;
        var base: u64 = std.math.maxInt(u64);
        for (self.attributes, 0..) |attr, i| {
            const words = table[attr.entry];
            if (words[1] != attr.stride_high or words[3] != attr.format or words[2] != records) return null;
            addresses[i] = @as(u64, words[1] & 0xffff) << 32 | words[0];
            base = @min(base, addresses[i]);
        }
        var offsets: [4]u8 = undefined;
        var span = size;
        for (addresses, 0..) |address, i| {
            if (address - base >= 40) return null;
            offsets[i] = @intCast(address - base);
            span = @max(span, size + offsets[i]);
        }
        if (base == 0 or span > 4096 or base + span > 1 << 48) return null;
        return .{ .table = table.*, .base = base, .offsets = offsets, .size = size, .span = span };
    }

    pub fn patch(self: *const Plan, mesh: *const Mesh, registers: []Register) void {
        for (self.attributes) |attr| {
            for (registers[attr.scalar..][0..4], mesh.table[attr.entry]) |*reg, word| reg.value = word;
        }
    }
};

test "streamed vertex tables preserve instruction order and check each new extent and format" {
    var plan: Plan = undefined;
    var table: Table = @splat(@splat(0));
    for ([_]u8{ 1, 0, 4, 3 }, 0..) |entry, i| {
        plan.attributes[i] = .{ .entry = entry, .scalar = @intCast(i * 4), .stride_high = 40 << 16, .format = 0x16204 };
        table[entry] = .{ 0x1000 + @as(u32, entry) * 4, 40 << 16, 14, 0x16204 };
    }
    var registers = [_]Register{.{ .register = 0, .value = 0 }} ** 16;
    const mesh = plan.resolve(&table, 13).?;
    plan.patch(&mesh, &registers);
    try std.testing.expectEqual(@as(u32, 0x1004), registers[0].value);
    try std.testing.expectEqual(@as(u32, 0x1010), registers[8].value);
    try std.testing.expectEqual(@as(usize, 560), mesh.size);
    try std.testing.expectEqual(@as(usize, 576), mesh.span);
    try std.testing.expectEqualSlices(u8, &.{ 4, 0, 16, 12 }, &mesh.offsets);
    table[4][2] = 4;
    try std.testing.expect(plan.resolve(&table, 4) == null);
    try std.testing.expect(plan.resolve(&table, 3) == null);
    for (&table) |*words| words[2] = 4;
    try std.testing.expect(plan.resolve(&table, 4) == null);
    try std.testing.expectEqual(@as(usize, 160), plan.resolve(&table, 3).?.size);
    table[4][0] += 40;
    try std.testing.expect(plan.resolve(&table, 3) == null);
    table[4][0] -= 40;
    table[4][3] ^= 1;
    try std.testing.expect(plan.resolve(&table, 3) == null);
}
