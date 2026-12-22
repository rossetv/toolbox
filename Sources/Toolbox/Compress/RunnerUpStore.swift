// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Owns the app-managed cache directory holding losing compression versions (spec R15 — the
/// documented exception to "no persisted app state", bounded to crash-leftover sweep).
/// @MainActor: owned and driven by QueueViewModel.
@MainActor
final class RunnerUpStore {
    private let root: URL

    /// The production cache directory (caches/Toolbox/runner-ups), shared by the instance's
    /// default root and the static quit-time cleanup below.
    nonisolated static var productionRoot: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Toolbox/runner-ups", isDirectory: true)
    }

    /// The moments in `replace` a test can act at.
    enum ReplaceStep { case copied, flushed, renamed }

    private nonisolated let afterStep: (@Sendable (ReplaceStep) -> Void)?

    /// rootOverride and afterStep are for tests; production uses caches/Toolbox/runner-ups.
    init(rootOverride: URL? = nil, afterStep: (@Sendable (ReplaceStep) -> Void)? = nil) {
        root = rootOverride ?? Self.productionRoot
        self.afterStep = afterStep
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// Empty the cache directory without needing an instance — quit must not depend on which
    /// view-models exist. `root` defaults to the production directory; tests pass a temp root.
    nonisolated static func removeAllOnDisk(root: URL = RunnerUpStore.productionRoot) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return
        }
        for url in contents {
            fm.unlockCopy(at: url)
            try? fm.removeItem(at: url)
        }
    }

    /// Sweep everything left by a previous run (crash leftovers). Call once at start-up.
    func sweepStale() {
        Self.removeAllOnDisk(root: root)
    }

    /// Reserve a cache URL for one of a job's parked versions, via the same serial allocator as
    /// every batch output (C4). `suffix` keeps a row's runner-up and its parked previous version
    /// (R14) apart in the shared cache root. Call from the view model's serial reservation paths —
    /// the add-time ledger and the recompress phase's plan pass — never from a concurrent body.
    func reserveURL(for input: URL, suffix: String = "runner-up",
                    reserving reserved: inout Set<String>) -> URL {
        FileNaming.output(for: input, suffix: suffix, folder: root, reserving: &reserved)
    }

    /// Why `replace` refused. The delivered file is as it was.
    enum ReplaceError: LocalizedError, Equatable {
        /// Not the file the caller last saw: edited, replaced or gone.
        case changed
        /// Locked in Finder. The person's own lock is never lifted.
        case locked
        /// The version being taken away had to be kept, and could not be.
        case notParked(diskFull: Bool)

        var errorDescription: String? {
            switch self {
            case .changed:
                return "The file has changed, so it was left as it is."
            case .locked:
                return "The file is locked in Finder, so nothing was changed. "
                     + "Unlock it in Get Info, then try again."
            case .notParked(diskFull: true):
                return "Your Mac’s startup disk is full, so nothing was changed. "
                     + "Free some space, then try again."
            case .notParked(diskFull: false):
                return "Couldn’t keep the old version, so nothing was changed. Try again."
            }
        }
    }

    /// Never thrown, as one rename cannot strand a file; kept for the callers that name it.
    enum SwitchError: Error, LocalizedError {
        case shippedStranded(parked: URL)

        var errorDescription: String? {
            switch self {
            case .shippedStranded(let parked):
                return "The switch failed and the compressed file could not be put back. "
                     + "It is safe at \(parked.path)."
            }
        }
    }

    /// Gives a finished file, hidden beside its destination, a free name there. A name found
    /// taken is never written over: `nextName` supplies the next one to try.
    ///
    /// The stamp is nil when the file was saved into as it arrived.
    func land(_ temp: URL, as name: URL,
              nextName: () -> URL) async throws -> (url: URL, stamp: FileStamp?) {
        FileManager.default.unlockCopy(at: temp)
        try await offloadBlocking { Self.flush(temp) }
        let before = FileStamp(temp)
        var url = name
        var attempts = 1
        while true {
            do {
                try FileManager.default.moveItemExclusively(at: temp, to: url)
                afterStep?(.renamed)
                return (url, Self.stamp(of: url, ifStill: before))
            } catch {
                let failure = SaveFailure(error, saving: url)
                // Bounded: a broken link reads as a free name, and may be offered again and again.
                guard failure.reason == .nameTaken, attempts < 100 else { throw failure }
                attempts += 1
                url = nextName()
            }
        }
    }

    /// Puts `temp`, a finished file beside `delivered`, in its place, keeping the old version in
    /// `slot`. The delivered name holds a whole file at every moment.
    ///
    /// Returns the new file's stamp, nil when it was saved into as it arrived, and whether the old
    /// version is in `slot`. When it is not, `slot` is empty.
    ///
    /// Refused, with nothing changed, when `delivered` is locked or not as `stamp` recorded it.
    /// With `parkingRequired` it is also refused when the old version cannot be kept.
    ///
    /// Off the main actor, as the copy can cross volumes, and blind to cancellation, so that a
    /// cancel cannot part the steps.
    nonisolated func replace(_ delivered: URL, with temp: URL, expecting stamp: FileStamp,
                             parking slot: URL, parkingRequired: Bool)
        async throws -> (stamp: FileStamp?, parked: Bool) {
        try await offloadBlocking { [afterStep] in
            let fm = FileManager.default
            fm.unlockCopy(at: temp)
            guard !fm.isLocked(delivered) else { throw ReplaceError.locked }
            // A cut-off copy must never sit under the slot's name. Not named after the slot,
            // which can already be as long as a name may be.
            let part = slot.deletingLastPathComponent()
                .appendingPathComponent("\(UUID().uuidString).part")
            defer { try? fm.removeItem(at: part) }
            var copyFailure: Error?
            do {
                try fm.copyItem(at: delivered, to: part)
                fm.unlockCopy(at: part)
            } catch {
                copyFailure = error
            }
            afterStep?(.copied)
            Self.flush(temp)
            afterStep?(.flushed)
            // Compared after the copy and the flush, which can be slow, so that an edit saved while
            // they ran is seen.
            guard FileStamp(delivered) == stamp else { throw ReplaceError.changed }
            // Whatever would stop the copy reaching the slot is cleared or found now: after the
            // file is replaced it is too late to refuse.
            fm.unlockCopy(at: slot)
            let parkable = copyFailure == nil && Self.canBeRenamedOver(slot)
            guard parkable || !parkingRequired else {
                throw ReplaceError.notParked(
                    diskFull: copyFailure.map(SaveFailure.isOutOfSpace) ?? false)
            }
            let before = FileStamp(temp)
            // Not a move aside and a move in: one rename never leaves the name empty.
            guard rename(temp.path, delivered.path) == 0 else {
                throw SaveFailure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO),
                                  saving: delivered)
            }
            afterStep?(.renamed)
            let written = Self.stamp(of: delivered, ifStill: before)
            // Over whatever the slot holds, which in a switch is the version just delivered.
            let park = { parkable && rename(part.path, slot.path) == 0 }
            var parked = park()
            if !parked {
                try? fm.removeItem(at: slot)
                parked = park()
            }
            return (written, parked)
        }
    }

    /// A rename can reach the disk before the data does, and a power cut would then leave the name
    /// on an unwritten file. Best effort: a volume that refuses must not fail the save.
    private nonisolated static func flush(_ url: URL) {
        let file = open(url.path, O_RDONLY)
        guard file >= 0 else { return }
        if fcntl(file, F_BARRIERFSYNC) == -1 { _ = fsync(file) }
        close(file)
    }

    /// The stamp of a file just renamed into place, unless it no longer is what was put there: a
    /// save that lands in between must never pass for ours. Some volumes change the file number on
    /// a rename, so it is not compared.
    private nonisolated static func stamp(of url: URL, ifStill before: FileStamp?) -> FileStamp? {
        guard let before, let after = FileStamp(url),
              after.size == before.size, after.modified == before.modified else { return nil }
        return after
    }

    private nonisolated static func canBeRenamedOver(_ slot: URL) -> Bool {
        var info = stat()
        guard lstat(slot.path, &info) == 0 else { return errno == ENOENT }
        return info.st_mode & S_IFMT != S_IFDIR
    }

    /// Exchanges the delivered file's content with the runner-up's (the UI switch), if the
    /// delivered file is still as `stamp` recorded it. Refused rather than lose either version.
    func switchVersions(shipped: URL, runnerUp: URL, expecting stamp: FileStamp)
        async throws -> (stamp: FileStamp?, parked: Bool) {
        let temp = shipped.deletingLastPathComponent()
            .appendingPathComponent(".toolbox-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try await offloadBlocking { try FileManager.default.copyItem(at: runnerUp, to: temp) }
        } catch {
            throw SaveFailure(error, saving: shipped)
        }
        return try await replace(shipped, with: temp, expecting: stamp,
                                 parking: runnerUp, parkingRequired: true)
    }

    /// The switch for a caller that holds no stamp: an edit made from here on is still seen.
    func switchVersions(shipped: URL, runnerUp: URL) async throws {
        _ = try await switchVersions(shipped: shipped, runnerUp: runnerUp,
                                     expecting: try presentStamp(shipped))
    }

    /// The recompress commit: puts `fresh` in the shipped file's place and keeps the old version
    /// in `parked`. That copy is best-effort, so a file may not exist at `parked` afterwards.
    func promote(fresh: URL, to shipped: URL, parking parked: URL) async throws {
        _ = try await replace(shipped, with: fresh, expecting: try presentStamp(shipped),
                              parking: parked, parkingRequired: false)
    }

    private func presentStamp(_ url: URL) throws -> FileStamp {
        guard let stamp = FileStamp(url) else { throw ReplaceError.changed }
        return stamp
    }

    func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
