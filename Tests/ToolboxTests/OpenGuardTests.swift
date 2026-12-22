// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class OpenGuardTests: XCTestCase {

    func testAFileWithNoReadPermissionIsNotReportedAsDamaged() throws {
        let url = try Fixtures.bornDigitalPDF(pages: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }

        XCTAssertThrowsError(try OpenGuard.inspect(url)) {
            XCTAssertEqual($0 as? OpenGuardError, .notAllowed)
        }
    }
}
