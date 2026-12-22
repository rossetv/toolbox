// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// What the File menu can do right now, published by the queue screen, which alone knows whether a
/// sheet is covering it.
@MainActor
struct FileMenu {
    let model: QueueViewModel
    let showRecentBatches: () -> Void
    let canAdd: Bool
    let canStart: Bool
    let canCancel: Bool
    let canClear: Bool
    let canShowRecentBatches: Bool

    init(model: QueueViewModel, sheetOpen: Bool, openedFiles: OpenedFiles = .shared,
         showRecentBatches: @escaping () -> Void) {
        self.model = model
        self.showRecentBatches = showRecentBatches
        canAdd = !sheetOpen
        canStart = !sheetOpen && model.canStart
        canCancel = model.isRunning
        canClear = !sheetOpen && model.canClearFinished
        canShowRecentBatches = !sheetOpen
        // Files opened from Finder follow the same rule, and only the view knows about its sheets.
        openedFiles.sheetOpen = sheetOpen
    }
}

private struct FileMenuKey: FocusedValueKey { typealias Value = FileMenu }
private struct UpdateCheckerKey: FocusedValueKey { typealias Value = UpdateChecker }

extension FocusedValues {
    var fileMenu: FileMenu? {
        get { self[FileMenuKey.self] }
        set { self[FileMenuKey.self] = newValue }
    }
    var updateChecker: UpdateChecker? {
        get { self[UpdateCheckerKey.self] }
        set { self[UpdateCheckerKey.self] = newValue }
    }
}

struct ToolboxCommands: Commands {
    static let helpURL = URL(string: "https://github.com/rossetv/toolbox#readme")!

    @Binding var showAbout: Bool
    @FocusedValue(\.fileMenu) private var file
    @FocusedValue(\.updateChecker) private var updateChecker

    var body: some Commands {
        // Replaces the standard About item rather than adding beside it: AppKit's own
        // "About Toolbox" opens a separate, unstyled panel, so leaving it in place would
        // give the app two different About surfaces.
        CommandGroup(replacing: .appInfo) {
            Button("About Toolbox") { showAbout = true }
            Button("Check for Updates…") {
                if let updateChecker { Self.checkForUpdates(updateChecker) }
            }
            .disabled(updateChecker == nil)
        }
        CommandGroup(replacing: .newItem) {
            item("Add Files…", "o", enabled: file?.canAdd) { $0.model.add(FilePicker.choosePDFs()) }
            Divider()
            item("Start", .return, enabled: file?.canStart) { $0.model.compress() }
            item("Cancel", ".", enabled: file?.canCancel) { $0.model.cancel() }
            item("Clear List", "k", modifiers: [.command, .shift], enabled: file?.canClear) {
                $0.model.clearFinished()
            }
            Divider()
            item("Recent Batches", "y", enabled: file?.canShowRecentBatches) { $0.showRecentBatches() }
        }
        // Replaces the group SwiftUI puts its own Close in, so there is never a second one.
        CommandGroup(replacing: .saveItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w")
                .disabled(file == nil)
        }
        CommandGroup(replacing: .help) {
            Button("Toolbox Help") { NSWorkspace.shared.open(Self.helpURL) }
        }
    }

    private func item(_ title: String, _ key: KeyEquivalent, modifiers: EventModifiers = .command,
                      enabled: Bool?, action: @escaping @MainActor (FileMenu) -> Void) -> some View {
        Button(title) {
            // A shortcut must not reach the queue from under a file panel.
            if let file, NSApp.modalWindow == nil { action(file) }
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(enabled != true)
    }

    @MainActor
    private static func checkForUpdates(_ checker: UpdateChecker) {
        Task { @MainActor in
            let outcome = await checker.checkNow()
            guard outcome != .available else { return }   // the banner is the answer
            // Not from inside this task: a modal alert there would stall the main queue.
            RunLoop.main.perform {
                MainActor.assumeIsolated {
                    let alert = NSAlert()
                    if outcome == .upToDate {
                        alert.messageText = "You have the latest version"
                    } else {
                        alert.messageText = "Couldn't check for updates"
                        alert.informativeText = "Check your internet connection and try again."
                    }
                    alert.runModal()
                }
            }
        }
    }
}
