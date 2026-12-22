// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit

/// Stands between a quit or a window close and work that is still going on: files in the queue,
/// or an update being swapped in. With nothing running both stay silent.
@MainActor
final class QuitGuard {
    static let shared = QuitGuard()

    /// Set by `watch`; replaceable so the rules can be tested without a queue or an alert.
    var filesInProgress: () -> Int = { 0 }
    var stopWork: () -> Void = {}
    var updatePhase: () -> SelfUpdater.Phase = { .idle }
    var confirmStop: (String) -> Bool = QuitGuard.ask
    var finishQuit: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// The longest a quit waits for the work to wind down, so it can never hang.
    var limit: TimeInterval = 8

    private var isHandlingQuit = false

    private var isSwapping: Bool { updatePhase() == .installing }

    var isBusy: Bool { isSwapping || filesInProgress() > 0 }

    func watch(_ updater: SelfUpdater) {
        updatePhase = { [weak updater] in updater?.phase ?? .idle }
        updater.quitIsWaiting = { [weak self] in self?.isHandlingQuit ?? false }
    }

    func watch(_ model: QueueViewModel) {
        filesInProgress = { [weak model] in
            guard let model else { return 0 }
            // A run is work even in the instant between its last row and its history record.
            return model.isRunning ? max(1, model.runIDs.count - model.runFinishedCount)
                                   : model.switchesInFlight.count
        }
        stopWork = { [weak model] in model?.cancel() }
    }

    static func question(files: Int) -> String {
        "Stop working on \(files) \(files == 1 ? "file" : "files")?"
    }

    func shouldTerminate() -> NSApplication.TerminateReply {
        guard !isHandlingQuit else { return .terminateCancel }
        guard isBusy else { return .terminateNow }
        isHandlingQuit = true
        // Ending the process part-way through the swap can leave no app in place, so there is
        // nothing to ask and no time limit.
        if isSwapping {
            replyWhenIdle(deadline: .distantFuture) { [weak self] in
                // Stay open after a failed restore: the window says where the old app went.
                if case .restoreFailed = self?.updatePhase() { return false }
                return true
            }
            return .terminateLater
        }
        guard confirmStop(Self.question(files: filesInProgress())) else {
            isHandlingQuit = false
            return .terminateCancel
        }
        stopWork()
        replyWhenIdle(deadline: Date(timeIntervalSinceNow: limit))
        return .terminateLater
    }

    /// The finished files reach history as the run ends, so the quit waits for that. A run-loop
    /// timer, not a task: it still fires if the quit was asked for from the main queue, which
    /// cannot drain while AppKit waits for the reply.
    private func replyWhenIdle(deadline: Date,
                               mayQuit: @escaping @MainActor () -> Bool = { true }) {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, !self.isBusy || Date() >= deadline else { return }
                timer.invalidate()
                self.isHandlingQuit = false
                self.finishQuit(mayQuit())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func ask(_ question: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "Files already finished are kept. The rest are left as they were."
        alert.addButton(withTitle: "Keep Working")   // first, so it answers Return
        alert.addButton(withTitle: "Stop and Quit")
        return alert.runModal() == .alertSecondButtonReturn
    }
}

/// Asks before the window closes, not after: closing the only window quits the app, and by then
/// there is nothing left to keep working in. Sits in front of SwiftUI's own window delegate and
/// passes everything else through to it.
final class CloseGuard: NSObject, NSWindowDelegate {
    private static var associationKey: UInt8 = 0

    // Strong: AppKit registers this guard for the notifications it forwards, so the target
    // must not vanish while the window still posts them.
    private let original: NSWindowDelegate?
    private let mayClose: @MainActor () -> Bool

    init(original: NSWindowDelegate?, mayClose: @escaping @MainActor () -> Bool) {
        self.original = original
        self.mayClose = mayClose
    }

    @MainActor
    static func install(on window: NSWindow) {
        guard !(window is NSPanel), window.canBecomeMain, !(window.delegate is CloseGuard) else { return }
        let guardian = CloseGuard(original: window.delegate) {
            guard QuitGuard.shared.isBusy else { return true }
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
            return false
        }
        // `delegate` is weak, so the window has to hold on to the guard itself.
        objc_setAssociatedObject(window, &associationKey, guardian, .OBJC_ASSOCIATION_RETAIN)
        window.delegate = guardian
    }

    @MainActor
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        mayClose() && (original?.windowShouldClose?(sender) ?? true)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { original }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var windowObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated {
                if let window = note.object as? NSWindow { CloseGuard.install(on: window) }
            }
        }
        NSApp.windows.forEach(CloseGuard.install)
        takeOverOpenEvents()
        LaunchSweep.run()
    }

    /// The files the app was launched with. Later ones come to `openFiles`.
    func application(_ application: NSApplication, open urls: [URL]) {
        OpenedFiles.shared.open(urls)
    }

    /// SwiftUI answers an open event in a running app by closing its one `Window`, which quits the
    /// app. So from launch on, the event never reaches SwiftUI.
    private func takeOverOpenEvents() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(openFiles(_:reply:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEOpenDocuments))
    }

    @MainActor @objc private func openFiles(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let files = event.paramDescriptor(forKeyword: keyDirectObject)?
            .coerce(toDescriptorType: typeAEList) else { return }
        // Apple event lists count from one.
        OpenedFiles.shared.open((0..<files.numberOfItems).compactMap { files.atIndex($0 + 1)?.fileURLValue })
        WindowSetup.bringBack()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        QuitGuard.shared.shouldTerminate()
    }

    /// Closes R15's lifecycle at the other end from `RunnerUpStore.sweepStale()` (launch): empties
    /// the runner-up cache on quit, without depending on which view-models are still alive.
    func applicationWillTerminate(_ notification: Notification) {
        RunnerUpStore.removeAllOnDisk()
    }
}
