// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Rows whose file needs a password.
@MainActor
final class QueueUnlockTests: XCTestCase {
    private let password = LockedFixtures.password

    // MARK: - The answer

    func testTheRightPasswordOpensTheRowWithItsPagesAndSizes() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked(.aes(bits: 128), pages: 3)

        let opened = await env.model.unlock(id, with: password)

        XCTAssertEqual(opened, [id])
        let inspection = try XCTUnwrap(env.model.inspections[id])
        XCTAssertNil(inspection.problem)
        XCTAssertEqual(inspection.pageCount, 3)
        XCTAssertEqual(inspection.hasTextLayer, true)
        XCTAssertEqual(inspection.lock?.cipher, .aes(bits: 128))
        XCTAssertFalse(env.model.needsPassword(id))
        XCTAssertTrue(env.model.passwordChecks.isEmpty)
        try await waitUntil(timeout: 10) { env.analysis(id)?.isFinal == true }
        XCTAssertEqual(env.analysis(id)?.estimates.count, CompressPreset.allCases.count)
    }

    func testAPasswordThatIsRefusedLeavesTheRowLockedAndSaysWhy() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked()
        for (typed, words) in [("madeup-pass-2", "didn't open this file"), ("", "didn't open this file"),
                               ("mad\u{E9}up", "accents")] {
            let opened = await env.model.unlock(id, with: typed)
            XCTAssertEqual(opened, [], words)
            XCTAssertEqual(env.model.inspections[id]?.problem, .locked, words)
            XCTAssertTrue(env.model.needsPassword(id), words)
            XCTAssertNil(env.model.password(for: id), words)
            XCTAssertTrue(env.model.passwordRefusals[id]?.contains(words) == true, words)
        }
        _ = await env.model.unlock(id, with: password)
        XCTAssertNil(env.model.passwordRefusals[id])
    }

    func testThePasswordIsTriedOffTheMainThread() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked()
        let answer = Task { await env.model.unlock(id, with: password) }
        await env.untilChecking(id)
        XCTAssertFalse(env.model.canStart)
        let opened = await answer.value
        XCTAssertEqual(opened, [id])
    }

    func testTheOtherRowsItOpensAreUnlockedToo() async throws {
        let env = try LockedEnv()
        let first = try await env.addLocked()
        let same = try await env.addLocked()
        let skipped = try await env.addLocked()
        let other = try await env.addLocked(user: "madeup-pass-2")
        env.model.setSkipped(true, for: skipped)

        let opened = await env.model.unlock(first, with: password)

        XCTAssertEqual(opened, [first, same])
        XCTAssertTrue(env.model.needsPassword(other))
        XCTAssertNil(env.model.passwordRefusals[other], "nobody typed a password for it")
        XCTAssertNil(env.model.password(for: skipped))
    }

    func testARowThatFailedBecauseItsFileWasLockedCanBeUnlocked() async throws {
        let env = try LockedEnv()
        let id = try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        env.engine.errorToThrow = CompressError.encrypted
        env.engine.throwOnCall = 1
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning && env.model.needsPassword(id) }
        let url = try XCTUnwrap(env.model.jobs.first).url
        try Data(contentsOf: LockedFixtures.pdf()).write(to: url)

        let opened = await env.model.unlock(id, with: password)

        XCTAssertEqual(opened, [id])
        // What looked at the file without the password must not have the last word.
        try await waitUntil(timeout: 10) { env.analysis(id)?.isFinal == true }
        XCTAssertNil(env.model.inspections[id]?.problem)
        XCTAssertEqual(env.model.pendingCount, 1)
    }

    func testAFileWithOnlyLimitsIsNeverAskedAbout() async throws {
        let env = try LockedEnv()
        let id = try await env.addRow(LockedFixtures.pdf(user: ""))
        XCTAssertNil(env.model.inspections[id]?.problem)
        XCTAssertEqual(env.model.pageCount(for: env.model.jobs[0]), 2)
        XCTAssertFalse(env.model.needsPassword(id))
        XCTAssertEqual(env.model.healthyQueuedCount, 1)
    }

    // MARK: - Runs

    func testNoPasswordIsTakenDuringARun() async throws {
        let env = try LockedEnv()
        let locked = try await env.addLocked()
        env.model.setSkipped(true, for: locked)
        try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        env.model.compress()
        env.model.add([try XCTUnwrap(env.model.jobs.first).url])
        XCTAssertTrue(env.model.isRunning && env.model.needsPassword(locked), "precondition")
        let opened = await env.model.unlock(locked, with: password)
        XCTAssertEqual(opened, [])
        XCTAssertNil(env.model.password(for: locked))
    }

    // MARK: - Forgetting

    private let changed = "This file has changed. Type its password again."

    func testRemovingClearingOrChangingTheFileForgetsThePassword() async throws {
        let ways: [(String, @MainActor (QueueViewModel, ToolJob) throws -> Void)] = [
            ("removed", { model, job in model.remove(job) }),
            ("cleared", { model, _ in model.clearList() }),
            ("another file", { model, job in model.rebind(job.id, to: try LockedFixtures.pdf()) }),
        ]
        for (name, forget) in ways {
            let env = try LockedEnv()
            let id = try await env.addLocked()
            _ = await env.model.unlock(id, with: password)
            XCTAssertNotNil(env.model.password(for: id), name)
            try forget(env.model, try XCTUnwrap(env.model.jobs.first))
            XCTAssertNil(env.model.password(for: id), name)
            if name == "another file" {
                // Nothing tried the old password on it, so the row does not say it was refused.
                XCTAssertEqual(env.model.passwordRefusals[id], changed, name)
            }
        }
    }

    func testAnAnswerForARowThatHasGoneIsDropped() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked()
        let answer = Task { await env.model.unlock(id, with: password) }
        await env.untilChecking(id)
        env.model.clearList()
        let opened = await answer.value
        XCTAssertEqual(opened, [])
        XCTAssertNil(env.model.password(for: id))
        XCTAssertNil(env.model.inspections[id])
    }

    func testAFileThatChangedOnDiskIsAskedAboutAgain() async throws {
        let env = try LockedEnv()
        let again: [(String, @MainActor (QueueViewModel, URL) -> Void)] = [
            ("the app comes forward", { model, _ in model.lookForReturnedFiles() }),
            ("dropped again", { model, url in model.add([url]) }),
        ]
        for (name, look) in again {
            let id = try await env.addLocked()
            let job = try XCTUnwrap(env.model.jobs.first)
            _ = await env.model.unlock(id, with: password)
            look(env.model, job.url)
            XCTAssertFalse(env.model.needsPassword(id), "\(name): not changed yet")

            // Saved again, with the same password.
            try Data(contentsOf: LockedFixtures.pdf(pages: 5)).write(to: job.url)
            XCTAssertNil(env.model.currentPassword(for: job), name)
            look(env.model, job.url)

            XCTAssertTrue(env.model.needsPassword(id), name)
            XCTAssertNil(env.model.password(for: id), name)
            // Once the file has been looked at again, the reason is still there.
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(env.model.passwordRefusals[id], changed, name)
            env.model.clearList()
        }
    }

    func testARowWhoseFileWasReplacedBeforeTheRunSaysWhyItAsksAgain() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked()
        _ = await env.model.unlock(id, with: password)
        let url = try XCTUnwrap(env.model.jobs.first).url
        let replacement = try Data(contentsOf: LockedFixtures.pdf(user: "madeup-pass-2"))

        env.model.compress()
        // Before the run has read the file: Start itself looks first.
        try replacement.write(to: url)
        try await waitUntil(timeout: 5) { !env.model.isRunning && env.model.needsPassword(id) }

        XCTAssertEqual(env.model.passwordRefusals[id], changed)
        env.model.passwordTyped(for: id)
        XCTAssertNil(env.model.passwordRefusals[id], "it has been read once something is typed")

        _ = await env.model.unlock(id, with: password)
        env.model.passwordTyped(for: id)
        XCTAssertNotNil(env.model.passwordRefusals[id], "what was wrong with the last one typed stays")
    }

    func testAFileReplacedByOneThatNeedsNoPasswordIsTakenWhateverIsTyped() async throws {
        for (typed, file) in [(password, try Fixtures.bornDigitalPDF(pages: 1)), ("", try LockedFixtures.pdf(user: "")),
                              ("mad\u{E9}up", try LockedFixtures.pdf(user: ""))] {
            let env = try LockedEnv()
            let id = try await env.addLocked()
            let url = try XCTUnwrap(env.model.jobs.first).url
            try Data(contentsOf: file).write(to: url)

            let opened = await env.model.unlock(id, with: typed)

            XCTAssertEqual(opened, [], typed)
            XCTAssertNil(env.model.passwordRefusals[id], typed)
            try await waitUntil(timeout: 5) { env.model.healthyQueuedCount == 1 }
        }
    }

    // MARK: - Secrecy

    func testThePasswordIsNeverPrintedOrSaved() async throws {
        let env = try LockedEnv()
        let id = try await env.addLocked()
        _ = await env.model.unlock(id, with: "madeup-pass-2")
        let refusal = try XCTUnwrap(env.model.passwordRefusals[id])
        _ = await env.model.unlock(id, with: password)
        try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning && !env.history.batches.isEmpty }

        let typed = try XCTUnwrap(env.model.password(for: id))
        var shown = "\(typed) \(String(reflecting: typed)) \([typed]) \(refusal)"
        dump(typed, to: &shown)
        dump(env.model.inspections, to: &shown)
        for child in Mirror(reflecting: env.model).children where child.label == "unlockedFiles" {
            dump(child.value, to: &shown)
            shown += "\(child.value)"
        }
        XCTAssertTrue(shown.contains("UnlockedFile"), "precondition")
        shown += "\(env.defaults.dictionaryRepresentation())"
        let files = try XCTUnwrap(FileManager.default.enumerator(at: env.folder, includingPropertiesForKeys: nil))
        for case let file as URL in files { shown += String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self) }
        XCTAssertFalse(shown.contains("madeup-pass"))
    }
}

/// A model whose estimates come from an engine that hands each locked sample back.
@MainActor
private struct LockedEnv {
    let model: QueueViewModel
    let engine = StubCompressEngine(outcome: .compressed(before: 9000, after: 1200), shippedBytes: 1200, runnerUpBytes: 0)
    let history: HistoryStore
    let defaults: UserDefaults
    let folder: URL

    init() throws {
        folder = try Fixtures.uniqueURL("queue")
        let output = folder.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        history = HistoryStore(directory: folder.appendingPathComponent("history", isDirectory: true))
        defaults = try XCTUnwrap(UserDefaults(suiteName: "unlock-\(UUID().uuidString)"))
        let estimator = CompressEstimator(engine: CompressEngine(runner: CopyingRunner()),
                                          samples: Slots(count: 2), inspections: Slots(count: 4))
        model = QueueViewModel(engine: engine, estimator: estimator,
                               store: RunnerUpStore(rootOverride: folder.appendingPathComponent("cache")),
                               history: history, defaults: defaults)
        model.outputFolder = output
    }

    /// Adds a file and waits until it has been looked at.
    @discardableResult
    func addRow(_ url: URL) async throws -> ToolJob.ID {
        model.add([url])
        let id = try XCTUnwrap(model.jobs.last).id
        try await waitUntil(timeout: 5) { model.inspections[id] != nil }
        return id
    }

    func addLocked(_ cipher: LockedPDF.Lock.Cipher = .rc4(bits: 128), user: String = LockedFixtures.password,
                   pages: Int = 2) async throws -> ToolJob.ID {
        let id = try await addRow(LockedFixtures.pdf(cipher, user: user, pages: pages))
        XCTAssertEqual(model.inspections[id]?.problem, .locked, "precondition")
        return id
    }

    /// Returns while the password is being tried, which takes the main actor being free meanwhile.
    func untilChecking(_ id: ToolJob.ID, line: UInt = #line) async {
        for _ in 0..<1000 where model.passwordChecks[id] == nil { await Task.yield() }
        XCTAssertNotNil(model.passwordChecks[id], "the check held the main actor", line: line)
    }

    func analysis(_ id: ToolJob.ID) -> CompressEstimator.Analysis? {
        model.jobs.first { $0.id == id }.flatMap { model.analysis(for: $0) }
    }
}

/// Stands in for Ghostscript: every locked file comes out as a small one with the usual lock.
private struct CopyingRunner: GhostscriptRunning {
    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        throw GhostscriptError.launchFailed("no script")
    }

    func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        let output = try XCTUnwrap(arguments.first { $0.hasPrefix("-sOutputFile=") }).dropFirst("-sOutputFile=".count)
        let pages = try XCTUnwrap(PDFDocument(url: readPaths[0])).pageCount
        try Data(contentsOf: LockedFixtures.pdf(pages: pages)).write(to: URL(fileURLWithPath: String(output)))
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}
