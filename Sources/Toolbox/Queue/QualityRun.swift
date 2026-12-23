// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// One change of quality: what it was for, and how each file it set out to change was before it.
struct QualityRun: Equatable {
    struct Before: Equatable {
        /// Nil when the row was switched back to its original.
        let quality: CompressPreset?
        let bytes: Int
    }

    /// Where a finished file stands in the change.
    enum Standing: Equatable {
        case waiting, remaking, changed, noSmaller, failed
        /// A stop came first.
        case notReached
        /// It was left out, or has another version in use again.
        case stayed
    }

    let target: CompressPreset
    private(set) var before: [ToolJob.ID: Before]
    /// Every file in the list when it was asked for, those it was not to change too.
    let listed: Set<ToolJob.ID>

    init(target: CompressPreset, files: [QualityChange.File], listed: [ToolJob.ID]) {
        self.target = target
        self.listed = Set(listed)
        before = Dictionary(uniqueKeysWithValues: files.map {
            ($0.id, Before(quality: $0.quality, bytes: $0.currentBytes))
        })
    }

    /// With more files. One it has already stays as it was before the change.
    func adding(_ files: [QualityChange.File]) -> QualityRun {
        var run = self
        run.before.merge(QualityRun(target: target, files: files, listed: []).before) { first, _ in first }
        return run
    }

    /// Nil once none of its files are left.
    func keeping(_ isKept: (ToolJob.ID) -> Bool) -> QualityRun? {
        var run = self
        run.before = before.filter { isKept($0.key) }
        return run.before.isEmpty ? nil : run
    }
}

extension QueueViewModel {
    /// The finished files another quality could be made of, in list order, as facts. This looks at
    /// the disk for each: take it when a view opens or the app comes forward, never as it draws.
    func qualityFiles(only ids: Set<ToolJob.ID>? = nil) -> [QualityChange.File] {
        jobs.compactMap { job -> QualityChange.File? in
            guard ids?.contains(job.id) != false, hasQualityToChange(job),
                  let row = versions(for: job) else { return nil }
            // The original, delivered or left, carries the row's quality but was never made at it.
            let quality = row.madeAt
            let own = overrides[job.id]?.preset
            var file = QualityChange.File(id: job.id, name: job.url.lastPathComponent,
                                          currentBytes: row.shipped?.bytes ?? row.originalBytes,
                                          quality: quality)
            file.pageCount = pageCount(for: job)
            file.ownQuality = own
            file.held = held(row, original: job.url)
            file.tried = Set(CompressPreset.allCases.filter { isFutileAttempt(job.id, at: $0) })
            file.isOriginalMissing = isOriginalMissing(for: job)
            // Only the compressing was timed, so a file that is read as well has no honest figure.
            if !effectiveVerbs(for: job.id).ocr, let pages = file.pageCount {
                file.seconds = measuredPageRate(for: job.id).map { $0 * Double(pages) }
            }
            return priced(file, job)
        }
    }

    /// The same files with the sizes known by now, without looking at the disk.
    func repriced(_ files: [QualityChange.File]) -> [QualityChange.File] {
        let listed = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        return files.map { file in listed[file.id].map { priced(file, $0) } ?? file }
    }

    /// What giving the ticked files `target` would do, by the rules `changeQuality` goes by.
    func qualityChange(of files: [QualityChange.File], to target: CompressPreset?,
                       ticked: Set<ToolJob.ID>) -> QualityChange {
        QualityChange(files: files, picked: target, ticked: ticked, lanes: lanes,
                      isUpdating: isUpdatingNow)
    }

    private func priced(_ file: QualityChange.File, _ job: ToolJob) -> QualityChange.File {
        var file = file
        file.isPricing = isPricing(job.id)
        file.estimates = [:]
        file.notSmaller = []
        file.unclear = []
        guard !file.isOriginalMissing else { return file }
        for quality in CompressPreset.allCases {
            switch forecast(for: job, at: quality) {
            case .bytes(let bytes): file.estimates[quality] = bytes
            case .notSmaller: file.notSmaller.insert(quality)
            case .unclear: file.unclear.insert(quality)
            case nil: break
            }
        }
        return file
    }

    /// The version kept from earlier, while it is on disk and of the same document as the file in use.
    func keptVersion(of row: RowVersions, original: URL) -> FileVersion? {
        // A copy of the original carries the row's quality but was never compressed at it.
        guard let kept = row.previous, kept.variant != .original,
              FileManager.default.fileExists(atPath: kept.url.path),
              !kept.isFromAnotherOriginal(than: FileStamp(original)),
              // Which still shows when the original itself has gone.
              !kept.isFromAnotherOriginal(than: row.shipped?.source) else { return nil }
        return kept
    }

    /// The same, while there is a delivered file to swap it with.
    private func held(_ row: RowVersions, original: URL) -> QualityChange.Held? {
        guard let shipped = row.shipped, FileManager.default.fileExists(atPath: shipped.url.path),
              let kept = keptVersion(of: row, original: original) else { return nil }
        return QualityChange.Held(quality: kept.preset, bytes: kept.bytes)
    }
}
