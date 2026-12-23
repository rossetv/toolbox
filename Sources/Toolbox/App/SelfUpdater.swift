// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import CryptoKit
import Foundation

/// The self-update: download the release DMG, verify it, and swap the running app for it
/// (spec §6.10). Every integrity step mirrors `scripts/install.sh` — this is the same install,
/// performed in-app.
///
/// **Trust model, stated plainly**: the app is self-signed, so its signature proves no identity;
/// it is checked only to refuse a copy that is damaged or was changed after signing, before the
/// installed app is touched. The whole anchor is HTTPS to GitHub — `UpdateChecker.parseRelease` pins the asset
/// URL to `https` + `github.com`, every redirect hop is forced HTTPS here, and the release's
/// published `.sha256` is checked before the download is used for anything. A compromised
/// GitHub account or release channel means arbitrary code execution; that is accepted and
/// recorded (DECISIONS.md), and revisited when signing lands.
///
/// The redirected HOST is deliberately unconstrained: GitHub serves release assets from
/// `release-assets.githubusercontent.com` today and has changed that host before, so a hop
/// allow-list would break every real download while passing every fixture test.
///
/// Two steps, each asked for by the person: `update(release:)` downloads and checks, then stops
/// at `.readyToRestart`; only `restartToUpdate()` swaps the app and relaunches.
///
/// Every failure leg ends with a working install on disk — at the install path, or (last
/// resort, when even the restore fails) at the path named in `.restoreFailed`.
@MainActor
final class SelfUpdater: NSObject, ObservableObject, URLSessionTaskDelegate {

    enum Phase: Equatable {
        case idle
        /// A batch is running: the swap would pull the bundled `gs` out from under it.
        case blockedByRun
        /// Fraction of the DMG downloaded (0…1), driving the banner's progress bar. Real,
        /// never fabricated (v1 §8): computed from bytes received against the response's
        /// Content-Length, published at most every whole percent. Stays 0 for the whole
        /// download when the server declares no length — the banner then shows the stage
        /// label alone, with no bar, rather than a dead empty track.
        case downloading(Double)
        case verifying
        /// Downloaded and checked; nothing has been changed yet.
        case readyToRestart
        case installing
        /// This install cannot be replaced in place. The banner explains and offers the
        /// release page.
        case degradedToReleasePage(reason: String)
        /// The installed app is unchanged. `canRetry` is false where the same release would
        /// only fail the same way again, and `offersDownload` where the release page's
        /// download would be no better.
        case failed(message: String, canRetry: Bool, offersDownload: Bool = true)
        /// The swap failed AND the restore failed: the previous version is at `savedCopy`.
        /// Final for this run — a second try could only lose track of it.
        case restoreFailed(message: String, savedCopy: URL)
        case relaunching
        /// The new version is in place, but the quit that would start it was refused.
        case installed

        /// Whether the update is busy — the OTHER direction of spec §6.10's mutual exclusion
        /// (the queue's `canStart`'s `isUpdating` term). Every other phase rests, and a batch may
        /// safely start into it.
        var isActiveUpdate: Bool {
            switch self {
            case .downloading, .verifying, .installing, .relaunching: return true
            case .idle, .blockedByRun, .readyToRestart, .degradedToReleasePage, .failed,
                 .restoreFailed, .installed: return false
            }
        }
    }

    /// A failure of the on-disk half of the update, raised off the main actor and mapped to a
    /// `Phase` by the updater.
    enum InstallFailure: Error, Equatable {
        case degrade(reason: String)
        case failed(message: String, canRetry: Bool, offersDownload: Bool = true)
        case restoreFailed(message: String, savedCopy: URL)
    }

    /// A checked download waiting for `restartToUpdate()`.
    private struct Prepared {
        let workdir: URL
        let dmg: URL
        let version: String
        let checksum: String
    }

    private nonisolated static let mismatchMessage = "The download was damaged or changed, so "
        + "Toolbox didn't install it. Download it from the release page instead."
    private nonisolated static let brokenReleaseMessage = "This release wasn't built properly, so "
        + "Toolbox didn't install it. The version you have is unchanged. Check again later."
    private nonisolated static let savedCopyKey = "updateSavedCopyPath"

    @Published private(set) var phase: Phase = .idle
    /// The release the current phase is about, which a later check may have moved past.
    @Published private(set) var version: String?

    private let isBusy: () -> Bool
    private let sessionConfiguration: URLSessionConfiguration
    private let bundleURL: URL
    private let allowedApplicationsRoots: [URL]
    private let relaunch: Relaunch
    private let hdiutil: @Sendable ([String]) -> Data?
    private let isOnlyCopy: @Sendable () -> Bool
    /// Set by `QuitGuard`: whether a quit or logout is being held until the swap ends.
    var quitIsWaiting: () -> Bool = { false }
    private let rename: @Sendable (URL, URL) throws -> Void
    private let systemVersion: String
    private let defaults: UserDefaults
    private var run: Task<Void, Never>?
    private var prepared: Prepared?
    private var installedApp: URL?
    private var swapGate: SwapGate?
    private var terminationObserver: NSObjectProtocol?

    /// True from just before the first rename until the new app is in place or the old one is
    /// back: the one stretch a quit must wait out.
    var isSwapping: Bool { swapGate?.isSwapping ?? false }

    /// Where the checked download waits, while one does.
    var preparedDownload: URL? { prepared?.dmg }

    /// The launch's sweep of leftover app copies.
    private(set) var launchSweep: Task<Void, Never>?

    /// - Parameters:
    ///   - isBusy: whether a batch is in flight. Wired to the queue's `isRunning`.
    ///   - allowedApplicationsRoots: destinations `installDestination` accepts as the swap
    ///     target (spec §6.10: `/Applications` or `~/Applications`). Overridable only for tests
    ///     — production always uses `SelfUpdater.defaultApplicationsRoots()`.
    ///   - relaunch: launches the installed bundle and quits this instance, calling `refused`
    ///     if the app stays open. Injectable because the real one terminates the process — a
    ///     test host cannot survive it.
    init(isBusy: @escaping () -> Bool,
         sessionConfiguration: URLSessionConfiguration = .ephemeral,
         bundleURL: URL = Bundle.main.bundleURL,
         allowedApplicationsRoots: [URL] = SelfUpdater.defaultApplicationsRoots(),
         relaunch: @escaping Relaunch = { SelfUpdater.relaunchAndTerminate($0, refused: $1) },
         rename: @escaping @Sendable (URL, URL) throws -> Void = { try SelfUpdater.moveItem($0, $1) },
         systemVersion: String = SelfUpdater.currentSystemVersion(),
         defaults: UserDefaults = .standard,
         hdiutil: @escaping @Sendable ([String]) -> Data? = { LaunchSweep.hdiutil($0) },
         isOnlyCopy: @escaping @Sendable () -> Bool = { LaunchSweep.isOnlyCopy }) {
        self.hdiutil = hdiutil
        self.isOnlyCopy = isOnlyCopy
        self.isBusy = isBusy
        self.sessionConfiguration = sessionConfiguration
        self.bundleURL = bundleURL
        self.allowedApplicationsRoots = allowedApplicationsRoots
        self.relaunch = relaunch
        self.rename = rename
        self.systemVersion = systemVersion
        self.defaults = defaults
        super.init()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.abandonInstall() }
        }
        let savedCopy = defaults.string(forKey: Self.savedCopyKey)
        launchSweep = Task.detached(priority: .utility) {
            Self.sweepLeftoverCopies(bundleURL: bundleURL, allowedRoots: allowedApplicationsRoots,
                                     savedCopy: savedCopy)
        }
    }

    typealias Relaunch = @Sendable (URL, _ refused: @escaping @MainActor () -> Void) -> Void

    // MARK: - The flow

    /// Downloads and checks the release, then stops at `.readyToRestart`. Changes nothing
    /// installed.
    func update(release: UpdateChecker.Release) async {
        // The published phase disables the button, but SwiftUI renders that a turn later: a
        // second press in the same turn would otherwise run a second download.
        guard run == nil else { return }
        switch phase {
        case .readyToRestart, .installing, .relaunching, .restoreFailed, .installed: return
        case .idle, .blockedByRun, .downloading, .verifying, .degradedToReleasePage, .failed: break
        }

        version = release.version
        // Before any temp directory or request: a swap mid-batch would pull the bundled gs out
        // from under the running jobs.
        guard !isBusy() else { phase = .blockedByRun; return }
        guard let dmgURL = release.dmgURL else {
            phase = .failed(message: "This version can't be downloaded yet. Check again later.",
                            canRetry: false, offersDownload: false)
            return
        }
        if let reason = Self.cannotReplaceReason(for: bundleURL, allowedRoots: allowedApplicationsRoots) {
            phase = .degradedToReleasePage(reason: reason)
            return
        }

        phase = .downloading(0)
        let run = Task { await fetch(dmgURL, version: release.version) }
        self.run = run
        await run.value
        self.run = nil
    }

    /// Stops a download or check in flight, or throws away a checked one. Does nothing once the
    /// swap has begun.
    func cancel() {
        switch phase {
        case .downloading, .verifying:
            run?.cancel()   // the run tidies up, then returns to `.idle`
        case .readyToRestart:
            if let prepared { Task { await removeWorkDirectory(prepared.workdir) } }
            prepared = nil
            phase = .idle
        case .idle, .blockedByRun, .installing, .relaunching, .degradedToReleasePage, .failed,
             .restoreFailed, .installed:
            break
        }
    }

    /// Drops what belongs to the release offered until now, so none of it is installed, or said,
    /// under the newer one.
    func releaseChanged() {
        cancel()
        switch phase {
        case .blockedByRun, .degradedToReleasePage, .failed: phase = .idle
        case .idle, .downloading, .verifying, .readyToRestart, .installing, .restoreFailed,
             .relaunching, .installed: break
        }
    }

    /// Lifts the refusal of an update once the work that caused it is over.
    func workFinished() {
        if phase == .blockedByRun { phase = .idle }
    }

    /// Swaps the checked download in and relaunches, unless a quit is waiting. From
    /// `.installed` it only relaunches. Never while a batch runs.
    func restartToUpdate() async {
        if phase == .installed, let installedApp, !isBusy() { return startNewVersion(installedApp) }
        guard case .readyToRestart = phase, let prepared, !isBusy() else { return }
        let gate = SwapGate()
        swapGate = gate
        gate.work.enter()   // before the phase: a quit from here on waits for the clean-up
        phase = .installing   // before any await, so a second press finds nothing to do
        self.prepared = nil

        let bundle = bundleURL
        let roots = allowedApplicationsRoots
        let rename = rename
        let systemVersion = systemVersion
        do {
            let installed = try await Task.detached(priority: .userInitiated) {
                defer {
                    LaunchSweep.removeUpdateFolder(prepared.workdir)
                    gate.work.leave()
                }
                // Checked again: the file has sat on disk since, for as long as the person liked.
                guard try Self.sha256(of: prepared.dmg) == prepared.checksum else {
                    throw InstallFailure.failed(message: Self.mismatchMessage, canRetry: false)
                }
                return try Self.install(dmg: prepared.dmg, expectedVersion: prepared.version,
                                        bundleURL: bundle, allowedApplicationsRoots: roots,
                                        systemVersion: systemVersion, gate: gate, rename: rename)
            }.value
            installedApp = installed
            // A held quit goes ahead by itself, and relaunching would undo it.
            if quitIsWaiting() || gate.isAbandoned {
                phase = .relaunching
            } else {
                startNewVersion(installed)
            }
        } catch is SwapGate.Abandoned {
            phase = .idle
        } catch {
            show(error)
            // Only now: after a failed restore, a waiting quit must first see where the app went.
            gate.settle()
        }
    }

    /// For a quit: stops an install that has not reached its renames and waits for it to tidy
    /// up. Renames already under way are finished first.
    func abandonInstall() {
        guard let swapGate else { return }
        swapGate.abandon()
        // Bounded, so a stuck tool cannot hold the quit; what it leaves is swept later.
        _ = swapGate.work.wait(timeout: .now() + 5)
    }

    /// A held quit was called off. An install that finished behind it did not relaunch, so it
    /// offers the restart; one still going carries on.
    func quitCalledOff() {
        if phase == .relaunching { phase = .installed }
    }

    private func startNewVersion(_ app: URL) {
        phase = .relaunching
        relaunch(app) { [weak self] in self?.phase = .installed }
    }

    private func fetch(_ dmgURL: URL, version: String) async {
        // Built here and invalidated on the way out: a stored session holding `self` as its
        // delegate is a retain cycle that outlives the update.
        let session = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        // A force-quit mid-download leaks the workdir, and partial DMGs are ~16 MB each. Run
        // beside the download, never ahead of it.
        let sweep = Task.detached(priority: .utility) { [hdiutil, isOnlyCopy] in
            Self.sweepStaleWorkDirectories(isOnlyCopy: isOnlyCopy, hdiutil: hdiutil)
        }
        guard let workdir = try? Self.makeWorkDirectory() else {
            phase = .failed(message: "Toolbox couldn't make room for the download. "
                            + "Free some disk space, then try again.", canRetry: true)
            return
        }
        await fetch(dmgURL, version: version, into: workdir, session: session, beside: sweep)
        // Not waited for: a disk image can be slow to let go, and Update must answer meanwhile.
        if prepared?.workdir != workdir { Task { await removeWorkDirectory(workdir) } }
    }

    /// Off the main thread, as listing the attached disk images can take seconds.
    private func removeWorkDirectory(_ workdir: URL) async {
        await Task.detached(priority: .utility) { [hdiutil] in
            LaunchSweep.removeUpdateFolder(workdir, hdiutil: hdiutil)
        }.value
    }

    private func fetch(_ dmgURL: URL, version: String, into workdir: URL, session: URLSession,
                       beside sweep: Task<Void, Never>) async {
        let dmg = workdir.appendingPathComponent("Toolbox.dmg")
        do {
            try await Self.download(dmgURL, to: dmg, session: session) { [weak self] fraction in
                // Only while still downloading: a refused redirect may already have moved the
                // phase to `.failed`, and a late progress tick must not resurrect the bar.
                guard let self, case .downloading = self.phase else { return }
                self.phase = .downloading(fraction)
            }
        } catch {
            if Task.isCancelled { phase = .idle; return }
            // A refused redirect has already set the specific failure — don't overwrite it
            // with the generic cancellation that follows from `task.cancel()`.
            if case .failed = phase { return }
            phase = .failed(message: "The download didn't finish. Check your connection and try again.",
                            canRetry: true)
            return
        }
        await sweep.value
        if Task.isCancelled { phase = .idle; return }

        phase = .verifying
        let published: String
        do {
            published = try await checksum(for: dmgURL, session: session)
            // Detached, as the checks below: hashing 16+ MB synchronously on the main actor
            // would freeze the banner at the exact moment it claims to be working.
            let digest = try await Task.detached(priority: .userInitiated) {
                try Self.sha256(of: dmg)
            }.value
            if Task.isCancelled { phase = .idle; return }
            guard digest == published else {
                phase = .failed(message: Self.mismatchMessage, canRetry: false)
                return
            }
        } catch {
            if Task.isCancelled { phase = .idle; return }
            if case .failed = phase { return }
            phase = .failed(message: "Toolbox couldn't check the download. Try again later.",
                            canRetry: true)
            return
        }

        let systemVersion = systemVersion
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.withCheckedPayload(of: dmg, expectedVersion: version,
                                            systemVersion: systemVersion) { _ in }
            }.value
        } catch {
            if Task.isCancelled { phase = .idle; return }
            show(error)
            return
        }
        if Task.isCancelled { phase = .idle; return }
        prepared = Prepared(workdir: workdir, dmg: dmg, version: version, checksum: published)
        phase = .readyToRestart
    }

    private func show(_ error: Error) {
        switch error as? InstallFailure {
        case .degrade(let reason):
            phase = .degradedToReleasePage(reason: reason)
        case .failed(let message, let canRetry, let offersDownload):
            phase = .failed(message: message, canRetry: canRetry, offersDownload: offersDownload)
        case .restoreFailed(let message, let savedCopy):
            defaults.set(savedCopy.path, forKey: Self.savedCopyKey)
            phase = .restoreFailed(message: message, savedCopy: savedCopy)
        case nil:
            phase = .failed(message: "Toolbox couldn't install the update. Try again.", canRetry: true)
        }
    }

    // MARK: - Network

    /// Follows redirects (as `install.sh` does) but refuses any hop that is not HTTPS.
    ///
    /// Declared `nonisolated` deliberately: the completion-handler form cannot await, and a
    /// `@MainActor`-isolated implementation cannot satisfy a nonisolated requirement — it would
    /// have to hop actors around the security check, racing the decision it exists to make.
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest) async -> URLRequest? {
        guard request.url?.scheme?.lowercased() == "https" else {
            task.cancel()
            await MainActor.run {
                self.phase = .failed(
                    message: "The download was sent to an address that isn't secure, so Toolbox "
                        + "stopped it. Download it from the release page instead.",
                    canRetry: false)
            }
            return nil   // nil = do not follow
        }
        return request
    }

    /// The real DMG is ~15 MB (bundled Ghostscript + app). This is a generous multiple of that,
    /// never a real body size — the redirected host is deliberately unconstrained (see the type
    /// doc), so nothing about the response is trusted before this bound is enforced, exactly as
    /// `maxChecksumResponseBytes` does for the sibling fetch below.
    private nonisolated static let maxDMGBytes = 200_000_000

    /// Deliberately `nonisolated static`, and this is load-bearing, not style: as a
    /// `@MainActor` instance method, `for try await byte in stream` paid two executor hops
    /// through the main thread PER BYTE — measured at 155 KB/s against 40 MB/s off the actor,
    /// which turned a 16 MB DMG into a minutes-long "Downloading…" that reads as hung (two
    /// abandoned partial downloads, at 81% and 52%, were found on disk from force-quits).
    ///
    /// `onProgress` is called in order, at most once per whole percent, with a final `1` once
    /// the body is fully on disk; it is never called when the server declares no
    /// Content-Length — a fraction computed against a guess would be the fabricated progress
    /// the phase doc forbids.
    private nonisolated static func download(
        _ url: URL, to destination: URL, session: URLSession,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        if http.expectedContentLength > Int64(Self.maxDMGBytes) {
            throw URLError(.dataLengthExceedsMaximum)
        }

        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw URLError(.cannotCreateFile)
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let total = http.expectedContentLength   // -1 when the server declares no length
        var received = 0
        var lastReported = 0.0
        var buffer = Data()
        buffer.reserveCapacity(1 << 16)
        for try await byte in stream {
            buffer.append(byte)
            received += 1
            if received > Self.maxDMGBytes {
                throw URLError(.dataLengthExceedsMaximum)
            }
            if buffer.count >= (1 << 16) {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if total > 0 {
                    // `min` guards a lying server that sends more than it declared.
                    let fraction = min(1, Double(received) / Double(total))
                    if fraction - lastReported >= 0.01 {
                        lastReported = fraction
                        await onProgress(fraction)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        if total > 0, lastReported < 1 {
            await onProgress(1)
        }
    }

    /// A `shasum -a 256` line is ~70 bytes (64 hex chars + separator + filename). This is a
    /// generous multiple of that, never a real body size — the redirect host for this fetch is
    /// deliberately unconstrained (see the type doc), so nothing about the response is trusted
    /// before this bound is enforced.
    private static let maxChecksumResponseBytes = 4096

    /// The published checksum, from `<dmg URL>.sha256` — `install.sh`'s own derivation, not a
    /// URL taken from the API payload.
    private func checksum(for dmgURL: URL, session: URLSession) async throws -> String {
        var request = URLRequest(url: dmgURL.appendingPathExtension("sha256"))
        request.timeoutInterval = 30
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200
        else { throw URLError(.badServerResponse) }
        if http.expectedContentLength > Int64(Self.maxChecksumResponseBytes) {
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        data.reserveCapacity(min(Self.maxChecksumResponseBytes, 256))
        for try await byte in stream {
            data.append(byte)
            if data.count > Self.maxChecksumResponseBytes {
                throw URLError(.dataLengthExceedsMaximum)
            }
        }
        guard let text = String(data: data, encoding: .utf8),
              // `shasum -a 256` prints "<hex>  <name>"; a bare hex digest is also accepted.
              let digest = text.split(whereSeparator: \.isWhitespace).first.map(String.init),
              digest.count == 64,
              digest.allSatisfy(\.isHexDigit)
        else { throw URLError(.cannotParseResponse) }
        return digest.lowercased()
    }

    nonisolated static func sha256(of file: URL) throws -> String {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Install

    /// Why the app at `bundle` can't be swapped for another, or nil when it can.
    private nonisolated static func cannotReplaceReason(for bundle: URL, allowedRoots: [URL]) -> String? {
        let parent = bundle.deletingLastPathComponent().standardizedFileURL
        guard allowedRoots.contains(where: { $0.standardizedFileURL == parent }) else {
            return "Quit Toolbox, move it to your Applications folder, then open it again."
        }
        guard installDestination(for: bundle, allowedRoots: allowedRoots) != nil,
              canDeleteContents(of: bundle) else {
            return "Your account can't replace Toolbox. Download the new version from the release page. "
                + "You'll need an administrator's password."
        }
        return nil
    }

    /// Deleting a file needs write access to the folder holding it, which a copy installed with
    /// `sudo` or by another user may not give.
    private nonisolated static func canDeleteContents(of bundle: URL) -> Bool {
        let files = FileManager.default
        guard files.isWritableFile(atPath: bundle.path),
              let entries = files.enumerator(at: bundle, includingPropertiesForKeys: [.isDirectoryKey])
        else { return false }
        for case let entry as URL in entries
        where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            if !files.isWritableFile(atPath: entry.path) { return false }
        }
        return true
    }

    /// Mounts the DMG, refuses a payload that isn't the expected Toolbox or can't run on this
    /// Mac, and hands the rest to `body`.
    private nonisolated static func withCheckedPayload<T>(
        of dmg: URL, expectedVersion: String, systemVersion: String, _ body: (URL) throws -> T
    ) throws -> T {
        do {
            return try mountedPayload(of: dmg, expectedVersion: expectedVersion,
                                      systemVersion: systemVersion, body)
        } catch is SystemTool.TimedOut {
            throw InstallFailure.failed(
                message: "Your Mac took too long over the update, so Toolbox stopped. "
                    + "The version you have is unchanged. Try again.",
                canRetry: true)
        }
    }

    private nonisolated static func mountedPayload<T>(
        of dmg: URL, expectedVersion: String, systemVersion: String, _ body: (URL) throws -> T
    ) throws -> T {
        let mount = try mountDMG(dmg)
        // Best-effort, as install.sh: a busy volume must never fail a completed install.
        defer { detach(mount) }

        let payload = mount.appendingPathComponent("Toolbox.app")
        guard FileManager.default.fileExists(atPath: payload.path) else {
            throw InstallFailure.failed(message: brokenReleaseMessage, canRetry: false, offersDownload: false)
        }
        guard bundleVersion(of: payload) == expectedVersion else {
            throw InstallFailure.failed(message: brokenReleaseMessage, canRetry: false, offersDownload: false)
        }
        if let minimum = infoString("LSMinimumSystemVersion", of: payload),
           minimum.compare(systemVersion, options: .numeric) == .orderedDescending {
            throw InstallFailure.failed(
                message: "This version needs macOS \(minimum) or later. "
                    + "Update macOS in System Settings first.",
                canRetry: false, offersDownload: false)
        }
        guard try isSignatureIntact(payload) else {
            throw InstallFailure.failed(message: brokenReleaseMessage, canRetry: false, offersDownload: false)
        }
        return try body(payload)
    }

    nonisolated static func currentSystemVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    /// Mount → validate payload → destination → stage → quarantine → verify → aside-swap → detach.
    /// Returns the installed bundle. Runs off the main actor: every step shells out.
    ///
    /// `clearQuarantine` and `rename` are injected only so the failure legs can be driven
    /// deterministically — a strip that fails, a rename that fails — which is the only way to
    /// prove the spec's invariant that every leg leaves a working install on disk.
    nonisolated static func install(
        dmg: URL,
        expectedVersion: String,
        bundleURL: URL,
        allowedApplicationsRoots: [URL] = SelfUpdater.defaultApplicationsRoots(),
        systemVersion: String = SelfUpdater.currentSystemVersion(),
        gate: SwapGate = SwapGate(),
        clearQuarantine: @Sendable (URL) throws -> Void = { try SelfUpdater.clearQuarantineIfNeeded($0) },
        rename: @Sendable (URL, URL) throws -> Void = { try SelfUpdater.moveItem($0, $1) }
    ) throws -> URL {
        try withCheckedPayload(of: dmg, expectedVersion: expectedVersion,
                               systemVersion: systemVersion) { payload in
            if let reason = cannotReplaceReason(for: bundleURL, allowedRoots: allowedApplicationsRoots) {
                throw InstallFailure.degrade(reason: reason)
            }
            let destination = bundleURL.deletingLastPathComponent()
            try gate.checkNotAbandoned()

            // Staged on the destination volume, so the swap below is a same-volume rename.
            let staged = destination.appendingPathComponent(".Toolbox-\(UUID().uuidString).staged.app")
            do {
                try ditto(payload, to: staged)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                if error is SystemTool.TimedOut { throw error }
                throw InstallFailure.failed(
                    message: "Toolbox couldn't copy the new version into place. "
                        + "Check there is free disk space, then try again.",
                    canRetry: true)
            }

            // On the STAGED copy, before any swap: a failed strip aborts here, current install untouched.
            do {
                try clearQuarantine(staged)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                if error is SystemTool.TimedOut { throw error }
                throw InstallFailure.failed(
                    message: "Toolbox couldn't prepare the new version to open, so nothing was "
                        + "changed. Try again.",
                    canRetry: true)
            }

            // After the last change to the staged copy, so what is checked is what gets installed.
            let isIntact: Bool
            do {
                isIntact = try isSignatureIntact(staged)
            } catch {
                try? FileManager.default.removeItem(at: staged)
                throw error
            }
            guard isIntact else {
                try? FileManager.default.removeItem(at: staged)
                throw InstallFailure.failed(
                    message: "Toolbox couldn't check the new version, so the version you have is unchanged. "
                        + "Download it from the release page instead.",
                    canRetry: false)
            }

            do {
                try gate.swap { settled in
                    try asideSwap(installed: bundleURL, staged: staged, rename: rename, settled: settled)
                }
            } catch let abandoned as SwapGate.Abandoned {
                try? FileManager.default.removeItem(at: staged)
                throw abandoned
            }
            return bundleURL
        }
    }

    /// Rename the current bundle aside, rename the staged one into place, and only then delete
    /// the aside. Never rm-then-move, so a whole copy of the app is on disk at every instant.
    nonisolated static func asideSwap(
        installed: URL,
        staged: URL,
        rename: @Sendable (URL, URL) throws -> Void = { try SelfUpdater.moveItem($0, $1) },
        settled: () -> Void = {}
    ) throws {
        let folder = installed.deletingLastPathComponent()
        let aside = folder.appendingPathComponent(".Toolbox-\(UUID().uuidString).aside.app")
        do {
            try rename(installed, aside)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw InstallFailure.failed(
                message: "Toolbox couldn't move the current version aside, so nothing was changed. Try again.",
                canRetry: true)
        }
        do {
            try rename(staged, installed)
        } catch {
            do {
                try rename(aside, installed)
            } catch {
                // Last resort: the old version is never deleted (it's the only known-good copy
                // left), but the staged copy is — same as every other failure leg. Out of its
                // hidden name if it will move, so the person can see it.
                try? FileManager.default.removeItem(at: staged)
                let visible = folder.appendingPathComponent("Toolbox (previous version).app")
                let saved = (try? rename(aside, visible)) == nil ? aside : visible
                throw InstallFailure.restoreFailed(
                    message: "Toolbox couldn't install the update or put the old version back. "
                        + "Your previous version is safe at \(saved.path). Quit Toolbox first, "
                        + "then rename it to “Toolbox”.",
                    savedCopy: saved)
            }
            try? FileManager.default.removeItem(at: staged)
            throw InstallFailure.failed(
                message: "Toolbox couldn't install the update. The version you had is still in place. Try again.",
                canRetry: true)
        }
        settled()
        try? FileManager.default.removeItem(at: aside)
    }

    /// The directory to install into: the running bundle's parent, when that parent is exactly
    /// `/Applications` or `~/Applications` (spec §6.10) and writable. Anything else —
    /// translocated, mounted from the DMG, Downloads, a dev build directory, or any OTHER
    /// directory that merely happens to be named "Applications" — returns nil, and the update
    /// degrades to the release page. `allowedRoots` is overridable for tests only; production
    /// always uses `defaultApplicationsRoots()`.
    nonisolated static func installDestination(
        for bundleURL: URL,
        allowedRoots: [URL] = SelfUpdater.defaultApplicationsRoots()
    ) -> URL? {
        let parent = bundleURL.deletingLastPathComponent().standardizedFileURL
        guard allowedRoots.contains(where: { $0.standardizedFileURL == parent }),
              FileManager.default.isWritableFile(atPath: parent.path) else { return nil }
        return parent
    }

    /// The real destinations spec §6.10 pins: `/Applications` and the user's `~/Applications`.
    nonisolated static func defaultApplicationsRoots() -> [URL] {
        [URL(fileURLWithPath: "/Applications")]
            + FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask)
    }

    /// `spctl` first, exactly as `install.sh`: strip quarantine only when Gatekeeper rejects the
    /// copy (i.e. it isn't notarised). Throws when the strip itself fails.
    nonisolated static func clearQuarantineIfNeeded(_ bundle: URL) throws {
        struct QuarantineStripFailed: Error {}
        let accepted = try SystemTool.run("/usr/sbin/spctl", ["-a", "-t", "exec", bundle.path]).status == 0
        guard !accepted else { return }
        let result = try SystemTool.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", bundle.path])
        guard result.status == 0 else { throw QuarantineStripFailed() }
    }

    private nonisolated static func isSignatureIntact(_ bundle: URL) throws -> Bool {
        try SystemTool.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path]).status == 0
    }

    /// Launch a detached helper that waits for this process to exit and then opens the new
    /// bundle, then quit. `open`-then-terminate on its own is the classic no-op: it activates
    /// the still-running instance and then quits it.
    ///
    /// `quit` only returns when the quit was refused. The helper is ended then, or a later,
    /// ordinary quit would reopen the app.
    @discardableResult
    nonisolated static func relaunchAndTerminate(
        _ bundle: URL,
        quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        refused: @escaping @MainActor () -> Void
    ) -> Process? {
        let helper = try? SystemTool.launchDetached("/bin/sh", relaunchArguments(
            pid: ProcessInfo.processInfo.processIdentifier, bundle: bundle))
        Task { @MainActor in
            quit()
            helper?.terminate()
            refused()
        }
        return helper
    }

    /// `/bin/sh` argv for the relaunch helper: wait for `pid` to disappear, then open `bundle`.
    /// The PID and the path are arguments (`$1`, `$2`), never interpolated into the script text
    /// — a path with a quote or a space in it must not become shell syntax.
    nonisolated static func relaunchArguments(pid: Int32, bundle: URL) -> [String] {
        ["-c", #"while kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open "$2""#,
         "toolbox-relaunch", String(pid), bundle.path]
    }

    // MARK: - Shell steps

    nonisolated static func moveItem(_ from: URL, _ to: URL) throws {
        try FileManager.default.moveItem(at: from, to: to)
    }

    private nonisolated static func mountDMG(_ dmg: URL) throws -> URL {
        // The mount point is PARSED, never assumed: a busy /Volumes/Toolbox silently becomes
        // "/Volumes/Toolbox 1" (install.sh's own lesson).
        let result = try SystemTool.run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-plist"])
        guard result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(
                from: result.stdout, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw InstallFailure.failed(message: "Toolbox couldn't open the download. Try again.",
                                        canRetry: true)
        }
        return URL(fileURLWithPath: mountPoint)
    }

    private nonisolated static func detach(_ mount: URL) {
        _ = try? SystemTool.run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"])
    }

    private nonisolated static func ditto(_ source: URL, to destination: URL) throws {
        struct CopyFailed: Error {}
        let result = try SystemTool.run("/usr/bin/ditto", [source.path, destination.path])
        guard result.status == 0 else { throw CopyFailed() }
    }

    nonisolated static func bundleVersion(of app: URL) -> String? {
        infoString("CFBundleShortVersionString", of: app)
    }

    private nonisolated static func infoString(_ key: String, of app: URL) -> String? {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? String
    }

    private nonisolated static let workDirectoryPrefix = "Toolbox-update-"

    private nonisolated static func makeWorkDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(workDirectoryPrefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// How old an abandoned work directory must be before the sweep may take it. Two live
    /// instances can briefly coexist — the single-instance guard's own tie window, and the
    /// DEBUG update smoke runs before that guard is reached — and sweeping a sibling's
    /// in-flight download would surface to its user as a checksum failure for a file this
    /// process deleted. An in-flight run's directory is minutes old at most; the leaks this
    /// sweep exists for are hours-to-days old.
    private nonisolated static let sweepMinimumAge: TimeInterval = 3600

    /// Remove work directories abandoned by earlier runs — a force-quit mid-download skips
    /// the owning run's `defer`, and each leak is a partial DMG. Best-effort by design: a
    /// sweep that cannot remove something must never fail the update it precedes. One whose disk
    /// image is still mounted is detached first.
    nonisolated static func sweepStaleWorkDirectories(
        in tmp: URL = FileManager.default.temporaryDirectory,
        isOnlyCopy: () -> Bool = { LaunchSweep.isOnlyCopy },
        hdiutil: ([String]) -> Data? = LaunchSweep.hdiutil
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: [.contentModificationDateKey], options: []) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(workDirectoryPrefix) {
            // Asked each time: a copy can start while the sweep is under way.
            guard isOnlyCopy() else { return }
            // An unreadable date falls back to NOW — unknown age must fail toward keeping,
            // or the fallback silently defeats the age floor this sweep promises.
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? Date()
            guard Date().timeIntervalSince(modified) > sweepMinimumAge else { continue }
            LaunchSweep.removeUpdateFolder(entry, hdiutil: hdiutil)
        }
    }

    /// Removes the hidden app copies a force-quit or failed delete left beside the app. Only
    /// when the app itself is in place and whole, only our exact names, never `savedCopy`, and
    /// nothing that changed within the last hour: it may be another user's install in flight.
    nonisolated static func sweepLeftoverCopies(
        bundleURL: URL, allowedRoots: [URL], savedCopy: String?, now: Date = Date()
    ) {
        guard bundleURL.lastPathComponent == "Toolbox.app",
              let folder = installDestination(for: bundleURL, allowedRoots: allowedRoots),
              let executable = infoString("CFBundleExecutable", of: bundleURL),
              FileManager.default.fileExists(
                atPath: bundleURL.appendingPathComponent("Contents/MacOS/\(executable)").path),
              let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return }
        for name in entries {
            let parts = name.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0].isEmpty, parts[1].hasPrefix("Toolbox-"),
                  UUID(uuidString: String(parts[1].dropFirst("Toolbox-".count))) != nil,
                  parts[2] == "staged" || parts[2] == "aside", parts[3] == "app" else { continue }
            let copy = folder.appendingPathComponent(name)
            guard copy.path != savedCopy,
                  // The attribute date, not the modification date: a copy keeps the build's.
                  let changed = try? copy.resourceValues(forKeys: [.attributeModificationDateKey])
                    .attributeModificationDate,
                  now.timeIntervalSince(changed) > sweepMinimumAge else { continue }
            try? FileManager.default.removeItem(at: copy)
        }
    }
}

/// Lets a quit stop an install before its first rename, and never between the two.
final class SwapGate: @unchecked Sendable {
    struct Abandoned: Error {}

    /// Entered for as long as the install and its clean-up run.
    let work = DispatchGroup()
    private let renames = NSLock()
    private let flags = NSLock()
    private var abandoned = false
    private var swapping = false

    var isSwapping: Bool { flags.withLock { swapping } }
    var isAbandoned: Bool { flags.withLock { abandoned } }

    /// Waits for renames already under way; no others can start afterwards.
    func abandon() {
        renames.withLock { flags.withLock { abandoned = true } }
    }

    func checkNotAbandoned() throws {
        if isAbandoned { throw Abandoned() }
    }

    /// Runs the renames. `body` calls `settled` once an app is in place; a failed restore
    /// leaves the gate swapping until `settle()`.
    func swap(_ body: (_ settled: () -> Void) throws -> Void) throws {
        renames.lock()
        defer { renames.unlock() }
        try checkNotAbandoned()
        flags.withLock { swapping = true }
        do {
            try body { settle() }
        } catch {
            if case SelfUpdater.InstallFailure.restoreFailed = error {} else { settle() }
            throw error
        }
    }

    func settle() {
        flags.withLock { swapping = false }
    }
}

/// The updater's one and only `Process` construction site. CODE_GUIDELINES §2.1 ("Ghostscript
/// runs only through GhostscriptRunner… No other code constructs a Process") predates the
/// self-updater (human decision D1, spec §6.10); these are non-gs system tools
/// (hdiutil/ditto/spctl/xattr/codesign/sh) outside the seatbelt's remit. §2.1's amendment is pending the
/// maintainer's sign-off — recorded in the PR.
///
/// Every tool path is an absolute literal supplied by the caller; arguments are always passed as
/// an array, never interpolated into a shell string (see `SelfUpdater.relaunchArguments`).
internal enum SystemTool {
    struct TimedOut: Error {}

    /// Generous for a slow disk: only a tool that is stuck takes this long.
    static let timeLimit: TimeInterval = 300

    /// Runs `tool`, waits for it to exit, and captures its stdout. stderr is discarded, never
    /// left as an undrained pipe — a full stderr buffer would stall the tool forever. A tool
    /// still running after `timeLimit` seconds is ended and `TimedOut` thrown.
    static func run(_ tool: String, _ arguments: [String],
                    timeLimit: TimeInterval = SystemTool.timeLimit) throws -> (status: Int32, stdout: Data) {
        final class Output: @unchecked Sendable { var data = Data() }
        let exited = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        let output = Output()
        let (process, stdout) = try launch(tool, arguments, captureOutput: true) { exited.signal() }
        // Read aside: a stuck tool never closes its end, and must not hold this thread.
        DispatchQueue.global(qos: .userInitiated).async {
            output.data = stdout!.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }
        let deadline = DispatchTime.now() + timeLimit
        guard exited.wait(timeout: deadline) == .success, drained.wait(timeout: deadline) == .success else {
            process.terminate()
            if process.isRunning, exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
            }
            throw TimedOut()
        }
        return (process.terminationStatus, output.data)
    }

    /// Launches `tool` and returns immediately, without waiting for it to exit. Used only for
    /// the relaunch helper, which must outlive this process — `waitUntilExit()` there would
    /// deadlock against the very process it is waiting to relaunch.
    @discardableResult
    static func launchDetached(_ tool: String, _ arguments: [String]) throws -> Process {
        try launch(tool, arguments, captureOutput: false).process
    }

    private static func launch(_ tool: String, _ arguments: [String], captureOutput: Bool,
                               onExit: (@Sendable () -> Void)? = nil) throws
        -> (process: Process, stdout: Pipe?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if let onExit { process.terminationHandler = { _ in onExit() } }
        var stdout: Pipe?
        if captureOutput {
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            stdout = pipe
        }
        try process.run()
        return (process, stdout)
    }
}
