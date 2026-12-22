// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What the person has done to the list of the Change quality screen: the search, the filter, the
/// order and the ticks. None of it reaches the queue.
struct ChangeQualityList: Equatable {
    enum Show: CaseIterable {
        case all, changing, staying

        var title: String {
            switch self {
            case .all: return "All files"
            case .changing: return "Files that change"
            case .staying: return "Files that stay"
            }
        }
    }

    enum Order: CaseIterable {
        case added, largest

        var title: String {
            switch self {
            case .added: return "In the order you added them"
            case .largest: return "Largest first"
            }
        }
    }

    /// The tick for all of the listed files.
    enum Mark: Equatable { case none, some, all }

    var query = ""
    var show = Show.all
    var order = Order.added
    /// Kept rather than the ticked ones, so that every file starts ticked.
    private(set) var unticked: Set<ToolJob.ID> = []
    /// Where a run of ticks starts from: the row last clicked.
    private var anchor: ToolJob.ID?

    func ticked(of ids: [ToolJob.ID]) -> Set<ToolJob.ID> { Set(ids).subtracting(unticked) }

    func shown(_ rows: [QualityChange.Row]) -> [QualityChange.Row] {
        let found = rows.filter { row in
            (query.isEmpty || row.name.localizedStandardContains(query))
                && (show == .all || row.outcome.changes == (show == .changing))
        }
        guard order == .largest else { return found }
        return found.enumerated().sorted {
            ($1.element.currentBytes, $0.offset) < ($0.element.currentBytes, $1.offset)
        }.map(\.element)
    }

    mutating func setTicked(_ ticked: Bool, _ ids: [ToolJob.ID]) {
        if ticked { unticked.subtract(ids) } else { unticked.formUnion(ids) }
    }

    /// Turns one row's tick over. With `extending`, every row from the last one clicked to this one
    /// takes the same tick.
    mutating func click(_ id: ToolJob.ID, extending: Bool, among shownIDs: [ToolJob.ID]) {
        var run = [id]
        if extending, let anchor, let from = shownIDs.firstIndex(of: anchor),
           let to = shownIDs.firstIndex(of: id) {
            run = Array(shownIDs[min(from, to)...max(from, to)])
        }
        setTicked(unticked.contains(id), run)
        anchor = id
    }

    func mark(of shownIDs: [ToolJob.ID]) -> Mark {
        let off = shownIDs.filter(unticked.contains).count
        if off == shownIDs.count { return .none }
        return off == 0 ? .all : .some
    }

    mutating func toggleAll(_ shownIDs: [ToolJob.ID]) {
        setTicked(mark(of: shownIDs) != .all, shownIDs)
    }

    /// Whether there was a search to clear.
    mutating func clearSearch() -> Bool {
        guard !query.isEmpty else { return false }
        query = ""
        return true
    }

    /// The card an arrow key moves to, going round at either end.
    static func quality(_ steps: Int, from current: CompressPreset) -> CompressPreset {
        let all = CompressPreset.allCases
        let index = all.firstIndex(of: current) ?? 0
        return all[(index + steps + all.count) % all.count]
    }
}
