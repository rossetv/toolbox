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

    var body: some View {
        PopoverChrome(width: 330) {
            VStack(spacing: 1) {
                ForEach(CompressPreset.allCases) { preset in
                    RadioRow(
                        title: preset.title,
                        subtitle: Self.subtitle(for: preset),
                        isSelected: model.preset == preset,
                        trailingValue: Self.totalText(rows: rows, candidate: preset),
                        badge: preset == .balanced ? "RECOMMENDED" : nil,
                        showsUnselectedIndicator: false,
                        action: { model.preset = preset }
                    )
                }
            }
            .padding(6)
        }
    }

    /// Every row's own override preset (nil = follows the batch) plus its analysis, decoupled
    /// from `ToolJob` so the pure total below is directly testable.
    private var rows: [RowInput] {
        model.jobs.map { RowInput(overridePreset: model.overrides[$0.id]?.preset,
                                  estimates: model.analysis(for: $0)?.estimates,
                                  inputBytes: QueueByteFormat.size(of: $0.url)) }
    }

    struct RowInput {
        let overridePreset: CompressPreset?
        let estimates: [CompressPreset: SizeEstimate]?
        var inputBytes: Int? = nil
    }

    /// The right-aligned total for one candidate preset, "as if the whole batch ran there" —
    /// except a row that overrides its OWN preset never moves off it (spec §6.1): the override
    /// always wins, regardless of which row the popover is asking about. Nil when any row has no
    /// estimate: a sum without it would read as the whole batch.
    static func batchTotal(rows: [RowInput], candidate: CompressPreset) -> Int? {
        var total = 0
        for row in rows {
            guard let estimate = row.estimates?[row.overridePreset ?? candidate] else { return nil }
            total += estimate.predictedBytes
        }
        return total
    }

    /// The predicted total, or the files' own size, marked "total", while it cannot be predicted.
    static func totalText(rows: [RowInput], candidate: CompressPreset) -> String {
        if let predicted = batchTotal(rows: rows, candidate: candidate) {
            return QueueByteFormat.string(predicted)
        }
        let before = rows.compactMap(\.inputBytes).reduce(0, +)
        return "\(QueueByteFormat.string(before)) total"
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
