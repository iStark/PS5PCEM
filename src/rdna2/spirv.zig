// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Deterministic SPIR-V 1.5 writer for executable RDNA2 graphics and compute shaders.

const std = @import("std");
const isa = @import("isa.zig");
const operand = @import("operand.zig");
const instruction = @import("instruction.zig");
const control_flow = @import("control_flow.zig");
const shader_ir = @import("ir.zig");
const relative_moves = @import("relative_vector_moves.zig");

pub const Stage = enum(u32) {
    vertex = 0,
    fragment = 4,
    compute = 5,
};

/// Static association recovered at a dispatch boundary. GFX10 names a V#
/// descriptor by its first SGPR; Vulkan names the same resource by an element
/// in the storage-buffer descriptor array.
pub const StorageBufferBinding = struct {
    resource_sgpr: u32,
    descriptor_index: u32,
    /// When present, this descriptor is the value held by `resource_sgpr` at
    /// one particular memory instruction. Vertex shaders routinely reload the
    /// same four SGPRs with position and UV V#s at different PCs.
    instruction_pc: ?u32 = null,
    /// Scalar byte offset as it stood at `instruction_pc`. Attribute fetch
    /// prologs reuse (and overwrite) the same SOFFSET SGPR between position and
    /// UV loads even when both attributes share one interleaved allocation.
    soffset_value: ?u32 = null,
    /// This mapping came from the AGC vertex-attribute table. It is retained
    /// for backend diagnostics and rectangle recognition; the MUBUF index is
    /// still the value computed by the guest prolog.
    use_vertex_index: bool = false,
    stride: u32 = 0,
    swizzled: bool = false,
    index_stride: u8 = 0,
    add_thread_id: bool = false,
    /// GFX10 unified FORMAT and destination-channel selectors captured from
    /// the V# descriptor. FORMAT loads convert packed vertex attributes to
    /// the values the shader expects; ordinary DWORD loads ignore these.
    unified_format: u8 = 0,
    dst_select: [4]u8 = .{ 4, 5, 6, 7 },
    /// How many bytes the descriptor says the buffer holds, when the caller
    /// knows. The hardware answers an access past this with zero on a read and
    /// drops it on a write, rather than touching whatever lies beyond — a shader
    /// that indexes past the end is a normal thing for one to do, because the
    /// bound is how it discovers where the data stopped.
    ///
    /// Null leaves the access unchecked, which is what a caller that has not
    /// recovered the descriptor should say rather than guessing a size.
    extent_bytes: ?u32 = null,
    /// Optional private SSBO word recording the largest exclusive byte end
    /// of executed stores. Bounds and EXEC guards cover this atomic as
    /// well as the guest store; the counter never occupies guest storage.
    write_extent_descriptor: ?u32 = null,
    /// A bounded table may supply several V#s to the same instruction. Match
    /// all four live words before selecting its staged host descriptor.
    candidate_words: ?[4]u32 = null,
    /// Exact descriptor selection from a runtime table instead of literals.
    lookup: ?buffer_lookup.Binding = null,
};

/// Checked guest memory exposed to pointer-form SMEM. Each SSBO starts with
/// the captured guest base address (low/high words), followed by its bytes.
/// Keeping the base in the buffer allows the same pipeline to serve changing
/// guest allocations. Several regions may serve one load instruction.
/// The captured base and descriptor range are immutable during the invocation.
pub const ScalarMemoryBinding = struct {
    resource_sgpr: u32,
    instruction_pc: u32,
    descriptor_index: u32,
};

/// Checked snapshot for absolute FLAT/GLOBAL reads. The SSBO contains a
/// 16-byte header (guest base u64, fault count u32, byte length u32), then
/// the captured bytes. Faults are recorded in the first region's header.
pub const FlatMemoryBinding = struct {
    descriptor_index: u32,
    /// Optional four-word record outside the payload: PC, address low/high,
    /// and component index. Only the first failed read writes this record.
    fault_record_word: ?u32 = null,
};

/// High address words of the GPU's 4 GiB LDS/private FLAT apertures.
/// Keep these explicit: global pointers must retain all 64 address bits until
/// aperture selection, and an unknown address must still report a fault.
pub const FlatApertures = struct {
    shared: ?u32 = null,
    private: ?u32 = null,
};

pub const sampled_lookup = @import("sampled_lookup.zig");
pub const buffer_lookup = @import("buffer_lookup.zig");

pub const SampledImageBinding = struct {
    resource_sgpr: u32,
    sampler_sgpr: u32,
    descriptor_index: u32,
    dimension: SampledImageDimension = .two_d,
    /// Null is a stage-wide association. Compute shaders can qualify a binding
    /// by PC when the guest reloads the same T#/S# SGPR pair between samples.
    instruction_pc: ?u32 = null,
    /// A member of a bounded runtime T# table. R128 keys have a zero upper
    /// half; full descriptors retain all eight words, including mip/view data.
    candidate_words: ?[8]u32 = null,
    /// Exact runtime lookup in an SSBO, used instead of a linear comparison
    /// chain when the backend has staged a large candidate set.
    lookup: ?sampled_lookup.Binding = null,
    /// Proven all-zero T# source. No physical image or sampler is required.
    unbound: bool = false,
    /// Fault record for an active nonzero T# without a supported mapping.
    /// Null and inactive accesses do not report a fault.
    unbound_fault_descriptor: ?u32 = null,
    /// The host omitted unsupported records from a bounded candidate table.
    /// Translation requires a fault buffer and checks the actual selected T#.
    check_unmatched: bool = false,
    /// Shared sampler recovered from a bounded table that may be indexed OOB.
    /// Its actual runtime words must agree whenever a non-null T# is sampled.
    expected_sampler_words: ?[4]u32 = null,
    /// Gather comparisons operate on each texel before any filtering.
    depth_compare: u8 = 7,
    /// The sampled image is read through a Vulkan comparison sampler.  This
    /// selects an OpTypeImage with Depth=1; gather4 deliberately leaves this
    /// false because its comparison is lowered per texel in the shader.
    comparison: bool = false,
    minimum_lod: f32 = 0,
    maximum_lod: f32 = 16,
    /// Hosts without unnormalized samplers can normalize pixel coordinates
    /// for ordinary fragment IMAGE_SAMPLE on a single-level 2D view. The
    /// backend binds a matching clamp sampler and the shader samples LOD 0.
    texel_coordinates_extent: ?[2]u32 = null,
    /// Shader taps for hosts whose native anisotropy cannot retain the guest
    /// point/linear XY and mip filters. Only ordinary fragment 2D/array samples
    /// use this opt-in path; the default translation is unchanged.
    anisotropy: ?ShaderAnisotropy = null,
    /// Exact native texel format for the measured multi-texel load subset.
    multi_texel_format: ?StorageImageFormat = null,
};

pub const ShaderAnisotropy = struct {
    extent: [2]u32,
    max_taps: u8,
    lod_bias: f32,
};

pub const SampledImageDimension = enum {
    two_d,
    three_d,
    cube,
    two_d_array,
};

pub const sampled_image_2d_descriptor_binding: u32 = 1;
pub const maximum_storage_images: usize = 32;
pub const sampled_image_3d_descriptor_binding: u32 = 3 + maximum_storage_images;
pub const sampled_image_cube_descriptor_binding: u32 = 4 + maximum_storage_images;
pub const sampled_image_2d_array_descriptor_binding: u32 = 5 + maximum_storage_images;
pub const gds_descriptor_binding: u32 = 6 + maximum_storage_images;
pub const sampled_image_comparison_2d_descriptor_binding: u32 = gds_descriptor_binding + 1;
/// Packed 11/11/10 UNORM feedback. One storage buffer, not a subpass input:
/// the host copies each blended attachment before the render pass.
pub const packed_unorm_feedback_descriptor_binding: u32 = sampled_image_comparison_2d_descriptor_binding + 1;

/// Guest blend equation for one packed 11/11/10 UNORM export.
/// Bit 0 is active. The remaining fields use guest CB_BLEND_CONTROL codes,
/// not the Vulkan remap, because the equation runs in the fragment shader.
pub const PackedUnormBlend = struct {
    pub fn encode(source_factor: u32, operation: u32, destination_factor: u32, channel_mask: u32, location: u32) u32 {
        return 1 |
            (source_factor << 1) |
            (operation << 6) |
            (destination_factor << 9) |
            (channel_mask << 14) |
            (location << 17);
    }

    pub fn active(word: u32) bool {
        return word & 1 != 0;
    }
};

fn sampledImageDimensionIndex(dimension: SampledImageDimension) usize {
    return switch (dimension) {
        .two_d => 0,
        .three_d => 1,
        .cube => 2,
        .two_d_array => 3,
    };
}

pub const sampled_image_uint_2d_descriptor_binding: u32 = packed_unorm_feedback_descriptor_binding + 1;
pub const sampled_image_sint_2d_descriptor_binding: u32 = packed_unorm_feedback_descriptor_binding + 2;
pub const sampled_image_bank_count: u32 = 7;
pub const sampler_descriptor_binding: u32 = sampled_image_sint_2d_descriptor_binding + 1;

fn sampledImageBankIndex(binding: SampledImageBinding) usize {
    if (binding.multi_texel_format) |format| switch (storageImageValueType(format)) {
        .bits32 => return 4,
        .sint32 => return 5,
        else => {},
    };
    return sampledImageDimensionIndex(binding.dimension);
}

pub fn sampledDescriptorBinding(binding: SampledImageBinding) u32 {
    if (binding.comparison and binding.dimension == .two_d) return sampled_image_comparison_2d_descriptor_binding;
    return switch (sampledImageBankIndex(binding)) {
        0 => sampled_image_2d_descriptor_binding,
        1 => sampled_image_3d_descriptor_binding,
        2 => sampled_image_cube_descriptor_binding,
        3 => sampled_image_2d_array_descriptor_binding,
        4 => sampled_image_uint_2d_descriptor_binding,
        5 => sampled_image_sint_2d_descriptor_binding,
        else => unreachable,
    };
}

fn sampledImageArray(self: *const Builder, binding: SampledImageBinding) u32 {
    if (binding.comparison and binding.dimension == .two_d) return self.sampled_image_comparison_array;
    return self.sampled_image_arrays[sampledImageBankIndex(binding)];
}

fn sampledImageType(self: *const Builder, binding: SampledImageBinding) u32 {
    if (binding.comparison and binding.dimension == .two_d) return self.sampled_image_comparison_type;
    return self.sampled_image_types[sampledImageBankIndex(binding)];
}

fn sampledImageImageType(self: *const Builder, binding: SampledImageBinding) u32 {
    if (binding.comparison and binding.dimension == .two_d) return self.sampled_image_comparison_image_type;
    return self.sampled_image_image_types[sampledImageBankIndex(binding)];
}

fn sampledImagePointerType(self: *const Builder, binding: SampledImageBinding) u32 {
    if (binding.comparison and binding.dimension == .two_d) return self.sampled_image_comparison_pointer_type;
    return self.sampled_image_pointer_types[sampledImageBankIndex(binding)];
}

/// Static association between a GFX10 T# and an element in Vulkan's storage
/// image array. Storage images are declared with an exact format: this avoids
/// requiring the optional read/write-without-format device features and keeps
/// validation deterministic on older Vulkan drivers.
pub const StorageImageBinding = struct {
    resource_sgpr: u32,
    descriptor_index: u32,
    /// Reserved for kernels which reload one T# SGPR range mid-program. Null
    /// is the common whole-program association.
    instruction_pc: ?u32 = null,
    format: StorageImageFormat,
    dimension: StorageImageDimension = .two_d,
    dst_select: [4]u8 = .{ 4, 5, 6, 7 },
};

pub const StorageImageDimension = enum(u8) {
    two_d,
    three_d,
    two_d_array,
};

pub const StorageImageFormat = enum(u16) {
    r8_unorm = 1,
    r8_snorm = 2,
    r8_uint = 5,
    r8_sint = 6,
    r16_unorm = 7,
    r16_snorm = 8,
    r16_uint = 11,
    r16_sint = 12,
    r16_float = 13,
    rg8_unorm = 14,
    rg8_snorm = 15,
    rg8_uint = 18,
    rg8_sint = 19,
    r32_uint = 20,
    r32_sint = 21,
    r32_float = 22,
    rg16_unorm = 23,
    rg16_snorm = 24,
    rg16_uint = 27,
    rg16_sint = 28,
    rg16_float = 29,
    r11g11b10_unorm = 30,
    r11g11b10_float = 36,
    rgb10a2_unorm = 50,
    rgba8_unorm = 56,
    rgba8_snorm = 57,
    rgba8_uint = 60,
    rgba8_sint = 61,
    rg32_uint = 62,
    rg32_sint = 63,
    rg32_float = 64,
    rgba16_unorm = 65,
    rgba16_snorm = 66,
    rgba16_uint = 69,
    rgba16_sint = 70,
    rgba16_float = 71,
    rgba32_uint = 75,
    rgba32_sint = 76,
    rgba32_float = 77,
};

/// Scalar user data is captured by the API-neutral GPU state tracker. Supplying
/// it here lets address operands use the same values that the guest shader saw.
pub const ScalarRegister = struct {
    register: u32,
    value: u32,
    /// Null denotes state present at shader entry (USER_DATA or another host
    /// input). A PC denotes the SMEM instruction whose destination receives
    /// this value. Keeping these distinct is essential when a shader reuses
    /// the same SGPRs for several loads.
    producer_pc: ?u32 = null,
    /// The backend proved this SMEM executes once before any branch in a
    /// read-only draw and recovered every destination from this producer.
    /// Unlike a representative scalar walk, that snapshot may replace a V#.
    entry_buffer_snapshot: bool = false,
};

/// Places recovered SGPR values in a host-updated storage buffer instead of
/// baking them into OpConstant instructions. The list index is stable for one
/// shader/resource shape, while the value can change for every draw.
pub const DynamicScalarBinding = struct {
    binding: u32,
    value_base: u32 = 0,
};

pub const ComputeInputs = struct {
    workgroup_id_sgprs: [3]?u8 = .{ null, null, null },
    threadgroup_size_sgpr: ?u8 = null,
    local_invocation_id_components: u2 = 0,
};

/// A domain shader uses the ordinary position/parameter export path, with
/// hardware tessellator coordinates and patch IDs instead of vertex IDs.
pub const TessellationInputs = struct {
    domain: enum(u32) { triangles = 22, quads = 24, isolines = 25 },
    spacing: enum(u32) { equal = 1, fractional_even = 2, fractional_odd = 3 },
    order: enum(u32) { clockwise = 4, counter_clockwise = 5 },
    coordinate_vgprs: [2]u8,
    relative_patch_vgpr: u8,
    patch_id_vgpr: u8,
    patches_per_group: u8,
    offchip_offset_sgpr: ?u7 = null,
    offchip_group_bytes: u32 = 0,
};

/// One export reconstructed from the LDS record written by a PS5 NGG export
/// program.  On that ABI `S_SETPC_B64 s[6:7]` enters a hardware epilogue which
/// reads the record and performs the ordinary POS/PARAM exports.  Vulkan has
/// no equivalent hidden continuation, so the backend describes the recovered
/// sources and the translator emits the export at the terminal SETPC.
pub const NggLdsExport = struct {
    target: u6,
    enable: u4,
    sources: [4]operand.Operand,
    /// Capture each component at its LDS write, before VGPR reuse. Null keeps
    /// the explicit terminal-source convention used by standalone callers.
    source_pcs: [4]?u32 = @splat(null),
};

pub const ColorExportType = enum { float32, uint32, sint32, r11g11b10_unorm };
pub const PackedColorExport = enum { float16, unorm16, snorm16 };

pub const FragmentInputs = struct {
    /// SPI_PS_INPUT_ADDR allocates consecutive VGPRs, including inputs whose
    /// SPI_PS_INPUT_ENA bit is clear. Interpolation pairs precede position.
    allocated: u16 = 0,
    enabled: u16 = 0,
    /// SPI_BARYC_CNTL.FRONT_FACE_ALL_BITS selects integer 1/0 instead of
    /// floating point +1/-1 for the front/back face input.
    front_face_all_bits: bool = false,

    pub fn ancillaryRegister(self: FragmentInputs) ?u8 {
        if (self.allocated & self.enabled & (1 << 13) == 0) return null;
        var next: u8 = 0;
        for (0..13) |input| {
            if (self.allocated & (@as(u16, 1) << @intCast(input)) == 0) continue;
            next += if (input == 3) @as(u8, 3) else if (input < 7) 2 else 1;
        }
        return next;
    }

    pub fn frontFaceRegister(self: FragmentInputs) ?u8 {
        if (self.allocated & self.enabled & (1 << 12) == 0) return null;
        var next: u8 = 0;
        for (0..12) |input| {
            if (self.allocated & (@as(u16, 1) << @intCast(input)) == 0) continue;
            next += if (input == 3) @as(u8, 3) else if (input < 7) 2 else 1;
        }
        return next;
    }

    pub fn positionRegisters(self: FragmentInputs) [4]?u8 {
        var result: [4]?u8 = @splat(null);
        var next: u8 = 0;
        for (0..12) |input| {
            const bit = @as(u16, 1) << @intCast(input);
            if (self.allocated & bit == 0) continue;
            if (input >= 8 and self.enabled & bit != 0) result[input - 8] = next;
            next += if (input == 3) @as(u8, 3) else if (input < 7) 2 else 1;
        }
        return result;
    }
};

fn colorExportValueType(color_type: ColorExportType) ValueType {
    return switch (color_type) {
        .float32 => .float32,
        .uint32, .r11g11b10_unorm => .bits32,
        .sint32 => .sint32,
    };
}

pub const VertexDepthTransform = struct {
    scale: f32,
    offset: f32,
    negative_one_to_one: bool,
};

pub const Options = struct {
    stage: Stage,
    local_size: [3]u32 = .{ 1, 1, 1 },
    /// Host execution shape with the same number of invocations. Guest local
    /// coordinates are reconstructed in x-major order before seeding VGPRs.
    physical_local_size: ?[3]u32 = null,
    /// Bound unstructured control flow. Validated long-running kernels can
    /// request enough block visits to finish their loops without removing it.
    maximum_dispatcher_iterations: u32 = 256,
    /// Report an exhausted dispatcher through the FLAT fault record, using
    /// PC=0xffffffff and address=(iteration << 32) | guest block index.
    report_dispatcher_exhaustion: bool = false,
    /// Fragment-only host status UAV (set 1, binding 0). Atomically sets bit 0
    /// if the dispatcher stops before END. The host must check it after the
    /// fence and reject all attachment writes on exhaustion.
    graphics_dispatcher_status: bool = false,
    /// Compute equivalent of graphics_dispatcher_status. The private UAV is
    /// separate from guest buffers, GDS and images; the host must withhold all
    /// their writes if any invocation exhausts its dispatcher budget.
    compute_dispatcher_status: bool = false,
    /// Guest wave32 mode limits VALU scalar masks and EXEC lane indexing to
    /// the low word, independently of the host workgroup size.
    wave32: bool = false,
    /// HLSL has no direct BallotFindLSB lowering in SPIRV-Cross. Scan the four
    /// ballot words with ordinary integer instructions while retaining the
    /// actual subgroup ballot and guest EXEC predicate.
    scalarize_ballot_first: bool = false,
    /// Pixel extent used to normalize FragCoord when the paired vertex PARAM
    /// interface is unavailable. The backend supplies the active color target.
    fragment_extent: [2]u32 = .{ 1280, 720 },
    fragment_inputs: FragmentInputs = .{},
    layered_rendering: bool = false,
    /// Optional flat user varying for the pixel shader's ancillary layer.
    /// D3D12 links independently compiled signatures by register as well as
    /// semantic; SV_Position can otherwise shift SV_RenderTargetArrayIndex.
    /// Keep native Layer for raster selection and carry the same unclamped
    /// value in a reserved location outside the guest's PARAM0..31 range.
    layer_varying_location: ?u32 = null,
    /// Optional host feature for raw per-vertex attributes and manual VINTRP.
    allow_fragment_barycentric: bool = false,
    fragment_custom_interpolation_mask: u32 = 0,
    /// Inferred only for VINTRP MOV inputs which need more than flat shading.
    fragment_per_vertex_mask: u32 = 0,
    /// VGPR populated from Vulkan's VertexIndex system value before a vertex
    /// shader starts. Other graphics system values remain explicit future
    /// stage-interface work rather than silently receiving zero.
    vertex_index_vgpr: ?u8 = null,
    /// For sequential vertex draws, count guest lanes in instance-major
    /// order. Zero means one instance. Null keeps native subgroup numbering.
    vertex_mbcnt_stride: ?u32 = null,
    tessellation_inputs: ?TessellationInputs = null,
    /// Converts a guest -W..W position export to Vulkan's 0..W clip-depth
    /// convention. Leave clear when PA_CL_CLIP_CNTL selects DX clip space.
    convert_negative_one_to_one_depth: bool = false,
    /// Negate clip-space Y when the host viewport has the opposite Y axis.
    flip_vertex_y: bool = false,
    /// Apply viewport Z in the VS while keeping the original homogeneous
    /// near/far planes as ClipDistance. The host must disable fixed Z clipping
    /// and provide the guest's per-pixel depth clamp separately.
    vertex_depth_transform: ?VertexDepthTransform = null,
    /// Match AMD's clipping of dormant (0,0,0,0) vertices on hosts whose
    /// perspective divide otherwise puts them at the viewport centre.
    /// Requires shaderClipDistance on the device and a direct raster path.
    clip_zero_position: bool = false,
    storage_buffers: []const StorageBufferBinding = &.{},
    scalar_memories: []const ScalarMemoryBinding = &.{},
    flat_memories: []const FlatMemoryBinding = &.{},
    flat_apertures: FlatApertures = .{},
    /// GFX10 BVH nodes in the checked FLAT snapshots, triangle return mode 1.
    /// Requires nonuniform storage-buffer indexing on the host device.
    bvh_intersection_mode1: bool = false,
    /// Resolve unmapped read-only SMEM/MUBUF resources through the checked
    /// snapshots. Requires nonuniform storage-buffer indexing on the host.
    snapshot_unbound_reads: bool = false,
    /// Keep large snapshot-address searches in one callable function instead
    /// of expanding every region comparison at every scalar/FLAT load site.
    snapshot_lookup_helper: bool = true,
    /// Whether the program narrows the execution mask, and so needs to know
    /// which stores are active. Decided from the program by `translate`.
    uses_execution_mask: bool = false,
    /// Whether an instruction actually reads the current lane identity. Keep
    /// this separate from EXEC bookkeeping: graphics shaders commonly restore
    /// EXEC before an export, but an export does not need a subgroup input.
    uses_lane_identity: bool = false,
    /// Synchronize guest 64-lane compute waves through workgroup memory.
    /// Multiple waves require a converged dispatcher around divergent blocks.
    wave64_workgroup: bool = false,
    /// Keep wave32 scalar branches uniform and rendezvous divergent waves at
    /// guest LDS barriers. Ballots/shuffles use native 32-lane subgroups.
    wave32_workgroup: bool = false,
    wave_exchange_double_buffer: bool = true,
    sampled_images: []const SampledImageBinding = &.{},
    storage_images: []const StorageImageBinding = &.{},
    /// Amount of per-workgroup LDS made available by COMPUTE_PGM_RSRC2. DS
    /// instructions address it in bytes; the SPIR-V declaration is a u32 array.
    workgroup_memory_size_bytes: u32 = 0,
    /// Optional SSBO backing when guest LDS exceeds host shared-memory limits.
    /// The host provides size * NumWorkgroups.x * y * z bytes at this slot.
    workgroup_memory_storage_slot: ?u32 = null,
    /// Per-invocation scratch used by graphics DS addtid spill/fill pairs.
    private_memory_size_bytes: u32 = 0,
    /// Replace a fully proven graphics spill allocation with scalar variables.
    scalarize_private_spills: bool = true,
    /// Elide only EXEC selects whose inactive destination values are proven
    /// unobservable. Cross-lane reads, mask expansion and exports retain them.
    omit_unobserved_exec_selects: bool = true,
    /// Experimental lowering of forward selections inside disjoint loops.
    /// GPU probes pass, but a large native fragment still causes DeviceLost;
    /// retain the established dispatcher until that regression is isolated.
    structure_branch_loops: bool = false,
    /// Automatically structure a single short fragment loop surrounded by
    /// proven acyclic diamonds. Other loop shapes keep their existing path.
    structure_short_fragment_loops: bool = false,
    /// Avoid out-of-range READLANE 63 in a proven packed-index fragment
    /// minimum reduction when the host subgroup has fewer than 64 lanes.
    normalize_fragment_min: bool = false,
    /// Use raster-quad operations for constant-source DPP quad broadcasts.
    /// The caller must support subgroup Quad operations in the fragment stage.
    fragment_quad_broadcasts: bool = false,
    /// Put device-scope AcquireRelease semantics on integer buffer RMWs
    /// when the host shader compiler cannot lower a separate memory fence.
    buffer_atomic_acq_rel: bool = false,
    /// Exposes the persistent 64 KiB Global Data Share as a storage buffer.
    gds_storage: bool = false,
    /// POS/PARAM values encoded in a terminal NGG LDS record. When present,
    /// vertex-stage DS writes are only the transport for the hardware epilogue
    /// and are replaced by these explicit Vulkan stage outputs.
    ngg_lds_exports: []const NggLdsExport = &.{},
    /// PARAM locations exported by a vertex shader, or raw VINTRP ATTR slots
    /// consumed by a fragment shader. `fragment_input_controls` maps the latter
    /// onto the former before declaring the Vulkan interface.
    parameter_mask: u32 = 0,
    /// SPI_PS_INPUT_CNTL values indexed by the raw VINTRP ATTR slot. The low
    /// five bits select the matching VS PARAM export; bit 10 requests flat
    /// interpolation. An empty slice preserves the identity mapping.
    fragment_input_controls: []const u32 = &.{},
    /// Explicit hardware defaults for unexported ATTR slots: 0000, 0001,
    /// 1110, 1111. Only a backend that decoded DEFAULT_VAL enables these;
    /// null retains the existing interpolation behavior.
    fragment_default_values: [32]?u2 = @splat(null),
    /// Optional unique host locations for raw PS attributes. Distinct
    /// attributes may interpolate the same PARAM export differently.
    fragment_input_locations: []const u8 = &.{},
    /// Source PARAM export for each host VS output location. A paired pipeline
    /// can duplicate one export for smooth and flat fragment attributes.
    vertex_parameter_sources: []const u32 = &.{},
    /// Standalone translation infers PARAM inputs from VINTRP. A graphics
    /// backend that knows the paired VS interface can disable that inference
    /// and supply only locations the vertex stage actually exports.
    infer_fragment_parameter_mask: bool = true,
    /// Fragment EXP MRT0..7 bits. A program without color exports declares
    /// no color outputs; storage-only fragment programs are valid Vulkan.
    color_export_mask: u8 = 0,
    /// Route EXP MRT0 and MRT1 to Index 0 and 1 of the same float attachment.
    dual_source_blend: bool = false,
    /// Vulkan location for each compact EXP MRT index; 0xff is not routed.
    color_export_locations: [8]u8 = .{ 0, 1, 2, 3, 4, 5, 6, 7 },
    /// Inferred from EXP.VM. Its EXEC snapshot controls fragment coverage at
    /// shader completion, including null exports after an alpha-test reject.
    uses_fragment_valid_mask: bool = false,
    /// Inferred from EXP MRTZ with its depth component enabled.
    uses_fragment_depth: bool = false,
    /// Selects the logical guest EXP component written to every physical
    /// Vulkan attachment component. Two bits per component; 0xe4 is RGBA.
    /// CB_COLOR_INFO.COMP_SWAP supplies one mapping for each active MRT.
    color_export_mappings: [8]u8 = @splat(0xe4),
    color_export_types: [8]ColorExportType = @splat(.float32),
    packed_color_exports: [8]PackedColorExport = @splat(.float16),
    /// Indexed by EXP target. A non-zero word reads that CB slot's packed
    /// UNORM word, blends in the shader, and packs the result back.
    packed_unorm_blend: [8]u32 = @splat(0),
    scalar_registers: []const ScalarRegister = &.{},
    /// Guest allocation base for architectural scalar call return addresses.
    program_address: u64 = 0,
    dynamic_scalar_binding: ?DynamicScalarBinding = null,
    compute_inputs: ?ComputeInputs = null,
    descriptor_array_length: u32 = 64,
    /// Sampled material tables can be much larger than the storage-buffer bank.
    sampled_image_array_length: ?u32 = null,
    /// All typed image banks use a single sampler array at matching indices.
    separate_samplers: bool = false,
    /// Exclusive PC ending a straight scalar prolog evaluated against the
    /// captured dispatch state and checked guest memory.
    specialized_scalar_prefix_end: u32 = 0,
    /// Keep the permissive straight-line path for runtime bring-up. Offline
    /// shader validation can disable it to prove that the complete CFG was
    /// represented with structured SPIR-V selections.
    allow_control_flow_fallback: bool = true,
    /// A narrowly selected runtime shader may contain an absolute FLAT read in
    /// a branch which the captured dispatch state proves unreachable. Vulkan
    /// cannot dereference a guest virtual address directly; allowing a zero
    /// result keeps the surrounding shader executable without weakening the
    /// default error for every other unmapped FLAT operation.
    zero_unmapped_flat_loads: bool = false,
    /// Whether the Vulkan device exposes shaderFloat64. RDNA programs store a
    /// double across two consecutive VGPRs; disabling this makes those
    /// instructions fail translation instead of creating an invalid module.
    allow_float64: bool = true,
    /// Enables SPV_EXT_shader_atomic_float_min_max for R32F storage images.
    /// The Vulkan backend sets this from shaderImageFloat32AtomicMinMax.
    allow_image_float32_atomic_min_max: bool = true,
};

pub const Error = std.mem.Allocator.Error || control_flow.Error || error{
    UnsupportedOpcode,
    UnsupportedControlFlow,
    UnsupportedDestination,
    UndefinedRegister,
    InvalidStorageBinding,
    UnsupportedBufferAddressing,
    InvalidStageInterface,
    InvalidIrStage,
};

pub const Module = struct {
    words: []u32,
    /// True when structured control-flow lowering was unavailable and the
    /// translator used its linear graphics bring-up fallback.
    used_control_flow_fallback: bool = false,
    /// True when the CFG was emitted as a block-index dispatcher rather than
    /// structured selections and natural loops.
    used_dispatcher: bool = false,

    pub fn deinit(self: *Module, allocator: std.mem.Allocator) void {
        allocator.free(self.words);
        self.* = undefined;
    }
};

/// Workgroup words reserved for wave64 exchanges and the converged scheduler.
/// Saturation lets resource budgeting reject oversized guest workgroups safely.
pub fn wave64ScratchWords(invocations: u64, double_buffer: bool) u64 {
    return invocations *| @as(u64, if (double_buffer) 3 else 1) +| 1;
}

const ValueType = enum { bits32, sint32, float32 };
const Value = struct { id: u32 = 0, value_type: ValueType = .bits32 };
const Constant = struct { value_type: ValueType, bits: u32, id: u32 };
const State = struct {
    registers: [384]Value = [_]Value{.{}} ** 384,
    scc: u32 = 0,
    arithmetic_carry: u32 = 0,
    /// EXEC is control-flow state just like SCC. Keep both its guest-visible
    /// words and the representation used by laneEnabled across CFG edges.
    exec_mask: ?[2]u32 = null,
    exec_mask_is_lane_predicate: bool = false,
    valid: bool = false,
};

const BufferAddress = struct {
    binding: StorageBufferBinding,
    byte_offset: u32,
    descriptor_index: ?u32 = null,
    descriptor_matches: ?u32 = null,
};

const BufferFormat = struct {
    data: u8,
    number: u8,
};

const BufferComponentLayout = struct {
    byte_offset: u8,
    bit_offset: u8 = 0,
    bit_count: u8,
};

/// RDNA2 ISA table 47. Keeping this static is intentional: each translated
/// Vulkan binding is already qualified by the exact guest instruction PC, so
/// unlike a reusable native descriptor the format cannot change underneath
/// the generated module.
fn decodeBufferUnifiedFormat(format: u8) ?BufferFormat {
    return switch (format) {
        0 => .{ .data = 0, .number = 0 },
        1...6 => .{ .data = 1, .number = format - 1 },
        7...12 => .{ .data = 2, .number = format - 7 },
        13 => .{ .data = 2, .number = 7 },
        14...19 => .{ .data = 3, .number = format - 14 },
        20 => .{ .data = 4, .number = 4 },
        21 => .{ .data = 4, .number = 5 },
        22 => .{ .data = 4, .number = 7 },
        23...28 => .{ .data = 5, .number = format - 23 },
        29 => .{ .data = 5, .number = 7 },
        // GFX10 compatibility: used by Yotei's packed animation buffers.
        31 => .{ .data = 6, .number = 1 },
        36 => .{ .data = 6, .number = 7 },
        43 => .{ .data = 7, .number = 7 },
        44 => .{ .data = 8, .number = 0 },
        45 => .{ .data = 8, .number = 1 },
        48 => .{ .data = 8, .number = 4 },
        49 => .{ .data = 8, .number = 5 },
        50...55 => .{ .data = 9, .number = format - 50 },
        56...61 => .{ .data = 10, .number = format - 56 },
        62 => .{ .data = 11, .number = 4 },
        63 => .{ .data = 11, .number = 5 },
        64 => .{ .data = 11, .number = 7 },
        65...70 => .{ .data = 12, .number = format - 65 },
        71 => .{ .data = 12, .number = 7 },
        72 => .{ .data = 13, .number = 4 },
        73 => .{ .data = 13, .number = 5 },
        74 => .{ .data = 13, .number = 7 },
        75 => .{ .data = 14, .number = 4 },
        76 => .{ .data = 14, .number = 5 },
        77 => .{ .data = 14, .number = 7 },
        else => null,
    };
}

fn bufferComponentLayout(data_format: u8, component: u8) ?BufferComponentLayout {
    return switch (data_format) {
        1 => if (component == 0) .{ .byte_offset = 0, .bit_count = 8 } else null,
        2 => if (component == 0) .{ .byte_offset = 0, .bit_count = 16 } else null,
        3 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_count = 8 },
            1 => .{ .byte_offset = 1, .bit_count = 8 },
            else => null,
        },
        4 => if (component == 0) .{ .byte_offset = 0, .bit_count = 32 } else null,
        5 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_count = 16 },
            1 => .{ .byte_offset = 2, .bit_count = 16 },
            else => null,
        },
        // AMD packed format names list the most significant field first.
        // For example 2_10_10_10 stores X/Y/Z in bits 0/10/20 and W in 30.
        7 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_offset = 0, .bit_count = 10 },
            1 => .{ .byte_offset = 0, .bit_offset = 10, .bit_count = 11 },
            2 => .{ .byte_offset = 0, .bit_offset = 21, .bit_count = 11 },
            else => null,
        },
        6 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_offset = 0, .bit_count = 11 },
            1 => .{ .byte_offset = 0, .bit_offset = 11, .bit_count = 11 },
            2 => .{ .byte_offset = 0, .bit_offset = 22, .bit_count = 10 },
            else => null,
        },
        9 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_offset = 0, .bit_count = 10 },
            1 => .{ .byte_offset = 0, .bit_offset = 10, .bit_count = 10 },
            2 => .{ .byte_offset = 0, .bit_offset = 20, .bit_count = 10 },
            3 => .{ .byte_offset = 0, .bit_offset = 30, .bit_count = 2 },
            else => null,
        },
        8 => switch (component) {
            0 => .{ .byte_offset = 0, .bit_offset = 0, .bit_count = 2 },
            1 => .{ .byte_offset = 0, .bit_offset = 2, .bit_count = 10 },
            2 => .{ .byte_offset = 0, .bit_offset = 12, .bit_count = 10 },
            3 => .{ .byte_offset = 0, .bit_offset = 22, .bit_count = 10 },
            else => null,
        },
        10 => if (component < 4)
            .{ .byte_offset = component, .bit_count = 8 }
        else
            null,
        11 => if (component < 2)
            .{ .byte_offset = component * 4, .bit_count = 32 }
        else
            null,
        12 => if (component < 4)
            .{ .byte_offset = component * 2, .bit_count = 16 }
        else
            null,
        13 => if (component < 3)
            .{ .byte_offset = component * 4, .bit_count = 32 }
        else
            null,
        14 => if (component < 4)
            .{ .byte_offset = component * 4, .bit_count = 32 }
        else
            null,
        else => null,
    };
}

fn bufferInstructionFormat(inst: instruction.Instruction, descriptor_format: u8) ?BufferFormat {
    // RDNA2 ISA 8.1.4: MTBUF overrides the resource format per instruction.
    return decodeBufferUnifiedFormat(if (inst.family == .mtbuf) inst.buffer_format else descriptor_format);
}

const WorkgroupAccess = struct {
    pointer: u32,
    in_range: u32,
};

fn storageImageValueType(format: StorageImageFormat) ValueType {
    return switch (format) {
        .r8_uint, .r16_uint, .rg8_uint, .r32_uint, .rg16_uint, .rgba8_uint, .rg32_uint, .rgba16_uint, .rgba32_uint, .r11g11b10_unorm => .bits32,
        .r8_sint, .r16_sint, .rg8_sint, .r32_sint, .rg16_sint, .rgba8_sint, .rg32_sint, .rgba16_sint, .rgba32_sint => .sint32,
        .r8_unorm, .r8_snorm, .r16_unorm, .r16_snorm, .r16_float, .rg8_unorm, .rg8_snorm, .r32_float, .rg16_unorm, .rg16_snorm, .rg16_float, .r11g11b10_float, .rgb10a2_unorm, .rgba8_unorm, .rgba8_snorm, .rg32_float, .rgba16_unorm, .rgba16_snorm, .rgba16_float, .rgba32_float => .float32,
    };
}

pub const MultiTexelFormat = struct { component_bits: u5, components: u3, value_type: ValueType };

pub const HorizontalGatherFormat = struct { component_bits: u6, components: u3, value_type: ValueType, unorm: bool = false };

pub fn horizontalGatherFormat(inst: instruction.Instruction, format: StorageImageFormat) ?HorizontalGatherFormat {
    var info: HorizontalGatherFormat = switch (format) {
        .r8_unorm, .r8_snorm, .r8_uint, .r8_sint => .{ .component_bits = 8, .components = 1, .value_type = storageImageValueType(format) },
        .rg8_unorm, .rg8_snorm, .rg8_uint, .rg8_sint => .{ .component_bits = 8, .components = 2, .value_type = storageImageValueType(format) },
        .rgba8_unorm, .rgba8_snorm, .rgba8_uint, .rgba8_sint => .{ .component_bits = 8, .components = 4, .value_type = storageImageValueType(format) },
        .r16_unorm, .r16_snorm, .r16_uint, .r16_sint, .r16_float => .{ .component_bits = 16, .components = 1, .value_type = storageImageValueType(format) },
        .rg16_unorm, .rg16_snorm, .rg16_uint, .rg16_sint, .rg16_float => .{ .component_bits = 16, .components = 2, .value_type = storageImageValueType(format) },
        .rgba16_unorm, .rgba16_snorm, .rgba16_uint, .rgba16_sint, .rgba16_float => .{ .component_bits = 16, .components = 4, .value_type = storageImageValueType(format) },
        .r32_uint, .r32_sint, .r32_float => .{ .component_bits = 32, .components = 1, .value_type = storageImageValueType(format) },
        .rg32_uint, .rg32_sint, .rg32_float => .{ .component_bits = 32, .components = 2, .value_type = storageImageValueType(format) },
        .rgba32_uint, .rgba32_sint, .rgba32_float => .{ .component_bits = 32, .components = 4, .value_type = storageImageValueType(format) },
        else => return null,
    };
    info.unorm = switch (format) {
        .r8_unorm, .rg8_unorm, .rgba8_unorm, .r16_unorm, .rg16_unorm, .rgba16_unorm => true,
        else => false,
    };
    if (inst.image_packed and info.value_type == .float32 and !info.unorm and info.component_bits != 32) return null;
    return info;
}

/// The hardware-tested 2D subset. Packed SNORM/FLOAT and wider formats have
/// different conversion rules and must not be guessed from ordinary loads.
pub fn multiTexelFormat(inst: instruction.Instruction, format: StorageImageFormat) ?MultiTexelFormat {
    if (inst.image_elements != 2 and inst.image_elements != 4) return null;
    const info: MultiTexelFormat = switch (format) {
        .r8_unorm, .r8_snorm, .r8_uint, .r8_sint => .{ .component_bits = 8, .components = 1, .value_type = storageImageValueType(format) },
        .r16_unorm, .r16_snorm, .r16_uint, .r16_sint, .r16_float => .{ .component_bits = 16, .components = 1, .value_type = storageImageValueType(format) },
        .rg8_unorm, .rg8_snorm, .rg8_uint, .rg8_sint => .{ .component_bits = 8, .components = 2, .value_type = storageImageValueType(format) },
        else => return null,
    };
    if (@as(u32, info.component_bits) * info.components * inst.image_elements > 32) return null;
    if (inst.image_packed) {
        if (inst.data_mask != 1) return null;
        switch (format) {
            .r8_snorm, .r16_snorm, .rg8_snorm, .r16_float => return null,
            else => {},
        }
    } else if (@as(u32, info.components) * inst.image_elements != @popCount(inst.data_mask)) return null;
    return info;
}

fn storageImageSpirvFormat(format: StorageImageFormat) u32 {
    return switch (format) {
        .rgba32_float => 1, // Rgba32f
        .rgba16_float => 2, // Rgba16f
        .r32_float => 3, // R32f
        .rgba8_unorm => 4, // Rgba8
        .rgba8_snorm => 5, // Rgba8Snorm
        .rg32_float => 6, // Rg32f
        .rg16_float => 7, // Rg16f
        .r11g11b10_float => 8, // R11fG11fB10f
        .r16_float => 9, // R16f
        .rgba16_unorm => 10, // Rgba16
        .rgb10a2_unorm => 11, // Rgb10A2
        .rg16_unorm => 12, // Rg16
        .rg8_unorm => 13, // Rg8
        .r16_unorm => 14, // R16
        .r8_unorm => 15, // R8
        .rgba16_snorm => 16, // Rgba16Snorm
        .rg16_snorm => 17, // Rg16Snorm
        .rg8_snorm => 18, // Rg8Snorm
        .r16_snorm => 19, // R16Snorm
        .r8_snorm => 20, // R8Snorm
        .rgba32_sint => 21, // Rgba32i
        .rgba16_sint => 22, // Rgba16i
        .rgba8_sint => 23, // Rgba8i
        .r32_sint => 24, // R32i
        .rg32_sint => 25, // Rg32i
        .rg16_sint => 26, // Rg16i
        .rg8_sint => 27, // Rg8i
        .r16_sint => 28, // R16i
        .r8_sint => 29, // R8i
        .rgba32_uint => 30, // Rgba32ui
        .rgba16_uint => 31, // Rgba16ui
        .rgba8_uint => 32, // Rgba8ui
        .r32_uint, .r11g11b10_unorm => 33, // R32ui
        .rg32_uint => 35, // Rg32ui
        .rg16_uint => 36, // Rg16ui
        .rg8_uint => 37, // Rg8ui
        .r16_uint => 38, // R16ui
        .r8_uint => 39, // R8ui
    };
}

fn storageImageNeedsExtendedFormats(format: StorageImageFormat) bool {
    return switch (format) {
        .rgba32_float,
        .rgba16_float,
        .r32_float,
        .rgba8_unorm,
        .rgba8_snorm,
        .rgba32_sint,
        .rgba16_sint,
        .rgba8_sint,
        .r32_sint,
        .rgba32_uint,
        .rgba16_uint,
        .rgba8_uint,
        .r32_uint,
        .r11g11b10_unorm,
        => false,
        else => true,
    };
}

/// A render-target component mapping names the logical shader component for
/// each physical attachment component. Keeping this transformation in the
/// fragment epilogue lets one resident VkImage retain the guest byte layout
/// even when later draws bind the allocation with another COMP_SWAP value.
fn remapColorExportComponents(components: [4]u32, mapping: u8) [4]u32 {
    var result: [4]u32 = undefined;
    for (&result, 0..) |*component, physical| {
        const shift: u3 = @intCast(physical * 2);
        const logical: u2 = @truncate(mapping >> shift);
        component.* = components[logical];
    }
    return result;
}

fn dppNeedsLane(op: operand.Operand) bool {
    if (!op.dpp) return false;
    // Packed selectors [0, 1, ...] read the current invocation. Avoid even
    // declaring a subgroup input for these moves (unavailable in Metal VS).
    if (op.dpp8) return op.dpp8_selectors != 0xfa_c6_88;
    return op.dpp_ctrl != 0xe4 or op.dpp_row_mask != 0xf or op.dpp_bank_mask != 0xf;
}

fn constantWaveLane(op: operand.Operand) ?u32 {
    if (op.negate or op.absolute or op.dpp) return null;
    return switch (op.kind) {
        .integer_inline_constant, .literal_constant => op.value & 63,
        else => null,
    };
}

/// Runtime tables remove descriptor contents from the translation key. Keep
/// their structural validation available to cache hits as well as translation.
pub fn validateStorageBufferBindings(bindings: []const StorageBufferBinding, descriptor_count: u32) Error!void {
    for (bindings, 0..) |binding, index| {
        if (binding.resource_sgpr >= 128 or binding.descriptor_index >= descriptor_count or binding.index_stride > 3)
            return Error.InvalidStorageBinding;
        if (binding.write_extent_descriptor) |descriptor| {
            if (descriptor >= descriptor_count or descriptor == binding.descriptor_index or
                binding.lookup != null or binding.candidate_words != null) return Error.InvalidStorageBinding;
        }
        if (binding.lookup) |lookup| {
            if (binding.candidate_words == null or binding.resource_sgpr > 124 or
                lookup.descriptor_index >= descriptor_count or !sampled_lookup.validBinding(lookup, buffer_lookup.entry_words))
                return Error.InvalidStorageBinding;
        }
        for (bindings[0..index]) |previous| {
            if (previous.resource_sgpr != binding.resource_sgpr or previous.instruction_pc != binding.instruction_pc) continue;
            if (previous.candidate_words == null or binding.candidate_words == null or
                std.mem.eql(u32, &previous.candidate_words.?, &binding.candidate_words.?) or
                previous.stride != binding.stride or previous.swizzled != binding.swizzled or
                previous.index_stride != binding.index_stride or previous.add_thread_id != binding.add_thread_id or
                previous.unified_format != binding.unified_format or !std.mem.eql(u8, &previous.dst_select, &binding.dst_select) or
                !std.meta.eql(previous.lookup, binding.lookup))
                return Error.InvalidStorageBinding;
        }
    }
}

/// Validate exact T#/S#/PC associations without comparing every pair in a
/// large material table. A binding without candidate words occupies its whole
/// site; table candidates at that site must have distinct eight-word keys.
pub fn validateSampledImageBindings(allocator: std.mem.Allocator, bindings: []const SampledImageBinding, descriptor_count: u32) Error!void {
    const Site = struct { resource: u32, sampler: u32, pc: ?u32 };
    const Candidate = struct { site: Site, words: [8]u32 };
    var sites: std.AutoHashMapUnmanaged(Site, bool) = .empty;
    defer sites.deinit(allocator);
    var candidates: std.AutoHashMapUnmanaged(Candidate, void) = .empty;
    defer candidates.deinit(allocator);
    for (bindings, 0..) |binding, index| {
        if (binding.multi_texel_format != null and (binding.dimension != .two_d or binding.comparison or binding.candidate_words != null or binding.lookup != null))
            return Error.InvalidStorageBinding;
        if (binding.resource_sgpr >= 128 or binding.sampler_sgpr >= 128 or
            (binding.candidate_words != null and binding.resource_sgpr + 4 > 128) or
            binding.descriptor_index >= descriptor_count)
            return Error.InvalidStorageBinding;

        // Most shaders have only a handful of images. Keep that path free of
        // allocations, and bound the quadratic work to these small lists.
        if (bindings.len <= 32) {
            for (bindings[0..index]) |previous| {
                if (previous.resource_sgpr == binding.resource_sgpr and
                    previous.sampler_sgpr == binding.sampler_sgpr and
                    previous.instruction_pc == binding.instruction_pc and
                    (previous.candidate_words == null or binding.candidate_words == null or
                        std.mem.eql(u32, &previous.candidate_words.?, &binding.candidate_words.?)))
                    return Error.InvalidStorageBinding;
            }
            continue;
        }
        const site = Site{ .resource = binding.resource_sgpr, .sampler = binding.sampler_sgpr, .pc = binding.instruction_pc };
        const entry = try sites.getOrPut(allocator, site);
        if (entry.found_existing) {
            if (!entry.value_ptr.* or binding.candidate_words == null) return Error.InvalidStorageBinding;
        } else entry.value_ptr.* = binding.candidate_words != null;
        if (binding.candidate_words) |words| {
            const candidate = try candidates.getOrPut(allocator, .{ .site = site, .words = words });
            if (candidate.found_existing) return Error.InvalidStorageBinding;
        }
    }
}

test "sampled image validation preserves candidate and site identity" {
    var bindings: [64]SampledImageBinding = undefined;
    for (&bindings, 0..) |*binding, index| binding.* = .{
        .resource_sgpr = 12,
        .sampler_sgpr = 20,
        .descriptor_index = 0,
        .candidate_words = .{ 1, 2, 3, 4, 5, 6, 7, @intCast(index) },
    };
    // Exercise both the small allocation-free path and the large-table path.
    for ([_]usize{ 16, 64 }) |count| {
        const last = &bindings[count - 1];
        const original = last.*;
        try validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2);
        last.* = bindings[0];
        // Changing the host index or image dimension cannot make a duplicate
        // guest association unambiguous.
        last.descriptor_index = 1;
        last.dimension = .cube;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        last.instruction_pc = 0; // PC zero and an unqualified site are distinct.
        try validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2);
        last.instruction_pc = null;
        last.sampler_sgpr = 24;
        try validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2);
        last.sampler_sgpr = 20;
        last.resource_sgpr = 16;
        try validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2);
        last.* = original;
        last.candidate_words = null;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        last.* = original;
        const first = bindings[0];
        bindings[0].candidate_words = null;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        bindings[0] = first;
        last.descriptor_index = 2;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        last.* = original;
        last.resource_sgpr = 125;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        last.* = original;
        last.sampler_sgpr = 128;
        try std.testing.expectError(Error.InvalidStorageBinding, validateSampledImageBindings(std.testing.allocator, bindings[0..count], 2));
        last.* = original;
    }
}

test "sampled image validation releases partial lookup allocations" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var bindings: [64]SampledImageBinding = undefined;
            for (&bindings, 0..) |*binding, index| binding.* = .{
                .resource_sgpr = 12,
                .sampler_sgpr = 20,
                .descriptor_index = 0,
                .instruction_pc = @intCast(index / 2),
                .candidate_words = .{ 1, 2, 3, 4, 5, 6, 7, @intCast(index % 2) },
            };
            try validateSampledImageBindings(allocator, &bindings, 1);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{});
}

const Builder = struct {
    const LaneSpill = struct { vgpr: u32, lane: u32, value: u32, valid: u32 };
    allocator: std.mem.Allocator,
    annotations: std.ArrayList(u32) = .empty,
    declarations: std.ArrayList(u32) = .empty,
    body: std.ArrayList(u32) = .empty,
    constants: std.ArrayList(Constant) = .empty,
    lane_spills: std.ArrayList(LaneSpill) = .empty,
    private_spills: std.ArrayList(struct { pc: u32, word: u32, pointer: u32, declared: bool }) = .empty,
    writing_lane: bool = false,
    lane_spill_pointer_type: u32 = 0,
    registers: [384]Value = [_]Value{.{}} ** 384,
    next_id: u32 = 1,
    void_type: u32,
    function_type: u32,
    bits_type: u32,
    signed_type: u32,
    float_type: u32,
    float64_type: u32 = 0,
    bool_type: u32,
    vector3_bits_type: u32 = 0,
    vector2_signed_type: u32 = 0,
    vector3_type: u32 = 0,
    vector4_type: u32 = 0,
    vector4_signed_type: u32 = 0,
    vector4_bits_type: u32 = 0,
    main_function: u32,
    label: u32,
    stage: Stage,
    vertex_index_vgpr: ?u8,
    vertex_mbcnt_stride: ?u32,
    tessellation_inputs: ?TessellationInputs,
    tess_coord_input: u32 = 0,
    patch_id_input: u32 = 0,
    convert_negative_one_to_one_depth: bool,
    flip_vertex_y: bool,
    vertex_depth_transform: ?VertexDepthTransform,
    depth_clip_output: u32 = 0,
    vertex_index_input: u32 = 0,
    instance_index_input: u32 = 0,
    position_output: u32 = 0,
    zero_position_clip_output: u32 = 0,
    output_float_pointer: u32 = 0,
    layer_variable: u32 = 0,
    layer_varying_output: u32 = 0,
    fragment_depth_output: u32 = 0,
    color_outputs: [8]u32 = @splat(0),
    color_export_mappings: [8]u8,
    color_export_types: [8]ColorExportType,
    packed_color_exports: [8]PackedColorExport,
    packed_unorm_blend: [8]u32 = @splat(0),
    packed_feedback_buffer: u32 = 0,
    packed_feedback_word_pointer: u32 = 0,
    parameter_variables: [32]u32 = @splat(0),
    fragment_default_values: [32]?u2 = @splat(null),
    fragment_per_vertex_mask: u32 = 0,
    fragment_custom_interpolation_mask: u32 = 0,
    fragment_scalar_input_pointer: u32 = 0,
    barycentric_inputs: [2]u32 = .{ 0, 0 },
    vertex_parameter_targets: [32]u32 = @splat(0),
    /// BuiltIn FragCoord (float4) for fragment UV fallback when PARAM interps
    /// are not yet wired from the vertex stage.
    frag_coord_input: u32 = 0,
    front_face_input: u32 = 0,
    fragment_inputs: FragmentInputs,
    storage_bindings: []const StorageBufferBinding,
    scalar_memory_bindings: []const ScalarMemoryBinding,
    flat_memory_bindings: []const FlatMemoryBinding,
    flat_apertures: FlatApertures,
    bvh_intersection_mode1: bool,
    snapshot_unbound_reads: bool,
    flat_memory_headers: std.ArrayList([3]u32) = .empty,
    snapshot_lookup_helper: bool = false,
    snapshot_lookup_function: u32 = 0,
    helper_functions: std.ArrayList(u32) = .empty,
    scalar_memory_headers: std.AutoHashMapUnmanaged(u32, struct { base: [2]u32, extent: u32 }) = .empty,
    sampled_bindings: []const SampledImageBinding,
    storage_image_bindings: []const StorageImageBinding,
    ngg_lds_exports: []const NggLdsExport,
    ngg_lds_snapshots: [34][4]u32 = @splat(@splat(0)),
    storage_array: u32 = 0,
    storage_word_pointer_type: u32 = 0,
    storage_block_pointer_type: u32 = 0,
    // Descriptor ranges are constant within a draw/dispatch. Reuse their SSA
    // extent within a block, including a nonuniform descriptor with the same
    // index ID. A label clears these values to preserve dominance.
    buffer_extents: [64]struct { descriptor: u32 = 0, extent: u32 = 0 } = @splat(.{}),
    local_invocation_index: u32 = 0,
    subgroup_local_invocation_id: u32 = 0,
    wave64_workgroup: bool = false,
    wave_exchange_double_buffer: bool = true,
    converged_workgroup_dispatch: bool = false,
    dispatch_active: ?u32 = null,
    synchronize_wave64_lds: bool = false,
    wave_scratch: u32 = 0,
    wave_exchange_phase: u32 = 0,
    wave32: bool = false,
    wave_word_pointer: u32 = 0,
    scalarize_ballot_first: bool = false,
    /// The execution mask, as low and high halves, once a shader has narrowed
    /// it. Null means untouched — every lane on — which is how a wave starts
    /// and needs no test emitted for it.
    exec_mask: ?[2]u32 = null,
    /// CMPX is evaluated independently by every Vulkan invocation. Its EXEC
    /// value is therefore already this invocation's boolean predicate, while
    /// scalar writes such as `s_mov_b64 exec, ...` still carry a real guest
    /// wave mask which must be indexed by the lane id.
    exec_mask_is_lane_predicate: bool = false,
    /// Mutable-loop/dispatcher blocks can be reached with either EXEC
    /// representation. A non-zero id is the dynamically loaded mode bit;
    /// statically known writes clear it and update the boolean above.
    exec_mask_lane_predicate_condition: u32 = 0,
    /// Multiple memory stores commonly share one unchanged EXEC value. Reuse
    /// the per-invocation predicate instead of rebuilding the same lane-index,
    /// half-selection and bit-test graph for every store.
    lane_predicate_mask: ?[2]u32 = null,
    lane_predicate_mode_condition: u32 = 0,
    lane_predicate_dispatch_active: u32 = 0,
    lane_predicate_is_local: bool = false,
    lane_predicate: u32 = 0,
    workgroup_id_input: u32 = 0,
    num_workgroups_input: u32 = 0,
    local_invocation_id_input: u32 = 0,
    compute_inputs: ?ComputeInputs,
    local_size: [3]u32,
    physical_local_size: [3]u32,
    fragment_extent: [2]u32,
    vector2_type: u32 = 0,
    vector2_bits_type: u32 = 0,
    sampled_image_image_types: [6]u32 = @splat(0),
    sampled_image_types: [6]u32 = @splat(0),
    sampler_array: u32 = 0,
    sampler_type: u32 = 0,
    sampler_pointer_type: u32 = 0,
    sampled_image_arrays: [6]u32 = @splat(0),
    sampled_image_pointer_types: [6]u32 = @splat(0),
    sampled_image_comparison_image_type: u32 = 0,
    sampled_image_comparison_type: u32 = 0,
    sampled_image_comparison_array: u32 = 0,
    sampled_image_comparison_pointer_type: u32 = 0,
    storage_image_types: [maximum_storage_images]u32 = @splat(0),
    storage_image_pointer_types: [maximum_storage_images]u32 = @splat(0),
    storage_image_vector_types: [maximum_storage_images]u32 = @splat(0),
    storage_image_texel_pointer_types: [maximum_storage_images]u32 = @splat(0),
    storage_texel_pointer_types: [3]u32 = @splat(0),
    storage_image_variables: [maximum_storage_images]u32 = @splat(0),
    workgroup_memory: u32 = 0,
    workgroup_word_pointer_type: u32 = 0,
    workgroup_memory_words: u32 = 0,
    workgroup_memory_storage_slot: ?u32 = null,
    workgroup_storage_base: u32 = 0,
    private_memory: u32 = 0,
    fragment_valid_mask: u32 = 0,
    private_word_pointer_type: u32 = 0,
    private_memory_words: u32 = 0,
    gds_memory: u32 = 0,
    gds_word_pointer_type: u32 = 0,
    dispatcher_status: u32 = 0,
    dispatcher_status_pointer_type: u32 = 0,
    /// GLSL.std.450 extended instruction set (PackHalf2x16, etc.). 0 = unused.
    glsl_std_450: u32 = 0,
    uses_image_query: bool = false,
    uses_image_gather_extended: bool = false,
    uses_nonuniform_sampled_images: bool = false,
    uses_nonuniform_storage_buffers: bool = false,
    sampled_result_predicate: ?u32 = null,
    sampled_check_match: ?u32 = null,
    sampled_dimension_override: ?SampledImageDimension = null,
    dpp_write_predicate: ?u32 = null,
    unobserved_vector_pcs: []const u32 = &.{},
    unobserved_vector_destination: ?u32 = null,
    relative_move_bounds: []const relative_moves.Entry = &.{},
    /// SPIR-V splits arbitrary-lane and relative-lane subgroup shuffles into
    /// separate capabilities. NVIDIA may accept a module that omits these and
    /// only report the mistake as DEVICE_LOST when a large compute kernel runs,
    /// so track the emitted operations and declare their exact requirements.
    uses_group_shuffle: bool = false,
    uses_group_quad: bool = false,
    fragment_quad_broadcasts: bool,
    buffer_atomic_acq_rel: bool,
    uses_group_arithmetic: bool = false,
    lane_mask_scan_pcs: []const u32 = &.{},
    fragment_min_pcs: []const @import("fragment_min.zig").Reduction = &.{},
    fragment_min_values: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    local_vcc_pcs: []const u32 = &.{},
    uses_group_shuffle_relative: bool = false,
    scalar_specializations: []const ScalarRegister,
    program_address: u64,
    architectural_pc: bool = false,
    dynamic_scalar_binding: ?DynamicScalarBinding,
    zero_unmapped_flat_loads: bool,
    allow_float64: bool,
    allow_image_float32_atomic_min_max: bool,
    uses_image_float32_atomic_min_max: bool = false,
    scalar_buffer: u32 = 0,
    scalar_word_pointer_type: u32 = 0,
    specialized_scalar_prefix_end: u32,
    scc: u32 = 0,
    /// Carry chained specifically between S_ADD_U32 and S_ADDC_U32. Keep it
    /// separate from branch SCC until all scalar arithmetic flag consumers are
    /// modelled, so adding carry support cannot perturb established CFG paths.
    arithmetic_carry: u32 = 0,
    /// Function-local backing used only while translating reducible guest
    /// loops. SSA snapshots are sufficient for acyclic selections, but a
    /// back edge needs values produced later in the function. Keeping the
    /// guest registers mutable in that path avoids manufacturing forward
    /// OpPhi operands and maps naturally onto nested RDNA scalar loops.
    mutable_register_pointers: [384]u32 = @splat(0),
    mutable_register_values: [384]u32 = @splat(0),
    mutable_scc_pointer: u32 = 0,
    mutable_carry_pointer: u32 = 0,
    mutable_exec_mode_pointer: u32 = 0,
    dispatch_pc_pointer: u32 = 0,
    dispatch_iteration_pointer: u32 = 0,
    maximum_dispatcher_iterations: u32 = 256,
    report_dispatcher_exhaustion: bool = false,
    function_bits_pointer_type: u32 = 0,
    used_control_flow_fallback: bool = false,
    used_dispatcher: bool = false,

    fn init(allocator: std.mem.Allocator, options: Options) Error!Builder {
        if (options.flip_vertex_y and options.stage != .vertex) return Error.InvalidStageInterface;
        if (options.vertex_depth_transform) |transform| {
            if (options.stage != .vertex or options.convert_negative_one_to_one_depth or options.clip_zero_position or
                !std.math.isFinite(transform.scale) or !std.math.isFinite(transform.offset)) return Error.InvalidStageInterface;
        }
        var self = Builder{
            .allocator = allocator,
            .void_type = 0,
            .function_type = 0,
            .bits_type = 0,
            .signed_type = 0,
            .float_type = 0,
            .bool_type = 0,
            .main_function = 0,
            .label = 0,
            .stage = options.stage,
            .vertex_index_vgpr = options.vertex_index_vgpr,
            .vertex_mbcnt_stride = options.vertex_mbcnt_stride,
            .tessellation_inputs = options.tessellation_inputs,
            .convert_negative_one_to_one_depth = options.convert_negative_one_to_one_depth,
            .flip_vertex_y = options.flip_vertex_y,
            .vertex_depth_transform = options.vertex_depth_transform,
            .color_export_mappings = options.color_export_mappings,
            .color_export_types = options.color_export_types,
            .packed_color_exports = options.packed_color_exports,
            .packed_unorm_blend = options.packed_unorm_blend,
            .storage_bindings = options.storage_buffers,
            .scalar_memory_bindings = options.scalar_memories,
            .flat_memory_bindings = options.flat_memories,
            .flat_apertures = options.flat_apertures,
            .bvh_intersection_mode1 = options.bvh_intersection_mode1,
            .snapshot_unbound_reads = options.snapshot_unbound_reads,
            .snapshot_lookup_helper = options.snapshot_lookup_helper,
            .sampled_bindings = options.sampled_images,
            .storage_image_bindings = options.storage_images,
            .ngg_lds_exports = options.ngg_lds_exports,
            .compute_inputs = options.compute_inputs,
            .local_size = options.local_size,
            .physical_local_size = options.physical_local_size orelse options.local_size,
            .workgroup_memory_storage_slot = options.workgroup_memory_storage_slot,
            .maximum_dispatcher_iterations = options.maximum_dispatcher_iterations,
            .report_dispatcher_exhaustion = options.report_dispatcher_exhaustion,
            .wave64_workgroup = options.wave64_workgroup or options.wave32_workgroup,
            .synchronize_wave64_lds = options.wave64_workgroup and
                @as(u64, options.local_size[0]) * options.local_size[1] * options.local_size[2] == 64,
            .wave_exchange_double_buffer = options.wave_exchange_double_buffer,
            .converged_workgroup_dispatch = (options.wave64_workgroup or options.wave32_workgroup) and
                @as(u64, options.local_size[0]) * options.local_size[1] * options.local_size[2] > @as(u32, if (options.wave32) 32 else 64),
            .wave32 = options.wave32,
            .scalarize_ballot_first = options.scalarize_ballot_first,
            .fragment_extent = options.fragment_extent,
            .fragment_inputs = options.fragment_inputs,
            .fragment_quad_broadcasts = options.fragment_quad_broadcasts,
            .buffer_atomic_acq_rel = options.buffer_atomic_acq_rel,
            .fragment_per_vertex_mask = options.fragment_per_vertex_mask,
            .fragment_custom_interpolation_mask = options.fragment_custom_interpolation_mask,
            .fragment_default_values = options.fragment_default_values,
            .scalar_specializations = options.scalar_registers,
            .program_address = options.program_address,
            .dynamic_scalar_binding = options.dynamic_scalar_binding,
            .zero_unmapped_flat_loads = options.zero_unmapped_flat_loads,
            .allow_float64 = options.allow_float64,
            .allow_image_float32_atomic_min_max = options.allow_image_float32_atomic_min_max,
            .specialized_scalar_prefix_end = options.specialized_scalar_prefix_end,
        };
        errdefer self.deinit();
        self.void_type = self.id();
        self.function_type = self.id();
        self.bits_type = self.id();
        self.signed_type = self.id();
        self.float_type = self.id();
        self.bool_type = self.id();
        self.main_function = self.id();
        self.label = self.id();
        try self.emit(&self.declarations, 19, &.{self.void_type}); // OpTypeVoid
        try self.emit(&self.declarations, 33, &.{ self.function_type, self.void_type }); // OpTypeFunction
        try self.emit(&self.declarations, 21, &.{ self.bits_type, 32, 0 }); // OpTypeInt
        try self.emit(&self.declarations, 21, &.{ self.signed_type, 32, 1 }); // OpTypeInt
        try self.emit(&self.declarations, 22, &.{ self.float_type, 32 }); // OpTypeFloat
        try self.emit(&self.declarations, 20, &.{self.bool_type}); // OpTypeBool

        if (options.stage == .fragment and options.uses_fragment_valid_mask) {
            const pointer_type = self.id();
            self.fragment_valid_mask = self.id();
            try self.emit(&self.declarations, 32, &.{ pointer_type, 6, self.bool_type }); // ptr Private
            const initial = self.id();
            try self.emit(&self.declarations, 41, &.{ self.bool_type, initial }); // OpConstantTrue
            try self.emit(&self.declarations, 59, &.{ pointer_type, self.fragment_valid_mask, 6, initial });
        }

        if (options.dynamic_scalar_binding) |dynamic| {
            const runtime_words = self.id();
            const storage_block = self.id();
            const storage_pointer = self.id();
            self.scalar_word_pointer_type = self.id();
            self.scalar_buffer = self.id();
            try self.emit(&self.annotations, 71, &.{ runtime_words, 6, 4 }); // ArrayStride 4
            try self.emit(&self.annotations, 72, &.{ storage_block, 0, 35, 0 }); // member Offset 0
            try self.emit(&self.annotations, 71, &.{ storage_block, 2 }); // Block
            try self.emit(&self.annotations, 71, &.{ self.scalar_buffer, 34, 0 }); // DescriptorSet 0
            try self.emit(&self.annotations, 71, &.{ self.scalar_buffer, 33, dynamic.binding }); // Binding
            try self.emit(&self.declarations, 29, &.{ runtime_words, self.bits_type }); // OpTypeRuntimeArray
            try self.emit(&self.declarations, 30, &.{ storage_block, runtime_words }); // OpTypeStruct
            try self.emit(&self.declarations, 32, &.{ storage_pointer, 12, storage_block }); // ptr StorageBuffer
            try self.emit(&self.declarations, 32, &.{ self.scalar_word_pointer_type, 12, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ storage_pointer, self.scalar_buffer, 12 }); // OpVariable
        }
        if (options.graphics_dispatcher_status or options.compute_dispatcher_status) {
            if ((options.graphics_dispatcher_status and options.stage != .fragment) or
                (options.compute_dispatcher_status and options.stage != .compute)) return Error.InvalidStageInterface;
            const words = self.id();
            const block = self.id();
            const pointer = self.id();
            self.dispatcher_status_pointer_type = self.id();
            self.dispatcher_status = self.id();
            try self.emit(&self.annotations, 71, &.{ words, 6, 4 });
            try self.emit(&self.annotations, 72, &.{ block, 0, 35, 0 });
            try self.emit(&self.annotations, 71, &.{ block, 2 });
            try self.emit(&self.annotations, 71, &.{ self.dispatcher_status, 34, 1 });
            try self.emit(&self.annotations, 71, &.{ self.dispatcher_status, 33, 0 });
            try self.emit(&self.declarations, 29, &.{ words, self.bits_type });
            try self.emit(&self.declarations, 30, &.{ block, words });
            try self.emit(&self.declarations, 32, &.{ pointer, 12, block });
            try self.emit(&self.declarations, 32, &.{ self.dispatcher_status_pointer_type, 12, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ pointer, self.dispatcher_status, 12 });
        }
        if (options.gds_storage) {
            if (options.stage != .compute) return Error.InvalidStageInterface;
            const words = self.id();
            const block = self.id();
            const block_pointer = self.id();
            self.gds_word_pointer_type = self.id();
            self.gds_memory = self.id();
            try self.emit(&self.annotations, 71, &.{ words, 6, 4 }); // ArrayStride 4
            try self.emit(&self.annotations, 72, &.{ block, 0, 35, 0 }); // member Offset 0
            try self.emit(&self.annotations, 71, &.{ block, 2 }); // Block
            try self.emit(&self.annotations, 71, &.{ self.gds_memory, 34, 0 }); // DescriptorSet 0
            try self.emit(&self.annotations, 71, &.{ self.gds_memory, 33, gds_descriptor_binding });
            try self.emit(&self.declarations, 29, &.{ words, self.bits_type }); // OpTypeRuntimeArray
            try self.emit(&self.declarations, 30, &.{ block, words }); // OpTypeStruct
            try self.emit(&self.declarations, 32, &.{ block_pointer, 12, block });
            try self.emit(&self.declarations, 32, &.{ self.gds_word_pointer_type, 12, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ block_pointer, self.gds_memory, 12 }); // OpVariable
        }

        if (options.vertex_mbcnt_stride != null and options.vertex_index_vgpr == null)
            return Error.InvalidStageInterface;
        if (options.vertex_index_vgpr != null and options.stage != .vertex) {
            return Error.InvalidStageInterface;
        }
        if (options.tessellation_inputs) |tess| {
            if (options.stage != .vertex or options.vertex_index_vgpr != null or
                tess.patches_per_group == 0 or
                (tess.offchip_offset_sgpr != null and tess.offchip_group_bytes == 0))
                return Error.InvalidStageInterface;
        }
        if (options.compute_inputs != null and options.stage != .compute) return Error.InvalidStageInterface;
        if (options.physical_local_size) |physical| {
            if (options.stage != .compute) return Error.InvalidStageInterface;
            var guest_count: u64 = 1;
            var host_count: u64 = 1;
            for (options.local_size, physical) |guest, host| {
                if (guest == 0 or host == 0) return Error.InvalidStageInterface;
                guest_count = std.math.mul(u64, guest_count, guest) catch return Error.InvalidStageInterface;
                host_count = std.math.mul(u64, host_count, host) catch return Error.InvalidStageInterface;
            }
            if (guest_count != host_count or guest_count > std.math.maxInt(u32)) return Error.InvalidStageInterface;
        }
        if (options.layer_varying_location) |location| {
            if (!options.layered_rendering or location < 32) return Error.InvalidStageInterface;
        }
        if (options.layered_rendering and (options.stage == .vertex or
            (options.stage == .fragment and options.fragment_inputs.ancillaryRegister() != null)))
        {
            const pointer = self.id();
            self.layer_variable = self.id();
            const storage: u32 = if (options.stage == .vertex) 3 else 1;
            if (options.stage == .fragment and options.layer_varying_location != null)
                try self.emit(&self.annotations, 71, &.{ self.layer_variable, 30, options.layer_varying_location.? }) // Location
            else
                try self.emit(&self.annotations, 71, &.{ self.layer_variable, 11, 9 }); // BuiltIn Layer
            if (options.stage == .fragment) try self.emit(&self.annotations, 71, &.{ self.layer_variable, 14 }); // Flat
            try self.emit(&self.declarations, 32, &.{ pointer, storage, self.signed_type });
            try self.emit(&self.declarations, 59, &.{ pointer, self.layer_variable, storage });
            if (options.stage == .vertex) if (options.layer_varying_location) |location| {
                self.layer_varying_output = self.id();
                try self.emit(&self.annotations, 71, &.{ self.layer_varying_output, 30, location });
                try self.emit(&self.annotations, 71, &.{ self.layer_varying_output, 14 }); // Flat
                try self.emit(&self.declarations, 59, &.{ pointer, self.layer_varying_output, storage });
            };
        }
        switch (options.stage) {
            .vertex => {
                self.vector4_type = self.id();
                const output_pointer = self.id();
                self.position_output = self.id();
                try self.emit(&self.annotations, 71, &.{ self.position_output, 11, 0 }); // BuiltIn Position
                try self.emit(&self.declarations, 23, &.{ self.vector4_type, self.float_type, 4 }); // OpTypeVector
                try self.emit(&self.declarations, 32, &.{ output_pointer, 3, self.vector4_type }); // ptr Output
                try self.emit(&self.declarations, 59, &.{ output_pointer, self.position_output, 3 }); // OpVariable
                if (options.clip_zero_position) {
                    const array_type = self.id();
                    const array_pointer = self.id();
                    self.output_float_pointer = self.id();
                    self.zero_position_clip_output = self.id();
                    try self.emit(&self.declarations, 28, &.{ array_type, self.float_type, try self.constant(.bits32, 1) });
                    try self.emit(&self.declarations, 32, &.{ array_pointer, 3, array_type });
                    try self.emit(&self.declarations, 32, &.{ self.output_float_pointer, 3, self.float_type });
                    try self.emit(&self.declarations, 59, &.{ array_pointer, self.zero_position_clip_output, 3 });
                    try self.emit(&self.annotations, 71, &.{ self.zero_position_clip_output, 11, 3 }); // BuiltIn ClipDistance
                }
                if (options.vertex_depth_transform != null) {
                    const array_type = self.id();
                    const array_pointer = self.id();
                    self.output_float_pointer = self.id();
                    self.depth_clip_output = self.id();
                    try self.emit(&self.declarations, 28, &.{ array_type, self.float_type, try self.constant(.bits32, 2) });
                    try self.emit(&self.declarations, 32, &.{ array_pointer, 3, array_type });
                    try self.emit(&self.declarations, 32, &.{ self.output_float_pointer, 3, self.float_type });
                    try self.emit(&self.declarations, 59, &.{ array_pointer, self.depth_clip_output, 3 });
                    try self.emit(&self.annotations, 71, &.{ self.depth_clip_output, 11, 3 });
                }

                for (0..32) |location| {
                    const bit = @as(u32, 1) << @intCast(location);
                    if (options.parameter_mask & bit == 0) continue;
                    const variable = self.id();
                    self.parameter_variables[location] = variable;
                    const export_index = if (location < options.vertex_parameter_sources.len)
                        options.vertex_parameter_sources[location] & 0x1f
                    else
                        location;
                    self.vertex_parameter_targets[export_index] |= bit;
                    try self.emit(&self.annotations, 71, &.{ variable, 30, @intCast(location) }); // Location
                    try self.emit(&self.declarations, 59, &.{ output_pointer, variable, 3 }); // OpVariable
                }

                if (options.tessellation_inputs != null) {
                    self.vector3_type = self.id();
                    const coord_pointer = self.id();
                    const patch_pointer = self.id();
                    self.tess_coord_input = self.id();
                    self.patch_id_input = self.id();
                    try self.emit(&self.annotations, 71, &.{ self.tess_coord_input, 11, 13 }); // TessCoord
                    try self.emit(&self.annotations, 71, &.{ self.patch_id_input, 11, 7 }); // PrimitiveId
                    try self.emit(&self.declarations, 23, &.{ self.vector3_type, self.float_type, 3 });
                    try self.emit(&self.declarations, 32, &.{ coord_pointer, 1, self.vector3_type });
                    try self.emit(&self.declarations, 32, &.{ patch_pointer, 1, self.bits_type });
                    try self.emit(&self.declarations, 59, &.{ coord_pointer, self.tess_coord_input, 1 });
                    try self.emit(&self.declarations, 59, &.{ patch_pointer, self.patch_id_input, 1 });
                }
                if (options.vertex_index_vgpr != null) {
                    const input_pointer = self.id();
                    self.vertex_index_input = self.id();
                    try self.emit(&self.annotations, 71, &.{ self.vertex_index_input, 11, 42 }); // BuiltIn VertexIndex
                    try self.emit(&self.declarations, 32, &.{ input_pointer, 1, self.signed_type }); // ptr Input
                    try self.emit(&self.declarations, 59, &.{ input_pointer, self.vertex_index_input, 1 }); // OpVariable

                    const instance_pointer = self.id();
                    self.instance_index_input = self.id();
                    try self.emit(&self.annotations, 71, &.{ self.instance_index_input, 11, 43 }); // BuiltIn InstanceIndex
                    try self.emit(&self.declarations, 32, &.{ instance_pointer, 1, self.signed_type }); // ptr Input
                    try self.emit(&self.declarations, 59, &.{ instance_pointer, self.instance_index_input, 1 }); // OpVariable
                }
            },
            .fragment => {
                self.vector4_type = self.id();
                const output_pointer = self.id();
                try self.emit(&self.declarations, 23, &.{ self.vector4_type, self.float_type, 4 }); // OpTypeVector
                try self.emit(&self.declarations, 32, &.{ output_pointer, 3, self.vector4_type }); // ptr Output
                var output_pointers = [3]u32{ output_pointer, 0, 0 };
                const color_mask = options.color_export_mask;
                if (options.dual_source_blend and
                    (color_mask != 3 or options.color_export_locations[0] != 0 or options.color_export_locations[1] != 0 or
                        options.color_export_types[0] != .float32 or options.color_export_types[1] != .float32))
                    return Error.InvalidStageInterface;
                var routed_locations: u8 = 0;
                for (0..self.color_outputs.len) |slot| {
                    if (color_mask & (@as(u8, 1) << @intCast(slot)) == 0) continue;
                    const location = options.color_export_locations[slot];
                    if (location == 0xff) continue;
                    if (location >= 8) return Error.InvalidStageInterface;
                    const location_bit = @as(u8, 1) << @intCast(location);
                    if (routed_locations & location_bit != 0 and !options.dual_source_blend) return Error.InvalidStageInterface;
                    routed_locations |= location_bit;
                    const type_index: usize = switch (options.color_export_types[slot]) {
                        .float32 => 0,
                        .uint32, .r11g11b10_unorm => 1,
                        .sint32 => 2,
                    };
                    if (output_pointers[type_index] == 0) {
                        const vector_type = try self.ensureVec4(colorExportValueType(options.color_export_types[slot]));
                        output_pointers[type_index] = self.id();
                        try self.emit(&self.declarations, 32, &.{ output_pointers[type_index], 3, vector_type });
                    }
                    const variable = self.id();
                    self.color_outputs[slot] = variable;
                    try self.emit(&self.annotations, 71, &.{ variable, 30, location }); // Location
                    if (options.dual_source_blend)
                        try self.emit(&self.annotations, 71, &.{ variable, 32, @intCast(slot) }); // Index
                    try self.emit(&self.declarations, 59, &.{ output_pointers[type_index], variable, 3 }); // OpVariable
                }
                var blend_active = false;
                for (options.packed_unorm_blend) |word| blend_active = blend_active or word & 1 != 0;
                if (blend_active) try self.declarePackedUnormFeedback();
                // FragCoord for UV fallback (BuiltIn 15).
                const frag_ptr = self.id();
                self.frag_coord_input = self.id();
                try self.emit(&self.annotations, 71, &.{ self.frag_coord_input, 11, 15 }); // BuiltIn FragCoord
                try self.emit(&self.declarations, 32, &.{ frag_ptr, 1, self.vector4_type }); // ptr Input
                try self.emit(&self.declarations, 59, &.{ frag_ptr, self.frag_coord_input, 1 }); // OpVariable

                if (options.uses_fragment_depth) {
                    const depth_pointer = self.id();
                    self.fragment_depth_output = self.id();
                    try self.emit(&self.annotations, 71, &.{ self.fragment_depth_output, 11, 22 }); // BuiltIn FragDepth
                    try self.emit(&self.declarations, 32, &.{ depth_pointer, 3, self.float_type });
                    try self.emit(&self.declarations, 59, &.{ depth_pointer, self.fragment_depth_output, 3 });
                }

                if (self.fragment_inputs.frontFaceRegister() != null) {
                    const face_ptr = self.id();
                    self.front_face_input = self.id();
                    try self.emit(&self.annotations, 71, &.{ self.front_face_input, 11, 17 }); // BuiltIn FrontFacing
                    try self.emit(&self.declarations, 32, &.{ face_ptr, 1, self.bool_type });
                    try self.emit(&self.declarations, 59, &.{ face_ptr, self.front_face_input, 1 });
                }

                var per_vertex_pointer: u32 = 0;
                if (options.fragment_per_vertex_mask != 0) {
                    const array_type = self.id();
                    per_vertex_pointer = self.id();
                    self.fragment_scalar_input_pointer = self.id();
                    try self.emit(&self.declarations, 28, &.{ array_type, self.vector4_type, try self.constant(.bits32, 3) });
                    try self.emit(&self.declarations, 32, &.{ per_vertex_pointer, 1, array_type });
                    try self.emit(&self.declarations, 32, &.{ self.fragment_scalar_input_pointer, 1, self.float_type });
                    if (self.vector3_type == 0) {
                        self.vector3_type = self.id();
                        try self.emit(&self.declarations, 23, &.{ self.vector3_type, self.float_type, 3 });
                    }
                    const bary_pointer = self.id();
                    try self.emit(&self.declarations, 32, &.{ bary_pointer, 1, self.vector3_type });
                    for (&self.barycentric_inputs, 0..) |*variable, index| {
                        variable.* = self.id();
                        try self.emit(&self.annotations, 71, &.{ variable.*, 11, 5286 + @as(u32, @intCast(index)) });
                        try self.emit(&self.declarations, 59, &.{ bary_pointer, variable.*, 1 });
                    }
                }

                for (0..32) |location| {
                    const bit = @as(u32, 1) << @intCast(location);
                    if (options.parameter_mask & bit == 0) continue;
                    if (options.fragment_default_values[location] != null) continue;
                    const variable = self.id();
                    self.parameter_variables[location] = variable;
                    const control = if (location < options.fragment_input_controls.len)
                        options.fragment_input_controls[location]
                    else
                        @as(u32, @intCast(location));
                    const host_location: u32 = if (location < options.fragment_input_locations.len)
                        options.fragment_input_locations[location]
                    else
                        control & 0x1f;
                    try self.emit(&self.annotations, 71, &.{ variable, 30, host_location }); // Location
                    const per_vertex = options.fragment_per_vertex_mask & bit != 0;
                    if (per_vertex) {
                        try self.emit(&self.annotations, 71, &.{ variable, 5285 }); // PerVertexKHR
                    } else if (control & 0x400 != 0) {
                        try self.emit(&self.annotations, 71, &.{ variable, 14 }); // Flat
                    }
                    try self.emit(&self.declarations, 59, &.{ if (per_vertex) per_vertex_pointer else frag_ptr, variable, 1 }); // OpVariable
                }
            },
            .compute => {
                if (options.compute_inputs) |inputs| {
                    if (inputs.local_invocation_id_components > 3) return Error.InvalidStageInterface;
                    var needs_workgroup_id = false;
                    for (inputs.workgroup_id_sgprs) |reg| {
                        if (reg) |index| {
                            if (index >= 128) return Error.InvalidStageInterface;
                            needs_workgroup_id = true;
                        }
                    }
                    if (inputs.threadgroup_size_sgpr) |index| {
                        if (index >= 128) return Error.InvalidStageInterface;
                    }
                    if (needs_workgroup_id or inputs.local_invocation_id_components != 0) {
                        self.vector3_bits_type = self.id();
                        const input_vector_pointer = self.id();
                        try self.emit(&self.declarations, 23, &.{ self.vector3_bits_type, self.bits_type, 3 }); // OpTypeVector
                        try self.emit(&self.declarations, 32, &.{ input_vector_pointer, 1, self.vector3_bits_type }); // ptr Input
                        if (needs_workgroup_id) {
                            self.workgroup_id_input = self.id();
                            try self.emit(&self.annotations, 71, &.{ self.workgroup_id_input, 11, 26 }); // BuiltIn WorkgroupId
                            try self.emit(&self.declarations, 59, &.{ input_vector_pointer, self.workgroup_id_input, 1 });
                        }
                        if (inputs.local_invocation_id_components != 0) {
                            self.local_invocation_id_input = self.id();
                            try self.emit(&self.annotations, 71, &.{ self.local_invocation_id_input, 11, 27 }); // BuiltIn LocalInvocationId
                            try self.emit(&self.declarations, 59, &.{ input_vector_pointer, self.local_invocation_id_input, 1 });
                        }
                    }
                }
            },
        }

        if (options.workgroup_memory_storage_slot) |slot| {
            if (options.stage != .compute or options.workgroup_memory_size_bytes == 0 or slot >= options.descriptor_array_length)
                return Error.InvalidStorageBinding;
            if (self.vector3_bits_type == 0) {
                self.vector3_bits_type = self.id();
                try self.emit(&self.declarations, 23, &.{ self.vector3_bits_type, self.bits_type, 3 });
            }
            const input_pointer = self.id();
            try self.emit(&self.declarations, 32, &.{ input_pointer, 1, self.vector3_bits_type });
            if (self.workgroup_id_input == 0) {
                self.workgroup_id_input = self.id();
                try self.emit(&self.annotations, 71, &.{ self.workgroup_id_input, 11, 26 });
                try self.emit(&self.declarations, 59, &.{ input_pointer, self.workgroup_id_input, 1 });
            }
            self.num_workgroups_input = self.id();
            try self.emit(&self.annotations, 71, &.{ self.num_workgroups_input, 11, 24 });
            try self.emit(&self.declarations, 59, &.{ input_pointer, self.num_workgroups_input, 1 });
        }

        for (options.scalar_registers) |scalar| {
            if (scalar.register >= 128) return Error.InvalidStorageBinding;
            if (scalar.producer_pc != null) continue;
            if (options.dynamic_scalar_binding != null) continue;
            self.registers[scalar.register] = .{
                .id = try self.constant(.bits32, scalar.value),
                .value_type = .bits32,
            };
        }

        var has_sampled_lookup = false;
        for (options.sampled_images) |binding| if (binding.lookup) |lookup| {
            if (lookup.descriptor_index >= options.descriptor_array_length or
                !sampled_lookup.validBinding(lookup, sampled_lookup.entry_words) or binding.candidate_words == null)
                return Error.InvalidStorageBinding;
            has_sampled_lookup = true;
        };
        var has_sampled_fault = false;
        for (options.sampled_images) |binding| {
            if (binding.expected_sampler_words != null and (!binding.check_unmatched or binding.sampler_sgpr > 124)) return Error.InvalidStorageBinding;
            if (binding.check_unmatched and binding.unbound_fault_descriptor == null) return Error.InvalidStorageBinding;
            if (binding.unbound_fault_descriptor) |slot| {
                if ((!binding.unbound and (!binding.check_unmatched or binding.candidate_words == null)) or
                    (options.stage != .compute and options.stage != .fragment) or
                    binding.resource_sgpr + 8 > 128 or slot >= options.descriptor_array_length)
                    return Error.InvalidStorageBinding;
                has_sampled_fault = true;
            }
        }
        if (options.storage_buffers.len != 0 or options.scalar_memories.len != 0 or options.flat_memories.len != 0 or has_sampled_lookup or has_sampled_fault or options.workgroup_memory_storage_slot != null) {
            // Storage buffers are used by compute and by graphics attribute
            // fetch / constant buffer MUBUF paths.
            if (options.descriptor_array_length == 0) {
                return Error.InvalidStorageBinding;
            }
            try validateStorageBufferBindings(options.storage_buffers, options.descriptor_array_length);
            for (options.scalar_memories) |binding| {
                if (binding.resource_sgpr + 1 >= 128 or binding.descriptor_index >= options.descriptor_array_length)
                    return Error.InvalidStorageBinding;
            }

            const runtime_words = self.id();
            const storage_block = self.id();
            const descriptor_count = try self.constant(.bits32, options.descriptor_array_length);
            const descriptor_array = self.id();
            const storage_array_pointer = self.id();
            self.storage_word_pointer_type = self.id();
            self.storage_block_pointer_type = self.id();
            self.storage_array = self.id();
            if (options.workgroup_memory_storage_slot != null)
                try self.emit(&self.annotations, 71, &.{ self.storage_array, 23 }); // Coherent LDS exchange

            try self.emit(&self.annotations, 71, &.{ runtime_words, 6, 4 }); // ArrayStride 4
            try self.emit(&self.annotations, 72, &.{ storage_block, 0, 35, 0 }); // member Offset 0
            try self.emit(&self.annotations, 71, &.{ storage_block, 2 }); // Block
            try self.emit(&self.annotations, 71, &.{ self.storage_array, 34, 0 }); // DescriptorSet 0
            try self.emit(&self.annotations, 71, &.{ self.storage_array, 33, 0 }); // Binding 0
            try self.emit(&self.declarations, 29, &.{ runtime_words, self.bits_type }); // OpTypeRuntimeArray
            try self.emit(&self.declarations, 30, &.{ storage_block, runtime_words }); // OpTypeStruct
            try self.emit(&self.declarations, 28, &.{ descriptor_array, storage_block, descriptor_count }); // OpTypeArray
            try self.emit(&self.declarations, 32, &.{ storage_array_pointer, 12, descriptor_array }); // ptr StorageBuffer
            try self.emit(&self.declarations, 32, &.{ self.storage_word_pointer_type, 12, self.bits_type });
            try self.emit(&self.declarations, 32, &.{ self.storage_block_pointer_type, 12, storage_block });
            try self.emit(&self.declarations, 59, &.{ storage_array_pointer, self.storage_array, 12 }); // OpVariable
        }
        {
            var needs_thread_id = options.uses_lane_identity or options.wave64_workgroup or options.wave32_workgroup;
            for (options.storage_buffers) |binding| {
                needs_thread_id = needs_thread_id or binding.add_thread_id;
            }
            if (needs_thread_id and self.local_invocation_index == 0) {
                const input_uint_pointer = self.id();
                self.local_invocation_index = self.id();
                const invocation_builtin: u32 = if (options.stage == .compute) 29 else 41;
                try self.emit(&self.annotations, 71, &.{ self.local_invocation_index, 11, invocation_builtin });
                if (options.stage == .fragment) {
                    try self.emit(&self.annotations, 71, &.{ self.local_invocation_index, 14 }); // Flat
                }
                try self.emit(&self.declarations, 32, &.{ input_uint_pointer, 1, self.bits_type }); // ptr Input
                try self.emit(&self.declarations, 59, &.{ input_uint_pointer, self.local_invocation_index, 1 }); // OpVariable
            }
        }
        if (options.sampled_images.len != 0) {
            const sampled_array_length = options.sampled_image_array_length orelse options.descriptor_array_length;
            if ((options.stage != .vertex and options.stage != .fragment and options.stage != .compute) or
                sampled_array_length == 0)
            {
                return Error.InvalidStorageBinding;
            }
            try validateSampledImageBindings(allocator, options.sampled_images, sampled_array_length);
            var sampled_dimensions: [6]bool = @splat(false);
            var comparison_2d = false;
            for (options.sampled_images) |binding| {
                if (binding.unbound) continue;
                sampled_dimensions[sampledImageBankIndex(binding)] = true;
                comparison_2d = comparison_2d or (binding.comparison and binding.dimension == .two_d);
            }
            if (self.vector4_type == 0) {
                self.vector4_type = self.id();
                try self.emit(&self.declarations, 23, &.{ self.vector4_type, self.float_type, 4 }); // OpTypeVector
            }
            const descriptor_count = try self.constant(.bits32, sampled_array_length);
            if (options.separate_samplers) {
                self.sampler_type = self.id();
                self.sampler_pointer_type = self.id();
                self.sampler_array = self.id();
                const array_type = self.id();
                const array_pointer = self.id();
                try self.emit(&self.annotations, 71, &.{ self.sampler_array, 34, 0 });
                try self.emit(&self.annotations, 71, &.{ self.sampler_array, 33, sampler_descriptor_binding });
                try self.emit(&self.declarations, 26, &.{self.sampler_type}); // OpTypeSampler
                try self.emit(&self.declarations, 28, &.{ array_type, self.sampler_type, descriptor_count });
                try self.emit(&self.declarations, 32, &.{ array_pointer, 0, array_type });
                try self.emit(&self.declarations, 32, &.{ self.sampler_pointer_type, 0, self.sampler_type });
                try self.emit(&self.declarations, 59, &.{ array_pointer, self.sampler_array, 0 });
            }
            for (sampled_dimensions, 0..) |present, dimension_index| {
                if (!present) continue;
                const dimensions: u32 = if (dimension_index == 0 or dimension_index >= 4) 2 else 3;
                // SPIR-V Dim values are 1=2D, 2=3D and 3=Cube. Keeping
                // volume and cube descriptors distinct is required because
                // Vulkan image-view compatibility follows the declared Dim.
                const spirv_dimension: u32 = switch (dimension_index) {
                    0 => 1,
                    1 => 2,
                    2 => 3,
                    3, 4, 5 => 1,
                    else => unreachable,
                };
                const descriptor_binding = switch (dimension_index) {
                    0 => sampled_image_2d_descriptor_binding,
                    1 => sampled_image_3d_descriptor_binding,
                    2 => sampled_image_cube_descriptor_binding,
                    3 => sampled_image_2d_array_descriptor_binding,
                    4 => sampled_image_uint_2d_descriptor_binding,
                    5 => sampled_image_sint_2d_descriptor_binding,
                    else => unreachable,
                };
                if (dimensions == 2 and self.vector2_type == 0) {
                    self.vector2_type = self.id();
                    try self.emit(&self.declarations, 23, &.{ self.vector2_type, self.float_type, dimensions }); // OpTypeVector
                } else if (dimensions == 3 and self.vector3_type == 0) {
                    self.vector3_type = self.id();
                    try self.emit(&self.declarations, 23, &.{ self.vector3_type, self.float_type, dimensions }); // OpTypeVector
                }
                const image_type = self.id();
                self.sampled_image_image_types[dimension_index] = image_type;
                self.sampled_image_types[dimension_index] = self.id();
                const descriptor_array = self.id();
                const array_pointer = self.id();
                self.sampled_image_pointer_types[dimension_index] = self.id();
                self.sampled_image_arrays[dimension_index] = self.id();
                try self.emit(&self.annotations, 71, &.{ self.sampled_image_arrays[dimension_index], 34, 0 }); // DescriptorSet 0
                try self.emit(&self.annotations, 71, &.{ self.sampled_image_arrays[dimension_index], 33, descriptor_binding });
                try self.emit(&self.declarations, 25, &.{
                    image_type,
                    self.typeId(if (dimension_index == 4) .bits32 else if (dimension_index == 5) .sint32 else .float32),
                    spirv_dimension,
                    0,
                    @intFromBool(dimension_index == 2 or dimension_index == 3),
                    0,
                    1,
                    0,
                });
                try self.emit(&self.declarations, 27, &.{ self.sampled_image_types[dimension_index], image_type });
                const element = if (options.separate_samplers) image_type else self.sampled_image_types[dimension_index];
                try self.emit(&self.declarations, 28, &.{ descriptor_array, element, descriptor_count });
                try self.emit(&self.declarations, 32, &.{ array_pointer, 0, descriptor_array }); // ptr UniformConstant
                try self.emit(&self.declarations, 32, &.{ self.sampled_image_pointer_types[dimension_index], 0, element });
                try self.emit(&self.declarations, 59, &.{ array_pointer, self.sampled_image_arrays[dimension_index], 0 }); // OpVariable
            }
            if (comparison_2d) {
                // A Dref sample must use an OpTypeImage whose Depth operand is
                // one. Keep comparison images in their own descriptor bank:
                // Vulkan requires the sampler and image type to agree, while
                // ordinary colour samples must continue using Depth=0.
                const image_type = self.id();
                self.sampled_image_comparison_image_type = image_type;
                self.sampled_image_comparison_type = self.id();
                const descriptor_array = self.id();
                const array_pointer = self.id();
                self.sampled_image_comparison_pointer_type = self.id();
                self.sampled_image_comparison_array = self.id();
                try self.emit(&self.annotations, 71, &.{ self.sampled_image_comparison_array, 34, 0 }); // DescriptorSet 0
                try self.emit(&self.annotations, 71, &.{ self.sampled_image_comparison_array, 33, sampled_image_comparison_2d_descriptor_binding });
                try self.emit(&self.declarations, 25, &.{
                    image_type,
                    self.float_type,
                    1, // 2D
                    1, // Depth image
                    0, // not arrayed
                    0, // no multisampling
                    1, // sampled image
                    0, // unknown format
                });
                try self.emit(&self.declarations, 27, &.{ self.sampled_image_comparison_type, image_type });
                const element = if (options.separate_samplers) image_type else self.sampled_image_comparison_type;
                try self.emit(&self.declarations, 28, &.{ descriptor_array, element, descriptor_count });
                try self.emit(&self.declarations, 32, &.{ array_pointer, 0, descriptor_array }); // ptr UniformConstant
                try self.emit(&self.declarations, 32, &.{ self.sampled_image_comparison_pointer_type, 0, element });
                try self.emit(&self.declarations, 59, &.{ array_pointer, self.sampled_image_comparison_array, 0 }); // OpVariable
            }
        }
        if (options.storage_images.len != 0) {
            if (options.stage != .compute and options.stage != .fragment) return Error.InvalidStorageBinding;
            for (options.storage_images, 0..) |binding, index| {
                if (binding.resource_sgpr >= 128 or
                    binding.descriptor_index >= self.storage_image_variables.len)
                {
                    return Error.InvalidStorageBinding;
                }
                for (options.storage_images[0..index]) |previous| {
                    if (previous.resource_sgpr == binding.resource_sgpr and
                        previous.instruction_pc == binding.instruction_pc)
                    {
                        return Error.InvalidStorageBinding;
                    }
                    if (previous.descriptor_index == binding.descriptor_index and
                        (previous.format != binding.format or previous.dimension != binding.dimension))
                    {
                        return Error.InvalidStorageBinding;
                    }
                }
                for (binding.dst_select) |selector| {
                    if (selector > 7 or selector == 2 or selector == 3) {
                        return Error.InvalidStorageBinding;
                    }
                }
            }

            _ = try self.ensureBitsVec2();
            var needs_3d_coordinates = false;
            for (options.storage_images) |binding| {
                needs_3d_coordinates = needs_3d_coordinates or binding.dimension != .two_d;
            }
            if (needs_3d_coordinates and self.vector3_bits_type == 0) {
                self.vector3_bits_type = self.id();
                try self.emit(&self.declarations, 23, &.{ self.vector3_bits_type, self.bits_type, 3 });
            }
            for (options.storage_images, 0..) |binding, index| {
                const descriptor_index: usize = @intCast(binding.descriptor_index);
                if (self.storage_image_variables[descriptor_index] != 0) continue;
                const value_type = storageImageValueType(binding.format);
                const component_type = self.typeId(value_type);
                const vector_type = try self.ensureVec4(value_type);
                var image_type: u32 = 0;
                var image_pointer_type: u32 = 0;
                for (options.storage_images[0..index]) |previous| {
                    if (previous.format != binding.format or previous.dimension != binding.dimension) continue;
                    const previous_index: usize = @intCast(previous.descriptor_index);
                    image_type = self.storage_image_types[previous_index];
                    image_pointer_type = self.storage_image_pointer_types[previous_index];
                    if (image_type != 0) break;
                }
                const declare_image_type = image_type == 0;
                if (declare_image_type) {
                    image_type = self.id();
                    image_pointer_type = self.id();
                }
                const value_type_index: usize = @intFromEnum(value_type);
                var texel_pointer_type = self.storage_texel_pointer_types[value_type_index];
                const declare_texel_pointer_type = texel_pointer_type == 0;
                if (declare_texel_pointer_type) {
                    texel_pointer_type = self.id();
                    self.storage_texel_pointer_types[value_type_index] = texel_pointer_type;
                }
                const variable = self.id();
                self.storage_image_vector_types[descriptor_index] = vector_type;
                self.storage_image_types[descriptor_index] = image_type;
                self.storage_image_pointer_types[descriptor_index] = image_pointer_type;
                self.storage_image_texel_pointer_types[descriptor_index] = texel_pointer_type;
                self.storage_image_variables[descriptor_index] = variable;
                try self.emit(&self.annotations, 71, &.{ variable, 34, 0 }); // DescriptorSet 0
                try self.emit(&self.annotations, 71, &.{ variable, 33, 2 + binding.descriptor_index }); // Binding 2 + slot
                if (declare_image_type) {
                    try self.emit(&self.declarations, 25, &.{
                        image_type,
                        component_type,
                        if (binding.dimension == .three_d) 2 else 1, // Dim3D / Dim2D
                        0, // not depth
                        @intFromBool(binding.dimension == .two_d_array),
                        0, // not multisampled
                        2, // storage image
                        storageImageSpirvFormat(binding.format),
                    });
                    try self.emit(&self.declarations, 32, &.{ image_pointer_type, 0, image_type }); // ptr UniformConstant
                }
                if (declare_texel_pointer_type) {
                    try self.emit(&self.declarations, 32, &.{ texel_pointer_type, 11, component_type }); // ptr Image component
                }
                try self.emit(&self.declarations, 59, &.{ image_pointer_type, variable, 0 });
            }
        }
        if (options.workgroup_memory_size_bytes != 0) {
            if (options.stage != .compute) return Error.InvalidStageInterface;
            const words = std.math.divCeil(u32, options.workgroup_memory_size_bytes, 4) catch
                return Error.InvalidStageInterface;
            if (words == 0) return Error.InvalidStageInterface;
            self.workgroup_memory_words = words;
        }
        if (options.workgroup_memory_size_bytes != 0 and options.workgroup_memory_storage_slot == null) {
            const words = self.workgroup_memory_words;
            const word_count = try self.constant(.bits32, words);
            const array_type = self.id();
            const array_pointer_type = self.id();
            self.workgroup_word_pointer_type = self.id();
            self.workgroup_memory = self.id();
            try self.emit(&self.declarations, 28, &.{ array_type, self.bits_type, word_count }); // OpTypeArray
            try self.emit(&self.declarations, 32, &.{ array_pointer_type, 4, array_type }); // ptr Workgroup array
            try self.emit(&self.declarations, 32, &.{ self.workgroup_word_pointer_type, 4, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ array_pointer_type, self.workgroup_memory, 4 }); // OpVariable
        }
        if (options.wave64_workgroup or options.wave32_workgroup) {
            const invocations = @as(u64, options.local_size[0]) * options.local_size[1] * options.local_size[2];
            const wave_size: u64 = if (options.wave32) 32 else 64;
            if (options.stage != .compute or options.wave32_workgroup != options.wave32 or invocations < wave_size or invocations > 1024 or invocations % wave_size != 0)
                return Error.InvalidStageInterface;
            const array_type = self.id();
            const array_pointer = self.id();
            self.wave_word_pointer = self.id();
            self.wave_scratch = self.id();
            // Alternate exchange banks so the next operation's first barrier
            // completes prior readers before their bank is reused. The multi-
            // wave dispatcher has a separate region and never aliases them.
            const scratch_words = wave64ScratchWords(invocations, options.wave_exchange_double_buffer);
            try self.emit(&self.declarations, 28, &.{ array_type, self.bits_type, try self.constant(.bits32, @intCast(scratch_words)) });
            try self.emit(&self.declarations, 32, &.{ array_pointer, 4, array_type });
            try self.emit(&self.declarations, 32, &.{ self.wave_word_pointer, 4, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ array_pointer, self.wave_scratch, 4 });
            if (options.wave_exchange_double_buffer) {
                const phase_pointer = self.id();
                self.wave_exchange_phase = self.id();
                try self.emit(&self.declarations, 32, &.{ phase_pointer, 6, self.bits_type }); // Private
                try self.emit(&self.declarations, 59, &.{ phase_pointer, self.wave_exchange_phase, 6, try self.constant(.bits32, 0) });
            }
        }
        if (options.private_memory_size_bytes != 0) {
            const words = std.math.divCeil(u32, options.private_memory_size_bytes, 4) catch
                return Error.InvalidStageInterface;
            if (words == 0) return Error.InvalidStageInterface;
            self.private_memory_words = words;
            const word_count = try self.constant(.bits32, words);
            const array_type = self.id();
            const array_pointer_type = self.id();
            self.private_word_pointer_type = self.id();
            self.private_memory = self.id();
            try self.emit(&self.declarations, 28, &.{ array_type, self.bits_type, word_count }); // OpTypeArray
            try self.emit(&self.declarations, 32, &.{ array_pointer_type, 6, array_type }); // ptr Private array
            try self.emit(&self.declarations, 32, &.{ self.private_word_pointer_type, 6, self.bits_type });
            try self.emit(&self.declarations, 59, &.{ array_pointer_type, self.private_memory, 6 }); // OpVariable
        }
        return self;
    }

    fn deinit(self: *Builder) void {
        self.fragment_min_values.deinit(self.allocator);
        self.annotations.deinit(self.allocator);
        self.declarations.deinit(self.allocator);
        self.body.deinit(self.allocator);
        self.helper_functions.deinit(self.allocator);
        self.constants.deinit(self.allocator);
        self.lane_spills.deinit(self.allocator);
        self.private_spills.deinit(self.allocator);
        self.flat_memory_headers.deinit(self.allocator);
        self.scalar_memory_headers.deinit(self.allocator);
    }

    fn id(self: *Builder) u32 {
        const result = self.next_id;
        self.next_id += 1;
        return result;
    }

    fn emit(self: *Builder, list: *std.ArrayList(u32), opcode: u16, args: []const u32) Error!void {
        // Guest ADD/MUL/MAD/MAC instructions round at their defined operation
        // boundaries. Allowing the host to contract or reassociate these makes
        // the depth prepass and material vertex shaders disagree on position.
        // Explicit guest FMA instructions still use GLSL.std.450 Fma.
        switch (opcode) {
            129, 131, 133, 136, 140, 141 => try self.emit(&self.annotations, 71, &.{ args[1], 42 }), // NoContraction
            else => {},
        }
        // A cached SSA predicate must dominate its uses. Internal bounds and
        // lookup branches introduce labels inside a single guest block too.
        if (opcode == 248 and list == &self.body) {
            self.lane_predicate_mask = null;
            @memset(&self.mutable_register_values, 0);
            @memset(&self.buffer_extents, .{});
        }
        switch (opcode) {
            354 => self.uses_group_arithmetic = true, // UMin reduction
            345, 346 => self.uses_group_shuffle = true, // Shuffle / ShuffleXor
            365 => self.uses_group_quad = true, // QuadBroadcast
            347, 348 => self.uses_group_shuffle_relative = true, // ShuffleUp / ShuffleDown
            else => {},
        }
        try list.append(self.allocator, (@as(u32, @intCast(args.len + 1)) << 16) | opcode);
        try list.appendSlice(self.allocator, args);
    }

    fn typeId(self: *const Builder, value_type: ValueType) u32 {
        return switch (value_type) {
            .bits32 => self.bits_type,
            .sint32 => self.signed_type,
            .float32 => self.float_type,
        };
    }

    fn constant(self: *Builder, value_type: ValueType, bits: u32) Error!u32 {
        for (self.constants.items) |entry| {
            if (entry.value_type == value_type and entry.bits == bits) return entry.id;
        }
        const result = self.id();
        try self.emit(&self.declarations, 43, &.{ self.typeId(value_type), result, bits }); // OpConstant
        try self.constants.append(self.allocator, .{ .value_type = value_type, .bits = bits, .id = result });
        return result;
    }

    fn dynamicScalar(self: *Builder, specialization_index: usize) Error!u32 {
        const dynamic = self.dynamic_scalar_binding orelse return Error.InvalidStorageBinding;
        if (self.scalar_buffer == 0 or self.scalar_word_pointer_type == 0) return Error.InvalidStorageBinding;
        const word_index = std.math.add(u32, dynamic.value_base, @intCast(specialization_index)) catch
            return Error.InvalidStorageBinding;
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.scalar_word_pointer_type,
            pointer,
            self.scalar_buffer,
            try self.constant(.bits32, 0),
            try self.constant(.bits32, word_index),
        }); // OpAccessChain block member, dword
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, pointer }); // OpLoad
        return loaded;
    }

    fn registerIndex(op: operand.Operand) ?usize {
        return switch (op.kind) {
            .sgpr => if (op.reg < 128) @intCast(op.reg) else null,
            .vgpr => if (op.reg < 256) @intCast(128 + op.reg) else null,
            .vcc_lo => 106,
            .vcc_hi => 107,
            .exec_lo => 126,
            .exec_hi => 127,
            .m0 => 124,
            else => null,
        };
    }

    fn registerBits(self: *Builder, index: usize, default_bits: u32) Error!u32 {
        if (self.mutable_register_pointers[index] != 0) {
            const cached = self.mutable_register_values[index];
            if (cached != 0) return cached;
            const loaded = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, loaded, self.mutable_register_pointers[index] }); // OpLoad
            self.mutable_register_values[index] = loaded;
            return loaded;
        }
        const current = self.registers[index];
        if (current.id == 0) return self.constant(.bits32, default_bits);
        return self.convert(current, .bits32);
    }

    fn convert(self: *Builder, value: Value, expected: ValueType) Error!u32 {
        if (value.value_type == expected) return value.id;
        const converted = self.id();
        try self.emit(&self.body, 124, &.{ self.typeId(expected), converted, value.id }); // OpBitcast
        return converted;
    }

    fn rawSource(self: *Builder, op: operand.Operand) Error!u32 {
        return switch (op.kind) {
            .integer_inline_constant, .literal_constant, .float_inline_constant => self.constant(.bits32, op.value),
            .null => self.constant(.bits32, 0),
            // An untouched mask starts with all lanes enabled. VCC writes from
            // vector comparisons are kept in the scalar register slots so a
            // following CNDMASK or scalar mask operation observes the result.
            .exec_lo, .exec_hi, .vcc_lo, .vcc_hi => blk: {
                const index = registerIndex(op).?;
                break :blk try self.registerBits(index, 0xffff_ffff);
            },
            .ttmp,
            .flat_scratch_base_lo,
            .flat_scratch_base_hi,
            .shared_base,
            .shared_limit,
            .private_base,
            .private_limit,
            .lds_direct,
            .vcc_z,
            .exec_z,
            .scc,
            .pops_exiting_wave_id,
            => self.constant(.bits32, 0),
            .m0 => self.registerBits(124, 0),
            .sgpr, .vgpr => blk: {
                const index = registerIndex(op) orelse return Error.UndefinedRegister;
                if (self.mutable_register_pointers[index] != 0) {
                    break :blk try self.registerBits(index, 0);
                }
                const current = self.registers[index];
                if (current.id == 0) return Error.UndefinedRegister;
                break :blk try self.convert(current, .bits32);
            },
            // Partially decoded sources (NSA holes, unimplemented specials)
            // read as zero so a single unknown operand does not abort the whole
            // shader — wrong values are better than no draw during bring-up.
            .unknown => self.constant(.bits32, 0),
        };
    }

    fn source(self: *Builder, op: operand.Operand, expected: ValueType) Error!u32 {
        var raw = try self.rawSource(op);
        if (op.dpp and !op.dpp_fetch_inactive) {
            if (try self.laneEnabled()) |enabled| {
                const active = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, active, enabled, raw, try self.constant(.bits32, 0) });
                raw = active;
            }
        }
        if (dppNeedsLane(op)) {
            const scope = try self.constant(.bits32, 3); // Subgroup scope
            const host_lane = try self.subgroupLocalInvocationId();
            const column = try self.andBits(host_lane, 15);
            var in_bounds: ?u32 = null;
            if (!op.dpp8 and (op.dpp_row_mask != 15 or op.dpp_bank_mask != 15)) {
                const guest_lane = try self.currentLaneId();
                const row = try self.shiftRightBits(guest_lane, 4);
                const bank = try self.shiftRightBits(column, 2);
                const row_enabled = try self.isNonZero(try self.andBits(try self.shiftRightVariable(try self.constant(.bits32, op.dpp_row_mask), row), 1));
                const bank_enabled = try self.isNonZero(try self.andBits(try self.shiftRightVariable(try self.constant(.bits32, op.dpp_bank_mask), bank), 1));
                self.dpp_write_predicate = try self.logicalAndValue(row_enabled, bank_enabled);
            }
            var shuffled = self.id();
            if (op.dpp8) {
                const lane = host_lane;
                const lane_in_group = try self.andBits(lane, 7);
                const group_base = try self.andBits(lane, 0xffff_fff8);
                const selector_shift = try self.multiplyBits(
                    lane_in_group,
                    try self.constant(.bits32, 3),
                );
                const shifted_selectors = self.id();
                try self.emit(&self.body, 194, &.{
                    self.bits_type,
                    shifted_selectors,
                    try self.constant(.bits32, op.dpp8_selectors),
                    selector_shift,
                }); // OpShiftRightLogical
                const selector = try self.andBits(shifted_selectors, 7);
                const source_lane = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, source_lane, group_base, selector }); // OpBitwiseOr
                try self.emit(&self.body, 345, &.{ self.bits_type, shuffled, scope, raw, source_lane }); // OpGroupNonUniformShuffle
            } else if (self.stage == .fragment and self.fragment_quad_broadcasts and
                (op.dpp_ctrl == 0x00 or op.dpp_ctrl == 0x55 or op.dpp_ctrl == 0xaa or op.dpp_ctrl == 0xff))
            {
                // Unlike a generic subgroup shuffle, a quad operation includes
                // the helper invocations needed at primitive edges. Each of
                // these controls selects the same source for all four lanes,
                // so the required uniform QuadBroadcast index is constant.
                try self.emit(&self.body, 365, &.{ self.bits_type, shuffled, scope, raw, try self.constant(.bits32, op.dpp_ctrl & 3) });
            } else if (op.dpp_ctrl <= 0x0ff) { // quad_perm
                const lane = host_lane;
                const quad_lane = try self.andBits(lane, 3);
                const quad_base = try self.andBits(lane, 0xffff_fffc);
                const lane_shift = self.id();
                try self.emit(&self.body, 196, &.{
                    self.bits_type,
                    lane_shift,
                    quad_lane,
                    try self.constant(.bits32, 1),
                }); // OpShiftLeftLogical: quad_lane * 2
                const shifted_ctrl = self.id();
                try self.emit(&self.body, 194, &.{
                    self.bits_type,
                    shifted_ctrl,
                    try self.constant(.bits32, op.dpp_ctrl),
                    lane_shift,
                }); // OpShiftRightLogical
                const select = try self.andBits(shifted_ctrl, 3);
                const dest_lane = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, dest_lane, quad_base, select }); // OpBitwiseOr
                try self.emit(&self.body, 345, &.{ self.bits_type, shuffled, scope, raw, dest_lane }); // OpGroupNonUniformShuffle
            } else if (op.dpp_ctrl >= 0x101 and op.dpp_ctrl <= 0x10f) { // row_shl
                const delta = try self.constant(.bits32, op.dpp_ctrl - 0x100);
                const valid = self.id();
                try self.emit(&self.body, 176, &.{ self.bool_type, valid, column, try self.constant(.bits32, 16 - (op.dpp_ctrl - 0x100)) });
                in_bounds = valid;
                try self.emit(&self.body, 348, &.{ self.bits_type, shuffled, scope, raw, delta }); // source lane + delta
            } else if (op.dpp_ctrl >= 0x111 and op.dpp_ctrl <= 0x11f) { // row_shr
                const delta = try self.constant(.bits32, op.dpp_ctrl - 0x110);
                const valid = self.id();
                try self.emit(&self.body, 174, &.{ self.bool_type, valid, column, delta });
                in_bounds = valid;
                try self.emit(&self.body, 347, &.{ self.bits_type, shuffled, scope, raw, delta }); // source lane - delta
            } else if (op.dpp_ctrl >= 0x121 and op.dpp_ctrl <= 0x12f) { // row_ror
                const rotated = try self.andBits(try self.addBits(column, try self.constant(.bits32, 16 - (op.dpp_ctrl - 0x120))), 15);
                const source_lane = try self.addBits(try self.andBits(host_lane, 0xffff_fff0), rotated);
                try self.emit(&self.body, 345, &.{ self.bits_type, shuffled, scope, raw, source_lane });
            } else if (op.dpp_ctrl == 0x140) { // row_mirror
                const mask = try self.constant(.bits32, 15);
                try self.emit(&self.body, 346, &.{ self.bits_type, shuffled, scope, raw, mask }); // OpGroupNonUniformShuffleXor
            } else if (op.dpp_ctrl == 0x141) { // row_half_mirror
                const mask = try self.constant(.bits32, 7);
                try self.emit(&self.body, 346, &.{ self.bits_type, shuffled, scope, raw, mask }); // OpGroupNonUniformShuffleXor
            } else {
                shuffled = raw;
            }
            if (in_bounds) |valid| {
                const bounded = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, bounded, valid, shuffled, try self.constant(.bits32, 0) });
                shuffled = bounded;
                if (!op.dpp_bound_ctrl) self.dpp_write_predicate = if (self.dpp_write_predicate) |enabled|
                    try self.logicalAndValue(enabled, valid)
                else
                    valid;
            }
            raw = shuffled;
        }
        if (op.sdwa_sel != 6) {
            const width: u32 = if (op.sdwa_sel < 4) 8 else if (op.sdwa_sel < 6) 16 else return Error.UnsupportedOpcode;
            const shift: u32 = if (op.sdwa_sel < 4)
                @as(u32, op.sdwa_sel) * 8
            else
                @as(u32, op.sdwa_sel - 4) * 16;
            if (shift != 0) {
                const shifted = self.id();
                try self.emit(&self.body, 194, &.{ self.bits_type, shifted, raw, try self.constant(.bits32, shift) });
                raw = shifted;
            }
            const masked = self.id();
            const mask = if (width == 8) @as(u32, 0xff) else 0xffff;
            try self.emit(&self.body, 199, &.{ self.bits_type, masked, raw, try self.constant(.bits32, mask) });
            raw = masked;
            if (op.sdwa_sext) {
                const left = self.id();
                const amount = 32 - width;
                try self.emit(&self.body, 196, &.{ self.bits_type, left, raw, try self.constant(.bits32, amount) });
                const signed = try self.convert(.{ .id = left, .value_type = .bits32 }, .sint32);
                const extended = self.id();
                try self.emit(&self.body, 195, &.{ self.signed_type, extended, signed, try self.constant(.sint32, amount) });
                raw = try self.convert(.{ .id = extended, .value_type = .sint32 }, .bits32);
            }
        }
        if (op.absolute or op.negate) {
            if (expected == .float32) {
                if (op.absolute) {
                    const absolute = self.id();
                    try self.emit(&self.body, 199, &.{ self.bits_type, absolute, raw, try self.constant(.bits32, 0x7fff_ffff) });
                    raw = absolute;
                }
                if (op.negate) {
                    const negated = self.id();
                    try self.emit(&self.body, 198, &.{ self.bits_type, negated, raw, try self.constant(.bits32, 0x8000_0000) });
                    raw = negated;
                }
            } else {
                var signed_value = try self.convert(.{ .id = raw, .value_type = .bits32 }, .sint32);
                if (op.absolute) {
                    const absolute = self.id();
                    try self.emit(&self.body, 12, &.{ self.signed_type, absolute, self.ensureGlslStd450(), 5, signed_value }); // SAbs
                    signed_value = absolute;
                }
                if (op.negate) {
                    const negated = self.id();
                    try self.emit(&self.body, 126, &.{ self.signed_type, negated, signed_value }); // OpSNegate
                    signed_value = negated;
                }
                raw = try self.convert(.{ .id = signed_value, .value_type = .sint32 }, .bits32);
            }
        }
        return self.convert(.{ .id = raw, .value_type = .bits32 }, expected);
    }

    fn floatOutputModifiers(self: *Builder, op: operand.Operand, value: u32) Error!u32 {
        var result = value;
        if (op.omod != 0) {
            const mul_bits: u32 = if (op.omod == 1) 0x4000_0000 else if (op.omod == 2) 0x4080_0000 else 0x3f00_0000;
            const cst = try self.constant(.float32, mul_bits);
            const mul_res = self.id();
            try self.emit(&self.body, 133, &.{ self.float_type, mul_res, result, cst });
            result = mul_res;
        }
        if (op.clamp) {
            const glsl = self.ensureGlslStd450();
            const zero = try self.constant(.float32, 0);
            const one = try self.constant(.float32, 0x3f80_0000);
            const clamped = self.id();
            try self.emit(&self.body, 12, &.{ self.float_type, clamped, glsl, 43, result, zero, one });
            result = clamped;
        }
        return result;
    }

    fn destination(self: *Builder, op: operand.Operand, value: Value) Error!void {
        if (op.kind == .vgpr and !self.writing_lane) try self.invalidateLaneSpills(op.reg);
        var final_value = value;
        if (self.sampled_result_predicate) |valid| {
            const selected = self.id();
            try self.emit(&self.body, 169, &.{ self.typeId(value.value_type), selected, valid, value.id, try self.constant(value.value_type, 0) });
            final_value.id = selected;
        }
        if (op.omod != 0 or op.clamp) {
            if (value.value_type != .float32) return Error.UnsupportedOpcode;
            final_value.id = try self.floatOutputModifiers(op, final_value.id);
        }
        const index = registerIndex(op) orelse {
            // Writes to SCC/VCC/EXEC are tracked separately or ignored.
            if (op.kind == .vcc_lo or op.kind == .vcc_hi or
                op.kind == .exec_lo or op.kind == .exec_hi or op.kind == .m0 or
                op.kind == .ttmp)
            {
                return;
            }
            return Error.UnsupportedDestination;
        };
        var bits = try self.convert(final_value, .bits32);
        if (op.sdwa_sel != 6) {
            if (op.kind != .vgpr or op.sdwa_sel == 7) return Error.UnsupportedDestination;
            const width: u5 = if (op.sdwa_sel < 4) 8 else 16;
            const shift: u5 = if (op.sdwa_sel < 4)
                @intCast(@as(u32, op.sdwa_sel) * 8)
            else
                @intCast(@as(u32, op.sdwa_sel - 4) * 16);
            const low_mask = (@as(u32, 1) << width) - 1;
            bits = try self.andBits(bits, low_mask);
            if (op.sdwa_dst_unused == 1) bits = try self.signExtendBits(bits, width);
            if (shift != 0) {
                const shifted = self.id();
                try self.emit(&self.body, 196, &.{ self.bits_type, shifted, bits, try self.constant(.bits32, shift) });
                bits = shifted;
            }
            switch (op.sdwa_dst_unused) {
                0, 1 => {}, // zero padding, or sign extension above the selected field
                2 => {
                    const kept = try self.andBits(try self.registerBits(index, 0), ~(low_mask << shift));
                    const combined = self.id();
                    try self.emit(&self.body, 197, &.{ self.bits_type, combined, bits, kept });
                    bits = combined;
                },
                else => return Error.UnsupportedDestination,
            }
        }
        if (op.kind == .vgpr and !self.writing_lane) {
            if (self.dpp_write_predicate) |enabled| {
                const previous = try self.registerBits(index, 0);
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, enabled, bits, previous });
                bits = selected;
            }
            if (self.unobserved_vector_destination != op.reg or self.dispatch_active != null) if (try self.laneEnabled()) |enabled| {
                const previous = try self.registerBits(index, 0);
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, enabled, bits, previous });
                bits = selected;
            };
        }
        // Ordinary VGPR writes already include dispatch_active in laneEnabled.
        // Scalar writes and WRITELANE bypass EXEC and still need the separate
        // scheduler guard to preserve an idle guest wave's registers.
        if (op.kind != .vgpr or self.writing_lane) {
            if (self.dispatch_active) |active| {
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, active, bits, try self.registerBits(index, 0) });
                bits = selected;
            }
        }
        self.registers[index] = .{
            .id = bits,
            .value_type = .bits32,
        };
        if (self.mutable_register_pointers[index] != 0) {
            try self.emit(&self.body, 62, &.{ self.mutable_register_pointers[index], bits }); // OpStore
            self.mutable_register_values[index] = bits;
        }
        if (index == 126 or index == 127) {
            const low = try self.registerBits(126, 0xffff_ffff);
            const high = try self.registerBits(127, 0xffff_ffff);
            self.exec_mask = .{ low, high };
            self.exec_mask_is_lane_predicate = false;
            self.exec_mask_lane_predicate_condition = 0;
            self.lane_predicate_mask = null;
            self.lane_predicate = 0;
        }
    }

    fn relativeRegisterMask(self: *Builder, inst: instruction.Instruction, base: u32, destination_relative: bool) [256]bool {
        var mask: [256]bool = @splat(false);
        if (base >= 256) return mask;
        if (relative_moves.find(self.relative_move_bounds, inst.pc)) |values| {
            for (values.data[0..values.len]) |m0| {
                const delta = relative_moves.offset(inst.opcode, m0, destination_relative);
                if (delta < 256 - base) mask[base + delta] = true;
            }
        } else @memset(mask[base..], true);
        return mask;
    }

    fn relativeVectorMove(self: *Builder, inst: instruction.Instruction) Error!void {
        const m0 = try self.registerBits(124, 0);
        var source_offset = m0;
        var destination_offset = m0;
        if (inst.opcode == .v_movrelsd_2_b32) {
            source_offset = try self.andBits(m0, 0x3ff);
            const high = self.id();
            try self.emit(&self.body, 194, &.{ self.bits_type, high, m0, try self.constant(.bits32, 16) });
            destination_offset = try self.andBits(high, 0x3ff);
        }
        // Snapshot the selected source before any destination is changed.
        // Constant-register selects keep bounded indexing in host registers.
        var selected_source: u32 = undefined;
        if (relative_moves.sourceRelative(inst.opcode)) {
            if (inst.src0.kind != .vgpr or inst.src0.reg >= 256 or inst.src0.dpp or
                inst.src0.sdwa_sel != 6 or inst.src0.negate or inst.src0.absolute)
                return Error.UnsupportedOpcode;
            selected_source = try self.constant(.bits32, 0);
            const mask = self.relativeRegisterMask(inst, inst.src0.reg, false);
            for (mask, 0..) |possible, reg| {
                if (!possible) continue;
                const matches = self.id();
                try self.emit(&self.body, 170, &.{ self.bool_type, matches, source_offset, try self.constant(.bits32, @intCast(reg - inst.src0.reg)) });
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, matches, try self.registerBits(128 + reg, 0), selected_source });
                selected_source = selected;
            }
        } else selected_source = try self.source(inst.src0, .bits32);
        if (!relative_moves.destinationRelative(inst.opcode)) {
            try self.destination(inst.dst, .{ .id = selected_source, .value_type = .bits32 });
            return;
        }
        if (inst.dst.kind != .vgpr or inst.dst.reg >= 256) return Error.UnsupportedDestination;
        const mask = self.relativeRegisterMask(inst, inst.dst.reg, true);
        for (mask, 0..) |possible, reg| {
            if (!possible) continue;
            const matches = self.id();
            try self.emit(&self.body, 170, &.{ self.bool_type, matches, destination_offset, try self.constant(.bits32, @intCast(reg - inst.dst.reg)) });
            const selected = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, selected, matches, selected_source, try self.registerBits(128 + reg, 0) });
            var dst = inst.dst;
            dst.reg = @intCast(reg);
            // destination() retains EXEC and invalidates this register's lane
            // spills. A relative destination never uses the explicit-only
            // inactive-value optimization.
            try self.destination(dst, .{ .id = selected, .value_type = .bits32 });
        }
    }

    fn unary(self: *Builder, inst: instruction.Instruction, opcode: u16, value_type: ValueType) Error!void {
        const source_id = try self.source(inst.src0, value_type);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.typeId(value_type), result, source_id });
        try self.destination(inst.dst, .{ .id = result, .value_type = value_type });
    }

    fn glslFloatUnary(self: *Builder, inst: instruction.Instruction, opcode: u32) Error!void {
        const source_id = try self.source(inst.src0, .float32);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ // OpExtInst
            self.float_type,
            result,
            self.ensureGlslStd450(),
            opcode,
            source_id,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn trigonometric(self: *Builder, inst: instruction.Instruction, cosine: bool) Error!void {
        // RDNA SIN/COS consume turns; GLSL consumes radians. Reduce before
        // multiplying so large finite turns cannot overflow to infinity.
        const source_id = try self.source(inst.src0, .float32);
        const turns = self.id();
        try self.emit(&self.body, 140, &.{ self.float_type, turns, source_id, try self.constant(.float32, @bitCast(@as(f32, 1))) }); // OpFRem
        const radians = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, radians, turns, try self.constant(.float32, @bitCast(@as(f32, 2 * std.math.pi))) });
        const evaluated = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, evaluated, self.ensureGlslStd450(), if (cosine) @as(u32, 14) else 13, radians });
        const magnitude = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, magnitude, self.ensureGlslStd450(), 4, turns }); // FAbs
        var result = evaluated;
        // Exact quarter turns matter when a shader subsequently reciprocates
        // cosine. Preserve signed zero for sine at the origin as well.
        const axes = if (cosine) [_]f32{ 0, 0.25, 0.5, 0.75 } else [_]f32{ 0, 0.5, 0.25, 0.75 };
        for (axes) |axis| {
            const matches = self.id();
            try self.emit(&self.body, 180, &.{ self.bool_type, matches, magnitude, try self.constant(.float32, @bitCast(axis)) }); // FOrdEqual
            const axis_value = if (cosine)
                try self.constant(.float32, @bitCast(@as(f32, if (axis == 0) 1 else if (axis == 0.5) -1 else 0)))
            else blk: {
                const turn_bits = try self.convert(.{ .id = turns, .value_type = .float32 }, .bits32);
                const sign = try self.andBits(turn_bits, 0x8000_0000);
                const absolute_bits: u32 = if (axis == 0 or axis == 0.5) 0 else @bitCast(@as(f32, if (axis == 0.25) 1 else -1));
                const signed_bits = self.id();
                try self.emit(&self.body, 198, &.{ self.bits_type, signed_bits, sign, try self.constant(.bits32, absolute_bits) });
                break :blk try self.convert(.{ .id = signed_bits, .value_type = .bits32 }, .float32);
            };
            const exact_value = if (!cosine and axis == 0) blk: {
                const at_origin = self.id();
                try self.emit(&self.body, 180, &.{ self.bool_type, at_origin, source_id, try self.constant(.float32, 0) });
                const origin_value = self.id();
                try self.emit(&self.body, 169, &.{ self.float_type, origin_value, at_origin, source_id, try self.constant(.float32, 0) });
                break :blk origin_value;
            } else axis_value;
            const selected = self.id();
            try self.emit(&self.body, 169, &.{ self.float_type, selected, matches, exact_value, result });
            result = selected;
        }
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn glslBinary(self: *Builder, inst: instruction.Instruction, opcode: u32, value_type: ValueType) Error!void {
        const a = try self.source(inst.src0, value_type);
        const b = try self.source(inst.src1, value_type);
        const result = try self.glslBinaryValue(opcode, value_type, a, b);
        try self.destination(inst.dst, .{ .id = result, .value_type = value_type });
    }

    fn scalarMinMax(
        self: *Builder,
        inst: instruction.Instruction,
        extended_opcode: u32,
        value_type: ValueType,
        compare_opcode: u16,
    ) Error!void {
        const a = try self.source(inst.src0, value_type);
        const b = try self.source(inst.src1, value_type);
        const result = try self.glslBinaryValue(extended_opcode, value_type, a, b);
        try self.destination(inst.dst, .{ .id = result, .value_type = value_type });
        self.scc = self.id();
        // GCN scalar MIN/MAX sets SCC when src0 wins the strict comparison.
        try self.emit(&self.body, compare_opcode, &.{ self.bool_type, self.scc, a, b });
    }

    fn glslBinaryValue(self: *Builder, opcode: u32, value_type: ValueType, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 12, &.{ // OpExtInst
            self.typeId(value_type),
            result,
            self.ensureGlslStd450(),
            opcode,
            a,
            b,
        });
        return result;
    }

    fn minMax3Float(self: *Builder, inst: instruction.Instruction, opcode: isa.Opcode) Error!void {
        const a = try self.source(inst.src0, .float32);
        const b = try self.source(inst.src1, .float32);
        const c = try self.source(inst.src2, .float32);
        const result = switch (opcode) {
            .v_min3_f32 => try self.glslBinaryValue(37, .float32, try self.glslBinaryValue(37, .float32, a, b), c),
            .v_max3_f32 => try self.glslBinaryValue(40, .float32, try self.glslBinaryValue(40, .float32, a, b), c),
            .v_med3_f32 => blk: {
                const low = try self.glslBinaryValue(37, .float32, a, b);
                const high = try self.glslBinaryValue(40, .float32, a, b);
                const upper_low = try self.glslBinaryValue(37, .float32, high, c);
                break :blk try self.glslBinaryValue(40, .float32, low, upper_low);
            },
            else => unreachable,
        };
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn floatNegateValue(self: *Builder, value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 127, &.{ self.float_type, result, value }); // OpFNegate
        return result;
    }

    fn floatMultiplyValue(self: *Builder, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, result, a, b }); // OpFMul
        return result;
    }

    fn floatCompareValue(self: *Builder, opcode: u16, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, result, a, b });
        return result;
    }

    fn logicalAndValue(self: *Builder, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, result, a, b }); // OpLogicalAnd
        return result;
    }

    fn selectFloatValue(self: *Builder, condition: u32, true_value: u32, false_value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.float_type,
            result,
            condition,
            true_value,
            false_value,
        });
        return result;
    }

    fn cubeFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const x = try self.source(inst.src0, .float32);
        const y = try self.source(inst.src1, .float32);
        const z = try self.source(inst.src2, .float32);
        const glsl = self.ensureGlslStd450();

        const ax = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, ax, glsl, 4, x }); // FAbs
        const ay = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, ay, glsl, 4, y });
        const az = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, az, glsl, 4, z });

        const z_ge_x = try self.floatCompareValue(190, az, ax); // OpFOrdGreaterThanEqual
        const z_ge_y = try self.floatCompareValue(190, az, ay);
        const z_face = try self.logicalAndValue(z_ge_x, z_ge_y);
        const y_face = try self.floatCompareValue(190, ay, ax);
        const zero = try self.constant(.float32, 0);
        const x_neg = try self.floatCompareValue(184, x, zero); // OpFOrdLessThan
        const y_neg = try self.floatCompareValue(184, y, zero);
        const z_neg = try self.floatCompareValue(184, z, zero);

        const result = switch (inst.opcode) {
            .v_cubeid_f32 => blk: {
                const one = try self.constant(.float32, @bitCast(@as(f32, 1.0)));
                const two = try self.constant(.float32, @bitCast(@as(f32, 2.0)));
                const three = try self.constant(.float32, @bitCast(@as(f32, 3.0)));
                const four = try self.constant(.float32, @bitCast(@as(f32, 4.0)));
                const five = try self.constant(.float32, @bitCast(@as(f32, 5.0)));
                const x_id = try self.selectFloatValue(x_neg, one, zero);
                const y_id = try self.selectFloatValue(y_neg, three, two);
                const z_id = try self.selectFloatValue(z_neg, five, four);
                const xy_id = try self.selectFloatValue(y_face, y_id, x_id);
                break :blk try self.selectFloatValue(z_face, z_id, xy_id);
            },
            .v_cubesc_f32 => blk: {
                const neg_z = try self.floatNegateValue(z);
                const neg_x = try self.floatNegateValue(x);
                const x_sc = try self.selectFloatValue(x_neg, z, neg_z);
                const z_sc = try self.selectFloatValue(z_neg, neg_x, x);
                const xy_sc = try self.selectFloatValue(y_face, x, x_sc);
                break :blk try self.selectFloatValue(z_face, z_sc, xy_sc);
            },
            .v_cubetc_f32 => blk: {
                const neg_z = try self.floatNegateValue(z);
                const neg_y = try self.floatNegateValue(y);
                const y_tc = try self.selectFloatValue(y_neg, neg_z, z);
                const xy_tc = try self.selectFloatValue(y_face, y_tc, neg_y);
                break :blk try self.selectFloatValue(z_face, neg_y, xy_tc);
            },
            .v_cubema_f32 => blk: {
                const two = try self.constant(.float32, @bitCast(@as(f32, 2.0)));
                const x_ma = try self.floatMultiplyValue(x, two);
                const y_ma = try self.floatMultiplyValue(y, two);
                const z_ma = try self.floatMultiplyValue(z, two);
                const xy_ma = try self.selectFloatValue(y_face, y_ma, x_ma);
                break :blk try self.selectFloatValue(z_face, z_ma, xy_ma);
            },
            else => unreachable,
        };
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn reciprocalFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const divisor = try self.source(inst.src0, .float32);
        const result = self.id();
        try self.emit(&self.body, 136, &.{ // OpFDiv
            self.float_type,
            result,
            try self.constant(.float32, @bitCast(@as(f32, 1.0))),
            divisor,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn ldexpFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const exponent = try self.source(inst.src1, .sint32);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ // GLSL.std.450 Ldexp
            self.float_type,
            result,
            self.ensureGlslStd450(),
            53,
            value,
            exponent,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn binary(self: *Builder, inst: instruction.Instruction, opcode: u16, value_type: ValueType, reverse: bool) Error!void {
        const a = try self.source(if (reverse) inst.src1 else inst.src0, value_type);
        const b = try self.source(if (reverse) inst.src0 else inst.src1, value_type);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.typeId(value_type), result, a, b });
        try self.destination(inst.dst, .{ .id = result, .value_type = value_type });
    }

    fn scalarAddUnsigned(self: *Builder, inst: instruction.Instruction, with_carry: bool) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const partial = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, partial, a, b }); // OpIAdd
        const partial_carry = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, partial_carry, partial, a }); // OpULessThan

        var result = partial;
        var carry = partial_carry;
        if (with_carry) {
            const carry_condition = if (self.arithmetic_carry != 0) self.arithmetic_carry else blk: {
                const zero = try self.constant(.bits32, 0);
                const false_value = self.id();
                try self.emit(&self.body, 171, &.{ self.bool_type, false_value, zero, zero }); // false
                break :blk false_value;
            };
            const carry_bits = self.id();
            try self.emit(&self.body, 169, &.{ // OpSelect
                self.bits_type,
                carry_bits,
                carry_condition,
                try self.constant(.bits32, 1),
                try self.constant(.bits32, 0),
            });
            result = self.id();
            try self.emit(&self.body, 128, &.{ self.bits_type, result, partial, carry_bits });
            const carry_overflow = self.id();
            try self.emit(&self.body, 176, &.{ self.bool_type, carry_overflow, result, partial });
            carry = self.id();
            try self.emit(&self.body, 166, &.{ self.bool_type, carry, partial_carry, carry_overflow }); // OpLogicalOr
        }
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        self.arithmetic_carry = carry;
        if (with_carry) self.scc = carry;
    }

    fn scalarSubUnsigned(self: *Builder, inst: instruction.Instruction, with_borrow: bool) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const partial = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, partial, a, b }); // OpISub
        const partial_borrow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, partial_borrow, a, b }); // OpULessThan

        var result = partial;
        var borrow = partial_borrow;
        if (with_borrow) {
            const borrow_condition = if (self.arithmetic_carry != 0) self.arithmetic_carry else blk: {
                const zero = try self.constant(.bits32, 0);
                const false_value = self.id();
                try self.emit(&self.body, 171, &.{ self.bool_type, false_value, zero, zero }); // false
                break :blk false_value;
            };
            const borrow_bits = self.id();
            try self.emit(&self.body, 169, &.{
                self.bits_type,
                borrow_bits,
                borrow_condition,
                try self.constant(.bits32, 1),
                try self.constant(.bits32, 0),
            }); // OpSelect
            result = self.id();
            try self.emit(&self.body, 130, &.{ self.bits_type, result, partial, borrow_bits });
            const borrow_underflow = self.id();
            try self.emit(&self.body, 176, &.{ self.bool_type, borrow_underflow, partial, borrow_bits });
            borrow = self.id();
            try self.emit(&self.body, 166, &.{ self.bool_type, borrow, partial_borrow, borrow_underflow }); // OpLogicalOr
        }
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        self.arithmetic_carry = borrow;
        self.scc = borrow;
    }

    fn vectorAddCarry(self: *Builder, inst: instruction.Instruction) Error!void {
        var first = inst.src0;
        var second = inst.src1;
        // VOP3 integer ADDC reuses modifier bits for its scalar carry/output
        // encoding. They are not integer abs/neg modifiers.
        first.absolute = false;
        first.negate = false;
        second.absolute = false;
        second.negate = false;
        const a = try self.source(first, .bits32);
        const b = try self.source(second, .bits32);
        const carry_operand: operand.Operand = if (inst.src2.kind == .unknown) .{ .kind = .vcc_lo } else inst.src2;
        const carry_source = if (self.wave64_workgroup) try self.waveMaskBit(carry_operand) else try self.source(carry_operand, .bits32);
        const carry = try self.andBits(carry_source, 1);
        const partial = try self.addBits(a, b);
        const partial_carry = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, partial_carry, partial, a }); // OpULessThan
        const result = try self.addBits(partial, carry);
        const carry_overflow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, carry_overflow, result, partial });
        const carry_out = self.id();
        try self.emit(&self.body, 166, &.{ self.bool_type, carry_out, partial_carry, carry_overflow }); // OpLogicalOr
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        var carry_inst = inst;
        carry_inst.dst = inst.dst2;
        try self.vectorConditionDestination(carry_inst, carry_out);
    }

    fn vectorCarryOut(self: *Builder, inst: instruction.Instruction, subtract: bool, reverse: bool) Error!void {
        const a = try self.source(if (reverse) inst.src1 else inst.src0, .bits32);
        const b = try self.source(if (reverse) inst.src0 else inst.src1, .bits32);
        const result = self.id();
        try self.emit(&self.body, if (subtract) 130 else 128, &.{ self.bits_type, result, a, b });
        const carry = self.id();
        // Subtraction exports an unsigned borrow. Addition exports overflow,
        // even when its VGPR destination overlaps either source operand.
        try self.emit(&self.body, 176, &.{ self.bool_type, carry, if (subtract) a else result, if (subtract) b else a });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        var carry_inst = inst;
        carry_inst.dst = inst.dst2;
        try self.vectorConditionDestination(carry_inst, carry);
    }

    fn multiply24(self: *Builder, inst: instruction.Instruction, signed: bool) Error!void {
        var a = try self.source(inst.src0, if (signed) .sint32 else .bits32);
        var b = try self.source(inst.src1, if (signed) .sint32 else .bits32);
        if (signed) {
            const shift = try self.constant(.bits32, 8);
            const a_shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.signed_type, a_shifted, a, shift }); // OpShiftLeftLogical
            a = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, a, a_shifted, shift }); // OpShiftRightArithmetic
            const b_shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.signed_type, b_shifted, b, shift });
            b = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, b, b_shifted, shift });
        } else {
            const mask = try self.constant(.bits32, 0x00ff_ffff);
            const masked_a = self.id();
            try self.emit(&self.body, 199, &.{ self.bits_type, masked_a, a, mask }); // OpBitwiseAnd
            a = masked_a;
            const masked_b = self.id();
            try self.emit(&self.body, 199, &.{ self.bits_type, masked_b, b, mask });
            b = masked_b;
        }
        const result = self.id();
        const result_type: ValueType = if (signed) .sint32 else .bits32;
        try self.emit(&self.body, 132, &.{ self.typeId(result_type), result, a, b }); // OpIMul
        try self.destination(inst.dst, .{ .id = result, .value_type = result_type });
    }

    fn comparison(self: *Builder, inst: instruction.Instruction, opcode: u16, value_type: ValueType) Error!void {
        const a = try self.source(inst.src0, value_type);
        const b = try self.source(inst.src1, value_type);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, result, a, b });
        self.scc = result;
    }

    fn scalarBitCompare(self: *Builder, inst: instruction.Instruction, expected_set: bool) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const bit_index = try self.andBits(try self.source(inst.src1, .bits32), 31);
        const shifted = try self.shiftRightVariable(value, bit_index);
        const bit = try self.andBits(shifted, 1);
        self.scc = self.id();
        try self.emit(&self.body, if (expected_set) 171 else 170, &.{
            self.bool_type,
            self.scc,
            bit,
            try self.constant(.bits32, 0),
        }); // OpINotEqual / OpIEqual
    }

    fn vectorConditionDestination(self: *Builder, inst: instruction.Instruction, condition: u32) Error!void {
        var active_condition = condition;
        if (try self.laneEnabled()) |enabled| {
            active_condition = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, active_condition, enabled, condition }); // OpLogicalAnd
        }
        if (self.wave64_workgroup) {
            if (std.mem.indexOfScalar(u32, self.local_vcc_pcs, inst.pc) != null) {
                // Only this invocation's bit is observable before the next
                // complete VCC overwrite. Preserve its normal bit position so
                // CNDMASK needs no special representation or consumer path.
                const lane = try self.currentLaneId();
                const bit = self.id();
                try self.emit(&self.body, 196, &.{ self.bits_type, bit, try self.constant(.bits32, 1), try self.andBits(lane, 31) });
                const zero = try self.constant(.bits32, 0);
                const value = try self.bvhSelect(self.bits_type, active_condition, bit, zero);
                const high = try self.isNonZero(try self.shiftRightBits(lane, 5));
                if (self.wave32) {
                    try self.destination(inst.dst, .{ .id = value, .value_type = .bits32 });
                    return;
                }
                try self.destinationPair(inst.dst, .{
                    try self.bvhSelect(self.bits_type, high, zero, value),
                    try self.bvhSelect(self.bits_type, high, value, zero),
                });
                return;
            }
            const ballot = try self.waveBallot(active_condition);
            if (self.wave32) {
                // VALU mask writes in wave32 must preserve the adjacent SGPR.
                try self.destination(inst.dst, .{ .id = ballot[0], .value_type = .bits32 });
            } else try self.destinationPair(inst.dst, ballot);
            return;
        }
        const mask = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.bits_type,
            mask,
            active_condition,
            try self.constant(.bits32, 0xffff_ffff),
            try self.constant(.bits32, 0),
        });
        // The per-invocation representation still occupies a scalar pair.
        // Saved EXEC and 64-bit mask arithmetic must not read a stale high
        // word, particularly for lanes 32..63 in larger workgroups.
        if (self.wave32) {
            try self.destination(inst.dst, .{ .id = mask, .value_type = .bits32 });
        } else {
            try self.destinationPair(inst.dst, .{ mask, mask });
        }
        if (inst.dst.kind == .exec_lo) {
            self.exec_mask_is_lane_predicate = true;
            self.exec_mask_lane_predicate_condition = 0;
            self.lane_predicate_mask = null;
            self.lane_predicate = 0;
        }
    }

    fn vectorComparison(self: *Builder, inst: instruction.Instruction, opcode: u16, value_type: ValueType) Error!void {
        const a = try self.source(inst.src0, value_type);
        const b = try self.source(inst.src1, value_type);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, result, a, b });
        try self.vectorConditionDestination(inst, result);
    }

    fn vectorComparisonF16(self: *Builder, inst: instruction.Instruction, opcode: u16) Error!void {
        const a = try self.sourceF16(inst.src0);
        const b = try self.sourceF16(inst.src1);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, result, a, b });
        try self.vectorConditionDestination(inst, result);
    }

    fn vectorComparisonI16(self: *Builder, inst: instruction.Instruction, opcode: u16, signed: bool) Error!void {
        const mask = try self.constant(.bits32, 0xffff);
        const a_bits = try self.andBits(try self.source(inst.src0, .bits32), 0xffff);
        const b_bits = try self.andBits(try self.source(inst.src1, .bits32), 0xffff);
        const a = if (signed) try self.signExtend16(a_bits) else a_bits;
        const b = if (signed) try self.signExtend16(b_bits) else b_bits;
        _ = mask;
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, result, a, b });
        try self.vectorConditionDestination(inst, result);
    }

    fn signExtend16(self: *Builder, value: u32) Error!u32 {
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, value, try self.constant(.bits32, 16) });
        const as_signed = try self.convert(.{ .id = shifted, .value_type = .bits32 }, .sint32);
        const extended = self.id();
        try self.emit(&self.body, 195, &.{ self.signed_type, extended, as_signed, try self.constant(.sint32, 16) });
        return extended;
    }

    fn vectorConstantComparison(self: *Builder, inst: instruction.Instruction, truth: bool) Error!void {
        const zero = try self.constant(.bits32, 0);
        const result = self.id();
        try self.emit(&self.body, if (truth) 170 else 171, &.{ self.bool_type, result, zero, zero });
        try self.vectorConditionDestination(inst, result);
    }

    fn vectorOrderedComparison(self: *Builder, inst: instruction.Instruction, unordered: bool) Error!void {
        const a = try self.source(inst.src0, .float32);
        const b = try self.source(inst.src1, .float32);
        const a_ordered = self.id();
        try self.emit(&self.body, 180, &.{ self.bool_type, a_ordered, a, a }); // OpFOrdEqual
        const b_ordered = self.id();
        try self.emit(&self.body, 180, &.{ self.bool_type, b_ordered, b, b });
        const both_ordered = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, both_ordered, a_ordered, b_ordered }); // OpLogicalAnd
        if (!unordered) return self.vectorConditionDestination(inst, both_ordered);
        const any_unordered = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, any_unordered, both_ordered }); // OpLogicalNot
        try self.vectorConditionDestination(inst, any_unordered);
    }

    fn mov64(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourcePair(inst.src0);
        try self.destinationPair(inst.dst, value);
    }

    fn sourcePair(self: *Builder, op: operand.Operand) Error![2]u32 {
        const low = try self.source(op, .bits32);
        const high = switch (op.kind) {
            .sgpr, .vgpr, .vcc_lo, .exec_lo => try self.source(try consecutiveRegister(op, 1), .bits32),
            else => blk: {
                // Scalar constants in a 64-bit ALU instruction are sign
                // extended to the high dword.
                const extended = self.id();
                try self.emit(&self.body, 195, &.{
                    self.bits_type,
                    extended,
                    low,
                    try self.constant(.bits32, 31),
                }); // OpShiftRightArithmetic
                break :blk extended;
            },
        };
        return .{ low, high };
    }

    fn destinationPair(self: *Builder, op: operand.Operand, value: [2]u32) Error!void {
        try self.destination(op, .{ .id = value[0], .value_type = .bits32 });
        try self.destination(try consecutiveRegister(op, 1), .{ .id = value[1], .value_type = .bits32 });
    }

    fn updateSccFromPair(self: *Builder, value: [2]u32) Error!void {
        const zero = try self.constant(.bits32, 0);
        const low_nonzero = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, low_nonzero, value[0], zero }); // OpINotEqual
        const high_nonzero = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, high_nonzero, value[1], zero });
        self.scc = self.id();
        try self.emit(&self.body, 166, &.{ self.bool_type, self.scc, low_nonzero, high_nonzero }); // OpLogicalOr
    }

    fn bitwise64(self: *Builder, inst: instruction.Instruction, opcode: isa.Opcode) Error!void {
        const a = try self.sourcePair(inst.src0);
        const b = try self.sourcePair(inst.src1);
        var result: [2]u32 = undefined;
        for (0..2) |index| {
            var right = b[index];
            if (opcode == .s_andn2_b64 or opcode == .s_orn2_b64) {
                const inverted = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, inverted, right }); // OpNot
                right = inverted;
            }
            const binary_opcode: u16 = switch (opcode) {
                .s_and_b64, .s_andn2_b64, .s_nand_b64 => 199,
                .s_or_b64, .s_orn2_b64, .s_nor_b64 => 197,
                .s_xor_b64, .s_xnor_b64 => 198,
                else => unreachable,
            };
            const combined = self.id();
            try self.emit(&self.body, binary_opcode, &.{ self.bits_type, combined, a[index], right });
            if (opcode == .s_nand_b64 or opcode == .s_nor_b64 or opcode == .s_xnor_b64) {
                result[index] = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, result[index], combined });
            } else {
                result[index] = combined;
            }
        }
        try self.destinationPair(inst.dst, result);
        try self.updateSccFromPair(result);
    }

    /// Saves the current wave mask and intersects EXEC with a lane predicate.
    /// A Vulkan fragment invocation represents one RDNA lane, so the low mask
    /// word produced by V_CMP becomes that invocation's structured-branch
    /// condition. Keeping both halves also preserves the guest SGPR snapshot
    /// used by the later `s_mov_b64 exec, saved` reconvergence sequence.
    const SaveExecMode = enum { and_mask, or_not, not_and };

    fn combineExecWord(self: *Builder, mode: SaveExecMode, previous: u32, predicate: u32) Error!u32 {
        return switch (mode) {
            .and_mask => blk: {
                const result = self.id();
                try self.emit(&self.body, 199, &.{ self.bits_type, result, previous, predicate });
                break :blk result;
            },
            .or_not => blk: {
                const inverted = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, inverted, previous });
                const result = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, result, predicate, inverted });
                break :blk result;
            },
            .not_and => blk: {
                const inverted = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, inverted, predicate });
                const result = self.id();
                try self.emit(&self.body, 199, &.{ self.bits_type, result, inverted, previous });
                break :blk result;
            },
        };
    }

    fn saveExec(self: *Builder, inst: instruction.Instruction, mode: SaveExecMode) Error!void {
        const source_is_lane_predicate = !self.wave64_workgroup and (inst.src0.kind == .vcc_lo or
            (inst.src0.kind == .exec_lo and self.exec_mask_is_lane_predicate));
        const previous = try self.sourcePair(.{ .kind = .exec_lo });
        const predicate = try self.sourcePair(inst.src0);
        const active = [2]u32{
            try self.combineExecWord(mode, previous[0], predicate[0]),
            try self.combineExecWord(mode, previous[1], predicate[1]),
        };
        try self.destinationPair(inst.dst, previous);
        try self.destinationPair(.{ .kind = .exec_lo }, active);
        self.exec_mask = active;
        self.exec_mask_is_lane_predicate = source_is_lane_predicate;
        self.exec_mask_lane_predicate_condition = 0;
        try self.updateSccFromPair(active);
    }

    fn saveExec32(self: *Builder, inst: instruction.Instruction, mode: SaveExecMode) Error!void {
        const source_is_lane_predicate = !self.wave64_workgroup and (inst.src0.kind == .vcc_lo or
            (inst.src0.kind == .exec_lo and self.exec_mask_is_lane_predicate));
        const previous = try self.source(.{ .kind = .exec_lo }, .bits32);
        const predicate = try self.source(inst.src0, .bits32);
        const active = try self.combineExecWord(mode, previous, predicate);
        try self.destination(inst.dst, .{ .id = previous, .value_type = .bits32 });
        try self.destination(.{ .kind = .exec_lo }, .{ .id = active, .value_type = .bits32 });
        const high = if (self.exec_mask) |mask| mask[1] else try self.constant(.bits32, 0);
        self.exec_mask = .{ active, high };
        self.exec_mask_is_lane_predicate = source_is_lane_predicate;
        self.exec_mask_lane_predicate_condition = 0;
        try self.updateSccFromPair(.{ active, try self.constant(.bits32, 0) });
    }

    fn bitwise32(self: *Builder, inst: instruction.Instruction, opcode: isa.Opcode) Error!void {
        const a = try self.source(inst.src0, .bits32);
        var right = try self.source(inst.src1, .bits32);
        if (opcode == .s_andn2_b32 or opcode == .s_orn2_b32) {
            const inverted = self.id();
            try self.emit(&self.body, 200, &.{ self.bits_type, inverted, right });
            right = inverted;
        }
        const spirv_op: u16 = switch (opcode) {
            .s_and_b32, .s_andn2_b32, .s_nand_b32 => 199,
            .s_or_b32, .s_orn2_b32, .s_nor_b32 => 197,
            .s_xor_b32, .s_xnor_b32 => 198,
            else => unreachable,
        };
        const combined = self.id();
        try self.emit(&self.body, spirv_op, &.{ self.bits_type, combined, a, right });
        const result = if (opcode == .s_nand_b32 or opcode == .s_nor_b32 or opcode == .s_xnor_b32) blk: {
            const inverted = self.id();
            try self.emit(&self.body, 200, &.{ self.bits_type, inverted, combined });
            break :blk inverted;
        } else combined;
        try self.scalarLogicalResult32(inst.dst, result);
    }

    fn scalarLogicalResult32(self: *Builder, dst: operand.Operand, result: u32) Error!void {
        // SALU Boolean operations write SCC even when SDST is NULL. Vector
        // Boolean operations, MOV and BREV must preserve the preceding flag.
        if (dst.kind != .null) try self.destination(dst, .{ .id = result, .value_type = .bits32 });
        self.scc = try self.isNonZero(result);
    }

    fn not32(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const result = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, result, value }); // OpNot
        try self.scalarLogicalResult32(inst.dst, result);
    }

    fn packHalves(self: *Builder, inst: instruction.Instruction, src0_high: bool, src1_high: bool) Error!void {
        var low = try self.source(inst.src0, .bits32);
        var high = try self.source(inst.src1, .bits32);
        if (src0_high) low = try self.shiftRightBits(low, 16);
        if (!src1_high) high = try self.andBits(high, 0xffff);
        low = try self.andBits(low, 0xffff);
        if (!src1_high) {
            const shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted, high, try self.constant(.bits32, 16) });
            high = shifted;
        } else {
            high = try self.andBits(high, 0xffff_0000);
        }
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, low, high });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn absSigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .sint32);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ self.signed_type, result, self.ensureGlslStd450(), 5, value });
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    fn scalarBitfieldExtractSigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .sint32);
        const field = try self.source(inst.src1, .bits32);
        const offset_bits = try self.andBits(field, 31);
        const shifted_field = self.id();
        try self.emit(&self.body, 194, &.{
            self.bits_type,
            shifted_field,
            field,
            try self.constant(.bits32, 16),
        }); // OpShiftRightLogical
        const width_bits = try self.andBits(shifted_field, 0x7f);
        const offset = try self.convert(.{ .id = offset_bits, .value_type = .bits32 }, .sint32);
        const width = try self.convert(.{ .id = width_bits, .value_type = .bits32 }, .sint32);
        const result = self.id();
        try self.emit(&self.body, 202, &.{ self.signed_type, result, value, offset, width }); // OpBitFieldSExtract
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    fn unpackF16Low(self: *Builder, bits: u32) Error!u32 {
        const vector_type = try self.ensureFloatVec2();
        const pair = self.id();
        try self.emit(&self.body, 12, &.{
            vector_type,
            pair,
            self.ensureGlslStd450(),
            62,
            bits,
        });
        const low = self.id();
        try self.emit(&self.body, 81, &.{ self.float_type, low, pair, 0 });
        return low;
    }

    fn packF16Low(self: *Builder, value: u32) Error!u32 {
        const vector_type = try self.ensureFloatVec2();
        const zero = try self.constant(.float32, 0);
        const pair = self.id();
        try self.emit(&self.body, 80, &.{ vector_type, pair, value, zero });
        const result = self.id();
        try self.emit(&self.body, 12, &.{
            self.bits_type,
            result,
            self.ensureGlslStd450(),
            58,
            pair,
        });
        return result;
    }

    fn sourceF16(self: *Builder, op: operand.Operand) Error!u32 {
        var plain = op;
        plain.absolute = false;
        plain.negate = false;
        if (op.kind == .float_inline_constant) {
            plain.kind = .literal_constant;
            plain.value = @as(u16, @bitCast(@as(f16, @floatCast(@as(f32, @bitCast(op.value))))));
        }
        var bits = try self.source(plain, .bits32);
        if (op.op_sel and op.sdwa_sel == 6) bits = try self.shiftRightBits(bits, 16);
        var value = try self.unpackF16Low(bits);
        if (op.absolute) value = try self.glslFloatUnaryValue(4, value);
        if (op.negate) {
            const negated = self.id();
            try self.emit(&self.body, 127, &.{ self.float_type, negated, value });
            value = negated;
        }
        return value;
    }

    fn binaryF16(self: *Builder, inst: instruction.Instruction, opcode: u16, reverse: bool) Error!void {
        const a = try self.sourceF16(if (reverse) inst.src1 else inst.src0);
        const b = try self.sourceF16(if (reverse) inst.src0 else inst.src1);
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.float_type, result, a, b });
        try self.destinationF16(inst.dst, result);
    }

    fn glslBinaryF16(self: *Builder, inst: instruction.Instruction, opcode: u32) Error!void {
        const a = try self.sourceF16(inst.src0);
        const b = try self.sourceF16(inst.src1);
        const result = try self.glslBinaryValue(opcode, .float32, a, b);
        try self.destinationF16(inst.dst, result);
    }

    fn minMax3F16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.sourceF16(inst.src0);
        const b = try self.sourceF16(inst.src1);
        const c = try self.sourceF16(inst.src2);
        const result = switch (inst.opcode) {
            .v_min3_f16 => try self.glslBinaryValue(37, .float32, try self.glslBinaryValue(37, .float32, a, b), c),
            .v_max3_f16 => try self.glslBinaryValue(40, .float32, try self.glslBinaryValue(40, .float32, a, b), c),
            .v_med3_f16 => blk: {
                const low = try self.glslBinaryValue(37, .float32, a, b);
                const high = try self.glslBinaryValue(40, .float32, a, b);
                break :blk try self.glslBinaryValue(40, .float32, low, try self.glslBinaryValue(37, .float32, high, c));
            },
            else => unreachable,
        };
        try self.destinationF16(inst.dst, result);
    }

    fn packedBinaryF16(self: *Builder, inst: instruction.Instruction, opcode: u16) Error!void {
        const a_bits = try self.packedSourceF16(inst.src0);
        const b_bits = try self.packedSourceF16(inst.src1);
        const vector_type = try self.ensureFloatVec2();
        const a = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, a, self.ensureGlslStd450(), 62, a_bits });
        const b = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, b, self.ensureGlslStd450(), 62, b_bits });
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ vector_type, result, a, b });
        const packed_bits = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, packed_bits, self.ensureGlslStd450(), 58, result });
        try self.destinationPackedF16(inst.dst, packed_bits);
    }

    fn packedFmaF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a_bits = try self.packedSourceF16(inst.src0);
        const b_bits = try self.packedSourceF16(inst.src1);
        const c_bits = try self.packedSourceF16(inst.src2);
        const vector_type = try self.ensureFloatVec2();
        const a = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, a, self.ensureGlslStd450(), 62, a_bits });
        const b = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, b, self.ensureGlslStd450(), 62, b_bits });
        const c = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, c, self.ensureGlslStd450(), 62, c_bits });
        const result = self.id();
        try self.emit(&self.body, 12, &.{ vector_type, result, self.ensureGlslStd450(), 50, a, b, c });
        const packed_bits = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, packed_bits, self.ensureGlslStd450(), 58, result });
        try self.destinationPackedF16(inst.dst, packed_bits);
    }

    fn convertF16ToF32(self: *Builder, inst: instruction.Instruction) Error!void {
        try self.destination(inst.dst, .{ .id = try self.sourceF16(inst.src0), .value_type = .float32 });
    }

    fn convertF32ToF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        try self.destinationF16(inst.dst, value);
    }

    fn unpackF16Pair(self: *Builder, bits: u32) Error![2]u32 {
        return self.unpackColorPair(bits, .float16);
    }

    fn unpackColorPair(self: *Builder, bits: u32, format: PackedColorExport) Error![2]u32 {
        // Metal's unpack_snorm2x16_to_float can round 0x7fff below +1
        // on Radeon. Use the same signed normalization as buffer loads.
        if (format == .snorm16) {
            const high = try self.shiftRightBits(bits, 16);
            return .{
                try self.snormToFloat(try self.signExtendBits(bits, 16), 32767),
                try self.snormToFloat(try self.signExtendBits(high, 16), 32767),
            };
        }
        const vector_type = try self.ensureFloatVec2();
        const pair = self.id();
        const unpack: u32 = if (format == .unorm16) 61 else 62; // UnpackUnorm2x16 / UnpackHalf2x16
        try self.emit(&self.body, 12, &.{ vector_type, pair, self.ensureGlslStd450(), unpack, bits });
        const lo = self.id();
        const hi = self.id();
        try self.emit(&self.body, 81, &.{ self.float_type, lo, pair, 0 });
        try self.emit(&self.body, 81, &.{ self.float_type, hi, pair, 1 });
        return .{ lo, hi };
    }

    fn packF16Pair(self: *Builder, lo: u32, hi: u32) Error!u32 {
        const vector_type = try self.ensureFloatVec2();
        const pair = self.id();
        try self.emit(&self.body, 80, &.{ vector_type, pair, lo, hi });
        const result = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, result, self.ensureGlslStd450(), 58, pair });
        return result;
    }

    fn packedSourceF16(self: *Builder, op: operand.Operand) Error!u32 {
        var plain = op;
        plain.negate = false;
        plain.absolute = false;
        // RDNA2 floating inline constants contain an f16 in the low half;
        // OP_SEL_HI can broadcast that half to both packed operations.
        const bits = if (op.kind == .float_inline_constant)
            try self.constant(.bits32, @as(u16, @bitCast(@as(f16, @floatCast(op.float_val)))))
        else
            try self.source(plain, .bits32);
        const pair = try self.unpackF16Pair(bits);
        var low = pair[@intFromBool(op.op_sel)];
        var high = pair[@intFromBool(op.op_sel_hi)];
        if (op.negate) low = try self.floatNegateValue(low);
        if (op.negate_hi) high = try self.floatNegateValue(high);
        return self.packF16Pair(low, high);
    }

    fn destinationF16(self: *Builder, op: operand.Operand, value: u32) Error!void {
        var half = op;
        if (half.sdwa_sel == 6 and !half.explicit_sdwa_dst) {
            half.sdwa_sel = 4;
            half.sdwa_dst_unused = 2;
        }
        // Apply modifiers before rounding. Only the selected half is written.
        const modified = try self.floatOutputModifiers(half, value);
        half.clamp = false;
        half.omod = 0;
        try self.destination(half, .{ .id = try self.packF16Low(modified), .value_type = .bits32 });
    }

    /// VOP3P CLAMP applies independently to both packed f16 results. The
    /// generic destination helper only accepts scalar f32 modifiers, so apply
    /// the packed modifier before writing the raw dword back to the VGPR.
    fn destinationPackedF16(self: *Builder, op: operand.Operand, packed_bits: u32) Error!void {
        var result = packed_bits;
        if (op.clamp or op.omod != 0) {
            var pair = try self.unpackF16Pair(result);
            for (&pair) |*component| component.* = try self.floatOutputModifiers(op, component.*);
            result = try self.packF16Pair(pair[0], pair[1]);
        }
        var plain = op;
        plain.clamp = false;
        plain.omod = 0;
        try self.destination(plain, .{ .id = result, .value_type = .bits32 });
    }

    fn glslFloatUnaryValue(self: *Builder, opcode: u32, value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, result, self.ensureGlslStd450(), opcode, value });
        return result;
    }

    fn unaryF16(self: *Builder, inst: instruction.Instruction, glsl_opcode: u32) Error!void {
        const value = try self.sourceF16(inst.src0);
        const result = try self.glslFloatUnaryValue(glsl_opcode, value);
        try self.destinationF16(inst.dst, result);
    }

    fn reciprocalF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourceF16(inst.src0);
        const result = self.id();
        try self.emit(&self.body, 136, &.{
            self.float_type,
            result,
            try self.constant(.float32, @bitCast(@as(f32, 1.0))),
            value,
        });
        try self.destinationF16(inst.dst, result);
    }

    fn fmaF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.sourceF16(inst.src0);
        const b = try self.sourceF16(inst.src1);
        const c = try self.sourceF16(inst.src2);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, result, self.ensureGlslStd450(), 50, a, b, c });
        try self.destinationF16(inst.dst, result);
    }

    fn fmacF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.sourceF16(inst.src0);
        const b = try self.sourceF16(inst.src1);
        const acc = try self.unpackF16Low(try self.source(inst.dst, .bits32));
        const product = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, product, a, b });
        const result = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, result, product, acc });
        try self.destinationF16(inst.dst, result);
    }

    fn packedFmacF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.unpackF16Pair(try self.source(inst.src0, .bits32));
        const b = try self.unpackF16Pair(try self.source(inst.src1, .bits32));
        const acc = try self.unpackF16Pair(try self.source(inst.dst, .bits32));
        const lo_p = self.id();
        const hi_p = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, lo_p, a[0], b[0] });
        try self.emit(&self.body, 133, &.{ self.float_type, hi_p, a[1], b[1] });
        const lo = self.id();
        const hi = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, lo, lo_p, acc[0] });
        try self.emit(&self.body, 129, &.{ self.float_type, hi, hi_p, acc[1] });
        try self.destinationPackedF16(inst.dst, try self.packF16Pair(lo, hi));
    }

    fn packedGlslF16(self: *Builder, inst: instruction.Instruction, opcode: u32) Error!void {
        const a = try self.unpackF16Pair(try self.packedSourceF16(inst.src0));
        const b = try self.unpackF16Pair(try self.packedSourceF16(inst.src1));
        try self.destinationPackedF16(
            inst.dst,
            try self.packF16Pair(
                try self.glslBinaryValue(opcode, .float32, a[0], b[0]),
                try self.glslBinaryValue(opcode, .float32, a[1], b[1]),
            ),
        );
    }

    fn mixSourceF32(self: *Builder, op: operand.Operand) Error!u32 {
        var plain = op;
        plain.negate = false;
        plain.absolute = false;
        var value = if (op.op_sel_hi)
            try self.sourceF16(plain)
        else
            try self.source(plain, .float32);
        // MIX reuses NEG_HI as ABS, applied before NEG after f16 conversion.
        if (op.negate_hi or op.absolute) value = try self.glslFloatUnaryValue(4, value);
        if (op.negate) value = try self.floatNegateValue(value);
        return value;
    }

    fn halfU16(self: *Builder, bits: u32, high: bool) Error!u32 {
        return if (high) self.shiftRightBits(bits, 16) else self.andBits(bits, 0xffff);
    }

    fn packU16Pair(self: *Builder, lo: u32, hi: u32) Error!u32 {
        const low = try self.andBits(lo, 0xffff);
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, try self.andBits(hi, 0xffff), try self.constant(.bits32, 16) });
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, low, shifted });
        return result;
    }

    fn packedIntegerBinary(self: *Builder, inst: instruction.Instruction, opcode: u16, signed: bool, reverse: bool) Error!void {
        const a_bits = try self.source(if (reverse) inst.src1 else inst.src0, .bits32);
        const b_bits = try self.source(if (reverse) inst.src0 else inst.src1, .bits32);
        var lo_a = try self.halfU16(a_bits, false);
        var lo_b = try self.halfU16(b_bits, false);
        var hi_a = try self.halfU16(a_bits, true);
        var hi_b = try self.halfU16(b_bits, true);
        const ty: ValueType = if (signed) .sint32 else .bits32;
        if (signed) {
            lo_a = try self.signExtend16(lo_a);
            lo_b = try self.signExtend16(lo_b);
            hi_a = try self.signExtend16(hi_a);
            hi_b = try self.signExtend16(hi_b);
        }
        const lo = self.id();
        const hi = self.id();
        try self.emit(&self.body, opcode, &.{ self.typeId(ty), lo, lo_a, lo_b });
        try self.emit(&self.body, opcode, &.{ self.typeId(ty), hi, hi_a, hi_b });
        try self.destination(inst.dst, .{ .id = try self.packU16Pair(lo, hi), .value_type = .bits32 });
    }

    fn packedIntegerGlsl(self: *Builder, inst: instruction.Instruction, opcode: u32, signed: bool) Error!void {
        const a_bits = try self.source(inst.src0, .bits32);
        const b_bits = try self.source(inst.src1, .bits32);
        var lo_a = try self.halfU16(a_bits, false);
        var lo_b = try self.halfU16(b_bits, false);
        var hi_a = try self.halfU16(a_bits, true);
        var hi_b = try self.halfU16(b_bits, true);
        const ty: ValueType = if (signed) .sint32 else .bits32;
        if (signed) {
            lo_a = try self.signExtend16(lo_a);
            lo_b = try self.signExtend16(lo_b);
            hi_a = try self.signExtend16(hi_a);
            hi_b = try self.signExtend16(hi_b);
        }
        try self.destination(inst.dst, .{
            .id = try self.packU16Pair(
                try self.glslBinaryValue(opcode, ty, lo_a, lo_b),
                try self.glslBinaryValue(opcode, ty, hi_a, hi_b),
            ),
            .value_type = .bits32,
        });
    }

    fn packedIntegerMad(self: *Builder, inst: instruction.Instruction, signed: bool) Error!void {
        const a_bits = try self.source(inst.src0, .bits32);
        const b_bits = try self.source(inst.src1, .bits32);
        const c_bits = try self.source(inst.src2, .bits32);
        const ty: ValueType = if (signed) .sint32 else .bits32;
        var halves: [2]u32 = undefined;
        for (0..2) |index| {
            const high = index == 1;
            var a = try self.halfU16(a_bits, high);
            var b = try self.halfU16(b_bits, high);
            var c = try self.halfU16(c_bits, high);
            if (signed) {
                a = try self.signExtend16(a);
                b = try self.signExtend16(b);
                c = try self.signExtend16(c);
            }
            const product = self.id();
            try self.emit(&self.body, 132, &.{ self.typeId(ty), product, a, b });
            const sum = self.id();
            try self.emit(&self.body, 128, &.{ self.typeId(ty), sum, product, c });
            halves[index] = sum;
        }
        try self.destination(inst.dst, .{ .id = try self.packU16Pair(halves[0], halves[1]), .value_type = .bits32 });
    }

    fn integer16Binary(self: *Builder, inst: instruction.Instruction, opcode: u16, signed: bool, reverse: bool) Error!void {
        var a = try self.halfU16(try self.source(if (reverse) inst.src1 else inst.src0, .bits32), false);
        var b = try self.halfU16(try self.source(if (reverse) inst.src0 else inst.src1, .bits32), false);
        const ty: ValueType = if (signed) .sint32 else .bits32;
        if (signed) {
            a = try self.signExtend16(a);
            b = try self.signExtend16(b);
        }
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.typeId(ty), result, a, b });
        const current = try self.source(inst.dst, .bits32);
        const preserved = try self.andBits(current, 0xffff_0000);
        const low = try self.andBits(result, 0xffff);
        const combined = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined, preserved, low });
        try self.destination(inst.dst, .{ .id = combined, .value_type = .bits32 });
    }

    fn integer16Glsl(self: *Builder, inst: instruction.Instruction, opcode: u32, signed: bool) Error!void {
        var a = try self.halfU16(try self.source(inst.src0, .bits32), false);
        var b = try self.halfU16(try self.source(inst.src1, .bits32), false);
        const ty: ValueType = if (signed) .sint32 else .bits32;
        if (signed) {
            a = try self.signExtend16(a);
            b = try self.signExtend16(b);
        }
        const result = try self.glslBinaryValue(opcode, ty, a, b);
        const current = try self.source(inst.dst, .bits32);
        const preserved = try self.andBits(current, 0xffff_0000);
        const low = try self.andBits(result, 0xffff);
        const combined = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined, preserved, low });
        try self.destination(inst.dst, .{ .id = combined, .value_type = .bits32 });
    }

    fn currentLaneId(self: *Builder) Error!u32 {
        if (self.local_invocation_index == 0) return self.constant(.bits32, 0);
        const invocation = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index });
        return self.andBits(invocation, if (self.wave32) 31 else 63);
    }

    fn permlane(self: *Builder, inst: instruction.Instruction, exchange: bool) Error!void {
        var value = try self.source(inst.src0, .bits32);
        if (!inst.src0.dpp_fetch_inactive) {
            if (try self.laneEnabled()) |enabled| {
                const active = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, active, enabled, value, try self.constant(.bits32, 0) });
                value = active;
            }
        }
        const lane = try self.subgroupLocalInvocationId();
        const column = try self.andBits(lane, 15);
        const in_high = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, in_high, column, try self.constant(.bits32, 8) });
        const select = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            select,
            in_high,
            try self.source(inst.src2, .bits32),
            try self.source(inst.src1, .bits32),
        });
        const group = try self.andBits(lane, 0xffff_fff0);
        const index_base = if (exchange) blk: {
            const flipped = self.id();
            try self.emit(&self.body, 198, &.{ self.bits_type, flipped, group, try self.constant(.bits32, 16) });
            break :blk flipped;
        } else group;
        const shift = try self.multiplyBits(try self.andBits(column, 7), try self.constant(.bits32, 4));
        const selector = try self.andBits(try self.shiftRightVariable(select, shift), 15);
        const dest_lane = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, dest_lane, index_base, selector });
        const result = self.id();
        try self.emit(&self.body, 345, &.{
            self.bits_type,
            result,
            try self.constant(.bits32, 3),
            value,
            dest_lane,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn maskedBitCount(self: *Builder, inst: instruction.Instruction, high_half: bool) Error!void {
        const bits = try self.source(inst.src0, .bits32);
        const addend = try self.source(inst.src1, .bits32);
        const lane = if (self.vertex_mbcnt_stride) |stride| blk: {
            // Reload the immutable input. The shader may have overwritten the
            // ABI VGPR before executing either half of the count.
            const vertex = self.id();
            try self.emit(&self.body, 61, &.{ self.signed_type, vertex, self.vertex_index_input });
            var index = try self.convert(.{ .id = vertex, .value_type = .sint32 }, .bits32);
            if (stride != 0) {
                const instance = self.id();
                try self.emit(&self.body, 61, &.{ self.signed_type, instance, self.instance_index_input });
                const ordinal = try self.convert(.{ .id = instance, .value_type = .sint32 }, .bits32);
                index = try self.addBits(index, try self.multiplyBits(ordinal, try self.constant(.bits32, stride)));
            }
            break :blk try self.andBits(index, if (self.wave32) 31 else 63);
        } else try self.currentLaneId();
        const relative = if (high_half) blk: {
            const shifted = self.id();
            try self.emit(&self.body, 130, &.{ self.bits_type, shifted, lane, try self.constant(.bits32, 32) });
            break :blk shifted;
        } else lane;
        const one = try self.constant(.bits32, 1);
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, one, try self.andBits(relative, 31) });
        const mask = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, mask, shifted, one });
        const in_range = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            in_range,
            relative,
            try self.constant(.bits32, 32),
        });
        const selected_mask = self.id();
        // Every low-half bit precedes lanes 32..63. High-half bits do not
        // precede lanes 0..31. Mask the shift above to keep both paths defined.
        try self.emit(&self.body, 169, &.{ self.bits_type, selected_mask, in_range, mask, try self.constant(.bits32, if (high_half) 0 else 0xffff_ffff) });
        const masked = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, masked, bits, selected_mask });
        const count = self.id();
        try self.emit(&self.body, 205, &.{ self.bits_type, count, masked });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, count, addend });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn popCountAdd(self: *Builder, inst: instruction.Instruction) Error!void {
        const bits = try self.source(inst.src0, .bits32);
        const addend = try self.source(inst.src1, .bits32);
        const count = self.id();
        try self.emit(&self.body, 205, &.{ self.bits_type, count, bits });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, count, addend });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn findFirstBit(self: *Builder, inst: instruction.Instruction, from_high: bool) Error!void {
        const signed = inst.opcode == .v_ffbh_i32;
        const bits = try self.source(inst.src0, if (signed) .sint32 else .bits32);
        const position = self.id();
        try self.emit(&self.body, 12, &.{
            self.signed_type,
            position,
            self.ensureGlslStd450(),
            if (signed) @as(u32, 74) else if (from_high) @as(u32, 75) else 73,
            bits,
        });
        const result = if (from_high) blk: {
            // GLSL reports the bit index from the least-significant side;
            // RDNA counts from the high side. FindSMsb searches for a zero in
            // negative inputs. Both scans return -1 when no such bit exists
            // (zero, and also -1 for the signed instruction).
            const not_found = try self.constant(.sint32, 0xffff_ffff);
            const not_found_bit = self.id();
            try self.emit(&self.body, 170, &.{ self.bool_type, not_found_bit, position, not_found });
            const from_top = self.id();
            try self.emit(&self.body, 130, &.{
                self.signed_type,
                from_top,
                try self.constant(.sint32, 31),
                position,
            });
            const selected = self.id();
            try self.emit(&self.body, 169, &.{
                self.signed_type,
                selected,
                not_found_bit,
                try self.constant(.sint32, 0xffff_ffff),
                from_top,
            });
            break :blk selected;
        } else position;
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    fn findFirstBit64(self: *Builder, inst: instruction.Instruction, from_high: bool) Error!void {
        var pair = try self.sourcePair(inst.src0);
        if (std.mem.indexOfScalar(u32, self.lane_mask_scan_pcs, inst.pc) != null) {
            // Saved graphics masks contain one predicate per invocation.
            // A scalar bit scan needs the subgroup-wide bitfield instead.
            const ballot = self.id();
            try self.emit(&self.body, 339, &.{ try self.ensureVec4(.bits32), ballot, try self.constant(.bits32, 3), try self.isNonZero(pair[0]) });
            for (0..2) |i| {
                pair[i] = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, pair[i], ballot, @intCast(i) });
            }
        }
        const zero = try self.constant(.bits32, 0);
        const minus_one = try self.constant(.sint32, 0xffff_ffff);
        const thirty_two = try self.constant(.sint32, 32);
        const low_zero = self.id();
        const high_zero = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, low_zero, pair[0], zero });
        try self.emit(&self.body, 170, &.{ self.bool_type, high_zero, pair[1], zero });
        const both_zero = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, both_zero, low_zero, high_zero });
        const glsl = self.ensureGlslStd450();
        const op: u32 = if (from_high) 75 else 73;
        const low_pos = self.id();
        const high_pos = self.id();
        try self.emit(&self.body, 12, &.{ self.signed_type, low_pos, glsl, op, pair[0] });
        try self.emit(&self.body, 12, &.{ self.signed_type, high_pos, glsl, op, pair[1] });
        const result = if (from_high) blk: {
            const thirty_one = try self.constant(.sint32, 31);
            const from_top_high = self.id();
            try self.emit(&self.body, 130, &.{ self.signed_type, from_top_high, thirty_one, high_pos });
            const from_top_low = self.id();
            try self.emit(&self.body, 130, &.{ self.signed_type, from_top_low, try self.constant(.sint32, 63), low_pos });
            const chosen = self.id();
            try self.emit(&self.body, 169, &.{ self.signed_type, chosen, high_zero, from_top_low, from_top_high });
            break :blk chosen;
        } else blk: {
            const high_adjusted = self.id();
            try self.emit(&self.body, 128, &.{ self.signed_type, high_adjusted, high_pos, thirty_two });
            const chosen = self.id();
            try self.emit(&self.body, 169, &.{ self.signed_type, chosen, low_zero, high_adjusted, low_pos });
            break :blk chosen;
        };
        const final_result = self.id();
        try self.emit(&self.body, 169, &.{ self.signed_type, final_result, both_zero, minus_one, result });
        try self.destination(inst.dst, .{ .id = final_result, .value_type = .sint32 });
    }

    fn scalarPopCount64(self: *Builder, inst: instruction.Instruction) Error!void {
        const pair = try self.sourcePair(inst.src0);
        const low = self.id();
        const high = self.id();
        try self.emit(&self.body, 205, &.{ self.bits_type, low, pair[0] });
        try self.emit(&self.body, 205, &.{ self.bits_type, high, pair[1] });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, low, high });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn smearNibbleGroups(self: *Builder, bits: u32) Error!u32 {
        const shift1 = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shift1, bits, try self.constant(.bits32, 1) });
        const any1 = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, any1, bits, shift1 });
        const shift2 = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shift2, any1, try self.constant(.bits32, 2) });
        const any2 = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, any2, any1, shift2 });
        const groups = try self.andBits(any2, 0x1111_1111);
        const smeared = self.id();
        try self.emit(&self.body, 132, &.{ self.bits_type, smeared, groups, try self.constant(.bits32, 0xf) });
        return smeared;
    }

    fn wholeQuadMask64(self: *Builder, inst: instruction.Instruction) Error!void {
        const pair = try self.sourcePair(inst.src0);
        try self.destinationPair(inst.dst, .{
            try self.smearNibbleGroups(pair[0]),
            try self.smearNibbleGroups(pair[1]),
        });
    }

    fn wholeQuadMode32(self: *Builder, inst: instruction.Instruction) Error!void {
        const input = try self.source(inst.src0, .bits32);
        const expanded = try self.smearNibbleGroups(input);
        try self.destination(inst.dst, .{ .id = expanded, .value_type = .bits32 });
        try self.updateSccFromPair(.{ expanded, try self.constant(.bits32, 0) });
    }

    fn vectorCompareClassF32(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const class_mask = try self.source(inst.src1, .bits32);
        const bits = try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
        const exponent = try self.andBits(try self.shiftRightBits(bits, 23), 0xff);
        const mantissa = try self.andBits(bits, 0x7f_ffff);
        const sign = try self.shiftRightBits(bits, 31);
        const zero = try self.constant(.bits32, 0);
        const exp_255 = try self.constant(.bits32, 255);
        const exp_is_zero = self.id();
        const exp_is_255 = self.id();
        const mant_is_zero = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, exp_is_zero, exponent, zero });
        try self.emit(&self.body, 170, &.{ self.bool_type, exp_is_255, exponent, exp_255 });
        try self.emit(&self.body, 170, &.{ self.bool_type, mant_is_zero, mantissa, zero });
        const mant_nonzero = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, mant_nonzero, mantissa, zero });
        const is_nan = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_nan, exp_is_255, mant_nonzero });
        const quiet_bit = try self.andBits(try self.shiftRightBits(mantissa, 22), 1);
        const is_qnan_bit = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, is_qnan_bit, quiet_bit, zero });
        const is_qnan = self.id();
        const is_snan = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_qnan, is_nan, is_qnan_bit });
        const not_qnan = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, not_qnan, is_qnan_bit });
        try self.emit(&self.body, 167, &.{ self.bool_type, is_snan, is_nan, not_qnan });
        const is_inf = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_inf, exp_is_255, mant_is_zero });
        const is_zero = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_zero, exp_is_zero, mant_is_zero });
        const is_denorm = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_denorm, exp_is_zero, mant_nonzero });
        const not_special_exp = self.id();
        const not_zero_exp = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, not_special_exp, exp_is_255 });
        try self.emit(&self.body, 168, &.{ self.bool_type, not_zero_exp, exp_is_zero });
        const is_normal = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, is_normal, not_special_exp, not_zero_exp });
        const is_neg = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, is_neg, sign, zero });
        const is_pos = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, is_pos, is_neg });
        const classes = [_]struct { cond: u32, bit: u32 }{
            .{ .cond = is_snan, .bit = 0 },
            .{ .cond = is_qnan, .bit = 1 },
            .{ .cond = is_inf, .bit = 2 },
            .{ .cond = is_normal, .bit = 3 },
            .{ .cond = is_denorm, .bit = 4 },
            .{ .cond = is_zero, .bit = 5 },
            .{ .cond = is_zero, .bit = 6 },
            .{ .cond = is_denorm, .bit = 7 },
            .{ .cond = is_normal, .bit = 8 },
            .{ .cond = is_inf, .bit = 9 },
        };
        var matched = try self.constant(.bits32, 0);
        for (classes, 0..) |entry, index| {
            const signed = index == 2 or index == 3 or index == 4 or index == 5;
            const polarity = if (signed) is_neg else if (index >= 6) is_pos else try self.constantBool(true);
            const kind = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, kind, entry.cond, polarity });
            const bit = try self.andBits(try self.shiftRightBits(class_mask, entry.bit), 1);
            const bit_set = self.id();
            try self.emit(&self.body, 171, &.{ self.bool_type, bit_set, bit, zero });
            const hit = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, hit, kind, bit_set });
            const next = self.id();
            try self.emit(&self.body, 169, &.{
                self.bits_type,
                next,
                hit,
                try self.constant(.bits32, 1),
                matched,
            });
            matched = next;
        }
        const condition = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, condition, matched, zero });
        try self.vectorConditionDestination(inst, condition);
    }

    fn constantBool(self: *Builder, value: bool) Error!u32 {
        const result = self.id();
        const zero = try self.constant(.bits32, 0);
        try self.emit(&self.body, if (value) 170 else 171, &.{ self.bool_type, result, zero, zero });
        return result;
    }

    const Cmp64 = enum { eq, ne, gt_u };

    fn vectorComparison64(self: *Builder, inst: instruction.Instruction, kind: Cmp64) Error!void {
        const a = try self.sourcePair(inst.src0);
        const b = try self.sourcePair(inst.src1);
        const lo_eq = self.id();
        const hi_eq = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, lo_eq, a[0], b[0] });
        try self.emit(&self.body, 170, &.{ self.bool_type, hi_eq, a[1], b[1] });
        const equal = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, equal, lo_eq, hi_eq });
        const condition = switch (kind) {
            .eq => equal,
            .ne => blk: {
                const ne = self.id();
                try self.emit(&self.body, 168, &.{ self.bool_type, ne, equal });
                break :blk ne;
            },
            .gt_u => blk: {
                const hi_gt = self.id();
                try self.emit(&self.body, 172, &.{ self.bool_type, hi_gt, a[1], b[1] });
                const lo_gt = self.id();
                try self.emit(&self.body, 172, &.{ self.bool_type, lo_gt, a[0], b[0] });
                const hi_eq_and_lo_gt = self.id();
                try self.emit(&self.body, 167, &.{ self.bool_type, hi_eq_and_lo_gt, hi_eq, lo_gt });
                const gt = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, gt, hi_gt, hi_eq_and_lo_gt });
                break :blk gt;
            },
        };
        try self.vectorConditionDestination(inst, condition);
    }

    fn bufferAtomicFloat(self: *Builder, inst: instruction.Instruction, is_min: bool) Error!void {
        if (!try self.hasBufferStorage(inst)) {
            if (inst.globally_coherent) {
                try self.destination(inst.dst, .{
                    .id = try self.constant(.bits32, 0),
                    .value_type = .bits32,
                });
            }
            return;
        }
        const value_bits = try self.source(inst.dst, .bits32);
        const value = try self.convert(.{ .id = value_bits, .value_type = .bits32 }, .float32);
        const access = try self.bufferWordAccess(try self.bufferAddress(inst), 0);
        const guard = try self.beginBufferAtomic(access);
        const scope = try self.constant(.bits32, 1);
        const semantics = try self.constant(.bits32, 0);
        const original = self.id();
        try self.emit(&self.body, 227, &.{ self.bits_type, original, access.pointer, scope, semantics }); // OpAtomicLoad
        // A separate atomic load/store loses concurrent lanes' extrema. Retry
        // the complete read-modify-write when another invocation wins the CAS.
        const head = self.id();
        const body = self.id();
        const retry = self.id();
        const done = self.id();
        const expected = self.id();
        const observed = self.id();
        try self.emit(&self.body, 249, &.{head});
        try self.emit(&self.body, 248, &.{head});
        try self.emit(&self.body, 245, &.{ self.bits_type, expected, original, guard.taken, observed, retry });
        try self.emit(&self.body, 246, &.{ done, retry, 0 }); // OpLoopMerge
        try self.emit(&self.body, 249, &.{body});
        try self.emit(&self.body, 248, &.{body});
        const current = try self.convert(.{ .id = expected, .value_type = .bits32 }, .float32);
        const selected = try self.glslBinaryValue(if (is_min) 37 else 40, .float32, current, value);
        const desired = try self.convert(.{ .id = selected, .value_type = .float32 }, .bits32);
        try self.emit(&self.body, 230, &.{ self.bits_type, observed, access.pointer, scope, semantics, semantics, desired, expected }); // OpAtomicCompareExchange
        const exchanged = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, exchanged, observed, expected });
        try self.emit(&self.body, 250, &.{ exchanged, done, retry });
        try self.emit(&self.body, 248, &.{retry});
        try self.emit(&self.body, 249, &.{head});
        try self.emit(&self.body, 248, &.{done});
        const result = try self.endBufferAtomic(guard, observed, done);
        if (inst.globally_coherent) {
            try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        }
        try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0x48),
        });
    }

    fn alignBit(self: *Builder, inst: instruction.Instruction, byte_shift: bool) Error!void {
        const high = try self.source(inst.src0, .bits32);
        const low = try self.source(inst.src1, .bits32);
        var shift = try self.source(inst.src2, .bits32);
        if (byte_shift) {
            shift = try self.andBits(shift, 3);
            const scaled = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, scaled, shift, try self.constant(.bits32, 3) });
            shift = scaled;
        } else {
            shift = try self.andBits(shift, 31);
        }
        const low_part = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, low_part, low, shift });
        const left_amount = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, left_amount, try self.constant(.bits32, 32), shift });
        const high_part = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, high_part, high, left_amount });
        const shifted = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, shifted, low_part, high_part });
        const zero_shift = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, zero_shift, shift, try self.constant(.bits32, 0) });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, zero_shift, low, shifted });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn minMax3Integer(self: *Builder, inst: instruction.Instruction, opcode: isa.Opcode) Error!void {
        const signed = opcode == .v_min3_i32 or opcode == .v_max3_i32 or opcode == .v_med3_i32 or opcode == .v_med3_i16;
        const ty: ValueType = if (signed) .sint32 else .bits32;
        const min_op: u32 = if (signed) 39 else 38;
        const max_op: u32 = if (signed) 42 else 41;
        const a = try self.source(inst.src0, ty);
        const b = try self.source(inst.src1, ty);
        const c = try self.source(inst.src2, ty);
        const result = switch (opcode) {
            .v_min3_i32, .v_min3_u32 => try self.glslBinaryValue(min_op, ty, try self.glslBinaryValue(min_op, ty, a, b), c),
            .v_max3_i32, .v_max3_u32 => try self.glslBinaryValue(max_op, ty, try self.glslBinaryValue(max_op, ty, a, b), c),
            else => blk: {
                const low = try self.glslBinaryValue(min_op, ty, a, b);
                const high = try self.glslBinaryValue(max_op, ty, a, b);
                const upper_low = try self.glslBinaryValue(min_op, ty, high, c);
                break :blk try self.glslBinaryValue(max_op, ty, low, upper_low);
            },
        };
        try self.destination(inst.dst, .{ .id = result, .value_type = ty });
    }

    fn packConvert(self: *Builder, inst: instruction.Instruction, kind: enum { u16, i16, unorm, snorm }) Error!void {
        const a = try self.source(inst.src0, if (kind == .u16 or kind == .i16) .bits32 else .float32);
        const b = try self.source(inst.src1, if (kind == .u16 or kind == .i16) .bits32 else .float32);
        const lo: u32, const hi: u32 = switch (kind) {
            .u16 => .{ a, b },
            .i16 => .{ a, b },
            .unorm => .{
                try self.floatToUnorm16(a),
                try self.floatToUnorm16(b),
            },
            .snorm => .{
                try self.floatToSnorm16(a),
                try self.floatToSnorm16(b),
            },
        };
        try self.destination(inst.dst, .{ .id = try self.packU16Pair(lo, hi), .value_type = .bits32 });
    }

    fn floatToUnorm16(self: *Builder, value: u32) Error!u32 {
        const clamped = try self.glslBinaryValue(40, .float32, value, try self.constant(.float32, 0));
        const one = try self.constant(.float32, @bitCast(@as(f32, 1.0)));
        const saturated = try self.glslBinaryValue(37, .float32, clamped, one);
        const scaled = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, scaled, saturated, try self.constant(.float32, @bitCast(@as(f32, 65535.0))) });
        const rounded = try self.glslFloatUnaryValue(2, scaled);
        const as_uint = self.id();
        try self.emit(&self.body, 109, &.{ self.bits_type, as_uint, rounded });
        return as_uint;
    }

    fn floatToSnorm16(self: *Builder, value: u32) Error!u32 {
        const neg_one = try self.constant(.float32, @bitCast(@as(f32, -1.0)));
        const one = try self.constant(.float32, @bitCast(@as(f32, 1.0)));
        const low = try self.glslBinaryValue(40, .float32, value, neg_one);
        const saturated = try self.glslBinaryValue(37, .float32, low, one);
        const scaled = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, scaled, saturated, try self.constant(.float32, @bitCast(@as(f32, 32767.0))) });
        const rounded = try self.glslFloatUnaryValue(2, scaled);
        const as_int = self.id();
        try self.emit(&self.body, 110, &.{ self.signed_type, as_int, rounded });
        return as_int;
    }

    fn packU8Float(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const slot = try self.andBits(try self.source(inst.src1, .bits32), 3);
        const current = try self.source(inst.dst, .bits32);
        const unorm = try self.floatToUnorm16(value);
        const byte = try self.andBits(unorm, 0xff);
        const shift = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shift, slot, try self.constant(.bits32, 3) });
        const inserted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, inserted, byte, shift });
        const mask = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, mask, try self.constant(.bits32, 0xff), shift });
        const inverse = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, inverse, mask });
        const preserved = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, preserved, current, inverse });
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, preserved, inserted });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn convertHalfInteger(self: *Builder, inst: instruction.Instruction, to_float: bool, signed: bool) Error!void {
        if (to_float) {
            var bits = try self.halfU16(try self.source(inst.src0, .bits32), false);
            if (signed) bits = try self.signExtend16(bits);
            const converted = self.id();
            try self.emit(&self.body, if (signed) 111 else 112, &.{ self.float_type, converted, bits });
            try self.destination(inst.dst, .{ .id = try self.packF16Low(converted), .value_type = .bits32 });
        } else {
            const value = try self.unpackF16Low(try self.source(inst.src0, .bits32));
            const converted = self.id();
            try self.emit(&self.body, if (signed) 110 else 109, &.{ self.typeId(if (signed) .sint32 else .bits32), converted, value });
            try self.destination(inst.dst, .{ .id = converted, .value_type = if (signed) .sint32 else .bits32 });
        }
    }

    fn roundToSigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const rounded = try self.glslFloatUnaryValue(2, value);
        const result = self.id();
        try self.emit(&self.body, 110, &.{ self.signed_type, result, rounded });
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    fn frexpMantissa(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const abs = try self.glslFloatUnaryValue(4, value);
        const log2 = try self.glslFloatUnaryValue(30, abs);
        const exponent = try self.glslFloatUnaryValue(8, log2);
        const scale = try self.glslFloatUnaryValue(29, exponent);
        const mantissa = self.id();
        try self.emit(&self.body, 136, &.{ self.float_type, mantissa, value, scale });
        const zero = try self.constant(.float32, 0);
        const is_zero = self.id();
        try self.emit(&self.body, 180, &.{ self.bool_type, is_zero, value, zero });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.float_type, result, is_zero, zero, mantissa });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn frexpExponent(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .float32);
        const abs = try self.glslFloatUnaryValue(4, value);
        const log2 = try self.glslFloatUnaryValue(30, abs);
        const exponent = try self.glslFloatUnaryValue(8, log2);
        const plus_one = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, plus_one, exponent, try self.constant(.float32, @bitCast(@as(f32, 1.0))) });
        const as_int = self.id();
        try self.emit(&self.body, 110, &.{ self.signed_type, as_int, plus_one });
        const zero = try self.constant(.float32, 0);
        const is_zero = self.id();
        try self.emit(&self.body, 180, &.{ self.bool_type, is_zero, value, zero });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.signed_type, result, is_zero, try self.constant(.sint32, 0), as_int });
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    fn dot2PackedF16(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.unpackF16Pair(try self.source(inst.src0, .bits32));
        const b = try self.unpackF16Pair(try self.source(inst.src1, .bits32));
        const acc = try self.source(inst.dst, .float32);
        const p0 = self.id();
        const p1 = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, p0, a[0], b[0] });
        try self.emit(&self.body, 133, &.{ self.float_type, p1, a[1], b[1] });
        const sum = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, sum, p0, p1 });
        const result = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, result, sum, acc });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn shift64(self: *Builder, inst: instruction.Instruction, arithmetic: bool) Error!void {
        const value = try self.sourcePair(inst.src1);
        const amount = try self.andBits(try self.source(inst.src0, .bits32), 63);
        const low = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, low, value[0], amount });
        const high_shift = self.id();
        try self.emit(&self.body, if (arithmetic) @as(u16, 195) else 194, &.{
            if (arithmetic) self.signed_type else self.bits_type,
            high_shift,
            value[1],
            amount,
        });
        const cross_amount = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, cross_amount, try self.constant(.bits32, 32), amount });
        const cross = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, cross, value[1], cross_amount });
        const combined_low = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined_low, low, cross });
        const ge_32 = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, ge_32, amount, try self.constant(.bits32, 32) });
        const low_result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, low_result, ge_32, high_shift, combined_low });
        const zero = try self.constant(.bits32, 0);
        const high_result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, high_result, ge_32, zero, high_shift });
        try self.destinationPair(inst.dst, .{ low_result, high_result });
    }

    fn shiftLeft64Vector(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourcePair(inst.src1);
        const amount = try self.andBits(try self.source(inst.src0, .bits32), 63);
        const high = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, high, value[1], amount });
        const low = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, low, value[0], amount });
        const cross_amount = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, cross_amount, try self.constant(.bits32, 32), amount });
        const cross = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, cross, value[0], cross_amount });
        const combined_high = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined_high, high, cross });
        const ge_32 = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, ge_32, amount, try self.constant(.bits32, 32) });
        const high_result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, high_result, ge_32, low, combined_high });
        const zero = try self.constant(.bits32, 0);
        const low_result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, low_result, ge_32, zero, low });
        try self.destinationPair(inst.dst, .{ low_result, high_result });
    }

    fn mad24(self: *Builder, inst: instruction.Instruction, signed: bool) Error!void {
        var a = try self.source(inst.src0, if (signed) .sint32 else .bits32);
        var b = try self.source(inst.src1, if (signed) .sint32 else .bits32);
        const c = try self.source(inst.src2, if (signed) .sint32 else .bits32);
        if (signed) {
            const shift = try self.constant(.bits32, 8);
            const a_shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.signed_type, a_shifted, a, shift });
            a = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, a, a_shifted, shift });
            const b_shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.signed_type, b_shifted, b, shift });
            b = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, b, b_shifted, shift });
        } else {
            a = try self.andBits(a, 0x00ff_ffff);
            b = try self.andBits(b, 0x00ff_ffff);
        }
        const ty: ValueType = if (signed) .sint32 else .bits32;
        const product_id = self.id();
        try self.emit(&self.body, 132, &.{ self.typeId(ty), product_id, a, b });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.typeId(ty), result, product_id, c });
        try self.destination(inst.dst, .{ .id = result, .value_type = ty });
    }

    fn madU64U32(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        // Unsigned 64-bit literals zero-extend; negative inline integer
        // constants sign-extend. An inline floating constant supplies its
        // double-precision bit pattern even when the operation is integer.
        const addend: [2]u32 = switch (inst.src2.kind) {
            .literal_constant => .{ try self.source(inst.src2, .bits32), try self.constant(.bits32, 0) },
            .float_inline_constant => blk: {
                const bits: u64 = @bitCast(@as(f64, @as(f32, @bitCast(inst.src2.value))));
                break :blk .{ try self.constant(.bits32, @truncate(bits)), try self.constant(.bits32, @truncate(bits >> 32)) };
            },
            else => try self.sourcePair(inst.src2),
        };
        const add_low = addend[0];
        const add_high = addend[1];
        const low_product = try self.multiplyBits(a, b);
        const high_product = try self.multiplyHighUnsignedBits(a, b);
        const low = try self.addBits(low_product, add_low);
        const carry = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, carry, low, low_product });
        const carry_bits = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            carry_bits,
            carry,
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0),
        });
        const high_partial = try self.addBits(high_product, add_high);
        const high = try self.addBits(high_partial, carry_bits);
        const overflow_add = self.id();
        const overflow_carry = self.id();
        const overflow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, overflow_add, high_partial, high_product });
        try self.emit(&self.body, 176, &.{ self.bool_type, overflow_carry, high, high_partial });
        try self.emit(&self.body, 166, &.{ self.bool_type, overflow, overflow_add, overflow_carry });
        var result = [2]u32{ low, high };
        if (inst.dst.clamp) {
            const maximum = try self.constant(.bits32, 0xffffffff);
            for (&result) |*word| word.* = try self.bvhSelect(self.bits_type, overflow, maximum, word.*);
        }
        var result_operand = inst.dst;
        result_operand.clamp = false; // Integer saturation was applied to the pair.
        try self.destinationPair(result_operand, result);
        if (inst.dst2.kind != .unknown and inst.dst2.kind != .null) {
            var carry_inst = inst;
            carry_inst.dst = inst.dst2;
            try self.vectorConditionDestination(carry_inst, overflow);
        }
    }

    fn vectorSubBorrow(self: *Builder, inst: instruction.Instruction) Error!void {
        var first = inst.src0;
        var second = inst.src1;
        first.absolute = false;
        first.negate = false;
        second.absolute = false;
        second.negate = false;
        const a = try self.source(first, .bits32);
        const b = try self.source(second, .bits32);
        const carry_operand: operand.Operand = if (inst.src2.kind == .unknown) .{ .kind = .vcc_lo } else inst.src2;
        const borrow_source = if (self.wave64_workgroup) try self.waveMaskBit(carry_operand) else try self.source(carry_operand, .bits32);
        const borrow = try self.andBits(borrow_source, 1);
        const partial = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, partial, b, a });
        const partial_borrow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, partial_borrow, b, a });
        const result = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, result, partial, borrow });
        const extra_borrow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, extra_borrow, partial, borrow });
        const borrow_out = self.id();
        try self.emit(&self.body, 166, &.{ self.bool_type, borrow_out, partial_borrow, extra_borrow });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        var carry_inst = inst;
        carry_inst.dst = inst.dst2;
        try self.vectorConditionDestination(carry_inst, borrow_out);
    }

    fn xnor32(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const xored = self.id();
        try self.emit(&self.body, 198, &.{ self.bits_type, xored, a, b });
        const result = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, result, xored });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn scalarPopCount(self: *Builder, inst: instruction.Instruction) Error!void {
        const bits = try self.source(inst.src0, .bits32);
        const result = self.id();
        try self.emit(&self.body, 205, &.{ self.bits_type, result, bits });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn bitSet(self: *Builder, inst: instruction.Instruction, set: bool) Error!void {
        const bit = try self.andBits(try self.source(inst.src0, .bits32), 31);
        const one = try self.constant(.bits32, 1);
        const mask = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, mask, one, bit });
        const current = try self.source(inst.dst, .bits32);
        const result = self.id();
        if (set) {
            try self.emit(&self.body, 197, &.{ self.bits_type, result, current, mask });
        } else {
            const inverse = self.id();
            try self.emit(&self.body, 200, &.{ self.bits_type, inverse, mask });
            try self.emit(&self.body, 199, &.{ self.bits_type, result, current, inverse });
        }
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn bitSet64(self: *Builder, inst: instruction.Instruction, set: bool) Error!void {
        const bit = try self.andBits(try self.source(inst.src0, .bits32), 63);
        const current = try self.sourcePair(inst.dst);
        const zero = try self.constant(.bits32, 0);
        const one = try self.constant(.bits32, 1);
        const mask = try self.shiftLeftLogical64(.{ one, zero }, bit);
        var result: [2]u32 = undefined;
        for (0..2) |index| {
            if (set) {
                result[index] = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, result[index], current[index], mask[index] });
            } else {
                const inverse = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, inverse, mask[index] });
                result[index] = self.id();
                try self.emit(&self.body, 199, &.{ self.bits_type, result[index], current[index], inverse });
            }
        }
        try self.destinationPair(inst.dst, result);
    }

    fn bitReplicate(self: *Builder, inst: instruction.Instruction) Error!void {
        const bits = try self.source(inst.src0, .bits32);
        var low = try self.constant(.bits32, 0);
        var high = try self.constant(.bits32, 0);
        var index: u32 = 0;
        while (index < 32) : (index += 1) {
            const bit = try self.andBits(try self.shiftRightBits(bits, index), 1);
            const pair = self.id();
            try self.emit(&self.body, 132, &.{ self.bits_type, pair, bit, try self.constant(.bits32, 3) });
            const shifted = self.id();
            const dest_shift = (index % 16) * 2;
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted, pair, try self.constant(.bits32, dest_shift) });
            if (index < 16) {
                const next = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, next, low, shifted });
                low = next;
            } else {
                const next = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, next, high, shifted });
                high = next;
            }
        }
        try self.destinationPair(inst.dst, .{ low, high });
    }

    fn scalarCompare64(self: *Builder, inst: instruction.Instruction, equal: bool) Error!void {
        const a = try self.sourcePair(inst.src0);
        const b = try self.sourcePair(inst.src1);
        const lo = self.id();
        const hi = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, lo, a[0], b[0] });
        try self.emit(&self.body, 170, &.{ self.bool_type, hi, a[1], b[1] });
        const both = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, both, lo, hi });
        if (equal) {
            self.scc = both;
        } else {
            const ne = self.id();
            try self.emit(&self.body, 168, &.{ self.bool_type, ne, both });
            self.scc = ne;
        }
    }

    fn dsSwizzle(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const pattern: u32 = @bitCast(inst.memory_offset);
        if (pattern & 0x8000 != 0) {
            try self.destination(inst.dst, .{ .id = value, .value_type = .bits32 });
            return;
        }
        const lane = try self.currentLaneId();
        const and_mask = try self.constant(.bits32, (pattern >> 10) & 0x1f);
        const or_mask = try self.constant(.bits32, (pattern >> 5) & 0x1f);
        const xor_mask = try self.constant(.bits32, pattern & 0x1f);
        const masked = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, masked, lane, and_mask });
        const ored = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, ored, masked, or_mask });
        const dest_lane = self.id();
        try self.emit(&self.body, 198, &.{ self.bits_type, dest_lane, ored, xor_mask });
        const result = self.id();
        try self.emit(&self.body, 345, &.{
            self.bits_type,
            result,
            try self.constant(.bits32, 3),
            value,
            dest_lane,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn imageGetResinfo(self: *Builder, inst: instruction.Instruction) Error!void {
        self.uses_image_query = true;
        if (inst.src1.kind != .sgpr or inst.data_mask == 0) return Error.UnsupportedOpcode;
        const lod = if (inst.src0.kind == .vgpr)
            try self.source(try imageIntegerAddressOperand(inst, 0), .bits32)
        else
            try self.constant(.bits32, 0);

        var width = try self.constant(.bits32, 1);
        var height = try self.constant(.bits32, 1);
        var depth = try self.constant(.bits32, 1);
        var levels = try self.constant(.bits32, 1);
        var queried = false;

        if (inst.src2.kind == .sgpr) {
            if (self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc)) |binding| {
                const sampled_array = sampledImageArray(self, binding);
                const image_type = sampledImageImageType(self, binding);
                if (sampled_array != 0 and image_type != 0) {
                    const slot = try self.constant(.bits32, binding.descriptor_index);
                    const sampled = try self.loadSampledSlot(binding, slot, false);
                    const image = self.id();
                    try self.emit(&self.body, 100, &.{ image_type, image, sampled });
                    const size_type: u32 = if (binding.dimension == .two_d)
                        try self.ensureBitsVec2()
                    else
                        self.vector3_bits_type;
                    if (size_type != 0) {
                        const size = self.id();
                        try self.emit(&self.body, 103, &.{ size_type, size, image, lod }); // OpImageQuerySizeLod
                        queried = true;
                        width = self.id();
                        try self.emit(&self.body, 81, &.{ self.bits_type, width, size, 0 });
                        height = self.id();
                        try self.emit(&self.body, 81, &.{ self.bits_type, height, size, 1 });
                        if (binding.dimension != .two_d and self.vector3_bits_type != 0) {
                            depth = self.id();
                            try self.emit(&self.body, 81, &.{ self.bits_type, depth, size, 2 });
                        }
                    }
                    levels = self.id();
                    try self.emit(&self.body, 106, &.{ self.bits_type, levels, image });
                }
            }
        } else if (self.storageImageBinding(inst.src1.reg, inst.pc)) |binding| {
            const image = try self.loadStorageImage(binding);
            const size_type: u32 = if (binding.dimension == .two_d)
                try self.ensureBitsVec2()
            else
                self.vector3_bits_type;
            if (size_type != 0) {
                const size = self.id();
                try self.emit(&self.body, 104, &.{ size_type, size, image });
                queried = true;
                width = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, width, size, 0 });
                height = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, height, size, 1 });
                if (binding.dimension == .three_d and self.vector3_bits_type != 0) {
                    depth = self.id();
                    try self.emit(&self.body, 81, &.{ self.bits_type, depth, size, 2 });
                }
            }
        }

        // A size-only use may have no sampled/storage binding at this PC.
        // T# contains the dimensions; querying it must not upload the image
        // or depend on an unrelated sampler (GET_RESINFO has no sampler).
        const components = if (queried) [_]u32{ width, height, depth, levels } else try self.imageDescriptorResinfo(inst.src1, lod);
        var destination_index: u32 = 0;
        for (components, 0..) |value, component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            try self.destination(
                try consecutiveRegister(inst.dst, destination_index),
                .{ .id = value, .value_type = .bits32 },
            );
            destination_index += 1;
        }
    }

    fn resinfoField(self: *Builder, word: u32, offset: u32, count: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 203, &.{ self.bits_type, result, word, try self.constant(.bits32, offset), try self.constant(.bits32, count) });
        return result;
    }

    fn resinfoBinary(self: *Builder, opcode: u16, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, opcode, &.{ self.bits_type, result, a, b });
        return result;
    }

    fn resinfoSelect(self: *Builder, condition: u32, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, condition, a, b });
        return result;
    }

    fn resinfoEqual(self: *Builder, a: u32, value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, result, a, try self.constant(.bits32, value) });
        return result;
    }

    fn resinfoMipExtent(self: *Builder, size: u32, lod: u32) Error!u32 {
        const shifted = try self.resinfoBinary(194, size, lod);
        return self.resinfoSelect(try self.resinfoEqual(shifted, 0), try self.constant(.bits32, 1), shifted);
    }

    fn imageDescriptorResinfo(self: *Builder, resource: operand.Operand, lod: u32) Error![4]u32 {
        const word1 = try self.source(try consecutiveRegister(resource, 1), .bits32);
        const word2 = try self.source(try consecutiveRegister(resource, 2), .bits32);
        const word3 = try self.source(try consecutiveRegister(resource, 3), .bits32);
        const word4 = try self.source(try consecutiveRegister(resource, 4), .bits32);
        const one = try self.constant(.bits32, 1);
        const zero = try self.constant(.bits32, 0);
        const image_type = try self.resinfoField(word3, 28, 4);
        const volume = try self.resinfoEqual(image_type, 10);
        const multisampled = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, multisampled, image_type, try self.constant(.bits32, 14) }); // UGreaterThanEqual
        const base = try self.resinfoField(word3, 12, 4);
        const last = try self.resinfoField(word3, 16, 4);
        const absolute_lod = try self.resinfoBinary(128, base, lod);
        const clamped_lod = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, clamped_lod, self.ensureGlslStd450(), 38, absolute_lod, try self.constant(.bits32, 31) }); // UMin
        const level = try self.resinfoSelect(multisampled, zero, clamped_lod);
        const width_high = try self.resinfoBinary(196, try self.resinfoField(word2, 0, 14), try self.constant(.bits32, 2));
        const width = try self.resinfoBinary(128, try self.resinfoBinary(197, width_high, try self.resinfoField(word1, 30, 2)), one);
        const height = try self.resinfoBinary(128, try self.resinfoField(word2, 14, 16), one);
        const count = try self.resinfoBinary(128, try self.resinfoField(word4, 0, 13), one);
        const array_base = try self.resinfoField(word4, 16, 13);
        const layers = try self.resinfoBinary(130, count, array_base);
        const is_array = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, is_array, image_type, try self.constant(.bits32, 11) });
        const array_depth = try self.resinfoSelect(try self.resinfoEqual(image_type, 14), one, layers);
        const depth = try self.resinfoSelect(volume, try self.resinfoMipExtent(count, level), try self.resinfoSelect(is_array, array_depth, one));
        const one_d = self.id();
        try self.emit(&self.body, 166, &.{ self.bool_type, one_d, try self.resinfoEqual(image_type, 8), try self.resinfoEqual(image_type, 12) }); // LogicalOr
        const invalid_levels = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, invalid_levels, last, base });
        const levels = try self.resinfoSelect(invalid_levels, one, try self.resinfoBinary(128, try self.resinfoBinary(130, last, base), one));
        return .{ try self.resinfoMipExtent(width, level), try self.resinfoSelect(one_d, one, try self.resinfoMipExtent(height, level)), depth, try self.resinfoSelect(multisampled, one, levels) };
    }

    fn imageGetLod(self: *Builder, inst: instruction.Instruction) Error!void {
        self.uses_image_query = true;
        if (self.stage != .fragment or inst.src0.kind != .vgpr or inst.src1.kind != .sgpr or
            inst.src2.kind != .sgpr or inst.data_mask == 0)
        {
            var destination_index: u32 = 0;
            for (0..4) |component| {
                const bit = @as(u4, 1) << @intCast(component);
                if (inst.data_mask & bit == 0) continue;
                try self.destination(
                    try consecutiveRegister(inst.dst, destination_index),
                    .{ .id = try self.constant(.float32, 0), .value_type = .float32 },
                );
                destination_index += 1;
            }
            return;
        }
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse {
            return Error.InvalidStorageBinding;
        };
        const x = try self.source(try imageAddressOperand(inst, 0), .float32);
        const y = try self.source(try imageAddressOperand(inst, 1), .float32);
        var coordinates = self.id();
        if (binding.dimension == .two_d) {
            try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), coordinates, x, y });
        } else {
            if (self.vector3_type == 0) {
                var destination_index: u32 = 0;
                for (0..2) |component| {
                    const bit = @as(u4, 1) << @intCast(component);
                    if (inst.data_mask & bit == 0) continue;
                    try self.destination(
                        try consecutiveRegister(inst.dst, destination_index),
                        .{ .id = try self.constant(.float32, 0), .value_type = .float32 },
                    );
                    destination_index += 1;
                }
                return;
            }
            const z = try self.source(try imageAddressOperand(inst, 2), .float32);
            if (binding.dimension == .cube) {
                // QueryLod consumes the direction but no array index.
                coordinates = try self.cubeSampleCoordinates(x, y, z, false);
            } else {
                try self.emit(&self.body, 80, &.{ self.vector3_type, coordinates, x, y, z });
            }
        }
        const sampled = try self.loadSampledSlot(binding, try self.constant(.bits32, binding.descriptor_index), false);
        const lod = self.id();
        try self.emit(&self.body, 105, &.{ try self.ensureFloatVec2(), lod, sampled, coordinates }); // OpImageQueryLod
        var destination_index: u32 = 0;
        for (0..2) |component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            const value = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, value, lod, @intCast(component) });
            try self.destination(
                try consecutiveRegister(inst.dst, destination_index),
                .{ .id = value, .value_type = .float32 },
            );
            destination_index += 1;
        }
    }

    fn not64(self: *Builder, inst: instruction.Instruction) Error!void {
        const source_value = try self.sourcePair(inst.src0);
        var result: [2]u32 = undefined;
        for (0..2) |index| {
            result[index] = self.id();
            try self.emit(&self.body, 200, &.{ self.bits_type, result[index], source_value[index] });
        }
        try self.destinationPair(inst.dst, result);
        try self.updateSccFromPair(result);
    }

    fn cselect64(self: *Builder, inst: instruction.Instruction) Error!void {
        const condition = if (self.scc != 0) self.scc else blk: {
            const zero = try self.constant(.bits32, 0);
            const fallback = self.id();
            try self.emit(&self.body, 170, &.{ self.bool_type, fallback, zero, zero });
            break :blk fallback;
        };
        const true_value = try self.sourcePair(inst.src0);
        const false_value = try self.sourcePair(inst.src1);
        var result: [2]u32 = undefined;
        for (0..2) |index| {
            result[index] = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, result[index], condition, true_value[index], false_value[index] });
        }
        try self.destinationPair(inst.dst, result);
    }

    fn cselect32(self: *Builder, inst: instruction.Instruction) Error!void {
        const condition = if (self.scc != 0) self.scc else blk: {
            const zero = try self.constant(.bits32, 0);
            const fallback = self.id();
            try self.emit(&self.body, 170, &.{ self.bool_type, fallback, zero, zero });
            break :blk fallback;
        };
        const true_value = try self.source(inst.src0, .bits32);
        const false_value = try self.source(inst.src1, .bits32);
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, condition, true_value, false_value });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn getPcFallback(self: *Builder, inst: instruction.Instruction) Error!void {
        const address = if (self.architectural_pc or inst.opcode.isCall()) self.program_address +% inst.pc +% (inst.word_count * 4) else 0;
        try self.destinationPair(inst.dst, .{
            try self.constant(.bits32, @truncate(address)),
            try self.constant(.bits32, @truncate(address >> 32)),
        });
    }

    fn cndmask(self: *Builder, inst: instruction.Instruction) Error!void {
        // dst = vcc ? src1 : src0  (lane-wise; we approximate VCC as a scalar bool).
        // CNDMASK copies bits, but its input ABS/NEG modifiers operate on
        // floating-point sign bits, including when the payload is an integer.
        const false_val = try self.convert(.{ .id = try self.source(inst.src0, .float32), .value_type = .float32 }, .bits32);
        const true_val = try self.convert(.{ .id = try self.source(inst.src1, .float32), .value_type = .float32 }, .bits32);
        const vcc = if (self.wave64_workgroup) try self.waveMaskBit(inst.src2) else try self.source(inst.src2, .bits32);
        const is_true = self.id();
        try self.emit(&self.body, 171, &.{ // OpINotEqual
            self.bool_type,
            is_true,
            vcc,
            try self.constant(.bits32, 0),
        });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.bits_type,
            result,
            is_true,
            true_val,
            false_val,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn andOr(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const c = try self.source(inst.src2, .bits32);
        const masked = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, masked, a, b }); // OpBitwiseAnd
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, masked, c }); // OpBitwiseOr
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn bitfieldInsert(self: *Builder, inst: instruction.Instruction) Error!void {
        // V_BFI_B32 selects bits from src1 where src0 is set and from src2
        // everywhere else: (mask & src1) | (~mask & src2).
        const mask = try self.source(inst.src0, .bits32);
        const selected = try self.source(inst.src1, .bits32);
        const fallback = try self.source(inst.src2, .bits32);
        const masked_selected = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, masked_selected, mask, selected }); // OpBitwiseAnd
        const inverted_mask = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, inverted_mask, mask }); // OpNot
        const masked_fallback = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, masked_fallback, inverted_mask, fallback }); // OpBitwiseAnd
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, masked_selected, masked_fallback }); // OpBitwiseOr
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    /// dst = (src0 OP1 src1) OP2 src2 for common ternary packing ops.
    fn ternaryBits(
        self: *Builder,
        inst: instruction.Instruction,
        op1: u16,
        op2: u16,
    ) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const c = try self.source(inst.src2, .bits32);
        const mid = self.id();
        try self.emit(&self.body, op1, &.{ self.bits_type, mid, a, b });
        const result = self.id();
        try self.emit(&self.body, op2, &.{ self.bits_type, result, mid, c });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    /// V_SAD_U32: dst = abs(src0 - src1) + src2, with unsigned operands.
    fn sadUnsigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const addend = try self.source(inst.src2, .bits32);
        const a_less_b = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, a_less_b, a, b }); // OpULessThan
        const a_minus_b = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, a_minus_b, a, b }); // OpISub
        const b_minus_a = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, b_minus_a, b, a }); // OpISub
        const difference = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.bits_type,
            difference,
            a_less_b,
            b_minus_a,
            a_minus_b,
        });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, difference, addend }); // OpIAdd
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn shiftLeftOr(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const raw_shift = try self.source(inst.src1, .bits32);
        const or_value = try self.source(inst.src2, .bits32);
        const shift = try self.andBits(raw_shift, 31);
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, value, shift }); // OpShiftLeftLogical
        const result = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, result, shifted, or_value }); // OpBitwiseOr
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn bitfieldExtract(self: *Builder, inst: instruction.Instruction, signed_field: bool) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const offset_raw = try self.source(inst.src1, .bits32);
        const width_raw = try self.source(inst.src2, .bits32);
        const offset = try self.andBits(offset_raw, 31);
        const width = try self.andBits(width_raw, 31);
        const shifted = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shifted, value, offset }); // OpShiftRightLogical
        // V_BFE uses a separate five-bit width; a zero-width field is zero.
        const one = try self.constant(.bits32, 1);
        const shifted_one = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted_one, one, width }); // OpShiftLeftLogical
        const mask = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, mask, shifted_one, one }); // OpISub
        const extracted = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, extracted, shifted, mask }); // OpBitwiseAnd
        if (signed_field) {
            // Sign-extend: (extracted << ((32-width)&31)) >>a the same amount.
            const raw_shift_amount = self.id();
            try self.emit(&self.body, 130, &.{ // OpISub
                self.bits_type,
                raw_shift_amount,
                try self.constant(.bits32, 32),
                width,
            });
            const shift_amount = try self.andBits(raw_shift_amount, 31);
            const up = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, up, extracted, shift_amount }); // OpShiftLeftLogical
            const signed_up = self.id();
            try self.emit(&self.body, 124, &.{ self.signed_type, signed_up, up }); // OpBitcast
            const down = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, down, signed_up, shift_amount }); // OpShiftRightArithmetic
            const as_bits = self.id();
            try self.emit(&self.body, 124, &.{ self.bits_type, as_bits, down }); // OpBitcast
            try self.destination(inst.dst, .{ .id = as_bits, .value_type = .bits32 });
            return;
        }
        try self.destination(inst.dst, .{ .id = extracted, .value_type = .bits32 });
    }

    fn shiftLeftAdd(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const raw_shift = try self.source(inst.src1, .bits32);
        const addend = try self.source(inst.src2, .bits32);
        const shift = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, shift, raw_shift, try self.constant(.bits32, 31) }); // OpBitwiseAnd
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, value, shift }); // OpShiftLeftLogical
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, shifted, addend }); // OpIAdd
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn addShiftLeft(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const raw_shift = try self.source(inst.src2, .bits32);
        const sum = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, sum, a, b }); // OpIAdd
        const shift = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, shift, raw_shift, try self.constant(.bits32, 31) }); // OpBitwiseAnd
        const result = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, result, sum, shift }); // OpShiftLeftLogical
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn fixedShiftLeftAdd(self: *Builder, inst: instruction.Instruction, shift_amount: u32) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ // OpShiftLeftLogical
            self.bits_type,
            shifted,
            a,
            try self.constant(.bits32, shift_amount),
        });
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, shifted, b }); // OpIAdd
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn initializeStageInputs(self: *Builder) Error!void {
        // Many SMEM instructions and branch arms share the same captured
        // region. Its base and live descriptor range are immutable for this
        // invocation; entry-block IDs dominate every use, including loops.
        // Payload reads remain at their original instruction sites.
        for (self.scalar_memory_bindings) |region| {
            if (self.scalar_memory_headers.contains(region.descriptor_index)) continue;
            const header = BufferAddress{
                .binding = .{ .resource_sgpr = 0, .descriptor_index = region.descriptor_index },
                .byte_offset = try self.constant(.bits32, 0),
            };
            const extent = try self.bufferExtent(header);
            const base = [2]u32{ try self.loadBufferWord(header, 0), try self.loadBufferWord(header, 1) };
            try self.scalar_memory_headers.put(self.allocator, region.descriptor_index, .{ .base = base, .extent = extent });
        }
        // Snapshot address/length headers are immutable during the dispatch.
        // Load them in the entry block so all FLAT sites and loop iterations
        // can share these IDs, including sites on different branch paths.
        // The fault counter at word 2 remains live and is never hoisted.
        for (self.flat_memory_bindings) |region| {
            const header = BufferAddress{
                .binding = .{ .resource_sgpr = 0, .descriptor_index = region.descriptor_index },
                .byte_offset = try self.constant(.bits32, 0),
            };
            try self.flat_memory_headers.append(self.allocator, .{
                try self.loadBufferWord(header, 0),
                try self.loadBufferWord(header, 1),
                try self.loadBufferWord(header, 3),
            });
        }
        if (self.dynamic_scalar_binding != null) {
            for (self.scalar_specializations, 0..) |scalar, index| {
                if (scalar.producer_pc != null) continue;
                self.registers[scalar.register] = .{
                    .id = try self.dynamicScalar(index),
                    .value_type = .bits32,
                };
            }
        }
        // Descriptor payloads are represented by Vulkan bindings and
        // deliberately removed from scalar specialization. Their remaining
        // bitfield uses still need a deterministic value on paths where no
        // scalar instruction writes the corresponding SGPR. Zero mirrors the
        // unavailable-hardware-register policy used by the pixel prolog. Keep
        // VCC and EXEC untouched: rawSource gives pristine wave masks all ones.
        //
        // A vertex program needs the same treatment for a different reason. On
        // this generation a vertex shader is launched as the ES half of a
        // merged NGG wave, and its prolog reads hardware SGPRs that describe
        // the wave rather than the draw: the merged wave info holds the vertex
        // and primitive counts packed into bitfields. Those registers are not
        // user data, so scalar provenance never resolves them. Everything the
        // prolog derives from them — the GS_ALLOC_REQ payload in M0 and the
        // execution masks that narrow the wave to its live lanes — is dropped
        // here anyway, because Vulkan runs one invocation per vertex and does
        // its own primitive assembly. Leaving them undefined only rejects the
        // shader; zero lets the live part of the program translate. Compute
        // prologs likewise consume hardware wave metadata SGPRs which are not
        // part of USER_DATA; compute built-ins below overwrite the SGPRs that
        // do have a Vulkan equivalent.
        if (self.stage == .fragment or self.stage == .vertex or self.stage == .compute) {
            const zero = try self.constant(.bits32, 0);
            for (0..126) |sgpr| {
                if (sgpr == 106 or sgpr == 107) continue;
                if (self.registers[sgpr].id == 0) {
                    self.registers[sgpr] = .{ .id = zero, .value_type = .bits32 };
                }
            }
        }
        // Seed unused VGPRs with zero so attribute holes / skipped ops do not
        // abort translation with UndefinedRegister during bring-up.
        const zero = try self.constant(.bits32, 0);
        for (0..64) |vgpr| {
            if (self.registers[128 + vgpr].id == 0) {
                self.registers[128 + vgpr] = .{ .id = zero, .value_type = .bits32 };
            }
        }
        if (self.stage == .fragment) {
            if (self.fragment_per_vertex_mask != 0) {
                var next: usize = 0;
                for (0..8) |input| {
                    const bit = @as(u16, 1) << @intCast(input);
                    if (self.fragment_inputs.allocated & bit == 0) continue;
                    const count: usize = if (input == 3) 3 else if (input < 7) 2 else 1;
                    if (self.fragment_inputs.enabled & bit != 0 and (input < 3 or (input >= 4 and input <= 6))) {
                        const bary = self.id();
                        try self.emit(&self.body, 61, &.{ self.vector3_type, bary, self.barycentric_inputs[@intFromBool(input >= 4)] });
                        for (0..2) |component| {
                            const value = self.id();
                            // Guest I/J weight vertices 1/2; vertex 0 has 1-I-J.
                            try self.emit(&self.body, 81, &.{ self.float_type, value, bary, @as(u32, @intCast(component + 1)) });
                            self.registers[128 + next + component] = .{
                                .id = try self.convert(.{ .id = value, .value_type = .float32 }, .bits32),
                                .value_type = .bits32,
                            };
                        }
                    }
                    next += count;
                }
            }
            if (self.fragment_inputs.ancillaryRegister()) |vgpr| {
                // SPI ancillary contains RT array index in bits 16..26.
                var value = try self.constant(.bits32, 0);
                if (self.layer_variable != 0) {
                    const layer = self.id();
                    try self.emit(&self.body, 61, &.{ self.signed_type, layer, self.layer_variable });
                    const bits = try self.convert(.{ .id = layer, .value_type = .sint32 }, .bits32);
                    const masked = self.id();
                    try self.emit(&self.body, 199, &.{ self.bits_type, masked, bits, try self.constant(.bits32, 0x7ff) });
                    value = self.id();
                    try self.emit(&self.body, 196, &.{ self.bits_type, value, masked, try self.constant(.bits32, 16) });
                }
                self.registers[128 + @as(usize, vgpr)] = .{ .id = value, .value_type = .bits32 };
            }
            const positions = self.fragment_inputs.positionRegisters();
            if (self.fragment_inputs.frontFaceRegister()) |vgpr| {
                const facing = self.id();
                const value = self.id();
                try self.emit(&self.body, 61, &.{ self.bool_type, facing, self.front_face_input });
                try self.emit(&self.body, 169, &.{
                    self.bits_type,                                                                                         value,                                                                                                   facing,
                    try self.constant(.bits32, if (self.fragment_inputs.front_face_all_bits) 1 else @bitCast(@as(f32, 1))), try self.constant(.bits32, if (self.fragment_inputs.front_face_all_bits) 0 else @bitCast(@as(f32, -1))),
                });
                // Keep the entry value in the integer register representation
                // so control-flow joins preserve it like every other VGPR.
                self.registers[128 + @as(usize, vgpr)] = .{ .id = value, .value_type = .bits32 };
            }
            var coord: u32 = 0;
            if (self.fragment_depth_output != 0) {
                // A masked or untaken MRTZ export preserves rasterized depth.
                coord = self.id();
                const depth = self.id();
                try self.emit(&self.body, 61, &.{ self.vector4_type, coord, self.frag_coord_input });
                try self.emit(&self.body, 81, &.{ self.float_type, depth, coord, 2 });
                try self.emit(&self.body, 62, &.{ self.fragment_depth_output, depth });
            }
            for (positions, 0..) |register, component| {
                const vgpr = register orelse continue;
                if (coord == 0) {
                    coord = self.id();
                    try self.emit(&self.body, 61, &.{ self.vector4_type, coord, self.frag_coord_input });
                }
                var value = self.id();
                try self.emit(&self.body, 81, &.{ self.float_type, value, coord, @intCast(component) });
                if (component == 3) {
                    // SPI POS_W is clip W: AMD maps load_frag_coord_w_rcp to
                    // the hardware frag_pos[3] argument. Vulkan FragCoord.w
                    // is 1/W, so reconstruct W before seeding the guest VGPR.
                    const reciprocal = self.id();
                    try self.emit(&self.body, 136, &.{ self.float_type, reciprocal, try self.constant(.float32, @bitCast(@as(f32, 1))), value });
                    value = reciprocal;
                }
                // Entry register snapshots feed integer OpPhi nodes at CFG
                // joins, just like the zero and VertexIndex initializers.
                self.registers[128 + @as(usize, vgpr)] = .{
                    .id = try self.convert(.{ .id = value, .value_type = .float32 }, .bits32),
                    .value_type = .bits32,
                };
            }
        }
        if (self.stage == .vertex) {
            // EXP is masked by EXEC on RDNA. Give every Vulkan output a
            // deterministic dormant value so a later export from a disabled
            // lane can preserve it instead of exposing an undefined vertex.
            const zero_float = try self.constant(.float32, @bitCast(@as(f32, 0)));
            const zero_vector = self.id();
            try self.emit(&self.body, 80, &.{
                self.vector4_type,
                zero_vector,
                zero_float,
                zero_float,
                zero_float,
                zero_float,
            }); // OpCompositeConstruct
            try self.emit(&self.body, 62, &.{ self.position_output, zero_vector });
            try self.storeDepthClip(try self.constant(.float32, 0), try self.constant(.float32, 0), null);
            if (self.layer_variable != 0) try self.emit(&self.body, 62, &.{ self.layer_variable, try self.constant(.sint32, 0) });
            if (self.layer_varying_output != 0) try self.emit(&self.body, 62, &.{ self.layer_varying_output, try self.constant(.sint32, 0) });
            for (self.parameter_variables) |variable| {
                if (variable != 0) try self.emit(&self.body, 62, &.{ variable, zero_vector });
            }
        }
        if (self.tessellation_inputs) |tess| {
            const coord = self.id();
            const patch = self.id();
            try self.emit(&self.body, 61, &.{ self.vector3_type, coord, self.tess_coord_input });
            try self.emit(&self.body, 61, &.{ self.bits_type, patch, self.patch_id_input });
            for (tess.coordinate_vgprs, 0..) |vgpr, component| {
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.float_type, value, coord, @intCast(component) });
                self.registers[128 + @as(usize, vgpr)] = .{
                    .id = try self.convert(.{ .id = value, .value_type = .float32 }, .bits32),
                    .value_type = .bits32,
                };
            }
            const patches = try self.constant(.bits32, tess.patches_per_group);
            const relative = self.id();
            try self.emit(&self.body, 137, &.{ self.bits_type, relative, patch, patches }); // UMod
            self.registers[128 + @as(usize, tess.relative_patch_vgpr)] = .{ .id = relative, .value_type = .bits32 };
            self.registers[128 + @as(usize, tess.patch_id_vgpr)] = .{ .id = patch, .value_type = .bits32 };
            if (tess.offchip_offset_sgpr) |sgpr| {
                const group = self.id();
                try self.emit(&self.body, 134, &.{ self.bits_type, group, patch, patches }); // UDiv
                self.registers[sgpr] = .{
                    .id = try self.multiplyBits(group, try self.constant(.bits32, tess.offchip_group_bytes)),
                    .value_type = .bits32,
                };
            }
        }
        if (self.vertex_index_input != 0) {
            const result = self.id();
            try self.emit(&self.body, 61, &.{ self.signed_type, result, self.vertex_index_input }); // OpLoad
            const vgpr = self.vertex_index_vgpr orelse return Error.InvalidStageInterface;
            self.registers[128 + @as(usize, vgpr)] = .{
                .id = try self.convert(.{ .id = result, .value_type = .sint32 }, .bits32),
                .value_type = .bits32,
            };

            // The merged NGG/export ABI receives the vertex and instance ids
            // in v5/v8. An ordinary VS uses v0 and may use v5 as a temporary,
            // so only seed the extra ABI registers for an export shader.
            if (vgpr == 5 and self.instance_index_input != 0) {
                const instance = self.id();
                try self.emit(&self.body, 61, &.{ self.signed_type, instance, self.instance_index_input }); // OpLoad
                self.registers[128 + 8] = .{
                    .id = try self.convert(.{ .id = instance, .value_type = .sint32 }, .bits32),
                    .value_type = .bits32,
                };
            }
        }
        if (self.workgroup_memory_storage_slot != null) {
            const group = self.id();
            const groups = self.id();
            try self.emit(&self.body, 61, &.{ self.vector3_bits_type, group, self.workgroup_id_input });
            try self.emit(&self.body, 61, &.{ self.vector3_bits_type, groups, self.num_workgroups_input });
            var coordinates: [3]u32 = undefined;
            var dimensions: [2]u32 = undefined;
            for (&coordinates, 0..) |*value, component| {
                value.* = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, value.*, group, @intCast(component) });
            }
            for (&dimensions, 0..) |*value, component| {
                value.* = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, value.*, groups, @intCast(component) });
            }
            const row = try self.addBits(coordinates[1], try self.multiplyBits(coordinates[2], dimensions[1]));
            const linear = try self.addBits(coordinates[0], try self.multiplyBits(row, dimensions[0]));
            self.workgroup_storage_base = try self.multiplyBits(linear, try self.constant(.bits32, self.workgroup_memory_words * 4));
        }
        const inputs = self.compute_inputs orelse return;
        if (self.workgroup_id_input != 0) {
            const vector = self.id();
            try self.emit(&self.body, 61, &.{ self.vector3_bits_type, vector, self.workgroup_id_input }); // OpLoad
            for (inputs.workgroup_id_sgprs, 0..) |maybe_register, component| {
                const register = maybe_register orelse continue;
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, value, vector, @intCast(component) }); // OpCompositeExtract
                self.registers[register] = .{ .id = value, .value_type = .bits32 };
            }
        }
        if (self.local_invocation_id_input != 0) {
            const vector = self.id();
            try self.emit(&self.body, 61, &.{ self.vector3_bits_type, vector, self.local_invocation_id_input }); // OpLoad
            if (std.meta.eql(self.local_size, self.physical_local_size)) {
                for (0..inputs.local_invocation_id_components) |component| {
                    const value = self.id();
                    try self.emit(&self.body, 81, &.{ self.bits_type, value, vector, @intCast(component) }); // OpCompositeExtract
                    self.registers[128 + component] = .{ .id = value, .value_type = .bits32 };
                }
            } else {
                var coordinates: [3]u32 = undefined;
                for (&coordinates, 0..) |*value, component| {
                    value.* = self.id();
                    try self.emit(&self.body, 81, &.{ self.bits_type, value.*, vector, @intCast(component) });
                }
                const row = try self.addBits(coordinates[1], try self.multiplyBits(coordinates[2], try self.constant(.bits32, self.physical_local_size[1])));
                var linear = try self.addBits(coordinates[0], try self.multiplyBits(row, try self.constant(.bits32, self.physical_local_size[0])));
                for (0..inputs.local_invocation_id_components) |component| {
                    const extent = try self.constant(.bits32, self.local_size[component]);
                    const value = self.id();
                    try self.emit(&self.body, 137, &.{ self.bits_type, value, linear, extent }); // OpUMod
                    self.registers[128 + component] = .{ .id = value, .value_type = .bits32 };
                    if (component + 1 < inputs.local_invocation_id_components) {
                        const next = self.id();
                        try self.emit(&self.body, 134, &.{ self.bits_type, next, linear, extent }); // OpUDiv
                        linear = next;
                    }
                }
            }
        }
        if (inputs.threadgroup_size_sgpr) |register| {
            const xy = std.math.mul(u32, self.local_size[0], self.local_size[1]) catch return Error.InvalidStageInterface;
            const size = std.math.mul(u32, xy, self.local_size[2]) catch return Error.InvalidStageInterface;
            self.registers[register] = .{ .id = try self.constant(.bits32, size), .value_type = .bits32 };
        }
    }

    fn bitfieldMask(self: *Builder, inst: instruction.Instruction) Error!void {
        // S_BFM_B32 creates a run of src0 low bits and then shifts it by src1.
        // RDNA masks both operands to five bits; keeping the two shifts separate
        // also gives the required truncation when the field crosses bit 31.
        const count_raw = try self.source(inst.src0, .bits32);
        const offset_raw = try self.source(inst.src1, .bits32);
        const count = try self.andBits(count_raw, 31);
        const offset = try self.andBits(offset_raw, 31);
        const one = try self.constant(.bits32, 1);
        const shifted_one = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted_one, one, count }); // OpShiftLeftLogical
        const low_mask = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, low_mask, shifted_one, one }); // OpISub
        const result = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, result, low_mask, offset }); // OpShiftLeftLogical
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn scalarBitfieldExtract(self: *Builder, inst: instruction.Instruction) Error!void {
        // SOP2 packs OFFSET in bits 4:0 and WIDTH in bits 22:16 of src1.
        // Unlike V_BFE, there is no third source operand.
        const value = try self.source(inst.src0, .bits32);
        const field = try self.source(inst.src1, .bits32);
        const offset = try self.andBits(field, 31);
        const shifted_field = self.id();
        try self.emit(&self.body, 194, &.{
            self.bits_type,
            shifted_field,
            field,
            try self.constant(.bits32, 16),
        }); // OpShiftRightLogical
        const width = try self.andBits(shifted_field, 0x7f);
        const result = self.id();
        try self.emit(&self.body, 203, &.{ self.bits_type, result, value, offset, width }); // OpBitFieldUExtract
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn shiftRightLogical64(self: *Builder, value: [2]u32, offset: u32) Error![2]u32 {
        const within_dword = try self.andBits(offset, 31);
        const offset_lt_32 = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            offset_lt_32,
            offset,
            try self.constant(.bits32, 32),
        }); // OpULessThan
        const offset_is_zero = self.id();
        try self.emit(&self.body, 170, &.{
            self.bool_type,
            offset_is_zero,
            offset,
            try self.constant(.bits32, 0),
        }); // OpIEqual
        const low_right = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, low_right, value[0], within_dword });
        const high_right = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, high_right, value[1], within_dword });
        const raw_carry_shift = self.id();
        try self.emit(&self.body, 130, &.{
            self.bits_type,
            raw_carry_shift,
            try self.constant(.bits32, 32),
            within_dword,
        });
        const carry_shift = try self.andBits(raw_carry_shift, 31);
        const carry = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, carry, value[1], carry_shift });
        const merged_low = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, merged_low, low_right, carry });
        const below_32_low = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            below_32_low,
            offset_is_zero,
            low_right,
            merged_low,
        });
        const zero = try self.constant(.bits32, 0);
        const result_low = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result_low,
            offset_lt_32,
            below_32_low,
            high_right,
        });
        const result_high = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result_high,
            offset_lt_32,
            high_right,
            zero,
        });
        return .{ result_low, result_high };
    }

    fn shiftLeftLogical64(self: *Builder, value: [2]u32, offset: u32) Error![2]u32 {
        const within_dword = try self.andBits(offset, 31);
        const offset_lt_32 = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            offset_lt_32,
            offset,
            try self.constant(.bits32, 32),
        }); // OpULessThan
        const offset_is_zero = self.id();
        try self.emit(&self.body, 170, &.{
            self.bool_type,
            offset_is_zero,
            offset,
            try self.constant(.bits32, 0),
        }); // OpIEqual
        const low_left = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, low_left, value[0], within_dword });
        const high_left = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, high_left, value[1], within_dword });
        const raw_carry_shift = self.id();
        try self.emit(&self.body, 130, &.{
            self.bits_type,
            raw_carry_shift,
            try self.constant(.bits32, 32),
            within_dword,
        });
        const carry_shift = try self.andBits(raw_carry_shift, 31);
        const carry = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, carry, value[0], carry_shift });
        const merged_high = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, merged_high, high_left, carry });
        const below_32_high = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            below_32_high,
            offset_is_zero,
            high_left,
            merged_high,
        });
        const zero = try self.constant(.bits32, 0);
        const result_low = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result_low, offset_lt_32, low_left, zero });
        const result_high = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result_high,
            offset_lt_32,
            below_32_high,
            low_left,
        });
        return .{ result_low, result_high };
    }

    fn rightAlignedMask64(self: *Builder, count: u32) Error![2]u32 {
        const thirty_two = try self.constant(.bits32, 32);
        const count_lt_32 = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, count_lt_32, count, thirty_two }); // OpULessThan
        const count_gt_32 = self.id();
        try self.emit(&self.body, 172, &.{ self.bool_type, count_gt_32, count, thirty_two }); // OpUGreaterThan
        const low_count = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, low_count, count_lt_32, count, thirty_two });
        const high_base = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, high_base, count, thirty_two });
        const zero = try self.constant(.bits32, 0);
        const high_count = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, high_count, count_gt_32, high_base, zero });
        const full = try self.constant(.bits32, 0xffff_ffff);
        const low = self.id();
        try self.emit(&self.body, 201, &.{ self.bits_type, low, zero, full, zero, low_count }); // OpBitFieldInsert
        const high = self.id();
        try self.emit(&self.body, 201, &.{ self.bits_type, high, zero, full, zero, high_count });
        return .{ low, high };
    }

    /// S_BFM_B64: a run of `src0` low bits, shifted up by `src1`.
    ///
    /// A shader that builds a resource descriptor out of immediates rather
    /// than loading one reaches this instruction, so leaving it untranslated
    /// costs the whole program rather than one value.
    fn bitfieldMask64(self: *Builder, inst: instruction.Instruction) Error!void {
        const count_raw = try self.source(inst.src0, .bits32);
        const offset_raw = try self.source(inst.src1, .bits32);
        const count = try self.andBits(count_raw, 63);
        const offset = try self.andBits(offset_raw, 63);
        const mask = try self.rightAlignedMask64(count);
        const result = try self.shiftLeftLogical64(mask, offset);
        try self.destinationPair(inst.dst, result);
    }

    fn shiftLeft64(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourcePair(inst.src0);
        const raw_offset = try self.source(inst.src1, .bits32);
        const offset = try self.andBits(raw_offset, 63);
        const result = try self.shiftLeftLogical64(value, offset);
        try self.destinationPair(inst.dst, result);
        try self.updateSccFromPair(result);
    }

    fn shiftRight64(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourcePair(inst.src0);
        const raw_offset = try self.source(inst.src1, .bits32);
        const offset = try self.andBits(raw_offset, 63);
        const result = try self.shiftRightLogical64(value, offset);
        try self.destinationPair(inst.dst, result);
        try self.updateSccFromPair(result);
    }

    fn scalarBitfieldExtract64(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.sourcePair(inst.src0);
        const field = try self.source(inst.src1, .bits32);
        const offset = try self.andBits(field, 63);
        const shifted_field = self.id();
        try self.emit(&self.body, 194, &.{
            self.bits_type,
            shifted_field,
            field,
            try self.constant(.bits32, 16),
        });
        const raw_count = try self.andBits(shifted_field, 0x7f);
        const available = self.id();
        try self.emit(&self.body, 130, &.{
            self.bits_type,
            available,
            try self.constant(.bits32, 64),
            offset,
        });
        const use_raw_count = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, use_raw_count, raw_count, available });
        const count = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, count, use_raw_count, raw_count, available });
        const shifted = try self.shiftRightLogical64(value, offset);
        const mask = try self.rightAlignedMask64(count);
        var result: [2]u32 = undefined;
        for (0..2) |index| {
            result[index] = self.id();
            try self.emit(&self.body, 199, &.{ self.bits_type, result[index], shifted[index], mask[index] });
        }
        try self.destinationPair(inst.dst, result);
    }

    fn integerToFloat(self: *Builder, inst: instruction.Instruction, signed: bool) Error!void {
        const source_type: ValueType = if (signed) .sint32 else .bits32;
        const source_id = try self.source(inst.src0, source_type);
        const result = self.id();
        try self.emit(&self.body, if (signed) 111 else 112, &.{ self.float_type, result, source_id });
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    /// V_CVT_F32_UBYTE<n>: one byte of a packed dword as a float.
    ///
    /// Vertex colours and other normalized attributes arrive packed four to a
    /// dword, and this is how a shader takes them apart. All four selectors
    /// belong together — a program that unpacks a colour uses every one of
    /// them, so supporting only some translates none of them.
    fn unsignedByteToFloat(self: *Builder, inst: instruction.Instruction, byte_index: u5) Error!void {
        const packed_value = try self.source(inst.src0, .bits32);
        const shifted = if (byte_index == 0) packed_value else blk: {
            const result = self.id();
            try self.emit(&self.body, 194, &.{
                self.bits_type,
                result,
                packed_value,
                try self.constant(.bits32, @as(u32, byte_index) * 8),
            }); // OpShiftRightLogical
            break :blk result;
        };
        const byte_value = try self.andBits(shifted, 0xff);
        const result = self.id();
        try self.emit(&self.body, 112, &.{ self.float_type, result, byte_value }); // OpConvertUToF
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn floatToInteger(self: *Builder, inst: instruction.Instruction, signed: bool) Error!void {
        const source_id = try self.source(inst.src0, .float32);
        const result = self.id();
        const destination_type: ValueType = if (signed) .sint32 else .bits32;
        try self.emit(&self.body, if (signed) 110 else 109, &.{
            self.typeId(destination_type),
            result,
            source_id,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = destination_type });
    }

    fn floatFloorToSignedInteger(self: *Builder, inst: instruction.Instruction) Error!void {
        const source_id = try self.source(inst.src0, .float32);
        const floored = self.id();
        try self.emit(&self.body, 12, &.{ // GLSL.std.450 Floor
            self.float_type,
            floored,
            self.ensureGlslStd450(),
            8,
            source_id,
        });
        const result = self.id();
        try self.emit(&self.body, 110, &.{ self.signed_type, result, floored }); // OpConvertFToS
        try self.destination(inst.dst, .{ .id = result, .value_type = .sint32 });
    }

    /// Converts the signed low nibble to the fractional interpolation offset
    /// used by GFX10: sign_extend(src[3:0]) / 16.0.
    fn i4ToOffsetFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const raw = try self.source(inst.src0, .bits32);
        const extended = try self.signExtendBits(try self.andBits(raw, 0xf), 4);
        const as_float = try self.signedBitsToFloat(extended);
        const result = try self.divideFloat(as_float, 16.0);
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn multiplyLegacyFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .float32);
        const b = try self.source(inst.src1, .float32);
        const zero = try self.constant(.float32, 0);
        // DX9 multiplication returns +0 for either signed zero, even against infinity or NaN.
        const a_zero = try self.floatCompareValue(180, a, zero); // OpFOrdEqual
        const b_zero = try self.floatCompareValue(180, b, zero);
        const any_zero = self.id();
        try self.emit(&self.body, 166, &.{ self.bool_type, any_zero, a_zero, b_zero }); // OpLogicalOr
        const result = try self.selectFloatValue(any_zero, zero, try self.floatMultiplyValue(a, b));
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn madFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        // dst = src0 * src1 + src2
        const a = try self.source(inst.src0, .float32);
        const b = try self.source(inst.src1, .float32);
        const c = try self.source(inst.src2, .float32);
        const product = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, product, a, b }); // OpFMul
        const result = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, result, product, c }); // OpFAdd
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn fmaFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        const mixed = inst.family == .vop3p;
        const a = if (mixed) try self.mixSourceF32(inst.src0) else try self.source(inst.src0, .float32);
        const b = if (mixed) try self.mixSourceF32(inst.src1) else try self.source(inst.src1, .float32);
        const c = if (mixed) try self.mixSourceF32(inst.src2) else try self.source(inst.src2, .float32);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ // GLSL.std.450 Fma
            self.float_type,
            result,
            self.ensureGlslStd450(),
            50,
            a,
            b,
            c,
        });
        if (inst.opcode == .v_mad_mixlo_f16 or inst.opcode == .v_mad_mixhi_f16) {
            // MIX writes a single half. The partial-register path preserves the
            // other half without requiring an initialized destination as input.
            var half = inst.dst;
            half.sdwa_sel = if (inst.opcode == .v_mad_mixhi_f16) 5 else 4;
            half.sdwa_dst_unused = 2;
            return self.destinationF16(half, result);
        }
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn ensureFloat64(self: *Builder) Error!u32 {
        if (!self.allow_float64) return Error.UnsupportedOpcode;
        if (self.float64_type == 0) {
            self.float64_type = self.id();
            try self.emit(&self.declarations, 22, &.{ self.float64_type, 64 }); // OpTypeFloat
        }
        return self.float64_type;
    }

    fn registerPairOperands(op: operand.Operand) Error![2]operand.Operand {
        if ((op.kind != .vgpr and op.kind != .sgpr) or
            (op.kind == .vgpr and op.reg >= 255) or
            (op.kind == .sgpr and op.reg >= 127) or
            op.dpp or op.dpp8 or op.sdwa_sel != 6)
        {
            return Error.UnsupportedOpcode;
        }
        var low = op;
        low.absolute = false;
        low.negate = false;
        low.clamp = false;
        low.omod = 0;
        var high = low;
        high.reg += 1;
        return .{ low, high };
    }

    /// Reconstruct an RDNA f64 source from the little-endian bit pattern held
    /// in two consecutive scalar or vector registers.
    fn sourceFloat64(self: *Builder, op: operand.Operand) Error!u32 {
        const f64_type = try self.ensureFloat64();
        var value = switch (op.kind) {
            .vgpr, .sgpr => blk: {
                const pair = try registerPairOperands(op);
                const words_type = try self.ensureBitsVec2();
                const words = self.id();
                try self.emit(&self.body, 80, &.{
                    words_type,
                    words,
                    try self.rawSource(pair[0]),
                    try self.rawSource(pair[1]),
                }); // OpCompositeConstruct
                const result = self.id();
                try self.emit(&self.body, 124, &.{ f64_type, result, words }); // OpBitcast
                break :blk result;
            },
            .float_inline_constant => blk: {
                var plain = op;
                plain.absolute = false;
                plain.negate = false;
                const source_id = try self.source(plain, .float32);
                const result = self.id();
                try self.emit(&self.body, 115, &.{ f64_type, result, source_id }); // OpFConvert
                break :blk result;
            },
            .integer_inline_constant => blk: {
                var plain = op;
                plain.absolute = false;
                plain.negate = false;
                const source_id = try self.source(plain, .sint32);
                const result = self.id();
                try self.emit(&self.body, 111, &.{ f64_type, result, source_id }); // OpConvertSToF
                break :blk result;
            },
            else => return Error.UnsupportedOpcode,
        };
        if (op.absolute) {
            const absolute = self.id();
            try self.emit(&self.body, 12, &.{ f64_type, absolute, self.ensureGlslStd450(), 4, value }); // FAbs
            value = absolute;
        }
        if (op.negate) {
            const negated = self.id();
            try self.emit(&self.body, 127, &.{ f64_type, negated, value }); // OpFNegate
            value = negated;
        }
        return value;
    }

    fn destinationFloat64(self: *Builder, op: operand.Operand, value: u32) Error!void {
        if (op.clamp or op.omod != 0) return Error.UnsupportedOpcode;
        const pair = try registerPairOperands(op);
        const words_type = try self.ensureBitsVec2();
        const words = self.id();
        try self.emit(&self.body, 124, &.{ words_type, words, value }); // OpBitcast
        const low = self.id();
        try self.emit(&self.body, 81, &.{ self.bits_type, low, words, 0 }); // OpCompositeExtract
        const high = self.id();
        try self.emit(&self.body, 81, &.{ self.bits_type, high, words, 1 }); // OpCompositeExtract
        try self.destination(pair[0], .{ .id = low, .value_type = .bits32 });
        try self.destination(pair[1], .{ .id = high, .value_type = .bits32 });
    }

    fn signedIntegerToFloat64(self: *Builder, inst: instruction.Instruction) Error!void {
        const f64_type = try self.ensureFloat64();
        const source_id = try self.source(inst.src0, .sint32);
        const result = self.id();
        try self.emit(&self.body, 111, &.{ f64_type, result, source_id }); // OpConvertSToF
        try self.destinationFloat64(inst.dst, result);
    }

    fn float64ToFloat32(self: *Builder, inst: instruction.Instruction) Error!void {
        const source_id = try self.sourceFloat64(inst.src0);
        const result = self.id();
        try self.emit(&self.body, 115, &.{ self.float_type, result, source_id }); // OpFConvert
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    fn inverseSqrtFloat64(self: *Builder, inst: instruction.Instruction) Error!void {
        const f64_type = try self.ensureFloat64();
        const source_id = try self.sourceFloat64(inst.src0);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ f64_type, result, self.ensureGlslStd450(), 32, source_id });
        try self.destinationFloat64(inst.dst, result);
    }

    fn multiplyFloat64(self: *Builder, inst: instruction.Instruction) Error!void {
        const f64_type = try self.ensureFloat64();
        const a = try self.sourceFloat64(inst.src0);
        const b = try self.sourceFloat64(inst.src1);
        const result = self.id();
        try self.emit(&self.body, 133, &.{ f64_type, result, a, b }); // OpFMul
        try self.destinationFloat64(inst.dst, result);
    }

    fn fmaFloat64(self: *Builder, inst: instruction.Instruction) Error!void {
        const f64_type = try self.ensureFloat64();
        const a = try self.sourceFloat64(inst.src0);
        const b = try self.sourceFloat64(inst.src1);
        const c = try self.sourceFloat64(inst.src2);
        const result = self.id();
        try self.emit(&self.body, 12, &.{ f64_type, result, self.ensureGlslStd450(), 50, a, b, c });
        try self.destinationFloat64(inst.dst, result);
    }

    fn macFloat(self: *Builder, inst: instruction.Instruction) Error!void {
        // dst = src0 * src1 + dst
        const a = try self.source(inst.src0, .float32);
        const b = try self.source(inst.src1, .float32);
        const acc = try self.source(inst.dst, .float32);
        const product = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, product, a, b }); // OpFMul
        const result = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, result, product, acc }); // OpFAdd
        try self.destination(inst.dst, .{ .id = result, .value_type = .float32 });
    }

    /// Ensure a float2 vector type exists (shared with sampled-image coords).
    fn ensureFloatVec2(self: *Builder) Error!u32 {
        if (self.vector2_type == 0) {
            self.vector2_type = self.id();
            try self.emit(&self.declarations, 23, &.{ self.vector2_type, self.float_type, 2 }); // OpTypeVector
        }
        return self.vector2_type;
    }

    fn ensureFloatVec3(self: *Builder) Error!u32 {
        if (self.vector3_type == 0) {
            self.vector3_type = self.id();
            try self.emit(&self.declarations, 23, &.{ self.vector3_type, self.float_type, 3 }); // OpTypeVector
        }
        return self.vector3_type;
    }

    fn ensureSignedVec2(self: *Builder) Error!u32 {
        if (self.vector2_signed_type == 0) {
            self.vector2_signed_type = self.id();
            try self.emit(&self.declarations, 23, &.{ self.vector2_signed_type, self.signed_type, 2 }); // OpTypeVector
        }
        return self.vector2_signed_type;
    }

    fn ensureBitsVec2(self: *Builder) Error!u32 {
        if (self.vector2_bits_type == 0) {
            self.vector2_bits_type = self.id();
            try self.emit(&self.declarations, 23, &.{ self.vector2_bits_type, self.bits_type, 2 }); // OpTypeVector
        }
        return self.vector2_bits_type;
    }

    fn ensureBitsVec3(self: *Builder) Error!u32 {
        if (self.vector3_bits_type == 0) {
            self.vector3_bits_type = self.id();
            try self.emit(&self.declarations, 23, &.{ self.vector3_bits_type, self.bits_type, 3 }); // OpTypeVector
        }
        return self.vector3_bits_type;
    }

    /// SPIR-V requires structurally identical scalar/vector types to be
    /// declared only once. Storage-image descriptors frequently use the same
    /// texel component type at many bindings, so share their vec4 declaration
    /// with sampled-image and stage-interface types where possible.
    fn ensureVec4(self: *Builder, value_type: ValueType) Error!u32 {
        const cached = switch (value_type) {
            .float32 => &self.vector4_type,
            .sint32 => &self.vector4_signed_type,
            .bits32 => &self.vector4_bits_type,
        };
        if (cached.* == 0) {
            cached.* = self.id();
            try self.emit(&self.declarations, 23, &.{ cached.*, self.typeId(value_type), 4 }); // OpTypeVector
        }
        return cached.*;
    }

    /// Ensure GLSL.std.450 is imported; assemble() places OpExtInstImport
    /// before the memory model when this id is non-zero.
    fn ensureGlslStd450(self: *Builder) u32 {
        if (self.glsl_std_450 == 0) self.glsl_std_450 = self.id();
        return self.glsl_std_450;
    }

    /// Make finite f32 values exactly representable in f16 by discarding the
    /// bits below its precision. This implements RTZ before PackHalf2x16,
    /// whose conversion does not promise the guest's rounding mode.
    fn truncateToHalfPrecision(self: *Builder, value: u32) Error!u32 {
        const bits = try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
        const magnitude = try self.andBits(bits, 0x7fffffff);
        const sign = try self.andBits(bits, 0x80000000);
        const exponent = try self.shiftRightBits(magnitude, 23);
        const limited_exponent = try self.glslBinaryValue(38, .bits32, exponent, try self.constant(.bits32, 113)); // UMin
        const discarded = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, discarded, try self.constant(.bits32, 126), limited_exponent });
        const shift = try self.glslBinaryValue(38, .bits32, discarded, try self.constant(.bits32, 24));
        const shifted = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shifted, magnitude, shift });
        const truncated = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, truncated, shifted, shift });
        const underflow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, underflow, magnitude, try self.constant(.bits32, 0x33800000) });
        const small = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, small, underflow, try self.constant(.bits32, 0), truncated });
        const finite = try self.glslBinaryValue(38, .bits32, small, try self.constant(.bits32, 0x477fe000)); // max finite f16
        const nonfinite = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, nonfinite, magnitude, try self.constant(.bits32, 0x7f800000) });
        const selected = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, selected, nonfinite, magnitude, finite });
        const signed = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, signed, sign, selected });
        return self.convert(.{ .id = signed, .value_type = .bits32 }, .float32);
    }

    /// Pack two f32 into IEEE f16 halves without requiring Float16 support.
    /// Only CVT_PKRTZ overrides rounding; PACK_B32_F16 retains its old path.
    fn packHalf2x16(self: *Builder, inst: instruction.Instruction) Error!void {
        var a = try self.source(inst.src0, .float32);
        var b = try self.source(inst.src1, .float32);
        if (inst.opcode == .v_cvt_pkrtz_f16_f32) {
            a = try self.truncateToHalfPrecision(a);
            b = try self.truncateToHalfPrecision(b);
        }
        const vector_type = try self.ensureFloatVec2();
        const pair = self.id();
        try self.emit(&self.body, 80, &.{ vector_type, pair, a, b }); // OpCompositeConstruct
        const result = self.id();
        try self.emit(&self.body, 12, &.{
            self.bits_type,
            result,
            self.ensureGlslStd450(),
            58, // PackHalf2x16
            pair,
        });
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn exportValue(self: *Builder, inst: instruction.Instruction) Error!void {
        return self.exportValueWithBits(inst, null);
    }

    fn exportSource(self: *Builder, source_op: operand.Operand, expected: ValueType, captured: ?u32) Error!u32 {
        const bits = captured orelse return self.source(source_op, expected);
        if (expected == .bits32) return bits;
        const result = self.id();
        try self.emit(&self.body, 124, &.{ self.typeId(expected), result, bits }); // OpBitcast
        return result;
    }

    fn exportValueWithBits(self: *Builder, inst: instruction.Instruction, captured: ?[4]u32) Error!void {
        if (self.fragment_valid_mask != 0 and inst.export_valid_mask) {
            const enabled = (try self.laneEnabled()) orelse try self.constantBool(true);
            try self.emit(&self.body, 62, &.{ self.fragment_valid_mask, enabled });
        }
        // A null export can still publish the valid mask, but writes no color.
        if (self.stage == .fragment and inst.export_enable == 0) return;
        if (self.stage == .fragment and inst.export_target == 8) {
            // MRTZ X carries depth. Y/Z are stencil/sample coverage, not color.
            if (inst.export_enable & 1 == 0 or self.fragment_depth_output == 0) return;
            var depth = try self.source(inst.src0, .float32);
            if (try self.laneEnabled()) |enabled| {
                const previous = self.id();
                const selected = self.id();
                try self.emit(&self.body, 61, &.{ self.float_type, previous, self.fragment_depth_output });
                try self.emit(&self.body, 169, &.{ self.float_type, selected, enabled, depth, previous });
                depth = selected;
            }
            try self.emit(&self.body, 62, &.{ self.fragment_depth_output, depth });
            return;
        }
        if (self.stage == .vertex and self.layer_variable != 0 and inst.export_target == 0x0d and inst.export_enable & 4 != 0) {
            var layer = try self.exportSource(inst.src2, .sint32, if (captured) |bits| bits[2] else null);
            if (try self.laneEnabled()) |enabled| {
                const previous = self.id();
                const selected = self.id();
                try self.emit(&self.body, 61, &.{ self.signed_type, previous, self.layer_variable });
                try self.emit(&self.body, 169, &.{ self.signed_type, selected, enabled, layer, previous });
                layer = selected;
            }
            try self.emit(&self.body, 62, &.{ self.layer_variable, layer });
            if (self.layer_varying_output != 0) try self.emit(&self.body, 62, &.{ self.layer_varying_output, layer });
            return;
        }
        if (self.vector4_type == 0) return Error.UnsupportedOpcode;
        const output = switch (self.stage) {
            // GFX10 export targets: POS0 is 0x0c and PARAM0..31 are
            // 0x20..0x3f. PARAM values become ordinary Vulkan locations and
            // are interpolated by the rasterizer for the fragment stage.
            .vertex => if (inst.export_target == 0x0c or inst.export_target == 0)
                self.position_output
            else if (inst.export_target >= 0x20)
                self.vertexParameterOutput(inst.export_target - 0x20)
            else
                0,
            .fragment => if (inst.export_target < self.color_outputs.len)
                self.color_outputs[inst.export_target]
            else
                0,
            .compute => 0,
        };
        if (output == 0) {
            // Skip secondary position, primitive and null exports rather than
            // aborting the complete shader.
            return;
        }
        const is_position = output == self.position_output;
        const packed_unorm = self.stage == .fragment and self.color_export_types[inst.export_target] == .r11g11b10_unorm;
        if (self.stage == .fragment and self.color_export_types[inst.export_target] != .float32 and !packed_unorm) {
            return self.exportIntegerColor(inst, output);
        }
        const zero = try self.constant(.float32, @bitCast(@as(f32, 0)));
        const one = try self.constant(.float32, @bitCast(@as(f32, 1)));
        const x: u32, const y: u32, const z: u32, const w: u32 = if (inst.export_compressed) blk: {
            const xy_bits = try self.source(inst.src0, .bits32);
            const zw_bits = try self.source(inst.src1, .bits32);
            // SPI_SHADER_COL_FORMAT describes the payload independently of the attachment.
            const format = if (self.stage == .fragment) self.packed_color_exports[inst.export_target] else .float16;
            const cx, const cy = try self.unpackColorPair(xy_bits, format);
            const cz, const cw = try self.unpackColorPair(zw_bits, format);
            break :blk .{
                if (inst.export_enable & 1 != 0) cx else zero,
                if (inst.export_enable & 2 != 0) cy else zero,
                if (inst.export_enable & 4 != 0) cz else zero,
                if (inst.export_enable & 8 != 0) cw else if (is_position) one else zero,
            };
        } else .{
            // Uncompressed: one f32 per channel from src0..src3.
            if (inst.export_enable & 1 != 0) try self.exportSource(inst.src0, .float32, if (captured) |bits| bits[0] else null) else zero,
            if (inst.export_enable & 2 != 0) try self.exportSource(inst.src1, .float32, if (captured) |bits| bits[1] else null) else zero,
            if (inst.export_enable & 4 != 0) try self.exportSource(inst.src2, .float32, if (captured) |bits| bits[2] else null) else zero,
            if (inst.export_enable & 8 != 0)
                try self.exportSource(inst.src3, .float32, if (captured) |bits| bits[3] else null)
            else if (is_position)
                one
            else
                zero,
        };
        // Preserve an explicitly exported W=0. The guest uses it to reject
        // inactive NGG/instanced vertices during homogeneous clipping;
        // replacing it with one turns those dormant records into enormous
        // screen-covering triangles.
        const out_w = w;
        var out_z = z;
        if (is_position) if (self.vertex_depth_transform) |transform| {
            if (transform.scale != 1) {
                out_z = self.id();
                try self.emit(&self.body, 133, &.{ self.float_type, out_z, z, try self.constant(.float32, @bitCast(transform.scale)) });
            }
            if (transform.offset != 0) {
                const offset = self.id();
                try self.emit(&self.body, 133, &.{ self.float_type, offset, w, try self.constant(.float32, @bitCast(transform.offset)) });
                const sum = self.id();
                try self.emit(&self.body, 129, &.{ self.float_type, sum, out_z, offset });
                out_z = sum;
            }
        };
        if (is_position and self.convert_negative_one_to_one_depth) {
            // Vulkan clips Z to 0..W. The guest's OpenGL-style convention
            // clips to -W..W, so preserve its NDC depth with
            // z_vk = 0.5 * (z_guest + w).
            const sum = self.id();
            try self.emit(&self.body, 129, &.{ self.float_type, sum, z, out_w }); // OpFAdd
            const converted = self.id();
            try self.emit(&self.body, 133, &.{
                self.float_type,
                converted,
                sum,
                try self.constant(.float32, @bitCast(@as(f32, 0.5))),
            }); // OpFMul
            out_z = converted;
        }
        var components = [4]u32{ x, y, out_z, out_w };
        if (is_position and self.flip_vertex_y) components[1] = try self.floatNegateValue(y);
        if (self.stage == .fragment and inst.export_target < self.color_export_mappings.len) {
            components = remapColorExportComponents(
                components,
                self.color_export_mappings[inst.export_target],
            );
        }
        const output_vector_type = if (packed_unorm) try self.ensureVec4(.bits32) else self.vector4_type;
        if (packed_unorm) {
            const blend_word = if (inst.export_target < self.packed_unorm_blend.len)
                self.packed_unorm_blend[inst.export_target]
            else
                0;
            if (blend_word & 1 != 0) try self.blendPackedUnormRgb(&components, blend_word);
            const packed_word = try self.packR11G11B10Unorm(components);
            const bits_zero = try self.constant(.bits32, 0);
            components = .{ packed_word, bits_zero, bits_zero, bits_zero };
        }
        const vector = self.id();
        try self.emit(&self.body, 80, &.{
            output_vector_type,
            vector,
            components[0],
            components[1],
            components[2],
            components[3],
        }); // OpCompositeConstruct
        var exported = vector;
        const lane_enabled = try self.laneEnabled();
        if (lane_enabled) |enabled| {
            const current = self.id();
            try self.emit(&self.body, 61, &.{ output_vector_type, current, output }); // OpLoad
            const selected = self.id();
            try self.emit(&self.body, 169, &.{ output_vector_type, selected, enabled, vector, current }); // OpSelect
            exported = selected;
        }
        try self.emit(&self.body, 62, &.{ output, exported }); // OpStore
        if (is_position) try self.storeDepthClip(z, w, lane_enabled);
        if (self.stage == .vertex and inst.export_target >= 0x20 and inst.export_target < 0x40) {
            const targets = self.vertex_parameter_targets[inst.export_target - 0x20];
            for (self.parameter_variables, 0..) |variable, location| {
                if (variable != 0 and variable != output and targets & (@as(u32, 1) << @intCast(location)) != 0)
                    try self.emit(&self.body, 62, &.{ variable, exported });
            }
        }
    }

    fn storeDepthClip(self: *Builder, z: u32, w: u32, enabled: ?u32) Error!void {
        const transform = self.vertex_depth_transform orelse return;
        var near = z;
        if (transform.negative_one_to_one) {
            near = self.id();
            try self.emit(&self.body, 129, &.{ self.float_type, near, z, w });
        }
        const far = self.id();
        try self.emit(&self.body, 131, &.{ self.float_type, far, w, z });
        for ([_]u32{ near, far }, 0..) |distance, i| {
            const pointer = self.id();
            try self.emit(&self.body, 65, &.{ self.output_float_pointer, pointer, self.depth_clip_output, try self.constant(.bits32, @intCast(i)) });
            var value = distance;
            if (enabled) |condition| {
                const old = self.id();
                value = self.id();
                try self.emit(&self.body, 61, &.{ self.float_type, old, pointer });
                try self.emit(&self.body, 169, &.{ self.float_type, value, condition, distance, old });
            }
            try self.emit(&self.body, 62, &.{ pointer, value });
        }
    }

    fn storeZeroPositionClip(self: *Builder, position: u32) Error!void {
        if (self.zero_position_clip_output == 0) return;
        const zero = try self.constant(.float32, 0);
        var all_zero: u32 = 0;
        for (0..4) |component| {
            const value = self.id();
            const equal = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, value, position, @intCast(component) });
            try self.emit(&self.body, 180, &.{ self.bool_type, equal, value, zero }); // FOrdEqual (+/-0)
            if (all_zero == 0) {
                all_zero = equal;
            } else {
                const both = self.id();
                try self.emit(&self.body, 167, &.{ self.bool_type, both, all_zero, equal });
                all_zero = both;
            }
        }
        const distance = self.id();
        const pointer = self.id();
        try self.emit(&self.body, 169, &.{ self.float_type, distance, all_zero, try self.constant(.float32, @bitCast(@as(f32, -1))), zero });
        try self.emit(&self.body, 65, &.{ self.output_float_pointer, pointer, self.zero_position_clip_output, try self.constant(.bits32, 0) });
        try self.emit(&self.body, 62, &.{ pointer, distance });
    }

    fn declarePackedUnormFeedback(self: *Builder) Error!void {
        const runtime_words = self.id();
        const block = self.id();
        const block_pointer = self.id();
        self.packed_feedback_word_pointer = self.id();
        self.packed_feedback_buffer = self.id();
        // Words 0..7 are pitches, 8..15 are base word offsets, pixels follow.
        // Pitch and base stay in the buffer so one shader covers every size.
        try self.emit(&self.annotations, 71, &.{ runtime_words, 6, 4 }); // ArrayStride 4
        try self.emit(&self.annotations, 72, &.{ block, 0, 35, 0 }); // member Offset 0
        try self.emit(&self.annotations, 71, &.{ block, 2 }); // Block
        try self.emit(&self.annotations, 71, &.{ self.packed_feedback_buffer, 34, 0 }); // DescriptorSet
        try self.emit(&self.annotations, 71, &.{ self.packed_feedback_buffer, 33, packed_unorm_feedback_descriptor_binding });
        try self.emit(&self.declarations, 29, &.{ runtime_words, self.bits_type }); // OpTypeRuntimeArray
        try self.emit(&self.declarations, 30, &.{ block, runtime_words }); // OpTypeStruct
        try self.emit(&self.declarations, 32, &.{ block_pointer, 12, block }); // ptr StorageBuffer
        try self.emit(&self.declarations, 32, &.{ self.packed_feedback_word_pointer, 12, self.bits_type });
        try self.emit(&self.declarations, 59, &.{ block_pointer, self.packed_feedback_buffer, 12 }); // OpVariable
    }

    fn loadPackedFeedbackWord(self: *Builder, index: u32) Error!u32 {
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.packed_feedback_word_pointer,
            pointer,
            self.packed_feedback_buffer,
            try self.constant(.bits32, 0),
            index,
        }); // OpAccessChain member 0, word
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, pointer }); // OpLoad
        return loaded;
    }

    /// Guest CB_BLEND_CONTROL factors 0..9. Packed UNORM stores no alpha, so
    /// the destination alpha is the unpack constant 1 and source alpha is the
    /// exported W. Colour factors are the matching RGB channel.
    fn guestRgbBlendFactor(
        self: *Builder,
        factor: u32,
        src_color: u32,
        src_alpha: u32,
        dst_color: u32,
        dst_alpha: u32,
    ) Error!u32 {
        const one = try self.constant(.float32, @bitCast(@as(f32, 1)));
        return switch (factor) {
            0 => try self.constant(.float32, 0),
            1 => one,
            2 => src_color,
            3 => try self.subtractFloat(one, src_color),
            4 => src_alpha,
            5 => try self.subtractFloat(one, src_alpha),
            6 => dst_alpha,
            7 => try self.subtractFloat(one, dst_alpha),
            8 => dst_color,
            9 => try self.subtractFloat(one, dst_color),
            else => Error.UnsupportedOpcode,
        };
    }

    fn subtractFloat(self: *Builder, left: u32, right: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 131, &.{ self.float_type, result, left, right }); // OpFSub
        return result;
    }

    fn blendPackedUnormRgb(self: *Builder, components: *[4]u32, blend_word: u32) Error!void {
        if (self.packed_feedback_buffer == 0 or self.frag_coord_input == 0) return Error.UnsupportedOpcode;
        const slot = (blend_word >> 17) & 7;
        const channel_mask = (blend_word >> 14) & 7;
        const guest_source = (blend_word >> 1) & 0x1f;
        const guest_operation = (blend_word >> 6) & 7;
        const guest_destination = (blend_word >> 9) & 0x1f;
        // FragCoord is the pixel centre. Truncation selects that pixel's word.
        const coord = self.id();
        try self.emit(&self.body, 61, &.{ self.vector4_type, coord, self.frag_coord_input }); // OpLoad
        const coord_x = self.id();
        const coord_y = self.id();
        try self.emit(&self.body, 81, &.{ self.float_type, coord_x, coord, 0 }); // OpCompositeExtract
        try self.emit(&self.body, 81, &.{ self.float_type, coord_y, coord, 1 });
        const pixel_x = self.id();
        const pixel_y = self.id();
        try self.emit(&self.body, 109, &.{ self.bits_type, pixel_x, coord_x }); // OpConvertFToU
        try self.emit(&self.body, 109, &.{ self.bits_type, pixel_y, coord_y });
        const pitch = try self.loadPackedFeedbackWord(try self.constant(.bits32, slot));
        const base = try self.loadPackedFeedbackWord(try self.constant(.bits32, 8 + slot));
        const row = self.id();
        try self.emit(&self.body, 132, &.{ self.bits_type, row, pixel_y, pitch }); // OpIMul
        const pixel = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, pixel, row, pixel_x }); // OpIAdd
        const index = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, index, base, pixel });
        const word = try self.loadPackedFeedbackWord(index);
        const texel = self.id();
        const bits_zero = try self.constant(.bits32, 0);
        try self.emit(&self.body, 80, &.{ try self.ensureVec4(.bits32), texel, word, bits_zero, bits_zero, bits_zero });
        const stored = try self.unpackR11G11B10Unorm(texel);
        const src_alpha = components[3];
        var blended: [3]u32 = undefined;
        for (0..3) |component| {
            if (channel_mask & (@as(u32, 1) << @intCast(component)) == 0) {
                blended[component] = stored[component];
                continue;
            }
            const src_factor = try self.guestRgbBlendFactor(guest_source, components[component], src_alpha, stored[component], stored[3]);
            const dst_factor = try self.guestRgbBlendFactor(guest_destination, components[component], src_alpha, stored[component], stored[3]);
            const src_term = self.id();
            try self.emit(&self.body, 133, &.{ self.float_type, src_term, components[component], src_factor });
            const dst_term = self.id();
            try self.emit(&self.body, 133, &.{ self.float_type, dst_term, stored[component], dst_factor });
            blended[component] = self.id();
            switch (guest_operation) {
                0 => try self.emit(&self.body, 129, &.{ self.float_type, blended[component], src_term, dst_term }),
                1 => try self.emit(&self.body, 131, &.{ self.float_type, blended[component], src_term, dst_term }),
                4 => try self.emit(&self.body, 131, &.{ self.float_type, blended[component], dst_term, src_term }),
                else => return Error.UnsupportedOpcode,
            }
        }
        components[0] = blended[0];
        components[1] = blended[1];
        components[2] = blended[2];
    }

    /// Vulkan has no normalized 11/11/10 image. Its R32_UINT backing keeps
    /// the guest bits intact; normalization happens at the instruction edge.
    fn packR11G11B10Unorm(self: *Builder, values: [4]u32) Error!u32 {
        var packed_word = try self.constant(.bits32, 0);
        const zero = try self.constant(.float32, 0);
        const one = try self.constant(.float32, @bitCast(@as(f32, 1)));
        for ([_]u32{ 2047, 2047, 1023 }, [_]u32{ 0, 11, 22 }, 0..) |maximum, shift, component| {
            const nan = self.id();
            try self.emit(&self.body, 156, &.{ self.bool_type, nan, values[component] }); // OpIsNan
            const finite = self.id();
            try self.emit(&self.body, 169, &.{ self.float_type, finite, nan, zero, values[component] });
            const clamped = self.id();
            try self.emit(&self.body, 12, &.{ self.float_type, clamped, self.ensureGlslStd450(), 43, finite, zero, one });
            const scaled = self.id();
            try self.emit(&self.body, 133, &.{ self.float_type, scaled, clamped, try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(maximum)))) });
            const rounded = self.id();
            try self.emit(&self.body, 12, &.{ self.float_type, rounded, self.ensureGlslStd450(), 2, scaled }); // RoundEven
            const integer = self.id();
            try self.emit(&self.body, 109, &.{ self.bits_type, integer, rounded }); // OpConvertFToU
            const shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted, integer, try self.constant(.bits32, shift) });
            const combined = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, combined, packed_word, shifted });
            packed_word = combined;
        }
        return packed_word;
    }

    fn unpackR11G11B10Unorm(self: *Builder, texel: u32) Error![4]u32 {
        const packed_word = self.id();
        try self.emit(&self.body, 81, &.{ self.bits_type, packed_word, texel, 0 });
        var values: [4]u32 = undefined;
        for ([_]u32{ 11, 11, 10 }, [_]u32{ 0, 11, 22 }, 0..) |width, shift, component| {
            const bits = self.id();
            try self.emit(&self.body, 203, &.{ self.bits_type, bits, packed_word, try self.constant(.bits32, shift), try self.constant(.bits32, width) });
            const converted = self.id();
            try self.emit(&self.body, 112, &.{ self.float_type, converted, bits }); // OpConvertUToF
            values[component] = self.id();
            const maximum: f32 = @floatFromInt((@as(u32, 1) << @intCast(width)) - 1);
            try self.emit(&self.body, 136, &.{ self.float_type, values[component], converted, try self.constant(.float32, @bitCast(maximum)) });
        }
        values[3] = try self.constant(.float32, @bitCast(@as(f32, 1)));
        return values;
    }

    fn exportIntegerColor(self: *Builder, inst: instruction.Instruction, output: u32) Error!void {
        const value_type = colorExportValueType(self.color_export_types[inst.export_target]);
        const vector_type = try self.ensureVec4(value_type);
        const sources = [4]operand.Operand{ inst.src0, inst.src1, inst.src2, inst.src3 };
        var components: [4]u32 = undefined;
        for (&components, 0..) |*component, index| {
            component.* = try self.constant(value_type, 0);
            if (inst.export_enable & (@as(u4, 1) << @intCast(index)) == 0) continue;
            if (inst.export_compressed) {
                const packed_bits = try self.source(sources[index / 2], value_type);
                component.* = self.id();
                try self.emit(&self.body, if (value_type == .sint32) 202 else 203, &.{
                    self.typeId(value_type),                                component.*,                    packed_bits,
                    try self.constant(.bits32, @intCast((index % 2) * 16)), try self.constant(.bits32, 16),
                }); // OpBitField[S/U]Extract: packed integer halfwords, not half floats
            } else {
                component.* = try self.source(sources[index], value_type);
            }
        }
        components = remapColorExportComponents(components, self.color_export_mappings[inst.export_target]);
        const vector = self.id();
        try self.emit(&self.body, 80, &.{ vector_type, vector, components[0], components[1], components[2], components[3] });
        var exported = vector;
        if (try self.laneEnabled()) |enabled| {
            const current = self.id();
            try self.emit(&self.body, 61, &.{ vector_type, current, output });
            exported = self.id();
            try self.emit(&self.body, 169, &.{ vector_type, exported, enabled, vector, current });
        }
        try self.emit(&self.body, 62, &.{ output, exported });
    }

    fn returnFromShader(self: *Builder) Error!void {
        // Derive synthetic clipping from the final position, after every guest
        // branch has reconverged. Keeping this output in the dispatcher loop
        // can leave its initial rejection value on the host even when the
        // final position export is valid. Intermediate EXP values are not
        // rasterized and must not decide whether the finished vertex survives.
        if (self.zero_position_clip_output != 0) {
            const position = self.id();
            try self.emit(&self.body, 61, &.{ self.vector4_type, position, self.position_output });
            try self.storeZeroPositionClip(position);
        }
        if (self.fragment_valid_mask != 0) {
            // Merely suppressing an output store leaves undefined color and
            // still updates depth/stencil. Apply the final EXP.VM snapshot
            // here so helper lanes remain available for shader derivatives.
            const enabled = self.id();
            try self.emit(&self.body, 61, &.{ self.bool_type, enabled, self.fragment_valid_mask });
            const live_label = self.id();
            const killed_label = self.id();
            try self.emit(&self.body, 247, &.{ live_label, 0 }); // OpSelectionMerge
            try self.emit(&self.body, 250, &.{ enabled, live_label, killed_label });
            try self.emit(&self.body, 248, &.{killed_label});
            try self.emit(&self.body, 252, &.{}); // OpKill
            try self.emit(&self.body, 248, &.{live_label});
        }
        try self.emit(&self.body, 253, &.{}); // OpReturn
    }

    fn vertexParameterOutput(self: *const Builder, export_index: u32) u32 {
        const targets = self.vertex_parameter_targets[export_index];
        return if (targets == 0) 0 else self.parameter_variables[@ctz(targets)];
    }
    fn snapshotNggLdsWrites(self: *Builder, pc: u32) Error!void {
        if (self.stage != .vertex) return;
        if (self.ngg_lds_exports.len > self.ngg_lds_snapshots.len) return Error.InvalidStageInterface;
        for (self.ngg_lds_exports, 0..) |record, record_index| {
            for (record.source_pcs, 0..) |source_pc, component| {
                if (source_pc == null or source_pc.? != pc or record.enable & (@as(u4, 1) << @intCast(component)) == 0) continue;
                const saved_word = &self.ngg_lds_snapshots[record_index][component];
                if (saved_word.* == 0) {
                    const pointer = self.id();
                    saved_word.* = self.id();
                    try self.emit(&self.declarations, 32, &.{ pointer, 6, self.bits_type }); // ptr Private
                    const zero = try self.constant(.bits32, 0);
                    try self.emit(&self.declarations, 59, &.{ pointer, saved_word.*, 6, zero });
                }
                var value = try self.source(record.sources[component], .bits32);
                if (try self.laneEnabled()) |enabled| {
                    const previous = self.id();
                    try self.emit(&self.body, 61, &.{ self.bits_type, previous, saved_word.* });
                    const selected = self.id();
                    try self.emit(&self.body, 169, &.{ self.bits_type, selected, enabled, value, previous });
                    value = selected;
                }
                try self.emit(&self.body, 62, &.{ saved_word.*, value });
            }
        }
    }

    fn exportNggLdsRecord(self: *Builder) Error!void {
        if (self.stage != .vertex or self.ngg_lds_exports.len == 0) return;
        if (self.ngg_lds_exports.len > self.ngg_lds_snapshots.len) return Error.InvalidStageInterface;
        for (self.ngg_lds_exports, 0..) |record, record_index| {
            var captured: [4]u32 = undefined;
            for (record.sources, 0..) |source_op, component| {
                captured[component] = try self.constant(.bits32, 0);
                if (record.enable & (@as(u4, 1) << @intCast(component)) == 0) continue;
                if (record.source_pcs[component] != null) {
                    const saved_word = self.ngg_lds_snapshots[record_index][component];
                    if (saved_word == 0) return Error.InvalidStageInterface;
                    captured[component] = self.id();
                    try self.emit(&self.body, 61, &.{ self.bits_type, captured[component], saved_word });
                } else captured[component] = try self.source(source_op, .bits32);
            }
            try self.exportValueWithBits(.{
                .opcode = .exp,
                .export_target = record.target,
                .export_enable = record.enable,
                .src0 = record.sources[0],
                .src1 = record.sources[1],
                .src2 = record.sources[2],
                .src3 = record.sources[3],
                .src_count = 4,
            }, captured);
        }
    }

    fn storageBinding(self: *const Builder, resource_sgpr: u32, instruction_pc: u32) ?StorageBufferBinding {
        for (self.storage_bindings) |binding| {
            if (binding.resource_sgpr == resource_sgpr and
                binding.instruction_pc != null and binding.instruction_pc.? == instruction_pc)
            {
                return binding;
            }
        }
        for (self.storage_bindings) |binding| {
            if (binding.resource_sgpr == resource_sgpr and binding.instruction_pc == null) return binding;
        }
        return null;
    }

    /// Returns whether this particular buffer instruction has a staged host
    /// descriptor. A shader can legitimately reference more V# descriptors
    /// than the backend managed to recover for one draw. Treating that as a
    /// fatal translation error discards every other valid attribute fetch in
    /// the shader, so missing resources are handled as null buffers by the
    /// individual load/store lowering paths instead.
    fn hasBufferStorage(self: *const Builder, inst: instruction.Instruction) Error!bool {
        if (self.storage_array == 0) return false;
        if (inst.src1.kind != .sgpr) return Error.UnsupportedBufferAddressing;
        return self.storageBinding(inst.src1.reg, inst.pc) != null;
    }

    fn sampledImageBinding(
        self: *const Builder,
        resource_sgpr: u32,
        sampler_sgpr: u32,
        instruction_pc: u32,
    ) ?SampledImageBinding {
        for (self.sampled_bindings) |binding| {
            if (self.sampled_dimension_override) |dimension| if (binding.dimension != dimension) continue;
            if (binding.resource_sgpr == resource_sgpr and
                binding.sampler_sgpr == sampler_sgpr and
                binding.instruction_pc != null and binding.instruction_pc.? == instruction_pc)
            {
                return binding;
            }
        }
        for (self.sampled_bindings) |binding| {
            if (self.sampled_dimension_override) |dimension| if (binding.dimension != dimension) continue;
            if (binding.resource_sgpr == resource_sgpr and
                binding.sampler_sgpr == sampler_sgpr and binding.instruction_pc == null)
            {
                return binding;
            }
        }
        return null;
    }

    fn lookupDescriptor(self: *Builder, lookup: sampled_lookup.Binding, actual: []const u32) Error!u32 {
        const zero = try self.constant(.bits32, 0);
        const one = try self.constant(.bits32, 1);
        var mask: u32 = undefined;
        var probes: u32 = undefined;
        var payload_byte: u32 = undefined;
        if (lookup.runtime_header) {
            const header_address = BufferAddress{ .binding = .{ .resource_sgpr = 0, .descriptor_index = lookup.descriptor_index }, .byte_offset = try self.constant(.bits32, lookup.word_offset * 4) };
            const payload_word = try self.loadBufferWord(header_address, 0);
            mask = try self.loadBufferWord(header_address, 1);
            probes = try self.loadBufferWord(header_address, 2);
            const capacity = try self.addBits(mask, one);
            const words = try self.shiftRightBits(try self.bufferExtent(header_address), 2);
            const remaining = try self.bvhBinary(130, self.bits_type, words, payload_word);
            const entries = try self.bvhBinary(134, self.bits_type, remaining, try self.constant(.bits32, @intCast(actual.len + 1)));
            // Reject malformed/truncated headers before entering the probe
            // loop. Subtraction is only used when payload_word <= words;
            // the bounded capacity also prevents multiplication overflow.
            var valid = try self.bvhBinary(176, self.bool_type, mask, try self.constant(.bits32, sampled_lookup.maximum_runtime_capacity));
            valid = try self.logicalAndValue(valid, try self.bvhBinary(170, self.bool_type, try self.bvhBinary(199, self.bits_type, capacity, mask), zero));
            valid = try self.logicalAndValue(valid, try self.bvhBinary(178, self.bool_type, probes, capacity));
            valid = try self.logicalAndValue(valid, try self.bvhBinary(178, self.bool_type, payload_word, words));
            valid = try self.logicalAndValue(valid, try self.bvhBinary(178, self.bool_type, capacity, entries));
            probes = try self.bvhSelect(self.bits_type, valid, probes, zero);
            payload_byte = try self.multiplyBits(payload_word, try self.constant(.bits32, 4));
        }
        var hash = try self.constant(.bits32, 2166136261);
        for (actual) |word| {
            const mixed = self.id();
            try self.emit(&self.body, 198, &.{ self.bits_type, mixed, hash, word });
            hash = self.id();
            try self.emit(&self.body, 132, &.{ self.bits_type, hash, mixed, try self.constant(.bits32, 16777619) });
        }
        const folded = self.id();
        try self.emit(&self.body, 198, &.{ self.bits_type, folded, hash, try self.shiftRightBits(hash, 16) });
        const first = if (lookup.runtime_header) try self.bvhBinary(199, self.bits_type, folded, mask) else try self.andBits(folded, lookup.mask);
        const entry = self.id();
        const header = self.id();
        const body = self.id();
        const next = self.id();
        const merge = self.id();
        const index = self.id();
        const iteration = self.id();
        const result = self.id();
        const next_index = self.id();
        const next_iteration = self.id();
        const next_result = self.id();
        try self.emit(&self.body, 249, &.{entry});
        try self.emit(&self.body, 248, &.{entry});
        try self.emit(&self.body, 249, &.{header});
        try self.emit(&self.body, 248, &.{header});
        try self.emit(&self.body, 245, &.{ self.bits_type, index, first, entry, next_index, next });
        try self.emit(&self.body, 245, &.{ self.bits_type, iteration, zero, entry, next_iteration, next });
        try self.emit(&self.body, 245, &.{ self.bits_type, result, zero, entry, next_result, next });
        const missing = self.id();
        const within = self.id();
        const pending = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, missing, result, zero });
        try self.emit(&self.body, 176, &.{ self.bool_type, within, iteration, if (lookup.runtime_header) probes else try self.constant(.bits32, lookup.probes) });
        try self.emit(&self.body, 167, &.{ self.bool_type, pending, missing, within });
        try self.emit(&self.body, 246, &.{ merge, next, 0 });
        try self.emit(&self.body, 250, &.{ pending, body, merge });
        try self.emit(&self.body, 248, &.{body});
        const record_byte = self.id();
        const byte = self.id();
        try self.emit(&self.body, 132, &.{ self.bits_type, record_byte, index, try self.constant(.bits32, @intCast((actual.len + 1) * 4)) });
        try self.emit(&self.body, 128, &.{ self.bits_type, byte, record_byte, if (lookup.runtime_header) payload_byte else try self.constant(.bits32, lookup.word_offset * 4) });
        const address = BufferAddress{ .binding = .{ .resource_sgpr = 0, .descriptor_index = lookup.descriptor_index }, .byte_offset = byte };
        const encoded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, encoded, try self.bufferWordPointer(address, 0) });
        var matches = self.id();
        try self.emit(&self.body, 171, &.{ self.bool_type, matches, encoded, zero });
        for (actual, 0..) |word, component| {
            const expected = self.id();
            const equal = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, expected, try self.bufferWordPointer(address, @intCast(component + 1)) });
            try self.emit(&self.body, 170, &.{ self.bool_type, equal, word, expected });
            const both = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, both, matches, equal });
            matches = both;
        }
        try self.emit(&self.body, 169, &.{ self.bits_type, next_result, matches, encoded, result });
        const empty = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, empty, encoded, zero });
        try self.emit(&self.body, 249, &.{next});
        try self.emit(&self.body, 248, &.{next});
        const advanced = self.id();
        const attempts = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, advanced, index, one });
        try self.emit(&self.body, 199, &.{ self.bits_type, next_index, advanced, if (lookup.runtime_header) mask else try self.constant(.bits32, lookup.mask) });
        try self.emit(&self.body, 128, &.{ self.bits_type, attempts, iteration, one });
        try self.emit(&self.body, 169, &.{ self.bits_type, next_iteration, empty, if (lookup.runtime_header) probes else try self.constant(.bits32, lookup.probes), attempts });
        try self.emit(&self.body, 249, &.{header});
        try self.emit(&self.body, 248, &.{merge});
        return result;
    }

    fn loadSampledImage(self: *Builder, binding: SampledImageBinding, inst: instruction.Instruction) Error!u32 {
        var slot = try self.constant(.bits32, binding.descriptor_index);
        if (binding.candidate_words != null) {
            self.uses_nonuniform_sampled_images = true;
            var actual: [8]u32 = undefined;
            if (binding.resource_sgpr + inst.imageResourceWords() > 128) return Error.InvalidStorageBinding;
            for (&actual, 0..) |*word, index| {
                // Keep the lookup's fixed eight-word key without reading
                // unrelated SGPRs beside a four-word image descriptor.
                word.* = if (index < inst.imageResourceWords())
                    try self.source(.{ .kind = .sgpr, .reg = binding.resource_sgpr + @as(u32, @intCast(index)) }, .bits32)
                else
                    try self.constant(.bits32, 0);
            }
            if (binding.lookup) |lookup| {
                const encoded = try self.lookupDescriptor(lookup, &actual);
                const zero = try self.constant(.bits32, 0);
                const matched = self.id();
                const decoded = self.id();
                try self.emit(&self.body, 171, &.{ self.bool_type, matched, encoded, zero });
                try self.emit(&self.body, 130, &.{ self.bits_type, decoded, encoded, try self.constant(.bits32, 1) });
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, matched, decoded, slot });
                slot = selected;
                self.sampled_result_predicate = matched;
            } else {
                var any_match = self.id();
                try self.emit(&self.declarations, 42, &.{ self.bool_type, any_match }); // OpConstantFalse
                const always = self.id();
                try self.emit(&self.declarations, 41, &.{ self.bool_type, always }); // OpConstantTrue
                for (self.sampled_bindings) |candidate| {
                    if (candidate.resource_sgpr != binding.resource_sgpr or
                        candidate.sampler_sgpr != binding.sampler_sgpr or
                        candidate.dimension != binding.dimension or
                        candidate.instruction_pc != binding.instruction_pc) continue;
                    const words = candidate.candidate_words orelse return Error.InvalidStorageBinding;
                    var matches = always;
                    for (actual, words) |value, expected| {
                        const equal = self.id();
                        try self.emit(&self.body, 170, &.{ self.bool_type, equal, value, try self.constant(.bits32, expected) });
                        const combined = self.id();
                        try self.emit(&self.body, 167, &.{ self.bool_type, combined, matches, equal });
                        matches = combined;
                    }
                    const selected = self.id();
                    try self.emit(&self.body, 169, &.{ self.bits_type, selected, matches, try self.constant(.bits32, candidate.descriptor_index), slot });
                    slot = selected;
                    const combined = self.id();
                    try self.emit(&self.body, 166, &.{ self.bool_type, combined, any_match, matches });
                    any_match = combined;
                }
                // Invalid/unbound descriptors return zero. Always index a valid
                // host descriptor, even for invocations whose T# does not match.
                self.sampled_result_predicate = any_match;
            }
            if (binding.check_unmatched) {
                const fault_slot = binding.unbound_fault_descriptor orelse return Error.InvalidStorageBinding;
                const matched = self.sampled_result_predicate.?;
                if (self.sampled_dimension_override != null) {
                    self.sampled_check_match = if (self.sampled_check_match) |previous|
                        try self.bvhBinary(166, self.bool_type, previous, matched)
                    else
                        matched;
                } else try self.checkUnboundImage(inst, fault_slot, matched, binding.expected_sampler_words);
            }
            try self.emit(&self.annotations, 71, &.{ slot, 5300 }); // NonUniform
        }
        return self.loadSampledSlot(binding, slot, binding.candidate_words != null);
    }

    fn loadSampledSlot(self: *Builder, binding: SampledImageBinding, slot: u32, non_uniform: bool) Error!u32 {
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{ sampledImagePointerType(self, binding), pointer, sampledImageArray(self, binding), slot });
        const element = self.id();
        const sampled_type = sampledImageType(self, binding);
        const element_type = if (self.sampler_array == 0) sampled_type else sampledImageImageType(self, binding);
        try self.emit(&self.body, 61, &.{ element_type, element, pointer });
        if (non_uniform) {
            try self.emit(&self.annotations, 71, &.{ pointer, 5300 });
            try self.emit(&self.annotations, 71, &.{ element, 5300 });
        }
        if (self.sampler_array == 0) return element;
        const sampler_pointer = self.id();
        const sampler = self.id();
        const sampled = self.id();
        try self.emit(&self.body, 65, &.{ self.sampler_pointer_type, sampler_pointer, self.sampler_array, slot });
        try self.emit(&self.body, 61, &.{ self.sampler_type, sampler, sampler_pointer });
        try self.emit(&self.body, 86, &.{ sampled_type, sampled, element, sampler }); // OpSampledImage
        if (non_uniform) {
            try self.emit(&self.annotations, 71, &.{ sampler_pointer, 5300 });
            try self.emit(&self.annotations, 71, &.{ sampler, 5300 });
            try self.emit(&self.annotations, 71, &.{ sampled, 5300 });
        }
        return sampled;
    }

    fn storageImageBinding(
        self: *const Builder,
        resource_sgpr: u32,
        instruction_pc: u32,
    ) ?StorageImageBinding {
        for (self.storage_image_bindings) |binding| {
            if (binding.resource_sgpr == resource_sgpr and
                binding.instruction_pc != null and binding.instruction_pc.? == instruction_pc)
            {
                return binding;
            }
        }
        for (self.storage_image_bindings) |binding| {
            if (binding.resource_sgpr == resource_sgpr and binding.instruction_pc == null) return binding;
        }
        return null;
    }

    fn loadStorageImage(self: *Builder, binding: StorageImageBinding) Error!u32 {
        if (binding.descriptor_index >= self.storage_image_variables.len) return Error.InvalidStorageBinding;
        const descriptor_index: usize = @intCast(binding.descriptor_index);
        const image_type = self.storage_image_types[descriptor_index];
        const variable = self.storage_image_variables[descriptor_index];
        if (image_type == 0 or variable == 0) return Error.InvalidStorageBinding;
        const image = self.id();
        try self.emit(&self.body, 61, &.{ image_type, image, variable }); // OpLoad
        return image;
    }

    fn storageImageCoordinates(
        self: *Builder,
        inst: instruction.Instruction,
        dimension: StorageImageDimension,
    ) Error!u32 {
        const x = try self.source(try imageIntegerAddressOperand(inst, 0), .bits32);
        // Guest 1D resources are represented by height-one 2D Vulkan views.
        // DIM=1D carries no Y register; reading the adjacent VGPR would turn
        // unrelated shader data into an out-of-range texel coordinate.
        const y = if (inst.image_dimension == .dim_1d)
            try self.constant(.bits32, 0)
        else
            try self.source(try imageIntegerAddressOperand(inst, 1), .bits32);
        const coordinates = self.id();
        if (dimension != .two_d) {
            if (self.vector3_bits_type == 0) return Error.InvalidStorageBinding;
            // A 2-coordinate MIMG into an array/volume T# names only X/Y. The
            // bound view already selects the guest slice (Yotei's cubemap
            // filter stores DIM=2D into a 2d_array T# whose base_array walks
            // faces across dispatches). Inventing a third VGPR reads an
            // unrelated float and becomes an out-of-range layer index.
            const z = if (inst.image_address_components >= 3)
                try self.source(try imageIntegerAddressOperand(inst, 2), .bits32)
            else
                try self.constant(.bits32, 0);
            try self.emit(&self.body, 80, &.{ self.vector3_bits_type, coordinates, x, y, z }); // OpCompositeConstruct
        } else {
            try self.emit(&self.body, 80, &.{ self.vector2_bits_type, coordinates, x, y }); // OpCompositeConstruct
        }
        return coordinates;
    }

    fn storageImageConstant(self: *Builder, value_type: ValueType, selector: u8) Error!u32 {
        return switch (selector) {
            0 => self.constant(value_type, 0),
            1 => self.constant(
                value_type,
                if (value_type == .float32) @bitCast(@as(f32, 1.0)) else 1,
            ),
            else => Error.InvalidStorageBinding,
        };
    }

    fn imageResultComponent(self: *Builder, inst: instruction.Instruction, index: u32, value: Value) Error!void {
        if (!inst.image_sample_flags.d16)
            return self.destination(try consecutiveRegister(inst.dst, index), value);
        const dst = try consecutiveRegister(inst.dst, index / 2);
        const half = if (value.value_type == .float32)
            try self.packF16Low(value.id)
        else
            try self.andBits(try self.convert(value, .bits32), 0xffff);
        const bits = if (index % 2 == 0) half else blk: {
            const previous = try self.andBits(try self.source(dst, .bits32), 0xffff);
            const high = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, high, half, try self.constant(.bits32, 16) });
            const packed_bits = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, packed_bits, previous, high });
            break :blk packed_bits;
        };
        try self.destination(dst, .{ .id = bits, .value_type = .bits32 });
    }

    fn imageStoreComponent(self: *Builder, inst: instruction.Instruction, index: u32, value_type: ValueType) Error!u32 {
        if (!inst.image_sample_flags.d16)
            return self.source(try consecutiveRegister(inst.dst, index), value_type);
        var bits = try self.source(try consecutiveRegister(inst.dst, index / 2), .bits32);
        if (index % 2 != 0) bits = try self.shiftRightBits(bits, 16);
        if (value_type == .float32) return self.unpackF16Low(bits);
        if (value_type == .sint32) return self.signExtend16(bits);
        bits = try self.andBits(bits, 0xffff);
        return self.convert(.{ .id = bits, .value_type = .bits32 }, value_type);
    }

    fn sampledImageFetch(self: *Builder, inst: instruction.Instruction) Error!void {
        const explicit_mip = inst.opcode_id == 1;
        const coordinate_components: u8 = switch (inst.image_dimension) {
            .dim_2d => 2,
            .dim_3d, .dim_2d_array_alt => 3,
            else => 0,
        };
        if ((self.stage != .vertex and self.stage != .fragment and self.stage != .compute) or
            (inst.opcode_id != 0 and !explicit_mip) or
            coordinate_components == 0 or
            inst.image_address_components != coordinate_components + @as(u8, @intFromBool(explicit_mip)) or
            inst.data_mask == 0 or inst.src0.kind != .vgpr or
            inst.src1.kind != .sgpr or inst.src2.kind != .sgpr)
        {
            return Error.UnsupportedOpcode;
        }
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse
            return Error.InvalidStorageBinding;
        if (sampledImageArray(self, binding) == 0 or
            sampledImageImageType(self, binding) == 0)
        {
            return Error.InvalidStorageBinding;
        }

        const x = try self.source(try imageIntegerAddressOperand(inst, 0), .bits32);
        const y = try self.source(try imageIntegerAddressOperand(inst, 1), .bits32);
        const coordinates = self.id();
        if (binding.dimension == .two_d) {
            try self.emit(&self.body, 80, &.{ try self.ensureBitsVec2(), coordinates, x, y }); // OpCompositeConstruct
        } else {
            if (inst.image_address_components < 3) return Error.UnsupportedOpcode;
            const z = try self.source(try imageIntegerAddressOperand(inst, 2), .bits32);
            try self.emit(&self.body, 80, &.{ try self.ensureBitsVec3(), coordinates, x, y, z }); // OpCompositeConstruct
        }
        const sampled_image = try self.loadSampledImage(binding, inst);
        const image = self.id();
        try self.emit(&self.body, 100, &.{ sampledImageImageType(self, binding), image, sampled_image }); // OpImage
        if (binding.candidate_words != null) try self.emit(&self.annotations, 71, &.{ image, 5300 }); // NonUniform
        const texel = self.id();
        const lod = if (explicit_mip)
            try self.source(try imageIntegerAddressOperand(inst, coordinate_components), .bits32)
        else
            try self.constant(.bits32, 0);
        const value_type = if (binding.multi_texel_format) |format| storageImageValueType(format) else .float32;
        try self.emit(&self.body, 95, &.{
            try self.ensureVec4(value_type),
            texel,
            image,
            coordinates,
            0x2, // ImageOperands Lod
            lod,
        }); // OpImageFetch

        var destination_index: u32 = 0;
        for (0..4) |component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            const value = self.id();
            try self.emit(&self.body, 81, &.{ self.typeId(value_type), value, texel, @intCast(component) });
            try self.imageResultComponent(inst, destination_index, .{ .id = value, .value_type = value_type });
            destination_index += 1;
        }
    }

    fn imageMultiTexelLoad(self: *Builder, inst: instruction.Instruction) Error!void {
        if (inst.image_dimension != .dim_2d or inst.image_r128 or inst.image_sample_flags.a16 or inst.image_sample_flags.d16)
            return Error.UnsupportedOpcode;
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        if (binding.dimension != .two_d or binding.comparison or binding.candidate_words != null or binding.lookup != null)
            return Error.UnsupportedOpcode;
        const format = binding.multi_texel_format orelse return Error.InvalidStorageBinding;
        const info = multiTexelFormat(inst, format) orelse return Error.UnsupportedOpcode;
        self.uses_image_query = true;
        // Capture every address before writing any destination: VDATA may
        // overlap VADDR, including the explicit mip and NSA registers.
        const x = try self.source(try imageIntegerAddressOperand(inst, 0), .bits32);
        const y = try self.source(try imageIntegerAddressOperand(inst, 1), .bits32);
        const zero = try self.constant(.bits32, 0);
        const lod = if (inst.opcode == .image_load_mip) try self.source(try imageIntegerAddressOperand(inst, 2), .bits32) else zero;
        const sampled = try self.loadSampledImage(binding, inst);
        const image = self.id();
        try self.emit(&self.body, 100, &.{ sampledImageImageType(self, binding), image, sampled });
        const levels = self.id();
        try self.emit(&self.body, 106, &.{ self.bits_type, levels, image });
        const valid_lod = try self.bvhBinary(176, self.bool_type, lod, levels); // ULessThan
        const query_lod = try self.resinfoSelect(valid_lod, lod, zero);
        const size = self.id();
        try self.emit(&self.body, 103, &.{ try self.ensureBitsVec2(), size, image, query_lod });
        const width = self.id();
        const height = self.id();
        try self.emit(&self.body, 81, &.{ self.bits_type, width, size, 0 });
        try self.emit(&self.body, 81, &.{ self.bits_type, height, size, 1 });
        const valid_x = try self.bvhBinary(176, self.bool_type, x, width);
        const valid_y = try self.bvhBinary(176, self.bool_type, y, height);
        const remaining = try self.resinfoBinary(130, width, x); // ISub
        const fits = try self.bvhBinary(174, self.bool_type, remaining, try self.constant(.bits32, inst.image_elements));
        var inside = try self.bvhBinary(167, self.bool_type, valid_lod, valid_x);
        inside = try self.bvhBinary(167, self.bool_type, inside, valid_y);
        inside = try self.bvhBinary(167, self.bool_type, inside, fits);
        // Bounds are tested against the ORIGINAL X, before rounding it down.
        const first = try self.resinfoBinary(199, x, try self.constant(.bits32, ~(@as(u32, inst.image_elements) - 1)));
        const row = try self.resinfoSelect(inside, y, zero);
        var values: [4]u32 = @splat(zero);
        var packed_word = zero;
        const vector_type = try self.ensureVec4(info.value_type);
        for (0..inst.image_elements) |element| {
            const column = try self.resinfoSelect(inside, try self.resinfoBinary(128, first, try self.constant(.bits32, @intCast(element))), zero);
            const coordinates = self.id();
            try self.emit(&self.body, 80, &.{ try self.ensureBitsVec2(), coordinates, column, row });
            const texel = self.id();
            // Invalid groups still fetch only the valid texel (0,0,0), then
            // publish zeros. No invalid LOD/coordinate reaches the Vulkan fetch.
            try self.emit(&self.body, 95, &.{ vector_type, texel, image, coordinates, 2, query_lod });
            for (0..info.components) |component| {
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.typeId(info.value_type), value, texel, @intCast(component) });
                var bits = value;
                if (inst.image_packed and info.value_type == .float32) {
                    const scale: f32 = @floatFromInt((@as(u32, 1) << info.component_bits) - 1);
                    const scaled = try self.bvhBinary(133, self.float_type, value, try self.constant(.float32, @bitCast(scale)));
                    const rounded = try self.glslFloatUnaryValue(2, scaled); // RoundEven
                    bits = self.id();
                    try self.emit(&self.body, 109, &.{ self.bits_type, bits, rounded });
                } else if (info.value_type != .bits32) {
                    bits = self.id();
                    try self.emit(&self.body, 124, &.{ self.bits_type, bits, value });
                }
                const index = element * info.components + component;
                if (inst.image_packed) {
                    const mask = try self.constant(.bits32, (@as(u32, 1) << info.component_bits) - 1);
                    bits = try self.resinfoBinary(199, bits, mask);
                    bits = try self.resinfoBinary(196, bits, try self.constant(.bits32, @intCast(index * info.component_bits)));
                    packed_word = try self.resinfoBinary(197, packed_word, bits);
                } else values[index] = try self.resinfoSelect(inside, bits, zero);
            }
        }
        if (inst.image_packed) values[0] = try self.resinfoSelect(inside, packed_word, zero);
        const count: usize = if (inst.image_packed) 1 else @as(usize, inst.image_elements) * info.components;
        for (values[0..count], 0..) |value, index| {
            try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{ .id = value, .value_type = .bits32 });
        }
    }

    fn imageLoad(self: *Builder, inst: instruction.Instruction) Error!void {
        if (inst.image_elements != 0) return self.imageMultiTexelLoad(inst);
        // CMPX changes EXEC's representation, not the descriptor binding.
        // Compute inputs remain storage images inside a divergent branch.
        if (self.stage != .compute) {
            self.sampledImageFetch(inst) catch |err| switch (err) {
                // Graphics image loads are used for optional visibility and
                // feedback data in modern Unreal shaders. Keep the rest of
                // the shader executable when that storage-style T# has no
                // sampled view yet; rejecting the complete VS/PS destroys
                // all later exports and the final composite.
                Error.UnsupportedOpcode, Error.InvalidStorageBinding => {
                    var destination_index: u32 = 0;
                    for (0..4) |component| {
                        const bit = @as(u4, 1) << @intCast(component);
                        if (inst.data_mask & bit == 0) continue;
                        try self.imageResultComponent(
                            inst,
                            destination_index,
                            .{ .id = try self.constant(.float32, 0), .value_type = .float32 },
                        );
                        destination_index += 1;
                    }
                },
                else => return err,
            };
            return;
        }
        if ((inst.opcode_id != 0 and inst.opcode_id != 1) or
            (inst.image_dimension != .dim_1d and inst.image_dimension != .dim_2d and inst.image_dimension != .dim_3d and
                inst.image_dimension != .dim_2d_array_alt) or
            (inst.image_address_components < (if (inst.image_dimension == .dim_1d) @as(u8, 1) else 2) or inst.image_address_components > 4) or
            inst.data_mask == 0 or
            inst.src0.kind != .vgpr or inst.src1.kind != .sgpr)
        {
            return Error.UnsupportedOpcode;
        }
        // A compressed fetch has an exact sampled mapping, while a later
        // uncompressed store may publish a generic mapping for the same SGPRs.
        // The instruction-specific view takes precedence over that fallback.
        if (self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc)) |sampled| {
            if (sampled.instruction_pc == inst.pc) return self.sampledImageFetch(inst);
        }
        const binding = self.storageImageBinding(inst.src1.reg, inst.pc) orelse
            return self.sampledImageFetch(inst);
        // DIM describes how many address VGPRs the instruction carries. T# is
        // authoritative for the image view; a 2D binding may legally consume
        // the first two coordinates of a three-coordinate instruction.
        const descriptor_index: usize = @intCast(binding.descriptor_index);
        const value_type = storageImageValueType(binding.format);
        const vector_type = self.storage_image_vector_types[descriptor_index];
        if (vector_type == 0) return Error.InvalidStorageBinding;
        const image = try self.loadStorageImage(binding);
        const coordinates = try self.storageImageCoordinates(inst, binding.dimension);
        const texel = self.id();
        try self.emit(&self.body, 98, &.{ vector_type, texel, image, coordinates }); // OpImageRead

        const unpacked = if (binding.format == .r11g11b10_unorm) try self.unpackR11G11B10Unorm(texel) else null;
        const result_type: ValueType = if (unpacked != null) .float32 else value_type;

        var destination_index: u32 = 0;
        for (0..4) |component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            const selector = binding.dst_select[component];
            const value = if (selector >= 4) blk: {
                if (unpacked) |values| break :blk values[selector - 4];
                const extracted = self.id();
                try self.emit(&self.body, 81, &.{
                    self.typeId(value_type),
                    extracted,
                    texel,
                    selector - 4,
                }); // OpCompositeExtract
                break :blk extracted;
            } else try self.storageImageConstant(result_type, selector);
            try self.imageResultComponent(
                inst,
                destination_index,
                .{ .id = value, .value_type = result_type },
            );
            destination_index += 1;
        }
    }

    fn imageStore(self: *Builder, inst: instruction.Instruction) Error!void {
        if ((self.stage != .compute and self.stage != .fragment) or
            (inst.opcode_id != 8 and inst.opcode_id != 9) or
            (inst.image_dimension != .dim_1d and inst.image_dimension != .dim_2d and inst.image_dimension != .dim_3d and
                inst.image_dimension != .dim_2d_array_alt) or
            (inst.image_address_components != 2 and inst.image_address_components != 3 and
                !(inst.image_dimension == .dim_1d and inst.image_address_components == 1)) or
            inst.data_mask == 0 or
            inst.dst.kind != .vgpr or inst.src0.kind != .vgpr or inst.src1.kind != .sgpr)
        {
            return Error.UnsupportedOpcode;
        }
        const binding = self.storageImageBinding(inst.src1.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        const descriptor_index: usize = @intCast(binding.descriptor_index);
        const value_type: ValueType = if (binding.format == .r11g11b10_unorm) .float32 else storageImageValueType(binding.format);
        const vector_type = self.storage_image_vector_types[descriptor_index];
        if (vector_type == 0) return Error.InvalidStorageBinding;
        const image = try self.loadStorageImage(binding);
        // Unity's generic copy kernel uses the 2D-array opcode even when the
        // bound T# is a one-slice 2D view. The descriptor already selects that
        // slice, so its third coordinate is intentionally ignored here.
        const coordinates = try self.storageImageCoordinates(inst, binding.dimension);
        var shader_values: [4]u32 = undefined;
        for (&shader_values) |*value| value.* = try self.storageImageConstant(value_type, 0);
        var source_index: u32 = 0;
        for (&shader_values, 0..) |*value, component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            value.* = try self.imageStoreComponent(inst, source_index, value_type);
            source_index += 1;
        }
        var physical_values: [4]u32 = undefined;
        for (&physical_values, 0..) |*value, physical_component| {
            value.* = try self.storageImageConstant(value_type, 0);
            const target: u8 = @intCast(4 + physical_component);
            for (binding.dst_select, 0..) |selector, shader_component| {
                if (selector == target) {
                    value.* = shader_values[shader_component];
                    break;
                }
            }
        }
        if (binding.format == .r11g11b10_unorm) {
            const packed_word = try self.packR11G11B10Unorm(physical_values);
            const zero = try self.constant(.bits32, 0);
            physical_values = .{ packed_word, zero, zero, zero };
        }
        const texel = self.id();
        try self.emit(&self.body, 80, &.{
            vector_type,
            texel,
            physical_values[0],
            physical_values[1],
            physical_values[2],
            physical_values[3],
        }); // OpCompositeConstruct
        // Image side effects obey EXEC just like buffer stores. In graphics
        // a host invocation represents one guest lane, including CMPX and
        // scalar save/restore sequences around a predicated store.
        if (try self.laneEnabled()) |predicate| {
            const taken = self.id();
            const merge = self.id();
            try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
            try self.emit(&self.body, 250, &.{ predicate, taken, merge });
            try self.emit(&self.body, 248, &.{taken});
            try self.emit(&self.body, 99, &.{ image, coordinates, texel });
            try self.emit(&self.body, 249, &.{merge});
            try self.emit(&self.body, 248, &.{merge});
        } else {
            try self.emit(&self.body, 99, &.{ image, coordinates, texel }); // OpImageWrite
        }
    }

    fn imageAtomic(self: *Builder, inst: instruction.Instruction, opcode: u16) Error!void {
        if (self.stage != .compute or self.exec_mask_is_lane_predicate) {
            // Graphics storage-image descriptors are not materialized yet.
            // Unreal uses these atomics for auxiliary visibility/feedback;
            // preserving the shader's colour/position exports is preferable
            // to rejecting the entire draw. A returning atomic receives the
            // deterministic initial value until graphics UAVs are bound.
            if (inst.globally_coherent) {
                try self.destination(
                    inst.dst,
                    .{ .id = try self.constant(.bits32, 0), .value_type = .bits32 },
                );
            }
            return;
        }
        if (self.stage != .compute or
            (inst.image_dimension != .dim_1d and inst.image_dimension != .dim_2d and inst.image_dimension != .dim_3d) or
            (inst.image_address_components != 2 and inst.image_address_components != 3 and
                !(inst.image_dimension == .dim_1d and inst.image_address_components == 1)) or
            inst.data_mask != 1 or inst.dst.kind != .vgpr or inst.src0.kind != .vgpr or
            inst.src1.kind != .sgpr)
        {
            return Error.UnsupportedOpcode;
        }
        const binding = self.storageImageBinding(inst.src1.reg, inst.pc) orelse
            return Error.InvalidStorageBinding;
        // SPIR-V storage-image atomics are defined for single-component
        // 32-bit integer images. Other typed formats need a buffer alias.
        if (binding.format != .r32_uint) {
            return Error.InvalidStorageBinding;
        }
        const descriptor_index: usize = @intCast(binding.descriptor_index);
        const pointer_type = self.storage_image_texel_pointer_types[descriptor_index];
        const image_variable = self.storage_image_variables[descriptor_index];
        if (pointer_type == 0 or image_variable == 0) return Error.InvalidStorageBinding;
        const value = try self.source(inst.dst, .bits32);
        const coordinates = try self.storageImageCoordinates(inst, binding.dimension);
        const pointer = self.id();
        try self.emit(&self.body, 60, &.{
            pointer_type,
            pointer,
            image_variable,
            coordinates,
            try self.constant(.bits32, 0), // sample
        }); // OpImageTexelPointer
        const previous = self.id();
        try self.emit(&self.body, opcode, &.{
            self.bits_type,
            previous,
            pointer,
            try self.constant(.bits32, 1), // ScopeDevice
            try self.constant(.bits32, 0), // MemorySemanticsNone
            value,
        });
        if (inst.globally_coherent) {
            try self.destination(inst.dst, .{ .id = previous, .value_type = .bits32 });
        }
        try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0x48), // AcquireRelease | UniformMemory
        }); // OpMemoryBarrier
    }

    fn imageAtomicFloatMax(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.stage != .compute or
            (inst.image_dimension != .dim_2d and inst.image_dimension != .dim_3d) or
            (inst.image_address_components != 2 and inst.image_address_components != 3) or
            inst.data_mask != 1 or inst.dst.kind != .vgpr or inst.src0.kind != .vgpr or
            inst.src1.kind != .sgpr)
        {
            return Error.UnsupportedOpcode;
        }
        const binding = self.storageImageBinding(inst.src1.reg, inst.pc) orelse
            return Error.InvalidStorageBinding;
        if (binding.format != .r32_float) return Error.InvalidStorageBinding;
        const descriptor_index: usize = @intCast(binding.descriptor_index);
        const value = try self.source(inst.dst, .float32);
        const coordinates = try self.storageImageCoordinates(inst, binding.dimension);

        // NVIDIA currently exposes neither the core feature nor
        // VK_EXT_shader_atomic_float2 for float storage images. Keep these
        // reduction passes executable there with a typed read/max/write. It
        // is not globally atomic when multiple invocations address the same
        // texel, but it preserves the operation exactly for the common
        // one-invocation-per-pixel path and is preferable to dropping the
        // complete compute shader. Drivers with the extension retain the
        // native atomic path below.
        if (!self.allow_image_float32_atomic_min_max) {
            const vector_type = self.storage_image_vector_types[descriptor_index];
            if (vector_type == 0) return Error.InvalidStorageBinding;
            const image = try self.loadStorageImage(binding);
            const texel = self.id();
            try self.emit(&self.body, 98, &.{ vector_type, texel, image, coordinates }); // OpImageRead
            const previous = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, previous, texel, 0 }); // OpCompositeExtract
            const maximum = try self.glslBinaryValue(40, .float32, previous, value); // FMax
            const zero = try self.constant(.float32, 0);
            const result = self.id();
            try self.emit(&self.body, 80, &.{ vector_type, result, maximum, zero, zero, zero }); // OpCompositeConstruct
            try self.emit(&self.body, 99, &.{ image, coordinates, result }); // OpImageWrite
            if (inst.globally_coherent) {
                try self.destination(inst.dst, .{ .id = previous, .value_type = .float32 });
            }
            try self.emit(&self.body, 225, &.{
                try self.constant(.bits32, 1),
                try self.constant(.bits32, 0x48), // AcquireRelease | UniformMemory
            }); // OpMemoryBarrier
            return;
        }

        const pointer_type = self.storage_image_texel_pointer_types[descriptor_index];
        const image_variable = self.storage_image_variables[descriptor_index];
        if (pointer_type == 0 or image_variable == 0) return Error.InvalidStorageBinding;
        const pointer = self.id();
        try self.emit(&self.body, 60, &.{
            pointer_type,
            pointer,
            image_variable,
            coordinates,
            try self.constant(.bits32, 0), // sample
        }); // OpImageTexelPointer
        const previous = self.id();
        try self.emit(&self.body, 5615, &.{
            self.float_type,
            previous,
            pointer,
            try self.constant(.bits32, 1), // ScopeDevice
            try self.constant(.bits32, 0), // MemorySemanticsNone
            value,
        }); // OpAtomicFMaxEXT
        self.uses_image_float32_atomic_min_max = true;
        if (inst.globally_coherent) {
            try self.destination(inst.dst, .{ .id = previous, .value_type = .float32 });
        }
        try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0x48), // AcquireRelease | UniformMemory
        }); // OpMemoryBarrier
    }

    /// FragCoord.xy scaled into 0..1 UVs for the active color-target extent.
    fn fragCoordUv(self: *Builder) Error![2]u32 {
        if (self.frag_coord_input == 0 or self.vector4_type == 0) {
            const half = try self.constant(.float32, @bitCast(@as(f32, 0.5)));
            return .{ half, half };
        }
        const coord = self.id();
        try self.emit(&self.body, 61, &.{ self.vector4_type, coord, self.frag_coord_input }); // OpLoad
        const x = self.id();
        const y = self.id();
        try self.emit(&self.body, 81, &.{ self.float_type, x, coord, 0 }); // OpCompositeExtract
        try self.emit(&self.body, 81, &.{ self.float_type, y, coord, 1 });
        const width: f32 = @floatFromInt(@max(self.fragment_extent[0], 1));
        const height: f32 = @floatFromInt(@max(self.fragment_extent[1], 1));
        const inv_w = try self.constant(.float32, @bitCast(@as(f32, 1.0) / width));
        const inv_h = try self.constant(.float32, @bitCast(@as(f32, 1.0) / height));
        const u = self.id();
        const v = self.id();
        try self.emit(&self.body, 133, &.{ self.float_type, u, x, inv_w }); // OpFMul
        try self.emit(&self.body, 133, &.{ self.float_type, v, y, inv_h });
        return .{ u, v };
    }

    fn sampleCoordinates(_: *Builder, raw_x: u32, raw_y: u32) Error![2]u32 {
        return .{ raw_x, raw_y };
    }

    fn imageIntegerAddressOperand(inst: instruction.Instruction, component: u32) Error!operand.Operand {
        if (!inst.image_sample_flags.a16) return imageAddressOperand(inst, component);
        // A16 packs unsigned X/Y and Z/mip pairs into address VGPRs. NSA
        // selects each packed register, not each individual 16-bit component.
        var result = try imageAddressOperand(inst, component / 2);
        result.sdwa_sel = @intCast(4 + component % 2);
        return result;
    }

    fn imageAddressOperand(inst: instruction.Instruction, component: u32) Error!operand.Operand {
        if (inst.src0.kind != .vgpr) return Error.UnsupportedBufferAddressing;
        if (component == 0) return inst.src0;
        if (inst.image_nsa_words != 0) {
            const nsa_index = component - 1;
            const nsa_count = @as(u32, inst.image_nsa_words) * 4;
            if (nsa_index >= nsa_count) return Error.UnsupportedBufferAddressing;
            return .{ .kind = .vgpr, .reg = inst.image_nsa_address[nsa_index] };
        }
        return consecutiveRegister(inst.src0, component);
    }

    fn loadVertexParameter(self: *Builder, attribute: u32, component: u32, vertex: u32) Error!u32 {
        const pointer = self.id();
        const result = self.id();
        try self.emit(&self.body, 65, &.{ self.fragment_scalar_input_pointer, pointer, self.parameter_variables[attribute], try self.constant(.bits32, vertex), try self.constant(.bits32, component) });
        try self.emit(&self.body, 61, &.{ self.float_type, result, pointer });
        return result;
    }

    fn interpolateParameter(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.stage != .fragment or inst.src1.kind != .integer_inline_constant) {
            return Error.InvalidStageInterface;
        }
        const attribute = inst.src1.value;
        // VINTRP's ATTRCHAN selects the component for every opcode. MOV's
        // VSRC selects P10/P20/P0 (2 means P0), not X/Y/Z/W.
        const component = inst.src2.value;
        if (attribute >= self.parameter_variables.len or component >= 4) {
            return Error.InvalidStageInterface;
        }

        if (self.fragment_default_values[attribute]) |preset| {
            if (inst.opcode == .v_interp_mov_f32 and inst.src0.value != 2) return Error.InvalidStageInterface;
            const one = if (component == 3) preset & 1 != 0 else preset & 2 != 0;
            const value = try self.constant(.float32, @bitCast(@as(f32, if (one) 1 else 0)));
            try self.destination(inst.dst, .{ .id = value, .value_type = .float32 });
            return;
        }

        const variable = self.parameter_variables[attribute];
        if (variable != 0 and self.fragment_per_vertex_mask & (@as(u32, 1) << @intCast(attribute)) != 0) {
            const base = try self.loadVertexParameter(attribute, component, 0);
            var value: u32 = undefined;
            if (inst.opcode == .v_interp_mov_f32) {
                if (inst.src0.value >= 3) return Error.InvalidStageInterface;
                value = if (inst.src0.value == 2) base else try self.loadVertexParameter(attribute, component, inst.src0.value + 1);
                if (inst.src0.value < 2 and self.fragment_custom_interpolation_mask & (@as(u32, 1) << @intCast(attribute)) == 0) {
                    value = try self.bvhBinary(131, self.float_type, value, base);
                }
            } else {
                const vertex: u32 = if (inst.opcode == .v_interp_p1_f32) 1 else 2;
                const delta = try self.bvhBinary(131, self.float_type, try self.loadVertexParameter(attribute, component, vertex), base);
                const weight = try self.source(inst.src0, .float32);
                const previous = if (vertex == 1) base else try self.source(inst.dst, .float32);
                value = self.id();
                try self.emit(&self.body, 12, &.{ self.float_type, value, self.ensureGlslStd450(), 50, delta, weight, previous });
            }
            try self.destination(inst.dst, .{ .id = value, .value_type = .float32 });
            return;
        }
        const value = if (variable != 0) blk: {
            const vector = self.id();
            try self.emit(&self.body, 61, &.{ self.vector4_type, vector, variable }); // OpLoad
            const scalar = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, scalar, vector, component }); // OpCompositeExtract
            break :blk scalar;
        } else blk: {
            // A malformed or partially recovered interface still gets a
            // deterministic screen-space fallback instead of an undefined VGPR.
            const uv = try self.fragCoordUv();
            if (component < 2) break :blk uv[component];
            break :blk try self.constant(.float32, @bitCast(@as(f32, 0)));
        };
        try self.destination(inst.dst, .{ .id = value, .value_type = .float32 });
    }

    /// Invert the cube face projection. With major=1 this constructs a cube
    /// direction; with major=0 it constructs its derivative on the same face.
    fn cubeFaceDirection(self: *Builder, u: u32, v: u32, face: u32, major: u32) Error![3]u32 {
        const zero = try self.constant(.float32, 0);
        const nu = try self.bvhBinary(131, self.float_type, zero, u);
        const nv = try self.bvhBinary(131, self.float_type, zero, v);
        const nm = try self.bvhBinary(131, self.float_type, zero, major);
        const faces = [6][3]u32{
            .{ major, nv, nu }, .{ nm, nv, u },
            .{ u, major, v },   .{ u, nm, nv },
            .{ u, nv, major },  .{ nu, nv, nm },
        };
        var direction = faces[0];
        for (1..6) |index| {
            const matches = try self.bvhBinary(170, self.bool_type, face, try self.constant(.bits32, @intCast(index)));
            for (0..3) |component| direction[component] = try self.bvhSelect(self.float_type, matches, faces[index][component], direction[component]);
        }
        return direction;
    }

    fn cubeSampleCoordinates(self: *Builder, s: u32, t: u32, face_code: u32, arrayed: bool) Error!u32 {
        // GCN/RDNA supplies S,T in [1,2] and float(cube_index * 8 + face),
        // not a direction vector. Vulkan selects the face from a direction.
        const packed_face = self.id();
        try self.emit(&self.body, 109, &.{ self.bits_type, packed_face, face_code }); // ConvertFToU
        const face = try self.bvhBinary(199, self.bits_type, packed_face, try self.constant(.bits32, 7));
        const center = try self.constant(.float32, @bitCast(@as(f32, 1.5)));
        const two = try self.constant(.float32, @bitCast(@as(f32, 2)));
        const u = try self.bvhBinary(133, self.float_type, two, try self.bvhBinary(131, self.float_type, s, center));
        const v = try self.bvhBinary(133, self.float_type, two, try self.bvhBinary(131, self.float_type, t, center));
        const d = try self.cubeFaceDirection(u, v, face, try self.constant(.float32, @bitCast(@as(f32, 1))));
        const coordinates = self.id();
        if (arrayed) {
            const index = try self.bvhBinary(194, self.bits_type, packed_face, try self.constant(.bits32, 3));
            const layer = self.id();
            try self.emit(&self.body, 112, &.{ self.float_type, layer, index });
            try self.emit(&self.body, 80, &.{ self.vector4_type, coordinates, d[0], d[1], d[2], layer });
        } else {
            try self.emit(&self.body, 80, &.{ self.vector3_type, coordinates, d[0], d[1], d[2] });
        }
        return coordinates;
    }

    fn sampleImage(self: *Builder, inst: instruction.Instruction) Error!void {
        // Opcode 0x20 is IMAGE_SAMPLE. 0x22 is IMAGE_SAMPLE_D: explicit
        // derivatives from VGPRs, lowered with SPIR-V Grad. 1D samples a
        // height-1 2D view so the host descriptor set stays 2D-only.
        const explicit_grad = inst.image_sample_flags.derivative;
        const implicit_lod = !inst.image_sample_flags.lod and
            !inst.image_sample_flags.bias and
            !inst.image_sample_flags.level_zero and
            !explicit_grad;
        const level_zero = inst.image_sample_flags.level_zero;
        const explicit_lod = inst.image_sample_flags.lod;
        const biased_lod = inst.image_sample_flags.bias;
        const compare = inst.image_sample_flags.compare;
        const one_dimensional = inst.image_dimension == .dim_1d;
        const one_dimensional_array = inst.image_dimension == .dim_1d_array;
        const requested_dimension: SampledImageDimension = switch (inst.image_dimension) {
            .dim_1d, .dim_2d => .two_d,
            .dim_1d_array => .two_d_array,
            .dim_3d => .three_d,
            // GFX10 DIM=3 is Cube. The historical enum name predates the
            // sampled-image implementation and is retained for ABI stability.
            .dim_2d_array => .cube,
            .dim_2d_array_alt => .two_d_array,
            else => return Error.UnsupportedOpcode,
        };
        if (inst.src0.kind != .vgpr or inst.src1.kind != .sgpr or inst.src2.kind != .sgpr) {
            return Error.UnsupportedBufferAddressing;
        }
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse {
            return Error.InvalidStorageBinding;
        };
        const image_dimension = binding.dimension;
        if (binding.anisotropy) |aniso| {
            if (self.stage != .fragment or (image_dimension != .two_d and image_dimension != .two_d_array) or
                (inst.image_dimension != .dim_2d and inst.image_dimension != .dim_2d_array_alt) or
                @as(u16, @bitCast(inst.image_sample_flags)) != 0 or binding.texel_coordinates_extent != null or
                aniso.max_taps < 2 or aniso.max_taps > 16 or !std.math.isPowerOfTwo(aniso.max_taps) or
                aniso.extent[0] == 0 or aniso.extent[1] == 0 or aniso.extent[0] > 16384 or aniso.extent[1] > 16384 or
                !std.math.isFinite(aniso.lod_bias)) return Error.UnsupportedOpcode;
        }
        if (binding.texel_coordinates_extent) |extent| {
            if (self.stage != .fragment or image_dimension != .two_d or inst.image_dimension != .dim_2d or
                @as(u16, @bitCast(inst.image_sample_flags)) != 0 or
                extent[0] == 0 or extent[1] == 0 or extent[0] > 16384 or extent[1] > 16384)
                return Error.UnsupportedOpcode;
        }
        const instruction_coordinate_components: u8 = if (one_dimensional)
            1
        else if (one_dimensional_array)
            2
        else if (requested_dimension == .two_d)
            2
        else
            3;
        const gradient_components: u8 = if (!explicit_grad) 0 else switch (inst.image_dimension) {
            .dim_1d, .dim_1d_array => 2,
            .dim_3d => 6,
            else => 4,
        };
        const extra_components: u8 = @intFromBool(inst.image_sample_flags.offset) +
            @intFromBool(compare) +
            @intFromBool(explicit_lod or biased_lod) +
            gradient_components;
        if ((self.stage != .vertex and self.stage != .fragment and self.stage != .compute) or
            sampledImageArray(self, binding) == 0 or
            (!implicit_lod and !level_zero and !explicit_lod and !biased_lod and !explicit_grad) or
            ((self.stage == .vertex or self.stage == .compute) and
                !level_zero and !explicit_lod and !explicit_grad) or
            inst.image_address_components != instruction_coordinate_components + extra_components or
            inst.data_mask == 0)
        {
            return Error.UnsupportedOpcode;
        }
        // GFX10 address VGPRs are packed as offset, bias, depth reference,
        // derivatives, then the DIM coordinate body. Explicit LOD follows
        // that body. NSA changes the register locations, not this ordering.
        const bias_index: u32 = @intFromBool(inst.image_sample_flags.offset);
        const dref_index = bias_index + @intFromBool(biased_lod);
        const gradient_base = dref_index + @intFromBool(compare);
        const coordinate_base = gradient_base + gradient_components;
        const lod_index = coordinate_base + instruction_coordinate_components;
        const raw_x = try self.source(try imageAddressOperand(inst, coordinate_base), .float32);
        var coordinates = self.id();
        if (one_dimensional) {
            const coordinate_y = try self.constant(.float32, @bitCast(@as(f32, 0.5)));
            try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), coordinates, raw_x, coordinate_y });
        } else if (one_dimensional_array) {
            // A 1D array samples the same height-one 2D view, with the array
            // index carried in the Z coordinate of a 2D-array image.
            const coordinate_y = try self.constant(.float32, @bitCast(@as(f32, 0.5)));
            const layer = try self.source(try imageAddressOperand(inst, coordinate_base + 1), .float32);
            try self.emit(&self.body, 80, &.{ try self.ensureFloatVec3(), coordinates, raw_x, coordinate_y, layer });
        } else {
            const raw_y = try self.source(try imageAddressOperand(inst, coordinate_base + 1), .float32);
            var coordinate_x, var coordinate_y = try self.sampleCoordinates(raw_x, raw_y);
            if (binding.texel_coordinates_extent) |extent| {
                coordinate_x = try self.bvhBinary(136, self.float_type, coordinate_x, try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(extent[0])))));
                coordinate_y = try self.bvhBinary(136, self.float_type, coordinate_y, try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(extent[1])))));
            }
            if (image_dimension != .two_d) {
                const coordinate_z = try self.source(try imageAddressOperand(inst, coordinate_base + 2), .float32);
                if (image_dimension == .cube) {
                    coordinates = try self.cubeSampleCoordinates(coordinate_x, coordinate_y, coordinate_z, true);
                } else {
                    try self.emit(&self.body, 80, &.{ try self.ensureFloatVec3(), coordinates, coordinate_x, coordinate_y, coordinate_z });
                }
            } else {
                try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), coordinates, coordinate_x, coordinate_y });
            }
        }
        const sampled_image = try self.loadSampledImage(binding, inst);
        if (inst.image_sample_flags.offset) {
            coordinates = try self.adjustSampleCoordinates(inst, sampled_image, coordinates, binding);
        }
        const sampled = self.id();
        if (compare) {
            const dref = try self.source(try imageAddressOperand(inst, dref_index), .float32);
            if (level_zero or explicit_lod) {
                const lod = if (explicit_lod)
                    try self.source(try imageAddressOperand(inst, lod_index), .float32)
                else
                    try self.constant(.float32, @bitCast(@as(f32, 0)));
                try self.emit(&self.body, 90, &.{
                    self.float_type,
                    sampled,
                    sampled_image,
                    coordinates,
                    dref,
                    0x2,
                    lod,
                }); // OpImageSampleDrefExplicitLod
            } else if (biased_lod) {
                const bias = try self.source(try imageAddressOperand(inst, bias_index), .float32);
                try self.emit(&self.body, 89, &.{
                    self.float_type,
                    sampled,
                    sampled_image,
                    coordinates,
                    dref,
                    0x1,
                    bias,
                }); // OpImageSampleDrefImplicitLod
            } else if (explicit_grad) {
                const dx, const dy = try self.sampleExplicitGradients(inst, image_dimension, one_dimensional or one_dimensional_array, gradient_base);
                try self.emit(&self.body, 90, &.{
                    self.float_type,
                    sampled,
                    sampled_image,
                    coordinates,
                    dref,
                    0x4, // ImageOperands Grad
                    dx,
                    dy,
                }); // OpImageSampleDrefExplicitLod
            } else {
                try self.emit(&self.body, 89, &.{
                    self.float_type,
                    sampled,
                    sampled_image,
                    coordinates,
                    dref,
                }); // OpImageSampleDrefImplicitLod
            }
            var destination_index: u32 = 0;
            for (0..4) |component| {
                const bit = @as(u4, 1) << @intCast(component);
                if (inst.data_mask & bit == 0) continue;
                const value = if (destination_index == 0)
                    sampled
                else
                    try self.constant(.float32, 0);
                try self.imageResultComponent(
                    inst,
                    destination_index,
                    .{ .id = value, .value_type = .float32 },
                );
                destination_index += 1;
            }
            return;
        }
        if (binding.anisotropy) |aniso| {
            try self.sampleAnisotropic(sampled, sampled_image, coordinates, image_dimension, aniso);
        } else if (level_zero or explicit_lod or binding.texel_coordinates_extent != null) {
            // Compute shaders have no implicit derivatives. GFX10's
            // image_sample_lz names mip zero explicitly, which maps directly to
            // an explicit SPIR-V Lod operand and is valid in every shader stage.
            const lod = if (explicit_lod)
                try self.source(try imageAddressOperand(inst, lod_index), .float32)
            else
                try self.constant(.float32, @bitCast(@as(f32, 0)));
            try self.emit(&self.body, 88, &.{
                self.vector4_type,
                sampled,
                sampled_image,
                coordinates,
                0x2, // ImageOperands Lod
                lod,
            }); // OpImageSampleExplicitLod
        } else if (biased_lod) {
            const bias = try self.source(try imageAddressOperand(inst, bias_index), .float32);
            try self.emit(&self.body, 87, &.{
                self.vector4_type,
                sampled,
                sampled_image,
                coordinates,
                0x1, // ImageOperands Bias
                bias,
            }); // OpImageSampleImplicitLod
        } else if (explicit_grad) {
            const dx, const dy = try self.sampleExplicitGradients(inst, image_dimension, one_dimensional or one_dimensional_array, gradient_base);
            try self.emit(&self.body, 88, &.{
                self.vector4_type,
                sampled,
                sampled_image,
                coordinates,
                0x4, // ImageOperands Grad
                dx,
                dy,
            }); // OpImageSampleExplicitLod
        } else {
            try self.emit(&self.body, 87, &.{ self.vector4_type, sampled, sampled_image, coordinates }); // OpImageSampleImplicitLod
        }

        var destination_index: u32 = 0;
        for (0..4) |component| {
            const bit = @as(u4, 1) << @intCast(component);
            if (inst.data_mask & bit == 0) continue;
            const value = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, value, sampled, @intCast(component) }); // OpCompositeExtract
            try self.imageResultComponent(
                inst,
                destination_index,
                .{ .id = value, .value_type = .float32 },
            );
            destination_index += 1;
        }
    }

    fn sampleAnisotropic(self: *Builder, result: u32, image: u32, coordinates: u32, dimension: SampledImageDimension, aniso: ShaderAnisotropy) Error!void {
        // A bounded line of point/bilinear samples follows the footprint's
        // longer screen derivative. Its perpendicular width and tap limit
        // select the mip. Hardware anisotropy algorithms are implementation
        // dependent; this preserves guest XY/mip filtering rather than
        // silently substituting D3D's mandatory bilinear anisotropic filter.
        const zero = try self.constant(.float32, 0);
        const one = try self.constant(.float32, @bitCast(@as(f32, 1)));
        const half = try self.constant(.float32, @bitCast(@as(f32, 0.5)));
        const limit = try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(aniso.max_taps))));
        var uv: [2]u32 = undefined;
        var gradients: [2][2]u32 = undefined;
        var texel_gradients: [2][2]u32 = undefined;
        for (0..2) |axis| {
            uv[axis] = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, uv[axis], coordinates, @intCast(axis) });
            const size = try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(aniso.extent[axis]))));
            for (0..2) |derivative| {
                gradients[derivative][axis] = self.id();
                try self.emit(&self.body, @intCast(207 + derivative), &.{ self.float_type, gradients[derivative][axis], uv[axis] });
                texel_gradients[derivative][axis] = try self.bvhBinary(133, self.float_type, gradients[derivative][axis], size);
            }
        }
        var lengths: [2]u32 = undefined;
        for (texel_gradients, 0..) |g, i| {
            const squared = try self.bvhBinary(129, self.float_type, try self.bvhBinary(133, self.float_type, g[0], g[0]), try self.bvhBinary(133, self.float_type, g[1], g[1]));
            lengths[i] = self.id();
            try self.emit(&self.body, 12, &.{ self.float_type, lengths[i], self.ensureGlslStd450(), 31, squared }); // Sqrt
        }
        const x_major = try self.bvhBinary(186, self.bool_type, lengths[0], lengths[1]);
        const major = try self.bvhSelect(self.float_type, x_major, lengths[0], lengths[1]);
        const major_safe = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, major_safe, self.ensureGlslStd450(), 40, major, one }); // FMax
        const determinant = try self.bvhBinary(131, self.float_type, try self.bvhBinary(133, self.float_type, texel_gradients[0][0], texel_gradients[1][1]), try self.bvhBinary(133, self.float_type, texel_gradients[0][1], texel_gradients[1][0]));
        const area = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, area, self.ensureGlslStd450(), 4, determinant }); // FAbs
        const perpendicular = try self.bvhBinary(136, self.float_type, area, major_safe);
        const capped_width = try self.bvhBinary(136, self.float_type, major_safe, limit);
        const width = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, width, self.ensureGlslStd450(), 40, perpendicular, capped_width });
        const minified_width = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, minified_width, self.ensureGlslStd450(), 40, width, one });
        const ratio = try self.bvhBinary(136, self.float_type, major_safe, minified_width);
        // Interpolated derivatives can straddle an exact integer by a few
        // ulps. Avoid alternating N and N+1 taps across an otherwise uniform
        // footprint (particularly visible with nearest-neighbour texels).
        const stable_ratio = try self.bvhBinary(131, self.float_type, ratio, try self.constant(.float32, @bitCast(@as(f32, 0.0001))));
        const rounded = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, rounded, self.ensureGlslStd450(), 9, stable_ratio }); // Ceil
        const taps = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, taps, self.ensureGlslStd450(), 43, rounded, one, limit }); // FClamp
        const raw_lod = self.id();
        try self.emit(&self.body, 12, &.{ self.float_type, raw_lod, self.ensureGlslStd450(), 30, minified_width }); // Log2
        const lod = try self.bvhBinary(129, self.float_type, raw_lod, try self.constant(.float32, @bitCast(aniso.lod_bias)));
        const direction = [2]u32{
            try self.bvhSelect(self.float_type, x_major, gradients[0][0], gradients[1][0]),
            try self.bvhSelect(self.float_type, x_major, gradients[0][1], gradients[1][1]),
        };
        const layer = self.id();
        if (dimension == .two_d_array) try self.emit(&self.body, 81, &.{ self.float_type, layer, coordinates, 2 });
        var sum = self.id();
        try self.emit(&self.body, 80, &.{ self.vector4_type, sum, zero, zero, zero, zero });
        for (0..aniso.max_taps) |i| {
            const index = try self.constant(.float32, @bitCast(@as(f32, @floatFromInt(i))));
            const active = try self.bvhBinary(184, self.bool_type, index, taps); // FOrdLessThan
            const safe_index = try self.bvhSelect(self.float_type, active, index, zero);
            const fraction = try self.bvhBinary(131, self.float_type, try self.bvhBinary(136, self.float_type, try self.bvhBinary(129, self.float_type, safe_index, half), taps), half);
            const u = try self.bvhBinary(129, self.float_type, uv[0], try self.bvhBinary(133, self.float_type, direction[0], fraction));
            const v = try self.bvhBinary(129, self.float_type, uv[1], try self.bvhBinary(133, self.float_type, direction[1], fraction));
            const coord = self.id();
            if (dimension == .two_d_array) {
                try self.emit(&self.body, 80, &.{ self.vector3_type, coord, u, v, layer });
            } else try self.emit(&self.body, 80, &.{ self.vector2_type, coord, u, v });
            const tap = self.id();
            try self.emit(&self.body, 88, &.{ self.vector4_type, tap, image, coord, 2, lod });
            const weighted = self.id();
            const weight = try self.bvhBinary(136, self.float_type, try self.bvhSelect(self.float_type, active, one, zero), taps);
            try self.emit(&self.body, 142, &.{ self.vector4_type, weighted, tap, weight }); // VectorTimesScalar
            sum = try self.bvhBinary(129, self.vector4_type, sum, weighted);
        }
        try self.emit(&self.body, 83, &.{ self.vector4_type, result, sum }); // CopyObject
    }

    fn sampleExplicitGradients(
        self: *Builder,
        inst: instruction.Instruction,
        image_dimension: SampledImageDimension,
        one_dimensional: bool,
        gradient_base: u32,
    ) Error![2]u32 {
        const zero = try self.constant(.float32, @bitCast(@as(f32, 0)));
        if (one_dimensional) {
            const vector_type = try self.ensureFloatVec2();
            const dudx = try self.source(try imageAddressOperand(inst, gradient_base), .float32);
            const dudy = try self.source(try imageAddressOperand(inst, gradient_base + 1), .float32);
            const dx = self.id();
            const dy = self.id();
            try self.emit(&self.body, 80, &.{ vector_type, dx, dudx, zero });
            try self.emit(&self.body, 80, &.{ vector_type, dy, dudy, zero });
            return .{ dx, dy };
        }
        const dudx = try self.source(try imageAddressOperand(inst, gradient_base), .float32);
        const dvdx = try self.source(try imageAddressOperand(inst, gradient_base + 1), .float32);
        if (image_dimension == .three_d) {
            const dwdx = try self.source(try imageAddressOperand(inst, gradient_base + 2), .float32);
            const dudy = try self.source(try imageAddressOperand(inst, gradient_base + 3), .float32);
            const dvdy = try self.source(try imageAddressOperand(inst, gradient_base + 4), .float32);
            const dwdy = try self.source(try imageAddressOperand(inst, gradient_base + 5), .float32);
            const dx = self.id();
            const dy = self.id();
            try self.emit(&self.body, 80, &.{ self.vector3_type, dx, dudx, dvdx, dwdx });
            try self.emit(&self.body, 80, &.{ self.vector3_type, dy, dudy, dvdy, dwdy });
            return .{ dx, dy };
        }
        const dy_base = gradient_base + @as(u32, if (inst.image_dimension == .dim_3d) 3 else 2);
        const dudy = try self.source(try imageAddressOperand(inst, dy_base), .float32);
        const dvdy = try self.source(try imageAddressOperand(inst, dy_base + 1), .float32);
        // Array layers select an image; they are not a spatial derivative.
        // SPIR-V Grad excludes the layer component of 2D-array coordinates.
        if (image_dimension == .two_d or image_dimension == .two_d_array) {
            const vector_type = try self.ensureFloatVec2();
            const dx = self.id();
            const dy = self.id();
            try self.emit(&self.body, 80, &.{ vector_type, dx, dudx, dvdx });
            try self.emit(&self.body, 80, &.{ vector_type, dy, dudy, dvdy });
            return .{ dx, dy };
        }
        const face_code = try self.source(try imageAddressOperand(inst, gradient_base + 6), .float32);
        const packed_face = self.id();
        try self.emit(&self.body, 109, &.{ self.bits_type, packed_face, face_code });
        const face = try self.bvhBinary(199, self.bits_type, packed_face, try self.constant(.bits32, 7));
        const two = try self.constant(.float32, @bitCast(@as(f32, 2)));
        var gradients: [2]u32 = undefined;
        for ([2][2]u32{ .{ dudx, dvdx }, .{ dudy, dvdy } }, 0..) |gradient, index| {
            const d = try self.cubeFaceDirection(
                try self.bvhBinary(133, self.float_type, two, gradient[0]),
                try self.bvhBinary(133, self.float_type, two, gradient[1]),
                face,
                zero,
            );
            gradients[index] = self.id();
            try self.emit(&self.body, 80, &.{ self.vector3_type, gradients[index], d[0], d[1], d[2] });
        }
        return gradients;
    }

    fn imageTexelOffset(self: *Builder, inst: instruction.Instruction) Error!u32 {
        const packed_bits = try self.source(try imageAddressOperand(inst, 0), .bits32);
        const packed_signed = try self.convert(.{ .id = packed_bits, .value_type = .bits32 }, .sint32);
        const bit_zero = try self.constant(.sint32, 0);
        const bit_eight = try self.constant(.sint32, 8);
        const six = try self.constant(.sint32, 6);
        const offset_x = self.id();
        const offset_y = self.id();
        try self.emit(&self.body, 202, &.{ self.signed_type, offset_x, packed_signed, bit_zero, six }); // OpBitFieldSExtract
        try self.emit(&self.body, 202, &.{ self.signed_type, offset_y, packed_signed, bit_eight, six });
        const offset = self.id();
        try self.emit(&self.body, 80, &.{ try self.ensureSignedVec2(), offset, offset_x, offset_y });
        return offset;
    }

    /// Vulkan 1.2 only accepts a dynamically computed `Offset` image operand
    /// on gather operations. GFX10 sample instructions carry that offset in a
    /// VGPR, so fold it into normalized 2D coordinates instead. Non-2D views
    /// keep their original coordinates until their dimension-specific offset
    /// rules are modelled; this is still valid SPIR-V and avoids feeding an
    /// illegal module to the host driver.
    fn adjustSampleCoordinates(
        self: *Builder,
        inst: instruction.Instruction,
        sampled_image: u32,
        coordinates: u32,
        binding: SampledImageBinding,
    ) Error!u32 {
        const dimension = binding.dimension;
        if (dimension != .two_d) return coordinates;

        self.uses_image_query = true;
        const offset = try self.imageTexelOffset(inst);
        const offset_x = self.id();
        const offset_y = self.id();
        try self.emit(&self.body, 81, &.{ self.signed_type, offset_x, offset, 0 });
        try self.emit(&self.body, 81, &.{ self.signed_type, offset_y, offset, 1 });

        const image = self.id();
        try self.emit(&self.body, 100, &.{ sampledImageImageType(self, binding), image, sampled_image }); // OpImage
        const size = self.id();
        try self.emit(&self.body, 103, &.{
            try self.ensureBitsVec2(),
            size,
            image,
            try self.constant(.bits32, 0),
        }); // OpImageQuerySizeLod
        const width = self.id();
        const height = self.id();
        try self.emit(&self.body, 81, &.{ self.bits_type, width, size, 0 });
        try self.emit(&self.body, 81, &.{ self.bits_type, height, size, 1 });

        const width_float = self.id();
        const height_float = self.id();
        const offset_x_float = self.id();
        const offset_y_float = self.id();
        try self.emit(&self.body, 112, &.{ self.float_type, width_float, width }); // OpConvertUToF
        try self.emit(&self.body, 112, &.{ self.float_type, height_float, height });
        try self.emit(&self.body, 111, &.{ self.float_type, offset_x_float, offset_x }); // OpConvertSToF
        try self.emit(&self.body, 111, &.{ self.float_type, offset_y_float, offset_y });
        const delta_x = self.id();
        const delta_y = self.id();
        try self.emit(&self.body, 136, &.{ self.float_type, delta_x, offset_x_float, width_float }); // OpFDiv
        try self.emit(&self.body, 136, &.{ self.float_type, delta_y, offset_y_float, height_float });

        const coordinate_x = self.id();
        const coordinate_y = self.id();
        try self.emit(&self.body, 81, &.{ self.float_type, coordinate_x, coordinates, 0 });
        try self.emit(&self.body, 81, &.{ self.float_type, coordinate_y, coordinates, 1 });
        const adjusted_x = self.id();
        const adjusted_y = self.id();
        try self.emit(&self.body, 129, &.{ self.float_type, adjusted_x, coordinate_x, delta_x }); // OpFAdd
        try self.emit(&self.body, 129, &.{ self.float_type, adjusted_y, coordinate_y, delta_y });
        const adjusted = self.id();
        try self.emit(&self.body, 80, &.{ self.vector2_type, adjusted, adjusted_x, adjusted_y });
        return adjusted;
    }

    fn horizontalGather(self: *Builder, inst: instruction.Instruction) Error!void {
        const flags: u16 = @bitCast(inst.image_sample_flags);
        if (flags != 1 << 9 or inst.image_r128 or inst.data_mask == 0 or
            (inst.image_dimension != .dim_2d and !(inst.image_packed and inst.image_dimension == .dim_1d)) or
            (!inst.image_packed and @popCount(inst.data_mask) != 1)) return Error.UnsupportedOpcode;
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        if (binding.dimension != .two_d or binding.comparison or binding.candidate_words != null or binding.lookup != null)
            return Error.UnsupportedOpcode;
        const format = binding.multi_texel_format orelse return Error.InvalidStorageBinding;
        const info = horizontalGatherFormat(inst, format) orelse return Error.UnsupportedOpcode;
        const vector_type = try self.ensureVec4(info.value_type);
        const sampled = try self.loadSampledImage(binding, inst);
        const x = try self.source(try imageAddressOperand(inst, 0), .float32);
        const y = if (inst.image_dimension == .dim_2d) try self.source(try imageAddressOperand(inst, 1), .float32) else try self.constant(.float32, 0);
        if (!inst.image_packed and self.sampler_array == 0) {
            // ConstOffsets gathers from the same lower-left footprint texel,
            // unlike a normal 2x2 gather. Native sampling retains address modes.
            self.uses_image_gather_extended = true;
            const coords = self.id();
            try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), coords, x, y });
            var offsets: [4]u32 = undefined;
            for (&offsets, 0..) |*offset, index| {
                offset.* = self.id();
                try self.emit(&self.declarations, 44, &.{ try self.ensureSignedVec2(), offset.*, try self.constant(.sint32, @bitCast(@as(i32, @intCast(index)) - 1)), try self.constant(.sint32, 0) });
            }
            const array_type = self.id();
            try self.emit(&self.declarations, 28, &.{ array_type, try self.ensureSignedVec2(), try self.constant(.bits32, 4) });
            const offset_array = self.id();
            try self.emit(&self.declarations, 44, &.{ array_type, offset_array, offsets[0], offsets[1], offsets[2], offsets[3] });
            const gathered = self.id();
            try self.emit(&self.body, 96, &.{ vector_type, gathered, sampled, coords, try self.constant(.bits32, @ctz(inst.data_mask)), 0x20, offset_array });
            for (0..4) |index| {
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.typeId(info.value_type), value, gathered, @intCast(index) });
                try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{ .id = value, .value_type = info.value_type });
            }
            return;
        }
        const zero = try self.constant(.bits32, 0);
        var stream: [4]u32 = @splat(zero);
        const texel_bits: u32 = @as(u32, info.component_bits) * info.components;
        // Measured packed gather returns zero words for texels wider than 32
        // bits; it does not truncate each wide texel or read a larger stream.
        if (!inst.image_packed or texel_bits <= 32) {
            self.uses_image_query = true;
            const image = self.id();
            try self.emit(&self.body, 100, &.{ sampledImageImageType(self, binding), image, sampled });
            const size = self.id();
            try self.emit(&self.body, 103, &.{ try self.ensureBitsVec2(), size, image, zero });
            var extents: [2]u32 = undefined;
            var floors: [2]u32 = undefined;
            var limits: [2]u32 = undefined;
            for ([_]u32{ x, y }, 0..) |coordinate, axis| {
                const extent = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, extent, size, @intCast(axis) });
                extents[axis] = self.id();
                try self.emit(&self.body, 112, &.{ self.float_type, extents[axis], extent });
                var scaled = try self.bvhBinary(133, self.float_type, coordinate, extents[axis]);
                if (axis == 0 or !inst.image_packed) scaled = try self.bvhBinary(131, self.float_type, scaled, try self.constant(.float32, @bitCast(@as(f32, 0.5))));
                floors[axis] = try self.glslFloatUnaryValue(8, scaled);
                limits[axis] = try self.resinfoBinary(130, extent, try self.constant(.bits32, 1));
            }
            if (!inst.image_packed) {
                // MoltenVK cannot expand ConstOffsets on OpSampledImage.
                // Use the point sampler at the four texel centers so the
                // sampler still applies wrap/clamp to each individual tap.
                const lod = try self.constant(.float32, 0);
                const row = try self.bvhBinary(129, self.float_type, floors[1], try self.constant(.float32, @bitCast(@as(f32, 0.5))));
                const v = try self.bvhBinary(136, self.float_type, row, extents[1]);
                for ([_]f32{ -0.5, 0.5, 1.5, 2.5 }, 0..) |dx, index| {
                    const column = try self.bvhBinary(129, self.float_type, floors[0], try self.constant(.float32, @bitCast(dx)));
                    const u = try self.bvhBinary(136, self.float_type, column, extents[0]);
                    const coords = self.id();
                    try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), coords, u, v });
                    const texel = self.id();
                    try self.emit(&self.body, 88, &.{ vector_type, texel, sampled, coords, 2, lod });
                    const value = self.id();
                    try self.emit(&self.body, 81, &.{ self.typeId(info.value_type), value, texel, @ctz(inst.data_mask) });
                    try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{ .id = value, .value_type = info.value_type });
                }
                return;
            }
            const row_inside = try self.bvhBinary(184, self.bool_type, floors[1], extents[1]);
            // Clamp in float before integer conversion: finite coordinates far
            // outside the image must not overflow OpConvertFToS.
            var indices: [2]u32 = undefined;
            for (floors, 0..) |floor, axis| {
                const low = try self.constant(.float32, @bitCast(@as(f32, if (axis == 0) -2 else 0)));
                const clamped = try self.glslBinaryValue(37, .float32, try self.glslBinaryValue(40, .float32, floor, low), extents[axis]);
                indices[axis] = self.id();
                try self.emit(&self.body, 110, &.{ self.signed_type, indices[axis], clamped });
            }
            const last_y = try self.convert(.{ .id = limits[1], .value_type = .bits32 }, .sint32);
            const row = try self.glslBinaryValue(39, .sint32, indices[1], last_y); // SMin
            const last_x = try self.convert(.{ .id = limits[0], .value_type = .bits32 }, .sint32);
            for (0..4) |element| {
                const column = try self.bvhBinary(128, self.signed_type, indices[0], try self.constant(.sint32, @bitCast(@as(i32, @intCast(element)) - 1)));
                const clamped = try self.glslBinaryValue(39, .sint32, try self.glslBinaryValue(42, .sint32, column, try self.constant(.sint32, 0)), last_x);
                const coords = self.id();
                try self.emit(&self.body, 80, &.{ try self.ensureSignedVec2(), coords, clamped, row });
                const texel = self.id();
                try self.emit(&self.body, 95, &.{ vector_type, texel, image, coords, 2, zero });
                for (0..info.components) |component| {
                    const scalar = self.id();
                    try self.emit(&self.body, 81, &.{ self.typeId(info.value_type), scalar, texel, @intCast(component) });
                    var bits = scalar;
                    if (info.unorm) {
                        const maximum: f32 = @floatFromInt((@as(u32, 1) << @intCast(info.component_bits)) - 1);
                        const scaled = try self.bvhBinary(133, self.float_type, scalar, try self.constant(.float32, @bitCast(maximum)));
                        const rounded = try self.glslFloatUnaryValue(2, scaled);
                        bits = self.id();
                        try self.emit(&self.body, 109, &.{ self.bits_type, bits, rounded });
                    } else bits = try self.convert(.{ .id = scalar, .value_type = info.value_type }, .bits32);
                    if (info.component_bits < 32) bits = try self.andBits(bits, (@as(u32, 1) << @intCast(info.component_bits)) - 1);
                    bits = try self.resinfoSelect(row_inside, bits, zero);
                    const position = element * texel_bits + component * info.component_bits;
                    const shift = position % 32;
                    if (shift != 0) bits = try self.resinfoBinary(196, bits, try self.constant(.bits32, @intCast(shift)));
                    stream[position / 32] = try self.resinfoBinary(197, stream[position / 32], bits);
                }
            }
        }
        var destination_index: u32 = 0;
        for (stream, 0..) |word, bit| {
            if (inst.data_mask & (@as(u4, 1) << @intCast(bit)) == 0) continue;
            try self.destination(try consecutiveRegister(inst.dst, destination_index), .{ .id = word, .value_type = .bits32 });
            destination_index += 1;
        }
    }

    fn gatherImage(self: *Builder, inst: instruction.Instruction) Error!void {
        if (inst.image_sample_flags.gather_horizontal) return self.horizontalGather(inst);
        const arrayed = inst.image_dimension == .dim_2d_array_alt;
        const coordinate_count: u8 = if (arrayed) 3 else 2;
        const flags: u16 = @bitCast(inst.image_sample_flags);
        const supported_flags = (@as(u16, 1) << 11) | (@as(u16, 1) << 5) | (@as(u16, 1) << 4) | 1;
        const compare = inst.image_sample_flags.compare;
        const supported_with_compare = supported_flags | (@as(u16, 1) << 3);
        if ((self.stage != .fragment and self.stage != .compute) or
            (inst.image_dimension != .dim_2d and !arrayed) or
            (!inst.image_sample_flags.level_zero and !inst.image_sample_flags.lod) or
            flags & ~(if (compare) supported_with_compare else supported_flags) != 0 or
            inst.data_mask == 0 or
            inst.image_address_components != coordinate_count + @as(u8, @intFromBool(inst.image_sample_flags.offset)) +
                @as(u8, @intFromBool(compare)) + @as(u8, @intFromBool(inst.image_sample_flags.lod)))
        {
            return Error.UnsupportedOpcode;
        }
        if (inst.src0.kind != .vgpr or inst.src1.kind != .sgpr or inst.src2.kind != .sgpr) {
            return Error.UnsupportedBufferAddressing;
        }
        const binding = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse
            return Error.InvalidStorageBinding;
        const dimension: SampledImageDimension = if (arrayed) .two_d_array else .two_d;
        if (binding.dimension != dimension or sampledImageArray(self, binding) == 0) {
            return Error.InvalidStorageBinding;
        }
        self.uses_image_gather_extended = self.uses_image_gather_extended or inst.image_sample_flags.offset;

        const dref_index: u32 = @intFromBool(inst.image_sample_flags.offset);
        const coordinate_base = dref_index + @intFromBool(compare);
        const raw_x = try self.source(try imageAddressOperand(inst, coordinate_base), .float32);
        const raw_y = try self.source(try imageAddressOperand(inst, coordinate_base + 1), .float32);
        const layer = if (arrayed) try self.source(try imageAddressOperand(inst, coordinate_base + 2), .float32) else null;
        const coordinates = self.id();
        if (layer) |array_layer| {
            try self.emit(&self.body, 80, &.{ self.vector3_type, coordinates, raw_x, raw_y, array_layer });
        } else {
            try self.emit(&self.body, 80, &.{ self.vector2_type, coordinates, raw_x, raw_y });
        }

        const sampled_image = try self.loadSampledImage(binding, inst);

        const component: u32 = @ctz(inst.data_mask);
        if (self.stage == .compute or inst.image_sample_flags.lod or compare) {
            // SPIR-V does not permit a Lod operand on OpImageGather, while a
            // compute shader cannot use the implicit-derivative form. Sample
            // the four texel centers at the selected mip and compare each
            // fetched depth separately. This also works when depth is exposed
            // through an ordinary R32/R16 sampled view.
            if (sampledImageImageType(self, binding) == 0) return Error.InvalidStorageBinding;
            const dref = if (compare)
                try self.source(try imageAddressOperand(inst, dref_index), .float32)
            else
                null;
            const packed_offset = if (inst.image_sample_flags.offset)
                try self.imageTexelOffset(inst)
            else
                null;
            const base_offset_x = if (packed_offset) |offset| blk: {
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.signed_type, value, offset, 0 }); // OpCompositeExtract
                break :blk value;
            } else try self.constant(.sint32, 0);
            const base_offset_y = if (packed_offset) |offset| blk: {
                const value = self.id();
                try self.emit(&self.body, 81, &.{ self.signed_type, value, offset, 1 }); // OpCompositeExtract
                break :blk value;
            } else try self.constant(.sint32, 0);

            self.uses_image_query = true;
            const image = self.id();
            try self.emit(&self.body, 100, &.{ sampledImageImageType(self, binding), image, sampled_image }); // OpImage
            var lod = try self.constant(.float32, 0);
            var mip = try self.constant(.bits32, 0);
            if (inst.image_sample_flags.lod) {
                const requested = try self.source(try imageAddressOperand(inst, coordinate_base + coordinate_count), .float32);
                const lod_lower = try self.glslBinaryValue(40, .float32, requested, try self.constant(.float32, @bitCast(binding.minimum_lod)));
                const lod_upper = try self.glslBinaryValue(37, .float32, lod_lower, try self.constant(.float32, @bitCast(binding.maximum_lod)));
                const rounded = self.id();
                try self.emit(&self.body, 129, &.{ self.float_type, rounded, lod_upper, try self.constant(.float32, @bitCast(@as(f32, 0.5))) });
                const integer_lod = try self.glslFloatUnaryValue(8, rounded); // Floor
                const levels = self.id();
                try self.emit(&self.body, 106, &.{ self.bits_type, levels, image });
                const last = self.id();
                try self.emit(&self.body, 130, &.{ self.bits_type, last, levels, try self.constant(.bits32, 1) });
                const last_float = self.id();
                try self.emit(&self.body, 112, &.{ self.float_type, last_float, last });
                lod = try self.glslBinaryValue(37, .float32, try self.glslBinaryValue(40, .float32, integer_lod, try self.constant(.float32, 0)), last_float);
                mip = self.id();
                try self.emit(&self.body, 109, &.{ self.bits_type, mip, lod }); // OpConvertFToU
            }
            const size = self.id();
            try self.emit(&self.body, 103, &.{
                if (arrayed) try self.ensureBitsVec3() else try self.ensureBitsVec2(),
                size,
                image,
                mip,
            }); // OpImageQuerySizeLod
            const width = self.id();
            const height = self.id();
            try self.emit(&self.body, 81, &.{ self.bits_type, width, size, 0 });
            try self.emit(&self.body, 81, &.{ self.bits_type, height, size, 1 });
            const width_float = self.id();
            const height_float = self.id();
            try self.emit(&self.body, 112, &.{ self.float_type, width_float, width }); // OpConvertUToF
            try self.emit(&self.body, 112, &.{ self.float_type, height_float, height });

            // Gather starts at floor(uv * size - 0.5). Sampling the input UV
            // directly shifts its footprint and can blend neighbouring texels.
            var base_coordinates: [2]u32 = undefined;
            for ([_]u32{ raw_x, raw_y }, [_]u32{ width_float, height_float }, 0..) |coordinate, extent, axis| {
                const scaled = self.id();
                try self.emit(&self.body, 133, &.{ self.float_type, scaled, coordinate, extent });
                const shifted = self.id();
                const half = try self.constant(.float32, @bitCast(@as(f32, 0.5)));
                try self.emit(&self.body, 131, &.{ self.float_type, shifted, scaled, half });
                const floored = try self.glslFloatUnaryValue(8, shifted);
                const center = self.id();
                try self.emit(&self.body, 129, &.{ self.float_type, center, floored, half });
                base_coordinates[axis] = self.id();
                try self.emit(&self.body, 136, &.{ self.float_type, base_coordinates[axis], center, extent });
            }

            const footprint = [4][2]i32{
                .{ 0, 1 },
                .{ 1, 1 },
                .{ 1, 0 },
                .{ 0, 0 },
            };
            var values: [4]u32 = undefined;
            for (footprint, 0..) |texel_offset, index| {
                const offset_x = self.id();
                const offset_y = self.id();
                try self.emit(&self.body, 128, &.{
                    self.signed_type,
                    offset_x,
                    base_offset_x,
                    try self.constant(.sint32, @bitCast(texel_offset[0])),
                }); // OpIAdd
                try self.emit(&self.body, 128, &.{
                    self.signed_type,
                    offset_y,
                    base_offset_y,
                    try self.constant(.sint32, @bitCast(texel_offset[1])),
                });
                const offset_x_float = self.id();
                const offset_y_float = self.id();
                try self.emit(&self.body, 111, &.{ self.float_type, offset_x_float, offset_x }); // OpConvertSToF
                try self.emit(&self.body, 111, &.{ self.float_type, offset_y_float, offset_y });
                const normalized_x = self.id();
                const normalized_y = self.id();
                try self.emit(&self.body, 136, &.{ self.float_type, normalized_x, offset_x_float, width_float }); // OpFDiv
                try self.emit(&self.body, 136, &.{ self.float_type, normalized_y, offset_y_float, height_float });
                const adjusted_x = self.id();
                const adjusted_y = self.id();
                try self.emit(&self.body, 129, &.{ self.float_type, adjusted_x, base_coordinates[0], normalized_x }); // OpFAdd
                try self.emit(&self.body, 129, &.{ self.float_type, adjusted_y, base_coordinates[1], normalized_y });
                const adjusted_coordinates = self.id();
                if (layer) |array_layer| {
                    try self.emit(&self.body, 80, &.{ self.vector3_type, adjusted_coordinates, adjusted_x, adjusted_y, array_layer });
                } else {
                    try self.emit(&self.body, 80, &.{ self.vector2_type, adjusted_coordinates, adjusted_x, adjusted_y });
                }
                const sampled = self.id();
                try self.emit(&self.body, 88, &.{ self.vector4_type, sampled, sampled_image, adjusted_coordinates, 0x2, lod });
                const texel = self.id();
                try self.emit(&self.body, 81, &.{ self.float_type, texel, sampled, component });
                if (dref) |reference| {
                    values[index] = try self.compareGatherDepth(reference, texel, binding.depth_compare);
                } else {
                    values[index] = texel;
                }
            }
            for (values, 0..) |value, index| {
                try self.imageResultComponent(
                    inst,
                    @intCast(index),
                    .{ .id = value, .value_type = .float32 },
                );
            }
            return;
        }

        const gathered = self.id();
        if (inst.image_sample_flags.offset) {
            const offset = try self.imageTexelOffset(inst);
            try self.emit(&self.body, 96, &.{
                self.vector4_type,
                gathered,
                sampled_image,
                coordinates,
                try self.constant(.bits32, component),
                0x10, // ImageOperands Offset
                offset,
            }); // OpImageGather
        } else {
            try self.emit(&self.body, 96, &.{
                self.vector4_type,
                gathered,
                sampled_image,
                coordinates,
                try self.constant(.bits32, component),
            }); // OpImageGather
        }

        for (0..4) |index| {
            const value = self.id();
            try self.emit(&self.body, 81, &.{ self.float_type, value, gathered, @intCast(index) }); // OpCompositeExtract
            try self.imageResultComponent(
                inst,
                @intCast(index),
                .{ .id = value, .value_type = .float32 },
            );
        }
    }

    fn compareGatherDepth(self: *Builder, reference: u32, texel: u32, function: u8) Error!u32 {
        if (function == 0 or function == 7) return self.constant(.float32, @bitCast(@as(f32, if (function == 0) 0 else 1)));
        const opcode: u16 = switch (function) {
            1 => 184, // FOrdLessThan
            2 => 180, // FOrdEqual
            3 => 188, // FOrdLessThanEqual
            4 => 186, // FOrdGreaterThan
            5 => 183, // FUnordNotEqual
            6 => 190, // FOrdGreaterThanEqual
            else => return Error.InvalidStorageBinding,
        };
        const condition = self.id();
        try self.emit(&self.body, opcode, &.{ self.bool_type, condition, reference, texel });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.float_type, result, condition, try self.constant(.float32, @bitCast(@as(f32, 1))), try self.constant(.float32, 0) });
        return result;
    }

    fn addBits(self: *Builder, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 128, &.{ self.bits_type, result, a, b }); // OpIAdd
        return result;
    }

    fn consecutiveRegister(op: operand.Operand, delta: u32) Error!operand.Operand {
        if (delta == 0) return op;
        var result = op;
        if (op.kind == .vgpr) {
            if (op.reg + delta >= 256) return Error.UnsupportedBufferAddressing;
            result.reg += delta;
        } else if (op.kind == .sgpr) {
            if (op.reg + delta >= 128) return Error.UnsupportedBufferAddressing;
            result.reg += delta;
        } else if (op.kind == .vcc_lo) {
            if (delta == 1) result.kind = .vcc_hi else if (delta != 0) return Error.UnsupportedBufferAddressing;
        } else if (op.kind == .exec_lo) {
            if (delta == 1) result.kind = .exec_hi else if (delta != 0) return Error.UnsupportedBufferAddressing;
        } else {
            return Error.UnsupportedBufferAddressing;
        }
        return result;
    }

    fn multiplyBits(self: *Builder, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 132, &.{ self.bits_type, result, a, b }); // OpIMul
        return result;
    }

    fn multiplyHighUnsignedBits(self: *Builder, a: u32, b: u32) Error!u32 {
        const mask = try self.constant(.bits32, 0xffff);
        const sixteen = try self.constant(.bits32, 16);
        const a0 = try self.andBits(a, 0xffff);
        const b0 = try self.andBits(b, 0xffff);
        const a1 = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, a1, a, sixteen });
        const b1 = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, b1, b, sixteen });

        const w0 = try self.multiplyBits(a0, b0);
        const w0_high = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, w0_high, w0, sixteen });
        const t0 = try self.multiplyBits(a1, b0);
        const t = try self.addBits(t0, w0_high);
        const w2 = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, w2, t, sixteen });
        const w1_low = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, w1_low, t, mask });
        const cross = try self.multiplyBits(a0, b1);
        const w1 = try self.addBits(w1_low, cross);
        const w1_high = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, w1_high, w1, sixteen });
        const high_product = try self.multiplyBits(a1, b1);
        return self.addBits(try self.addBits(high_product, w2), w1_high);
    }

    fn multiplyHighUnsigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const high = try self.multiplyHighUnsignedBits(a, b);
        try self.destination(inst.dst, .{ .id = high, .value_type = .bits32 });
    }

    fn multiplyHighSigned(self: *Builder, inst: instruction.Instruction) Error!void {
        const a = try self.source(inst.src0, .bits32);
        const b = try self.source(inst.src1, .bits32);
        const unsigned_high = try self.multiplyHighUnsignedBits(a, b);
        const signed_a = try self.convert(.{ .id = a, .value_type = .bits32 }, .sint32);
        const signed_b = try self.convert(.{ .id = b, .value_type = .bits32 }, .sint32);
        const signed_zero = try self.constant(.sint32, 0);
        const a_negative = self.id();
        try self.emit(&self.body, 177, &.{ self.bool_type, a_negative, signed_a, signed_zero }); // OpSLessThan
        const b_negative = self.id();
        try self.emit(&self.body, 177, &.{ self.bool_type, b_negative, signed_b, signed_zero }); // OpSLessThan
        const zero = try self.constant(.bits32, 0);
        const correction_a = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, correction_a, a_negative, b, zero }); // OpSelect
        const correction_b = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, correction_b, b_negative, a, zero }); // OpSelect
        const partially_corrected = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, partially_corrected, unsigned_high, correction_a }); // OpISub
        const high = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, high, partially_corrected, correction_b }); // OpISub
        try self.destination(inst.dst, .{ .id = high, .value_type = .bits32 });
    }

    fn shiftRightBits(self: *Builder, value: u32, amount: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, result, value, try self.constant(.bits32, amount) });
        return result;
    }

    fn andBits(self: *Builder, value: u32, mask: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, result, value, try self.constant(.bits32, mask) });
        return result;
    }

    fn andIds(self: *Builder, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, result, a, b });
        return result;
    }

    fn selectBits(self: *Builder, condition: u32, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, condition, a, b });
        return result;
    }

    fn workgroupByteAddress(self: *Builder, inst: instruction.Instruction, offset: u32) Error!u32 {
        if (inst.gds or inst.src0.kind != .vgpr or inst.memory_offset < 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const address = try self.source(inst.src0, .bits32);
        return self.addBits(address, try self.constant(.bits32, offset));
    }

    fn workgroupAccess(self: *Builder, byte_address: u32) Error!WorkgroupAccess {
        if (self.workgroup_memory_storage_slot == null and (self.workgroup_memory == 0 or self.workgroup_word_pointer_type == 0)) {
            return Error.UnsupportedBufferAddressing;
        }
        const word_index = try self.shiftRightBits(byte_address, 2);
        const in_range = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            in_range,
            word_index,
            try self.constant(.bits32, self.workgroup_memory_words),
        }); // OpULessThan
        const safe_index = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            safe_index,
            in_range,
            word_index,
            try self.constant(.bits32, 0),
        }); // OpSelect
        if (self.workgroup_memory_storage_slot) |slot| {
            const byte_offset = try self.addBits(self.workgroup_storage_base, try self.multiplyBits(safe_index, try self.constant(.bits32, 4)));
            const address = BufferAddress{ .binding = .{ .resource_sgpr = 0, .descriptor_index = slot }, .byte_offset = byte_offset };
            return .{ .pointer = try self.bufferWordPointer(address, 0), .in_range = try self.logicalAndValue(in_range, (try self.wordInRange(address, 0)).?) };
        }
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.workgroup_word_pointer_type,
            pointer,
            self.workgroup_memory,
            safe_index,
        }); // OpAccessChain
        return .{ .pointer = pointer, .in_range = in_range };
    }

    fn privateAccess(self: *Builder, byte_address: u32) Error!WorkgroupAccess {
        if (self.private_memory == 0 or self.private_word_pointer_type == 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const word_index = try self.shiftRightBits(byte_address, 2);
        const in_range = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            in_range,
            word_index,
            try self.constant(.bits32, self.private_memory_words),
        }); // OpULessThan
        const safe_index = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            safe_index,
            in_range,
            word_index,
            try self.constant(.bits32, 0),
        }); // OpSelect
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.private_word_pointer_type,
            pointer,
            self.private_memory,
            safe_index,
        }); // OpAccessChain
        return .{ .pointer = pointer, .in_range = in_range };
    }

    fn dsAddtidAddress(self: *Builder, inst: instruction.Instruction) Error!u32 {
        if (inst.gds or inst.memory_offset < 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const m0 = try self.source(.{ .kind = .m0 }, .bits32);
        const base = try self.andBits(m0, 0xffff);
        const offset_base = try self.addBits(base, try self.constant(.bits32, @intCast(inst.memory_offset)));
        if (self.stage != .compute) return offset_base;
        if (self.local_invocation_index == 0) return Error.UnsupportedBufferAddressing;
        const invocation = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index }); // OpLoad
        const lane = try self.andBits(invocation, if (self.wave32) 31 else 63);
        const lane_bytes = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, lane_bytes, lane, try self.constant(.bits32, 2) }); // OpShiftLeftLogical
        return self.addBits(offset_base, lane_bytes);
    }

    fn dsWriteAddtid(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.privateSpillPointer(inst.pc)) |pointer| {
            const value = try self.source(inst.src1, .bits32);
            if (try self.writePredicate(null)) |predicate| {
                try self.guardedStore(predicate, pointer, value);
            } else try self.emit(&self.body, 62, &.{ pointer, value });
            return;
        }
        const address = try self.dsAddtidAddress(inst);
        const access = if (self.stage == .compute)
            try self.workgroupAccess(address)
        else
            try self.privateAccess(address);
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
        try self.guardedStore(predicate, access.pointer, try self.source(inst.src1, .bits32));
    }

    fn dsReadAddtid(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.privateSpillPointer(inst.pc)) |pointer| {
            const value = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, value, pointer });
            try self.destination(inst.dst, .{ .id = value, .value_type = .bits32 });
            return;
        }
        const address = try self.dsAddtidAddress(inst);
        const access = if (self.stage == .compute)
            try self.workgroupAccess(address)
        else
            try self.privateAccess(address);
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer }); // OpLoad
        const value = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            value,
            access.in_range,
            loaded,
            try self.constant(.bits32, 0),
        }); // OpSelect
        try self.destination(inst.dst, .{ .id = value, .value_type = .bits32 });
    }

    fn gdsAccess(self: *Builder, word_index: u32) Error!WorkgroupAccess {
        if (self.gds_memory == 0 or self.gds_word_pointer_type == 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const in_range = self.id();
        try self.emit(&self.body, 176, &.{
            self.bool_type,
            in_range,
            word_index,
            try self.constant(.bits32, 64 * 1024 / 4),
        }); // OpULessThan
        const safe_index = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            safe_index,
            in_range,
            word_index,
            try self.constant(.bits32, 0),
        }); // OpSelect
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.gds_word_pointer_type,
            pointer,
            self.gds_memory,
            try self.constant(.bits32, 0),
            safe_index,
        }); // OpAccessChain
        return .{ .pointer = pointer, .in_range = in_range };
    }

    fn subgroupLocalInvocationId(self: *Builder) Error!u32 {
        // Graphics lane identity already uses SubgroupLocalInvocationId.
        // DPP/mbcnt must share that input instead of declaring the same
        // BuiltIn twice (VUID-StandaloneSpirv-OpEntryPoint-09658).
        if (self.stage != .compute and self.local_invocation_index != 0) {
            const invocation = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index });
            return invocation;
        }
        if (self.subgroup_local_invocation_id == 0) {
            const input_pointer = self.id();
            self.subgroup_local_invocation_id = self.id();
            try self.emit(&self.annotations, 71, &.{ self.subgroup_local_invocation_id, 11, 41 }); // BuiltIn SubgroupLocalInvocationId
            try self.emit(&self.declarations, 32, &.{ input_pointer, 1, self.bits_type }); // ptr Input u32
            try self.emit(&self.declarations, 59, &.{ input_pointer, self.subgroup_local_invocation_id, 1 }); // OpVariable
        }
        const invocation = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.subgroup_local_invocation_id }); // OpLoad
        return invocation;
    }

    fn indexedGdsAccess(self: *Builder, inst: instruction.Instruction) Error!WorkgroupAccess {
        if (self.stage != .compute or inst.src0.kind != .vgpr or inst.memory_offset < 0) {
            return Error.UnsupportedBufferAddressing;
        }
        // M0 packs a byte base in the high half and a byte size in the low
        // half (AMD GCN ISA, section 3.7). The VGPR and immediate are relative
        // to that segment; both its bounds and the physical 64 KiB apply.
        const m0 = try self.source(.{ .kind = .m0 }, .bits32);
        const base = try self.shiftRightBits(m0, 16);
        const size = try self.andBits(m0, 0xffff);
        const address = try self.source(inst.src0, .bits32);
        const relative = try self.addBits(address, try self.constant(.bits32, @intCast(inst.memory_offset)));
        const absolute = try self.addBits(base, relative);
        var access = try self.gdsAccess(try self.shiftRightBits(absolute, 2));
        const large_enough = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, large_enough, size, try self.constant(.bits32, 4) }); // OpUGreaterThanEqual
        const last_start = self.id();
        try self.emit(&self.body, 130, &.{ self.bits_type, last_start, size, try self.constant(.bits32, 4) });
        const inside_segment = self.id();
        try self.emit(&self.body, 178, &.{ self.bool_type, inside_segment, relative, last_start }); // OpULessThanEqual
        const no_wrap = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, no_wrap, relative, address });
        access.in_range = try self.logicalAndValue(access.in_range, try self.logicalAndValue(
            no_wrap,
            try self.logicalAndValue(large_enough, inside_segment),
        ));
        return access;
    }

    /// Ordered append/consume operates once per guest wave, not once per lane.
    /// The active lanes reserve one contiguous range and all receive the same
    /// pre-operation base; the shader applies its own lane prefix afterwards.
    /// Ballot operations retain that contract on hosts whose subgroup width is
    /// 32 rather than Prospero's 64.
    fn dsAppendConsume(self: *Builder, inst: instruction.Instruction, append: bool) Error!void {
        if (self.stage != .compute or !inst.gds or inst.memory_offset < 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const m0 = try self.source(.{ .kind = .m0 }, .bits32);
        const base = try self.shiftRightBits(m0, 16);
        const size = try self.andBits(m0, 0xffff);
        const byte_address = try self.addBits(base, try self.constant(.bits32, @intCast(inst.memory_offset)));
        const word_index = try self.shiftRightBits(byte_address, 2);
        const access = try self.gdsAccess(word_index);
        const nonempty = try self.isNonZero(size);
        const bounded = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, bounded, access.in_range, nonempty }); // OpLogicalAnd
        const predicate = (try self.writePredicate(bounded)).?;

        const scope = try self.constant(.bits32, 3); // ScopeSubgroup
        var active_count: u32 = undefined;
        var first_lane: u32 = undefined;
        if (self.wave64_workgroup) {
            // APPEND/CONSUME reserve once for the whole guest wave. A pair of
            // host wave32 reservations gives the upper half a different base
            // and breaks the guest's subsequent MBCNT-based compact indices.
            const mask = try self.waveBallot(predicate);
            const low_count = self.id();
            const high_count = self.id();
            try self.emit(&self.body, 205, &.{ self.bits_type, low_count, mask[0] });
            try self.emit(&self.body, 205, &.{ self.bits_type, high_count, mask[1] });
            active_count = try self.addBits(low_count, high_count);
            const low_first = try self.waveFirstBit(mask[0]);
            const high_first = try self.addBits(try self.waveFirstBit(mask[1]), try self.constant(.bits32, 32));
            first_lane = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, first_lane, try self.isNonZero(mask[0]), low_first, high_first });
        } else {
            const ballot_type = try self.ensureVec4(.bits32);
            const ballot = self.id();
            try self.emit(&self.body, 339, &.{ ballot_type, ballot, scope, predicate }); // OpGroupNonUniformBallot
            active_count = self.id();
            try self.emit(&self.body, 342, &.{ self.bits_type, active_count, scope, 0, ballot }); // Reduce
            first_lane = try self.ballotFirstBit(scope, ballot);
        }
        const lane = if (self.wave64_workgroup) try self.currentLaneId() else try self.subgroupLocalInvocationId();
        const lane_is_first = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, lane_is_first, lane, first_lane }); // OpIEqual
        const selected = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, selected, predicate, lane_is_first }); // OpLogicalAnd
        const delta = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            delta,
            selected,
            active_count,
            try self.constant(.bits32, 0),
        }); // OpSelect
        const previous = self.id();
        try self.emit(&self.body, if (append) 234 else 235, &.{
            self.bits_type,
            previous,
            access.pointer,
            try self.constant(.bits32, 1), // ScopeDevice
            try self.constant(.bits32, 0), // MemorySemanticsNone
            delta,
        }); // OpAtomicIAdd / OpAtomicISub
        const wave_base = if (self.wave64_workgroup)
            try self.waveShuffle(previous, first_lane)
        else shuffle: {
            const result = self.id();
            try self.emit(&self.body, 345, &.{ self.bits_type, result, scope, previous, first_lane });
            break :shuffle result;
        };
        const result = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result,
            predicate,
            wave_base,
            try self.constant(.bits32, 0),
        }); // OpSelect
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
        try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0x48),
        }); // OpMemoryBarrier
    }

    /// DS_ORDERED_COUNT adds to or swaps one GDS ordered-count counter once
    /// per guest wave and returns its previous value. The operand is the first
    /// active lane's ADDR register, not DATA0. M0[31:16] is the GDS base and
    /// OFFSET0 the counter's dword; unlike APPEND, M0[15:0] is the wave's
    /// ordered ID rather than a segment size. OFFSET1 holds WAVE_RELEASE and
    /// WAVE_DONE [1:0], the shader type [3:2], the operation [5:4] and, on
    /// GFX10, the dword count minus one [7:6].
    ///
    /// Hardware also applies the updates in wave-launch order. That ordering
    /// is not modelled: concurrent waves receive disjoint but unordered
    /// results, as DS_APPEND gives them.
    fn dsOrderedCount(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.stage != .compute or !inst.gds or inst.memory_offset < 0) {
            return Error.UnsupportedBufferAddressing;
        }
        const offset: u32 = @intCast(inst.memory_offset);
        const offset1 = (offset >> 8) & 0xff;
        const operation = (offset1 >> 4) & 3;
        if (operation > 1 or offset1 >> 6 != 0) return Error.UnsupportedOpcode;

        const m0 = try self.source(.{ .kind = .m0 }, .bits32);
        var byte_address = try self.addBits(
            try self.andBits(try self.shiftRightBits(m0, 16), 0xfffc),
            try self.constant(.bits32, offset & 0xfc),
        );
        if ((offset1 >> 2) & 3 == 1) {
            // Pixel-shader counters are banked per packer, named by M0[3:0].
            const packer = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, packer, try self.andBits(m0, 0xf), try self.constant(.bits32, 2) }); // OpShiftLeftLogical
            byte_address = try self.addBits(byte_address, packer);
        }
        const access = try self.gdsAccess(try self.shiftRightBits(byte_address, 2));
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;

        const scope = try self.constant(.bits32, 3); // ScopeSubgroup
        var first_lane: u32 = undefined;
        if (self.wave64_workgroup) {
            // One update for the whole guest wave, not one per host wave32.
            const mask = try self.waveBallot(predicate);
            const low_first = try self.waveFirstBit(mask[0]);
            const high_first = try self.addBits(try self.waveFirstBit(mask[1]), try self.constant(.bits32, 32));
            first_lane = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, first_lane, try self.isNonZero(mask[0]), low_first, high_first });
        } else {
            const ballot_type = try self.ensureVec4(.bits32);
            const ballot = self.id();
            try self.emit(&self.body, 339, &.{ ballot_type, ballot, scope, predicate }); // OpGroupNonUniformBallot
            first_lane = try self.ballotFirstBit(scope, ballot);
        }
        const lane = if (self.wave64_workgroup) try self.currentLaneId() else try self.subgroupLocalInvocationId();
        const lane_is_first = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, lane_is_first, lane, first_lane }); // OpIEqual
        const elected = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, elected, predicate, lane_is_first }); // OpLogicalAnd
        const value = try self.source(inst.src0, .bits32);

        // Unlike APPEND's add of zero from the other lanes, a swap must not
        // run in them at all, so only the elected lane enters the atomic.
        const taken = self.id();
        const skipped = self.id();
        const merge = self.id();
        try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
        try self.emit(&self.body, 250, &.{ elected, taken, skipped }); // OpBranchConditional
        try self.emit(&self.body, 248, &.{taken});
        const updated = self.id();
        try self.emit(&self.body, if (operation == 1) 229 else 234, &.{
            self.bits_type,
            updated,
            access.pointer,
            try self.constant(.bits32, 1), // ScopeDevice
            try self.constant(.bits32, 0), // MemorySemanticsNone
            value,
        }); // OpAtomicExchange / OpAtomicIAdd
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{skipped});
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
        const previous = self.id();
        try self.emit(&self.body, 245, &.{ self.bits_type, previous, updated, taken, try self.constant(.bits32, 0), skipped }); // OpPhi

        const wave_value = if (self.wave64_workgroup)
            try self.waveShuffle(previous, first_lane)
        else shuffle: {
            const result = self.id();
            try self.emit(&self.body, 345, &.{ self.bits_type, result, scope, previous, first_lane });
            break :shuffle result;
        };
        // An empty EXEC elects no lane: the counter is untouched and, as for
        // any DS return, only active lanes are written.
        try self.destination(inst.dst, .{ .id = wave_value, .value_type = .bits32 });
        try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0x48),
        }); // OpMemoryBarrier
    }

    fn loadWorkgroupWord(self: *Builder, byte_address: u32) Error!u32 {
        const access = try self.workgroupAccess(byte_address);
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer }); // OpLoad
        const result = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result,
            access.in_range,
            loaded,
            try self.constant(.bits32, 0),
        }); // OpSelect
        return result;
    }

    fn storeWorkgroupWord(self: *Builder, byte_address: u32, value: u32) Error!void {
        const access = try self.workgroupAccess(byte_address);
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
        try self.guardedStore(predicate, access.pointer, value);
    }

    fn dsWordAccess(self: *Builder, inst: instruction.Instruction, offset: u32) Error!WorkgroupAccess {
        if (inst.gds) {
            var word = inst;
            word.memory_offset = @intCast(offset);
            return self.indexedGdsAccess(word);
        }
        const address = try self.workgroupByteAddress(inst, offset);
        return if (self.stage == .compute) self.workgroupAccess(address) else self.privateAccess(address);
    }

    fn loadDsWord(self: *Builder, inst: instruction.Instruction, offset: u32) Error!u32 {
        const access = try self.dsWordAccess(inst, offset);
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer }); // OpLoad
        const result = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            result,
            access.in_range,
            loaded,
            try self.constant(.bits32, 0),
        }); // OpSelect
        return result;
    }

    fn storeDsWord(self: *Builder, inst: instruction.Instruction, offset: u32, value: u32) Error!void {
        const access = try self.dsWordAccess(inst, offset);
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
        try self.guardedStore(predicate, access.pointer, value);
    }

    fn dsReadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        const base_offset: u32 = @intCast(inst.memory_offset);
        // Every word uses the original address, even when the destination
        // range includes its VGPR. Publish results only after all loads.
        var values: [4]u32 = undefined;
        for (values[0..count], 0..) |*value, index| {
            value.* = try self.loadDsWord(inst, base_offset + @as(u32, @intCast(index)) * 4);
        }
        for (values[0..count], 0..) |value, index| {
            try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{
                .id = value,
                .value_type = .bits32,
            });
        }
    }

    fn dsWriteWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        const base_offset: u32 = @intCast(inst.memory_offset);
        for (0..count) |index| {
            const value = try self.source(try consecutiveRegister(inst.src1, @intCast(index)), .bits32);
            try self.storeDsWord(inst, base_offset + @as(u32, @intCast(index)) * 4, value);
        }
    }

    fn dsReadPair(self: *Builder, inst: instruction.Instruction) Error!void {
        const words_per_value: u32 = if (inst.data_words == 4) 2 else 1;
        var values: [4]u32 = undefined;
        const offsets = [_]u32{
            @intCast(inst.memory_offset),
            @intCast(inst.secondary_memory_offset),
        };
        for (offsets, 0..) |offset, index| {
            for (0..words_per_value) |word| {
                values[index * words_per_value + word] = try self.loadDsWord(inst, offset + @as(u32, @intCast(word)) * 4);
            }
        }
        for (values[0 .. 2 * words_per_value], 0..) |value, index| {
            try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{
                .id = value,
                .value_type = .bits32,
            });
        }
    }

    fn dsWritePair(self: *Builder, inst: instruction.Instruction) Error!void {
        const words_per_value: u32 = if (inst.data_words == 4) 2 else 1;
        const offsets = [_]u32{
            @intCast(inst.memory_offset),
            @intCast(inst.secondary_memory_offset),
        };
        const sources = [_]operand.Operand{ inst.src1, inst.src2 };
        for (offsets, sources) |offset, source_operand| {
            for (0..words_per_value) |word| {
                const value = try self.source(try consecutiveRegister(source_operand, @intCast(word)), .bits32);
                try self.storeDsWord(inst, offset + @as(u32, @intCast(word)) * 4, value);
            }
        }
    }

    fn loadDsByte(self: *Builder, inst: instruction.Instruction, offset: u32) Error!u32 {
        const byte_address = try self.workgroupByteAddress(inst, offset);
        const word = try self.loadDsWord(inst, offset);
        const byte_index = try self.andBits(byte_address, 3);
        const shift = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shift, byte_index, try self.constant(.bits32, 3) });
        const shifted = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shifted, word, shift });
        return self.andBits(shifted, 0xff);
    }

    fn dsLoadSubword(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool) Error!u32 {
        const base_offset: u32 = @intCast(inst.memory_offset);
        var result = try self.loadDsByte(inst, base_offset);
        if (width == 16) {
            const high = try self.loadDsByte(inst, base_offset + 1);
            const shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted, high, try self.constant(.bits32, 8) });
            const combined = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, combined, result, shifted });
            result = combined;
        }
        if (signed) {
            const amount: u32 = 32 - width;
            const left = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, left, result, try self.constant(.bits32, amount) });
            const as_signed = try self.convert(.{ .id = left, .value_type = .bits32 }, .sint32);
            const extended = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, extended, as_signed, try self.constant(.sint32, amount) });
            result = try self.convert(.{ .id = extended, .value_type = .sint32 }, .bits32);
        }
        return result;
    }

    fn dsReadSubword(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool) Error!void {
        const result = try self.dsLoadSubword(inst, width, signed);
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    /// DS_READ_U16_D16_HI inserts the loaded half into bits [31:16] and keeps
    /// the low half. A first definition of that register reads as zero.
    fn dsReadU16D16Hi(self: *Builder, inst: instruction.Instruction) Error!void {
        if (inst.dst.kind != .vgpr) return Error.UnsupportedDestination;
        const loaded = try self.andBits(try self.dsLoadSubword(inst, 16, false), 0xffff);
        const shifted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted, loaded, try self.constant(.bits32, 16) });
        const previous = try self.registerBits(registerIndex(inst.dst) orelse return Error.UnsupportedDestination, 0);
        const preserved = try self.andBits(previous, 0xffff);
        const combined = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined, preserved, shifted });
        try self.destination(inst.dst, .{ .id = combined, .value_type = .bits32 });
    }

    fn dsByteTarget(self: *Builder, inst: instruction.Instruction, extra: u32) Error!struct { access: WorkgroupAccess, shift: u32 } {
        if (inst.memory_offset < 0) return Error.UnsupportedBufferAddressing;
        if (inst.gds) {
            if (self.stage != .compute or inst.src0.kind != .vgpr) return Error.UnsupportedBufferAddressing;
            const m0 = try self.source(.{ .kind = .m0 }, .bits32);
            const base = try self.shiftRightBits(m0, 16);
            const size = try self.andBits(m0, 0xffff);
            const address = try self.source(inst.src0, .bits32);
            const relative = try self.addBits(address, try self.constant(.bits32, @as(u32, @intCast(inst.memory_offset)) + extra));
            const absolute = try self.addBits(base, relative);
            var access = try self.gdsAccess(try self.shiftRightBits(absolute, 2));
            const inside = self.id();
            try self.emit(&self.body, 176, &.{ self.bool_type, inside, relative, size }); // OpULessThan
            const no_wrap = self.id();
            try self.emit(&self.body, 174, &.{ self.bool_type, no_wrap, relative, address }); // OpUGreaterThanEqual
            access.in_range = try self.logicalAndValue(access.in_range, try self.logicalAndValue(inside, no_wrap));
            return .{ .access = access, .shift = try self.subwordShift(absolute) };
        }
        const byte_address = try self.workgroupByteAddress(inst, @as(u32, @intCast(inst.memory_offset)) + extra);
        const access = if (self.stage == .compute)
            try self.workgroupAccess(byte_address)
        else
            try self.privateAccess(byte_address);
        return .{ .access = access, .shift = try self.subwordShift(byte_address) };
    }

    /// Inserts the low 8 bits of `value` at a byte address. Compute and GDS
    /// use a masked atomic pair so neighboring lanes keep their own bytes.
    fn storeDsMaskedByte(self: *Builder, inst: instruction.Instruction, extra: u32, value: u32) Error!void {
        const target = try self.dsByteTarget(inst, extra);
        const shifted_mask = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted_mask, try self.constant(.bits32, 0xff), target.shift });
        const inverse = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, inverse, shifted_mask }); // OpNot
        const inserted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, inserted, try self.andBits(value, 0xff), target.shift });
        const predicate = try self.writePredicate(target.access.in_range);
        if (self.stage == .compute) {
            const scope = try self.constant(.bits32, if (inst.gds) 1 else 2);
            const semantics = try self.constant(.bits32, 0);
            const merge = self.id();
            if (predicate) |enabled| {
                const taken = self.id();
                try self.emit(&self.body, 247, &.{ merge, 0 });
                try self.emit(&self.body, 250, &.{ enabled, taken, merge });
                try self.emit(&self.body, 248, &.{taken});
            }
            try self.emit(&self.body, 240, &.{ self.bits_type, self.id(), target.access.pointer, scope, semantics, inverse }); // OpAtomicAnd
            try self.emit(&self.body, 241, &.{ self.bits_type, self.id(), target.access.pointer, scope, semantics, inserted }); // OpAtomicOr
            if (predicate != null) {
                try self.emit(&self.body, 249, &.{merge});
                try self.emit(&self.body, 248, &.{merge});
            }
            return;
        }
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, target.access.pointer });
        const cleared = self.id();
        try self.emit(&self.body, 199, &.{ self.bits_type, cleared, loaded, inverse });
        const merged = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, merged, cleared, inserted });
        if (predicate) |enabled| {
            try self.guardedStore(enabled, target.access.pointer, merged);
        } else {
            try self.emit(&self.body, 62, &.{ target.access.pointer, merged });
        }
    }

    /// D16_HI stores take the written bits from the high half of DATA0.
    /// B8 uses bits [23:16]; B16 uses bits [31:16].
    fn dsWriteD16Hi(self: *Builder, inst: instruction.Instruction, width: u8) Error!void {
        const high = try self.shiftRightBits(try self.source(inst.src1, .bits32), 16);
        try self.storeDsMaskedByte(inst, 0, high);
        if (width == 16) try self.storeDsMaskedByte(inst, 1, try self.shiftRightBits(high, 8));
    }

    fn dsAtomic(self: *Builder, inst: instruction.Instruction, opcode: u16) Error!void {
        const byte_address = if (inst.gds) 0 else try self.workgroupByteAddress(inst, @intCast(inst.memory_offset));
        if (self.stage != .compute) {
            if (inst.gds) return Error.UnsupportedBufferAddressing;
            // Graphics shaders have no Vulkan workgroup corresponding to the
            // guest wave's LDS. Their DS scratch is private per invocation,
            // where an atomic is equivalent to a load/modify/store and avoids
            // illegal atomics on Private storage-class pointers.
            const access = try self.privateAccess(byte_address);
            const loaded = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer }); // OpLoad
            const old = self.id();
            try self.emit(&self.body, 169, &.{
                self.bits_type,
                old,
                access.in_range,
                loaded,
                try self.constant(.bits32, 0),
            }); // OpSelect
            const source_bits = try self.source(inst.src1, .bits32);
            const value = switch (inst.opcode) {
                .ds_add_u32, .ds_add_rtn_u32 => try self.addBits(old, source_bits),
                .ds_sub_u32, .ds_sub_rtn_u32 => blk: {
                    const result = self.id();
                    try self.emit(&self.body, 130, &.{ self.bits_type, result, old, source_bits }); // OpISub
                    break :blk result;
                },
                .ds_min_i32, .ds_min_rtn_i32 => blk: {
                    const signed_old = try self.convert(.{ .id = old, .value_type = .bits32 }, .sint32);
                    const signed_source = try self.convert(.{ .id = source_bits, .value_type = .bits32 }, .sint32);
                    const result = try self.glslBinaryValue(39, .sint32, signed_old, signed_source); // SMin
                    break :blk try self.convert(.{ .id = result, .value_type = .sint32 }, .bits32);
                },
                .ds_min_u32, .ds_min_rtn_u32 => try self.glslBinaryValue(38, .bits32, old, source_bits), // UMin
                .ds_max_i32, .ds_max_rtn_i32 => blk: {
                    const signed_old = try self.convert(.{ .id = old, .value_type = .bits32 }, .sint32);
                    const signed_source = try self.convert(.{ .id = source_bits, .value_type = .bits32 }, .sint32);
                    const result = try self.glslBinaryValue(42, .sint32, signed_old, signed_source); // SMax
                    break :blk try self.convert(.{ .id = result, .value_type = .sint32 }, .bits32);
                },
                .ds_max_u32, .ds_max_rtn_u32 => try self.glslBinaryValue(41, .bits32, old, source_bits), // UMax
                .ds_min_f32, .ds_max_f32 => blk: {
                    const old_float = try self.convert(.{ .id = old, .value_type = .bits32 }, .float32);
                    const source_float = try self.convert(.{ .id = source_bits, .value_type = .bits32 }, .float32);
                    const result = try self.glslBinaryValue(
                        if (inst.opcode == .ds_min_f32) 37 else 40,
                        .float32,
                        old_float,
                        source_float,
                    );
                    break :blk try self.convert(.{ .id = result, .value_type = .float32 }, .bits32);
                },
                .ds_and_b32, .ds_and_rtn_b32 => blk: {
                    const result = self.id();
                    try self.emit(&self.body, 199, &.{ self.bits_type, result, old, source_bits }); // OpBitwiseAnd
                    break :blk result;
                },
                .ds_or_b32, .ds_or_rtn_b32 => blk: {
                    const result = self.id();
                    try self.emit(&self.body, 197, &.{ self.bits_type, result, old, source_bits }); // OpBitwiseOr
                    break :blk result;
                },
                .ds_xor_b32, .ds_xor_rtn_b32 => blk: {
                    const result = self.id();
                    try self.emit(&self.body, 198, &.{ self.bits_type, result, old, source_bits }); // OpBitwiseXor
                    break :blk result;
                },
                .ds_wrxchg_rtn_b32 => source_bits,
                else => return Error.UnsupportedOpcode,
            };
            const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
            try self.guardedStore(predicate, access.pointer, value);
            switch (inst.opcode) {
                .ds_add_rtn_u32,
                .ds_sub_rtn_u32,
                .ds_min_rtn_i32,
                .ds_min_rtn_u32,
                .ds_max_rtn_i32,
                .ds_max_rtn_u32,
                .ds_and_rtn_b32,
                .ds_or_rtn_b32,
                .ds_xor_rtn_b32,
                .ds_wrxchg_rtn_b32,
                => try self.destination(inst.dst, .{ .id = old, .value_type = .bits32 }),
                else => {},
            }
            return;
        }

        const access = if (inst.gds) try self.indexedGdsAccess(inst) else try self.workgroupAccess(byte_address);
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
        const returns_value = switch (inst.opcode) {
            .ds_add_rtn_u32,
            .ds_sub_rtn_u32,
            .ds_min_rtn_i32,
            .ds_min_rtn_u32,
            .ds_max_rtn_i32,
            .ds_max_rtn_u32,
            .ds_and_rtn_b32,
            .ds_or_rtn_b32,
            .ds_xor_rtn_b32,
            .ds_wrxchg_rtn_b32,
            => true,
            else => false,
        };
        const taken = self.id();
        const merge = self.id();
        const skipped = if (returns_value) self.id() else merge;
        try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
        try self.emit(&self.body, 250, &.{ predicate, taken, skipped }); // OpBranchConditional
        try self.emit(&self.body, 248, &.{taken});
        const result = self.id();
        try self.emit(&self.body, opcode, &.{
            self.bits_type,
            result,
            access.pointer,
            try self.constant(.bits32, if (inst.gds) 1 else 2), // ScopeDevice / ScopeWorkgroup
            try self.constant(.bits32, 0), // relaxed
            try self.source(inst.src1, .bits32),
        });
        try self.emit(&self.body, 249, &.{merge});
        if (returns_value) {
            try self.emit(&self.body, 248, &.{skipped});
            try self.emit(&self.body, 249, &.{merge});
        }
        try self.emit(&self.body, 248, &.{merge});
        if (returns_value) {
            const previous = self.id();
            try self.emit(&self.body, 245, &.{ self.bits_type, previous, result, taken, try self.constant(.bits32, 0), skipped }); // OpPhi
            try self.destination(inst.dst, .{ .id = previous, .value_type = .bits32 });
        }
    }

    /// DS_OR_B64 is one atomic operation on GCN. Vulkan exposes only 32-bit
    /// integer LDS atomics on the devices we target, but an OR has no returned
    /// value and decomposes safely into independent low/high atomic ORs.
    fn dsAtomicOr64(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.stage != .compute) return Error.UnsupportedOpcode;
        const base_address = try self.workgroupByteAddress(inst, @intCast(inst.memory_offset));
        const source_pair = try self.sourcePair(inst.src1);
        for (0..2) |index| {
            const byte_address = if (index == 0)
                base_address
            else
                try self.addBits(base_address, try self.constant(.bits32, 4));
            const access = try self.workgroupAccess(byte_address);
            const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
            const taken = self.id();
            const merge = self.id();
            try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
            try self.emit(&self.body, 250, &.{ predicate, taken, merge }); // OpBranchConditional
            try self.emit(&self.body, 248, &.{taken});
            const ignored = self.id();
            try self.emit(&self.body, 241, &.{
                self.bits_type,
                ignored,
                access.pointer,
                try self.constant(.bits32, 2), // ScopeWorkgroup
                try self.constant(.bits32, 0), // relaxed
                source_pair[index],
            }); // OpAtomicOr
            try self.emit(&self.body, 249, &.{merge});
            try self.emit(&self.body, 248, &.{merge});
        }
    }

    /// DS_ADD_U64 has no returned value. Decomposing it into two 32-bit LDS
    /// atomics preserves the final modulo-2^64 sum: every low-word atomic
    /// returns a unique predecessor, so its overflow bit contributes exactly
    /// one carry to the independently accumulated high word. This avoids the
    /// optional Vulkan shaderSharedInt64Atomics feature.
    fn dsAtomicAdd64(self: *Builder, inst: instruction.Instruction) Error!void {
        if (self.stage != .compute) return Error.UnsupportedOpcode;
        const low_address = try self.workgroupByteAddress(inst, @intCast(inst.memory_offset));
        const high_address = try self.addBits(low_address, try self.constant(.bits32, 4));
        const low_access = try self.workgroupAccess(low_address);
        const high_access = try self.workgroupAccess(high_address);
        var predicate = try self.logicalAndValue(low_access.in_range, high_access.in_range);
        predicate = (try self.writePredicate(predicate)) orelse predicate;
        const taken = self.id();
        const merge = self.id();
        try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
        try self.emit(&self.body, 250, &.{ predicate, taken, merge }); // OpBranchConditional
        try self.emit(&self.body, 248, &.{taken});

        const source_pair = try self.sourcePair(inst.src1);
        const old_low = self.id();
        try self.emit(&self.body, 234, &.{
            self.bits_type,
            old_low,
            low_access.pointer,
            try self.constant(.bits32, 2), // ScopeWorkgroup
            try self.constant(.bits32, 0), // relaxed
            source_pair[0],
        }); // OpAtomicIAdd
        const new_low = try self.addBits(old_low, source_pair[0]);
        const overflow = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, overflow, new_low, old_low }); // OpULessThan
        const carry = self.id();
        try self.emit(&self.body, 169, &.{
            self.bits_type,
            carry,
            overflow,
            try self.constant(.bits32, 1),
            try self.constant(.bits32, 0),
        }); // OpSelect
        const high_increment = try self.addBits(source_pair[1], carry);
        const ignored = self.id();
        try self.emit(&self.body, 234, &.{
            self.bits_type,
            ignored,
            high_access.pointer,
            try self.constant(.bits32, 2), // ScopeWorkgroup
            try self.constant(.bits32, 0), // relaxed
            high_increment,
        }); // OpAtomicIAdd
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
    }

    /// DS_INC, DS_DEC and DS_MSKOR have no single SPIR-V integer atomic.
    /// Compute retries a compare-exchange. Graphics LDS is private memory,
    /// where an atomic is illegal, so that path is a load/modify/store.
    fn dsAtomicUpdate(self: *Builder, inst: instruction.Instruction) Error!void {
        const returns_value = switch (inst.opcode) {
            .ds_inc_rtn_u32, .ds_dec_rtn_u32 => true,
            .ds_inc_u32, .ds_dec_u32, .ds_mskor_b32 => false,
            else => return Error.UnsupportedOpcode,
        };
        if (self.stage != .compute) {
            if (inst.gds) return Error.UnsupportedBufferAddressing;
            const access = try self.privateAccess(try self.workgroupByteAddress(inst, @intCast(inst.memory_offset)));
            const loaded = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer });
            const old = try self.selectBits(access.in_range, loaded, try self.constant(.bits32, 0));
            const updated = try self.dsUpdateBits(inst, old);
            const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
            try self.guardedStore(predicate, access.pointer, updated);
            if (returns_value) try self.destination(inst.dst, .{ .id = old, .value_type = .bits32 });
            return;
        }

        const access = if (inst.gds)
            try self.indexedGdsAccess(inst)
        else
            try self.workgroupAccess(try self.workgroupByteAddress(inst, @intCast(inst.memory_offset)));
        const predicate = (try self.writePredicate(access.in_range)) orelse access.in_range;
        const taken = self.id();
        const merge = self.id();
        const skipped = if (returns_value) self.id() else merge;
        try self.emit(&self.body, 247, &.{ merge, 0 });
        try self.emit(&self.body, 250, &.{ predicate, taken, skipped });
        try self.emit(&self.body, 248, &.{taken});

        const scope = try self.constant(.bits32, if (inst.gds) 1 else 2);
        const semantics = try self.constant(.bits32, 0);
        const original = self.id();
        try self.emit(&self.body, 227, &.{ self.bits_type, original, access.pointer, scope, semantics });
        const head = self.id();
        const body = self.id();
        const retry = self.id();
        const done = self.id();
        const expected = self.id();
        const observed = self.id();
        try self.emit(&self.body, 249, &.{head});
        try self.emit(&self.body, 248, &.{head});
        try self.emit(&self.body, 245, &.{ self.bits_type, expected, original, taken, observed, retry });
        try self.emit(&self.body, 246, &.{ done, retry, 0 });
        try self.emit(&self.body, 249, &.{body});
        try self.emit(&self.body, 248, &.{body});
        const desired = try self.dsUpdateBits(inst, expected);
        try self.emit(&self.body, 230, &.{
            self.bits_type,
            observed,
            access.pointer,
            scope,
            semantics,
            semantics,
            desired,
            expected,
        });
        const exchanged = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, exchanged, observed, expected });
        try self.emit(&self.body, 250, &.{ exchanged, done, retry });
        try self.emit(&self.body, 248, &.{retry});
        try self.emit(&self.body, 249, &.{head});
        try self.emit(&self.body, 248, &.{done});
        try self.emit(&self.body, 249, &.{merge});
        if (returns_value) {
            try self.emit(&self.body, 248, &.{skipped});
            try self.emit(&self.body, 249, &.{merge});
        }
        try self.emit(&self.body, 248, &.{merge});
        if (returns_value) {
            const previous = self.id();
            try self.emit(&self.body, 245, &.{ self.bits_type, previous, observed, done, try self.constant(.bits32, 0), skipped });
            try self.destination(inst.dst, .{ .id = previous, .value_type = .bits32 });
        }
    }

    fn dsUpdateBits(self: *Builder, inst: instruction.Instruction, old: u32) Error!u32 {
        switch (inst.opcode) {
            .ds_inc_u32, .ds_inc_rtn_u32 => {
                // old >= limit ? 0 : old + 1, unsigned.
                const limit = try self.source(inst.src1, .bits32);
                const wrap = self.id();
                try self.emit(&self.body, 174, &.{ self.bool_type, wrap, old, limit });
                const next = try self.addBits(old, try self.constant(.bits32, 1));
                return self.selectBits(wrap, try self.constant(.bits32, 0), next);
            },
            .ds_dec_u32, .ds_dec_rtn_u32 => {
                // old == 0 || old > limit ? limit : old - 1, unsigned.
                const limit = try self.source(inst.src1, .bits32);
                const at_zero = self.id();
                try self.emit(&self.body, 170, &.{ self.bool_type, at_zero, old, try self.constant(.bits32, 0) });
                const above = self.id();
                try self.emit(&self.body, 172, &.{ self.bool_type, above, old, limit });
                const wrap = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, wrap, at_zero, above });
                const next = self.id();
                try self.emit(&self.body, 130, &.{ self.bits_type, next, old, try self.constant(.bits32, 1) });
                return self.selectBits(wrap, limit, next);
            },
            .ds_mskor_b32 => {
                // (old & ~DATA0) | DATA1. Not an atomic OR: DATA0 is a clear mask.
                const keep = self.id();
                try self.emit(&self.body, 200, &.{ self.bits_type, keep, try self.source(inst.src1, .bits32) });
                const cleared = self.id();
                try self.emit(&self.body, 199, &.{ self.bits_type, cleared, old, keep });
                const result = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, result, cleared, try self.source(inst.src2, .bits32) });
                return result;
            },
            else => return Error.UnsupportedOpcode,
        }
    }

    /// One 32-lane half of a ballot. Wave64 cannot use a 32-wide subgroup op,
    /// so it ballots through the guest wave scratch. Every lane must reach
    /// that ballot: it is not legal inside a divergent branch.
    fn ballotHalf(self: *Builder, predicate: u32, lane: u32) Error!u32 {
        const half = try self.shiftRightBits(lane, 5);
        if (self.wave64_workgroup) {
            const mask = try self.waveBallot(predicate);
            return self.selectBits(try self.isNonZero(half), mask[1], mask[0]);
        }
        const ballot_type = try self.ensureVec4(.bits32);
        const ballot = self.id();
        try self.emit(&self.body, 339, &.{ ballot_type, ballot, try self.constant(.bits32, 3), predicate });
        const word = self.id();
        try self.emit(&self.body, 77, &.{ self.bits_type, word, ballot, half }); // OpVectorExtractDynamic
        return word;
    }

    fn shuffleLaneBits(self: *Builder, value: u32, source_lane: u32) Error!u32 {
        if (self.wave64_workgroup) return self.waveShuffle(value, source_lane);
        const result = self.id();
        try self.emit(&self.body, 345, &.{
            self.bits_type,
            result,
            try self.constant(.bits32, 3),
            value,
            source_lane,
        });
        return result;
    }

    /// DS_PERMUTE / DS_BPERMUTE move a VGPR between lanes of one 32-lane half.
    /// They do not address LDS. GDS forms are a different opcode.
    fn dsPermute(self: *Builder, inst: instruction.Instruction, backward: bool) Error!void {
        if (inst.gds or inst.memory_offset < 0) return Error.UnsupportedBufferAddressing;
        const data = try self.source(inst.src1, .bits32);
        var address = try self.source(inst.src0, .bits32);
        if (inst.memory_offset != 0) {
            address = try self.addBits(address, try self.constant(.bits32, @intCast(inst.memory_offset)));
        }
        const lane = if (self.wave64_workgroup) try self.currentLaneId() else try self.subgroupLocalInvocationId();
        // Read EXEC before any shuffle. A wave barrier invalidates a predicate
        // created on the far side of it, and an inactive source lane returns 0.
        const enabled = try self.laneEnabled();
        const local = try self.andBits(lane, 31);
        const base = try self.andBits(lane, ~@as(u32, 31));
        if (backward) {
            const index = try self.andBits(try self.shiftRightBits(address, 2), 31);
            const target = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, target, base, index });
            var active_bits: ?u32 = null;
            if (enabled) |predicate| {
                const bits = self.id();
                try self.emit(&self.body, 169, &.{
                    self.bits_type,
                    bits,
                    predicate,
                    try self.constant(.bits32, 1),
                    try self.constant(.bits32, 0),
                });
                active_bits = bits;
            }
            const shuffled = try self.shuffleLaneBits(data, target);
            const result = if (active_bits) |bits| blk: {
                const source_bits = try self.shuffleLaneBits(bits, target);
                const live = try self.isNonZero(source_bits);
                break :blk try self.selectBits(live, shuffled, try self.constant(.bits32, 0));
            } else shuffled;
            try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
            return;
        }

        var writers = if (enabled) |predicate|
            try self.ballotHalf(predicate, lane)
        else
            try self.constant(.bits32, 0xffff_ffff);
        inline for (0..5) |bit| {
            const address_bit = try self.andBits(address, @as(u32, 1) << (bit + 2));
            const mask = try self.ballotHalf(try self.isNonZero(address_bit), lane);
            const complement = self.id();
            try self.emit(&self.body, 200, &.{ self.bits_type, complement, mask });
            // Match this lane's bit inside the 32-lane half, not the full id.
            const lane_bit = try self.andBits(local, @as(u32, 1) << bit);
            const selected = try self.selectBits(try self.isNonZero(lane_bit), mask, complement);
            writers = try self.andIds(writers, selected);
        }
        const active = try self.isNonZero(writers);
        const msb = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, msb, self.ensureGlslStd450(), 75, writers }); // FindUMsb
        const indexed = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, indexed, base, try self.andBits(msb, 31) });
        // FindUMsb(0) is all-ones. Shuffle from this lane instead, then drop it.
        const chosen = try self.selectBits(active, indexed, lane);
        const shuffled = try self.shuffleLaneBits(data, chosen);
        const result = try self.selectBits(active, shuffled, try self.constant(.bits32, 0));
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn controlBarrier(self: *Builder) Error!void {
        if (self.stage != .compute) return;
        try self.emit(&self.body, 224, &.{
            try self.constant(.bits32, 2), // execution scope Workgroup
            try self.constant(.bits32, 2), // memory scope Workgroup
            try self.constant(.bits32, if (self.workgroup_memory_storage_slot != null) 0x148 else 0x108), // AcquireRelease | WorkgroupMemory | optional UniformMemory
        });
    }

    fn wavePointer(self: *Builder, lane: u32) Error!u32 {
        var index = lane;
        if (self.converged_workgroup_dispatch) {
            const invocation = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index });
            index = try self.addBits(try self.andBits(invocation, ~@as(u32, if (self.wave32) 31 else 63)), lane);
        }
        if (self.wave_exchange_phase != 0) {
            const phase = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, phase, self.wave_exchange_phase });
            index = try self.addBits(index, phase);
        }
        return self.waveAbsolutePointer(index);
    }

    fn waveSchedulerPointer(self: *Builder, index: u32) Error!u32 {
        const offset = if (self.wave_exchange_double_buffer) 2 * self.local_size[0] * self.local_size[1] * self.local_size[2] else 0;
        return self.waveAbsolutePointer(try self.addBits(index, try self.constant(.bits32, offset)));
    }

    fn finishWaveExchange(self: *Builder) Error!void {
        if (self.wave_exchange_phase == 0) return self.controlBarrier();
        const phase = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, phase, self.wave_exchange_phase });
        const next = self.id();
        const words = self.local_size[0] * self.local_size[1] * self.local_size[2];
        try self.emit(&self.body, 198, &.{ self.bits_type, next, phase, try self.constant(.bits32, words) }); // OpBitwiseXor
        try self.emit(&self.body, 62, &.{ self.wave_exchange_phase, next });
    }

    fn waveAbsolutePointer(self: *Builder, index: u32) Error!u32 {
        const pointer = self.id();
        try self.emit(&self.body, 65, &.{ self.wave_word_pointer, pointer, self.wave_scratch, index });
        return pointer;
    }

    fn waveLoad(self: *Builder, lane: u32) Error!u32 {
        const result = self.id();
        const pointer = try self.wavePointer(lane);
        try self.emit(&self.body, 61, &.{ self.bits_type, result, pointer });
        return result;
    }

    fn waveShuffle(self: *Builder, value: u32, source_lane: u32) Error!u32 {
        if (self.wave32) {
            const result = self.id();
            // A host subgroup may contain more than one guest wave32.
            const base = try self.andBits(try self.subgroupLocalInvocationId(), ~@as(u32, 31));
            const target = try self.addBits(base, try self.andBits(source_lane, 31));
            try self.emit(&self.body, 345, &.{ self.bits_type, result, try self.constant(.bits32, 3), value, target });
            return result;
        }
        const pointer = try self.wavePointer(try self.currentLaneId());
        try self.emit(&self.body, 62, &.{ pointer, value });
        try self.controlBarrier();
        const result = try self.waveLoad(try self.andBits(source_lane, 63));
        try self.finishWaveExchange();
        return result;
    }

    fn waveBallot(self: *Builder, predicate: u32) Error![2]u32 {
        if (self.wave32) {
            const ballot_type = try self.ensureVec4(.bits32);
            const ballot = self.id();
            try self.emit(&self.body, 339, &.{ ballot_type, ballot, try self.constant(.bits32, 3), predicate });
            const low = self.id();
            const half = try self.shiftRightBits(try self.subgroupLocalInvocationId(), 5);
            try self.emit(&self.body, 77, &.{ self.bits_type, low, ballot, half });
            return .{ low, try self.constant(.bits32, 0) };
        }
        const lane = try self.currentLaneId();
        const pointer = try self.wavePointer(try self.shiftRightBits(lane, 5));
        const scope = try self.constant(.bits32, 2);
        const relaxed = try self.constant(.bits32, 0);
        // Scratch has one word per physical invocation. Each lane clears its
        // own word, so lanes 0 and 1 initialize the two ballot halves without
        // contended atomic stores or divergence around the workgroup barrier.
        const initialization_pointer = try self.wavePointer(lane);
        try self.emit(&self.body, 62, &.{ initialization_pointer, relaxed });
        try self.controlBarrier();
        const bit = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, bit, try self.constant(.bits32, 1), try self.andBits(lane, 31) });
        const contribution = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, contribution, predicate, bit, relaxed });
        const ignored = self.id();
        try self.emit(&self.body, 241, &.{ self.bits_type, ignored, pointer, scope, relaxed, contribution });
        try self.controlBarrier();
        const result = [2]u32{
            try self.waveLoad(try self.constant(.bits32, 0)),
            try self.waveLoad(try self.constant(.bits32, 1)),
        };
        try self.finishWaveExchange();
        return result;
    }

    fn waveMaskBit(self: *Builder, op: operand.Operand) Error!u32 {
        const mask = try self.sourcePair(op);
        const lane = try self.currentLaneId();
        const half = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, half, try self.isNonZero(try self.shiftRightBits(lane, 5)), mask[1], mask[0] });
        return self.andBits(try self.shiftRightVariable(half, try self.andBits(lane, 31)), 1);
    }

    fn waveFirstBit(self: *Builder, value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 12, &.{ self.bits_type, result, self.ensureGlslStd450(), 73, value });
        return result;
    }

    fn ballotFirstBit(self: *Builder, scope: u32, ballot: u32) Error!u32 {
        if (!self.scalarize_ballot_first) {
            const first = self.id();
            try self.emit(&self.body, 343, &.{ self.bits_type, first, scope, ballot });
            return first;
        }
        // Visit high words first so any nonzero lower word wins. An empty
        // ballot returns UINT_MAX; callers guard it before a shuffle/election.
        var first = try self.constant(.bits32, 0xffff_ffff);
        var word_index: u32 = 4;
        while (word_index != 0) {
            word_index -= 1;
            const word = self.id();
            try self.emit(&self.body, 81, &.{ self.bits_type, word, ballot, word_index });
            const bit = try self.addBits(try self.waveFirstBit(word), try self.constant(.bits32, word_index * 32));
            const selected = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, selected, try self.isNonZero(word), bit, first });
            first = selected;
        }
        return first;
    }

    fn readFirstLane(self: *Builder, inst: instruction.Instruction) Error!void {
        const source_value = try self.source(inst.src0, .bits32);
        if (self.wave64_workgroup) {
            const mask = try self.sourcePair(.{ .kind = .exec_lo });
            const low_bit = try self.waveFirstBit(mask[0]);
            const high_bit = try self.addBits(try self.waveFirstBit(mask[1]), try self.constant(.bits32, 32));
            const first = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, first, try self.isNonZero(mask[0]), low_bit, high_bit });
            try self.destination(inst.dst, .{ .id = try self.waveShuffle(source_value, first), .value_type = .bits32 });
            return;
        }
        if (try self.laneEnabled()) |enabled| {
            // Guest EXEC masks writes while the host invocation can remain
            // active. BroadcastFirst would then select a disabled guest lane,
            // for example while a fragment shader groups lanes by material.
            const scope = try self.constant(.bits32, 3);
            const ballot_type = try self.ensureVec4(.bits32);
            const ballot = self.id();
            try self.emit(&self.body, 339, &.{ ballot_type, ballot, scope, enabled });
            const count = self.id();
            try self.emit(&self.body, 342, &.{ self.bits_type, count, scope, 0, ballot });
            const first = try self.ballotFirstBit(scope, ballot);
            const nonempty = try self.isNonZero(count);
            const zero = try self.constant(.bits32, 0);
            const lane = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, lane, nonempty, first, zero });
            const selected = self.id();
            self.uses_group_shuffle = true;
            try self.emit(&self.body, 345, &.{ self.bits_type, selected, scope, source_value, lane });
            const result = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, result, nonempty, selected, zero });
            try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
            return;
        }
        const result = self.id();
        try self.emit(&self.body, 338, &.{
            self.bits_type,
            result,
            try self.constant(.bits32, 3), // ScopeSubgroup
            source_value,
        }); // OpGroupNonUniformBroadcastFirst
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn readLane(self: *Builder, inst: instruction.Instruction) Error!void {
        const source_value = try self.source(inst.src0, .bits32);
        for (self.fragment_min_pcs) |reduction| {
            if (std.mem.indexOfScalar(u32, &reduction.read_pcs, inst.pc) != null) {
                const minimum = self.fragment_min_values.get(reduction.start_pc) orelse return Error.UnsupportedControlFlow;
                try self.destination(inst.dst, .{ .id = minimum, .value_type = .bits32 });
                return;
            }
        }
        const lane = try self.andBits(try self.source(inst.src1, .bits32), if (self.wave32) 31 else 63);
        if (self.wave64_workgroup) {
            try self.destination(inst.dst, .{ .id = try self.waveShuffle(source_value, lane), .value_type = .bits32 });
            return;
        }
        const result = self.id();
        try self.emit(&self.body, 345, &.{
            self.bits_type,
            result,
            try self.constant(.bits32, 3), // ScopeSubgroup
            source_value,
            lane,
        }); // OpGroupNonUniformShuffle
        var selected = result;
        if (self.constantLane(inst.src1)) |index| {
            if (self.findLaneSpill(inst.src0.reg, index)) |spill| {
                const saved = self.id();
                const valid = self.id();
                try self.emit(&self.body, 61, &.{ self.bits_type, saved, spill.value });
                try self.emit(&self.body, 61, &.{ self.bits_type, valid, spill.valid });
                selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, try self.isNonZero(valid), saved, result });
            }
        }
        try self.destination(inst.dst, .{ .id = selected, .value_type = .bits32 });
    }

    fn writeLane(self: *Builder, inst: instruction.Instruction) Error!void {
        const value = try self.source(inst.src0, .bits32);
        const lane = try self.andBits(try self.source(inst.src1, .bits32), if (self.wave32) 31 else 63);
        // Compilers spill uniform SGPR values into different lanes of one
        // VGPR. Keep those slots distinct even when a host subgroup is smaller
        // than the guest wave, or the destination lane is an inactive helper.
        self.writing_lane = true;
        defer self.writing_lane = false;
        if (self.constantLane(inst.src1)) |index| {
            if (self.findLaneSpill(inst.dst.reg, index)) |spill| {
                try self.dispatchStateStore(spill.value, value);
                try self.dispatchStateStore(spill.valid, try self.constant(.bits32, 1));
            }
        } else try self.invalidateLaneSpills(inst.dst.reg);
        const current = if (registerIndex(inst.dst)) |index|
            try self.registerBits(index, 0)
        else
            try self.constant(.bits32, 0);
        if (self.local_invocation_index == 0) {
            try self.destination(inst.dst, .{ .id = value, .value_type = .bits32 });
            return;
        }
        const invocation = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index }); // OpLoad
        const lane_id = try self.andBits(invocation, if (self.wave32) 31 else 63);
        const matches = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, matches, lane_id, lane }); // OpIEqual
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, matches, value, current }); // OpSelect
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn constantLane(self: *const Builder, op: operand.Operand) ?u32 {
        const lane = constantWaveLane(op) orelse return null;
        return lane & (if (self.wave32) @as(u32, 31) else 63);
    }

    fn findLaneSpill(self: *const Builder, vgpr: u32, lane: u32) ?LaneSpill {
        for (self.lane_spills.items) |spill| {
            if (spill.vgpr == vgpr and spill.lane == lane) return spill;
        }
        return null;
    }

    fn invalidateLaneSpills(self: *Builder, vgpr: u32) Error!void {
        for (self.lane_spills.items) |spill| {
            if (spill.vgpr == vgpr) try self.dispatchStateStore(spill.valid, try self.constant(.bits32, 0));
        }
    }

    fn configureLaneSpills(self: *Builder, instructions: []const instruction.Instruction) Error!void {
        for (instructions) |inst| {
            if (inst.opcode != .v_writelane_b32 or inst.dst.kind != .vgpr or inst.src0.kind == .vgpr) continue;
            const lane = self.constantLane(inst.src1) orelse continue;
            if (self.findLaneSpill(inst.dst.reg, lane) != null) continue;
            if (self.lane_spill_pointer_type == 0) {
                self.lane_spill_pointer_type = self.id();
                try self.emit(&self.declarations, 32, &.{ self.lane_spill_pointer_type, 6, self.bits_type }); // ptr Private
            }
            const zero = try self.constant(.bits32, 0);
            const value = self.id();
            const valid = self.id();
            try self.emit(&self.declarations, 59, &.{ self.lane_spill_pointer_type, value, 6, zero });
            try self.emit(&self.declarations, 59, &.{ self.lane_spill_pointer_type, valid, 6, zero });
            try self.lane_spills.append(self.allocator, .{ .vgpr = inst.dst.reg, .lane = lane, .value = value, .valid = valid });
        }
    }

    fn privateSpillPointer(self: *const Builder, pc: u32) ?u32 {
        for (self.private_spills.items) |spill| {
            if (spill.pc == pc) return spill.pointer;
        }
        return null;
    }

    fn configurePrivateSpills(self: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph) Error!void {
        if (self.stage != .fragment or self.private_memory_words == 0) return;
        const accesses = try @import("private_spills.zig").scan(self.allocator, instructions, graph, self.private_memory_words);
        defer self.allocator.free(accesses);
        for (accesses) |access| {
            var pointer: u32 = 0;
            for (self.private_spills.items) |spill| {
                if (spill.word == access.word) {
                    pointer = spill.pointer;
                    break;
                }
            }
            const declared = pointer == 0;
            if (declared) {
                pointer = self.id();
                // Preserve undefined-before-write semantics; do not invent a
                // zero value for an uninitialized guest spill.
                try self.emit(&self.declarations, 59, &.{ self.private_word_pointer_type, pointer, 6 });
            }
            try self.private_spills.append(self.allocator, .{ .pc = access.pc, .word = access.word, .pointer = pointer, .declared = declared });
        }
    }

    fn bufferAddressDelta(self: *Builder, inst: instruction.Instruction, extra_offset: u32) Error!BufferAddress {
        if (self.storage_array == 0 or inst.src1.kind != .sgpr) {
            // No host storage for this V# — emit a zeroed load/store target by
            // reporting a clear error that the caller may soft-skip.
            return Error.UnsupportedBufferAddressing;
        }
        if (inst.memory_offset < 0) return Error.UnsupportedBufferAddressing;
        const binding = self.storageBinding(inst.src1.reg, inst.pc) orelse {
            return Error.InvalidStorageBinding;
        };

        // Attribute-table provenance describes the V# and format, not the
        // final index. Merged vertex prologs may select VertexIndex or
        // InstanceIndex into a temporary for each individual MUBUF. Replacing
        // that temporary with the Vulkan built-in makes per-instance lookup
        // buffers advance once per vertex and tears a single primitive across
        // unrelated object records. The ABI seed in `vertex_index_vgpr` lets
        // the guest instructions compute the authoritative index themselves.
        var index = if (inst.index_enable)
            try self.source(inst.src0, .bits32)
        else
            try self.constant(.bits32, 0);
        if (binding.add_thread_id) {
            if (self.local_invocation_index == 0) return Error.UnsupportedBufferAddressing;
            const invocation = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index }); // OpLoad
            index = try self.addBits(index, try self.andBits(invocation, if (self.wave32) 31 else 63));
        }

        var offset = try self.constant(.bits32, @as(u32, @intCast(inst.memory_offset)) + extra_offset);
        if (inst.offset_enable) {
            const offset_operand = if (inst.index_enable) try consecutiveRegister(inst.src0, 1) else inst.src0;
            offset = try self.addBits(offset, try self.source(offset_operand, .bits32));
        }
        const stride = try self.constant(.bits32, binding.stride);
        var byte_offset = if (binding.swizzled and binding.stride != 0) blk: {
            const index_stride: u32 = @as(u32, 8) << @as(u5, @intCast(binding.index_stride));
            const index_msb = try self.shiftRightBits(index, @as(u32, binding.index_stride) + 3);
            const index_lsb = try self.andBits(index, index_stride - 1);
            const offset_msb = try self.andBits(offset, 0xffff_fffc);
            const offset_lsb = try self.andBits(offset, 3);
            const index_part = try self.multiplyBits(index_msb, stride);
            const msb = try self.multiplyBits(
                try self.addBits(index_part, offset_msb),
                try self.constant(.bits32, index_stride),
            );
            const lsb_index = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, lsb_index, index_lsb, try self.constant(.bits32, 2) }); // OpShiftLeftLogical
            break :blk try self.addBits(msb, try self.addBits(lsb_index, offset_lsb));
        } else try self.addBits(try self.multiplyBits(index, stride), offset);
        const soffset = if (binding.soffset_value) |value|
            try self.constant(.bits32, value)
        else
            try self.bufferScalarOffset(inst);
        byte_offset = try self.addBits(byte_offset, soffset);
        // Scalar-buffer addressing is dword based: GFX10 clears the low two
        // bits after adding the descriptor-relative immediate and SOFFSET.
        // This differs subtly from MUBUF, where byte/subword addressing must
        // retain those bits.  Keeping the alignment here also makes dynamic
        // S_BUFFER_LOAD match the host scalar evaluator used for recovered
        // prolog constants.
        if (inst.family == .smem) {
            byte_offset = try self.andBits(byte_offset, 0xffff_fffc);
        }
        var address = BufferAddress{ .binding = binding, .byte_offset = byte_offset };
        if (binding.candidate_words != null) {
            self.uses_nonuniform_storage_buffers = true;
            var actual: [4]u32 = undefined;
            for (&actual, 0..) |*word, i| word.* = try self.source(.{ .kind = .sgpr, .reg = binding.resource_sgpr + @as(u32, @intCast(i)) }, .bits32);
            // On a runtime-table miss the access is masked by any_match.
            // Use the bound table as the safe fallback, so reordering actual
            // candidates does not create another shader specialization.
            const fallback = if (binding.lookup) |lookup| (if (lookup.runtime_header) lookup.descriptor_index else binding.descriptor_index) else binding.descriptor_index;
            var slot = try self.constant(.bits32, fallback);
            var any_match = try self.constantBool(false);
            if (binding.lookup) |lookup| {
                const encoded = try self.lookupDescriptor(lookup, &actual);
                any_match = try self.isNonZero(encoded);
                const decoded = self.id();
                try self.emit(&self.body, 130, &.{ self.bits_type, decoded, encoded, try self.constant(.bits32, 1) });
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, any_match, decoded, slot });
                slot = selected;
            } else for (self.storage_bindings) |candidate| {
                if (candidate.resource_sgpr != binding.resource_sgpr or candidate.instruction_pc != binding.instruction_pc) continue;
                const words = candidate.candidate_words orelse return Error.InvalidStorageBinding;
                var matches = try self.constantBool(true);
                for (actual, words) |value, expected| {
                    const equal = self.id();
                    try self.emit(&self.body, 170, &.{ self.bool_type, equal, value, try self.constant(.bits32, expected) });
                    const combined = self.id();
                    try self.emit(&self.body, 167, &.{ self.bool_type, combined, matches, equal });
                    matches = combined;
                }
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, matches, try self.constant(.bits32, candidate.descriptor_index), slot });
                slot = selected;
                const combined = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, combined, any_match, matches });
                any_match = combined;
            }
            try self.emit(&self.annotations, 71, &.{ slot, 5300 });
            address.descriptor_index = slot;
            address.descriptor_matches = any_match;
        }
        return address;
    }

    fn bufferAddress(self: *Builder, inst: instruction.Instruction) Error!BufferAddress {
        return self.bufferAddressDelta(inst, 0);
    }

    fn bufferWordAddressDelta(self: *Builder, inst: instruction.Instruction, base: BufferAddress, word: u32) Error!BufferAddress {
        if (word == 0) return base;
        // Linear vector accesses share the index, scalar offset and runtime
        // descriptor selection. Preserve 32-bit byte-offset wrap per word;
        // swizzled buffers must apply their permutation to each offset first.
        if (base.binding.swizzled and base.binding.stride != 0)
            return self.bufferAddressDelta(inst, word * 4);
        var address = base;
        address.byte_offset = try self.addBits(base.byte_offset, try self.constant(.bits32, word * 4));
        return address;
    }

    fn bufferExtent(self: *Builder, address: BufferAddress) Error!u32 {
        if (address.descriptor_index == null) {
            if (self.scalar_memory_headers.get(address.binding.descriptor_index)) |header| return header.extent;
        }
        // Query the descriptor's live range. Baking `extent_bytes` into SPIR-V
        // makes an otherwise identical shader a new pipeline whenever a sprite
        // batch contains a different number of vertices.
        const descriptor = address.descriptor_index orelse try self.constant(.bits32, address.binding.descriptor_index);
        const cached = &self.buffer_extents[descriptor % self.buffer_extents.len];
        return if (cached.descriptor == descriptor) cached.extent else blk: {
            const block_pointer = self.id();
            try self.emit(&self.body, 65, &.{ self.storage_block_pointer_type, block_pointer, self.storage_array, descriptor });
            if (address.descriptor_index != null) try self.emit(&self.annotations, 71, &.{ block_pointer, 5300 });
            const word_count = self.id();
            try self.emit(&self.body, 68, &.{ self.bits_type, word_count, block_pointer, 0 }); // OpArrayLength
            const extent = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, extent, word_count, try self.constant(.bits32, 2) });
            cached.* = .{ .descriptor = descriptor, .extent = extent };
            break :blk extent;
        };
    }

    /// Whether a word access lies inside the descriptor's live Vulkan range.
    /// Keeping the range dynamic prevents streamed buffer sizes from becoming
    /// part of the generated module (and consequently the pipeline cache key).
    fn wordInRange(self: *Builder, address: BufferAddress, delta: u32) Error!?u32 {
        if (self.storage_array == 0 or self.storage_block_pointer_type == 0) return null;
        const extent = try self.bufferExtent(address);
        // The last byte this word touches, so a word straddling the end counts
        // as outside rather than half inside.
        const last = try self.addBits(address.byte_offset, try self.constant(.bits32, delta * 4 + 3));
        const result = self.id();
        try self.emit(&self.body, 176, &.{ // OpULessThan
            self.bool_type,
            result,
            last,
            extent,
        });
        if (address.descriptor_matches) |matched| {
            const combined = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, combined, result, matched });
            return combined;
        }
        return result;
    }

    /// A word access: where it is, and whether it is really there.
    const WordAccess = struct {
        pointer: u32,
        /// Null only when no storage descriptor array was declared.
        in_range: ?u32,
    };

    fn bufferWordAccess(self: *Builder, address: BufferAddress, delta: u32) Error!WordAccess {
        const word_index = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, word_index, address.byte_offset, try self.constant(.bits32, 2) }); // OpShiftRightLogical
        const indexed_word = if (delta == 0) word_index else try self.addBits(word_index, try self.constant(.bits32, delta));

        const in_range = try self.wordInRange(address, delta);
        // Steered to the first word when out of range. The value there is never
        // used — a read past the end selects zero and a write past it is
        // skipped — but the access is emitted either way, and an access chain
        // that leaves a bound buffer is not defined. Naming a word that exists
        // keeps the undefined case from arising at all.
        const safe_word = if (in_range) |predicate| blk: {
            const chosen = self.id();
            try self.emit(&self.body, 169, &.{ // OpSelect
                self.bits_type,
                chosen,
                predicate,
                indexed_word,
                try self.constant(.bits32, 0),
            });
            break :blk chosen;
        } else indexed_word;

        const pointer = self.id();
        try self.emit(&self.body, 65, &.{
            self.storage_word_pointer_type,
            pointer,
            self.storage_array,
            address.descriptor_index orelse try self.constant(.bits32, address.binding.descriptor_index),
            try self.constant(.bits32, 0),
            safe_word,
        }); // OpAccessChain descriptor, block member, dword
        if (address.descriptor_index != null) try self.emit(&self.annotations, 71, &.{ pointer, 5300 });
        return .{ .pointer = pointer, .in_range = in_range };
    }

    fn bufferWordPointer(self: *Builder, address: BufferAddress, delta: u32) Error!u32 {
        return (try self.bufferWordAccess(address, delta)).pointer;
    }

    fn loadBufferWord(self: *Builder, address: BufferAddress, delta: u32) Error!u32 {
        const access = try self.bufferWordAccess(address, delta);
        const loaded = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer }); // OpLoad
        const predicate = access.in_range orelse return loaded;

        // Zero past the end, which is what the hardware returns. A shader reads
        // beyond its data on purpose — the bound is how it finds where the data
        // stopped — so this is an ordinary answer rather than an error.
        const result = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.bits_type,
            result,
            predicate,
            loaded,
            try self.constant(.bits32, 0),
        });
        return result;
    }

    /// Writes a word only where the descriptor says there is one.
    ///
    /// A store past the end is dropped by the hardware. It cannot be dropped
    /// with a select here, because a select still stores — so the store is put
    /// behind a branch, which is the only way SPIR-V has of not doing one.
    fn storeBufferWord(self: *Builder, address: BufferAddress, delta: u32, value: u32) Error!void {
        const access = try self.bufferWordAccess(address, delta);
        if (address.binding.write_extent_descriptor) |descriptor| {
            const predicate = try self.writePredicate(access.in_range);
            const taken = if (predicate != null) self.id() else 0;
            const merge = if (predicate != null) self.id() else 0;
            if (predicate) |enabled| {
                try self.emit(&self.body, 247, &.{ merge, 0 });
                try self.emit(&self.body, 250, &.{ enabled, taken, merge });
                try self.emit(&self.body, 248, &.{taken});
            }
            try self.emit(&self.body, 62, &.{ access.pointer, value });
            const pointer = self.id();
            try self.emit(&self.body, 65, &.{ self.storage_word_pointer_type, pointer, self.storage_array, try self.constant(.bits32, descriptor), try self.constant(.bits32, 0), try self.constant(.bits32, 0) });
            const end = try self.addBits(try self.andBits(address.byte_offset, 0xffff_fffc), try self.constant(.bits32, (delta + 1) * 4));
            try self.emit(&self.body, 239, &.{ self.bits_type, self.id(), pointer, try self.constant(.bits32, 1), try self.constant(.bits32, 0), end }); // OpAtomicUMax
            if (predicate != null) {
                try self.emit(&self.body, 249, &.{merge});
                try self.emit(&self.body, 248, &.{merge});
            }
            return;
        }
        const predicate = try self.writePredicate(access.in_range) orelse {
            try self.emit(&self.body, 62, &.{ access.pointer, value }); // OpStore
            return;
        };
        try self.guardedStore(predicate, access.pointer, value);
    }

    /// Whether this invocation is a lane the execution mask has switched on.
    ///
    /// A wave runs all its lanes together and uses the mask to say which of them
    /// count; a SPIR-V invocation *is* one lane, so the mask becomes a question
    /// asked of the lane's own index. Null while the mask is untouched, which is
    /// every lane enabled and needs no test.
    fn laneEnabled(self: *Builder) Error!?u32 {
        const mask = self.exec_mask orelse return self.dispatch_active;
        if (self.lane_predicate_mask) |cached| {
            if (std.mem.eql(u32, &cached, &mask) and
                self.lane_predicate_mode_condition == self.exec_mask_lane_predicate_condition and
                self.lane_predicate_is_local == self.exec_mask_is_lane_predicate and
                self.lane_predicate_dispatch_active == (self.dispatch_active orelse 0))
                return self.lane_predicate;
        }
        const guest = try self.guestLaneEnabled();
        const predicate = guest.?;
        const result = if (self.dispatch_active) |active| combined: {
            const id_ = self.id();
            try self.emit(&self.body, 167, &.{ self.bool_type, id_, active, predicate });
            break :combined id_;
        } else predicate;
        self.lane_predicate_mask = mask;
        self.lane_predicate_mode_condition = self.exec_mask_lane_predicate_condition;
        self.lane_predicate_is_local = self.exec_mask_is_lane_predicate;
        self.lane_predicate_dispatch_active = self.dispatch_active orelse 0;
        self.lane_predicate = result;
        return result;
    }

    fn guestLaneEnabled(self: *Builder) Error!?u32 {
        const mask = self.exec_mask orelse return null;

        // A Vulkan graphics invocation already represents one live guest
        // lane. CMPX has the same representation in compute: the vector
        // comparison is evaluated independently by every host invocation and
        // writes 0/~0 for that invocation. Indexing that value a second time
        // with LocalInvocationIndex made lanes 32..63 permanently inactive
        // (and could leave divergent loops running on only half a wave).
        // Scalar EXEC writes still carry a real guest mask and use the lookup
        // below.
        if (self.stage != .compute or self.exec_mask_is_lane_predicate) {
            // Vector comparisons lower to a per-invocation predicate in the
            // low word. The high word is only retained so scalar save/restore
            // sequences still have a complete guest register pair; treating
            // it as a second predicate can keep a lane alive after CMPX has
            // cleared the low word.
            return @as(?u32, try self.isNonZero(mask[0]));
        }
        if (self.local_invocation_index == 0) return Error.UnsupportedControlFlow;
        const invocation = self.id();
        try self.emit(&self.body, 61, &.{ self.bits_type, invocation, self.local_invocation_index }); // OpLoad
        const lane = try self.andBits(invocation, if (self.wave32) 31 else 63);

        // The mask is sixty-four bits and a lane index is six, so which half a
        // lane lives in is itself part of the question.
        const half = try self.shiftRightBits(lane, 5);
        const within = try self.andBits(lane, 31);
        const chosen = self.id();
        try self.emit(&self.body, 169, &.{ // OpSelect
            self.bits_type,
            chosen,
            try self.isNonZero(half),
            mask[1],
            mask[0],
        });

        const bit = try self.andBits(try self.shiftRightVariable(chosen, within), 1);
        const wave_predicate = try self.isNonZero(bit);
        if (self.exec_mask_lane_predicate_condition != 0) {
            const local_predicate = try self.isNonZero(mask[0]);
            const selected = self.id();
            try self.emit(&self.body, 169, &.{
                self.bool_type,
                selected,
                self.exec_mask_lane_predicate_condition,
                local_predicate,
                wave_predicate,
            }); // OpSelect
            return selected;
        }
        return wave_predicate;
    }

    fn isNonZero(self: *Builder, value: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 171, &.{ // OpINotEqual
            self.bool_type,
            result,
            value,
            try self.constant(.bits32, 0),
        });
        return result;
    }

    fn shiftRightVariable(self: *Builder, value: u32, amount: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, result, value, amount }); // OpShiftRightLogical
        return result;
    }

    /// Combines the execution mask with whatever else has to hold for a write.
    fn writePredicate(self: *Builder, in_range: ?u32) Error!?u32 {
        const lane = try self.laneEnabled();
        const range = in_range orelse return lane;
        const enabled = lane orelse return range;
        const result = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, result, enabled, range }); // OpLogicalAnd
        return result;
    }

    /// Emits `if (predicate) store` as a structured selection.
    fn guardedStore(self: *Builder, predicate: u32, pointer: u32, value: u32) Error!void {
        const taken = self.id();
        const merge = self.id();
        try self.emit(&self.body, 247, &.{ merge, 0 }); // OpSelectionMerge
        try self.emit(&self.body, 250, &.{ predicate, taken, merge }); // OpBranchConditional
        try self.emit(&self.body, 248, &.{taken}); // OpLabel
        try self.emit(&self.body, 62, &.{ pointer, value }); // OpStore
        try self.emit(&self.body, 249, &.{merge}); // OpBranch
        try self.emit(&self.body, 248, &.{merge}); // OpLabel
    }

    /// Private/function state belongs to a guest wave even while another
    /// wave's block is selected by the converged workgroup dispatcher.
    fn dispatchStateStore(self: *Builder, pointer: u32, value: u32) Error!void {
        var selected = value;
        if (self.dispatch_active) |active| {
            const previous = self.id();
            try self.emit(&self.body, 61, &.{ self.bits_type, previous, pointer });
            selected = self.id();
            try self.emit(&self.body, 169, &.{ self.bits_type, selected, active, value, previous });
        }
        try self.emit(&self.body, 62, &.{ pointer, selected });
    }

    fn bufferLoadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (!try self.hasBufferStorage(inst)) {
            if (self.snapshot_unbound_reads) return self.snapshotBufferLoadWords(inst, count);
            // No host V# mapping. Zero is correct for missing vertex attributes,
            // but fragment s_buffer_load often feeds a colour scale that multiplies
            // the sample — zero kills the whole writeback. Use 1.0f so a missing
            // constant buffer acts as an identity scale during bring-up.
            const fill_bits: u32 = if (inst.family == .smem)
                @as(u32, @bitCast(@as(f32, 1.0)))
            else
                0;
            const fill = try self.constant(.bits32, fill_bits);
            for (0..count) |index| {
                try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{
                    .id = fill,
                    .value_type = .bits32,
                });
            }
            return;
        }
        var addresses: [16]BufferAddress = undefined;
        const base = try self.bufferAddress(inst);
        for (0..count) |index| {
            addresses[index] = try self.bufferWordAddressDelta(inst, base, @intCast(index));
        }
        for (0..count) |index| {
            const result = try self.loadBufferWord(addresses[index], 0);
            try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{ .id = result, .value_type = .bits32 });
        }
    }

    fn scalarBufferLoadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        var mubuf_inst = inst;
        mubuf_inst.src1 = inst.src0; // Descriptor
        mubuf_inst.src2 = inst.src1; // SOFFSET
        mubuf_inst.index_enable = false;
        mubuf_inst.offset_enable = false;
        try self.bufferLoadWords(mubuf_inst, count);
    }

    fn addPointerOffset(self: *Builder, pointer: [2]u32, offset: u32) Error![2]u32 {
        const low = try self.addBits(pointer[0], offset);
        const carry = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, carry, low, pointer[0] }); // OpULessThan
        const carry_word = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, carry_word, carry, try self.constant(.bits32, 1), try self.constant(.bits32, 0) });
        return .{ low, try self.andBits(try self.addBits(pointer[1], carry_word), 0xffff) };
    }

    fn scalarPointerLoadWords(self: *Builder, inst: instruction.Instruction) Error!void {
        const zero = try self.constant(.bits32, 0);
        var values: [16]u32 = @splat(zero);
        if (inst.data_words > values.len) return Error.UnsupportedBufferAddressing;
        const pointer_register = registerIndex(inst.src0) orelse return Error.UnsupportedBufferAddressing;
        if (pointer_register >= 127) return Error.UnsupportedBufferAddressing;
        var matched = false;
        for (self.scalar_memory_bindings) |binding| {
            if (binding.instruction_pc == inst.pc and binding.resource_sgpr == pointer_register) matched = true;
        }
        if (!matched and self.snapshot_unbound_reads) {
            if (self.flat_memory_bindings.len == 0 or inst.memory_offset < 0) return Error.UnsupportedBufferAddressing;
            const offset = if (inst.src1.kind == .null) zero else try self.source(inst.src1, .bits32);
            var pointer = try self.addPointerOffset(try self.sourcePair(inst.src0), offset);
            pointer = try self.addPointerOffset(pointer, try self.constant(.bits32, @intCast(inst.memory_offset)));
            pointer[0] = try self.andBits(pointer[0], 0xffff_fffc);
            for (0..inst.data_words) |word| {
                const address = try self.addPointerOffset(pointer, try self.constant(.bits32, @intCast(word * 4)));
                const access = try self.bvhSnapshot(address, try self.constant(.bits32, 4));
                values[word] = try self.loadBufferWord(access, 0);
                try self.recordFlatFault(inst, address, @intCast(word), access.descriptor_matches.?);
            }
            for (values[0..inst.data_words], 0..) |value, word|
                try self.destination(try consecutiveRegister(inst.dst, @intCast(word)), .{ .id = value, .value_type = .bits32 });
            return;
        }
        if (!matched and inst.dst.kind != .sgpr) return;
        if (matched) {
            if (inst.memory_offset < 0) return Error.UnsupportedBufferAddressing;
            const offset = if (inst.src1.kind == .null) zero else try self.source(inst.src1, .bits32);
            const pointer = try self.addPointerOffset(try self.sourcePair(inst.src0), offset);
            var addresses: [16][2]u32 = undefined;
            for (0..inst.data_words) |word| {
                addresses[word] = try self.addPointerOffset(pointer, try self.constant(.bits32, @as(u32, @intCast(inst.memory_offset)) + @as(u32, @intCast(word * 4))));
                addresses[word][0] = try self.andBits(addresses[word][0], 0xffff_fffc);
            }
            for (self.scalar_memory_bindings) |binding| {
                if (binding.instruction_pc != inst.pc or binding.resource_sgpr != pointer_register) continue;
                const host_binding = StorageBufferBinding{ .resource_sgpr = binding.resource_sgpr, .descriptor_index = binding.descriptor_index };
                const header = self.scalar_memory_headers.get(binding.descriptor_index).?;
                const base_low = header.base[0];
                const base_high = header.base[1];
                for (addresses[0..inst.data_words], 0..) |address, word| {
                    const relative = self.id();
                    try self.emit(&self.body, 130, &.{ self.bits_type, relative, address[0], base_low }); // OpISub
                    const after_header = try self.addBits(relative, try self.constant(.bits32, 8));
                    const high_matches = self.id();
                    try self.emit(&self.body, 170, &.{ self.bool_type, high_matches, address[1], base_high });
                    const above_base = self.id();
                    try self.emit(&self.body, 174, &.{ self.bool_type, above_base, address[0], base_low });
                    const no_wrap = self.id();
                    try self.emit(&self.body, 174, &.{ self.bool_type, no_wrap, after_header, relative });
                    const in_region = self.id();
                    try self.emit(&self.body, 167, &.{ self.bool_type, in_region, high_matches, above_base });
                    const valid = self.id();
                    try self.emit(&self.body, 167, &.{ self.bool_type, valid, in_region, no_wrap });
                    const access = try self.bufferWordAccess(.{ .binding = host_binding, .byte_offset = after_header }, 0);
                    const loaded = self.id();
                    try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer });
                    // A page that does not contain this word must not replace
                    // a value recovered from another page of a split load.
                    const within = access.in_range.?;
                    const selected = self.id();
                    try self.emit(&self.body, 167, &.{ self.bool_type, selected, valid, within });
                    const result = self.id();
                    try self.emit(&self.body, 169, &.{ self.bits_type, result, selected, loaded, values[word] });
                    values[word] = result;
                }
            }
        }
        for (values[0..inst.data_words], 0..) |value, word| {
            try self.destination(try consecutiveRegister(inst.dst, @intCast(word)), .{ .id = value, .value_type = .bits32 });
        }
    }

    fn bufferStoreWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (!try self.hasBufferStorage(inst)) return; // drop stores without this host V#
        const base = try self.bufferAddress(inst);
        for (0..count) |index| {
            const value = try self.source(try consecutiveRegister(inst.dst, @intCast(index)), .bits32);
            const address = try self.bufferWordAddressDelta(inst, base, @intCast(index));
            try self.storeBufferWord(address, 0, value);
        }
    }

    fn bufferStoreFormat(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (!try self.hasBufferStorage(inst)) return;
        const binding = self.storageBinding(inst.src1.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        const format = bufferInstructionFormat(inst, binding.unified_format) orelse return self.bufferStoreWords(inst, count);
        // Preserve the existing path for float/normalized formats. Integer
        // FORMAT stores use the descriptor's component widths, not one dword
        // per VGPR. In particular, four R8_UINT components occupy one word.
        if (format.number != 4 and format.number != 5) return self.bufferStoreWords(inst, count);
        var components: u8 = 0;
        for (0..count) |component| {
            const layout = bufferComponentLayout(format.data, @intCast(component)) orelse break;
            if (layout.bit_offset != 0 or
                (layout.bit_count != 8 and layout.bit_count != 16 and layout.bit_count != 32))
                return self.bufferStoreWords(inst, count);
            components += 1;
        }
        if (components == 0) return self.bufferStoreWords(inst, count);
        const address = try self.bufferAddress(inst);
        for (0..components) |component| {
            const layout = bufferComponentLayout(format.data, @intCast(component)).?;
            const value = try self.source(try consecutiveRegister(inst.dst, @intCast(component)), .bits32);
            if (layout.bit_count == 32) {
                try self.storeBufferWord(try self.bufferAddressAdd(address, layout.byte_offset), 0, value);
            } else {
                // Adjacent byte/halfword records can share a host SSBO word.
                // Reuse masked atomic writes so concurrent lanes preserve
                // each other's components and the surrounding bytes.
                for (0..layout.bit_count / 8) |byte| {
                    try self.storeBufferByte(
                        try self.bufferAddressAdd(address, @as(u32, layout.byte_offset) + @as(u32, @intCast(byte))),
                        try self.shiftRightBits(value, @intCast(byte * 8)),
                    );
                }
            }
        }
    }

    fn bufferStoreFormatD16(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (!try self.hasBufferStorage(inst)) return;
        const binding = self.storageBinding(inst.src1.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        const format = decodeBufferUnifiedFormat(binding.unified_format) orelse return Error.UnsupportedBufferAddressing;
        if (format.number != 4 and format.number != 5 and format.number != 7) return Error.UnsupportedBufferAddressing;
        var component_count: u8 = 0;
        var byte_count: u32 = 0;
        for (0..4) |component| {
            const layout = bufferComponentLayout(format.data, @intCast(component)) orelse break;
            // Packed normalized formats need a different conversion path.
            if (layout.bit_offset != 0 or (layout.bit_count != 16 and layout.bit_count != 32) or
                binding.dst_select[component] != component + 4 or component >= count)
                return Error.UnsupportedBufferAddressing;
            component_count += 1;
            byte_count = @as(u32, layout.byte_offset) + layout.bit_count / 8;
        }
        if (component_count == 0) return Error.UnsupportedBufferAddressing;
        const address = try self.bufferAddress(inst);
        const last = try self.bufferAddressAdd(address, byte_count - 1);
        const aligned_last = BufferAddress{ .binding = binding, .byte_offset = try self.andBits(last.byte_offset, 0xffff_fffc) };
        const within = (try self.wordInRange(aligned_last, 0)) orelse return Error.InvalidStorageBinding;
        const no_wrap = self.id();
        try self.emit(&self.body, 174, &.{ self.bool_type, no_wrap, last.byte_offset, address.byte_offset });
        const valid = self.id();
        try self.emit(&self.body, 167, &.{ self.bool_type, valid, within, no_wrap });
        const taken = self.id();
        const merge = self.id();
        const enabled = (try self.writePredicate(valid)).?;
        try self.emit(&self.body, 247, &.{ merge, 0 });
        try self.emit(&self.body, 250, &.{ enabled, taken, merge });
        try self.emit(&self.body, 248, &.{taken});
        for (0..component_count) |component| {
            const layout = bufferComponentLayout(format.data, @intCast(component)).?;
            const pair_bits = try self.source(try consecutiveRegister(inst.dst, @intCast(component / 2)), .bits32);
            const half = if (inst.opcode == .buffer_store_format_d16_hi_x) 1 else component % 2;
            var value = try self.andBits(try self.shiftRightBits(pair_bits, @intCast(half * 16)), 0xffff);
            if (layout.bit_count == 32) {
                if (format.number == 7) {
                    const pair = self.id();
                    try self.emit(&self.body, 12, &.{ try self.ensureFloatVec2(), pair, self.ensureGlslStd450(), 62, value });
                    const scalar = self.id();
                    try self.emit(&self.body, 81, &.{ self.float_type, scalar, pair, 0 });
                    value = try self.convert(.{ .id = scalar, .value_type = .float32 }, .bits32);
                } else if (format.number == 5) {
                    value = try self.signExtendBits(value, 16);
                }
            }
            for (0..layout.bit_count / 8) |byte| {
                try self.storeBufferByte(try self.bufferAddressAdd(address, @as(u32, layout.byte_offset) + @as(u32, @intCast(byte))), try self.shiftRightBits(value, @intCast(byte * 8)));
            }
        }
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
    }

    fn asBufferFromFlat(inst: instruction.Instruction) instruction.Instruction {
        var buffer = inst;
        buffer.index_enable = true;
        buffer.offset_enable = false;
        const offset: u32 = @bitCast(inst.memory_offset);
        buffer.src2 = .{
            .kind = .integer_inline_constant,
            .value = offset,
            .signed_val = inst.memory_offset,
        };
        return buffer;
    }

    fn flatLoadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (inst.memory_segment == 1) return self.scratchWords(inst, count, false);
        if (self.flat_memory_bindings.len != 0) return self.absoluteFlatLoadWords(inst, count);
        if (inst.src1.kind != .sgpr) {
            // An absolute pointer-form FLAT read can only be served by a
            // captured snapshot. Without one, refuse to translate rather than
            // silently answering zero, unless the caller opted into that for a
            // shader whose unreachable branch contains the read.
            if (!self.zero_unmapped_flat_loads) return Error.UnsupportedBufferAddressing;
        }
        if (self.zero_unmapped_flat_loads and inst.src1.kind != .sgpr) {
            const zero = try self.constant(.bits32, 0);
            for (0..count) |index| {
                try self.destination(try consecutiveRegister(inst.dst, @intCast(index)), .{
                    .id = zero,
                    .value_type = .bits32,
                });
            }
            return;
        }
        try self.bufferLoadWords(asBufferFromFlat(inst), count);
    }

    /// Preserve aperture bits; SMEM's descriptor-pointer masking does not
    /// apply to an absolute FLAT address.
    fn addFlatPointerOffset(self: *Builder, pointer: [2]u32, offset: u32) Error![2]u32 {
        // Existing snapshot users pass descriptor-derived 48-bit pointers.
        // Aperture-aware programs retain the full high word for selection.
        if (self.flat_apertures.shared == null and self.flat_apertures.private == null)
            return self.addPointerOffset(pointer, offset);
        const low = try self.addBits(pointer[0], offset);
        const carry = self.id();
        try self.emit(&self.body, 176, &.{ self.bool_type, carry, low, pointer[0] });
        const carry_word = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, carry_word, carry, try self.constant(.bits32, 1), try self.constant(.bits32, 0) });
        return .{ low, try self.addBits(pointer[1], carry_word) };
    }

    fn recordFlatFault(self: *Builder, inst: instruction.Instruction, address: [2]u32, word: u32, found: u32) Error!void {
        if (self.flat_memory_bindings.len == 0) return Error.UnsupportedBufferAddressing;
        const missing = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, missing, found });
        const predicate = (try self.writePredicate(missing)).?;
        try self.recordFlatFaultPredicate(inst, address, word, predicate);
    }

    fn recordFlatFaultPredicate(self: *Builder, inst: instruction.Instruction, address: [2]u32, word: u32, predicate: u32) Error!void {
        if (self.flat_memory_bindings.len == 0) return Error.UnsupportedBufferAddressing;
        // This selection only writes the external diagnostic buffer. It cannot
        // change a guest register, EXEC, or any descriptor's bound range. Values
        // already available before the branch dominate its merge, including
        // when the fault path is taken. Keep those values, while discarding any
        // cache entries first created inside either diagnostic-only block.
        const register_values = self.mutable_register_values;
        const lane_predicate_mask = self.lane_predicate_mask;
        const buffer_extents = self.buffer_extents;
        defer {
            self.mutable_register_values = register_values;
            self.lane_predicate_mask = lane_predicate_mask;
            self.buffer_extents = buffer_extents;
        }
        const zero = try self.constant(.bits32, 0);
        const taken = self.id();
        const merge = self.id();
        try self.emit(&self.body, 247, &.{ merge, 0 });
        try self.emit(&self.body, 250, &.{ predicate, taken, merge });
        try self.emit(&self.body, 248, &.{taken});
        const fault = BufferAddress{ .binding = .{ .resource_sgpr = 0, .descriptor_index = self.flat_memory_bindings[0].descriptor_index }, .byte_offset = zero };
        const previous_faults = self.id();
        try self.emit(&self.body, 234, &.{ self.bits_type, previous_faults, try self.bufferWordPointer(fault, 2), try self.constant(.bits32, 1), zero, try self.constant(.bits32, 1) });
        if (self.flat_memory_bindings[0].fault_record_word) |record| {
            const first = self.id();
            try self.emit(&self.body, 170, &.{ self.bool_type, first, previous_faults, zero });
            const record_block = self.id();
            const record_merge = self.id();
            try self.emit(&self.body, 247, &.{ record_merge, 0 });
            try self.emit(&self.body, 250, &.{ first, record_block, record_merge });
            try self.emit(&self.body, 248, &.{record_block});
            const details = [_]u32{ try self.constant(.bits32, inst.pc), address[0], address[1], try self.constant(.bits32, word) };
            for (details, 0..) |value, component|
                try self.emit(&self.body, 62, &.{ try self.bufferWordPointer(fault, record + @as(u32, @intCast(component))), value });
            try self.emit(&self.body, 249, &.{record_merge});
            try self.emit(&self.body, 248, &.{record_merge});
        }
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
    }

    fn scratchWords(self: *Builder, inst: instruction.Instruction, count: u8, store: bool) Error!void {
        if (self.private_memory == 0 or count > 4 or inst.raw[0] & (1 << 13) != 0) return Error.UnsupportedBufferAddressing;
        // SCRATCH selects one 32-bit offset, from either an SGPR or a VGPR.
        // Unlike GLOBAL, the scalar form does not add the vector register.
        const scalar = (inst.raw[1] >> 16) & 0x7f;
        const offset = try self.source(if (scalar == 125 or scalar == 127) inst.src0 else inst.src1, .bits32);
        const base = try self.addBits(offset, try self.constant(.bits32, @bitCast(inst.memory_offset)));
        const zero = try self.constant(.bits32, 0);
        var values: [4]u32 = @splat(zero);
        for (0..count) |word| {
            const at = try self.addBits(base, try self.constant(.bits32, @intCast(word * 4)));
            const last = try self.addBits(at, try self.constant(.bits32, 3));
            const valid = try self.logicalAndValue(try self.bvhBinary(174, self.bool_type, last, at), try self.bvhBinary(176, self.bool_type, last, try self.constant(.bits32, self.private_memory_words * 4)));
            const stored_value = if (store) try self.source(try consecutiveRegister(inst.dst, @intCast(word)), .bits32) else zero;
            // Byte assembly preserves misaligned accesses across adjacent
            // private words, with one bounds decision for each whole dword.
            for (0..4) |byte| {
                const address = try self.addBits(at, try self.constant(.bits32, @intCast(byte)));
                const access = try self.privateAccess(address);
                const old = self.id();
                try self.emit(&self.body, 61, &.{ self.bits_type, old, access.pointer });
                const shift = try self.subwordShift(address);
                if (store) {
                    const mask = try self.bvhBinary(196, self.bits_type, try self.constant(.bits32, 255), shift);
                    const inverse = self.id();
                    try self.emit(&self.body, 200, &.{ self.bits_type, inverse, mask });
                    const kept = try self.bvhBinary(199, self.bits_type, old, inverse);
                    const bits = try self.andBits(try self.shiftRightBits(stored_value, @intCast(byte * 8)), 255);
                    const inserted = try self.bvhBinary(196, self.bits_type, bits, shift);
                    try self.guardedStore((try self.writePredicate(valid)).?, access.pointer, try self.bvhBinary(197, self.bits_type, kept, inserted));
                } else {
                    const bits = try self.andBits(try self.shiftRightVariable(old, shift), 255);
                    values[word] = try self.bvhBinary(197, self.bits_type, values[word], try self.bvhBinary(196, self.bits_type, bits, try self.constant(.bits32, @intCast(byte * 8))));
                }
            }
            if (!store) values[word] = try self.bvhSelect(self.bits_type, valid, values[word], zero);
        }
        if (!store) for (values[0..count], 0..) |value, word|
            try self.destination(try consecutiveRegister(inst.dst, @intCast(word)), .{ .id = value, .value_type = .bits32 });
    }

    fn absoluteFlatStoreWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (inst.memory_segment != 0 or inst.src1.kind != .vgpr or count > 4 or
            (self.flat_apertures.shared == null and self.flat_apertures.private == null)) return Error.UnsupportedBufferAddressing;
        var address = try self.addFlatPointerOffset(try self.sourcePair(inst.src0), try self.constant(.bits32, @bitCast(inst.memory_offset)));
        if (inst.memory_offset < 0) address[1] = try self.addBits(address[1], try self.constant(.bits32, 0xffff_ffff));
        for (0..count) |word| {
            const at = try self.addFlatPointerOffset(address, try self.constant(.bits32, @intCast(word * 4)));
            const value = try self.source(try consecutiveRegister(inst.dst, @intCast(word)), .bits32);
            var found = try self.constantBool(false);
            for ([_]?u32{ self.flat_apertures.shared, self.flat_apertures.private }, 0..) |aperture, space| {
                const high = aperture orelse continue;
                const access = if (space == 0) try self.workgroupAccess(at[0]) else try self.privateAccess(at[0]);
                const matches = self.id();
                try self.emit(&self.body, 170, &.{ self.bool_type, matches, at[1], try self.constant(.bits32, high) });
                const valid = try self.logicalAndValue(matches, access.in_range);
                try self.guardedStore((try self.writePredicate(valid)).?, access.pointer, value);
                const either = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, either, found, matches });
                found = either;
            }
            try self.recordFlatFault(inst, at, @intCast(word), found);
        }
    }

    /// Assemble a dword without changing the byte alignment of a FLAT read.
    /// The snapshot match predicate also masks both halves of an unmapped read.
    fn loadFlatSnapshotWord(self: *Builder, address: BufferAddress) Error!u32 {
        var aligned = address;
        aligned.byte_offset = try self.andBits(address.byte_offset, 0xffff_fffc);
        const low = try self.loadBufferWord(aligned, 0);
        const high = try self.loadBufferWord(aligned, 1);
        const shift = try self.subwordShift(address.byte_offset);
        const low_part = try self.shiftRightVariable(low, shift);
        const inverse = try self.bvhBinary(130, self.bits_type, try self.constant(.bits32, 32), shift);
        const high_part = try self.bvhBinary(196, self.bits_type, high, try self.andBits(inverse, 31));
        const high_selected = try self.bvhSelect(self.bits_type, try self.isNonZero(shift), high_part, try self.constant(.bits32, 0));
        return self.bvhBinary(197, self.bits_type, low_part, high_selected);
    }

    fn absoluteFlatLoadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (inst.memory_segment != 0 and inst.memory_segment != 2) return Error.UnsupportedBufferAddressing;
        if (inst.raw[0] & (1 << 13) != 0 or count > 4) return Error.UnsupportedBufferAddressing; // LDS destination
        const zero = try self.constant(.bits32, 0);
        var pointer = if (inst.src1.kind == .sgpr or inst.src1.kind == .vcc_lo)
            try self.addPointerOffset(try self.sourcePair(inst.src1), try self.source(inst.src0, .bits32))
        else if (inst.src1.kind == .vgpr)
            try self.sourcePair(inst.src0)
        else
            return Error.UnsupportedBufferAddressing;
        pointer = try self.addFlatPointerOffset(pointer, try self.constant(.bits32, @bitCast(inst.memory_offset)));
        if (inst.memory_offset < 0) {
            pointer[1] = try self.addBits(pointer[1], try self.constant(.bits32, 0xffff_ffff));
            if (self.flat_apertures.shared == null and self.flat_apertures.private == null)
                pointer[1] = try self.andBits(pointer[1], 0xffff);
        }
        var values: [4]u32 = @splat(zero);
        // Capture the address before writing any overlapping destination VGPR.
        for (0..count) |word| {
            const address = try self.addFlatPointerOffset(pointer, try self.constant(.bits32, @intCast(word * 4)));
            var found = self.id();
            try self.emit(&self.body, 171, &.{ self.bool_type, found, zero, zero });
            if (self.stage == .compute and self.snapshot_unbound_reads and self.flat_memory_bindings.len >= 4) {
                const access = try self.bvhSnapshot(address, try self.constant(.bits32, 4));
                values[word] = try self.loadFlatSnapshotWord(access);
                found = access.descriptor_matches.?;
            } else for (self.flat_memory_bindings, self.flat_memory_headers.items) |region, header| {
                const binding = StorageBufferBinding{ .resource_sgpr = 0, .descriptor_index = region.descriptor_index };
                const base_low = header[0];
                const base_high = header[1];
                const length = header[2];
                const relative = self.id();
                try self.emit(&self.body, 130, &.{ self.bits_type, relative, address[0], base_low });
                const borrow = self.id();
                try self.emit(&self.body, 176, &.{ self.bool_type, borrow, address[0], base_low });
                const borrow_word = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, borrow_word, borrow, try self.constant(.bits32, 1), zero });
                const high_base = try self.addBits(base_high, borrow_word);
                const same_high = self.id();
                try self.emit(&self.body, 170, &.{ self.bool_type, same_high, address[1], high_base });
                const end = try self.addBits(relative, try self.constant(.bits32, 4));
                const no_wrap = self.id();
                try self.emit(&self.body, 174, &.{ self.bool_type, no_wrap, end, relative });
                const within = self.id();
                try self.emit(&self.body, 178, &.{ self.bool_type, within, end, length });
                const valid = try self.logicalAndValue(same_high, try self.logicalAndValue(no_wrap, within));
                const aligned = try self.addBits(try self.andBits(relative, 0xffff_fffc), try self.constant(.bits32, 16));
                const low = try self.loadBufferWord(.{ .binding = binding, .byte_offset = aligned }, 0);
                const high = try self.loadBufferWord(.{ .binding = binding, .byte_offset = aligned }, 1);
                const shift = try self.subwordShift(relative);
                const low_part = try self.shiftRightVariable(low, shift);
                const inverse = self.id();
                try self.emit(&self.body, 130, &.{ self.bits_type, inverse, try self.constant(.bits32, 32), shift });
                const high_part = self.id();
                try self.emit(&self.body, 196, &.{ self.bits_type, high_part, high, try self.andBits(inverse, 31) });
                const high_selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, high_selected, try self.isNonZero(shift), high_part, zero });
                const combined = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, combined, low_part, high_selected });
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, valid, combined, values[word] });
                values[word] = selected;
                const either = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, either, found, valid });
                found = either;
            }
            for ([_]?u32{ self.flat_apertures.shared, self.flat_apertures.private }, 0..) |aperture, space| {
                const high = aperture orelse continue;
                if (inst.memory_segment != 0) continue; // GLOBAL cannot address LDS or scratch.
                const access = if (space == 0) try self.workgroupAccess(address[0]) else try self.privateAccess(address[0]);
                const matches = self.id();
                try self.emit(&self.body, 170, &.{ self.bool_type, matches, address[1], try self.constant(.bits32, high) });
                const valid = try self.logicalAndValue(matches, access.in_range);
                const loaded = self.id();
                try self.emit(&self.body, 61, &.{ self.bits_type, loaded, access.pointer });
                const bounded = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, bounded, valid, loaded, zero });
                const selected = self.id();
                try self.emit(&self.body, 169, &.{ self.bits_type, selected, matches, bounded, values[word] });
                values[word] = selected;
                const either = self.id();
                try self.emit(&self.body, 166, &.{ self.bool_type, either, found, matches });
                found = either;
            }
            try self.recordFlatFault(inst, address, @intCast(word), found);
        }
        for (values[0..count], 0..) |value, word|
            try self.destination(try consecutiveRegister(inst.dst, @intCast(word)), .{ .id = value, .value_type = .bits32 });
    }

    fn bvhBinary(self: *Builder, op: u16, ty: u32, a: u32, b: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, op, &.{ ty, result, a, b });
        return result;
    }

    fn bvhSelect(self: *Builder, ty: u32, predicate: u32, yes: u32, no: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 169, &.{ ty, result, predicate, yes, no });
        return result;
    }

    /// Select a bounded snapshot once for all the words in a BVH node. The
    /// resulting descriptor is nonuniform: lanes may traverse different trees.
    fn bvhSnapshot(self: *Builder, address: [2]u32, size: u32) Error!BufferAddress {
        if (self.snapshot_lookup_helper and self.flat_memory_bindings.len >= 16) {
            const function = try self.ensureSnapshotLookupFunction();
            const result_type = try self.ensureVec4(.bits32);
            const result = self.id();
            try self.emit(&self.body, 57, &.{ result_type, result, function, address[0], address[1], size });
            var values: [3]u32 = undefined;
            for (&values, 0..) |*value, component| {
                value.* = self.id();
                try self.emit(&self.body, 81, &.{ self.bits_type, value.*, result, @intCast(component) });
            }
            self.uses_nonuniform_storage_buffers = true;
            try self.emit(&self.annotations, 71, &.{ values[0], 5300 });
            return .{
                .binding = .{ .resource_sgpr = 0, .descriptor_index = self.flat_memory_bindings[0].descriptor_index },
                .byte_offset = values[1],
                .descriptor_index = values[0],
                .descriptor_matches = try self.isNonZero(values[2]),
            };
        }
        return self.selectSnapshot(address, size, self.flat_memory_headers.items);
    }

    fn ensureSnapshotLookupFunction(self: *Builder) Error!u32 {
        if (self.snapshot_lookup_function != 0) return self.snapshot_lookup_function;
        const result_type = try self.ensureVec4(.bits32);
        const function_type = self.id();
        const function = self.id();
        try self.emit(&self.declarations, 33, &.{ function_type, result_type, self.bits_type, self.bits_type, self.bits_type });
        // Emit a separate function, without referring to any main-function
        // SSA IDs. Snapshot headers are immutable throughout the dispatch.
        const main_body = self.body;
        self.body = .empty;
        defer {
            self.body.deinit(self.allocator);
            self.body = main_body;
        }
        try self.emit(&self.body, 54, &.{ result_type, function, 2, function_type }); // DontInline
        var parameters: [3]u32 = undefined;
        for (&parameters) |*parameter| {
            parameter.* = self.id();
            try self.emit(&self.body, 55, &.{ self.bits_type, parameter.* });
        }
        try self.emit(&self.body, 248, &.{self.id()});
        var headers: std.ArrayList([3]u32) = .empty;
        defer headers.deinit(self.allocator);
        for (self.flat_memory_bindings) |region| {
            var header: [3]u32 = undefined;
            // Do not reuse scalar_memory_headers: their cached IDs belong to
            // main. Keep the same bounded load semantics for short buffers.
            const structure = self.id();
            const extent = self.id();
            try self.emit(&self.body, 65, &.{ self.storage_block_pointer_type, structure, self.storage_array, try self.constant(.bits32, region.descriptor_index) });
            try self.emit(&self.body, 68, &.{ self.bits_type, extent, structure, 0 });
            for (&header, [_]u32{ 0, 1, 3 }) |*value, word| {
                const in_range = try self.bvhBinary(176, self.bool_type, try self.constant(.bits32, word), extent);
                const safe_word = try self.bvhSelect(self.bits_type, in_range, try self.constant(.bits32, word), try self.constant(.bits32, 0));
                const pointer = self.id();
                const loaded = self.id();
                try self.emit(&self.body, 65, &.{ self.storage_word_pointer_type, pointer, self.storage_array, try self.constant(.bits32, region.descriptor_index), try self.constant(.bits32, 0), safe_word });
                try self.emit(&self.body, 61, &.{ self.bits_type, loaded, pointer });
                value.* = try self.bvhSelect(self.bits_type, in_range, loaded, try self.constant(.bits32, 0));
            }
            try headers.append(self.allocator, header);
        }
        const selected = try self.selectSnapshot(.{ parameters[0], parameters[1] }, parameters[2], headers.items);
        const result = self.id();
        const found = try self.bvhSelect(self.bits_type, selected.descriptor_matches.?, try self.constant(.bits32, 1), try self.constant(.bits32, 0));
        try self.emit(&self.body, 80, &.{ result_type, result, selected.descriptor_index.?, selected.byte_offset, found, try self.constant(.bits32, 0) });
        try self.emit(&self.body, 254, &.{result});
        try self.emit(&self.body, 56, &.{});
        try self.helper_functions.appendSlice(self.allocator, self.body.items);
        self.snapshot_lookup_function = function;
        return function;
    }

    fn selectSnapshot(self: *Builder, address: [2]u32, size: u32, headers: []const [3]u32) Error!BufferAddress {
        const zero = try self.constant(.bits32, 0);
        var slot = try self.constant(.bits32, self.flat_memory_bindings[0].descriptor_index);
        var offset = zero;
        var found = try self.constantBool(false);
        for (self.flat_memory_bindings, headers) |region, header| {
            const relative = try self.bvhBinary(130, self.bits_type, address[0], header[0]);
            const borrow = try self.bvhBinary(176, self.bool_type, address[0], header[0]);
            const high = try self.addBits(header[1], try self.bvhSelect(self.bits_type, borrow, try self.constant(.bits32, 1), zero));
            const same_high = try self.bvhBinary(170, self.bool_type, address[1], high);
            const end = try self.addBits(relative, size);
            const within = try self.bvhBinary(178, self.bool_type, end, header[2]);
            const no_wrap = try self.bvhBinary(174, self.bool_type, end, relative);
            const matches = try self.logicalAndValue(same_high, try self.logicalAndValue(within, no_wrap));
            slot = try self.bvhSelect(self.bits_type, matches, try self.constant(.bits32, region.descriptor_index), slot);
            offset = try self.bvhSelect(self.bits_type, matches, try self.addBits(relative, try self.constant(.bits32, 16)), offset);
            found = try self.bvhBinary(166, self.bool_type, found, matches);
        }
        self.uses_nonuniform_storage_buffers = true;
        try self.emit(&self.annotations, 71, &.{ slot, 5300 });
        return .{ .binding = .{ .resource_sgpr = 0, .descriptor_index = self.flat_memory_bindings[0].descriptor_index }, .byte_offset = offset, .descriptor_index = slot, .descriptor_matches = found };
    }

    fn bufferScalarOffset(self: *Builder, inst: instruction.Instruction) Error!u32 {
        if (inst.family == .smem) return self.source(inst.src2, .bits32);
        // Vertex fetch prologs compute byte offsets in VCC_LO/HI between
        // consecutive MUBUFs. Read those registers at the requesting instruction.
        return switch (inst.src2.kind) {
            .null,
            .m0,
            .exec_lo,
            .exec_hi,
            .ttmp,
            .flat_scratch_base_lo,
            .flat_scratch_base_hi,
            .shared_base,
            .shared_limit,
            .private_base,
            .private_limit,
            .lds_direct,
            .vcc_z,
            .exec_z,
            .scc,
            .pops_exiting_wave_id,
            => self.constant(.bits32, 0),
            else => self.source(inst.src2, .bits32),
        };
    }

    fn snapshotBufferLoadWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (self.flat_memory_bindings.len == 0 or inst.src1.kind != .sgpr or inst.memory_offset < 0 or count > 16)
            return Error.UnsupportedBufferAddressing;
        const zero = try self.constant(.bits32, 0);
        var descriptor: [4]u32 = @splat(zero);
        // SMEM consumes only BASE, STRIDE and NUM_RECORDS, including when a
        // runtime V# is resolved through the checked memory snapshots.
        for (descriptor[0..@as(usize, if (inst.family == .smem) 3 else 4)], 0..) |*word, component|
            word.* = try self.source(try consecutiveRegister(inst.src1, @intCast(component)), .bits32);
        const stride = try self.andBits(try self.shiftRightBits(descriptor[1], 16), 0x3fff);
        const size = try self.bvhSelect(self.bits_type, try self.isNonZero(stride), try self.multiplyBits(stride, descriptor[2]), descriptor[2]);
        var valid_format = try self.bvhBinary(170, self.bool_type, try self.multiplyHighUnsignedBits(stride, descriptor[2]), zero);
        if (inst.family != .smem) {
            valid_format = try self.logicalAndValue(valid_format, try self.bvhBinary(170, self.bool_type, try self.andBits(descriptor[1], 0x8000_0000), zero));
            valid_format = try self.logicalAndValue(valid_format, try self.bvhBinary(170, self.bool_type, try self.andBits(descriptor[3], 0xc080_0000), zero));
        }
        const index = if (inst.index_enable) try self.source(inst.src0, .bits32) else zero;
        var offset = try self.constant(.bits32, @intCast(inst.memory_offset));
        if (inst.offset_enable) offset = try self.addBits(offset, try self.source(if (inst.index_enable) try consecutiveRegister(inst.src0, 1) else inst.src0, .bits32));
        offset = try self.addBits(offset, try self.multiplyBits(index, stride));
        offset = try self.addBits(offset, try self.bufferScalarOffset(inst));
        if (inst.family == .smem) offset = try self.andBits(offset, 0xffff_fffc);
        const base = [2]u32{ descriptor[0], try self.andBits(descriptor[1], 0xffff) };
        var values: [16]u32 = undefined;
        for (0..count) |word| {
            const at = try self.addBits(offset, try self.constant(.bits32, @intCast(word * 4)));
            const end = try self.addBits(at, try self.constant(.bits32, 4));
            const in_range = try self.logicalAndValue(try self.bvhBinary(178, self.bool_type, end, size), try self.bvhBinary(174, self.bool_type, end, offset));
            const pointer = try self.addPointerOffset(base, at);
            const access = try self.bvhSnapshot(pointer, try self.constant(.bits32, 4));
            values[word] = try self.bvhSelect(self.bits_type, try self.logicalAndValue(valid_format, in_range), try self.loadBufferWord(access, 0), zero);
            const outside = self.id();
            try self.emit(&self.body, 168, &.{ self.bool_type, outside, in_range });
            try self.recordFlatFault(inst, pointer, @intCast(word), try self.logicalAndValue(valid_format, try self.bvhBinary(166, self.bool_type, outside, access.descriptor_matches.?)));
        }
        for (values[0..count], 0..) |value, word|
            try self.destination(try consecutiveRegister(inst.dst, @intCast(word)), .{ .id = value, .value_type = .bits32 });
    }

    fn bvhFloatWord(self: *Builder, address: BufferAddress, word: u32) Error!u32 {
        return self.convert(.{ .id = try self.loadBufferWord(address, word), .value_type = .bits32 }, .float32);
    }

    fn bvhCross(self: *Builder, a: [3]u32, b: [3]u32) Error![3]u32 {
        var result: [3]u32 = undefined;
        for (&result, 0..) |*value, axis| value.* = try self.bvhBinary(131, self.float_type, try self.floatMultiplyValue(a[(axis + 1) % 3], b[(axis + 2) % 3]), try self.floatMultiplyValue(a[(axis + 2) % 3], b[(axis + 1) % 3]));
        return result;
    }

    fn bvhDot(self: *Builder, a: [3]u32, b: [3]u32) Error!u32 {
        var result = try self.floatMultiplyValue(a[0], b[0]);
        for (1..3) |axis| result = try self.bvhBinary(129, self.float_type, result, try self.floatMultiplyValue(a[axis], b[axis]));
        return result;
    }

    // Intersection and barycentric restoration follow AMD GPURT's software
    // fallback. See docs/licenses/gpurt.txt for its MIT copyright/license.
    fn bvhTriangle(self: *Builder, address: BufferAddress, node_type: u32, origin: [3]u32, direction: [3]u32) Error![4]u32 {
        const zero = try self.constant(.float32, 0);
        const one = try self.constant(.float32, 0x3f80_0000);
        const inf = try self.constant(.float32, 0x7f80_0000);
        // Five vertices encode the four triangles of a GFX10 node. The first
        // two also match the two-triangle compression used by GPURT.
        const offsets = [3][4]u32{ .{ 0, 12, 24, 24 }, .{ 12, 36, 36, 48 }, .{ 24, 24, 48, 0 } };
        var vertices: [3][3]u32 = undefined;
        for (&vertices, offsets) |*vertex, choices| {
            var byte_offset = try self.constant(.bits32, choices[0]);
            for (1..4) |kind| byte_offset = try self.bvhSelect(self.bits_type, try self.bvhBinary(170, self.bool_type, node_type, try self.constant(.bits32, @intCast(kind))), try self.constant(.bits32, choices[kind]), byte_offset);
            var at = address;
            at.byte_offset = try self.addBits(address.byte_offset, byte_offset);
            for (vertex, 0..) |*value, axis| value.* = try self.bvhFloatWord(at, @intCast(axis));
        }
        var edge1: [3]u32 = undefined;
        var edge2: [3]u32 = undefined;
        var relative: [3]u32 = undefined;
        for (0..3) |axis| {
            edge1[axis] = try self.bvhBinary(131, self.float_type, vertices[1][axis], vertices[0][axis]);
            edge2[axis] = try self.bvhBinary(131, self.float_type, vertices[2][axis], vertices[0][axis]);
            relative[axis] = try self.bvhBinary(131, self.float_type, origin[axis], vertices[0][axis]);
        }
        const p = try self.bvhCross(direction, edge2);
        const q = try self.bvhCross(relative, edge1);
        const numerator = try self.bvhDot(edge2, q);
        const denominator = try self.bvhDot(p, edge1);
        const u_num = try self.bvhDot(relative, p);
        const v_num = try self.bvhDot(direction, q);
        const t = try self.bvhBinary(136, self.float_type, numerator, denominator);
        const u = try self.bvhBinary(136, self.float_type, u_num, denominator);
        const v = try self.bvhBinary(136, self.float_type, v_num, denominator);
        var hit = try self.floatCompareValue(190, t, zero);
        hit = try self.logicalAndValue(hit, try self.floatCompareValue(190, u, zero));
        hit = try self.logicalAndValue(hit, try self.floatCompareValue(190, v, zero));
        hit = try self.logicalAndValue(hit, try self.floatCompareValue(188, try self.bvhBinary(129, self.float_type, u, v), one));
        const barycentrics = [3]u32{ try self.bvhBinary(131, self.float_type, try self.bvhBinary(131, self.float_type, denominator, u_num), v_num), u_num, v_num };
        const triangle_id = try self.loadBufferWord(address, 15);
        const rotation = try self.shiftRightVariable(triangle_id, try self.multiplyBits(node_type, try self.constant(.bits32, 8)));
        var result = [4]u32{ try self.selectFloatValue(hit, numerator, inf), try self.selectFloatValue(hit, denominator, one), zero, zero };
        for (2..4) |component| {
            const source_index = try self.andBits(try self.shiftRightBits(rotation, @intCast((component - 2) * 2)), 3);
            var value = barycentrics[0];
            for (1..3) |source_index_value| value = try self.selectFloatValue(try self.bvhBinary(170, self.bool_type, source_index, try self.constant(.bits32, @intCast(source_index_value))), barycentrics[source_index_value], value);
            result[component] = value;
        }
        for (&result) |*value| value.* = try self.convert(.{ .id = value.*, .value_type = .float32 }, .bits32);
        return result;
    }

    fn bvhBoxes(self: *Builder, address: BufferAddress, half: u32, origin: [3]u32, inverse: [3]u32, extent: u32, grow: u32, sort: u32) Error![4]u32 {
        const zero = try self.constant(.float32, 0);
        const invalid = try self.constant(.bits32, 0xffff_ffff);
        const inf = try self.constant(.float32, 0x7f80_0000);
        const max_float = try self.constant(.float32, 0x7f7f_ffff);
        const min_float = try self.constant(.float32, 0xff7f_ffff);
        const expansion = try self.bvhBinary(129, self.float_type, try self.constant(.float32, 0x3f80_0000), try self.floatMultiplyValue(try self.unsignedBitsToFloat(grow), try self.constant(.float32, 0x3380_0000)));
        var children: [4]u32 = undefined;
        var distances: [4]u32 = undefined;
        for (0..4) |child| {
            var near = zero;
            var far = extent;
            var ordered_bounds = try self.constantBool(true);
            for (0..3) |axis| {
                var bounds: [2]u32 = undefined;
                for (&bounds, 0..) |*value, side| {
                    const component = side * 3 + axis;
                    const half_word: u32 = @intCast(4 + child * 3 + component / 2);
                    const full_word: u32 = @intCast(4 + child * 6 + component);
                    var at = address;
                    at.byte_offset = try self.addBits(address.byte_offset, try self.bvhSelect(self.bits_type, half, try self.constant(.bits32, half_word * 4), try self.constant(.bits32, full_word * 4)));
                    const raw = try self.loadBufferWord(at, 0);
                    value.* = try self.selectFloatValue(half, try self.unpackF16Low(try self.shiftRightBits(raw, @intCast((component % 2) * 16))), try self.convert(.{ .id = raw, .value_type = .bits32 }, .float32));
                }
                ordered_bounds = try self.logicalAndValue(ordered_bounds, try self.floatCompareValue(188, bounds[0], bounds[1]));
                // Clamp reciprocal infinities to avoid 0*infinity on an exact
                // box face, as the hardware's conservative slab test does.
                const inv = try self.glslBinaryValue(40, .float32, min_float, try self.glslBinaryValue(37, .float32, max_float, inverse[axis]));
                const a = try self.floatMultiplyValue(try self.bvhBinary(131, self.float_type, bounds[0], origin[axis]), inv);
                const b = try self.floatMultiplyValue(try self.bvhBinary(131, self.float_type, bounds[1], origin[axis]), inv);
                near = try self.glslBinaryValue(40, .float32, near, try self.glslBinaryValue(37, .float32, a, b));
                far = try self.glslBinaryValue(37, .float32, far, try self.glslBinaryValue(40, .float32, a, b));
            }
            const pointer = try self.loadBufferWord(address, @intCast(child));
            // Box traversal returns opaque child pointers, including the
            // application-handled node kinds 6/7. Only a direct intersection
            // request rejects a node kind it cannot intersect itself.
            const hit = try self.logicalAndValue(ordered_bounds, try self.floatCompareValue(188, near, try self.floatMultiplyValue(far, expansion)));
            children[child] = try self.bvhSelect(self.bits_type, hit, pointer, invalid);
            distances[child] = try self.selectFloatValue(hit, near, inf);
        }
        for ([_][2]usize{ .{ 0, 2 }, .{ 1, 3 }, .{ 0, 1 }, .{ 2, 3 }, .{ 1, 2 } }) |pair| {
            const a = pair[0];
            const b = pair[1];
            const swap = try self.logicalAndValue(sort, try self.floatCompareValue(184, distances[b], distances[a]));
            const old_child = children[a];
            const old_distance = distances[a];
            children[a] = try self.bvhSelect(self.bits_type, swap, children[b], old_child);
            distances[a] = try self.selectFloatValue(swap, distances[b], old_distance);
            children[b] = try self.bvhSelect(self.bits_type, swap, old_child, children[b]);
            distances[b] = try self.selectFloatValue(swap, old_distance, distances[b]);
        }
        return children;
    }

    fn intersectBvh(self: *Builder, inst: instruction.Instruction) Error!void {
        if (!self.bvh_intersection_mode1 or self.flat_memory_bindings.len == 0 or
            inst.src1.kind != .sgpr or inst.image_sample_flags.a16 or inst.image_address_components != 11 or
            !inst.image_r128 or inst.data_mask != 15) return Error.UnsupportedOpcode;
        var descriptor: [4]u32 = undefined;
        for (&descriptor, 0..) |*word, component| word.* = try self.source(try consecutiveRegister(inst.src1, @intCast(component)), .bits32);
        const node = try self.source(try imageAddressOperand(inst, 0), .bits32);
        const extent = try self.source(try imageAddressOperand(inst, 1), .float32);
        var origin: [3]u32 = undefined;
        var direction: [3]u32 = undefined;
        var inverse: [3]u32 = undefined;
        for (0..3) |axis| {
            origin[axis] = try self.source(try imageAddressOperand(inst, @intCast(2 + axis)), .float32);
            direction[axis] = try self.source(try imageAddressOperand(inst, @intCast(5 + axis)), .float32);
            inverse[axis] = try self.source(try imageAddressOperand(inst, @intCast(8 + axis)), .float32);
        }
        const kind = try self.andBits(node, 7);
        const box = try self.bvhBinary(174, self.bool_type, kind, try self.constant(.bits32, 4));
        const full_box = try self.bvhBinary(170, self.bool_type, kind, try self.constant(.bits32, 5));
        const known = try self.bvhBinary(178, self.bool_type, kind, try self.constant(.bits32, 5));
        const mode1 = try self.isNonZero(try self.andBits(descriptor[3], 1 << 24));
        const format_ok = try self.logicalAndValue(try self.bvhBinary(170, self.bool_type, try self.shiftRightBits(descriptor[3], 28), try self.constant(.bits32, 8)), try self.bvhBinary(166, self.bool_type, box, mode1));
        const node_index = try self.shiftRightBits(node, 3);
        // SIZE is the last 64-byte node index. FP32 boxes consume two
        // nodes, so equality is valid only for triangles and FP16 boxes.
        // Reject an out-of-bounds node before looking up its memory: it is
        // an ordinary hardware miss, not an unmapped guest-memory fault.
        const low_in_bounds = try self.bvhSelect(self.bool_type, full_box, try self.bvhBinary(176, self.bool_type, node_index, descriptor[2]), try self.bvhBinary(178, self.bool_type, node_index, descriptor[2]));
        const in_bounds = try self.bvhBinary(166, self.bool_type, try self.isNonZero(try self.andBits(descriptor[3], 0x3ff)), low_in_bounds);
        const base = [2]u32{
            try self.multiplyBits(descriptor[0], try self.constant(.bits32, 256)),
            try self.bvhBinary(197, self.bits_type, try self.multiplyBits(try self.andBits(descriptor[1], 255), try self.constant(.bits32, 256)), try self.shiftRightBits(descriptor[0], 24)),
        };
        const offset = try self.andBits(node, 0xffff_fff8);
        var address = try self.addPointerOffset(base, try self.multiplyBits(offset, try self.constant(.bits32, 8)));
        address[1] = try self.addBits(address[1], try self.shiftRightBits(offset, 29));
        const access = try self.bvhSnapshot(address, try self.bvhSelect(self.bits_type, full_box, try self.constant(.bits32, 112), try self.constant(.bits32, 64)));
        const needed = try self.logicalAndValue(known, in_bounds);
        const not_needed = self.id();
        try self.emit(&self.body, 168, &.{ self.bool_type, not_needed, needed });
        try self.recordFlatFault(inst, address, 0, try self.logicalAndValue(format_ok, try self.bvhBinary(166, self.bool_type, not_needed, access.descriptor_matches.?)));
        const valid = try self.logicalAndValue(format_ok, try self.logicalAndValue(needed, access.descriptor_matches.?));
        const entry = self.id();
        const active = self.id();
        const box_label = self.id();
        const triangle_label = self.id();
        const inner_merge = self.id();
        const merge = self.id();
        try self.emit(&self.body, 249, &.{entry});
        try self.emit(&self.body, 248, &.{entry});
        try self.emit(&self.body, 247, &.{ merge, 0 });
        try self.emit(&self.body, 250, &.{ valid, active, merge });
        try self.emit(&self.body, 248, &.{active});
        try self.emit(&self.body, 247, &.{ inner_merge, 0 });
        try self.emit(&self.body, 250, &.{ box, box_label, triangle_label });
        try self.emit(&self.body, 248, &.{box_label});
        const boxes = try self.bvhBoxes(access, try self.bvhBinary(170, self.bool_type, kind, try self.constant(.bits32, 4)), origin, inverse, extent, try self.andBits(try self.shiftRightBits(descriptor[1], 23), 255), try self.isNonZero(try self.andBits(descriptor[1], 0x8000_0000)));
        try self.emit(&self.body, 249, &.{inner_merge});
        try self.emit(&self.body, 248, &.{triangle_label});
        const triangle = try self.bvhTriangle(access, kind, origin, direction);
        try self.emit(&self.body, 249, &.{inner_merge});
        try self.emit(&self.body, 248, &.{inner_merge});
        var values: [4]u32 = undefined;
        for (&values, 0..) |*value, component| {
            value.* = self.id();
            try self.emit(&self.body, 245, &.{ self.bits_type, value.*, boxes[component], box_label, triangle[component], triangle_label });
        }
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
        var final_values: [4]u32 = undefined;
        for (&final_values, values) |*value, result| {
            value.* = self.id();
            try self.emit(&self.body, 245, &.{ self.bits_type, value.*, try self.constant(.bits32, 0xffff_ffff), entry, result, inner_merge });
        }
        for (final_values, 0..) |value, component|
            try self.destination(try consecutiveRegister(inst.dst, @intCast(component)), .{ .id = value, .value_type = .bits32 });
    }

    fn checkUnboundImage(self: *Builder, inst: instruction.Instruction, slot: u32, matched: ?u32, expected_sampler: ?[4]u32) Error!void {
        if (self.stage != .compute and self.stage != .fragment) return Error.InvalidStorageBinding;
        const zero = try self.constant(.bits32, 0);
        var nonzero = try self.constantBool(false);
        var first_words: [2]u32 = undefined;
        for (0..inst.imageResourceWords()) |word| {
            const value = try self.source(.{ .kind = .sgpr, .reg = inst.src1.reg + @as(u32, @intCast(word)) }, .bits32);
            if (word < 2) first_words[word] = value;
            const either = self.id();
            try self.emit(&self.body, 166, &.{ self.bool_type, either, nonzero, try self.isNonZero(value) });
            nonzero = either;
        }
        var supported = matched;
        if (expected_sampler) |words| {
            var equal = try self.constantBool(true);
            for (words, 0..) |word, index| {
                const actual = try self.source(.{ .kind = .sgpr, .reg = inst.src2.reg + @as(u32, @intCast(index)) }, .bits32);
                equal = try self.logicalAndValue(equal, try self.bvhBinary(170, self.bool_type, actual, try self.constant(.bits32, word)));
            }
            supported = try self.logicalAndValue(supported orelse try self.constantBool(false), equal);
        }
        if (supported) |known| {
            const missing = self.id();
            try self.emit(&self.body, 168, &.{ self.bool_type, missing, known });
            nonzero = try self.logicalAndValue(nonzero, missing);
        }
        const predicate = (try self.writePredicate(nonzero)).?;
        const taken = self.id();
        const merge = self.id();
        try self.emit(&self.body, 247, &.{ merge, 0 });
        try self.emit(&self.body, 250, &.{ predicate, taken, merge });
        try self.emit(&self.body, 248, &.{taken});
        const fault = BufferAddress{ .binding = .{ .resource_sgpr = 0, .descriptor_index = slot }, .byte_offset = zero };
        const previous = self.id();
        try self.emit(&self.body, 234, &.{ self.bits_type, previous, try self.bufferWordPointer(fault, 0), try self.constant(.bits32, 1), zero, try self.constant(.bits32, 1) });
        const first = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, first, previous, zero });
        const record = self.id();
        const record_merge = self.id();
        try self.emit(&self.body, 247, &.{ record_merge, 0 });
        try self.emit(&self.body, 250, &.{ first, record, record_merge });
        try self.emit(&self.body, 248, &.{record});
        const details = [_]u32{ try self.constant(.bits32, inst.pc), first_words[0], first_words[1] };
        for (details, 0..) |value, component| try self.emit(&self.body, 62, &.{ try self.bufferWordPointer(fault, 1 + @as(u32, @intCast(component))), value });
        try self.emit(&self.body, 249, &.{record_merge});
        try self.emit(&self.body, 248, &.{record_merge});
        try self.emit(&self.body, 249, &.{merge});
        try self.emit(&self.body, 248, &.{merge});
    }

    fn flatStoreWords(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        if (inst.memory_segment == 1) return self.scratchWords(inst, count, true);
        if (self.flat_memory_bindings.len != 0) return self.absoluteFlatStoreWords(inst, count);
        try self.bufferStoreWords(asBufferFromFlat(inst), count);
    }

    fn flatLoadSubword(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool) Error!void {
        if (self.flat_memory_bindings.len != 0) return Error.UnsupportedBufferAddressing;
        try self.bufferLoadSubword(asBufferFromFlat(inst), width, signed);
    }

    fn flatStoreSubword(self: *Builder, inst: instruction.Instruction, width: u8) Error!void {
        if (self.flat_memory_bindings.len != 0) return Error.UnsupportedBufferAddressing;
        try self.bufferStoreSubword(asBufferFromFlat(inst), width);
    }

    const BufferAtomicGuard = struct { taken: u32, skipped: u32, merge: u32 };

    fn beginBufferAtomic(self: *Builder, access: WordAccess) Error!BufferAtomicGuard {
        const predicate = (try self.writePredicate(access.in_range)) orelse try self.constantBool(true);
        const guard = BufferAtomicGuard{ .taken = self.id(), .skipped = self.id(), .merge = self.id() };
        try self.emit(&self.body, 247, &.{ guard.merge, 0 });
        try self.emit(&self.body, 250, &.{ predicate, guard.taken, guard.skipped });
        try self.emit(&self.body, 248, &.{guard.taken});
        return guard;
    }

    fn endBufferAtomic(self: *Builder, guard: BufferAtomicGuard, value: u32, predecessor: u32) Error!u32 {
        try self.emit(&self.body, 249, &.{guard.merge});
        try self.emit(&self.body, 248, &.{guard.skipped});
        try self.emit(&self.body, 249, &.{guard.merge});
        try self.emit(&self.body, 248, &.{guard.merge});
        const result = self.id();
        try self.emit(&self.body, 245, &.{ self.bits_type, result, value, predecessor, try self.constant(.bits32, 0), guard.skipped });
        return result;
    }

    fn bufferAtomic(self: *Builder, inst: instruction.Instruction, opcode: u16) Error!void {
        if (!try self.hasBufferStorage(inst)) {
            if (inst.globally_coherent) {
                try self.destination(inst.dst, .{
                    .id = try self.constant(.bits32, 0),
                    .value_type = .bits32,
                });
            }
            return;
        }
        const value = try self.source(inst.dst, .bits32);
        const access = try self.bufferWordAccess(try self.bufferAddress(inst), 0);
        // An inactive lane retains its old VGPR value. Executing its atomic
        // anyway adds that unrelated value to guest counters. The safe pointer
        // for an OOB access also requires a guard: it names word zero only to
        // keep the access chain valid, never to redirect an atomic there.
        const guard = try self.beginBufferAtomic(access);
        const result = self.id();
        const acquire_release = 0x48; // AcquireRelease | UniformMemory
        try self.emit(&self.body, opcode, &.{
            self.bits_type,
            result,
            access.pointer,
            try self.constant(.bits32, 1), // ScopeDevice
            try self.constant(.bits32, if (self.buffer_atomic_acq_rel) acquire_release else 0),
            value,
        });
        const previous = try self.endBufferAtomic(guard, result, guard.taken);
        if (inst.globally_coherent) {
            try self.destination(inst.dst, .{ .id = previous, .value_type = .bits32 });
        }
        if (!self.buffer_atomic_acq_rel) try self.emit(&self.body, 225, &.{
            try self.constant(.bits32, 1),
            try self.constant(.bits32, acquire_release),
        }); // OpMemoryBarrier
    }

    fn subwordShift(self: *Builder, byte_offset: u32) Error!u32 {
        const byte = try self.andBits(byte_offset, 3);
        const shift = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shift, byte, try self.constant(.bits32, 3) }); // OpShiftLeftLogical
        return shift;
    }

    fn loadBufferByte(self: *Builder, address: BufferAddress) Error!u32 {
        // Bounds apply to the containing aligned word. Using byte_offset + 3
        // rejected the last three valid bytes of every storage buffer.
        var aligned = address;
        aligned.byte_offset = try self.andBits(address.byte_offset, 0xffff_fffc);
        const word = try self.loadBufferWord(aligned, 0);
        const shifted = self.id();
        try self.emit(&self.body, 194, &.{ self.bits_type, shifted, word, try self.subwordShift(address.byte_offset) });
        return self.andBits(shifted, 0xff);
    }

    fn bufferAddressAdd(self: *Builder, address: BufferAddress, byte_offset: u32) Error!BufferAddress {
        if (byte_offset == 0) return address;
        return .{
            .binding = address.binding,
            .descriptor_index = address.descriptor_index,
            .descriptor_matches = address.descriptor_matches,
            .byte_offset = try self.addBits(
                address.byte_offset,
                try self.constant(.bits32, byte_offset),
            ),
        };
    }

    /// A formatted component may start at any byte and packed formats share a
    /// dword. Rebuild one little-endian word byte-by-byte so the generated
    /// access remains correct across host storage-buffer word boundaries.
    fn loadUnalignedBufferWord(self: *Builder, address: BufferAddress) Error!u32 {
        var result = try self.loadBufferByte(address);
        for (1..4) |byte_index| {
            const byte = try self.loadBufferByte(try self.bufferAddressAdd(address, @intCast(byte_index)));
            const shifted = self.id();
            try self.emit(&self.body, 196, &.{
                self.bits_type,
                shifted,
                byte,
                try self.constant(.bits32, @intCast(byte_index * 8)),
            }); // OpShiftLeftLogical
            const combined = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, combined, result, shifted }); // OpBitwiseOr
            result = combined;
        }
        return result;
    }

    fn signExtendBits(self: *Builder, raw: u32, width: u8) Error!u32 {
        if (width == 32) return raw;
        const amount: u32 = 32 - width;
        const left = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, left, raw, try self.constant(.bits32, amount) });
        const as_signed = try self.convert(.{ .id = left, .value_type = .bits32 }, .sint32);
        const extended = self.id();
        try self.emit(&self.body, 195, &.{ self.signed_type, extended, as_signed, try self.constant(.sint32, amount) });
        return self.convert(.{ .id = extended, .value_type = .sint32 }, .bits32);
    }

    fn unsignedBitsToFloat(self: *Builder, raw: u32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 112, &.{ self.float_type, result, raw }); // OpConvertUToF
        return result;
    }

    fn signedBitsToFloat(self: *Builder, raw: u32) Error!u32 {
        const signed = try self.convert(.{ .id = raw, .value_type = .bits32 }, .sint32);
        const result = self.id();
        try self.emit(&self.body, 111, &.{ self.float_type, result, signed }); // OpConvertSToF
        return result;
    }

    fn divideFloat(self: *Builder, numerator: u32, denominator: f32) Error!u32 {
        const result = self.id();
        try self.emit(&self.body, 136, &.{
            self.float_type,
            result,
            numerator,
            try self.constant(.float32, @bitCast(denominator)),
        }); // OpFDiv
        return result;
    }

    /// Decode the unsigned 10/11-bit floating components used by
    /// 10_11_11_FLOAT and 11_11_10_FLOAT. They have a five-bit exponent and no
    /// sign, with a six- or five-bit mantissa respectively.
    fn decodeUnsignedMiniFloat(self: *Builder, raw: u32, width: u8) Error!u32 {
        const mantissa_bits: u32 = width - 5;
        const mantissa_mask: u32 = (@as(u32, 1) << @intCast(mantissa_bits)) - 1;
        const mantissa = try self.andBits(raw, mantissa_mask);
        const exponent = try self.andBits(try self.shiftRightBits(raw, mantissa_bits), 0x1f);

        const biased = try self.addBits(exponent, try self.constant(.bits32, 112));
        const exponent_bits = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, exponent_bits, biased, try self.constant(.bits32, 23) });
        const fraction_bits = self.id();
        try self.emit(&self.body, 196, &.{
            self.bits_type,
            fraction_bits,
            mantissa,
            try self.constant(.bits32, 23 - mantissa_bits),
        });
        const normal = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, normal, exponent_bits, fraction_bits });

        const mantissa_float = try self.unsignedBitsToFloat(mantissa);
        const scale: f32 = if (mantissa_bits == 6) 1.0 / 1_048_576.0 else 1.0 / 524_288.0;
        const subnormal_float = self.id();
        try self.emit(&self.body, 133, &.{
            self.float_type,
            subnormal_float,
            mantissa_float,
            try self.constant(.float32, @bitCast(scale)),
        }); // OpFMul
        const subnormal = try self.convert(.{ .id = subnormal_float, .value_type = .float32 }, .bits32);
        const special = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, special, try self.constant(.bits32, 0x7f80_0000), fraction_bits });

        const exponent_is_zero = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, exponent_is_zero, exponent, try self.constant(.bits32, 0) });
        const finite = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, finite, exponent_is_zero, subnormal, normal });
        const exponent_is_special = self.id();
        try self.emit(&self.body, 170, &.{ self.bool_type, exponent_is_special, exponent, try self.constant(.bits32, 31) });
        const result = self.id();
        try self.emit(&self.body, 169, &.{ self.bits_type, result, exponent_is_special, special, finite });
        return result;
    }

    fn snormToFloat(self: *Builder, signed_bits: u32, signed_max: u32) Error!u32 {
        const normalized = try self.divideFloat(try self.signedBitsToFloat(signed_bits), @floatFromInt(signed_max));
        return self.glslBinaryValue(40, .float32, normalized, try self.constant(.float32, @bitCast(@as(f32, -1.0)))); // FMax
    }

    fn convertFormattedBufferComponent(
        self: *Builder,
        raw: u32,
        layout: BufferComponentLayout,
        format: BufferFormat,
    ) Error!u32 {
        const unsigned_max: u32 = if (layout.bit_count == 32)
            0xffff_ffff
        else
            (@as(u32, 1) << @intCast(layout.bit_count)) - 1;
        const signed_bits = try self.signExtendBits(raw, layout.bit_count);
        return switch (format.number) {
            0 => blk: { // UNORM
                const value = try self.divideFloat(
                    try self.unsignedBitsToFloat(raw),
                    @floatFromInt(unsigned_max),
                );
                break :blk try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
            },
            1 => blk: { // SNORM
                const clamped = try self.snormToFloat(signed_bits, unsigned_max >> 1);
                break :blk try self.convert(.{ .id = clamped, .value_type = .float32 }, .bits32);
            },
            2 => blk: { // USCALED
                const value = try self.unsignedBitsToFloat(raw);
                break :blk try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
            },
            3 => blk: { // SSCALED
                const value = try self.signedBitsToFloat(signed_bits);
                break :blk try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
            },
            4 => raw, // UINT
            5 => signed_bits, // SINT
            7 => blk: { // FLOAT
                if (format.data == 6 or format.data == 7) {
                    break :blk try self.decodeUnsignedMiniFloat(raw, layout.bit_count);
                }
                if (layout.bit_count == 16) {
                    const vector_type = try self.ensureFloatVec2();
                    const unpacked = self.id();
                    try self.emit(&self.body, 12, &.{
                        vector_type,
                        unpacked,
                        self.ensureGlslStd450(),
                        62, // UnpackHalf2x16
                        raw,
                    });
                    const value = self.id();
                    try self.emit(&self.body, 81, &.{ self.float_type, value, unpacked, 0 });
                    break :blk try self.convert(.{ .id = value, .value_type = .float32 }, .bits32);
                }
                break :blk raw;
            },
            else => raw,
        };
    }

    fn loadFormattedBufferComponent(
        self: *Builder,
        element_address: BufferAddress,
        layout: BufferComponentLayout,
        format: BufferFormat,
    ) Error!u32 {
        const component_address = try self.bufferAddressAdd(element_address, layout.byte_offset);
        var raw = try self.loadUnalignedBufferWord(component_address);
        if (layout.bit_offset != 0) raw = try self.shiftRightBits(raw, layout.bit_offset);
        if (layout.bit_count != 32) {
            const mask = (@as(u32, 1) << @intCast(layout.bit_count)) - 1;
            raw = try self.andBits(raw, mask);
        }
        return self.convertFormattedBufferComponent(raw, layout, format);
    }

    fn bufferLoadFormat(self: *Builder, inst: instruction.Instruction, count: u8) Error!void {
        return self.bufferLoadFormatImpl(inst, count, false);
    }

    fn bufferLoadFormatImpl(self: *Builder, inst: instruction.Instruction, count: u8, pack_output: bool) Error!void {
        if (!try self.hasBufferStorage(inst)) {
            const zero = try self.constant(.bits32, 0);
            for (0..(if (pack_output) (count + 1) / 2 else count)) |destination_index| {
                try self.destination(try consecutiveRegister(inst.dst, @intCast(destination_index)), .{
                    .id = zero,
                    .value_type = .bits32,
                });
            }
            return;
        }
        const binding = self.storageBinding(inst.src1.reg, inst.pc) orelse return Error.InvalidStorageBinding;
        const format = bufferInstructionFormat(inst, binding.unified_format) orelse {
            if (pack_output) return Error.UnsupportedBufferAddressing;
            try self.bufferLoadWords(inst, count);
            return;
        };
        // FORMAT=0 is invalid/null. Preserve the former raw-dword behaviour
        // for callers that have not captured descriptor format metadata yet.
        if (format.data == 0) {
            if (pack_output) return Error.UnsupportedBufferAddressing;
            try self.bufferLoadWords(inst, count);
            return;
        }

        const element_address = try self.bufferAddress(inst);
        const one_bits: u32 = if (format.number == 4 or format.number == 5)
            1
        else
            @bitCast(@as(f32, 1.0));
        var canonical: [4]u32 = undefined;
        for (&canonical, 0..) |*value, component| {
            value.* = if (bufferComponentLayout(format.data, @intCast(component))) |layout|
                try self.loadFormattedBufferComponent(element_address, layout, format)
            else
                try self.constant(.bits32, if (component == 3) one_bits else 0);
        }

        var selected: [4]u32 = undefined;
        for (0..count) |destination_index| {
            // Typed loads use identity component selection (X000/XY00/XYZ0/
            // XYZW), regardless of the resource's DST_SEL (ISA table 31).
            const selector = if (inst.family == .mtbuf) destination_index + 4 else binding.dst_select[destination_index];
            const value = switch (selector) {
                0 => try self.constant(.bits32, 0),
                1 => try self.constant(.bits32, one_bits),
                4...7 => canonical[selector - 4],
                else => try self.constant(.bits32, 0),
            };
            selected[destination_index] = value;
        }
        if (!pack_output) {
            for (selected[0..count], 0..) |value, destination_index| {
                try self.destination(try consecutiveRegister(inst.dst, @intCast(destination_index)), .{ .id = value, .value_type = .bits32 });
            }
            return;
        }
        for (0..(count + 1) / 2) |destination_index| {
            const component = destination_index * 2;
            const low = selected[component];
            const high = if (component + 1 < count) selected[component + 1] else try self.constant(.bits32, 0);
            const value = self.id();
            if (format.number == 4 or format.number == 5) {
                const low_half = try self.andBits(low, 0xffff);
                const high_half = self.id();
                try self.emit(&self.body, 196, &.{ self.bits_type, high_half, high, try self.constant(.bits32, 16) });
                try self.emit(&self.body, 197, &.{ self.bits_type, value, low_half, high_half });
            } else {
                const pair = self.id();
                try self.emit(&self.body, 80, &.{ try self.ensureFloatVec2(), pair, try self.convert(.{ .id = low, .value_type = .bits32 }, .float32), try self.convert(.{ .id = high, .value_type = .bits32 }, .float32) });
                try self.emit(&self.body, 12, &.{ self.bits_type, value, self.ensureGlslStd450(), 58, pair });
            }
            try self.destination(try consecutiveRegister(inst.dst, @intCast(destination_index)), .{ .id = value, .value_type = .bits32 });
        }
    }

    fn bufferLoadSubword(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool) Error!void {
        const result = try self.bufferLoadSubwordValue(inst, width, signed);
        try self.destination(inst.dst, .{ .id = result, .value_type = .bits32 });
    }

    fn bufferLoadD16(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool, high: bool) Error!void {
        // D16 loads can be the first definition of a VGPR. The untouched
        // half is undefined then; choose zero without rejecting the load.
        // Existing definitions, including mutable registers, remain intact.
        if (inst.dst.kind != .vgpr) return Error.UnsupportedDestination;
        const previous = try self.registerBits(registerIndex(inst.dst) orelse return Error.UnsupportedDestination, 0);
        const loaded = try self.bufferLoadSubwordValue(inst, width, signed);
        var inserted = try self.andBits(loaded, 0xffff);
        if (high) {
            const shifted = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted, inserted, try self.constant(.bits32, 16) });
            inserted = shifted;
        }
        const preserved = try self.andBits(previous, if (high) 0xffff else 0xffff_0000);
        const combined = self.id();
        try self.emit(&self.body, 197, &.{ self.bits_type, combined, preserved, inserted });
        try self.destination(inst.dst, .{ .id = combined, .value_type = .bits32 });
    }

    fn bufferLoadSubwordValue(self: *Builder, inst: instruction.Instruction, width: u8, signed: bool) Error!u32 {
        if (!try self.hasBufferStorage(inst)) {
            return self.constant(.bits32, 0);
        }
        const address = try self.bufferAddress(inst);
        var result = try self.loadBufferByte(address);
        if (width == 16) {
            const high_byte = try self.loadBufferByte(try self.bufferAddressDelta(inst, 1));
            const shifted_high = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, shifted_high, high_byte, try self.constant(.bits32, 8) });
            const combined = self.id();
            try self.emit(&self.body, 197, &.{ self.bits_type, combined, result, shifted_high }); // OpBitwiseOr
            result = combined;
        }
        if (signed) {
            const amount: u32 = 32 - width;
            const left = self.id();
            try self.emit(&self.body, 196, &.{ self.bits_type, left, result, try self.constant(.bits32, amount) });
            const as_signed = try self.convert(.{ .id = left, .value_type = .bits32 }, .sint32);
            const extended = self.id();
            try self.emit(&self.body, 195, &.{ self.signed_type, extended, as_signed, try self.constant(.sint32, amount) });
            result = try self.convert(.{ .id = extended, .value_type = .sint32 }, .bits32);
        }
        return result;
    }

    fn storeBufferByte(self: *Builder, address: BufferAddress, value: u32) Error!void {
        var aligned = address;
        aligned.byte_offset = try self.andBits(address.byte_offset, 0xffff_fffc);
        const access = try self.bufferWordAccess(aligned, 0);
        const pointer = access.pointer;
        const shift = try self.subwordShift(address.byte_offset);
        const shifted_mask = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, shifted_mask, try self.constant(.bits32, 0xff), shift });
        const inverse_mask = self.id();
        try self.emit(&self.body, 200, &.{ self.bits_type, inverse_mask, shifted_mask }); // OpNot
        const masked_value = try self.andBits(value, 0xff);
        const inserted = self.id();
        try self.emit(&self.body, 196, &.{ self.bits_type, inserted, masked_value, shift });
        const predicate = try self.writePredicate(access.in_range);
        const merge = self.id();
        if (predicate) |enabled| {
            const taken = self.id();
            try self.emit(&self.body, 247, &.{ merge, 0 });
            try self.emit(&self.body, 250, &.{ enabled, taken, merge });
            try self.emit(&self.body, 248, &.{taken});
        }
        // Independent lanes can update different bytes of the same word.
        // Atomic masks preserve their bytes; an ordinary load/store loses
        // concurrent updates to the neighbouring halfword.
        const scope = try self.constant(.bits32, 1);
        const semantics = try self.constant(.bits32, 0);
        try self.emit(&self.body, 240, &.{ self.bits_type, self.id(), pointer, scope, semantics, inverse_mask });
        try self.emit(&self.body, 241, &.{ self.bits_type, self.id(), pointer, scope, semantics, inserted });
        if (address.binding.write_extent_descriptor) |descriptor| {
            const counter = self.id();
            try self.emit(&self.body, 65, &.{ self.storage_word_pointer_type, counter, self.storage_array, try self.constant(.bits32, descriptor), try self.constant(.bits32, 0), try self.constant(.bits32, 0) });
            // Count the byte actually written, inside the same bounds/EXEC
            // guard as the atomic update. Neighbouring bytes remain CPU-owned.
            const end = try self.addBits(address.byte_offset, try self.constant(.bits32, 1));
            try self.emit(&self.body, 239, &.{ self.bits_type, self.id(), counter, scope, semantics, end });
        }
        if (predicate != null) {
            try self.emit(&self.body, 249, &.{merge});
            try self.emit(&self.body, 248, &.{merge});
        }
    }

    fn bufferStoreSubword(self: *Builder, inst: instruction.Instruction, width: u8) Error!void {
        if (!try self.hasBufferStorage(inst)) return;
        const raw_value = try self.source(inst.dst, .bits32);
        const value = if (inst.opcode == .buffer_store_short_d16_hi or inst.opcode == .buffer_store_byte_d16_hi)
            try self.shiftRightBits(raw_value, 16)
        else
            raw_value;
        try self.storeBufferByte(try self.bufferAddress(inst), value);
        if (width == 16) {
            try self.storeBufferByte(
                try self.bufferAddressDelta(inst, 1),
                try self.shiftRightBits(value, 8),
            );
        }
    }

    fn lowerSpecializedScalarDestination(self: *Builder, inst: instruction.Instruction) Error!bool {
        if (inst.pc >= self.specialized_scalar_prefix_end or
            inst.family != .smem)
        {
            return false;
        }

        // A mapped pointer load may visit several table entries in a loop.
        // Its runtime address must win over a scalar evaluator's snapshot.
        for (self.scalar_memory_bindings) |binding| {
            if (binding.instruction_pc == inst.pc and
                binding.resource_sgpr == registerIndex(inst.src0)) return false;
        }

        // Live V# contents win unless the backend proved an immutable entry
        // read and supplies every word through the draw's scalar upload.
        const bound_buffer = switch (inst.opcode) {
            .s_buffer_load_dword,
            .s_buffer_load_dwordx2,
            .s_buffer_load_dwordx4,
            .s_buffer_load_dwordx8,
            .s_buffer_load_dwordx16,
            => self.storage_array != 0 and inst.src0.kind == .sgpr and
                self.storageBinding(inst.src0.reg, inst.pc) != null,
            else => false,
        };

        // Multi-dword SMEM writes may only be replaced when every destination
        // word was recovered from this exact instruction. A final register
        // snapshot is not sufficient: Unity NGG prologs repeatedly reuse the
        // same SGPR window for unrelated descriptors and matrices.
        const word_count: usize = @max(inst.data_words, 1);
        const first = registerIndex(inst.dst) orelse return false;
        if (first + word_count > 128) return false;
        var values: [16]u32 = @splat(0);
        var specialization_indices: [16]usize = @splat(0);
        if (word_count > values.len) return false;
        for (0..word_count) |word_index| {
            const register: u32 = @intCast(first + word_index);
            var found = false;
            for (self.scalar_specializations, 0..) |scalar, specialization_index| {
                if (scalar.producer_pc == inst.pc and scalar.register == register) {
                    if (bound_buffer and !scalar.entry_buffer_snapshot) return false;
                    values[word_index] = scalar.value;
                    specialization_indices[word_index] = specialization_index;
                    found = true;
                    break;
                }
            }
            if (!found) return false;
        }
        for (0..word_count) |word_index| {
            try self.destination(try consecutiveRegister(inst.dst, @intCast(word_index)), .{
                .id = if (self.dynamic_scalar_binding != null)
                    try self.dynamicScalar(specialization_indices[word_index])
                else
                    try self.constant(.bits32, values[word_index]),
                .value_type = .bits32,
            });
        }
        return true;
    }

    /// Takes a write to the execution mask, and says whether it did.
    ///
    /// Only the plain move is taken. The read-modify-write forms that fold a
    /// comparison into the mask carry a scalar result as well, and answering
    /// half of one would leave the shader believing a value it never received.
    fn lowerExecutionMask(self: *Builder, inst: instruction.Instruction) Error!bool {
        if (inst.dst.kind != .exec_lo) return false;
        // CMPX is remapped to the matching V_CMP before this runs, so the
        // comparison lowering writes EXEC as a 0/~0 per-invocation predicate.
        // Other ALU writes to EXEC fall through and refresh the mask in
        // `destination`.
        if (inst.family == .vopc or inst.family == .vop3) return false;
        if (inst.opcode != .s_mov_b64) return false;
        if (self.wave64_workgroup) {
            try self.destinationPair(inst.dst, try self.sourcePair(inst.src0));
            return true;
        }

        // Pixel prologs may restore EXEC from a hardware-provided SGPR pair
        // which is not part of USER_DATA. Vulkan has already selected the live
        // fragment invocations, so an unavailable snapshot means "keep the
        // current host mask", not "reject the shader". Known compute masks
        // still take the exact lowering below for guarded buffer accesses.
        if (inst.src0.kind == .sgpr) {
            const low_index = registerIndex(inst.src0) orelse return true;
            if (low_index + 1 >= self.registers.len or
                (self.mutable_register_pointers[low_index] == 0 and
                    self.registers[low_index].id == 0) or
                (self.mutable_register_pointers[low_index + 1] == 0 and
                    self.registers[low_index + 1].id == 0))
            {
                return true;
            }
        }

        const low = try self.source(inst.src0, .bits32);
        // The mask is one sixty-four bit value. Held in scalar registers it
        // occupies a pair, so the second half is the register after the first —
        // the consecutive-register helper nearby is for vector registers and
        // would refuse this, which is a different thing from the pair being
        // wrong. Written from a constant instead, the second half is the first
        // one's sign, which is what shifting it right by thirty-one produces.
        const high = if (inst.src0.kind == .sgpr) blk: {
            var high_operand = inst.src0;
            high_operand.reg += 1;
            break :blk try self.source(high_operand, .bits32);
        } else blk: {
            const extended = self.id();
            try self.emit(&self.body, 195, &.{ // OpShiftRightArithmetic
                self.bits_type,
                extended,
                low,
                try self.constant(.bits32, 31),
            });
            break :blk extended;
        };
        self.exec_mask = .{ low, high };
        // V_CMP is evaluated by each host invocation and therefore carries a
        // boolean lane predicate in VCC, even when scalar mask instructions
        // combine it before the move. Treating MOV EXEC,VCC as a physical
        // wave mask indexed that boolean a second time and made divergent
        // compute loops non-convergent.
        self.exec_mask_is_lane_predicate = inst.src0.kind == .vcc_lo;
        self.exec_mask_lane_predicate_condition = 0;
        self.lane_predicate_mask = null;
        self.lane_predicate = 0;
        try self.destinationPair(inst.dst, .{ low, high });
        return true;
    }

    fn nonExecCompareOpcode(opcode: isa.Opcode) ?isa.Opcode {
        return switch (opcode) {
            .v_cmpx_lt_i16 => .v_cmp_lt_i16,
            .v_cmpx_ge_i16 => .v_cmp_ge_i16,
            .v_cmpx_class_f32 => .v_cmp_class_f32,
            .v_cmpx_f_f32 => .v_cmp_f_f32,
            .v_cmpx_lt_f32 => .v_cmp_lt_f32,
            .v_cmpx_eq_f32 => .v_cmp_eq_f32,
            .v_cmpx_le_f32 => .v_cmp_le_f32,
            .v_cmpx_gt_f32 => .v_cmp_gt_f32,
            .v_cmpx_lg_f32 => .v_cmp_lg_f32,
            .v_cmpx_ge_f32 => .v_cmp_ge_f32,
            .v_cmpx_o_f32 => .v_cmp_o_f32,
            .v_cmpx_u_f32 => .v_cmp_u_f32,
            .v_cmpx_nge_f32 => .v_cmp_nge_f32,
            .v_cmpx_nlg_f32 => .v_cmp_nlg_f32,
            .v_cmpx_ngt_f32 => .v_cmp_ngt_f32,
            .v_cmpx_nle_f32 => .v_cmp_nle_f32,
            .v_cmpx_neq_f32 => .v_cmp_neq_f32,
            .v_cmpx_nlt_f32 => .v_cmp_nlt_f32,
            .v_cmpx_tru_f32 => .v_cmp_tru_f32,
            .v_cmpx_lt_i32 => .v_cmp_lt_i32,
            .v_cmpx_eq_i32 => .v_cmp_eq_i32,
            .v_cmpx_le_i32 => .v_cmp_le_i32,
            .v_cmpx_gt_i32 => .v_cmp_gt_i32,
            .v_cmpx_ne_i32 => .v_cmp_ne_i32,
            .v_cmpx_ge_i32 => .v_cmp_ge_i32,
            .v_cmpx_lt_u32 => .v_cmp_lt_u32,
            .v_cmpx_eq_u32 => .v_cmp_eq_u32,
            .v_cmpx_le_u32 => .v_cmp_le_u32,
            .v_cmpx_gt_u32 => .v_cmp_gt_u32,
            .v_cmpx_ne_u32 => .v_cmp_ne_u32,
            .v_cmpx_ge_u32 => .v_cmp_ge_u32,
            .v_cmpx_lt_u16 => .v_cmp_lt_u16,
            .v_cmpx_eq_u16 => .v_cmp_eq_u16,
            .v_cmpx_le_u16 => .v_cmp_le_u16,
            .v_cmpx_gt_u16 => .v_cmp_gt_u16,
            .v_cmpx_ne_u16 => .v_cmp_ne_u16,
            .v_cmpx_ge_u16 => .v_cmp_ge_u16,
            .v_cmpx_lt_f16 => .v_cmp_lt_f16,
            .v_cmpx_eq_f16 => .v_cmp_eq_f16,
            .v_cmpx_le_f16 => .v_cmp_le_f16,
            .v_cmpx_gt_f16 => .v_cmp_gt_f16,
            .v_cmpx_ge_f16 => .v_cmp_ge_f16,
            .v_cmpx_nle_f16 => .v_cmp_nle_f16,
            .v_cmpx_neq_f16 => .v_cmp_neq_f16,
            .v_cmpx_nlt_f16 => .v_cmp_ge_f16,
            .v_cmpx_ne_i64, .v_cmpx_ne_u64 => .v_cmp_ne_u64,
            .v_cmpx_gt_u64 => .v_cmp_gt_u64,
            else => null,
        };
    }

    fn snapshot(self: *const Builder) State {
        return .{
            .registers = self.registers,
            .scc = self.scc,
            .arithmetic_carry = self.arithmetic_carry,
            .exec_mask = self.exec_mask,
            .exec_mask_is_lane_predicate = self.exec_mask_is_lane_predicate,
            .valid = true,
        };
    }

    fn restore(self: *Builder, state: State) void {
        self.registers = state.registers;
        self.scc = state.scc;
        self.arithmetic_carry = state.arithmetic_carry;
        self.exec_mask = state.exec_mask;
        self.exec_mask_is_lane_predicate = state.exec_mask_is_lane_predicate;
        self.exec_mask_lane_predicate_condition = 0;
        self.lane_predicate_mask = null;
        self.lane_predicate = 0;
    }

    /// A runtime table can contain views from several Vulkan descriptor banks.
    /// Sample each bank with an exact T# match, then combine the zero-masked
    /// results. Keeping these operations outside conditional control flow also
    /// preserves implicit derivatives in fragment quads.
    fn lowerMixedSampledImages(self: *Builder, inst: instruction.Instruction) Error!bool {
        if (self.sampled_dimension_override != null or inst.src1.kind != .sgpr or inst.src2.kind != .sgpr) return false;
        switch (inst.opcode) {
            .image_sample, .image_gather4, .image_load, .image_load_mip, .image_get_resinfo, .image_get_lod => {},
            else => return false,
        }
        const first = self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc) orelse return false;
        if (first.candidate_words == null) return false;
        var dimensions: [4]?SampledImageDimension = @splat(null);
        var dimension_count: usize = 0;
        for (self.sampled_bindings) |binding| {
            if (binding.resource_sgpr != first.resource_sgpr or binding.sampler_sgpr != first.sampler_sgpr or
                binding.instruction_pc != first.instruction_pc) continue;
            const index = sampledImageDimensionIndex(binding.dimension);
            if (dimensions[index] == null) dimension_count += 1;
            dimensions[index] = binding.dimension;
        }
        if (dimension_count < 2) return false;
        if (inst.dst.kind != .vgpr) return Error.InvalidStorageBinding;
        const count: u32 = if (inst.opcode == .image_gather4 and !inst.image_packed) 4 else @popCount(inst.data_mask);
        var original: [4]u32 = undefined;
        var combined: [4]u32 = @splat(try self.constant(.bits32, 0));
        for (0..count) |component|
            original[component] = try self.source(try consecutiveRegister(inst.dst, @intCast(component)), .bits32);
        defer self.sampled_dimension_override = null;
        self.sampled_check_match = null;
        defer self.sampled_check_match = null;
        for (dimensions) |maybe_dimension| {
            const dimension = maybe_dimension orelse continue;
            // MIMG destinations may overlap its coordinate VGPRs. Restore
            // those words before evaluating the next candidate view kind.
            self.sampled_result_predicate = null;
            for (0..count) |component| try self.destination(
                try consecutiveRegister(inst.dst, @intCast(component)),
                .{ .id = original[component], .value_type = .bits32 },
            );
            self.sampled_dimension_override = dimension;
            try self.lower(inst);
            for (0..count) |component| {
                const value = try self.source(try consecutiveRegister(inst.dst, @intCast(component)), .bits32);
                const merged = self.id();
                try self.emit(&self.body, 197, &.{ self.bits_type, merged, combined[component], value });
                combined[component] = merged;
            }
        }
        self.sampled_result_predicate = null;
        if (first.check_unmatched) try self.checkUnboundImage(inst, first.unbound_fault_descriptor orelse return Error.InvalidStorageBinding, self.sampled_check_match orelse return Error.InvalidStorageBinding, first.expected_sampler_words);
        for (0..count) |component| try self.destination(
            try consecutiveRegister(inst.dst, @intCast(component)),
            .{ .id = combined[component], .value_type = .bits32 },
        );
        return true;
    }

    fn lower(self: *Builder, source_inst: instruction.Instruction) Error!void {
        self.unobserved_vector_destination = if (std.sort.binarySearch(u32, self.unobserved_vector_pcs, source_inst.pc, struct {
            fn order(key: u32, value: u32) std.math.Order {
                return std.math.order(key, value);
            }
        }.order) != null) source_inst.dst.reg else null;
        defer self.unobserved_vector_destination = null;
        if (source_inst.family == .ds) try self.snapshotNggLdsWrites(source_inst.pc);
        for (self.fragment_min_pcs) |reduction| {
            if (reduction.start_pc != source_inst.pc) continue;
            // Reduce the original inputs: a shuffle from an inactive fragment
            // invocation can be undefined even within a host subgroup. Keep
            // the guest row/prefix values intact for subsequent VGPR uses.
            const value = try self.source(source_inst.src1, .bits32);
            const minimum = self.id();
            try self.emit(&self.body, 354, &.{ self.bits_type, minimum, try self.constant(.bits32, 3), 0, value });
            try self.fragment_min_values.put(self.allocator, reduction.start_pc, minimum);
        }
        if (self.synchronize_wave64_lds and source_inst.family == .ds and !source_inst.gds) {
            switch (source_inst.opcode) {
                .ds_swizzle_b32, .ds_append, .ds_consume, .ds_permute_b32, .ds_bpermute_b32 => {},
                else => try self.controlBarrier(),
            }
        }
        self.dpp_write_predicate = null;
        defer self.dpp_write_predicate = null;
        self.sampled_result_predicate = null;
        defer self.sampled_result_predicate = null;
        if (try self.lowerMixedSampledImages(source_inst)) return;
        var inst = source_inst;
        if (nonExecCompareOpcode(inst.opcode)) |opcode| inst.opcode = opcode;
        if (try self.lowerExecutionMask(inst)) return;
        if (try self.lowerSpecializedScalarDestination(inst)) return;
        switch (inst.opcode) {
            .image_sample, .image_gather4, .image_load, .image_load_mip, .image_get_resinfo, .image_get_lod => {
                if (inst.src1.kind == .sgpr and inst.src2.kind == .sgpr) {
                    if (self.sampledImageBinding(inst.src1.reg, inst.src2.reg, inst.pc)) |binding| {
                        if (binding.unbound) {
                            if (binding.check_unmatched and binding.unbound_fault_descriptor == null) return Error.InvalidStorageBinding;
                            if (binding.unbound_fault_descriptor) |slot| try self.checkUnboundImage(inst, slot, null, binding.expected_sampler_words);
                            const count: u32 = if (inst.opcode == .image_gather4 and !inst.image_packed) 4 else @popCount(inst.data_mask);
                            for (0..count) |component| try self.destination(
                                try consecutiveRegister(inst.dst, @intCast(component)),
                                .{ .id = try self.constant(.bits32, 0), .value_type = .bits32 },
                            );
                            return;
                        }
                    }
                }
            },
            else => {},
        }
        switch (inst.opcode) {
            // Host scheduling handles wave priority and memory clauses. The
            // memory instructions following S_CLAUSE still lower individually.
            .s_setprio, .s_clause => {},
            .s_nop,
            .s_waitcnt,
            .s_waitcnt_depctr,
            .s_inst_prefetch,
            .s_sendmsg,
            .s_trap,
            .s_sleep,
            .s_ttrace_data,
            .s_setreg_b32,
            .s_cbranch_cdbgsys,
            .s_cbranch_cdbguser,
            .s_cbranch_cdbgsys_or_user,
            .s_cbranch_cdbgsys_and_user,
            .v_nop,
            .s_endpgm,
            .s_code_end,
            .s_wqm_b64,
            => {},
            .s_wqm_b32 => try self.wholeQuadMode32(inst),
            .s_quadmask_b64 => try self.wholeQuadMask64(inst),
            .s_barrier => try self.controlBarrier(),
            // Branches are handled by structured CF or skipped in the linear fallback.
            .s_branch, .s_cbranch_scc0, .s_cbranch_scc1, .s_cbranch_vccz, .s_cbranch_vccnz, .s_cbranch_execz, .s_cbranch_execnz => {},
            .s_setpc_b64 => try self.exportNggLdsRecord(),
            .s_mov_b32, .s_movk_i32 => try self.unary(inst, 83, .bits32), // OpCopyObject
            // V_MOV's ABS/NEG modifiers operate on the floating-point sign
            // bit, including the SDWA form used to flip clip-space Y. Integer
            // negation of the payload turns 1.0 into -4.0 and -3.0 into 1.5.
            .v_mov_b32 => try self.unary(inst, 83, if (inst.src0.absolute or inst.src0.negate or inst.dst.omod != 0 or inst.dst.clamp) .float32 else .bits32),
            .v_readfirstlane_b32 => try self.readFirstLane(inst),
            .v_readlane_b32 => try self.readLane(inst),
            .v_writelane_b32 => try self.writeLane(inst),
            .v_permlane16_b32 => try self.permlane(inst, false),
            .v_permlanex16_b32 => try self.permlane(inst, true),
            .v_movreld_b32, .v_movrels_b32, .v_movrelsd_b32, .v_movrelsd_2_b32 => try self.relativeVectorMove(inst),
            .s_mov_b64 => try self.mov64(inst),
            .s_getpc_b64, .s_call_b64, .s_swappc_b64 => try self.getPcFallback(inst),
            .s_not_b64 => try self.not64(inst),
            .s_and_b64,
            .s_or_b64,
            .s_xor_b64,
            .s_andn2_b64,
            .s_orn2_b64,
            .s_nand_b64,
            .s_nor_b64,
            .s_xnor_b64,
            => try self.bitwise64(inst, inst.opcode),
            .s_cselect_b32 => try self.cselect32(inst),
            .s_cselect_b64 => try self.cselect64(inst),
            .s_and_saveexec_b64 => try self.saveExec(inst, .and_mask),
            .s_and_saveexec_b32 => try self.saveExec32(inst, .and_mask),
            .s_orn2_saveexec_b64 => try self.saveExec(inst, .or_not),
            .s_orn2_saveexec_b32 => try self.saveExec32(inst, .or_not),
            .s_andn1_saveexec_b64 => try self.saveExec(inst, .not_and),
            .s_andn1_saveexec_b32 => try self.saveExec32(inst, .not_and),
            .v_cndmask_b32 => try self.cndmask(inst),
            .v_interp_p1_f32, .v_interp_p2_f32, .v_interp_mov_f32 => try self.interpolateParameter(inst),
            .v_cvt_f32_i32 => try self.integerToFloat(inst, true),
            .v_cvt_f32_u32 => try self.integerToFloat(inst, false),
            .v_cvt_i32_f32 => try self.floatToInteger(inst, true),
            .v_cvt_u32_f32 => try self.floatToInteger(inst, false),
            .v_cvt_flr_i32_f32 => try self.floatFloorToSignedInteger(inst),
            .v_cvt_f32_ubyte0 => try self.unsignedByteToFloat(inst, 0),
            .v_cvt_f32_ubyte1 => try self.unsignedByteToFloat(inst, 1),
            .v_cvt_f32_ubyte2 => try self.unsignedByteToFloat(inst, 2),
            .v_cvt_f32_ubyte3 => try self.unsignedByteToFloat(inst, 3),
            .v_cvt_off_f32_i4 => try self.i4ToOffsetFloat(inst),
            // Pack two f32 → two f16 in one dword (Unity PS export path).
            .v_cvt_pkrtz_f16_f32, .v_pack_b32_f16 => try self.packHalf2x16(inst),
            .v_cvt_pk_u16_u32 => try self.packConvert(inst, .u16),
            .v_cvt_pk_i16_i32 => try self.packConvert(inst, .i16),
            .v_cvt_pknorm_u16_f32 => try self.packConvert(inst, .unorm),
            .v_cvt_pknorm_i16_f32 => try self.packConvert(inst, .snorm),
            .v_cvt_pk_u8_f32 => try self.packU8Float(inst),
            .v_cvt_f16_u16 => try self.convertHalfInteger(inst, true, false),
            .v_cvt_f16_i16 => try self.convertHalfInteger(inst, true, true),
            .v_cvt_u16_f16 => try self.convertHalfInteger(inst, false, false),
            .v_cvt_i16_f16 => try self.convertHalfInteger(inst, false, true),
            .v_cvt_f64_i32 => try self.signedIntegerToFloat64(inst),
            .v_cvt_f32_f64 => try self.float64ToFloat32(inst),
            .v_cvt_rpi_i32_f32 => try self.roundToSigned(inst),
            .v_frexp_mant_f32 => try self.frexpMantissa(inst),
            .v_frexp_exp_i32_f32 => try self.frexpExponent(inst),
            .s_add_u32 => try self.scalarAddUnsigned(inst, false),
            .s_addc_u32 => try self.scalarAddUnsigned(inst, true),
            .s_sub_u32 => try self.scalarSubUnsigned(inst, false),
            .s_subb_u32 => try self.scalarSubUnsigned(inst, true),
            .v_addc_u32 => try self.vectorAddCarry(inst),
            .v_subrev_co_ci_u32 => try self.vectorSubBorrow(inst),
            .s_add_i32, .v_add_nc_u32 => try self.binary(inst, 128, .bits32, false), // OpIAdd
            .v_lshl_add_u32 => try self.shiftLeftAdd(inst),
            // dst = (src0 + src1) << (src2 & 31)
            .v_add_lshl_u32 => try self.addShiftLeft(inst),
            .s_lshl1_add_u32 => try self.fixedShiftLeftAdd(inst, 1),
            .s_lshl2_add_u32 => try self.fixedShiftLeftAdd(inst, 2),
            .s_lshl3_add_u32 => try self.fixedShiftLeftAdd(inst, 3),
            .s_lshl4_add_u32 => try self.fixedShiftLeftAdd(inst, 4),
            // Bitfield mask: dst = (((1 << (src0 & 31)) - 1) << (src1 & 31)).
            .s_bfm_b32, .v_bfm_b32 => try self.bitfieldMask(inst),
            // Scalar BFE packs offset/width in src1; vector BFE uses src1/src2.
            .s_bfe_u32 => try self.scalarBitfieldExtract(inst),
            .v_bfe_u32 => try self.bitfieldExtract(inst, false),
            .v_bfe_i32 => try self.bitfieldExtract(inst, true),
            .s_bfe_u64 => try self.scalarBitfieldExtract64(inst),
            .s_bfm_b64 => try self.bitfieldMask64(inst),
            .s_lshl_b64 => try self.shiftLeft64(inst),
            .s_lshr_b64 => try self.shiftRight64(inst),
            // Ternary packing helpers used heavily by Unity compute kernels.
            .v_and_or_b32 => try self.andOr(inst),
            .v_bfi_b32 => try self.bitfieldInsert(inst),
            .v_or3_b32 => try self.ternaryBits(inst, 197, 197), // (a|b)|c
            .v_xor3_b32 => try self.ternaryBits(inst, 198, 198), // (a^b)^c
            .v_xad_u32 => try self.ternaryBits(inst, 198, 128), // (a^b)+c
            .v_add3_u32 => try self.ternaryBits(inst, 128, 128), // (a+b)+c
            .v_sad_u32 => try self.sadUnsigned(inst),
            .v_lshl_or_b32 => try self.shiftLeftOr(inst),
            .s_sub_i32, .v_sub_nc_u32 => try self.binary(inst, 130, .bits32, false), // OpISub
            .v_subrev_nc_u32 => try self.binary(inst, 130, .bits32, true),
            .v_add_f32 => try self.binary(inst, 129, .float32, false), // OpFAdd
            .v_sub_f32 => try self.binary(inst, 131, .float32, false), // OpFSub
            .v_subrev_f32 => try self.binary(inst, 131, .float32, true),
            .v_mul_f32 => try self.binary(inst, 133, .float32, false), // OpFMul
            .v_mul_legacy_f32 => try self.multiplyLegacyFloat(inst),
            .v_mul_f64 => try self.multiplyFloat64(inst),
            .v_mul_i32_i24 => try self.multiply24(inst, true),
            .v_mul_u32_u24 => try self.multiply24(inst, false),
            .v_mad_f32, .v_madmk_f32, .v_madak_f32 => try self.madFloat(inst),
            .v_mad_i32_i24 => try self.mad24(inst, true),
            .v_mad_u32_u24 => try self.mad24(inst, false),
            .v_mad_u64_u32 => try self.madU64U32(inst),
            .v_fma_f32, .v_mad_mixlo_f16, .v_mad_mixhi_f16 => try self.fmaFloat(inst),
            .v_fma_f64 => try self.fmaFloat64(inst),
            .v_fma_f16 => try self.fmaF16(inst),
            .v_dot2c_f32_f16 => try self.dot2PackedF16(inst),
            .v_cubeid_f32, .v_cubesc_f32, .v_cubetc_f32, .v_cubema_f32 => try self.cubeFloat(inst),
            .v_mac_f32 => try self.macFloat(inst),
            .v_min_f32 => try self.glslBinary(inst, 37, .float32), // FMin
            .s_min_u32 => try self.scalarMinMax(inst, 38, .bits32, 176), // UMin, OpULessThan
            .s_min_i32 => try self.scalarMinMax(inst, 39, .sint32, 177), // SMin, OpSLessThan
            .s_max_u32 => try self.scalarMinMax(inst, 41, .bits32, 172), // UMax, OpUGreaterThan
            .s_max_i32 => try self.scalarMinMax(inst, 42, .sint32, 173), // SMax, OpSGreaterThan
            .v_min_u32 => try self.glslBinary(inst, 38, .bits32), // UMin
            .v_min_i32 => try self.glslBinary(inst, 39, .sint32), // SMin
            .v_max_f32 => try self.glslBinary(inst, 40, .float32), // FMax
            .v_max_u32 => try self.glslBinary(inst, 41, .bits32), // UMax
            .v_max_i32 => try self.glslBinary(inst, 42, .sint32), // SMax
            .v_min3_f32, .v_max3_f32, .v_med3_f32 => try self.minMax3Float(inst, inst.opcode),
            .v_min3_i32, .v_min3_u32, .v_max3_i32, .v_max3_u32, .v_med3_i32, .v_med3_u32, .v_med3_i16 => try self.minMax3Integer(inst, inst.opcode),
            .v_min3_f16, .v_max3_f16, .v_med3_f16 => try self.minMax3F16(inst),
            .v_rcp_f32, .v_rcp_iflag_f32 => try self.reciprocalFloat(inst),
            .v_add_f16 => try self.binaryF16(inst, 129, false),
            .v_sub_f16 => try self.binaryF16(inst, 131, false),
            .v_subrev_f16 => try self.binaryF16(inst, 131, true),
            .v_mul_f16 => try self.binaryF16(inst, 133, false),
            .v_max_f16 => try self.glslBinaryF16(inst, 40),
            .v_min_f16 => try self.glslBinaryF16(inst, 37),
            .v_pk_add_f16 => try self.packedBinaryF16(inst, 129),
            .v_pk_mul_f16 => try self.packedBinaryF16(inst, 133),
            .v_pk_fma_f16 => try self.packedFmaF16(inst),
            .v_pk_min_f16 => try self.packedGlslF16(inst, 37),
            .v_pk_max_f16 => try self.packedGlslF16(inst, 40),
            .v_pk_fmac_f16 => try self.packedFmacF16(inst),
            .v_pk_add_i16 => try self.packedIntegerBinary(inst, 128, true, false),
            .v_pk_sub_i16 => try self.packedIntegerBinary(inst, 130, true, false),
            .v_pk_add_u16 => try self.packedIntegerBinary(inst, 128, false, false),
            .v_pk_sub_u16 => try self.packedIntegerBinary(inst, 130, false, false),
            .v_pk_mul_lo_u16 => try self.packedIntegerBinary(inst, 132, false, false),
            .v_pk_lshlrev_b16 => try self.packedIntegerBinary(inst, 196, false, true),
            .v_pk_lshrrev_b16 => try self.packedIntegerBinary(inst, 194, false, true),
            .v_pk_ashrrev_i16 => try self.packedIntegerBinary(inst, 195, true, true),
            .v_pk_max_i16 => try self.packedIntegerGlsl(inst, 42, true),
            .v_pk_min_i16 => try self.packedIntegerGlsl(inst, 39, true),
            .v_pk_max_u16 => try self.packedIntegerGlsl(inst, 41, false),
            .v_pk_min_u16 => try self.packedIntegerGlsl(inst, 38, false),
            .v_pk_mad_i16 => try self.packedIntegerMad(inst, true),
            .v_pk_mad_u16 => try self.packedIntegerMad(inst, false),
            .v_fmac_f16 => try self.fmacF16(inst),
            .v_fmamk_f16, .v_fmaak_f16 => try self.fmaF16(inst),
            .v_rcp_f16 => try self.reciprocalF16(inst),
            .v_rsq_f16 => try self.unaryF16(inst, 32),
            .v_sqrt_f16 => try self.unaryF16(inst, 31),
            .v_log_f16 => try self.unaryF16(inst, 30),
            .v_exp_f16 => try self.unaryF16(inst, 29),
            .v_floor_f16 => try self.unaryF16(inst, 8),
            .v_ceil_f16 => try self.unaryF16(inst, 9),
            .v_trunc_f16 => try self.unaryF16(inst, 3),
            .v_rndne_f16 => try self.unaryF16(inst, 2),
            .v_add_nc_u16 => try self.integer16Binary(inst, 128, false, false),
            .v_sub_nc_u16 => try self.integer16Binary(inst, 130, false, false),
            .v_add_nc_i16 => try self.integer16Binary(inst, 128, true, false),
            .v_sub_nc_i16 => try self.integer16Binary(inst, 130, true, false),
            .v_lshlrev_b16 => try self.integer16Binary(inst, 196, false, true),
            .v_lshrrev_b16 => try self.integer16Binary(inst, 194, false, true),
            .v_ashrrev_i16 => try self.integer16Binary(inst, 195, true, true),
            .v_max_u16 => try self.integer16Glsl(inst, 41, false),
            .v_max_i16 => try self.integer16Glsl(inst, 42, true),
            .v_min_u16 => try self.integer16Glsl(inst, 38, false),
            .v_min_i16 => try self.integer16Glsl(inst, 39, true),
            .v_lshlrev_b64 => try self.shiftLeft64Vector(inst),
            .v_lshrrev_b64 => try self.shift64(inst, false),
            .v_cvt_f32_f16 => try self.convertF16ToF32(inst),
            .v_cvt_f16_f32 => try self.convertF32ToF16(inst),
            .v_ffbh_u32 => try self.findFirstBit(inst, true),
            .v_ffbh_i32 => try self.findFirstBit(inst, true),
            .v_ffbl_b32 => try self.findFirstBit(inst, false),
            .s_ff1_i32_b32 => try self.findFirstBit(inst, false),
            .s_ff1_i32_b64 => try self.findFirstBit64(inst, false),
            .s_flbit_i32_b32 => try self.findFirstBit(inst, true),
            .s_flbit_i32_b64 => try self.findFirstBit64(inst, true),
            .s_bcnt1_i32_b32 => try self.scalarPopCount(inst),
            .s_bcnt1_i32_b64 => try self.scalarPopCount64(inst),
            .s_bitset0_b32 => try self.bitSet(inst, false),
            .s_bitset0_b64 => try self.bitSet64(inst, false),
            .s_bitset1_b32 => try self.bitSet(inst, true),
            .s_bitreplicate_b64_b32 => try self.bitReplicate(inst),
            .s_cmp_eq_u64 => try self.scalarCompare64(inst, true),
            .s_cmp_lg_u64 => try self.scalarCompare64(inst, false),
            .v_bcnt_u32_b32 => try self.popCountAdd(inst),
            .v_mbcnt_lo_u32_b32 => try self.maskedBitCount(inst, false),
            .v_mbcnt_hi_u32_b32 => try self.maskedBitCount(inst, true),
            .v_alignbit_b32 => try self.alignBit(inst, false),
            .v_alignbyte_b32 => try self.alignBit(inst, true),
            .v_xnor_b32 => try self.xnor32(inst),
            .v_mul_lo_i32 => try self.binary(inst, 132, .bits32, false),
            .v_add_co_u32 => try self.vectorCarryOut(inst, false, false),
            .v_sub_co_u32 => try self.vectorCarryOut(inst, true, false),
            .v_subrev_co_u32 => try self.vectorCarryOut(inst, true, true),
            .v_ldexp_f32 => try self.ldexpFloat(inst),
            .v_rndne_f32 => try self.glslFloatUnary(inst, 2), // RoundEven
            .v_trunc_f32 => try self.glslFloatUnary(inst, 3),
            .v_floor_f32 => try self.glslFloatUnary(inst, 8),
            .v_ceil_f32 => try self.glslFloatUnary(inst, 9),
            .v_fract_f32 => try self.glslFloatUnary(inst, 10),
            .v_sin_f32 => try self.trigonometric(inst, false),
            .v_cos_f32 => try self.trigonometric(inst, true),
            .v_exp_f32 => try self.glslFloatUnary(inst, 29), // Exp2
            .v_log_f32 => try self.glslFloatUnary(inst, 30), // Log2
            .v_sqrt_f32 => try self.glslFloatUnary(inst, 31),
            .v_rsq_f32 => try self.glslFloatUnary(inst, 32), // InverseSqrt
            .v_rsq_f64 => try self.inverseSqrtFloat64(inst),
            .s_lshr_b32, .v_lshr_b32 => try self.binary(inst, 194, .bits32, false), // OpShiftRightLogical
            .v_lshrrev_b32 => try self.binary(inst, 194, .bits32, true),
            .s_ashr_i32, .v_ashr_i32 => try self.binary(inst, 195, .sint32, false), // OpShiftRightArithmetic
            .v_ashrrev_i32 => try self.binary(inst, 195, .sint32, true),
            .s_lshl_b32, .v_lshl_b32 => try self.binary(inst, 196, .bits32, false), // OpShiftLeftLogical
            .v_lshlrev_b32 => try self.binary(inst, 196, .bits32, true),
            .s_mul_i32, .v_mul_lo_u32 => try self.binary(inst, 132, .bits32, false), // OpIMul
            .s_mul_hi_u32, .v_mul_hi_u32 => try self.multiplyHighUnsigned(inst),
            .v_mul_hi_i32 => try self.multiplyHighSigned(inst),
            .v_and_b32 => try self.binary(inst, 199, .bits32, false),
            .v_or_b32 => try self.binary(inst, 197, .bits32, false),
            .v_xor_b32 => try self.binary(inst, 198, .bits32, false),
            .s_and_b32, .s_or_b32, .s_xor_b32, .s_andn2_b32, .s_orn2_b32, .s_nand_b32, .s_nor_b32, .s_xnor_b32 => try self.bitwise32(inst, inst.opcode),
            .s_pack_ll_b32_b16 => try self.packHalves(inst, false, false),
            .s_pack_lh_b32_b16 => try self.packHalves(inst, false, true),
            .s_pack_hh_b32_b16 => try self.packHalves(inst, true, true),
            .s_abs_i32 => try self.absSigned(inst),
            .s_bfe_i32 => try self.scalarBitfieldExtractSigned(inst),
            .s_mulk_i32 => try self.binary(inst, 132, .bits32, false),
            .s_not_b32 => try self.not32(inst),
            .v_not_b32 => try self.unary(inst, 200, .bits32), // OpNot
            .s_brev_b32, .v_bfrev_b32 => try self.unary(inst, 204, .bits32), // OpBitReverse
            .s_cmp_eq_i32, .s_cmp_eq_u32 => try self.comparison(inst, 170, .bits32), // OpIEqual
            .s_cmp_lg_i32, .s_cmp_lg_u32 => try self.comparison(inst, 171, .bits32), // OpINotEqual
            .s_cmp_gt_i32 => try self.comparison(inst, 173, .sint32),
            .s_cmp_ge_i32 => try self.comparison(inst, 175, .sint32),
            .s_cmp_lt_i32 => try self.comparison(inst, 177, .sint32),
            .s_cmp_le_i32 => try self.comparison(inst, 179, .sint32),
            .s_cmp_gt_u32 => try self.comparison(inst, 172, .bits32),
            .s_cmp_ge_u32 => try self.comparison(inst, 174, .bits32),
            .s_cmp_lt_u32 => try self.comparison(inst, 176, .bits32),
            .s_cmp_le_u32 => try self.comparison(inst, 178, .bits32),
            .s_bitcmp0_b32 => try self.scalarBitCompare(inst, false),
            .s_bitcmp1_b32 => try self.scalarBitCompare(inst, true),
            .v_cmp_f_f32 => try self.vectorConstantComparison(inst, false),
            .v_cmp_lt_f32 => try self.vectorComparison(inst, 184, .float32), // OpFOrdLessThan
            .v_cmp_eq_f32 => try self.vectorComparison(inst, 180, .float32), // OpFOrdEqual
            .v_cmp_le_f32 => try self.vectorComparison(inst, 188, .float32), // OpFOrdLessThanEqual
            .v_cmp_gt_f32 => try self.vectorComparison(inst, 186, .float32), // OpFOrdGreaterThan
            .v_cmp_lg_f32 => try self.vectorComparison(inst, 182, .float32), // OpFOrdNotEqual
            .v_cmp_ge_f32 => try self.vectorComparison(inst, 190, .float32), // OpFOrdGreaterThanEqual
            .v_cmp_o_f32 => try self.vectorOrderedComparison(inst, false),
            .v_cmp_u_f32 => try self.vectorOrderedComparison(inst, true),
            .v_cmp_nge_f32 => try self.vectorComparison(inst, 185, .float32), // OpFUnordLessThan
            .v_cmp_nlg_f32 => try self.vectorComparison(inst, 181, .float32), // OpFUnordEqual
            .v_cmp_ngt_f32 => try self.vectorComparison(inst, 189, .float32), // OpFUnordLessThanEqual
            .v_cmp_nle_f32 => try self.vectorComparison(inst, 187, .float32), // OpFUnordGreaterThan
            .v_cmp_neq_f32 => try self.vectorComparison(inst, 183, .float32), // OpFUnordNotEqual
            .v_cmp_nlt_f32 => try self.vectorComparison(inst, 191, .float32), // OpFUnordGreaterThanEqual
            .v_cmp_tru_f32 => try self.vectorConstantComparison(inst, true),
            .v_cmp_lt_i32 => try self.vectorComparison(inst, 177, .sint32),
            .v_cmp_eq_i32 => try self.vectorComparison(inst, 170, .sint32),
            .v_cmp_le_i32 => try self.vectorComparison(inst, 179, .sint32),
            .v_cmp_gt_i32 => try self.vectorComparison(inst, 173, .sint32),
            .v_cmp_ne_i32 => try self.vectorComparison(inst, 171, .sint32),
            .v_cmp_ge_i32 => try self.vectorComparison(inst, 175, .sint32),
            .v_cmp_lt_u32 => try self.vectorComparison(inst, 176, .bits32),
            .v_cmp_eq_u32 => try self.vectorComparison(inst, 170, .bits32),
            .v_cmp_le_u32 => try self.vectorComparison(inst, 178, .bits32),
            .v_cmp_gt_u32 => try self.vectorComparison(inst, 172, .bits32),
            .v_cmp_ne_u32 => try self.vectorComparison(inst, 171, .bits32),
            .v_cmp_ge_u32 => try self.vectorComparison(inst, 174, .bits32),
            .v_cmp_f_i32, .v_cmp_f_u32 => try self.vectorConstantComparison(inst, false),
            .v_cmp_t_i32, .v_cmp_t_u32 => try self.vectorConstantComparison(inst, true),
            .v_cmp_lt_f16 => try self.vectorComparisonF16(inst, 184),
            .v_cmp_eq_f16 => try self.vectorComparisonF16(inst, 180),
            .v_cmp_le_f16 => try self.vectorComparisonF16(inst, 188),
            .v_cmp_gt_f16 => try self.vectorComparisonF16(inst, 186),
            .v_cmp_lg_f16 => try self.vectorComparisonF16(inst, 182),
            .v_cmp_ge_f16 => try self.vectorComparisonF16(inst, 190),
            .v_cmp_nle_f16 => try self.vectorComparisonF16(inst, 187),
            .v_cmp_neq_f16 => try self.vectorComparisonF16(inst, 183),
            .v_cmp_lt_i16 => try self.vectorComparisonI16(inst, 177, true),
            .v_cmp_eq_i16 => try self.vectorComparisonI16(inst, 170, true),
            .v_cmp_le_i16 => try self.vectorComparisonI16(inst, 179, true),
            .v_cmp_gt_i16 => try self.vectorComparisonI16(inst, 173, true),
            .v_cmp_ne_i16 => try self.vectorComparisonI16(inst, 171, true),
            .v_cmp_ge_i16 => try self.vectorComparisonI16(inst, 175, true),
            .v_cmp_lt_u16 => try self.vectorComparisonI16(inst, 176, false),
            .v_cmp_eq_u16 => try self.vectorComparisonI16(inst, 170, false),
            .v_cmp_le_u16 => try self.vectorComparisonI16(inst, 178, false),
            .v_cmp_gt_u16 => try self.vectorComparisonI16(inst, 172, false),
            .v_cmp_ne_u16 => try self.vectorComparisonI16(inst, 171, false),
            .v_cmp_ge_u16 => try self.vectorComparisonI16(inst, 174, false),
            .v_cmp_class_f32 => try self.vectorCompareClassF32(inst),
            .v_cmp_eq_i64, .v_cmp_eq_u64 => try self.vectorComparison64(inst, .eq),
            .v_cmp_ne_u64 => try self.vectorComparison64(inst, .ne),
            .v_cmp_gt_u64 => try self.vectorComparison64(inst, .gt_u),
            .buffer_load_ubyte => try self.bufferLoadSubword(inst, 8, false),
            .buffer_load_sbyte => try self.bufferLoadSubword(inst, 8, true),
            .buffer_load_ushort => try self.bufferLoadSubword(inst, 16, false),
            .buffer_load_sshort => try self.bufferLoadSubword(inst, 16, true),
            .buffer_load_ubyte_d16 => try self.bufferLoadD16(inst, 8, false, false),
            .buffer_load_ubyte_d16_hi => try self.bufferLoadD16(inst, 8, false, true),
            .buffer_load_sbyte_d16 => try self.bufferLoadD16(inst, 8, true, false),
            .buffer_load_sbyte_d16_hi => try self.bufferLoadD16(inst, 8, true, true),
            .buffer_load_short_d16 => try self.bufferLoadD16(inst, 16, false, false),
            .buffer_load_short_d16_hi => try self.bufferLoadD16(inst, 16, false, true),
            .buffer_load_dword,
            => try self.bufferLoadWords(inst, 1),
            .buffer_load_dwordx2,
            => try self.bufferLoadWords(inst, 2),
            .buffer_load_dwordx3,
            => try self.bufferLoadWords(inst, 3),
            .buffer_load_dwordx4,
            => try self.bufferLoadWords(inst, 4),
            .buffer_load_format_x,
            .tbuffer_load_format_x,
            => try self.bufferLoadFormat(inst, 1),
            .buffer_load_format_xy,
            .tbuffer_load_format_xy,
            => try self.bufferLoadFormat(inst, 2),
            .buffer_load_format_xyz,
            .tbuffer_load_format_xyz,
            => try self.bufferLoadFormat(inst, 3),
            .buffer_load_format_xyzw,
            .tbuffer_load_format_xyzw,
            => try self.bufferLoadFormat(inst, 4),
            .buffer_load_format_d16_x => try self.bufferLoadFormatImpl(inst, 1, true),
            .buffer_load_format_d16_xy => try self.bufferLoadFormatImpl(inst, 2, true),
            .buffer_load_format_d16_xyz => try self.bufferLoadFormatImpl(inst, 3, true),
            .buffer_load_format_d16_xyzw => try self.bufferLoadFormatImpl(inst, 4, true),
            .s_buffer_load_dword => try self.scalarBufferLoadWords(inst, 1),
            .s_buffer_load_dwordx2 => try self.scalarBufferLoadWords(inst, 2),
            .s_buffer_load_dwordx4 => try self.scalarBufferLoadWords(inst, 4),
            .s_buffer_load_dwordx8 => try self.scalarBufferLoadWords(inst, 8),
            .s_buffer_load_dwordx16 => try self.scalarBufferLoadWords(inst, 16),
            .s_load_dword, .s_load_dwordx2, .s_load_dwordx4, .s_load_dwordx8, .s_load_dwordx16 => try self.scalarPointerLoadWords(inst),
            .buffer_store_byte, .buffer_store_byte_d16_hi => try self.bufferStoreSubword(inst, 8),
            .buffer_store_short, .buffer_store_short_d16_hi => try self.bufferStoreSubword(inst, 16),
            .buffer_store_format_d16_x => try self.bufferStoreFormatD16(inst, 1),
            .buffer_store_format_d16_hi_x => try self.bufferStoreFormatD16(inst, 1),
            .buffer_store_format_d16_xy => try self.bufferStoreFormatD16(inst, 2),
            .buffer_store_format_d16_xyz => try self.bufferStoreFormatD16(inst, 3),
            .buffer_store_format_d16_xyzw => try self.bufferStoreFormatD16(inst, 4),
            .buffer_store_dword => try self.bufferStoreWords(inst, 1),
            .buffer_store_format_x,
            .tbuffer_store_format_x,
            => try self.bufferStoreFormat(inst, 1),
            .buffer_store_dwordx2 => try self.bufferStoreWords(inst, 2),
            .buffer_store_format_xy,
            .tbuffer_store_format_xy,
            => try self.bufferStoreFormat(inst, 2),
            .buffer_store_dwordx3 => try self.bufferStoreWords(inst, 3),
            .buffer_store_format_xyz,
            .tbuffer_store_format_xyz,
            => try self.bufferStoreFormat(inst, 3),
            .buffer_store_dwordx4 => try self.bufferStoreWords(inst, 4),
            .buffer_store_format_xyzw,
            .tbuffer_store_format_xyzw,
            => try self.bufferStoreFormat(inst, 4),
            .buffer_atomic_swap => try self.bufferAtomic(inst, 229), // OpAtomicExchange
            .buffer_atomic_add => try self.bufferAtomic(inst, 234), // OpAtomicIAdd
            .buffer_atomic_sub => try self.bufferAtomic(inst, 235), // OpAtomicISub
            .buffer_atomic_smin => try self.bufferAtomic(inst, 236), // OpAtomicSMin
            .buffer_atomic_umin => try self.bufferAtomic(inst, 237), // OpAtomicUMin
            .buffer_atomic_smax => try self.bufferAtomic(inst, 238), // OpAtomicSMax
            .buffer_atomic_umax => try self.bufferAtomic(inst, 239), // OpAtomicUMax
            .buffer_atomic_and => try self.bufferAtomic(inst, 240), // OpAtomicAnd
            .buffer_atomic_or => try self.bufferAtomic(inst, 241), // OpAtomicOr
            .buffer_atomic_xor => try self.bufferAtomic(inst, 242), // OpAtomicXor
            .buffer_atomic_fmin => try self.bufferAtomicFloat(inst, true),
            .buffer_atomic_fmax => try self.bufferAtomicFloat(inst, false),
            .ds_write_b32 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 1),
            .ds_write2_b32 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWritePair(inst),
            .ds_write_b64 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 2),
            .ds_write_b96 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 3),
            .ds_write_b128 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 4),
            .ds_read_b32 => try self.dsReadWords(inst, 1),
            .ds_read2_b32 => try self.dsReadPair(inst),
            .ds_read_b64 => try self.dsReadWords(inst, 2),
            .ds_read_b96 => try self.dsReadWords(inst, 3),
            .ds_read_b128 => try self.dsReadWords(inst, 4),
            .ds_read_ubyte => try self.dsReadSubword(inst, 8, false),
            .ds_read_sbyte => try self.dsReadSubword(inst, 8, true),
            .ds_read_ushort => try self.dsReadSubword(inst, 16, false),
            .ds_read_sshort => try self.dsReadSubword(inst, 16, true),
            .ds_write_addtid_b32 => try self.dsWriteAddtid(inst),
            .ds_read_addtid_b32 => try self.dsReadAddtid(inst),
            .ds_append => try self.dsAppendConsume(inst, true),
            .ds_add_u32, .ds_add_rtn_u32 => try self.dsAtomic(inst, 234),
            .ds_sub_u32, .ds_sub_rtn_u32 => try self.dsAtomic(inst, 235),
            .ds_min_i32, .ds_min_rtn_i32 => try self.dsAtomic(inst, 236),
            .ds_min_u32, .ds_min_rtn_u32 => try self.dsAtomic(inst, 237),
            .ds_max_i32, .ds_max_rtn_i32 => try self.dsAtomic(inst, 238),
            .ds_max_u32, .ds_max_rtn_u32 => try self.dsAtomic(inst, 239),
            .ds_and_b32, .ds_and_rtn_b32 => try self.dsAtomic(inst, 240),
            .ds_or_b32, .ds_or_rtn_b32 => try self.dsAtomic(inst, 241),
            .ds_or_b64 => try self.dsAtomicOr64(inst),
            .ds_add_u64 => try self.dsAtomicAdd64(inst),
            .ds_xor_b32, .ds_xor_rtn_b32 => try self.dsAtomic(inst, 242),
            .ds_write2st64_b32 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWritePair(inst),
            .ds_read2st64_b32 => try self.dsReadPair(inst),
            .ds_consume => try self.dsAppendConsume(inst, false),
            .ds_ordered_count => try self.dsOrderedCount(inst),
            .ds_inc_u32, .ds_inc_rtn_u32, .ds_dec_u32, .ds_dec_rtn_u32, .ds_mskor_b32 => try self.dsAtomicUpdate(inst),
            .ds_write_b8_d16_hi => try self.dsWriteD16Hi(inst, 8),
            .ds_write_b16_d16_hi => try self.dsWriteD16Hi(inst, 16),
            .ds_read_u16_d16_hi => try self.dsReadU16D16Hi(inst),
            .ds_permute_b32 => try self.dsPermute(inst, false),
            .ds_bpermute_b32 => try self.dsPermute(inst, true),
            .flat_load_ubyte => try self.flatLoadSubword(inst, 8, false),
            .flat_load_sbyte => try self.flatLoadSubword(inst, 8, true),
            .flat_load_ushort => try self.flatLoadSubword(inst, 16, false),
            .flat_load_sshort => try self.flatLoadSubword(inst, 16, true),
            .flat_load_dword => try self.flatLoadWords(inst, 1),
            .flat_load_dwordx2 => try self.flatLoadWords(inst, 2),
            .flat_load_dwordx3 => try self.flatLoadWords(inst, 3),
            .flat_load_dwordx4 => try self.flatLoadWords(inst, 4),
            .flat_store_byte => try self.flatStoreSubword(inst, 8),
            .flat_store_short => try self.flatStoreSubword(inst, 16),
            .flat_store_dword => try self.flatStoreWords(inst, 1),
            .flat_store_dwordx2 => try self.flatStoreWords(inst, 2),
            .flat_store_dwordx3 => try self.flatStoreWords(inst, 3),
            .flat_store_dwordx4 => try self.flatStoreWords(inst, 4),
            .image_bvh_intersect_ray => try self.intersectBvh(inst),
            .image_load, .image_load_mip => try self.imageLoad(inst),
            .image_store, .image_store_mip => try self.imageStore(inst),
            .image_atomic_add => try self.imageAtomic(inst, 234),
            .image_atomic_umin => try self.imageAtomic(inst, 237),
            .image_atomic_umax => try self.imageAtomic(inst, 239),
            .image_atomic_and => try self.imageAtomic(inst, 240),
            .image_atomic_or => try self.imageAtomic(inst, 241),
            .image_atomic_xor => try self.imageAtomic(inst, 242),
            .image_atomic_fmax => try self.imageAtomicFloatMax(inst),
            .image_sample => try self.sampleImage(inst),
            .image_gather4 => try self.gatherImage(inst),
            .image_get_resinfo => try self.imageGetResinfo(inst),
            .image_get_lod => try self.imageGetLod(inst),
            .ds_swizzle_b32 => try self.dsSwizzle(inst),
            .ds_write_b8 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 1),
            .ds_write_b16 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWriteWords(inst, 1),
            .ds_read_u16_d16 => try self.dsReadSubword(inst, 16, false),
            .ds_write2_b64 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWritePair(inst),
            .ds_write2st64_b64 => if (self.stage != .vertex or self.ngg_lds_exports.len == 0) try self.dsWritePair(inst),
            .ds_read2_b64 => try self.dsReadPair(inst),
            .ds_read2st64_b64 => try self.dsReadPair(inst),
            .ds_min_f32 => try self.dsAtomic(inst, 236),
            .ds_max_f32 => try self.dsAtomic(inst, 238),
            .ds_wrxchg_rtn_b32 => try self.dsAtomic(inst, 229),
            .exp => try self.exportValue(inst),
            else => return Error.UnsupportedOpcode,
        }
    }
};

fn lowerDiagnosed(builder: *Builder, inst: instruction.Instruction) Error!void {
    builder.lower(inst) catch |err| {
        // A program-level error name is not enough to distinguish a missing
        // opcode from a supported opcode whose particular encoding or stage is
        // not implemented. Shader analyses are cached, so this is emitted once
        // for the failed translation rather than once for every draw.
        std.debug.print(
            "[spirv] lowering failed pc=0x{x} family={s} opcode={s} id=0x{x}: {s} dim={s} addr_components={d} dmask=0x{x} gds={} operands={s}/{s}/{s}/{s} raw=",
            .{ inst.pc, @tagName(inst.family), @tagName(inst.opcode), inst.opcode_id, @errorName(err), @tagName(inst.image_dimension), inst.image_address_components, inst.data_mask, inst.gds, @tagName(inst.dst.kind), @tagName(inst.src0.kind), @tagName(inst.src1.kind), @tagName(inst.src2.kind) },
        );
        for (inst.raw[0..inst.raw_count]) |word| std.debug.print(" {x:0>8}", .{word});
        std.debug.print("\n", .{});
        return err;
    };
}

fn appendInstruction(allocator: std.mem.Allocator, words: *std.ArrayList(u32), opcode: u16, args: []const u32) Error!void {
    try words.append(allocator, (@as(u32, @intCast(args.len + 1)) << 16) | opcode);
    try words.appendSlice(allocator, args);
}

fn emitPhi(
    builder: *Builder,
    value_type: u32,
    values: []const Value,
    parents: []const u32,
) Error!u32 {
    std.debug.assert(values.len == parents.len and values.len >= 2);
    var args: std.ArrayList(u32) = .empty;
    defer args.deinit(builder.allocator);
    const result = builder.id();
    try args.append(builder.allocator, value_type);
    try args.append(builder.allocator, result);
    for (values, parents) |value, parent| {
        try args.append(builder.allocator, value.id);
        try args.append(builder.allocator, parent);
    }
    try builder.emit(&builder.body, 245, args.items); // OpPhi
    return result;
}

fn labelBranchesTo(words: []const u32, source: u32, target: u32) bool {
    var current_label: u32 = 0;
    var index: usize = 0;
    while (index < words.len) {
        const first = words[index];
        const word_count: usize = first >> 16;
        if (word_count == 0 or index + word_count > words.len) return false;
        const opcode: u16 = @truncate(first);
        switch (opcode) {
            248 => current_label = words[index + 1], // OpLabel
            249 => if (current_label == source and words[index + 1] == target) return true, // OpBranch
            250 => if (current_label == source and
                (words[index + 2] == target or words[index + 3] == target)) return true, // OpBranchConditional
            251 => if (current_label == source) { // OpSwitch
                if (words[index + 2] == target) return true;
                var target_index = index + 4;
                while (target_index < index + word_count) : (target_index += 2) {
                    if (words[target_index] == target) return true;
                }
            },
            else => {},
        }
        index += word_count;
    }
    return false;
}

fn falseCondition(builder: *Builder) Error!u32 {
    const result = builder.id();
    try builder.emit(&builder.body, 170, &.{
        builder.bool_type,
        result,
        try builder.constant(.bits32, 0),
        try builder.constant(.bits32, 1),
    }); // OpIEqual(false)
    return result;
}

fn structuredCondition(builder: *Builder, condition: control_flow.Condition) Error!u32 {
    return switch (condition) {
        .scc => if (builder.scc != 0) builder.scc else try falseCondition(builder),
        .vcc_zero, .exec_zero => blk: {
            if (builder.wave64_workgroup) {
                const mask = try builder.sourcePair(.{ .kind = if (condition == .vcc_zero) .vcc_lo else .exec_lo });
                const combined = builder.id();
                try builder.emit(&builder.body, 197, &.{ builder.bits_type, combined, mask[0], if (builder.wave32) try builder.constant(.bits32, 0) else mask[1] });
                const empty = builder.id();
                try builder.emit(&builder.body, 168, &.{ builder.bool_type, empty, try builder.isNonZero(combined) });
                break :blk empty;
            }
            // One Vulkan invocation is one RDNA lane. V_CMP/CMPX write 0/~0
            // into VCC or EXEC for that invocation, so comparing the word with
            // zero is the lane predicate. When EXEC has been narrowed to a
            // real 64-bit mask, test this lane's bit instead.
            if (condition == .exec_zero and builder.local_invocation_index != 0) {
                if (try builder.laneEnabled()) |enabled| {
                    const inverted = builder.id();
                    try builder.emit(&builder.body, 168, &.{ builder.bool_type, inverted, enabled }); // OpLogicalNot
                    break :blk inverted;
                }
                break :blk try falseCondition(builder);
            }
            const index: usize = if (condition == .vcc_zero) 106 else 126;
            const mask = if (builder.mutable_register_pointers[index] != 0)
                Value{ .id = try builder.registerBits(index, 0xffff_ffff), .value_type = .bits32 }
            else
                builder.registers[index];
            if (mask.id == 0) break :blk try falseCondition(builder);
            const zero = builder.id();
            try builder.emit(&builder.body, 170, &.{
                builder.bool_type,
                zero,
                try builder.convert(mask, .bits32),
                try builder.constant(.bits32, 0),
            }); // OpIEqual
            break :blk zero;
        },
        .none => return Error.UnsupportedControlFlow,
    };
}

fn directBranchCondition(opcode: isa.Opcode) ?struct { control_flow.Condition, bool } {
    return switch (opcode) {
        .s_cbranch_scc0 => .{ .scc, false },
        .s_cbranch_scc1 => .{ .scc, true },
        .s_cbranch_vccz => .{ .vcc_zero, true },
        .s_cbranch_vccnz => .{ .vcc_zero, false },
        .s_cbranch_execz => .{ .exec_zero, true },
        .s_cbranch_execnz => .{ .exec_zero, false },
        else => null,
    };
}

fn mergeIncomingStates(
    builder: *Builder,
    merge_label: u32,
    incoming: []const State,
    parent_labels: []const u32,
) Error!State {
    if (incoming.len == 0 or incoming.len != parent_labels.len) return Error.UnsupportedControlFlow;
    for (incoming) |state| {
        if (!state.valid) return Error.UnsupportedControlFlow;
    }

    // Structuring redirects guest edges through synthetic selection merges.
    // The guest CFG can therefore name a state whose canonical exit no longer
    // branches directly to this SPIR-V block. OpPhi requires exactly one input
    // per real predecessor; retaining the stale guest edge produces invalid
    // modules and can crash a native driver compiler.
    var predecessor_indices: std.ArrayList(usize) = .empty;
    defer predecessor_indices.deinit(builder.allocator);
    for (parent_labels, 0..) |parent, incoming_index| {
        var duplicate = false;
        for (parent_labels[0..incoming_index]) |previous_parent| {
            if (previous_parent == parent) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        // Dropping a state here would make later branches enter or leave a
        // selection construct illegally. Retry the whole graph through the
        // block-index dispatcher, whose loop/switch shape accepts arbitrary
        // guest edges while keeping every generated SPIR-V edge structured.
        if (!labelBranchesTo(builder.body.items, parent, merge_label)) return Error.UnsupportedControlFlow;
        try predecessor_indices.append(builder.allocator, incoming_index);
    }
    if (predecessor_indices.items.len == 0) return Error.UnsupportedControlFlow;
    if (predecessor_indices.items.len == 1) return incoming[predecessor_indices.items[0]];

    var merged = State{ .valid = true };
    var values: std.ArrayList(Value) = .empty;
    defer values.deinit(builder.allocator);
    var parents: std.ArrayList(u32) = .empty;
    defer parents.deinit(builder.allocator);

    for (0..merged.registers.len) |reg| {
        values.clearRetainingCapacity();
        parents.clearRetainingCapacity();
        var missing = false;
        var defined = false;
        var differs = false;
        var first = Value{};
        for (predecessor_indices.items, 0..) |incoming_index, index| {
            const state = incoming[incoming_index];
            const value = state.registers[reg];
            if (value.id == 0) missing = true;
            if (value.id != 0) defined = true;
            if (index == 0) first = value else if (value.id != first.id) differs = true;
            try values.append(builder.allocator, value);
            try parents.append(builder.allocator, parent_labels[incoming_index]);
        }
        if (!defined) continue;
        if (missing) {
            // A register can be written under a predicate and consumed only
            // under that same predicate later. An uninitialized incoming arm
            // must not erase the defined arm at the first join. Preserve its
            // value with a phi; the unwritten hardware register is unspecified.
            // Leave wholly undefined registers unknown so missing ABI inputs
            // still report UndefinedRegister instead of fabricating a value.
            const undefined_bits = builder.id();
            try builder.emit(&builder.declarations, 1, &.{ builder.bits_type, undefined_bits }); // OpUndef
            for (values.items) |*value| {
                if (value.id == 0) value.* = .{ .id = undefined_bits, .value_type = .bits32 };
            }
        }
        merged.registers[reg] = if (!differs)
            first
        else
            .{ .id = try emitPhi(builder, builder.bits_type, values.items, parents.items), .value_type = .bits32 };
    }

    values.clearRetainingCapacity();
    parents.clearRetainingCapacity();
    var missing_scc = false;
    var different_scc = false;
    var first_scc: u32 = 0;
    for (predecessor_indices.items, 0..) |incoming_index, index| {
        const state = incoming[incoming_index];
        const id = state.scc;
        if (id == 0) missing_scc = true;
        if (index == 0) first_scc = id else if (id != first_scc) different_scc = true;
        try values.append(builder.allocator, .{ .id = id, .value_type = .bits32 });
        try parents.append(builder.allocator, parent_labels[incoming_index]);
    }
    if (!missing_scc) {
        merged.scc = if (!different_scc)
            first_scc
        else
            try emitPhi(builder, builder.bool_type, values.items, parents.items);
    }

    values.clearRetainingCapacity();
    parents.clearRetainingCapacity();
    var missing_carry = false;
    var different_carry = false;
    var first_carry: u32 = 0;
    for (predecessor_indices.items, 0..) |incoming_index, index| {
        const state = incoming[incoming_index];
        const id = state.arithmetic_carry;
        if (id == 0) missing_carry = true;
        if (index == 0) first_carry = id else if (id != first_carry) different_carry = true;
        try values.append(builder.allocator, .{ .id = id, .value_type = .bits32 });
        try parents.append(builder.allocator, parent_labels[incoming_index]);
    }
    if (!missing_carry) {
        merged.arithmetic_carry = if (!different_carry)
            first_carry
        else
            try emitPhi(builder, builder.bool_type, values.items, parents.items);
    }

    // EXEC participates in every vector memory side effect, so losing it at a
    // merge silently re-enables lanes. CMPX stores an invocation-local
    // predicate while scalar EXEC writes store a true wave mask; those two
    // representations cannot be mixed by the same static laneEnabled path.
    var first_exec_mode: ?bool = null;
    var any_exec = false;
    for (predecessor_indices.items) |incoming_index| {
        const state = incoming[incoming_index];
        if (state.exec_mask != null) any_exec = true;
        const mode = if (state.exec_mask == null) false else state.exec_mask_is_lane_predicate;
        if (first_exec_mode) |expected| {
            if (mode != expected) return Error.UnsupportedControlFlow;
        } else {
            first_exec_mode = mode;
        }
    }
    if (any_exec) {
        var halves: [2]u32 = undefined;
        for (0..2) |half| {
            values.clearRetainingCapacity();
            parents.clearRetainingCapacity();
            var first_id: u32 = 0;
            var differs = false;
            for (predecessor_indices.items, 0..) |incoming_index, index| {
                const state = incoming[incoming_index];
                // The architectural EXEC words are merged with the rest of the
                // register file. Use those path-local values here instead of
                // the cached lane predicate: a cached SSA id can originate in
                // only one arm of a nested selection and therefore fail SPIR-V
                // dominance even when both snapshots happen to name it.
                const exec_register = state.registers[126 + half];
                const id = if (exec_register.id != 0)
                    try builder.convert(exec_register, .bits32)
                else
                    try builder.constant(.bits32, 0xffff_ffff);
                if (index == 0) first_id = id else if (id != first_id) differs = true;
                try values.append(builder.allocator, .{ .id = id, .value_type = .bits32 });
                try parents.append(builder.allocator, parent_labels[incoming_index]);
            }
            halves[half] = if (!differs)
                first_id
            else
                try emitPhi(builder, builder.bits_type, values.items, parents.items);
        }
        merged.exec_mask = halves;
        merged.exec_mask_is_lane_predicate = first_exec_mode orelse false;
        merged.registers[126] = .{ .id = halves[0], .value_type = .bits32 };
        merged.registers[127] = .{ .id = halves[1], .value_type = .bits32 };
    }
    return merged;
}

fn mergeState(
    builder: *Builder,
    graph: *const control_flow.Graph,
    states: []const State,
    labels: []const u32,
    block: u32,
    merge_label: u32,
) Error!State {
    // Builder initialization owns the ABI inputs: specialized USER_DATA,
    // descriptors and any stage-provided registers. Starting the entry block
    // from an empty State discarded those values only for shaders with CFG,
    // so their first scalar comparison failed with UndefinedRegister even
    // though the caller had supplied the SGPR.
    if (block == 0) return builder.snapshot();
    var incoming: std.ArrayList(State) = .empty;
    defer incoming.deinit(builder.allocator);
    var parents: std.ArrayList(u32) = .empty;
    defer parents.deinit(builder.allocator);
    for (graph.edges.items) |edge| {
        if (edge.to != block) continue;
        if (edge.from >= block or !states[edge.from].valid) return Error.UnsupportedControlFlow;
        try incoming.append(builder.allocator, states[edge.from]);
        try parents.append(builder.allocator, labels[edge.from]);
    }
    return mergeIncomingStates(builder, merge_label, incoming.items, parents.items);
}

fn buildDominators(builder: *Builder, graph: *const control_flow.Graph) Error![]bool {
    const block_count = graph.blocks.items.len;
    const dominators = try builder.allocator.alloc(bool, block_count * block_count);
    @memset(dominators, false);
    if (block_count == 0) return dominators;
    dominators[0] = true;

    for (1..block_count) |block| {
        var saw_predecessor = false;
        for (graph.edges.items) |edge| {
            if (edge.to != block) continue;
            if (edge.from >= block) {
                builder.allocator.free(dominators);
                return Error.UnsupportedControlFlow;
            }
            const row = dominators[block * block_count ..][0..block_count];
            const predecessor_row = dominators[@as(usize, edge.from) * block_count ..][0..block_count];
            if (!saw_predecessor) {
                @memcpy(row, predecessor_row);
                saw_predecessor = true;
            } else {
                for (row, predecessor_row) |*value, predecessor_value| value.* = value.* and predecessor_value;
            }
        }
        if (!saw_predecessor) {
            builder.allocator.free(dominators);
            return Error.UnsupportedControlFlow;
        }
        dominators[block * block_count + block] = true;
    }
    return dominators;
}

fn blockDominates(dominators: []const bool, block_count: usize, dominator: u32, block: u32) bool {
    return dominators[@as(usize, block) * block_count + dominator];
}

fn structuredSelectionForEdge(
    graph: *const control_flow.Graph,
    dominators: []const bool,
    source: u32,
    target: u32,
) ?usize {
    const block_count = graph.blocks.items.len;
    var chosen: ?usize = null;
    for (graph.selections.items, 0..) |selection, index| {
        if (selection.merge != target or !blockDominates(dominators, block_count, selection.header, source)) continue;
        if (chosen == null or blockDominates(
            dominators,
            block_count,
            graph.selections.items[chosen.?].header,
            selection.header,
        )) chosen = index;
    }
    return chosen;
}

fn structuredEdgeLabel(
    graph: *const control_flow.Graph,
    dominators: []const bool,
    labels: []const u32,
    selection_merge_labels: []const u32,
    source: u32,
    target: u32,
) u32 {
    const selection = structuredSelectionForEdge(graph, dominators, source, target) orelse return labels[target];
    return selection_merge_labels[selection];
}

fn structuredSelectionIndex(graph: *const control_flow.Graph, header: u32) ?usize {
    for (graph.selections.items, 0..) |selection, index| {
        if (selection.header == header) return index;
    }
    return null;
}

fn structuredSelectionParent(
    graph: *const control_flow.Graph,
    dominators: []const bool,
    selection_index: usize,
) ?usize {
    const selection = graph.selections.items[selection_index];
    const block_count = graph.blocks.items.len;
    var parent: ?usize = null;
    for (graph.selections.items, 0..) |candidate, index| {
        if (index == selection_index or candidate.merge != selection.merge or
            !blockDominates(dominators, block_count, candidate.header, selection.header)) continue;
        if (parent == null or blockDominates(
            dominators,
            block_count,
            graph.selections.items[parent.?].header,
            candidate.header,
        )) parent = index;
    }
    return parent;
}

fn setpcSuccessor(graph: *const control_flow.Graph, block_index: u32) ?u32 {
    for (graph.edges.items) |edge| {
        if (edge.from == block_index) return edge.to;
    }
    return null;
}

fn markMutableOperand(marked: *[384]bool, op: operand.Operand) void {
    const first = Builder.registerIndex(op) orelse return;
    if (op.kind == .m0) {
        // M0 is one architectural word, never a descriptor tuple. Extending
        // its window used to invent an EXEC dependency in otherwise unmasked
        // compute loops, without declaring LocalInvocationIndex for it.
        marked[first] = true;
        return;
    }
    // Memory instructions name the first word of a descriptor, coordinate or
    // result tuple. A small conservative window covers those implicit words
    // as well as all scalar/vector pairs without teaching the CFG pass every
    // individual instruction width.
    const end = @min(marked.len, first + 16);
    @memset(marked[first..end], true);
}

fn configureMutableLoopState(builder: *Builder, instructions: []const instruction.Instruction) Error!void {
    var marked: [384]bool = @splat(false);
    for (instructions) |inst| {
        markMutableOperand(&marked, inst.dst);
        markMutableOperand(&marked, inst.dst2);
        const sources = inst.sources();
        for (sources.slice()) |source_op| markMutableOperand(&marked, source_op);
        if (relative_moves.isRelative(inst.opcode)) {
            marked[124] = true;
            const mask = relative_moves.vectorMask(inst, builder.relative_move_bounds);
            for (0..256) |reg| if (mask & (@as(u256, 1) << @intCast(reg)) != 0) {
                marked[128 + reg] = true;
            };
        }
    }

    builder.function_bits_pointer_type = builder.id();
    try builder.emit(&builder.declarations, 32, &.{ builder.function_bits_pointer_type, 7, builder.bits_type }); // ptr Function
    for (marked, 0..) |needed, index| {
        if (needed) builder.mutable_register_pointers[index] = builder.id();
    }
    builder.mutable_scc_pointer = builder.id();
    builder.mutable_carry_pointer = builder.id();
    builder.mutable_exec_mode_pointer = builder.id();
}

fn emitMutableLoopPrelude(builder: *Builder, entry_label: u32) Error!void {
    try builder.emit(&builder.body, 248, &.{builder.label}); // OpLabel
    for (builder.mutable_register_pointers) |pointer| {
        if (pointer != 0) {
            try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, pointer, 7 }); // OpVariable Function
        }
    }
    try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, builder.mutable_scc_pointer, 7 });
    try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, builder.mutable_carry_pointer, 7 });
    try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, builder.mutable_exec_mode_pointer, 7 });
    if (builder.dispatch_pc_pointer != 0) {
        try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, builder.dispatch_pc_pointer, 7 });
    }
    if (builder.dispatch_iteration_pointer != 0) {
        try builder.emit(&builder.body, 59, &.{ builder.function_bits_pointer_type, builder.dispatch_iteration_pointer, 7 });
    }

    try builder.initializeStageInputs();
    for (builder.mutable_register_pointers, 0..) |pointer, index| {
        if (pointer == 0) continue;
        const current = builder.registers[index];
        const default_bits: u32 = if (index == 106 or index == 107 or index == 126 or index == 127)
            0xffff_ffff
        else
            0;
        const value = if (current.id != 0)
            try builder.convert(current, .bits32)
        else
            try builder.constant(.bits32, default_bits);
        try builder.emit(&builder.body, 62, &.{ pointer, value }); // OpStore
    }
    const zero = try builder.constant(.bits32, 0);
    try builder.emit(&builder.body, 62, &.{ builder.mutable_scc_pointer, zero });
    try builder.emit(&builder.body, 62, &.{ builder.mutable_carry_pointer, zero });
    try builder.emit(&builder.body, 62, &.{ builder.mutable_exec_mode_pointer, zero });
    if (builder.dispatch_pc_pointer != 0) {
        try builder.emit(&builder.body, 62, &.{ builder.dispatch_pc_pointer, zero });
    }
    if (builder.dispatch_iteration_pointer != 0) {
        try builder.emit(&builder.body, 62, &.{ builder.dispatch_iteration_pointer, zero });
    }
    try builder.emit(&builder.body, 249, &.{entry_label}); // OpBranch
}

fn loadMutableControlState(builder: *Builder) Error!void {
    const zero = try builder.constant(.bits32, 0);
    const scc_bits = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, scc_bits, builder.mutable_scc_pointer }); // OpLoad
    builder.scc = builder.id();
    try builder.emit(&builder.body, 171, &.{ builder.bool_type, builder.scc, scc_bits, zero }); // OpINotEqual
    const carry_bits = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, carry_bits, builder.mutable_carry_pointer });
    builder.arithmetic_carry = builder.id();
    try builder.emit(&builder.body, 171, &.{ builder.bool_type, builder.arithmetic_carry, carry_bits, zero });
    if (builder.mutable_register_pointers[126] != 0) {
        builder.exec_mask = .{
            try builder.registerBits(126, 0xffff_ffff),
            try builder.registerBits(127, 0xffff_ffff),
        };
        builder.exec_mask_is_lane_predicate = false;
        const mode_bits = builder.id();
        try builder.emit(&builder.body, 61, &.{ builder.bits_type, mode_bits, builder.mutable_exec_mode_pointer });
        builder.exec_mask_lane_predicate_condition = builder.id();
        try builder.emit(&builder.body, 171, &.{
            builder.bool_type,
            builder.exec_mask_lane_predicate_condition,
            mode_bits,
            zero,
        }); // OpINotEqual
        builder.lane_predicate_mask = null;
        builder.lane_predicate = 0;
    }
}

fn storeMutableControlState(builder: *Builder) Error!void {
    const zero = try builder.constant(.bits32, 0);
    const one = try builder.constant(.bits32, 1);
    const scc_condition = if (builder.scc != 0) builder.scc else try falseCondition(builder);
    const scc_bits = builder.id();
    try builder.emit(&builder.body, 169, &.{ builder.bits_type, scc_bits, scc_condition, one, zero }); // OpSelect
    try builder.dispatchStateStore(builder.mutable_scc_pointer, scc_bits);
    const carry_condition = if (builder.arithmetic_carry != 0) builder.arithmetic_carry else try falseCondition(builder);
    const carry_bits = builder.id();
    try builder.emit(&builder.body, 169, &.{ builder.bits_type, carry_bits, carry_condition, one, zero });
    try builder.dispatchStateStore(builder.mutable_carry_pointer, carry_bits);
    const exec_mode_condition = if (builder.exec_mask_is_lane_predicate)
        try builder.isNonZero(one)
    else if (builder.exec_mask_lane_predicate_condition != 0)
        builder.exec_mask_lane_predicate_condition
    else
        try falseCondition(builder);
    const exec_mode_bits = builder.id();
    try builder.emit(&builder.body, 169, &.{ builder.bits_type, exec_mode_bits, exec_mode_condition, one, zero });
    try builder.dispatchStateStore(builder.mutable_exec_mode_pointer, exec_mode_bits);
}

/// Lowers reducible natural loops through function-local guest registers. The
/// RDNA programs seen in Unity post-processing use canonical nested loops: a
/// conditional header, one latch/back edge and the header's other successor as
/// the merge. SPIR-V requires those edges to be declared with OpLoopMerge.
fn translateStructuredLoops(builder: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph) Error!void {
    if (graph.back_edge_count == 0) return Error.UnsupportedControlFlow;
    const block_count = graph.blocks.items.len;
    const none = std.math.maxInt(u32);
    const loop_merges = try builder.allocator.alloc(u32, block_count);
    defer builder.allocator.free(loop_merges);
    const loop_continues = try builder.allocator.alloc(u32, block_count);
    defer builder.allocator.free(loop_continues);
    @memset(loop_merges, none);
    @memset(loop_continues, none);

    var loop_count: u32 = 0;
    for (graph.edges.items) |edge| {
        if (edge.to > edge.from) continue;
        const selection = graph.selectionForHeader(edge.to) orelse return Error.UnsupportedControlFlow;
        if (selection.merge <= edge.to or loop_merges[edge.to] != none) return Error.UnsupportedControlFlow;
        loop_merges[edge.to] = selection.merge;
        loop_continues[edge.to] = edge.from;
        loop_count += 1;
    }
    if (loop_count != graph.back_edge_count) return Error.UnsupportedControlFlow;
    // A canonical inner loop often exits directly to the outer loop's
    // continue block. Reusing that block as the inner OpLoopMerge target is
    // forbidden: a continue construct is outside the outer loop's body
    // construct, while the nested merge must remain inside it. The dispatcher
    // gives this shape its own synthetic merge/continue blocks and is both
    // valid and semantically equivalent.
    for (0..block_count) |inner| {
        if (loop_merges[inner] == none) continue;
        for (0..block_count) |outer| {
            if (inner == outer or loop_continues[outer] == none) continue;
            if (loop_merges[inner] == loop_continues[outer]) return Error.UnsupportedControlFlow;
        }
    }
    // Acyclic selections retain the existing SSA path. Mixing them with loop
    // headers needs selection nesting analysis beyond the canonical loop form.
    for (graph.selections.items) |selection| {
        if (loop_merges[selection.header] == none) return Error.UnsupportedControlFlow;
    }

    try configureMutableLoopState(builder, instructions);
    const labels = try builder.allocator.alloc(u32, block_count);
    defer builder.allocator.free(labels);
    for (labels) |*label| label.* = builder.id();
    try emitMutableLoopPrelude(builder, labels[0]);

    for (graph.blocks.items) |block| {
        try builder.emit(&builder.body, 248, &.{labels[block.index]}); // OpLabel
        try loadMutableControlState(builder);
        const lowered_start = builder.body.items.len;

        const first: usize = block.first_instruction;
        const end: usize = first + block.instruction_count;
        const last = instructions[end - 1];
        for (instructions[first..end]) |inst| {
            if (inst.opcode.isBranch() or inst.opcode.isProgramEnd() or inst.opcode == .s_setpc_b64) continue;
            try lowerDiagnosed(builder, inst);
        }

        // A guarded store or descriptor lookup can split a guest header into
        // several SPIR-V blocks. Its incoming back edge still targets the
        // original label, so placing OpLoopMerge in the final block would
        // make that edge invalid. The dispatcher keeps a separate loop header
        // and preserves the guest branches for this expanded shape.
        if (loop_merges[block.index] != none and instructionStreamContainsOpcode(builder.body.items[lowered_start..], 248))
            return Error.UnsupportedControlFlow;

        if (last.opcode.isProgramEnd()) {
            try builder.returnFromShader(); // OpReturn
        } else if (last.opcode == .s_setpc_b64 or last.opcode.isCall()) {
            if (setpcSuccessor(graph, block.index)) |target| {
                try builder.emit(&builder.body, 249, &.{labels[target]});
            } else {
                try builder.exportNggLdsRecord();
                try builder.returnFromShader();
            }
        } else if (last.opcode == .s_branch) {
            try storeMutableControlState(builder);
            const target = graph.blockForPc(last.branch_target) orelse return Error.UnsupportedControlFlow;
            try builder.emit(&builder.body, 249, &.{labels[target]});
        } else if (last.opcode.isBranch()) {
            const selection = graph.selectionForHeader(block.index) orelse return Error.UnsupportedControlFlow;
            if (loop_merges[block.index] == none or loop_merges[block.index] != selection.merge) {
                return Error.UnsupportedControlFlow;
            }
            var condition = try structuredCondition(builder, selection.condition);
            if (!selection.branch_when) {
                const inverted = builder.id();
                try builder.emit(&builder.body, 168, &.{ builder.bool_type, inverted, condition }); // OpLogicalNot
                condition = inverted;
            }
            try storeMutableControlState(builder);
            try builder.emit(&builder.body, 246, &.{ // OpLoopMerge
                labels[loop_merges[block.index]],
                labels[loop_continues[block.index]],
                0,
            });
            try builder.emit(&builder.body, 250, &.{
                condition,
                labels[selection.branch_successor],
                labels[selection.fallthrough_successor],
            });
        } else if (block.index + 1 < block_count) {
            try storeMutableControlState(builder);
            try builder.emit(&builder.body, 249, &.{labels[block.index + 1]});
        } else {
            return Error.UnsupportedControlFlow;
        }
    }
}

const BranchLoopBlock = @import("branch_loops.zig").Block;

fn branchLoopEntry(blocks: []const BranchLoopBlock, labels: []const u32, headers: []const u32, target: u32) u32 {
    return if (blocks[target].loop_header == target) headers[target] else labels[target];
}

fn branchLoopForwardLabel(blocks: []const BranchLoopBlock, labels: []const u32, headers: []const u32, merges: []const u32, source: u32, target: u32) u32 {
    var i: usize = source + 1;
    while (i != 0) {
        i -= 1;
        if (blocks[i].kind == .selection and blocks[i].merge == target) return merges[i];
    }
    return branchLoopEntry(blocks, labels, headers, target);
}

fn emitBranchLoopBudgetCheck(builder: *Builder, iteration: u32) Error!void {
    const exhausted = builder.id();
    try builder.emit(&builder.body, 174, &.{ builder.bool_type, exhausted, iteration, try builder.constant(.bits32, builder.maximum_dispatcher_iterations) });
    const stop_label = builder.id();
    const run_label = builder.id();
    try builder.emit(&builder.body, 247, &.{ run_label, 0 });
    try builder.emit(&builder.body, 250, &.{ exhausted, stop_label, run_label });
    try builder.emit(&builder.body, 248, &.{stop_label});
    try builder.returnFromShader();
    try builder.emit(&builder.body, 248, &.{run_label});
}

/// Unlike the canonical-loop path, the loop header is synthetic and contains
/// no guest instructions. Bounds checks and predicated stores can consequently
/// introduce selections anywhere in a guest block without moving OpLoopMerge.
fn translateBranchLoops(builder: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph, blocks: []const BranchLoopBlock) Error!void {
    const a = builder.allocator;
    const labels = try a.alloc(u32, blocks.len);
    defer a.free(labels);
    const headers = try a.alloc(u32, blocks.len);
    defer a.free(headers);
    const loop_merges = try a.alloc(u32, blocks.len);
    defer a.free(loop_merges);
    const merges = try a.alloc(u32, blocks.len);
    defer a.free(merges);
    for (labels, headers, loop_merges, merges) |*label, *header, *loop_merge, *merge| {
        label.* = builder.id();
        header.* = builder.id();
        loop_merge.* = builder.id();
        merge.* = builder.id();
    }
    try configureMutableLoopState(builder, instructions);
    // Preserve the dispatcher's block-visit guard. A reducible CFG proves the
    // shape of a loop, not its termination with emulated wave/register state.
    // In particular a uniform bound read from guest memory can be malformed.
    builder.dispatch_iteration_pointer = builder.id();
    try emitMutableLoopPrelude(builder, branchLoopEntry(blocks, labels, headers, 0));
    for (graph.blocks.items) |block| {
        const i = block.index;
        const plan = blocks[i];
        if (i != 0 and blocks[i - 1].kind == .loop_exit) {
            // A private merge avoids naming a loop's continue block as an
            // inner selection's merge, even when its fallthrough is the latch.
            try builder.emit(&builder.body, 248, &.{merges[i - 1]});
            try builder.emit(&builder.body, 249, &.{branchLoopForwardLabel(blocks, labels, headers, merges, i - 1, i)});
        }
        if (i != 0 and blocks[i - 1].latch == i - 1) {
            const head = blocks[i - 1].loop_header;
            try builder.emit(&builder.body, 248, &.{loop_merges[head]});
            try builder.emit(&builder.body, 249, &.{branchLoopForwardLabel(blocks, labels, headers, merges, head, i)});
        }
        // Multiple nested forward skips can share a guest merge. Each SPIR-V
        // selection needs its own label, chained from the inside out.
        var j: usize = i;
        while (j != 0) {
            j -= 1;
            if (blocks[j].kind != .selection or blocks[j].merge != i) continue;
            try builder.emit(&builder.body, 248, &.{merges[j]});
            const next = if (j == 0) branchLoopEntry(blocks, labels, headers, i) else branchLoopForwardLabel(blocks, labels, headers, merges, @intCast(j - 1), i);
            try builder.emit(&builder.body, 249, &.{next});
        }
        if (plan.loop_header == i) {
            try builder.emit(&builder.body, 248, &.{headers[i]});
            try builder.emit(&builder.body, 246, &.{ loop_merges[i], labels[plan.latch], 0 });
            try builder.emit(&builder.body, 249, &.{labels[i]});
        }
        try builder.emit(&builder.body, 248, &.{labels[i]});
        const iteration = builder.id();
        try builder.emit(&builder.body, 61, &.{ builder.bits_type, iteration, builder.dispatch_iteration_pointer });
        // A continue construct must reach its back-edge block on every path;
        // returning from it would violate SPIR-V's post-dominance rule. Its
        // predecessors check the next visit before entering the continue.
        if (plan.latch != i) try emitBranchLoopBudgetCheck(builder, iteration);
        const next_iteration = builder.id();
        try builder.emit(&builder.body, 128, &.{ builder.bits_type, next_iteration, iteration, try builder.constant(.bits32, 1) });
        try builder.emit(&builder.body, 62, &.{ builder.dispatch_iteration_pointer, next_iteration });
        try loadMutableControlState(builder);
        const first: usize = block.first_instruction;
        const end = first + block.instruction_count;
        const last = instructions[end - 1];
        for (instructions[first..end]) |inst| {
            if (inst.opcode.isBranch() or inst.opcode.isProgramEnd()) continue;
            try lowerDiagnosed(builder, inst);
        }
        if (plan.latch != i and plan.latch != @import("branch_loops.zig").none and
            (i + 1 == plan.latch or plan.target == plan.latch))
        {
            try emitBranchLoopBudgetCheck(builder, next_iteration);
        }
        if (last.opcode.isProgramEnd()) {
            try builder.returnFromShader();
        } else if (last.opcode == .s_branch) {
            try storeMutableControlState(builder);
            const target = if (plan.target <= i) headers[plan.loop_header] else branchLoopForwardLabel(blocks, labels, headers, merges, i, plan.target);
            try builder.emit(&builder.body, 249, &.{target});
        } else if (last.opcode.isBranch()) {
            const predicate = directBranchCondition(last.opcode) orelse return Error.UnsupportedControlFlow;
            var condition = try structuredCondition(builder, predicate[0]);
            if (!predicate[1]) {
                const inverted = builder.id();
                try builder.emit(&builder.body, 168, &.{ builder.bool_type, inverted, condition });
                condition = inverted;
            }
            try storeMutableControlState(builder);
            if (plan.latch == i) {
                // The conditional back edge is also the loop's exit test.
                // It closes the continue construct, not a new selection.
                try builder.emit(&builder.body, 250, &.{ condition, headers[plan.loop_header], loop_merges[plan.loop_header] });
                continue;
            }
            const taken = if (plan.kind == .loop_exit)
                (if (plan.target == plan.latch) labels[plan.latch] else loop_merges[plan.loop_header])
            else if (plan.target == plan.merge)
                merges[i]
            else
                branchLoopForwardLabel(blocks, labels, headers, merges, i, plan.target);
            const fallthrough = if (plan.kind == .loop_exit) merges[i] else branchLoopForwardLabel(blocks, labels, headers, merges, i, i + 1);
            try builder.emit(&builder.body, 247, &.{ merges[i], 0 });
            try builder.emit(&builder.body, 250, &.{ condition, taken, fallthrough });
        } else {
            try storeMutableControlState(builder);
            try builder.emit(&builder.body, 249, &.{branchLoopForwardLabel(blocks, labels, headers, merges, i, i + 1)});
        }
    }
    // A selection whose arms terminate has no guest post-dominator. SPIR-V
    // still requires a unique merge label, which is deliberately unreachable.
    for (blocks, 0..) |plan, i| {
        if (plan.kind != .selection or plan.merge != blocks.len) continue;
        try builder.emit(&builder.body, 248, &.{merges[i]});
        try builder.emit(&builder.body, 255, &.{}); // OpUnreachable
    }
}

const dispatch_sentinel: u32 = 0xffff_ffff;

fn emitDispatchJump(builder: *Builder, after_label: u32, next_index: u32) Error!void {
    try storeMutableControlState(builder);
    try builder.dispatchStateStore(builder.dispatch_pc_pointer, try builder.constant(.bits32, next_index));
    try builder.emit(&builder.body, 249, &.{after_label}); // OpBranch
}

fn emitDispatchConditional(
    builder: *Builder,
    graph: *const control_flow.Graph,
    block: control_flow.BasicBlock,
    last: instruction.Instruction,
    after_label: u32,
) Error!void {
    const info = directBranchCondition(last.opcode) orelse return Error.UnsupportedControlFlow;
    const target = graph.blockForPc(last.branch_target) orelse return Error.UnsupportedControlFlow;
    if (block.index + 1 >= graph.blocks.items.len) return Error.UnsupportedControlFlow;
    var condition = try structuredCondition(builder, info[0]);
    if (!info[1]) {
        const inverted = builder.id();
        try builder.emit(&builder.body, 168, &.{ builder.bool_type, inverted, condition }); // OpLogicalNot
        condition = inverted;
    }
    const taken = try builder.constant(.bits32, target);
    const not_taken = try builder.constant(.bits32, block.index + 1);
    const next = builder.id();
    try builder.emit(&builder.body, 169, &.{ // OpSelect
        builder.bits_type,
        next,
        condition,
        taken,
        not_taken,
    });
    try storeMutableControlState(builder);
    try builder.dispatchStateStore(builder.dispatch_pc_pointer, next);
    try builder.emit(&builder.body, 249, &.{after_label});
}

/// Emits an irreducible or otherwise unstructured CFG as a SPIR-V dispatcher.
///
/// Each guest block is a switch case. The next block index lives in a
/// function-local variable, so back edges, shared merges and VCC/EXEC
/// divergence do not have to form a reducible loop tree.
fn selectWorkgroupDispatchPc(builder: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph, pc: u32) Error!u32 {
    // All invocations execute the same host block. A guest wave that is ahead
    // waits with its registers and side effects masked, including after END.
    // Barrier blocks sort after runnable blocks, so S_BARRIER is released only
    // once the remaining waves have reached their rendezvous.
    var candidate = pc;
    for (graph.blocks.items) |block| {
        if (instructions[block.first_instruction].opcode != .s_barrier) continue;
        const at_barrier = builder.id();
        try builder.emit(&builder.body, 170, &.{ builder.bool_type, at_barrier, pc, try builder.constant(.bits32, block.index) });
        const selected = builder.id();
        try builder.emit(&builder.body, 169, &.{ builder.bits_type, selected, at_barrier, try builder.constant(.bits32, block.index | 0x8000_0000), candidate });
        candidate = selected;
    }
    const invocation = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, invocation, builder.local_invocation_index });
    const pointer = try builder.waveSchedulerPointer(invocation);
    try builder.emit(&builder.body, 62, &.{ pointer, candidate });
    try builder.controlBarrier();
    const count = builder.local_size[0] * builder.local_size[1] * builder.local_size[2];
    var selected = try builder.constant(.bits32, dispatch_sentinel);
    var base: u32 = 0;
    while (base < count) : (base += if (builder.wave32) @as(u32, 32) else 64) {
        const wave_pc = builder.id();
        try builder.emit(&builder.body, 61, &.{ builder.bits_type, wave_pc, try builder.waveSchedulerPointer(try builder.constant(.bits32, base)) });
        const earlier = builder.id();
        try builder.emit(&builder.body, 176, &.{ builder.bool_type, earlier, wave_pc, selected }); // OpULessThan
        const minimum = builder.id();
        try builder.emit(&builder.body, 169, &.{ builder.bits_type, minimum, earlier, wave_pc, selected });
        selected = minimum;
    }
    try builder.controlBarrier();
    return selected;
}

fn translateDispatcher(builder: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph) Error!void {
    if (graph.blocks.items.len == 0) return Error.UnsupportedControlFlow;
    try configureMutableLoopState(builder, instructions);
    builder.dispatch_pc_pointer = builder.id();
    builder.dispatch_iteration_pointer = builder.id();
    const header = builder.id();
    const select = builder.id();
    const after = builder.id();
    const cont = builder.id();
    const merge = builder.id();
    const default_label = builder.id();
    const labels = try builder.allocator.alloc(u32, graph.blocks.items.len);
    defer builder.allocator.free(labels);
    for (labels) |*label| label.* = builder.id();

    try emitMutableLoopPrelude(builder, header);

    try builder.emit(&builder.body, 248, &.{header}); // OpLabel
    const pc = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, pc, builder.dispatch_pc_pointer }); // OpLoad
    const scheduled_pc = if (builder.converged_workgroup_dispatch)
        try selectWorkgroupDispatchPc(builder, instructions, graph, pc)
    else
        pc;
    const pc_done = builder.id();
    try builder.emit(&builder.body, 170, &.{
        builder.bool_type,
        pc_done,
        scheduled_pc,
        try builder.constant(.bits32, dispatch_sentinel),
    }); // OpIEqual
    // The dispatcher is a correctness fallback for irreducible guest CFGs,
    // but malformed or not-yet-wave-converged state must never turn into an
    // unbounded host-GPU loop. The default covers short setup state machines;
    // validated volume kernels require more visits to finish all depth slices.
    // Reaching the cap preserves prior side effects and ends that invocation.
    const iteration = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, iteration, builder.dispatch_iteration_pointer });
    const budget_done = builder.id();
    try builder.emit(&builder.body, 174, &.{
        builder.bool_type,
        budget_done,
        iteration,
        try builder.constant(.bits32, builder.maximum_dispatcher_iterations *| (if (builder.converged_workgroup_dispatch) @max(1, builder.local_size[0] * builder.local_size[1] * builder.local_size[2] / @as(u32, if (builder.wave32) 32 else 64)) else 1)),
    }); // OpUGreaterThanEqual
    const done = builder.id();
    try builder.emit(&builder.body, 166, &.{ builder.bool_type, done, pc_done, budget_done }); // OpLogicalOr
    try builder.emit(&builder.body, 246, &.{ merge, cont, 0 }); // OpLoopMerge
    try builder.emit(&builder.body, 250, &.{ done, merge, select }); // OpBranchConditional

    try builder.emit(&builder.body, 248, &.{select}); // OpLabel
    const selected_pc = if (builder.converged_workgroup_dispatch) try builder.andBits(scheduled_pc, 0x7fff_ffff) else scheduled_pc;
    if (builder.converged_workgroup_dispatch) {
        const active = builder.id();
        try builder.emit(&builder.body, 170, &.{ builder.bool_type, active, pc, selected_pc });
        builder.dispatch_active = active;
    }
    try builder.emit(&builder.body, 247, &.{ after, 0 }); // OpSelectionMerge
    var switch_args: std.ArrayList(u32) = .empty;
    defer switch_args.deinit(builder.allocator);
    try switch_args.append(builder.allocator, selected_pc);
    try switch_args.append(builder.allocator, default_label);
    for (labels, 0..) |label, index| {
        try switch_args.append(builder.allocator, @intCast(index));
        try switch_args.append(builder.allocator, label);
    }
    try builder.emit(&builder.body, 251, switch_args.items); // OpSwitch

    try builder.emit(&builder.body, 248, &.{default_label}); // OpLabel
    try emitDispatchJump(builder, after, dispatch_sentinel);

    for (graph.blocks.items) |block| {
        try builder.emit(&builder.body, 248, &.{labels[block.index]}); // OpLabel
        try loadMutableControlState(builder);
        const first: usize = block.first_instruction;
        const end: usize = first + block.instruction_count;
        const last = instructions[end - 1];
        for (instructions[first..end]) |inst| {
            if (inst.opcode.isBranch() or inst.opcode.isProgramEnd() or inst.opcode == .s_setpc_b64) continue;
            try lowerDiagnosed(builder, inst);
        }
        if (last.opcode.isProgramEnd()) {
            try emitDispatchJump(builder, after, dispatch_sentinel);
        } else if (last.opcode == .s_setpc_b64 or last.opcode.isCall()) {
            if (setpcSuccessor(graph, block.index)) |target| {
                try emitDispatchJump(builder, after, target);
            } else {
                try builder.exportNggLdsRecord();
                try emitDispatchJump(builder, after, dispatch_sentinel);
            }
        } else if (last.opcode == .s_branch) {
            const target = graph.blockForPc(last.branch_target) orelse return Error.UnsupportedControlFlow;
            try emitDispatchJump(builder, after, target);
        } else if (last.opcode.isBranch()) {
            try emitDispatchConditional(builder, graph, block, last, after);
        } else if (block.index + 1 < graph.blocks.items.len) {
            try emitDispatchJump(builder, after, block.index + 1);
        } else {
            try emitDispatchJump(builder, after, dispatch_sentinel);
        }
    }

    try builder.emit(&builder.body, 248, &.{after}); // OpLabel
    builder.dispatch_active = null;
    try builder.emit(&builder.body, 249, &.{cont}); // OpBranch
    try builder.emit(&builder.body, 248, &.{cont}); // OpLabel
    const previous_iteration = builder.id();
    try builder.emit(&builder.body, 61, &.{ builder.bits_type, previous_iteration, builder.dispatch_iteration_pointer });
    const next_iteration = builder.id();
    try builder.emit(&builder.body, 128, &.{
        builder.bits_type,
        next_iteration,
        previous_iteration,
        try builder.constant(.bits32, 1),
    }); // OpIAdd
    try builder.emit(&builder.body, 62, &.{ builder.dispatch_iteration_pointer, next_iteration });
    try builder.emit(&builder.body, 249, &.{header}); // OpBranch
    try builder.emit(&builder.body, 248, &.{merge}); // OpLabel
    if (builder.report_dispatcher_exhaustion) {
        const unfinished = builder.id();
        try builder.emit(&builder.body, 171, &.{ builder.bool_type, unfinished, pc, try builder.constant(.bits32, dispatch_sentinel) });
        try builder.recordFlatFaultPredicate(.{ .pc = 0xffff_ffff }, .{ pc, iteration }, builder.maximum_dispatcher_iterations, unfinished);
    }
    if (builder.dispatcher_status != 0) {
        const unfinished = builder.id();
        const failed = builder.id();
        const complete = builder.id();
        const zero = try builder.constant(.bits32, 0);
        try builder.emit(&builder.body, 171, &.{ builder.bool_type, unfinished, pc, try builder.constant(.bits32, dispatch_sentinel) });
        try builder.emit(&builder.body, 247, &.{ complete, 0 });
        try builder.emit(&builder.body, 250, &.{ unfinished, failed, complete });
        try builder.emit(&builder.body, 248, &.{failed});
        const pointer = builder.id();
        const previous = builder.id();
        try builder.emit(&builder.body, 65, &.{ builder.dispatcher_status_pointer_type, pointer, builder.dispatcher_status, zero, zero });
        try builder.emit(&builder.body, 241, &.{ builder.bits_type, previous, pointer, try builder.constant(.bits32, 1), zero, try builder.constant(.bits32, 1) }); // OpAtomicOr
        try builder.emit(&builder.body, 249, &.{complete});
        try builder.emit(&builder.body, 248, &.{complete});
    }
    try builder.returnFromShader(); // OpReturn
    builder.used_dispatcher = true;
}

fn translateStructured(builder: *Builder, instructions: []const instruction.Instruction, graph: *const control_flow.Graph) Error!void {
    if (graph.back_edge_count != 0) return Error.UnsupportedControlFlow;
    const labels = try builder.allocator.alloc(u32, graph.blocks.items.len);
    defer builder.allocator.free(labels);
    labels[0] = builder.label;
    for (labels[1..]) |*label| label.* = builder.id();
    // Instruction lowering may introduce internal selection blocks for bounds
    // checks and EXEC-predicated stores. The block left open afterwards is not
    // necessarily the guest block's entry label, so OpPhi cannot name `labels`
    // as its predecessor. Route every guest block through a canonical exit and
    // use those labels for all state-merge parents.
    const exit_labels = try builder.allocator.alloc(u32, graph.blocks.items.len);
    defer builder.allocator.free(exit_labels);
    for (exit_labels) |*label| label.* = builder.id();
    // SPIR-V forbids two selection headers from naming the same merge block.
    // Acyclic guest shaders commonly produce if/else-if ladders whose immediate
    // post-dominator is shared. Give every header a synthetic merge and chain
    // those blocks from the innermost (latest header) to the outermost.
    const selection_merge_labels = try builder.allocator.alloc(u32, graph.selections.items.len);
    defer builder.allocator.free(selection_merge_labels);
    for (selection_merge_labels) |*label| label.* = builder.id();
    // A conditional whose paths both terminate has no real post-dominator,
    // yet SPIR-V still requires an OpSelectionMerge target. Give those headers
    // an unreachable synthetic merge rather than discarding the branch and
    // linearly executing both paths.
    const terminal_merge_labels = try builder.allocator.alloc(u32, graph.blocks.items.len);
    defer builder.allocator.free(terminal_merge_labels);
    @memset(terminal_merge_labels, 0);
    for (graph.blocks.items) |block| {
        const last_index: usize = block.first_instruction + block.instruction_count - 1;
        const last = instructions[last_index];
        if (!last.opcode.isBranch() or last.opcode == .s_branch or
            structuredSelectionIndex(graph, block.index) != null)
        {
            continue;
        }
        if (directBranchCondition(last.opcode) == null) return Error.UnsupportedControlFlow;
        terminal_merge_labels[block.index] = builder.id();
    }
    const dominators = try buildDominators(builder, graph);
    defer builder.allocator.free(dominators);
    const states = try builder.allocator.alloc(State, graph.blocks.items.len);
    defer builder.allocator.free(states);
    @memset(states, State{});
    const selection_states = try builder.allocator.alloc(State, graph.selections.items.len);
    defer builder.allocator.free(selection_states);
    @memset(selection_states, State{});

    for (graph.blocks.items) |block| {
        var incoming: State = undefined;
        var has_selection_merge = false;
        for (graph.selections.items) |selection| {
            if (selection.merge == block.index) {
                has_selection_merge = true;
                break;
            }
        }
        if (has_selection_merge) {
            // Emit child merges before their parents. Each synthetic block only
            // receives original edges dominated by that selection plus the
            // completed states of its immediately nested selections.
            var index = graph.selections.items.len;
            while (index != 0) {
                index -= 1;
                if (graph.selections.items[index].merge != block.index) continue;
                try builder.emit(&builder.body, 248, &.{selection_merge_labels[index]}); // OpLabel

                var merge_incoming: std.ArrayList(State) = .empty;
                defer merge_incoming.deinit(builder.allocator);
                var merge_parents: std.ArrayList(u32) = .empty;
                defer merge_parents.deinit(builder.allocator);
                for (graph.edges.items) |edge| {
                    if (edge.to != block.index) continue;
                    const owner = structuredSelectionForEdge(graph, dominators, edge.from, block.index) orelse continue;
                    if (owner != index or !states[edge.from].valid) continue;
                    try merge_incoming.append(builder.allocator, states[edge.from]);
                    try merge_parents.append(builder.allocator, exit_labels[edge.from]);
                }
                for (graph.selections.items, 0..) |candidate, child_index| {
                    if (candidate.merge != block.index) continue;
                    if (structuredSelectionParent(graph, dominators, child_index) != index) continue;
                    if (!selection_states[child_index].valid) return Error.UnsupportedControlFlow;
                    try merge_incoming.append(builder.allocator, selection_states[child_index]);
                    try merge_parents.append(builder.allocator, selection_merge_labels[child_index]);
                }
                const merged = try mergeIncomingStates(
                    builder,
                    selection_merge_labels[index],
                    merge_incoming.items,
                    merge_parents.items,
                );
                builder.restore(merged);
                selection_states[index] = merged;
                const parent_label = if (structuredSelectionParent(graph, dominators, index)) |parent|
                    selection_merge_labels[parent]
                else
                    labels[block.index];
                try builder.emit(&builder.body, 249, &.{parent_label}); // OpBranch
            }

            try builder.emit(&builder.body, 248, &.{labels[block.index]}); // OpLabel
            var block_incoming: std.ArrayList(State) = .empty;
            defer block_incoming.deinit(builder.allocator);
            var block_parents: std.ArrayList(u32) = .empty;
            defer block_parents.deinit(builder.allocator);
            for (graph.edges.items) |edge| {
                if (edge.to != block.index or
                    structuredSelectionForEdge(graph, dominators, edge.from, block.index) != null) continue;
                if (!states[edge.from].valid) return Error.UnsupportedControlFlow;
                try block_incoming.append(builder.allocator, states[edge.from]);
                try block_parents.append(builder.allocator, exit_labels[edge.from]);
            }
            for (graph.selections.items, 0..) |selection, selection_index| {
                if (selection.merge != block.index or
                    structuredSelectionParent(graph, dominators, selection_index) != null) continue;
                if (!selection_states[selection_index].valid) return Error.UnsupportedControlFlow;
                try block_incoming.append(builder.allocator, selection_states[selection_index]);
                try block_parents.append(builder.allocator, selection_merge_labels[selection_index]);
            }
            incoming = try mergeIncomingStates(
                builder,
                labels[block.index],
                block_incoming.items,
                block_parents.items,
            );
        } else {
            try builder.emit(&builder.body, 248, &.{labels[block.index]}); // OpLabel
            incoming = try mergeState(
                builder,
                graph,
                states,
                exit_labels,
                block.index,
                labels[block.index],
            );
        }
        builder.restore(incoming);
        if (block.index == 0) try builder.initializeStageInputs();

        const first: usize = block.first_instruction;
        const end: usize = first + block.instruction_count;
        const last = instructions[end - 1];
        for (instructions[first..end]) |inst| {
            if (inst.opcode.isBranch() or inst.opcode.isProgramEnd() or inst.opcode == .s_setpc_b64) continue;
            try lowerDiagnosed(builder, inst);
        }
        states[block.index] = builder.snapshot();
        try builder.emit(&builder.body, 249, &.{exit_labels[block.index]}); // OpBranch
        try builder.emit(&builder.body, 248, &.{exit_labels[block.index]}); // OpLabel

        if (last.opcode.isProgramEnd()) {
            try builder.returnFromShader(); // OpReturn
        } else if (last.opcode == .s_setpc_b64 or last.opcode.isCall()) {
            if (setpcSuccessor(graph, block.index)) |target| {
                try builder.emit(&builder.body, 249, &.{structuredEdgeLabel(
                    graph,
                    dominators,
                    labels,
                    selection_merge_labels,
                    block.index,
                    target,
                )});
            } else {
                try builder.exportNggLdsRecord();
                try builder.returnFromShader(); // hardware NGG continuation becomes the stage return
            }
        } else if (last.opcode == .s_branch) {
            const target = graph.blockForPc(last.branch_target) orelse return Error.UnsupportedControlFlow;
            try builder.emit(&builder.body, 249, &.{structuredEdgeLabel(
                graph,
                dominators,
                labels,
                selection_merge_labels,
                block.index,
                target,
            )}); // OpBranch
        } else if (last.opcode.isBranch()) {
            const selection_index = structuredSelectionIndex(graph, block.index);
            const branch_info = if (selection_index) |index| blk: {
                const selection = graph.selections.items[index];
                break :blk .{
                    selection.condition,
                    selection.branch_when,
                    selection.branch_successor,
                    selection.fallthrough_successor,
                    selection_merge_labels[index],
                };
            } else blk: {
                const condition_info = directBranchCondition(last.opcode) orelse return Error.UnsupportedControlFlow;
                const target = graph.blockForPc(last.branch_target) orelse return Error.UnsupportedControlFlow;
                if (block.index + 1 >= graph.blocks.items.len or terminal_merge_labels[block.index] == 0) {
                    return Error.UnsupportedControlFlow;
                }
                break :blk .{
                    condition_info[0],
                    condition_info[1],
                    target,
                    block.index + 1,
                    terminal_merge_labels[block.index],
                };
            };
            var condition = try structuredCondition(builder, branch_info[0]);
            if (!branch_info[1]) {
                const inverted = builder.id();
                try builder.emit(&builder.body, 168, &.{ builder.bool_type, inverted, condition }); // OpLogicalNot
                condition = inverted;
            }
            try builder.emit(&builder.body, 247, &.{ branch_info[4], 0 }); // OpSelectionMerge
            try builder.emit(&builder.body, 250, &.{
                condition,
                if (selection_index != null)
                    structuredEdgeLabel(graph, dominators, labels, selection_merge_labels, block.index, branch_info[2])
                else
                    labels[branch_info[2]],
                if (selection_index != null)
                    structuredEdgeLabel(graph, dominators, labels, selection_merge_labels, block.index, branch_info[3])
                else
                    labels[branch_info[3]],
            });
        } else if (block.index + 1 < graph.blocks.items.len) {
            try builder.emit(&builder.body, 249, &.{structuredEdgeLabel(
                graph,
                dominators,
                labels,
                selection_merge_labels,
                block.index,
                block.index + 1,
            )});
        } else {
            return Error.UnsupportedControlFlow;
        }
    }
    for (terminal_merge_labels) |label| {
        if (label == 0) continue;
        try builder.emit(&builder.body, 248, &.{label}); // OpLabel
        try builder.emit(&builder.body, 255, &.{}); // OpUnreachable
    }
}

fn assemble(allocator: std.mem.Allocator, builder: *Builder, options: Options) Error!Module {
    var words: std.ArrayList(u32) = .empty;
    errdefer words.deinit(allocator);
    try words.appendSlice(allocator, &.{
        0x0723_0203,
        0x0001_0500,
        0x0050_4300,
        builder.next_id,
        0,
    });
    try appendInstruction(allocator, &words, 17, &.{1}); // OpCapability Shader
    if (builder.zero_position_clip_output != 0 or builder.depth_clip_output != 0) try appendInstruction(allocator, &words, 17, &.{32});

    if (builder.layer_variable != 0 and (options.stage == .vertex or options.layer_varying_location == null)) {
        try appendInstruction(allocator, &words, 17, &.{if (options.stage == .vertex) @as(u32, 5254) else 2});
    }
    if (options.tessellation_inputs != null) try appendInstruction(allocator, &words, 17, &.{3}); // Tessellation
    if (builder.uses_nonuniform_sampled_images or builder.uses_nonuniform_storage_buffers) {
        try appendInstruction(allocator, &words, 17, &.{5301}); // ShaderNonUniform
    }
    if (builder.uses_nonuniform_storage_buffers) {
        try appendInstruction(allocator, &words, 17, &.{5308}); // StorageBufferArrayNonUniformIndexing
    }
    if (builder.uses_nonuniform_sampled_images) {
        try appendInstruction(allocator, &words, 17, &.{5307}); // SampledImageArrayNonUniformIndexing
    }
    if (builder.float64_type != 0) {
        try appendInstruction(allocator, &words, 17, &.{10}); // OpCapability Float64
    }
    if (builder.uses_image_float32_atomic_min_max) {
        try appendInstruction(allocator, &words, 17, &.{5612}); // AtomicFloat32MinMaxEXT
    }
    try appendInstruction(allocator, &words, 17, &.{61}); // OpCapability GroupNonUniform
    try appendInstruction(allocator, &words, 17, &.{64}); // OpCapability GroupNonUniformBallot
    if (builder.uses_group_arithmetic) {
        try appendInstruction(allocator, &words, 17, &.{63}); // GroupNonUniformArithmetic
    }
    if (builder.uses_group_shuffle) {
        try appendInstruction(allocator, &words, 17, &.{65}); // OpCapability GroupNonUniformShuffle
    }
    if (builder.uses_group_quad) {
        try appendInstruction(allocator, &words, 17, &.{68}); // GroupNonUniformQuad
    }
    if (builder.uses_group_shuffle_relative) {
        try appendInstruction(allocator, &words, 17, &.{66}); // OpCapability GroupNonUniformShuffleRelative
    }
    if (builder.uses_image_query) {
        try appendInstruction(allocator, &words, 17, &.{50}); // OpCapability ImageQuery
    }
    if (builder.sampled_image_arrays[2] != 0) {
        try appendInstruction(allocator, &words, 17, &.{45}); // SampledCubeArray
    }
    if (builder.uses_image_gather_extended) {
        try appendInstruction(allocator, &words, 17, &.{25}); // OpCapability ImageGatherExtended
    }
    if (builder.fragment_per_vertex_mask != 0) {
        try appendInstruction(allocator, &words, 17, &.{5284}); // FragmentBarycentricKHR
    }
    for (options.storage_images) |binding| {
        if (!storageImageNeedsExtendedFormats(binding.format)) continue;
        try appendInstruction(allocator, &words, 17, &.{49}); // OpCapability StorageImageExtendedFormats
        break;
    }
    if (builder.layer_variable != 0 and options.stage == .vertex) {
        const name = "SPV_EXT_shader_viewport_index_layer\x00";
        var encoded: [name.len / 4]u32 = undefined;
        for (&encoded, 0..) |*word, index| word.* = std.mem.readInt(u32, name[index * 4 ..][0..4], .little);
        try appendInstruction(allocator, &words, 10, &encoded);
    }
    if (builder.fragment_per_vertex_mask != 0) {
        const name = "SPV_KHR_fragment_shader_barycentric\x00\x00";
        var encoded: [name.len / 4]u32 = undefined;
        for (&encoded, 0..) |*word, index| word.* = std.mem.readInt(u32, name[index * 4 ..][0..4], .little);
        try appendInstruction(allocator, &words, 10, &encoded);
    }
    if (builder.uses_image_float32_atomic_min_max) {
        try appendInstruction(allocator, &words, 10, &.{
            0x5f56_5053, // "SPV_"
            0x5f54_5845, // "EXT_"
            0x6461_6873, // "shad"
            0x615f_7265, // "er_a"
            0x696d_6f74, // "tomi"
            0x6c66_5f63, // "c_fl"
            0x5f74_616f, // "oat_"
            0x5f6e_696d, // "min_"
            0x0078_616d, // "max\0"
        }); // OpExtension SPV_EXT_shader_atomic_float_min_max
    }
    if (builder.uses_nonuniform_sampled_images or builder.uses_nonuniform_storage_buffers) {
        try appendInstruction(allocator, &words, 10, &.{ 0x5f565053, 0x5f545845, 0x63736564, 0x74706972, 0x695f726f, 0x7865646e, 0x00676e69 }); // SPV_EXT_descriptor_indexing
    }
    // ExtInstImport must precede OpMemoryModel when PackHalf2x16 (etc.) is used.
    if (builder.glsl_std_450 != 0) {
        // "GLSL.std.450" null-terminated, padded to 4-word alignment.
        try appendInstruction(allocator, &words, 11, &.{
            builder.glsl_std_450,
            0x4c53_4c47, // 'GLSL'
            0x6474_732e, // '.std'
            0x3035_342e, // '.450'
            0x0000_0000, // NUL pad
        });
    }
    try appendInstruction(allocator, &words, 14, &.{ 0, 1 }); // OpMemoryModel Logical GLSL450
    var entry_point: std.ArrayList(u32) = .empty;
    defer entry_point.deinit(allocator);
    try entry_point.appendSlice(allocator, &.{ if (options.tessellation_inputs != null) 2 else @intFromEnum(options.stage), builder.main_function, 0x6e69_616d, 0 });
    if (builder.storage_array != 0) try entry_point.append(allocator, builder.storage_array);
    if (builder.scalar_buffer != 0) try entry_point.append(allocator, builder.scalar_buffer);
    if (builder.gds_memory != 0) try entry_point.append(allocator, builder.gds_memory);
    if (builder.dispatcher_status != 0) try entry_point.append(allocator, builder.dispatcher_status);
    if (builder.sampler_array != 0) try entry_point.append(allocator, builder.sampler_array);
    for (builder.sampled_image_arrays) |sampled_image_array| {
        if (sampled_image_array != 0) try entry_point.append(allocator, sampled_image_array);
    }
    if (builder.sampled_image_comparison_array != 0)
        try entry_point.append(allocator, builder.sampled_image_comparison_array);
    for (builder.storage_image_variables) |variable| {
        if (variable != 0) try entry_point.append(allocator, variable);
    }
    if (builder.workgroup_memory != 0) try entry_point.append(allocator, builder.workgroup_memory);
    if (builder.wave_scratch != 0) try entry_point.append(allocator, builder.wave_scratch);
    if (builder.wave_exchange_phase != 0) try entry_point.append(allocator, builder.wave_exchange_phase);
    if (builder.private_memory != 0) try entry_point.append(allocator, builder.private_memory);
    if (builder.fragment_valid_mask != 0) try entry_point.append(allocator, builder.fragment_valid_mask);
    // SPIR-V 1.4+ requires every statically used global, including Private
    // snapshots, in the entry-point interface. HLSL reflection otherwise
    // drops their declarations while the ES export still loads them.
    for (builder.ngg_lds_snapshots) |record| for (record) |snapshot| {
        if (snapshot != 0) try entry_point.append(allocator, snapshot);
    };
    for (builder.lane_spills.items) |spill| try entry_point.appendSlice(allocator, &.{ spill.value, spill.valid });
    for (builder.private_spills.items) |spill| {
        if (spill.declared) try entry_point.append(allocator, spill.pointer);
    }
    if (builder.local_invocation_index != 0) try entry_point.append(allocator, builder.local_invocation_index);
    if (builder.subgroup_local_invocation_id != 0) try entry_point.append(allocator, builder.subgroup_local_invocation_id);
    if (builder.workgroup_id_input != 0) try entry_point.append(allocator, builder.workgroup_id_input);
    if (builder.num_workgroups_input != 0) try entry_point.append(allocator, builder.num_workgroups_input);
    if (builder.local_invocation_id_input != 0) try entry_point.append(allocator, builder.local_invocation_id_input);
    if (builder.vertex_index_input != 0) try entry_point.append(allocator, builder.vertex_index_input);
    if (builder.instance_index_input != 0) try entry_point.append(allocator, builder.instance_index_input);
    if (builder.tess_coord_input != 0) try entry_point.append(allocator, builder.tess_coord_input);
    if (builder.patch_id_input != 0) try entry_point.append(allocator, builder.patch_id_input);
    if (builder.frag_coord_input != 0) try entry_point.append(allocator, builder.frag_coord_input);
    if (builder.front_face_input != 0) try entry_point.append(allocator, builder.front_face_input);
    if (builder.layer_variable != 0) try entry_point.append(allocator, builder.layer_variable);
    if (builder.layer_varying_output != 0) try entry_point.append(allocator, builder.layer_varying_output);
    for (builder.barycentric_inputs) |variable| if (variable != 0) {
        try entry_point.append(allocator, variable);
    };
    if (builder.position_output != 0) try entry_point.append(allocator, builder.position_output);
    if (builder.zero_position_clip_output != 0) try entry_point.append(allocator, builder.zero_position_clip_output);
    if (builder.depth_clip_output != 0) try entry_point.append(allocator, builder.depth_clip_output);
    if (builder.fragment_depth_output != 0) try entry_point.append(allocator, builder.fragment_depth_output);
    for (builder.color_outputs) |color_output| {
        if (color_output != 0) try entry_point.append(allocator, color_output);
    }
    if (builder.packed_feedback_buffer != 0) try entry_point.append(allocator, builder.packed_feedback_buffer);
    for (builder.parameter_variables) |variable| {
        if (variable != 0) try entry_point.append(allocator, variable);
    }
    try appendInstruction(allocator, &words, 15, entry_point.items);
    switch (options.stage) {
        .fragment => {
            try appendInstruction(allocator, &words, 16, &.{ builder.main_function, 7 }); // OriginUpperLeft
            if (builder.fragment_depth_output != 0)
                try appendInstruction(allocator, &words, 16, &.{ builder.main_function, 12 }); // DepthReplacing
        },
        .compute => {
            const physical = options.physical_local_size orelse options.local_size;
            try appendInstruction(allocator, &words, 16, &.{ builder.main_function, 17, physical[0], physical[1], physical[2] });
        },
        .vertex => {},
    }
    if (options.tessellation_inputs) |tess| {
        try appendInstruction(allocator, &words, 16, &.{ builder.main_function, @intFromEnum(tess.domain) });
        try appendInstruction(allocator, &words, 16, &.{ builder.main_function, @intFromEnum(tess.spacing) });
        try appendInstruction(allocator, &words, 16, &.{ builder.main_function, @intFromEnum(tess.order) });
    }
    try words.appendSlice(allocator, builder.annotations.items);
    try words.appendSlice(allocator, builder.declarations.items);
    try words.appendSlice(allocator, builder.helper_functions.items);
    try appendInstruction(allocator, &words, 54, &.{ builder.void_type, builder.main_function, 0, builder.function_type });
    try words.appendSlice(allocator, builder.body.items);
    try appendInstruction(allocator, &words, 56, &.{});
    return .{
        .words = try words.toOwnedSlice(allocator),
        .used_control_flow_fallback = builder.used_control_flow_fallback,
        .used_dispatcher = builder.used_dispatcher,
    };
}

fn opcodeUsesWritePredicate(opcode: isa.Opcode) bool {
    return switch (opcode) {
        .buffer_store_byte,
        .buffer_store_short,
        .buffer_store_byte_d16_hi,
        .buffer_store_short_d16_hi,
        .buffer_store_dword,
        .buffer_store_dwordx2,
        .buffer_store_dwordx3,
        .buffer_store_dwordx4,
        .buffer_store_format_x,
        .buffer_store_format_xy,
        .buffer_store_format_xyz,
        .buffer_store_format_xyzw,
        .buffer_store_format_d16_x,
        .buffer_store_format_d16_hi_x,
        .buffer_store_format_d16_xy,
        .buffer_store_format_d16_xyz,
        .buffer_store_format_d16_xyzw,
        .ds_write_b32,
        .ds_write2_b32,
        .ds_write_b64,
        .ds_write_b96,
        .ds_write_b128,
        .ds_write_addtid_b32,
        .ds_append,
        .ds_consume,
        .ds_ordered_count,
        .ds_inc_u32,
        .ds_inc_rtn_u32,
        .ds_dec_u32,
        .ds_dec_rtn_u32,
        .ds_mskor_b32,
        .ds_write_b8_d16_hi,
        .ds_write_b16_d16_hi,
        .ds_add_u32,
        .ds_add_u64,
        .ds_sub_u32,
        .ds_min_i32,
        .ds_min_u32,
        .ds_max_i32,
        .ds_max_u32,
        .ds_and_b32,
        .ds_or_b32,
        .ds_or_b64,
        .ds_xor_b32,
        => true,
        else => false,
    };
}

/// Translates the executable ALU/SDWA subset and forward scalar selections.
/// The writer fails explicitly for operations or control-flow shapes whose
/// semantics are not implemented; it never emits a placeholder guest shader.
pub fn translateIr(
    allocator: std.mem.Allocator,
    module: *const shader_ir.Module,
    options: Options,
) Error!Module {
    if (module.stage != .legalized) return Error.InvalidIrStage;
    return translateBackend(allocator, module.backendView(), options);
}

pub fn translateBackend(
    allocator: std.mem.Allocator,
    view: shader_ir.BackendView,
    options: Options,
) Error!Module {
    return translateInstructions(allocator, view.instructions, options);
}

/// Low-level SPIR-V backend entry point. Runtime callers normally arrive via
/// `translateIr`; this form remains public for backend unit tests and tools
/// which deliberately construct decoded instructions by hand.
pub fn translate(allocator: std.mem.Allocator, program: *const instruction.Program, options: Options) Error!Module {
    return translateInstructions(allocator, program.instructions.items, options);
}

fn translateInstructions(
    allocator: std.mem.Allocator,
    instructions: []const instruction.Instruction,
    options: Options,
) Error!Module {
    var effective = options;
    try @import("scalar_calls.zig").validate(instructions, false);
    const has_calls = @import("scalar_calls.zig").present(instructions);
    var has_predicated_write = false;
    var cross_half_read = false;
    var uses_gds = false;
    var scans_wave_mask = false;
    var uses_lds = false;
    var uses_barrier = false;
    var uses_wave_permute = false;
    for (effective.ngg_lds_exports) |ngg_export| {
        if (effective.stage == .vertex and effective.vertex_parameter_sources.len == 0 and ngg_export.target >= 0x20 and ngg_export.target < 0x40) {
            effective.parameter_mask |= @as(u32, 1) << @intCast(ngg_export.target - 0x20);
        }
    }
    for (instructions) |candidate| {
        if (effective.stage == .fragment and candidate.opcode == .exp and candidate.export_valid_mask)
            effective.uses_fragment_valid_mask = true;
        if (candidate.opcode == .v_readlane_b32) {
            if (constantWaveLane(candidate.src1)) |lane| cross_half_read = cross_half_read or lane >= 32;
        }
        uses_gds = uses_gds or candidate.gds;
        uses_barrier = uses_barrier or candidate.opcode == .s_barrier;
        const lane_permute = candidate.opcode == .ds_permute_b32 or candidate.opcode == .ds_bpermute_b32;
        uses_wave_permute = uses_wave_permute or lane_permute;
        uses_lds = uses_lds or (candidate.family == .ds and !candidate.gds and
            candidate.opcode != .ds_swizzle_b32 and !lane_permute);
        scans_wave_mask = scans_wave_mask or candidate.opcode == .s_bcnt1_i32_b64 or
            candidate.opcode == .s_ff1_i32_b64;
        if (candidate.dst.kind == .exec_lo or candidate.dst.kind == .exec_hi or
            std.mem.indexOf(u8, @tagName(candidate.opcode), "saveexec") != null)
        {
            effective.uses_execution_mask = true;
        }
        // Loop lowering retains a referenced EXEC pair in mutable registers,
        // even if the shader only saves it and never overwrites it. Testing
        // that restored mask still needs the invocation's lane identity.
        const sources = candidate.sources();
        for (sources.slice()) |source_op| {
            if (dppNeedsLane(source_op)) effective.uses_lane_identity = true;
            if (effective.stage == .compute and (source_op.kind == .exec_lo or source_op.kind == .exec_hi))
                effective.uses_lane_identity = true;
        }
        if (candidate.opcode == .v_writelane_b32 or candidate.opcode == .v_readlane_b32 or
            candidate.opcode == .v_permlane16_b32 or candidate.opcode == .v_permlanex16_b32 or
            (effective.vertex_mbcnt_stride == null and
                (candidate.opcode == .v_mbcnt_lo_u32_b32 or candidate.opcode == .v_mbcnt_hi_u32_b32)) or
            candidate.opcode == .ds_swizzle_b32 or
            candidate.opcode == .ds_permute_b32 or
            candidate.opcode == .ds_bpermute_b32)
        {
            effective.uses_lane_identity = true;
        }
        if (effective.stage == .compute and
            (candidate.opcode == .ds_write_addtid_b32 or candidate.opcode == .ds_read_addtid_b32))
        {
            effective.uses_lane_identity = true;
        }
        has_predicated_write = has_predicated_write or opcodeUsesWritePredicate(candidate.opcode);
        // Some system compute kernels use LDS while COMPUTE_PGM_RSRC2 reports
        // LDS_SIZE=0.  Hardware still exposes a small default LDS window to
        // these kernels (and they program M0 with their effective bound).
        // Keep a conservative 4 KiB fallback, matching the window used by the
        // reference implementation, so a legitimate DS access is not rejected
        // before the shader can run.
        if (effective.stage == .compute and effective.workgroup_memory_size_bytes == 0 and
            candidate.family == .ds and !candidate.gds and !lane_permute)
        {
            effective.workgroup_memory_size_bytes = 4096;
        }
        if (effective.stage != .compute and effective.private_memory_size_bytes == 0 and
            candidate.family == .ds and !candidate.gds and !lane_permute)
        {
            // Graphics stages cannot expose SPIR-V Workgroup storage, but
            // compiler-generated spill/fill and mesh staging still use the DS
            // opcodes. Per-invocation Private storage retains the surrounding
            // shader instead of dropping every draw that contains one.
            effective.private_memory_size_bytes = 32 * 1024;
        }
        switch (effective.stage) {
            .vertex => if (effective.vertex_parameter_sources.len == 0 and candidate.opcode == .exp and candidate.export_target >= 0x20) {
                effective.parameter_mask |= @as(u32, 1) << @intCast(candidate.export_target - 0x20);
            },
            .fragment => {
                if (effective.allow_fragment_barycentric and candidate.opcode == .v_interp_mov_f32 and
                    candidate.src1.kind == .integer_inline_constant and candidate.src1.value < 32)
                {
                    const attribute = candidate.src1.value;
                    const control = if (attribute < effective.fragment_input_controls.len) effective.fragment_input_controls[attribute] else attribute;
                    const bit = @as(u32, 1) << @intCast(attribute);
                    if (control & 0x400 == 0 or effective.fragment_custom_interpolation_mask & bit != 0)
                        effective.fragment_per_vertex_mask |= bit;
                }
                if (candidate.opcode == .exp and candidate.export_target < 8) {
                    effective.color_export_mask |= @as(u8, 1) << @intCast(candidate.export_target);
                }
                if (candidate.opcode == .exp and candidate.export_target == 8 and candidate.export_enable & 1 != 0)
                    effective.uses_fragment_depth = true;
                if (effective.infer_fragment_parameter_mask) switch (candidate.opcode) {
                    .v_interp_p1_f32, .v_interp_p2_f32, .v_interp_mov_f32 => {
                        if (candidate.src1.kind == .integer_inline_constant and candidate.src1.value < 32) {
                            effective.parameter_mask |= @as(u32, 1) << @intCast(candidate.src1.value);
                        }
                    },
                    else => {},
                };
            },
            .compute => {},
        }
    }
    effective.fragment_per_vertex_mask &= effective.parameter_mask;
    effective.uses_lane_identity = effective.uses_lane_identity or effective.uses_execution_mask or
        (effective.uses_execution_mask and has_predicated_write);
    const invocation_count = @as(u64, effective.local_size[0]) * effective.local_size[1] * effective.local_size[2];
    // Single-wave kernels that count or scan masks need physical EXEC bits,
    // including buffer-based compaction without any GDS instructions.
    // Per-invocation predicates turn a sparse mask into 64 active lanes,
    // publishing unwritten records as valid output.
    // Multi-wave GDS kernels retain their existing path until their global
    // wave operations can participate in the converged dispatcher as well.
    const single_wave_mask_scan = invocation_count == 64 and scans_wave_mask and effective.uses_execution_mask;
    // Wave-synchronous LDS scans also cross the host's 32-lane subgroup
    // boundary. Keep scalar branches uniform across the complete guest wave
    // so every invocation reaches the rendezvous before each LDS access.
    const single_wave_lds = invocation_count == 64 and uses_lds;
    // A larger workgroup can initialize LDS under lane-zero EXEC and then
    // consume it after S_BARRIER without a constant upper-half READLANE.
    // Its scalar branches still belong to complete guest waves, and its
    // barriers must rendezvous waves that take different control-flow paths.
    const workgroup_lds_barrier = uses_lds and uses_barrier;
    if (!effective.wave32 and effective.stage == .compute and invocation_count >= 64 and invocation_count <= 1024 and invocation_count % 64 == 0 and (cross_half_read or uses_gds or single_wave_mask_scan or single_wave_lds or uses_wave_permute or workgroup_lds_barrier) and (!uses_gds or invocation_count == 64)) {
        effective.wave64_workgroup = true;
        effective.uses_lane_identity = true;
        effective.uses_execution_mask = true;
    }
    if (effective.wave32 and effective.stage == .compute and uses_lds and uses_barrier and
        invocation_count >= 32 and invocation_count <= 1024 and invocation_count % 32 == 0)
    {
        effective.wave32_workgroup = true;
        effective.uses_lane_identity = true;
        effective.uses_execution_mask = true;
    }
    var builder = try Builder.init(allocator, effective);
    builder.architectural_pc = has_calls;
    var builder_alive = true;
    defer if (builder_alive) builder.deinit();
    try builder.configureLaneSpills(instructions);
    var graph = try control_flow.buildInstructionsWithBarriers(allocator, instructions, builder.converged_workgroup_dispatch);
    defer graph.deinit(allocator);
    const relative_move_bounds = try relative_moves.analyze(allocator, instructions, &graph);
    defer allocator.free(relative_move_bounds);
    builder.relative_move_bounds = relative_move_bounds;
    if (effective.scalarize_private_spills) try builder.configurePrivateSpills(instructions, &graph);
    const lane_mask_scans = if (effective.stage == .fragment and !effective.wave32)
        try @import("lane_mask_provenance.zig").scanPcs(allocator, instructions, &graph)
    else
        try allocator.alloc(u32, 0);
    defer allocator.free(lane_mask_scans);
    builder.lane_mask_scan_pcs = lane_mask_scans;
    const fragment_min_pcs = if (effective.normalize_fragment_min and effective.stage == .fragment and !effective.wave32)
        try @import("fragment_min.zig").scan(allocator, instructions, &graph)
    else
        try allocator.alloc(@import("fragment_min.zig").Reduction, 0);
    defer allocator.free(fragment_min_pcs);
    builder.fragment_min_pcs = fragment_min_pcs;
    const local_vcc_pcs = if (effective.wave64_workgroup or effective.wave32_workgroup)
        try @import("local_vcc.zig").scanPcs(allocator, instructions, &graph)
    else
        try allocator.alloc(u32, 0);
    defer allocator.free(local_vcc_pcs);
    builder.local_vcc_pcs = local_vcc_pcs;
    // NGG exports can consume synthetic register operands absent from this
    // instruction stream. Keep their masks until the proof includes those
    // implicit observers as well as the decoded instructions.
    const unobserved_vector_pcs = if (effective.omit_unobserved_exec_selects and !builder.converged_workgroup_dispatch and effective.ngg_lds_exports.len == 0)
        try @import("inactive_vector_values.zig").scanPcs(allocator, instructions, &graph)
    else
        try allocator.alloc(u32, 0);
    defer allocator.free(unobserved_vector_pcs);
    builder.unobserved_vector_pcs = unobserved_vector_pcs;
    if (builder.converged_workgroup_dispatch or has_calls) {
        try translateDispatcher(&builder, instructions, &graph);
    } else if (graph.blocks.items.len == 1) {
        // A single guest wave executes LDS instructions in order. On a
        // 32-lane host it spans two independently scheduled subgroups, so
        // their shared-memory accesses need an explicit rendezvous. A
        // straight-line block guarantees every invocation reaches it.
        builder.synchronize_wave64_lds = effective.stage == .compute and !effective.wave32 and
            @as(u64, effective.local_size[0]) * effective.local_size[1] * effective.local_size[2] == 64;
        try builder.emit(&builder.body, 248, &.{builder.label});
        try builder.initializeStageInputs();
        for (instructions) |inst| try lowerDiagnosed(&builder, inst);
        try builder.returnFromShader();
    } else {
        var branch_loop_plan = if ((effective.structure_branch_loops or
            (effective.structure_short_fragment_loops and effective.stage == .fragment)) and !effective.report_dispatcher_exhaustion)
            try @import("branch_loops.zig").analyze(allocator, instructions, &graph)
        else
            null;
        if (branch_loop_plan) |plan| {
            if (!effective.structure_branch_loops and !@import("branch_loops.zig").shortFragmentLoop(instructions, &graph, plan)) {
                allocator.free(plan);
                branch_loop_plan = null;
            }
        }
        defer if (branch_loop_plan) |plan| allocator.free(plan);
        const structured_result = if (branch_loop_plan) |plan|
            translateBranchLoops(&builder, instructions, &graph, plan)
        else if (graph.back_edge_count == 0)
            translateStructured(&builder, instructions, &graph)
        else
            translateStructuredLoops(&builder, instructions, &graph);
        structured_result catch |err| {
            if (err != Error.UnsupportedControlFlow) return err;
            // Structured lowering may already have created labels before
            // discovering an unsupported shape. Restart so the dispatcher
            // (and the linear fallback) do not refer to IDs whose defining
            // instructions were discarded.
            builder.deinit();
            builder_alive = false;
            builder = try Builder.init(allocator, effective);
            builder_alive = true;
            builder.lane_mask_scan_pcs = lane_mask_scans;
            builder.fragment_min_pcs = fragment_min_pcs;
            builder.local_vcc_pcs = local_vcc_pcs;
            builder.unobserved_vector_pcs = unobserved_vector_pcs;
            builder.relative_move_bounds = relative_move_bounds;
            try builder.configureLaneSpills(instructions);
            if (effective.scalarize_private_spills) try builder.configurePrivateSpills(instructions, &graph);
            translateDispatcher(&builder, instructions, &graph) catch |dispatch_err| {
                if (dispatch_err != Error.UnsupportedControlFlow) return dispatch_err;
                if (!effective.allow_control_flow_fallback) return err;
                builder.deinit();
                builder_alive = false;
                builder = try Builder.init(allocator, effective);
                builder_alive = true;
                builder.lane_mask_scan_pcs = lane_mask_scans;
                builder.fragment_min_pcs = fragment_min_pcs;
                builder.local_vcc_pcs = local_vcc_pcs;
                builder.relative_move_bounds = relative_move_bounds;
                try builder.configureLaneSpills(instructions);
                builder.used_control_flow_fallback = true;
                try builder.emit(&builder.body, 248, &.{builder.label});
                try builder.initializeStageInputs();
                for (instructions) |inst| {
                    if (inst.opcode.isBranch()) continue;
                    try lowerDiagnosed(&builder, inst);
                }
                try builder.returnFromShader();
            };
        };
    }
    return assemble(allocator, &builder, effective);
}

fn containsOpcode(words: []const u32, wanted: u16) bool {
    return words.len >= 5 and instructionStreamContainsOpcode(words[5..], wanted);
}

fn instructionStreamContainsOpcode(words: []const u32, wanted: u16) bool {
    var index: usize = 0;
    while (index < words.len) {
        const first = words[index];
        if (@as(u16, @truncate(first)) == wanted) return true;
        const count = first >> 16;
        if (count == 0) return false;
        index += count;
    }
    return false;
}

fn containsDecoration(words: []const u32, decoration: u32, literal: u32) bool {
    var index: usize = 5;
    while (index < words.len) {
        const first = words[index];
        const word_count: usize = first >> 16;
        if (word_count < 2 or index + word_count > words.len) return false;
        if (@as(u16, @truncate(first)) == 71 and word_count >= 4 and words[index + 2] == decoration and words[index + 3] == literal) return true;
        index += word_count;
    }
    return false;
}

fn containsOpcodeWithFirstOperand(words: []const u32, wanted: u16, wanted_operand: u32) bool {
    var index: usize = 5;
    while (index < words.len) {
        const first = words[index];
        const word_count: usize = first >> 16;
        if (word_count < 2 or index + word_count > words.len) return false;
        if (@as(u16, @truncate(first)) == wanted and words[index + 1] == wanted_operand) return true;
        index += word_count;
    }
    return false;
}

fn expectPhiParentsArePredecessors(words: []const u32) !void {
    const Edge = struct { source: u32, target: u32 };
    const PhiParent = struct { block: u32, parent: u32 };
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(std.testing.allocator);
    var phi_parents: std.ArrayList(PhiParent) = .empty;
    defer phi_parents.deinit(std.testing.allocator);

    var current_label: u32 = 0;
    var index: usize = 5;
    while (index < words.len) {
        const first = words[index];
        const word_count: usize = first >> 16;
        try std.testing.expect(word_count != 0 and index + word_count <= words.len);
        const opcode: u16 = @truncate(first);
        switch (opcode) {
            248 => current_label = words[index + 1], // OpLabel
            249 => try edges.append(std.testing.allocator, .{ // OpBranch
                .source = current_label,
                .target = words[index + 1],
            }),
            250 => { // OpBranchConditional
                try edges.append(std.testing.allocator, .{ .source = current_label, .target = words[index + 2] });
                try edges.append(std.testing.allocator, .{ .source = current_label, .target = words[index + 3] });
            },
            251 => { // OpSwitch
                try edges.append(std.testing.allocator, .{ .source = current_label, .target = words[index + 2] });
                var target_index = index + 4;
                while (target_index < index + word_count) : (target_index += 2) {
                    try edges.append(std.testing.allocator, .{ .source = current_label, .target = words[target_index] });
                }
            },
            245 => { // OpPhi
                var parent_index = index + 4;
                while (parent_index < index + word_count) : (parent_index += 2) {
                    try phi_parents.append(std.testing.allocator, .{
                        .block = current_label,
                        .parent = words[parent_index],
                    });
                }
            },
            else => {},
        }
        index += word_count;
    }

    for (phi_parents.items) |phi| {
        var found = false;
        for (edges.items) |edge| {
            if (edge.source == phi.parent and edge.target == phi.block) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
}

fn countOpcode(words: []const u32, wanted: u16) usize {
    var count: usize = 0;
    var index: usize = 5;
    while (index < words.len) {
        const first = words[index];
        if (@as(u16, @truncate(first)) == wanted) count += 1;
        const word_count = first >> 16;
        if (word_count == 0) break;
        index += word_count;
    }
    return count;
}

fn firstInstructionOperand(words: []const u32, wanted: u16, operand_index: usize) ?u32 {
    var index: usize = 5;
    while (index < words.len) {
        const first = words[index];
        const count: usize = @intCast(first >> 16);
        if (@as(u16, @truncate(first)) == wanted and operand_index + 1 < count) {
            return words[index + operand_index + 1];
        }
        if (count == 0) return null;
        index += count;
    }
    return null;
}

test "straight-line vector ALU translates to a SPIR-V function" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255, // v_mov_b32 v0, literal
        0x3f80_0000,
        (@as(u32, 3) << 25) | (@as(u32, 1) << 17) | 256, // v_add_f32 v1, v0, v0
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute, .local_size = .{ 8, 1, 1 } });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 0x0723_0203), module.words[0]);
    try std.testing.expectEqual(@as(u32, 0x0001_0500), module.words[1]);
    try std.testing.expect(containsOpcode(module.words, 129)); // OpFAdd
    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "typed IR pipeline feeds SPIR-V emission" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255,
        0x3f80_0000,
        (@as(u32, 3) << 25) | (@as(u32, 1) << 17) | 256,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var ir_module = try shader_ir.lower(std.testing.allocator, &program);
    defer ir_module.deinit(std.testing.allocator);
    var module = try translateIr(
        std.testing.allocator,
        &ir_module,
        .{ .stage = .compute, .local_size = .{ 8, 1, 1 } },
    );
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(shader_ir.PipelineStage.legalized, ir_module.stage);
    try std.testing.expect(ir_module.optimization.constant_folds >= 2);
    try std.testing.expect(ir_module.optimization.dead_instructions >= 1);
    try std.testing.expect(!containsOpcode(module.words, 129)); // dead OpFAdd
}

test "VOP1 signed I4 interpolation offset converts to fractional float" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7e0e_1c84, // v_cvt_off_f32_i4 v7, -4 -> -0.25
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectEqual(isa.Opcode.v_cvt_off_f32_i4, program.instructions.items[0].opcode);

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 195)); // OpShiftRightArithmetic (sign extension)
    try std.testing.expect(containsOpcode(module.words, 111)); // OpConvertSToF
    try std.testing.expect(containsOpcode(module.words, 136)); // OpFDiv
}

test "compute hardware SGPR holes are deterministic zero masks" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .sop2,
        .opcode = .s_and_b64,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .sgpr, .reg = 34 },
        .src1 = .{ .kind = .sgpr, .reg = 38 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 4, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 199)); // OpBitwiseAnd
}

test "float transcendental VOP1 operations use explicit SPIR-V math" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src_count = 1,
    });
    inline for ([_]isa.Opcode{
        .v_rndne_f32, .v_trunc_f32, .v_floor_f32, .v_ceil_f32, .v_fract_f32,
        .v_sin_f32,   .v_cos_f32,   .v_exp_f32,   .v_log_f32,  .v_sqrt_f32,
        .v_rsq_f32,
    }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index + 1) },
            .src0 = .{ .kind = .vgpr, .reg = 0 },
            .src_count = 1,
        });
    }
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_rcp_f32,
        .dst = .{ .kind = .vgpr, .reg = 12 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    // One explicit libm call per op, plus FAbs in each of SIN and COS for the
    // exact quarter-turn correction added in c6a980c.
    try std.testing.expectEqual(@as(usize, 13), countOpcode(module.words, 12)); // OpExtInst
    try std.testing.expect(containsOpcode(module.words, 136)); // OpFDiv
}

test "VOP3 ldexp lowers the Tetris tone-mapping instruction" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 11) << 17) | (@as(u32, 1) << 9) | 255, // v_mov_b32 v11, literal
        0x3f80_0000,
        0xd762_011e,
        0x0001_850b,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectEqual(isa.Opcode.v_ldexp_f32, program.instructions.items[1].opcode);
    try std.testing.expectEqual(@as(i32, -2), program.instructions.items[1].src1.signed_val);

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, 53), firstInstructionOperand(module.words, 12, 3));
}

test "VOP3 cube coordinate operations lower the Tetris environment shader" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    inline for ([_]isa.Opcode{
        .v_cubeid_f32,
        .v_cubesc_f32,
        .v_cubetc_f32,
        .v_cubema_f32,
    }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index + 3) },
            .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
            .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 2.0)) },
            .src2 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 3.0)) },
            .src_count = 3,
        });
    }
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 190)); // OpFOrdGreaterThanEqual
    try std.testing.expect(containsOpcode(module.words, 184)); // OpFOrdLessThan
    try std.testing.expect(containsOpcode(module.words, 167)); // OpLogicalAnd
    try std.testing.expect(containsOpcode(module.words, 169)); // OpSelect
    try std.testing.expect(containsOpcode(module.words, 133)); // OpFMul
}

test "literal MAD conversions and min-max lower explicitly" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_madak_f32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 2.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 3.0)) },
        .src2 = .{ .kind = .literal_constant, .value = @bitCast(@as(f32, 4.0)) },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_u32_f32,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_min_u32,
        .dst = .{ .kind = .vgpr, .reg = 3 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 64, .signed_val = 64 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 133)); // OpFMul
    try std.testing.expect(containsOpcode(module.words, 129)); // OpFAdd
    try std.testing.expect(containsOpcode(module.words, 109)); // OpConvertFToU
    try std.testing.expect(containsOpcode(module.words, 12)); // UMin via OpExtInst
}

test "scalar integer min-max lower and update SCC" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    for ([_]isa.Opcode{ .s_min_u32, .s_max_u32, .s_min_i32, .s_max_i32 }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .sgpr, .reg = @intCast(index) },
            .src0 = .{ .kind = .integer_inline_constant, .value = 7, .signed_val = 7 },
            .src1 = .{ .kind = .integer_inline_constant, .value = 11, .signed_val = 11 },
            .src_count = 2,
        });
    }
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 12)); // GLSL min/max
    try std.testing.expect(containsOpcode(module.words, 176)); // OpULessThan
    try std.testing.expect(containsOpcode(module.words, 172)); // OpUGreaterThan
    try std.testing.expect(containsOpcode(module.words, 177)); // OpSLessThan
    try std.testing.expect(containsOpcode(module.words, 173)); // OpSGreaterThan
}

test "signed high multiply and floor conversion lower explicitly" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mul_hi_i32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .literal_constant, .value = @bitCast(@as(i32, -7)) },
        .src1 = .{ .kind = .integer_inline_constant, .value = 3, .signed_val = 3 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_flr_i32_f32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, -1.25)) },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 177)); // OpSLessThan
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 169)); // OpSelect
    try std.testing.expect(countOpcode(module.words, 130) >= 2); // OpISub
    try std.testing.expect(containsOpcode(module.words, 12)); // GLSL Floor
    try std.testing.expect(containsOpcode(module.words, 110)); // OpConvertFToS
}

test "fused multiply-add uses GLSL Fma" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_fma_f32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 2.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 4.0)) },
        .src2 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, -1.0)) },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 12));
    try std.testing.expect(!containsOpcode(module.words, 133)); // no separate multiply
    try std.testing.expect(!containsOpcode(module.words, 129)); // no separate add
}

test "FP64 vector normalization lowers through paired VGPRs" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_f64_i32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 9, .signed_val = 9 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_rsq_f64,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_f64_i32,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 3, .signed_val = 3 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mul_f64,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_fma_f64,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .vgpr, .reg = 2 },
        .src2 = .{ .kind = .vgpr, .reg = 0, .negate = true },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_f32_f64,
        .dst = .{ .kind = .vgpr, .reg = 4 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 10)); // Float64
    try std.testing.expect(containsOpcode(module.words, 111)); // OpConvertSToF
    try std.testing.expect(containsOpcode(module.words, 115)); // OpFConvert
    try std.testing.expect(containsOpcode(module.words, 124)); // OpBitcast pairs
    try std.testing.expect(containsOpcode(module.words, 127)); // OpFNegate
    try std.testing.expect(containsOpcode(module.words, 133)); // OpFMul f64
}

test "FP64 translation respects the device feature gate" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cvt_f64_i32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    try std.testing.expectError(
        Error.UnsupportedOpcode,
        translate(std.testing.allocator, &program, .{ .stage = .compute, .allow_float64 = false }),
    );
}

test "floating destination clamp and output modifier lower after arithmetic" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mul_f32,
        .dst = .{ .kind = .vgpr, .reg = 0, .clamp = true, .omod = 1 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 0.25)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 4.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 133)); // multiply plus OMOD x2
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 12)); // FClamp
}

test "three-input float min max and median lower explicitly" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    inline for ([_]isa.Opcode{ .v_min3_f32, .v_max3_f32, .v_med3_f32 }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index) },
            .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
            .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 2.0)) },
            .src2 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 4.0)) },
            .src_count = 3,
        });
    }
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 8), countOpcode(module.words, 12)); // min3/max3: two, med3: four
}

test "bitfield insert lowers to mask select operations" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_bfi_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .literal_constant, .value = 0x00ff_00ff },
        .src1 = .{ .kind = .literal_constant, .value = 0x1234_5678 },
        .src2 = .{ .kind = .literal_constant, .value = 0xabcd_ef01 },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 199)); // OpBitwiseAnd
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 200)); // OpNot
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 197)); // OpBitwiseOr
}

test "scalar bitfield mask lowers the Tetris shader instruction" {
    const decoder = @import("decoder.zig");
    // s_bfm_b32 vcc_lo, 8, 22; s_endpgm
    const code = [_]u32{ 0x926a_9688, 0xbf81_0000 };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectEqual(isa.Opcode.s_bfm_b32, program.instructions.items[0].opcode);

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 199)); // OpBitwiseAnd
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 196)); // OpShiftLeftLogical
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 130)); // OpISub
}

test "scalar bitfield extract unpacks its SOP2 control operand" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_bfe_u32,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .literal_constant, .value = 0xf000_0000 },
        .src1 = .{ .kind = .literal_constant, .value = 0x8_0018 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 194)); // OpShiftRightLogical
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 199)); // OpBitwiseAnd
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 203)); // OpBitFieldUExtract
}

test "64-bit scalar bitfield extract writes both result dwords" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_bfe_u64,
        .dst = .{ .kind = .sgpr, .reg = 2 },
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src1 = .{ .kind = .literal_constant, .value = 0x20_0018 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 201)); // mask halves
    try std.testing.expect(countOpcode(module.words, 169) >= 5); // selects for shift/count halves
    try std.testing.expect(countOpcode(module.words, 199) >= 5); // masks plus extraction
}

test "vector comparison writes VCC for a following conditional mask" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cmp_le_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 0.5)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cndmask_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 2 },
        .src2 = .{ .kind = .vcc_lo },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 188)); // OpFOrdLessThanEqual
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 169)); // mask and cndmask selects
}

test "64-bit scalar mask operations lower both register halves" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_nand_b64,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .integer_inline_constant, .value = 7, .signed_val = 7 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 3, .signed_val = 3 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_andn2_b64,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .vcc_lo },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_cselect_b64,
        .dst = .{ .kind = .sgpr, .reg = 2 },
        .src0 = .{ .kind = .vcc_lo },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 199)); // two NAND and two ANDN2 halves
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 200)); // NAND results and ANDN2 rhs
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 169)); // 64-bit CSELECT halves
}

test "and-saveexec preserves the old mask and lowers the new mask" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cmp_eq_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_and_saveexec_b64,
        .dst = .{ .kind = .sgpr, .reg = 44 },
        .src0 = .{ .kind = .vcc_lo },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_mov_b64,
        .dst = .{ .kind = .exec_lo },
        .src0 = .{ .kind = .sgpr, .reg = 44 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 199)); // two EXEC halves
}

test "zero register delta accepts a high mask register" {
    const same = try Builder.consecutiveRegister(.{ .kind = .vcc_hi }, 0);
    try std.testing.expectEqual(isa.OperandKind.vcc_hi, same.kind);
}

test "graphics Wave32 SDWA comparison can write VCC_HI without a register pair" {
    const code = [_]u32{ 0x7c0862f9, 0x0686eb25 };
    var program = instruction.Program{ .code = &code, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, try @import("vector_alu.zig").decodeVopc(0, &code, 0));
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    try std.testing.expectEqual(isa.OperandKind.vcc_hi, program.instructions.items[0].dst.kind);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment, .wave32 = true });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(countOpcode(module.words, 186) != 0);
}

test "vector shifts and low unsigned multiply lower to SPIR-V arithmetic" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);

    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 16, .signed_val = 16 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src_count = 1,
    });
    inline for ([_]isa.Opcode{
        .v_lshr_b32,
        .v_lshrrev_b32,
        .v_ashr_i32,
        .v_ashrrev_i32,
        .v_lshl_b32,
        .v_lshlrev_b32,
        .v_mul_lo_u32,
    }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index + 2) },
            .src0 = .{ .kind = .vgpr, .reg = 0 },
            .src1 = .{ .kind = .vgpr, .reg = 1 },
            .src_count = 2,
        });
    }
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 194)); // OpShiftRightLogical
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 195)); // OpShiftRightArithmetic
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 196)); // OpShiftLeftLogical
    try std.testing.expect(containsOpcode(module.words, 132)); // OpIMul
}

test "24-bit vector multiply masks or sign extends its inputs" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    inline for ([_]isa.Opcode{ .v_mul_u32_u24, .v_mul_i32_i24 }, 0..) |opcode, index| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = .v_mov_b32,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index * 2) },
            .src0 = .{ .kind = .integer_inline_constant, .value = 3, .signed_val = 3 },
            .src_count = 1,
        });
        try program.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index * 2 + 1) },
            .src0 = .{ .kind = .vgpr, .reg = @intCast(index * 2) },
            .src1 = .{ .kind = .integer_inline_constant, .value = 7, .signed_val = 7 },
            .src_count = 2,
        });
    }
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 132)); // OpIMul
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 199)); // unsigned masks
    try std.testing.expect(countOpcode(module.words, 195) >= 2); // signed extension
}

test "instruction prefetch is a translation no-op" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbfa0_0001, // s_inst_prefetch 1
        0xbf81_0000, // s_endpgm
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "S_CLAUSE preserves each buffer load in SPIR-V" {
    const decoder = @import("decoder.zig");
    const allocator = std.testing.allocator;
    var code = [_]u32{
        0, // S_CLAUSE with a varying clause length
        0xe030_0000, 0x8001_0000, // buffer_load_dword v0, s[4:7], offset:0
        0xe030_0004, 0x8001_0100, // buffer_load_dword v1, s[4:7], offset:4
        0xe030_0008, 0x8001_0200, // buffer_load_dword v2, s[4:7], offset:8
        0xe030_000c, 0x8001_0300, // buffer_load_dword v3, s[4:7], offset:12
        0xbf81_0000, // s_endpgm
    };
    const options = Options{
        .stage = .compute,
        .storage_buffers = &.{.{ .resource_sgpr = 4, .descriptor_index = 0 }},
    };
    var plain = try decoder.decodeProgram(allocator, code[1..]);
    defer plain.deinit(allocator);
    var expected = try translate(allocator, &plain, options);
    defer expected.deinit(allocator);
    try std.testing.expect(countOpcode(expected.words, 61) >= 4); // OpLoad

    for ([_]u32{ 0xbfa1_0001, 0xbfa1_0002, 0xbfa1_0003 }) |word| {
        code[0] = word;
        var program = try decoder.decodeProgram(allocator, &code);
        defer program.deinit(allocator);
        const clause = program.instructions.items[0];
        try std.testing.expectEqual(.s_clause, clause.opcode);
        try std.testing.expectEqual(1, clause.src_count);
        try std.testing.expectEqual(word & 0xffff, clause.src0.value);
        var module = try translate(allocator, &program, options);
        defer module.deinit(allocator);
        try std.testing.expectEqualSlices(u32, expected.words, module.words);
    }
}

test "trap waitcnt-depctr and packed f16 add lower" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbf92_0000, // s_trap
        0xbfa3_0000, // s_waitcnt_depctr
        0xcc0f_0002, // v_pk_add_f16 v2, s0, s1
        0x0002_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 129)); // OpFAdd on unpacked f16 pair
    try std.testing.expect(containsOpcode(module.words, 253));
}

test "packed f16 multiply applies VOP3P clamp per component" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7e0a_02ff, // v_mov_b32 v5, 0x38003800
        0x3800_3800,
        0xcc10_c00f, // v_pk_mul_f16 v15, v5, v5 clamp
        0x1802_0b05,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 133)); // component multiply
    try std.testing.expect(countOpcode(module.words, 12) >= 6); // unpack/pack plus two FClamp
}

test "permlane mix and image resinfo lower" {
    const decoder = @import("decoder.zig");
    const permlane_code = [_]u32{
        0xd777_0001, // v_permlane16_b32 v1, v0, s0, s1
        0x0002_0000,
        0xbf81_0000,
    };
    var permlane_program = try decoder.decodeProgram(std.testing.allocator, &permlane_code);
    defer permlane_program.deinit(std.testing.allocator);
    var permlane_module = try translate(std.testing.allocator, &permlane_program, .{ .stage = .compute });
    defer permlane_module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(permlane_module.words, 345)); // OpGroupNonUniformShuffle

    const resinfo_code = [_]u32{
        0xf038_0f00, // image_get_resinfo dim:2d dmask:xyzw
        0x0040_0000,
        0xbf81_0000,
    };
    var resinfo_program = try decoder.decodeProgram(std.testing.allocator, &resinfo_code);
    defer resinfo_program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
    }};
    var resinfo_module = try translate(std.testing.allocator, &resinfo_program, .{
        .stage = .compute,
        .sampled_images = &images,
    });
    defer resinfo_module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(resinfo_module.words, 103)); // OpImageQuerySizeLod
}

test "packed integer add and mad mix lower" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xcc02_0002, // v_pk_add_i16 v2, s0, s1
        0x0002_0000,
        0xcc21_0003, // v_mad_mixlo_f16 v3, s0, s1, s2
        0x0004_0200,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 128)); // OpIAdd
    try std.testing.expect(containsOpcode(module.words, 12)); // GLSL Fma / pack
}

test "vertex MBCNT can count both mask halves from the original vertex index" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xd765_0005, 0x0001_00c1, // v5 = mbcnt_lo(-1, 0)
        0xd766_0005, 0x0002_0ac1, // v5 = mbcnt_hi(-1, v5)
        0xf800_08cf, 0x0505_0505, // exp pos0
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var options = Options{ .stage = .vertex, .vertex_index_vgpr = 5 };
    var native = try translate(std.testing.allocator, &program, options);
    defer native.deinit(std.testing.allocator);
    try std.testing.expect(containsDecoration(native.words, 11, 41));
    options.vertex_mbcnt_stride = 0;
    var indexed = try translate(std.testing.allocator, &program, options);
    defer indexed.deinit(std.testing.allocator);
    try std.testing.expect(!containsDecoration(indexed.words, 11, 41));
    try std.testing.expect(containsDecoration(indexed.words, 11, 42));
    try std.testing.expectEqual(@as(usize, 2), countOpcode(indexed.words, 205));
    options.vertex_mbcnt_stride = 4;
    var instanced = try translate(std.testing.allocator, &program, options);
    defer instanced.deinit(std.testing.allocator);
    try std.testing.expect(!containsDecoration(instanced.words, 11, 41));
    try std.testing.expect(containsDecoration(instanced.words, 11, 43));
    try std.testing.expect(countOpcode(instanced.words, 132) > countOpcode(indexed.words, 132));
    options.vertex_index_vgpr = null;
    try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, options));
}

test "clamped MIX and first half writes above v63 lower without reading an undefined VGPR" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xcc21_8002, 0x0c09_e6f2, // clamped MIXLO with inline constants
        0xcc21_4067, 0x0a00_d4ff, 0x0000_acb8, // first write to v103
        0xcc21_c00c, 0x1202_566a, // clamped MIXLO with VCC
        0xcc22_8068, 0x0c09_e6f2, // first write to the high half of v104
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    var clamps: usize = 0;
    var index: usize = 5;
    while (index < module.words.len) {
        const word = module.words[index];
        const len = word >> 16;
        try std.testing.expect(len > 0 and index + len <= module.words.len);
        if (word & 0xffff == 12 and len >= 5 and module.words[index + 4] == 43) clamps += 1;
        index += len;
    }
    try std.testing.expectEqual(@as(usize, 3), clamps);
}

test "scalar bit scan popcount and quad mask lower" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbe80_1500, // s_flbit_i32_b32 s0, s0
        0xbe80_1400, // s_ff1_i32_b64 s0, s0
        0xbe80_1600, // s_flbit_i32_b64 s0, s0
        0xbe80_1000, // s_bcnt1_i32_b64 s0, s0
        0xbe80_2d00, // s_quadmask_b64 s0, s0
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 205)); // OpBitCount
    try std.testing.expect(containsOpcode(module.words, 12)); // FindILsb / FindUMsb
}

test "Yotei f16 exec compare and 64-bit LDS mask operations lower" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7df9_00f9, 0x8605_0005, // v_cmpx_nle_f16 exec, v5, v5 SDWA
        0xd928_0000, 0x0000_0307, // ds_or_b64 v7, v[3:4]
        0xbe82_1c6a, // s_bitset0_b64 s[2:3], vcc_lo
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .workgroup_memory_size_bytes = 4096,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 241)); // OpAtomicOr
    try std.testing.expect(containsOpcode(module.words, 199)); // OpBitwiseAnd
}

test "Yotei 64-bit LDS add lowers through 32-bit atomics and carry" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xd900_0000, 0x0000_0307, // ds_add_u64 v7, v[3:4]
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .workgroup_memory_size_bytes = 4096,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 234)); // OpAtomicIAdd
    try std.testing.expect(containsOpcode(module.words, 176)); // OpULessThan carry
}

test "vector class compare and 64-bit equality lower" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cmp_class_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_cmp_eq_i64,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .vgpr, .reg = 4 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 170)); // OpIEqual
}

test "fragment depth-compare sample uses Dref explicit lod" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf0bc_0f08, // image_sample_c_lz dim:2d dmask:xyzw
        0x0040_0200,
        0xf800_080f,
        0x0504_0302,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expect(program.instructions.items[0].image_sample_flags.compare);
    try std.testing.expect(program.instructions.items[0].image_sample_flags.level_zero);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 90)); // OpImageSampleDrefExplicitLod
}

test "buffer float atomics lower through a guarded compare-exchange loop" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .buffer_atomic_fmin,
        .family = .mubuf,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .vgpr, .reg = 1 },
        .src1 = .{ .kind = .sgpr, .reg = 4 },
        .src2 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 3,
        .globally_coherent = true,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 4, .descriptor_index = 0, .extent_bytes = 16 }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 227)); // OpAtomicLoad
    try std.testing.expect(containsOpcode(module.words, 230)); // OpAtomicCompareExchange
    try std.testing.expect(!containsOpcode(module.words, 228)); // no non-RMW atomic store
    try std.testing.expect(containsOpcode(module.words, 246)); // OpLoopMerge
}

test "native vector shift-add masks its shift and adds the third source" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xd746_0000,
        @as(u32, 129) | (@as(u32, 130) << 9) | (@as(u32, 131) << 18),
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 199)); // OpBitwiseAnd
    try std.testing.expect(containsOpcode(module.words, 196)); // OpShiftLeftLogical
    try std.testing.expect(containsOpcode(module.words, 128)); // OpIAdd
}

test "native vector unsigned SAD lowers absolute difference plus addend" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xd55d_0005,
        @as(u32, 16) | (@as(u32, 128) << 9) | (@as(u32, 256 + 5) << 18),
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .vertex });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 176)); // OpULessThan
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 130)); // OpISub
    try std.testing.expect(containsOpcode(module.words, 169)); // OpSelect
    try std.testing.expect(containsOpcode(module.words, 128)); // OpIAdd
}

test "vertex system value and position export lower to a stage interface" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x06) << 9) | 256, // v_cvt_f32_u32 v1, v0
        (@as(u32, 0x3f) << 25) | (@as(u32, 2) << 17) | (@as(u32, 0x01) << 9) | 255,
        0,
        (@as(u32, 0x3f) << 25) | (@as(u32, 3) << 17) | (@as(u32, 0x01) << 9) | 255,
        0,
        (@as(u32, 0x3f) << 25) | (@as(u32, 4) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f80_0000,
        0xf800_08cf, // exp pos0, v1, v2, v3, v4 done
        0x0403_0201,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad VertexIndex
    try std.testing.expect(containsOpcode(module.words, 112)); // OpConvertUToF
    try std.testing.expect(containsOpcode(module.words, 80)); // OpCompositeConstruct
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore Position

    var flipped = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
        .flip_vertex_y = true,
    });
    defer flipped.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), countOpcode(module.words, 127));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(flipped.words, 127)); // OpFNegate
    try std.testing.expectError(error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = .fragment, .flip_vertex_y = true }));

    var converted = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
        .convert_negative_one_to_one_depth = true,
    });
    defer converted.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(converted.words, 129)); // OpFAdd z + w
    try std.testing.expect(containsOpcode(converted.words, 133)); // OpFMul by 0.5

    const transform: VertexDepthTransform = .{ .scale = 1, .offset = 0, .negative_one_to_one = true };
    var clamped = try translate(std.testing.allocator, &program, .{ .stage = .vertex, .vertex_depth_transform = transform });
    defer clamped.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(clamped.words, 131)); // Far plane W - Z.
    try std.testing.expect(!containsOpcode(clamped.words, 133)); // No lossy 0.5 depth rebasing.
    try std.testing.expectError(error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = .fragment, .vertex_depth_transform = transform }));
    try std.testing.expectError(error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = .vertex, .vertex_depth_transform = transform, .convert_negative_one_to_one_depth = true }));
    try std.testing.expectError(error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = .vertex, .vertex_depth_transform = transform, .clip_zero_position = true }));
    try std.testing.expectError(error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = .vertex, .vertex_depth_transform = .{ .scale = std.math.nan(f32), .offset = 0, .negative_one_to_one = true } }));
}

test "GETPC SETPC continuation still exports position" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_getpc_b64,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .word_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .s_add_u32,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 8 },
        .src_count = 2,
        .word_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .opcode = .s_setpc_b64,
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src_count = 1,
        .word_count = 1,
    });
    inline for (.{ 0, 1, 2, 3 }) |component| {
        try program.instructions.append(std.testing.allocator, .{
            .pc = 12 + component * 4,
            .opcode = .v_cvt_f32_i32,
            .dst = .{ .kind = .vgpr, .reg = component },
            .src0 = .{ .kind = .vgpr, .reg = 5 },
            .src_count = 1,
            .word_count = 1,
        });
    }
    try program.instructions.append(std.testing.allocator, .{
        .pc = 28,
        .opcode = .exp,
        .export_target = 0x0c,
        .export_enable = 0xf,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 2 },
        .src3 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 4,
        .word_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 36, .opcode = .s_endpgm, .word_count = 1 });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
    });
    defer module.deinit(std.testing.allocator);
    // The vertex prolog initializes Position and the export overwrites it.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 62)); // OpStore Position
}

test "merged NGG vertex prolog reaches its position export" {
    // The shape a Gen5 vertex program actually arrives in: it runs as the ES
    // half of a merged NGG wave, reads the wave description out of a hardware
    // SGPR that is not user data, and takes its vertex id from V5 rather than
    // from the attribute-fetch VGPR.
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    // s_bfe_u32 vcc_lo, s3, 0x80008 — unpack the merged wave info.
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_bfe_u32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .sgpr, .reg = 3 },
        .src1 = .{ .kind = .literal_constant, .value = 0x8_0008 },
        .src_count = 2,
    });
    // The primitive export a merged wave issues before its vertex work.
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 20,
        .export_enable = 0x1,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
    });
    inline for (.{ 0, 1, 2, 3 }) |component| {
        try program.instructions.append(std.testing.allocator, .{
            .opcode = .v_cvt_f32_i32,
            .dst = .{ .kind = .vgpr, .reg = component },
            .src0 = .{ .kind = .vgpr, .reg = 5 },
            .src_count = 1,
        });
    }
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 0x0c,
        .export_enable = 0xf,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 2 },
        .src3 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
    });
    defer module.deinit(std.testing.allocator);

    // The wave-info read no longer rejects the program, the primitive export is
    // dropped rather than translated, and the position still reaches Vulkan.
    // Prolog zero-init, then the position export.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 62)); // OpStore Position
    try std.testing.expect(containsOpcode(module.words, 111)); // OpConvertSToF from V5
    // Position, VertexIndex and InstanceIndex are decorated: a vertex prolog
    // selects between the latter two, so neither may be left undefined.
    try std.testing.expectEqual(@as(usize, 3), countOpcode(module.words, 71)); // OpDecorate BuiltIn
}

test "vertex PARAM export and fragment interpolation share a location" {
    var vertex = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer vertex.deinit(std.testing.allocator);
    for (0..4) |component| {
        try vertex.instructions.append(std.testing.allocator, .{
            .opcode = .v_mov_b32,
            .dst = .{ .kind = .vgpr, .reg = @intCast(component) },
            .src0 = .{ .kind = .literal_constant, .value = @bitCast(@as(f32, @floatFromInt(component))) },
            .src_count = 1,
        });
    }
    try vertex.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 0x20,
        .export_enable = 0xf,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 2 },
        .src3 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 4,
    });
    try vertex.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var vertex_module = try translate(std.testing.allocator, &vertex, .{ .stage = .vertex });
    defer vertex_module.deinit(std.testing.allocator);

    var fragment = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer fragment.deinit(std.testing.allocator);
    inline for (.{ isa.Opcode.v_interp_p1_f32, isa.Opcode.v_interp_p2_f32 }) |opcode| {
        try fragment.instructions.append(std.testing.allocator, .{
            .opcode = opcode,
            .dst = .{ .kind = .vgpr, .reg = 4 },
            .src0 = .{ .kind = .vgpr, .reg = 4 },
            .src1 = .{ .kind = .integer_inline_constant, .value = 0 }, // ATTR0
            .src2 = .{ .kind = .integer_inline_constant, .value = 0 }, // channel X
            .src_count = 3,
        });
    }
    try fragment.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var fragment_module = try translate(std.testing.allocator, &fragment, .{ .stage = .fragment });
    defer fragment_module.deinit(std.testing.allocator);

    // Both modules declare Location 0. The VS stores PARAM0 and VINTRP loads
    // and extracts ATTR0 in the PS instead of manufacturing screen-space UVs.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(vertex_module.words, 71)); // OpDecorate
    try std.testing.expectEqual(@as(usize, 3), countOpcode(vertex_module.words, 62)); // initialize Position/PARAM0, then export PARAM0
    // The fragment program exports no color, so only FragCoord and the ATTR0
    // input are decorated; the color output is created on first EXP.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(fragment_module.words, 71)); // OpDecorate
    try std.testing.expectEqual(@as(usize, 2), countOpcode(fragment_module.words, 61)); // OpLoad
    try std.testing.expectEqual(@as(usize, 2), countOpcode(fragment_module.words, 81)); // OpCompositeExtract
}

test "pixel input control maps VINTRP attribute to vertex PARAM location" {
    var fragment = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer fragment.deinit(std.testing.allocator);
    try fragment.instructions.appendSlice(std.testing.allocator, &.{
        .{
            .opcode = .v_interp_mov_f32,
            .dst = .{ .kind = .vgpr, .reg = 0 },
            .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
            .src1 = .{ .kind = .integer_inline_constant, .value = 0 }, // ATTR0
            .src2 = .{ .kind = .integer_inline_constant, .value = 0 },
            .src_count = 3,
        },
        .{ .opcode = .s_endpgm },
    });
    const controls = [_]u32{0x402}; // PARAM2 + FLAT_SHADE
    var module = try translate(std.testing.allocator, &fragment, .{
        .stage = .fragment,
        .fragment_input_controls = &controls,
    });
    defer module.deinit(std.testing.allocator);

    var location_variable: u32 = 0;
    var saw_flat = false;
    var index: usize = 5;
    while (index < module.words.len) {
        const word_count: usize = @intCast(module.words[index] >> 16);
        if (word_count == 0 or index + word_count > module.words.len) break;
        if (@as(u16, @truncate(module.words[index])) == 71) { // OpDecorate
            if (word_count == 4 and module.words[index + 2] == 30 and module.words[index + 3] == 2) {
                location_variable = module.words[index + 1];
            }
            if (word_count == 3 and module.words[index + 2] == 14 and
                module.words[index + 1] == location_variable and location_variable != 0)
            {
                saw_flat = true;
            }
        }
        index += word_count;
    }
    try std.testing.expect(location_variable != 0);
    try std.testing.expect(saw_flat);
    // Backends opt into explicit hardware defaults. They have no input
    // Location or rasterizer load, even when standalone inference sees ATTR0.
    fragment.instructions.items[0].src0.value = 2;
    for (0..4) |preset| {
        var defaults: [32]?u2 = @splat(null);
        defaults[0] = @intCast(preset);
        var constant_module = try translate(std.testing.allocator, &fragment, .{
            .stage = .fragment,
            .fragment_default_values = defaults,
        });
        defer constant_module.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), countOpcode(constant_module.words, 61));
        var cursor: usize = 5;
        while (cursor < constant_module.words.len) {
            const count: usize = constant_module.words[cursor] >> 16;
            try std.testing.expect(count != 0);
            if (@as(u16, @truncate(constant_module.words[cursor])) == 71 and count == 4)
                try std.testing.expect(constant_module.words[cursor + 2] != 30);
            cursor += count;
        }
    }
}

/// One indexed buffer access, encoded the way the hardware spells it.
fn testMubuf(opcode: u7, byte_offset: u12, data: u8, address: u8, resource: u8) [2]u32 {
    return .{
        0xe000_0000 | (@as(u32, opcode) << 18) | (1 << 13) | byte_offset,
        (0x80 << 24) | (@as(u32, resource / 4) << 16) | (@as(u32, data) << 8) | address,
    };
}

test "one V# SGPR can select different buffers at different instruction PCs" {
    const decoder = @import("decoder.zig");
    const code = testMubuf(0x0c, 0, 1, 0, 4) ++
        testMubuf(0x0c, 0, 2, 0, 4) ++ [_]u32{0xbf81_0000};
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    const storage = [_]StorageBufferBinding{
        .{ .resource_sgpr = 4, .descriptor_index = 0, .instruction_pc = 0, .stride = 12, .extent_bytes = 48 },
        .{ .resource_sgpr = 4, .descriptor_index = 1, .instruction_pc = 8, .stride = 8, .extent_bytes = 32 },
    };
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 0,
        .storage_buffers = &storage,
        .descriptor_array_length = 2,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(countOpcode(module.words, 65) >= 2); // OpAccessChain
}

test "attribute provenance preserves a guest-selected MUBUF index" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.appendSlice(std.testing.allocator, &.{
        .{
            .pc = 0,
            .opcode = .v_mov_b32,
            .dst = .{ .kind = .vgpr, .reg = 0 },
            // A merged prolog can select InstanceIndex into this temporary.
            .src0 = .{ .kind = .vgpr, .reg = 8 },
            .src_count = 1,
        },
        .{
            .pc = 4,
            .family = .mubuf,
            .opcode = .buffer_load_dword,
            .dst = .{ .kind = .vgpr, .reg = 1 },
            .src0 = .{ .kind = .vgpr, .reg = 0 },
            .src1 = .{ .kind = .sgpr, .reg = 4 },
            .src2 = .{ .kind = .integer_inline_constant, .value = 0 },
            .src_count = 3,
            .index_enable = true,
        },
        .{ .pc = 8, .opcode = .s_endpgm },
    });
    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .use_vertex_index = true,
        .stride = 4,
        .extent_bytes = 16,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .vertex_index_vgpr = 5,
        .storage_buffers = &storage,
        .descriptor_array_length = 1,
    });
    defer module.deinit(std.testing.allocator);

    var vertex_index_variable: u32 = 0;
    var word: usize = 5;
    while (word < module.words.len) {
        const word_count: usize = module.words[word] >> 16;
        const opcode: u16 = @truncate(module.words[word]);
        if (opcode == 71 and word_count >= 4 and
            module.words[word + 2] == 11 and module.words[word + 3] == 42)
        {
            vertex_index_variable = module.words[word + 1];
            break;
        }
        word += word_count;
    }
    try std.testing.expect(vertex_index_variable != 0);

    var builtin_loads: usize = 0;
    word = 5;
    while (word < module.words.len) {
        const word_count: usize = module.words[word] >> 16;
        const opcode: u16 = @truncate(module.words[word]);
        if (opcode == 61 and word_count >= 4 and
            module.words[word + 3] == vertex_index_variable)
        {
            builtin_loads += 1;
        }
        word += word_count;
    }
    // Exactly the ABI seed into v5. The MUBUF itself must read v0.
    try std.testing.expectEqual(@as(usize, 1), builtin_loads);
}

fn testSop1(opcode: u8, destination: u8, source: u9) u32 {
    return 0xbe80_0000 | (@as(u32, destination) << 16) | (@as(u32, opcode) << 8) | source;
}

test "physical compute shape rejects changed invocation counts and invalid dimensions" {
    var program = try @import("decoder.zig").decodeProgram(std.testing.allocator, &.{0xbf810000});
    defer program.deinit(std.testing.allocator);
    for ([_][3]u32{ .{ 128, 1, 1 }, .{ 0, 1, 256 }, .{ 65536, 65536, 65536 } }) |physical| {
        try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, .{
            .stage = .compute,
            .local_size = .{ 1, 1, 256 },
            .physical_local_size = physical,
        }));
    }
    try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .physical_local_size = .{ 1, 1, 1 },
    }));
}

test "an indexed copy is held to its buffer bounds and its execution mask" {
    // The shape of nearly every compute kernel a title dispatches: each lane
    // copies the element its own index names. What is established here is the
    // two rules around that — a lane reading past the end of its source is
    // given zero, a lane writing past the end of its destination is ignored,
    // and lanes the mask has switched off do neither.
    const decoder = @import("decoder.zig");
    const code =
        [_]u32{testSop1(0x04, 126, 128 + 15)} ++ // s_mov_b64 exec, 15 -> lanes 0..3
        testMubuf(0x0c, 0, 1, 0, 8) ++ // v1 <- source[lane]
        testMubuf(0x1c, 0, 1, 0, 12) ++ // destination[lane] <- v1
        testMubuf(0x0c, 16, 2, 0, 8) ++ // v2 <- past the end of the source
        testMubuf(0x1c, 32, 2, 0, 12) ++ // destination past its end <- v2
        [_]u32{0xbf81_0000};

    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    const storage = [_]StorageBufferBinding{
        .{ .resource_sgpr = 8, .descriptor_index = 0, .stride = 4, .extent_bytes = 16 },
        .{ .resource_sgpr = 12, .descriptor_index = 1, .stride = 4, .extent_bytes = 32 },
    };
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 16, 1, 1 },
        .storage_buffers = &storage,
        .descriptor_array_length = 2,
        // The index each lane copies by is its own invocation id, which the
        // hardware places in v0 before the kernel starts.
        .compute_inputs = .{ .local_invocation_id_components = 1 },
    });
    defer module.deinit(std.testing.allocator);

    // A bound turns every access into a question, and the answers are chosen
    // and branched on rather than assumed.
    try std.testing.expect(containsOpcode(module.words, 176)); // OpULessThan
    try std.testing.expect(containsOpcode(module.words, 169)); // OpSelect
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
    // The mask is answered per lane, which means reading which lane this is.
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad LocalInvocationIndex
    try std.testing.expect(containsOpcode(module.words, 171)); // OpINotEqual
    try std.testing.expect(containsOpcode(module.words, 167)); // OpLogicalAnd
}

test "live descriptor extent guards access without a static extent" {
    // A caller that has not recovered a stable descriptor size leaves the
    // compile-time extent empty. The shader still queries the descriptor's
    // live Vulkan range, so streamed buffer sizes remain safe without becoming
    // part of the generated module or pipeline key.
    const decoder = @import("decoder.zig");
    const code =
        [_]u32{ (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x01) << 9) | 255, 7 } ++
        testMubuf(0x1c, 0, 1, 0, 8) ++ [_]u32{0xbf81_0000};
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    const storage = [_]StorageBufferBinding{
        .{ .resource_sgpr = 8, .descriptor_index = 0, .stride = 4 },
    };
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
        .descriptor_array_length = 1,
        .compute_inputs = .{ .local_invocation_id_components = 1 },
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(containsOpcode(module.words, 68)); // OpArrayLength
    try std.testing.expect(containsOpcode(module.words, 176)); // OpULessThan
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
}

test "fragment MRT0 export lowers to location zero" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f80_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x01) << 9) | 255,
        0,
        (@as(u32, 0x3f) << 25) | (@as(u32, 2) << 17) | (@as(u32, 0x01) << 9) | 255,
        0,
        (@as(u32, 0x3f) << 25) | (@as(u32, 3) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f80_0000,
        0xf800_080f, // exp mrt0, v0, v1, v2, v3 done
        0x0302_0100,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 80)); // OpCompositeConstruct
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore MRT0
    try std.testing.expectEqual(@as(u32, 4), @intFromEnum(Stage.fragment));
}

test "fragment MRT0 and MRT1 export distinct color locations" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 0,
        .export_enable = 0xf,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 2 },
        .src3 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 4,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 1,
        .export_enable = 0xf,
        .export_done = true,
        .src0 = .{ .kind = .vgpr, .reg = 4 },
        .src1 = .{ .kind = .vgpr, .reg = 5 },
        .src2 = .{ .kind = .vgpr, .reg = 6 },
        .src3 = .{ .kind = .vgpr, .reg = 7 },
        .src_count = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 62)); // OpStore MRT0 and MRT1
    try std.testing.expectEqual(@as(usize, 3), countOpcode(module.words, 71)); // FragCoord + Location 0 + Location 1

    var options = Options{ .stage = .fragment };
    options.color_export_locations[1] = 0;
    try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, options));
    options.dual_source_blend = true;
    var dual = try translate(std.testing.allocator, &program, options);
    defer dual.deinit(std.testing.allocator);
    try std.testing.expect(containsDecoration(dual.words, 30, 0));
    try std.testing.expect(!containsDecoration(dual.words, 30, 1));
    try std.testing.expect(containsDecoration(dual.words, 32, 0));
    try std.testing.expect(containsDecoration(dual.words, 32, 1));
    try std.testing.expectEqual(@as(usize, 2), countOpcode(dual.words, 62));
    options.color_export_types[1] = .uint32;
    try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, options));
}

test "fragment EXEC restore from an unavailable hardware SGPR is a no-op" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        testSop1(0x04, 126, 12), // s_mov_b64 exec, s[12:13]
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "fragment M0 setup from an unavailable hardware SGPR is a no-op" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        testSop1(0x03, 124, 12), // s_mov_b32 m0, s12
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "fragment image samples support combined descriptors and a separate sampler array" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        0xf080_0f08, // image_sample dim:2d dmask:xyzw v2, v[0:1], s[0:7], s[8:11]
        0x0040_0200,
        0xf800_080f, // exp mrt0, v2, v3, v4, v5 done
        0x0504_0302,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 3,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 25)); // OpTypeImage
    try std.testing.expect(containsOpcode(module.words, 27)); // OpTypeSampledImage
    try std.testing.expect(containsOpcode(module.words, 87)); // OpImageSampleImplicitLod
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81)); // RGBA extracts
    try std.testing.expect(!containsOpcode(module.words, 26));

    var split = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
        .separate_samplers = true,
    });
    defer split.deinit(std.testing.allocator);
    try std.testing.expect(containsDecoration(split.words, 33, sampler_descriptor_binding));
    try std.testing.expectEqual(@as(usize, 1), countOpcode(split.words, 26)); // OpTypeSampler
    try std.testing.expectEqual(@as(usize, 1), countOpcode(split.words, 86)); // OpSampledImage
    try std.testing.expect(containsOpcode(split.words, 87));
}

test "fragment image sample supports a three-dimensional descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf080_0f10, // image_sample dim:3d dmask:xyzw v2, v[0:2], s[0:7], s[8:11]
        0x0040_0200,
        0xf800_080f, // exp mrt0, v2, v3, v4, v5 done
        0x0504_0302,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .dimension = .three_d,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), firstInstructionOperand(module.words, 25, 2)); // Dim3D
    try std.testing.expect(containsOpcode(module.words, 87)); // OpImageSampleImplicitLod
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81)); // RGBA extracts
}

test "three-coordinate image sample follows a two-dimensional descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf080_0f10, // image_sample dim:3d dmask:xyzw v2, v[0:2], s[0:7], s[8:11]
        0x0040_0200,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .dimension = .two_d,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 2)); // Dim2D
    try std.testing.expect(containsOpcode(module.words, 87));
}

test "ambiguous DIM5 sample follows the materialized 3D descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf080_0f28, // image_sample dim:2d_array_alt, three coordinates
        0x0040_0200,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .dimension = .three_d,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), firstInstructionOperand(module.words, 25, 2)); // Dim3D
    try std.testing.expectEqual(@as(u32, 0), firstInstructionOperand(module.words, 25, 4)); // not arrayed
    try std.testing.expect(containsOpcode(module.words, 87));
}

test "DIM5 sample declares a two-dimensional array for an array descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf080_0f28, // image_sample dim:2d_array_alt, uv plus layer
        0x0040_0200,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .dimension = .two_d_array,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 2)); // Dim2D
    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 4)); // arrayed
    try std.testing.expect(containsOpcode(module.words, 87));
}

test "fragment image sample supports a cube descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf080_0f18, // image_sample dim:cube dmask:xyzw v2, v[0:2], s[0:7], s[8:11]
        0x0040_0200,
        0xf800_080f, // exp mrt0, v2, v3, v4, v5 done
        0x0504_0302,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .dimension = .cube,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 3), firstInstructionOperand(module.words, 25, 2)); // DimCube
    try std.testing.expect(containsOpcode(module.words, 87)); // OpImageSampleImplicitLod
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81));
}

test "fragment cube image sample accepts an explicit LOD address" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf090_071a, // image_sample_l dim:cube dmask:xyz v0, v[32:35], T#s8, S#s60
        0x01e2_0020,
        0x0023_2221,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 4), program.instructions.items[0].image_address_components);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 8,
        .sampler_sgpr = 60,
        .descriptor_index = 0,
        .dimension = .cube,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 3), firstInstructionOperand(module.words, 25, 2)); // DimCube
    try std.testing.expect(containsOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expect(!containsOpcode(module.words, 87));
}

test "fragment gather4 level zero writes four texels and preserves a packed offset" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        // v0 contains packed signed six-bit offsets x=-1, y=-1.
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x0000_3f3f,
        (@as(u32, 0x3f) << 25) | (@as(u32, 14) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 15) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        0xf15c_080a, // image_gather4_lz_o dim:2d dmask:w v[4:7], v0, NSA v14/v15
        0x0040_0400,
        0x0000_0f0e,
        0xf800_080f, // exp mrt0, v4, v5, v6, v7 done
        0x0706_0504,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .instruction_pc = 0x18,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 96)); // OpImageGather
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 25)); // ImageGatherExtended
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 202)); // signed X/Y offset extraction
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81)); // four gathered texels
}

test "compute gather4 level zero becomes four explicit mip-zero samples" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 8) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000, // v8 = 0.5
        (@as(u32, 0x3f) << 25) | (@as(u32, 9) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000, // v9 = 0.5
        0xf11c_0108, // image_gather4_lz dim:2d dmask:x v[0:3], v8, s[4:11], s[12:15]
        0x0061_0008,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 4,
        .sampler_sgpr = 12,
        .descriptor_index = 0,
        .instruction_pc = 0x10,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(!containsOpcode(module.words, 96)); // no derivative-dependent OpImageGather
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expectEqual(@as(u32, 0x2), firstInstructionOperand(module.words, 88, 4));
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 50)); // ImageQuery
    try std.testing.expect(!containsOpcodeWithFirstOperand(module.words, 17, 25)); // no Offset capability
    try std.testing.expect(countOpcode(module.words, 81) >= 6); // size and four sampled texels
}

test "array gather4 preserves the layer in compute and fragment stages" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{ 0xf11c_0428, 0x0061_0c29, 0xbf81_0000 };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 4,
        .sampler_sgpr = 12,
        .descriptor_index = 0,
        .instruction_pc = 0,
        .dimension = .two_d_array,
    }};
    for ([_]Stage{ .compute, .fragment }) |stage| {
        var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .sampled_images = &images });
        defer module.deinit(std.testing.allocator);
        if (stage == .compute) {
            try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 88));
            try std.testing.expect(!containsOpcode(module.words, 96));
        } else {
            try std.testing.expect(containsOpcode(module.words, 96));
        }
        try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 4)); // arrayed image
    }
}

test "compute comparison gather4 level zero compares four unfiltered texels" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf13c_010a, // image_gather4_c_lz dim:2d dmask:x, three NSA addresses
        0x00c3_000a,
        0x0000_0908,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 12,
        .sampler_sgpr = 24,
        .descriptor_index = 0,
        .instruction_pc = 0,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expect(!containsOpcode(module.words, 90)); // no comparison sampler needed
    try std.testing.expect(!containsOpcode(module.words, 97)); // no derivative-dependent OpImageDrefGather
}

test "comparison gather explicit LOD translates in compute and fragment stages" {
    const decoder = @import("decoder.zig");
    var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf130_010a, 0x00a3_0013, 0x0016_1a19, 0xbf81_0000 });
    defer program.deinit(std.testing.allocator);
    const bindings = [_]SampledImageBinding{.{ .resource_sgpr = 12, .sampler_sgpr = 20, .descriptor_index = 0, .depth_compare = 1 }};
    for ([_]Stage{ .compute, .fragment }) |stage| {
        var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .sampled_images = &bindings });
        defer module.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 88));
        try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 184));
        try std.testing.expect(containsOpcode(module.words, 106)); // query mip bound
        try std.testing.expect(!containsOpcode(module.words, 97));
    }
}

test "fragment sample level zero accepts a packed texel offset before NSA coordinates" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x0000_3f3f, // v0 = packed offset x=-1, y=-1
        (@as(u32, 0x3f) << 25) | (@as(u32, 14) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 15) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3f00_0000,
        0xf0dc_080a,
        0x0040_1100,
        0x0000_0f0e,
        0xf800_080f,
        0x1413_1211,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .instruction_pc = 0x18,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 202));
    // A dynamic texel offset cannot use ImageOperands ConstOffset, so the
    // coordinates are adjusted explicitly: split the packed offset (2), query
    // the image size (2), split the coordinates (2), then the dmask:w select.
    try std.testing.expectEqual(@as(usize, 7), countOpcode(module.words, 81)); // dmask:w
}

test "compute image sample level zero uses explicit lod" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3e80_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x01) << 9) | 255,
        0x3e80_0000,
        0xf09c_010a, // image_sample_lz dim:2d dmask:x v2, v[0:1], s[0:7], s[8:11]
        0x0040_0200,
        0x0000_0001, // NSA: the second coordinate is v1
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
        .instruction_pc = 0x10,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expect((firstInstructionOperand(module.words, 88, 0) orelse 0) != 0); // vec4 result type
    try std.testing.expect(!containsOpcode(module.words, 87)); // no derivative-dependent implicit LOD
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 81)); // dmask:x extract
}

test "vertex image sample level zero uses explicit lod" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf09c_0f08, // image_sample_lz dim:2d dmask:xyzw v2, v[0:1], s[0:7], s[8:11]
        0x0040_0200,
        0xf800_080f,
        0x0504_0302,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 8,
        .descriptor_index = 0,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expect(!containsOpcode(module.words, 87));
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81));
}

test "vertex image load fetches an integer texel through a sampled descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 0) << 17) | (@as(u32, 0x01) << 9) | 255,
        12,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 0x01) << 9) | 255,
        7,
        0xf000_0108, // image_load dim:2d dmask:x v6, v[0:1], T#s8
        0x0002_0600,
        0xf800_080f,
        0x0908_0706,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 8,
        .sampler_sgpr = 0,
        .descriptor_index = 0,
        .instruction_pc = 0x10,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .vertex,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 100)); // OpImage
    try std.testing.expect(containsOpcode(module.words, 95)); // OpImageFetch
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 81));
}

test "fragment image load fetches a three-dimensional sampled descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f12, // image_load dim:3d dmask:xyzw v4, NSA v[4,6,5], T#s0
        0x0000_0404,
        0x0000_0506,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 0,
        .descriptor_index = 0,
        .dimension = .three_d,
        .instruction_pc = 0,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), firstInstructionOperand(module.words, 25, 2)); // Dim3D
    try std.testing.expect(containsOpcode(module.words, 100)); // OpImage
    try std.testing.expect(containsOpcode(module.words, 95)); // OpImageFetch
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 81));
}

test "ordinary unsigned texture fetch preserves integer VGPR values" {
    const decoder = @import("decoder.zig");
    var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf0000108, 0, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    const binding = SampledImageBinding{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = .r8_uint };
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment, .sampled_images = &.{binding} });
    defer module.deinit(std.testing.allocator);
    const scalar = firstInstructionOperand(module.words, 25, 1).?; // OpTypeImage sampled component
    const fetch_type = firstInstructionOperand(module.words, 95, 0).?; // OpImageFetch result
    try std.testing.expectEqual(scalar, firstInstructionOperand(module.words, 81, 0).?);
    var i: usize = 5;
    while (i < module.words.len) : (i += module.words[i] >> 16) {
        if (@as(u16, @truncate(module.words[i])) == 23 and module.words[i + 1] == fetch_type) {
            try std.testing.expectEqualSlices(u32, &.{ scalar, 4 }, module.words[i + 2 ..][0..2]);
            return;
        }
    }
    return error.MissingFetchVectorType;
}

test "compute image load can fetch a compressed read-only sampled descriptor" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f08, // image_load dim:2d dmask:xyzw v0, v[0:1], s[0:7]
        0x0000_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]SampledImageBinding{.{
        .resource_sgpr = 0,
        .sampler_sgpr = 0,
        .descriptor_index = 0,
        .instruction_pc = 0,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 100)); // OpImage
    try std.testing.expect(containsOpcode(module.words, 95)); // OpImageFetch
    try std.testing.expect(!containsOpcode(module.words, 98)); // no storage OpImageRead
}

test "MIMG multi-texel loads use typed fetches and checked full groups in every stage" {
    const decoder = @import("decoder.zig");
    for ([_]Stage{ .compute, .vertex, .fragment }) |stage| {
        for ([_]StorageImageFormat{ .r8_uint, .r8_sint, .r8_unorm }) |format| {
            for ([_]u32{ 0x42, 0x43, 0x4a, 0x4b, 0x70, 0x71, 0x73, 0x74 }) |id| {
                const elements: u32 = if (id == 0x42 or id == 0x4a or id == 0x70 or id == 0x73) 2 else 4;
                const mask: u32 = if (id >= 0x70) 1 else (@as(u32, 1) << @intCast(elements)) - 1;
                // VDATA aliases the coordinate registers, including mip.
                var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf0000008 | (id << 18) | (mask << 8), 0, 0xbf810000 });
                defer program.deinit(std.testing.allocator);
                const images = [_]SampledImageBinding{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = format }};
                var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .sampled_images = &images });
                defer module.deinit(std.testing.allocator);
                try std.testing.expectEqual(@as(usize, elements), countOpcode(module.words, 95));
                try std.testing.expect(containsOpcode(module.words, 106)); // query mip count
                try std.testing.expect(containsOpcode(module.words, 103)); // query mip extent
                try std.testing.expect(containsOpcode(module.words, 169)); // zero invalid groups
                try std.testing.expect(!containsOpcode(module.words, 98)); // no storage fallback
                const expected_binding: u32 = switch (format) {
                    .r8_uint => sampled_image_uint_2d_descriptor_binding,
                    .r8_sint => sampled_image_sint_2d_descriptor_binding,
                    else => sampled_image_2d_descriptor_binding,
                };
                try std.testing.expectEqual(expected_binding, sampledDescriptorBinding(images[0]));
            }
        }
    }
}

test "scalar calls translate forward backward nested and trailing callees in every stage" {
    const decoder = @import("decoder.zig");
    for (@import("scalar_calls.zig").fixtures.cases) |case| {
        var program = try decoder.decodeProgram(std.testing.allocator, case.words);
        defer program.deinit(std.testing.allocator);
        var typed = try @import("ir.zig").lowerWithOptions(std.testing.allocator, &program, .{ .enable_typed_ir = true, .enable_ssa_optimization = true });
        defer typed.deinit(std.testing.allocator);
        for ([_]Stage{ .compute, .vertex, .fragment }) |stage| {
            const bindings = [_]StorageBufferBinding{
                .{ .resource_sgpr = 0, .descriptor_index = 0, .extent_bytes = 2048 },
                .{ .resource_sgpr = 4, .descriptor_index = 1, .extent_bytes = 2048 },
            };
            var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .storage_buffers = &bindings, .program_address = 0x7fffffffc, .allow_control_flow_fallback = false });
            defer module.deinit(std.testing.allocator);
            try std.testing.expect(module.used_dispatcher);
            try std.testing.expect(!module.used_control_flow_fallback);
            var optimized = try translateIr(std.testing.allocator, &typed, .{ .stage = stage, .storage_buffers = &bindings, .program_address = 0x7fffffffc, .allow_control_flow_fallback = false });
            defer optimized.deinit(std.testing.allocator);
            try std.testing.expect(optimized.used_dispatcher);
            try std.testing.expect(!optimized.used_control_flow_fallback);
        }
    }
}

test "scalar calls save the architectural 64-bit return without changing SCC or EXEC" {
    var builder = try Builder.init(std.testing.allocator, .{ .stage = .compute, .program_address = 0x7fffffffc });
    defer builder.deinit();
    const initial = builder.snapshot();
    try builder.lower(.{ .opcode = .s_call_b64, .dst = .{ .kind = .sgpr, .reg = 8 }, .data_words = 2 });
    try std.testing.expectEqual(try builder.constant(.bits32, 0), try builder.source(.{ .kind = .sgpr, .reg = 8 }, .bits32));
    try std.testing.expectEqual(try builder.constant(.bits32, 8), try builder.source(.{ .kind = .sgpr, .reg = 9 }, .bits32));
    const final = builder.snapshot();
    try std.testing.expectEqual(initial.scc, final.scc);
    try std.testing.expectEqualDeep(initial.exec_mask, final.exec_mask);
    try std.testing.expectEqual(initial.exec_mask_is_lane_predicate, final.exec_mask_is_lane_predicate);
}

test "MIMG horizontal gather uses native offsets or raw packed fetches in every stage" {
    const decoder = @import("decoder.zig");
    for ([_]Stage{ .compute, .vertex, .fragment }) |stage| {
        for ([_]StorageImageFormat{ .rgba8_unorm, .r16_uint, .r32_sint, .r32_float }) |format| {
            for ([_]u32{ 0x61, 0x62 }) |id| {
                var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf0000108 | (id << 18), 0, 0xbf810000 });
                defer program.deinit(std.testing.allocator);
                var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = format }} });
                defer module.deinit(std.testing.allocator);
                try std.testing.expectEqual(@as(usize, if (id == 0x61) 1 else 0), countOpcode(module.words, 96));
                try std.testing.expectEqual(@as(usize, if (id == 0x62) 4 else 0), countOpcode(module.words, 95));

                var split = try translate(std.testing.allocator, &program, .{
                    .stage = stage,
                    .separate_samplers = true,
                    .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = format }},
                });
                defer split.deinit(std.testing.allocator);
                try std.testing.expectEqual(@as(usize, 0), countOpcode(split.words, 96));
                try std.testing.expectEqual(@as(usize, 4), countOpcode(split.words, if (id == 0x61) 88 else 95));
            }
        }
    }
}

test "MIMG packed horizontal gather null bindings preserve unselected destination registers" {
    const decoder = @import("decoder.zig");
    var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0x7e0202ff, 0x12345678, 0xf1880108, 0x00000004, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    var builder = try Builder.init(std.testing.allocator, .{
        .stage = .compute,
        .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .unbound = true }},
    });
    defer builder.deinit();
    try builder.lower(program.instructions.items[0]);
    const before = try builder.source(.{ .kind = .vgpr, .reg = 1 }, .bits32);
    try builder.lower(program.instructions.items[1]);
    const after = try builder.source(.{ .kind = .vgpr, .reg = 1 }, .bits32);
    try std.testing.expectEqual(before, after);
}

test "MIMG packed horizontal gather rejects formats without recoverable raw bits" {
    const decoder = @import("decoder.zig");
    var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf1880108, 0, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    for ([_]StorageImageFormat{ .r8_snorm, .rg16_snorm, .r16_float, .rgb10a2_unorm, .r11g11b10_float }) |format| {
        try std.testing.expectError(Error.UnsupportedOpcode, translate(std.testing.allocator, &program, .{
            .stage = .fragment,
            .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = format }},
        }));
    }
}

test "MIMG multi-texel formats reject unmeasured packing instead of zero fallback" {
    const decoder = @import("decoder.zig");
    var program = try decoder.decodeProgram(std.testing.allocator, &.{ 0xf0000108 | (0x70 << 18), 0, 0xbf810000 });
    defer program.deinit(std.testing.allocator);
    for ([_]StorageImageFormat{ .r8_snorm, .r16_float, .rgba8_uint, .r32_float }) |format| {
        try std.testing.expectError(Error.UnsupportedOpcode, translate(std.testing.allocator, &program, .{
            .stage = .fragment,
            .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .multi_texel_format = format }},
        }));
    }
}

test "compute array fetch and store reuse descriptor SGPRs at different instructions" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f28, 0x0000_0004, // image_load array v0, v[4:6], s[0:7]
        0xf020_0f28, 0x0000_0004, // image_store array v0, v[4:6], s[0:7]
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 0, .descriptor_index = 0, .dimension = .two_d_array, .instruction_pc = 0 }},
        .storage_images = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .format = .rgba8_unorm, .dimension = .two_d_array }},
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 95)); // OpImageFetch
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
    try std.testing.expect(!containsOpcode(module.words, 98)); // no storage read at the first PC
}

test "compute array image load uses a native storage array" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{ 0xf000_0f28, 0x0000_0004, 0xbf81_0000 };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .format = .rgba8_unorm, .dimension = .two_d_array }},
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 98)); // OpImageRead
    try std.testing.expect(!containsOpcode(module.words, 95));
}

test "compute image load and NSA store use independently typed storage image bindings" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f08, // image_load dmask:xyzw v0, v[0:1], s[0:7]
        0x0000_0000,
        0xf020_0f0a, // image_store dmask:xyzw v0, v4, s[24:31], NSA v5
        0x0006_0004,
        0x0000_0005,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{
        .{ .resource_sgpr = 0, .descriptor_index = 0, .format = .rgba32_float },
        .{ .resource_sgpr = 24, .descriptor_index = 1, .format = .rgba8_unorm },
    };
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 98)); // OpImageRead
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 23)); // uint2 coords + one shared float4 texel type
}

test "three-coordinate image load follows a two-dimensional storage descriptor" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .mimg,
        .opcode = .image_load,
        .opcode_id = 0,
        .dst = .{ .kind = .vgpr, .reg = 4 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src_count = 2,
        .image_dimension = .dim_3d,
        .image_address_components = 3,
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 0,
        .descriptor_index = 0,
        .format = .rgba32_float,
        .dimension = .two_d,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 98)); // OpImageRead
    // Coordinates are uint2 for the two-dimensional descriptor; the second
    // vector type is the float4 texel the rgba32f image read returns.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 23)); // OpTypeVector
}

test "two-coordinate image store into an array view writes slice zero" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .mimg,
        .opcode = .image_store,
        .opcode_id = 8,
        .dst = .{ .kind = .vgpr, .reg = 8 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 4 },
        .src_count = 2,
        .image_dimension = .dim_2d,
        .image_address_components = 2,
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .format = .rgba32_float,
        .dimension = .two_d_array,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
    try std.testing.expect(containsOpcode(module.words, 23)); // uint3 coordinates
}

test "compute image store accepts a one-slice 2D array opcode" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf020_0f28, // image_store dim:2d_array dmask:xyzw v0, v[4:6], s[16:23]
        0x0004_0004,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 16,
        .descriptor_index = 0,
        .format = .rgba8_unorm,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
}

test "compute image store accepts a partial channel mask" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf020_0328, // image_store dim:2d_array dmask:xy v0:v1, v[4:6], s[16:23]
        0x0004_0004,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 16,
        .descriptor_index = 0,
        .format = .rg16_float,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 17)); // includes StorageImageExtendedFormats
}

test "compute image store declares an R16 UNORM storage image" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf020_0f28, // image_store dim:2d_array dmask:xyzw v0, v[4:6], s[16:23]
        0x0004_0004,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 16,
        .descriptor_index = 0,
        .format = .r16_unorm,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 14), firstInstructionOperand(module.words, 25, 7)); // ImageFormatR16
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
}

test "compute image load and store support three-dimensional storage images" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f10, // image_load dim:3d dmask:xyzw v0, v[4:6], s[16:23]
        0x0004_0004,
        0xf020_0f10, // image_store dim:3d dmask:xyzw v0, v[4:6], s[16:23]
        0x0004_0004,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 16,
        .descriptor_index = 0,
        .format = .rgba16_float,
        .dimension = .three_d,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 2), firstInstructionOperand(module.words, 25, 2)); // Dim3D
    try std.testing.expect(containsOpcode(module.words, 98)); // OpImageRead
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
}

test "compute image store supports native two-dimensional storage arrays" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf020_0710, // image_store dim:3d dmask:xyz v0, v[4:6], s[16:23]
        0x0004_0004,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 16,
        .descriptor_index = 0,
        .format = .r32_float,
        .dimension = .two_d_array,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 2)); // Dim2D
    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 4)); // Arrayed
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
}

test "compute R32 UINT image atomics use texel pointers" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf044_2108, 0x0000_0301, // image_atomic_add glc v3, v[1:2], T#s0
        0xf05c_0108, 0x0000_0d00, // image_atomic_umax v13, v[0:1], T#s0
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 0,
        .descriptor_index = 0,
        .format = .r32_uint,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 60)); // OpImageTexelPointer
    try std.testing.expectEqual(
        firstInstructionOperand(module.words, 59, 1), // storage-image OpVariable result
        firstInstructionOperand(module.words, 60, 2), // OpImageTexelPointer Image
    );
    try std.testing.expect(containsOpcode(module.words, 234)); // OpAtomicIAdd
    try std.testing.expect(containsOpcode(module.words, 239)); // OpAtomicUMax
    try std.testing.expect(containsOpcode(module.words, 225)); // device memory barrier
}

test "compute R32 float maximum image atomic uses the EXT instruction" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7e0a_02f2, // v_mov_b32 v5, 1.0
        0xf07c_0108, 0x0001_0508, // image_atomic_fmax v5, v[8:9], T#s4
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .format = .r32_float,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 5612));
    try std.testing.expect(containsOpcode(module.words, 10)); // OpExtension
    try std.testing.expect(containsOpcode(module.words, 60)); // OpImageTexelPointer
    try std.testing.expect(containsOpcode(module.words, 5615)); // OpAtomicFMaxEXT
}

test "float image atomic falls back to image read max write without Vulkan feature" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7e0a_02f2,
        0xf07c_0108,
        0x0001_0508,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const images = [_]StorageImageBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .format = .r32_float,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_images = &images,
        .allow_image_float32_atomic_min_max = false,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 98)); // OpImageRead
    try std.testing.expect(containsOpcode(module.words, 99)); // OpImageWrite
    try std.testing.expect(!containsOpcode(module.words, 60)); // no OpImageTexelPointer
    try std.testing.expect(!containsOpcode(module.words, 5615)); // no OpAtomicFMaxEXT
    try std.testing.expect(!containsOpcodeWithFirstOperand(module.words, 17, 5612));
}

test "graphics image feedback gaps retain the surrounding shader" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf000_0f08, 0x0002_000a, // image_load v10, v[0:1], T#s8
        0xf05c_0308, 0x0000_0200, // image_atomic_umax v2, v[0:1], T#s0
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .vertex });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(!containsOpcode(module.words, 239)); // OpAtomicUMax
}

test "scalar bit reverse lowers to SPIR-V" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbeeb_0bc4, // s_brev_b32 vcc_hi, 4
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 204)); // OpBitReverse
}

test "vector bit reverse lowers to SPIR-V" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x7e18_70bc, // v_bfrev_b32 v12, v60
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 204)); // OpBitReverse
}

test "scalar bit compare tests a dynamically selected bit" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_bitcmp1_b32,
        .src0 = .{ .kind = .literal_constant, .value = 0x80 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 7 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .s_bitcmp0_b32,
        .src0 = .{ .kind = .literal_constant, .value = 0x80 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 3 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 194)); // OpShiftRightLogical
    try std.testing.expect(containsOpcode(module.words, 170)); // OpIEqual
    try std.testing.expect(containsOpcode(module.words, 171)); // OpINotEqual
}

test "MUBUF dword load and store lower through a descriptor array" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xe030_0000, // buffer_load_dword v0, v0, s4:s7, 0
        0x8001_0000,
        0xe070_0004, // buffer_store_dword v0, v0, s4:s7, 0 offset:4
        0x8001_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 4, .descriptor_index = 7 }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
        .descriptor_array_length = 8,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 29)); // OpTypeRuntimeArray
    try std.testing.expect(containsOpcode(module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
}

test "unresolved individual MUBUF binding behaves as a null buffer" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xe030_0000, // buffer_load_dword v0, v0, s4:s7, 0
        0x8001_0000,
        0xe070_0004, // buffer_store_dword v0, v0, s4:s7, offset:4
        0x8001_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    // A different descriptor is available to the shader, but the V# used by
    // these two instructions was not recoverable for this draw.
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 8, .descriptor_index = 0 }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(!containsOpcode(module.words, 65)); // no OpAccessChain
    try std.testing.expect(!containsOpcode(module.words, 62)); // missing store is dropped
}

test "GFX10 unified buffer formats expose packed component layouts" {
    try std.testing.expectEqual(BufferFormat{ .data = 6, .number = 1 }, decodeBufferUnifiedFormat(31).?);
    try std.testing.expectEqual(BufferFormat{ .data = 10, .number = 0 }, decodeBufferUnifiedFormat(56).?);
    try std.testing.expectEqual(BufferFormat{ .data = 12, .number = 7 }, decodeBufferUnifiedFormat(71).?);
    try std.testing.expectEqual(
        BufferComponentLayout{ .byte_offset = 3, .bit_count = 8 },
        bufferComponentLayout(10, 3).?,
    );
    try std.testing.expectEqual(
        BufferComponentLayout{ .byte_offset = 0, .bit_offset = 30, .bit_count = 2 },
        bufferComponentLayout(9, 3).?,
    );
    try std.testing.expect(bufferComponentLayout(5, 2) == null);
    try std.testing.expect(decodeBufferUnifiedFormat(47) == null);
}

test "a typed access takes its format from the instruction, not the resource" {
    // Quake II loads three floats through a V# whose own FORMAT says one
    // 8-bit component. Reading the descriptor there returned X alone and
    // zeroed Y and Z, which is what left its lit geometry unlit.
    const typed = instruction.Instruction{ .family = .mtbuf, .buffer_format = 74 };
    try std.testing.expectEqual(BufferFormat{ .data = 13, .number = 7 }, bufferInstructionFormat(typed, 5).?);
    // An untyped access has no format of its own and keeps reading the V#.
    const untyped = instruction.Instruction{ .family = .mubuf, .buffer_format = 74 };
    try std.testing.expectEqual(BufferFormat{ .data = 1, .number = 4 }, bufferInstructionFormat(untyped, 5).?);
}

test "MUBUF format load converts packed descriptor components" {
    const decoder = @import("decoder.zig");
    // FORMAT ops with 32-bit components use the same MUBUF path as dwordxN.
    // Encoded without idxen so the address does not depend on an undefined
    // VGPR; the live Unity kernel adds an index after computing it.
    const code = [_]u32{
        0xe00c_0000, // buffer_load_format_xyzw v0:v3, v0, s4:s7, 0
        0x8001_0000,
        0xe01c_0010, // buffer_store_format_xyzw v0:v3, v0, s4:s7, offset:16
        0x8001_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectEqual(isa.Opcode.buffer_load_format_xyzw, program.instructions.items[0].opcode);
    try std.testing.expectEqual(isa.Opcode.buffer_store_format_xyzw, program.instructions.items[1].opcode);

    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .stride = 16,
        .unified_format = 56, // R8G8B8A8_UNORM
        .dst_select = .{ 4, 5, 6, 7 },
        .extent_bytes = 64,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(module.words, 112)); // OpConvertUToF
    try std.testing.expect(containsOpcode(module.words, 136)); // OpFDiv
    try std.testing.expectEqual(@as(usize, 4), countOpcode(module.words, 62)); // four component stores
}

test "MUBUF format load unpacks half-float components" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xe004_0000, // buffer_load_format_xy v0:v1, v0, s4:s7, 0
        0x8001_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .stride = 4,
        .unified_format = 29, // R16G16_FLOAT
        .extent_bytes = 64,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 12)); // UnpackHalf2x16 via OpExtInst
    try std.testing.expect(containsOpcode(module.words, 81)); // OpCompositeExtract
}

test "resolved SMEM descriptor prolog specializes before MUBUF" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xf408_0200, // s_load_dwordx4 s8:s11, s0:s1, 0
        125 << 25,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255,
        0x1122_3344,
        0xe070_0000, // buffer_store_dword v0, v0, s8:s11, 0
        0x8002_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 8, .descriptor_index = 0 }};
    const scalars = [_]ScalarRegister{
        .{ .register = 8, .value = 0x1000, .producer_pc = 0 },
        .{ .register = 9, .value = 0, .producer_pc = 0 },
        .{ .register = 10, .value = 64, .producer_pc = 0 },
        .{ .register = 11, .value = 0, .producer_pc = 0 },
    };
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
        .scalar_registers = &scalars,
        .specialized_scalar_prefix_end = 8,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
}

test "dynamic scalar values do not create distinct SPIR-V modules" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });

    const first = [_]ScalarRegister{.{ .register = 0, .value = 0x1122_3344 }};
    const second = [_]ScalarRegister{.{ .register = 0, .value = 0xaabb_ccdd }};
    var first_module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .scalar_registers = &first,
        .dynamic_scalar_binding = .{ .binding = 10 },
    });
    defer first_module.deinit(std.testing.allocator);
    var second_module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .scalar_registers = &second,
        .dynamic_scalar_binding = .{ .binding = 10 },
    });
    defer second_module.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(u32, first_module.words, second_module.words);
    try std.testing.expect(containsOpcode(first_module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(first_module.words, 61)); // OpLoad
}

test "SMEM recovery requires every word from the same producer" {
    var partial_scalars = [_]ScalarRegister{.{
        .register = 28,
        .value = 0x1000,
        .producer_pc = 0x20,
    }};
    var partial_builder = try Builder.init(std.testing.allocator, .{
        .stage = .vertex,
        .scalar_registers = &partial_scalars,
        .specialized_scalar_prefix_end = 0x100,
    });
    defer partial_builder.deinit();

    const load = instruction.Instruction{
        .pc = 0x20,
        .family = .smem,
        .opcode = .s_buffer_load_dwordx16,
        .dst = .{ .kind = .sgpr, .reg = 28 },
        .data_words = 16,
    };
    try std.testing.expect(!try partial_builder.lowerSpecializedScalarDestination(load));

    var complete_scalars: [16]ScalarRegister = undefined;
    for (&complete_scalars, 0..) |*scalar, index| {
        scalar.* = .{
            .register = @intCast(28 + index),
            .value = @intCast(index),
            .producer_pc = 0x20,
        };
    }
    var complete_builder = try Builder.init(std.testing.allocator, .{
        .stage = .vertex,
        .scalar_registers = &complete_scalars,
        .specialized_scalar_prefix_end = 0x100,
    });
    defer complete_builder.deinit();
    try std.testing.expect(try complete_builder.lowerSpecializedScalarDestination(load));
    for (0..16) |index| {
        try std.testing.expect(complete_builder.registers[28 + index].id != 0);
    }
}

test "bound s_buffer_load is not replaced by a specialised zero" {
    const load = instruction.Instruction{
        .pc = 0,
        .family = .smem,
        .opcode = .s_buffer_load_dwordx4,
        .dst = .{ .kind = .sgpr, .reg = 4 },
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src_count = 2,
        .data_words = 4,
    };
    var zeros: [4]ScalarRegister = undefined;
    for (&zeros, 0..) |*scalar, index| {
        scalar.* = .{
            .register = @intCast(4 + index),
            .value = 0,
            .producer_pc = 0,
        };
    }
    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 0,
        .descriptor_index = 0,
        .extent_bytes = 16,
    }};
    var builder = try Builder.init(std.testing.allocator, .{
        .stage = .fragment,
        .storage_buffers = &storage,
        .scalar_registers = &zeros,
        .specialized_scalar_prefix_end = 8,
    });
    defer builder.deinit();
    try std.testing.expect(!try builder.lowerSpecializedScalarDestination(load));
    // A partial proof must not suppress a live load. All four words must
    // carry the entry-block guarantee, including recovered zero values.
    zeros[0].entry_buffer_snapshot = true;
    try std.testing.expect(!try builder.lowerSpecializedScalarDestination(load));
    for (&zeros) |*value| value.entry_buffer_snapshot = true;
    try std.testing.expect(try builder.lowerSpecializedScalarDestination(load));
}

test "vector and subword MUBUF operations lower explicitly" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xe038_0000, // buffer_load_dwordx4 v0:v3, v0, s4:s7, 0
        0x8001_0000,
        0xe078_0010, // buffer_store_dwordx4 v0:v3, v0, s4:s7, offset:16
        0x8001_0000,
        0xe024_0001, // buffer_load_sbyte v4, v0, s4:s7, offset:1
        0x8001_0400,
        0xe068_0002, // buffer_store_short v4, v0, s4:s7, offset:2
        0x8001_0400,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 4, .descriptor_index = 2 }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 200)); // OpNot for subword RMW
    try std.testing.expect(containsOpcode(module.words, 195)); // signed extraction
}

test "MUBUF atomics and add_tid lower to explicit SPIR-V operations" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255, // v_mov_b32 v0, literal
        5,
        0xe0c0_0000, 0x8001_0000, // buffer_atomic_swap
        0xe0c8_0000, 0x8001_0000, // buffer_atomic_add
        0xe0cc_0000, 0x8001_0000, // buffer_atomic_sub
        0xe0d4_0000, 0x8001_0000, // buffer_atomic_smin
        0xe0d8_0000, 0x8001_0000, // buffer_atomic_umin
        0xe0dc_0000, 0x8001_0000, // buffer_atomic_smax
        0xe0e0_0000, 0x8001_0000, // buffer_atomic_umax
        0xe0e4_0000, 0x8001_0000, // buffer_atomic_and
        0xe0e8_0000, 0x8001_0000, // buffer_atomic_or
        0xe0ec_0000, 0x8001_0000, // buffer_atomic_xor
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .stride = 4,
        .add_thread_id = true,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 4, 1, 1 },
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 229)); // OpAtomicExchange
    inline for (234..243) |opcode| {
        try std.testing.expect(containsOpcode(module.words, opcode));
    }
    try std.testing.expect(containsOpcode(module.words, 225)); // OpMemoryBarrier
    try std.testing.expect(containsOpcode(module.words, 132)); // lane * descriptor stride

    var rmw = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 4, 1, 1 },
        .storage_buffers = &storage,
        .buffer_atomic_acq_rel = true,
    });
    defer rmw.deinit(std.testing.allocator);
    try std.testing.expect(!containsOpcode(rmw.words, 225));
    const semantics = firstInstructionOperand(rmw.words, 229, 4).?;
    var index: usize = 5;
    while (index < rmw.words.len) : (index += rmw.words[index] >> 16) {
        if (@as(u16, @truncate(rmw.words[index])) == 43 and rmw.words[index + 2] == semantics) {
            try std.testing.expectEqual(@as(u32, 0x48), rmw.words[index + 3]);
            break;
        }
    } else return error.MissingAtomicSemantics;
    inline for (234..243) |opcode| {
        try std.testing.expectEqual(semantics, firstInstructionOperand(rmw.words, opcode, 4).?);
    }
}

test "MUBUF glc controls atomic return-value writeback" {
    const decoder = @import("decoder.zig");
    const common_tail = [_]u32{
        0x8001_0000,
        0xe070_0000, // buffer_store_dword v0, v0, s8:s11, 0
        0x8002_0000,
        0xbf81_0000,
    };
    const storage = [_]StorageBufferBinding{
        .{ .resource_sgpr = 4, .descriptor_index = 0 },
        .{ .resource_sgpr = 8, .descriptor_index = 1 },
    };

    for ([_]bool{ false, true }) |glc| {
        const code = [_]u32{
            (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255,
            5,
            0xe0c8_0000 | if (glc) @as(u32, 1 << 14) else 0,
            common_tail[0],
            common_tail[1],
            common_tail[2],
            common_tail[3],
        };
        var program = try decoder.decodeProgram(std.testing.allocator, &code);
        defer program.deinit(std.testing.allocator);
        var module = try translate(std.testing.allocator, &program, .{
            .stage = .compute,
            .storage_buffers = &storage,
        });
        defer module.deinit(std.testing.allocator);

        const atomic_result = firstInstructionOperand(module.words, 234, 1).?;
        const stored_value = firstInstructionOperand(module.words, 62, 1).?;
        if (glc) {
            // The EXEC/OOB guard merges the atomic result through a phi, so the
            // store reads that phi rather than the atomic's own result id.
            const phi_result = firstInstructionOperand(module.words, 245, 1).?;
            const phi_atomic = firstInstructionOperand(module.words, 245, 2).?;
            try std.testing.expectEqual(atomic_result, phi_atomic);
            try std.testing.expectEqual(phi_result, stored_value);
        } else {
            try std.testing.expect(atomic_result != stored_value);
        }
    }
}

test "cross-dword short load and store lower as two byte accesses" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xe02c_0003, // buffer_load_sshort at byte 3 crosses a dword
        0x8001_0000,
        0xe068_0007, // buffer_store_short at byte 7 crosses a dword
        0x8001_0000,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{ .resource_sgpr = 4, .descriptor_index = 0 }};
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute, .storage_buffers = &storage });
    defer module.deinit(std.testing.allocator);
    // Each byte lands through a masked atomic insert so lanes writing
    // neighbouring bytes of the same word do not lose each other.
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 240)); // OpAtomicAnd mask
    try std.testing.expectEqual(@as(usize, 2), countOpcode(module.words, 241)); // OpAtomicOr insert
    try std.testing.expect(!containsOpcode(module.words, 62)); // no plain word store
    try std.testing.expect(containsOpcode(module.words, 195)); // signed extension
}

test "LDS paired reads writes barriers and first-lane transfer lower explicitly" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 12,
        .family = .ds,
        .opcode = .ds_write2_b32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 2 },
        .src_count = 3,
        .memory_offset = 0,
        .secondary_memory_offset = 128,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 20, .opcode = .s_barrier });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 24,
        .family = .ds,
        .opcode = .ds_read2_b32,
        .dst = .{ .kind = .vgpr, .reg = 3 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
        .memory_offset = 0,
        .secondary_memory_offset = 128,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 32,
        .opcode = .v_readfirstlane_b32,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 36, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 8, 4, 1 },
        .workgroup_memory_size_bytes = 8192,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 28)); // OpTypeArray
    try std.testing.expect(containsOpcode(module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(module.words, 224)); // OpControlBarrier
    try std.testing.expect(containsOpcode(module.words, 338)); // OpGroupNonUniformBroadcastFirst
    try std.testing.expectEqual(
        firstInstructionOperand(module.words, 59, 1), // Workgroup OpVariable result
        firstInstructionOperand(module.words, 15, 4), // first OpEntryPoint interface
    );
}

test "fragment DS addtid spill and fill use private per-invocation scratch" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_mov_b32,
        .dst = .{ .kind = .m0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 7 },
        .src0 = .{ .kind = .literal_constant, .value = 0x3f00_0000 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_write_addtid_b32,
        .src1 = .{ .kind = .vgpr, .reg = 7 },
        .memory_offset = 256,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .ds,
        .opcode = .ds_read_addtid_b32,
        .dst = .{ .kind = .vgpr, .reg = 8 },
        .memory_offset = 256,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_endpgm });

    for ([_]bool{ false, true }) |scalarize| {
        var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment, .scalarize_private_spills = scalarize });
        defer module.deinit(std.testing.allocator);
        try std.testing.expectEqual(!scalarize, containsOpcode(module.words, 65)); // indexed array only in the fallback
        try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
        try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    }
}

test "compute DS addtid uses lane-indexed workgroup memory" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_mov_b32,
        .dst = .{ .kind = .m0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 7 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_write_addtid_b32,
        .src1 = .{ .kind = .vgpr, .reg = 7 },
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .ds,
        .opcode = .ds_read_addtid_b32,
        .dst = .{ .kind = .vgpr, .reg = 8 },
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .workgroup_memory_size_bytes = 256,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 196)); // lane * 4 via OpShiftLeftLogical
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
}

test "graphics DS address writes and reads use private per-invocation scratch" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 5 },
        .src0 = .{ .kind = .literal_constant, .value = 0x3f80_0000 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_write_b32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 5 },
        .src_count = 2,
        .memory_offset = 0,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .ds,
        .opcode = .ds_read_b32,
        .dst = .{ .kind = .vgpr, .reg = 6 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
        .memory_offset = 0,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 28)); // OpTypeArray
    try std.testing.expect(containsOpcode(module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
}

test "graphics DS atomics use private load modify store" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 3 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_or_b32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 2,
        .memory_offset = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 16, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(module.words, 197)); // OpBitwiseOr
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(!containsOpcode(module.words, 241)); // no OpAtomicOr on Private storage
}

test "compute DS append and consume reserve one persistent GDS range per subgroup" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_mov_b32,
        .dst = .{ .kind = .m0 },
        .src0 = .{ .kind = .literal_constant, .value = 8 }, // base 0, size 8
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .ds,
        .opcode = .ds_append,
        .dst = .{ .kind = .vgpr, .reg = 3 },
        .memory_offset = 4,
        .gds = true,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 12,
        .family = .ds,
        .opcode = .ds_consume,
        .dst = .{ .kind = .vgpr, .reg = 4 },
        .memory_offset = 4,
        .gds = true,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 20, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .gds_storage = true,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(module.words, 234)); // OpAtomicIAdd
    try std.testing.expect(containsOpcode(module.words, 235)); // OpAtomicISub
    try std.testing.expect(containsOpcode(module.words, 339)); // OpGroupNonUniformBallot
    try std.testing.expect(containsOpcode(module.words, 342)); // OpGroupNonUniformBallotBitCount
    try std.testing.expect(containsOpcode(module.words, 343)); // OpGroupNonUniformBallotFindLSB
    try std.testing.expect(containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
    try std.testing.expect(containsOpcode(module.words, 225)); // OpMemoryBarrier

    var word_index: usize = 5;
    while (word_index < module.words.len) {
        const word_count: usize = module.words[word_index] >> 16;
        const opcode: u16 = @truncate(module.words[word_index]);
        try std.testing.expect(word_count != 0);
        if (opcode == 342) {
            try std.testing.expectEqual(@as(usize, 6), word_count);
            try std.testing.expectEqual(@as(u32, 0), module.words[word_index + 4]);
            break;
        }
        word_index += word_count;
    } else return error.TestExpectedEqual;
}

test "compute DS ordered count elects one lane for an add or swap and rejects multi-dword updates" {
    const Case = struct { offset1: u32, atomic: u16 };
    for ([_]Case{
        .{ .offset1 = 0x00, .atomic = 234 }, // add: OpAtomicIAdd
        .{ .offset1 = 0x13, .atomic = 229 }, // swap with release/done: OpAtomicExchange
    }) |case| {
        var program = instruction.Program{ .code = &.{}, .instructions = .empty };
        defer program.deinit(std.testing.allocator);
        try program.instructions.append(std.testing.allocator, .{
            .pc = 0,
            .opcode = .s_mov_b32,
            .dst = .{ .kind = .m0 },
            .src0 = .{ .kind = .literal_constant, .value = 0x0100_0003 }, // base 0x100, wave ID 3
            .src_count = 1,
        });
        try program.instructions.append(std.testing.allocator, .{
            .pc = 8,
            .family = .ds,
            .opcode = .ds_ordered_count,
            .dst = .{ .kind = .vgpr, .reg = 3 },
            .src0 = .{ .kind = .vgpr, .reg = 2 },
            .src_count = 1,
            .memory_offset = @intCast((case.offset1 << 8) | 4),
            .gds = true,
        });
        try program.instructions.append(std.testing.allocator, .{ .pc = 16, .opcode = .s_endpgm });

        var module = try translate(std.testing.allocator, &program, .{
            .stage = .compute,
            .gds_storage = true,
        });
        defer module.deinit(std.testing.allocator);
        try std.testing.expect(containsOpcode(module.words, case.atomic));
        try std.testing.expect(containsOpcode(module.words, 339)); // OpGroupNonUniformBallot
        try std.testing.expect(containsOpcode(module.words, 343)); // OpGroupNonUniformBallotFindLSB
        try std.testing.expect(containsOpcode(module.words, 250)); // only the elected lane branches in
        try std.testing.expect(containsOpcode(module.words, 245)); // OpPhi of the returned value
        try std.testing.expect(containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
    }

    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_ordered_count,
        .dst = .{ .kind = .vgpr, .reg = 3 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src_count = 1,
        .memory_offset = (0x40 << 8) | 4, // two dwords
        .gds = true,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    try std.testing.expectError(error.UnsupportedOpcode, translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .gds_storage = true,
    }));
}

test "compute DS increment decrement and masked or retry a compare exchange" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_inc_u32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
        .memory_offset = 4,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_dec_rtn_u32,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
        .memory_offset = 8,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .ds,
        .opcode = .ds_mskor_b32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src2 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 3,
        .memory_offset = 12,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 230)); // OpAtomicCompareExchange
    try std.testing.expect(containsOpcode(module.words, 246)); // OpLoopMerge
    try std.testing.expect(containsOpcode(module.words, 174)); // unsigned increment wrap
    try std.testing.expect(containsOpcode(module.words, 172)); // unsigned decrement wrap
    try std.testing.expect(containsOpcode(module.words, 200)); // mask complement
    try std.testing.expect(containsOpcode(module.words, 245)); // returned old value
}

test "graphics DS increment uses a private load modify store" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_inc_u32,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
        .memory_offset = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(module.words, 62)); // OpStore
    try std.testing.expect(containsOpcode(module.words, 174)); // OpUGreaterThanEqual
    try std.testing.expect(!containsOpcode(module.words, 227)); // no OpAtomicLoad
    try std.testing.expect(!containsOpcode(module.words, 230)); // no OpAtomicCompareExchange
    try std.testing.expect(!containsOpcode(module.words, 234)); // no OpAtomicIAdd
}

test "DS permute shuffles a lane and rejects GDS" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_permute_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 2,
        .memory_offset = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
    try std.testing.expect(containsOpcode(module.words, 339)); // OpGroupNonUniformBallot
    try std.testing.expect(containsOpcode(module.words, 12)); // FindUMsb

    program.instructions.items[0].gds = true;
    try std.testing.expectError(error.UnsupportedBufferAddressing, translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .gds_storage = true,
    }));
}

test "64-thread DS permute uses the guest wave instead of a 32-lane shuffle" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_bpermute_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .vgpr, .reg = 2 },
        .src1 = .{ .kind = .vgpr, .reg = 3 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 224)); // OpControlBarrier
    try std.testing.expect(!containsOpcode(module.words, 345)); // no 32-lane subgroup shuffle
}

test "DS D16 high read keeps the low half and the high write is a masked byte store" {
    var read_program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer read_program.deinit(std.testing.allocator);
    try read_program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .literal_constant, .value = 0x00aa_00bb },
        .src_count = 1,
    });
    try read_program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .ds,
        .opcode = .ds_read_u16_d16_hi,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
        .memory_offset = 8,
    });
    try read_program.instructions.append(std.testing.allocator, .{ .pc = 16, .opcode = .s_endpgm });
    var read_module = try translate(std.testing.allocator, &read_program, .{ .stage = .fragment });
    defer read_module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(read_module.words, 199)); // preserve low 16
    try std.testing.expect(containsOpcode(read_module.words, 196)); // shift the loaded half
    try std.testing.expect(std.mem.indexOfScalar(u32, read_module.words, 0xffff) != null);

    var write_program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer write_program.deinit(std.testing.allocator);
    try write_program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_write_b16_d16_hi,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
        .memory_offset = 4,
    });
    try write_program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var compute_write = try translate(std.testing.allocator, &write_program, .{ .stage = .compute });
    defer compute_write.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(compute_write.words, 240)); // OpAtomicAnd
    try std.testing.expect(containsOpcode(compute_write.words, 241)); // OpAtomicOr

    var graphics_write = try translate(std.testing.allocator, &write_program, .{ .stage = .fragment });
    defer graphics_write.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(graphics_write.words, 61)); // OpLoad
    try std.testing.expect(containsOpcode(graphics_write.words, 197)); // OpBitwiseOr
    try std.testing.expect(containsOpcode(graphics_write.words, 62)); // OpStore
    try std.testing.expect(!containsOpcode(graphics_write.words, 241)); // no atomic on Private
}

test "compute DS access gets the hardware default LDS window when RSRC2 size is zero" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .ds,
        .opcode = .ds_read_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
        .compute_inputs = .{ .local_invocation_id_components = 1 },
    });
    defer module.deinit(std.testing.allocator);

    try std.testing.expect(containsOpcode(module.words, 28)); // OpTypeArray
    try std.testing.expect(containsOpcode(module.words, 65)); // OpAccessChain
    try std.testing.expect(containsOpcode(module.words, 61)); // OpLoad
}

test "swizzled V# addressing lowers index_stride permutation" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255,
        1, // v_mov_b32 v0, index 1
        0xe034_2004, // buffer_load_dwordx2 idxen offset:4
        0x8001_0100,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .stride = 16,
        .swizzled = true,
        .index_stride = 2,
    }};
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute, .storage_buffers = &storage });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(countOpcode(module.words, 132) >= 4); // index and swizzle products for both dwords
    try std.testing.expect(containsOpcode(module.words, 196)); // index_lsb << 2
}

test "unsupported shader semantics never produce placeholder SPIR-V" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{ 0xbe80_0200, 0xbf81_0000 }; // unsupported SOP1 opcode 0x02
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    try std.testing.expectError(Error.UnsupportedOpcode, translate(std.testing.allocator, &program, .{ .stage = .compute }));
}

test "disabled conditional debug branches fall through" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbf97_0118, // s_cbranch_cdbgsys (debug state is disabled)
        0xbf81_0000, // s_endpgm
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(module.words.len != 0);
}

test "compute scalar loops keep EXEC identity without full-mask writes" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbe8c_047e, // s_mov_b64 s12, EXEC (read without an EXEC destination)
        0x7e02_0280,
        0xbe88_0380,
        0xbe89_0384,
        0xd746_0001,
        129 | (128 << 9) | (257 << 18),
        0x8108_8108,
        0xbf0a_0908,
        0xbf85_fffb,
        0xe070_2000,
        0x8000_0100,
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const first = program.instructions.items[0];
    for (0..3) |case| {
        program.instructions.items[0] = switch (case) {
            0 => first,
            1 => .{ .pc = 0, .opcode = .s_mov_b32, .dst = .{ .kind = .exec_hi }, .src0 = .{ .kind = .integer_inline_constant }, .src_count = 1 },
            else => .{ .pc = 0, .opcode = .s_and_saveexec_b64, .dst = .{ .kind = .sgpr, .reg = 12 }, .src0 = .{ .kind = .integer_inline_constant, .value = 0xffff_ffff }, .src_count = 1 },
        };
        var module = try translate(std.testing.allocator, &program, .{
            .stage = .compute,
            .local_size = .{ 64, 1, 1 },
            .storage_buffers = &.{.{ .resource_sgpr = 0, .descriptor_index = 0, .stride = 4 }},
            .compute_inputs = .{ .local_invocation_id_components = 1 },
            .allow_control_flow_fallback = false,
        });
        defer module.deinit(std.testing.allocator);
        try std.testing.expect(!module.used_control_flow_fallback);
        try std.testing.expect(containsOpcode(module.words, 246)); // OpLoopMerge
    }
}

test "forward scalar selection lowers with a structured merge and register phi" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbe80_0381, // s_mov_b32 s0, 1
        0xbe81_0381, // s_mov_b32 s1, 1
        0xbf06_0100, // s_cmp_eq_u32 s0, s1
        0xbf84_0002, // s_cbranch_scc0 -> pc 24
        0xbe82_0382, // s_mov_b32 s2, 2
        0xbf82_0001, // s_branch -> pc 28
        0xbe82_0383, // s_mov_b32 s2, 3
        0x8003_8102, // s_add_u32 s3, s2, 1
        0xbf81_0000, // s_endpgm
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
    try std.testing.expect(containsOpcode(module.words, 245)); // OpPhi
}

test "correlated selections preserve registers defined on one incoming arm" {
    const decoder = @import("decoder.zig");
    // s4 != 0 writes v70 in the first selection. s4 == 0 writes it in
    // the second. Every path reaching the final use has a defined value,
    // although the first merge has an uninitialized incoming arm.
    const code = [_]u32{
        0xbf06_8004, // s_cmp_eq_u32 s4, 0
        0xbf85_0001, // s_cbranch_scc1 -> second compare
        0x7e8c_02aa, // v_mov_b32 v70, 42
        0xbf06_8004,
        0xbf84_0001, // s_cbranch_scc0 -> use
        0x7e8c_0291, // v_mov_b32 v70, 17
        0x7e02_0346, // v_mov_b32 v1, v70
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .scalar_registers = &.{.{ .register = 4, .value = 1 }},
        .allow_control_flow_fallback = false,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(!module.used_control_flow_fallback);
    try std.testing.expect(!module.used_dispatcher);
    try std.testing.expect(containsOpcode(module.words, 1)); // OpUndef on the unwritten arm only
    try std.testing.expect(countOpcode(module.words, 245) >= 2); // both selections retain v70

    var undefined_program = try decoder.decodeProgram(std.testing.allocator, &.{ 0x7e02_0346, 0xbf81_0000 });
    defer undefined_program.deinit(std.testing.allocator);
    try std.testing.expectError(Error.UndefinedRegister, translate(std.testing.allocator, &undefined_program, .{ .stage = .compute }));
}

test "terminal conditional paths use an unreachable synthetic merge" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_cmp_eq_u32,
        .src0 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .s_cbranch_scc0,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    try program.instructions.append(std.testing.allocator, .{ .pc = 12, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 255)); // OpUnreachable
    try std.testing.expect(!module.used_control_flow_fallback);
}

test "scalar unsigned add and addc lower carry through SCC" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0x8000_81c1, // s_add_u32 s0, -1, 1 -> SCC=1
        0x8201_8080, // s_addc_u32 s1, 0, 0 -> 1
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(countOpcode(module.words, 128) >= 3); // OpIAdd
    try std.testing.expect(countOpcode(module.words, 176) >= 3); // OpULessThan carry tests
    try std.testing.expect(containsOpcode(module.words, 169)); // carry bit OpSelect
    try std.testing.expect(containsOpcode(module.words, 166)); // combined carry OpLogicalOr
}

test "scalar unsigned sub and subb lower borrow through SCC" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_sub_u32,
        .dst = .{ .kind = .sgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .s_subb_u32,
        .dst = .{ .kind = .sgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(countOpcode(module.words, 130) >= 3); // OpISub
    try std.testing.expect(countOpcode(module.words, 176) >= 3); // OpULessThan borrow tests
    try std.testing.expect(containsOpcode(module.words, 169)); // borrow bit OpSelect
    try std.testing.expect(containsOpcode(module.words, 166)); // combined borrow OpLogicalOr
}

test "structured EXECZ selection consumes a CMPX predicate" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vopc,
        .opcode = .v_cmpx_gt_u32,
        .dst = .{ .kind = .exec_lo },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .sopp,
        .opcode = .s_cbranch_execz,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 12, .family = .sopp, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
}

test "vertex VCC selection preserves divergent attribute paths" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vopc,
        .opcode = .v_cmp_neq_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 0.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .sopp,
        .opcode = .s_cbranch_vccnz,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 12, .family = .sopp, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .vertex });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
}

test "compute EXECZ selection uses the per-lane predicate" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vopc,
        .opcode = .v_cmpx_gt_u32,
        .dst = .{ .kind = .exec_lo },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .sopp,
        .opcode = .s_cbranch_execz,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 12, .family = .sopp, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 247)); // OpSelectionMerge
    try std.testing.expect(containsOpcode(module.words, 250)); // OpBranchConditional
    try std.testing.expect(!module.used_control_flow_fallback);
    try std.testing.expect(!module.used_dispatcher);
}

test "structured merge phi names canonical exit after a guarded store" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .vopc,
        .opcode = .v_cmpx_gt_u32,
        .dst = .{ .kind = .exec_lo },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src1 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .sopp,
        .opcode = .s_cbranch_execz,
        .branch_target = 24,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 12,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .word_count = 2,
        .family = .mubuf,
        .opcode = .buffer_store_dword,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 4 },
        .src2 = .{ .kind = .integer_inline_constant, .value = 0 },
        .src_count = 3,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 24,
        .family = .sopp,
        .opcode = .s_endpgm,
    });
    const storage = [_]StorageBufferBinding{.{
        .resource_sgpr = 4,
        .descriptor_index = 0,
        .extent_bytes = 16,
    }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .storage_buffers = &storage,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 245)); // OpPhi
    try expectPhiParentsArePredecessors(module.words);
}

test "terminal nested selection contributes only real merge predecessors" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .vopc,
        .opcode = .v_cmp_neq_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 0.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .family = .sopp,
        .opcode = .s_cbranch_vccnz,
        .branch_target = 28,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 12,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 3, .signed_val = 3 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .vopc,
        .opcode = .v_cmp_neq_f32,
        .dst = .{ .kind = .vcc_lo },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 0.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 20,
        .family = .sopp,
        .opcode = .s_cbranch_vccnz,
        .branch_target = 28,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .family = .sopp, .opcode = .s_endpgm });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 28,
        .family = .vop2,
        .opcode = .v_add_f32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 32, .family = .sopp, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(module.used_dispatcher);
    try expectPhiParentsArePredecessors(module.words);
}

test "structured entry block retains specialized scalar inputs" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        0xbf09_8356, // s_cmp_ge_u32 s86, 0
        0xbf84_0001, // s_cbranch_scc0 -> pc 12
        0xbf81_0000, // fallthrough end
        0xbf81_0000, // branch end
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    const scalars = [_]ScalarRegister{.{ .register = 86, .value = 0 }};
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .scalar_registers = &scalars,
        .specialized_scalar_prefix_end = 0x100,
    });
    defer module.deinit(std.testing.allocator);
    // Translation itself is the assertion: before entry-state inheritance the
    // first comparison returned UndefinedRegister for s86.
    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "dispatcher reuses invariant state along arithmetic runs" {
    var short_shifts: usize = 0;
    var short_loads: usize = 0;
    for ([_]usize{ 1, 65 }) |count| {
        var program = instruction.Program{ .code = &.{}, .instructions = .empty };
        defer program.deinit(std.testing.allocator);
        try program.instructions.append(std.testing.allocator, .{
            .pc = 0,
            .opcode = .s_mov_b64,
            .dst = .{ .kind = .exec_lo },
            .src0 = .{ .kind = .integer_inline_constant, .value = 0xffff_ffff },
        });
        try program.instructions.append(std.testing.allocator, .{ .pc = 4, .opcode = .s_branch, .branch_target = 8 });
        for (0..count) |i| try program.instructions.append(std.testing.allocator, .{
            .pc = @intCast(8 + i * 4),
            .opcode = .v_add_f32,
            .dst = .{ .kind = .vgpr, .reg = 1 },
            .src0 = .{ .kind = .integer_inline_constant, .value = 0 },
            .src1 = .{ .kind = .vgpr, .reg = 0 },
        });
        try program.instructions.append(std.testing.allocator, .{
            .pc = @intCast(8 + count * 4),
            .opcode = .s_branch,
            .branch_target = 8,
        });
        var module = try translate(std.testing.allocator, &program, .{
            .stage = .compute,
            .local_size = .{ 128, 1, 1 },
            .wave64_workgroup = true,
            .uses_execution_mask = true,
            .compute_inputs = .{ .local_invocation_id_components = 1 },
        });
        defer module.deinit(std.testing.allocator);
        try std.testing.expect(module.used_dispatcher);
        const shifts = countOpcode(module.words, 194);
        const loads = countOpcode(module.words, 61);
        if (count == 1) {
            short_shifts = shifts;
            short_loads = loads;
        } else {
            try std.testing.expectEqual(short_shifts, shifts);
            try std.testing.expectEqual(short_loads, loads);
        }
    }
}

test "fragment dispatcher status reports exhaustion without changing default translations" {
    var program = try @import("decoder.zig").decodeProgram(std.testing.allocator, &.{ 0xbf80_0000, 0xbf82_fffe, 0xbf81_0000 });
    defer program.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |checked| {
        var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment, .graphics_dispatcher_status = checked });
        defer module.deinit(std.testing.allocator);
        try std.testing.expect(module.used_dispatcher);
        try std.testing.expectEqual(checked, containsOpcode(module.words, 241)); // OpAtomicOr
        try std.testing.expectEqual(checked, containsDecoration(module.words, 34, 1)); // DescriptorSet 1
        try expectPhiParentsArePredecessors(module.words);
    }
    for ([_]Stage{ .vertex, .compute }) |stage|
        try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = stage, .graphics_dispatcher_status = true }));
}

test "compute dispatcher status is opt-in and uses an isolated atomic status UAV" {
    var program = try @import("decoder.zig").decodeProgram(std.testing.allocator, &.{ 0xbf80_0000, 0xbf82_fffe, 0xbf81_0000 });
    defer program.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |checked| {
        var module = try translate(std.testing.allocator, &program, .{ .stage = .compute, .compute_dispatcher_status = checked });
        defer module.deinit(std.testing.allocator);
        try std.testing.expect(module.used_dispatcher);
        try std.testing.expectEqual(checked, containsOpcode(module.words, 241));
        try std.testing.expectEqual(checked, containsDecoration(module.words, 34, 1));
        try expectPhiParentsArePredecessors(module.words);
    }
    for ([_]Stage{ .vertex, .fragment }) |stage|
        try std.testing.expectError(Error.InvalidStageInterface, translate(std.testing.allocator, &program, .{ .stage = stage, .compute_dispatcher_status = true }));
}

test "unstructured back edges lower through a dispatcher" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{ 0xbf80_0000, 0xbf82_fffe, 0xbf81_0000 };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(module.used_dispatcher);
    try std.testing.expect(!module.used_control_flow_fallback);
    try std.testing.expect(containsOpcode(module.words, 246)); // OpLoopMerge
    try std.testing.expect(containsOpcode(module.words, 251)); // OpSwitch
    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "an irreducible cycle lowers through a dispatcher" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .s_cbranch_scc0,
        .branch_target = 8,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .opcode = .s_branch,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 8,
        .opcode = .s_branch,
        .branch_target = 12,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 12,
        .opcode = .s_cbranch_scc0,
        .branch_target = 4,
    });
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .opcode = .s_endpgm,
    });
    var graph = try control_flow.build(std.testing.allocator, &program);
    defer graph.deinit(std.testing.allocator);
    try std.testing.expect(graph.irreducible);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .allow_control_flow_fallback = false,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(module.used_dispatcher);
    try std.testing.expect(containsOpcode(module.words, 246)); // OpLoopMerge
    try std.testing.expect(containsOpcode(module.words, 251)); // OpSwitch
}

test "nested loop merging at an outer continue lowers through dispatcher" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    const s0 = operand.Operand{ .kind = .sgpr, .reg = 0 };
    const s1 = operand.Operand{ .kind = .sgpr, .reg = 1 };
    const zero = operand.Operand{ .kind = .integer_inline_constant, .value = 0 };
    const one = operand.Operand{ .kind = .integer_inline_constant, .value = 1 };
    const two = operand.Operand{ .kind = .integer_inline_constant, .value = 2 };
    const three = operand.Operand{ .kind = .integer_inline_constant, .value = 3 };
    try program.instructions.append(std.testing.allocator, .{ .pc = 0, .opcode = .s_mov_b32, .dst = s0, .src0 = zero, .src_count = 1 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 4, .opcode = .s_cmp_lt_i32, .src0 = s0, .src1 = two, .src_count = 2 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_cbranch_scc0, .branch_target = 40 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 12, .opcode = .s_mov_b32, .dst = s1, .src0 = zero, .src_count = 1 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 16, .opcode = .s_cmp_lt_i32, .src0 = s1, .src1 = three, .src_count = 2 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 20, .opcode = .s_cbranch_scc0, .branch_target = 32 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_add_i32, .dst = s1, .src0 = s1, .src1 = one, .src_count = 2 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 28, .opcode = .s_branch, .branch_target = 16 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 32, .opcode = .s_add_i32, .dst = s0, .src0 = s0, .src1 = one, .src_count = 2 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 36, .opcode = .s_branch, .branch_target = 4 });
    try program.instructions.append(std.testing.allocator, .{ .pc = 40, .opcode = .s_endpgm });

    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(module.used_dispatcher);
    try std.testing.expectEqual(@as(usize, 1), countOpcode(module.words, 246)); // dispatcher loop
    try std.testing.expect(containsOpcode(module.words, 251)); // OpSwitch
    try std.testing.expect(!module.used_control_flow_fallback);
}

test "partial structured lowering restarts a clean linear builder" {
    const first = instruction.Instruction{
        .pc = 0,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .signed_val = 1 },
        .src_count = 1,
    };
    const second = instruction.Instruction{
        .pc = 8,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 2, .signed_val = 2 },
        .src_count = 1,
    };
    const finish = instruction.Instruction{ .pc = 12, .opcode = .s_endpgm };

    var branched = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer branched.deinit(std.testing.allocator);
    try branched.instructions.append(std.testing.allocator, first);
    try branched.instructions.append(std.testing.allocator, .{
        .pc = 4,
        .family = .sopp,
        // The direct branch leaves the following block unreachable. Structured
        // lowering deliberately rejects that graph after it has already
        // emitted the entry block, exercising the clean-builder fallback.
        .opcode = .s_branch,
        .branch_target = 12,
    });
    try branched.instructions.append(std.testing.allocator, second);
    try branched.instructions.append(std.testing.allocator, finish);

    var straight = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer straight.deinit(std.testing.allocator);
    try straight.instructions.append(std.testing.allocator, first);
    try straight.instructions.append(std.testing.allocator, second);
    try straight.instructions.append(std.testing.allocator, finish);

    var fallback_module = try translate(std.testing.allocator, &branched, .{ .stage = .fragment });
    defer fallback_module.deinit(std.testing.allocator);
    var straight_module = try translate(std.testing.allocator, &straight, .{ .stage = .fragment });
    defer straight_module.deinit(std.testing.allocator);
    try std.testing.expect(fallback_module.used_dispatcher);
    try std.testing.expect(!fallback_module.used_control_flow_fallback);
    try std.testing.expect(containsOpcode(fallback_module.words, 251)); // OpSwitch
    try std.testing.expect(containsOpcode(straight_module.words, 253)); // OpReturn
}

test "full destination SDWA lowers source extraction before vector ALU" {
    const decoder = @import("decoder.zig");
    const code = [_]u32{
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 9) | 255,
        0x3f80_0000,
        (@as(u32, 0x3f) << 25) | (@as(u32, 1) << 17) | (@as(u32, 1) << 9) | 255,
        0x4000_0000,
        (@as(u32, 3) << 25) | (@as(u32, 2) << 17) | (@as(u32, 1) << 9) | 249,
        (@as(u32, 6) << 8) | (@as(u32, 4) << 16) | (@as(u32, 6) << 24),
        0xbf81_0000,
    };
    var program = try decoder.decodeProgram(std.testing.allocator, &code);
    defer program.deinit(std.testing.allocator);
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 199)); // OpBitwiseAnd
    try std.testing.expect(containsOpcode(module.words, 129)); // OpFAdd
}

test "v_writelane_b32 selects the current lane" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .opcode = .v_writelane_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .sgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .local_size = .{ 64, 1, 1 },
        .scalar_registers = &.{
            .{ .register = 0, .value = 1 },
            .{ .register = 1, .value = 0 },
        },
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 169)); // OpSelect
    try std.testing.expect(containsOpcode(module.words, 170)); // OpIEqual
}

test "image_sample_d lowers explicit derivatives" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .mimg,
        .opcode = .image_sample,
        .opcode_id = 0x22,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src2 = .{ .kind = .sgpr, .reg = 8 },
        .src_count = 3,
        .image_dimension = .dim_2d,
        .image_address_components = 6,
        .image_sample_flags = .{ .derivative = true },
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &.{
            .{ .resource_sgpr = 0, .sampler_sgpr = 8, .descriptor_index = 0, .instruction_pc = 0, .dimension = .two_d },
        },
        .descriptor_array_length = 8,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 88)); // OpImageSampleExplicitLod
    try std.testing.expect(!containsOpcode(module.words, 87)); // not implicit LOD
}

test "2D array explicit gradients omit the layer coordinate" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .mimg,
        .opcode = .image_sample,
        .dst = .{ .kind = .vgpr, .reg = 8 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src2 = .{ .kind = .sgpr, .reg = 8 },
        .src_count = 3,
        .image_dimension = .dim_2d_array_alt,
        .image_address_components = 7,
        .image_sample_flags = .{ .derivative = true },
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 8, .descriptor_index = 0, .instruction_pc = 0, .dimension = .two_d_array }},
    });
    defer module.deinit(std.testing.allocator);
    for ([_]usize{ 5, 6 }) |operand_index| {
        const derivative = firstInstructionOperand(module.words, 88, operand_index);
        var found = false;
        var at: usize = 5;
        while (at < module.words.len) {
            const length = module.words[at] >> 16;
            if (module.words[at] & 0xffff == 80 and module.words[at + 2] == derivative) {
                try std.testing.expectEqual(@as(u32, 5), length); // type, id, du, dv
                try std.testing.expect(module.words[at + 1] != 0);
                found = true;
            }
            at += length;
        }
        try std.testing.expect(found);
    }
}

test "1D array gradients keep the synthetic height derivative zero" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    for ([_]f32{ 0.125, 0.25, 0.5, 2.0 }, 0..) |value, index| {
        try program.instructions.append(std.testing.allocator, .{
            .pc = @intCast(index * 4),
            .opcode = .v_mov_b32,
            .dst = .{ .kind = .vgpr, .reg = @intCast(index) },
            .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(value) },
            .src_count = 1,
        });
    }
    try program.instructions.append(std.testing.allocator, .{
        .pc = 16,
        .family = .mimg,
        .opcode = .image_sample,
        .dst = .{ .kind = .vgpr, .reg = 8 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src2 = .{ .kind = .sgpr, .reg = 8 },
        .src_count = 3,
        .image_dimension = .dim_1d_array,
        .image_address_components = 4,
        .image_sample_flags = .{ .derivative = true },
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 24, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .sampled_images = &.{.{ .resource_sgpr = 0, .sampler_sgpr = 8, .descriptor_index = 0, .instruction_pc = 16, .dimension = .two_d_array }},
    });
    defer module.deinit(std.testing.allocator);
    for ([_]usize{ 5, 6 }) |operand_index| {
        const derivative = firstInstructionOperand(module.words, 88, operand_index);
        var height_derivative: ?u32 = null;
        var at: usize = 5;
        while (at < module.words.len) {
            const length = module.words[at] >> 16;
            if (module.words[at] & 0xffff == 80 and module.words[at + 2] == derivative) {
                try std.testing.expectEqual(@as(u32, 5), length);
                try std.testing.expect(module.words[at + 1] != 0);
                height_derivative = module.words[at + 4];
            }
            at += length;
        }
        try std.testing.expect(height_derivative != null);
        var zero = false;
        at = 5;
        while (at < module.words.len) {
            const length = module.words[at] >> 16;
            if (module.words[at] & 0xffff == 43 and module.words[at + 2] == height_derivative) {
                zero = module.words[at + 3] == 0;
            }
            at += length;
        }
        try std.testing.expect(zero);
    }
}

test "1D image sample uses a height-1 2D descriptor" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .mimg,
        .opcode = .image_sample,
        .opcode_id = 0x20,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .sgpr, .reg = 0 },
        .src2 = .{ .kind = .sgpr, .reg = 8 },
        .src_count = 3,
        .image_dimension = .dim_1d,
        .image_address_components = 1,
        .data_mask = 0xf,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .sampled_images = &.{
            .{ .resource_sgpr = 0, .sampler_sgpr = 8, .descriptor_index = 0, .instruction_pc = 0, .dimension = .two_d },
        },
        .descriptor_array_length = 8,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), firstInstructionOperand(module.words, 25, 2)); // Dim2D
    try std.testing.expect(containsOpcode(module.words, 87)); // OpImageSampleImplicitLod
}

test "identity DPP and DPP8 need no subgroup input unless writes are masked" {
    const identity = operand.Operand{ .kind = .vgpr, .reg = 0, .dpp = true, .dpp_ctrl = 0xe4 };
    var row_masked = identity;
    row_masked.dpp_row_mask = 0x7;
    var bank_masked = identity;
    bank_masked.dpp_bank_mask = 0x3;
    const identity8 = operand.Operand{ .kind = .vgpr, .reg = 0, .dpp = true, .dpp8 = true, .dpp8_selectors = 0xfa_c6_88 };
    for ([_]Stage{ .vertex, .fragment, .compute }) |stage| {
        for ([_]operand.Operand{ identity, identity8, row_masked, bank_masked }) |src| {
            var program = instruction.Program{ .code = &.{}, .instructions = .empty };
            defer program.deinit(std.testing.allocator);
            try program.instructions.appendSlice(std.testing.allocator, &.{
                .{ .pc = 0, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 1 }, .src0 = src, .src_count = 1 },
                .{ .pc = 8, .opcode = .s_endpgm },
            });
            var module = try translate(std.testing.allocator, &program, .{ .stage = stage });
            defer module.deinit(std.testing.allocator);
            const masked = src.dpp_row_mask != 0xf or src.dpp_bank_mask != 0xf;
            try std.testing.expectEqual(masked, containsDecoration(module.words, 11, 41)); // SubgroupLocalInvocationId
            try std.testing.expectEqual(masked, containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
            try std.testing.expectEqual(masked, containsOpcodeWithFirstOperand(module.words, 17, 65));
            if (masked) try std.testing.expect(containsOpcode(module.words, 169)); // OpSelect
        }
    }
}

test "DPP quad_perm shuffles from the selected lane of the quad" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .dpp = true, .dpp_ctrl = 0x1b },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .fragment });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 65)); // capability
}

test "fragment quad broadcasts require the option and a uniform quad selector" {
    for ([_]Stage{ .fragment, .compute }) |stage| for ([_]bool{ false, true }) |enabled| {
        for ([_]u9{ 0x00, 0x55, 0xaa, 0xff, 0x1b, 0x111 }) |control| {
            var program = instruction.Program{ .code = &.{}, .instructions = .empty };
            defer program.deinit(std.testing.allocator);
            try program.instructions.appendSlice(std.testing.allocator, &.{
                .{ .pc = 0, .opcode = .v_mov_b32, .dst = .{ .kind = .vgpr, .reg = 1 }, .src0 = .{ .kind = .integer_inline_constant, .value = 1, .dpp = true, .dpp_ctrl = control }, .src_count = 1 },
                .{ .pc = 8, .opcode = .s_endpgm },
            });
            var module = try translate(std.testing.allocator, &program, .{ .stage = stage, .fragment_quad_broadcasts = enabled });
            defer module.deinit(std.testing.allocator);
            const quad = stage == .fragment and enabled and control != 0x1b and control != 0x111;
            try std.testing.expectEqual(quad, containsOpcode(module.words, 365));
            try std.testing.expectEqual(quad, containsOpcodeWithFirstOperand(module.words, 17, 68));
            try std.testing.expectEqual(!quad and control != 0x111, containsOpcode(module.words, 345));
            try std.testing.expectEqual(control == 0x111, containsOpcode(module.words, 347));
        }
    };
}

test "DPP8 selects a source lane within each eight-lane group" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{
            .kind = .integer_inline_constant,
            .value = 1,
            .dpp = true,
            .dpp8 = true,
            .dpp8_selectors = 0xdb6d_b6,
        },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 132)); // lane-in-group * 3
    try std.testing.expect(containsOpcode(module.words, 345)); // OpGroupNonUniformShuffle
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 65)); // capability
}

test "DPP row shift declares relative subgroup shuffle capability" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .family = .vop1,
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 1 },
        .src0 = .{ .kind = .integer_inline_constant, .value = 1, .dpp = true, .dpp_ctrl = 0x111 },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });
    var module = try translate(std.testing.allocator, &program, .{ .stage = .compute });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 347)); // OpGroupNonUniformShuffleUp
    try std.testing.expect(containsOpcodeWithFirstOperand(module.words, 17, 66)); // capability
}

test "unmapped flat loads require an explicit zero fallback" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .pc = 0,
        .word_count = 2,
        .family = .flat,
        .opcode = .flat_load_dword,
        .dst = .{ .kind = .vgpr, .reg = 2 },
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 1 },
        .src_count = 2,
    });
    try program.instructions.append(std.testing.allocator, .{ .pc = 8, .opcode = .s_endpgm });

    try std.testing.expectError(
        Error.UnsupportedBufferAddressing,
        translate(std.testing.allocator, &program, .{ .stage = .compute }),
    );
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .compute,
        .zero_unmapped_flat_loads = true,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsOpcode(module.words, 253)); // OpReturn
}

test "packed UNORM color export blends through a feedback buffer" {
    var program = instruction.Program{ .code = &.{}, .instructions = .empty };
    defer program.deinit(std.testing.allocator);
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .v_mov_b32,
        .dst = .{ .kind = .vgpr, .reg = 0 },
        .src0 = .{ .kind = .float_inline_constant, .value = @bitCast(@as(f32, 1.0)) },
        .src_count = 1,
    });
    try program.instructions.append(std.testing.allocator, .{
        .opcode = .exp,
        .export_target = 0,
        .export_enable = 0xf,
        .src0 = .{ .kind = .vgpr, .reg = 0 },
        .src1 = .{ .kind = .vgpr, .reg = 0 },
        .src2 = .{ .kind = .vgpr, .reg = 0 },
        .src3 = .{ .kind = .vgpr, .reg = 0 },
        .src_count = 4,
    });
    try program.instructions.append(std.testing.allocator, .{ .opcode = .s_endpgm });
    var export_types = [_]ColorExportType{.float32} ** 8;
    export_types[0] = .r11g11b10_unorm;
    var blend_words = [_]u32{0} ** 8;
    blend_words[0] = PackedUnormBlend.encode(4, 0, 5, 7, 2);
    var module = try translate(std.testing.allocator, &program, .{
        .stage = .fragment,
        .color_export_types = export_types,
        .packed_unorm_blend = blend_words,
    });
    defer module.deinit(std.testing.allocator);
    try std.testing.expect(containsDecoration(module.words, 33, packed_unorm_feedback_descriptor_binding));
    try std.testing.expect(!containsOpcode(module.words, 98)); // no OpImageRead
    try std.testing.expect(!containsOpcodeWithFirstOperand(module.words, 17, 40)); // no InputAttachment
}

test "fragment color export mapping selects logical channels for physical storage" {
    const rgba = [4]u32{ 10, 20, 30, 40 };
    try std.testing.expectEqual(rgba, remapColorExportComponents(rgba, 0xe4));
    try std.testing.expectEqual(
        [4]u32{ 30, 20, 10, 40 },
        remapColorExportComponents(rgba, 0xc6),
    );
    try std.testing.expectEqual(
        [4]u32{ 40, 30, 20, 10 },
        remapColorExportComponents(rgba, 0x1b),
    );
}
