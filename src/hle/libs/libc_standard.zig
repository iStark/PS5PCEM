// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! C library imports used directly by guest executables without an SDK libc.
//! Host calls here take byte buffers or scalars with the same representation
//! on both platforms. Keep guest FILE, wchar_t and long out of the host ABI.

const std = @import("std");
const abi = @import("../abi.zig");
const symbols = @import("../symbols.zig");
const trace = @import("../trace.zig");
const runtime = @import("kernel_runtime.zig");

const Host = struct {
    pub extern "c" fn memcpy(dest: [*]u8, src: [*]const u8, size: usize) [*]u8;
    pub extern "c" fn memmove(dest: [*]u8, src: [*]const u8, size: usize) [*]u8;
    pub extern "c" fn memset(dest: [*]u8, value: c_int, size: usize) [*]u8;
    pub extern "c" fn memcmp(a: [*]const u8, b: [*]const u8, size: usize) c_int;
    pub extern "c" fn memchr(data: [*]const u8, value: c_int, size: usize) ?[*]const u8;
    pub extern "c" fn strlen(s: [*:0]const u8) usize;
    pub extern "c" fn strnlen(s: [*]const u8, limit: usize) usize;
    pub extern "c" fn strcmp(a: [*:0]const u8, b: [*:0]const u8) c_int;
    pub extern "c" fn strncmp(a: [*]const u8, b: [*]const u8, size: usize) c_int;
    pub extern "c" fn strstr(s: [*:0]const u8, pattern: [*:0]const u8) ?[*:0]const u8;
    pub extern "c" fn strpbrk(s: [*:0]const u8, pattern: [*:0]const u8) ?[*:0]const u8;
    pub extern "c" fn strchr(s: [*:0]const u8, ch: c_int) ?[*:0]const u8;
    pub extern "c" fn strrchr(s: [*:0]const u8, ch: c_int) ?[*:0]const u8;
    pub extern "c" fn strcat(dest: [*]u8, src: [*:0]const u8) [*]u8;
    pub extern "c" fn strcpy(dest: [*]u8, src: [*:0]const u8) [*]u8;
    pub extern "c" fn strncpy(dest: [*]u8, src: [*]const u8, size: usize) [*]u8;
    pub extern "c" fn strncat(dest: [*]u8, src: [*]const u8, size: usize) [*]u8;
    pub extern "c" fn strspn(s: [*:0]const u8, set: [*:0]const u8) usize;
    pub extern "c" fn strcspn(s: [*:0]const u8, set: [*:0]const u8) usize;
    pub extern "c" fn sin(x: f64) f64;
    pub extern "c" fn cos(x: f64) f64;
    pub extern "c" fn tanh(x: f64) f64;
    pub extern "c" fn log(x: f64) f64;
    pub extern "c" fn log2(x: f64) f64;
    pub extern "c" fn log10(x: f64) f64;
    pub extern "c" fn exp(x: f64) f64;
    pub extern "c" fn exp2(x: f64) f64;
    pub extern "c" fn sinf(x: f32) f32;
    pub extern "c" fn cosf(x: f32) f32;
    pub extern "c" fn acosf(x: f32) f32;
    pub extern "c" fn asinf(x: f32) f32;
    pub extern "c" fn atanf(x: f32) f32;
    pub extern "c" fn tanhf(x: f32) f32;
    pub extern "c" fn logf(x: f32) f32;
    pub extern "c" fn log2f(x: f32) f32;
    pub extern "c" fn log10f(x: f32) f32;
    pub extern "c" fn expf(x: f32) f32;
    pub extern "c" fn exp2f(x: f32) f32;
    pub extern "c" fn pow(x: f64, y: f64) f64;
    pub extern "c" fn powf(x: f32, y: f32) f32;
    pub extern "c" fn fmodf(x: f32, y: f32) f32;
    pub extern "c" fn remainderf(x: f32, y: f32) f32;
    pub extern "c" fn hypotf(x: f32, y: f32) f32;
    pub extern "c" fn atan2f(x: f32, y: f32) f32;
    pub extern "c" fn ldexp(x: f64, exponent: c_int) f64;
    pub extern "c" fn ldexpf(x: f32, exponent: c_int) f32;
    pub extern "c" fn frexp(x: f64, exponent: *c_int) f64;
    pub extern "c" fn frexpf(x: f32, exponent: *c_int) f32;
    pub extern "c" fn llround(x: f64) i64;
    pub extern "c" fn llroundf(x: f32) i64;
};

// Map C conversion and math errors to the current guest thread. These three
// errno values have the same numbers on the supported host C libraries.
fn callWithErrno(comptime function: anytype, args: anytype) @typeInfo(@typeInfo(@TypeOf(function)).pointer.child).@"fn".return_type.? {
    const host_errno = std.c._errno();
    const saved = host_errno.*;
    defer host_errno.* = saved;
    host_errno.* = 0;
    const result = @call(.auto, function, args);
    switch (host_errno.*) {
        22, 33, 34 => |code| runtime.setPosixErrno(code),
        else => {},
    }
    return result;
}

fn mathWrapper(comptime function: anytype) type {
    const info = @typeInfo(@typeInfo(@TypeOf(function)).pointer.child).@"fn";
    const A = info.params[0].type.?;
    const R = info.return_type.?;
    return if (info.params.len == 1) struct {
        fn call(x: A) callconv(abi.guest) R {
            return callWithErrno(function, .{x});
        }
    } else struct {
        fn call(x: A, y: info.params[1].type.?) callconv(abi.guest) R {
            return callWithErrno(function, .{ x, y });
        }
    };
}

const EndPointer = ?*?[*:0]const u8;
const Parse = struct {
    extern "c" fn strtoll(s: [*:0]const u8, end: EndPointer, base: c_int) i64;
    extern "c" fn strtoull(s: [*:0]const u8, end: EndPointer, base: c_int) u64;
    extern "c" fn strtod(s: [*:0]const u8, end: EndPointer) f64;
    extern "c" fn strtof(s: [*:0]const u8, end: EndPointer) f32;
};

fn parseInteger(comptime function: anytype) type {
    const R = @typeInfo(@typeInfo(@TypeOf(function)).pointer.child).@"fn".return_type.?;
    return struct {
        fn call(s: [*:0]const u8, end: EndPointer, base: c_int) callconv(abi.guest) R {
            if (base != 0 and (base < 2 or base > 36)) {
                if (end) |p| p.* = s;
                runtime.setPosixErrno(22);
                return 0;
            }
            return callWithErrno(function, .{ s, end, base });
        }
    };
}

fn strtod(s: [*:0]const u8, end: EndPointer) callconv(abi.guest) f64 {
    return callWithErrno(&Parse.strtod, .{ s, end });
}

fn strtof(s: [*:0]const u8, end: EndPointer) callconv(abi.guest) f32 {
    return callWithErrno(&Parse.strtof, .{ s, end });
}

fn atoi(s: [*:0]const u8) callconv(abi.guest) i32 {
    return @truncate(parseInteger(&Parse.strtoll).call(s, null, 10));
}

fn atof(s: [*:0]const u8) callconv(abi.guest) f64 {
    return strtod(s, null);
}

fn sincos(x: f64, sine: *f64, cosine: *f64) callconv(abi.guest) void {
    sine.* = @sin(x);
    cosine.* = @cos(x);
}

fn sincosf(x: f32, sine: *f32, cosine: *f32) callconv(abi.guest) void {
    sine.* = @sin(x);
    cosine.* = @cos(x);
}

fn classification(comptime check: anytype) *const fn (i32) callconv(abi.guest) i32 {
    return &struct {
        fn call(value: i32) callconv(abi.guest) i32 {
            return @intFromBool(value >= 0 and value <= 255 and check(@intCast(value)));
        }
    }.call;
}

fn tolower(ch: i32) callconv(abi.guest) i32 {
    return if (ch >= 'A' and ch <= 'Z') ch + ('a' - 'A') else ch;
}

fn strcasecmp(a: [*:0]const u8, b: [*:0]const u8) callconv(abi.guest) i32 {
    var i: usize = 0;
    while (true) : (i += 1) {
        const left = tolower(a[i]);
        const right = tolower(b[i]);
        if (left != right or left == 0) return left - right;
    }
}

fn strtokR(input: ?[*:0]u8, separators: [*:0]const u8, saved: *?[*:0]u8) callconv(abi.guest) ?[*:0]u8 {
    const text = input orelse saved.* orelse return null;
    const start = text + Host.strspn(text, separators);
    if (start[0] == 0) {
        saved.* = null;
        return null;
    }
    const end = start + Host.strcspn(start, separators);
    if (end[0] == 0) {
        saved.* = null;
    } else {
        end[0] = 0;
        saved.* = end + 1;
    }
    return start;
}

threadlocal var strtok_next: ?[*:0]u8 = null;

fn strtok(input: ?[*:0]u8, separators: [*:0]const u8) callconv(abi.guest) ?[*:0]u8 {
    return strtokR(input, separators, &strtok_next);
}

fn memrchr(data: [*]const u8, value: i32, len: usize) callconv(abi.guest) ?[*]const u8 {
    const byte: u8 = @truncate(@as(u32, @bitCast(value)));
    const index = std.mem.lastIndexOfScalar(u8, data[0..len], byte) orelse return null;
    return data + index;
}

// The guest uses signed 32-bit wide characters on every host.
fn wcslen(s: [*:0]const i32) callconv(abi.guest) usize {
    return std.mem.len(s);
}

fn wmemchr(s: [*]const i32, value: i32, len: usize) callconv(abi.guest) ?[*]const i32 {
    const index = std.mem.indexOfScalar(i32, s[0..len], value) orelse return null;
    return s + index;
}

fn wmemcmp(a: [*]const i32, b: [*]const i32, len: usize) callconv(abi.guest) i32 {
    return switch (std.mem.order(i32, a[0..len], b[0..len])) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn fpCheck(comptime T: type, comptime predicate: anytype) *const fn (T) callconv(abi.guest) i32 {
    return &struct {
        fn call(value: T) callconv(abi.guest) i32 {
            return @intFromBool(predicate(value));
        }
    }.call;
}

fn exported(comptime name: []const u8, comptime function: anytype) symbols.Export {
    return .{ .name = name, .function = trace.wrap(name, function) };
}

const extra_exports = [_]symbols.Export{
    exported("sincos", &sincos),
    exported("sincosf", &sincosf),
    // C long is 64 bits in the guest, including on Windows hosts.
    exported("lround", &mathWrapper(&Host.llround).call),
    exported("lroundf", &mathWrapper(&Host.llroundf).call),
    exported("strtol", &parseInteger(&Parse.strtoll).call),
    exported("strtoll", &parseInteger(&Parse.strtoll).call),
    exported("strtoul", &parseInteger(&Parse.strtoull).call),
    exported("strtoull", &parseInteger(&Parse.strtoull).call),
    exported("strtof", &strtof),
    exported("strtod", &strtod),
    exported("atoi", &atoi),
    exported("atof", &atof),
    exported("isalnum", classification(std.ascii.isAlphanumeric)),
    exported("isspace", classification(std.ascii.isWhitespace)),
    exported("isupper", classification(std.ascii.isUpper)),
    exported("isxdigit", classification(std.ascii.isHex)),
    exported("tolower", &tolower),
    exported("strcasecmp", &strcasecmp),
    exported("strtok_r", &strtokR),
    exported("strtok", &strtok),
    exported("memrchr", &memrchr),
    exported("wcslen", &wcslen),
    exported("wmemchr", &wmemchr),
    exported("wmemcmp", &wmemcmp),
    exported("__isinff", fpCheck(f32, std.math.isInf)),
    exported("__isfinitef", fpCheck(f32, std.math.isFinite)),
    exported("__isfinite", fpCheck(f64, std.math.isFinite)),
    exported("__isnormalf", fpCheck(f32, std.math.isNormal)),
    exported("__isnormal", fpCheck(f64, std.math.isNormal)),
};

pub fn register(db: *symbols.Database, gpa: std.mem.Allocator, lib: symbols.Library, module: symbols.Module) symbols.Error!void {
    @setEvalBranchQuota(10000);
    inline for (@typeInfo(Host).@"struct".decls) |decl| {
        const function = &@field(Host, decl.name);
        const first_type = @typeInfo(@TypeOf(@field(Host, decl.name))).@"fn".params[0].type.?;
        const entry = if (@typeInfo(first_type) == .float) &mathWrapper(function).call else function;
        try db.add(gpa, lib, module, exported(decl.name, entry));
    }
    try db.addLibrary(gpa, lib, module, &extra_exports);
}

test "guest libc calls use SysV registers and guest type widths" {
    const t = std.testing;
    var db = symbols.Database{};
    defer db.deinit(t.allocator);
    try register(&db, t.allocator, .{ .name = "libSceLibcInternal", .version = 1 }, .{ .name = "libSceLibcInternal" });

    const move: *const fn ([*]u8, [*]const u8, usize) callconv(abi.guest) [*]u8 =
        @ptrFromInt(db.findById("+P6FRGH4LfA", .function).?.address);
    var bytes = "12345".*;
    _ = move(bytes[1..].ptr, &bytes, 4);
    try t.expectEqualStrings("11234", &bytes);
    const round: *const fn (f64) callconv(abi.guest) i64 =
        @ptrFromInt(db.findByName("lround", .function).?.address);
    try t.expectEqual(@as(i64, 4294967297), round(4294967296.5));
    const wide = [_:0]i32{ 0x10000, 0x1234 };
    try t.expectEqual(@as(usize, 2), wcslen(&wide));
}
