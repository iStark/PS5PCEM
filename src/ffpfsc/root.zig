// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Pure-Zig reader for FPFS game dumps (`.ffpfsc`).
//!
//! A `.ffpfsc` dump is a finalised PFS v2 image holding a single compressed
//! file: a nested exFAT volume. This reader walks the outer PFS inode table,
//! decodes the PFSC 64 KiB block stream (each block stored raw or zlib-packed)
//! into the inner exFAT image, then walks that exFAT volume and streams its
//! files out. It is read-only and never mounts anything.

const std = @import("std");

pub const pfs_magic: i64 = 20130315;
pub const pfsc_magic: u32 = 0x43534650;
pub const pfsc_logical_block_size: u32 = 0x10000;

const pfs_mode_signed: u16 = 0x1;
const pfs_mode_64bit_inodes: u16 = 0x2;
const pfs_mode_encrypted: u16 = 0x4;
const inode_size: usize = 0xA8;
const inode_mode_dir: u16 = 0x4000;
const inode_flag_compressed: u32 = 0x1;
const max_inodes: u64 = 4096;
const pfsc_header_size: usize = 0x30;
const pfsc_offsets_offset: u64 = 0x400;
const max_table_bytes: u64 = 64 * 1024 * 1024;
const copy_chunk: usize = 1024 * 1024;

const exfat_end_of_directory: u8 = 0x00;
const exfat_entry_file: u8 = 0x85;
const exfat_entry_stream: u8 = 0xC0;
const exfat_entry_name: u8 = 0xC1;
const exfat_attr_directory: u16 = 0x10;
const exfat_flag_no_fat_chain: u8 = 0x02;
const exfat_fat_end: u32 = 0xFFFFFFFF;

/// An unsigned 32-bit PFS inode as stored in the outer container's table.
const Inode = struct {
    mode: u16,
    flags: u32,
    size: i64,
    size_compressed: i64,
    blocks: u32,
    db: [12]i32,

    fn directory(self: Inode) bool {
        return self.mode & inode_mode_dir != 0;
    }

    fn compressed(self: Inode) bool {
        return self.flags & inode_flag_compressed != 0;
    }

    /// On-disk byte count of the payload (the PFSC blob for a packed file).
    fn storedSize(self: Inode) u64 {
        return @intCast(if (self.compressed()) self.size else self.size_compressed);
    }
};

fn parseInode(buf: []const u8) Inode {
    var inode = Inode{
        .mode = std.mem.readInt(u16, buf[0..2], .little),
        .flags = std.mem.readInt(u32, buf[4..8], .little),
        .size = std.mem.readInt(i64, buf[8..16], .little),
        .size_compressed = std.mem.readInt(i64, buf[16..24], .little),
        .blocks = std.mem.readInt(u32, buf[0x60..0x64], .little),
        .db = undefined,
    };
    for (&inode.db, 0..) |*slot, i| {
        slot.* = std.mem.readInt(i32, buf[0x64 + i * 4 ..][0..4], .little);
    }
    return inode;
}

fn readExactAt(io: std.Io, file: std.Io.File, offset: u64, buffer: []u8) !void {
    const got = try file.readPositionalAll(io, buffer, offset);
    if (got != buffer.len) return error.TruncatedContainer;
}

pub const ExtractResult = struct { files: usize = 0, bytes: u64 = 0 };
pub const ExtractProgress = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, []const u8, u64, u64) void,
};

/// The outer PFS plus its decoded PFSC block stream, exposed as a flat,
/// randomly-addressable logical image of the inner exFAT volume.
pub const Reader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    logical_size: u64,
    block_count: u64,
    blob_base: u64,
    offsets: []u64,
    cache_index: u64 = std.math.maxInt(u64),
    cache_data: []u8,
    scratch: []u8,

    /// Opens a `.ffpfsc` container at `path` inside `dir`. Caller owns the reader.
    pub fn open(io: std.Io, dir: std.Io.Dir, path: []const u8, allocator: std.mem.Allocator) !*Reader {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);

        var sb: [0x400]u8 = undefined;
        const sb_got = try file.readPositionalAll(io, &sb, 0);
        if (sb_got != sb.len) return error.NotContainer;
        const version = std.mem.readInt(u64, sb[0..8], .little);
        const magic = std.mem.readInt(i64, sb[8..16], .little);
        if (magic != pfs_magic or (version != 1 and version != 2)) return error.NotContainer;
        const mode = std.mem.readInt(u16, sb[0x1C..0x1E], .little);
        if (mode & (pfs_mode_signed | pfs_mode_64bit_inodes | pfs_mode_encrypted) != 0) {
            return error.UnsupportedContainer;
        }
        const block_size = std.mem.readInt(u32, sb[0x20..0x24], .little);
        if (block_size == 0 or block_size & 0xFFF != 0) return error.UnsupportedContainer;
        const dinode_count = std.mem.readInt(u64, sb[0x30..0x38], .little);
        const dinode_block_count = std.mem.readInt(u64, sb[0x40..0x48], .little);
        if (dinode_count == 0 or dinode_count > max_inodes) return error.CorruptContainer;
        if (dinode_block_count == 0) return error.CorruptContainer;
        const per_block = block_size / inode_size;
        if (per_block == 0 or (dinode_count - 1) / per_block >= dinode_block_count) {
            return error.CorruptContainer;
        }
        const table_bytes = std.math.mul(u64, dinode_block_count, block_size) catch return error.CorruptContainer;
        if (table_bytes > max_table_bytes) return error.UnsupportedContainer;

        // The inode table follows the superblock in block 1.
        const table = try allocator.alloc(u8, @intCast(table_bytes));
        defer allocator.free(table);
        try readExactAt(io, file, block_size, table);

        var target: ?Inode = null;
        var index: u64 = 0;
        while (index < dinode_count) : (index += 1) {
            const offset = index / per_block * block_size + index % per_block * inode_size;
            const inode = parseInode(table[@intCast(offset)..][0..inode_size]);
            if (!inode.compressed() or inode.directory()) continue;
            if (inode.size < 0) return error.CorruptContainer;
            if (target == null or inode.storedSize() > target.?.storedSize()) target = inode;
        }
        const file_inode = target orelse return error.NotContainer;
        if (file_inode.db[0] < 0) return error.CorruptContainer;

        const stored_size = file_inode.storedSize();
        const blob_base = std.math.mul(u64, @as(u64, @intCast(file_inode.db[0])), block_size) catch
            return error.CorruptContainer;

        const file_size = try file.length(io);
        if (blob_base > file_size or stored_size > file_size - blob_base) return error.TruncatedContainer;

        var head: [pfsc_header_size]u8 = undefined;
        try readExactAt(io, file, blob_base, &head);
        if (std.mem.readInt(u32, head[0..4], .little) != pfsc_magic) return error.NotContainer;
        if (std.mem.readInt(u32, head[4..8], .little) != 0) return error.CorruptContainer;
        if (std.mem.readInt(u32, head[8..12], .little) != 6) return error.CorruptContainer;
        const block_size_field = std.mem.readInt(u32, head[12..16], .little);
        if (block_size_field != pfsc_logical_block_size) return error.UnsupportedContainer;
        if (std.mem.readInt(u64, head[16..24], .little) != block_size_field) return error.CorruptContainer;
        const offsets_offset = std.mem.readInt(u64, head[24..32], .little);
        if (offsets_offset != pfsc_offsets_offset) return error.CorruptContainer;
        const data_offset = std.mem.readInt(u64, head[32..40], .little);
        const logical = std.mem.readInt(i64, head[40..48], .little);
        if (logical < 0) return error.CorruptContainer;
        const logical_size: u64 = @intCast(logical);
        if (logical_size % block_size_field != 0) return error.CorruptContainer;
        const block_count = logical_size / block_size_field;
        if (data_offset < pfsc_logical_block_size or data_offset > stored_size) return error.CorruptContainer;

        const offsets_bytes = std.math.mul(u64, block_count + 1, 8) catch return error.CorruptContainer;
        if (offsets_offset + offsets_bytes > data_offset or offsets_offset + offsets_bytes > stored_size) {
            return error.CorruptContainer;
        }
        if (offsets_bytes > max_table_bytes) return error.UnsupportedContainer;

        const offsets = try allocator.alloc(u64, @intCast(block_count + 1));
        errdefer allocator.free(offsets);
        {
            const raw = try allocator.alloc(u8, @intCast(offsets_bytes));
            defer allocator.free(raw);
            try readExactAt(io, file, blob_base + offsets_offset, raw);
            for (offsets, 0..) |*entry, i| entry.* = std.mem.readInt(u64, raw[i * 8 ..][0..8], .little);
        }
        if (offsets[0] != data_offset) return error.CorruptContainer;
        var i: usize = 1;
        while (i < offsets.len) : (i += 1) {
            if (offsets[i] < offsets[i - 1]) return error.CorruptContainer;
        }
        if (offsets[offsets.len - 1] > stored_size) return error.CorruptContainer;

        const self = try allocator.create(Reader);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .logical_size = logical_size,
            .block_count = block_count,
            .blob_base = blob_base,
            .offsets = offsets,
            .cache_data = &.{},
            .scratch = &.{},
        };
        self.cache_data = try allocator.alloc(u8, pfsc_logical_block_size);
        errdefer allocator.free(self.cache_data);
        self.scratch = try allocator.alloc(u8, pfsc_logical_block_size);
        return self;
    }

    pub fn close(self: *Reader) void {
        self.file.close(self.io);
        self.allocator.free(self.offsets);
        self.allocator.free(self.cache_data);
        self.allocator.free(self.scratch);
        self.allocator.destroy(self);
    }

    /// Decodes the whole container and streams its files into a NEW directory.
    /// Existing output directories are refused.
    pub fn extract(self: *Reader, parent: std.Io.Dir, output: []const u8, progress: ?ExtractProgress) !ExtractResult {
        var exfat = try Exfat.parse(self);
        exfat.visited = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, exfat.cluster_count);
        defer exfat.visited.deinit(self.allocator);

        var plan: std.ArrayList(PlanItem) = .empty;
        defer {
            for (plan.items) |item| self.allocator.free(item.path);
            plan.deinit(self.allocator);
        }
        var total: u64 = 0;
        try walkDirectory(self, exfat, self.allocator, exfat.root_cluster, false, 0, "", &plan, &total);

        var index: usize = 0;
        while (index < plan.items.len) : (index += 1) {
            const item = plan.items[index];
            if (item.is_dir) try walkDirectory(self, exfat, self.allocator, item.first_cluster, item.no_fat_chain, item.length, item.path, &plan, &total);
        }

        try parent.createDir(self.io, output, .default_dir);
        errdefer parent.deleteDir(self.io, output) catch {};
        var dest = try parent.openDir(self.io, output, .{ .follow_symlinks = false });
        defer dest.close(self.io);

        const buffer = try self.allocator.alloc(u8, copy_chunk);
        defer self.allocator.free(buffer);

        var completed: usize = 0;
        errdefer while (completed > 0) {
            completed -= 1;
            const item = plan.items[completed];
            if (item.is_dir) dest.deleteDir(self.io, item.path) catch {} else dest.deleteFile(self.io, item.path) catch {};
        };
        var result: ExtractResult = .{};
        var reported: u64 = 0;
        if (progress) |p| p.update(p.context, "", 0, total);
        for (plan.items) |item| {
            if (item.is_dir) {
                dest.createDir(self.io, item.path, .default_dir) catch |err| return if (err == error.PathAlreadyExists) error.DuplicateArchivePath else err;
                completed += 1;
                continue;
            }
            try extractFile(self, exfat, dest, item, buffer, &result, progress, total, &reported);
            completed += 1;
            result.files += 1;
            if (progress) |p| p.update(p.context, item.path, result.bytes, total);
        }
        return result;
    }

    /// Reads `buffer.len` bytes of the decoded logical image at `offset`.
    fn readLogical(self: *Reader, offset: u64, buffer: []u8) !void {
        if (offset > self.logical_size or buffer.len > self.logical_size - offset) return error.TruncatedContainer;
        var done: usize = 0;
        while (done < buffer.len) {
            const pos = offset + done;
            const block_index = pos / pfsc_logical_block_size;
            const at: usize = @intCast(pos % pfsc_logical_block_size);
            const step: usize = @min(buffer.len - done, pfsc_logical_block_size - at);
            const data = try self.blockAt(block_index);
            @memcpy(buffer[done..][0..step], data[at..][0..step]);
            done += step;
        }
    }

    fn blockAt(self: *Reader, index: u64) ![]const u8 {
        if (self.cache_index == index) return self.cache_data;
        self.cache_index = std.math.maxInt(u64);
        try self.loadBlock(index, self.cache_data);
        self.cache_index = index;
        return self.cache_data;
    }

    fn loadBlock(self: *Reader, index: u64, out: []u8) !void {
        if (index >= self.block_count) return error.CorruptContainer;
        const start = self.offsets[index];
        const end = self.offsets[index + 1];
        if (end < start) return error.CorruptContainer;
        const stored = end - start;
        if (stored > pfsc_logical_block_size) return error.CorruptContainer;
        const absolute = self.blob_base + start;
        if (stored == pfsc_logical_block_size) {
            try readExactAt(self.io, self.file, absolute, out);
            return;
        }
        const scratch = self.scratch[0..@intCast(stored)];
        try readExactAt(self.io, self.file, absolute, scratch);
        var input: std.Io.Reader = .fixed(scratch);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decompress: std.compress.flate.Decompress = .init(&input, .zlib, &window);
        var writer: std.Io.Writer = .fixed(out);
        const written = decompress.reader.streamRemaining(&writer) catch return error.CorruptContainer;
        if (written != out.len or decompress.container_metadata.zlib.adler != std.hash.Adler32.hash(out)) return error.CorruptContainer;
    }
};

const PlanItem = struct {
    path: []u8,
    is_dir: bool,
    first_cluster: u32,
    length: u64,
    valid_length: u64,
    no_fat_chain: bool,
};

/// Reads `first_cluster`'s directory entries and appends every
/// child to `plan`, adding file sizes to `total`.
fn walkDirectory(
    reader: *Reader,
    exfat: Exfat,
    allocator: std.mem.Allocator,
    first_cluster: u32,
    no_fat_chain: bool,
    length: u64,
    prefix: []const u8,
    plan: *std.ArrayList(PlanItem),
    total: *u64,
) !void {
    const blob = try readDirectory(reader, exfat, allocator, first_cluster, no_fat_chain, length);
    defer allocator.free(blob);

    const entry_count = blob.len / 32;
    var idx: usize = 0;
    while (idx < entry_count) {
        const entry = blob[idx * 32 ..][0..32];
        if (entry[0] == exfat_end_of_directory) break;
        if (entry[0] != exfat_entry_file) {
            idx += 1;
            continue;
        }
        const secondary_count: usize = entry[1];
        const attrs = std.mem.readInt(u16, entry[4..6], .little);
        const first_secondary = idx + 1;
        const end = first_secondary + secondary_count;
        if (end > entry_count) return error.CorruptExfat;
        idx = end;
        if (secondary_count == 0) return error.CorruptExfat;

        const stream = blob[first_secondary * 32 ..][0..32];
        if (stream[0] != exfat_entry_stream) return error.CorruptExfat;
        const flags = stream[1];
        const name_length: usize = stream[3];
        const child_cluster = std.mem.readInt(u32, stream[0x14..0x18], .little);
        const data_length = std.mem.readInt(u64, stream[0x18..0x20], .little);
        const valid_length = std.mem.readInt(u64, stream[8..16], .little);
        const is_dir = attrs & exfat_attr_directory != 0;
        if (data_length > reader.logical_size or valid_length > data_length or
            (data_length != 0 and !exfat.validCluster(child_cluster)) or
            (is_dir and (data_length == 0 or data_length != valid_length))) return error.CorruptExfat;
        const child_no_fat = flags & exfat_flag_no_fat_chain != 0;

        var units: [255]u16 = undefined;
        var unit_count: usize = 0;
        var s = first_secondary + 1;
        while (s < end and unit_count < name_length) : (s += 1) {
            const secondary = blob[s * 32 ..][0..32];
            if (secondary[0] != exfat_entry_name) continue;
            var k: usize = 0;
            while (k < 15 and unit_count < name_length and unit_count < units.len) : (k += 1) {
                units[unit_count] = std.mem.readInt(u16, secondary[2 + k * 2 ..][0..2], .little);
                unit_count += 1;
            }
        }
        if (unit_count == 0 or unit_count != name_length) return error.CorruptExfat;

        var name_buf: [255 * 4]u8 = undefined;
        const name_len = std.unicode.utf16LeToUtf8(&name_buf, units[0..unit_count]) catch return error.CorruptExfat;
        const name = name_buf[0..name_len];
        if (!@import("archive_path").safeComponent(name)) return error.UnsafePath;

        const path = if (prefix.len == 0)
            try allocator.dupe(u8, name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
        if (path.len > 4096) {
            allocator.free(path);
            return error.NameTooLong;
        }
        plan.append(allocator, .{
            .path = path,
            .is_dir = is_dir,
            .first_cluster = child_cluster,
            .length = data_length,
            .valid_length = valid_length,
            .no_fat_chain = child_no_fat,
        }) catch |err| {
            allocator.free(path);
            return err;
        };
        if (!is_dir) {
            total.* = std.math.add(u64, total.*, data_length) catch return error.CorruptContainer;
        }
    }
}

fn extractFile(
    reader: *Reader,
    exfat: Exfat,
    dest: std.Io.Dir,
    item: PlanItem,
    buffer: []u8,
    result: *ExtractResult,
    progress: ?ExtractProgress,
    total: u64,
    reported: *u64,
) !void {
    const file = dest.createFile(reader.io, item.path, .{ .exclusive = true }) catch |err| return if (err == error.PathAlreadyExists) error.DuplicateArchivePath else err;
    errdefer dest.deleteFile(reader.io, item.path) catch {};
    defer file.close(reader.io);

    if (item.length == 0) return;
    const cluster_size = exfat.cluster_size;
    var clusters = exfat.clusterIter(reader, item.first_cluster, item.no_fat_chain, item.length);
    var cluster = (try clusters.next()) orelse return error.TruncatedContainer;
    var cluster_used: u64 = 0;
    var remaining = item.length;
    while (remaining > 0) {
        if (cluster_used >= cluster_size) {
            cluster = (try clusters.next()) orelse return error.TruncatedContainer;
            cluster_used = 0;
        }
        const want: usize = @intCast(@min(@min(cluster_size - cluster_used, remaining), buffer.len));
        const initialized: usize = @intCast(@min(want, item.valid_length -| (item.length - remaining)));
        if (initialized != 0) try reader.readLogical(exfat.clusterOffset(cluster) + cluster_used, buffer[0..initialized]);
        @memset(buffer[initialized..want], 0);
        try file.writeStreamingAll(reader.io, buffer[0..want]);
        cluster_used += want;
        remaining -= want;
        result.bytes += want;
        if (result.bytes - reported.* >= 16 * 1024 * 1024) {
            if (progress) |p| p.update(p.context, "", result.bytes, total);
            reported.* = result.bytes;
        }
    }
}

/// Reads every 32-byte directory entry of a directory's cluster chain.
fn readDirectory(
    reader: *Reader,
    exfat: Exfat,
    allocator: std.mem.Allocator,
    first_cluster: u32,
    no_fat_chain: bool,
    length: u64,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const cluster_size: usize = @intCast(exfat.cluster_size);
    var clusters = exfat.clusterIter(reader, first_cluster, no_fat_chain, length);
    while (try clusters.next()) |cluster| {
        const start = out.items.len;
        if (start + cluster_size > 256 * 1024 * 1024) return error.CorruptExfat;
        try out.resize(allocator, start + cluster_size);
        try reader.readLogical(exfat.clusterOffset(cluster), out.items[start..][0..cluster_size]);
    }
    return out.toOwnedSlice(allocator);
}

const Exfat = struct {
    bytes_per_sector: u32,
    sectors_per_cluster: u32,
    cluster_size: u64,
    fat_offset: u64,
    heap_offset: u64,
    cluster_count: u32,
    root_cluster: u32,
    visited: std.DynamicBitSetUnmanaged = .{},

    fn parse(reader: *Reader) !Exfat {
        var vbr: [512]u8 = undefined;
        try reader.readLogical(0, &vbr);
        if (!std.mem.eql(u8, vbr[3..11], "EXFAT   ")) return error.NotExfat;
        if (std.mem.readInt(u16, vbr[0x1FE..0x200], .little) != 0xAA55) return error.NotExfat;
        const fat_off = std.mem.readInt(u32, vbr[0x50..0x54], .little);
        const heap_off = std.mem.readInt(u32, vbr[0x58..0x5C], .little);
        const cluster_count = std.mem.readInt(u32, vbr[0x5C..0x60], .little);
        const root_cluster = std.mem.readInt(u32, vbr[0x60..0x64], .little);
        const bps_shift = vbr[0x6C];
        const spc_shift = vbr[0x6D];
        if (bps_shift < 9 or bps_shift > 12) return error.NotExfat;
        if (spc_shift > 25 - bps_shift or cluster_count == 0 or cluster_count > 0xfffffff5) return error.NotExfat;
        if (root_cluster < 2 or root_cluster - 2 >= cluster_count) return error.CorruptExfat;
        const bytes_per_sector: u32 = @as(u32, 1) << @intCast(bps_shift);
        const sectors_per_cluster: u32 = @as(u32, 1) << @intCast(spc_shift);
        const fat_length = std.mem.readInt(u32, vbr[0x54..0x58], .little);
        const fat_count = vbr[0x6E];
        const active_fat = vbr[0x6A] & 1;
        if (fat_count < 1 or fat_count > 2 or active_fat >= fat_count or
            (@as(u64, cluster_count) + 2) * 4 > @as(u64, fat_length) * bytes_per_sector or
            @as(u64, fat_off) + @as(u64, fat_length) * fat_count > heap_off or
            @as(u64, heap_off) + @as(u64, cluster_count) * sectors_per_cluster > reader.logical_size / bytes_per_sector) return error.CorruptExfat;
        return .{
            .bytes_per_sector = bytes_per_sector,
            .sectors_per_cluster = sectors_per_cluster,
            .cluster_size = @as(u64, bytes_per_sector) * sectors_per_cluster,
            .fat_offset = (@as(u64, fat_off) + @as(u64, active_fat) * fat_length) * bytes_per_sector,
            .heap_offset = @as(u64, heap_off) * bytes_per_sector,
            .cluster_count = cluster_count,
            .root_cluster = root_cluster,
        };
    }

    fn validCluster(self: Exfat, cluster: u32) bool {
        return cluster >= 2 and cluster - 2 < self.cluster_count;
    }

    fn clusterOffset(self: Exfat, cluster: u32) u64 {
        return self.heap_offset + (@as(u64, cluster) - 2) * self.sectors_per_cluster * self.bytes_per_sector;
    }

    fn fatNext(self: Exfat, reader: *Reader, cluster: u32) !u32 {
        var buf: [4]u8 = undefined;
        try reader.readLogical(self.fat_offset + @as(u64, cluster) * 4, &buf);
        return std.mem.readInt(u32, &buf, .little);
    }

    /// Yields the cluster numbers of an allocation. A `no_fat_chain` allocation
    /// is contiguous; otherwise the FAT is followed until the requested length
    /// is covered (or, when `length` is zero, to the end of the chain).
    fn clusterIter(self: Exfat, reader: *Reader, first: u32, no_fat_chain: bool, length: u64) ClusterIter {
        const cluster_size = self.cluster_size;
        return .{
            .reader = reader,
            .exfat = self,
            .cluster = first,
            .contiguous = no_fat_chain,
            .remaining = if (length == 0)
                -1
            else
                @intCast((length + cluster_size - 1) / cluster_size),
        };
    }

    const ClusterIter = struct {
        reader: *Reader,
        exfat: Exfat,
        cluster: u32,
        contiguous: bool,
        remaining: i64,

        fn next(self: *ClusterIter) !?u32 {
            if (self.remaining == 0) return null;
            if (self.cluster == exfat_fat_end and self.remaining < 0) return null;
            const cluster = self.cluster;
            if (!self.exfat.validCluster(cluster) or self.exfat.visited.isSet(cluster - 2)) return error.CorruptExfat;
            self.exfat.visited.set(cluster - 2);
            if (self.remaining > 0) self.remaining -= 1;
            if (self.remaining != 0) self.cluster = if (self.contiguous) cluster + 1 else try self.exfat.fatNext(self.reader, cluster);
            return cluster;
        }
    };
};

test "parseInode reads an unsigned 32-bit inode" {
    var buf: [inode_size]u8 = @splat(0);
    std.mem.writeInt(u16, buf[0..2], 0x816d, .little);
    std.mem.writeInt(u32, buf[4..8], 0x11, .little);
    std.mem.writeInt(i64, buf[8..16], 0x8ff50000, .little);
    std.mem.writeInt(i64, buf[16..24], 0x8ff00000, .little);
    std.mem.writeInt(u32, buf[0x60..0x64], 0x8ff5, .little);
    std.mem.writeInt(i32, buf[0x64..0x68], 6, .little);
    const inode = parseInode(&buf);
    try std.testing.expectEqual(true, inode.compressed());
    try std.testing.expectEqual(false, inode.directory());
    try std.testing.expectEqual(@as(u64, 0x8ff50000), inode.storedSize());
    try std.testing.expectEqual(@as(i32, 6), inode.db[0]);
}

test "extract exFAT empty files and initialized bytes and reject a cyclic directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const block = try t.allocator.alloc(u8, pfsc_logical_block_size);
    defer t.allocator.free(block);
    @memset(block, 0);
    @memcpy(block[3..11], "EXFAT   ");
    std.mem.writeInt(u32, block[0x50..0x54], 1, .little); // FAT sector
    std.mem.writeInt(u32, block[0x54..0x58], 1, .little);
    std.mem.writeInt(u32, block[0x58..0x5C], 2, .little); // cluster heap sector
    std.mem.writeInt(u32, block[0x5C..0x60], 2, .little);
    std.mem.writeInt(u32, block[0x60..0x64], 2, .little); // root cluster
    block[0x6C] = 9;
    block[0x6E] = 1;
    std.mem.writeInt(u16, block[510..512], 0xAA55, .little);
    std.mem.writeInt(u32, block[520..524], exfat_fat_end, .little);
    for ([_][]const u8{ "empty", "data" }, 0..) |name, i| {
        const entry = block[1024 + i * 96 ..][0..96];
        entry[0] = exfat_entry_file;
        entry[1] = 2;
        entry[32] = exfat_entry_stream;
        entry[33] = 3;
        entry[35] = @intCast(name.len);
        entry[64] = exfat_entry_name;
        for (name, 0..) |byte, j| entry[66 + 2 * j] = byte;
        if (i == 1) {
            std.mem.writeInt(u64, entry[40..48], 2, .little);
            std.mem.writeInt(u32, entry[52..56], 3, .little);
            std.mem.writeInt(u64, entry[56..64], 4, .little);
        }
    }
    @memcpy(block[1536..1540], "abcd");

    // Exercise the extractor using one already decoded PFSC block.
    const file = try tmp.dir.createFile(t.io, "source", .{});
    defer file.close(t.io);
    var reader = Reader{
        .allocator = t.allocator,
        .io = t.io,
        .file = file,
        .logical_size = block.len,
        .block_count = 1,
        .blob_base = 0,
        .offsets = &.{},
        .cache_index = 0,
        .cache_data = block,
        .scratch = &.{},
    };
    const result = try reader.extract(tmp.dir, "game", null);
    try t.expectEqual(ExtractResult{ .files = 2, .bytes = 4 }, result);
    const data = try tmp.dir.readFileAlloc(t.io, "game/data", t.allocator, .limited(5));
    defer t.allocator.free(data);
    try t.expectEqualSlices(u8, "ab\x00\x00", data);
    try t.expectEqual(0, (try tmp.dir.statFile(t.io, "game/empty", .{})).size);
    try t.expectError(error.PathAlreadyExists, reader.extract(tmp.dir, "game", null));

    std.mem.writeInt(u32, block[520..524], 2, .little);
    try t.expectError(error.CorruptExfat, reader.extract(tmp.dir, "cycle", null));
    try t.expectError(error.FileNotFound, tmp.dir.openDir(t.io, "cycle", .{}));
}

test "PFSC compressed blocks verify the zlib checksum" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "compressed", .{ .read = true });
    defer file.close(t.io);
    // One independently encoded 64 KiB block filled with 0xCA.
    const hex = "789cedc1810000000080207fb5a916a90a0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000006a5ebf0bd7";
    var frame: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&frame, hex);
    try file.writePositionalAll(t.io, &frame, 0);
    var offsets = [_]u64{ 0, frame.len };
    var scratch: [frame.len]u8 = undefined;
    const out = try t.allocator.alloc(u8, pfsc_logical_block_size);
    defer t.allocator.free(out);
    var reader = Reader{ .io = t.io, .file = file, .allocator = t.allocator, .block_count = 1, .logical_size = out.len, .blob_base = 0, .offsets = &offsets, .scratch = &scratch, .cache_data = out };
    try reader.loadBlock(0, out);
    try t.expect(std.mem.allEqual(u8, out, 0xca));
    frame[frame.len - 1] ^= 1;
    try file.writePositionalAll(t.io, &frame, 0);
    try t.expectError(error.CorruptContainer, reader.loadBlock(0, out));
}
