// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

//! Host input polling shared by the launcher-facing configuration and libScePad.
//!
//! The native launcher passes a small, dependency-free contract through the
//! environment. Keeping host polling here means the firmware implementation is
//! still testable and platform-neutral while Windows builds can use XInput and
//! the keyboard without pulling a GUI toolkit into the emulator core.

const std = @import("std");
const builtin = @import("builtin");
pub const dualshock = @import("dualshock.zig");
pub const hid = @import("hid.zig");
pub const feedback = @import("feedback.zig");
pub const motion = @import("motion.zig");

pub const Mode = enum {
    /// Explicit opt-in legacy unattended bring-up behaviour. Direct runs use
    /// `hybrid` by default so no synthetic buttons are pressed.
    automatic,
    controller,
    keyboard,
    hybrid,
    /// Unattended bring-up pulses without physical keyboard/controller input.
    scripted,
};

pub const State = struct {
    buttons: u32 = 0,
    left_stick_x: u8 = 128,
    left_stick_y: u8 = 128,
    right_stick_x: u8 = 128,
    right_stick_y: u8 = 128,
    analog_l2: u8 = 0,
    analog_r2: u8 = 0,
    connected: bool = false,
    /// Present only while a pad with sensors is attached; others report rest.
    motion: ?motion.Sample = null,
};

pub const Button = struct {
    pub const l3: u32 = 0x0000_0002;
    pub const r3: u32 = 0x0000_0004;
    pub const options: u32 = 0x0000_0008;
    pub const up: u32 = 0x0000_0010;
    pub const right: u32 = 0x0000_0020;
    pub const down: u32 = 0x0000_0040;
    pub const left: u32 = 0x0000_0080;
    pub const l2: u32 = 0x0000_0100;
    pub const r2: u32 = 0x0000_0200;
    pub const l1: u32 = 0x0000_0400;
    pub const r1: u32 = 0x0000_0800;
    pub const triangle: u32 = 0x0000_1000;
    pub const circle: u32 = 0x0000_2000;
    pub const cross: u32 = 0x0000_4000;
    pub const square: u32 = 0x0000_8000;
    pub const touch_pad: u32 = 0x0010_0000;
};

const Mapping = struct {
    cross: u8 = 0x20, // Space
    circle: u8 = 'E',
    square: u8 = 'F',
    triangle: u8 = 'Q',
    l1: u8 = 0x10, // Shift
    l2: u8 = 0x11, // Ctrl
    r1: u8 = 'R',
    r2: u8 = 'T',
    options: u8 = 0x0d, // Enter
    touch_pad: u8 = 0x09, // Tab
    up: u8 = 0x26,
    right: u8 = 0x27,
    down: u8 = 0x28,
    left: u8 = 0x25,
};

var cached_mode: ?Mode = null;
var cached_mapping: ?Mapping = null;
var cached_controller_index: ?u32 = null;

/// The window thread records presses; the guest input thread consumes each
/// batch once. Physical held-key polling remains responsible for long holds.
const KeyPressLatch = struct {
    words: [4]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0)),

    fn press(self: *KeyPressLatch, key: usize) void {
        if (key >= 256) return;
        _ = self.words[key / 64].fetchOr(@as(u64, 1) << @as(u6, @intCast(key % 64)), .release);
    }

    fn take(self: *KeyPressLatch) [4]u64 {
        var result: [4]u64 = undefined;
        for (&self.words, &result) |*word, *value| value.* = word.swap(0, .acq_rel);
        return result;
    }
};

var key_press_latch: KeyPressLatch = .{};

/// Keys held in the emulator's own window, by Windows virtual-key code.
///
/// Windows answers held-key queries directly with GetAsyncKeyState. Linux
/// and macOS record window events here, translated to the same key codes.
var held_keys: KeyPressLatch = .{};
/// Whether the emulator window has keyboard focus. Kept on Linux and macOS, where
/// the window thread reports focus changes; Windows asks for the foreground
/// window instead.
var keyboard_focused = std.atomic.Value(bool).init(false);

pub fn noteKeyPress(key: usize) void {
    key_press_latch.press(key);
}

/// Translates an X11 keysym (a GDK keyval is the same number) to the Windows
/// virtual-key code the key mapping is written in. Keys without a use in the
/// mapping are ignored. The Linux window and the Linux launcher both use it,
/// so a binding captured in one is the key the other reports.
pub fn virtualKeyFromKeysym(keysym: u64) ?u8 {
    return switch (keysym) {
        'a'...'z' => @intCast(keysym - 'a' + 'A'),
        'A'...'Z', '0'...'9', ' ' => @intCast(keysym),
        0xff08 => 0x08, // BackSpace
        0xff09 => 0x09, // Tab
        0xff0d, 0xff8d => 0x0d, // Return, KP_Enter
        0xff1b => 0x1b, // Escape
        0xff51 => 0x25, // Left
        0xff52 => 0x26, // Up
        0xff53 => 0x27, // Right
        0xff54 => 0x28, // Down
        0xffe1, 0xffe2 => 0x10, // Shift
        0xffe3, 0xffe4 => 0x11, // Control
        0xffe9, 0xffea => 0x12, // Alt
        0xffbe...0xffc9 => @intCast(keysym - 0xffbe + 0x70), // F1-F12
        else => null,
    };
}

/// Translates the physical key of an X11 keycode (the evdev code plus eight,
/// which GDK reports as the hardware keycode too) to the virtual-key code of a
/// US layout. Only letters and digits are listed: their keysyms are what a
/// non-Latin layout changes, while Return, Space or the arrows keep theirs.
pub fn virtualKeyFromKeycode(keycode: u32) ?u8 {
    const letter_rows = [_]struct { first: u32, keys: []const u8 }{
        .{ .first = 10, .keys = "1234567890" },
        .{ .first = 24, .keys = "QWERTYUIOP" },
        .{ .first = 38, .keys = "ASDFGHJKL" },
        .{ .first = 52, .keys = "ZXCVBNM" },
    };
    for (letter_rows) |row| {
        if (keycode >= row.first and keycode - row.first < row.keys.len) return row.keys[keycode - row.first];
    }
    return null;
}

/// The virtual key of a key event, as Windows would report it. A Latin
/// keysym is taken as the layout says, so AZERTY keeps its letters; a key
/// whose keysym is not one, such as a Cyrillic letter, falls back to its
/// physical position. Windows does the same for Cyrillic layouts, where the
/// key under the Russian Ц is still VK 'W', so WASD works without switching
/// layouts.
pub fn virtualKeyFromKey(keysym: u64, keycode: u32) ?u8 {
    return virtualKeyFromKeysym(keysym) orelse virtualKeyFromKeycode(keycode);
}

test "a Cyrillic layout keeps WASD on its physical keys" {
    // Ц, Ф, Ы and В: the keys under W, A, S and D on a Russian layout.
    try std.testing.expectEqual(@as(?u8, 'W'), virtualKeyFromKey(0x6c3, 25));
    try std.testing.expectEqual(@as(?u8, 'A'), virtualKeyFromKey(0x6c6, 38));
    try std.testing.expectEqual(@as(?u8, 'S'), virtualKeyFromKey(0x6d9, 39));
    try std.testing.expectEqual(@as(?u8, 'D'), virtualKeyFromKey(0x6d7, 40));
    // A Latin keysym wins over the position: AZERTY's A sits where Q is.
    try std.testing.expectEqual(@as(?u8, 'A'), virtualKeyFromKey('a', 24));
    try std.testing.expectEqual(@as(?u8, 0x0d), virtualKeyFromKey(0xff0d, 36));
    try std.testing.expectEqual(@as(?u8, null), virtualKeyFromKey(0xffff, 9));
}

/// Records a key going down or up in the emulator window.
pub fn noteKeyState(key: usize, down: bool) void {
    if (key >= 256) return;
    const bit = @as(u64, 1) << @as(u6, @intCast(key % 64));
    if (down) {
        _ = held_keys.words[key / 64].fetchOr(bit, .release);
    } else {
        _ = held_keys.words[key / 64].fetchAnd(~bit, .release);
    }
}

/// Records the emulator window gaining or losing keyboard focus. Keys
/// released while another window has focus never report their release here,
/// so losing focus releases everything.
pub fn noteKeyboardFocus(focused: bool) void {
    keyboard_focused.store(focused, .release);
    if (!focused) {
        for (&held_keys.words) |*word| word.store(0, .release);
        clearKeyboardPresses();
    }
}

/// An environment variable read through libc.
fn posixEnvironment(comptime name: [:0]const u8) ?[]const u8 {
    if (comptime (builtin.os.tag != .linux and builtin.os.tag != .macos) or !builtin.link_libc) return null;
    const value = std.c.getenv(name) orelse return null;
    return std.mem.span(value);
}

pub fn clearKeyboardPresses() void {
    _ = key_press_latch.take();
}

pub fn reset() void {
    feedback.reset();
    if (!builtin.is_test) hid.close();
    hid.resetMotion();
    clearKeyboardPresses();
    cached_mode = null;
    cached_mapping = null;
    cached_controller_index = null;
}

/// libScePad's motion controls, applied to the attached pad's sensors.
pub fn resetOrientation() void {
    hid.resetOrientation();
}

pub fn setTiltCorrection(enabled: bool) void {
    hid.setTiltCorrection(enabled);
}

pub fn setAngularVelocityDeadband(enabled: bool) void {
    hid.setAngularVelocityDeadband(enabled);
}

pub fn setVibration(large: u8, small: u8) void {
    switch (mode()) {
        .keyboard, .scripted => feedback.submit(.{}, controllerIndex()),
        .automatic, .controller, .hybrid => feedback.submit(.{ .large = large, .small = small }, controllerIndex()),
    }
}

pub fn stopVibration() void {
    feedback.submit(.{}, controllerIndex());
}

pub fn setLightBar(red: u8, green: u8, blue: u8) void {
    switch (mode()) {
        .keyboard, .scripted => {},
        .automatic, .controller, .hybrid => feedback.setLightBar(red, green, blue, controllerIndex()),
    }
}

pub fn resetLightBar() void {
    switch (mode()) {
        .keyboard, .scripted => {},
        .automatic, .controller, .hybrid => feedback.resetLightBar(controllerIndex()),
    }
}

pub fn stopFeedback() void {
    feedback.stop(controllerIndex());
}

pub fn mode() Mode {
    if (cached_mode) |value| return value;
    var value: Mode = .hybrid;
    if (comptime builtin.os.tag == .windows) {
        var buffer: [32]u8 = undefined;
        const length = Win32.GetEnvironmentVariableA("PS5_INPUT_MODE", &buffer, buffer.len);
        if (length > 0 and length < buffer.len) {
            const text = buffer[0..length];
            if (eqlIgnoreCase(text, "automatic")) value = .automatic;
            if (eqlIgnoreCase(text, "controller")) value = .controller;
            if (eqlIgnoreCase(text, "keyboard")) value = .keyboard;
            if (eqlIgnoreCase(text, "hybrid")) value = .hybrid;
            if (eqlIgnoreCase(text, "scripted")) value = .scripted;
        }
    } else if (posixEnvironment("PS5_INPUT_MODE")) |text| {
        if (eqlIgnoreCase(text, "automatic")) value = .automatic;
        if (eqlIgnoreCase(text, "controller")) value = .controller;
        if (eqlIgnoreCase(text, "keyboard")) value = .keyboard;
        if (eqlIgnoreCase(text, "hybrid")) value = .hybrid;
        if (eqlIgnoreCase(text, "scripted")) value = .scripted;
    }
    cached_mode = value;
    return value;
}

pub fn read() State {
    const selected = mode();
    var state = State{ .connected = true };
    if (selected == .scripted) return state;
    // Explicit automatic/scripted profiles still merge physical input where
    // applicable; only the legacy automatic profile adds synthetic Cross.
    if (selected == .automatic or selected == .controller or selected == .hybrid) mergeController(&state);
    if (selected == .automatic or selected == .keyboard or selected == .hybrid) mergeKeyboard(&state, mapping());
    return state;
}

// The macOS launcher owns the window. Its local VideoOut socket carries
// controller keys in the opposite direction. A zero byte releases all keys,
// bit 7 denotes a key-up, and short taps survive until the next pad read.
fn macKey(event: u8) void {
    if (event == 0) return noteKeyboardFocus(false);
    const key = event & 0x7f;
    const down = event & 0x80 == 0;
    noteKeyboardFocus(true);
    noteKeyState(key, down);
    if (down) noteKeyPress(key);
}

fn pollMacKeyboard() void {
    if (posixEnvironment("PS5_MAC_VIDEO") == null) return;
    var events: [128]u8 = undefined;
    const n = std.c.recv(0, &events, events.len, std.c.MSG.DONTWAIT);
    if (n == 0) noteKeyboardFocus(false);
    if (n > 0) for (events[0..@intCast(n)]) |event| macKey(event);
}

fn mergeKeyboard(state: *State, keys: Mapping) void {
    if (comptime builtin.os.tag == .macos) pollMacKeyboard();
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (!keyboard_focused.load(.acquire)) return;
    } else {
        if (comptime builtin.os.tag != .windows) return;
        // GetAsyncKeyState observes the whole desktop. Typing in another program
        // must not move the guest or press Options/Cross in a background game.
        // A fresh poll releases keyboard state on focus loss; controller state
        // already merged by hybrid mode is left intact.
        const foreground = Win32.GetForegroundWindow() orelse return;
        var owner: u32 = 0;
        _ = Win32.GetWindowThreadProcessId(foreground, &owner);
        if (owner != Win32.GetCurrentProcessId()) return;
    }
    const presses = key_press_latch.take();
    const bindings = [_]struct { key: u8, mask: u32 }{
        .{ .key = keys.cross, .mask = Button.cross },
        .{ .key = keys.circle, .mask = Button.circle },
        .{ .key = keys.square, .mask = Button.square },
        .{ .key = keys.triangle, .mask = Button.triangle },
        .{ .key = keys.l1, .mask = Button.l1 },
        .{ .key = keys.l2, .mask = Button.l2 },
        .{ .key = keys.r1, .mask = Button.r1 },
        .{ .key = keys.r2, .mask = Button.r2 },
        .{ .key = keys.options, .mask = Button.options },
        .{ .key = keys.touch_pad, .mask = Button.touch_pad },
        .{ .key = keys.up, .mask = Button.up },
        .{ .key = keys.right, .mask = Button.right },
        .{ .key = keys.down, .mask = Button.down },
        .{ .key = keys.left, .mask = Button.left },
    };
    for (bindings) |binding| {
        if (keyDown(binding.key, presses)) state.buttons |= binding.mask;
    }

    // WASD is the left stick. Only write an axis when a key is actually
    // held: automatic and hybrid modes poll the controller first, and
    // unconditionally centering WASD here wiped the physical left stick
    // (Quake II could look with the right stick but could not walk).
    // Arrow keys remain the d-pad and, with Alt held, the right stick.
    state.left_stick_x = mergeDigitalAxis(state.left_stick_x, keyDown('A', presses), keyDown('D', presses));
    state.left_stick_y = mergeDigitalAxis(state.left_stick_y, keyDown('W', presses), keyDown('S', presses));
    if (keyDown(0x12, presses)) { // Alt
        state.right_stick_x = mergeDigitalAxis(state.right_stick_x, keyDown(0x25, presses), keyDown(0x27, presses));
        state.right_stick_y = mergeDigitalAxis(state.right_stick_y, keyDown(0x26, presses), keyDown(0x28, presses));
    }
    if (keyDown(keys.l2, presses)) state.analog_l2 = 255;
    if (keyDown(keys.r2, presses)) state.analog_r2 = 255;
}

fn mergeController(state: *State) void {
    // Sony's own pads are not XInput devices, so they are read straight from
    // HID and take precedence. XInput remains the path for Xbox-compatible
    // controllers and for anything presenting itself as one. Linux has no
    // XInput; every evdev gamepad arrives through hid already normalized.
    if (comptime builtin.os.tag == .linux) {
        if (hid.poll()) |pad| {
            mergeSonyPad(state, pad);
            state.motion = hid.motion();
        }
        return;
    }
    if (comptime builtin.os.tag != .windows) return;
    if (hid.poll()) |pad| {
        mergeSonyPad(state, pad);
        state.motion = hid.motion();
        return;
    }
    var native: Win32.XInputState = .{};
    if (Win32.XInputGetState(controllerIndex(), &native) != 0) return;
    const pad = native.gamepad;
    state.connected = true;
    if (pad.buttons & Win32.xinput_dpad_up != 0) state.buttons |= Button.up;
    if (pad.buttons & Win32.xinput_dpad_right != 0) state.buttons |= Button.right;
    if (pad.buttons & Win32.xinput_dpad_down != 0) state.buttons |= Button.down;
    if (pad.buttons & Win32.xinput_dpad_left != 0) state.buttons |= Button.left;
    if (pad.buttons & Win32.xinput_start != 0) state.buttons |= Button.options;
    if (pad.buttons & Win32.xinput_left_thumb != 0) state.buttons |= Button.l3;
    if (pad.buttons & Win32.xinput_right_thumb != 0) state.buttons |= Button.r3;
    if (pad.buttons & Win32.xinput_left_shoulder != 0) state.buttons |= Button.l1;
    if (pad.buttons & Win32.xinput_right_shoulder != 0) state.buttons |= Button.r1;
    if (pad.buttons & Win32.xinput_a != 0) state.buttons |= Button.cross;
    if (pad.buttons & Win32.xinput_b != 0) state.buttons |= Button.circle;
    if (pad.buttons & Win32.xinput_x != 0) state.buttons |= Button.square;
    if (pad.buttons & Win32.xinput_y != 0) state.buttons |= Button.triangle;
    if (pad.left_trigger > 24) state.buttons |= Button.l2;
    if (pad.right_trigger > 24) state.buttons |= Button.r2;
    state.analog_l2 = pad.left_trigger;
    state.analog_r2 = pad.right_trigger;
    state.left_stick_x = stickAxis(pad.thumb_lx);
    state.left_stick_y = invertStickAxis(pad.thumb_ly);
    state.right_stick_x = stickAxis(pad.thumb_rx);
    state.right_stick_y = invertStickAxis(pad.thumb_ry);
}

fn mergeSonyPad(state: *State, pad: dualshock.Pad) void {
    state.connected = true;
    const bindings = [_]struct { held: bool, mask: u32 }{
        .{ .held = pad.cross, .mask = Button.cross },
        .{ .held = pad.circle, .mask = Button.circle },
        .{ .held = pad.square, .mask = Button.square },
        .{ .held = pad.triangle, .mask = Button.triangle },
        .{ .held = pad.l1, .mask = Button.l1 },
        .{ .held = pad.r1, .mask = Button.r1 },
        .{ .held = pad.l2, .mask = Button.l2 },
        .{ .held = pad.r2, .mask = Button.r2 },
        .{ .held = pad.l3, .mask = Button.l3 },
        .{ .held = pad.r3, .mask = Button.r3 },
        .{ .held = pad.options, .mask = Button.options },
        .{ .held = pad.touch_pad, .mask = Button.touch_pad },
        .{ .held = pad.up, .mask = Button.up },
        .{ .held = pad.right, .mask = Button.right },
        .{ .held = pad.down, .mask = Button.down },
        .{ .held = pad.left, .mask = Button.left },
    };
    for (bindings) |binding| {
        if (binding.held) state.buttons |= binding.mask;
    }
    // The reports already use the guest's own convention: unsigned axes with
    // 128 at rest and Y growing downwards, so nothing is inverted here.
    state.left_stick_x = pad.left_x;
    state.left_stick_y = pad.left_y;
    state.right_stick_x = pad.right_x;
    state.right_stick_y = pad.right_y;
    state.analog_l2 = pad.analog_l2;
    state.analog_r2 = pad.analog_r2;
}

fn controllerIndex() u32 {
    if (cached_controller_index) |value| return value;
    var value: u32 = 0;
    if (comptime builtin.os.tag == .windows) {
        var buffer: [8]u8 = undefined;
        const length = Win32.GetEnvironmentVariableA("PS5_CONTROLLER_INDEX", &buffer, buffer.len);
        if (length > 0 and length < buffer.len) {
            const parsed = std.fmt.parseInt(u32, buffer[0..length], 10) catch 0;
            if (parsed < 4) value = parsed;
        }
    } else if (posixEnvironment("PS5_CONTROLLER_INDEX")) |text| {
        const parsed = std.fmt.parseInt(u32, text, 10) catch 0;
        if (parsed < 4) value = parsed;
    }
    cached_controller_index = value;
    return value;
}

fn mapping() Mapping {
    if (cached_mapping) |value| return value;
    var value = Mapping{};
    if (comptime builtin.os.tag == .windows) {
        var buffer: [512]u8 = undefined;
        const length = Win32.GetEnvironmentVariableA("PS5_KEYMAP", &buffer, buffer.len);
        if (length > 0 and length < buffer.len) parseMapping(buffer[0..length], &value);
    } else if (posixEnvironment("PS5_KEYMAP")) |text| {
        parseMapping(text, &value);
    }
    cached_mapping = value;
    return value;
}

fn parseMapping(text: []const u8, output: *Mapping) void {
    var fields = std.mem.splitScalar(u8, text, ',');
    while (fields.next()) |field| {
        const separator = std.mem.indexOfScalar(u8, field, '=') orelse continue;
        const name = std.mem.trim(u8, field[0..separator], " \t");
        const number = std.mem.trim(u8, field[separator + 1 ..], " \t");
        const key = std.fmt.parseInt(u8, number, 10) catch continue;
        if (eqlIgnoreCase(name, "cross")) output.cross = key;
        if (eqlIgnoreCase(name, "circle")) output.circle = key;
        if (eqlIgnoreCase(name, "square")) output.square = key;
        if (eqlIgnoreCase(name, "triangle")) output.triangle = key;
        if (eqlIgnoreCase(name, "l1")) output.l1 = key;
        if (eqlIgnoreCase(name, "l2")) output.l2 = key;
        if (eqlIgnoreCase(name, "r1")) output.r1 = key;
        if (eqlIgnoreCase(name, "r2")) output.r2 = key;
        if (eqlIgnoreCase(name, "options")) output.options = key;
        if (eqlIgnoreCase(name, "touch")) output.touch_pad = key;
        if (eqlIgnoreCase(name, "up")) output.up = key;
        if (eqlIgnoreCase(name, "right")) output.right = key;
        if (eqlIgnoreCase(name, "down")) output.down = key;
        if (eqlIgnoreCase(name, "left")) output.left = key;
    }
}

fn latchedKey(key: u8, presses: [4]u64) bool {
    return presses[key / 64] & (@as(u64, 1) << @as(u6, @intCast(key % 64))) != 0;
}

fn keyDown(key: u8, presses: [4]u64) bool {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const held = held_keys.words[key / 64].load(.acquire);
        return latchedKey(key, presses) or held & (@as(u64, 1) << @as(u6, @intCast(key % 64))) != 0;
    }
    if (comptime builtin.os.tag != .windows) return false;
    return latchedKey(key, presses) or Win32.GetAsyncKeyState(key) < 0;
}

fn axis(negative: bool, positive: bool) u8 {
    if (negative == positive) return 128;
    return if (negative) 0 else 255;
}

fn mergeDigitalAxis(current: u8, negative: bool, positive: bool) u8 {
    if (!negative and !positive) return current;
    return axis(negative, positive);
}

fn stickAxis(value: i16) u8 {
    const shifted: i32 = @as(i32, value) + 32768;
    return @intCast(@divTrunc(shifted * 255, 65535));
}

fn invertStickAxis(value: i16) u8 {
    return 255 - stickAxis(value);
}

fn eqlIgnoreCase(left: []const u8, right: []const u8) bool {
    return std.ascii.eqlIgnoreCase(left, right);
}

const Win32 = if (builtin.os.tag == .windows) struct {
    const XInputGamepad = extern struct {
        buttons: u16 = 0,
        left_trigger: u8 = 0,
        right_trigger: u8 = 0,
        thumb_lx: i16 = 0,
        thumb_ly: i16 = 0,
        thumb_rx: i16 = 0,
        thumb_ry: i16 = 0,
    };
    const XInputState = extern struct {
        packet_number: u32 = 0,
        gamepad: XInputGamepad = .{},
    };

    const xinput_dpad_up: u16 = 0x0001;
    const xinput_dpad_down: u16 = 0x0002;
    const xinput_dpad_left: u16 = 0x0004;
    const xinput_dpad_right: u16 = 0x0008;
    const xinput_start: u16 = 0x0010;
    const xinput_left_thumb: u16 = 0x0040;
    const xinput_right_thumb: u16 = 0x0080;
    const xinput_left_shoulder: u16 = 0x0100;
    const xinput_right_shoulder: u16 = 0x0200;
    const xinput_a: u16 = 0x1000;
    const xinput_b: u16 = 0x2000;
    const xinput_x: u16 = 0x4000;
    const xinput_y: u16 = 0x8000;

    extern "kernel32" fn GetEnvironmentVariableA(name: [*:0]const u8, buffer: ?[*]u8, size: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "user32" fn GetForegroundWindow() callconv(.winapi) ?*anyopaque;
    extern "user32" fn GetWindowThreadProcessId(window: *anyopaque, process_id: *u32) callconv(.winapi) u32;
    extern "user32" fn GetAsyncKeyState(key: i32) callconv(.winapi) i16;
    extern "xinput1_4" fn XInputGetState(user_index: u32, state: *XInputState) callconv(.winapi) u32;
} else struct {};

test "stick axes preserve the centre and endpoints" {
    try std.testing.expectEqual(@as(u8, 0), stickAxis(-32768));
    try std.testing.expectEqual(@as(u8, 127), stickAxis(0));
    try std.testing.expectEqual(@as(u8, 255), stickAxis(32767));
}

test "keyboard axes do not recenter an already-set stick" {
    try std.testing.expectEqual(@as(u8, 200), mergeDigitalAxis(200, false, false));
    try std.testing.expectEqual(@as(u8, 0), mergeDigitalAxis(200, true, false));
    try std.testing.expectEqual(@as(u8, 255), mergeDigitalAxis(200, false, true));
    try std.testing.expectEqual(@as(u8, 128), mergeDigitalAxis(200, true, true));
}

test "keyboard mapping parser changes only named keys" {
    var value = Mapping{};
    parseMapping("cross=88,circle=67,unknown=1", &value);
    try std.testing.expectEqual(@as(u8, 'X'), value.cross);
    try std.testing.expectEqual(@as(u8, 'C'), value.circle);
    try std.testing.expectEqual(@as(u8, 'F'), value.square);
}

test "keyboard tap survives release before polling and is consumed once" {
    var latch = KeyPressLatch{};
    latch.press(0x20);
    latch.press(0xa0);
    latch.press(256); // invalid virtual-key codes cannot address the latch
    const first = latch.take();
    try std.testing.expect(latchedKey(0x20, first));
    try std.testing.expect(latchedKey(0xa0, first));
    try std.testing.expect(!latchedKey(0x21, first));
    try std.testing.expectEqual([_]u64{ 0, 0, 0, 0 }, latch.take());
    // A new press after a poll is retained for the next poll.
    latch.press('D');
    const next = latch.take();
    try std.testing.expect(latchedKey('D', next));
    try std.testing.expect(!latchedKey(0x20, next));
}

test "keyboard focus loss clears pending presses" {
    clearKeyboardPresses();
    defer clearKeyboardPresses();
    noteKeyPress(0x20);
    clearKeyboardPresses();
    try std.testing.expectEqual([_]u64{ 0, 0, 0, 0 }, key_press_latch.take());
}

test {
    _ = dualshock;
    _ = hid;
    _ = feedback;
    _ = motion;
}

test "keyboard and scripted sessions do not drive a physical controller" {
    const saved = cached_mode;
    defer {
        feedback.reset();
        cached_mode = saved;
    }
    for ([_]Mode{ .automatic, .controller, .hybrid }) |selected| {
        feedback.reset();
        cached_mode = selected;
        setVibration(17, 255);
        try std.testing.expectEqual(feedback.Motors{ .large = 17, .small = 255 }, feedback.current());
        setLightBar(1, 2, 3);
        try std.testing.expectEqual(feedback.LightBar{ .red = 1, .green = 2, .blue = 3, .active = true }, feedback.currentOutput().light_bar);
        resetLightBar();
        try std.testing.expectEqual(feedback.default_light_bar, feedback.currentOutput().light_bar);
    }
    for ([_]Mode{ .keyboard, .scripted }) |selected| {
        feedback.reset();
        cached_mode = selected;
        setVibration(255, 255);
        try std.testing.expectEqual(feedback.Motors{}, feedback.current());
        setLightBar(255, 255, 255);
        resetLightBar();
        try std.testing.expect(!feedback.currentOutput().light_bar.active);
    }
}

test "macOS game keys preserve taps and release on focus loss" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    defer macKey(0);
    macKey(0x20);
    macKey(0xa0);
    macKey('W');
    try std.testing.expect(keyDown(0x20, key_press_latch.take()));
    try std.testing.expect(!keyDown(0x20, key_press_latch.take()));
    try std.testing.expect(keyDown('W', key_press_latch.take()));
    macKey(0);
    try std.testing.expect(!keyDown('W', key_press_latch.take()));
}
