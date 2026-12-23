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
    var shutDownWork: () -> Void = {}
    var isSwapping: () -> Bool = { false }
    var updatePhase: () -> SelfUpdater.Phase = { .idle }
    var keptWorking: () -> Void = {}
    /// A question asked from the background, or while hidden, would hold up a log out unseen.
    var comeForward: () -> Void = {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    var confirmStop: (String) -> Bool = QuitGuard.ask
    var finishQuit: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// The longest a quit waits for the work to wind down, so it can never hang.
    var limit: TimeInterval = 8

    private var isHandlingQuit = false

    var isBusy: Bool { isSwapping() || filesInProgress() > 0 }

    func watch(_ updater: SelfUpdater) {
        isSwapping = { [weak updater] in updater?.isSwapping ?? false }
        updatePhase = { [weak updater] in updater?.phase ?? .idle }
        updater.quitIsWaiting = { [weak self] in self?.isHandlingQuit ?? false }
        keptWorking = { [weak updater] in updater?.quitCalledOff() }
    }

    func watch(_ model: QueueViewModel) {
        filesInProgress = { [weak model] in
            guard let model else { return 0 }
            // A run is work even in the instant between its last row and its history record. While
            // kept versions are put back there is none yet, and the files it is to make count too.
            return model.isRunning ? max(1, model.runIDs.count - model.runFinishedCount)
                                   : model.switchesInFlight.union(model.waitingToBeRemade).count
        }
        stopWork = { [weak model] in model?.cancel() }
        shutDownWork = { [weak model] in model?.shutDown() }
    }

    /// The quit is going ahead, busy or not: whatever is still on its way is stopped, and what it
    /// had on disk is removed.
    func leaveNothing() {
        shutDownWork()
        WorkFiles.shared.removeAll()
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
        if isSwapping() {
            reply(when: { [weak self] in self?.isSwapping() != true }) { [weak self] in
                // Stay open after a failed restore: the window says where the old app went.
                if case .restoreFailed = self?.updatePhase() { return false }
                return true
            }
            return .terminateLater
        }
        comeForward()
        guard confirmStop(Self.question(files: filesInProgress())) else {
            isHandlingQuit = false
            keptWorking()
            return .terminateCancel
        }
        stopWork()
        let deadline = Date(timeIntervalSinceNow: limit)
        reply(when: { [weak self] in self?.isBusy != true || Date() >= deadline })
        return .terminateLater
    }

    /// The finished files reach history as the run ends, so the quit waits for that. A run-loop
    /// timer, not a task: it still fires if the quit was asked for from the main queue, which
    /// cannot drain while AppKit waits for the reply.
    private func reply(when isOver: @escaping @MainActor () -> Bool,
                       mayQuit: @escaping @MainActor () -> Bool = { true }) {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, isOver() else { return }
                timer.invalidate()
                let quits = mayQuit()
                // Held on a yes: the process is going, and nothing may reopen it on the way out.
                self.isHandlingQuit = quits
                self.finishQuit(quits)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func ask(_ question: String) -> Bool {
        // macOS may refuse to bring a background app forward, so the Dock icon asks as well.
        let attention = NSApp.isActive ? nil : NSApp.requestUserAttention(.criticalRequest)
        defer { if let attention { NSApp.cancelUserAttentionRequest(attention) } }
        return alert(question).runModal() == .alertSecondButtonReturn
    }

    static func alert(_ question: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "Files already finished are kept. The rest are left as they were."
        let keepWorking = alert.addButton(withTitle: "Keep Working")   // first, so it answers Return
        alert.addButton(withTitle: "Stop and Quit")
        alert.window.contentView?.addSubview(EscapeKey(pressing: keepWorking))
        return alert
    }
}

/// Lets Escape and ⌘. press a button that already answers Return: a button has room for one key.
private final class EscapeKey: NSView {
    private weak var button: NSButton?

    init(pressing button: NSButton) {
        self.button = button
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers
        guard (key == "\u{1b}" && modifiers.isEmpty) || (key == "." && modifiers == .command) else {
            return super.performKeyEquivalent(with: event)
        }
        button?.performClick(nil)
        return true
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
    var launch = LaunchSweep.Launch()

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
        LaunchSweep.run(launch)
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

    /// Closes R15's lifecycle at the other end from `RunnerUpStore.sweepStale()` (launch): removes
    /// this copy's runner-up cache on quit, without depending on which view-models are still alive.
    func applicationWillTerminate(_ notification: Notification) {
        QuitGuard.shared.leaveNothing()
        WorkFiles.delete(RunnerUpStore.ownRoot)
    }
}
