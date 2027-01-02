// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

const std = @import("std");
const zar = @import("zarchive");
const loader = @import("loader");
const elf = loader.elf;
const paths = @import("paths");

test "macOS library, archive tools and runner handoff" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const meta =
        \\{"titleId":"PPSA12345","localizedParameters":{"defaultLanguage":"en-US",
        \\"en-US":{"titleName":"Fixture"},"ru-RU":{"titleName":"Пример"}}}
    ;
    var image = try videoTestImage(t.allocator);
    defer image.deinit(t.allocator);
    try zar.writeTestArchive(t.io, tmp.dir, "Example game.ZAR", &.{
        .{ .path = "eboot.bin", .data = image.bytes() },
        .{ .path = "sce_sys/param.json", .data = meta },
    });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const result = try std.process.run(t.allocator, t.io, .{
        .argv = &.{ paths.test_runner, paths.app, dir },
    });
    defer t.allocator.free(result.stdout);
    defer t.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        return error.LauncherTestsFailed;
    }
}

// A tiny, self-contained guest. Its three VideoOut calls exercise relocation,
// the firmware ABI and the actual presentation callback in the signed runner.
fn videoTestImage(allocator: std.mem.Allocator) !elf.TestImage {
    const code =
        // Align the stack, then sceVideoOutOpen(0, 0, 0, null).
        "\x48\x83\xec\x08\x31\xff\x31\xf6\x31\xd2\x31\xc9\xff\x15\xee\x2f\x00\x00" ++
        // sceVideoOutRegisterBuffers2(handle, 0, 0, &buffer, 1, &attr, 0, null).
        "\x89\xc7\x31\xf6\x31\xd2\x48\x8d\x0d\xe1\x30\x00\x00" ++
        "\x48\x8d\x05\xda\x32\x00\x00\x48\x89\x01\x41\xb8\x01\x00\x00\x00" ++
        "\x4c\x8d\x0d\xca\x31\x00\x00\x6a\x00\x6a\x00\xff\x15\xc8\x2f\x00\x00" ++
        // sceVideoOutSubmitFlip(1, 0, 0, 0).
        "\x48\x83\xc4\x10\xbf\x01\x00\x00\x00\x31\xf6\x31\xd2\x31\xc9\xff\x15\xbb\x2f\x00\x00" ++
        // The linker can pad a relaxed FS:[0] load, as in Jusant.
        "\x48\x83\xc4\x08\x66\x66\x66\x64\x48\x8b\x04\x25\x00\x00\x00\x00" ++
        // Start XMM0 at zero and XMM8 at all ones. Run SHA1MSG1, SHA1MSG2,
        // SHA1NEXTE and SHA1RNDS4, exercising both REX register extensions.
        "\x66\x0f\xef\xc0\x66\x45\x0f\x76\xc0" ++
        "\x41\x0f\x38\xc9\xc0\x44\x0f\x38\xca\xc0\x44\x0f\x38\xc8\xc0\x41\x0f\x3a\xcc\xc0\x00" ++
        // Check the high dword of XMM0 against 0x7404432e.
        "\x66\x0f\x70\xc0\xff\x66\x0f\x7e\xc0\x3d\x2e\x43\x04\x74\x74\x02\x0f\x0b";
    // Place INSERTQ xmm0, xmm0, 8, 8 at the very end of a host page.
    // Duplicating the low byte gives 0x74042e2e. Return 42 on success.
    const insertq = "\xf2\x0f\x78\xc0\x08\x08";
    const text = "\x00" ** 0x1000 ++ code ++ "\x90" ** (0x1000 - code.len - insertq.len) ++ insertq ++
        "\x66\x0f\x7e\xc0\x3d\x2e\x2e\x04\x74\x74\x02\x0f\x0b\xb8\x2a\x00\x00\x00\xc3";
    // Writable segment at 0x4000. Import slots at +0, buffer at +0x100,
    // a linear 2x1 buffer attribute at +0x200 and red/green pixels at +0x300.
    var data = [_]u8{0} ** 0x308;
    data[0x204] = 1;
    data[0x20c] = 2;
    data[0x210] = 1;
    data[0x214] = 2;
    @memcpy(data[0x300..], &[_]u8{ 255, 0, 0, 255, 0, 255, 0, 255 });

    const names = "\x00libSceVideoOut\x00Up36PTk687E#A#A\x00rKBUtgRrtbk#A#A\x00U46NwOiJpys#A#A\x00";
    var symbols = std.mem.zeroes([4]loader.symbols.Sym);
    var slots = std.mem.zeroes([3]loader.relocations.Rela);
    for (&slots, 0..) |*slot, i| {
        symbols[i + 1].name = @intCast(16 * (i + 1));
        symbols[i + 1].info = 0x12; // Undefined global function.
        slot.offset = 0x4000 + 8 * i;
        slot.info = ((i + 1) << 32) | @intFromEnum(loader.relocations.Type.jump_slot);
    }
    const entries = [_]loader.dynamic.Entry{
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_strtab), .value = 0 },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_strsz), .value = names.len },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_symtab), .value = names.len },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_symtabsz), .value = @sizeOf(@TypeOf(symbols)) },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_jmprel), .value = names.len + @sizeOf(@TypeOf(symbols)) },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_pltrelsz), .value = @sizeOf(@TypeOf(slots)) },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_import_lib), .value = 0x1_0000_0001 },
        .{ .tag = @intFromEnum(loader.dynamic.Tag.sce_module_info), .value = 0x101_0000_0001 },
        .{ .tag = 0, .value = 0 },
    };
    const tables = names.* ++ std.mem.asBytes(&symbols).* ++ std.mem.asBytes(&slots).*;
    const sections = .{ text, &data, std.mem.asBytes(&entries), &tables };
    const types = [_]elf.SegmentType{ .load, .load, .dynamic, .sce_dynlibdata };
    var segments = std.mem.zeroes([4]elf.ProgramHeader);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    inline for (sections, 0..) |bytes, i| {
        segments[i].type = @intFromEnum(types[i]);
        segments[i].flags = if (i == 0) 5 else if (i == 1) 6 else 4;
        segments[i].vaddr = if (i == 1) 0x4000 else 0;
        segments[i].offset = elf.TestImage.payloadOffset(segments.len) + payload.items.len;
        segments[i].filesz = bytes.len;
        segments[i].memsz = if (i < 2) 0x4000 else bytes.len;
        segments[i].@"align" = if (i < 2) 0x4000 else 8;
        try payload.appendSlice(allocator, bytes);
    }
    return elf.TestImage.build(allocator, .sce_dynexec, &segments, payload.items);
}
