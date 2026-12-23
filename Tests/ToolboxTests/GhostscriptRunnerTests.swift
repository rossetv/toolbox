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

    /// Pipe ends this process holds open; files and sockets the host app opens meanwhile don't count.
    private func openPipes() -> Int {
        (0..<getdtablesize()).filter { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
        }.count
    }

    /// How much waits to be read in each pipe of this process.
    private func unreadInPipes() -> [off_t] {
        (0..<getdtablesize()).compactMap { descriptor in
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { return nil }
            return info.st_size
        }
    }

    /// Runs gs until it is printing, then lets `end` finish a run that would otherwise never do so.
    private func runForever(_ runner: GhostscriptRunner,
                            end: @escaping (Task<ProcessResult, Error>) -> Void) async -> Error? {
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        let run = Task {
            defer { tick.finish() }
            return try await runner.run(arguments: ["-dNODISPLAY", "-c", "(Page 1) = flush {} loop"],
                                        readPaths: [], writePaths: [],
                                        onProgress: { _ in tick.yield() })
        }
        for await _ in ticks {
            end(run)
            break
        }
        do {
            _ = try await run.value
            return nil
        } catch {
            return error
        }
    }

    func testRunsThatSucceedFailOrNeverLaunchGiveTheirPipesBackAtOnce() async throws {
        let runner = try GhostscriptRunner()
        let before = openPipes()

        for _ in 0..<20 {
            let done = try await runner.run(arguments: ["-q", "-dNODISPLAY", "-c", "(out) = quit"],
                                            readPaths: [], writePaths: [])
            XCTAssertEqual(done.exitCode, 0, done.stderr)
            XCTAssertEqual(done.stdout, "out\n")

            let failed = try await runner.run(arguments: ["-sDEVICE=nosuchdevice"],
                                              readPaths: [], writePaths: [])
            XCTAssertNotEqual(failed.exitCode, 0)
            XCTAssertTrue((failed.stdout + failed.stderr).contains("nosuchdevice"))

            do {
                // Longer than the system lets a command line be.
                _ = try await runner.run(arguments: [String(repeating: "x", count: 2_000_000)],
                                         readPaths: [], writePaths: [])
                XCTFail("expected the launch to fail")
            } catch GhostscriptError.launchFailed {}
        }

        XCTAssertLessThan(openPipes() - before, 10)
    }

    func testCancelledRunsGiveTheirPipesBackAtOnce() async throws {
        let runner = try GhostscriptRunner()
        let before = openPipes()

        for _ in 0..<10 {
            let error = await runForever(runner) { $0.cancel() }
            XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
        }

        XCTAssertLessThan(openPipes() - before, 10)
    }

    func testTimedOutRunsGiveTheirPipesBackAtOnce() async throws {
        let runner = try GhostscriptRunner(wallClockTimeout: 0.5)
        let before = openPipes()

        for _ in 0..<6 {
            do {
                _ = try await runner.run(arguments: ["-dNODISPLAY", "-c", "{} loop"],
                                         readPaths: [], writePaths: [])
                XCTFail("expected the run to time out")
            } catch GhostscriptError.timedOut {}
        }

        XCTAssertLessThan(openPipes() - before, 6)
    }

    func testAScriptIsReadButNothingItMakesGhostscriptSayIsReturned() async throws {
        var pages: [Int] = []
        let result = try await GhostscriptRunner().run(
            arguments: ["-dNODISPLAY", "-f", "-"],
            script: Data("(Page 1) = flush (madeup-secret) = (madeup-secret) nosuchoperator\n".utf8),
            readPaths: [], writePaths: [], onProgress: { pages.append($0) })
        XCTAssertEqual(pages, [1])
        XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout + result.stderr, "")
    }

    func testAFullDiskIsStillToldFromTheOutputOfAScript() async throws {
        let result = try await GhostscriptRunner().run(
            arguments: ["-dNODISPLAY", "-f", "-"],
            script: Data("(madeup-secret \(GhostscriptRunner.cutShortMessage)) print flush (%stderr) (w) file dup ".utf8)
                + Data("(madeup-secret \(GhostscriptRunner.cutShortMessage)) writestring flushfile quit\n".utf8),
            readPaths: [], writePaths: [])
        XCTAssertEqual(result.stderr, GhostscriptRunner.cutShortMessage)
    }

    /// Neither may a script stop the app, which would wait for ever or end with SIGPIPE.
    func testAScriptThatIsNotReadIsDroppedWithItsPipe() async throws {
        let runner = try GhostscriptRunner()
        // No other pipe of the process holds just as much. One that was full is told by that alone.
        let size: off_t = 4099

        for _ in 0..<10 {
            let unread = try await runner.run(arguments: ["-dNODISPLAY", "-c", "quit"],
                                              script: Data(repeating: 0x20, count: Int(size)), readPaths: [], writePaths: [])
            XCTAssertEqual(unread.exitCode, 0)
            let failed = try await runner.run(arguments: ["-sDEVICE=nosuchdevice"],
                                              script: Data(repeating: 0x20, count: Int(size)), readPaths: [], writePaths: [])
            XCTAssertNotEqual(failed.exitCode, 0)

            for (argument, script) in [(String(repeating: "x", count: 2_000_000), Int(size)), ("-", 2_000_000)] {
                do {
                    _ = try await runner.run(arguments: [argument], script: Data(repeating: 0x20, count: script),
                                             readPaths: [], writePaths: [])
                    XCTFail("expected the launch to fail")
                } catch GhostscriptError.launchFailed {}
            }
        }

        XCTAssertEqual(unreadInPipes().filter { $0 == size || $0 >= 16_384 }, [])
    }

    func testARunAfterGhostscriptHasGoneSaysToReopenTheApp() async throws {
        let gs = FileManager.default.temporaryDirectory.appendingPathComponent("gs-\(UUID().uuidString)")
        XCTAssertTrue(FileManager.default.createFile(atPath: gs.path, contents: Data(),
                                                     attributes: [.posixPermissions: 0o755]))
        defer { try? FileManager.default.removeItem(at: gs) }
        let runner = try GhostscriptRunner(gsURL: gs)
        try FileManager.default.removeItem(at: gs)

        do {
            _ = try await runner.run(arguments: [], readPaths: [], writePaths: [])
            XCTFail("expected the run to be refused")
        } catch GhostscriptError.binaryNotFound {
            let words = GhostscriptError.binaryNotFound.localizedDescription
            XCTAssertTrue(words.contains("Quit and reopen"), words)
        }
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
