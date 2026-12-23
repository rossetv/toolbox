// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Text cannot be added to a locked file, and nothing else was asked for.
struct TextOnLockedFileError: LocalizedError {
    /// The file opens for anyone and only limits what may be done with it.
    let isLimitsOnly: Bool

    var errorDescription: String? { Self.message(isLimitsOnly: isLimitsOnly) }

    /// How a protected file is named to the person: "locked" only where a password opens it.
    static func kind(isLimitsOnly: Bool) -> String {
        isLimitsOnly ? "a file with limits on its use" : "a locked file"
    }

    private static func message(isLimitsOnly: Bool) -> String {
        "Toolbox can't add text to \(kind(isLimitsOnly: isLimitsOnly)). This file hasn't been changed."
    }

    /// Whether a failed row's message is this one.
    static func isMessage(_ text: String) -> Bool {
        [true, false].contains { message(isLimitsOnly: $0) == text }
    }
}

/// Compresses a protected PDF, one with a password or only with limits, into a new one that is
/// locked the same way.
///
/// The source is only read. The work happens on a copy, still locked, in a private folder that is
/// removed however the run ends. Nothing else is written but the files the caller names and, while
/// the result is put in its place, a hidden copy of it beside that.
struct LockedRun {

    /// What the row must say beside the sizes.
    enum Remark: Equatable {
        /// Also when the strength of the source's lock is unknown.
        case weakerLock
        /// The password typed was the owner's, so the one others may have been given does not open
        /// the result.
        case lockedWithTypedPassword
        case noTextAdded

        func text(isLimitsOnly: Bool) -> String {
            switch self {
            case .weakerLock: return "Weaker lock than the original."
            case .lockedWithTypedPassword: return "Locked with the password you typed."
            case .noTextAdded:
                return "No text could be added to \(TextOnLockedFileError.kind(isLimitsOnly: isLimitsOnly))."
            }
        }
    }

    struct Finished: Equatable {
        /// `.noGain` when the result was no smaller than the source: there is then no file.
        let outcome: RowOutcome
        let remarks: [Remark]
    }

    let engine: CompressEngine
    /// Where the private folder is made.
    var temporary = FileManager.default.temporaryDirectory

    /// When this throws, no file is left. No error holds the password, and each says in plain words
    /// why there is no result.
    ///
    /// - Parameters:
    ///   - password: nil for a file that opens for anyone.
    ///   - preset: nil when only text was asked for.
    ///   - output: where the result goes. A name that is taken is refused.
    ///   - original: where a copy of the source, still locked, is kept beside a result. When that
    ///     fails, the outcome has no `runnerUp`.
    func run(_ source: URL,
             password: String?,
             preset: CompressPreset?,
             addingText: Bool = false,
             to output: URL,
             keepingOriginalAt original: URL? = nil,
             progress: @escaping (Double) -> Void) async throws -> Finished {
        guard let preset else { throw TextOnLockedFileError(isLimitsOnly: password == nil) }
        try Task.checkCancellation()
        let fm = FileManager.default
        let work = temporary.appendingPathComponent("Toolbox/\(UUID().uuidString)", isDirectory: true).canonical
        defer { WorkFiles.shared.removeFolder(work) }

        let copy = work.appendingPathComponent(LockedPDF.copyName)
        let file = try await offloadBlocking { () throws -> LockedPDF in
            if try OpenGuard.inspect(source) == .corrupt { throw CompressError.corrupt }
            try CompressEngine.namingAFullStartupDisk {
                try WorkFiles.shared.makeFolder(work, attributes: [.posixPermissions: 0o700])
                // A link would be copied as a link.
                try fm.copyItem(at: source.canonical, to: copy)
            }
            // A lock set in Finder comes with the copy, and would keep the folder from removal.
            fm.unlockCopy(at: copy)
            return try LockedPDF(opening: copy, password: password)
        }
        try Task.checkCancellation()

        let result = try await engine.compress(file, preset: preset, in: work, progress: progress)
        let textRemark: [Remark] = addingText ? [.noTextAdded] : []
        let before = Self.fileSize(copy), after = Self.fileSize(result)
        guard after < before else {
            return Finished(outcome: RowOutcome(originalBytes: before, finalBytes: before,
                                                compress: .noGain(bytes: before)),
                            remarks: textRemark)
        }

        let remarks = try await offloadBlocking { [validator = engine.validator] () throws -> [Remark] in
            guard try validator.validate(input: copy, output: result, password: password) else {
                let opened = try LockedPDF(opening: result, password: password).document
                guard opened.keepsAttachedFiles(of: file.document) else { throw AttachedFilesError() }
                throw CompressError.validationFailed
            }
            return Self.remarks(on: file)
        }
        // The last moment at which a cancel is heard.
        try CompressEngine.deliver(result, to: output)

        var kept: RetainedVariant?
        if let original, engine.park(copy, at: original) {
            kept = RetainedVariant(kind: .original, bytes: before, searchable: false)
        }
        return Finished(outcome: RowOutcome(originalBytes: before, finalBytes: after,
                                            compress: .compressed(before: before, after: after),
                                            shippedVariant: .plain, runnerUp: kept),
                        remarks: remarks + textRemark)
    }

    private static func remarks(on file: LockedPDF) -> [Remark] {
        var remarks: [Remark] = []
        switch LockedPDF.protection(of: file.url) {
        case .needsPassword(let lock), .limited(let lock):
            if lock.resultIsWeaker != false { remarks.append(.weakerLock) }
        case .open, .unknown:
            remarks.append(.weakerLock)
        }
        if file.isOpenedByOwner { remarks.append(.lockedWithTypedPassword) }
        return remarks
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}
