// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
import SwiftUI

/// The batch Quality popover (handoff screen 04): three presets, each priced for the actual
/// queue, with Balanced marked RECOMMENDED. Selecting a row sets the batch preset directly —
/// the same `model.preset` the Ready screen's chip suffix already shows.
struct QualityPopover: View {
    @ObservedObject var model: QueueViewModel

    static let width: CGFloat = 400

    var body: some View {
        Self.presetList(rows: Self.rows(for: model), selected: model.preset) { model.preset = $0 }
            // A finished file is priced only while something shows the figures.
            .onAppear { model.priceFinishedRows() }
            .onDisappear { model.stopPricingFinished() }
    }

    /// Takes the rows ready-made, so each file's size is read once per redraw, not once per preset.
    static func presetList(rows: [RowInput], selected: CompressPreset,
                           select: @escaping (CompressPreset) -> Void) -> some View {
        PopoverChrome(width: width) {
            VStack(spacing: 1) {
                ForEach(CompressPreset.allCases) { preset in
                    RadioRow(
                        title: preset.title,
                        subtitle: subtitle(for: preset),
                        isSelected: selected == preset,
                        trailingValue: totalText(rows: rows, candidate: preset),
                        badge: preset == .balanced ? "RECOMMENDED" : nil,
                        action: { select(preset) }
                    )
                }
            }
            .padding(6)
        }
    }

    /// Every row Start would compress at one quality or another, with its own override preset
    /// (nil = follows the batch) and its analysis, decoupled from `ToolJob` so the pure total below
    /// is directly testable. That leaves out a locked, damaged or skipped file, and counts a
    /// finished one at every quality: at the size it has where that quality would not run it again.
    static func rows(for model: QueueViewModel) -> [RowInput] {
        model.jobs.compactMap { job -> RowInput? in
            let isWaiting = QueueRowPartition.classify(job: job, inspections: model.inspections,
                                                       skipped: model.skippedRows) == .cleanPending
            let runsAt = CompressPreset.allCases.filter {
                if isWaiting { return true }
                if case .armed = model.recompressState(for: job, batch: $0) { return true }
                return false
            }
            let finished = !isWaiting && model.hasQualityToChange(job) ? model.versions(for: job) : nil
            guard finished != nil || !runsAt.isEmpty else { return nil }
            let analysis = model.analysis(for: job)
            let current = finished.map { $0.shipped?.bytes ?? $0.originalBytes }
            var estimates = analysis?.estimates
            var unclear: Set<CompressPreset> = []
            // A finished file is priced as the change screen prices it.
            if let current {
                estimates = estimates.map { raw in
                    Dictionary(uniqueKeysWithValues: raw.compactMap { quality, estimate in
                        switch model.forecast(for: job, at: quality) {
                        case .bytes(let bytes):
                            return (quality, SizeEstimate(predictedBytes: bytes, isFallback: estimate.isFallback))
                        case .notSmaller:
                            return (quality, SizeEstimate(predictedBytes: current, isFallback: estimate.isFallback))
                        case .unclear:
                            unclear.insert(quality)
                            return nil
                        case nil: return nil
                        }
                    })
                }
            }
            return RowInput(overridePreset: model.overrides[job.id]?.preset,
                            estimates: estimates,
                            inputBytes: fileSize(of: job.url),
                            isEstimating: analysis?.isFinal != true,
                            // A finished file without its original cannot be made again.
                            runsAt: current != nil && model.isOriginalMissing(for: job) ? [] : Set(runsAt),
                            currentBytes: current,
                            unclear: unclear)
        }
    }

    private static func fileSize(of url: URL) -> Int? {
        // A link reports its own size, not that of the file it points to.
        (try? url.canonical.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    struct RowInput {
        let overridePreset: CompressPreset?
        let estimates: [CompressPreset: SizeEstimate]?
        var inputBytes: Int? = nil
        /// An estimate missing now may still come.
        var isEstimating = false
        /// The batch qualities at which Start would compress this file.
        var runsAt = Set(CompressPreset.allCases)
        /// The size of a finished file, which it keeps at a quality that would not run it again.
        var currentBytes: Int? = nil
        /// Qualities whose outcome cannot be told.
        var unclear: Set<CompressPreset> = []
    }

    /// The right-aligned total for one candidate preset, "as if the whole batch ran there" —
    /// except a row that overrides its OWN preset never moves off it (spec §6.1): the override
    /// always wins, regardless of which row the popover is asking about. Nil when any row has no
    /// estimate: a sum without it would read as the whole batch.
    static func batchTotal(rows: [RowInput], candidate: CompressPreset) -> Int? {
        var total = 0
        for row in rows {
            guard row.runsAt.contains(candidate) else {
                total += row.currentBytes ?? 0
                continue
            }
            // Left out: `totalText` says how many.
            if row.unclear.contains(row.overridePreset ?? candidate) { continue }
            guard let estimate = row.estimates?[row.overridePreset ?? candidate] else { return nil }
            total += estimate.predictedBytes
        }
        return total
    }

    /// The predicted total, "Estimating…" while a figure it needs may still come, or the files' own
    /// size, marked "total", when it cannot be predicted. A dash when there is nothing to add up, a
    /// size cannot be read, or a file is priced at another quality and not yet at this one.
    static func totalText(rows: [RowInput], candidate: CompressPreset) -> String {
        var rows = rows.filter { $0.runsAt.contains(candidate) || $0.currentBytes != nil }
        guard !rows.isEmpty else { return "—" }
        let count = rows.count
        rows.removeAll { $0.runsAt.contains(candidate) && $0.unclear.contains($0.overridePreset ?? candidate) }
        let unclear = count - rows.count
        guard !rows.isEmpty else { return "Not known" }
        if let predicted = batchTotal(rows: rows, candidate: candidate) {
            let total = QueueByteFormat.string(predicted)
            return unclear == 0 ? total : "\(total) + \(unclear) not known"
        }
        let running = rows.filter { $0.runsAt.contains(candidate) }
        if running.contains(where: { $0.isEstimating && $0.estimates?[$0.overridePreset ?? candidate] == nil }) {
            return "Estimating…"
        }
        // The files' own size would read as "this quality shrinks nothing".
        if running.contains(where: {
            $0.estimates?.isEmpty == false && $0.estimates?[$0.overridePreset ?? candidate] == nil
        }) {
            return "—"
        }
        let sizes = rows.compactMap { $0.runsAt.contains(candidate) ? $0.inputBytes : $0.currentBytes }
        guard sizes.count == rows.count else { return "—" }
        let total = "\(QueueByteFormat.string(sizes.reduce(0, +))) total"
        return unclear == 0 ? total : "\(total) + \(unclear) not known"
    }

    /// Copy verbatim from the handoff (screen 04).
    static func subtitle(for preset: CompressPreset) -> String {
        switch preset {
        case .smallestSize: return "For email limits. Photographs soften."
        case .balanced: return "Indistinguishable on screen."
        case .maximumQuality: return "Safe to print at full size."
        }
    }

}

#Preview("QualityPopover") {
    let model = QueueViewModel(engine: nil)
    return QualityPopover(model: model)
        .padding(60)
        .background(Theme.Colors.background)
}
