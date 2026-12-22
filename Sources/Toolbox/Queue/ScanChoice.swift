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
        if let saved = defaults.string(forKey: key) { return ScanPreference(rawValue: saved) ?? .ask }
        return defaults.bool(forKey: rebuildWithoutAskingKey) ? .sharpText : .ask
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.key)
        defaults.removeObject(forKey: Self.rebuildWithoutAskingKey)
    }
}
