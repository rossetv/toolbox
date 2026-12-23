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

/// A second copy's whole run. It takes the open event it was launched with, which only an app that
/// finishes launching is given, passes the files to the copy already running, and quits. It runs
/// in place of the app: no window, and nothing a launch does, as both copies share folders and
/// settings.
@MainActor
final class SecondCopy: NSObject, NSApplicationDelegate {
    /// The copy already running, as far as this one uses it.
    struct Running {
        var version: String?
        /// A release from before the app opened PDFs closes its window, and quits, when sent one.
        var takesFiles: Bool
        var bringForward: @MainActor () -> Void
        /// Answers true only when a copy other than this one was given the files.
        var open: @MainActor ([URL], @escaping @MainActor (Bool) -> Void) -> Void
    }

    /// The longest a hand-over is waited for.
    private static let limit: TimeInterval = 5

    private let running: Running
    private let version: String?
    private let tell: @MainActor (String, String) -> Void
    private let quit: @MainActor () -> Void
    private let later: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private var waiting: [URL] = []
    private var passed: Set<URL> = []

    init(running: Running, version: String?,
         tell: @escaping @MainActor (String, String) -> Void = SecondCopy.alert,
         quit: @escaping @MainActor () -> Void = { exit(0) },
         later: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, block in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { block() } }
         }) {
        self.running = running
        self.version = version
        self.tell = tell
        self.quit = quit
        self.later = later
    }

    /// The copy to yield to. Not one with no Dock icon, which is a test host or a second copy on
    /// its way out; nor one still listed though its process has ended, as the old copy can be when
    /// an update starts the new one.
    static func runningCopy(among apps: [(pid: pid_t, policy: NSApplication.ActivationPolicy)],
                            me: pid_t) -> pid_t? {
        // `kill` with no signal only asks whether the process is there; below 1 it means a group.
        apps.first { $0.pid != me && $0.policy == .regular && $0.pid > 0 && kill($0.pid, 0) == 0 }?.pid
    }

    /// Does not return.
    func run() {
        NSApplication.shared.delegate = self
        // `delegate` is weak.
        withExtendedLifetime(self) { NSApplication.shared.run() }
        exit(0)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        waiting += urls
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First, while this copy is still the active one and may hand that on.
        running.bringForward()
        handOver()
    }

    private func handOver() {
        let files = waiting.filter { passed.insert($0).inserted }
        waiting = []
        guard !files.isEmpty else { return finish(lost: 0) }
        guard running.takesFiles else { return finish(lost: files.count) }
        var answered = false
        let answer: @MainActor (Bool) -> Void = { delivered in
            guard !answered else { return }
            answered = true
            // More may have been opened while these were on their way.
            if delivered { self.handOver() } else { self.finish(lost: files.count) }
        }
        later(Self.limit) { answer(false) }
        running.open(files, answer)
    }

    private func finish(lost: Int) {
        var notice = ToolboxApp.alreadyRunningNotice(running: running.version, opening: version)
        if lost > 0 {
            let (files, them) = lost == 1 ? ("Your PDF was", "it") : ("Your PDFs were", "them")
            notice = (notice?.title ?? "Toolbox is already running",
                      "\(files) not passed to it. \(notice?.detail ?? "Add \(them) in the Toolbox window.")")
        }
        if let notice {
            tell(notice.title, notice.detail)
            running.bringForward()
        }
        quit()
    }

    /// Hands `files` to the copy at `app`, and answers whether a copy other than this one got them.
    static func send(_ files: [URL], to app: URL?, answer: @escaping @MainActor (Bool) -> Void) {
        guard let app else { return answer(false) }
        // Should the running copy just have quit, this starts another, which must not yield to
        // this one.
        NSApp.setActivationPolicy(.accessory)
        let configuration = NSWorkspace.OpenConfiguration()
        // Otherwise any running app with this bundle id may be given them, this one included.
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        let me = ProcessInfo.processInfo.processIdentifier
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: configuration) { opened, error in
            let delivered = error == nil && opened != nil && opened?.processIdentifier != me
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(delivered) } }
        }
    }

    private static func alert(title: String, detail: String) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
