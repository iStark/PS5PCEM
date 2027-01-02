// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import Foundation
import ImageIO

struct Game: Identifiable {
    let source: URL
    let executable: URL?
    let title: String
    let titleID: String
    let artwork: CGImage?

    var id: String { source.path }
    var isArchive: Bool { source == executable }
    var arguments: [String]? {
        guard let executable else { return nil }
        return isArchive ? [id] : ["--app0", id, executable.path]
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [title, titleID, id].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func unavailable(_ source: URL) -> Game {
        Game(source: source, executable: nil, title: source.lastPathComponent, titleID: "", artwork: nil)
    }

    static func scan(_ input: URL, probe: URL, language: String = "en-US") -> Game? {
        let url = input.standardizedFileURL.resolvingSymlinksInPath()
        let files = FileManager.default
        var directory: ObjCBool = false
        guard url.isFileURL, files.fileExists(atPath: url.path, isDirectory: &directory) else { return nil }
        let source: URL
        let executable: URL
        let param: Data
        let png: Data
        let candidates = ["eboot.bin", "decrypted/eboot.bin", "sce_sys/eboot.bin"]
        let binary = directory.boolValue
            ? candidates.map { url.appendingPathComponent($0) }.first(where: regularFile)
            : (url.lastPathComponent.lowercased() == "eboot.bin" && regularFile(url) ? url : nil)
        if let binary {
            // Selecting a nested eboot.bin directly must keep the outer
            // content directory for both --app0 and sce_sys metadata.
            let folder = binary.deletingLastPathComponent()
            let nested = ["decrypted", "sce_sys"].contains(folder.lastPathComponent.lowercased())
            source = directory.boolValue ? url : (nested ? folder.deletingLastPathComponent() : folder)
            executable = binary
            param = read(source.appendingPathComponent("sce_sys/param.json"), limit: 1024 * 1024)
            png = read(source.appendingPathComponent("sce_sys/icon0.png"), limit: 8 * 1024 * 1024)
        } else {
            if directory.boolValue {
                let contents = try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey])
                let archives = contents?.filter { $0.pathExtension.lowercased() == "zar" && regularFile($0) }
                guard let archives, archives.count == 1 else { return nil }
                source = archives[0]
            } else {
                guard url.pathExtension.lowercased() == "zar", regularFile(url) else { return nil }
                source = url
            }
            guard let metadata = archiveMetadata(source, probe: probe) else { return nil }
            executable = source
            (param, png) = metadata
        }

        let info = (try? JSONSerialization.jsonObject(with: param)) as? [String: Any] ?? [:]
        let fallback = source == executable ? source.deletingPathExtension().lastPathComponent : source.lastPathComponent
        return Game(source: source, executable: executable,
                    title: titleName(info, language: language) ?? fallback,
                    titleID: info["titleId"] as? String ?? "", artwork: thumbnail(png))
    }

    static func regularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func read(_ url: URL, limit: Int) -> Data {
        guard regularFile(url), let file = try? FileHandle(forReadingFrom: url) else { return Data() }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: limit + 1), bytes.count <= limit else { return Data() }
        return bytes
    }

    private static func archiveMetadata(_ archive: URL, probe: URL) -> (Data, Data)? {
        let process = Process()
        let output = Pipe()
        process.executableURL = probe
        process.arguments = [archive.path]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, bytes.count >= 4 else { return nil }
        let length = bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard length <= bytes.count - 4 else { return nil }
        return (bytes.subdata(in: 4..<(4 + length)), bytes.dropFirst(4 + length))
    }

    private static func titleName(_ info: [String: Any], language: String) -> String? {
        let localized = info["localizedParameters"] as? [String: Any] ?? [:]
        let primary = String(language.prefix(2))
        let keys = localized.keys.sorted()
        var choices = [language]
        choices.append(contentsOf: keys.filter { $0.hasPrefix(primary + "-") })
        choices.append(localized["defaultLanguage"] as? String ?? "")
        choices.append("en-US")
        choices.append(contentsOf: keys)
        for key in choices {
            if let entry = localized[key] as? [String: Any], let name = entry["titleName"] as? String,
               !name.isEmpty { return name }
        }
        guard let name = info["titleName"] as? String, !name.isEmpty else { return nil }
        return name
    }

    private static func thumbnail(_ data: Data) -> CGImage? {
        guard !data.isEmpty, let image = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 400]
        return CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary)
    }
}

struct LaunchOptions: Codable {
    var runner = ""
    var fps = 0
    var resolution = 1080
    var speed = true
    var sound = true
    var showFPS = false
    // Older launchOptions records have no renderer preference.
    var videoOnly: Bool?
    var useMoltenVK: Bool {
        get { videoOnly != true }
        set { videoOnly = !newValue }
    }

    func executable(in bin: URL) -> URL {
        runner.isEmpty ? bin.appendingPathComponent("game-run") : URL(fileURLWithPath: runner)
    }

    func canLaunch(in bin: URL) -> Bool {
        let path = executable(in: bin)
        return Game.regularFile(path) && FileManager.default.isExecutableFile(atPath: path.path)
    }

    func process(for game: Game, home: URL, bin: URL) throws -> Process {
        guard canLaunch(in: bin), let arguments = game.arguments, let executable = game.executable,
              Game.regularFile(executable) else { throw CocoaError(.fileNoSuchFile) }
        var env = ProcessInfo.processInfo.environment
        if runner.isEmpty {
            env["PS5_MAC_VIDEO_ONLY"] = useMoltenVK ? nil : "1"
        }
        env["PS5_AUDIO_DISABLED"] = sound ? nil : "1"
        env["PS5_SHOW_FPS"] = showFPS ? "1" : nil
        env["PS5_FPS_LIMIT"] = String(fps)
        env["PS5_OUTPUT_RESOLUTION"] = String(resolution)
        env["PS5_PERFORMANCE_MODE"] = speed ? "speed" : "graphics"
        let process = Process()
        process.executableURL = self.executable(in: bin)
        process.currentDirectoryURL = home
        process.arguments = arguments
        process.environment = env
        return process
    }
}

// A guest fault report ends with a memory dump. Prefer the diagnosis and
// the game's own error, leaving the full register state in game-run.log.
func gameFailureSummary(_ data: Data, localize: (String) -> String = { $0 }) -> String {
    let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
    if lines.contains(where: { $0.hasPrefix("[gpu timeout] MoltenVK ") }) {
        return localize("MoltenVK timed out. Turn it off in Settings → Launch options before trying again.")
    }
    if let fault = lines.first(where: { $0.hasPrefix("guest fault: ") }) {
        let detail = lines.last { line in
            (line.hasPrefix("    [stdout] ") || line.hasPrefix("    [stderr] ")) &&
                (line.localizedCaseInsensitiveContains("failed") || line.localizedCaseInsensitiveContains("error"))
        } ?? lines.first(where: { $0.hasPrefix("  rip ") })
        return [fault, detail].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }
    return lines.suffix(3).joined(separator: "\n")
}

// A worker can fault while the main thread continues to wait for it.
func gameThreadFailed(_ data: Data) -> Bool {
    String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).contains {
        $0.hasPrefix("[cpu thread] finished guest=") && $0.hasSuffix(" failure=GuestFault")
    }
}

func extractionProgress(_ data: Data) -> Double? {
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed() where line.hasPrefix("progress ") {
        let fields = line.split(separator: " ")
        if fields.count == 3, let done = UInt64(fields[1]), let total = UInt64(fields[2]), total > 0, done <= total {
            return Double(done) / Double(total)
        }
    }
    return nil
}
