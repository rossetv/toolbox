// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit

/// Files handed to the app from outside the window (Open With, the Dock icon). They arrive before
/// there is a queue at launch, so they wait here; after that they join the list as a drop would,
/// except that one arriving under a sheet or a file panel is held rather than refused.
@MainActor
final class OpenedFiles {
    static let shared = OpenedFiles()

    private var waiting: [URL] = []
    private var add: (([URL]) -> Void)?
    private let isModal: () -> Bool
    /// Runs its block once the app is back in the default run-loop mode, which a modal panel is not.
    private let later: (@escaping @MainActor () -> Void) -> Void

    var sheetOpen = false {
        didSet {
            // Deferred: this is set while SwiftUI is updating the window, when the queue must not change.
            if oldValue, !sheetOpen, !waiting.isEmpty { later { [weak self] in self?.deliver() } }
        }
    }

    init(isModal: @escaping () -> Bool = { NSApp.modalWindow != nil },
         later: @escaping (@escaping @MainActor () -> Void) -> Void = { block in
             RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { block() } }
         }) {
        self.isModal = isModal
        self.later = later
    }

    func connect(_ add: @escaping ([URL]) -> Void) {
        self.add = add
        deliver()
    }

    func open(_ urls: [URL]) {
        waiting += urls
        deliver()
    }

    private func deliver() {
        guard let add, !sheetOpen, !waiting.isEmpty else { return }
        guard !isModal() else {
            later { [weak self] in self?.deliver() }
            return
        }
        let urls = waiting
        waiting = []
        add(urls)
    }
}
