// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Loads, initializes, and enters a decrypted PS5 title through the native
//! x86-64 guest bridge.

const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu");
const runtime = @import("runtime");
const loader = @import("loader");
const vulkan = @import("vulkan");
const d3d12 = @import("d3d12");
const zarchive = @import("zarchive");
const renderdoc = @import("renderdoc");
const graphics_api = @import("graphics_api.zig");
const window = @import("window");
const display_mode = @import("display_mode.zig");
const performance_mode = @import("performance_mode.zig");
const frame_limit = @import("frame_limit.zig");

fn acquireHostMemory(context: ?*anyopaque, address: u64, size: usize, identity: u64) ?vulkan.GuestMemory.HostMapping {
    const view = runtime.firmware.libs.agc_submit.pinDirectMemory(context, address, size, identity) orelse return null;
    return .{ .bytes = view.bytes, .offset = view.offset, .identity = identity, .release = runtime.firmware.libs.agc_submit.releaseDirectMemory };
}

comptime {
    @import("host_memory.zig").exportRuntime();
    // The native D3D12 object also calls this module's exported byte comparator
    // in test builds, where main() is not analyzed.
    _ = d3d12;
}

/// Guest-created threads may not have a stack the host unwinder can traverse.
/// Preserve the failing host address before attempting the normal panic trace.
pub const panic = std.debug.FullPanic(reportPanic);

fn reportPanic(message: []const u8, return_address: ?usize) noreturn {
    const address = return_address orelse @returnAddress();
    std.debug.print("[host panic] caller=0x{x} handler=0x{x}\n", .{ address, @intFromPtr(&reportPanic) });
    std.debug.defaultPanic(message, address);
}

const usage =
    \\game-run [--app0 <content-directory>] <eboot.bin>
    \\game-run <game.zar>
    \\
    \\Loads and relocates the adjacent PRX graph, runs its initializers, then
    \\enters the title process. --app0 supplies full game content when eboot.bin
    \\comes from a sparse patch directory. A ZArchive dump (.zar) streams
    \\read-only without extracting; --app0 also accepts one, with the
    \\archive-relative executable as the last argument. Direct execution requires x86-64 (experimental on macOS).
    \\PS5_GRAPHICS_API=vulkan|d3d12 selects the renderer. D3D12 is experimental and Windows-only.
    \\PS5_MAC_VIDEO_ONLY=1 disables MoltenVK while keeping launcher VideoOut active.
    \\PS5_FPS_LIMIT=30|60|120|0 caps completed flips; 0 or unset leaves them uncapped.
    \\PS5_GAME_PATCHES=auto|off|astro-bot-1080p selects verified in-memory game patches.
    \\Auto enables ASTRO BOT 1080p only for the known PPSA21564 1.018 executable at 1080p output.
    \\PS5_HLE_BUNDLED_MODULES=libSceAmpr.sprx selects firmware for named fakelib modules (semicolon-separated).
    \\
;

/// Opt-in diagnostic capture, independent of desktop/window capture. At most
/// one completed scanout every five seconds replaces the explicitly named file.
/// It changes no render state and is disabled in normal performance runs.
const D3D12Capture = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    path: ?[]const u8 = null,
    next_ns: u64 = 0,

    fn frame(context: ?*anyopaque, flip: u64, width: u32, height: u32, pixels: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const path = self.path orelse return;
        if (path.len == 0) return;
        const now = gpu.frame_timing.timestampNs();
        if (now < self.next_ns) return;
        self.next_ns = now +| 5 * std.time.ns_per_s;
        self.save(path, width, height, pixels) catch |err| {
            std.debug.print("[d3d12 capture] failed: {s}\n", .{@errorName(err)});
            return;
        };
        std.debug.print("[d3d12 capture] flip={d} {d}x{d} path={s}\n", .{ flip, width, height, path });
    }

    fn save(self: *@This(), path: []const u8, width: u32, height: u32, pixels: []const u8) !void {
        if (pixels.len != try d3d12.rgbaSize(width, height)) return error.InvalidFrameSize;
        const file = try std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = true });
        defer file.close(self.io);
        var buffer: [16384]u8 = undefined;
        var writer = file.writer(self.io, &buffer);
        try writer.interface.print("P6\n{d} {d}\n255\n", .{ width, height });
        const row = try self.allocator.alloc(u8, @as(usize, width) * 3);
        defer self.allocator.free(row);
        for (0..height) |y| {
            for (0..width) |x| @memcpy(row[x * 3 ..][0..3], pixels[(y * width + x) * 4 ..][0..3]);
            try writer.interface.writeAll(row);
        }
        try writer.interface.flush();
    }
};

/// Whether a path names a ZArchive dump, by extension.
fn isArchivePath(path: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".zar");
}

test "archive paths are detected by extension" {
    try std.testing.expect(isArchivePath("game.zar"));
    try std.testing.expect(isArchivePath("GAME.ZAR"));
    try std.testing.expect(isArchivePath("/games/dir/game.zar"));
    try std.testing.expect(!isArchivePath("eboot.bin"));
    try std.testing.expect(!isArchivePath("game.pkg"));
    try std.testing.expect(!isArchivePath("zar"));
}

test "only real directories count as directories" {
    try std.testing.expect(isDirectoryPath(std.testing.io, "."));
    try std.testing.expect(!isDirectoryPath(std.testing.io, "ps5pcem-no-such-entry-12345"));
}

/// Prepares the directory a title's saved games live in and tells the firmware
/// which title is running.
///
/// The root sits beside the emulator rather than inside the game, because a
/// title's installation is read-only, may be on removable media, and is
/// replaced wholesale when it is patched; a save must outlive all three. The
/// identifier comes from what the title publishes about itself, so two dumps of
/// the same game share their saves and two different games never do.
fn openSaveDataHome(io: std.Io, title_identifier: []const u8) !std.Io.Dir {
    const identifier = if (title_identifier.len == 0) "unknown-title" else title_identifier;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, save_data_home) catch {};
    const home = try cwd.openDir(io, save_data_home, .{});
    runtime.firmware.filesystem.attachSaveDataHome(home, identifier);
    return home;
}

const save_data_home = "savedata";
const download_data_home = "out/download0";
const temporary_data_home = "out/temp0";
const terminator_2d_title_id = "PPSA25872";
const demons_souls_title_id = "PPSA01341";
const tetris_effect_connected_title_id = "PPSA07923";
const little_nightmares_enhanced_title_id = "PPSA10737";
const yotei_title_id = "PPSA26344";
const gta_iii_title_id = "PPSA03527";
const quake_ii_title_id = "PPSA09477";
const subnautica_below_zero_title_id = "PPSA02457";
const astro_bot_title_id = "PPSA21564";
const trackmania_title_id = "PPSA02195";
const terminator_audio_latency_ms: u16 = 128;

/// Compatibility stays the global default, while profiles enable only paths
/// which have passed isolated title A/B and visual runs. Terminator benefits
/// from queue-ordered batches in flight and GPU-resident compute outputs; page
/// tracking and the other experimental paths remain disabled.
fn titleUsesTerminatorGpuProfile(title_identifier: []const u8) bool {
    return std.ascii.eqlIgnoreCase(title_identifier, terminator_2d_title_id);
}

/// These titles consume small compute/storage results from the CPU. Tetris
/// Effect and Little Nightmares have exposed MallocBinned3 corruption with
/// deferred writeback; their observed gameplay runs use eager publication.
/// Keep this compatibility choice scoped until deferred ownership is resolved.
fn titleNeedsEagerStorageWrites(title_identifier: []const u8) bool {
    return std.ascii.eqlIgnoreCase(title_identifier, tetris_effect_connected_title_id) or
        std.ascii.eqlIgnoreCase(title_identifier, little_nightmares_enhanced_title_id);
}

test "CPU storage consumer profiles materialize writes eagerly" {
    try std.testing.expect(titleNeedsEagerStorageWrites("PPSA07923"));
    try std.testing.expect(titleNeedsEagerStorageWrites("ppsa07923"));
    try std.testing.expect(titleNeedsEagerStorageWrites("PPSA10737"));
    try std.testing.expect(titleNeedsEagerStorageWrites("ppsa10737"));
    try std.testing.expect(!titleNeedsEagerStorageWrites("PPSA25872"));
    try std.testing.expect(!titleNeedsEagerStorageWrites("PPSA03527"));
    try std.testing.expect(!titleNeedsEagerStorageWrites("PPSA02457"));
}

/// Reads the product code a title publishes in its own parameter document.
fn readTitleIdentifier(io: std.Io, content: std.Io.Dir, storage: []u8) ?[]const u8 {
    const savedata = runtime.firmware.savedata;
    var document: [8192]u8 = undefined;
    const text = content.readFile(io, savedata.title_parameter_path, &document) catch return null;
    return savedata.findJsonString(text, "titleId", storage);
}

/// Reads the same product code from an archive dump.
fn readTitleIdentifierArchive(reader: *zarchive.Reader, storage: []u8) ?[]const u8 {
    const savedata = runtime.firmware.savedata;
    const node = reader.lookup(savedata.title_parameter_path) orelse return null;
    if (!reader.isFile(node)) return null;
    if (reader.fileSize(node) > 8192) return null;
    var document: [8192]u8 = undefined;
    const size = reader.readAt(node, 0, &document) catch return null;
    return savedata.findJsonString(document[0..size], "titleId", storage);
}

/// Whether a path names an existing host directory.
fn isDirectoryPath(io: std.Io, path: []const u8) bool {
    const info = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return info.kind == .directory;
}

/// Opens a ZArchive dump, splitting the path so absolute locations work.
fn openTitleArchive(io: std.Io, archive_path: []const u8) !*zarchive.Reader {
    const dirname = std.fs.path.dirname(archive_path) orelse ".";
    const basename = std.fs.path.basename(archive_path);
    var directory = if (std.fs.path.isAbsolute(archive_path))
        try std.Io.Dir.openDirAbsolute(io, dirname, .{})
    else
        try std.Io.Dir.cwd().openDir(io, dirname, .{});
    defer directory.close(io);
    return zarchive.Reader.open(io, directory, basename, std.heap.smp_allocator);
}

/// Archive twin of the Unity plug-in probe: names a deferred module only
/// when the archive actually ships it.
fn appendUnityDeferredModulesArchive(
    allocator: std.mem.Allocator,
    reader: *zarchive.Reader,
    modules: *std.ArrayList([]const u8),
) !void {
    const candidates = [_][]const u8{
        "Media/Plugins/lib_burst_generated.prx",
        "Media/Plugins/SaveData.prx",
        "Media/Plugins/PSN.prx",
        "Media/Plugins/PSNCore.prx",
        "Media/Plugins/Dialogs.prx",
        "Media/Plugins/libfmod.prx",
        "Media/Plugins/libfmodstudio.prx",
    };
    for (candidates) |path| {
        const node = reader.lookup(path) orelse continue;
        if (!reader.isFile(node)) continue;
        try modules.append(allocator, path);
    }
}

/// Prepares writable, per-title generated/downloaded data. Unreal titles use
/// these mounts for staged configuration, caches and temporary saves. Keep
/// generated data writable without changing the installed title directory.
fn openWritableTitleData(io: std.Io, home: []const u8, title_identifier: []const u8) !std.Io.Dir {
    const savedata = runtime.firmware.savedata;
    var identifier_storage: [savedata.maximum_slot_name]u8 = undefined;
    const safe_identifier = savedata.sanitizeName(title_identifier, &identifier_storage);
    var path_storage: [savedata.maximum_path]u8 = undefined;
    const path = savedata.joinPath(&path_storage, &.{ home, safe_identifier }) orelse
        return error.NameTooLong;

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, path);
    return cwd.openDir(io, path, .{});
}

fn reportUnresolvedImport(context: ?*anyopaque, diagnostic: runtime.module_graph.UnresolvedImport) void {
    const writer: *std.Io.Writer = @ptrCast(@alignCast(context.?));
    writer.print("  unresolved {s}: {s} {s} {s}\n", .{
        diagnostic.path,
        diagnostic.import.id,
        diagnostic.import.library orelse diagnostic.import.library_code,
        @tagName(diagnostic.import.symbol_type),
    }) catch {};
}

fn presentMacFrame(_: ?*anyopaque, frame: vulkan.PresentedFrame) bool {
    return @import("macos/scanout.zig").presentRgba(frame.width, frame.height, frame.row_pitch_bytes, frame.pixels);
}

const mac_gpu_stall_seconds = 30;

fn stopUnresponsiveMoltenVK(target: u64, observed: u64) noreturn {
    // The device may still own guest memory. Skip driver teardown and exit
    // handlers that could wait on the same queue or release live resources.
    var buffer: [256]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "[gpu timeout] MoltenVK did not complete the wait within {d}s (target={d}, observed={d}). Disable MoltenVK in Settings > Launch options before retrying.\n", .{
        mac_gpu_stall_seconds, target, observed,
    }) catch unreachable;
    _ = std.c.write(std.c.STDERR_FILENO, message.ptr, message.len);
    std.c._exit(1);
}

fn resolveVideoOutBuffer(_: ?*anyopaque, flip: gpu.state.Flip) ?vulkan.DisplayBuffer {
    const registration = runtime.firmware.video_out.resolveFlip(flip) orelse return null;
    return .{
        .address = registration.data_address,
        .width = registration.attribute.width,
        .height = registration.attribute.height,
        .pitch_in_pixels = registration.attribute.pitch_in_pixels,
        .tiling_mode = registration.attribute.tiling_mode,
        .pixel_format = registration.attribute.pixel_format,
    };
}

fn resolveD3D12VideoOutBuffer(flip: gpu.state.Flip) ?d3d12.backend.DisplayBuffer {
    const buffer = resolveVideoOutBuffer(null, flip) orelse return null;
    return .{ .address = buffer.address, .width = buffer.width, .height = buffer.height, .pitch_in_pixels = buffer.pitch_in_pixels, .tiling_mode = buffer.tiling_mode, .pixel_format = buffer.pixel_format };
}

fn stopUnsupportedD3D12(_: d3d12.backend.Error) void {
    // Do not let the title wait forever for labels belonging to rejected GPU
    // work. Match the contained guest-fault shutdown, including pad feedback.
    std.debug.print("The experimental DirectX 12 backend cannot execute this submission yet. Select Vulkan to run this title.\n", .{});
    runtime.firmware.libs.pad.reset();
    std.process.exit(1);
}

fn listVideoOutAddresses(_: ?*anyopaque, out: []u64) usize {
    return runtime.firmware.video_out.copyRegisteredAddresses(out);
}

fn updateHostWindowFps(context: ?*anyopaque, fps_tenths: u32) void {
    const host_window: *window.HostWindow = @ptrCast(@alignCast(context orelse return));
    host_window.updateFps(fps_tenths);
}

fn appendUnityDeferredModules(
    allocator: std.mem.Allocator,
    io: std.Io,
    title_root: []const u8,
    modules: *std.ArrayList([]const u8),
) !void {
    var directory = std.Io.Dir.cwd().openDir(io, title_root, .{}) catch return;
    defer directory.close(io);
    const candidates = [_][]const u8{
        "Media/Plugins/lib_burst_generated.prx",
        "Media/Plugins/SaveData.prx",
        "Media/Plugins/PSN.prx",
        "Media/Plugins/PSNCore.prx",
        // Unity resolves this through P/Invoke, without a DT_NEEDED edge.
        // KeyWe's user/save initialization aborts if the shipped dialog
        // plug-in is absent from the deferred module graph.
        "Media/Plugins/Dialogs.prx",
        // FMOD is resolved through IL2CPP P/Invoke, so it has no DT_NEEDED
        // edge from the executable. A missing library aborts platform startup
        // in titles that initialize audio before creating their main menu.
        "Media/Plugins/libfmod.prx",
        "Media/Plugins/libfmodstudio.prx",
    };
    for (candidates) |path| {
        _ = directory.statFile(io, path, .{}) catch continue;
        try modules.append(allocator, path);
    }
}

fn reportRelocation(
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
    node: *runtime.module_graph.Module,
    target: u64,
) !void {
    const mapped = &node.mapped.?;
    if (target < mapped.load_bias) return;
    const target_offset = target - mapped.load_bias;
    try writer.print("  rip-relative target: 0x{x} (image+0x{x})\n", .{ target, target_offset });
    var encoded_value: [8]u8 = undefined;
    if (mapped.address_space.read(target, &encoded_value)) |_| {
        try writer.print("  current target value: 0x{x}\n", .{std.mem.readInt(u64, &encoded_value, .little)});
    } else |_| {}

    var imports = loader.collectImports(allocator, node.image, &node.dynamic_info) catch return;
    defer imports.deinit(allocator);
    for (imports.items.items) |import| {
        if (import.target_offset != target_offset) continue;
        try writer.print("  referenced import: {s} {s}\n", .{
            import.id,
            import.library orelse import.library_code,
        });
    }

    const tables = [_]struct {
        bytes: []const u8,
        kind: loader.relocations.TableKind,
    }{
        .{
            .bytes = node.dynamic_info.tableData(
                node.image,
                node.dynamic_info.rela_offset,
                node.dynamic_info.rela_size,
            ) catch &.{},
            .kind = .general,
        },
        .{
            .bytes = node.dynamic_info.tableData(
                node.image,
                node.dynamic_info.jmprel_offset,
                node.dynamic_info.jmprel_size,
            ) catch &.{},
            .kind = .plt,
        },
    };
    for (tables) |table_data| {
        const table = loader.relocations.Table.init(table_data.bytes, table_data.kind) catch continue;
        for (table.entries) |relocation| {
            if (relocation.offset != target_offset) continue;
            try writer.print("  relocation: {s}, symbol={d}, addend={d}\n", .{
                @tagName(relocation.relocationType()),
                relocation.symbolIndex(),
                relocation.addend,
            });
        }
    }
}

/// Prints a bounded view of a pointer retained in the guest registers at a
/// fault. Error and assertion paths commonly pass either a text message or a
/// small object containing one to libc before trapping. Keeping the probe in
/// the runner means the bytes are captured before process teardown unmaps the
/// allocation that explains the failure.
fn reportGuestPointer(
    writer: *std.Io.Writer,
    address_space: anytype,
    label: []const u8,
    address: u64,
) !void {
    if (address < 0x1_0000) return;
    const mapping = address_space.query(address, false) orelse return;
    if (!mapping.protection.read or address >= mapping.end()) return;

    const available = mapping.end() - address;
    const byte_count: usize = @intCast(@min(available, 96));
    if (byte_count == 0) return;
    var bytes: [96]u8 = undefined;
    address_space.read(address, bytes[0..byte_count]) catch return;

    const mapping_name = std.mem.sliceTo(&mapping.name, 0);
    try writer.print("  {s}@0x{x} mapping={s}", .{ label, address, @tagName(mapping.kind) });
    if (mapping_name.len != 0) try writer.print(" name={s}", .{mapping_name});
    try writer.print(" range=0x{x}..0x{x}\n", .{ mapping.address, mapping.end() });

    var row: usize = 0;
    while (row < byte_count) : (row += 16) {
        const end = @min(row + 16, byte_count);
        try writer.print("    +0x{x:0>2}:", .{row});
        for (bytes[row..end]) |byte| try writer.print(" {x:0>2}", .{byte});
        var padding = end;
        while (padding < row + 16) : (padding += 1) try writer.writeAll("   ");
        try writer.writeAll("  |");
        for (bytes[row..end]) |byte| {
            try writer.writeByte(if (byte >= 0x20 and byte < 0x7f) byte else '.');
        }
        try writer.writeAll("|\n");
    }
}

pub fn main(init: std.process.Init) !void {
    if (!try run(init)) std.process.exit(1);
}

fn run(init: std.process.Init) !bool {
    const io = init.io;
    const startup_arena = init.arena.allocator();
    // The process init arena intentionally ignores individual frees. That is
    // useful for short-lived CLI parsing but disastrous for a long-running
    // renderer: temporary uploads, readbacks, tiled frames, and grown array
    // capacities would all remain committed until process exit. Use the
    // thread-safe freeing allocator for runtime-owned state instead.
    const allocator = std.heap.smp_allocator;

    var stderr_buffer: [2048]u8 = undefined;
    // The launcher gives both streams the same log file. Positional writers
    // each start at offset zero and overwrite guest output and diagnostics.
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    var stdout_buffer: [2048]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const out = &stdout_writer.interface;

    const args = try init.minimal.args.toSlice(startup_arena);
    const has_app0_override = args.len == 4 and std.mem.eql(u8, args[1], "--app0");
    if (args.len != 2 and !has_app0_override) {
        try stderr.writeAll(usage);
        try stderr.flush();
        return false;
    }
    const executable_path = if (has_app0_override) args[3] else args[1];
    // A `.zar` input streams the title read-only: either directly, with
    // `eboot.bin` at the archive root, or through --app0 with an
    // archive-relative executable. A directory that merely ends in `.zar`
    // stays a directory.
    const archive_path: ?[]const u8 = if (has_app0_override)
        (if (isArchivePath(args[2]) and !isDirectoryPath(io, args[2])) args[2] else null)
    else
        (if (isArchivePath(executable_path) and !isDirectoryPath(io, executable_path)) executable_path else null);
    const archive_executable: []const u8 = if (has_app0_override) args[3] else "eboot.bin";
    const mac_runner = builtin.os.tag == .macos and builtin.cpu.arch == .x86_64;
    const selected_api = if (init.minimal.environ.getAlloc(allocator, graphics_api.environment_name)) |value| api: {
        defer allocator.free(value);
        break :api graphics_api.Api.parse(value) orelse {
            try stderr.print("Invalid {s}='{s}'; expected vulkan or d3d12\n", .{ graphics_api.environment_name, value });
            try stderr.flush();
            return false;
        };
    } else |_| graphics_api.default;
    if (!selected_api.supportsPlatform(builtin.os.tag)) {
        try stderr.print("{s} is unavailable on {s}; select Vulkan\n", .{ selected_api.label(), @tagName(builtin.os.tag) });
        try stderr.flush();
        return false;
    }
    const title_root = if (has_app0_override)
        args[2]
    else
        std.fs.path.dirname(executable_path) orelse ".";

    var emu = runtime.Runtime{};
    try emu.init(allocator);
    defer emu.deinit();

    const output_mode = if (init.minimal.environ.getAlloc(allocator, display_mode.environment_name)) |value| mode: {
        defer allocator.free(value);
        break :mode display_mode.Mode.parse(value) orelse {
            try stderr.print("Invalid {s}='{s}'; using 1080p\n", .{ display_mode.environment_name, value });
            try stderr.flush();
            break :mode display_mode.default;
        };
    } else |_| display_mode.default;
    runtime.firmware.video_out.configureOutputResolution(output_mode.width(), output_mode.height());
    const render_preset = if (init.minimal.environ.getAlloc(allocator, performance_mode.environment_name)) |value| mode: {
        defer allocator.free(value);
        break :mode performance_mode.Mode.parse(value) orelse {
            try stderr.print("Invalid {s}='{s}'; using {s}\n", .{
                performance_mode.environment_name, value, performance_mode.default.value(),
            });
            try stderr.flush();
            break :mode performance_mode.default;
        };
    } else |_| performance_mode.default;
    const user_service = runtime.firmware.libs.user_service;
    const game_preset = if (init.minimal.environ.getAlloc(allocator, user_service.game_preset_environment)) |value| mode: {
        defer allocator.free(value);
        break :mode user_service.GamePresetPriority.parse(value) orelse {
            try stderr.print("Invalid {s}='{s}'; using game default\n", .{ user_service.game_preset_environment, value });
            try stderr.flush();
            break :mode user_service.GamePresetPriority.game_default;
        };
    } else |_| user_service.GamePresetPriority.performance;
    user_service.configureGamePreset(game_preset);
    const fps_limit = if (init.minimal.environ.getAlloc(allocator, frame_limit.environment_name)) |value| limit: {
        defer allocator.free(value);
        break :limit frame_limit.Limit.parse(value) orelse {
            try stderr.print("Invalid {s}='{s}'; expected 30, 60, 120 or 0; leaving flips uncapped\n", .{ frame_limit.environment_name, value });
            try stderr.flush();
            break :limit frame_limit.default;
        };
    } else |_| frame_limit.default;
    runtime.firmware.video_out.setFrameLimit(fps_limit.hz());
    // Unset PS5_GAME_PRESET matches the launcher: priority 1. Yotei stores
    // that as internal mode 2, the 1080p preference without ray tracing.
    // Output status reports HD, SDR and 59.94 Hz, and does not offer 120 Hz.
    try out.print("  Output  {d}x{d}, VideoOut class {d}, SDR 59.94 Hz; 120 Hz modes are not offered\n", .{
        output_mode.width(), output_mode.height(), runtime.firmware.video_out.outputResolutionClass(),
    });
    try out.print("  Preset  {s}\n", .{render_preset.label()});
    if (fps_limit.hz() != 0) {
        try out.print("  Frame limit  {d} FPS\n", .{fps_limit.hz()});
    } else {
        try out.writeAll("  Frame limit  none\n");
    }
    if (mac_runner) {
        try out.writeAll("  Experimental macOS x86-64 CPU bridge\n");
    } else {
        try out.print("  Renderer  {s}{s}\n", .{ selected_api.label(), if (selected_api == .d3d12) " (experimental; incomplete guest graphics support)" else "" });
    }
    try out.print("  Game preference  {s}; applied by titles that read system game presets\n", .{game_preset.label()});
    try out.flush();

    // Archive dumps stay mounted for the whole run: the module graph copies
    // what it maps, but title file I/O streams from the reader.
    var archive_reader: ?*zarchive.Reader = null;
    defer if (archive_reader) |reader| reader.close();
    if (archive_path) |path| {
        archive_reader = openTitleArchive(io, path) catch |err| {
            try stderr.print("cannot open {s}: {s}\n", .{ path, @errorName(err) });
            try stderr.flush();
            return false;
        };
        const executable = archive_reader.?.lookup(archive_executable) orelse {
            try stderr.print("{s} not found in {s}\n", .{ archive_executable, path });
            try stderr.flush();
            return false;
        };
        if (!archive_reader.?.isFile(executable)) {
            try stderr.print("{s} in {s} is not a file\n", .{ archive_executable, path });
            try stderr.flush();
            return false;
        }
        try out.print("  Archive  {s}\n", .{path});
        try out.flush();
    }

    // The directory holding the executable is what a title sees as /app0.
    // An archive dump serves the same mount, streamed without extracting.
    // Opened here (rather than after the graph) because the title identity
    // below feeds graph construction for driver-routed titles.
    var content: ?std.Io.Dir = null;
    defer if (content) |*directory| directory.close(io);
    if (archive_reader == null) {
        content = std.Io.Dir.cwd().openDir(io, title_root, .{}) catch |err| {
            try stderr.print("cannot open {s}: {s}\n", .{ title_root, @errorName(err) });
            try stderr.flush();
            return false;
        };
    }

    var title_identifier_storage: [runtime.firmware.savedata.maximum_slot_name]u8 = undefined;
    const title_identifier = if (archive_reader) |reader|
        readTitleIdentifierArchive(reader, &title_identifier_storage) orelse ""
    else if (content) |directory|
        readTitleIdentifier(io, directory, &title_identifier_storage) orelse ""
    else
        "";
    // Deedlit's YoYo runner nests default locks in its allocator and holds
    // another across audio output. Give the waiting game thread a turn
    // before the mixer can start its next blocking submission.
    emu.sync_manager.recursive_default_handoff = std.ascii.eqlIgnoreCase(title_identifier, "PPSA05347");

    // Demon's Souls ships link-time driver shadows its bundled initializer
    // cannot satisfy; route it to the live firmware path instead. See
    // ModuleGraphOptions.ignore_bundled_drivers: big, per-title, deliberate.
    // Trackmania's bundled AGC/AMPR compatibility drivers expect to hook the
    // live kernel and leave the native APR command stream unwritten, which
    // corrupts resource loads. Route them to HLE, where APR buffers are tracked
    // by construction.
    const ignore_bundled_drivers = std.ascii.eqlIgnoreCase(title_identifier, demons_souls_title_id) or
        std.ascii.eqlIgnoreCase(title_identifier, trackmania_title_id);
    if (ignore_bundled_drivers) {
        try out.print("  Drivers  bundled shadows ignored, firmware path\n", .{});
        try out.flush();
    }

    var firmware_bundled_modules: std.ArrayList([]const u8) = .empty;
    defer firmware_bundled_modules.deinit(allocator);
    var firmware_modules_text: ?[]u8 = null;
    defer if (firmware_modules_text) |text| allocator.free(text);
    if (init.minimal.environ.getAlloc(allocator, "PS5_HLE_BUNDLED_MODULES")) |text| {
        firmware_modules_text = text;
        var parts = std.mem.splitScalar(u8, text, ';');
        while (parts.next()) |part| {
            const name = std.mem.trim(u8, part, " \t\r\n");
            if (name.len == 0) continue;
            const extension = std.fs.path.extension(name);
            if (std.mem.indexOfAny(u8, name, "/\\:") != null or
                (!std.ascii.eqlIgnoreCase(extension, ".prx") and !std.ascii.eqlIgnoreCase(extension, ".sprx")))
            {
                try stderr.print("Invalid PS5_HLE_BUNDLED_MODULES entry '{s}': use a .prx/.sprx basename\n", .{name});
                try stderr.flush();
                return false;
            }
            try firmware_bundled_modules.append(allocator, name);
            try out.print("  Drivers  firmware requested for fakelib/{s}\n", .{name});
        }
        try out.flush();
    } else |_| {}

    var preload_modules: std.ArrayList([]const u8) = .empty;
    defer preload_modules.deinit(allocator);
    var preload_text: ?[]u8 = null;
    defer if (preload_text) |text| allocator.free(text);
    if (init.minimal.environ.getAlloc(allocator, "PS5_PRELOAD")) |text| {
        preload_text = text;
        var parts = std.mem.splitScalar(u8, text, ';');
        while (parts.next()) |part| {
            const path = std.mem.trim(u8, part, " \t\r\n");
            if (path.len != 0) try preload_modules.append(allocator, path);
        }
    } else |_| {}

    var deferred_modules: std.ArrayList([]const u8) = .empty;
    defer deferred_modules.deinit(allocator);
    var deferred_text: ?[]u8 = null;
    defer if (deferred_text) |text| allocator.free(text);
    if (init.minimal.environ.getAlloc(allocator, "PS5_DEFERRED_MODULES")) |text| {
        deferred_text = text;
        var parts = std.mem.splitScalar(u8, text, ';');
        while (parts.next()) |part| {
            const path = std.mem.trim(u8, part, " \t\r\n");
            if (path.len != 0) try deferred_modules.append(allocator, path);
        }
    } else |_| {
        // These Unity plug-ins are loaded explicitly after startup rather than
        // through DT_NEEDED. Map them ahead of guest execution, while leaving
        // their constructors deferred until LoadStartModule supplies the real
        // argument block. The environment variable remains the override for
        // uncommon title-specific modules.
        if (archive_reader) |reader| {
            try appendUnityDeferredModulesArchive(allocator, reader, &deferred_modules);
        } else {
            try appendUnityDeferredModules(allocator, io, title_root, &deferred_modules);
        }
    }

    const patch_mode = if (init.minimal.environ.getAlloc(allocator, "PS5_GAME_PATCHES")) |text| mode: {
        defer allocator.free(text);
        break :mode loader.game_patches.Mode.parse(text) catch {
            try stderr.writeAll("Invalid PS5_GAME_PATCHES: use auto, off, or astro-bot-1080p\n");
            try stderr.flush();
            return false;
        };
    } else |_| loader.game_patches.Mode.auto;
    const executable_patch = loader.game_patches.select(patch_mode, title_identifier, output_mode.height()) catch {
        try stderr.writeAll("ASTRO BOT 1080p requires title PPSA21564 and a verified executable\n");
        try stderr.flush();
        return false;
    };

    var graph = if (archive_reader) |reader|
        emu.loadModuleGraphArchive(io, reader, archive_executable, .{
            .executable_patch = executable_patch,
            .preload_modules = preload_modules.items,
            .deferred_modules = deferred_modules.items,
            .ignore_bundled_drivers = ignore_bundled_drivers,
            .firmware_bundled_modules = firmware_bundled_modules.items,
            .diagnostics = .{ .context = stderr, .unresolved_fn = &reportUnresolvedImport },
        }) catch |err| {
            try stderr.print("cannot link {s} in {s}: {s}\n", .{ archive_executable, archive_path.?, @errorName(err) });
            try stderr.flush();
            return false;
        }
    else
        emu.loadModuleGraph(io, executable_path, .{
            .executable_patch = executable_patch,
            .preload_modules = preload_modules.items,
            .deferred_modules = deferred_modules.items,
            .ignore_bundled_drivers = ignore_bundled_drivers,
            .firmware_bundled_modules = firmware_bundled_modules.items,
            .diagnostics = .{ .context = stderr, .unresolved_fn = &reportUnresolvedImport },
        }) catch |err| {
            try stderr.print("cannot link {s}: {s}\n", .{ executable_path, @errorName(err) });
            try stderr.flush();
            return false;
        };
    defer graph.deinit();

    switch (graph.executable_patch_result) {
        .applied => try out.writeAll("  Game patch  ASTRO BOT 1920x1080 internal rendering (PPSA21564 01.018.000; SHA-256 and 13 byte guards verified; memory only)\n"),
        .unsupported_executable => {
            try out.writeAll("  Game patch  ASTRO BOT 1080p not applied: executable SHA-256 is not in the verified profile\n");
            try out.flush();
            if (patch_mode == .astro_bot_1080p) return false;
        },
        .not_requested => {},
    }
    try out.flush();

    // Must precede any guest execution: a throwing title asks the kernel which
    // module owns each return address, and without an answer its runtime finds
    // no handler and terminates instead of recovering.
    const unwind_modules = try graph.publishUnwindModules(allocator);
    defer {
        runtime.firmware.unwind.detach();
        allocator.free(unwind_modules);
    }

    // Titles load some of their own modules by path once running; everything is
    // already mapped, so the request has to resolve to what exists.
    const loaded_modules = try graph.publishModules(allocator, &emu.guest_exports);
    defer {
        runtime.firmware.modules.detach();
        allocator.free(loaded_modules);
    }

    if (archive_reader) |reader| {
        runtime.firmware.filesystem.attachArchive(io, reader);
    } else {
        runtime.firmware.filesystem.attach(io, content.?);
    }
    if (try runtime.firmware.filesystem.configureDisplay(output_mode.width(), output_mode.height())) {
        try out.print("  Unity startup render size {d}x{d} (virtual boot.config)\n", .{ output_mode.width(), output_mode.height() });
        try out.flush();
    }
    // OXIDE's default ray-tracing material pass uses data-dependent shader
    // calls which are not implemented yet. Ask Unreal for its real raster
    // path; never skip those dispatches or modify the installed title files.
    const unreal_ray_tracing = if (init.minimal.environ.getAlloc(allocator, "PS5_UNREAL_RAY_TRACING")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| !std.ascii.eqlIgnoreCase(title_identifier, "PPSA07653");
    if (try runtime.firmware.filesystem.configureUnrealRayTracing(unreal_ray_tracing)) {
        try out.writeAll("  Unreal raster rendering (-noraytracing; virtual command line, PS5_UNREAL_RAY_TRACING=1 restores the title default)\n");
        try out.flush();
    }
    defer runtime.firmware.filesystem.detach();
    runtime.firmware.libs.services.trophies.attach(io, .cwd(), title_identifier);
    defer runtime.firmware.libs.services.trophies.detach();

    const rtc_day_offset: i32 = if (init.minimal.environ.getAlloc(
        allocator,
        "PS5_RTC_DAY_OFFSET",
    )) |text| parse: {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        break :parse std.fmt.parseInt(i32, request, 10) catch 0;
    } else |_| 0;
    runtime.firmware.libs.platform_services.setRtcDayOffset(rtc_day_offset);
    defer runtime.firmware.libs.platform_services.setRtcDayOffset(0);
    if (rtc_day_offset != 0) {
        try out.print("  RTC day offset {d}\n", .{rtc_day_offset});
    }

    // Keep unattended input generic and explicitly selectable. A delayed hold
    // is useful for menus that require a sustained Triangle press, but silently
    // choosing it from a product ID would make controller behaviour title code.
    const automatic_triangle_hold = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_AUTO_HOLD_TRIANGLE",
    ) catch false;
    const automatic_rapid_down = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_AUTO_RAPID_DOWN",
    ) catch false;
    runtime.firmware.libs.pad.setAutomaticProfile(if (automatic_rapid_down)
        .rapid_down
    else if (automatic_triangle_hold)
        .delayed_triangle_hold
    else
        .default);
    runtime.firmware.libs.pad.setDiagnostics(init.minimal.environ.containsUnempty(
        allocator,
        "PS5_PAD_DIAGNOSTICS",
    ) catch false);
    if (init.minimal.environ.getAlloc(allocator, "PS5_INPUT_SCRIPT")) |text| {
        defer allocator.free(text);
        const events = runtime.firmware.libs.pad.setInputScript(text);
        if (events != 0) try out.print("  Input script {d} events\n", .{events});
    } else |_| {}
    var saves = openSaveDataHome(io, title_identifier) catch null;
    defer if (saves) |*directory| directory.close(io);
    defer runtime.firmware.filesystem.unmountSaveData();

    var download_data: ?std.Io.Dir = openWritableTitleData(io, download_data_home, title_identifier) catch |err| blk: {
        try stderr.print("cannot prepare /download0: {s}\n", .{@errorName(err)});
        try stderr.flush();
        break :blk null;
    };
    defer if (download_data) |*directory| directory.close(io);
    if (download_data) |directory| runtime.firmware.filesystem.attachDownloadData(directory);
    defer runtime.firmware.filesystem.detachDownloadData();

    // Unity validates the mount returned by AppContent before publishing its
    // temporaryCachePath. A successful mount backed by no filesystem produced
    // an empty path and stopped new-save creation before loading a level.
    var temporary_data: ?std.Io.Dir = openWritableTitleData(io, temporary_data_home, title_identifier) catch |err| blk: {
        try stderr.print("cannot prepare /temp0: {s}\n", .{@errorName(err)});
        try stderr.flush();
        break :blk null;
    };
    defer if (temporary_data) |*directory| directory.close(io);
    if (temporary_data) |directory| runtime.firmware.filesystem.attachTemporaryData(directory);
    defer runtime.firmware.filesystem.detachTemporaryData();

    // Propagation reports no paths unless a diagnosis asks the module to
    // refuse, as it did before titles were known to require it.
    runtime.firmware.libs.audio_propagation.configureNoPropagation(
        !(init.minimal.environ.containsUnempty(allocator, "PS5_AUDIO_PROPAGATION_UNSUPPORTED") catch false),
    );

    // A contained fault prints the retained calls afterwards, but a process
    // that dies outright takes the buffer with it. This is the escape hatch for
    // those, and it is far too noisy for anything else.
    //
    // The value may name which entry points to print, as comma-separated
    // fragments of their names. That is not a convenience: printing every call
    // costs more than the calls do, so a title that would reach its render loop
    // in a second never gets there under a full trace — and the render loop is
    // exactly what one wants to watch. Anything other than a bare "1" is read
    // as a filter.
    if (init.minimal.environ.getAlloc(allocator, "PS5_TRACE")) |text| {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        if (request.len != 0) {
            runtime.firmware.trace.setLive(true);
            if (!std.mem.eql(u8, request, "1")) {
                runtime.firmware.trace.setLiveFilter(request);
                try out.print("  tracing only calls matching: {s}\n", .{request});
            }
        }
    } else |_| {}

    // Which firmware entry points a frame is actually spent inside. The
    // renderer profiles its own work; this covers everything else.
    if (init.minimal.environ.getAlloc(allocator, "PS5_HLE_PROFILE")) |text| {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        if (request.len != 0 and !std.mem.eql(u8, request, "0")) {
            runtime.firmware.trace.enableProfile();
            try out.print("  profiling firmware call totals every 10s\n", .{});
        }
    } else |_| {}

    if (init.minimal.environ.getAlloc(allocator, "PS5_TRACE_FAILURES")) |text| {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        if (request.len != 0 and !std.mem.eql(u8, request, "0")) {
            runtime.firmware.trace.setLive(true);
            runtime.firmware.trace.setLiveFailuresOnly(true);
            try out.print("  tracing failed firmware calls only\n", .{});
        }
    } else |_| {}

    // Arms a one-shot snapshot of the guest stack at one firmware call, named by
    // its number in the trace. The trace says which calls a title made; this
    // says which of the title's own code made one of them, which is the only
    // question left once a call is seen to repeat thousands of times.
    if (init.minimal.environ.getAlloc(allocator, "PS5_STACK_AT")) |text| {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        const separator = std.mem.lastIndexOfScalar(u8, request, ':');
        const name = if (separator) |at| request[0..at] else request;
        const occurrence = if (separator) |at|
            std.fmt.parseInt(u64, request[at + 1 ..], 10) catch 0
        else
            1;
        if (occurrence == 0 or name.len == 0) {
            try stderr.print(
                "PS5_STACK_AT wants <entry point>[:<call number>], not {s}\n",
                .{request},
            );
            try stderr.flush();
        } else {
            runtime.firmware.trace.captureStackAt(name, occurrence);
        }
    } else |_| {}

    // Live GPU submissions use the same serialized PM4 scheduler as tracing.
    // The host renderer stays optional so loader/CPU diagnostics remain useful
    // on machines without a Vulkan presentation device.
    var host_window = window.HostWindow{};
    var window_initialized = false;
    var renderer: vulkan.Renderer = undefined;
    var renderer_initialized = false;
    var directx_renderer: ?d3d12.Renderer = null;
    var directx_capture = D3D12Capture{ .io = io, .allocator = allocator };
    defer if (directx_capture.path) |path| allocator.free(path);
    defer {
        // Stop every guest worker before taking away callbacks it may still be
        // executing, then release Vulkan before destroying the HWND surface.
        emu.disableCpuDispatcher();
        runtime.firmware.libs.videodec2.attachVideoFrameSink(null);
        runtime.firmware.libs.agc_submit.attachBackend(null);
        if (renderer_initialized) renderer.deinit();
        if (!mac_runner) {
            if (directx_renderer) |*directx| directx.deinit();
            if (window_initialized) host_window.deinit();
        }
    }

    const force_headless = init.minimal.environ.containsUnempty(allocator, "PS5_HEADLESS") catch false;
    if (selected_api == .d3d12 and force_headless) {
        try stderr.writeAll("DirectX 12 headless game execution is not implemented; unset PS5_HEADLESS or select Vulkan.\n");
        try stderr.flush();
        return false;
    }
    const show_fps = init.minimal.environ.containsUnempty(allocator, "PS5_SHOW_FPS") catch false;
    const enable_cpu_wait_diagnostics = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_CPU_WAIT_DIAGNOSTICS",
    ) catch false;
    const enable_vulkan_validation = init.minimal.environ.containsUnempty(allocator, "PS5_VULKAN_VALIDATION") catch false;
    if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_TIMESTAMPS")) |text| {
        defer allocator.free(text);
        @atomicStore(bool, &vulkan.backend.gpu_timestamp_profiling, std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "1"), .monotonic);
    } else |_| {}
    const capture_first_graphics_frame = init.minimal.environ.containsUnempty(allocator, "PS5_CAPTURE_FIRST_FRAME") catch false;
    const trace_graphics_frame: ?u64 = if (init.minimal.environ.getAlloc(allocator, "PS5_TRACE_GRAPHICS_FRAME")) |text| parse: {
        defer allocator.free(text);
        const value = std.mem.trim(u8, text, " \t\r\n");
        break :parse std.fmt.parseInt(u64, value, 10) catch null;
    } else |_| null;
    const force_probe_fragment = init.minimal.environ.containsUnempty(allocator, "PS5_PROBE_FRAGMENT_COLOR") catch false;
    const trace_gpu_completion_from_frame: ?u64 = if (init.minimal.environ.getAlloc(allocator, "PS5_TRACE_GPU_COMPLETION_FROM_FRAME")) |text| parse: {
        defer allocator.free(text);
        break :parse std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
    } else |_| null;
    const force_probe_fragment_texture = init.minimal.environ.containsUnempty(allocator, "PS5_PROBE_FRAGMENT_TEXTURE") catch false;
    const force_probe_fragment_parameter = init.minimal.environ.containsUnempty(allocator, "PS5_PROBE_FRAGMENT_PARAMETER") catch false;
    const force_probe_fragment_ui = init.minimal.environ.containsUnempty(allocator, "PS5_PROBE_FRAGMENT_UI") catch false;
    const skip_compute_dispatches = init.minimal.environ.containsUnempty(allocator, "PS5_SKIP_COMPUTE") catch false;
    const environment_skip_compute_until_flip: ?u64 = if (init.minimal.environ.getAlloc(
        allocator,
        "PS5_SKIP_COMPUTE_UNTIL_FLIP",
    )) |text| parse: {
        defer allocator.free(text);
        const value = std.mem.trim(u8, text, " \t\r\n");
        break :parse std.fmt.parseInt(u64, value, 10) catch null;
    } else |_| null;
    // First-frame image passes include persistent atmosphere tables. Keep
    // startup compute unless explicitly suppressed for diagnostics; fullscreen
    // movie prioritization still applies once a decoder becomes active.
    const skip_compute_until_flip = environment_skip_compute_until_flip orelse 0;
    const environment_compute_execution_limit: ?u64 = if (init.minimal.environ.getAlloc(
        allocator,
        "PS5_COMPUTE_EXECUTION_LIMIT",
    )) |text| parse: {
        defer allocator.free(text);
        const value = std.mem.trim(u8, text, " \t\r\n");
        break :parse std.fmt.parseInt(u64, value, 10) catch null;
    } else |_| null;
    const compute_execution_limit = environment_compute_execution_limit;
    const sparse_graphics_draws = init.minimal.environ.containsUnempty(allocator, "PS5_SPARSE_GRAPHICS") catch false;
    const translate_compute_only = init.minimal.environ.containsUnempty(allocator, "PS5_COMPUTE_TRANSLATE_ONLY") catch false;
    const prefer_integrated_gpu = init.minimal.environ.containsUnempty(allocator, "PS5_VULKAN_PREFER_INTEGRATED") catch false;
    const use_big_helmet_gpu_profile = std.ascii.eqlIgnoreCase(title_identifier, "PPSA19943");
    const use_astro_bot_gpu_profile = std.ascii.eqlIgnoreCase(title_identifier, astro_bot_title_id);
    const use_raiden_vulkan_profile = selected_api == .vulkan and std.ascii.eqlIgnoreCase(title_identifier, "PPSA08832");
    const use_charon_vulkan_profile = selected_api == .vulkan and std.ascii.eqlIgnoreCase(title_identifier, "PPSA06603");
    // Charon's Staircase and Severed Steel both issue many short writes
    // between draws. Batch only ordinary memory and keep label writes and
    // guest-visible reads ordered through the existing overlap checks.
    const batch_guest_writes = use_charon_vulkan_profile or
        (selected_api == .vulkan and std.ascii.eqlIgnoreCase(title_identifier, "PPSA05106"));
    // Match the validated gameplay profile without diagnostic flag writes.
    // Other titles retain the smaller active table; every hit checks all bytes.
    vulkan.backend.transient_snapshot_entries = if (use_raiden_vulkan_profile) 4096 else 512;
    // Big Helmet Heroes' and ASTRO BOT's packed 10-bit scanouts have been
    // checked against the CPU conversion. Avoid reading their 4K attachment
    // back every flip: about 32 MiB and 12 ms per ASTRO BOT frame.
    vulkan.backend.gpu_packed_scanout = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_PACKED_SCANOUT")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| use_big_helmet_gpu_profile or use_astro_bot_gpu_profile;
    // Checked BVH traversal renders ray-query compute instead of skipping it.
    // PS5_GPU_BVH=0 restores the skip for comparisons.
    vulkan.backend.checked_bvh_diagnostics = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_BVH")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| true;
    // Keep the GPU fed while the CPU prepares the next resources. This only
    // submits recorded work asynchronously; guest ordering remains intact.
    const default_batch_age_us: u64 = if (use_big_helmet_gpu_profile or use_raiden_vulkan_profile or batch_guest_writes) 1000 else if (use_astro_bot_gpu_profile) 250 else 0;
    vulkan.backend.command_batch_max_ns = (if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_COMMAND_BATCH_US")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10) catch default_batch_age_us, 1000000);
    } else |_| default_batch_age_us) * std.time.ns_per_us;
    const dump_compute_spirv = init.minimal.environ.containsUnempty(allocator, "PS5_DUMP_COMPUTE_SPIRV") catch false;
    const dump_graphics_spirv = init.minimal.environ.containsUnempty(allocator, "PS5_DUMP_GRAPHICS_SPIRV") catch false;
    var renderdoc_flips: renderdoc.Range = if (init.minimal.environ.getAlloc(allocator, "PS5_RENDERDOC_FLIPS")) |text| parse: {
        defer allocator.free(text);
        break :parse renderdoc.parseRange(text) orelse .{ .first = 0, .last = 0 };
    } else |_| .{ .first = 0, .last = 0 };
    // The implicit layer only hooks instance creation with this set, and the
    // in-app start call below matches nothing without the layer in the chain.
    if (renderdoc_flips.first != 0 and !renderdoc.prepareEnvironment()) {
        std.debug.print("[renderdoc] cannot enable the capture layer; capture disabled\n", .{});
        renderdoc_flips = .{ .first = 0, .last = 0 };
    }
    const trace_resource_failures = init.minimal.environ.containsUnempty(allocator, "PS5_TRACE_RESOURCE_FAILURES") catch false;
    const trace_buffer_range: struct { address: u64 = 0, size: usize = 0 } = if (init.minimal.environ.getAlloc(allocator, "PS5_TRACE_BUFFER_RANGE")) |text| parse: {
        defer allocator.free(text);
        var parts = std.mem.splitScalar(u8, text, ':');
        const address = std.fmt.parseInt(u64, parts.next() orelse break :parse .{}, 0) catch break :parse .{};
        const size = std.fmt.parseInt(usize, parts.next() orelse break :parse .{}, 0) catch break :parse .{};
        if (parts.next() != null or size == 0 or address > std.math.maxInt(u64) - size) break :parse .{};
        break :parse .{ .address = address, .size = size };
    } else |_| .{};
    const capture_extended_progress_frames = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_CAPTURE_PROGRESS_FRAMES",
    ) catch false;
    const enable_gpu_experimental = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_GPU_EXPERIMENTAL",
    ) catch false;
    const enable_shader_ssa = enable_gpu_experimental or
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_SSA") catch false);
    const enable_shader_ir = enable_gpu_experimental or enable_shader_ssa or
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_SHADER_IR") catch false);
    const enable_async_pipelines = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_ASYNC_PIPELINES")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| true;
    const adaptive_cpu_workers = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_ADAPTIVE_WORKERS")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| true;
    const cpu_worker_limits = gpu.cpu_workers.policy.defaults(std.Thread.getCpuCount() catch 2);
    var adaptive_compiler_workers = adaptive_cpu_workers;
    const pipeline_compiler_workers = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_COMPILER_WORKERS")) |text| workers: {
        defer allocator.free(text);
        adaptive_compiler_workers = false;
        break :workers std.math.clamp(std.fmt.parseInt(usize, std.mem.trim(u8, text, " \t\r\n"), 10) catch 2, 1, 4);
    } else |_| if (adaptive_cpu_workers) cpu_worker_limits.compilers else 2;
    // These measured workloads spend more on ordering callbacks than they gain
    // from command lookahead. Raiden IV's Vulkan opening also benefits from
    // keeping its short draw preparations on the owner thread.
    // Severed Steel's short packets also cost more to hand to a worker
    // than to process inline. Keep the override for comparisons.
    const parallel_commands = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_PARALLEL_COMMANDS")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| !std.ascii.eqlIgnoreCase(title_identifier, gta_iii_title_id) and !use_big_helmet_gpu_profile and !use_astro_bot_gpu_profile and !use_raiden_vulkan_profile and !batch_guest_writes;
    var adaptive_resource_workers = adaptive_cpu_workers;
    const resource_preparation_workers = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_RESOURCE_WORKERS")) |text| workers: {
        defer allocator.free(text);
        adaptive_resource_workers = false;
        break :workers std.math.clamp(std.fmt.parseInt(usize, std.mem.trim(u8, text, " \t\r\n"), 10) catch 2, 0, gpu.resource_preparation.Pool.maximum_workers);
    } else |_| if (adaptive_cpu_workers) cpu_worker_limits.resources else 2;
    // Use title-isolated catalogs and a versioned descriptor ABI directory.
    // Unknown/nonstandard title identifiers simply run without disk warmup.
    const safe_shader_title = title_identifier.len == 9 and std.mem.startsWith(u8, title_identifier, "PPSA") and
        for (title_identifier[4..]) |character| {
            if (!std.ascii.isDigit(character)) break false;
        } else true;
    const enable_compute_warmup = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_COMPUTE_WARMUP")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "0");
    } else |_| true;
    const compute_warmup_directory = if (enable_async_pipelines and enable_compute_warmup and safe_shader_title)
        try std.fmt.allocPrint(startup_arena, "out/shader-cache/{s}/compute-v1", .{title_identifier})
    else
        null;
    const enable_canonical_aliases = enable_gpu_experimental or
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_CANONICAL_ALIASES") catch false);
    const enable_depth_transfer = enable_gpu_experimental or
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_DEPTH_TRANSFER") catch false);
    const enable_image_state_optimization = use_big_helmet_gpu_profile or use_charon_vulkan_profile or enable_gpu_experimental or
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_IMAGE_STATE_OPT") catch false);
    const use_terminator_gpu_profile = titleUsesTerminatorGpuProfile(title_identifier);
    runtime.firmware.libs.audio.setHostTargetLatencyMilliseconds(if (use_terminator_gpu_profile)
        terminator_audio_latency_ms
    else
        runtime.firmware.libs.audio.default_host_target_latency_ms);
    const force_synchronous_submits = init.minimal.environ.containsUnempty(
        allocator,
        "PS5_GPU_SYNC_SUBMITS",
    ) catch false;
    // Keep independent GPU batches in flight by default. Guest-visible
    // RELEASE/WAIT packets still synchronize explicitly; this only removes
    // unconditional host waits between otherwise ordered Vulkan submissions.
    const enable_timeline_scheduler = !force_synchronous_submits;
    const enable_automatic_timeline_scheduler = enable_timeline_scheduler;
    const force_eager_storage_writes = titleNeedsEagerStorageWrites(title_identifier) or
        (init.minimal.environ.containsUnempty(
            allocator,
            "PS5_GPU_EAGER_STORAGE_WRITES",
        ) catch false);
    // Small compute outputs stay resident until an exact guest-memory read or
    // a host-visible completion publishes them. Eager writeback otherwise
    // forces one submit/fence/readback for every dispatch.
    const defer_small_storage_writes = !force_eager_storage_writes;
    const enable_automatic_deferred_storage_writes = defer_small_storage_writes;
    // End-of-pipe releases were a host wait per packet (about 80 waits and
    // 90 ms on a Big Helmet Heroes gameplay frame). Queuing the label until
    // the device reaches it removes those waits. PS5_GPU_DEFER_INTERNAL_RELEASES=0
    // restores the synchronous publish.
    const defer_internal_releases = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_DEFER_INTERNAL_RELEASES")) |text| enabled: {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        break :enabled request.len != 0 and !std.mem.eql(u8, request, "0");
    } else |_| true;
    // Native Windows writes are observed by the page-fault tracker. Retain
    // unchanged buffers for every title; explicit zero values remain useful
    // for comparisons. Vertex ranges are shortened only after proving every
    // fetch stays inside the original descriptor; unknown indexing keeps it.
    const use_quake_buffer_profile = std.ascii.eqlIgnoreCase(title_identifier, quake_ii_title_id);
    const use_gta_iii_buffer_profile = std.ascii.eqlIgnoreCase(title_identifier, gta_iii_title_id);
    // Bounded live constant-buffer guards remove inactive resource branches
    // from both staging and SPIR-V. Enable the shared read-only graphics path
    // for the title with a validated live comparison; other profiles retain
    // their existing policy until their graphics/performance are checked.
    vulkan.backend.vertex_uniform_specialization = use_gta_iii_buffer_profile;
    vulkan.backend.graphics_uniform_specialization = use_gta_iii_buffer_profile;
    const enable_gpu_page_tracker = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_PAGE_TRACKER")) |text| enabled: {
        defer allocator.free(text);
        const request = std.mem.trim(u8, text, " \t\r\n");
        break :enabled request.len != 0 and !std.mem.eql(u8, request, "0");
    } else |_| builtin.os.tag == .windows or enable_gpu_experimental or use_quake_buffer_profile;
    const bound_vertex_fetches = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_BOUND_VERTEX_FETCHES")) |text| enabled: {
        defer allocator.free(text);
        break :enabled text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| true;
    const reuse_graphics_resources = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_REUSE_GRAPHICS_RESOURCES")) |text| enabled: {
        defer allocator.free(text);
        break :enabled text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| enable_gpu_page_tracker;
    const enable_host_import = !enable_gpu_page_tracker and builtin.os.tag == .windows and
        (init.minimal.environ.containsUnempty(allocator, "PS5_GPU_HOST_IMPORT") catch false);
    // Yotei repeatedly binds multi-megabyte material buffers whose contents
    // remain unchanged. Full-range parallel fingerprints retain their upload.
    // An explicit 0 restores unconditional uploads for comparison.
    const enable_gpu_buffer_content_cache = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_BUFFER_CONTENT_CACHE")) |text| enabled: {
        defer allocator.free(text);
        break :enabled text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id) or use_gta_iii_buffer_profile or
        // ASTRO BOT republishes compute output every frame; unchanged ranges
        // are recognised by fingerprint instead of uploaded again.
        use_astro_bot_gpu_profile;
    // The current D3D12 path publishes attachment snapshots to guest memory.
    // Reuse the bounded copy/tiling pool for these large transfers as well.
    const default_copy_workers: u8 = if (selected_api == .d3d12 or use_big_helmet_gpu_profile or use_gta_iii_buffer_profile or use_astro_bot_gpu_profile or batch_guest_writes or
        std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id) or
        std.ascii.eqlIgnoreCase(title_identifier, little_nightmares_enhanced_title_id)) 4 else 1;
    const gpu_copy_workers: u8 = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_COPY_WORKERS")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(u8, text, 10) catch default_copy_workers, 1, gpu.parallel_copy.Pool.maximum_participants);
    } else |_| default_copy_workers;
    gpu.parallel_copy.guest_copy_pool.participants.store(gpu_copy_workers, .release);
    // Tetris Journey Mode retains about 100 attachments. A 64-entry cache
    // evicts/reimports roughly 60 of them per frame, causing hundreds of MiB
    // of readbacks. Keep its working set resident, as for Yotei.
    // GTA III keeps more than 180 colour attachments, including cube mips.
    // Keeping that measured working set avoids repeated readback and reupload.
    const default_render_targets: usize = if (use_gta_iii_buffer_profile) 256 else if (use_charon_vulkan_profile or std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id) or
        std.ascii.eqlIgnoreCase(title_identifier, tetris_effect_connected_title_id)) 128 else 64;
    const render_target_cache_limit = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_RENDER_TARGETS")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch default_render_targets, 64, 256);
    } else |_| default_render_targets;
    const default_storage_image_mib: usize = if (std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id)) 2560 else 1280;
    const storage_image_cache_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_STORAGE_IMAGE_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch default_storage_image_mib, 128, 4096);
    } else |_| default_storage_image_mib;
    const sampled_image_cache_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_SAMPLED_IMAGE_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(u64, text, 10) catch 2048, 128, 8192);
    } else |_| 2048;
    const prefer_nonlocal_sampled_images = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_NONLOCAL_SAMPLED_IMAGES")) |text| enabled: {
        defer allocator.free(text);
        break :enabled !std.mem.eql(u8, text, "0");
    } else |_| false;
    const sampled_image_device_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_SAMPLED_DEVICE_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(u64, text, 10) catch 3072, 0, 8192);
    } else |_| 3072;
    const default_compute_translation_mib: usize = if (std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id)) 1024 else 256;
    const compute_translation_cache_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_COMPUTE_TRANSLATION_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch default_compute_translation_mib, 64, 1024);
    } else |_| default_compute_translation_mib;
    const default_graphics_translation_mib: usize = if (std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id)) 512 else 256;
    const graphics_translation_cache_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_GRAPHICS_TRANSLATION_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch default_graphics_translation_mib, 64, 1024);
    } else |_| default_graphics_translation_mib;
    // Large working buffers should reside on the GPU regardless of title.
    // This is an allocation budget, not an up-front VRAM reservation; small
    // control buffers keep their directly readable host backing.
    const default_device_storage_mib: usize = 512;
    const device_storage_mib: usize = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_DEVICE_STORAGE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(usize, text, 10) catch default_device_storage_mib, 2048);
    } else |_| default_device_storage_mib;
    const device_storage_min_kib: usize = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_DEVICE_STORAGE_MIN_KIB")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(usize, text, 10) catch 256, 65536);
    } else |_| 256;
    const storage_rename_mib: usize = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_STORAGE_RENAME_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(usize, text, 10) catch 0, 256);
    } else |_| 0;
    // GTA III's completed-buffer working set is about 42 MiB. A 32 MiB
    // pool repeatedly frees allocations needed by the next frame.
    const default_buffer_recycle_mib: usize = if (use_gta_iii_buffer_profile) 64 else 32;
    const buffer_recycle_mib: usize = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_BUFFER_RECYCLE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(usize, text, 10) catch default_buffer_recycle_mib, 256);
    } else |_| default_buffer_recycle_mib;
    const device_detile_sources = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_DEVICE_DETILE_INPUT")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| false;
    const queued_host_storage_uploads = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_QUEUED_HOST_UPLOADS")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| false;
    const retain_storage_buffers = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_RETAIN_STORAGE_BUFFERS")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| enable_gpu_page_tracker or enable_gpu_buffer_content_cache;
    const storage_buffer_cache_mib = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_STORAGE_BUFFER_CACHE_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch 4096, 128, 4096);
    } else |_| 4096;
    const storage_buffer_cache_entries = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_STORAGE_BUFFER_CACHE_ENTRIES")) |text| parse: {
        defer allocator.free(text);
        break :parse std.math.clamp(std.fmt.parseInt(usize, text, 10) catch 4096, 64, 8192);
    } else |_| 4096;

    // What the rendering preset actually selects. Both of these trade a
    // little fidelity margin for throughput once the sampled cache is over
    // budget: reuse hands an evicted image's backing straight to its
    // replacement, and the retirement slack lets retired images drain behind
    // the GPU instead of stopping it at every eviction. Under `graphics` the
    // conservative synchronous paths stay in force. Either can still be set
    // explicitly, which overrides the preset in both directions.
    const speed_preset = render_preset.favorsSpeed();
    vulkan.backend.sampled_backing_reuse = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_SAMPLED_BACKING_REUSE")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| speed_preset;
    // Both default off. The survey costs one block of prints and answers
    // whether the per-level images even have the extents an assembled chain
    // would need; assembly itself has faulted the device before and stays
    // behind its own switch until that question has an answer.
    vulkan.backend.survey_resident_mip_chains = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_MIP_SURVEY")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| false;
    vulkan.backend.trace_materialized_targets = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_TRACE_MATERIALIZE")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| false;
    vulkan.backend.assemble_resident_mip_chains = if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_ASSEMBLE_MIPS")) |text| parse: {
        defer allocator.free(text);
        break :parse text.len != 0 and !std.mem.eql(u8, text, "0");
    } else |_| true;
    const default_retirement_slack_mib: u64 = if (speed_preset) 256 else 0;
    vulkan.backend.sampled_retirement_slack_bytes = (if (init.minimal.environ.getAlloc(allocator, "PS5_GPU_SAMPLED_RETIREMENT_SLACK_MIB")) |text| parse: {
        defer allocator.free(text);
        break :parse @min(std.fmt.parseInt(u64, text, 10) catch default_retirement_slack_mib, 1024);
    } else |_| default_retirement_slack_mib) * 1024 * 1024;
    // The launcher owns the macOS window in a separate process. The runner
    // renders offscreen and sends completed RGBA frames over the VideoOut socket.
    const mac_display = mac_runner and !force_headless and
        (init.minimal.environ.containsUnempty(allocator, "PS5_MAC_VIDEO") catch false);
    const mac_video_only = mac_runner and
        (init.minimal.environ.containsUnempty(allocator, "PS5_MAC_VIDEO_ONLY") catch false);
    if (!mac_runner and selected_api == .d3d12) {
        if (enable_gpu_page_tracker) emu.address_space.?.enableGpuMemoryTracking();
        directx_renderer = try d3d12.Renderer.init(allocator, .{
            .context = &emu.address_space.?,
            .read = runtime.firmware.libs.agc_submit.readGuestMemory,
            .write = runtime.firmware.libs.agc_submit.writeGuestMemory,
            .track_gpu_read = if (enable_gpu_page_tracker) runtime.firmware.libs.agc_submit.trackSnapshotRead else null,
            .gpu_generation = if (enable_gpu_page_tracker) runtime.firmware.libs.agc_submit.snapshotGeneration else null,
            .track_unchanged = if (enable_gpu_page_tracker) runtime.firmware.libs.agc_submit.trackClearDestination else null,
        }, init.minimal.environ.containsUnempty(allocator, "PS5_D3D12_VALIDATION") catch false);
        const directx = &directx_renderer.?;
        directx.deferred_release_observer = runtime.firmware.libs.agc_submit.observeDeferredRelease;
        directx.bound_vertex_fetches = bound_vertex_fetches;
        directx.reuse_color_draws = speed_preset;
        directx.profile.enabled = init.minimal.environ.containsUnempty(allocator, "PS5_D3D12_PROFILE") catch false;
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_CAPTURE_PPM")) |path| {
            directx_capture.path = path;
            directx.on_scanout = D3D12Capture.frame;
            directx.scanout_context = &directx_capture;
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_TEXTURE_CACHE")) |value| {
            defer allocator.free(value);
            if (std.mem.eql(u8, value, "0")) directx.textures.limit = 0;
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_TEXTURE_CACHE_MIB")) |value| {
            defer allocator.free(value);
            directx.textures.limit = @as(usize, @min(std.fmt.parseInt(usize, value, 10) catch 128, 8192)) * 1024 * 1024;
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_TEXTURE_REPORTS")) |value| {
            defer allocator.free(value);
            directx.textures.miss_reports = std.fmt.parseInt(u32, value, 10) catch 0;
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_GUEST_SHADER_CACHE")) |value| {
            defer allocator.free(value);
            if (std.mem.eql(u8, value, "0")) {
                directx.shader_analyses.enabled = false;
                directx.translations.maximum_entries = 0;
            }
        } else |_| {}
        // Same shader lowering as the Vulkan renderer selects.
        directx.shader_analyses.pipeline_options = .{ .enable_typed_ir = enable_shader_ir, .enable_ssa_optimization = enable_shader_ssa };
        directx.draw_batch_limit = d3d12.max_draw_batch;
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_DRAW_BATCH")) |value| {
            defer allocator.free(value);
            directx.draw_batch_limit = std.math.clamp(std.fmt.parseInt(usize, value, 10) catch 1, 1, d3d12.max_draw_batch);
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_SURFACE_CACHE_MIB")) |value| {
            defer allocator.free(value);
            const mib = std.fmt.parseInt(usize, value, 10) catch 512;
            directx.conversion_cache.limit = @min(mib, 1024) * 1024 * 1024;
        } else |_| {}
        if (init.minimal.environ.getAlloc(allocator, "PS5_D3D12_SURFACE_CACHE")) |value| {
            defer allocator.free(value);
            if (std.mem.eql(u8, value, "0")) directx.conversion_cache.limit = 0;
        } else |_| {}
        directx.on_failure = stopUnsupportedD3D12;
        directx.display_resolver = resolveD3D12VideoOutBuffer;
        if (!force_headless) {
            try host_window.initWithRenderer(output_mode.width(), output_mode.height(), "DirectX 12 (experimental)");
            window_initialized = true;
            const native = host_window.nativeHandle() orelse return error.WindowCreationFailed;
            try directx.device.attachWindow(native.window, native.width, native.height);
        }
        if (show_fps) {
            directx.fps_context = &host_window;
            directx.fps_update = updateHostWindowFps;
        }
        runtime.firmware.libs.agc_submit.setParallelCommandExecution(false);
        runtime.firmware.libs.agc_submit.attachBackend(directx.dcbBackend());
        try out.print("  DirectX 12  {s}\n", .{directx.device.info.name()});
        try out.flush();
    } else if (!force_headless and !mac_video_only) live_gpu: {
        const native: ?window.NativeHandle = if (mac_runner) null else handle: {
            host_window.init(output_mode.width(), output_mode.height()) catch |err| {
                try stderr.print("live Vulkan window unavailable: {s}; continuing headless\n", .{@errorName(err)});
                try stderr.flush();
                break :live_gpu;
            };
            window_initialized = true;
            break :handle host_window.nativeHandle() orelse {
                try stderr.writeAll("live Vulkan window returned no native handle; continuing headless\n");
                try stderr.flush();
                break :live_gpu;
            };
        };
        renderer = vulkan.Renderer.init(allocator, .{
            .timeline_watchdog = if (builtin.os.tag == .macos) .{
                .interval_ns = mac_gpu_stall_seconds * std.time.ns_per_s,
                .stop = stopUnresponsiveMoltenVK,
            } else null,
            .enable_validation = enable_vulkan_validation,
            .capture_first_graphics_frame = capture_first_graphics_frame,
            .trace_graphics_frame = trace_graphics_frame,
            .trace_gpu_completion_from_frame = trace_gpu_completion_from_frame,
            .force_probe_fragment = force_probe_fragment,
            .force_probe_fragment_texture = force_probe_fragment_texture,
            .force_probe_fragment_parameter = force_probe_fragment_parameter,
            .force_probe_fragment_ui = force_probe_fragment_ui,
            .skip_compute_dispatches = skip_compute_dispatches,
            .skip_compute_until_flip = skip_compute_until_flip,
            .prioritize_fullscreen_video = std.ascii.eqlIgnoreCase(title_identifier, yotei_title_id),
            .compute_execution_limit = compute_execution_limit,
            .sparse_graphics_draws = sparse_graphics_draws,
            .translate_compute_only = translate_compute_only,
            .prefer_integrated_gpu = prefer_integrated_gpu,
            .dump_compute_spirv = dump_compute_spirv,
            .dump_graphics_spirv = dump_graphics_spirv,
            .renderdoc_first_flip = renderdoc_flips.first,
            .renderdoc_last_flip = renderdoc_flips.last,
            .trace_resource_failures = trace_resource_failures,
            .trace_buffer_address = trace_buffer_range.address,
            .trace_buffer_size = trace_buffer_range.size,
            .capture_extended_progress_frames = capture_extended_progress_frames,
            .enable_shader_ir = enable_shader_ir,
            .enable_shader_ssa_optimization = enable_shader_ssa,
            .enable_async_pipeline_compilation = enable_async_pipelines,
            .pipeline_compiler_workers = pipeline_compiler_workers,
            .adaptive_compiler_workers = adaptive_compiler_workers,
            .resource_preparation_workers = resource_preparation_workers,
            .adaptive_resource_workers = adaptive_resource_workers,
            .compute_warmup_directory = compute_warmup_directory,
            .cache_title = title_identifier,
            .enable_canonical_image_aliases = enable_canonical_aliases,
            .enable_timeline_scheduler = enable_timeline_scheduler,
            .defer_shader_fault_checks = enable_timeline_scheduler,
            .defer_internal_releases = defer_internal_releases,
            .prefer_nonlocal_sampled_images = prefer_nonlocal_sampled_images,
            .sampled_image_device_budget_bytes = sampled_image_device_mib * 1024 * 1024,
            .defer_small_storage_writes = defer_small_storage_writes,
            .enable_depth_transfer = enable_depth_transfer,
            .enable_image_state_optimization = enable_image_state_optimization,
            .render_target_cache_limit = render_target_cache_limit,
            .storage_image_cache_limit = storage_image_cache_mib * 1024 * 1024,
            .sampled_image_cache_budget_bytes = sampled_image_cache_mib * 1024 * 1024,
            .device_detile_sources = device_detile_sources,
            .compute_translation_cache_limit = compute_translation_cache_mib * 1024 * 1024,
            .graphics_translation_cache_limit = graphics_translation_cache_mib * 1024 * 1024,
            .device_storage_budget_bytes = device_storage_mib * 1024 * 1024,
            .device_storage_min_bytes = device_storage_min_kib * 1024,
            .storage_buffer_rename_budget_bytes = storage_rename_mib * 1024 * 1024,
            .buffer_recycle_budget_bytes = buffer_recycle_mib * 1024 * 1024,
            .queued_host_storage_uploads = queued_host_storage_uploads,
            .retain_clean_storage_buffers = retain_storage_buffers,
            .cache_storage_buffer_contents = enable_gpu_buffer_content_cache,
            .bound_vertex_fetches = bound_vertex_fetches,
            .reuse_graphics_resources = reuse_graphics_resources,
            .storage_buffer_cache_budget_bytes = storage_buffer_cache_mib * 1024 * 1024,
            .storage_buffer_cache_entries = storage_buffer_cache_entries,
            .enable_host_import = enable_host_import,
            .native_window = if (native) |handle| .{
                .instance = handle.instance,
                .window = handle.window,
                .width = handle.width,
                .height = handle.height,
            } else null,
        }) catch |err| {
            try stderr.print("Vulkan renderer unavailable: {s}\n", .{@errorName(err)});
            try stderr.flush();
            if (window_initialized) {
                host_window.deinit();
                window_initialized = false;
            }
            break :live_gpu;
        };
        renderer_initialized = true;
        if (mac_runner) {
            if (mac_display) renderer.setPresentationSink(.{ .context = null, .present = presentMacFrame });
        } else {
            renderer.setPresentationSink(renderer.windowPresentationSink());
        }
        if (!mac_runner and show_fps) renderer.setFrameRateSink(.{
            .context = &host_window,
            .update = updateHostWindowFps,
        });
        renderer.setDisplayBufferResolver(.{
            .context = null,
            .resolve = resolveVideoOutBuffer,
            .list_addresses = listVideoOutAddresses,
        });
        const address_space = &emu.address_space.?;
        if (enable_gpu_page_tracker) address_space.enableGpuMemoryTracking();
        address_space.watch_large_uniform_publications = use_raiden_vulkan_profile and enable_gpu_page_tracker;
        vulkan.backend.defer_vector_only_smem = use_raiden_vulkan_profile;
        const guest_memory = vulkan.GuestMemory{
            .host_source = if (enable_host_import) .{
                .context = address_space,
                .identity = runtime.firmware.libs.agc_submit.directMemoryIdentity,
                .acquire = acquireHostMemory,
                .publish = runtime.firmware.libs.agc_submit.publishDirectMemory,
            } else null,
            .context = address_space,
            .read = runtime.firmware.libs.agc_submit.readGuestMemory,
            .write = runtime.firmware.libs.agc_submit.writeGuestMemory,
            .write_uniform32 = runtime.firmware.libs.agc_submit.writeUniformGuestMemory,
            .range_accessible = runtime.firmware.libs.agc_submit.guestRangeAccessible,
            .mapping_identity = runtime.firmware.libs.agc_submit.guestMappingIdentity,
            .can_batch_copy = runtime.firmware.libs.agc_submit.canBatchGuestCopy,
            .can_batch_write = if (batch_guest_writes) runtime.firmware.libs.agc_submit.canBatchGuestWrite else null,
            .clear_generation = if (batch_guest_writes and enable_gpu_page_tracker)
                runtime.firmware.libs.agc_submit.trackClearDestination
            else
                null,
            // Images must detect native CPU writes even without page tracking.
            // Repeated full-buffer hashing is controlled separately by
            // cache_storage_buffer_contents: it can cost more than uploads.
            .fingerprint = runtime.firmware.libs.agc_submit.fingerprintGuestMemory,
            .shader_header = runtime.firmware.libs.agc_submit.findShaderHeader,
            .track_gpu_read = if (enable_gpu_page_tracker)
                runtime.firmware.libs.agc_submit.trackGpuRead
            else
                null,
            .gpu_generation = if (enable_gpu_page_tracker)
                runtime.firmware.libs.agc_submit.gpuGeneration
            else
                null,
            .gpu_tracking_epoch = if (enable_gpu_page_tracker)
                runtime.firmware.libs.agc_submit.gpuTrackingEpoch
            else
                null,
        };
        runtime.firmware.libs.agc_submit.setParallelCommandExecution(parallel_commands);
        runtime.firmware.libs.agc_submit.asynchronous_submissions =
            !(init.minimal.environ.containsUnempty(allocator, "PS5_SYNC_SUBMISSIONS") catch false);
        renderer.deferred_release_observer = runtime.firmware.libs.agc_submit.observeDeferredRelease;
        runtime.firmware.libs.agc_submit.attachBackend(renderer.dcbBackend(guest_memory));
        const video_sink = renderer.videoFrameSink();
        runtime.firmware.libs.videodec2.attachVideoFrameSink(.{
            .context = video_sink.context,
            .submit = video_sink.submit,
            .finish = video_sink.finish,
            .presented = video_sink.presented,
        });
        if (native) |handle| {
            try out.print("  Vulkan  {s} ({d}x{d} VideoOut window)\n", .{ renderer.device_info.name(), handle.width, handle.height });
        } else {
            try out.print("  Vulkan via MoltenVK  {s} ({s})\n", .{ renderer.device_info.name(), if (mac_display) "SwiftUI VideoOut" else "offscreen" });
        }
        try out.print("  scanout channel order uses the registered buffer set\n", .{});
        try out.print("  pipeline compiler worker limit={d} adaptive={any} warmup={s}\n", .{ pipeline_compiler_workers, adaptive_compiler_workers, compute_warmup_directory orelse "disabled" });
        try out.print("  command processors={d}, bounded lookahead={d} per queue\n", .{ if (parallel_commands) @as(u8, 2) else 0, gpu.command_workers.command_lookahead_limit });
        try out.print("  CPU resource preparation worker limit={d} adaptive={any}\n", .{ resource_preparation_workers, adaptive_resource_workers });
        try out.print("  buffer profile quake={d} retain={d} bounded_vertex={d} device_mib={d}\n", .{
            @intFromBool(use_quake_buffer_profile), @intFromBool(retain_storage_buffers), @intFromBool(bound_vertex_fetches), device_storage_mib,
        });
        try out.print(
            "  GPU flags ir={d} ssa={d} async_pso={d} aliases={d} depth_io={d} image_state_opt={d} timeline={d} timeline_auto={d} defer_storage={d} defer_storage_auto={d} page_tracker={d} buffer_content_cache={d} copy_workers={d} render_targets={d} storage_image_mib={d} compute_translation_mib={d} graphics_translation_mib={d}\n",
            .{
                @intFromBool(enable_shader_ir),
                @intFromBool(enable_shader_ssa),
                @intFromBool(enable_async_pipelines),
                @intFromBool(enable_canonical_aliases),
                @intFromBool(enable_depth_transfer),
                @intFromBool(enable_image_state_optimization),
                @intFromBool(enable_timeline_scheduler),
                @intFromBool(enable_automatic_timeline_scheduler),
                @intFromBool(defer_small_storage_writes),
                @intFromBool(enable_automatic_deferred_storage_writes),
                @intFromBool(enable_gpu_page_tracker),
                @intFromBool(enable_gpu_buffer_content_cache),
                gpu_copy_workers,
                render_target_cache_limit,
                storage_image_cache_mib,
                compute_translation_cache_mib,
                graphics_translation_cache_mib,
            },
        );
    }

    if (mac_display and !renderer_initialized) {
        @import("macos/scanout.zig").attach(&emu.address_space.?);
        try out.writeAll("  VideoOut only (GPU rendering disabled)\n");
    }

    try emu.enableNativeCpuDispatcher(io);
    emu.setCpuWaitDiagnostics(enable_cpu_wait_diagnostics);
    const prepared = try emu.prepareInitialThread("eboot-main");
    defer emu.releaseInitialThread(prepared.handle) catch {};

    try out.print("loaded {s}\n", .{executable_path});
    try out.print("  modules {d}\n", .{graph.moduleCount()});
    try out.print("  entry   0x{x}\n", .{graph.executable().entry_point});
    for (graph.nodes.items) |*node| {
        const image = &node.mapped.?;
        try out.print("  image   0x{x} {s}, init={d}\n", .{
            image.load_bias,
            node.path,
            image.init_functions.items.len,
        });
        for (image.init_functions.items) |initializer| {
            try out.print("    initializer 0x{x}\n", .{initializer});
        }
    }
    try out.writeAll("entering guest process\n");
    try out.flush();

    const result = emu.dispatchProcess(
        prepared,
        graph.executable(),
        .{
            .entry = .{ .image_name = if (archive_path != null) std.fs.path.basename(archive_executable) else std.fs.path.basename(executable_path) },
            .modules = graph.modules(),
        },
    ) catch |err| {
        // Ask guest I/O hot paths (AGC suspendPoint spam via `_write`) to exit
        // before the diagnostic dump; otherwise those workers keep burning cores
        // while the report is formatted.
        runtime.firmware.libs.kernel_runtime.requestGuestStop();

        // Symbol-attributed report first: it names the module and, for a call
        // through a null pointer, the caller recovered from the stack. The raw
        // dumps below stay as supporting detail for cases it cannot classify.
        if (graph.buildSymbolMap(allocator)) |built| {
            var map = built;
            defer map.deinit(allocator);
            _ = emu.writeLastFault(&map, stderr) catch {};
        } else |_| {}

        if (emu.lastNativeFault()) |fault| {
            try stderr.print(
                "guest fault: {s}/{s}, code=0x{x}, dispatch=0x{x}, rip=0x{x}, address=0x{x}, rsp=0x{x}\n",
                .{
                    @tagName(fault.info.kind),
                    @tagName(fault.info.access),
                    fault.info.exception_code,
                    emu.lastDispatchedEntry(),
                    fault.info.instruction_address,
                    fault.info.memory_address,
                    fault.info.registers.rsp,
                },
            );
            var stack_words: [64]u64 = undefined;
            if (emu.address_space.?.read(fault.info.registers.rsp, std.mem.sliceAsBytes(&stack_words))) |_| {
                try stderr.writeAll("  stack:");
                for (stack_words[0..8]) |word| try stderr.print(" 0x{x}", .{word});
                try stderr.writeByte('\n');
                var reported_callers: usize = 0;
                for (stack_words) |return_address| {
                    if (reported_callers == 12) break;
                    for (graph.nodes.items) |*node| {
                        const image = &node.mapped.?;
                        if (return_address < image.load_bias + 16) continue;
                        const frame_code = node.image.virtualRange(return_address - image.load_bias - 16, 24) catch continue;
                        try stderr.print("  caller@0x{x} ({s}):", .{ return_address, node.path });
                        for (frame_code) |byte| try stderr.print(" {x:0>2}", .{byte});
                        try stderr.writeByte('\n');
                        var call_index: usize = 0;
                        while (call_index + 6 <= 16) : (call_index += 1) {
                            if (frame_code[call_index] != 0xff or frame_code[call_index + 1] != 0x15) continue;
                            const displacement = std.mem.readInt(i32, frame_code[call_index + 2 ..][0..4], .little);
                            const next_instruction = return_address - 16 + call_index + 6;
                            const target: u64 = @intCast(@as(i64, @intCast(next_instruction)) + displacement);
                            try reportRelocation(stderr, allocator, node, target);
                        }
                        reported_callers += 1;
                        break;
                    }
                }
            } else |_| {}
            try stderr.print(
                "  rax=0x{x} rbx=0x{x} rcx=0x{x} rdx=0x{x} rsi=0x{x} rdi=0x{x} rbp=0x{x}\n",
                .{
                    fault.info.registers.rax,
                    fault.info.registers.rbx,
                    fault.info.registers.rcx,
                    fault.info.registers.rdx,
                    fault.info.registers.rsi,
                    fault.info.registers.rdi,
                    fault.info.registers.rbp,
                },
            );
            const fault_registers = fault.info.registers;
            try reportGuestPointer(stderr, &emu.address_space.?, "rax", fault_registers.rax);
            try reportGuestPointer(stderr, &emu.address_space.?, "rbx", fault_registers.rbx);
            try reportGuestPointer(stderr, &emu.address_space.?, "rcx", fault_registers.rcx);
            try reportGuestPointer(stderr, &emu.address_space.?, "rsi", fault_registers.rsi);
            try reportGuestPointer(stderr, &emu.address_space.?, "rdi", fault_registers.rdi);
            try reportGuestPointer(stderr, &emu.address_space.?, "rbp", fault_registers.rbp);
            const code_start = fault.info.instruction_address -| 16;
            var code: [32]u8 = undefined;
            if (emu.address_space.?.read(code_start, &code)) |_| {
                try stderr.print("  code@0x{x}:", .{code_start});
                for (code) |byte| try stderr.print(" {x:0>2}", .{byte});
                try stderr.writeByte('\n');
            } else |_| {
                for (graph.nodes.items) |*node| {
                    const image = &node.mapped.?;
                    if (code_start < image.load_bias) continue;
                    const bytes = node.image.virtualRange(code_start - image.load_bias, code.len) catch continue;
                    try stderr.print("  file-code@0x{x} ({s}):", .{ code_start, node.path });
                    for (bytes) |byte| try stderr.print(" {x:0>2}", .{byte});
                    try stderr.writeByte('\n');
                    var instruction: usize = 0;
                    while (instruction + 7 <= 16) : (instruction += 1) {
                        if (bytes[instruction] != 0x48 or bytes[instruction + 1] != 0x8b or bytes[instruction + 2] != 0x05) continue;
                        const displacement = std.mem.readInt(i32, bytes[instruction + 3 ..][0..4], .little);
                        const next_instruction = code_start + instruction + 7;
                        const target: u64 = @intCast(@as(i64, @intCast(next_instruction)) + displacement);
                        try reportRelocation(stderr, allocator, node, target);
                        break;
                    }
                    break;
                }
            }
        }
        try stderr.print("guest execution stopped: {s}\n", .{@errorName(err)});
        try stderr.flush();
        // Contained guest faults leave AGC/job workers in tight guest loops that
        // ignore interrupt flags (suspendPoint spam). Joining them in defer hangs
        // while burning every core. After the report is on the host terminal the
        // process has nothing left to do for this title run — exit immediately
        // so the OS reclaims the workers instead of waiting on them.
        // A physical controller otherwise retains its last motor command.
        runtime.firmware.libs.pad.reset();
        std.process.exit(1);
    };

    if (runtime.firmware.trace.isLive()) {
        try stderr.writeAll("[trace] recent firmware calls before guest return:\n");
        try runtime.firmware.trace.write(stderr, runtime.firmware.trace.capacity);
        try stderr.flush();
    }

    const live_threads = emu.liveGuestThreadCount();
    var thread_info: [16]runtime.firmware.libs.kernel_threading.LiveThreadInfo = @splat(.{});
    const reported = @min(emu.liveGuestThreads(&thread_info), thread_info.len);
    var has_non_audio_thread = false;
    for (thread_info[0..reported]) |thread| {
        const name = std.mem.sliceTo(&thread.name, 0);
        if (!std.mem.startsWith(u8, name, "Audio")) has_non_audio_thread = true;
    }
    if (live_threads != 0) {
        try out.print(
            "guest bootstrap returned 0x{x}; {d} guest thread{s} still running\n",
            .{ result, live_threads, if (live_threads == 1) "" else "s" },
        );
        for (thread_info[0..reported]) |thread| {
            try out.print(
                "  live pthread 0x{x} {s}\n",
                .{ thread.entry_point, std.mem.sliceTo(&thread.name, 0) },
            );
        }
        try out.flush();
    }
    if (mac_display and has_non_audio_thread) {
        while (emu.liveGuestThreadCount() != 0) try io.sleep(.fromMilliseconds(10), .awake);
    } else if (!mac_runner and (renderer_initialized or directx_renderer != null) and window_initialized and live_threads != 0 and has_non_audio_thread) {
        while (host_window.isOpen() and emu.liveGuestThreadCount() != 0) {
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
    try out.print("guest process returned 0x{x}\n", .{result});
    try out.flush();
    return true;
}
