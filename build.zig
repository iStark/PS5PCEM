// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // A release binary is built on one machine and run on many. Zig resolves an
    // unspecified CPU to the build machine's own, so a release produced on a
    // host with AVX-512 emits AVX-512 and dies on a Zen 3 with
    // STATUS_ILLEGAL_INSTRUCTION before it reaches a window, a Vulkan call, or
    // any code that could report why -- which reads to the person running it as
    // nothing happening at all. Pin a baseline instead: x86-64-v3 is AVX2, BMI2
    // and FMA, which every CPU able to drive this emulator has had since 2013.
    // `-Dcpu=` and `-Dtarget=` still override it.
    const default_target: std.Target.Query = if (builtin.cpu.arch == .x86_64)
        .{ .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 } }
    else
        .{};
    const target = b.standardTargetOptions(.{ .default_target = default_target });
    // An emulator interprets guest instructions, translates guest shaders and
    // converts guest pixels, and it does all of that per frame. An unoptimized
    // build of that work is not a slower version of the same program, it is a
    // program that cannot keep up: a movie frame costs six times more to
    // convert under `Debug` than under a release mode, which is the difference
    // between playing an intro and waiting through it. Safety is kept, because
    // everything here decodes data the emulator did not produce and a checked
    // failure says far more than undefined behaviour; `-Doptimize=Debug` is
    // still one flag away when a debugger needs it.
    const optimize = b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size",
    ) orelse .ReleaseSafe;
    const d3d12_runtime = b.step("install-d3d12-runtime", "Install the pinned DXC compiler, validator and licenses");
    const modules = buildModules(b, target, optimize, d3d12_runtime, true);
    buildTools(b, target, optimize, d3d12_runtime, modules);
}

const Modules = struct {
    memory: *std.Build.Module,
    mod: *std.Build.Module,
    gpu: *std.Build.Module,
    renderdoc: *std.Build.Module,
    vulkan: *std.Build.Module,
    d3d12: *std.Build.Module,
    window: *std.Build.Module,
    input: *std.Build.Module,
    loader: *std.Build.Module,
    zarchive: *std.Build.Module,
    ffpfsc: *std.Build.Module,
    hle: *std.Build.Module,
    cpu: *std.Build.Module,
    diag: *std.Build.Module,
    runtime: *std.Build.Module,
    archive_path: *std.Build.Module,
};

fn privateModule(b: *std.Build, _: []const u8, options: std.Build.Module.CreateOptions) *std.Build.Module {
    return b.createModule(options);
}

// A native arm64 toolchain still needs a separate x86-64 graph for game-run.
// Private modules keep the caller's public module targets unchanged.
fn buildModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, d3d12_runtime: *std.Build.Step, comptime publish: bool) Modules {
    const add = if (publish) std.Build.addModule else privateModule;
    const libatrac9 = b.dependency("libatrac9", .{});
    const minimp3 = b.dependency("minimp3", .{});
    const faad2 = b.dependency("faad2", .{});
    const libopus = b.dependency("libopus", .{});
    const freetype = b.dependency("freetype", .{});

    // Fixed-address guest virtual memory. Kept below loader and HLE so both can
    // use the same identity-mapped address space without depending on each
    // other.
    const memory = add(b, "memory", .{
        .root_source_file = b.path("src/memory/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The shader decoder. Kept separate from the CLI so it can be consumed as
    // a module, or later built as a static library with a C ABI.
    const mod = add(b, "rdna2", .{
        .root_source_file = b.path("src/rdna2/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The GPU command stream and draw-boundary shader state. Shader scalar
    // provenance reuses the standalone RDNA2 decoder without coupling it to HLE.
    const gpu = add(b, "gpu", .{
        .root_source_file = b.path("src/gpu/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rdna2", .module = mod },
        },
    });

    // RenderDoc capture adapter. Only std; loaded by the renderer on demand.
    const renderdoc = add(b, "renderdoc", .{
        .root_source_file = b.path("src/diag/renderdoc.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Host renderer foundation. Vulkan is loaded dynamically at runtime, so
    // compiling the emulator does not require SDK headers or loader libraries.
    const vulkan = add(b, "vulkan", .{
        .root_source_file = b.path("src/vulkan/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "gpu", .module = gpu },
            .{ .name = "rdna2", .module = mod },
            .{ .name = "renderdoc", .module = renderdoc },
        },
    });

    const d3d12 = add(b, "d3d12", .{
        .root_source_file = b.path("src/d3d12/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .windows) {
        const spirv_cross = b.dependency("spirv_cross", .{});
        if (b.lazyDependency("dxc", .{})) |dxc| {
            d3d12.addSystemIncludePath(dxc.path(""));
            d3d12.addCSourceFile(.{ .file = b.path("src/d3d12/dxc.cpp"), .flags = &.{ "-std=c++17", "-fms-extensions", "-Wall", "-Wextra", "-Werror" } });
            const arch = switch (target.result.cpu.arch) {
                .x86_64 => "x64",
                .aarch64 => "arm64",
                .x86 => "x86",
                else => @panic("DXC has no Windows runtime for this architecture"),
            };
            for ([_][]const u8{ "dxcompiler.dll", "dxil.dll" }) |dll| {
                const install = b.addInstallBinFile(dxc.path(b.fmt("bin/{s}/{s}", .{ arch, dll })), dll);
                d3d12_runtime.dependOn(&install.step);
            }
            for ([_][]const u8{ "LICENCE-MIT.txt", "LICENSE-LLVM.txt", "LICENSE-MS.txt" }) |license| {
                const install = b.addInstallBinFile(dxc.path(license), b.fmt("licenses/dxc/{s}", .{license}));
                d3d12_runtime.dependOn(&install.step);
            }
        }
        d3d12.link_libc = true;
        d3d12.link_libcpp = true;
        d3d12.addIncludePath(spirv_cross.path(""));
        d3d12.addCSourceFile(.{ .file = b.path("src/d3d12/native.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        d3d12.addCSourceFiles(.{
            .root = spirv_cross.path(""),
            .files = &.{ "spirv_cross.cpp", "spirv_parser.cpp", "spirv_cross_parsed_ir.cpp", "spirv_cfg.cpp", "spirv_glsl.cpp", "spirv_hlsl.cpp", "spirv_cross_c.cpp" },
            .flags = &.{ "-std=c++17", "-DSPIRV_CROSS_C_API_GLSL=1", "-DSPIRV_CROSS_C_API_HLSL=1" },
        });
    }
    d3d12.addImport("rdna2", mod);
    d3d12.addImport("gpu", gpu);

    // Native host-window ownership. Kept separate from Vulkan so the renderer
    // continues to support headless diagnostics and non-Windows builds.
    const window = add(b, "window", .{
        .root_source_file = b.path("src/window/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Host keyboard and XInput polling. Kept out of libScePad so the guest ABI
    // remains independent from the launcher and Windows message handling.
    const input = add(b, "input", .{
        .root_source_file = b.path("src/input/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    input.addImport("memory", memory);
    window.addImport("input", input);

    // Guest module images: ELF64 parsing and the dynamic linking tables.
    const loader = add(b, "loader", .{
        .root_source_file = b.path("src/loader/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "memory", .module = memory },
        },
    });

    const archive_path = b.createModule(.{ .root_source_file = b.path("src/archive_path.zig") });

    // ZArchive (.zar) game dumps: zstd-compressed blocks, a file tree, and a
    // big-endian footer, reimplemented in pure Zig. No third-party code.
    const zarchive = add(b, "zarchive", .{
        .root_source_file = b.path("src/zarchive/root.zig"),
        .imports = &.{.{ .name = "archive_path", .module = archive_path }},
        .target = target,
        .optimize = optimize,
    });

    // FPFS (.ffpfsc) game dumps: a PFS v2 image around a single PFSC-packed
    // exFAT volume, reimplemented in pure Zig. Read-only, never mounts.
    const ffpfsc = add(b, "ffpfsc", .{
        .root_source_file = b.path("src/ffpfsc/root.zig"),
        .imports = &.{.{ .name = "archive_path", .module = archive_path }},
        .target = target,
        .optimize = optimize,
    });

    // Firmware emulation: identifier derivation, the symbol registry, and the
    // guest-facing libraries. Thread bootstrap consumes immutable TLS
    // templates from the loader without introducing a dependency back into it.
    const hle = add(b, "hle", .{
        .root_source_file = b.path("src/hle/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "memory", .module = memory },
            .{ .name = "loader", .module = loader },
            .{ .name = "gpu", .module = gpu },
            .{ .name = "input", .module = input },
            .{ .name = "zarchive", .module = zarchive },
        },
    });
    hle.addIncludePath(libatrac9.path("C/src"));
    hle.addIncludePath(minimp3.path("."));
    hle.addIncludePath(faad2.path("include"));
    hle.addIncludePath(b.path("src/hle/codecs"));
    hle.addIncludePath(libopus.path("include"));

    // Statically linked: title fonts never depend on an installed host DLL or
    // host font collection. Keep only the outline formats used by Font HLE.
    const font_lib = b.addLibrary(.{
        .name = "freetype",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    font_lib.root_module.addIncludePath(freetype.path("include"));
    font_lib.root_module.addIncludePath(b.path("src/hle/fonts"));
    font_lib.root_module.addCMacro("FT2_BUILD_LIBRARY", "1");
    font_lib.root_module.addCMacro("TT_CONFIG_OPTION_GPOS_KERNING", "1");
    font_lib.root_module.addCMacro("FT_CONFIG_MODULES_H", "\"ps5pcem_ft_modules.h\"");
    font_lib.root_module.addCSourceFiles(.{
        .root = freetype.path("src"),
        .files = &.{
            "base/ftbase.c",   "base/ftinit.c",   "base/ftsystem.c",     "base/ftdebug.c",
            "base/ftbitmap.c", "base/ftglyph.c",  "truetype/truetype.c", "cff/cff.c",
            "sfnt/sfnt.c",     "psaux/psaux.c",   "psnames/psnames.c",   "pshinter/pshinter.c",
            "smooth/smooth.c", "raster/raster.c", "gzip/ftgzip.c",       "base/ftmm.c",
        },
        .flags = &.{"-std=c99"},
    });
    hle.addIncludePath(freetype.path("include"));
    hle.linkLibrary(font_lib);

    const faad_lib = b.addLibrary(.{
        .name = "faad2",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    faad_lib.root_module.addIncludePath(faad2.path("include"));
    faad_lib.root_module.addIncludePath(faad2.path("libfaad"));
    faad_lib.root_module.addCSourceFiles(.{
        .root = faad2.path("libfaad"),
        .files = &.{
            "bits.c",
            "cfft.c",
            "common.c",
            "decoder.c",
            "drc.c",
            "drm_dec.c",
            "error.c",
            "filtbank.c",
            "hcr.c",
            "huffman.c",
            "ic_predict.c",
            "is.c",
            "lt_predict.c",
            "mdct.c",
            "mp4.c",
            "ms.c",
            "output.c",
            "pns.c",
            "ps_dec.c",
            "ps_syntax.c",
            "pulse.c",
            "rvlc.c",
            "sbr_dct.c",
            "sbr_dec.c",
            "sbr_e_nf.c",
            "sbr_fbt.c",
            "sbr_hfadj.c",
            "sbr_hfgen.c",
            "sbr_huff.c",
            "sbr_qmf.c",
            "sbr_syntax.c",
            "sbr_tf_grid.c",
            "specrec.c",
            "ssr.c",
            "ssr_fb.c",
            "ssr_ipqf.c",
            "syntax.c",
            "tns.c",
        },
        .flags = &.{
            "-std=c99",
            "-O2",
            "-DHAVE_STDINT_H=1",
            "-DHAVE_STDLIB_H=1",
            "-DHAVE_STRING_H=1",
            "-DHAVE_MEMCPY=1",
            "-DFAAD2_VERSION=\"2.11.2\"",
            "-DPACKAGE_VERSION=\"2.11.2\"",
        },
    });
    hle.linkLibrary(faad_lib);

    const opus_lib = b.addLibrary(.{
        .name = "opus",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    opus_lib.root_module.addIncludePath(libopus.path("include"));
    opus_lib.root_module.addIncludePath(libopus.path("celt"));
    opus_lib.root_module.addIncludePath(libopus.path("silk"));
    opus_lib.root_module.addIncludePath(libopus.path("silk/float"));
    opus_lib.root_module.addIncludePath(libopus.path("src"));
    opus_lib.root_module.addCSourceFiles(.{
        .root = libopus.path("."),
        .files = &.{
            "celt/bands.c",
            "celt/celt.c",
            "celt/celt_decoder.c",
            "celt/celt_encoder.c",
            "celt/celt_lpc.c",
            "celt/cwrs.c",
            "celt/entcode.c",
            "celt/entdec.c",
            "celt/entenc.c",
            "celt/kiss_fft.c",
            "celt/laplace.c",
            "celt/mathops.c",
            "celt/mdct.c",
            "celt/modes.c",
            "celt/pitch.c",
            "celt/quant_bands.c",
            "celt/rate.c",
            "celt/vq.c",
            "silk/A2NLSF.c",
            "silk/CNG.c",
            "silk/HP_variable_cutoff.c",
            "silk/LPC_analysis_filter.c",
            "silk/LPC_fit.c",
            "silk/LPC_inv_pred_gain.c",
            "silk/LP_variable_cutoff.c",
            "silk/NLSF2A.c",
            "silk/NLSF_VQ.c",
            "silk/NLSF_VQ_weights_laroia.c",
            "silk/NLSF_decode.c",
            "silk/NLSF_del_dec_quant.c",
            "silk/NLSF_encode.c",
            "silk/NLSF_stabilize.c",
            "silk/NLSF_unpack.c",
            "silk/NSQ.c",
            "silk/NSQ_del_dec.c",
            "silk/PLC.c",
            "silk/VAD.c",
            "silk/VQ_WMat_EC.c",
            "silk/ana_filt_bank_1.c",
            "silk/biquad_alt.c",
            "silk/bwexpander.c",
            "silk/bwexpander_32.c",
            "silk/check_control_input.c",
            "silk/code_signs.c",
            "silk/control_SNR.c",
            "silk/control_audio_bandwidth.c",
            "silk/control_codec.c",
            "silk/debug.c",
            "silk/dec_API.c",
            "silk/decode_core.c",
            "silk/decode_frame.c",
            "silk/decode_indices.c",
            "silk/decode_parameters.c",
            "silk/decode_pitch.c",
            "silk/decode_pulses.c",
            "silk/decoder_set_fs.c",
            "silk/enc_API.c",
            "silk/encode_indices.c",
            "silk/encode_pulses.c",
            "silk/gain_quant.c",
            "silk/init_decoder.c",
            "silk/init_encoder.c",
            "silk/inner_prod_aligned.c",
            "silk/interpolate.c",
            "silk/lin2log.c",
            "silk/log2lin.c",
            "silk/pitch_est_tables.c",
            "silk/process_NLSFs.c",
            "silk/quant_LTP_gains.c",
            "silk/resampler.c",
            "silk/resampler_down2.c",
            "silk/resampler_down2_3.c",
            "silk/resampler_private_AR2.c",
            "silk/resampler_private_IIR_FIR.c",
            "silk/resampler_private_down_FIR.c",
            "silk/resampler_private_up2_HQ.c",
            "silk/resampler_rom.c",
            "silk/shell_coder.c",
            "silk/sigm_Q15.c",
            "silk/sort.c",
            "silk/stereo_LR_to_MS.c",
            "silk/stereo_MS_to_LR.c",
            "silk/stereo_decode_pred.c",
            "silk/stereo_encode_pred.c",
            "silk/stereo_find_predictor.c",
            "silk/stereo_quant_pred.c",
            "silk/sum_sqr_shift.c",
            "silk/table_LSF_cos.c",
            "silk/tables_LTP.c",
            "silk/tables_NLSF_CB_NB_MB.c",
            "silk/tables_NLSF_CB_WB.c",
            "silk/tables_gain.c",
            "silk/tables_other.c",
            "silk/tables_pitch_lag.c",
            "silk/tables_pulses_per_block.c",
            "silk/float/LPC_analysis_filter_FLP.c",
            "silk/float/LPC_inv_pred_gain_FLP.c",
            "silk/float/LTP_analysis_filter_FLP.c",
            "silk/float/LTP_scale_ctrl_FLP.c",
            "silk/float/apply_sine_window_FLP.c",
            "silk/float/autocorrelation_FLP.c",
            "silk/float/burg_modified_FLP.c",
            "silk/float/bwexpander_FLP.c",
            "silk/float/corrMatrix_FLP.c",
            "silk/float/encode_frame_FLP.c",
            "silk/float/energy_FLP.c",
            "silk/float/find_LPC_FLP.c",
            "silk/float/find_LTP_FLP.c",
            "silk/float/find_pitch_lags_FLP.c",
            "silk/float/find_pred_coefs_FLP.c",
            "silk/float/inner_product_FLP.c",
            "silk/float/k2a_FLP.c",
            "silk/float/noise_shape_analysis_FLP.c",
            "silk/float/pitch_analysis_core_FLP.c",
            "silk/float/process_gains_FLP.c",
            "silk/float/regularize_correlations_FLP.c",
            "silk/float/residual_energy_FLP.c",
            "silk/float/scale_copy_vector_FLP.c",
            "silk/float/scale_vector_FLP.c",
            "silk/float/schur_FLP.c",
            "silk/float/sort_FLP.c",
            "silk/float/warped_autocorrelation_FLP.c",
            "silk/float/wrappers_FLP.c",
            "src/extensions.c",
            "src/opus.c",
            "src/opus_decoder.c",
            "src/opus_multistream.c",
            "src/opus_multistream_decoder.c",
            "src/repacketizer.c",
        },
        .flags = &.{
            "-std=c99",
            "-O2",
            "-DOPUS_BUILD=1",
            "-DUSE_ALLOCA=1",
            "-DHAVE_LRINT=1",
            "-DHAVE_LRINTF=1",
            "-DHAVE_STDINT_H=1",
            "-DVAR_ARRAYS=1",
            "-DFLOATING_POINT=1",
            "-DPACKAGE_VERSION=\"1.5.2\"",
        },
    });
    hle.linkLibrary(opus_lib);

    hle.addCSourceFiles(.{
        .root = libatrac9.path("C/src"),
        .files = &.{
            "band_extension.c",
            "bit_allocation.c",
            "bit_reader.c",
            "decinit.c",
            "decoder.c",
            "huffCodes.c",
            "imdct.c",
            "libatrac9.c",
            "quantization.c",
            "scale_factors.c",
            "tables.c",
            "unpack.c",
        },
        .flags = &.{ "-std=c99", "-O2" },
    });
    hle.addCSourceFiles(.{
        .files = &.{
            "src/hle/codecs/libatrac9_utility.c",
            "src/hle/codecs/minimp3_impl.c",
            "src/hle/volume_info.c",
        },
        .flags = &.{ "-std=c99", "-O2" },
    });
    hle.link_libc = true;

    // Guest CPU dispatch: host worker lifecycle and scheduler semantics stay
    // separate from the platform-specific machine execution bridge.
    const cpu = add(b, "cpu", .{
        .root_source_file = b.path("src/cpu/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "memory", .module = memory },
            .{ .name = "loader", .module = loader },
            .{ .name = "hle", .module = hle },
        },
    });

    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) {
        cpu.link_libc = true;
        cpu.addCSourceFile(.{ .file = b.path("src/cpu/macos.c"), .flags = &.{ "-std=c11", "-O2" } });
    }

    // Failure attribution: guest addresses back to modules and exports, and
    // captured faults into readable reports. Depends on cpu only for the fault
    // record layout, so nothing in the execution path depends on diagnostics.
    const diag = add(b, "diag", .{
        .root_source_file = b.path("src/diag/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "memory", .module = memory },
            .{ .name = "loader", .module = loader },
            .{ .name = "cpu", .module = cpu },
        },
    });

    // End-to-end composition: address space, ELF loader, HLE export database,
    // and optional CPU dispatch wired together by one process runtime.
    const runtime = add(b, "runtime", .{
        .root_source_file = b.path("src/runtime/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "memory", .module = memory },
            .{ .name = "loader", .module = loader },
            .{ .name = "hle", .module = hle },
            .{ .name = "cpu", .module = cpu },
            .{ .name = "diag", .module = diag },
            .{ .name = "zarchive", .module = zarchive },
        },
    });

    return .{
        .memory = memory,
        .mod = mod,
        .gpu = gpu,
        .renderdoc = renderdoc,
        .vulkan = vulkan,
        .d3d12 = d3d12,
        .window = window,
        .input = input,
        .loader = loader,
        .zarchive = zarchive,
        .ffpfsc = ffpfsc,
        .hle = hle,
        .cpu = cpu,
        .diag = diag,
        .runtime = runtime,
        .archive_path = archive_path,
    };
}

fn buildTools(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, d3d12_runtime: *std.Build.Step, modules: Modules) void {
    const memory = modules.memory;
    const mod = modules.mod;
    const gpu = modules.gpu;
    const renderdoc = modules.renderdoc;
    const vulkan = modules.vulkan;
    const d3d12 = modules.d3d12;
    const window = modules.window;
    const input = modules.input;
    const loader = modules.loader;
    const zarchive = modules.zarchive;
    const ffpfsc = modules.ffpfsc;
    const hle = modules.hle;
    const cpu = modules.cpu;
    const diag = modules.diag;
    const runtime = modules.runtime;
    const archive_path = modules.archive_path;

    const exe = b.addExecutable(.{
        .name = "rdna2-disasm",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "rdna2", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);

    const run_step = b.step("run", "Run the disassembler");
    run_step.dependOn(&run_cmd.step);

    // Inspects a guest module and reports which of its imports the firmware
    // emulation can supply.
    const module_info = b.addExecutable(.{
        .name = "module-info",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/module_info.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "loader", .module = loader },
                .{ .name = "hle", .module = hle },
            },
        }),
    });
    b.installArtifact(module_info);

    const module_info_cmd = b.addRunArtifact(module_info);
    module_info_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| module_info_cmd.addArgs(args);

    const module_info_step = b.step("module-info", "Inspect a guest module");
    module_info_step.dependOn(&module_info_cmd.step);

    // Decodes a captured GPU command stream.
    const pm4_dump = b.addExecutable(.{
        .name = "pm4-dump",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/pm4_dump.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "gpu", .module = gpu }},
        }),
    });
    b.installArtifact(pm4_dump);

    const pm4_dump_cmd = b.addRunArtifact(pm4_dump);
    pm4_dump_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| pm4_dump_cmd.addArgs(args);

    const pm4_dump_step = b.step("pm4-dump", "Decode a captured GPU command stream");
    pm4_dump_step.dependOn(&pm4_dump_cmd.step);

    // The same frontend the translator uses, pointed at one shader. What a
    // shader reads is written in its prolog, and a resource the decoder drops
    // there is a resource the draw never binds.
    const shader_dump = b.addExecutable(.{
        .name = "shader-dump",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shader_dump.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "rdna2", .module = mod }},
        }),
    });
    b.installArtifact(shader_dump);

    const shader_dump_cmd = b.addRunArtifact(shader_dump);
    shader_dump_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| shader_dump_cmd.addArgs(args);

    const shader_dump_step = b.step("shader-dump", "Decode a guest shader");
    shader_dump_step.dependOn(&shader_dump_cmd.step);

    // Verifies that a real executable/PRX dependency graph can be mapped and
    // relocated without entering guest code.
    const graph_info = b.addExecutable(.{
        .name = "graph-info",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/graph_info.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "runtime", .module = runtime }},
        }),
    });
    b.installArtifact(graph_info);

    const graph_info_cmd = b.addRunArtifact(graph_info);
    graph_info_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| graph_info_cmd.addArgs(args);

    const graph_info_step = b.step("graph-info", "Map and relocate a guest module graph");
    graph_info_step.dependOn(&graph_info_cmd.step);

    // Guest instructions and the firmware ABI are x86-64. The macOS app and
    // archive helpers are universal. Rosetta translates only the runner.
    const mac_runner = builtin.os.tag == .macos and target.result.os.tag == .macos;
    const moltenvk = if (mac_runner) b.lazyDependency("moltenvk", .{}) else null;
    const install_moltenvk = if (moltenvk) |dep|
        b.addInstallLibFile(dep.path(moltenvk_dylib), "libMoltenVK.dylib")
    else
        null;
    const runner_target = if (mac_runner) b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .cpu_model = .baseline,
        .os_tag = .macos,
        .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } },
    }) else target;
    const runner_modules = if (mac_runner)
        buildModules(b, runner_target, optimize, d3d12_runtime, false)
    else
        modules;
    const game_run = b.addExecutable(.{
        .name = "game-run",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/game_run.zig"),
            .target = runner_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "runtime", .module = runner_modules.runtime },
                .{ .name = "loader", .module = runner_modules.loader },
                .{ .name = "gpu", .module = runner_modules.gpu },
                .{ .name = "vulkan", .module = runner_modules.vulkan },
                .{ .name = "window", .module = runner_modules.window },
                .{ .name = "d3d12", .module = runner_modules.d3d12 },
                .{ .name = "zarchive", .module = runner_modules.zarchive },
                .{ .name = "renderdoc", .module = runner_modules.renderdoc },
            },
        }),
    });
    if (target.result.os.tag == .windows) {
        // Debug keeps temporary Renderer values on the stack during Vulkan
        // initialization, exceeding the default 16 MiB before the first flip.
        if (optimize == .Debug) game_run.stack_size = 128 * 1024 * 1024;
        // Native guest code requires the complete 64 GiB..1008 GiB PS5 user
        // window. High-entropy ASLR occasionally placed game-run itself in
        // that range and split it so Unreal could not reserve its 512 GiB
        // arena. Keep the host image at 2 TiB, outside every guest aperture.
        game_run.image_base = 0x0200_0000_0000;
        game_run.root_module.linkSystemLibrary("xinput1_4", .{});
        // Sony pads are read straight from HID; XInput never enumerates them.
        game_run.root_module.linkSystemLibrary("setupapi", .{});
        game_run.root_module.linkSystemLibrary("hid", .{});
        // Titles hand raw H.264 access units to libSceVideodec2. Windows has a
        // decoder for those, so one is not vendored.
        game_run.root_module.linkSystemLibrary("mfplat", .{});
        game_run.root_module.linkSystemLibrary("mfuuid", .{});
        game_run.root_module.linkSystemLibrary("ole32", .{});
        game_run.root_module.addWin32ResourceFile(.{
            .file = b.path("assets/windows/ps5pcem-runner.rc"),
            .include_paths = &.{b.path("assets/windows")},
        });
    }
    if (target.result.os.tag == .linux) {
        // The same layout constraint as Windows: a default executable base
        // and the brk heap after it would land in the guest's system-managed
        // window, which starts at 256 KiB. 2 TiB is outside every aperture.
        game_run.image_base = 0x0200_0000_0000;
    }
    if (target.result.os.tag == .macos) {
        game_run.headerpad_size = 0x1000;
        game_run.stack_size = 64 * 1024 * 1024;
    }
    const install_game_run = b.addInstallArtifact(game_run, .{});
    if (install_moltenvk) |install| install_game_run.step.dependOn(&install.step);
    install_game_run.step.dependOn(d3d12_runtime);
    b.getInstallStep().dependOn(&install_game_run.step);

    const build_game_run_step = b.step("build-game-run", "Build only the PS5 title runner");
    build_game_run_step.dependOn(&install_game_run.step);

    const game_run_cmd = if (target.result.os.tag == .windows or mac_runner)
        b.addSystemCommand(&.{b.getInstallPath(.bin, if (mac_runner) "game-run" else "game-run.exe")})
    else
        b.addRunArtifact(game_run);
    game_run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| game_run_cmd.addArgs(args);

    const game_run_step = b.step("game-run", "Load and execute a decrypted PS5 title");
    game_run_step.dependOn(&game_run_cmd.step);

    const pkg = b.addModule("pkg", .{
        .root_source_file = b.path("src/pkg/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const pkgextractor = b.addExecutable(.{
        .name = "pkgextractor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/pkgextractor.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "pkg", .module = pkg }, .{ .name = "zarchive", .module = zarchive }, .{ .name = "ffpfsc", .module = ffpfsc } },
        }),
    });
    const install_pkgextractor = b.addInstallArtifact(pkgextractor, .{});
    b.getInstallStep().dependOn(&install_pkgextractor.step);
    const build_pkgextractor_step = b.step("build-pkgextractor", "Build only the PKG/ZAR/FFPFSC extractor");
    build_pkgextractor_step.dependOn(&install_pkgextractor.step);

    // Zero-dependency native launcher. It selects the title directory, stores
    // user preferences and starts game-run with the corresponding environment.
    var launcher: ?*std.Build.Step.Compile = null;
    // The launcher prints the release it belongs to. It reads the same file
    // the packaging and publishing scripts read, so a build cannot claim a
    // version the archive around it disagrees with.
    const launcher_options = b.addOptions();
    launcher_options.addOption(
        []const u8,
        "release_version",
        std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n"),
    );
    if (target.result.os.tag == .windows) {
        const native_launcher = b.addExecutable(.{
            .name = "ps5pcem",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/launcher.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "input", .module = input },
                    .{ .name = "build_options", .module = launcher_options.createModule() },
                },
            }),
        });
        native_launcher.subsystem = .windows;
        native_launcher.root_module.addWin32ResourceFile(.{
            .file = b.path("assets/windows/ps5pcem-launcher.rc"),
            .include_paths = &.{b.path("assets/windows")},
        });
        inline for (&.{ "user32", "gdi32", "gdiplus", "shlwapi", "shell32", "ole32", "comdlg32", "dwmapi", "setupapi", "hid", "winhttp" }) |library| {
            native_launcher.root_module.linkSystemLibrary(library, .{});
        }
        const install_native_launcher = b.addInstallArtifact(native_launcher, .{});
        b.getInstallStep().dependOn(&install_native_launcher.step);

        const build_launcher_step = b.step("build-launcher", "Build only the native PS5PCEM launcher");
        build_launcher_step.dependOn(&install_native_launcher.step);

        // Run the installed copy: it resolves game-run.exe beside itself. The
        // old addRunArtifact path executed from Zig's cache and depended on the
        // entire install graph, rebuilding unrelated inspection tools.
        const launcher_cmd = b.addSystemCommand(&.{b.getInstallPath(.bin, "ps5pcem.exe")});
        launcher_cmd.step.dependOn(&install_native_launcher.step);
        launcher_cmd.step.dependOn(&install_game_run.step);
        const launcher_step = b.step("launcher", "Open the PS5PCEM launcher");
        launcher_step.dependOn(&launcher_cmd.step);
        launcher = native_launcher;
    }
    if (target.result.os.tag == .linux) {
        // The Linux launcher draws the same pages through GTK 3, cairo and
        // Pango, which it opens at run time as game-run opens X11 and
        // PulseAudio, so the build needs no GTK development files.
        const linux_launcher = b.addExecutable(.{
            .name = "ps5pcem",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/launcher_linux.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "input", .module = input },
                    .{ .name = "build_options", .module = launcher_options.createModule() },
                    .{ .name = "zarchive", .module = zarchive },
                },
            }),
        });
        linux_launcher.root_module.addAnonymousImport("app_icon", .{
            .root_source_file = b.path("assets/branding/ps5pcem-icon-256.png"),
        });
        const install_linux_launcher = b.addInstallArtifact(linux_launcher, .{});
        b.getInstallStep().dependOn(&install_linux_launcher.step);

        const build_launcher_step = b.step("build-launcher", "Build only the native PS5PCEM launcher");
        build_launcher_step.dependOn(&install_linux_launcher.step);

        const launcher_cmd = b.addSystemCommand(&.{b.getInstallPath(.bin, "ps5pcem")});
        launcher_cmd.step.dependOn(&install_linux_launcher.step);
        launcher_cmd.step.dependOn(&install_game_run.step);
        const launcher_step = b.step("launcher", "Open the PS5PCEM launcher");
        launcher_step.dependOn(&launcher_cmd.step);
        launcher = linux_launcher;
    }

    // Verifies device/queue creation, a compute pipeline and synchronized
    // staging through device-local memory without opening a window.
    const vulkan_smoke = b.addExecutable(.{
        .name = "vulkan-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vulkan_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vulkan", .module = vulkan },
                .{ .name = "gpu", .module = gpu },
                .{ .name = "rdna2", .module = mod },
            },
        }),
    });
    // Some coherence probes nest full renderer states to exercise retirement.
    // Their diagnostic stack must accommodate those states plus driver calls.
    vulkan_smoke.stack_size = 128 * 1024 * 1024;
    const install_vulkan_smoke = b.addInstallArtifact(vulkan_smoke, .{});
    if (install_moltenvk) |install| install_vulkan_smoke.step.dependOn(&install.step);
    b.getInstallStep().dependOn(&install_vulkan_smoke.step);
    const build_vulkan_smoke_step = b.step("build-vulkan-smoke", "Build the Vulkan probe without running it");
    build_vulkan_smoke_step.dependOn(&install_vulkan_smoke.step);

    const vulkan_smoke_cmd = if (mac_runner)
        b.addSystemCommand(&.{b.getInstallPath(.bin, "vulkan-smoke")})
    else
        b.addRunArtifact(vulkan_smoke);
    vulkan_smoke_cmd.step.dependOn(&install_vulkan_smoke.step);
    if (b.args) |args| vulkan_smoke_cmd.addArgs(args);
    const vulkan_smoke_step = b.step("vulkan-smoke", "Run the headless Vulkan compute/staging probe");
    vulkan_smoke_step.dependOn(&vulkan_smoke_cmd.step);

    // Opens a real Win32 surface, uploads a diagnostic frame to a swapchain
    // image and presents it through the same sink used by live VideoOut flips.
    const vulkan_window_smoke = b.addExecutable(.{
        .name = "vulkan-window-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/vulkan_window_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vulkan", .module = vulkan },
                .{ .name = "gpu", .module = gpu },
                .{ .name = "window", .module = window },
            },
        }),
    });
    b.installArtifact(vulkan_window_smoke);

    const vulkan_window_smoke_cmd = b.addRunArtifact(vulkan_window_smoke);
    vulkan_window_smoke_cmd.step.dependOn(b.getInstallStep());
    const vulkan_window_smoke_step = b.step("vulkan-window-smoke", "Present a diagnostic frame to a Win32 Vulkan window");
    vulkan_window_smoke_step.dependOn(&vulkan_window_smoke_cmd.step);

    const d3d12_smoke = b.addExecutable(.{
        .name = "d3d12-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/d3d12_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "d3d12", .module = d3d12 }, .{ .name = "rdna2", .module = mod }, .{ .name = "gpu", .module = gpu } },
        }),
    });
    const install_d3d12_smoke = b.addInstallArtifact(d3d12_smoke, .{});
    install_d3d12_smoke.step.dependOn(d3d12_runtime);
    // Debug keeps the nested graphics probes' guest state on the stack.
    d3d12_smoke.stack_size = if (optimize == .Debug) 128 * 1024 * 1024 else 16 * 1024 * 1024;
    b.step("build-d3d12-smoke", "Build the native Direct3D 12 hardware probe").dependOn(&install_d3d12_smoke.step);
    const run_d3d12_smoke = if (target.result.os.tag == .windows)
        b.addSystemCommand(&.{b.getInstallPath(.bin, "d3d12-smoke.exe")})
    else
        b.addRunArtifact(d3d12_smoke);
    run_d3d12_smoke.step.dependOn(&install_d3d12_smoke.step);
    if (b.args) |args| run_d3d12_smoke.addArgs(args);
    b.step("d3d12-smoke", "Verify native D3D12 shaders and GPU readback on Windows").dependOn(&run_d3d12_smoke.step);

    const d3d12_window_smoke = b.addExecutable(.{
        .name = "d3d12-window-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/d3d12_window_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "d3d12", .module = d3d12 }, .{ .name = "window", .module = window } },
        }),
    });
    const install_d3d12_window = b.addInstallArtifact(d3d12_window_smoke, .{});
    install_d3d12_window.step.dependOn(d3d12_runtime);
    b.step("build-d3d12-window-smoke", "Build the native D3D12 presentation probe").dependOn(&install_d3d12_window.step);
    const run_d3d12_window = if (target.result.os.tag == .windows)
        b.addSystemCommand(&.{b.getInstallPath(.bin, "d3d12-window-smoke.exe")})
    else
        b.addRunArtifact(d3d12_window_smoke);
    run_d3d12_window.step.dependOn(&install_d3d12_window.step);
    if (b.args) |args| run_d3d12_window.addArgs(args);
    b.step("d3d12-window-smoke", "Verify native D3D12 swapchain presentation").dependOn(&run_d3d12_window.step);

    const test_step = b.step("test", "Run the test suite");
    const check_step = b.step("check", "Compile every module without running tests");
    // The SwiftUI bundle requires the host SDK. Leave pure Zig cross-builds
    // from Windows and Linux independent of Apple's command line tools.
    if (moltenvk) |dep| {
        addMacLauncher(b, archive_path, game_run, dep, check_step, test_step);
    }
    check_step.dependOn(&vulkan_smoke.step);
    if (launcher) |native_launcher| check_step.dependOn(&native_launcher.step);
    // The launcher's own tests cover its pure helpers, such as release-tag
    // comparison; they link the same libraries as the executable.
    if (launcher) |native_launcher| {
        const launcher_tests = b.addTest(.{ .name = "ps5pcem-launcher-tests", .root_module = native_launcher.root_module });
        const run_launcher_tests = b.addRunArtifact(launcher_tests);
        test_step.dependOn(&run_launcher_tests.step);
        b.step("test-launcher", "Run native launcher tests").dependOn(&run_launcher_tests.step);
        // Cross-build the test executable for validation on a Linux host.
        const install_launcher_tests = b.addInstallArtifact(launcher_tests, .{});
        b.step("build-launcher-tests", "Build launcher tests without running them").dependOn(&install_launcher_tests.step);
    }
    check_step.dependOn(&pkgextractor.step);
    for ([_]*std.Build.Module{
        memory,
        mod,
        gpu,
        vulkan,
        d3d12,
        window,
        input,
        pkg,
        zarchive,
        ffpfsc,
        hle,
        cpu,
        loader,
        diag,
        renderdoc,
        runtime,
        exe.root_module,
        module_info.root_module,
        pm4_dump.root_module,
        graph_info.root_module,
        game_run.root_module,
        vulkan_smoke.root_module,
        vulkan_window_smoke.root_module,
    }) |m| {
        const tests = b.addTest(.{ .root_module = m });
        // Linux reserves the guest windows whole, so a test runner at the
        // default base would sit inside system_managed, as game-run would.
        // A static PIE is mapped where mmap places it, far above them.
        if (target.result.os.tag == .linux) tests.pie = true;
        check_step.dependOn(&tests.step);
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const test_filter = b.option([]const u8, "test-filter", "Run only tests whose names contain this text");
    const cpu_tests = b.addTest(.{ .root_module = runner_modules.cpu, .filters = if (test_filter) |filter| &.{filter} else &.{} });
    if (target.result.os.tag == .linux) cpu_tests.pie = true;
    b.step("test-cpu", "Run CPU dispatcher and native bridge tests").dependOn(&b.addRunArtifact(cpu_tests).step);
    const zarchive_tests = b.addTest(.{ .root_module = zarchive });
    b.step("test-zarchive", "Run ZArchive reader and extraction tests").dependOn(&b.addRunArtifact(zarchive_tests).step);
    const ffpfsc_tests = b.addTest(.{ .root_module = ffpfsc });
    b.step("test-ffpfsc", "Run FFPFSC reader and extraction tests").dependOn(&b.addRunArtifact(ffpfsc_tests).step);
    const runtime_tests = b.addTest(.{
        .root_module = runtime,
        .filters = if (test_filter) |filter| &.{filter} else &.{},
    });
    if (target.result.os.tag == .linux) runtime_tests.pie = true;
    b.step("test-runtime", "Run runtime and module graph tests").dependOn(&b.addRunArtifact(runtime_tests).step);
    const hle_tests = b.addTest(.{
        .root_module = hle,
        .filters = if (test_filter) |filter| &.{filter} else &.{},
    });
    if (target.result.os.tag == .linux) hle_tests.pie = true;
    const run_hle_tests = b.addRunArtifact(hle_tests);
    const test_hle_step = b.step("test-hle", "Run firmware library tests");
    test_hle_step.dependOn(&run_hle_tests.step);
    const rdna_tests = b.addTest(.{ .root_module = mod, .filters = if (test_filter) |filter| &.{filter} else &.{} });
    b.step("test-rdna2", "Run decoder and shader translation tests").dependOn(&b.addRunArtifact(rdna_tests).step);
    const gpu_tests = b.addTest(.{ .root_module = gpu, .filters = if (test_filter) |filter| &.{filter} else &.{} });
    b.step("test-gpu", "Run GPU state and shader resource analysis tests").dependOn(&b.addRunArtifact(gpu_tests).step);
    const vulkan_tests = b.addTest(.{ .root_module = vulkan, .filters = if (test_filter) |filter| &.{filter} else &.{} });
    b.step("test-vulkan", "Run Vulkan backend tests").dependOn(&b.addRunArtifact(vulkan_tests).step);
    const d3d12_tests = b.addTest(.{ .root_module = d3d12 });
    b.step("test-d3d12", "Run portable Direct3D 12 boundary tests").dependOn(&b.addRunArtifact(d3d12_tests).step);
}

const moltenvk_dylib = "MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib";

fn addMacLauncher(b: *std.Build, archive_path: *std.Build.Module, game_run: *std.Build.Step.Compile, moltenvk: *std.Build.Dependency, check: *std.Build.Step, tests: *std.Build.Step) void {
    const assemble = b.addSystemCommand(&.{"/bin/bash"});
    assemble.addFileArg(b.path("scripts/build-macos.sh"));
    const app = assemble.addOutputDirectoryArg("PS5PCEM.app");
    for ([_][]const u8{
        "VERSION",                    "LICENSE",                  "assets/branding/ps5pcem-icon-source.png",
        "packaging/macos/Info.plist", "src/macos/Library.swift",  "src/macos/App.swift",
        "src/macos/Video.swift",      "src/macos/Launcher.swift", "src/macos/Views.swift",
        "src/macos/TouchBar.swift",
    }) |input| assemble.addFileInput(b.path(input));

    for ([_][]const u8{ "ru", "de", "fr", "zh-Hans", "es", "ar", "pt-BR", "tr", "ja", "hi", "ko" }) |language|
        assemble.addFileInput(b.path(b.fmt("packaging/macos/{s}.lproj/Localizable.strings", .{language})));

    // Each helper must run natively on both CPUs, even on older Intel Macs
    // that lack the AVX2 baseline used for native guest execution.
    const archive_imports = &[_]std.Build.Module.Import{.{ .name = "archive_path", .module = archive_path }};
    const zar = b.createModule(.{ .root_source_file = b.path("src/zarchive/root.zig"), .imports = archive_imports });
    for ([_]std.Target.Cpu.Arch{ .x86_64, .aarch64 }) |arch| {
        const target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .cpu_model = .baseline,
            .os_tag = .macos,
            .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } },
        });
        const extractor = b.createModule(.{
            .root_source_file = b.path("src/pkgextractor.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .strip = true,
        });
        extractor.addImport("pkg", b.createModule(.{ .root_source_file = b.path("src/pkg/root.zig") }));
        extractor.addImport("ffpfsc", b.createModule(.{ .root_source_file = b.path("src/ffpfsc/root.zig"), .imports = archive_imports }));
        extractor.addImport("zarchive", zar);
        const probe = b.createModule(.{
            .root_source_file = b.path("src/macos/zar_info.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .strip = true,
        });
        probe.addImport("zarchive", zar);
        for ([_]*std.Build.Step.Compile{
            b.addExecutable(.{ .name = "pkgextractor", .root_module = extractor }),
            b.addExecutable(.{ .name = "zar-info", .root_module = probe }),
        }) |helper| {
            // codesign adds LC_CODE_SIGNATURE on Intel. Leave room before
            // __text so the new load command cannot overlap the first function.
            helper.headerpad_size = 0x1000;
            assemble.addArtifactArg(helper);
        }
    }

    assemble.addArtifactArg(game_run);
    assemble.addDirectoryArg(b.path("docs/licenses"));
    assemble.addFileArg(moltenvk.path(moltenvk_dylib));
    assemble.addFileArg(moltenvk.path("LICENSE"));
    const install = b.addInstallDirectory(.{ .source_dir = app, .install_dir = .bin, .install_subdir = "PS5PCEM.app" });
    b.step("build-launcher", "Build the universal macOS launcher").dependOn(&install.step);
    b.getInstallStep().dependOn(&install.step);
    check.dependOn(&assemble.step);
    const installed = b.getInstallPath(.bin, "PS5PCEM.app");
    const open = b.addSystemCommand(&.{ "/usr/bin/open", installed });
    open.step.dependOn(&install.step);
    b.step("launcher", "Open the PS5PCEM launcher").dependOn(&open.step);

    const swift = b.addSystemCommand(&.{ "/usr/bin/xcrun", "swiftc", "-parse-as-library" });
    for ([_][]const u8{ "Library.swift", "Launcher.swift", "Video.swift", "TouchBar.swift", "tests/Tests.swift" }) |source|
        swift.addFileArg(b.path(b.fmt("src/macos/{s}", .{source})));
    swift.addArg("-o");
    const paths = b.addOptions();
    paths.addOptionPath("test_runner", swift.addOutputFileArg("macos-tests"));
    paths.addOptionPath("app", app);
    const fixture_loader = b.createModule(.{ .root_source_file = b.path("src/loader/root.zig") });
    const integration = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/macos/tests/integration.zig"),
        .target = b.graph.host,
        .imports = &.{ .{ .name = "zarchive", .module = zar }, .{ .name = "paths", .module = paths.createModule() }, .{ .name = "loader", .module = fixture_loader } },
    }) });
    const verify = b.addRunArtifact(integration);
    b.step("test-launcher", "Test the macOS launcher and bundled helpers").dependOn(&verify.step);
    tests.dependOn(&verify.step);
    const version = std.mem.trim(u8, @embedFile("VERSION"), " \t\r\n");
    const zip = b.getInstallPath(.prefix, b.fmt("PS5PCEM-{s}-macos-universal.zip", .{version}));
    const package = b.addSystemCommand(&.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", installed, zip });
    package.step.dependOn(&install.step);
    b.step("package-macos", "Zip the universal macOS launcher").dependOn(&package.step);
}
