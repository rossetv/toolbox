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
        /// Returns false, and never answers, when it sent nothing. Otherwise answers true only when a
        /// copy other than this one was given the files.
        var open: @MainActor ([URL], @escaping @MainActor (Bool) -> Void) -> Bool
    }

    /// The longest a hand-over is waited for.
    private static let limit: TimeInterval = 5

    private let running: Running
    private let version: String?
    private let tell: @MainActor (String, String) -> Void
    private let quit: @MainActor () -> Void
    private let later: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let leaveDock: @MainActor () -> Void
    private var waiting: [URL] = []
    private var sent: Set<URL> = []
    private var hasTold = false

    init(running: Running, version: String?,
         leaveDock: @escaping @MainActor () -> Void = { NSApp.setActivationPolicy(.accessory) },
         tell: @escaping @MainActor (String, String) -> Void = SecondCopy.alert,
         quit: @escaping @MainActor () -> Void = { exit(0) },
         later: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, block in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { block() } }
         }) {
        self.running = running
        self.version = version
        self.leaveDock = leaveDock
        self.tell = tell
        self.quit = quit
        self.later = later
    }

    /// The copy to yield to: the earliest launched, so no two later ones pick each other. Not one
    /// with no Dock icon, which is a test host or a second copy on its way out; nor one still listed
    /// though its process has ended, as the old copy can be when an update starts the new one.
    static func runningCopy(among apps: [(pid: pid_t, policy: NSApplication.ActivationPolicy)],
                            me: pid_t,
                            launched: (pid_t) -> Date? = { NSRunningApplication(processIdentifier: $0)?.launchDate }
    ) -> pid_t? {
        // `kill` with no signal only asks whether the process is there; below 1 it means a group.
        apps.filter { $0.pid != me && $0.policy == .regular && $0.pid > 0 && kill($0.pid, 0) == 0 }
            .min { launched($0.pid) ?? .distantFuture < launched($1.pid) ?? .distantFuture }?.pid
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
        // No other copy may yield to this one, which is on its way out.
        leaveDock()
        handOver()
    }

    private func handOver() {
        let files = waiting.filter { sent.insert($0).inserted }
        waiting = []
        guard !files.isEmpty else { return finish(mayBeMissing: false) }
        var answered = false
        let answer: @MainActor (Bool) -> Void = { delivered in
            guard !answered else { return }
            answered = true
            // More may have been opened while these were on their way.
            if delivered { self.handOver() } else { self.finish(mayBeMissing: true) }
        }
        guard running.takesFiles, running.open(files, answer) else {
            // Only files that were never sent are forgotten: macOS may give a sent one back to this
            // copy, which would then tell of it for ever, or deliver it late, and then twice.
            sent.subtract(files)
            return finish(mayBeMissing: true)
        }
        later(Self.limit) { answer(false) }
    }

    private func finish(mayBeMissing: Bool) {
        let otherVersion = ToolboxApp.alreadyRunningNotice(running: running.version, opening: version)
        var notice = hasTold ? nil : otherVersion
        if mayBeMissing {
            // True whether the running copy is still there or not, and whether or not the files arrive late.
            var advice = "Open Toolbox"
            if otherVersion != nil, let old = running.version, let new = version {
                advice = "Quit Toolbox \(old) if it is still open. Then open version \(new)"
            }
            notice = ("A PDF may be missing from Toolbox", "\(advice) and add any PDF that isn't in its list.")
        }
        if let notice {
            hasTold = true
            tell(notice.title, notice.detail)
            running.bringForward()
        }
        // The notice runs the event loop, so more may have been opened under it.
        if waiting.isEmpty { quit() } else { handOver() }
    }

    /// Hands `files` to the copy at `app`, and answers whether a copy other than this one got them.
    /// Returns false when it sent nothing.
    static func send(_ files: [URL], to app: URL?, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { runningCopy(among: [($0.processIdentifier, $0.activationPolicy)], me: me) != nil }
        guard let app, canSend(to: app, from: Bundle.main.bundleURL, running: others.compactMap(\.bundleURL))
        else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        // Otherwise any running app with this bundle id may be given them, this one included.
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: configuration) { opened, error in
            let delivered = error == nil && opened != nil && opened?.processIdentifier != me
            DispatchQueue.main.async { MainActor.assumeIsolated { answer(delivered) } }
        }
        return true
    }

    /// Not to the app this copy runs from, as macOS may give the files straight back; nor to one that
    /// has quit, which would start it again.
    static func canSend(to app: URL, from own: URL, running: [URL]) -> Bool {
        let path = app.resolvingSymlinksInPath().path
        return path != own.resolvingSymlinksInPath().path
            && running.contains { $0.resolvingSymlinksInPath().path == path }
    }

    private static func alert(title: String, detail: String) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        // Asking for the front may be refused, and with no Dock icon a hidden notice cannot be found.
        alert.window.level = .floating
        alert.window.orderFrontRegardless()
        alert.runModal()
    }
}
