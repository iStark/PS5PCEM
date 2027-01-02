// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import SwiftUI

@main
struct LauncherApp: App {
    @StateObject private var model = Launcher()

    var body: some Scene {
        Window("PS5PCEM", id: "library") {
            LauncherView(model: model)
                .onDisappear { model.stop() }
        }
        .defaultSize(width: 1060, height: 680)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(model.text("Add game…"), action: model.chooseGames).keyboardShortcut("o")
                    .disabled(model.scanning || model.extracting)
                Button(model.text("Extract archive…"), action: model.chooseArchive).keyboardShortcut("e")
                    .disabled(model.scanning || model.running != nil)
                Button(model.text("Refresh library"), action: model.reload).keyboardShortcut("r")
                    .disabled(model.scanning || model.extracting)
            }
            CommandGroup(replacing: .appSettings) {
                Button(model.text("Settings…")) { model.section = .settings }.keyboardShortcut(",")
            }
        }
    }
}
