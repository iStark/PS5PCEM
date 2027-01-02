// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Artur Strazewicz

import SwiftUI

// The window owns the bar across library, search and keyboard focus changes.
struct LauncherTouchBar: NSViewRepresentable {
    @ObservedObject var model: Launcher

    func makeNSView(context: Context) -> Attachment { Attachment(frame: .zero) }

    func updateNSView(_ view: Attachment, context: Context) {
        view.update(model)
    }

    final class Attachment: NSView {
        private weak var model: Launcher?
        private let bar = NSTouchBar()
        private var previousBar: NSTouchBar?
        private lazy var add = NSButtonTouchBarItem(identifier: .init("com.ps5pcem.add"),
                                                    title: "", target: self, action: #selector(addGame))
        private lazy var play = NSButtonTouchBarItem(identifier: .init("com.ps5pcem.launch"),
                                                     title: "", target: self, action: #selector(launch))

        override init(frame: NSRect) {
            super.init(frame: frame)
            let logo = NSCustomTouchBarItem(identifier: .init("com.ps5pcem.logo"))
            let image = NSApp.applicationIconImage.copy() as! NSImage
            image.size = NSSize(width: 26, height: 26)
            let icon = NSImageView(image: image)
            icon.imageScaling = .scaleProportionallyDown
            icon.setAccessibilityLabel("PS5PCEM")
            logo.view = icon
            play.bezelColor = .systemBlue
            bar.templateItems = [logo, add, play]
            bar.defaultItemIdentifiers = [logo.identifier, add.identifier, play.identifier]
        }

        required init?(coder: NSCoder) { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if let window, window.touchBar === bar { window.touchBar = previousBar }
            previousBar = newWindow?.touchBar
            newWindow?.touchBar = bar
            super.viewWillMove(toWindow: newWindow)
        }

        func update(_ model: Launcher) {
            self.model = model
            configure(add, title: model.text("Add game…"), symbol: "plus", enabled: model.canAddGames)
            configure(play, title: model.text("Launch"), symbol: "play.fill", enabled: model.canLaunchSelection)
        }

        private func configure(_ item: NSButtonTouchBarItem, title: String, symbol: String, enabled: Bool) {
            if item.title != title {
                item.title = title
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            }
            if item.isEnabled != enabled { item.isEnabled = enabled }
        }

        @objc private func addGame() { model?.chooseGames() }
        @objc private func launch() { model?.launchSelection() }
    }
}
