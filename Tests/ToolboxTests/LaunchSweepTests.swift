// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class LaunchSweepTests: XCTestCase {

    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporary)
    }

    private func make(_ names: [String]) throws {
        for name in names {
            try FileManager.default.createDirectory(at: temporary.appendingPathComponent(name),
                                                    withIntermediateDirectories: true)
        }
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: temporary.appendingPathComponent(name).path)
    }

    func testOnlyToolboxsOwnLeftoversAreRemoved() throws {
        let id = UUID().uuidString
        let leftovers = ["Toolbox/\(id)", "toolbox-gs-\(id)", "Toolbox-update-\(id)"]
        let others = ["Toolbox/notes", "toolbox-gs-notes", "Toolbox-update-notes", id, "other-\(id)"]
        try make(leftovers + others)

        LaunchSweep.sweep(temporary, createdBefore: Date(timeIntervalSinceNow: 60))

        XCTAssertEqual(leftovers.filter(exists), [])
        XCTAssertEqual(others.filter(exists), others)
    }

    func testFoldersMadeSinceLaunchAreKept() throws {
        let name = "toolbox-gs-\(UUID().uuidString)"
        try make([name])

        LaunchSweep.sweep(temporary, createdBefore: Date(timeIntervalSinceNow: -60))

        XCTAssertTrue(exists(name))
    }
}
