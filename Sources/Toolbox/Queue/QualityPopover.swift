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

    static let width: CGFloat = 440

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
                    let total = Self.total(rows: rows, candidate: preset)
                    RadioRow(
                        title: preset.title,
                        subtitle: subtitle(for: preset),
                        isSelected: selected == preset,
                        trailingValue: total.text,
                        trailingDetail: total.leftOut,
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
            let own = model.overrides[job.id]?.preset
            var claims: [CompressPreset: SizeClaim] = [:]
            for quality in CompressPreset.allCases {
                claims[quality] = model.forecast(for: job, at: quality)
            }
            var kept: [CompressPreset: Int] = [:]
            if let finished, let held = model.held(finished, original: job.url), held.quality != finished.madeAt {
                for quality in CompressPreset.allCases where (own ?? quality) == held.quality {
                    kept[quality] = held.bytes
                }
            }
            return RowInput(overridePreset: own,
                            claims: claims,
                            isEstimating: analysis?.isFinal != true || model.isPricing(job.id),
                            isPricedAlone: model.chosenAlone.contains(job.id),
                            // A finished file without its original cannot be made again.
                            runsAt: finished != nil && model.isOriginalMissing(for: job) ? [] : Set(runsAt),
                            currentBytes: finished.map { model.bytesInUse(job, $0) },
                            keptBytes: kept)
        }
    }

    struct RowInput {
        let overridePreset: CompressPreset?
        /// What a run would give, at each quality that has an estimate.
        let claims: [CompressPreset: SizeClaim]
        /// An estimate missing now may still come.
        var isEstimating = false
        /// Priced for the chosen quality alone, so a figure missing at another was never asked for.
        var isPricedAlone = false
        /// The batch qualities at which Start would compress this file.
        var runsAt = Set(CompressPreset.allCases)
        /// The size of a finished file, which it keeps at a quality that would not run it again.
        var currentBytes: Int? = nil
        /// The size of a version kept from earlier, at the batch qualities it would be put back for.
        var keptBytes: [CompressPreset: Int] = [:]

        /// Its own quality wins over `candidate`. Nil when it would run and has no estimate.
        fileprivate func claim(at candidate: CompressPreset) -> SizeClaim? {
            if let kept = keptBytes[candidate] { return .exact(kept) }
            guard runsAt.contains(candidate) else { return currentBytes.map { .exact($0) } }
            return claims[overridePreset ?? candidate]
        }
    }

    /// The total for one preset, "as if the whole batch ran there", and how many files with no
    /// estimate it leaves out. "Estimating…" while one may still come. A dash when there is
    /// nothing to add up, or a file priced for another quality alone has no figure for this one.
    static func total(rows: [RowInput], candidate: CompressPreset) -> (text: String, leftOut: String?) {
        let rows = rows.filter { $0.runsAt.contains(candidate) || $0.currentBytes != nil }
        guard !rows.isEmpty else { return ("—", nil) }
        let unknown = rows.filter { $0.claim(at: candidate) == nil }
        if unknown.contains(where: \.isEstimating) { return ("Estimating…", nil) }
        if unknown.contains(where: { $0.currentBytes == nil && $0.isPricedAlone && !$0.claims.isEmpty }) {
            return ("—", nil)
        }
        guard unknown.isEmpty || unknown.count < rows.filter({ $0.runsAt.contains(candidate) }).count else {
            return ("Not known", nil)
        }
        var total = SizeTotal()
        rows.compactMap { $0.claim(at: candidate) }.forEach { total.add($0) }
        return (total.text, unknown.isEmpty ? nil : SizeTotal.leftOut(unknown.count))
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
