// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// A length of time in the units a person would say it in, never a long run of seconds.
enum DurationText {
    /// For tight places: "45 s", "4 min", "1 h 5 min".
    static func short(_ seconds: Int) -> String {
        guard seconds >= 60 else { return "\(seconds) s" }
        let (hours, minutes) = split(seconds)
        guard hours > 0 else { return "\(minutes) min" }
        return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) min"
    }

    /// In words: "1 second", "4 minutes", "1 hour 5 minutes".
    static func spoken(_ seconds: Int) -> String {
        guard seconds >= 60 else { return QueueByteFormat.count(seconds, "second") }
        let (hours, minutes) = split(seconds)
        guard hours > 0 else { return QueueByteFormat.count(minutes, "minute") }
        let whole = QueueByteFormat.count(hours, "hour")
        return minutes == 0 ? whole : "\(whole) \(QueueByteFormat.count(minutes, "minute"))"
    }

    /// Rounded to the minute before splitting, so it can never read "60 min".
    private static func split(_ seconds: Int) -> (hours: Int, minutes: Int) {
        let minutes = (seconds + 30) / 60
        return (minutes / 60, minutes % 60)
    }
}
