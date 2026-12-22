// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import Foundation

/// Joins the long-lived objects to each other and to the quit guard, the menus and opened files.
@MainActor
enum AppWiring {
    /// The links last as long as the returned set is kept.
    static func connect(model: QueueViewModel, updater: SelfUpdater, updateChecker: UpdateChecker,
                        quitGuard: QuitGuard = .shared, openedFiles: OpenedFiles = .shared,
                        menu: AppMenu = .shared) -> Set<AnyCancellable> {
        quitGuard.watch(model)
        quitGuard.watch(updater)
        menu.connect(model, updateChecker)
        openedFiles.connect { [weak model] in model?.add($0) }
        return [
            // The model asks the updater whether Start is blocked but does not observe it, so
            // whatever shows Start has to be told when the answer changes.
            updater.$phase.map(\.isActiveUpdate).removeDuplicates().dropFirst()
                .sink { [weak model] _ in model?.objectWillChange.send() },
            // On the next turn: the model announces a change before it makes it.
            model.objectWillChange.receive(on: DispatchQueue.main)
                .sink { [weak model, weak updater] in
                    if model?.isBusyForUpdate == false { updater?.workFinished() }
                },
            updateChecker.$available.removeDuplicates().dropFirst()
                .sink { [weak updater] _ in updater?.releaseChanged() },
        ]
    }
}

extension QueueViewModel {
    /// A run, or a version being rebuilt: both need the bundled `gs` the swap would replace.
    var isBusyForUpdate: Bool { isRunning || !switchesInFlight.isEmpty }
}
