// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What a scan that came out two ways keeps.
enum ScanPreference: String, CaseIterable {
    case ask, sharpText, realPaper

    /// The kind kept without asking, or nil when each scan is asked about.
    var variant: EngineVariant? {
        switch self {
        case .ask: return nil
        case .sharpText: return .mrc
        case .realPaper: return .plain
        }
    }

    private static let key = "scanPreference"
    /// Saved by releases whose one remembered answer was to keep the rebuilt scan.
    private static let rebuildWithoutAskingKey = "rebuildScansWithoutAsking"

    static func saved(in defaults: UserDefaults) -> ScanPreference {
        // `save` takes the old key away, so one that is there was written since, by an older release.
        if defaults.object(forKey: rebuildWithoutAskingKey) != nil {
            let later: ScanPreference = defaults.bool(forKey: rebuildWithoutAskingKey) ? .sharpText : .ask
            later.save(to: defaults)
            return later
        }
        return defaults.string(forKey: key).flatMap(ScanPreference.init) ?? .ask
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.key)
        defaults.removeObject(forKey: Self.rebuildWithoutAskingKey)
    }
}

/// What was just chosen for every scan, for the footer to say and offer to undo.
struct ScanNotice: Equatable {
    /// The kind now kept without asking.
    let kept: EngineVariant
    /// The other scans that were waiting, which this has answered too.
    var alsoWaiting: Int
}

/// One version of a finished file, and what choosing it would take, known before it is chosen.
struct VersionFact: Equatable {
    enum State: Equatable {
        /// Its file is there.
        case held
        /// Its file has gone and choosing it makes it, or copies it, again.
        case remake
        /// Its file has gone and choosing it cannot bring it back. `remakeAt` is the quality that,
        /// chosen for the file, would make it again.
        case lost(remakeAt: CompressPreset?)
        /// The original it would come from has been moved or deleted.
        case originalGone
        /// The original it would be made from has been replaced or edited.
        case originalChanged
    }

    let key: VersionCardKey
    let version: FileVersion
    let name: String
    /// The quality, where the name does not already say it.
    let quality: String?
    let state: State
    /// Made from the original before it changed, or, once that has gone, from another document than
    /// the version in use. For the original itself: the file in its place is
    /// no longer the one the version in use was made from.
    let isFromAnotherOriginal: Bool
}

extension QueueViewModel {
    /// The versions of a finished file, in the order they are offered. This looks at the disk for
    /// each: take it when a view opens, after a switch or when the app comes forward, never as it
    /// draws.
    func versionFacts(for job: ToolJob) -> [VersionFact] {
        guard let row = versions(for: job) else { return [] }
        let original = FileStamp(job.url)
        return row.cards.map { key, version in
            let name = row.name(of: version)
            let quality = version.variant == .original || name == version.preset.title
                ? nil : version.preset.title
            let madeFrom = key == .originalReference ? row.shipped : version
            return VersionFact(key: key, version: version, name: name, quality: quality,
                               state: state(of: key, version, in: row, job: job, original: original),
                               isFromAnotherOriginal: madeFrom?.isFromAnotherOriginal(than: original ?? row.shipped?.source) ?? false)
        }
    }

    private func state(of key: VersionCardKey, _ version: FileVersion, in row: RowVersions, job: ToolJob,
                       original: FileStamp?) -> VersionFact.State {
        if key == .originalReference { return original == nil ? .originalGone : .held }
        if FileManager.default.fileExists(atPath: version.url.path) { return .held }
        if key == .shipped { return .lost(remakeAt: nil) }
        guard original != nil else { return .originalGone }
        if version.isFromAnotherOriginal(than: original) { return .originalChanged }
        // A copy of the original is taken again from either slot.
        if version.variant == .original { return .remake }
        let isRuledOut = isRebuildRuledOut(for: version, of: job.id)
        if key == .runnerUp { return isRuledOut ? .lost(remakeAt: nil) : .remake }
        // Only another change of quality makes a previous version again.
        let canBeAsked = version.preset != row.rowPreset && !isRuledOut
            && !isFutileAttempt(job.id, at: version.preset)
        return .lost(remakeAt: canBeAsked ? version.preset : nil)
    }

    /// Whether this is a rebuilt scan and the file's own setting has turned the rebuild off since.
    func isRebuildRuledOut(for version: FileVersion, of id: ToolJob.ID) -> Bool {
        version.variant == .mrc && overrides[id]?.rebuildScan == false
    }
}
