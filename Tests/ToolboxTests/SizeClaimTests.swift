// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class SizeClaimTests: XCTestCase {

    func testAnEstimateIsAFigureOnlyWellUnderTheOriginalAndOtherwiseTheOriginalsSize() {
        for original in [1, 7, 21_417, 5_000_000_000] {
            let sizes = [0, 1, 50, 84, 85, 86, 99, 100, 101, 300].map { original * $0 / 100 }
            for estimate in sizes {
                for scaled in sizes {
                    let what = "estimate \(estimate), scaled \(scaled), original \(original)"
                    switch SizeClaim(estimate: estimate, scaled: scaled, original: original) {
                    case .about(let bytes):
                        XCTAssertEqual(bytes, scaled, what)
                        XCTAssertLessThan(Double(max(estimate, scaled)), Double(original) * 0.85, what)
                    case .atMost(let bytes):
                        XCTAssertEqual(bytes, original, what)
                        XCTAssertGreaterThanOrEqual(Double(max(estimate, scaled)), Double(original) * 0.85, what)
                    case .exact: XCTFail("nothing is made yet: \(what)")
                    }
                }
            }
        }
    }

    func testEveryClaimIsSpokenInWords() {
        let claims: [SizeClaim] = [.exact(2_000_000), .about(2_000_000), .atMost(2_000_000)]
        XCTAssertEqual(claims.map { QueueRowsView.spokenSize($0.text) },
                       ["2 megabytes", "about 2 megabytes", "at most 2 megabytes"])
        var total = SizeTotal()
        total.add(.about(400_000))
        total.add(.atMost(600_000))
        XCTAssertEqual(QueueRowsView.spokenSize(total.text), "up to about 1 megabyte")
    }
}
