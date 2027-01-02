// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import SwiftUI

// Only the app and its child own these sockets. No server, persistent frame
// files or global port names are needed when two copies of the app run.
struct VideoStream {
    // Both the frame task and the keyboard view use this end of the socket.
    // The view can release its keys after EOF. Let the last owner close it.
    private let endpoint: FileHandle
    let writer: FileHandle

    init() throws {
        var sockets = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        endpoint = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        writer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        var enabled: Int32 = 1
        guard setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func sendKey(_ key: UInt8) {
        var event = key
        _ = Darwin.send(endpoint.fileDescriptor, &event, 1, MSG_DONTWAIT)
    }

    private func read(_ count: Int) throws -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            guard let part = try endpoint.read(upToCount: count - data.count), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }

    // Same bounds and byte order as scanout.zig. Keep at most one decoded
    // frame waiting for SwiftUI, even when the window is in the background.
    func next() throws -> CGImage? {
        guard let header = try read(8) else { return nil }
        let (width, height) = header.withUnsafeBytes {
            (Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))),
             Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
        }
        guard (1...7680).contains(width), (1...4320).contains(height),
              let data = try read(width * height * 4),
              let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// A window-local first responder forwards only mapped controller buttons.
// macOS keeps menu shortcuts, text entry and other apps' events.
struct GameKeyboard: NSViewRepresentable {
    let stream: VideoStream

    func makeNSView(context: Context) -> KeyView {
        let view = KeyView()
        view.stream = stream
        return view
    }

    func updateNSView(_ view: KeyView, context: Context) { view.stream = stream }

    final class KeyView: NSView {
        var stream: VideoStream?
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self)
            guard let window else { releaseButtons(); return }
            NotificationCenter.default.addObserver(self, selector: #selector(releaseButtons),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            window.makeFirstResponder(self)
        }

        @objc private func releaseButtons() { stream?.sendKey(0) }

        override func resignFirstResponder() -> Bool {
            releaseButtons()
            return true
        }

        // Physical key positions keep WASD working with non-Latin layouts.
        private static let bindings: [UInt16: UInt8] = [
            0: 65, 1: 83, 2: 68, 3: 70, 12: 81, 13: 87, 14: 69, 15: 82, 17: 84,
            36: 13, 48: 9, 49: 32, 123: 37, 124: 39, 125: 40, 126: 38
        ]

        override func keyDown(with event: NSEvent) {
            guard let key = Self.bindings[event.keyCode], !event.modifierFlags.contains(.command) else {
                super.keyDown(with: event)
                return
            }
            if !event.isARepeat { stream?.sendKey(key) }
        }

        override func keyUp(with event: NSEvent) {
            if let key = Self.bindings[event.keyCode] { stream?.sendKey(key | 0x80) }
        }

        override func flagsChanged(with event: NSEvent) {
            if [56, 60].contains(event.keyCode) {
                stream?.sendKey(event.modifierFlags.contains(.shift) ? 16 : 144)
            } else if [59, 62].contains(event.keyCode) {
                stream?.sendKey(event.modifierFlags.contains(.control) ? 17 : 145)
            }
        }
    }
}
