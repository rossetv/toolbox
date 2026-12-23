// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import Combine
import SwiftUI

/// What the File menu can do right now.
struct FileMenu: Equatable {
    var canAdd = false
    var canStart = false
    var canCancel = false
    var canClear = false
    var canShowRecentBatches = false
    var canChangeQuality = false
    var canShowAbout = false
    var canClose = false

    init() {}

    @MainActor
    init(model: QueueViewModel, sheetOpen: Bool, isMinimised: Bool = false) {
        let isRedoing = model.isRebuildingVersion || model.isPuttingKeptVersionsBack
        canAdd = !sheetOpen
        canStart = !sheetOpen && model.canStart
        canCancel = !sheetOpen && (model.isRunning || isRedoing)
        canClear = !sheetOpen && model.canClearList
        canShowRecentBatches = !sheetOpen
        canChangeQuality = !sheetOpen && !model.isRunning && !isRedoing
            && model.settled.offersChangeQuality
        canShowAbout = !sheetOpen
        canClose = !isMinimised
    }
}

/// What the menus act on. Not focused values: those vanish while the window is minimised, and
/// would grey out every item with them.
@MainActor
final class AppMenu: ObservableObject {
    static let shared = AppMenu()

    /// Published only when an item really changes, so progress does not rebuild the menu bar.
    @Published private(set) var file = FileMenu()
    @Published private(set) var updateChecker: UpdateChecker?
    @Published private(set) var sheetOpen = false

    private let openedFiles: OpenedFiles
    private weak var model: QueueViewModel?
    private var changes: AnyCancellable?
    private var closeSheet: () -> Void = {}
    private var openRecentBatches: () -> Void = {}
    private var openChangeQuality: () -> Void = {}

    init(openedFiles: OpenedFiles = .shared) { self.openedFiles = openedFiles }

    func connect(_ model: QueueViewModel, _ updateChecker: UpdateChecker) {
        self.model = model
        self.updateChecker = updateChecker
        let windows = NotificationCenter.default
        changes = model.objectWillChange
            .merge(with: windows.publisher(for: NSWindow.didMiniaturizeNotification).map { _ in },
                   windows.publisher(for: NSWindow.didDeminiaturizeNotification).map { _ in })
            // The model announces a change before it makes it.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refresh() }
        refresh()
    }

    /// Told by the queue screen, which alone knows its sheets.
    func follow(sheetOpen: Bool, closeSheet: @escaping () -> Void, showRecentBatches: @escaping () -> Void,
                changeQuality: @escaping () -> Void) {
        self.sheetOpen = sheetOpen
        self.closeSheet = closeSheet
        openRecentBatches = showRecentBatches
        openChangeQuality = changeQuality
        // Files opened from Finder wait for the same sheets.
        openedFiles.sheetOpen = sheetOpen
        refresh()
    }

    private func current() -> FileMenu {
        guard let model else { return FileMenu() }
        return FileMenu(model: model, sheetOpen: sheetOpen,
                        isMinimised: NSApp.windows.contains(where: \.isMiniaturized))
    }

    private func refresh() {
        let now = current()
        if now != file { file = now }
    }

    /// An alert hangs from its window as a sheet, which `NSApp.modalWindow` does not see.
    private var isAlertUp: Bool { NSApp.windows.contains { $0.attachedSheet != nil } }

    /// Asks again whether the item applies, and refuses under a file panel or an alert, which a
    /// shortcut would otherwise reach past.
    private func run(_ item: KeyPath<FileMenu, Bool>, _ action: (QueueViewModel) -> Void) {
        guard let model, NSApp.modalWindow == nil, !isAlertUp, current()[keyPath: item] else { return }
        action(model)
    }

    func showAbout(_ show: () -> Void) {
        guard NSApp.modalWindow == nil, !isAlertUp else { return }
        WindowSetup.bringBack()
        show()
    }

    func addFiles() {
        run(\.canAdd) {
            WindowSetup.bringBack()
            $0.add(FilePicker.choosePDFs())
        }
    }

    func start() { run(\.canStart) { $0.compress() } }
    func cancel() { run(\.canCancel) { $0.cancel() } }
    func clearList() { run(\.canClear) { $0.clearList() } }

    func showRecentBatches() {
        run(\.canShowRecentBatches) { _ in
            WindowSetup.bringBack()
            openRecentBatches()
        }
    }

    func changeQuality() {
        run(\.canChangeQuality) { _ in
            WindowSetup.bringBack()
            openChangeQuality()
        }
    }

    /// The sheet in front closes first: closing the only window quits the app and loses the list.
    func close(window: NSWindow? = NSApp.keyWindow) {
        // An alert is answered first: closing what is under it would take its question along.
        guard !isAlertUp else { return }
        if sheetOpen, NSApp.modalWindow == nil {
            closeSheet()
        } else {
            window?.performClose(nil)
        }
    }
}

struct ToolboxCommands: Commands {
    static let helpURL = URL(string: "https://github.com/rossetv/toolbox#readme")!

    @Binding var showAbout: Bool
    @ObservedObject var menu = AppMenu.shared

    var body: some Commands {
        // Replaces the standard About item rather than adding beside it: AppKit's own
        // "About Toolbox" opens a separate, unstyled panel, so leaving it in place would
        // give the app two different About surfaces.
        CommandGroup(replacing: .appInfo) {
            Button("About Toolbox") {
                menu.showAbout { showAbout = true }
            }
            .disabled(!menu.file.canShowAbout)
            Button("Check for Updates…") {
                if let updateChecker = menu.updateChecker { Self.checkForUpdates(updateChecker) }
            }
            .disabled(menu.updateChecker == nil)
        }
        CommandGroup(replacing: .newItem) {
            item("Add Files…", "o", enabled: menu.file.canAdd, action: menu.addFiles)
            Divider()
            item("Start", .return, enabled: menu.file.canStart, action: menu.start)
            item("Cancel", ".", enabled: menu.file.canCancel, action: menu.cancel)
            item("Clear List", "k", modifiers: [.command, .shift], enabled: menu.file.canClear,
                 action: menu.clearList)
            Button("Change Quality\u{2026}") { menu.changeQuality() }
                .disabled(!menu.file.canChangeQuality)
            Divider()
            item("Recent Batches", "y", enabled: menu.file.canShowRecentBatches,
                 action: menu.showRecentBatches)
        }
        // Replaces the group SwiftUI puts its own Close in, so there is never a second one.
        CommandGroup(replacing: .saveItem) {
            item("Close", "w", enabled: menu.file.canClose) { menu.close() }
        }
        CommandGroup(replacing: .help) {
            Button("Toolbox Help") { NSWorkspace.shared.open(Self.helpURL) }
        }
    }

    private func item(_ title: String, _ key: KeyEquivalent, modifiers: EventModifiers = .command,
                      enabled: Bool, action: @escaping @MainActor () -> Void) -> some View {
        Button(title) { action() }
            .keyboardShortcut(key, modifiers: modifiers)
            .disabled(!enabled)
    }

    @MainActor
    @discardableResult
    static func checkForUpdates(_ checker: UpdateChecker) -> Task<Void, Never> {
        Task { @MainActor in
            let outcome = await checker.checkNow()
            guard outcome != .available else {
                WindowSetup.bringBack()   // the banner in it is the answer
                NotificationCenter.default.post(name: UpdateBannerView.askedFor, object: nil)
                return
            }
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
