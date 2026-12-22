// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class GhostscriptRunnerTests: XCTestCase {

    /// The priority asked for, not the one granted: the test run itself may be held at a low one.
    private struct Priorities: Equatable {
        var launchingThread: qos_class_t?
        var offloadedThread: qos_class_t?
    }

    private func priorities() async throws -> Priorities {
        let runner = try GhostscriptRunner()
        var seen = Priorities()
        // Page ticks arrive on the thread that launched gs, so printing a marker shows its priority.
        let result = try await runner.run(arguments: ["-dNODISPLAY", "-c", "(Page 1) = flush quit"],
                                          readPaths: [], writePaths: [],
                                          onProgress: { _ in seen.launchingThread = qos_class_self() })
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        seen.offloadedThread = try await offloadBlocking { qos_class_self() }
        return seen
    }

    func testEngineWorkRunsAtTheLoweredPriorityOnlyInsideItsScope() async throws {
        let lowered = try await EngineWork.$qos.withValue(.utility) { try await priorities() }
        XCTAssertEqual(lowered, Priorities(launchingThread: QOS_CLASS_UTILITY,
                                           offloadedThread: QOS_CLASS_UTILITY))

        let normal = try await priorities()
        XCTAssertEqual(normal, Priorities(launchingThread: QOS_CLASS_USER_INITIATED,
                                          offloadedThread: QOS_CLASS_USER_INITIATED))
    }

    func testTheChildIsGivenThePriorityOfTheRun() throws {
        let runner = try GhostscriptRunner()
        func priority(_ qos: DispatchQoS.QoSClass) -> QualityOfService {
            runner.makeProcess(profile: "", arguments: [],
                               scratchDir: FileManager.default.temporaryDirectory, qos: qos)
                .qualityOfService
        }

        XCTAssertEqual(priority(.utility), .utility)
        XCTAssertEqual(priority(.userInitiated), .userInitiated)
    }
}
