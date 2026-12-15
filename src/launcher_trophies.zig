// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Read the clear-text base trophy set from the installed game. The library
//! only checks for the package. JSON and visible artwork are loaded on demand.
const std = @import("std");
const progress = @import("hle/trophy_progress.zig");
const Language = @import("launcher_common.zig").Language;
const package_name = "sce_sys/trophy2/trophy00.ucp";
const max_entries = 2048;
pub const page_size = 6;
const allocator = std.heap.page_allocator;

pub fn exists(io: std.Io, folder: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{}) catch return false;
    defer dir.close(io);
    const stat = dir.statFile(io, package_name, .{}) catch return false;
    return stat.kind == .file and stat.size >= 160;
}

const Entry = struct {
    offset: u64,
    size: usize,

    fn read(self: Entry, file: std.Io.File, io: std.Io, alloc: std.mem.Allocator, limit: usize) ![]u8 {
        if (self.size == 0 or self.size > limit) return error.InvalidSize;
        const bytes = try alloc.alloc(u8, self.size);
        errdefer alloc.free(bytes);
        if (try file.readPositionalAll(io, bytes, self.offset) != bytes.len) return error.Truncated;
        return bytes;
    }
};

const Directory = std.StringHashMapUnmanaged(Entry);

fn directory(file: std.Io.File, io: std.Io, arena: std.mem.Allocator) !Directory {
    var header: [96]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len or
        std.mem.readInt(u32, header[0..4], .big) != 0xb228c60a or
        std.mem.readInt(u32, header[20..24], .big) != 64) return error.InvalidUcp;
    const count = std.mem.readInt(u32, header[16..20], .big);
    if (count == 0 or count > max_entries) return error.InvalidCount;
    const length = try file.length(io);
    const table = try arena.alloc([64]u8, count);
    const raw = std.mem.sliceAsBytes(table);
    if (try file.readPositionalAll(io, raw, header.len) != raw.len) return error.Truncated;
    var index: Directory = .empty;
    for (table) |*record| {
        if (std.mem.readInt(u32, record[48..52], .big) != 0) continue;
        const offset = std.mem.readInt(u64, record[32..40], .big);
        const size = std.mem.readInt(u64, record[40..48], .big);
        if (offset < header.len + raw.len or offset > length or size > length - offset) return error.InvalidRange;
        try index.put(arena, std.mem.sliceTo(record[0..32], 0), .{ .offset = offset, .size = size });
    }
    return index;
}

const Definition = struct { id: []const u8, grade: []const u8 = "", hidden: bool = false };
const Config = struct { defaultLanguage: []const u8 = "en-US", trophies: []const Definition };
const Label = struct { id: []const u8, name: []const u8, detail: []const u8 = "" };
const Metadata = struct { metadata: struct { trophyMetadata: []const Label } };
const Trophy = struct {
    number: u16,
    name: []const u8,
    detail: []const u8,
    grade: u8,
    hidden: bool,
    image: ?Entry,
};

fn loadJson(comptime T: type, entry: Entry, file: std.Io.File, io: std.Io, arena: std.mem.Allocator) !T {
    const bytes = try entry.read(file, io, arena, 2 * 1024 * 1024);
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true });
}

fn numberOf(id: []const u8) ?u16 {
    if (id.len == 0 or id.len > 4) return null;
    for (id) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u16, id, 10) catch null;
}

fn readCatalog(file: std.Io.File, io: std.Io, arena: std.mem.Allocator, language: Language) ![]Trophy {
    const index = try directory(file, io, arena);
    const config = try loadJson(Config, index.get("tropconf.json") orelse return error.NoConfig, file, io, arena);
    if (config.trophies.len == 0 or config.trophies.len > max_entries) return error.InvalidCount;
    const locale = [_][]const u8{ "en-US", "ru-RU", "de-DE", "fr-FR", "zh-Hans", "es-ES", "ar-AE", "pt-BR", "tr-TR", "ja-JP", "hi-IN", "ko-KR" };
    var labels: std.AutoHashMapUnmanaged(u16, Label) = .empty;
    var key: [32]u8 = undefined;
    for ([_][]const u8{ locale[@intFromEnum(language)], config.defaultLanguage, "en-US" }) |lang| {
        const name = std.fmt.bufPrint(&key, "tropmeta_{s}.json", .{lang}) catch continue;
        const meta = try loadJson(Metadata, index.get(name) orelse continue, file, io, arena);
        for (meta.metadata.trophyMetadata) |label| try labels.put(arena, numberOf(label.id) orelse continue, label);
        if (labels.count() != 0) break;
    }
    const items = try arena.alloc(Trophy, config.trophies.len);
    var seen = progress.Set.initEmpty();
    for (config.trophies, items) |def, *item| {
        const n = numberOf(def.id) orelse return error.InvalidId;
        if (seen.isSet(n)) return error.DuplicateId;
        seen.set(n);
        const label = labels.get(n);
        item.* = .{
            .number = n,
            .name = if (label) |l| l.name else try std.fmt.allocPrint(arena, "#{d}", .{n}),
            .detail = if (label) |l| l.detail else "",
            .grade = if (def.grade.len == 1) def.grade[0] else '?',
            .hidden = def.hidden,
            .image = index.get(try std.fmt.bufPrint(&key, "trop{d:0>4}.png", .{n})),
        };
    }
    return items;
}

pub const View = struct {
    storage: std.heap.ArenaAllocator,
    file: std.Io.File,
    io: std.Io,
    title: progress.Id,
    items: []Trophy,
    unlocked: progress.Set = .initEmpty(),
    earned: usize = 0,
    page: usize = 0,

    pub fn open(io: std.Io, folder: []const u8, id: anytype, home: []const u8, language: Language) !View {
        const title = progress.titleId(id) orelse return error.InvalidTitle;
        var dir = try std.Io.Dir.openDirAbsolute(io, folder, .{});
        defer dir.close(io);
        const file = try dir.openFile(io, package_name, .{});
        errdefer file.close(io);
        var storage = std.heap.ArenaAllocator.init(allocator);
        errdefer storage.deinit();
        const items = try readCatalog(file, io, storage.allocator(), language);
        var result = View{ .io = io, .storage = storage, .file = file, .title = title, .items = items };
        result.refresh(home);
        return result;
    }

    pub fn refresh(self: *View, home: []const u8) void {
        var dir = std.Io.Dir.openDirAbsolute(self.io, home, .{}) catch return;
        defer dir.close(self.io);
        self.unlocked = progress.load(self.io, dir, self.title);
        self.earned = 0;
        for (self.items) |item| self.earned += @intFromBool(self.unlocked.isSet(item.number));
    }

    pub fn close(self: *View) void {
        self.file.close(self.io);
        self.storage.deinit();
    }

    pub fn visible(self: *const View) []const Trophy {
        const start = self.page * page_size;
        return self.items[start..@min(start + page_size, self.items.len)];
    }

    pub fn step(self: *View, delta: i32) bool {
        const next = @as(i32, @intCast(self.page)) + delta;
        if (next < 0 or next >= self.pages() or delta == 0) return false;
        self.page = @intCast(next);
        return true;
    }

    pub fn pages(self: *const View) usize {
        return (self.items.len + page_size - 1) / page_size;
    }

    pub fn loadIcons(self: *const View, icons: anytype, comptime decode: anytype) void {
        for (self.visible(), 0..) |item, i| {
            if (item.hidden and !self.unlocked.isSet(item.number)) continue;
            const entry = item.image orelse continue;
            const bytes = entry.read(self.file, self.io, allocator, 4 * 1024 * 1024) catch continue;
            defer allocator.free(bytes);
            if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n") or
                std.mem.readInt(u32, bytes[16..20], .big) > 2048 or
                std.mem.readInt(u32, bytes[20..24], .big) > 2048) continue;
            icons[i] = decode(bytes);
        }
    }
};

const LabelText = struct { heading: []const u8, hidden: []const u8, locked: []const u8, earned: []const u8, back: []const u8, unavailable: []const u8 };
fn words(language: Language) LabelText {
    const table = [_][6][]const u8{
        .{ "Trophies", "Hidden trophy", "Locked", "Earned", "Library", "Trophy list unavailable" },
        .{ "Трофеи", "Скрытый трофей", "Закрыт", "Получен", "Библиотека", "Список трофеев недоступен" },
        .{ "Trophäen", "Versteckte Trophäe", "Gesperrt", "Erhalten", "Bibliothek", "Trophäen nicht verfügbar" },
        .{ "Trophées", "Trophée caché", "Verrouillé", "Obtenu", "Bibliothèque", "Trophées indisponibles" },
        .{ "奖杯", "隐藏奖杯", "未解锁", "已获得", "游戏库", "奖杯列表不可用" },
        .{ "Trofeos", "Trofeo oculto", "Bloqueado", "Conseguido", "Biblioteca", "Trofeos no disponibles" },
        .{ "الجوائز", "جائزة مخفية", "مقفل", "مكتسب", "المكتبة", "قائمة الجوائز غير متاحة" },
        .{ "Troféus", "Troféu oculto", "Bloqueado", "Obtido", "Biblioteca", "Troféus indisponíveis" },
        .{ "Kupalar", "Gizli kupa", "Kilitli", "Kazanıldı", "Kütüphane", "Kupalar kullanılamıyor" },
        .{ "トロフィー", "隠しトロフィー", "未獲得", "獲得済み", "ライブラリー", "トロフィー一覧を表示できません" },
        .{ "ट्रॉफ़ियाँ", "छिपी ट्रॉफ़ी", "लॉक", "प्राप्त", "लाइब्रेरी", "ट्रॉफ़ी सूची उपलब्ध नहीं है" },
        .{ "트로피", "숨겨진 트로피", "잠김", "획득", "라이브러리", "트로피 목록을 볼 수 없습니다" },
    };
    const row = table[@intFromEnum(language)];
    return .{ .heading = row[0], .hidden = row[1], .locked = row[2], .earned = row[3], .back = row[4], .unavailable = row[5] };
}

pub const Font = enum { small, medium, title };

pub fn Viewer(comptime Host: type) type {
    return struct {
        const Self = @This();
        const Rect = Host.Area;
        const back = Rect{ .left = 282, .top = 645, .right = 467, .bottom = 692 };
        const prev = Rect{ .left = 870, .top = 645, .right = 926, .bottom = 692 };
        const next = Rect{ .left = 1030, .top = 645, .right = 1086, .bottom = 692 };

        view: ?View = null,
        icons: [page_size]Host.Image = @splat(null),
        label: [512]u8 = undefined,
        label_len: usize = 0,

        pub fn active(self: *const Self) bool {
            return self.view != null;
        }

        pub fn close(self: *Self) void {
            if (self.view) |*v| v.close();
            self.view = null;
            self.clearIcons();
        }

        fn clearIcons(self: *Self) void {
            for (&self.icons) |*icon| {
                if (icon.*) |image| Host.free(image);
                icon.* = null;
            }
        }

        pub fn open(self: *Self, io: std.Io, game: anytype, language: Language) void {
            self.close();
            var folder: [4096]u8 = undefined;
            var home: [4096]u8 = undefined;
            const path = Host.utf8(&folder, game.folder[0..game.folder_length]);
            self.view = View.open(io, path, game.identifier[0..game.identifier_length], Host.home(&home), language) catch {
                Host.status(words(language).unavailable, true);
                return;
            };
            const title = Host.utf8(&self.label, game.title[0..game.title_length]);
            self.label_len = title.len;
            self.view.?.loadIcons(&self.icons, Host.decode);
        }

        pub fn refresh(self: *Self) void {
            const v = if (self.view) |*value| value else return;
            var home: [4096]u8 = undefined;
            v.refresh(Host.home(&home));
            self.clearIcons();
            v.loadIcons(&self.icons, Host.decode);
        }

        pub fn step(self: *Self, delta: i32) bool {
            const v = if (self.view) |*value| value else return false;
            if (!v.step(delta)) return false;
            self.clearIcons();
            v.loadIcons(&self.icons, Host.decode);
            return true;
        }

        pub fn clickable(self: *const Self, x: i32, y: i32) bool {
            const v = &(self.view orelse return false);
            return back.contains(x, y) or (v.page > 0 and prev.contains(x, y)) or
                (v.page + 1 < v.pages() and next.contains(x, y));
        }

        pub fn click(self: *Self, x: i32, y: i32) void {
            if (back.contains(x, y)) self.close() else if (prev.contains(x, y)) _ = self.step(-1) else if (next.contains(x, y)) _ = self.step(1);
        }

        pub fn badgeArea(box: Rect, table: bool) Rect {
            const x = box.right - (if (table) @as(i32, 70) else 36);
            const y = box.top + (if (table) @as(i32, 5) else 117);
            return .{ .left = x, .top = y, .right = x + 28, .bottom = y + 28 };
        }

        pub fn badge(dc: Host.Context, box: Rect, table: bool) void {
            const area = badgeArea(box, table);
            Host.fill(dc, area, 12, 0x00251f1b);
            cup(dc, area.left, area.top, 0x0053c8ff);
        }

        fn cup(dc: Host.Context, x: i32, y: i32, color: u32) void {
            const fill = Host.fill;
            fill(dc, .{ .left = x + 4, .top = y + 7, .right = x + 24, .bottom = y + 15 }, 6, color);
            fill(dc, .{ .left = x + 6, .top = y + 9, .right = x + 22, .bottom = y + 13 }, 3, 0x00251f1b);
            fill(dc, .{ .left = x + 8, .top = y + 5, .right = x + 20, .bottom = y + 17 }, 5, color);
            fill(dc, .{ .left = x + 12, .top = y + 15, .right = x + 16, .bottom = y + 22 }, 2, color);
            fill(dc, .{ .left = x + 8, .top = y + 21, .right = x + 20, .bottom = y + 24 }, 3, color);
        }

        pub fn draw(self: *const Self, dc: Host.Context, language: Language) void {
            const v = &self.view.?;
            const t = words(language);
            const fill = Host.fill;
            const line = Host.line;
            var buffer: [64]u8 = undefined;
            line(dc, t.heading, .{ .left = 282, .top = 36, .right = 800, .bottom = 76 }, 0x00f4f0ea, .title, false);
            line(dc, self.label[0..self.label_len], .{ .left = 282, .top = 77, .right = 910, .bottom = 104 }, 0x00b5aaa2, .medium, false);
            const count = std.fmt.bufPrint(&buffer, "{d} / {d}", .{ v.earned, v.items.len }) catch unreachable;
            line(dc, count, .{ .left = 936, .top = 45, .right = 1086, .bottom = 94 }, 0x0053c8ff, .title, true);
            const track = Rect{ .left = 282, .top = 114, .right = 1086, .bottom = 119 };
            fill(dc, track, 5, 0x003c342f);
            if (v.earned != 0) {
                var bar = track;
                bar.right = bar.left + @as(i32, @intCast(@max(3, 804 * v.earned / v.items.len)));
                fill(dc, bar, 5, 0x0053c8ff);
            }
            for (v.visible(), 0..) |item, i| {
                const y: i32 = 137 + @as(i32, @intCast(i)) * 82;
                const earned = v.unlocked.isSet(item.number);
                const secret = item.hidden and !earned;
                fill(dc, .{ .left = 282, .top = y, .right = 1086, .bottom = y + 75 }, 12, 0x00251f1b);
                if (self.icons[i]) |image| {
                    Host.image(dc, image, .{ .left = 292, .top = y + 9, .right = 349, .bottom = y + 66 });
                } else cup(dc, 306, y + 22, 0x00867c73);
                const metal: u32 = switch (item.grade) {
                    'P' => 0x00ffe5b1,
                    'G' => 0x0053c8ff,
                    'S' => 0x00dcd2c6,
                    'B' => 0x006795dc,
                    else => 0x00867c73,
                };
                cup(dc, 358, y + 22, metal);
                line(dc, if (secret) t.hidden else item.name, .{ .left = 399, .top = y + 7, .right = 932, .bottom = y + 36 }, 0x00f4f0ea, .medium, false);
                line(dc, if (secret) "" else item.detail, .{ .left = 399, .top = y + 36, .right = 932, .bottom = y + 66 }, 0x00bbb1a8, .small, false);
                fill(dc, .{ .left = 940, .top = y + 21, .right = 1073, .bottom = y + 54 }, 14, if (earned) 0x003f3d21 else 0x00342d28);
                line(dc, if (earned) t.earned else t.locked, .{ .left = 943, .top = y + 21, .right = 1070, .bottom = y + 54 }, if (earned) 0x00a4e36b else 0x00b0a399, .small, true);
            }
            fill(dc, back, 12, 0x0049362b);
            line(dc, t.back, back, 0x00f4f0ea, .medium, true);
            fill(dc, prev, 12, 0x00251f1b);
            fill(dc, next, 12, 0x00251f1b);
            line(dc, "‹", prev, if (v.page > 0) 0x00f4f0ea else 0x00615950, .title, true);
            line(dc, "›", next, if (v.page + 1 < v.pages()) 0x00f4f0ea else 0x00615950, .title, true);
            const pages = std.fmt.bufPrint(&buffer, "{d} / {d}", .{ v.page + 1, v.pages() }) catch unreachable;
            line(dc, pages, .{ .left = 926, .top = 645, .right = 1030, .bottom = 692 }, 0x00f4f0ea, .medium, true);
        }
    };
}

test "UCP joins trophy metadata by id and falls back to the default language" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const config =
        \\{"defaultLanguage":"en-US","trophies":[{"id":"0007","grade":"G","hidden":true},{"id":"0001","grade":"B"}]}
    ;
    const meta =
        \\{"metadata":{"trophyMetadata":[{"id":"0001","name":"First"},{"id":"0007","name":"Seventh","detail":"Seven"}]}}
    ;
    var bytes: [96 + 128 + config.len + meta.len]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0xb228c60a, .big);
    std.mem.writeInt(u32, bytes[16..20], 2, .big);
    std.mem.writeInt(u32, bytes[20..24], 64, .big);
    var offset: usize = 96 + 128;
    for ([_][]const u8{ "tropconf.json", "tropmeta_en-US.json" }, [_][]const u8{ config, meta }, 0..) |name, data, i| {
        const entry = bytes[96 + i * 64 ..][0..64];
        @memcpy(entry[0..name.len], name);
        std.mem.writeInt(u64, entry[32..40], offset, .big);
        std.mem.writeInt(u64, entry[40..48], data.len, .big);
        @memcpy(bytes[offset..][0..data.len], data);
        offset += data.len;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "test.ucp", .data = &bytes });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const file = try tmp.dir.openFile(io, "test.ucp", .{});
    defer file.close(io);
    const items = try readCatalog(file, io, arena.allocator(), .russian);
    try t.expectEqual(@as(usize, 2), items.len);
    try t.expectEqualStrings("Seventh", items[0].name);
    try t.expect(items[0].hidden and items[0].grade == 'G');
    try t.expectEqualStrings("First", items[1].name);
    try tmp.dir.writeFile(io, .{ .sub_path = "short.ucp", .data = bytes[0 .. bytes.len - 1] });
    const short = try tmp.dir.openFile(io, "short.ucp", .{});
    defer short.close(io);
    try t.expectError(error.InvalidRange, directory(short, io, arena.allocator()));
}
