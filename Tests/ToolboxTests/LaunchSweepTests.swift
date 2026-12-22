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

    private func app(_ pid: pid_t, _ bundleID: String?) -> (pid: pid_t, bundleID: String?) {
        (pid, bundleID)
    }

    private func sweep(launchedAt launch: Date = Date(timeIntervalSinceNow: 60),
                       running: () -> [(pid: pid_t, bundleID: String?)] = { [] }) {
        LaunchSweep.sweep(temporary, launchedAt: launch, me: 1, running: running)
    }

    func testOnlyToolboxsOwnLeftoversAreRemoved() throws {
        let id = UUID().uuidString
        let leftovers = ["Toolbox/\(id)", "toolbox-gs-\(id)", "Toolbox-update-\(id)"]
        let others = ["Toolbox/notes", "toolbox-gs-notes", "Toolbox-update-notes", id, "other-\(id)"]
        try make(leftovers + others)

        sweep()

        XCTAssertEqual(leftovers.filter(exists), [])
        XCTAssertEqual(others.filter(exists), others)
    }

    func testAFolderLeftJustBeforeTheLaunchGoesAndOneChangedSinceStays() throws {
        let launch = Date(timeIntervalSince1970: 1_800_000_000)
        let left = "toolbox-gs-\(UUID().uuidString)"
        let since = "toolbox-gs-\(UUID().uuidString)"
        try make([left, since])
        for (name, offset) in [(left, -60.0), (since, 60.0)] {
            // Both created long ago: it is the last change that counts.
            try FileManager.default.setAttributes(
                [.creationDate: launch - 3600, .modificationDate: launch + offset],
                ofItemAtPath: temporary.appendingPathComponent(name).path)
        }

        sweep(launchedAt: launch)

        XCTAssertFalse(exists(left))
        XCTAssertTrue(exists(since))
    }

    func testNothingIsRemovedWhileAnyOtherCopyRuns() throws {
        let name = "toolbox-gs-\(UUID().uuidString)"
        try make([name])

        for other in ["com.toolbox.app", "com.toolbox.app.dev", "com.toolbox.app.devE"] {
            sweep { [app(2, other)] }

            XCTAssertTrue(exists(name), other)
        }
    }

    func testThisProcessAndOtherAppsDoNotStopTheSweep() throws {
        let name = "toolbox-gs-\(UUID().uuidString)"
        try make([name])

        sweep {
            [app(1, "com.toolbox.app"), app(2, "com.toolbox.apple"), app(3, "com.example.other"), app(4, nil)]
        }

        XCTAssertFalse(exists(name))
    }

    func testACopyThatStartsDuringTheSweepStopsIt() throws {
        let names = (0..<2).map { _ in "toolbox-gs-\(UUID().uuidString)" }
        try make(names)
        var looks = 0

        sweep {
            looks += 1
            return looks == 1 ? [] : [app(2, "com.toolbox.app")]
        }

        XCTAssertEqual(names.filter(exists).count, 1)
    }
}
