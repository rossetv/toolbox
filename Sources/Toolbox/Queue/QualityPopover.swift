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
                        showsUnselectedIndicator: false,
                        action: { select(preset) }
                    )
                }
            }
            .padding(6)
        }
    }

    /// Every pending row's own override preset (nil = follows the batch) plus its analysis,
    /// decoupled from `ToolJob` so the pure total below is directly testable. A finished row is
    /// not run again, so it has no part in the total.
    static func rows(for model: QueueViewModel) -> [RowInput] {
        model.pendingJobs.map { RowInput(overridePreset: model.overrides[$0.id]?.preset,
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
    /// A dash when there is nothing to add up, or a size cannot be read.
    static func totalText(rows: [RowInput], candidate: CompressPreset) -> String {
        guard !rows.isEmpty else { return "—" }
        if let predicted = batchTotal(rows: rows, candidate: candidate) {
            return QueueByteFormat.string(predicted)
        }
        let sizes = rows.compactMap(\.inputBytes)
        guard sizes.count == rows.count else { return "—" }
        return "\(QueueByteFormat.string(sizes.reduce(0, +))) total"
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
