// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import SwiftUI
import XCTest
@testable import Toolbox

/// The queue's admission surface (spec §6.5/§6.6/§6.1): names reserved when a file is ADDED
/// rather than at run start, the ledger's invalidation triggers while the queue is idle, the
/// settings lock a run takes over its own jobs, add-time inspection, and the verb floors.
///
/// This is where drag-during-run becomes legal: `ToolQueueTests.testAddWhileRunningIsRefused`
/// and `QueueViewModelTests.testAddIsIgnoredWhileABatchIsRunning` both asserted the OLD guard and
/// are SUPERSEDED by `testAddDuringRunJoinsBatch` here. The sibling second-`run` guard SURVIVES
/// untouched — `ToolQueueTests.testSecondRunIsRefusedSoTheLiveBatchStaysCancellable` still passes.
@MainActor
final class QueueAdmissionTests: XCTestCase {

    /// A sibling temp directory for the "save somewhere else" leg, beside the env's own cache root.
    private func elsewhere(_ env: HeavyEnv) throws -> URL {
        let url = env.storeRoot.deletingLastPathComponent()
            .appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A row that has not started. `.analysing` is the view model's own published OVERLAY on a
    /// row the queue still holds as `.queued` (see `JobState.analysing`), so "not started yet" is
    /// the two of them together — asserting the bare `.queued` would race the estimator.
    private func isPending(_ state: JobState?) -> Bool {
        switch state {
        case .queued, .analysing: return true
        default: return false
        }
    }

    private func addOne(_ env: HeavyEnv, _ url: URL? = nil) async throws -> ToolJob.ID {
        let before = env.model.jobs.count
        env.model.add([url ?? env.input])
        try await waitUntil(timeout: 5) { env.model.jobs.count == before + 1 }
        return try XCTUnwrap(env.model.jobs.last).id
    }

    // MARK: removing and clearing

    func testClearTakesASkippedRow() async throws {
        let env = try HeavyEnv()
        let id = try await addOne(env)
        env.model.setSkipped(true, for: id)

        XCTAssertTrue(env.model.canClearList, "a skipped row has nothing left to wait for")
        env.model.clearList()

        XCTAssertTrue(env.model.jobs.isEmpty)
    }

    func testClearEmptiesAListWithFilesStillWaitingAndKeepsEveryFile() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let delivered = try XCTUnwrap(env.model.deliveredURL(for: job))
        let waiting = try Fixtures.imagePDF()
        _ = try await addOne(env, waiting)

        XCTAssertEqual(rebuilds(of: env.model) { env.model.clearList() }, 1)

        XCTAssertTrue(env.model.jobs.isEmpty)
        for url in [env.input, waiting, delivered] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
    }

    func testClearIsRefusedWhileARunIsOn() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        env.model.compress()

        XCTAssertFalse(env.model.canClearList)
        env.model.clearList()
        XCTAssertEqual(env.model.jobs.count, 1)

        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
    }

    func testRemovingAFinishedRowKeepsItsDeliveredFile() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let delivered = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)

        env.model.remove(job)

        XCTAssertTrue(env.model.jobs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: delivered.path))
    }

    // MARK: adding many

    func testAFileStillWaitingIsNotListedTwiceAndTheOrderIsKept() async throws {
        let env = try HeavyEnv()
        let second = try Fixtures.blankPDF()

        env.model.add([env.input, second, env.input])
        env.model.add([second])

        XCTAssertEqual(env.model.jobs.map(\.url), [env.input, second])
    }

    func testAFinishedFileCanBeAddedAgain() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()

        env.model.add([env.input])

        XCTAssertEqual(env.model.jobs.count, 2)
    }

    /// Rows that list a file without having to read one.
    private func absentFiles(_ count: Int) -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/absent-\(UUID().uuidString)/\($0).pdf") }
    }

    /// How often the list is rebuilt, each time from every row, while `work` runs.
    private func rebuilds(of model: QueueViewModel, during work: () -> Void) -> Int {
        var count = 0
        let watching = model.$jobs.dropFirst().sink { _ in count += 1 }
        defer { watching.cancel() }
        work()
        return count
    }

    func testAddingManyFilesDoesNotRebuildTheListForEachOne() throws {
        let model = try HeavyEnv().model
        XCTAssertLessThan(rebuilds(of: model) { model.add(absentFiles(40)) }, 5)
        XCTAssertEqual(model.jobs.count, 40)
    }

    func testClearingManySkippedFilesDoesNotRebuildTheListForEachOne() throws {
        let model = try HeavyEnv().model
        model.add(absentFiles(40))
        for job in model.jobs { model.setSkipped(true, for: job.id) }

        XCTAssertLessThan(rebuilds(of: model) { model.clearList() }, 5)

        XCTAssertTrue(model.jobs.isEmpty)
        XCTAssertTrue(model.skippedRows.isEmpty)
    }

    /// Comparing every row's names with every other's takes many seconds at this size, all of it
    /// on the main thread. The limit is far above what one look at each name needs.
    func testCancellingALongListDoesNotHoldTheWindow() async throws {
        let env = try HeavyEnv()
        let model = env.model
        _ = try await addOne(env)
        model.add(absentFiles(300))
        try await waitUntil(timeout: 60) {
            model.inspections.count == 301 && model.jobs.allSatisfy { $0.state != .analysing }
        }
        let gate = Gate()
        env.stub.gate = gate
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount >= 1 }

        model.cancel()
        let start = Date()
        await gate.open()
        try await waitUntil(timeout: 120) { !model.isRunning }

        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    // MARK: a file with a problem, dropped again

    func testARepairedFileDroppedAgainIsLookedAtAgain() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let file = try Fixtures.corruptPDF()
        let id = try await addOne(env, file)
        try await waitUntil(timeout: 5) { model.inspections[id]?.problem != nil }
        XCTAssertFalse(model.canStart)

        try Data(contentsOf: try Fixtures.blankPDF()).write(to: file)
        model.add([file])

        try await waitUntil(timeout: 5) { model.inspections[id]?.pageCount == 1 }
        XCTAssertNil(model.inspections[id]?.problem)
        XCTAssertTrue(model.canStart)
        XCTAssertEqual(model.jobs.map(\.id), [id], "the same row, not a second one")
    }

    func testASkippedFileDroppedAgainIsNoLongerSkipped() async throws {
        let env = try HeavyEnv()
        let id = try await addOne(env)
        env.model.setSkipped(true, for: id)
        XCTAssertFalse(env.model.canStart)

        env.model.add([env.input])

        XCTAssertTrue(env.model.skippedRows.isEmpty)
        XCTAssertTrue(env.model.canStart)
        XCTAssertEqual(env.model.jobs.map(\.id), [id])
    }

    // MARK: staying awake

    func testTheMacIsKeptAwakeForARunAndReleasedAfterACancel() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        XCTAssertFalse(env.model.isKeepingAwake)

        env.model.compress()
        XCTAssertTrue(env.model.isKeepingAwake)
        env.model.cancel()
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertFalse(env.model.isKeepingAwake)
    }

    func testTheMacIsKeptAwakeWhileAVanishedVersionIsRebuilt() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let parked = try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url)
        try FileManager.default.removeItem(at: parked)
        let gate = Gate()
        env.stub.gate = gate

        await env.model.useVersion(.runnerUp, for: job)
        XCTAssertTrue(env.model.isKeepingAwake)
        await gate.open()
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }

        XCTAssertFalse(env.model.isKeepingAwake)
    }

    // MARK: a delivered file the user has changed

    private let notes = Data("my own notes".utf8)

    /// Runs a file through, then saves over the result as an editor would.
    private func deliveredThenEdited() async throws -> (env: HeavyEnv, job: ToolJob, url: URL) {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let url = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        try notes.write(to: url, options: .atomic)
        return (env, job, url)
    }

    private func assertKeptAndMovedOn(_ env: HeavyEnv, _ job: ToolJob, _ url: URL,
                                      file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: url), notes, file: file, line: line)
        let now = try XCTUnwrap(env.model.versions(for: job)?.shipped, file: file, line: line)
        XCTAssertNotEqual(now.url, url, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: now.url).count, now.bytes, file: file, line: line)
    }

    func testANoteAboutAKeptFileNamesTheNewOneFirstAndIsNotAFailure() async throws {
        let (env, job, url) = try await deliveredThenEdited()
        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        await env.model.resolveConsent(job.id, keeping: .mrc)
        let new = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        func note() throws -> (text: String, colour: Color) {
            let now = try XCTUnwrap(env.model.jobs.first)
            return try XCTUnwrap(QueueRowsView.describe(job: now, model: env.model, state: .finished).metaAccent)
        }

        let kept = try note()
        XCTAssertTrue(kept.text.hasPrefix("The new version is \(new.lastPathComponent)"), kept.text)
        XCTAssertTrue(kept.text.contains(url.lastPathComponent), kept.text)
        XCTAssertEqual(kept.colour, Theme.Colors.textSecondary)
        XCTAssertEqual(env.model.settled.mark, .done, "nothing failed")

        // A switch that fails beside it is a failure.
        let folder = try XCTUnwrap(env.model.outputFolder)
        try Fixtures.denyingNewEntries(true, at: folder)
        defer { try? Fixtures.denyingNewEntries(false, at: folder) }
        await env.model.useVersion(.runnerUp, for: job)

        XCTAssertEqual(try note().colour, Theme.Colors.danger)
        XCTAssertEqual(env.model.settled.mark, .note)
    }

    func testAQualityChangeLeavesAnEditedFileAndDeliversUnderANewName() async throws {
        let (env, job, url) = try await deliveredThenEdited()

        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        try assertKeptAndMovedOn(env, job, url)
        XCTAssertEqual(env.model.versions(for: job)?.shipped?.preset, .smallestSize)
    }

    func testAVersionSwitchLeavesAnEditedFileAndDeliversUnderANewName() async throws {
        let (env, job, url) = try await deliveredThenEdited()

        await env.model.useVersion(.runnerUp, for: job)

        try assertKeptAndMovedOn(env, job, url)
        XCTAssertEqual(env.model.versions(for: job)?.shipped?.bytes, HeavyEnv.normalBytes)
    }

    func testARowStillOffersItsVersionsAfterSwitchingPastAnEditedFile() async throws {
        let (env, job, _) = try await deliveredThenEdited()
        await env.model.resolveConsent(job.id, keeping: .mrc)

        await env.model.useVersion(.runnerUp, for: job)

        let now = try XCTUnwrap(env.model.jobs.first)
        let row = QueueRowsView.describe(job: now, model: env.model, state: .finished)
        XCTAssertEqual(row.capsuleTitle, "Balanced")
    }

    func testSwitchingToTheOriginalLeavesAnEditedFile() async throws {
        let (env, job, url) = try await deliveredThenEdited()

        await env.model.useCard(.originalReference, for: job)

        try assertKeptAndMovedOn(env, job, url)
        XCTAssertEqual(env.model.versions(for: job)?.shipped?.variant, .original)
    }

    func testRebuildingAVanishedVersionLeavesAnEditedFile() async throws {
        let (env, job, url) = try await deliveredThenEdited()
        try FileManager.default.removeItem(
            at: try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url))

        await env.model.useVersion(.runnerUp, for: job)
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }

        try assertKeptAndMovedOn(env, job, url)
    }

    func testTextIsNotAddedToAFileEditedWhileItWasBeingRead() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        let gate = Gate()
        ocr.gate = gate
        ocr.growthBytes = 10
        let env = try HeavyEnv(ocrEngine: ocr)
        env.model.ocrOn = true
        let id = try await addOne(env)
        let url = try XCTUnwrap(env.model.reservedDelivery(for: id))
        env.model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 1 }

        try notes.write(to: url, options: .atomic)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertEqual(try Data(contentsOf: url), notes)
    }

    /// Someone saves over the target while its text is being added.
    private struct EditedDuringAppend: OCRing {
        let base: StubOCREngine
        let edit: Data

        func recognise(_ input: URL, options: OCROptions,
                       progress: @escaping (Double) -> Void) async throws -> RecognisedDocument {
            try await base.recognise(input, options: options, progress: progress)
        }

        func append(_ recognised: RecognisedDocument, to target: URL, output: URL) throws {
            try base.append(recognised, to: target, output: output)
            try edit.write(to: target, options: .atomic)
        }
    }

    func testAFileEditedWhileItsTextIsBeingAddedKeepsTheEdit() async throws {
        let (_, ocr) = try readingEnv()
        let env = try HeavyEnv(ocrEngine: EditedDuringAppend(base: ocr, edit: notes))
        env.model.ocrOn = true
        let id = try await addOne(env)
        let url = try XCTUnwrap(env.model.reservedDelivery(for: id))

        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertGreaterThan(ocr.appendCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: url), notes)
    }

    func testAReplacedOriginalIsMeasuredAtItsPresentSize() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        env.stub.script = { _, _ in
            .init(outcome: .compressedHeavy(before: 5000, after: 900, runnerUpBytes: 1000),
                  shippedBytes: 900, runnerUpBytes: 1000)
        }

        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertEqual(env.model.versions(for: job)?.originalBytes, 5000)
    }

    // MARK: a read cancelled and resumed

    private func readingEnv(isUpdating: @escaping () -> Bool = { false }) throws
        -> (env: HeavyEnv, ocr: StubOCREngine) {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        ocr.growthBytes = 10
        let env = try HeavyEnv(ocrEngine: ocr, isUpdating: isUpdating)
        env.model.ocrOn = true
        return (env, ocr)
    }

    /// A delivered row whose read was cancelled, so Start offers to read it again.
    private func deliveredUnread() async throws
        -> (env: HeavyEnv, ocr: StubOCREngine, job: ToolJob) {
        let (env, ocr) = try readingEnv()
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        _ = try await addOne(env)
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        return (env, ocr, try XCTUnwrap(env.model.jobs.first))
    }

    func testAResumedReadLeavesAFileEditedWhileItWasBeingRead() async throws {
        let (env, ocr, job) = try await deliveredUnread()
        let url = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        let gate = Gate()
        ocr.gate = gate
        env.model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 2 }

        try notes.write(to: url, options: .atomic)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertEqual(try Data(contentsOf: url), notes)
    }

    private func assertOriginalChanged(_ env: HeavyEnv, _ url: URL,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(TestSupport.fileSize(url), HeavyEnv.heavyBytes, file: file, line: line)
        guard case .done(let outcome) = try XCTUnwrap(env.model.jobs.first).state,
              case .failed(let reason) = outcome.ocr else {
            return XCTFail("the row must say why it has no text", file: file, line: line)
        }
        XCTAssertTrue(reason.contains("original"), reason, file: file, line: line)
    }

    func testAResumedReadNeverAddsTheTextOfAReplacedOriginal() async throws {
        let (env, ocr, job) = try await deliveredUnread()
        let url = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        try Data(contentsOf: try Fixtures.blankPDF()).write(to: env.input, options: .atomic)

        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertEqual(ocr.appendCallCount, 0)
        try assertOriginalChanged(env, url)
        XCTAssertFalse(env.model.canStart, "reading it again would end the same way")
    }

    func testTheTextOfAnOriginalReplacedWhileItWasBeingReadIsNotAdded() async throws {
        let (env, ocr) = try readingEnv()
        let gate = Gate()
        ocr.gate = gate
        let id = try await addOne(env)
        let url = try XCTUnwrap(env.model.reservedDelivery(for: id))
        env.model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 1 }

        try Data(contentsOf: try Fixtures.blankPDF()).write(to: env.input, options: .atomic)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertEqual(ocr.appendCallCount, 0)
        try assertOriginalChanged(env, url)
    }

    /// Changing quality makes the delivered file from the original as it is now.
    func testAReplacedOriginalIsReadOnceItHasBeenCompressedAgain() async throws {
        let (env, ocr, _) = try await deliveredUnread()
        try Data(contentsOf: try Fixtures.blankPDF()).write(to: env.input, options: .atomic)
        env.model.ocrOn = false
        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        env.model.ocrOn = true
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertGreaterThan(ocr.appendCallCount, 0)
        guard case .done(let outcome) = try XCTUnwrap(env.model.jobs.first).state else {
            return XCTFail("the row stays finished")
        }
        XCTAssertEqual(outcome.ocr, .added(pages: 1, skipped: 0))
    }

    /// A row whose two quality levels were made from different originals, with the older in use and
    /// neither read.
    private func olderVersionInUse() async throws
        -> (env: HeavyEnv, ocr: StubOCREngine, job: ToolJob) {
        let (env, ocr, job) = try await deliveredUnread()
        env.model.ocrOn = false
        // Parks the first version: a result of another original does not take its place.
        env.model.preset = .maximumQuality
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        try Data(contentsOf: try Fixtures.blankPDF()).write(to: env.input, options: .atomic)
        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        await env.model.useVersion(.previous, for: job)
        return (env, ocr, job)
    }

    private func read(_ env: HeavyEnv) async throws {
        env.model.ocrOn = true
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
    }

    func testTheTextOfAReplacedOriginalIsNotAddedToAnOlderVersion() async throws {
        let (env, ocr, job) = try await olderVersionInUse()
        env.model.preset = .balanced
        let url = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)

        try await read(env)
        XCTAssertEqual(ocr.appendCallCount, 0)
        try assertOriginalChanged(env, url)

        // The newer version was made from the original as it is now.
        await env.model.useVersion(.previous, for: job)
        env.model.preset = .smallestSize
        try await read(env)
        XCTAssertGreaterThan(ocr.appendCallCount, 0)
        XCTAssertEqual(env.model.versions(for: job)?.searchableByCard[.shipped], true)
    }

    func testTheTextOfAReplacedOriginalIsNotAddedToAnOlderParkedVersion() async throws {
        let (env, ocr, job) = try await olderVersionInUse()
        await env.model.useVersion(.runnerUp, for: job)
        let row = try XCTUnwrap(env.model.versions(for: job))

        try await read(env)

        XCTAssertEqual(ocr.appendTargets, [try XCTUnwrap(row.shipped?.url)])
        XCTAssertNil(env.model.versions(for: job)?.searchableByCard[.runnerUp])
    }

    // MARK: an original changed under a text-only run

    private func assertFailedWithNothingLeft(_ env: HeavyEnv, file: StaticString = #filePath,
                                             line: UInt = #line) throws {
        guard case .failed(let reason) = try XCTUnwrap(env.model.jobs.first).state else {
            return XCTFail("two documents must not be mixed", file: file, line: line)
        }
        XCTAssertTrue(reason.contains("changed"), reason, file: file, line: line)
        let folder = try XCTUnwrap(env.model.outputFolder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [],
                       file: file, line: line)
    }

    func testATextOnlyFileReplacedWhileItIsReadFails() async throws {
        let (env, ocr) = try readingEnv()
        env.model.compressOn = false
        let gate = Gate()
        ocr.gate = gate
        _ = try await addOne(env)
        env.model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 1 }

        try notes.write(to: env.input, options: .atomic)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        try assertFailedWithNothingLeft(env)
    }

    func testATextOnlyFileReplacedWhileItsTextIsBeingAddedFails() async throws {
        let (_, ocr) = try readingEnv()
        let env = try HeavyEnv(ocrEngine: EditedDuringAppend(base: ocr, edit: notes))
        env.model.ocrOn = true
        env.model.compressOn = false
        _ = try await addOne(env)

        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        try assertFailedWithNothingLeft(env)
        XCTAssertEqual(try Data(contentsOf: env.input), notes)
    }

    func testARowSetBackToTheOriginalIsNotRead() async throws {
        let (env, _, job) = try await deliveredUnread()
        XCTAssertTrue(env.model.canStart)

        await env.model.useCard(.originalReference, for: job)

        XCTAssertFalse(env.model.canStart)
    }

    // MARK: a read that cannot be resumed

    /// The read is refused once: Start stops offering it, and adding the file again works.
    private func assertRefusedAndAddable(_ env: HeavyEnv,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        XCTAssertFalse(env.model.canStart, file: file, line: line)
        let id = try XCTUnwrap(env.model.jobs.first, file: file, line: line).id
        let note = env.model.recompressErrors[id] ?? ""
        XCTAssertTrue(note.contains("Add"), note, file: file, line: line)
        env.model.add([env.input])
        XCTAssertEqual(env.model.jobs.count, 2, file: file, line: line)
    }

    func testStartGivesUpOnAResultThatHasBeenEdited() async throws {
        let (env, _, job) = try await deliveredUnread()
        try notes.write(to: try XCTUnwrap(env.model.versions(for: job)?.shipped?.url))

        try await assertRefusedAndAddable(env)
    }

    func testStartGivesUpOnAnOriginalThatHasGone() async throws {
        let (env, _, _) = try await deliveredUnread()
        let original = try Data(contentsOf: env.input)
        try FileManager.default.removeItem(at: env.input)
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        XCTAssertFalse(env.model.canStart)

        try original.write(to: env.input)
        env.model.add([env.input])
        XCTAssertEqual(env.model.jobs.count, 2)
    }

    func testStartIsNotOfferedWhileAFileTheReadNeedsIsAway() async throws {
        for takesOriginal in [true, false] {
            let (env, _, job) = try await deliveredUnread()
            let url = takesOriginal ? env.input
                : try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
            let aside = url.appendingPathExtension("aside")
            try FileManager.default.moveItem(at: url, to: aside)

            XCTAssertFalse(env.model.canStart)
            XCTAssertGreaterThan(rebuilds(of: env.model) { env.model.compress() }, 0,
                                 "a press on a button drawn before the file went redraws it")

            try FileManager.default.moveItem(at: aside, to: url)
            XCTAssertTrue(env.model.canStart)
        }
    }

    func testTextThatCouldNotBeAddedIsTriedAgainWhenAsked() async throws {
        let (env, ocr) = try readingEnv()
        ocr.throwOnAppendCall = 1
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        func row() throws -> QueueRowsView.RowDescriptor {
            let now = try XCTUnwrap(env.model.jobs.first)
            return QueueRowsView.describe(job: now, model: env.model, state: .finished)
        }
        XCTAssertEqual(try row().retry?.title, "Try Again")

        try row().retry?.action()
        try await waitUntil(timeout: 5) { !env.model.isRunning && env.model.switchesInFlight.isEmpty }

        XCTAssertEqual(env.model.versions(for: job)?.searchableByCard[.shipped], true)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .done)
        XCTAssertNil(try row().retry)
        XCTAssertEqual(ocr.appendCallCount, 3, "not added twice to the version that had it")
    }

    func testAnotherTryBesideAWaitingFileIsLeftForStart() async throws {
        let (env, ocr) = try readingEnv()
        ocr.throwOnAppendCall = 1
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        _ = try await addOne(env, try Fixtures.imagePDF())

        env.model.retryRead(job.id)

        XCTAssertFalse(env.model.isRunning, "the added file has not been started")
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .notRead)
        func meta() -> String {
            QueueRowsView.describe(job: env.model.jobs[0], model: env.model, state: .ready).meta
        }
        XCTAssertEqual(meta(), "Will be read when you press Start")

        env.model.remove(env.model.jobs[1])
        XCTAssertEqual(meta(), "Will be read when you press Finish Reading", "the button that is there")

        env.model.ocrOn = false
        XCTAssertEqual(meta(), "Not searchable", "nothing stopped it")
    }

    func testAReadLeftForStartNamesNoButtonWhileToolboxUpdates() async throws {
        var updating = false
        let (env, ocr) = try readingEnv(isUpdating: { updating })
        ocr.throwOnAppendCall = 1
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        _ = try await addOne(env, try Fixtures.imagePDF())
        env.model.retryRead(job.id)

        updating = true

        XCTAssertEqual(QueueRowsView.describe(job: env.model.jobs[0], model: env.model, state: .ready).meta,
                       "Will be read once Toolbox has updated")
    }

    func testTheButtonCountsTheReadsThatGoWithTheRedos() async throws {
        let (env, ocr) = try readingEnv()
        env.model.preset = .balanced
        _ = try await env.runToDone()
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 2
        let second = try await addOne(env, try Fixtures.imagePDF())
        env.model.setOverride(RowOverride(preset: .smallestSize), for: second)
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }

        env.model.preset = .smallestSize

        XCTAssertEqual(env.model.armedCount, 1, "precondition")
        XCTAssertEqual(QueueFooterView.startTitle(model: env.model), "Start 2")
    }

    func testAFileThatGoesWhileItIsBeingReadIsOfferedAgainOnceItIsBack() async throws {
        let (env, ocr, _) = try await deliveredUnread()
        let gate = Gate()
        ocr.gate = gate
        ocr.recogniseError = OCRError.validationFailed
        ocr.throwOnRecogniseCall = 2
        env.model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 2 }

        let aside = env.input.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: env.input, to: aside)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        try FileManager.default.moveItem(at: aside, to: env.input)

        XCTAssertTrue(env.model.canStart)
    }

    func testComingForwardSeesFilesThatHaveComeBack() async throws {
        let (env, _, job) = try await deliveredUnread()
        // A scan's question comes before anything else its row has to say.
        await env.model.resolveConsent(job.id, keeping: .mrc)
        let aside = env.input.appendingPathExtension("aside")
        try FileManager.default.moveItem(at: env.input, to: aside)
        XCTAssertEqual(env.model.settled.nextStep, .showInFinder)
        try FileManager.default.moveItem(at: aside, to: env.input)

        env.model.lookForReturnedFiles()

        XCTAssertEqual(env.model.settled.nextStep, .start(title: "Finish Reading"))
        let gone = env.input.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).pdf")
        let added = try await addOne(env, gone)
        try await waitUntil(timeout: 5) { env.model.inspections[added]?.problem == .missing }
        try FileManager.default.copyItem(at: try Fixtures.imagePDF(), to: gone)

        env.model.lookForReturnedFiles()

        try await waitUntil(timeout: 5) { env.model.inspections[added]?.problem == nil }
    }

    func testAReadThatFindsAFileGoneIsOfferedAgainOnceItIsBack() async throws {
        for takesOriginal in [true, false] {
            let (env, _, job) = try await deliveredUnread()
            let url = takesOriginal ? env.input
                : try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
            let aside = url.appendingPathExtension("aside")

            // Gone between the press and the read, which cannot run until this test waits.
            env.model.compress()
            try FileManager.default.moveItem(at: url, to: aside)
            try await waitUntil(timeout: 5) { !env.model.isRunning }
            try FileManager.default.moveItem(at: aside, to: url)

            XCTAssertNotNil(env.model.recompressErrors[job.id])
            XCTAssertTrue(env.model.canStart)
        }
    }

    // MARK: a finished row with work still to come

    func testARowStillToBeReadIsNotAddedASecondTime() async throws {
        let (env, _, _) = try await deliveredUnread()

        env.model.add([env.input])

        XCTAssertEqual(env.model.jobs.count, 1)
    }

    /// Another document saved where `input` was.
    private func replace(_ input: URL) throws {
        try Data(contentsOf: try Fixtures.blankPDF()).write(to: input, options: .atomic)
    }

    /// Runs the queue and checks the second row's result landed beside the first's, not on it.
    private func assertDeliveredApart(_ env: HeavyEnv,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        let urls = env.model.jobs.compactMap { env.model.versions(for: $0)?.shipped?.url }
        XCTAssertEqual(Set(urls).count, 2, file: file, line: line)
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                      file: file, line: line)
    }

    func testAFileWaitingToBeRedoneCanBeAddedAgain() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        env.model.preset = .smallestSize

        env.model.add([env.input])

        XCTAssertEqual(env.model.jobs.count, 2)
        try await assertDeliveredApart(env)
    }

    func testAChangedFileWaitingToBeRedoneCanBeAddedAgain() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        env.model.preset = .smallestSize
        try replace(env.input)

        env.model.add([env.input])

        XCTAssertEqual(env.model.jobs.count, 2)
        try await assertDeliveredApart(env)
    }

    func testAChangedFileStillToBeReadIsAddedAndLeavesTheFirstResult() async throws {
        let (env, _, job) = try await deliveredUnread()
        let first = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        let delivered = try Data(contentsOf: first)
        try replace(env.input)

        env.model.add([env.input])

        XCTAssertEqual(env.model.jobs.count, 2)
        try await assertDeliveredApart(env)
        XCTAssertEqual(try Data(contentsOf: first), delivered)
    }

    func testARowBeingRedoneIsNotAddedASecondTime() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        env.model.preset = .smallestSize

        let gate = Gate()
        env.stub.gate = gate
        env.model.compress()
        try await waitUntil(timeout: 5) { env.stub.callCount == 2 }
        env.model.add([env.input])
        XCTAssertEqual(env.model.jobs.count, 1)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
    }

    // MARK: two things to say about one row

    /// A redo that left an edited file alone, delivered under a new name and could not add text.
    private func redoneBesideAnEditWithoutText() async throws -> (env: HeavyEnv, job: ToolJob) {
        let (env, ocr) = try readingEnv()
        let job = try await env.runToDone()
        try notes.write(to: try XCTUnwrap(env.model.versions(for: job)?.shipped?.url))
        ocr.recogniseError = OCRError.validationFailed
        ocr.throwOnRecogniseCall = 2

        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        return (env, job)
    }

    func testARedoThatMovesOnAndCannotAddTextSaysBoth() async throws {
        let (env, job) = try await redoneBesideAnEditWithoutText()

        let note = env.model.recompressErrors[job.id] ?? ""
        XCTAssertTrue(note.contains("You changed"), note)
        XCTAssertTrue(words(env, job).contains("Text couldn't be read"), words(env, job))
    }

    private func words(_ env: HeavyEnv, _ job: ToolJob) -> String {
        let now = env.model.jobs.first { $0.id == job.id } ?? job
        return QueueRowsView.describe(job: now, model: env.model, state: .finished).meta
    }

    func testAFailedSwitchKeepsWhatWasAlreadySaid() async throws {
        let (env, job) = try await redoneBesideAnEditWithoutText()
        let folder = try XCTUnwrap(env.model.outputFolder)
        try Fixtures.denyingNewEntries(true, at: folder)
        defer { try? Fixtures.denyingNewEntries(false, at: folder) }

        await env.model.useVersion(.runnerUp, for: job)

        let note = env.model.recompressErrors[job.id] ?? ""
        XCTAssertTrue(note.contains("You changed"), note)
        XCTAssertTrue(words(env, job).contains("Text couldn't be read"), words(env, job))
        XCTAssertTrue(note.contains("no permission"), note)
        // Where the file went stays neutral; only the failure is red.
        let row = QueueRowsView.describe(job: env.model.jobs[0], model: env.model, state: .finished)
        XCTAssertTrue(row.metaAccent?.text.hasPrefix("Can’t save") == true, row.metaAccent?.text ?? "none")
        XCTAssertEqual(row.metaAccent?.colour, Theme.Colors.danger)
        XCTAssertTrue(row.meta.contains("You changed"), row.meta)
    }

    func testAnUnavailableVersionDoesNotHideWhereTheNewFileIs() async throws {
        let (env, job, url) = try await deliveredThenEdited()
        env.model.preset = .smallestSize
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        try FileManager.default.removeItem(
            at: try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url))
        // The rebuild comes back with neither of the pair that was asked for.
        env.stub.script = { _, _ in
            var outcome = RowOutcome(originalBytes: 9_000, finalBytes: HeavyEnv.heavyBytes,
                                     compress: .compressed(before: 9_000, after: HeavyEnv.heavyBytes))
            outcome.shippedVariant = .mrc
            outcome.runnerUp = RetainedVariant(kind: .original, bytes: 9_000, searchable: false)
            return .init(outcome: outcome, shippedBytes: HeavyEnv.heavyBytes, runnerUpBytes: 9_000)
        }

        await env.model.useVersion(.runnerUp, for: job)
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }

        let new = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        XCTAssertNotEqual(new, url)
        let note = env.model.recompressErrors[job.id] ?? ""
        XCTAssertTrue(note.contains(new.lastPathComponent), note)
        XCTAssertTrue(note.contains("no longer available"), note)
    }

    func testAVersionChosenAfterTheOriginalWasReplacedIsMeasuredAgainstItsSizeNow() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let replacement = try Data(contentsOf: try Fixtures.blankPDF())
        try replacement.write(to: env.input, options: .atomic)

        await env.model.useVersion(.runnerUp, for: job)

        XCTAssertEqual(env.model.displayedSizes(for: job)?.before, replacement.count)
    }

    // MARK: removing and cancelling around work in flight

    func testARowBeingRebuiltCannotBeRemoved() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        try FileManager.default.removeItem(
            at: try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url))
        let gate = Gate()
        env.stub.gate = gate
        await env.model.useVersion(.runnerUp, for: job)

        env.model.remove(job)

        XCTAssertEqual(env.model.jobs.count, 1)
        await gate.open()
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }
    }

    /// A row that failed gave its names back, and a later file of the same name may hold them.
    func testCancelKeepsAParkedVersionThatAnotherRowNowOwns() async throws {
        let (env, ocr) = try readingEnv()
        let model = env.model
        env.stub.script = { call, _ in
            call == 1
                ? .init(outcome: RowOutcome(originalBytes: 9000, finalBytes: 9000,
                                            compress: .noGain(bytes: 9000)),
                        shippedBytes: nil, runnerUpBytes: nil)
                : .init(outcome: .compressedHeavy(before: 9000, after: 1200, runnerUpBytes: 3400),
                        shippedBytes: 1200, runnerUpBytes: 3400)
        }
        ocr.throwOnRecogniseCall = 1
        let reading = Gate()
        ocr.gate = reading
        let first = try await addOne(env)
        model.compress()
        try await waitUntil(timeout: 5) { ocr.recogniseCallCount == 1 }
        ocr.gate = nil

        // A second file held in the engine keeps the run going.
        let holding = Gate()
        env.stub.gate = holding
        let other = try Fixtures.blankPDF()
        model.add([other])
        try await waitUntil(timeout: 5) { env.stub.callCount == 2 }
        env.stub.gate = nil
        await reading.open()
        try await waitUntil(timeout: 5) {
            if case .failed = model.jobs.first(where: { $0.id == first })?.state { return true }
            return false
        }

        let namesake = try elsewhere(env).appendingPathComponent(env.input.lastPathComponent)
        try FileManager.default.copyItem(at: env.input, to: namesake)
        model.add([namesake])
        let third = try XCTUnwrap(model.jobs.last).id
        try await waitUntil(timeout: 5) {
            if case .done = model.jobs.first(where: { $0.id == third })?.state { return true }
            return false
        }
        let job = try XCTUnwrap(model.jobs.first(where: { $0.id == third }))
        let parked = try XCTUnwrap(model.versions(for: job)?.runnerUp?.url)

        model.cancel()
        await holding.open()
        try await waitUntil(timeout: 5) { !model.isRunning }

        XCTAssertTrue(FileManager.default.fileExists(atPath: parked.path))
    }

    // MARK: drag during a run (spec §6.5)

    /// SUPERSEDES `ToolQueueTests.testAddWhileRunningIsRefused` and
    /// `QueueViewModelTests.testAddIsIgnoredWhileABatchIsRunning`: with names reserved at add time
    /// the race those guards existed to close is gone, so a file dropped mid-run joins the live
    /// batch instead of sitting `.queued` behind it.
    func testAddDuringRunJoinsBatch() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        model.compress()
        // The first job is inside the engine, suspended — so the batch is genuinely live and the
        // launch window still has a slot to re-poll into.
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }

        let latecomerID = try await addOne(env, try Fixtures.textImagePDF())
        XCTAssertEqual(model.jobs.count, 2, "a drop during a run must be admitted (spec §6.5)")
        XCTAssertNotNil(model.reservedDelivery(for: latecomerID),
                        "a mid-run add reserves its name at add, like every other add")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        for job in model.jobs {
            guard case .done = job.state else {
                return XCTFail("row \(job.url.lastPathComponent) never ran: \(job.state)")
            }
        }
        XCTAssertEqual(env.stub.callCount, 2, "the latecomer must have joined the live batch")
    }

    /// A file dropped mid-run must grow the batch's own denominator (`batchRowIDs`), not just its
    /// `runIDs`/`runQueuedIDs` bookkeeping — otherwise the Working screen's fraction/ETA read the
    /// batch as already complete before the latecomer has run, and the recorded history entry
    /// under-counts the batch's `fileCount` (spec §6.5/§6.8).
    func testAddDuringRunGrowsBatchProgressDenominatorAndHistoryFileCount() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }

        _ = try await addOne(env, try Fixtures.textImagePDF())
        XCTAssertEqual(model.jobs.count, 2, "a drop during a run must be admitted (spec §6.5)")

        let fractionWithLatecomerStillQueued = try XCTUnwrap(model.batchProgress).fraction
        XCTAssertLessThan(fractionWithLatecomerStillQueued, 1.0,
                           "the latecomer must count in the denominator, not read as already done")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        for job in model.jobs {
            guard case .done = job.state else {
                return XCTFail("row \(job.url.lastPathComponent) never ran: \(job.state)")
            }
        }

        let recorded = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual(recorded.fileCount, 2,
                        "the recorded history entry must include the mid-run latecomer")
    }

    /// Once a run starts its destination and verb set LOCK for that run's jobs (spec §6.5), and a
    /// file added mid-run reserves against the lock — not against settings the user has moved since.
    func testAddDuringRunReservesAgainstLockedSettings() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let lockedFolder = try XCTUnwrap(model.outputFolder)
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }

        // The settings move under the live run.
        model.outputFolder = try elsewhere(env)
        model.ocrOn = true
        model.compressOn = false

        let latecomerID = try await addOne(env, try Fixtures.textImagePDF())
        let reserved = try XCTUnwrap(model.reservedDelivery(for: latecomerID))
        XCTAssertEqual(reserved.deletingLastPathComponent().canonical.path,
                       lockedFolder.canonical.path,
                       "a mid-run add reserves in the folder the run locked")
        XCTAssertTrue(reserved.lastPathComponent.hasSuffix("-compressed.pdf"),
                      "a mid-run add reserves under the verb set the run locked, got \(reserved.lastPathComponent)")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
    }

    /// Spec §11's width > 1 leg, re-derived per the concurrency lessons: with TWO rows genuinely
    /// inside the engine at once, a mid-run add must still reserve its name atomically through the
    /// main-actor ledger — the single-in-flight tests above cannot catch a reservation race that
    /// only exists when the launch window is actually wide.
    func testAddDuringRunReservesWithTwoRowsInFlight() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate
        _ = try await addOne(env)
        _ = try await addOne(env, try Fixtures.textImagePDF())
        model.compress()
        // Both first rows suspended INSIDE the engine simultaneously — a genuinely wide window.
        try await waitUntil(timeout: 15) { env.stub.callCount == 2 }

        let latecomerID = try await addOne(env, try Fixtures.bornDigitalPDF())
        let reserved = try XCTUnwrap(model.reservedDelivery(for: latecomerID),
                                     "a mid-run add reserves at add even at width 2")
        XCTAssertTrue(reserved.lastPathComponent.hasSuffix("-compressed.pdf"))
        let others = model.jobs.compactMap { model.reservedDelivery(for: $0.id) }
        XCTAssertEqual(Set(others).count, others.count,
                        "no two rows may ever hold the same reserved name")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        XCTAssertEqual(env.stub.callCount, 3, "the latecomer must have joined the wide batch")
    }

    // MARK: releasing reservations (spec §6.5)

    func testReservationReleasedOnRemove() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        let reserved = try XCTUnwrap(model.reservedDelivery(for: id))

        model.remove(try XCTUnwrap(model.jobs.first))
        try await waitUntil(timeout: 5) { model.jobs.isEmpty }
        XCTAssertNil(model.reservedDelivery(for: id), "a removed row releases its reservations")

        let reID = try await addOne(env)
        XCTAssertEqual(model.reservedDelivery(for: reID), reserved,
                       "the freed name must go straight back to the next add, unsuffixed")
    }

    /// ⊗ Clear releases the cleared rows' reservations, so re-adding the same file is not pushed
    /// onto `-compressed-1.pdf` by a ledger entry nothing owns any more. The run is a NO-GAIN so
    /// nothing lands on disk — an on-disk file would suffix the re-add regardless of the ledger,
    /// and this test is about the ledger.
    func testClearReleasesReservationsAndReAddDoesNotSuffix() async throws {
        let env = try HeavyEnv()
        let model = env.model
        env.stub.script = { _, _ in
            .init(outcome: .noGain(bytes: 9000), shippedBytes: nil, runnerUpBytes: nil)
        }
        let id = try await addOne(env)
        let reserved = try XCTUnwrap(model.reservedDelivery(for: id))

        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }
        model.clearList()
        try await waitUntil(timeout: 5) { model.jobs.isEmpty }
        XCTAssertNil(model.reservedDelivery(for: id))

        let reID = try await addOne(env)
        XCTAssertEqual(model.reservedDelivery(for: reID), reserved,
                       "⊗ Clear must release the cleared rows' reservations")
    }

    // MARK: ledger invalidation while idle (spec §6.5's four triggers)

    func testFolderChangeReReservesWhileIdle() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        let destination = try elsewhere(env)

        model.outputFolder = destination

        let reserved = try XCTUnwrap(model.reservedDelivery(for: id))
        XCTAssertEqual(reserved.deletingLastPathComponent().canonical.path,
                       destination.canonical.path,
                       "a save-destination change while idle re-reserves the row")
    }

    /// Delivered suffixes are pinned by spec §6.5: any run including Compress delivers
    /// `-compressed.pdf`; an OCR-only run delivers `-ocr.pdf`. Toggling the batch verb set while
    /// idle re-reserves under the new suffix, and drops the runner-up name an OCR-only row can
    /// never produce.
    func testVerbSetChangeFlipsSuffix() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
            .lastPathComponent.hasSuffix("-compressed.pdf"))
        XCTAssertNotNil(model.reservedAlternate(for: id))

        model.ocrOn = true
        model.compressOn = false

        XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
            .lastPathComponent.hasSuffix("-ocr.pdf"),
                      "an OCR-only run delivers <name>-ocr.pdf")
        XCTAssertNil(model.reservedAlternate(for: id),
                     "an OCR-only row runs no compress leg, so it can retain no runner-up")

        model.compressOn = true
        XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
            .lastPathComponent.hasSuffix("-compressed.pdf"),
                      "turning Compress back on re-reserves the compressed name")
    }

    /// SUPERSEDES the plan's `testPerRowOCROverrideFlipsSuffix`, which is unreachable: the
    /// delivered suffix keys on whether the row's effective verb set includes COMPRESS, and
    /// Compress is batch-level only — spec §6.1 lists exactly three per-row overrides
    /// (`preset`, `rebuildScan`, `ocr`) and design screen 04c offers exactly three controls
    /// (Quality, Sharp text, Read the text). No per-row control can therefore move the
    /// suffix; spec §11's per-row suffix-switch leg over-reached. The batch leg is covered by
    /// `testVerbSetChangeFlipsSuffix` above. Reported as a spec defect.
    func testPerRowOCROverrideLeavesTheSuffixToTheBatchCompressVerb() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)

        model.setOverride(RowOverride(ocr: true), for: id)
        XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
            .lastPathComponent.hasSuffix("-compressed.pdf"),
                      "a row opting into OCR still ships a compressed file")

        model.setOverride(RowOverride(ocr: false), for: id)
        XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
            .lastPathComponent.hasSuffix("-compressed.pdf"),
                      "a row opting out of OCR still ships a compressed file")

        // And on an OCR-only batch the row keeps `-ocr.pdf` in BOTH directions: opting out is
        // refused by the per-row verb floor (spec §6.1), so the suffix cannot move that way either.
        model.ocrOn = true
        model.compressOn = false
        for override in [RowOverride(ocr: true), RowOverride(ocr: false)] {
            model.setOverride(override, for: id)
            XCTAssertTrue(try XCTUnwrap(model.reservedDelivery(for: id))
                .lastPathComponent.hasSuffix("-ocr.pdf"))
        }
    }

    /// The `rebuildScan` opt-out removes the only name a rebuild would need; opting back in
    /// reserves it again (spec §6.5's "a `rebuildScan` change adds/removes the alternate name").
    func testRebuildScanFlipAddsAndRemovesAlternateReservation() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        let alternate = try XCTUnwrap(model.reservedAlternate(for: id))

        model.setOverride(RowOverride(rebuildScan: false), for: id)
        XCTAssertNil(model.reservedAlternate(for: id),
                     "a row that will not be rebuilt needs no runner-up name")

        model.setOverride(RowOverride(rebuildScan: true), for: id)
        XCTAssertEqual(model.reservedAlternate(for: id), alternate,
                       "opting back in re-reserves the same free name")
    }

    func testRebindReReservesWhileIdle() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        let before = try XCTUnwrap(model.reservedDelivery(for: id))

        let replacement = try Fixtures.textImagePDF()
        model.rebind(id, to: replacement)

        let after = try XCTUnwrap(model.reservedDelivery(for: id))
        XCTAssertNotEqual(after, before)
        XCTAssertTrue(after.lastPathComponent.hasPrefix(
            replacement.deletingPathExtension().lastPathComponent),
                      "a rebind re-reserves against the file the row now points at, got \(after.lastPathComponent)")
    }

    /// "Find it…" is a FULL state reset: the problem goes, the row re-enters `canStart`'s healthy
    /// count, and the estimate is re-derived from the new file rather than left stale.
    func testRebindClearsProblemAndRequeuesRow() async throws {
        let env = try HeavyEnv(timeBudget: 5)
        let model = env.model
        let id = try await addOne(env, try Fixtures.corruptPDF())
        try await waitUntil(timeout: 5) { model.inspections[id]?.problem != nil }
        XCTAssertEqual(model.inspections[id]?.problem, .unreadable)
        XCTAssertFalse(model.canStart, "a queue of nothing but problem rows cannot start")

        model.rebind(id, to: env.input)

        try await waitUntil(timeout: 5) { model.inspections[id]?.problem == nil }
        XCTAssertTrue(isPending(model.jobs.first?.state))
        XCTAssertTrue(model.canStart, "the rebound row rejoins the healthy count")
        try await waitUntil(timeout: 5) { model.jobs.first?.estimate != nil }

        // The same reset reaches a row that FAILED rather than one that arrived broken.
        let failing = try HeavyEnv()
        failing.stub.throwOnCall = 1
        _ = try await addOne(failing)
        failing.model.compress()
        try await waitUntil(timeout: 15) { !failing.model.isRunning }
        let failedID = try XCTUnwrap(failing.model.jobs.first).id
        guard case .failed = try XCTUnwrap(failing.model.jobs.first).state else {
            return XCTFail("expected a failed row to rebind from")
        }
        failing.model.rebind(failedID, to: try Fixtures.textImagePDF())
        XCTAssertTrue(isPending(failing.model.jobs.first?.state),
                      "a rebind returns even a failed row to the start of its life")
    }

    // MARK: verb floors and the Start gate (spec §6.1)

    /// No row can reach "nothing to do" through overrides: on a Compress-off batch the row's OCR
    /// toggle is its LAST verb, and turning it off is refused by `effectiveVerbs`' floor. The
    /// override itself is KEPT (dropping it destroyed neighbouring fields — see
    /// `QueueViewStateTests.testQualityOverrideSurvivesACompressOffBatchAndALaterWriteToAnotherField`);
    /// what the floor governs is what RUNS.
    func testOverrideVerbFloorBlocksLastVerbOff() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        model.ocrOn = true
        model.compressOn = false

        model.setOverride(RowOverride(ocr: false), for: id)

        let verbs = model.effectiveVerbs(for: id)
        XCTAssertFalse(verbs.compress)
        XCTAssertTrue(verbs.ocr, "and the row keeps its last verb (spec §6.1)")
    }

    /// The other direction of spec §6.10's mutual exclusion: `SelfUpdater.isBusy` refuses an
    /// update while a batch runs, but nothing previously refused a batch started AFTER the swap
    /// began — the aside-swap + terminate would then land mid-batch, killing the run unannounced.
    func testCanStartRefusedWhileUpdating() async throws {
        var updating = false
        let env = try HeavyEnv(isUpdating: { updating })
        let model = env.model
        _ = try await addOne(env)
        XCTAssertTrue(model.canStart)

        updating = true
        XCTAssertFalse(model.canStart, "a batch must not start into a swap already in flight")

        updating = false
        XCTAssertTrue(model.canStart, "the update finishing (e.g. .failed) unblocks Start again")
    }

    func testZeroVerbsDisablesStart() async throws {
        let env = try HeavyEnv()
        let model = env.model
        _ = try await addOne(env)
        XCTAssertTrue(model.canStart)

        model.compressOn = false
        XCTAssertFalse(model.canStart, "zero verbs ⇒ Start disabled (spec §6.1)")

        model.ocrOn = true
        XCTAssertTrue(model.canStart, "one verb is enough")
    }

    /// A row that could not be opened at add time is not work the batch can do, so it must not
    /// enable Start on its own — nor may a row the user has skipped.
    func testProblemRowExcludedFromCanStart() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let brokenID = try await addOne(env, try Fixtures.corruptPDF())
        try await waitUntil(timeout: 5) { model.inspections[brokenID]?.problem != nil }
        XCTAssertFalse(model.canStart, "a problem row is not a healthy row")

        let healthyID = try await addOne(env)
        XCTAssertTrue(model.canStart)

        model.setSkipped(true, for: healthyID)
        XCTAssertFalse(model.canStart, "a skipped row is excluded from the healthy count too")

        model.setSkipped(false, for: healthyID)
        XCTAssertTrue(model.canStart)
    }

    /// A skipped row is excluded from the run itself, not merely from the button: it stays in the
    /// list, `.queued` and untouched, and the engine is never asked to look at it.
    func testSkippedRowIsExcludedFromTheRun() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let skippedID = try await addOne(env)
        _ = try await addOne(env, try Fixtures.textImagePDF())

        model.setSkipped(true, for: skippedID)
        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertEqual(env.stub.callCount, 1, "the skipped row must never reach the engine")
        XCTAssertTrue(isPending(model.jobs.first(where: { $0.id == skippedID })?.state),
                      "a skipped row is left exactly as it was — never run, never failed")
    }

    // MARK: row-scoped preset state (spec §6.1, step 5)

    /// Arming compares against the ROW's effective preset, not the batch's: an override that
    /// already matches the row's own preset leaves it alone even when the batch has moved.
    func testArmingUsesRowEffectivePreset() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.preset = .balanced
        let job = try await env.runToDone()

        // The batch moves; without an override the row arms at the batch's preset.
        model.preset = .smallestSize
        XCTAssertEqual(model.recompressState(for: try XCTUnwrap(model.jobs.first)),
                       .armed(.smallestSize))

        // The row overrides back to its OWN preset: nothing to recompress, so it disarms.
        model.setOverride(RowOverride(preset: .balanced), for: job.id)
        XCTAssertEqual(model.recompressState(for: try XCTUnwrap(model.jobs.first)), .none,
                       "an overridden row is measured against its own effective preset")
    }

    /// Futility is keyed by `(id, effective preset, verb set)`: a no-gain at one verb set says
    /// nothing about a run that also reads the text, so adding OCR must re-open the row.
    func testFutilityKeyIncludesVerbSet() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.preset = .balanced
        env.stub.script = { _, _ in
            .init(outcome: .noGain(bytes: 9000), shippedBytes: nil, runnerUpBytes: nil)
        }
        _ = try await addOne(env)
        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertEqual(model.recompressState(for: try XCTUnwrap(model.jobs.first)),
                       .futile(.balanced), "a no-gain at this preset and verb set is futile")

        model.ocrOn = true
        XCTAssertNotEqual(model.recompressState(for: try XCTUnwrap(model.jobs.first)),
                          .futile(.balanced),
                          "the futile record belongs to the verb set that produced it")
    }

    /// The analysis is cached per FILE but priced against the row's rebuild opt-out (spec §6.7),
    /// so flipping "Sharp text" while the queue is idle must RE-PRICE the row: the cached
    /// figure was the rebuild's, and the row will now take the gs-only path. Sibling of the
    /// reservation invalidation asserted above.
    func testRebuildOptOutRepricesRowEstimate() async throws {
        let env = try HeavyEnv(contentType: .scanColour, timeBudget: 5)
        let model = env.model
        model.preset = .balanced
        let id = try await addOne(env)
        try await waitUntil(timeout: 5) { model.jobs.first?.estimate != nil }
        let rebuilt = try XCTUnwrap(model.jobs.first?.estimate?.predictedBytes)

        model.setOverride(RowOverride(rebuildScan: false), for: id)
        try await waitUntil(timeout: 5) {
            (model.jobs.first?.estimate?.predictedBytes ?? rebuilt) != rebuilt
        }

        XCTAssertGreaterThan(try XCTUnwrap(model.jobs.first?.estimate?.predictedBytes), rebuilt,
                             "a row that will not be rebuilt must be priced on the gs-only path")

        model.setOverride(nil, for: id)
        try await waitUntil(timeout: 5) { model.jobs.first?.estimate?.predictedBytes == rebuilt }
        XCTAssertEqual(model.jobs.first?.estimate?.predictedBytes, rebuilt,
                       "opting back in restores the rebuild's own figure")
    }

    /// The row's displayed estimate is keyed by the row's own preset — showing the batch preset's
    /// number on an overridden row is two different figures for one file.
    func testOverriddenRowEstimateUsesRowPreset() async throws {
        let env = try HeavyEnv(timeBudget: 5)
        let model = env.model
        model.preset = .maximumQuality
        let id = try await addOne(env)
        try await env.waitForEveryEstimate()
        let analysis = try XCTUnwrap(model.analysis(for: try XCTUnwrap(model.jobs.first)))
        let atSmallest = try XCTUnwrap(analysis.estimates[.smallestSize]?.predictedBytes)
        let atMaximum = try XCTUnwrap(analysis.estimates[.maximumQuality]?.predictedBytes)
        XCTAssertNotEqual(atSmallest, atMaximum, "the fixture must price the two presets apart")
        // The list hears of a figure a moment after it arrives.
        try await waitUntil(timeout: 5) { model.jobs.first?.estimate?.predictedBytes == atMaximum }

        model.setOverride(RowOverride(preset: .smallestSize), for: id)

        XCTAssertEqual(model.jobs.first?.estimate?.predictedBytes, atSmallest,
                       "an overridden row shows the estimate for the preset it will run at")
    }

    /// R16's provenance, re-derived per row: the preset recorded against the delivered version is
    /// the one the row actually ran at, or a later `recompressState` reads the row against a
    /// preset it was never compressed at.
    func testOverriddenRowRecordsItsOwnPresetAsProvenance() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.preset = .balanced
        let id = try await addOne(env)
        model.setOverride(RowOverride(preset: .maximumQuality), for: id)

        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertEqual(env.stub.presets, [.maximumQuality],
                       "the row is dispatched at its own preset")
        XCTAssertEqual(model.versions(for: try XCTUnwrap(model.jobs.first))?.rowPreset,
                       .maximumQuality,
                       "and the version it delivered records that preset, not the batch's")
    }

    // MARK: add-time inspection (spec §6.6)

    func testInspectionProducesTheReadyScreenMetaLine() async throws {
        let env = try HeavyEnv(timeBudget: 5)
        let model = env.model
        let id = try await addOne(env, try Fixtures.bornDigitalPDF(pages: 3))
        try await waitUntil(timeout: 5) {
            model.inspections[id]?.pageCount != nil && model.inspections[id]?.contentType != nil
        }

        let inspection = try XCTUnwrap(model.inspections[id])
        XCTAssertEqual(inspection.pageCount, 3)
        XCTAssertEqual(inspection.hasTextLayer, true)
        XCTAssertEqual(inspection.contentType, .bornDigital)
        XCTAssertEqual(inspection.metaLine, "3 pages, text and vectors")
        XCTAssertEqual(model.pageCount(for: try XCTUnwrap(model.jobs.first)), 3)
    }

    /// A locked file surfaces as a problem row immediately, before any run (spec §6.6) — with the
    /// handoff's own copy and no password affordance (D3).
    func testLockedFileIsAProblemRowAtAddTime() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env, try Fixtures.encryptedPDF())
        try await waitUntil(timeout: 5) { model.inspections[id]?.problem != nil }

        XCTAssertEqual(model.inspections[id]?.problem, .locked)
        XCTAssertEqual(model.inspections[id]?.metaLine, "Needs a password to open")
    }

    /// A file that has gone between the picker and the add is a problem row, not a silent row.
    func testMissingFileIsAProblemRowAtAddTime() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let doomed = try Fixtures.imagePDF()
        try FileManager.default.removeItem(at: doomed)
        let id = try await addOne(env, doomed)
        try await waitUntil(timeout: 5) { model.inspections[id]?.problem != nil }

        XCTAssertEqual(model.inspections[id]?.problem, .missing)
        XCTAssertEqual(model.inspections[id]?.metaLine, "Moved or renamed since you added it")
    }

    func testAFileThatMayNotBeReadSaysSoAndIsLookedAtAgain() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let shut = try Fixtures.imagePDF()
        func allow(_ permissions: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: shut.path)
        }
        try allow(0o000)
        defer { try? allow(0o644) }
        let id = try await addOne(env, shut)
        try await waitUntil(timeout: 5) { model.inspections[id]?.problem != nil }

        XCTAssertEqual(model.inspections[id]?.problem, .notAllowed)
        XCTAssertEqual(model.inspections[id]?.metaLine,
                       "Toolbox isn't allowed to open this file. Check its permissions.")

        try allow(0o644)
        model.lookForReturnedFiles()

        try await waitUntil(timeout: 5) { model.inspections[id]?.problem == nil }
    }

    func testFilesThatAreNotPDFsAreSaidToBeLeftOutAndTheLineGoesByItself() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.noticeDuration = .milliseconds(100)
        let letter = URL(fileURLWithPath: "/files/letter.txt")

        model.add([letter])

        XCTAssertEqual(model.notPDFNotice, "Only PDFs can be added")
        XCTAssertTrue(model.jobs.isEmpty)
        try await waitUntil(timeout: 5) { model.notPDFNotice == nil }

        // A drop hands its files over one at a time.
        model.add([letter])
        model.add([env.input])
        XCTAssertEqual(model.notPDFNotice, "Only PDFs can be added. 1 file was left out.")
        model.add([letter])
        XCTAssertEqual(model.notPDFNotice, "Only PDFs can be added. 2 files were left out.")
        try await waitUntil(timeout: 5) { model.notPDFNotice == nil }
    }

    func testEachAdditionIsCountedOnItsOwnAndEveryRejectionIsTold() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.additionGap = .milliseconds(50)
        let letter = URL(fileURLWithPath: "/files/letter.txt")

        model.add([letter])
        XCTAssertEqual(model.notPDFRejections, 1)

        try await Task.sleep(for: .milliseconds(100))
        model.add([env.input])

        XCTAssertEqual(model.notPDFNotice, "Only PDFs can be added", "nothing was left out of this one")
        XCTAssertEqual(model.notPDFRejections, 1)

        try await Task.sleep(for: .milliseconds(100))
        model.add([letter])

        XCTAssertEqual(model.notPDFNotice, "Only PDFs can be added")
        XCTAssertEqual(model.notPDFRejections, 2, "the same words, said again")
    }

    func testOnlyALockedFileNotYetTriedIsWaitingForItsPassword() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let locked = try await addOne(env, try Fixtures.encryptedPDF())
        let broken = try await addOne(env, try Fixtures.corruptPDF())
        try await waitUntil(timeout: 5) {
            model.inspections[locked]?.problem != nil && model.inspections[broken]?.problem != nil
        }

        XCTAssertEqual(model.jobs.map { model.isWaitingForPassword($0) }, [true, false])
    }

    // MARK: the mid-run reservation switch (the ledger surface F5a's rescue drives)

    /// `reserveDelivery(suffix:for:)` is the ledger's ONE mid-run mutation: it releases whatever
    /// delivery name the row held and hands back a fresh one under the new suffix, keeping the
    /// row's runner-up reservation intact. `releaseDelivery` drops the name for a row that ships
    /// nothing at all.
    func testMidRunReservationSwitchReplacesTheDeliveryNameOnly() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await addOne(env)
        let compressed = try XCTUnwrap(model.reservedDelivery(for: id))
        let alternate = try XCTUnwrap(model.reservedAlternate(for: id))

        let rescued = try XCTUnwrap(model.reserveDelivery(suffix: "ocr", for: id))

        XCTAssertTrue(rescued.lastPathComponent.hasSuffix("-ocr.pdf"))
        XCTAssertEqual(model.reservedDelivery(for: id), rescued)
        XCTAssertEqual(model.reservedAlternate(for: id), alternate,
                       "only the delivery name changes")

        // The released `-compressed` name is free again for the next file of that name.
        let namesake = try elsewhere(env).appendingPathComponent(env.input.lastPathComponent)
        try FileManager.default.copyItem(at: env.input, to: namesake)
        let otherID = try await addOne(env, namesake)
        XCTAssertEqual(model.reservedDelivery(for: otherID), compressed)

        model.releaseDelivery(for: id)
        XCTAssertNil(model.reservedDelivery(for: id))
    }

    // MARK: startTitle's queued figure (the run's own partition, not pendingCount)

    /// `startTitle`'s "Compress N · Recompress M" branch only shows its queued figure once
    /// something is also armed — reached here via Add More onto a finished, re-selected-preset
    /// batch. A locked row sits `.queued` (spec §6.6) alongside a clean one but never joins a run,
    /// so the "Compress N" figure must count `healthyQueuedCount`, not `pendingCount` (which
    /// counts the locked row too).
    func testStartTitleCountsOnlyHealthyQueuedRowsNotEveryPendingRow() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.preset = .balanced
        _ = try await env.runToDone()
        model.preset = .smallestSize
        XCTAssertEqual(model.armedCount, 1, "re-selecting the preset arms the finished row")

        _ = try await addOne(env, try Fixtures.encryptedPDF())
        try await waitUntil(timeout: 5) { model.inspections.values.contains { $0.problem == .locked } }
        _ = try await addOne(env, try Fixtures.textImagePDF())

        XCTAssertEqual(model.pendingCount, 2, "both new rows are still queued/analysing")
        XCTAssertEqual(model.healthyQueuedCount, 1, "only the clean row can actually run")
        XCTAssertEqual(QueueFooterView.startTitle(model: model), "Compress 1 · Recompress 1",
                       "the caption must not promise the locked row will run")
    }
}
