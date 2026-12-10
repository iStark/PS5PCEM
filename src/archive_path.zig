// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

const std = @import("std");

/// One portable path component, never a path or a Windows device/ADS alias.
pub fn safeComponent(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or !std.unicode.utf8ValidateSlice(name)) return false;
    if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |byte| {
        if (byte < 32 or std.mem.indexOfScalar(u8, "/\\:\"<>|?*", byte) != null) return false;
    }
    const stem = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    }
    if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT")) and
        stem[3] >= '0' and stem[3] <= '9') return false;
    return true;
}
