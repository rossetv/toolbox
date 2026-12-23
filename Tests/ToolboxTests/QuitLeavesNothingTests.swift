// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// A quit while work is still going on. The stubbed engines never answer a cancel, as work does not
/// when the quit's time limit runs out, so only the quit itself can remove what they left.
@MainActor
final class QuitLeavesNothingTests: XCTestCase {
    private let fm = FileManager.default
    private var saved: WorkFiles!
    private var folder: URL!
    private var output: URL!
    private var records: URL!
    private let gate = Gate()

    override func setUp() async throws {
        folder = try Fixtures.uniqueURL("quit").canonical
        output = folder.appendingPathComponent("out", isDirectory: true)
        records = folder.appendingPathComponent("hidden-files", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        saved = WorkFiles.shared
        WorkFiles.shared = WorkFiles(records: records)
    }

    override func tearDown() async throws {
        await gate.open()
        WorkFiles.shared = saved
        try? fm.removeItem(at: folder)
    }

    private func model(engine: any Compressing, sampling: any Compressing) throws -> QueueViewModel {
        let estimator = CompressEstimator(engine: sampling, samples: Slots(count: 2), inspections: Slots(count: 4))
        let model = QueueViewModel(
            engine: engine, estimator: estimator,
            store: RunnerUpStore(rootOverride: folder.appendingPathComponent("cache")),
            history: HistoryStore(directory: folder.appendingPathComponent("history")),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "quit-\(UUID().uuidString)")))
        model.outputFolder = output
        return model
    }

    private func add(_ url: URL, to model: QueueViewModel) async throws -> ToolJob.ID {
        model.add([url])
        let id = try XCTUnwrap(model.jobs.last).id
        try await waitUntil(timeout: 5) { model.inspections[id] != nil }
        return id
    }

    private func quit(_ model: QueueViewModel) {
        let quitGuard = QuitGuard()
        quitGuard.watch(model)
        quitGuard.leaveNothing()
    }

    private func hiddenFiles() throws -> [String] {
        try fm.contentsOfDirectory(atPath: output.path).filter { $0.hasPrefix(".") }
    }

    func testTheAppsQuitRunsTheCleanUp() throws {
        let asked = QuitGuard.shared.shutDownWork
        defer { QuitGuard.shared.shutDownWork = asked }
        var isShutDown = false
        QuitGuard.shared.shutDownWork = { isShutDown = true }
        let work = folder.appendingPathComponent("work", isDirectory: true)
        try WorkFiles.shared.makeFolder(work)
        let kept = RunnerUpStore.ownRoot.appendingPathComponent("\(UUID().uuidString).pdf")
        try fm.createDirectory(at: RunnerUpStore.ownRoot, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept)

        AppDelegate().applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        XCTAssertTrue(isShutDown)
        XCTAssertFalse(fm.fileExists(atPath: work.path))
        XCTAssertFalse(fm.fileExists(atPath: kept.path))
    }

    func testAQuitForgetsEveryPasswordAndTakesNoMore() async throws {
        let model = try model(engine: QuitHeldEngine(gate), sampling: QuitHeldEngine(gate))
        let first = try await add(LockedFixtures.pdf(), to: model)
        let second = try await add(LockedFixtures.pdf(user: "madeup-pass-2"), to: model)
        _ = await model.unlock(first, with: LockedFixtures.password)
        XCTAssertNotNil(model.password(for: first), "precondition")

        quit(model)

        XCTAssertNil(model.password(for: first))
        let opened = await model.unlock(second, with: "madeup-pass-2")
        XCTAssertEqual(opened, [])
        XCTAssertNil(model.password(for: second))
    }

    func testAPasswordStillBeingTriedAtTheQuitIsNotKept() async throws {
        let model = try model(engine: QuitHeldEngine(gate), sampling: QuitHeldEngine(gate))
        let id = try await add(LockedFixtures.pdf(), to: model)
        let answer = Task { await model.unlock(id, with: LockedFixtures.password) }
        for _ in 0..<1000 where model.passwordChecks[id] == nil { await Task.yield() }
        XCTAssertNotNil(model.passwordChecks[id], "precondition")

        quit(model)

        let opened = await answer.value
        XCTAssertEqual(opened, [])
        XCTAssertNil(model.password(for: id))
    }

    func testAQuitDuringAnEstimateRemovesItsWorkFolder() async throws {
        let sampling = QuitHeldEngine(gate)
        let model = try model(engine: QuitHeldEngine(gate), sampling: sampling)
        model.add([try Fixtures.bornDigitalPDF(pages: 1)])
        try await waitUntil(timeout: 10) { !sampling.outputs.isEmpty }
        let work = sampling.outputs[0].deletingLastPathComponent()
        XCTAssertTrue(fm.fileExists(atPath: work.path), "precondition")

        quit(model)

        XCTAssertFalse(fm.fileExists(atPath: work.path))
    }

    func testAQuitDuringALockedRunRemovesTheCopyItWorksOn() async throws {
        let runner = QuitHeldRunner(gate)
        let model = try model(engine: CompressEngine(runner: runner), sampling: QuitHeldEngine(gate))
        let id = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(id, with: LockedFixtures.password)
        model.compress()
        try await waitUntil(timeout: 10) { runner.work != nil }
        let work = try XCTUnwrap(runner.work)
        XCTAssertTrue(fm.fileExists(atPath: work.appendingPathComponent(LockedPDF.copyName).path), "precondition")

        quit(model)

        XCTAssertFalse(fm.fileExists(atPath: work.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), [])
    }

    func testARunsHiddenFileIsWrittenDownFirstAndRemovedByAQuit() async throws {
        let engine = QuitHeldEngine(gate)
        engine.records = records
        let model = try model(engine: engine, sampling: QuitHeldEngine(gate))
        _ = try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)
        model.compress()
        try await waitUntil(timeout: 10) { !engine.outputs.isEmpty }
        XCTAssertEqual(engine.wasWrittenDown, [true])
        XCTAssertEqual(try hiddenFiles().count, 1, "precondition")

        quit(model)

        XCTAssertEqual(try hiddenFiles(), [])
    }

    func testAChangeOfQualityWritesItsHiddenFileDownFirstAndAQuitRemovesIt() async throws {
        let engine = QuitHeldEngine(gate)
        engine.records = records
        engine.answersFirst = 1
        let model = try model(engine: engine, sampling: QuitHeldEngine(gate))
        let id = try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning && engine.outputs.count == 1 }
        let delivered = try fm.contentsOfDirectory(atPath: output.path)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: records.path), [], "gone with its file")
        let change = Task { await model.changeQuality(to: .smallestSize, ids: [id]) }
        defer { change.cancel() }
        try await waitUntil(timeout: 10) { engine.outputs.count == 2 }
        XCTAssertEqual(engine.wasWrittenDown, [true, true])

        quit(model)

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), delivered)
    }
}

/// Writes its output and then, after `answersFirst` calls, waits for the gate, deaf to a cancel.
private final class QuitHeldEngine: Compressing, @unchecked Sendable {
    private let gate: Gate
    private let lock = NSLock()
    private var calls: [(output: URL, wasWrittenDown: Bool)] = []
    var records: URL?
    var answersFirst = 0

    init(_ gate: Gate) { self.gate = gate }

    var outputs: [URL] { lock.withLock { calls.map(\.output) } }
    var wasWrittenDown: [Bool] { lock.withLock { calls.map(\.wasWrittenDown) } }

    func compress(_ input: URL, preset: CompressPreset, to output: URL, alternateOutput: URL?,
                  rebuildScan: Bool?, mrcReport: ((MRCDocumentReport) -> Void)?,
                  progress: @escaping (Double) -> Void) async throws -> RowOutcome {
        let paths = records.flatMap { folder in
            try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .map { try String(contentsOf: $0, encoding: .utf8) }
        } ?? []
        try Data(repeating: 0x48, count: 100).write(to: output)
        let call = lock.withLock {
            calls.append((output, paths.contains(output.canonical.path)))
            return calls.count
        }
        if call > answersFirst {
            await gate.wait()
            throw CancellationError()
        }
        return .compressed(before: 9000, after: 100)
    }
}

/// Stands for a Ghostscript that is still going, its copy of the file beside it.
private final class QuitHeldRunner: GhostscriptRunning, @unchecked Sendable {
    private let gate: Gate
    private let lock = NSLock()
    private var _work: URL?

    init(_ gate: Gate) { self.gate = gate }

    var work: URL? { lock.withLock { _work } }

    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        throw CancellationError()
    }

    func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        lock.withLock { _work = writePaths[0] }
        await gate.wait()
        throw CancellationError()
    }
}
