// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// The single classification of a queue row that every "does this row need attention" consumer
/// must agree on: a skipped row is resolved, whether it failed or has a problem, and anything that
/// forgets that counts it as needing attention for ever.
enum QueueRowPartition: Equatable {
    /// A run-time terminal success (`.done`).
    case delivered
    /// A run-time terminal failure (`.failed`) the user has not skipped — still needs attention.
    case failedActionable
    /// A run-time terminal failure the user has skipped — resolved-by-skip, same as a skipped
    /// problem row.
    case failedSkipped
    /// An add-time inspection problem (locked/missing/unreadable) on a still-queued row, not yet
    /// skipped or fixed — needs attention.
    case problemUnresolved
    /// An add-time inspection problem the user has skipped — resolved-by-skip; the row stays
    /// `.queued` forever and never joins a run.
    case problemSkipped
    /// A queued/analysing row with no inspection problem — real, runnable work.
    case cleanPending
    /// A queued/analysing row with no inspection problem that the user skipped anyway — parked,
    /// not runnable (never joins a run, same as `.problemSkipped`) and not attention-needing.
    case cleanSkipped
    /// `.running` — unreachable once the caller has already checked `isRunning`, kept here only
    /// for exhaustiveness at the row level.
    case transient

    /// Classifies one row given the inspection and skip state every consumer already carries.
    static func classify(job: ToolJob, inspections: [ToolJob.ID: RowInspection],
                         skipped: Set<ToolJob.ID>) -> QueueRowPartition {
        switch job.state {
        case .done:
            return .delivered
        case .failed:
            return skipped.contains(job.id) ? .failedSkipped : .failedActionable
        case .queued, .analysing:
            if inspections[job.id]?.problem != nil {
                return skipped.contains(job.id) ? .problemSkipped : .problemUnresolved
            }
            return skipped.contains(job.id) ? .cleanSkipped : .cleanPending
        case .running:
            return .transient
        }
    }
}
