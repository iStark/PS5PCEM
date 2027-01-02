// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import SwiftUI
import UniformTypeIdentifiers

// Keep the saved indices and names in sync with launcher_common.Language.
enum LauncherLanguage: Int, CaseIterable {
    case english, russian, german, french, chineseSimplified, spanish
    case arabic, portuguese, turkish, japanese, hindi, korean

    var name: String {
        ["English", "Русский", "Deutsch", "Français", "简体中文", "Español",
         "العربية", "Português", "Türkçe", "日本語", "हिन्दी", "한국어"][rawValue]
    }

    var locale: String {
        ["en-US", "ru-RU", "de-DE", "fr-FR", "zh-Hans", "es-ES",
         "ar-AE", "pt-BR", "tr-TR", "ja-JP", "hi-IN", "ko-KR"][rawValue]
    }

    func translations(in bin: URL) -> [String: String] {
        guard self != .english else { return [:] }
        let folder = self == .chineseSimplified || self == .portuguese ? locale : String(locale.prefix(2))
        let file = bin.deletingLastPathComponent().appendingPathComponent("Resources/\(folder).lproj/Localizable.strings")
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] ?? [:]
    }
}

enum SectionID { case library, favorites, settings }

@MainActor
final class Launcher: ObservableObject {
    @Published var section = SectionID.library
    @Published var language: LauncherLanguage {
        didSet {
            translations = language.translations(in: bin)
            store.set(language.rawValue, forKey: "language")
            reload()
        }
    }
    private var translations: [String: String]
    func text(_ key: String) -> String { translations[key] ?? key }

    @Published var search = ""
    @Published var selection: String?
    @Published private(set) var games = [Game]()
    @Published private(set) var favorites: Set<String>
    @Published private(set) var scanning = false
    @Published var errorMessage: String?
    @Published var options: LaunchOptions {
        didSet { store.set(try? JSONEncoder().encode(options), forKey: "launchOptions") }
    }

    @Published private(set) var running: String?
    @Published private(set) var progress: Double?
    @Published private(set) var extracting = false
    @Published private(set) var frame: CGImage?
    @Published private(set) var frameRate: Int?
    @Published private(set) var threadFailed = false
    private(set) var gameVideo: VideoStream?
    private var child: Process?
    private var cancelled = false
    private let bin: URL
    private let home: URL
    private let store: UserDefaults

    init(bin: URL = Bundle.main.executableURL!.deletingLastPathComponent(),
         home: URL = URL.applicationSupportDirectory.appendingPathComponent("PS5PCEM", isDirectory: true),
         store: UserDefaults = .standard) {
        self.bin = bin
        self.home = home
        self.store = store
        let savedLanguage = LauncherLanguage(rawValue: store.integer(forKey: "language")) ?? .english
        language = savedLanguage
        translations = savedLanguage.translations(in: bin)
        favorites = Set(store.stringArray(forKey: "favorites") ?? [])
        let saved = store.data(forKey: "launchOptions") ?? Data()
        options = (try? JSONDecoder().decode(LaunchOptions.self, from: saved)) ?? LaunchOptions()
        let paths = store.stringArray(forKey: "recentGames") ?? []
        games = paths.prefix(48).map { Game.unavailable(URL(fileURLWithPath: $0)) }
        selection = games.first?.id
        reload()
    }

    var canLaunch: Bool { options.canLaunch(in: bin) }

    var visible: [Game] {
        games.filter { (section != .favorites || favorites.contains($0.id)) && $0.matches(search) }
    }
    var selected: Game? { visible.first { $0.id == selection } ?? visible.first }
    var canAddGames: Bool { !scanning && !extracting }
    var canLaunchSelection: Bool {
        section != .settings && running == nil && !scanning && selected?.executable != nil && canLaunch
    }

    func launchSelection() {
        guard canLaunchSelection, let game = selected else { return }
        launch(game)
    }

    func chooseGames() {
        guard canAddGames else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.folder] + ["zar", "bin"].compactMap { UTType(filenameExtension: $0) }
        panel.message = text("Choose game folders, eboot.bin or ZAR archives.")
        if panel.runModal() == .OK { load(panel.urls) }
    }

    func reload() {
        guard !games.isEmpty else { return }
        load(games.map(\.source), refresh: true)
    }

    // Reading metadata on an external disk or inside a ZAR can take time.
    func load(_ urls: [URL], refresh: Bool = false) {
        guard !scanning, !urls.isEmpty else { return }
        scanning = true
        let locale = language.locale
        let probe = bin.appendingPathComponent("zar-info")
        Task {
            let scanned = await Task.detached(priority: .userInitiated) {
                urls.map { Game.scan($0, probe: probe, language: locale) ?? Game.unavailable($0) }
            }.value
            scanning = false
            let valid = scanned.filter { $0.executable != nil }
            if !refresh {
                let rejected = scanned.filter { $0.executable == nil }.map { $0.source.lastPathComponent }
                if !rejected.isEmpty {
                    errorMessage = text("No eboot.bin found. Choose an extracted game or a valid ZAR archive.")
                        + "\n\n" + rejected.prefix(5).joined(separator: "\n")
                }
                guard let first = valid.first else { return }
                section = .library
                search = ""
                selection = first.id
            }
            var seen = Set<String>()
            let items = refresh ? scanned : valid + games
            games = Array(items.filter { seen.insert($0.id).inserted }.prefix(48))
            persist()
        }
    }

    private func persist() {
        let ids = games.map(\.id)
        favorites.formIntersection(ids)
        store.set(ids, forKey: "recentGames")
        store.set(Array(favorites), forKey: "favorites")
    }

    func toggleFavorite(_ game: Game) {
        if !favorites.insert(game.id).inserted { favorites.remove(game.id) }
        persist()
    }

    func remove(_ game: Game) {
        games.removeAll { $0.id == game.id }
        if selection == game.id { selection = nil }
        persist()
    }

    func chooseRunner() {
        let panel = NSOpenPanel()
        panel.message = text("Choose a trusted, macOS-compatible game-run executable.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var candidate = options
        candidate.runner = url.path
        guard candidate.canLaunch(in: bin) else {
            errorMessage = text("Choose an executable file for macOS.")
            return
        }
        options = candidate
    }

    func openDataFolder() {
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            NSWorkspace.shared.open(home)
        } catch { errorMessage = error.localizedDescription }
    }

    func launch(_ game: Game) {
        guard child == nil, !scanning, game.executable != nil else { return }
        guard canLaunch else {
            errorMessage = text("Cannot open game-run.") + "\n" + options.executable(in: bin).path
            return
        }
        do {
            let process = try options.process(for: game, home: home, bin: bin)
            try start(process, name: game.title)
            games.removeAll { $0.id == game.id }
            games.insert(game, at: 0)
            selection = game.id
            persist()
        } catch {
            #if arch(arm64)
            if options.runner.isEmpty, (error as NSError).code == NSExecutableArchitectureMismatchError {
                errorMessage = text("The built-in runner requires Rosetta on Apple Silicon.")
                return
            }
            #endif
            errorMessage = error.localizedDescription
        }
    }

    func chooseArchive() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["pkg", "zar", "ffpfsc"].compactMap { UTType(filenameExtension: $0) }
        panel.message = text("Choose a debug PKG, ZAR or FFPFSC archive.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        extract(url)
    }

    func extract(_ url: URL) {
        guard child == nil, !scanning else { return }
        let panel = NSSavePanel()
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent
        panel.message = text("Choose a new folder for the extracted files.")
        panel.prompt = text("Extract")
        guard panel.runModal() == .OK, let output = panel.url else { return }
        extract(url, to: output)
    }

    func extract(_ url: URL, to output: URL) {
        guard child == nil, !scanning else { return }
        guard !FileManager.default.fileExists(atPath: output.path),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: output.path)) == nil else {
            errorMessage = text("This path already exists. Choose a new folder name.")
            return
        }
        let process = Process()
        process.executableURL = bin.appendingPathComponent("pkgextractor")
        process.arguments = [url.path, "-o", output.path]
        do {
            // The archive readers create their own directory. Reserve a fresh
            // one for PKG too, since its CLI permits an existing destination.
            if url.pathExtension.lowercased() == "pkg" {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            }
            try start(process, name: url.lastPathComponent, output: output)
        } catch { errorMessage = error.localizedDescription }
    }

    func stop() {
        guard let child, child.isRunning else { return }
        cancelled = true
        child.terminate()
    }

    private func present(_ image: CGImage, rate: Int?, from process: Process) {
        guard child === process else { return }
        frame = image
        if let rate { frameRate = rate }
    }

    private func start(_ process: Process, name: String, output: URL? = nil) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let log = home.appendingPathComponent(output == nil ? "game-run.log" : "extraction.log")
        try Data().write(to: log, options: .atomic)
        let file = try FileHandle(forWritingTo: log)
        defer { try? file.close() }
        let video = output == nil && options.runner.isEmpty ? try VideoStream() : nil
        if let video {
            process.standardInput = video.writer
            process.environment?["PS5_MAC_VIDEO"] = "1"
        }
        process.standardOutput = file
        process.standardError = file
        process.terminationHandler = { process in
            Task { @MainActor in
                self.child = nil
                self.running = nil
                self.gameVideo = nil
                self.frame = nil
                self.frameRate = nil
                self.threadFailed = false
                self.extracting = false
                self.progress = nil
                if self.cancelled { return }
                if process.terminationStatus != 0 {
                    self.errorMessage = (output != nil && process.terminationStatus == 2
                        ? self.text("Retail packages cannot be extracted.")
                        : self.text("The process failed. See the log for details.")) + "\n\n" + log.path
                    if output == nil, let reader = try? FileHandle(forReadingFrom: log) {
                        defer { try? reader.close() }
                        if let end = try? reader.seekToEnd() {
                            let limit = 64 * 1024
                            try? reader.seek(toOffset: end > limit ? end - UInt64(limit) : 0)
                            if let bytes = try? reader.read(upToCount: limit) {
                                let summary = gameFailureSummary(bytes, localize: self.text)
                                self.errorMessage? += "\n\n" + summary.prefix(450)
                            }
                        }
                    }
                } else if let output {
                    self.load([output])
                }
            }
        }
        try process.run()
        child = process
        gameVideo = video
        running = name
        cancelled = false
        extracting = output != nil
        if let video {
            try? video.writer.close()
            Task.detached(priority: .userInitiated) { [weak self] in
                var count = 0
                var start = ProcessInfo.processInfo.systemUptime
                while let image = try? video.next() {
                    guard let self else { return }
                    count += 1
                    let now = ProcessInfo.processInfo.systemUptime
                    let rate = now - start >= 1 ? Int((Double(count) / (now - start)).rounded()) : nil
                    if rate != nil { count = 0; start = now }
                    await self.present(image, rate: rate, from: process)
                }
            }
        }
        if extracting || video != nil {
            Task {
                // Only sample a changed tail. Games may keep running after
                // a worker fault, so the termination handler alone is insufficient.
                guard let reader = try? FileHandle(forReadingFrom: log) else { return }
                defer { try? reader.close() }
                let limit = extracting ? 4096 : 64 * 1024
                var previousSize: UInt64 = 0
                while child === process {
                    if let size = try? reader.seekToEnd(), size != previousSize {
                        previousSize = size
                        try? reader.seek(toOffset: size > limit ? size - UInt64(limit) : 0)
                        if let data = try? reader.read(upToCount: limit) {
                            if extracting {
                                if let fraction = extractionProgress(data) { progress = fraction }
                            } else if gameThreadFailed(data) {
                                threadFailed = true
                                return
                            }
                        }
                    }
                    try? await Task.sleep(nanoseconds: extracting ? 250_000_000 : 1_000_000_000)
                }
            }
        }
    }
}
