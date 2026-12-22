// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Facts the screen reads that the view model does not record yet. Each answers "none".
extension QueueViewModel {
    /// Waiting rows a stopped run left behind.
    var stoppedRows: Set<ToolJob.ID> { [] }
    var lastRunSeconds: Double? { nil }
    /// True from Cancel until the run has unwound.
    var isStopping: Bool { false }
    /// Finished rows Start would still read.
    var unreadRows: Set<ToolJob.ID> { [] }
}
