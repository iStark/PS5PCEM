// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! AGC's optional GPU workaround library. The emulated base GPU consumes
//! original shaders. AGC checks the global and per-shader predicates before
//! allocating its transcode arena or submitting a conversion to its worker.

const std = @import("std");
const abi = @import("../abi.zig");
const symbols = @import("../symbols.zig");
const trace = @import("../trace.zig");

fn isRequired() callconv(abi.guest) bool {
    return false;
}

fn shaderNeedsWorkaround(_: ?*const anyopaque, _: ?*const anyopaque) callconv(abi.guest) bool {
    return false;
}

// The worker treats a null result as no replacement. There is no transcode
// allocation to make or result handle to return in this profile.
fn withAllocator(_: usize, _: usize, _: usize, _: usize, _: usize, _: usize) callconv(abi.guest) ?*anyopaque {
    return null;
}

fn resultPointer(_: ?*const anyopaque) callconv(abi.guest) ?*anyopaque {
    return null;
}

const name = "libSceShaderTranscode_minimal";
const exports = [_]symbols.Export{
    .{ .name = "sceShaderTranscodeIsRequired", .function = trace.wrap("sceShaderTranscodeIsRequired", &isRequired), .expect_id = "79WM0NIP4P8" },
    .{ .name = name ++ ":prHBgnJWBb4", .function = trace.wrap(name ++ ":prHBgnJWBb4", &shaderNeedsWorkaround), .id_override = "prHBgnJWBb4" },
    .{ .name = "sceShaderTranscodeWithAllocator", .function = trace.wrap("sceShaderTranscodeWithAllocator", &withAllocator), .expect_id = "Pe7m8Y4BZ68" },
    .{ .name = "sceShaderTranscodeGetCode", .function = trace.wrap("sceShaderTranscodeGetCode", &resultPointer), .expect_id = "rzsfUFKB+L8" },
    .{ .name = "sceShaderTranscodeGetHeader", .function = trace.wrap("sceShaderTranscodeGetHeader", &resultPointer), .expect_id = "wDAAPuG6uN4" },
};

pub fn register(db: *symbols.Database, gpa: std.mem.Allocator) symbols.Error!void {
    try db.addLibrary(gpa, .{ .name = name }, .{ .name = name }, &exports);
}

fn lookup(db: *const symbols.Database, id: *const [11]u8, comptime T: type) !T {
    const entry = db.find(.{
        .id = id.*,
        .module = .{ .name = name },
        .library = .{ .name = name },
        .type = .function,
    }) orelse return error.MissingExport;
    return @ptrFromInt(entry.address);
}

test "AGC keeps original shaders without allocating a workaround result" {
    var db = symbols.Database{};
    defer db.deinit(std.testing.allocator);
    try register(&db, std.testing.allocator);
    const required = try lookup(&db, "79WM0NIP4P8", @TypeOf(&isRequired));
    const per_shader = try lookup(&db, "prHBgnJWBb4", @TypeOf(&shaderNeedsWorkaround));
    const convert = try lookup(&db, "Pe7m8Y4BZ68", @TypeOf(&withAllocator));
    const code = try lookup(&db, "rzsfUFKB+L8", @TypeOf(&resultPointer));
    const header = try lookup(&db, "wDAAPuG6uN4", @TypeOf(&resultPointer));
    try std.testing.expect(!required());
    try std.testing.expect(!per_shader(@ptrFromInt(1), @ptrFromInt(1)));
    try std.testing.expect(convert(1, 1, 1, 1, 1, 1) == null);
    try std.testing.expect(code(null) == null);
    try std.testing.expect(header(null) == null);
}
