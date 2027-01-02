// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import Foundation

@main @MainActor
struct LauncherTests {
    static func idle(_ model: Launcher) async throws {
        for _ in 0..<1500 {
            if model.running == nil && !model.scanning { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        preconditionFailure("Launcher did not finish within thirty seconds")
    }

    static func main() async throws {
        let bin = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("Contents/MacOS")
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let archive = root.appendingPathComponent("Example game.ZAR")
        let probe = bin.appendingPathComponent("zar-info")
        let files = FileManager.default
        let suite = "com.ps5pcem.test." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let home = root.appendingPathComponent("App data")
        let model = Launcher(bin: bin, home: home, store: store)
        precondition(model.games.isEmpty && model.canLaunch && model.options.runner.isEmpty && model.language == .english)
        let frameworks = bin.deletingLastPathComponent().appendingPathComponent("Frameworks")
        precondition(files.fileExists(atPath: frameworks.appendingPathComponent("libMoltenVK.dylib").path))
        precondition(model.options.useMoltenVK)
        let keys = Set(LauncherLanguage.russian.translations(in: bin).keys)
        precondition(keys.contains("Language") && keys.contains("Launch") && LauncherLanguage.allCases.count == 12)
        precondition(keys.contains("Some games may show a black screen."))
        precondition(keys.contains("Use MoltenVK (experimental)"))
        precondition(keys.contains("A game thread stopped unexpectedly."))
        for language in LauncherLanguage.allCases where language != .english {
            let translations = language.translations(in: bin)
            precondition(Set(translations.keys) == keys && translations.values.allSatisfy { !$0.isEmpty })
        }
        guard let zar = Game.scan(root, probe: probe, language: "ru-BY") else {
            preconditionFailure("The bundled zar-info could not inspect the test archive")
        }
        precondition(zar.isArchive && zar.arguments == [archive.path])
        precondition(zar.title == "Пример" && zar.matches("пример") && zar.matches("ppsa12345"))
        precondition(Game.scan(archive, probe: probe, language: "fr-FR")?.title == "Fixture")
        let invalid = root.appendingPathComponent("broken.zar")
        try Data("invalid".utf8).write(to: invalid)
        precondition(Game.scan(invalid, probe: probe) == nil)
        precondition(Game.scan(root, probe: probe) == nil) // Two archives require an explicit choice.

        let output = root.appendingPathComponent("Тестовая игра")
        model.extract(archive, to: output)
        try await idle(model)
        precondition(model.errorMessage == nil && model.games.count == 1, model.errorMessage ?? "No extracted title")
        let binary = output.appendingPathComponent("eboot.bin")
        let extracted = model.games[0]
        precondition(extracted.arguments == ["--app0", output.path, binary.path])
        precondition(extracted.titleID == zar.titleID && extracted.title == "Fixture")
        for language in LauncherLanguage.allCases {
            model.language = language
            try await idle(model)
            precondition(model.games[0].title == (language == .russian ? "Пример" : "Fixture"))
            precondition(store.integer(forKey: "language") == language.rawValue)
            precondition((model.text("Launch") == "Launch") == (language == .english))
        }
        let localized = Launcher(bin: bin, home: home, store: store)
        try await idle(localized)
        precondition(localized.language == .korean && localized.text("Launch") == "실행")
        model.language = .english
        try await idle(model)
        precondition(Game.scan(binary, probe: probe)?.id == extracted.id)
        model.extract(archive, to: output)
        precondition(model.errorMessage != nil && model.running == nil)
        let contents = try Data(contentsOf: binary)
        precondition(contents.prefix(4) == Data([0x7f, 0x45, 0x4c, 0x46]))
        model.errorMessage = nil
        precondition(extractionProgress(Data("progress 5 10\nprogress 6 10\n".utf8)) == 0.6)
        precondition(extractionProgress(Data("progress 1 0\n".utf8)) == nil)
        let report = """
        guest fault: access through a null pointer
          rip         0x1234 eboot.bin+0x34
          guest diagnostics
            [stdout] sceKernelReserveVirtualRange failed with error code: 0x8002000c
          file-code: 00 01 02
        guest execution stopped: GuestFault
        """
        let summary = gameFailureSummary(Data(report.utf8))
        precondition(summary.contains("sceKernelReserveVirtualRange failed") && !summary.contains("file-code"))
        let worker = "[cpu thread] finished guest=0x1 host=2 name=RenderThread 0 result=0x0 exit_requested=false failure="
        precondition(gameThreadFailed(Data((worker + "GuestFault\nmore log output").utf8)))
        precondition(!gameThreadFailed(Data((worker + "none\n").utf8)))

        model.toggleFavorite(extracted)
        model.load([archive, output, archive])
        try await idle(model)
        precondition(model.games.count == 2 && model.selected?.id == zar.id)
        model.section = .favorites
        precondition(model.visible.map(\.id) == [extracted.id])
        model.section = .library

        for game in [extracted, zar] {
            model.launch(game)
            let keyboard = GameKeyboard.KeyView()
            keyboard.stream = model.gameVideo
            precondition(keyboard.stream != nil)
            try await idle(model)
            // SwiftUI can detach the view after the child and frame reader exit.
            keyboard.viewDidMoveToWindow()
            precondition(keyboard.resignFirstResponder())
            let log = try String(contentsOf: home.appendingPathComponent("game-run.log"), encoding: .utf8)
            precondition(model.errorMessage == nil && log.contains("guest process returned 0x2a"), log)
        }

        // Drain the final frame directly. The app dismisses its game view
        // when this short-lived guest exits, even before a UI redraw.
        for gpu in [true, false] {
            model.options.useMoltenVK = gpu
            let saved = try JSONDecoder().decode(LaunchOptions.self, from: store.data(forKey: "launchOptions")!)
            precondition(saved.useMoltenVK == gpu)
            let video = try VideoStream()
            let child = try model.options.process(for: extracted, home: home, bin: bin)
            precondition(child.environment?["PS5_MAC_VIDEO_ONLY"] == (gpu ? nil : "1"))
            child.standardInput = video.writer
            let outputLog = root.appendingPathComponent("video-\(gpu).log")
            files.createFile(atPath: outputLog.path, contents: nil)
            let outputFile = try FileHandle(forWritingTo: outputLog)
            child.standardOutput = outputFile
            child.standardError = outputFile
            child.environment?["PS5_MAC_VIDEO"] = "1"
            child.environment?["PS5_HEADLESS"] = nil
            try child.run()
            try video.writer.close()
            defer { if child.isRunning { child.terminate() } }
            let frame = try video.next()
            precondition(frame?.width == 2 && frame?.height == 1 && frame?.bytesPerRow == 8)
            let pixels = frame?.dataProvider?.data as Data?
            precondition(pixels == Data([255, 0, 0, 255, 0, 255, 0, 255]))
            child.waitUntilExit()
            try outputFile.close()
            let outputText = try String(contentsOf: outputLog, encoding: .utf8)
            precondition(child.terminationStatus == 0, outputText)
            precondition(outputText.contains(gpu ? "Vulkan via MoltenVK" : "VideoOut only"), outputText)
            let eof = try video.next()
            precondition(eof == nil)
            video.sendKey(0)
        }

        let invalidVideo = try VideoStream()
        try invalidVideo.writer.write(contentsOf: Data(repeating: 255, count: 8))
        try invalidVideo.writer.close()
        let invalidFrame = try invalidVideo.next()
        precondition(invalidFrame == nil)
        invalidVideo.sendKey(0)

        // Use an actual child process to check argv boundaries, cwd and environment.
        let runner = root.appendingPathComponent("test runner")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$@" "$PS5_FPS_LIMIT" "$PS5_AUDIO_DISABLED" "$PS5_SHOW_FPS" "$PS5_OUTPUT_RESOLUTION" "$PS5_PERFORMANCE_MODE" > arguments
        """
        try script.write(to: runner, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runner.path)
        model.options = LaunchOptions(runner: runner.path, fps: 60, resolution: 2160, speed: false, sound: false, showFPS: true)
        for game in [extracted, zar] {
            model.launch(game)
            try await idle(model)
            precondition(model.errorMessage == nil, model.errorMessage ?? "")
            let text = try String(contentsOf: home.appendingPathComponent("arguments"), encoding: .utf8)
            precondition(text.components(separatedBy: "\n") == game.arguments! + ["60", "1", "1", "2160", "graphics", ""])
        }
        let restored = Launcher(bin: bin, home: home, store: store)
        try await idle(restored)
        precondition(restored.games.count == 2 && restored.favorites == [extracted.id] && restored.options.fps == 60)
        restored.remove(zar)
        precondition(restored.games.count == 1 && files.fileExists(atPath: archive.path))

        try files.copyItem(at: archive, to: output.appendingPathComponent("extra.zar"))
        for subdir in ["decrypted", "sce_sys"] {
            let nested = output.appendingPathComponent(subdir)
            try files.createDirectory(at: nested, withIntermediateDirectories: true)
            let path = nested.appendingPathComponent("eboot.bin")
            try files.moveItem(at: binary, to: path)
            precondition(Game.scan(output, probe: probe)?.executable?.path == path.path)
            let direct = Game.scan(path, probe: probe)
            precondition(direct?.arguments == ["--app0", output.path, path.path] && direct?.titleID == zar.titleID)
            try files.moveItem(at: path, to: binary)
        }

        let retail = root.appendingPathComponent("retail.pkg")
        var header = Data(repeating: 0, count: 256)
        header[0..<6] = Data([0x7f, 0x46, 0x49, 0x48, 1, 0x80])
        try header.write(to: retail)
        restored.extract(retail, to: root.appendingPathComponent("retail"))
        try await idle(restored)
        precondition(restored.errorMessage?.contains("Retail packages cannot be extracted.") == true)
        precondition(restored.games.count == 1)

        let folders = try (1...50).map { number in
            let folder = root.appendingPathComponent("Game \(number)")
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data().write(to: folder.appendingPathComponent("eboot.bin"))
            return folder
        }
        restored.load(folders)
        try await idle(restored)
        precondition(restored.games.count == 48 && restored.favorites.isEmpty)
        try files.removeItem(at: folders[0].appendingPathComponent("eboot.bin"))
        restored.reload()
        try await idle(restored)
        precondition(restored.games[0].executable == nil && restored.games[1].executable != nil)
    }
}
