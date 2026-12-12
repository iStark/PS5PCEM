// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Guest graphics routing is selected by VGT_SHADER_STAGES_EN. Program addresses
//! can remain in disabled banks across draws; their presence is not an enable.
const std = @import("std");
const gpu = @import("gpu");
const rdna2 = @import("rdna2");
const native = @import("root.zig");

pub fn hasDepthPlane(state: *const gpu.State) bool {
    return (state.readRegister(.context, 0x010) orelse 0) & 3 != 0;
}

/// Z_INVALID and STENCIL_INVALID disable their planes independently of the
/// test/clear bits left in DB_DEPTH_CONTROL and DB_RENDER_CONTROL. Do not use
/// a missing decoded target as this check: a valid format with an incomplete
/// descriptor must still be rejected by attachment validation.
pub fn effectiveDepthControl(state: *const gpu.State) gpu.resources.DepthControl {
    var control = gpu.resources.decodeDepthControl(state);
    if (!hasDepthPlane(state)) {
        control.test_enabled = false;
        control.write_enabled = false;
        control.clear_enabled = false;
    }
    if ((state.readRegister(.context, 0x011) orelse 0) & 1 == 0) {
        control.stencil_enabled = false;
        control.stencil_clear_enabled = false;
        control.backface_enabled = false;
    }
    return control;
}

test "invalid depth and stencil formats independently disable stale tests and clears" {
    var state = gpu.State{};
    try state.writeRegister(.context, 0x200, 0x007007ff);
    try state.writeRegister(.context, 0, 3);
    for ([_]u32{ 0, 1, 2, 3 }) |depth| {
        for ([_]u32{ 0, 1 }) |stencil| {
            try state.writeRegister(.context, 0x010, depth);
            try state.writeRegister(.context, 0x011, stencil);
            const control = effectiveDepthControl(&state);
            try std.testing.expectEqual(depth != 0, hasDepthPlane(&state));
            try std.testing.expectEqual(depth != 0, control.test_enabled);
            try std.testing.expectEqual(depth != 0, control.write_enabled);
            try std.testing.expectEqual(depth != 0, control.clear_enabled);
            try std.testing.expectEqual(stencil != 0, control.stencil_enabled);
            try std.testing.expectEqual(stencil != 0, control.stencil_clear_enabled);
            try std.testing.expectEqual(stencil != 0, control.backface_enabled);
        }
    }
}

/// A bound null-export PS has no stores, depth export or coverage changes.
/// Only this exact terminal form can accompany a CPU metadata expansion;
/// a discarded/conditional fragment must not turn into a full-surface update.
pub fn isNullFragment(program: *const rdna2.Program) bool {
    const code = program.instructions.items;
    if (code.len != 2 or code[1].opcode != .s_endpgm) return false;
    const output = code[0];
    return output.opcode == .exp and output.export_target == 9 and output.export_enable == 0 and output.export_done;
}

test "metadata utility accepts only a terminal null-export fragment" {
    var program = try rdna2.decodeProgram(std.testing.allocator, &.{ 0xf8001890, 0, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    try std.testing.expect(isNullFragment(&program));
    for ([_]u6{ 0, 8, 12 }) |target| {
        program.instructions.items[0].export_target = target;
        try std.testing.expect(!isNullFragment(&program));
    }
    program.instructions.items[0].export_target = 9;
    program.instructions.items[0].export_enable = 1;
    try std.testing.expect(!isNullFragment(&program));
    program.instructions.items[0].export_enable = 0;
    program.instructions.items[1].opcode = .s_branch;
    try std.testing.expect(!isNullFragment(&program));
    var discard = try rdna2.decodeProgram(std.testing.allocator, &.{ 0xbefe0480, 0xf8001890, 0, 0xbf810000 });
    defer discard.deinit(std.testing.allocator);
    try std.testing.expect(!isNullFragment(&discard));
}

/// A depth-only packet can omit the pixel program outright. DB_SHADER_CONTROL
/// then decides whether the PS has any observable effect. Z_ORDER and
/// ALPHA_TO_MASK_DISABLE are irrelevant with every color export unused; any
/// other bit (coverage, kills, depth/stencil/mask exports, EXEC_ON_NOOP or an
/// unrecognized extension) still needs the guest fragment stage. Alpha-to-mask
/// also consumes PS alpha unless it is explicitly disabled.
pub fn depthPassNeedsFragment(state: *const gpu.State) bool {
    const control = state.readRegister(.context, 0x203) orelse return true; // DB_SHADER_CONTROL
    const alpha_to_mask = state.readRegister(.context, 0x2dc) orelse 0; // DB_ALPHA_TO_MASK
    if (alpha_to_mask & 1 != 0 and control & 0x800 == 0) return true;
    return control & ~@as(u32, 0x830) != 0;
}

test "depth prepasses ignore inactive pixel programs but retain every side effect" {
    var state = gpu.State{};
    try std.testing.expect(depthPassNeedsFragment(&state));
    for ([_]u32{ 0, 0x10, 0x20, 0x30, 0x800, 0x830 }) |control| {
        try state.writeRegister(.context, 0x203, control);
        try std.testing.expect(!depthPassNeedsFragment(&state));
    }
    for (0..32) |bit| {
        const control = @as(u32, 1) << @as(u5, @intCast(bit));
        if (control & 0x830 != 0) continue;
        try state.writeRegister(.context, 0x203, control);
        try std.testing.expect(depthPassNeedsFragment(&state));
    }
    try state.writeRegister(.context, 0x203, 0);
    try state.writeRegister(.context, 0x2dc, 1);
    try std.testing.expect(depthPassNeedsFragment(&state));
    try state.writeRegister(.context, 0x203, 0x800);
    try std.testing.expect(!depthPassNeedsFragment(&state));
}

/// A dispatcher does not imply a guest loop: nested selections with terminal
/// exits can require it too. With only forward edges and no indirect calls,
/// each guest block can execute at most once. Reserve one visit per instruction
/// (a conservative upper bound on blocks), so the safety cap cannot truncate it.
pub fn forwardDispatcherBudget(program: *const rdna2.Program, graph: *const rdna2.control_flow.Graph) ?u32 {
    if (program.instructions.items.len == 0 or program.instructions.items.len > 65536 or graph.back_edge_count != 0) return null;
    for (graph.edges.items) |edge| if (edge.to <= edge.from) return null;
    for (program.instructions.items) |inst| {
        if (inst.opcode.isCall() or inst.opcode == .s_setpc_b64) return null;
    }
    return @intCast(@max(256, program.instructions.items.len));
}

test "forward dispatcher budget never admits a guest cycle or indirect call" {
    var program = try rdna2.decodeProgram(std.testing.allocator, &.{ 0xbf068000, 0xbf850001, 0xbf810000, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    var graph = try rdna2.control_flow.build(std.testing.allocator, &program);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 256), forwardDispatcherBudget(&program, &graph));
    graph.back_edge_count = 1;
    try std.testing.expect(forwardDispatcherBudget(&program, &graph) == null);
    graph.back_edge_count = 0;
    program.instructions.items[0].opcode = .s_setpc_b64;
    try std.testing.expect(forwardDispatcherBudget(&program, &graph) == null);
    program.instructions.items[0].opcode = .s_call_b64;
    try std.testing.expect(forwardDispatcherBudget(&program, &graph) == null);
}

/// D3D12 shares reference/read/write masks between faces. Reject combinations
/// that cannot be represented, rather than changing the guest stencil test.
pub fn stencilState(render: gpu.resources.RenderState) !native.Stencil {
    var result = native.Stencil{};
    if (!render.depth_control.stencil_enabled) return result;
    const clear = render.depth_control.stencil_clear_enabled;
    const front = try stencilFace(render.stencil.front, render.depth_control.stencil_compare, clear);
    const back = if (render.depth_control.backface_enabled)
        try stencilFace(render.stencil.back, render.depth_control.stencil_compare_back, clear)
    else
        front;
    const common = if (render.raster.cull_front) back else front;
    if (!render.raster.cull_front and !render.raster.cull_back and
        (front.read_mask != back.read_mask or front.write_mask != back.write_mask or front.reference != back.reference))
        return error.IndependentStencilMasksNotImplemented;
    result.enabled = 1;
    result.read_mask = common.read_mask;
    result.write_mask = common.write_mask;
    result.reference = common.reference;
    result.front = front.front;
    result.back = back.front;
    return result;
}

fn stencilFace(face: gpu.resources.StencilFace, compare: u8, clear: bool) !native.Stencil {
    var result = native.Stencil{ .read_mask = face.compare_mask, .write_mask = if (clear) 0 else face.write_mask, .reference = face.reference };
    const operations = [_]u8{ face.fail, face.depth_fail, face.pass };
    var replacement: ?u8 = null;
    for (operations, 0..) |op, i| {
        if (result.write_mask == 0) continue;
        result.front[i] = switch (op) {
            0 => 1,
            1 => 2,
            2, 3, 4 => 3,
            5 => 4,
            6 => 5,
            7 => 6,
            8 => 7,
            9 => 8,
            12 => if (face.write_mask & ~face.op_value == 0) 6 else return error.StencilOperationNotImplemented,
            else => return error.StencilOperationNotImplemented,
        };
        if (op >= 2 and op <= 4) {
            const value = (if (op == 2) @as(u8, 255) else if (op == 3) face.reference else face.op_value) & face.write_mask;
            if (replacement) |previous| {
                if (previous != value) return error.StencilReplacementNotImplemented;
            }
            replacement = value;
        }
    }
    result.front[3] = @as(u32, compare) + 1;
    if (replacement) |value| {
        const ref = (face.reference & ~face.write_mask) | value;
        if (compare != 0 and compare != 7 and (ref ^ face.reference) & face.compare_mask != 0) return error.StencilReplacementNotImplemented;
        result.reference = ref;
    }
    return result;
}

test "stencil maps hardware operations without losing replacement/test reference semantics" {
    var face = gpu.resources.StencilFace{ .reference = 0x32, .compare_mask = 0xff, .write_mask = 0xff, .op_value = 0x64 };
    for ([_]u8{ 0, 1, 3, 5, 6, 7, 8, 9 }, [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8 }) |guest, host| {
        face.pass = guest;
        const result = try stencilFace(face, 2, false);
        try std.testing.expectEqual(host, result.front[2]);
        try std.testing.expectEqual(@as(u32, 3), result.front[3]);
        try std.testing.expectEqual(@as(u32, 0x32), result.reference);
    }
    face.pass = 4;
    try std.testing.expectError(error.StencilReplacementNotImplemented, stencilFace(face, 2, false));
    try std.testing.expectEqual(@as(u32, 0x64), (try stencilFace(face, 7, false)).reference);
    face.compare_mask = 0x0f;
    face.write_mask = 0xf0;
    try std.testing.expectEqual(@as(u32, 0x62), (try stencilFace(face, 2, false)).reference);
    face.fail = 2;
    try std.testing.expectError(error.StencilReplacementNotImplemented, stencilFace(face, 7, false));
    face.fail = 0;
    face.pass = 12;
    face.op_value = 0xff;
    try std.testing.expectEqual(@as(u32, 6), (try stencilFace(face, 2, false)).front[2]);
    face.op_value = 1;
    try std.testing.expectError(error.StencilOperationNotImplemented, stencilFace(face, 2, false));
    try std.testing.expectEqual(@as(u32, 0), (try stencilFace(face, 2, true)).write_mask);
}

test "stencil back faces share only representable native masks and references" {
    var state: gpu.State = .{};
    var render = gpu.resources.decodeRenderState(&state);
    render.depth_control.stencil_enabled = true;
    render.depth_control.backface_enabled = true;
    render.stencil.front.reference = 3;
    render.stencil.back.reference = 5;
    try std.testing.expectError(error.IndependentStencilMasksNotImplemented, stencilState(render));
    render.raster.cull_front = true;
    try std.testing.expectEqual(@as(u32, 5), (try stencilState(render)).reference);
    render.raster.cull_front = false;
    render.raster.cull_back = true;
    try std.testing.expectEqual(@as(u32, 3), (try stencilState(render)).reference);
    render.depth_control.backface_enabled = false;
    const same = try stencilState(render);
    try std.testing.expectEqual(same.front, same.back);
}

pub const Routing = struct {
    stage: gpu.resources.ShaderStage,
    vertex_wave32: bool,
    fragment_wave32: bool,
};

pub const DepthBias = struct { constant: f32 = 0, slope: f32 = 0, clamp: f32 = 0 };

/// PA_SU_POLY_OFFSET uses 1/16-pixel slope units. Its D16 fixed and D32
/// floating formats agree with native bias units when their precision matches
/// the DSV. Native creation checks float-bias support for non-integral values.
pub fn depthBias(raster: gpu.resources.RasterState, format: u32) !DepthBias {
    const front = if (raster.depth_bias_front) [2]f32{ raster.depth_bias_front_offset, raster.depth_bias_front_scale } else [2]f32{ 0, 0 };
    const back = if (raster.depth_bias_back) [2]f32{ raster.depth_bias_back_offset, raster.depth_bias_back_scale } else [2]f32{ 0, 0 };
    if (!raster.cull_front and !raster.cull_back and !std.meta.eql(front, back)) return error.IndependentDepthBiasNotImplemented;
    const selected = if (raster.cull_front) back else front;
    if (selected[0] == 0 and selected[1] == 0) return .{};
    if (!std.math.isFinite(selected[0]) or !std.math.isFinite(selected[1]) or !std.math.isFinite(raster.depth_bias_clamp)) return error.InvalidDepthBias;
    if (!((raster.depth_bias_format == 0x1e9 and format == 40) or
        (raster.depth_bias_format == 0xf0 and format == 55))) return error.UnsupportedDepthBiasFormat;
    return .{ .constant = selected[0], .slope = selected[1] / 16, .clamp = raster.depth_bias_clamp };
}

test "depth bias converts matching precision and selects only surviving faces" {
    const t = std.testing;
    var raster = gpu.resources.RasterState{ .depth_bias_front = true, .depth_bias_back = true, .depth_bias_format = 0x1e9, .depth_bias_front_offset = 4, .depth_bias_back_offset = 4, .depth_bias_front_scale = 32, .depth_bias_back_scale = 32, .depth_bias_clamp = 0.25 };
    try t.expectEqual(DepthBias{ .constant = 4, .slope = 2, .clamp = 0.25 }, try depthBias(raster, 40));
    try t.expectError(error.UnsupportedDepthBiasFormat, depthBias(raster, 55));
    raster.depth_bias_back_offset = -3;
    try t.expectError(error.IndependentDepthBiasNotImplemented, depthBias(raster, 40));
    raster.cull_back = true;
    try t.expectEqual(@as(f32, 4), (try depthBias(raster, 40)).constant);
    raster.cull_back = false;
    raster.cull_front = true;
    try t.expectEqual(@as(f32, -3), (try depthBias(raster, 40)).constant);
    raster.depth_bias_back_offset = 1.5;
    try t.expectEqual(@as(f32, 1.5), (try depthBias(raster, 40)).constant);
    raster.depth_bias_back_offset = std.math.inf(f32);
    try t.expectError(error.InvalidDepthBias, depthBias(raster, 40));
    raster.depth_bias_back_offset = 2147483648.0;
    try t.expectEqual(@as(f32, 2147483648.0), (try depthBias(raster, 40)).constant);
    raster.depth_bias_back_offset = -4;
    raster.depth_bias_format = 0xf0;
    try t.expectEqual(@as(f32, -4), (try depthBias(raster, 55)).constant);
    raster.depth_bias_back = false;
    try t.expectEqual(DepthBias{}, try depthBias(raster, 0));
}

pub const Interface = struct {
    mask: u32 = 0,
    flat_mask: u32 = 0,
    explicit_mask: u32 = 0,
    flat_vertex: u2 = 0,
    defaults: [32]?u2 = @splat(null),
    controls: [32]u32 = undefined,
    locations: [32]u8 = undefined,
};

/// Guest DI_PT values are not D3D_PRIMITIVE_TOPOLOGY values. In particular,
/// guest 5 is a fan and guest 6 is a strip; D3D12 uses 5 for a strip.
pub fn nativeTopology(guest: u32) !u32 {
    return switch (guest) {
        4, 5, 7, 17 => 4, // List, expanded fan, or RECT_LIST (backend selects NGG strip/GS).
        6 => 5, // DI_PT_TRISTRIP -> D3D_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP
        else => error.UnsupportedPrimitive,
    };
}

test "guest primitive numbers map explicitly and fans never masquerade as strips" {
    try std.testing.expectEqual(@as(u32, 4), try nativeTopology(4));
    try std.testing.expectEqual(@as(u32, 5), try nativeTopology(6));
    try std.testing.expectEqual(@as(u32, 4), try nativeTopology(5));
    try std.testing.expectEqual(@as(u32, 4), try nativeTopology(7));
    try std.testing.expectEqual(@as(u32, 4), try nativeTopology(17));
    try std.testing.expectError(error.UnsupportedPrimitive, nativeTopology(8));
}

/// Fan triangles share the first index. Cyclic rotation preserves winding and
/// makes the guest provoking vertex the first D3D12 list vertex: the previous
/// rim vertex for FIRST, the current rim vertex for LAST (PA_SU_SC_MODE_CNTL).
pub const TriangleFan = struct {
    count: u32,
    indices: []const u8 = &.{},
    element_bytes: u32 = 0,
    first_vertex: u32 = 0,
    base_vertex: i32 = 0,
    restart: ?u32 = null,
    provoking_last: bool = false,

    pub fn expand(self: TriangleFan, allocator: std.mem.Allocator) ![]u8 {
        if (self.element_bytes != 0 and self.element_bytes != 1 and self.element_bytes != 2 and self.element_bytes != 4)
            return error.UnsupportedIndexType;
        if (@as(u64, self.count) * self.element_bytes != self.indices.len) return error.InvalidFanIndices;
        const max_bytes = @as(u64, self.count -| 2) * 12;
        if (max_bytes > 64 * 1024 * 1024) return error.IndexBufferTooLarge;
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        try result.ensureTotalCapacity(allocator, @intCast(max_bytes));
        var anchor: ?u32 = null;
        var previous: ?u32 = null;
        for (0..self.count) |i| {
            const index = switch (self.element_bytes) {
                0 => try std.math.add(u32, self.first_vertex, @intCast(i)),
                1 => @as(u32, self.indices[i]),
                2 => @as(u32, std.mem.readInt(u16, self.indices[i * 2 ..][0..2], .little)),
                4 => std.mem.readInt(u32, self.indices[i * 4 ..][0..4], .little),
                else => unreachable,
            };
            // Auto-index draws ignore primitive restart. Indexed markers are
            // recognized before base-vertex arithmetic, including custom cuts.
            if (self.element_bytes != 0 and self.restart != null and index == self.restart.?) {
                anchor = null;
                previous = null;
                continue;
            }
            const vertex = @as(i64, index) + self.base_vertex;
            if (vertex < 0 or vertex > std.math.maxInt(u32)) return error.InvalidBaseVertex;
            if (anchor == null) {
                anchor = index;
            } else if (previous) |rim| {
                const triangle: [3]u32 = if (self.provoking_last) .{ index, anchor.?, rim } else .{ rim, index, anchor.? };
                for (triangle) |value| {
                    const start = result.items.len;
                    result.items.len += 4;
                    std.mem.writeInt(u32, result.items[start..][0..4], value, .little);
                }
                previous = index;
            } else previous = index;
        }
        return result.toOwnedSlice(allocator);
    }
};

test "fan expansion preserves rim provoking vertices and independent restart segments" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |last| {
        const fan = TriangleFan{ .count = 5, .first_vertex = 7, .provoking_last = last };
        const result = try fan.expand(allocator);
        defer allocator.free(result);
        const expected: [9]u32 = if (last) .{ 9, 7, 8, 10, 7, 9, 11, 7, 10 } else .{ 8, 9, 7, 9, 10, 7, 10, 11, 7 };
        for (expected, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(u32, result[i * 4 ..][0..4], .little));
    }
    // Leading, trailing and adjacent cuts; short segments never join neighbors.
    const source = [_]u8{ 99, 8, 99, 9, 10, 99, 99, 7, 8, 9, 10, 99, 11, 12, 13, 99 };
    for ([_]u32{ 1, 2, 4 }) |width| {
        var encoded: [source.len * 4]u8 = @splat(0);
        for (source, 0..) |value, i| switch (width) {
            1 => encoded[i] = value,
            2 => std.mem.writeInt(u16, encoded[i * 2 ..][0..2], value, .little),
            else => std.mem.writeInt(u32, encoded[i * 4 ..][0..4], value, .little),
        };
        const result = try (TriangleFan{ .count = source.len, .indices = encoded[0 .. source.len * width], .element_bytes = width, .restart = 99, .base_vertex = -7 }).expand(allocator);
        defer allocator.free(result);
        const expected = [_]u32{ 8, 9, 7, 9, 10, 7, 12, 13, 11 };
        try std.testing.expectEqual(expected.len * 4, result.len);
        for (expected, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(u32, result[i * 4 ..][0..4], .little));
    }
}

test "fan expansion bounds short fans and does not confuse disabled restart with indices" {
    const allocator = std.testing.allocator;
    for (0..3) |count| {
        const result = try (TriangleFan{ .count = @intCast(count) }).expand(allocator);
        defer allocator.free(result);
        try std.testing.expectEqual(@as(usize, 0), result.len);
    }
    const result = try (TriangleFan{ .count = 3, .indices = &.{ 255, 1, 2 }, .element_bytes = 1 }).expand(allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(u32, 255), std.mem.readInt(u32, result[8..12], .little));
    try std.testing.expectError(error.InvalidFanIndices, (TriangleFan{ .count = 4, .indices = &.{ 0, 1, 2 }, .element_bytes = 1 }).expand(allocator));
    try std.testing.expectError(error.IndexBufferTooLarge, (TriangleFan{ .count = std.math.maxInt(u32) }).expand(allocator));
    try std.testing.expectError(error.Overflow, (TriangleFan{ .count = 3, .first_vertex = std.math.maxInt(u32) }).expand(allocator));
    try std.testing.expectError(error.InvalidBaseVertex, (TriangleFan{ .count = 3, .indices = &.{ 0, 1, 2 }, .element_bytes = 1, .base_vertex = -1 }).expand(allocator));
    try std.testing.expectError(error.InvalidBaseVertex, (TriangleFan{ .count = 1, .first_vertex = std.math.maxInt(u32), .base_vertex = 1 }).expand(allocator));
}

/// Depth is observed by depth testing/writes or a pixel position-Z input.
/// Replacing an unobserved depth mapping preserves clipping (performed before
/// the viewport), coverage, perspective interpolation and all color outputs.
pub fn viewportDepthRange(minimum: f32, maximum: f32, depth_observed: bool) ![2]f32 {
    if (!std.math.isFinite(minimum) or !std.math.isFinite(maximum)) return error.InvalidViewportDepth;
    if (minimum >= 0 and maximum <= 1 and minimum <= maximum) return .{ minimum, maximum };
    if (depth_observed) return error.UnrestrictedViewportDepthNotImplemented;
    return .{ 0, 1 };
}

pub const ViewportDepth = struct {
    range: [2]f32,
    transform: ?rdna2.spirv.VertexDepthTransform = null,
};

/// PA_SC_VPORT_ZMIN/MAX clamp per-pixel depth independently of PA_CL_VPORT_Z
/// scale/offset. With an explicit 0..1 clamp we can apply Z in the VS, retain
/// the original homogeneous planes as ClipDistance, and let D3D12 clamp after
/// interpolation. Rebasing Z into 0.5..1 instead would lose small D32 values.
pub fn viewportDepth(state: *const gpu.State, vp: gpu.resources.ViewportTransform, zero_to_one: bool, depth_test: bool, position_z: bool) !ViewportDepth {
    const minimum = if (zero_to_one) vp.z_offset else vp.z_offset - vp.z_scale;
    const maximum = vp.z_offset + vp.z_scale;
    const range = viewportDepthRange(minimum, maximum, depth_test or position_z) catch |err| {
        if (err != error.UnrestrictedViewportDepthNotImplemented) return err;
        const clamp_min: f32 = @bitCast(state.readRegister(.context, 0x0b4) orelse return err);
        const clamp_max: f32 = @bitCast(state.readRegister(.context, 0x0b5) orelse return err);
        const clip = state.readRegister(.context, 0x204) orelse 0;
        const vte = state.readRegister(.context, 0x206) orelse 0x43f;
        // User planes, disabled clipping/near/far, and nonstandard vertex
        // formats require separate lowering. Position-Z input is unproven.
        if (position_z or clamp_min != 0 or clamp_max != 1 or
            clip & 0x1c01003f != 0 or vte != 0x43f) return err;
        return .{ .range = .{ 0, 1 }, .transform = .{
            .scale = vp.z_scale,
            .offset = vp.z_offset,
            .negative_one_to_one = !zero_to_one,
        } };
    };
    return .{ .range = range };
}

test "explicit unit depth clamp preserves unrestricted viewport without inventing defaults" {
    var state: gpu.State = .{};
    const vp: gpu.resources.ViewportTransform = .{ .x_scale = 1, .x_offset = 1, .y_scale = -1, .y_offset = 1, .z_scale = 1, .z_offset = 0 };
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepth(&state, vp, false, true, false));
    try state.writeRegister(.context, 0xb4, 0);
    try state.writeRegister(.context, 0xb5, @bitCast(@as(f32, 1)));
    const plan = try viewportDepth(&state, vp, false, true, false);
    try std.testing.expectEqual([2]f32{ 0, 1 }, plan.range);
    try std.testing.expectEqual(rdna2.spirv.VertexDepthTransform{ .scale = 1, .offset = 0, .negative_one_to_one = true }, plan.transform.?);
    try std.testing.expect((try viewportDepth(&state, vp, true, true, false)).transform == null);
    try std.testing.expect((try viewportDepth(&state, vp, false, false, false)).transform == null);
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepth(&state, vp, false, true, true));
    try state.writeRegister(.context, 0xb5, 0);
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepth(&state, vp, false, true, false));
    try state.writeRegister(.context, 0xb5, @bitCast(@as(f32, 1)));
    for ([_]u32{ 1, 1 << 16, 1 << 26, 1 << 27, 1 << 28 }) |clip| {
        try state.writeRegister(.context, 0x204, clip);
        try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepth(&state, vp, false, true, false));
    }
    try state.writeRegister(.context, 0x204, 0);
    try state.writeRegister(.context, 0x206, 0x42f);
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepth(&state, vp, false, true, false));
}

test "only unobserved viewport depth can be normalized into the native range" {
    try std.testing.expectEqual([2]f32{ 0.25, 0.75 }, try viewportDepthRange(0.25, 0.75, true));
    try std.testing.expectEqual([2]f32{ 0, 1 }, try viewportDepthRange(-1, 1, false));
    try std.testing.expectEqual([2]f32{ 0, 1 }, try viewportDepthRange(1, 0, false));
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepthRange(-1, 1, true));
    try std.testing.expectError(error.UnrestrictedViewportDepthNotImplemented, viewportDepthRange(1, 0, true));
    try std.testing.expectError(error.InvalidViewportDepth, viewportDepthRange(std.math.nan(f32), 1, false));
}

pub fn linkInterface(state: *const gpu.State, vertex: []const gpu.ShaderInstruction, fragment: []const gpu.ShaderInstruction) !Interface {
    return linkInterfaceWithNgg(state, vertex, fragment, 0);
}

pub fn linkInterfaceWithNgg(state: *const gpu.State, vertex: []const gpu.ShaderInstruction, fragment: []const gpu.ShaderInstruction, recovered_parameters: u32) !Interface {
    var outputs = gpu.resource_checkpoints.graphicsInterface(vertex, null);
    outputs.parameters |= recovered_parameters;
    const inputs = gpu.resource_checkpoints.graphicsInterface(fragment, null);
    var result = Interface{ .mask = inputs.attributes };
    for (&result.controls, &result.locations, 0..) |*control, *location, i| {
        location.* = @intCast(i);
        control.* = state.readRegister(.context, 0x191 + @as(u32, @intCast(i))) orelse @as(u32, @intCast(i));
        if (inputs.attributes & (@as(u32, 1) << @intCast(i)) == 0) continue;
        // OFFSET[5] selects DEFAULT_VAL only for a non-flat input. With
        // FLAT_SHADE it selects explicit vertex reads from PARAM[4:0].
        if (control.* & 0x420 == 0x20) {
            if (control.* & ~@as(u32, 0x33f) != 0) return error.FragmentInterpolationModeNotImplemented;
            result.defaults[i] = @truncate(control.* >> 8);
            result.mask &= ~(@as(u32, 1) << @intCast(i));
            continue;
        }
        if (control.* & ~@as(u32, 0x43f) != 0) {
            std.debug.print("[d3d12 interpolation] attr={d} control=0x{x} exports=0x{x}\n", .{ i, control.*, outputs.parameters });
            return error.FragmentInterpolationModeNotImplemented;
        }
        if (control.* & 0x20 != 0) result.explicit_mask |= @as(u32, 1) << @intCast(i);
        if (control.* & 0x400 != 0) result.flat_mask |= @as(u32, 1) << @intCast(i);
        if (outputs.parameters & (@as(u32, 1) << @intCast(control.* & 0x1f)) == 0) return error.MissingVertexParameterExport;
    }
    // All native flat varyings share one leading vertex. Custom VINTRP
    // selectors 2/0/1 read absolute vertices 0/1/2, just as in the
    // per-vertex SPIR-V path. One cyclic rotation can satisfy a common
    // selector, including any ordinary flat attributes in the same shader.
    var selected: ?u2 = null;
    if (result.flat_mask & ~result.explicit_mask != 0)
        selected = if ((state.readRegister(.context, 0x205) orelse 0) & (1 << 19) != 0) 2 else 0;
    for (fragment) |inst| {
        switch (inst.opcode) {
            .v_interp_mov_f32, .v_interp_p1_f32, .v_interp_p2_f32 => {},
            else => continue,
        }
        if (inst.src1.value >= 32) return error.FragmentPerVertexInterpolationNotImplemented;
        const bit = @as(u32, 1) << @intCast(inst.src1.value);
        if (result.explicit_mask & bit != 0) {
            if (inst.opcode != .v_interp_mov_f32) return error.FragmentInterpolationModeNotImplemented;
            const index: u2 = switch (inst.src0.value) {
                2 => 0,
                0 => 1,
                1 => 2,
                else => return error.FragmentPerVertexInterpolationNotImplemented,
            };
            if (selected != null and selected.? != index) return error.FragmentPerVertexInterpolationNotImplemented;
            selected = index;
        } else if (inst.opcode == .v_interp_mov_f32 and (inst.src0.value != 2 or
            (result.defaults[inst.src1.value] == null and result.flat_mask & bit == 0)))
        {
            std.debug.print("[d3d12 interpolation MOV] pc=0x{x} attr={d} source={d} flat=0x{x}\n", .{ inst.pc, inst.src1.value, inst.src0.value, result.flat_mask });
            return error.FragmentPerVertexInterpolationNotImplemented;
        }
    }
    result.flat_vertex = selected orelse 0;
    return result;
}

pub fn routing(state: *const gpu.State) !Routing {
    return routingWithTriangleCopy(state, false);
}

pub fn routingWithTriangleCopy(state: *const gpu.State, verified_triangle_copy: bool) !Routing {
    const enables = state.readRegister(.context, 0x2d5) orelse 0;
    const ls = enables & 3;
    const es = (enables >> 3) & 3;
    const vs = (enables >> 6) & 3;
    if (enables & 0xfc000000 != 0 or ls == 3 or es == 3 or vs == 3) return error.InvalidGraphicsStageRouting;
    if (enables & 4 != 0 or ls != 0 or vs == 1 or (state.readRegister(.uconfig, 0x242) orelse 4) == 9)
        return error.TessellationStagesNotImplemented;
    const triangle_copy = verified_triangle_copy and enables == 0x2030 and
        (state.readRegister(.uconfig, 0x242) orelse 0) == 6;
    if ((enables & 0x20 != 0 and !triangle_copy) or vs == 2) return error.GeometryAmplificationNotImplemented;
    const merged = enables & 0x2000 != 0;
    if (merged) {
        // ES routing, wave size, maximum primitive groups and passthrough are
        // compatible with one translated vertex invocation per guest vertex.
        // The observed passthrough ES=DS alias has no enabled tessellation stage.
        if (!triangle_copy and (enables & ~@as(u32, 0x0247a010)) != 0 and enables != 0x02002008)
            return error.UnsupportedNggStageRouting;
        if (!triangle_copy and enables & 0x02000000 == 0) return error.NggCullingNotImplemented;
    } else if (es != 0 or enables & 0x02000000 != 0) return error.UnsupportedLegacyStageRouting;
    const stage: gpu.resources.ShaderStage = if (merged) .export_shader else .vertex;
    if (stage.programAddress(state) == null) return error.MissingVertexProgram;
    return .{
        .stage = stage,
        .vertex_wave32 = enables & (if (merged) @as(u32, 1 << 22) else @as(u32, 1 << 23)) != 0,
        .fragment_wave32 = (state.readRegister(.context, 0x1b6) orelse 0) & 0x8000 != 0,
    };
}

test "active routing wins over stale shader banks and carries wave size" {
    var state: gpu.State = .{};
    for ([_]gpu.resources.ShaderStage{ .vertex, .geometry, .export_shader, .hull }) |stage| {
        try state.writeRegister(.shader, stage.programRegisterBase(), 2);
        try state.writeRegister(.shader, stage.programRegisterBase() + 1, 0);
    }
    try std.testing.expectEqual(gpu.resources.ShaderStage.vertex, (try routing(&state)).stage);
    for ([_]u32{ 0x02002000, 0x02002010, 0x02002008 }) |enables| {
        try state.writeRegister(.context, 0x2d5, enables);
        try std.testing.expectEqual(gpu.resources.ShaderStage.export_shader, (try routing(&state)).stage);
    }
    try state.writeRegister(.context, 0x2d5, 0x02402010);
    try state.writeRegister(.context, 0x1b6, 0x8000);
    const merged = try routing(&state);
    try std.testing.expect(merged.vertex_wave32 and merged.fragment_wave32);
    try state.writeRegister(.context, 0x2d5, 1 << 23);
    const legacy = try routing(&state);
    try std.testing.expect(legacy.vertex_wave32 and legacy.stage == .vertex);
    // PRIMGEN must not fall back to a still-populated legacy VS bank.
    try state.writeRegister(.shader, 0x0c8, 0);
    try state.writeRegister(.context, 0x2d5, 0x02002000);
    try std.testing.expectError(error.MissingVertexProgram, routing(&state));
}

test "real geometry, tessellation and reserved routing remain explicit failures" {
    var state: gpu.State = .{};
    for ([_]u32{ 0x2003, 0x2018, 0x20c0, 0x80002000 }) |enables| {
        try state.writeRegister(.context, 0x2d5, enables);
        try std.testing.expectError(error.InvalidGraphicsStageRouting, routing(&state));
    }
    try state.writeRegister(.context, 0x2d5, 0x2020);
    try std.testing.expectError(error.GeometryAmplificationNotImplemented, routing(&state));
    try state.writeRegister(.context, 0x2d5, 0x0200210d);
    try std.testing.expectError(error.TessellationStagesNotImplemented, routing(&state));
    try state.writeRegister(.context, 0x2d5, 0x2008);
    try std.testing.expectError(error.UnsupportedNggStageRouting, routing(&state));
    try state.writeRegister(.context, 0x2d5, 0x2000);
    try std.testing.expectError(error.NggCullingNotImplemented, routing(&state));
}

test "fragment interface rejects absent exports and unsupported interpolation instead of synthesizing inputs" {
    var state: gpu.State = .{};
    const vertex = [_]gpu.ShaderInstruction{.{ .opcode = .exp, .export_target = 0x23, .export_enable = 15 }};
    const fragment = [_]gpu.ShaderInstruction{.{
        .opcode = .v_interp_p2_f32,
        .src1 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src2 = .{ .kind = .integer_inline_constant, .value = 0 },
    }};
    try std.testing.expectError(error.MissingVertexParameterExport, linkInterface(&state, &vertex, &fragment));
    try state.writeRegister(.context, 0x191, 3);
    try std.testing.expectEqual(@as(u32, 1), (try linkInterface(&state, &vertex, &fragment)).mask);
    try state.writeRegister(.context, 0x191, 0x403);
    try std.testing.expectEqual(@as(u32, 1), (try linkInterface(&state, &vertex, &fragment)).flat_mask);
    var mov = fragment;
    mov[0].opcode = .v_interp_mov_f32;
    mov[0].src0 = .{ .kind = .integer_inline_constant, .value = 2 };
    try std.testing.expectEqual(@as(u32, 1), (try linkInterface(&state, &vertex, &mov)).flat_mask);
    mov[0].src0.value = 0;
    try std.testing.expectError(error.FragmentPerVertexInterpolationNotImplemented, linkInterface(&state, &vertex, &mov));
    try state.writeRegister(.context, 0x191, 0x803);
    try std.testing.expectError(error.FragmentInterpolationModeNotImplemented, linkInterface(&state, &vertex, &fragment));
    for (0..4) |preset| {
        try state.writeRegister(.context, 0x191, 0x20 | (@as(u32, @intCast(preset)) << 8));
        const constants = try linkInterface(&state, &.{}, &fragment);
        try std.testing.expectEqual(@as(u32, 0), constants.mask);
        try std.testing.expectEqual(@as(?u2, @intCast(preset)), constants.defaults[0]);
        mov[0].src0.value = 2;
        _ = try linkInterface(&state, &.{}, &mov);
    }
    try state.writeRegister(.context, 0x191, 0x423);
    try std.testing.expectError(error.FragmentInterpolationModeNotImplemented, linkInterface(&state, &vertex, &fragment));
    const explicit = try linkInterface(&state, &vertex, &mov);
    try std.testing.expectEqual(@as(u32, 1), explicit.flat_mask);
    try std.testing.expectEqual(@as(u32, 1), explicit.mask);
    try std.testing.expectEqual(@as(?u2, null), explicit.defaults[0]);
    try std.testing.expectError(error.MissingVertexParameterExport, linkInterface(&state, &.{}, &mov));
    for ([_]u32{ 2, 0, 1 }, 0..) |source, index| {
        mov[0].src0.value = source;
        try std.testing.expectEqual(@as(u2, @intCast(index)), (try linkInterface(&state, &vertex, &mov)).flat_vertex);
    }
    var mixed = [_]gpu.ShaderInstruction{ mov[0], mov[0] };
    mixed[1].src0.value = 0;
    try std.testing.expectError(error.FragmentPerVertexInterpolationNotImplemented, linkInterface(&state, &vertex, &mixed));
    try state.writeRegister(.context, 0x192, 0x403);
    mixed[1].src1.value = 1;
    mixed[1].src0.value = 2;
    try std.testing.expectError(error.FragmentPerVertexInterpolationNotImplemented, linkInterface(&state, &vertex, &mixed));
    try state.writeRegister(.context, 0x205, 1 << 19);
    try std.testing.expectEqual(@as(u2, 2), (try linkInterface(&state, &vertex, &mixed)).flat_vertex);
    mov[0].src0.value = 3;
    try std.testing.expectError(error.FragmentPerVertexInterpolationNotImplemented, linkInterface(&state, &vertex, &mov));
}

/// D3D12 selects the first vertex for flat triangle-list inputs. A cyclic
/// rotation selects the requested vertex without changing winding, vertex
/// IDs, culling, or the smooth attributes of a mixed interface.
pub fn rotateTriangleList(allocator: std.mem.Allocator, draw: *native.Draw, indices: []u8, first: u2) ![]u8 {
    std.debug.assert(first == 1 or first == 2);
    const count = if (draw.index_count != 0) draw.index_count else draw.vertex_count;
    if (draw.topology != 4) return error.FlatProvokingTopologyNotImplemented;
    if (indices.len != 0) {
        const width = draw.index_element_bytes;
        if ((width != 2 and width != 4) or @as(usize, count) * width != indices.len) return error.InvalidTriangleIndices;
        var i: usize = 0;
        while (i + 2 < count) : (i += 3) {
            const triangle = indices[i * width ..][0 .. 3 * width];
            var original: [12]u8 = undefined;
            @memcpy(original[0..triangle.len], triangle);
            const split = first * width;
            @memcpy(triangle[0 .. triangle.len - split], original[split..triangle.len]);
            @memcpy(triangle[triangle.len - split ..], original[0..split]);
        }
        return indices;
    }
    if (@as(u64, count) * 4 > 64 * 1024 * 1024) return error.IndexBufferTooLarge;
    const output = try allocator.alloc(u8, @as(usize, count) * 4);
    errdefer allocator.free(output);
    for (0..count) |i| {
        const base = i - i % 3;
        const offset = if (base + 2 < count) base + (i % 3 + first) % 3 else i;
        const index = try std.math.add(u32, draw.first_vertex, @intCast(offset));
        std.mem.writeInt(u32, output[i * 4 ..][0..4], index, .little);
    }
    allocator.free(indices);
    draw.index_count = count;
    draw.index_element_bytes = 4;
    draw.base_vertex = 0;
    draw.first_vertex = 0;
    return output;
}

test "last provoking rotation preserves index encoding base and incomplete tails" {
    for ([_]u32{ 0, 2, 4 }) |width| {
        var draw = try native.Draw.fullTarget(1, 1);
        draw.vertex_count = 8;
        draw.first_vertex = 9;
        draw.base_vertex = -3;
        draw.index_count = if (width != 0) 8 else 0;
        draw.index_element_bytes = width;
        const input = try std.testing.allocator.alloc(u8, 8 * width);
        for (0..8) |i| if (width == 2) {
            std.mem.writeInt(u16, input[i * 2 ..][0..2], @intCast(i + 9), .little);
        } else if (width == 4) {
            std.mem.writeInt(u32, input[i * 4 ..][0..4], @intCast(i + 9), .little);
        };
        const output = try rotateTriangleList(std.testing.allocator, &draw, input, 2);
        defer std.testing.allocator.free(output);
        for ([_]u32{ 11, 9, 10, 14, 12, 13, 15, 16 }, 0..) |expected, i| {
            const actual = if (draw.index_element_bytes == 2) std.mem.readInt(u16, output[i * 2 ..][0..2], .little) else std.mem.readInt(u32, output[i * 4 ..][0..4], .little);
            try std.testing.expectEqual(expected, actual);
        }
        try std.testing.expectEqual(@as(i32, if (width == 0) 0 else -3), draw.base_vertex);
    }
}
