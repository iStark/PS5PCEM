// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! The C heap uses guest flexible memory. Allocation records stay with the
//! emulator so guest pointers and sizes are checked against the owning chunk.

const std = @import("std");
const memory = @import("memory");
const abi = @import("../abi.zig");
const errno = @import("../errno.zig").Posix;
const symbols = @import("../symbols.zig");
const trace = @import("../trace.zig");
const kernel = @import("kernel_memory.zig");
const runtime = @import("kernel_runtime.zig");

const metadata = std.heap.page_allocator;
const default_alignment = 16;
const chunk_size = 256 * 1024;
const Block = struct { start: usize, len: usize, used: bool = false };
const Chunk = struct {
    start: usize,
    len: usize,
    blocks: std.ArrayList(Block) = .empty,
    hint: usize = 0,

    fn allocate(self: *Chunk, size: usize, alignment: usize) !?[*]u8 {
        for (0..self.blocks.items.len) |offset| {
            const index = (self.hint + offset) % self.blocks.items.len;
            const block = self.blocks.items[index];
            if (block.used or block.len < size) continue;
            const start = std.mem.alignForward(usize, block.start, alignment);
            const end = block.start + block.len;
            if (start > end or size > end - start) continue;
            var parts: [3]Block = undefined;
            var count: usize = 0;
            if (start > block.start) {
                parts[count] = .{ .start = block.start, .len = start - block.start };
                count += 1;
            }
            parts[count] = .{ .start = start, .len = size, .used = true };
            count += 1;
            if (start + size < end) {
                parts[count] = .{ .start = start + size, .len = end - start - size };
                count += 1;
            }
            try self.blocks.replaceRange(metadata, index, 1, parts[0..count]);
            self.hint = (index + count - 1) % self.blocks.items.len;
            return @ptrFromInt(start);
        }
        return null;
    }

    fn deinit(self: *Chunk) void {
        _ = kernel.hostUnmap(self.start, self.len);
        self.blocks.deinit(metadata);
    }
};

var lock: memory.HostMutex = .{};
var chunks: std.ArrayList(Chunk) = .empty;

pub fn reset() void {
    lock.lock();
    defer lock.unlock();
    for (chunks.items) |*chunk| chunk.deinit();
    chunks.deinit(metadata);
    chunks = .empty;
}

fn allocate(bytes: usize, alignment: usize) ?[*]u8 {
    const size = @max(1, bytes);
    if (alignment > (1 << 31)) return null;
    for (chunks.items) |*chunk| {
        if (chunk.allocate(size, alignment) catch return null) |ptr| return ptr;
    }
    const rounded = std.math.add(usize, size, kernel.page_size - 1) catch return null;
    const length = @max(chunk_size, std.mem.alignBackward(usize, rounded, kernel.page_size));
    chunks.ensureUnusedCapacity(metadata, 1) catch return null;
    const shift: u32 = @intCast(@ctz(@max(kernel.page_size, alignment)));
    var address: u64 = 0;
    if (kernel.sceKernelMapNamedFlexibleMemory(&address, length, 3, @bitCast(shift << 24), "libc heap") != 0) return null;
    var chunk = Chunk{ .start = address, .len = length };
    var keep = false;
    defer if (!keep) chunk.deinit();
    chunk.blocks.append(metadata, .{ .start = address, .len = length }) catch return null;
    const result = (chunk.allocate(size, alignment) catch null) orelse return null;
    chunks.appendAssumeCapacity(chunk);
    keep = true;
    return result;
}

const Location = struct { chunk: usize, block: usize };

fn locate(ptr: [*]const u8) ?Location {
    const address = @intFromPtr(ptr);
    for (chunks.items, 0..) |chunk, i| {
        if (address < chunk.start or address - chunk.start >= chunk.len) continue;
        const index = std.sort.partitionPoint(Block, chunk.blocks.items, address, struct {
            fn before(key: usize, block: Block) bool {
                return block.start < key;
            }
        }.before);
        if (index == chunk.blocks.items.len) return null;
        const block = chunk.blocks.items[index];
        return if (block.start == address and block.used) .{ .chunk = i, .block = index } else null;
    }
    return null;
}

fn release(location: Location) void {
    const chunk = &chunks.items[location.chunk];
    var index = location.block;
    chunk.blocks.items[index].used = false;
    if (index + 1 < chunk.blocks.items.len and !chunk.blocks.items[index + 1].used) {
        const next = chunk.blocks.orderedRemove(index + 1);
        chunk.blocks.items[index].len += next.len;
    }
    if (index > 0 and !chunk.blocks.items[index - 1].used) {
        const block = chunk.blocks.orderedRemove(index);
        index -= 1;
        chunk.blocks.items[index].len += block.len;
    }
    chunk.hint = index;
    if (chunk.blocks.items.len == 1) {
        chunk.deinit();
        _ = chunks.swapRemove(location.chunk);
    }
}

fn nomem() ?[*]u8 {
    runtime.setPosixErrno(errno.enomem);
    return null;
}

fn malloc(size: usize) callconv(abi.guest) ?[*]u8 {
    lock.lock();
    defer lock.unlock();
    return allocate(size, default_alignment) orelse nomem();
}

fn free(ptr: ?[*]u8) callconv(abi.guest) void {
    lock.lock();
    defer lock.unlock();
    release(locate(ptr orelse return) orelse return);
}

fn calloc(n: usize, size: usize) callconv(abi.guest) ?[*]u8 {
    const length = std.math.mul(usize, n, size) catch return nomem();
    const ptr = malloc(length) orelse return null;
    @memset(ptr[0..length], 0);
    return ptr;
}

fn realloc(ptr: ?[*]u8, size: usize) callconv(abi.guest) ?[*]u8 {
    const old = ptr orelse return malloc(size);
    lock.lock();
    defer lock.unlock();
    const location = locate(old) orelse return null;
    const old_size = chunks.items[location.chunk].blocks.items[location.block].len;
    if (size == old_size) return old;
    const new = allocate(size, default_alignment) orelse return nomem();
    const count = @min(size, old_size);
    @memcpy(new[0..count], old[0..count]);
    // Splitting a lower free block may have shifted the old block's index.
    release(locate(old).?);
    return new;
}

fn usableSize(ptr: ?[*]const u8) callconv(abi.guest) usize {
    lock.lock();
    defer lock.unlock();
    const location = locate(ptr orelse return 0) orelse return 0;
    return chunks.items[location.chunk].blocks.items[location.block].len;
}

fn duplicate(source: [*]const u8, length: usize) ?[*:0]u8 {
    const size = std.math.add(usize, length, 1) catch return null;
    const result = malloc(size) orelse return null;
    @memcpy(result[0..length], source[0..length]);
    result[length] = 0;
    return @ptrCast(result);
}

fn strdup(source: [*:0]const u8) callconv(abi.guest) ?[*:0]u8 {
    return duplicate(source, std.mem.len(source));
}

fn strndup(source: [*]const u8, limit: usize) callconv(abi.guest) ?[*:0]u8 {
    var len: usize = 0;
    while (len < limit and source[len] != 0) len += 1;
    return duplicate(source, len);
}

fn posixMemalign(out: ?*[*]u8, alignment: usize, size: usize) callconv(abi.guest) i32 {
    const result = out orelse return errno.einval;
    if (alignment < @sizeOf(usize) or !std.math.isPowerOfTwo(alignment)) return errno.einval;
    lock.lock();
    defer lock.unlock();
    result.* = allocate(size, alignment) orelse return errno.enomem;
    return 0;
}

fn alignedAlloc(alignment: usize, size: usize) callconv(abi.guest) ?[*]u8 {
    if (alignment == 0 or !std.math.isPowerOfTwo(alignment) or size % alignment != 0) {
        runtime.setPosixErrno(errno.einval);
        return null;
    }
    lock.lock();
    defer lock.unlock();
    return allocate(size, @max(default_alignment, alignment)) orelse nomem();
}

pub const ext_exports = [_]symbols.Export{
    .{ .name = "malloc", .function = trace.wrap("malloc", &malloc), .expect_id = "gQX+4GDQjpM" },
    .{ .name = "free", .function = trace.wrap("free", &free), .expect_id = "tIhsqj0qsFE" },
    .{ .name = "posix_memalign", .function = trace.wrap("posix_memalign", &posixMemalign), .expect_id = "cVSk9y8URbc" },
};

pub const exports = ext_exports ++ [_]symbols.Export{
    .{ .name = "realloc", .function = trace.wrap("realloc", &realloc) },
    .{ .name = "calloc", .function = trace.wrap("calloc", &calloc) },
    .{ .name = "aligned_alloc", .function = trace.wrap("aligned_alloc", &alignedAlloc) },
    .{ .name = "malloc_usable_size", .function = trace.wrap("malloc_usable_size", &usableSize) },
    .{ .name = "strdup", .function = trace.wrap("strdup", &strdup) },
    .{ .name = "strndup", .function = trace.wrap("strndup", &strndup) },
};

test "guest heap preserves allocations on failure and reuses aligned flexible memory" {
    const t = std.testing;
    var space = try memory.AddressSpace.initWithDirectMemory(t.allocator, kernel.page_size);
    defer space.deinit();
    kernel.init(t.allocator);
    defer kernel.deinit();
    kernel.attachAddressSpace(&space);
    defer kernel.attachAddressSpace(null);
    defer reset();

    const first = malloc(16).?;
    const second = calloc(32, 2).?;
    try t.expectEqualSlices(u8, &([_]u8{0} ** 64), second[0..64]);
    @memset(first[0..16], 42);
    try t.expect(realloc(first, std.math.maxInt(usize)) == null);
    const grown = realloc(first, 4096).?;
    try t.expectEqualSlices(u8, &([_]u8{42} ** 16), grown[0..16]);
    try t.expectEqual(@as(usize, 4096), usableSize(grown));
    try t.expect(space.isMapped(@intFromPtr(grown), 4096));
    var aligned = second;
    try t.expect(alignedAlloc(0, 64) == null);
    try t.expectEqual(errno.einval, posixMemalign(&aligned, 12, 4));
    try t.expectEqual(second, aligned);
    try t.expectEqual(@as(i32, 0), posixMemalign(&aligned, 65536, 5));
    try t.expectEqual(@as(usize, 0), @intFromPtr(aligned) % 65536);
    free(second);
    free(grown);
    free(aligned);
    try t.expectEqual(@as(usize, 0), chunks.items.len);
}
