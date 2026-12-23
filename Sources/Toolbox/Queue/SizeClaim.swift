// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What can be said of the size a file would have at a quality, before it is made there.
enum SizeClaim: Equatable, Sendable {
    /// A size it has: made and kept already, or its size now where nothing would be made.
    case exact(Int)
    /// A rough figure.
    case about(Int)
    /// The original's size, or that of a larger file in use. A run delivers only what is smaller
    /// than the original, or leaves the file in use, so neither gives anything above this.
    case atMost(Int)
    /// The same, where the run also adds text: that goes on top, so this is no limit.
    case atMostBeforeText(Int)

    /// - Parameters:
    ///   - estimate: what the sample gave.
    ///   - scaled: the same, corrected by what the file's last run did against its own estimate.
    ///   - original: the size of the file the estimate was made from.
    ///   - inUse: the size of the file a finished row has now, which is what stays if nothing is gained.
    init(estimate: Int, scaled: Int, original: Int, inUse: Int = 0, addsText: Bool) {
        // Nearer the original than an estimate's error, whether a run gains anything is anyone's guess.
        if max(estimate, scaled) * 100 < original * 85 {
            self = .about(scaled)
        } else {
            let most = max(original, inUse)
            self = addsText ? .atMostBeforeText(most) : .atMost(most)
        }
    }

    var bytes: Int {
        switch self {
        case .exact(let bytes), .about(let bytes), .atMost(let bytes), .atMostBeforeText(let bytes): return bytes
        }
    }

    /// The words that go with the figure.
    var caveat: String? {
        switch self {
        case .atMost: return "may stay as it is"
        case .atMostBeforeText: return "may stay as it is, or grow with its text"
        case .exact, .about: return nil
        }
    }

    /// The words no sign on the figure carries: "≤" says a file may stay as it is, none that it may grow.
    var textCaveat: String? {
        if case .atMostBeforeText = self { return caveat }
        return nil
    }

    var text: String {
        let size = QueueByteFormat.string(bytes)
        switch self {
        case .exact: return size
        case .about, .atMostBeforeText: return "\u{2248}\(size)"
        case .atMost: return "\u{2264}\(size)"
        }
    }
}

/// Claims added up.
struct SizeTotal: Equatable, Sendable {
    private(set) var bytes = 0
    /// Files that may come to less than they are counted at.
    private(set) var ceilings = 0
    private(set) var isRough = false
    /// Some files get text, which can take them above what they are counted at.
    private(set) var mayGrow = false

    mutating func add(_ claim: SizeClaim) {
        bytes += claim.bytes
        switch claim {
        case .exact: break
        case .about: isRough = true
        case .atMost: ceilings += 1
        case .atMostBeforeText:
            ceilings += 1
            isRough = true
            mayGrow = true
        }
    }

    /// Files with no estimate, which a total leaves out.
    static func leftOut(_ count: Int) -> String { "plus \(count) not known" }

    /// "up to about" with rough figures among the ceilings, which a run may exceed.
    var text: String {
        (ceilings > 0 ? "up to " : "") + (isRough ? "about " : "") + QueueByteFormat.string(bytes)
    }
}
