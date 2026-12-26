// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Conservative bounds for scalar table indices guarded by unsigned branches.
const std = @import("std");
const rdna2 = @import("rdna2");
const Instruction = rdna2.Instruction;
const Graph = rdna2.control_flow.Graph;
const maximum_blocks = 1024;

/// Only immutable shader queries use this cache. Guest-dependent limits and
/// descriptor contents remain dispatch-local. Also permits a native A/B run.
pub var static_query_cache_enabled = std.atomic.Value(bool).init(true);

/// Exact-key front caches for immutable queries only. The existing bounded
/// maps remain authoritative, including allocation-failure behavior.
pub export var scalar_query_front_cache: bool = true;
pub export var wide_scalar_query_front_cache: bool = true;

const Location = struct { register: u32, lane: ?u32 = null };
pub const Definition = struct { instruction: usize, component: u32 };

fn immediate(op: rdna2.Operand) ?u32 {
    return switch (op.kind) {
        .integer_inline_constant, .literal_constant => op.value,
        else => null,
    };
}

fn blockAt(graph: *const Graph, index: usize) ?u32 {
    for (graph.blocks.items) |block| {
        if (index >= block.first_instruction and index < block.first_instruction + block.instruction_count) return block.index;
    }
    return null;
}

fn writes(inst: Instruction, location: Location) bool {
    if (inst.opcode == .unknown) return true;
    if (location.lane != null and rdna2.relative_vector_moves.destinationRelative(inst.opcode)) return true;
    if (location.lane == null and location.register >= 126 and location.register <= 127) {
        switch (inst.opcode) {
            .s_and_saveexec_b64, .s_orn2_saveexec_b64, .s_andn1_saveexec_b64 => return true,
            .s_and_saveexec_b32, .s_andn1_saveexec_b32, .s_orn2_saveexec_b32 => if (location.register == 126) return true,
            else => {},
        }
    }
    const kind: rdna2.OperandKind = if (location.lane != null) .vgpr else .sgpr;
    if (location.lane) |lane| {
        if (inst.opcode == .v_writelane_b32 and inst.dst.kind == .vgpr and inst.dst.reg == location.register) {
            return if (lane == std.math.maxInt(u32)) true else if (immediate(inst.src1)) |written| written == lane else true;
        }
    }
    for ([_]rdna2.Operand{ inst.dst, inst.dst2 }) |dst| {
        const register: ?usize = if (kind == .sgpr) @import("scalar_provenance.zig").scalarRegisterIndex(dst) else if (dst.kind == kind) @as(usize, dst.reg) else null;
        const first = register orelse continue;
        if (location.register < first) continue;
        if (location.register == first) return true;
        // Most VALU instructions cannot write the requested SGPR at all.
        // Classify wider destinations only after checking the register bank
        // and base; DS pairs retain their conservative minimum width.
        const width = @max(inst.data_words, if (inst.family == .ds) @as(u8, 4) else if (std.mem.endsWith(u8, @tagName(inst.opcode), "64")) @as(u8, 2) else 1);
        const vector_mask = dst.kind == .vcc_lo and switch (inst.family) {
            .vop1, .vop2, .vop3, .vop3p, .vopc => true,
            else => false,
        };
        const destination_width = if (vector_mask) @max(width, 2) else width;
        if (location.register - first < destination_width) return true;
    }
    return false;
}

test "relative vector destinations are reaching clobbers beyond their encoded base" {
    for ([_]rdna2.Opcode{ .v_movreld_b32, .v_movrelsd_b32, .v_movrelsd_2_b32 }) |opcode| {
        const inst = Instruction{ .opcode = opcode, .dst = .{ .kind = .vgpr, .reg = 4 } };
        try std.testing.expect(writes(inst, .{ .register = 200, .lane = 0 }));
        try std.testing.expect(!writes(inst, .{ .register = 4 }));
    }
}

/// Require the same reaching definition on every predecessor, including loop
/// back edges. A lexical last-write search can incorrectly trust a skipped
/// assignment or a register changed on a previous loop iteration.
const ReachingDefinitions = struct { items: [32]usize = undefined, count: usize = 0, entry: bool = false, origin: bool = false };

/// Pruned shader blocks retain their byte positions as NOPs. Their fallthrough
/// edges must not introduce definitions into code reachable from the entry.
pub fn reachableBlocks(graph: *const Graph) ?[maximum_blocks]bool {
    if (graph.blocks.items.len == 0 or graph.blocks.items.len > maximum_blocks) return null;
    // Resource recovery asks this question for many individual SGPR words.
    // Index the outgoing edges once per query instead of scanning every edge
    // again for each reached block. Decoded blocks have at most two successors;
    // retain the general scan for larger externally constructed graphs.
    const no_edge = std.math.maxInt(u32);
    var first_edge: [maximum_blocks]u32 = undefined;
    var next_edge: [maximum_blocks * 2]u32 = undefined;
    // Tiny graphs are cheaper to scan than to initialize another index.
    const indexed = graph.blocks.items.len >= 32 and graph.edges.items.len <= next_edge.len;
    if (indexed) @memset(first_edge[0..graph.blocks.items.len], no_edge);
    for (graph.edges.items, 0..) |edge, index| {
        if (edge.from >= graph.blocks.items.len or edge.to >= graph.blocks.items.len) return null;
        if (indexed) {
            next_edge[index] = first_edge[edge.from];
            first_edge[edge.from] = @intCast(index);
        }
    }
    var reached: [maximum_blocks]bool = @splat(false);
    var queue: [maximum_blocks]u32 = undefined;
    reached[0] = true;
    queue[0] = 0;
    var length: usize = 1;
    var cursor: usize = 0;
    while (cursor < length) : (cursor += 1) {
        if (indexed) {
            var index = first_edge[queue[cursor]];
            while (index != no_edge) : (index = next_edge[index]) {
                const target = graph.edges.items[index].to;
                if (reached[target]) continue;
                reached[target] = true;
                queue[length] = target;
                length += 1;
            }
            continue;
        }
        for (graph.edges.items) |edge| {
            if (edge.from != queue[cursor] or reached[edge.to]) continue;
            reached[edge.to] = true;
            queue[length] = edge.to;
            length += 1;
        }
    }
    return reached;
}

test "resource reachability handles unordered edges, cycles and disconnected blocks" {
    var graph = Graph{};
    defer graph.deinit(std.testing.allocator);
    for (0..64) |index| try graph.blocks.append(std.testing.allocator, .{
        .index = @intCast(index),
        .start_pc = @intCast(index * 4),
        .end_pc = @intCast(index * 4 + 4),
        .first_instruction = @intCast(index),
        .instruction_count = 1,
    });
    for ([_][2]u32{ .{ 3, 1 }, .{ 5, 4 }, .{ 0, 2 }, .{ 1, 3 }, .{ 2, 1 }, .{ 0, 2 }, .{ 4, 3 } }) |edge|
        try graph.edges.append(std.testing.allocator, .{ .from = edge[0], .to = edge[1], .kind = .branch });
    const indexed = reachableBlocks(&graph).?;
    try std.testing.expectEqualSlices(bool, &.{ true, true, true, true, false, false }, indexed[0..6]);
    for (indexed[6..]) |reached| try std.testing.expect(!reached);
    // The fallback for graphs exceeding the decoder's edge ceiling must
    // preserve the same result, including duplicate incoming edges.
    for (0..maximum_blocks * 2) |_| try graph.edges.append(std.testing.allocator, .{ .from = 3, .to = 1, .kind = .branch });
    try std.testing.expectEqual(indexed, reachableBlocks(&graph).?);
    try graph.edges.append(std.testing.allocator, .{ .from = 0, .to = 64, .kind = .branch });
    try std.testing.expectEqual(null, reachableBlocks(&graph));
}

fn reachingDefinitions(instructions: []const Instruction, graph: *const Graph, before: usize, location: Location) ?ReachingDefinitions {
    return reachingDefinitionsUntil(instructions, graph, before, location, null);
}

fn reachingDefinitionsUntil(instructions: []const Instruction, graph: *const Graph, before: usize, location: Location, origin: ?usize) ?ReachingDefinitions {
    const reachable = reachableBlocks(graph) orelse return null;
    return reachingDefinitionsWithReachability(instructions, graph, before, location, origin, &reachable);
}

fn reachingDefinitionsWithReachability(instructions: []const Instruction, graph: *const Graph, before: usize, location: Location, origin: ?usize, reachable: *const [maximum_blocks]bool) ?ReachingDefinitions {
    const first_block = blockAt(graph, before) orelse return null;
    if (!reachable[first_block]) return null;
    var visited: [maximum_blocks]bool = @splat(false);
    var queue: [maximum_blocks]u32 = undefined;
    var count: usize = 0;
    var cursor: usize = 0;
    var result = ReachingDefinitions{};
    var block_index = first_block;
    var end = before;
    while (true) {
        const block = graph.blocks.items[block_index];
        var found = false;
        while (end > block.first_instruction) {
            end -= 1;
            if (end == origin) {
                result.origin = true;
                found = true;
                break;
            }
            if (!writes(instructions[end], location)) continue;
            if (std.mem.indexOfScalar(usize, result.items[0..result.count], end) == null) {
                if (result.count == result.items.len) return null;
                result.items[result.count] = end;
                result.count += 1;
            }
            found = true;
            break;
        }
        if (!found) {
            if (block_index == 0) result.entry = true;
            var has_predecessor = false;
            for (graph.edges.items) |edge| {
                if (edge.to != block_index or !reachable[edge.from]) continue;
                has_predecessor = true;
                if (visited[edge.from]) continue;
                visited[edge.from] = true;
                queue[count] = edge.from;
                count += 1;
            }
            if (!has_predecessor and block_index != 0) return null;
        }
        if (cursor == count) break;
        block_index = queue[cursor];
        cursor += 1;
        const next = graph.blocks.items[block_index];
        end = next.first_instruction + next.instruction_count;
    }
    return result;
}

fn reachingDefinition(instructions: []const Instruction, graph: *const Graph, before: usize, location: Location) ?usize {
    const definitions = reachingDefinitions(instructions, graph, before, location) orelse return null;
    return if (!definitions.entry and definitions.count == 1) definitions.items[0] else null;
}

pub const ScalarDefinition = union(enum) { entry, instruction: usize };

pub const ScalarOrigin = struct { definition: ScalarDefinition, register: u32 };

/// A compiler can borrow an SGPR after saving it with WRITELANE. At a join,
/// the original load and a READLANE restore are distinct writers of the same
/// resource word. Follow only proven constant-lane saves; every incoming path
/// must name the identical original word, without relying on current values.
pub fn savedScalarOrigin(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32) ?ScalarOrigin {
    const Query = struct { before: usize, register: u32 };
    var pending: [256]Query = undefined;
    pending[0] = .{ .before = before, .register = register };
    var count: usize = 1;
    var cursor: usize = 0;
    var result: ?ScalarOrigin = null;
    while (cursor < count) : (cursor += 1) {
        const query = pending[cursor];
        const incoming = reachingDefinitions(instructions, graph, query.before, .{ .register = query.register }) orelse return null;
        if (incoming.entry) {
            const entry = ScalarOrigin{ .definition = .entry, .register = query.register };
            if (result) |previous| {
                if (!std.meta.eql(previous, entry)) return null;
            } else result = entry;
        }
        for (incoming.items[0..incoming.count]) |index| {
            const inst = instructions[index];
            if (inst.opcode != .v_readlane_b32) {
                const origin = ScalarOrigin{ .definition = .{ .instruction = index }, .register = query.register };
                if (result) |previous| {
                    if (!std.meta.eql(previous, origin)) return null;
                } else result = origin;
                continue;
            }
            if (inst.src0.kind != .vgpr or inst.src0.absolute or inst.src0.negate or inst.src0.dpp) return null;
            const lane = immediate(inst.src1) orelse return null;
            if (lane >= 64) return null;
            const save_index = reachingDefinition(instructions, graph, index, .{ .register = inst.src0.reg, .lane = lane }) orelse return null;
            const save = instructions[save_index];
            if (save.opcode != .v_writelane_b32 or immediate(save.src1) != lane or
                save.src0.absolute or save.src0.negate or save.src0.dpp) return null;
            const source = @import("scalar_provenance.zig").scalarRegisterIndex(save.src0) orelse return null;
            const next = Query{ .before = save_index, .register = @intCast(source) };
            var seen = false;
            for (pending[0..count]) |queued| seen = seen or std.meta.eql(queued, next);
            if (seen) continue;
            if (count == pending.len) return null;
            pending[count] = next;
            count += 1;
        }
    }
    // A restore-only cycle without an entry/load origin is not evidence.
    return result;
}

/// Distinguishes an unchanged USER_DATA word from a unique shader writer.
/// Mixed entry/written paths and loop-carried alternatives remain unknown.
pub fn scalarDefinition(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32) ?ScalarDefinition {
    const definitions = reachingDefinitions(instructions, graph, before, .{ .register = register }) orelse return null;
    return uniqueScalarDefinition(definitions);
}

fn uniqueScalarDefinition(definitions: ReachingDefinitions) ?ScalarDefinition {
    if (definitions.entry) return if (definitions.count == 0) .entry else null;
    return if (definitions.count == 1) .{ .instruction = definitions.items[0] } else null;
}

/// Owned by one immutable decoded analysis, whose instruction/CFG allocations
/// outlive this cache. Copy the graph's borrowed handles, not the address of
/// the movable Analysis struct. The renderer serializes resource recovery.
/// Only static writers (including ambiguity) are retained, never guest data.
pub const ScalarDefinitionCache = struct {
    const Key = struct { before: usize, register: u32 };
    const FrontDefinition = struct { key: Key, value: ?ScalarDefinition };
    const FrontPosition = struct { pc: u32, position: usize };
    const LaneKey = struct { before: usize, register: u32, scalar: bool };
    pub const maximum_entries = 4096;
    pub const maximum_index_queries = 1024;
    allocator: std.mem.Allocator,
    instructions: []const Instruction,
    graph: Graph,
    entries: std.AutoHashMapUnmanaged(Key, ?ScalarDefinition) = .empty,
    saved_origins: std.AutoHashMapUnmanaged(Key, ?ScalarOrigin) = .empty,
    instruction_positions: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    front_definitions: [1024]FrontDefinition = undefined,
    front_definition_valid: [16]u64 = @splat(0),
    front_positions: [64]FrontPosition = undefined,
    front_position_valid: u64 = 0,
    reachable: ?[maximum_blocks]bool = undefined,
    reachability_ready: bool = false,
    allocation_failed: bool = false,
    bounds: std.AutoHashMapUnmanaged(Key, ?u32) = .empty,
    lanes: std.AutoHashMapUnmanaged(LaneKey, ?LaneDefinitions) = .empty,
    vector_origins: std.AutoHashMapUnmanaged(Key, ?VectorEntryOrigins) = .empty,
    index_allocation_failed: bool = false,

    pub fn init(allocator: std.mem.Allocator, instructions: []const Instruction, graph: *const Graph) ScalarDefinitionCache {
        return .{ .allocator = allocator, .instructions = instructions, .graph = graph.* };
    }

    pub fn deinit(self: *ScalarDefinitionCache) void {
        self.entries.deinit(self.allocator);
        self.saved_origins.deinit(self.allocator);
        self.instruction_positions.deinit(self.allocator);
        self.bounds.deinit(self.allocator);
        self.lanes.deinit(self.allocator);
        self.vector_origins.deinit(self.allocator);
    }

    /// Resource recovery repeatedly asks for the same instruction boundary.
    /// Cache positions only, never scalar values or guest memory contents.
    pub fn instructionBefore(self: *ScalarDefinitionCache, pc: u32) usize {
        const slot: u6 = @truncate(pc >> 2);
        const bit = @as(u64, 1) << slot;
        if (scalar_query_front_cache and self.front_position_valid & bit != 0) {
            const entry = self.front_positions[slot];
            if (entry.pc == pc) return entry.position;
        }
        if (self.instruction_positions.get(pc)) |position| {
            if (scalar_query_front_cache) {
                self.front_positions[slot] = .{ .pc = pc, .position = position };
                self.front_position_valid |= bit;
            }
            return position;
        }
        var position: usize = 0;
        while (position < self.instructions.len and self.instructions[position].pc < pc) : (position += 1) {}
        if (!self.allocation_failed and self.instruction_positions.count() < maximum_entries) {
            self.instruction_positions.put(self.allocator, pc, position) catch {
                self.allocation_failed = true;
                return position;
            };
            if (scalar_query_front_cache) {
                self.front_positions[slot] = .{ .pc = pc, .position = position };
                self.front_position_valid |= bit;
            }
        }
        return position;
    }

    /// Immutable reaching definitions, including an ambiguous result. Resource
    /// candidate planners use the same bounded cache as scalar recovery.
    pub fn definition(self: *ScalarDefinitionCache, before: usize, register: u32) ?ScalarDefinition {
        if (!static_query_cache_enabled.load(.monotonic)) return scalarDefinition(self.instructions, &self.graph, before, register);
        return self.lookup(before, register).value;
    }

    pub fn vectorEntryOrigins(self: *ScalarDefinitionCache, before: usize, register: u32) ?VectorEntryOrigins {
        if (!static_query_cache_enabled.load(.monotonic)) return vectorOrigins(self.instructions, &self.graph, before, register, 0);
        const key = Key{ .before = before, .register = register };
        if (self.vector_origins.get(key)) |value| return value;
        const value = vectorOrigins(self.instructions, &self.graph, before, register, 0);
        if (!self.index_allocation_failed and self.vector_origins.count() < maximum_index_queries) {
            self.vector_origins.put(self.allocator, key, value) catch {
                self.index_allocation_failed = true;
            };
        }
        return value;
    }

    pub fn indexUpperBound(self: *ScalarDefinitionCache, before: usize, register: u32) ?u32 {
        if (!static_query_cache_enabled.load(.monotonic)) return scalarUpperBound(self.instructions, &self.graph, before, register);
        const key = Key{ .before = before, .register = register };
        if (self.bounds.get(key)) |value| return value;
        const value = scalarUpperBound(self.instructions, &self.graph, before, register);
        if (!self.index_allocation_failed and self.bounds.count() < maximum_index_queries) {
            self.bounds.put(self.allocator, key, value) catch {
                self.index_allocation_failed = true;
            };
        }
        return value;
    }

    pub fn savedOrigin(self: *ScalarDefinitionCache, before: usize, register: u32) ?ScalarOrigin {
        const key = Key{ .before = before, .register = register };
        if (self.saved_origins.get(key)) |value| return value;
        const value = savedScalarOrigin(self.instructions, &self.graph, before, register);
        if (!self.allocation_failed and self.saved_origins.count() < maximum_entries) {
            self.saved_origins.put(self.allocator, key, value) catch {
                self.allocation_failed = true;
            };
        }
        return value;
    }

    pub fn indexLaneDefinitions(self: *ScalarDefinitionCache, before: usize, register: u32, scalar: bool) ?LaneDefinitions {
        const enabled = static_query_cache_enabled.load(.monotonic);
        const key = LaneKey{ .before = before, .register = register, .scalar = scalar };
        if (enabled) if (self.lanes.get(key)) |value| return value;
        const value = if (scalar)
            scalarLaneDefinitions(self.instructions, &self.graph, before, register, 0)
        else
            vectorLaneDefinitions(self.instructions, &self.graph, before, register);
        if (enabled and !self.index_allocation_failed and self.lanes.count() < maximum_index_queries) {
            self.lanes.put(self.allocator, key, value) catch {
                self.index_allocation_failed = true;
            };
        }
        return value;
    }

    /// A dispatch-local specialization or fetch expansion must not use the
    /// original program's definitions, even when instruction PCs match.
    pub fn matches(self: *const ScalarDefinitionCache, instructions: []const Instruction, graph: *const Graph) bool {
        return self.instructions.ptr == instructions.ptr and self.instructions.len == instructions.len and
            self.graph.blocks.items.ptr == graph.blocks.items.ptr and self.graph.blocks.items.len == graph.blocks.items.len and
            self.graph.edges.items.ptr == graph.edges.items.ptr and self.graph.edges.items.len == graph.edges.items.len;
    }

    fn lookup(self: *ScalarDefinitionCache, before: usize, register: u32) struct { value: ?ScalarDefinition, hit: bool } {
        const key = Key{ .before = before, .register = register };
        const slot: u10 = @intCast((before *% 37 +% register) & @as(usize, if (wide_scalar_query_front_cache) 1023 else 127));
        const word = slot / 64;
        const bit = @as(u64, 1) << @as(u6, @truncate(slot));
        if (scalar_query_front_cache and self.front_definition_valid[word] & bit != 0) {
            const entry = self.front_definitions[slot];
            if (entry.key.before == before and entry.key.register == register)
                return .{ .value = entry.value, .hit = true };
        }
        if (self.entries.get(key)) |value| {
            if (scalar_query_front_cache) {
                self.front_definitions[slot] = .{ .key = key, .value = value };
                self.front_definition_valid[word] |= bit;
            }
            return .{ .value = value, .hit = true };
        }
        if (!self.reachability_ready) {
            self.reachable = reachableBlocks(&self.graph);
            self.reachability_ready = true;
        }
        const value = if (self.reachable) |*reachable| value: {
            const definitions = reachingDefinitionsWithReachability(self.instructions, &self.graph, before, .{ .register = register }, null, reachable) orelse break :value null;
            break :value uniqueScalarDefinition(definitions);
        } else null;
        // Exhaustion and allocation failure affect reuse only. Continue the
        // same conservative analysis without changing errors or read order.
        if (!self.allocation_failed and self.entries.count() < maximum_entries) {
            self.entries.put(self.allocator, key, value) catch {
                self.allocation_failed = true;
                return .{ .value = value, .hit = false };
            };
            if (scalar_query_front_cache) {
                self.front_definitions[slot] = .{ .key = key, .value = value };
                self.front_definition_valid[word] |= bit;
            }
        }
        return .{ .value = value, .hit = false };
    }
};

test "scalar query front caches preserve colliding keys and ambiguous definitions" {
    const previous = scalar_query_front_cache;
    defer scalar_query_front_cache = previous;
    const previous_width = wide_scalar_query_front_cache;
    defer wide_scalar_query_front_cache = previous_width;
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_cbranch_execz, .branch_target = 256 },
        .{ .pc = 4, .opcode = .s_mov_b32, .dst = .{ .kind = .sgpr, .reg = 0 } },
        .{ .pc = 256, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    for ([_]bool{ true, false, true }) |wide| {
        wide_scalar_query_front_cache = wide;
        for ([_]bool{ true, false, true }) |enabled| {
            scalar_query_front_cache = enabled;
            for (0..3) |_| {
                // Register 0 has a written/entry join; out-of-range registers are
                // unchanged. Force collisions in both widths and switch widths
                // without clearing retained entries: full keys stay authoritative.
                for ([_]u32{ 0, 128, 512, 1024, 0, 1, 129, 1025 }) |register| {
                    const want = scalarDefinition(&instructions, &graph, 2, register);
                    try std.testing.expectEqualDeep(want, cache.lookup(2, register).value);
                    try std.testing.expect(cache.lookup(2, register).hit);
                }
                for ([_]u32{ 0, 256, 1, 257, 0xffffffff }) |pc| {
                    var want: usize = 0;
                    while (want < instructions.len and instructions[want].pc < pc) : (want += 1) {}
                    try std.testing.expectEqual(want, cache.instructionBefore(pc));
                    try std.testing.expectEqual(want, cache.instructionBefore(pc));
                }
            }
        }
    }
    try std.testing.expect(cache.front_position_valid != 0);
    try std.testing.expect(cache.front_definition_valid[0] != 0 or cache.front_definition_valid[1] != 0);
}

test "cached resource boundaries preserve gaps and exhausted-cache fallbacks" {
    const instructions = [_]Instruction{
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 20, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    const queries = [_]u32{ 0, 4, 5, 12, 13, 20, 21, 0xffffffff };
    const expected = [_]usize{ 0, 0, 1, 1, 2, 2, 3, 3 };
    for (0..2) |_| for (queries, expected) |pc, position| {
        try std.testing.expectEqual(position, cache.instructionBefore(pc));
    };
    cache.allocation_failed = true;
    try std.testing.expectEqual(@as(usize, 2), cache.instructionBefore(16));
    try std.testing.expect(!cache.instruction_positions.contains(16));
}

/// Borrowed, immutable instructions and CFG for one resource-word recovery.
/// Cache only static definitions, including ambiguity; never guest values.
/// Reinitialize before either borrowed input can change. Collisions replace
/// entries and affect performance only; full keys are always compared.
pub const ScalarDefinitionBatch = struct {
    const Entry = struct { before: usize, register: u32, value: ?ScalarDefinition };
    instructions: []const Instruction,
    graph: *const Graph,
    entries: [64]Entry = undefined,
    valid: u64 = 0,
    reachable: ?[maximum_blocks]bool = undefined,
    reachability_ready: bool = false,
    hits: u64 = 0,
    misses: u64 = 0,
    persistent: ?*ScalarDefinitionCache = null,
    persistent_hits: u64 = 0,
    persistent_misses: u64 = 0,

    pub fn lookup(self: *ScalarDefinitionBatch, before: usize, register: u32) ?ScalarDefinition {
        const slot: u6 = @truncate(before *% 37 +% register);
        const bit = @as(u64, 1) << slot;
        if (self.valid & bit != 0) {
            const entry = self.entries[slot];
            if (entry.before == before and entry.register == register) {
                self.hits += 1;
                return entry.value;
            }
        }
        self.misses += 1;
        const value = if (self.persistent) |cache| value: {
            std.debug.assert(cache.matches(self.instructions, self.graph));
            const result = cache.lookup(before, register);
            if (result.hit) self.persistent_hits += 1 else self.persistent_misses += 1;
            break :value result.value;
        } else value: {
            if (!self.reachability_ready) {
                self.reachable = reachableBlocks(self.graph);
                self.reachability_ready = true;
            }
            const reachable = if (self.reachable) |*reachable| reachable else break :value null;
            const definitions = reachingDefinitionsWithReachability(self.instructions, self.graph, before, .{ .register = register }, null, reachable) orelse break :value null;
            break :value uniqueScalarDefinition(definitions);
        };
        self.entries[slot] = .{ .before = before, .register = register, .value = value };
        self.valid |= bit;
        return value;
    }
};

test "batched scalar definitions preserve joins, loops, clobbers and colliding keys" {
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = .{ .kind = .sgpr, .reg = 4 } },
        .{ .pc = 4, .opcode = .s_cbranch_execz, .branch_target = 16 },
        .{ .pc = 8, .opcode = .s_mov_b32, .dst = .{ .kind = .sgpr, .reg = 4 } },
        .{ .pc = 12, .opcode = .s_branch, .branch_target = 24 },
        .{ .pc = 16, .opcode = .s_and_saveexec_b64, .dst = .{ .kind = .sgpr, .reg = 12 } },
        .{ .pc = 20, .opcode = .s_branch, .branch_target = 4 },
        .{ .pc = 24, .opcode = .s_load_dwordx4, .dst = .{ .kind = .sgpr, .reg = 20 }, .data_words = 4 },
        .{ .pc = 28, .opcode = .s_endpgm },
        .{ .pc = 32, .opcode = .unknown },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var batch = ScalarDefinitionBatch{ .instructions = &instructions, .graph = &graph };
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    for (0..3) |_| for (0..instructions.len) |before| {
        for (0..130) |register| {
            const expected = scalarDefinition(&instructions, &graph, before, @intCast(register));
            try std.testing.expectEqualDeep(expected, batch.lookup(before, @intCast(register)));
            try std.testing.expectEqualDeep(expected, batch.lookup(before, @intCast(register)));
            // Each fresh batch stands for another descriptor or frame.
            var next = ScalarDefinitionBatch{ .instructions = &instructions, .graph = &graph, .persistent = &cache };
            try std.testing.expectEqualDeep(expected, next.lookup(before, @intCast(register)));
            try std.testing.expectEqualDeep(expected, next.lookup(before, @intCast(register)));
        }
    };
    try std.testing.expect(batch.hits > 0);
    try std.testing.expect(batch.misses > batch.entries.len);
    try std.testing.expectEqual(ScalarDefinition{ .instruction = 2 }, batch.lookup(7, 4)); // exits the loop through this writer
    try std.testing.expectEqual(ScalarDefinition{ .instruction = 6 }, batch.lookup(7, 23));
    try std.testing.expectEqual(null, batch.lookup(8, 4)); // unreachable block
    // A new batch validates a changed graph, including malformed edges.
    try graph.edges.append(std.testing.allocator, .{ .from = 0, .to = @intCast(graph.blocks.items.len), .kind = .branch });
    batch = .{ .instructions = &instructions, .graph = &graph };
    try std.testing.expectEqual(null, batch.lookup(7, 23));
}

test "persistent scalar definitions remain bounded and tolerate allocation failure" {
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b32, .dst = .{ .kind = .sgpr, .reg = 0 } },
        .{ .pc = 4, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    for (0..ScalarDefinitionCache.maximum_entries + 32) |register| {
        const expected = scalarDefinition(&instructions, &graph, 1, @intCast(register));
        const result = cache.lookup(1, @intCast(register));
        try std.testing.expect(!result.hit);
        try std.testing.expectEqualDeep(expected, result.value);
    }
    try std.testing.expectEqual(ScalarDefinitionCache.maximum_entries, cache.entries.count());
    const retained = cache.lookup(1, 0);
    try std.testing.expect(retained.hit);
    try std.testing.expectEqualDeep(ScalarDefinition{ .instruction = 0 }, retained.value.?);
    try std.testing.expect(!cache.lookup(1, 0x10000).hit);
    try std.testing.expectEqualDeep(ScalarDefinition.entry, cache.lookup(1, 0x10000).value.?);

    var no_memory = std.heap.FixedBufferAllocator.init(&.{});
    var fallback = ScalarDefinitionCache.init(no_memory.allocator(), &instructions, &graph);
    defer fallback.deinit();
    for (0..2) |_| {
        const result = fallback.lookup(1, 0);
        try std.testing.expect(!result.hit);
        try std.testing.expectEqualDeep(retained.value, result.value);
    }
    try std.testing.expect(fallback.allocation_failed);
    try std.testing.expectEqual(@as(u32, 0), fallback.entries.count());
}

fn expectSameLaneDefinitions(expected: ?LaneDefinitions, actual: ?LaneDefinitions) !void {
    try std.testing.expectEqual(expected == null, actual == null);
    if (expected) |want| {
        try std.testing.expectEqual(want.count, actual.?.count);
        try std.testing.expectEqualDeep(want.items[0..want.count], actual.?.items[0..actual.?.count]);
    }
}

test "static index query cache preserves masked alternatives, unknowns and register banks" {
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = .{ .kind = .sgpr, .reg = 8 }, .src0 = .{ .kind = .exec_lo } },
        .{ .pc = 4, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 15 }, .src0 = .{ .kind = .integer_inline_constant, .value = 7 } },
        .{ .pc = 8, .opcode = .s_and_saveexec_b64, .dst = .{ .kind = .sgpr, .reg = 10 }, .src0 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 12, .opcode = .s_cbranch_execz, .branch_target = 20 },
        .{ .pc = 16, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 15 }, .src0 = .{ .kind = .integer_inline_constant, .value = 31 } },
        .{ .pc = 20, .opcode = .s_mov_b64, .dst = .{ .kind = .exec_lo }, .src0 = .{ .kind = .sgpr, .reg = 8 } },
        .{ .pc = 24, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 20 }, .src0 = .{ .kind = .vgpr, .reg = 15 } },
        .{ .pc = 28, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    try std.testing.expectEqual(@as(?u32, 32), cache.indexUpperBound(7, 20));
    try std.testing.expectEqual(@as(usize, 2), cache.indexLaneDefinitions(7, 20, true).?.count);
    try std.testing.expectEqual(null, cache.indexLaneDefinitions(7, 20, false));
    for (0..3) |_| for (0..instructions.len) |before| for (0..32) |register| {
        const reg: u32 = @intCast(register);
        try std.testing.expectEqual(scalarUpperBound(&instructions, &graph, before, reg), cache.indexUpperBound(before, reg));
        try expectSameLaneDefinitions(scalarLaneDefinitions(&instructions, &graph, before, reg, 0), cache.indexLaneDefinitions(before, reg, true));
        try expectSameLaneDefinitions(vectorLaneDefinitions(&instructions, &graph, before, reg), cache.indexLaneDefinitions(before, reg, false));
    };
    try std.testing.expect(cache.bounds.count() > 0 and cache.lanes.count() > 0);
    const previous = static_query_cache_enabled.swap(false, .monotonic);
    defer static_query_cache_enabled.store(previous, .monotonic);
    try std.testing.expectEqual(@as(?u32, 32), cache.indexUpperBound(7, 20));
    try std.testing.expectEqual(@as(usize, 2), cache.indexLaneDefinitions(7, 20, true).?.count);
}

test "static index query cache is bounded and survives every map allocation failure" {
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 15 }, .src0 = .{ .kind = .integer_inline_constant, .value = 7 } },
        .{ .pc = 4, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 20 }, .src0 = .{ .kind = .vgpr, .reg = 15 } },
        .{ .pc = 8, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    // Both maps grow several times. Each allocation failure retains the
    // uncached answer, including later queries after the first failed growth.
    for (0..14) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var cache = ScalarDefinitionCache.init(failing.allocator(), &instructions, &graph);
        defer cache.deinit();
        for (0..128) |register| {
            const reg: u32 = @intCast(register);
            try std.testing.expectEqual(scalarUpperBound(&instructions, &graph, 2, reg), cache.indexUpperBound(2, reg));
            try expectSameLaneDefinitions(scalarLaneDefinitions(&instructions, &graph, 2, reg, 0), cache.indexLaneDefinitions(2, reg, true));
            try expectSameLaneDefinitions(vectorLaneDefinitions(&instructions, &graph, 2, reg), cache.indexLaneDefinitions(2, reg, false));
        }
        try std.testing.expectEqual(@as(?u32, 8), cache.indexUpperBound(2, 20));
        try std.testing.expectEqual(@as(usize, 1), cache.indexLaneDefinitions(2, 20, true).?.count);
    }
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    for (0..ScalarDefinitionCache.maximum_index_queries + 16) |register| {
        _ = cache.indexUpperBound(2, @intCast(register));
        _ = cache.indexLaneDefinitions(2, @intCast(register), true);
    }
    try std.testing.expectEqual(ScalarDefinitionCache.maximum_index_queries, cache.bounds.count());
    try std.testing.expectEqual(ScalarDefinitionCache.maximum_index_queries, cache.lanes.count());
    try std.testing.expectEqual(@as(?u32, 8), cache.indexUpperBound(2, 20));
}

const MaskProof = struct {
    const Visit = struct { instruction: usize, register: u32 };
    visited: [64]Visit = undefined,
    count: usize = 0,
    has_origin: bool = false,
};

// A fetch can run after an explicit restoration of an earlier saved EXEC.
// Follow only exact 64-bit copies here: a narrowing write before the fetch
// does not establish that every lane in the older snapshot received a value.
fn maskRestoresOrigin(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, origin: usize, depth: u32) bool {
    if (depth == 16) return false;
    for (0..2) |half| {
        const definitions = reachingDefinitions(instructions, graph, before, .{ .register = register + @as(u32, @intCast(half)) }) orelse return false;
        if (definitions.entry or definitions.count == 0) return false;
        for (definitions.items[0..definitions.count]) |index| {
            const inst = instructions[index];
            if (index == origin) {
                // SAVEEXEC writes both its SGPR destination and implicit EXEC;
                // only the SGPR pair contains the saved, pre-narrowing mask.
                if (@import("scalar_provenance.zig").scalarRegisterIndex(inst.dst) != register) return false;
                continue;
            }
            if (inst.opcode != .s_mov_b64 or @import("scalar_provenance.zig").scalarRegisterIndex(inst.dst) != register) return false;
            const source = @import("scalar_provenance.zig").scalarRegisterIndex(inst.src0) orelse return false;
            if (!maskRestoresOrigin(instructions, graph, index, @intCast(source), origin, depth + 1)) return false;
        }
    }
    return true;
}

// A waterfall loop saves EXEC after computing its vector index, then removes
// processed lanes with ANDN2. Every selected lane remains inside that original
// execution mask. Reject OR/restores, unknown entry values and other writers.
fn maskIsSubsetOfVectorWrite(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, vector_write: usize, proof: *MaskProof) bool {
    for (0..2) |half| {
        const definitions = reachingDefinitionsUntil(instructions, graph, before, .{ .register = register + @as(u32, @intCast(half)) }, if (register == 126) vector_write else null) orelse return false;
        if (definitions.entry) return false;
        proof.has_origin = proof.has_origin or definitions.origin;
        for (definitions.items[0..definitions.count]) |index| {
            const visit = MaskProof.Visit{ .instruction = index, .register = register };
            var visited = false;
            for (proof.visited[0..proof.count]) |previous| if (std.meta.eql(previous, visit)) {
                visited = true;
                break;
            };
            if (visited) continue;
            if (proof.count == proof.visited.len) return false;
            proof.visited[proof.count] = visit;
            proof.count += 1;
            const inst = instructions[index];
            if (register == 126 and (inst.opcode == .s_and_saveexec_b64 or inst.opcode == .s_andn1_saveexec_b64 or
                (std.mem.startsWith(u8, @tagName(inst.opcode), "v_cmpx_") and inst.dst.kind == .exec_lo)))
            {
                if (!maskIsSubsetOfVectorWrite(instructions, graph, index, 126, vector_write, proof)) return false;
                continue;
            }
            if (@import("scalar_provenance.zig").scalarRegisterIndex(inst.dst) != register) return false;
            const copies_exec = inst.opcode == .s_mov_b64 and inst.src0.kind == .exec_lo;
            // SAVEEXEC returns the mask from before narrowing EXEC. An earlier
            // snapshot is usable only after proving its restoration at the fetch.
            const saves_previous_exec = switch (inst.opcode) {
                .s_and_saveexec_b64, .s_andn1_saveexec_b64, .s_orn2_saveexec_b64 => true,
                else => false,
            };
            if (copies_exec or saves_previous_exec) {
                if (index > vector_write) {
                    if (!maskIsSubsetOfVectorWrite(instructions, graph, index, 126, vector_write, proof)) return false;
                } else {
                    var unchanged = copies_exec and index < vector_write and blockAt(graph, index) == blockAt(graph, vector_write);
                    if (unchanged) for (instructions[index + 1 .. vector_write]) |between| {
                        if (writes(between, .{ .register = 126 }) or writes(between, .{ .register = 127 })) {
                            unchanged = false;
                            break;
                        }
                    };
                    if (!unchanged and !maskRestoresOrigin(instructions, graph, vector_write, 126, index, 0)) return false;
                    proof.has_origin = true;
                }
            } else if (inst.opcode == .s_and_b64) {
                // Either side of AND can prove that EXEC is a subset of the
                // fetch mask. Predicates commonly occupy src0 while src1 is
                // the saved EXEC; failure on the predicate is not ambiguity.
                var proved = false;
                for ([_]rdna2.Operand{ inst.src0, inst.src1 }) |operand| {
                    const source = @import("scalar_provenance.zig").scalarRegisterIndex(operand) orelse continue;
                    var candidate = proof.*;
                    if (!maskIsSubsetOfVectorWrite(instructions, graph, index, @intCast(source), vector_write, &candidate)) continue;
                    proof.* = candidate;
                    proved = true;
                    break;
                }
                if (!proved) return false;
            } else if (inst.opcode == .s_mov_b64 or inst.opcode == .s_andn2_b64) {
                const source = @import("scalar_provenance.zig").scalarRegisterIndex(inst.src0) orelse return false;
                if (!maskIsSubsetOfVectorWrite(instructions, graph, index, @intCast(source), vector_write, proof)) return false;
            } else return false;
        }
    }
    return true;
}

/// A vector source initialized for every lane active at its consumer.
pub fn vectorLaneDefinition(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32) ?Definition {
    const index = reachingDefinition(instructions, graph, before, .{ .register = register, .lane = std.math.maxInt(u32) }) orelse return null;
    const inst = instructions[index];
    if (inst.dst.kind != .vgpr or inst.dst.reg > register or inst.dst.sdwa_sel != 6 or inst.dst.omod != 0 or inst.dst.clamp) return null;
    var proof = MaskProof{};
    if (!maskIsSubsetOfVectorWrite(instructions, graph, before, 126, index, &proof) or !proof.has_origin) return null;
    return .{ .instruction = index, .component = register - inst.dst.reg };
}

test "vector index sources reject lanes restored outside the fetch mask" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const saved = rdna2.Operand{ .kind = .sgpr, .reg = 8 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = saved, .src0 = exec },
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 8, .opcode = .image_gather4, .dst = .{ .kind = .vgpr, .reg = 15 }, .data_words = 4 },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .v_cndmask_b32, .dst = .{ .kind = .vgpr, .reg = 20 }, .src1 = .{ .kind = .vgpr, .reg = 18 } },
        .{ .pc = 20, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 2, .component = 3 }), vectorLaneDefinition(&instructions, &graph, 4, 18));
    instructions[1] = .{ .pc = 4, .opcode = .s_and_saveexec_b64, .dst = saved, .src0 = .{ .kind = .integer_inline_constant } };
    instructions[3] = .{ .pc = 12, .opcode = .s_mov_b64, .dst = exec, .src0 = saved };
    try std.testing.expect(vectorLaneDefinition(&instructions, &graph, 4, 18) == null);
    instructions[3] = .{ .pc = 12, .opcode = .s_nop };
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 2, .component = 3 }), vectorLaneDefinition(&instructions, &graph, 4, 18));
    instructions[2].dst.sdwa_sel = 4;
    try std.testing.expect(vectorLaneDefinition(&instructions, &graph, 4, 18) == null);
}

test "inverted predicate saveexec still narrows initialized vector lanes" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = .{ .kind = .sgpr, .reg = 8 }, .src0 = exec },
        .{ .pc = 4, .opcode = .buffer_load_dwordx2, .dst = .{ .kind = .vgpr, .reg = 20 }, .data_words = 2 },
        .{ .pc = 12, .opcode = .s_andn1_saveexec_b64, .dst = .{ .kind = .sgpr, .reg = 10 }, .src0 = .{ .kind = .sgpr, .reg = 12 } },
        .{ .pc = 16, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 24 }, .src0 = .{ .kind = .vgpr, .reg = 20 } },
        .{ .pc = 20, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 1, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 4, 24, 0));
    // ORN2 can enable lanes outside the fetch mask and is not a valid proof.
    instructions[2].opcode = .s_orn2_saveexec_b64;
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 4, 24, 0) == null);
}

/// The vector definition shared by every lane a waterfall can select.
pub fn scalarLaneDefinition(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, depth: u32) ?Definition {
    if (depth == 16) return null;
    const index = reachingDefinition(instructions, graph, before, .{ .register = register }) orelse return null;
    const inst = instructions[index];
    if (inst.opcode == .s_mov_b32 and inst.src0.kind == .sgpr) return scalarLaneDefinition(instructions, graph, index, inst.src0.reg, depth + 1);
    if (inst.src0.kind != .vgpr) return null;
    var lane_index = index;
    var mask_register: usize = 126;
    if (inst.opcode == .v_readlane_b32) {
        const lane_register = @import("scalar_provenance.zig").scalarRegisterIndex(inst.src1) orelse return null;
        lane_index = reachingDefinition(instructions, graph, index, .{ .register = @intCast(lane_register) }) orelse return null;
        const lane = instructions[lane_index];
        if (lane.opcode != .s_ff1_i32_b64) return null;
        mask_register = @import("scalar_provenance.zig").scalarRegisterIndex(lane.src0) orelse return null;
    } else if (inst.opcode != .v_readfirstlane_b32) return null;
    // Check all writes to this VGPR, since the lane is chosen dynamically.
    const vector_index = reachingDefinition(instructions, graph, index, .{ .register = inst.src0.reg, .lane = std.math.maxInt(u32) }) orelse return null;
    const vector = instructions[vector_index];
    if (vector.dst.kind != .vgpr or vector.dst.reg > inst.src0.reg or vector.dst.sdwa_sel != 6) return null;
    var proof = MaskProof{};
    if (!maskIsSubsetOfVectorWrite(instructions, graph, lane_index, @intCast(mask_register), vector_index, &proof) or !proof.has_origin) return null;
    return .{ .instruction = vector_index, .component = inst.src0.reg - vector.dst.reg };
}

pub const LaneDefinitions = struct {
    items: [32]Definition = undefined,
    count: usize = 0,
};

// A complete waterfall writes each selected partition, removes exactly that
// partition, repeats until EXEC is empty, then restores its entry mask. A
// consumer under that restored mask sees the loop's write in every active
// lane, not a mixture with the value from before the loop.
fn completeWaterfallCoversWrite(instructions: []const Instruction, graph: *const Graph, before: usize, mask_register: u32, vector_write: usize) bool {
    const scalarRegister = @import("scalar_provenance.zig").scalarRegisterIndex;
    const block = graph.blocks.items[blockAt(graph, vector_write) orelse return false];
    const start: usize = block.first_instruction;
    const end: usize = start + block.instruction_count;
    if (block.instruction_count < 4 or end >= instructions.len or before <= end) return false;
    const branch = instructions[end - 1];
    const remove = instructions[end - 2];
    const restore = instructions[end];
    if (branch.opcode != .s_cbranch_execnz or branch.branch_target != instructions[start].pc or
        remove.opcode != .s_andn2_b64 or scalarRegister(remove.dst) != 126 or
        restore.opcode != .s_mov_b64 or scalarRegister(restore.dst) != 126) return false;
    const entry_mask = scalarRegister(restore.src0) orelse return false;
    const saved_mask = scalarRegister(remove.src0) orelse return false;
    const selected_mask = scalarRegister(remove.src1) orelse return false;
    if (entry_mask >= 126 or saved_mask >= 126 or selected_mask >= 126) return false;
    if (saved_mask < selected_mask + 2 and selected_mask < saved_mask + 2) return false;

    // The loop has one fallthrough entry, one back edge and one exit. Reject
    // joins which can reach the restoration without executing the waterfall.
    var predecessor: ?u32 = null;
    var back_edge = false;
    const exit_block = blockAt(graph, end) orelse return false;
    for (graph.edges.items) |edge| {
        if (edge.to == block.index) {
            if (edge.from == block.index) {
                if (edge.kind != .branch or back_edge) return false;
                back_edge = true;
            } else {
                if (edge.kind != .fallthrough or predecessor != null) return false;
                predecessor = edge.from;
            }
        }
        if (edge.to == exit_block and (edge.from != block.index or edge.kind != .fallthrough)) return false;
        if (edge.from == block.index and edge.to != block.index and edge.to != exit_block) return false;
    }
    if (!back_edge) return false;
    const preheader = graph.blocks.items[predecessor orelse return false];
    if (preheader.first_instruction + preheader.instruction_count != start) return false;
    var entry_copy: ?usize = null;
    var cursor = start;
    while (cursor > preheader.first_instruction) {
        cursor -= 1;
        if (!writes(instructions[cursor], .{ .register = 126 }) and !writes(instructions[cursor], .{ .register = 127 })) continue;
        const copy = instructions[cursor];
        if (copy.opcode != .s_mov_b64 or scalarRegister(copy.dst) != 126 or scalarRegister(copy.src0) != entry_mask) return false;
        entry_copy = cursor;
        break;
    }
    const copied = entry_copy orelse return false;
    for (instructions[copied + 1 .. end]) |inst| {
        if (writes(inst, .{ .register = @intCast(entry_mask) }) or writes(inst, .{ .register = @intCast(entry_mask + 1) })) return false;
    }
    var partition: ?usize = null;
    for (instructions[start .. end - 2], start..) |inst, index| {
        if (!writes(inst, .{ .register = 126 }) and !writes(inst, .{ .register = 127 })) continue;
        if (partition != null or index >= vector_write or inst.opcode != .s_and_saveexec_b64 or
            scalarRegister(inst.dst) != saved_mask or scalarRegister(inst.src0) != selected_mask) return false;
        partition = index;
    }
    const narrowed = partition orelse return false;
    for (instructions[narrowed + 1 .. end - 2]) |inst| {
        for ([_]usize{ saved_mask, saved_mask + 1, selected_mask, selected_mask + 1 }) |register|
            if (writes(inst, .{ .register = @intCast(register) })) return false;
    }
    var proof = MaskProof{};
    return maskIsSubsetOfVectorWrite(instructions, graph, before, mask_register, end, &proof) and proof.has_origin;
}

/// A masked vector replacement retains the previous value in inactive lanes.
/// Keep both producers until an earlier write covers the consumer's mask.
/// An entry value or an incomplete proof must retain the unbounded fallback.
fn possibleLaneDefinitions(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, mask_before: usize, mask_register: u32) ?LaneDefinitions {
    var result = LaneDefinitions{};
    var pending: [33]usize = undefined;
    pending[0] = before;
    var count: usize = 1;
    var cursor: usize = 0;
    while (cursor < count) : (cursor += 1) {
        const definitions = reachingDefinitions(instructions, graph, pending[cursor], .{ .register = register, .lane = std.math.maxInt(u32) }) orelse return null;
        if (definitions.entry or definitions.count == 0) return null;
        for (definitions.items[0..definitions.count]) |index| {
            var duplicate = false;
            for (result.items[0..result.count]) |item| duplicate = duplicate or item.instruction == index;
            if (duplicate) continue;
            const inst = instructions[index];
            if (inst.dst.kind != .vgpr or inst.dst.reg > register or inst.dst.sdwa_sel != 6 or inst.dst.omod != 0 or inst.dst.clamp or inst.opcode == .v_writelane_b32) return null;
            if (result.count == result.items.len) return null;
            result.items[result.count] = .{ .instruction = index, .component = register - inst.dst.reg };
            result.count += 1;
            var proof = MaskProof{};
            if (maskIsSubsetOfVectorWrite(instructions, graph, mask_before, mask_register, index, &proof) and proof.has_origin) continue;
            if (completeWaterfallCoversWrite(instructions, graph, mask_before, mask_register, index)) continue;
            if (count == pending.len) return null;
            pending[count] = index;
            count += 1;
        }
    }
    return result;
}

pub fn vectorLaneDefinitions(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32) ?LaneDefinitions {
    return possibleLaneDefinitions(instructions, graph, before, register, before, 126);
}

test "completed waterfalls replace every restored lane and reject incomplete partitions" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const entry = rdna2.Operand{ .kind = .sgpr, .reg = 70 };
    const saved = rdna2.Operand{ .kind = .sgpr, .reg = 4 };
    const selected = rdna2.Operand{ .kind = .sgpr, .reg = 2 };
    const vector = rdna2.Operand{ .kind = .vgpr, .reg = 2 };
    const original = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = entry, .src0 = exec },
        .{ .pc = 4, .opcode = .s_mov_b64, .dst = exec, .src0 = entry },
        .{ .pc = 8, .opcode = .v_floor_f32, .dst = vector },
        .{ .pc = 12, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .vcc_lo }, .src0 = .{ .kind = .vgpr, .reg = 28 } },
        .{ .pc = 16, .opcode = .v_cmp_eq_u32, .dst = selected, .src0 = .{ .kind = .vcc_lo }, .src1 = .{ .kind = .vgpr, .reg = 28 } },
        .{ .pc = 20, .opcode = .s_and_saveexec_b64, .dst = saved, .src0 = selected },
        .{ .pc = 24, .opcode = .s_nop },
        .{ .pc = 28, .opcode = .image_gather4, .dst = vector, .data_words = 4 },
        .{ .pc = 32, .opcode = .s_nop },
        .{ .pc = 36, .opcode = .s_andn2_b64, .dst = exec, .src0 = saved, .src1 = selected },
        .{ .pc = 40, .opcode = .s_cbranch_execnz, .branch_target = 12 },
        .{ .pc = 44, .opcode = .s_mov_b64, .dst = exec, .src0 = entry },
        .{ .pc = 48, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 20 }, .src0 = vector },
        .{ .pc = 52, .opcode = .s_endpgm },
    };
    for (0..9) |variant| {
        var instructions = original;
        switch (variant) {
            1 => instructions[10].opcode = .s_cbranch_scc1,
            2 => instructions[9].src1.reg = 8,
            3 => instructions[8] = .{ .pc = 32, .opcode = .s_mov_b64, .dst = selected, .src0 = .{ .kind = .integer_inline_constant } },
            4 => instructions[6] = .{ .pc = 24, .opcode = .s_mov_b64, .dst = exec, .src0 = .{ .kind = .integer_inline_constant } },
            5 => instructions[8] = .{ .pc = 32, .opcode = .s_mov_b64, .dst = entry, .src0 = exec },
            6 => instructions[11].src0.reg = 72,
            7 => instructions[1] = .{ .pc = 4, .opcode = .s_cbranch_scc1, .branch_target = 44 },
            8 => {
                instructions[5].dst = selected;
                instructions[9].src0 = selected;
            },
            else => {},
        }
        var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
        defer graph.deinit(std.testing.allocator);
        try std.testing.expectEqual(variant == 0, completeWaterfallCoversWrite(&instructions, &graph, 12, 126, 7));
        if (variant == 0) {
            const definitions = scalarLaneDefinitions(&instructions, &graph, 13, 20, 0).?;
            try std.testing.expectEqual(@as(usize, 1), definitions.count);
            try std.testing.expectEqual(@as(usize, 7), definitions.items[0].instruction);
            var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
            defer cache.deinit();
            try expectSameLaneDefinitions(definitions, cache.indexLaneDefinitions(13, 20, true));
        }
    }
}

test "masked index replacements retain the initialized and replacement producers" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const saved = rdna2.Operand{ .kind = .sgpr, .reg = 8 };
    const vector = rdna2.Operand{ .kind = .vgpr, .reg = 15 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = saved, .src0 = exec },
        .{ .pc = 4, .opcode = .image_gather4, .dst = vector, .data_words = 4 },
        .{ .pc = 8, .opcode = .s_and_saveexec_b64, .dst = .{ .kind = .sgpr, .reg = 10 }, .src0 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 12, .opcode = .s_cbranch_execz, .branch_target = 20 },
        .{ .pc = 16, .opcode = .v_mov_b32, .dst = vector, .src0 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 20, .opcode = .s_mov_b64, .dst = exec, .src0 = saved },
        .{ .pc = 24, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 20 }, .src0 = vector },
        .{ .pc = 28, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    const definitions = scalarLaneDefinitions(&instructions, &graph, 7, 20, 0).?;
    try std.testing.expectEqual(@as(usize, 2), definitions.count);
    for (definitions.items[0..definitions.count]) |definition| {
        try std.testing.expect(definition.instruction == 1 or definition.instruction == 4);
        try std.testing.expectEqual(@as(u32, 0), definition.component);
    }
    // If the original gather was skipped, restored lanes have an unknown
    // entry value and cannot be bounded from the conditional replacement.
    instructions[1] = .{ .pc = 4, .opcode = .s_nop };
    try std.testing.expect(scalarLaneDefinitions(&instructions, &graph, 7, 20, 0) == null);
}

pub fn scalarLaneDefinitions(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, depth: u32) ?LaneDefinitions {
    if (depth == 16) return null;
    const index = reachingDefinition(instructions, graph, before, .{ .register = register }) orelse return null;
    const inst = instructions[index];
    if (inst.opcode == .s_mov_b32 and inst.src0.kind == .sgpr) return scalarLaneDefinitions(instructions, graph, index, inst.src0.reg, depth + 1);
    if (inst.src0.kind != .vgpr) return null;
    var lane_index = index;
    var mask_register: usize = 126;
    if (inst.opcode == .v_readlane_b32) {
        const lane_register = @import("scalar_provenance.zig").scalarRegisterIndex(inst.src1) orelse return null;
        lane_index = reachingDefinition(instructions, graph, index, .{ .register = @intCast(lane_register) }) orelse return null;
        const lane = instructions[lane_index];
        if (lane.opcode != .s_ff1_i32_b64) return null;
        mask_register = @import("scalar_provenance.zig").scalarRegisterIndex(lane.src0) orelse return null;
    } else if (inst.opcode != .v_readfirstlane_b32) return null;
    return possibleLaneDefinitions(instructions, graph, index, inst.src0.reg, lane_index, @intCast(mask_register));
}

fn scalarBitUpperBound(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, depth: u32) ?u32 {
    if (scalarDefinition(instructions, graph, before, register)) |scalar_definition| {
        switch (scalar_definition) {
            .entry => {},
            .instruction => |index| {
                const inst = instructions[index];
                if (inst.opcode == .s_and_b32 and
                    @import("scalar_provenance.zig").scalarRegisterIndex(inst.dst) == register and
                    !inst.src0.negate and !inst.src0.absolute and !inst.src0.dpp and
                    !inst.src1.negate and !inst.src1.absolute and !inst.src1.dpp)
                {
                    // The other operand may come from a runtime material
                    // buffer. The immediate mask alone bounds every result,
                    // including when the destination is a VCC scalar alias.
                    const mask = immediate(inst.src0) orelse immediate(inst.src1) orelse return null;
                    return std.math.add(u32, mask, 1) catch null;
                }
            },
        }
    }
    const definition = scalarLaneDefinition(instructions, graph, before, register, depth) orelse return null;
    const vector = instructions[definition.instruction];
    if (definition.component != 0 or vector.opcode != .v_lshrrev_b32 or vector.src1.sdwa_sel != 6 or vector.src1.dpp) return null;
    const shift = (immediate(vector.src0) orelse return null) & 31;
    if (shift == 0) return null;
    return @as(u32, 1) << @intCast(32 - shift);
}

test "scalar table index masks bound dynamic values and VCC aliases" {
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_and_b32, .dst = .{ .kind = .vcc_lo }, .src0 = .{ .kind = .sgpr, .reg = 52 }, .src1 = .{ .kind = .literal_constant, .value = 255 } },
        .{ .pc = 8, .opcode = .s_lshl_b32, .dst = .{ .kind = .vcc_lo }, .src0 = .{ .kind = .vcc_lo }, .src1 = .{ .kind = .integer_inline_constant, .value = 5 } },
        .{ .pc = 12, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 256), scalarUpperBound(&instructions, &graph, 1, 106));
    std.mem.swap(rdna2.Operand, &instructions[0].src0, &instructions[0].src1);
    try std.testing.expectEqual(@as(?u32, 256), scalarUpperBound(&instructions, &graph, 1, 106));
    instructions[0].src0.value = 0;
    try std.testing.expectEqual(@as(?u32, 1), scalarUpperBound(&instructions, &graph, 1, 106));
    instructions[0].src0.value = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 1, 106));
    instructions[0].src0 = .{ .kind = .sgpr, .reg = 53 };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 1, 106));
    instructions[0].src0 = .{ .kind = .literal_constant, .value = 255, .negate = true };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 1, 106));
    instructions[0].opcode = .s_or_b32;
    instructions[0].src0.negate = false;
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 1, 106));
}

fn scalarIdentity(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, depth: u32) ?Definition {
    if (depth == 16) return null;
    const index = reachingDefinition(instructions, graph, before, .{ .register = register }) orelse return null;
    const inst = instructions[index];
    if (inst.opcode == .s_mov_b32 and inst.src0.kind == .sgpr) {
        return scalarIdentity(instructions, graph, index, inst.src0.reg, depth + 1);
    }
    if (inst.opcode == .v_readlane_b32 and inst.src0.kind == .vgpr) {
        const lane = immediate(inst.src1) orelse return null;
        const store_index = reachingDefinition(instructions, graph, index, .{ .register = inst.src0.reg, .lane = lane }) orelse return null;
        const store = instructions[store_index];
        if (store.opcode == .v_writelane_b32 and immediate(store.src1) == lane and store.src0.kind == .sgpr) {
            return scalarIdentity(instructions, graph, store_index, store.src0.reg, depth + 1);
        }
    }
    if (inst.opcode == .unknown or inst.dst.kind != .sgpr or register < inst.dst.reg) return null;
    return .{ .instruction = index, .component = register - inst.dst.reg };
}

fn requiresFallthrough(graph: *const Graph, definition: usize, use: usize, guard: u32) bool {
    if (graph.blocks.items.len > maximum_blocks) return false;
    const start = blockAt(graph, definition) orelse return false;
    const target = blockAt(graph, use) orelse return false;
    if (start == target and definition <= use) return false;
    var visited: [maximum_blocks]bool = @splat(false);
    var queue: [maximum_blocks]u32 = undefined;
    queue[0] = start;
    visited[start] = true;
    var count: usize = 1;
    var cursor: usize = 0;
    while (cursor < count) : (cursor += 1) {
        const block = queue[cursor];
        for (graph.edges.items) |edge| {
            if (edge.from != block or (edge.from == guard and edge.kind == .fallthrough)) continue;
            if (edge.to == target) return false;
            if (visited[edge.to]) continue;
            visited[edge.to] = true;
            queue[count] = edge.to;
            count += 1;
        }
    }
    return true;
}

/// Byte extent required by an indexed vertex fetch, or the full descriptor
/// when an upper bound cannot be proven.
pub fn vertexBufferFetchExtent(
    descriptor: @import("resources.zig").BufferDescriptor,
    inst: Instruction,
    scalar_offset: ?u32,
    index_limit: ?u32,
) u64 {
    // Restrict this optimization to plain read-only formatted fetches. In
    // particular, neither AGC attribute provenance nor IDXEN by itself proves
    // that a shader indexes by the mesh's vertex number.
    const formatted = switch (inst.opcode) {
        .buffer_load_format_x, .buffer_load_format_xy, .buffer_load_format_xyz, .buffer_load_format_xyzw => true,
        else => false,
    };
    if (!formatted or !inst.index_enable or inst.offset_enable or inst.memory_offset < 0 or
        descriptor.stride == 0 or descriptor.swizzle_enabled or descriptor.add_thread_id) return descriptor.size_bytes;
    const limit = index_limit orelse return descriptor.size_bytes;
    if (limit == 0) return descriptor.size_bytes;
    const offset = scalar_offset orelse return descriptor.size_bytes;
    const element = @import("tiling.zig").elementLayoutForUnifiedFormat(descriptor.unified_format) orelse return descriptor.size_bytes;
    const last = @as(u64, limit - 1) * descriptor.stride + offset + @as(u32, @intCast(inst.memory_offset));
    // Preserve 32-bit address wrap and the original out-of-range behavior.
    // Only shorten when every possible fetch is wholly inside the descriptor.
    const end = last + element.bytes;
    if (end > std.math.maxInt(u32) or end > descriptor.size_bytes) return descriptor.size_bytes;
    // Full final records keep interleaved attributes on the same range; SSBO
    // accesses use dwords even when the source element is byte-packed.
    const aligned = std.mem.alignForward(u64, @max(end, @as(u64, limit) * descriptor.stride), 4);
    return @min(descriptor.size_bytes, aligned);
}

/// Exclusive upper bound of an SGPR on shader entry.
pub const EntryBound = struct { register: u32, limit: u32 };

/// A value selected only from unchanged entry VGPRs and integer constants.
/// This proof is shader-local; actual draw limits are never cached with it.
pub const VectorEntryOrigins = struct {
    registers: u256 = 0,
    constant_max: u32 = 0,

    pub fn upperBound(self: VectorEntryOrigins, entries: []const EntryBound) ?u32 {
        var remaining = self.registers;
        var maximum = self.constant_max;
        for (entries) |entry| {
            if (entry.register >= 256 or entry.limit == 0) continue;
            const bit = @as(u256, 1) << @as(u8, @intCast(entry.register));
            if (remaining & bit == 0) continue;
            maximum = @max(maximum, entry.limit - 1);
            remaining &= ~bit;
        }
        if (remaining != 0) return null;
        return std.math.add(u32, maximum, 1) catch null;
    }
};

fn plainVectorOperand(op: rdna2.Operand) bool {
    return !op.absolute and !op.negate and !op.negate_hi and !op.dpp and !op.dpp8 and
        !op.op_sel and !op.op_sel_hi and !op.sdwa_sext and op.sdwa_sel == 6 and
        op.omod == 0 and !op.clamp;
}

fn operandVectorOrigins(instructions: []const Instruction, graph: *const Graph, before: usize, op: rdna2.Operand, depth: u8) ?VectorEntryOrigins {
    if (!plainVectorOperand(op)) return null;
    if (immediate(op)) |value| return .{ .constant_max = value };
    if (op.kind != .vgpr) return null;
    return vectorOrigins(instructions, graph, before, op.reg, depth);
}

/// Follow MOV/CNDMASK only, preserving control-flow and EXEC coverage proofs.
/// Unknown arithmetic, memory indices, partial writes and loop-carried values
/// deliberately retain the full descriptor instead of guessing a mesh index.
pub fn vectorOrigins(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, depth: u8) ?VectorEntryOrigins {
    if (depth >= 16 or register >= 256) return null;
    const incoming = reachingDefinitions(instructions, graph, before, .{ .register = register, .lane = std.math.maxInt(u32) }) orelse return null;
    if (incoming.entry and incoming.count == 0) return .{ .registers = @as(u256, 1) << @as(u8, @intCast(register)) };
    const definitions = vectorLaneDefinitions(instructions, graph, before, register) orelse return null;
    var result = VectorEntryOrigins{};
    for (definitions.items[0..definitions.count]) |definition| {
        const inst = instructions[definition.instruction];
        if (definition.component != 0 or !plainVectorOperand(inst.dst)) return null;
        if (inst.opcode != .v_mov_b32 and inst.opcode != .v_cndmask_b32) return null;
        const a = operandVectorOrigins(instructions, graph, definition.instruction, inst.src0, depth + 1) orelse return null;
        result.registers |= a.registers;
        result.constant_max = @max(result.constant_max, a.constant_max);
        if (inst.opcode == .v_cndmask_b32) {
            const b = operandVectorOrigins(instructions, graph, definition.instruction, inst.src1, depth + 1) orelse return null;
            result.registers |= b.registers;
            result.constant_max = @max(result.constant_max, b.constant_max);
        }
    }
    return result;
}

test "vertex fetch origins cache proofs but not changing draw limits" {
    const v5 = rdna2.Operand{ .kind = .vgpr, .reg = 5 };
    const v8 = rdna2.Operand{ .kind = .vgpr, .reg = 8 };
    const v0 = rdna2.Operand{ .kind = .vgpr, .reg = 0 };
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .v_cndmask_b32, .dst = v0, .src0 = v8, .src1 = v5 },
        .{ .pc = 4, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 1 }, .src0 = v0 },
        .{ .pc = 8, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    var cache = ScalarDefinitionCache.init(std.testing.allocator, &instructions, &graph);
    defer cache.deinit();
    for ([_]u32{ 12, 320, 3 }) |vertices| {
        const origins = cache.vectorEntryOrigins(2, 1).?;
        try std.testing.expectEqual(@as(?u32, @max(vertices, 7)), origins.upperBound(&.{ .{ .register = 5, .limit = vertices }, .{ .register = 8, .limit = 7 } }));
        try std.testing.expect(origins.upperBound(&.{.{ .register = 5, .limit = vertices }}) == null);
    }
    try std.testing.expectEqual(@as(u32, 1), cache.vector_origins.count());
    try std.testing.expect((VectorEntryOrigins{ .constant_max = std.math.maxInt(u32) }).upperBound(&.{}) == null);
}

test "vertex fetch origins reject unknown lanes, modifiers and loop-carried indices" {
    const v0 = rdna2.Operand{ .kind = .vgpr, .reg = 0 };
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const saved = rdna2.Operand{ .kind = .sgpr, .reg = 10 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = saved, .src0 = exec },
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 8, .opcode = .v_mov_b32, .dst = v0, .src0 = .{ .kind = .vgpr, .reg = 5 } },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expect(vectorOrigins(&instructions, &graph, 4, 0, 0) != null);
    instructions[2].src0.dpp8 = true;
    try std.testing.expect(vectorOrigins(&instructions, &graph, 4, 0, 0) == null);
    instructions[2].src0.dpp8 = false;
    instructions[2].dst.sdwa_sel = 4;
    try std.testing.expect(vectorOrigins(&instructions, &graph, 4, 0, 0) == null);
    instructions[2].dst.sdwa_sel = 6;
    instructions[1] = .{ .pc = 4, .opcode = .s_and_saveexec_b64, .dst = saved, .src0 = .{ .kind = .integer_inline_constant, .value = 1 } };
    instructions[3] = .{ .pc = 12, .opcode = .s_mov_b64, .dst = exec, .src0 = saved };
    try std.testing.expect(vectorOrigins(&instructions, &graph, 4, 0, 0) == null);
    instructions[1] = .{ .pc = 4, .opcode = .s_nop };
    instructions[3] = .{ .pc = 12, .opcode = .s_cbranch_scc1, .branch_target = 8 };
    instructions[2].src0 = v0;
    var loop = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer loop.deinit(std.testing.allocator);
    try std.testing.expect(vectorOrigins(&instructions, &loop, 4, 0, 0) == null);
    instructions[2].opcode = .buffer_load_dword;
    try std.testing.expect(vectorOrigins(&instructions, &loop, 4, 0, 0) == null);
}

/// Follow the actual reaching definition back to a bounded system input.
/// Reusing an SGPR later in the shader must not reuse its entry bound.
pub fn scalarEntryUpperBound(instructions: []const Instruction, graph: *const Graph, before: usize, register: u32, entries: []const EntryBound, depth: u8) ?u32 {
    if (depth >= 16) return null;
    const definition = scalarDefinition(instructions, graph, before, register) orelse return null;
    const index = switch (definition) {
        .entry => {
            for (entries) |entry| if (entry.register == register and entry.limit != 0) return entry.limit;
            return null;
        },
        .instruction => |index| index,
    };
    const inst = instructions[index];
    if (inst.dst.kind != .sgpr or inst.dst.reg != register or inst.src0.kind != .sgpr or
        inst.src0.absolute or inst.src0.negate or inst.src0.dpp) return null;
    if (inst.opcode != .s_mov_b32 and inst.opcode != .s_lshr_b32) return null;
    const bound = scalarEntryUpperBound(instructions, graph, index, inst.src0.reg, entries, depth + 1) orelse return null;
    if (inst.opcode == .s_mov_b32) return bound;
    const shift: u5 = @truncate(immediate(inst.src1) orelse return null);
    return ((bound - 1) >> shift) + 1;
}

/// Exclusive upper bound at `use`, or null when not proven. In particular,
/// preserve full 32-bit wrap semantics unless a guard excludes large indices.
pub fn scalarUpperBound(instructions: []const Instruction, graph: *const Graph, use: usize, register: u32) ?u32 {
    var result = scalarBitUpperBound(instructions, graph, use, register, 0);
    if (selectionUpperBound(instructions, graph, use, .{ .kind = .sgpr, .reg = register }, 0)) |bound|
        result = @min(result orelse std.math.maxInt(u32), bound);
    if (scalarLoopUpperBound(instructions, graph, use, register)) |bound|
        result = @min(result orelse std.math.maxInt(u32), bound);
    const value = scalarIdentity(instructions, graph, use, register, 0) orelse return result;
    for (graph.blocks.items) |block| {
        if (block.instruction_count < 2) continue;
        const branch_index = block.first_instruction + block.instruction_count - 1;
        if (branch_index >= use or branch_index <= value.instruction) continue;
        const branch = instructions[branch_index];
        const compare = instructions[branch_index - 1];
        if (branch.opcode != .s_cbranch_scc1 or compare.opcode != .s_cmp_ge_u32 or compare.src0.kind != .sgpr) continue;
        const bound = immediate(compare.src1) orelse continue;
        const compared = scalarIdentity(instructions, graph, branch_index - 1, compare.src0.reg, 0) orelse continue;
        if (!std.meta.eql(value, compared) or !requiresFallthrough(graph, value.instruction, use, block.index)) continue;
        result = @min(result orelse std.math.maxInt(u32), bound);
    }
    return result;
}

/// Bound a finite choice of constants, including values selected from active
/// VGPR lanes. Lane-definition proofs include earlier values retained by EXEC.
fn selectionUpperBound(instructions: []const Instruction, graph: *const Graph, before: usize, source: rdna2.Operand, depth: u8) ?u32 {
    if (depth >= 16 or source.negate or source.absolute or source.dpp or source.sdwa_sel != 6) return null;
    if (immediate(source)) |value| return std.math.add(u32, value, 1) catch null;
    if (source.kind == .vgpr) {
        const definitions = vectorLaneDefinitions(instructions, graph, before, source.reg) orelse return null;
        return selectionDefinitionsBound(instructions, graph, definitions, depth);
    }
    const register = @import("scalar_provenance.zig").scalarRegisterIndex(source) orelse return null;
    const index = reachingDefinition(instructions, graph, before, .{ .register = @intCast(register) }) orelse return null;
    const inst = instructions[index];
    if (inst.opcode == .v_readfirstlane_b32 or inst.opcode == .v_readlane_b32) {
        const definitions = scalarLaneDefinitions(instructions, graph, before, @intCast(register), 0) orelse return null;
        return selectionDefinitionsBound(instructions, graph, definitions, depth);
    }
    return selectionProducerBound(instructions, graph, .{ .instruction = index, .component = 0 }, depth);
}

fn selectionDefinitionsBound(instructions: []const Instruction, graph: *const Graph, definitions: LaneDefinitions, depth: u8) ?u32 {
    var result: u32 = 0;
    for (definitions.items[0..definitions.count]) |definition| result = @max(result, selectionProducerBound(instructions, graph, definition, depth) orelse return null);
    return if (result == 0) null else result;
}

fn selectionProducerBound(instructions: []const Instruction, graph: *const Graph, definition: Definition, depth: u8) ?u32 {
    const inst = instructions[definition.instruction];
    if (definition.component != 0 or inst.dst.sdwa_sel != 6 or inst.dst.omod != 0 or inst.dst.clamp) return null;
    switch (inst.opcode) {
        .s_mov_b32, .v_mov_b32 => return selectionUpperBound(instructions, graph, definition.instruction, inst.src0, depth + 1),
        .s_cselect_b32, .v_cndmask_b32 => return @max(
            selectionUpperBound(instructions, graph, definition.instruction, inst.src0, depth + 1) orelse return null,
            selectionUpperBound(instructions, graph, definition.instruction, inst.src1, depth + 1) orelse return null,
        ),
        else => return null,
    }
}

/// A zero-based unit counter, with every recurrence guarded by counter < N.
/// Both reaching-definition checks are necessary: a separate write before
/// the increment could otherwise introduce negative or wrapping values.
fn scalarLoopUpperBound(instructions: []const Instruction, graph: *const Graph, use: usize, register: u32) ?u32 {
    const location = Location{ .register = register };
    const definitions = reachingDefinitions(instructions, graph, use, location) orelse return null;
    if (definitions.entry or definitions.count != 2 or graph.blocks.items.len > maximum_blocks) return null;
    const initial_index = @min(definitions.items[0], definitions.items[1]);
    const increment_index = @max(definitions.items[0], definitions.items[1]);
    if (initial_index >= use or increment_index < use or increment_index + 2 >= instructions.len) return null;
    const initial = instructions[initial_index];
    const increment = instructions[increment_index];
    if (initial.opcode != .s_mov_b32 or initial.dst.kind != .sgpr or initial.dst.reg != register or immediate(initial.src0) != 0 or
        increment.opcode != .s_add_i32 or increment.dst.kind != .sgpr or increment.dst.reg != register or
        increment.src0.kind != .sgpr or increment.src0.reg != register or immediate(increment.src1) != 1) return null;
    const prior = reachingDefinitions(instructions, graph, increment_index, location) orelse return null;
    if (prior.entry or prior.count != 2 or @min(prior.items[0], prior.items[1]) != initial_index or
        @max(prior.items[0], prior.items[1]) != increment_index) return null;
    const compare = instructions[increment_index + 1];
    const branch = instructions[increment_index + 2];
    if ((compare.opcode != .s_cmp_lt_i32 and compare.opcode != .s_cmp_lt_u32) or
        compare.src0.kind != .sgpr or compare.src0.reg != register or branch.opcode != .s_cbranch_scc1) return null;
    const bound = immediate(compare.src1) orelse return null;
    if (bound == 0 or bound > std.math.maxInt(i32)) return null;
    const header_pc = branch.branch_target;
    if (header_pc <= initial.pc or header_pc > instructions[use].pc) return null;
    const guard = blockAt(graph, increment_index) orelse return null;
    if (blockAt(graph, increment_index + 2) != guard) return null;
    const target = blockAt(graph, use) orelse return null;
    // Starting after the increment, no path may return to the use without
    // taking this comparison's true edge. A fallthrough/bypass invalidates
    // the induction even if the conventional back edge is also present.
    var visited: [maximum_blocks]bool = @splat(false);
    var queue: [maximum_blocks]u32 = undefined;
    queue[0] = guard;
    visited[guard] = true;
    var length: usize = 1;
    var cursor: usize = 0;
    while (cursor < length) : (cursor += 1) {
        for (graph.edges.items) |edge| {
            if (edge.from != queue[cursor] or (edge.from == guard and edge.kind == .branch)) continue;
            if (edge.to == target) return null;
            if (visited[edge.to]) continue;
            visited[edge.to] = true;
            queue[length] = edge.to;
            length += 1;
        }
    }
    return bound;
}

pub const ScalarLoopLimit = struct { operand: rdna2.Operand, before_pc: u32 };

/// Locate the comparison whose true result is required by this block's
/// fallthrough. A nonzero mask selected as SCC ? value : 0 also proves SCC;
/// both halves must follow the same MOV_B64 chain inside this block.
fn fallthroughComparison(instructions: []const Instruction, first: usize, branch: usize) ?usize {
    var before = branch;
    switch (instructions[branch].opcode) {
        .s_cbranch_scc0 => {},
        .s_cbranch_vccz, .s_cbranch_execz => {
            var register: usize = if (instructions[branch].opcode == .s_cbranch_vccz) 106 else 126;
            while (true) {
                const definition = found: {
                    while (before > first) {
                        before -= 1;
                        if (writes(instructions[before], .{ .register = @intCast(register) }) or
                            writes(instructions[before], .{ .register = @intCast(register + 1) })) break :found before;
                    }
                    return null;
                };
                const inst = instructions[definition];
                if (@import("scalar_provenance.zig").scalarRegisterIndex(inst.dst) != register or
                    inst.src0.negate or inst.src0.negate_hi or inst.src0.absolute or
                    inst.src1.negate or inst.src1.negate_hi or inst.src1.absolute) return null;
                if (inst.opcode == .s_cselect_b64) {
                    if (immediate(inst.src1) != 0) return null;
                    break;
                }
                if (inst.opcode != .s_mov_b64) return null;
                register = @import("scalar_provenance.zig").scalarRegisterIndex(inst.src0) orelse return null;
                if (register >= 127) return null;
            }
        },
        else => return null,
    }
    while (before > first) {
        before -= 1;
        if (instructions[before].opcode != .s_nop) return before;
    }
    return null;
}

/// A zero-based, unit-increment while loop whose true comparison dominates
/// every use, including the first iteration and all back edges. The caller
/// must recover the uniform limit at before_pc and require 0 < limit <= INT_MAX:
/// this also proves the increment cannot wrap into a negative signed value.
pub fn scalarGuardedLoopLimit(instructions: []const Instruction, graph: *const Graph, use: usize, register: u32) ?ScalarLoopLimit {
    const location = Location{ .register = register };
    const definitions = reachingDefinitions(instructions, graph, use, location) orelse return null;
    if (definitions.entry or definitions.count != 2) return null;
    const initial_index = @min(definitions.items[0], definitions.items[1]);
    const increment_index = @max(definitions.items[0], definitions.items[1]);
    if (initial_index >= use or increment_index <= use) return null;
    const initial = instructions[initial_index];
    const increment = instructions[increment_index];
    if (initial.opcode != .s_mov_b32 or initial.dst.kind != .sgpr or initial.dst.reg != register or immediate(initial.src0) != 0 or
        increment.opcode != .s_add_i32 or increment.dst.kind != .sgpr or increment.dst.reg != register or
        increment.src0.kind != .sgpr or increment.src0.reg != register or immediate(increment.src1) != 1) return null;
    const prior = reachingDefinitions(instructions, graph, increment_index, location) orelse return null;
    if (prior.entry or prior.count != 2 or @min(prior.items[0], prior.items[1]) != initial_index or
        @max(prior.items[0], prior.items[1]) != increment_index) return null;
    for (graph.blocks.items) |block| {
        if (block.instruction_count < 2) continue;
        const branch_index = block.first_instruction + block.instruction_count - 1;
        if (branch_index <= initial_index or branch_index >= use) continue;
        const compare_index = fallthroughComparison(instructions, block.first_instruction, branch_index) orelse continue;
        const compare = instructions[compare_index];
        if ((compare.opcode != .s_cmp_lt_i32 and compare.opcode != .s_cmp_lt_u32) or
            compare.src0.kind != .sgpr or compare.src0.reg != register or
            compare.src0.negate or compare.src0.absolute or compare.src1.negate or compare.src1.absolute) continue;
        const compared = reachingDefinitions(instructions, graph, compare_index, location) orelse continue;
        if (compared.entry or compared.count != 2 or @min(compared.items[0], compared.items[1]) != initial_index or
            @max(compared.items[0], compared.items[1]) != increment_index) continue;
        if (!requiresFallthrough(graph, initial_index, use, block.index) or
            !requiresFallthrough(graph, increment_index, use, block.index)) continue;
        return .{ .operand = compare.src1, .before_pc = compare.pc };
    }
    return null;
}

test "uniform while-loop limits guard initialization and every recurrence" {
    const counter = rdna2.Operand{ .kind = .sgpr, .reg = 17 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b32, .dst = counter, .src0 = .{ .kind = .integer_inline_constant, .value = 0 } },
        .{ .pc = 4, .opcode = .s_cmp_lt_i32, .src0 = counter, .src1 = .{ .kind = .sgpr, .reg = 16 } },
        .{ .pc = 8, .opcode = .s_cbranch_scc0, .branch_target = 32 },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_lshl_b32, .dst = .{ .kind = .vcc_lo }, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 5 } },
        .{ .pc = 20, .opcode = .s_add_i32, .dst = counter, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 24, .opcode = .s_nop },
        .{ .pc = 28, .opcode = .s_branch, .branch_target = 4 },
        .{ .pc = 32, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    const limit = scalarGuardedLoopLimit(&instructions, &graph, 4, 17).?;
    try std.testing.expectEqual(@as(u32, 4), limit.before_pc);
    try std.testing.expectEqual(@as(u32, 16), limit.operand.reg);
    instructions[0].src0.value = 0xffff_ffff;
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 4, 17) == null);
    instructions[0].src0.value = 0;
    instructions[5].src1.value = 2;
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 4, 17) == null);
    instructions[5].src1.value = 1;
    instructions[3] = .{ .pc = 12, .opcode = .s_mov_b32, .dst = counter, .src0 = .{ .kind = .integer_inline_constant, .value = 99 } };
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 4, 17) == null);
    instructions[3] = .{ .pc = 12, .opcode = .s_nop };
    instructions[7].branch_target = 12;
    var bypass = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer bypass.deinit(std.testing.allocator);
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &bypass, 4, 17) == null);
}

test "uniform loop limits follow nonzero conditional masks with both halves intact" {
    const counter = rdna2.Operand{ .kind = .sgpr, .reg = 68 };
    const pair = rdna2.Operand{ .kind = .sgpr, .reg = 2 };
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const vcc = rdna2.Operand{ .kind = .vcc_lo };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b32, .dst = counter, .src0 = .{ .kind = .integer_inline_constant, .value = 0 } },
        .{ .pc = 4, .opcode = .s_cbranch_execz, .branch_target = 52 },
        .{ .pc = 8, .opcode = .s_cmp_lt_u32, .src0 = counter, .src1 = pair },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_cselect_b64, .dst = pair, .src0 = exec, .src1 = .{ .kind = .integer_inline_constant, .value = 0 } },
        .{ .pc = 20, .opcode = .s_mov_b64, .dst = vcc, .src0 = pair },
        .{ .pc = 24, .opcode = .s_mov_b64, .dst = exec, .src0 = pair },
        .{ .pc = 28, .opcode = .s_nop },
        .{ .pc = 32, .opcode = .s_cbranch_vccz, .branch_target = 52 },
        .{ .pc = 36, .opcode = .s_nop },
        .{ .pc = 40, .opcode = .s_mul_i32, .dst = vcc, .src0 = counter, .src1 = .{ .kind = .literal_constant, .value = 440 } },
        .{ .pc = 44, .opcode = .s_add_i32, .dst = counter, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 48, .opcode = .s_branch, .branch_target = 4 },
        .{ .pc = 52, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    for ([_]rdna2.Opcode{ .s_cbranch_vccz, .s_cbranch_execz }) |branch| {
        instructions[8].opcode = branch;
        const limit = scalarGuardedLoopLimit(&instructions, &graph, 10, 68).?;
        try std.testing.expectEqual(@as(u32, 8), limit.before_pc);
        try std.testing.expectEqual(pair, limit.operand);
    }
    instructions[8].opcode = .s_cbranch_vccz;
    instructions[4].src1.value = 1; // nonzero no longer implies SCC
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 10, 68) == null);
    instructions[4].src1.value = 0;
    instructions[7] = .{ .pc = 28, .opcode = .s_mov_b32, .dst = .{ .kind = .vcc_hi }, .src0 = pair };
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 10, 68) == null);
    instructions[7] = .{ .pc = 28, .opcode = .s_nop };
    instructions[3] = .{ .pc = 12, .opcode = .s_and_b32, .dst = .{ .kind = .sgpr, .reg = 12 }, .src0 = pair, .src1 = pair }; // overwrites SCC
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 10, 68) == null);
    instructions[3] = .{ .pc = 12, .opcode = .s_nop };
    instructions[5].src0 = exec; // bypasses the conditional select
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &graph, 10, 68) == null);
    instructions[5].src0 = pair;
    instructions[12].branch_target = 36; // recurrence bypasses the guard
    var bypass = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer bypass.deinit(std.testing.allocator);
    try std.testing.expect(scalarGuardedLoopLimit(&instructions, &bypass, 10, 68) == null);
}

test "counted scalar image loops require a bounded recurrence" {
    const counter = rdna2.Operand{ .kind = .sgpr, .reg = 16 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b32, .dst = counter, .src0 = .{ .kind = .integer_inline_constant, .value = 0 } },
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 8, .opcode = .s_lshl_b32, .dst = .{ .kind = .vcc_lo }, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 5 } },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_add_i32, .dst = counter, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 20, .opcode = .s_cmp_lt_i32, .src0 = counter, .src1 = .{ .kind = .integer_inline_constant, .value = 6 } },
        .{ .pc = 24, .opcode = .s_cbranch_scc1, .branch_target = 4 },
        .{ .pc = 28, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 6), scalarUpperBound(&instructions, &graph, 2, 16));
    instructions[5].opcode = .s_cmp_lt_u32;
    try std.testing.expectEqual(@as(?u32, 6), scalarUpperBound(&instructions, &graph, 2, 16));
    instructions[0].src0.value = 0xffff_ffff;
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 2, 16));
    instructions[0].src0.value = 0;
    instructions[4].src1.value = 2;
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 2, 16));
    instructions[4].src1.value = 1;
    instructions[3] = .{ .pc = 12, .opcode = .s_mov_b32, .dst = counter, .src0 = .{ .kind = .integer_inline_constant, .value = 0xffff_ffff } };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 2, 16));
    instructions[3] = .{ .pc = 12, .opcode = .s_nop };
    instructions[7] = .{ .pc = 28, .opcode = .s_branch, .branch_target = 4 };
    var bypass = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer bypass.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &bypass, 2, 16));
}

test "dispatch bounds follow shifted workgroup IDs but reject overwritten and ambiguous inputs" {
    const group = rdna2.Operand{ .kind = .sgpr, .reg = 3 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_nop },
        .{ .pc = 4, .opcode = .s_lshr_b32, .dst = group, .src0 = group, .src1 = .{ .kind = .integer_inline_constant, .value = 4 } },
        .{ .pc = 8, .opcode = .s_mul_i32, .dst = .{ .kind = .vcc_hi }, .src0 = group, .src1 = .{ .kind = .literal_constant, .value = 440 } },
        .{ .pc = 12, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    const entries = [_]EntryBound{.{ .register = 3, .limit = 112 }};
    try std.testing.expectEqual(@as(?u32, 7), scalarEntryUpperBound(&instructions, &graph, 2, 3, &entries, 0));
    try std.testing.expectEqual(@as(?u32, 8), scalarEntryUpperBound(&instructions, &graph, 2, 3, &.{.{ .register = 3, .limit = 113 }}, 0));
    try std.testing.expect(scalarEntryUpperBound(&instructions, &graph, 2, 3, &.{}, 0) == null);
    instructions[0] = .{ .pc = 0, .opcode = .s_mov_b32, .dst = group, .src0 = .{ .kind = .literal_constant, .value = 0xffff_ffff } };
    try std.testing.expect(scalarEntryUpperBound(&instructions, &graph, 2, 3, &entries, 0) == null);
    instructions[0] = .{ .pc = 0, .opcode = .s_cbranch_scc1, .branch_target = 8 };
    var branched = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer branched.deinit(std.testing.allocator);
    try std.testing.expect(scalarEntryUpperBound(&instructions, &branched, 2, 3, &entries, 0) == null);
}

test "waterfall lane indices retain the vector shift bound" {
    const s2 = rdna2.Operand{ .kind = .sgpr, .reg = 2 };
    const s70 = rdna2.Operand{ .kind = .sgpr, .reg = 70 };
    const v12 = rdna2.Operand{ .kind = .vgpr, .reg = 12 };
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const vcc = rdna2.Operand{ .kind = .vcc_lo };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .v_lshrrev_b32, .dst = v12, .src0 = .{ .kind = .integer_inline_constant, .value = 16 }, .src1 = .{ .kind = .vgpr, .reg = 1 } },
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 8, .opcode = .s_mov_b64, .dst = s2, .src0 = exec },
        .{ .pc = 12, .opcode = .s_ff1_i32_b64, .dst = vcc, .src0 = s2 },
        .{ .pc = 16, .opcode = .v_readlane_b32, .dst = s70, .src0 = v12, .src1 = vcc },
        .{ .pc = 20, .opcode = .s_mul_i32, .dst = .{ .kind = .vcc_hi }, .src0 = s70, .src1 = .{ .kind = .literal_constant, .value = 592 } },
        .{ .pc = 24, .opcode = .s_andn2_b64, .dst = s2, .src0 = s2, .src1 = .{ .kind = .sgpr, .reg = 60 } },
        .{ .pc = 28, .opcode = .s_cbranch_scc1, .branch_target = 12 },
        .{ .pc = 32, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 65536), scalarUpperBound(&instructions, &graph, 5, 70));
    instructions[6].opcode = .s_or_b64; // can introduce lanes which never received the shift
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 5, 70));
    instructions[6].opcode = .s_andn2_b64;
    instructions[1] = .{ .pc = 4, .opcode = .s_mov_b64, .dst = exec, .src0 = s70 };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 5, 70));
    instructions[1] = .{ .pc = 4, .opcode = .s_nop };
    instructions[6] = .{ .pc = 24, .opcode = .s_mov_b32, .dst = .{ .kind = .sgpr, .reg = 3 }, .src0 = s70 };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 5, 70));
}

test "waterfall image lanes preserve a mask saved through VCC before the fetch" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const vcc = rdna2.Operand{ .kind = .vcc_lo };
    const s8 = rdna2.Operand{ .kind = .sgpr, .reg = 8 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = vcc, .src0 = exec },
        .{ .pc = 4, .opcode = .s_nop },
        .{ .pc = 8, .opcode = .image_load, .dst = .{ .kind = .vgpr, .reg = 15 } },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_mov_b64, .dst = exec, .src0 = vcc },
        .{ .pc = 20, .opcode = .s_mov_b64, .dst = s8, .src0 = vcc },
        .{ .pc = 24, .opcode = .s_ff1_i32_b64, .dst = vcc, .src0 = s8 },
        .{ .pc = 28, .opcode = .v_readlane_b32, .dst = .{ .kind = .sgpr, .reg = 26 }, .src0 = .{ .kind = .vgpr, .reg = 15 }, .src1 = vcc },
        .{ .pc = 32, .opcode = .s_mul_i32 },
        .{ .pc = 36, .opcode = .s_andn2_b64, .dst = s8, .src0 = s8, .src1 = .{ .kind = .sgpr, .reg = 24 } },
        .{ .pc = 40, .opcode = .s_cbranch_scc1, .branch_target = 24 },
        .{ .pc = 44, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 2, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 8, 26, 0));
    instructions[1] = .{ .pc = 4, .opcode = .s_mov_b64, .dst = exec, .src0 = s8 };
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 8, 26, 0) == null);
    instructions[1] = .{ .pc = 4, .opcode = .s_nop };
    instructions[9].opcode = .s_or_b64;
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 8, 26, 0) == null);
    instructions[9].opcode = .s_andn2_b64;
    instructions[3] = .{ .pc = 12, .opcode = .s_mov_b32, .dst = .{ .kind = .vcc_hi }, .src0 = s8 };
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 8, 26, 0) == null);
    instructions[3] = .{ .pc = 12, .opcode = .v_cmp_eq_u32, .family = .vopc, .dst = vcc };
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 8, 26, 0) == null);
    // Terrain masks also save the fetch's active lanes while entering a
    // conditional branch, then restore that saved mask for their waterfall.
    instructions[0] = .{ .pc = 0, .opcode = .s_nop };
    instructions[3] = .{ .pc = 12, .opcode = .s_and_saveexec_b64, .dst = vcc, .src0 = s8 };
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 2, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 8, 26, 0));
    // Saving before a narrowing fetch does not prove that all saved lanes
    // received its value.
    instructions[0] = instructions[3];
    instructions[0].pc = 0;
    instructions[3] = .{ .pc = 12, .opcode = .s_nop };
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 8, 26, 0) == null);
}

test "waterfall masks follow restored EXEC across conditional blocks" {
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const vcc = rdna2.Operand{ .kind = .vcc_lo };
    const s8 = rdna2.Operand{ .kind = .sgpr, .reg = 8 };
    const s10 = rdna2.Operand{ .kind = .sgpr, .reg = 10 };
    const other = rdna2.Operand{ .kind = .sgpr, .reg = 12 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b64, .dst = s8, .src0 = exec },
        .{ .pc = 4, .opcode = .v_cmpx_gt_u32, .dst = exec },
        .{ .pc = 8, .opcode = .s_cbranch_execz, .branch_target = 16 },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_mov_b64, .dst = exec, .src0 = s8 },
        .{ .pc = 20, .opcode = .image_load, .dst = .{ .kind = .vgpr, .reg = 15 } },
        .{ .pc = 24, .opcode = .v_cmpx_gt_u32, .dst = exec },
        .{ .pc = 28, .opcode = .s_cbranch_execz, .branch_target = 36 },
        .{ .pc = 32, .opcode = .s_nop },
        .{ .pc = 36, .opcode = .s_mov_b64, .dst = exec, .src0 = s8 },
        .{ .pc = 40, .opcode = .s_and_saveexec_b64, .dst = s10, .src0 = other },
        .{ .pc = 44, .opcode = .s_cbranch_execz, .branch_target = 52 },
        .{ .pc = 48, .opcode = .s_nop },
        .{ .pc = 52, .opcode = .s_mov_b64, .dst = exec, .src0 = s10 },
        .{ .pc = 56, .opcode = .s_ff1_i32_b64, .dst = vcc, .src0 = s10 },
        .{ .pc = 60, .opcode = .v_readlane_b32, .dst = .{ .kind = .sgpr, .reg = 26 }, .src0 = .{ .kind = .vgpr, .reg = 15 }, .src1 = vcc },
        .{ .pc = 64, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 5, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 16, 26, 0));
    // Without restoration before the fetch, the older snapshot includes
    // lanes which never received an index.
    instructions[4].opcode = .s_nop;
    instructions[4].dst = .{};
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 16, 26, 0) == null);
    instructions[4].opcode = .s_mov_b64;
    instructions[4].dst = exec;
    instructions[9].src0 = other;
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 16, 26, 0) == null);
    instructions[9].src0 = s8;
    // A SAVEEXEC snapshot from before the fetch is also valid when explicitly
    // restored, even though it narrowed EXEC at the time of the save.
    instructions[0].opcode = .s_and_saveexec_b64;
    instructions[0].src0 = other;
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 5, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 16, 26, 0));
    // Implicit EXEC writes must also invalidate the pre-fetch restoration.
    instructions[4] = .{ .pc = 16, .opcode = .s_and_saveexec_b64, .dst = other, .src0 = s8 };
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 16, 26, 0) == null);
    instructions[4] = .{ .pc = 16, .opcode = .s_mov_b64, .dst = exec, .src0 = s8 };
    instructions[15].opcode = .v_readfirstlane_b32;
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 5, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 16, 26, 0));
    instructions[0].opcode = .s_andn1_saveexec_b64;
    try std.testing.expectEqual(@as(?Definition, .{ .instruction = 5, .component = 0 }), scalarLaneDefinition(&instructions, &graph, 16, 26, 0));
    instructions[13].src0 = other;
    try std.testing.expect(scalarLaneDefinition(&instructions, &graph, 16, 26, 0) == null);
}

test "unsigned index bound follows a scalar spill through a guarded loop" {
    const s0 = rdna2.Operand{ .kind = .sgpr, .reg = 0 };
    const s2 = rdna2.Operand{ .kind = .sgpr, .reg = 2 };
    const v18 = rdna2.Operand{ .kind = .vgpr, .reg = 18 };
    const lane = rdna2.Operand{ .kind = .integer_inline_constant, .value = 4 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_load_dword, .dst = s0 },
        .{ .pc = 4, .opcode = .v_writelane_b32, .dst = v18, .src0 = s0, .src1 = lane },
        .{ .pc = 8, .opcode = .s_cmp_ge_u32, .src0 = s0, .src1 = .{ .kind = .literal_constant, .value = 255 } },
        .{ .pc = 12, .opcode = .s_cbranch_scc1, .branch_target = 36 },
        .{ .pc = 16, .opcode = .s_mov_b32, .dst = s0, .src0 = .{ .kind = .literal_constant, .value = 999 } },
        .{ .pc = 20, .opcode = .v_readlane_b32, .dst = s2, .src0 = v18, .src1 = lane },
        .{ .pc = 24, .opcode = .s_mulk_i32, .dst = s2, .src0 = s2, .src1 = .{ .kind = .literal_constant, .value = 368 } },
        .{ .pc = 28, .opcode = .s_buffer_load_dwordx8 },
        .{ .pc = 32, .opcode = .s_branch, .branch_target = 0 },
        .{ .pc = 36, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 255), scalarUpperBound(&instructions, &graph, 6, 2));
    // An ordinary VGPR write invalidates the saved scalar.
    instructions[4] = .{ .pc = 16, .opcode = .v_mov_b32, .dst = v18 };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 2));
    instructions[4] = .{ .pc = 16, .opcode = .s_nop };
    // Taking the comparison's true edge must not establish an upper bound.
    instructions[3].opcode = .s_cbranch_scc0;
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 2));
    instructions[3].opcode = .s_cbranch_scc1;
    // A path from the guarded definition to the use that bypasses the guard
    // must retain the unbounded/wrapping interpretation.
    try graph.edges.append(std.testing.allocator, .{ .from = 0, .to = 1, .kind = .branch });
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 2));
}

test "constant selections retain values from lanes outside a later EXEC write" {
    const vector = rdna2.Operand{ .kind = .vgpr, .reg = 3 };
    const exec = rdna2.Operand{ .kind = .exec_lo };
    const saved = rdna2.Operand{ .kind = .sgpr, .reg = 8 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .v_mov_b32, .dst = vector, .src0 = .{ .kind = .integer_inline_constant, .value = 7 } },
        .{ .pc = 4, .opcode = .s_mov_b64, .dst = saved, .src0 = exec },
        .{ .pc = 8, .opcode = .s_and_b64, .dst = exec, .src0 = exec, .src1 = .{ .kind = .integer_inline_constant, .value = 1 } },
        .{ .pc = 12, .opcode = .v_cndmask_b32, .dst = vector, .src0 = .{ .kind = .integer_inline_constant, .value = 2 }, .src1 = .{ .kind = .integer_inline_constant, .value = 4 } },
        .{ .pc = 16, .opcode = .s_mov_b64, .dst = exec, .src0 = saved },
        .{ .pc = 20, .opcode = .v_readfirstlane_b32, .dst = .{ .kind = .sgpr, .reg = 20 }, .src0 = vector },
        .{ .pc = 24, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 8), scalarUpperBound(&instructions, &graph, 6, 20));
    instructions[0].src0.value = 0;
    try std.testing.expectEqual(@as(?u32, 5), scalarUpperBound(&instructions, &graph, 6, 20));
    instructions[0].src0 = .{ .kind = .vgpr, .reg = 9 };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 20));
    instructions[0].src0 = .{ .kind = .literal_constant, .value = 0xffffffff };
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 20));
}

test "index bounds reject ambiguous reaching definitions" {
    const s0 = rdna2.Operand{ .kind = .sgpr, .reg = 0 };
    const s2 = rdna2.Operand{ .kind = .sgpr, .reg = 2 };
    const instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_load_dword, .dst = s0 },
        .{ .pc = 4, .opcode = .s_cmp_ge_u32, .src0 = s0, .src1 = .{ .kind = .literal_constant, .value = 255 } },
        .{ .pc = 8, .opcode = .s_cbranch_scc1, .branch_target = 28 },
        .{ .pc = 12, .opcode = .s_cbranch_execz, .branch_target = 24 },
        .{ .pc = 16, .opcode = .s_mov_b32, .dst = s2, .src0 = s0 },
        .{ .pc = 20, .opcode = .s_branch, .branch_target = 24 },
        .{ .pc = 24, .opcode = .s_mulk_i32, .dst = s2, .src0 = s2 },
        .{ .pc = 28, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    // s2 can arrive unchanged from entry, bypassing the guarded s0 copy.
    try std.testing.expectEqual(@as(?u32, null), scalarUpperBound(&instructions, &graph, 6, 2));
}

test "scalar definitions ignore unreachable fallthrough after branch specialization" {
    const s4 = rdna2.Operand{ .kind = .sgpr, .reg = 4 };
    var instructions = [_]Instruction{
        .{ .pc = 0, .opcode = .s_mov_b32, .dst = s4, .src0 = .{ .kind = .sgpr, .reg = 0 } },
        .{ .pc = 4, .opcode = .s_branch, .branch_target = 16 },
        .{ .pc = 8, .opcode = .s_mov_b32, .dst = s4, .src0 = .{ .kind = .sgpr, .reg = 1 } },
        .{ .pc = 12, .opcode = .s_nop },
        .{ .pc = 16, .opcode = .s_endpgm },
    };
    var graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?ScalarDefinition, .{ .instruction = 0 }), scalarDefinition(&instructions, &graph, 4, 4));
    try std.testing.expect(scalarDefinition(&instructions, &graph, 3, 4) == null);
    // The same predecessor must participate when the branch is conditional.
    instructions[1].opcode = .s_cbranch_scc1;
    graph.deinit(std.testing.allocator);
    graph = try rdna2.control_flow.buildInstructions(std.testing.allocator, &instructions);
    try std.testing.expect(scalarDefinition(&instructions, &graph, 4, 4) == null);
}
