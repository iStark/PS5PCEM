// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import SwiftUI

private let blue = Color(red: 0.26, green: 0.63, blue: 1)
private let canvasColor = Color(red: 0.064, green: 0.076, blue: 0.10)
private let panel = Color(red: 0.09, green: 0.106, blue: 0.14)
private let muted = Color(red: 0.63, green: 0.68, blue: 0.76)

private struct ActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(primary ? Color.black.opacity(0.9) : .white)
            .padding(.horizontal, 15).frame(height: 36)
            .background(primary ? blue : Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 9))
            .brightness(configuration.isPressed ? -0.10 : hovering ? 0.07 : 0)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }
}

struct LauncherView: View {
    @ObservedObject var model: Launcher
    @State private var dropping = false
    @AppStorage("listView") private var listView = false
    @FocusState private var searching: Bool

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 205).background(panel.ignoresSafeArea())
            Divider()
            VStack(spacing: 0) {
                if model.section == .settings {
                    settings
                } else if let frame = model.frame {
                    Image(decorative: frame, scale: 1)
                        .resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                        .overlay(alignment: .topTrailing) {
                            if model.options.showFPS, let fps = model.frameRate {
                                Text("\(fps) FPS").monospacedDigit().padding(8).background(.black.opacity(0.65))
                            }
                        }
                } else {
                    header
                    library
                }
                if model.running != nil || model.section != .settings {
                    Divider()
                    footer
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 880, minHeight: 575)
        .background(canvasColor.ignoresSafeArea())
        .background {
            if model.section != .settings, let stream = model.gameVideo {
                GameKeyboard(stream: stream)
            }
        }
        .environment(\.locale, Locale(identifier: model.language.locale))
        .environment(\.layoutDirection, model.language == .arabic ? .rightToLeft : .leftToRight)
        .preferredColorScheme(.dark)
        .tint(blue)
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 16).stroke(blue, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(blue.opacity(0.07)).padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.scanning, !model.extracting, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            if urls.count == 1, ["pkg", "ffpfsc"].contains(urls[0].pathExtension.lowercased()) {
                guard model.running == nil else { return false }
                DispatchQueue.main.async { model.extract(urls[0]) }
            } else {
                model.load(urls)
            }
            return true
        } isTargeted: { dropping = $0 }
        .alert("PS5PCEM", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .onChange(of: model.section) { _ in model.search = "" }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 2) {
                    Text("PS5PCEM").font(.system(size: 18, weight: .bold, design: .rounded))
                    Text("v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                        .font(.caption.monospacedDigit()).foregroundStyle(muted)
                }
            }.padding(.leading, 7).padding(.bottom, 28)
            navigation("Library", "square.grid.2x2.fill", .library, count: model.games.count)
            navigation("Favorites", "star.fill", .favorites, count: model.favorites.count)
            Divider().padding(.vertical, 11)
            Button(action: model.chooseArchive) {
                sideLabel("Extract archive…", "archivebox")
            }.disabled(model.running != nil || model.scanning)
            navigation("Settings", "gearshape", .settings)
            Spacer()
            Link(destination: URL(string: "https://znosin.com/c/ps5pcem")!) {
                sideLabel("Znosin", "arrow.up.right.square").foregroundStyle(blue)
            }.help(model.text("Official PS5PCEM channel on Znosin"))
            Button(action: model.openDataFolder) { sideLabel("Data folder", "folder") }
            Divider().padding(.vertical, 10)
            HStack(spacing: 9) {
                Image(systemName: "cpu")
                #if arch(arm64)
                Text("Apple Silicon · arm64")
                #else
                Text("Intel · x86_64")
                #endif
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(muted).padding(.leading, 12)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 13).padding(.top, 38).padding(.bottom, 21)
    }

    private func navigation(_ title: String, _ symbol: String, _ id: SectionID, count: Int? = nil) -> some View {
        Button { model.section = id } label: {
            sideLabel(title, symbol, count: count)
                .foregroundStyle(model.section == id ? blue : .white)
                .background(model.section == id ? blue.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private func sideLabel(_ title: String, _ symbol: String, count: Int? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18).font(.system(size: 15))
            Text(model.text(title)).lineLimit(1).minimumScaleFactor(0.78).font(.system(size: 13, weight: .medium))
            Spacer(minLength: 0)
            if let count, count > 0 { Text(String(count)).font(.caption.monospacedDigit()).foregroundStyle(muted) }
        }.padding(.horizontal, 11).frame(height: 38).contentShape(Rectangle())
    }

    private var header: some View {
        HStack(spacing: 14) {
            Text(model.section == .library ? model.text("Library") : model.text("Favorites"))
                .font(.system(size: 26, weight: .bold))
            Spacer(minLength: 0)
            if model.scanning { ProgressView().controlSize(.small) }
            if !model.games.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(muted)
                    TextField(model.text("Search games"), text: $model.search).textFieldStyle(.plain).focused($searching)
                    if !model.search.isEmpty {
                        Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).frame(maxWidth: 230, minHeight: 32)
                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
                .background(Button(model.text("Search")) { searching = true }.keyboardShortcut("f").hidden())
                Picker(model.text("View"), selection: $listView) {
                    Image(systemName: "square.grid.2x2.fill").tag(false).help(model.text("Grid"))
                    Image(systemName: "list.bullet").tag(true).help(model.text("List"))
                }.pickerStyle(.segmented).labelsHidden().frame(width: 76)
                Button(action: model.chooseGames) { Image(systemName: "plus").frame(width: 10) }
                    .buttonStyle(ActionStyle(primary: true)).help(model.text("Add game…"))
                    .disabled(model.scanning || model.extracting)
            }
        }
        .padding(.horizontal, 28).padding(.top, 39).padding(.bottom, 23)
    }

    @ViewBuilder private var library: some View {
        let visible = model.visible
        if visible.isEmpty {
            VStack(spacing: 12) {
                if !model.search.isEmpty {
                    Image(systemName: "magnifyingglass").font(.system(size: 50)).foregroundStyle(muted)
                    Text(model.text("No games found")).font(.title2.bold())
                    Button(model.text("Clear search")) { model.search = "" }.buttonStyle(ActionStyle())
                } else if model.section == .favorites {
                    Image(systemName: "star").font(.system(size: 50)).foregroundStyle(.yellow)
                    Text(model.text("No favorites yet")).font(.title2.bold())
                    Text(model.text("Use the star on a game to keep it here.")).foregroundStyle(muted)
                    Button(model.text("Go to library")) { model.section = .library }.buttonStyle(ActionStyle())
                } else {
                    LibraryArt().padding(.bottom, 12)
                    Text(model.text("Add your first game")).font(.system(size: 23, weight: .bold))
                    Text(model.text("Drop a game folder with eboot.bin or a ZAR archive here."))
                        .font(.system(size: 14)).foregroundStyle(muted).multilineTextAlignment(.center)
                        .frame(maxWidth: 375).lineSpacing(3)
                    Button(action: model.chooseGames) { Label(model.text("Add game…"), systemImage: "plus") }
                        .buttonStyle(ActionStyle(primary: true)).padding(.top, 10)
                        .disabled(model.scanning || model.extracting)
                }
            }
            .padding(.bottom, 35).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: listView ? [GridItem(.flexible())] : [GridItem(.adaptive(minimum: 146), spacing: 14)],
                          spacing: listView ? 5 : 14) {
                    ForEach(visible) { game in
                        GameItem(model: model, game: game, list: listView, selected: model.selected?.id == game.id)
                    }
                }.padding(.horizontal, 26).padding(.vertical, 4)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let running = model.running {
                if model.extracting, let progress = model.progress {
                    ProgressView(value: progress).frame(width: 95)
                    Text(progress, format: .percent).monospacedDigit()
                } else if model.frame == nil { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 4) {
                    if model.threadFailed {
                        Text(model.text("A game thread stopped unexpectedly."))
                            .font(.headline).foregroundStyle(.orange)
                    } else {
                        Text(model.extracting ? model.text("Extracting…") : model.text("Running"))
                            .font(.headline)
                    }
                    Text(running).foregroundStyle(muted).lineLimit(1)
                }
                Spacer()
                if model.gameVideo != nil && !model.threadFailed {
                    Label(model.text("Some games may show a black screen."), systemImage: "info.circle")
                        .font(.caption).foregroundStyle(muted)
                        .frame(maxWidth: 250, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(model.text("Stop"), action: model.stop).buttonStyle(ActionStyle())
            } else if let game = model.selected {
                VStack(alignment: .leading, spacing: 4) {
                    Text(game.title).font(.headline).lineLimit(1)
                    Text(game.id).font(.caption).foregroundStyle(muted).lineLimit(1).truncationMode(.middle).help(game.id)
                }
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([game.source]) } label: {
                    Image(systemName: "folder")
                }.help(model.text("Show in Finder")).buttonStyle(ActionStyle())
                if game.executable == nil {
                    Button(model.text("Refresh library"), action: model.reload).buttonStyle(ActionStyle()).disabled(model.scanning)
                }
                launchButton
            } else {
                Image(systemName: model.canLaunch ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.system(size: 18)).foregroundStyle(blue)
                Text(model.options.runner.isEmpty ? model.text("Built-in game-run") : model.options.runner)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(muted)
                Spacer(minLength: 0)
                launchButton
            }
        }.padding(.horizontal, 26).frame(height: 76).background(panel.opacity(0.72))
    }

    private var launchButton: some View {
        Button {
            if let game = model.selected { model.launch(game) }
        } label: { Label(model.text("Launch"), systemImage: "play.fill") }
            .buttonStyle(ActionStyle(primary: true))
            .keyboardShortcut(.return, modifiers: [])
            .disabled(model.scanning || model.selected?.executable == nil)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.text("Settings")).font(.system(size: 26, weight: .bold))
                .padding(.horizontal, 28).padding(.top, 39)
            Form {
                Section {
                    Picker(model.text("Language"), selection: $model.language) {
                        ForEach(LauncherLanguage.allCases, id: \.self) { Text($0.name).tag($0) }
                    }.disabled(model.scanning)
                }
                Section(model.text("Game runner")) {
                    Text(model.text("Experimental CPU and GPU support. Only run trusted games."))
                        .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                    #if arch(arm64)
                    Text(model.text("The built-in runner requires Rosetta on Apple Silicon."))
                        .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                    #endif
                    HStack {
                        Image(systemName: model.canLaunch ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(model.canLaunch ? .green : muted)
                        if model.options.runner.isEmpty {
                            Text(model.text("Built-in game-run"))
                        } else {
                            Text(model.options.runner).lineLimit(1).truncationMode(.middle).help(model.options.runner)
                            Button { model.options.runner = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).help(model.text("Use built-in runner"))
                        }
                        Spacer()
                        Button(model.text("Choose…"), action: model.chooseRunner)
                    }
                }
                Section(model.text("Launch options")) {
                    if model.options.runner.isEmpty {
                        Toggle(model.text("Use MoltenVK (experimental)"), isOn: $model.options.useMoltenVK)
                    }
                    Picker(model.text("Resolution"), selection: $model.options.resolution) {
                        ForEach([1080, 1440, 2160, 4320], id: \.self) { Text("\($0.description)p").tag($0) }
                    }
                    Picker(model.text("FPS limit"), selection: $model.options.fps) {
                        Text(model.text("Unlimited")).tag(0)
                        ForEach([30, 60, 120], id: \.self) { Text(String($0)).tag($0) }
                    }
                    Picker(model.text("Rendering preset"), selection: $model.options.speed) {
                        Text(model.text("Speed")).tag(true)
                        Text(model.text("Graphics")).tag(false)
                    }
                    Toggle(model.text("Sound"), isOn: $model.options.sound)
                    Toggle(model.text("Show FPS"), isOn: $model.options.showFPS)
                }
            }.formStyle(.grouped).scrollContentBackground(.hidden)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct GameItem: View {
    @ObservedObject var model: Launcher
    let game: Game
    let list: Bool
    let selected: Bool
    @State private var hovered = false

    private var favorite: Bool { model.favorites.contains(game.id) }

    var body: some View {
        let layout = list ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 9))
        layout {
            cover
                .frame(width: list ? 52 : nil, height: list ? 52 : nil)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(game.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if game.executable == nil {
                        Text(model.text("Unavailable")).font(.caption).foregroundStyle(.orange)
                    } else {
                        Text(game.titleID.isEmpty ? (game.isArchive ? "ZAR" : "eboot.bin") : game.titleID)
                            .font(.caption).foregroundStyle(muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if list {
                    Text(game.id).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(muted)
                        .frame(maxWidth: 240, alignment: .trailing).padding(.trailing, 10)
                }
                Button { model.toggleFavorite(game) } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? .yellow : muted).frame(width: 23, height: 28)
                }.buttonStyle(.plain).help(favorite ? model.text("Remove from favorites") : model.text("Add to favorites"))
            }.padding(.horizontal, 3).padding(.bottom, list ? 0 : 4)
        }
        .padding(9)
        .background(selected ? blue.opacity(0.16) : hovered ? .white.opacity(0.09) : panel, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(selected ? blue : .clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { model.launch(game) }
        .onTapGesture { model.selection = game.id }
        .contextMenu {
            Button(model.text("Launch")) { model.launch(game) }
                .disabled(model.running != nil || model.scanning || game.executable == nil)
            Button(model.text("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([game.source]) }
            Button(favorite ? model.text("Remove from favorites") : model.text("Add to favorites")) {
                model.toggleFavorite(game)
            }
            Divider()
            Button(model.text("Remove from library")) { model.remove(game) }.disabled(model.scanning)
        }
        .help(game.title + "\n" + game.id)
    }

    private var cover: some View {
        Rectangle().fill(LinearGradient(colors: [blue.opacity(0.21), Color.indigo.opacity(0.16)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = game.artwork {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: game.isArchive ? "archivebox.fill" : "gamecontroller.fill")
                        .font(.system(size: list ? 20 : 42)).foregroundStyle(blue.opacity(0.8))
                }
            }
    }
}

// Empty library illustration drawn with native shapes so it stays sharp on Retina.
private struct LibraryArt: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [.orange.opacity(0.84), .orange.opacity(0.22)], startPoint: .topLeading, endPoint: .bottom))
                .overlay(Image(systemName: "bolt.fill").font(.system(size: 28)).foregroundStyle(.white.opacity(0.75)).offset(x: -17))
                .frame(width: 84, height: 103).rotationEffect(.degrees(-19)).offset(x: -56, y: 8)
            RoundedRectangle(cornerRadius: 16)
                .fill(LinearGradient(colors: [.indigo, .purple.opacity(0.35)], startPoint: .topTrailing, endPoint: .bottom))
                .overlay(Image(systemName: "sparkles").font(.system(size: 29)).foregroundStyle(.white.opacity(0.8)).offset(x: 17))
                .frame(width: 84, height: 103).rotationEffect(.degrees(19)).offset(x: 56, y: 8)
            RoundedRectangle(cornerRadius: 18)
                .fill(LinearGradient(colors: [Color.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.26)))
                .overlay(Image(systemName: "gamecontroller.fill").font(.system(size: 50)).foregroundStyle(.white))
                .frame(width: 106, height: 128)
                .shadow(color: .black.opacity(0.4), radius: 11, y: 6).offset(y: -5)
        }.frame(width: 240, height: 155).accessibilityHidden(true)
    }
}
