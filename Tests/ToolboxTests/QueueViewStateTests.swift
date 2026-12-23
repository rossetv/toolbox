// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import CoreGraphics
import PDFKit
import SwiftUI
import Vision
import XCTest
@testable import Toolbox

/// Track P-A's own tests: `QueueView`'s screen-state derivation, its drop-acceptance seam, the
/// row-open target `QueueRowsView` computes, and the footer's all-OCR-batch copy rule (spec
/// §6.3's forbidden "0 MB saved" string). A SwiftUI body cannot be unit-tested directly, so every
/// assertion here targets a pure function or method the six view files expose internally.
@MainActor
final class QueueViewStateTests: XCTestCase {

    // MARK: screen-state selection

    func testScreenStateEmptyWhenNoJobs() {
        XCTAssertEqual(QueueView.screenState(jobs: [], isRunning: false, inspections: [:]), .empty)
    }

    func testScreenStateReadyBeforeAnythingHasRun() {
        let jobs = [ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf")),
                    ToolJob(url: URL(fileURLWithPath: "/tmp/b.pdf"))]
        XCTAssertEqual(QueueView.screenState(jobs: jobs, isRunning: false, inspections: [:]), .ready)
    }

    /// A locked/missing/unreadable row surfaces INLINE on the Ready screen (spec §6.6) — it does
    /// not, by itself, promote the screen to `.problems`; nothing has run yet.
    func testScreenStateReadyWithAnUnresolvedProblemRowPresent() {
        let problemJob = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        let inspections = [problemJob.id: RowInspection(problem: .locked)]
        let healthyJob = ToolJob(url: URL(fileURLWithPath: "/tmp/healthy.pdf"))
        XCTAssertEqual(QueueView.screenState(jobs: [problemJob, healthyJob], isRunning: false,
                                             inspections: inspections), .ready)
    }

    func testScreenStateWorkingWheneverIsRunningRegardlessOfJobStates() {
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        job.state = .running(0.4)
        XCTAssertEqual(QueueView.screenState(jobs: [job], isRunning: true, inspections: [:]), .working)
    }

    func testScreenStateFinishedWhenEveryRowSucceededCleanly() {
        var a = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        a.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        var b = ToolJob(url: URL(fileURLWithPath: "/tmp/b.pdf"))
        b.state = .done(RowOutcome(originalBytes: 10, finalBytes: 10, compress: .noGain(bytes: 10)))
        XCTAssertEqual(QueueView.screenState(jobs: [a, b], isRunning: false, inspections: [:]), .finished)
    }

    func testScreenStateProblemsWhenAnyRowFailed() {
        var a = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        a.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        var failed = ToolJob(url: URL(fileURLWithPath: "/tmp/b.pdf"))
        failed.state = .failed("Couldn't be compressed")
        XCTAssertEqual(QueueView.screenState(jobs: [a, failed], isRunning: false, inspections: [:]), .problems)
    }

    /// Screen 10's own shape: a batch has run and left an unresolved problem row behind (never
    /// skipped, never run — it was excluded from the batch entirely) alongside rows that
    /// finished. `allFinished` would read this as "not finished" forever (the problem row never
    /// reaches a terminal state) — this derivation reads the jobs directly instead.
    func testScreenStateProblemsWhenAnUnresolvedProblemRowOutlivesTheRun() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        let stuck = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        let inspections = [stuck.id: RowInspection(problem: .locked)]
        XCTAssertEqual(QueueView.screenState(jobs: [done, stuck], isRunning: false, inspections: inspections), .problems)
    }

    /// A skipped problem row is resolved-by-skip (screenState's own doc comment) — it must NOT
    /// pin the screen on `.problems` forever alongside otherwise-finished rows.
    func testScreenStateFinishedWhenOnlyUnresolvedRowWasSkipped() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        let skipped = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        let inspections = [skipped.id: RowInspection(problem: .locked)]
        XCTAssertEqual(QueueView.screenState(jobs: [done, skipped], isRunning: false,
                                             inspections: inspections, skipped: [skipped.id]), .finished)
    }

    /// Add More on a finished batch (spec §7): a clean `.queued` row (no problem, not skipped)
    /// alongside terminal rows must pull the screen back to `.ready` — the strand this finding
    /// fixed — with `canStart` agreeing there is runnable work, never `.ready` with Start refused.
    func testScreenStateReadyWhenACleanQueuedRowJoinsAFinishedBatch() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        let added = ToolJob(url: URL(fileURLWithPath: "/tmp/added.pdf"))
        XCTAssertEqual(QueueView.screenState(jobs: [done, added], isRunning: false, inspections: [:]), .ready)
    }

    /// End-to-end: the exact repro (finished batch → Add More) through the real pipeline. The
    /// screen must return to `.ready` and `canStart` must agree the new row is runnable.
    func testAddMoreOnAFinishedBatchReturnsToReadyAndCanStartRunsIt() async throws {
        let env = try HeavyEnv()
        _ = try await env.runToDone()
        XCTAssertEqual(QueueView.screenState(jobs: env.model.jobs, isRunning: env.model.isRunning,
                                             inspections: env.model.inspections,
                                             skipped: env.model.skippedRows), .finished,
                       "sanity: the batch really is finished before Add More")

        try await env.addRow(Fixtures.textImagePDF())

        XCTAssertEqual(QueueView.screenState(jobs: env.model.jobs, isRunning: env.model.isRunning,
                                             inspections: env.model.inspections,
                                             skipped: env.model.skippedRows), .ready,
                       "the added clean row must pull the screen back to .ready, never stranding it")
        XCTAssertTrue(env.model.canStart, "the added clean row must be startable, not stranded")
    }

    /// The sibling behaviour landed this round (8753c76) must survive: a skipped problem row
    /// alone, with nothing else queued, must NOT flip a finished batch back to `.ready`/`.problems`.
    func testScreenStateFinishedWhenOnlyRowBesideTerminalIsASkippedProblem() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        let skipped = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        let inspections = [skipped.id: RowInspection(problem: .locked)]
        XCTAssertEqual(QueueView.screenState(jobs: [done, skipped], isRunning: false,
                                             inspections: inspections, skipped: [skipped.id]), .finished)
    }

    /// A clean pending row alongside an unresolved problem row must still report `.problems` — a
    /// clean row never launders away a genuine unresolved problem left behind by the batch.
    func testScreenStateProblemsWhenACleanPendingRowJoinsAnUnresolvedProblemRow() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        let stuck = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        let added = ToolJob(url: URL(fileURLWithPath: "/tmp/added.pdf"))
        let inspections = [stuck.id: RowInspection(problem: .locked)]
        XCTAssertEqual(QueueView.screenState(jobs: [done, stuck, added], isRunning: false,
                                             inspections: inspections), .problems)
    }

    /// Likewise a clean pending row must not launder away a failed row.
    func testScreenStateProblemsWhenACleanPendingRowJoinsAFailedRow() {
        var failed = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        failed.state = .failed("Couldn't be compressed")
        let added = ToolJob(url: URL(fileURLWithPath: "/tmp/added.pdf"))
        XCTAssertEqual(QueueView.screenState(jobs: [failed, added], isRunning: false, inspections: [:]), .problems)
    }

    /// Finding B/A repro: a skipped `.failed` row is resolved-by-skip, same as a skipped problem
    /// row — it must not pin the screen on `.problems` by itself.
    func testScreenStateFinishedWhenOnlyFailedRowWasSkipped() {
        var done = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        done.state = .done(RowOutcome(originalBytes: 100, finalBytes: 50, compress: .compressed(before: 100, after: 50)))
        var skippedFailed = ToolJob(url: URL(fileURLWithPath: "/tmp/b.pdf"))
        skippedFailed.state = .failed("Couldn't be compressed")
        XCTAssertEqual(QueueView.screenState(jobs: [done, skippedFailed], isRunning: false,
                                             inspections: [:], skipped: [skippedFailed.id]), .finished)
    }

    /// Finding A's exact repro: Add More on a batch carrying a failed row must not strand the new
    /// clean row — it must pull the screen back to `.ready` (mixed failed+pending rows on screen
    /// 03) so Start is reachable, never leaving it on `.problems` where the footer has no Start.
    func testScreenStateReadyWhenACleanPendingRowJoinsAFailedRowThatWasSkipped() {
        var skippedFailed = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        skippedFailed.state = .failed("Couldn't be compressed")
        let added = ToolJob(url: URL(fileURLWithPath: "/tmp/added.pdf"))
        XCTAssertEqual(QueueView.screenState(jobs: [skippedFailed, added], isRunning: false,
                                             inspections: [:], skipped: [skippedFailed.id]), .ready)
    }

    // MARK: rows dim while Quality/OCR popover is open (spec §7, DESIGN.md §9 04/04b)

    func testRowsDimOpacityFullWhenNeitherPopoverIsOpen() {
        XCTAssertEqual(QueueView.rowsDimOpacity(qualityOpen: false, ocrOpen: false), 1.0)
    }

    func testRowsDimOpacityDimsToFortyPercentWhileQualityPopoverIsOpen() {
        XCTAssertEqual(QueueView.rowsDimOpacity(qualityOpen: true, ocrOpen: false), 0.4)
    }

    func testRowsDimOpacityDimsToFortyPercentWhileOCRPopoverIsOpen() {
        XCTAssertEqual(QueueView.rowsDimOpacity(qualityOpen: false, ocrOpen: true), 0.4)
    }

    func testRowsDimOpacityDimsWhenBothPopoversAreSomehowOpen() {
        XCTAssertEqual(QueueView.rowsDimOpacity(qualityOpen: true, ocrOpen: true), 0.4)
    }

    // MARK: drop acceptance — the invariant is "never gated on state" (spec §6.5)

    func testAcceptDropAddsWhenIdle() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        let view = makeView(model: model)
        let url = try! Fixtures.imagePDF()
        XCTAssertTrue(view.acceptDrop([url]))
        XCTAssertEqual(model.jobs.count, 1)
    }

    func testAcceptDropAddsDuringALiveRun() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        let view = makeView(model: env.model)
        _ = try await env.addRow()
        env.model.compress()
        // The first job is inside the engine, suspended — so the batch is genuinely live
        // (mirrors `QueueAdmissionTests.testAddDuringRunJoinsBatch`'s own construction).
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }
        XCTAssertTrue(env.model.isRunning)

        let secondURL = try Fixtures.textImagePDF()
        XCTAssertTrue(view.acceptDrop([secondURL]),
                      "QueueView.acceptDrop must never gate on isRunning (spec §6.5)")
        XCTAssertEqual(env.model.jobs.count, 2, "a drop mid-run must be admitted")

        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }
    }

    // MARK: drop refused while the Choose Files/Choose Folder panel is up (the one modal exception)

    func testShouldAcceptDropRefusesWhileModalWindowPresented() {
        XCTAssertFalse(QueueView.shouldAcceptDrop(modalWindowPresented: true, sheetPresented: false))
    }

    func testShouldAcceptDropAllowsWhenNoModalWindowPresented() {
        XCTAssertTrue(QueueView.shouldAcceptDrop(modalWindowPresented: false, sheetPresented: false))
    }

    /// An in-window sheet is a modal too — `NSApp.modalWindow` is nil for one by construction, so
    /// the gate has to be told about it or a drag lands in a queue a sheet has already snapshotted.
    func testShouldAcceptDropRefusesWhileAnInWindowSheetIsPresented() {
        XCTAssertFalse(QueueView.shouldAcceptDrop(modalWindowPresented: false, sheetPresented: true))
    }

    func testAcceptDropRefusesAndDoesNotMutateQueueWhileModalWindowPresented() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        let view = makeView(model: model)
        let url = try! Fixtures.imagePDF()
        XCTAssertFalse(view.acceptDrop([url], modalWindowPresented: true),
                       "a drop underneath the Choose Files panel must be refused")
        XCTAssertEqual(model.jobs.count, 0, "the queue must not mutate underneath the modal panel")
    }

    // MARK: row-open target ("Return on a focused row invokes onOpen")

    func testUrlToOpenFallsBackToOriginalWhenNothingHasRunYet() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        let job = ToolJob(url: URL(fileURLWithPath: "/tmp/plain.pdf"))
        XCTAssertEqual(QueueRowsView.urlToOpen(for: job, model: model), job.url)
    }

    func testUrlToOpenPrefersTheStoresShippedVersion() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let shipped = try XCTUnwrap(env.model.versions(for: job)?.shipped?.url)
        XCTAssertEqual(QueueRowsView.urlToOpen(for: job, model: env.model), shipped,
                       "the STORE's shipped file, not job.resultURL, is authoritative")
    }

    // MARK: footer copy — spec §6.3's forbidden string

    func testWorkingFooterNeverSaysZeroMBSaved() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        // No `batchProgress` at all (nothing has run) is the degenerate case of "nothing saved
        // yet" — the headline must still never read "0 MB saved so far".
        let headline = QueueFooterView.workingHeadline(model: model)
        XCTAssertFalse(headline.contains("0 "), "never a bare zero-byte saved figure: \(headline)")
        XCTAssertFalse(headline.localizedCaseInsensitiveContains("0 mb"))
    }

    /// The scenario the plan names directly: an all-OCR batch (noGain compress verdict, OCR
    /// `.added`) delivers `-ocr.pdf` with no shipped-version savings (spec §6.5) — the footer
    /// must read the searchable count, never "0 MB saved". Driven through the REAL pipeline
    /// (`StubCompressEngine`/`StubOCREngine`), mirroring `QueuePassTests`' own
    /// `testNoGainWithOCRDeliversOcrName` construction, rather than a hand-built store row.
    func testAllOCRBatchFooterNeverSaysZeroSaved() async throws {
        let pageText: [Int: [PositionedText]] = [0: [PositionedText(
            text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]]
        let added = RecognisedDocument(pageText: pageText,
                                       geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                       pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let ocr = StubOCREngine(document: added)
        let env = try HeavyEnv(ocrEngine: ocr)
        env.model.ocrOn = true
        env.stub.script = { _, _ in
            .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
        }
        _ = try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        XCTAssertNil(env.model.jobs.first.flatMap { env.model.displayedSizes(for: $0) },
                     "an OCR-only delivery makes no before/after claim")
        let headline = QueueFooterView.workingHeadline(model: env.model)
        XCTAssertFalse(headline.localizedCaseInsensitiveContains("0 mb"), "forbidden string: \(headline)")
        XCTAssertEqual(headline, "1 file made searchable so far")
    }

    /// Compress-only rows carry no searchability claim in either direction (spec §6.4's absence
    /// rule) — asserted against a REAL compress-only delivery (`HeavyEnv`'s own MRC pair, OCR
    /// never engaged), never a hand-built stand-in.
    func testCompressOnlyRowHasNoSearchabilitySubtitleEitherWay() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let descriptor = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        XCTAssertFalse(descriptor.meta.localizedCaseInsensitiveContains("searchable"),
                       "a compress-only row must not claim searchable OR not-searchable: \(descriptor.meta)")
    }

    /// A file nothing was needed for shows the one size it has, and no saving.
    func testARowNothingWasNeededForShowsItsOneSize() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/test.pdf"))
        let outcome = RowOutcome(
            originalBytes: 1000,
            finalBytes: 1000,
            compress: .noGain(bytes: 1000),
            ocr: nil,
            shippedVariant: nil,
            runnerUp: nil
        )
        job.state = .done(outcome)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .finished)
        XCTAssertEqual(descriptor.meta, "Already as small as it can be")
        XCTAssertEqual(descriptor.trailing, .status(text: QueueByteFormat.string(1000), kind: .unchanged))
    }

    /// Text was added to a file that could not be made smaller: a new file, but no saving. The row
    /// says both, with the new file's real size.
    func testTextAddedWithoutASavingClaimsNone() async throws {
        let pageText: [Int: [PositionedText]] = [0: [PositionedText(
            text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]]
        let added = RecognisedDocument(pageText: pageText,
                                       geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                       pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let ocr = StubOCREngine(document: added)
        let env = try HeavyEnv(ocrEngine: ocr)
        env.model.ocrOn = true
        env.stub.script = { _, _ in
            .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
        }
        _ = try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 15) { !env.model.isRunning }
        let job = try XCTUnwrap(env.model.jobs.first)

        let descriptor = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        XCTAssertEqual(descriptor.meta, "Now searchable, but couldn't be made smaller")
        let delivered = QueueByteFormat.string(TestSupport.fileSize(try XCTUnwrap(job.resultURL)))
        switch descriptor.trailing {
        case .sizeColumn(let before, let after, let kind, _):
            XCTAssertEqual(before, QueueByteFormat.string(9_000))
            XCTAssertEqual(after, delivered)
            XCTAssertEqual(kind, .warn)
        case .status(let size, let kind):
            XCTAssertEqual(size, delivered)
            XCTAssertEqual(kind, .warn)
        default:
            XCTFail("expected the file's size, got \(descriptor.trailing)")
        }
    }

    // MARK: row sizes

    /// Views ask for a size on every redraw, so it is read once per file; a row pointed at another
    /// file ("Locate…") is read again, and a file that could not be read is tried again.
    func testRowSizeIsReadOncePerFileAndAFailedReadIsRetried() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.pdf")
        var job = ToolJob(url: first)
        XCTAssertNil(QueueByteFormat.size(of: job))

        try Data(count: 10).write(to: first)
        XCTAssertEqual(QueueByteFormat.size(of: job), 10)
        try Data(count: 20).write(to: first)
        XCTAssertEqual(QueueByteFormat.size(of: job), 10)

        job.url = folder.appendingPathComponent("second.pdf")
        try Data(count: 30).write(to: job.url)
        XCTAssertEqual(QueueByteFormat.size(of: job), 30)

        try Data(count: 40).write(to: job.url)
        QueueByteFormat.forgetSize(of: job.id)
        XCTAssertEqual(QueueByteFormat.size(of: job), 40, "another file at the same path")
    }

    // MARK: a row with no size estimate

    func testReadyRowWithNoEstimateStillShowsThePresentSize() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data(count: 2_000_000).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())

        let descriptor = QueueRowsView.describe(job: ToolJob(url: file), model: model, state: .ready)

        XCTAssertEqual(descriptor.trailing,
                       .sizeColumn(current: QueueByteFormat.string(2_000_000), target: "—"))
    }

    // MARK: a long save-folder name

    func testLongFolderNameIsCutInTheMiddleByWidth() {
        XCTAssertEqual(QueueHeaderView.shortFolderName("Contracts"), "Contracts")
        let latin = QueueHeaderView.shortFolderName("Scanned contracts and signed invoices of 2026")
        XCTAssertTrue(latin.hasPrefix("Scanned") && latin.hasSuffix("2026") && latin.contains("…"), latin)
        // Under 32 characters, yet far wider than the room the header has for it.
        let wide = String(repeating: "契約書", count: 10)
        let cut = QueueHeaderView.shortFolderName(wide)
        XCTAssertTrue(cut.contains("…"), cut)
        XCTAssertLessThan(cut.count, latin.count)
    }

    // MARK: noGain composite copy (spec §6.5, DESIGN.md §11)

    /// Nothing gained and nothing readable: the row says both, and is not a plain success.
    func testNoGainWithOCRTooFaintSaysBoth() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/test.pdf"))
        let outcome = RowOutcome(
            originalBytes: 1000,
            finalBytes: 1000,
            compress: .noGain(bytes: 1000),
            ocr: .tooFaint,
            shippedVariant: nil,
            runnerUp: nil
        )
        job.state = .done(outcome)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .finished)
        XCTAssertEqual(descriptor.meta, "Already as small as it can be, but too faint to read")
        XCTAssertEqual(descriptor.emphasis, .degraded, "noGain+tooFaint must be marked degraded")
    }

    // MARK: RowDescriptor.Trailing.sizeColumn coverage (25f29c9's own enum + hand-written ==)

    /// A delivered (compressed) row's before/after pair: distinct `current`/`target` figures,
    /// `kind: .finished`, `sameSize: false` — the arm every other `.sizeColumn` test in this file
    /// deliberately avoids (they all key on the arrowless same-size treatment instead).
    func testDeliveredRowRendersBeforeAfterPairWithFinishedKind() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let descriptor = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        guard case .sizeColumn(let current, let target, let kind, let sameSize) = descriptor.trailing else {
            return XCTFail("expected .sizeColumn trailing for a delivered row, got \(descriptor.trailing)")
        }
        XCTAssertNotEqual(current, target, "a delivered row must show a before/after pair, not the same figure twice")
        XCTAssertEqual(kind, .finished)
        XCTAssertFalse(sameSize)
    }

    /// A queued row on the Ready screen (nothing has run yet — spec §7, screen 03) renders its
    /// input-size/estimate pair with `kind: nil` (no `StatusIndicator` glyph) — the "Next" queued
    /// row on screen 05 is a different branch (`kind: .queued`, tested by
    /// `testRunningRowIsMarkedActive`'s siblings) and must not be confused with this one.
    func testQueuedReadyRowRendersEstimatePairWithNoKind() async throws {
        // Both limits only end a run that would never finish: a busy machine takes a while.
        let env = try HeavyEnv(timeBudget: 60)
        let measured = expectation(description: "the size is estimated")
        measured.assertForOverFulfill = false
        let watching = env.model.$jobs.sink { jobs in
            if jobs.first?.estimate != nil { measured.fulfill() }
        }
        defer { watching.cancel() }
        let jobID = try await env.addRow()
        await fulfillment(of: [measured], timeout: 60)
        let job = try XCTUnwrap(env.model.jobs.first { $0.id == jobID })
        let descriptor = QueueRowsView.describe(job: job, model: env.model, state: .ready)
        guard case .sizeColumn(let current, let target, let kind, let sameSize) = descriptor.trailing else {
            return XCTFail("expected .sizeColumn trailing for a queued Ready row, got \(descriptor.trailing)")
        }
        XCTAssertFalse(current.isEmpty)
        XCTAssertFalse(target.isEmpty)
        XCTAssertNil(kind, "a queued Ready row shows no StatusIndicator glyph")
        XCTAssertFalse(sameSize)
    }

    /// The hand-written `Trailing.==` must distinguish every associated value — a mutation in
    /// any single one (current, target, kind, sameSize) must fail equality, never
    /// pass by comparing only a subset.
    func testSizeColumnEqualityDistinguishesEveryAssociatedValue() {
        let base = QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "1 MB", target: "500 KB", kind: .finished, sameSize: false)

        XCTAssertEqual(base, QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "1 MB", target: "500 KB", kind: .finished, sameSize: false),
            "identical values must compare equal")

        XCTAssertNotEqual(base, QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "2 MB", target: "500 KB", kind: .finished, sameSize: false),
            "current alone must break equality")

        XCTAssertNotEqual(base, QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "1 MB", target: "600 KB", kind: .finished, sameSize: false),
            "target alone must break equality")

        XCTAssertNotEqual(base, QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "1 MB", target: "500 KB", kind: .unchanged, sameSize: false),
            "kind alone must break equality")

        XCTAssertNotEqual(base, QueueRowsView.RowDescriptor.Trailing.sizeColumn(
            current: "1 MB", target: "500 KB", kind: .finished, sameSize: true),
            "sameSize alone must break equality")

        XCTAssertNotEqual(base, QueueRowsView.RowDescriptor.Trailing.status(text: "1 MB", kind: .finished),
                          "a different case entirely must never compare equal")
    }

    /// Only reading was asked for and nothing could be read: no file was made, so the row says so,
    /// claims no compression and shows no tick.
    func testTooFaintToReadSaysNoFileWasMade() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/test.pdf"))
        let outcome = RowOutcome(
            originalBytes: 1000,
            finalBytes: 1000,
            compress: nil,  // Compress verb was OFF
            ocr: .tooFaint,
            shippedVariant: nil,
            runnerUp: nil
        )
        job.state = .done(outcome)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .finished)
        XCTAssertEqual(descriptor.meta, "Too faint to read, so no new file was made")
        XCTAssertEqual(descriptor.trailing, .status(text: QueueByteFormat.string(1000), kind: .warn))
        XCTAssertEqual(descriptor.emphasis, .degraded, "OCR-only tooFaint must be marked degraded")
    }

    // MARK: describeDone reads the STORE, never a stale first-run outcome (binding carry #1)

    /// A change-quality re-run never touches `job.state` (`QueueViewModel.commit()`) — only the
    /// STORE's `shipped.variant` is fresh. A Balanced-MRC row re-run at Maximum quality (a plain
    /// gs file) must render "Compressed", not the stale first run's "Sharp text".
    func testChangeQualityRerunFromMRCToPlainRendersCompressedNotRebuilt() async throws {
        let pageText: [Int: [PositionedText]] = [0: [PositionedText(
            text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]]
        let added = RecognisedDocument(pageText: pageText,
                                       geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                       pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let env = try HeavyEnv(ocrEngine: StubOCREngine(document: added))
        env.model.ocrOn = true
        let staleJob = try await env.runToDone()
        let firstPass = QueueRowsView.describe(job: staleJob, model: env.model, state: .finished)
        XCTAssertTrue(firstPass.meta.hasPrefix("Sharp text and searchable"),
                      "sanity: the first run really did ship the MRC variant: \(firstPass.meta)")

        env.stub.script = { _, _ in .init(outcome: .compressed(before: 9000, after: 700),
                                          shippedBytes: 700, runnerUpBytes: nil) }
        env.model.preset = .maximumQuality
        env.model.compress()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        XCTAssertEqual(env.model.versions(for: staleJob)?.shipped?.variant, .plain,
                       "sanity: the store's shipped card really is the fresh plain gs file")

        // `staleJob` is the frozen struct from before the re-run — its `.state` still carries the
        // first pass's MRC outcome, exactly as `job.state` stays in the real queue.
        let descriptor = QueueRowsView.describe(job: staleJob, model: env.model, state: .finished)
        XCTAssertTrue(descriptor.meta.contains("Compressed"),
                      "the store's fresh plain variant must win over the stale MRC outcome: \(descriptor.meta)")
        XCTAssertFalse(descriptor.meta.contains("Sharp text"),
                       "must not still read the stale first run's verb: \(descriptor.meta)")
    }

    /// A row cancelled between the legs on its first pass (`ocr == .cancelled`, `isDegraded ==
    /// true`) that is later re-run successfully must stop rendering the permanent "cancelled
    /// before reading" string — the store's confirmed-searchable shipped card is fresher than the
    /// stale first-run outcome baked into `job.state`.
    func testStaleCancelledOutcomeRendersFromStoreAfterASuccessfulRerun() async throws {
        let pageText: [Int: [PositionedText]] = [0: [PositionedText(
            text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]]
        let added = RecognisedDocument(pageText: pageText,
                                       geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                       pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let env = try HeavyEnv(ocrEngine: StubOCREngine(document: added))
        env.model.ocrOn = true
        var staleJob = try await env.runToDone()
        XCTAssertEqual(env.model.versions(for: staleJob)?.searchableByCard[.shipped], true,
                       "sanity: the re-run really did land a confirmed-searchable shipped card")

        // Simulate the stale outcome a re-run leaves behind: the FIRST pass was cancelled before
        // its OCR leg ever read the file (`commit()` never overwrites `job.state`).
        staleJob.state = .done(RowOutcome(
            originalBytes: 9000, finalBytes: HeavyEnv.heavyBytes,
            compress: .compressed(before: 9000, after: HeavyEnv.heavyBytes),
            ocr: .cancelled, shippedVariant: .mrc,
            runnerUp: RetainedVariant(kind: .plain, bytes: HeavyEnv.normalBytes, searchable: false)))

        let descriptor = QueueRowsView.describe(job: staleJob, model: env.model, state: .finished)
        XCTAssertFalse(descriptor.meta.localizedCaseInsensitiveContains("cancelled"),
                       "the store's fresh searchable card must win over the stale cancelled outcome: \(descriptor.meta)")
        XCTAssertNotEqual(descriptor.emphasis, .degraded,
                          "a store-confirmed searchable row must not render permanently degraded")
    }

    /// A running row must be marked `.active` (DESIGN.md §9 05, spec §7): accent-tinted
    /// background, slow shimmer, accent meta — none of which fire without this emphasis wired.
    func testRunningRowIsMarkedActive() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/running.pdf"))
        job.state = .running(0.4)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .working)
        XCTAssertEqual(descriptor.emphasis, .active, "a running row must render the active emphasis")
    }

    // MARK: run-time failure → problem-row copy (spec §6.6's "second net", §7)

    /// A run-time failure that `OpenGuard` would also have caught at add-time (locked/missing/
    /// unreadable) must render the SAME design copy as the add-time path, never the raw engine
    /// string — and a moved file keeps its "Locate…" affordance.
    func testRunTimeMissingFailureGetsMovedCopyAndLocateAffordance() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/moved.pdf"))
        job.state = .failed(OpenGuardError.fileNotFound.localizedDescription)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .problems)
        XCTAssertEqual(descriptor.meta, "Moved or renamed since you added it")
        XCTAssertEqual(descriptor.emphasis, .problemDanger)
        guard case .problem(let button, let link) = descriptor.trailing else {
            return XCTFail("expected .problem trailing with a Locate… affordance, got \(descriptor.trailing)")
        }
        XCTAssertEqual(button?.title, "Locate…")
        XCTAssertEqual(link?.title, "Skip")
    }

    /// Mid-run, `rebind` refuses (spec §7) so "Locate…" would be a silent no-op — the affordance
    /// must be absent while `isRunning`, and reappear once the run ends (fix R3).
    func testRunTimeMissingFailureHidesLocateWhileRunningThenShowsItAfter() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        _ = try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }
        XCTAssertTrue(env.model.isRunning)

        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/moved.pdf"))
        job.state = .failed(OpenGuardError.fileNotFound.localizedDescription)
        let runningDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .working)
        guard case .problem(let runningPrimary, let runningLink) = runningDescriptor.trailing else {
            return XCTFail("expected .problem trailing, got \(runningDescriptor.trailing)")
        }
        XCTAssertNil(runningPrimary, "Locate… must not appear mid-run since rebind refuses while isRunning")
        XCTAssertNil(runningLink, "Skip must not appear mid-run since setSkipped refuses while isRunning")

        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        let doneDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .problems)
        guard case .problem(let donePrimary, let doneLink) = doneDescriptor.trailing else {
            return XCTFail("expected .problem trailing, got \(doneDescriptor.trailing)")
        }
        XCTAssertEqual(donePrimary?.title, "Locate…", "the affordance must return once the run ends")
        XCTAssertEqual(doneLink?.title, "Skip", "Skip must return once the run ends")
    }

    /// Same rule as "Locate…" above, applied to Skip on a locked/unreadable problem row:
    /// `setSkipped` refuses mid-run, so the button is absent for the run's duration and reappears
    /// once it ends. A locked file has no fix here, so Skip is all it offers.
    func testLockedFailureHidesSkipWhileRunningThenShowsItAfter() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        _ = try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }
        XCTAssertTrue(env.model.isRunning)

        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        job.state = .failed(CompressError.encrypted.localizedDescription)
        let runningDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .working)
        guard case .locked(let runningSkip) = runningDescriptor.trailing else {
            return XCTFail("expected .locked trailing, got \(runningDescriptor.trailing)")
        }
        XCTAssertNil(runningSkip, "Skip must not appear mid-run since setSkipped refuses while isRunning")

        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        let doneDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .problems)
        guard case .locked(let doneSkip) = doneDescriptor.trailing else {
            return XCTFail("expected .locked trailing, got \(doneDescriptor.trailing)")
        }
        XCTAssertEqual(doneSkip?.title, "Skip", "Skip must return once the run ends")
    }

    /// Same rule again, applied to Undo on an already-skipped problem row: `setSkipped(false, …)`
    /// refuses mid-run, so the row is absent its Undo button for the run's duration.
    func testSkippedRowHidesUndoWhileRunningThenShowsItAfter() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        // `skippedRows` is pruned to live job IDs (`publishJobs`'s own filter), so the marked row
        // must be a real queued job, not a synthetic one — mark it BEFORE the run starts, since
        // `setSkipped` refuses mid-run. A second, non-skipped row drives the actual run (a
        // skipped row is excluded from arming, so it alone would never make `isRunning` true).
        let jobID = try await env.addRow()
        env.model.setSkipped(true, for: jobID)
        _ = try await env.addRow(try Fixtures.imagePDF())

        env.model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 1 }
        XCTAssertTrue(env.model.isRunning)

        guard var job = env.model.jobs.first(where: { $0.id == jobID }) else {
            return XCTFail("expected the added row to still be present")
        }
        job.state = .failed(CompressError.encrypted.localizedDescription)
        let runningDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .working)
        guard case .skipped(let runningUndo) = runningDescriptor.trailing else {
            return XCTFail("expected .skipped trailing, got \(runningDescriptor.trailing)")
        }
        XCTAssertNil(runningUndo, "Undo must not appear mid-run since setSkipped refuses while isRunning")

        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        let doneDescriptor = QueueRowsView.describe(job: job, model: env.model, state: .problems)
        guard case .skipped(let doneUndo) = doneDescriptor.trailing else {
            return XCTFail("expected .skipped trailing, got \(doneDescriptor.trailing)")
        }
        XCTAssertEqual(doneUndo?.title, "Undo", "Undo must return once the run ends")
    }

    /// A run-time locked failure reads like a locked file before the run: the same "Needs a password
    /// to open" words, no tint, and Skip only, never "Locate…".
    func testRunTimeLockedFailureGetsPasswordCopyAndNoTint() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/locked.pdf"))
        job.state = .failed(CompressError.encrypted.localizedDescription)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .problems)
        XCTAssertEqual(descriptor.meta, "Needs a password to open")
        XCTAssertEqual(descriptor.emphasis, .none)
        guard case .locked(let link) = descriptor.trailing else {
            return XCTFail("expected .locked, got \(descriptor.trailing)")
        }
        XCTAssertEqual(link?.title, "Skip")
    }

    /// A genuine run-time-only failure (no add-time equivalent) keeps its own engine message and
    /// the danger treatment — the mapping must not swallow these.
    func testRunTimeCompressOnlyFailureKeepsItsOwnMessage() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/gs-failed.pdf"))
        job.state = .failed("Couldn't be compressed")
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .problems)
        XCTAssertEqual(descriptor.meta, "Couldn't be compressed")
        XCTAssertEqual(descriptor.emphasis, .problemDanger)
    }

    /// `RowProblem.problemCopy` is the one table both add-time inspection and the run-time second
    /// net read — this is the reverse direction (copy → problem) exercised via `RowInspection`,
    /// confirming the two never diverge in wording.
    func testProblemCopyMatchesRowInspectionMetaLineForEachCondition() {
        // Pinned to the design's literal strings (handoff screen 10), not to `problemCopy`
        // itself — after 17fd15b routed `metaLine` through the same table, an expression-equals-
        // itself assertion could never fail. These literals are what the law says.
        let law: [(RowProblem, String)] = [
            (.locked, "Needs a password to open"),
            (.missing, "Moved or renamed since you added it"),
            (.unreadable, "This file can't be read as a PDF"),
        ]
        for (problem, copy) in law {
            XCTAssertEqual(problem.problemCopy, copy)
            XCTAssertEqual(RowInspection(problem: problem).metaLine, copy,
                            "\(problem) must read identically whether add-time or run-time")
        }
    }

    func testARescuedRowSaysCompressingTookTooLongAndItsTextWasAdded() async throws {
        let text = PositionedText(text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))
        let recognised = RecognisedDocument(pageText: [0: [text]],
                                            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let env = try HeavyEnv(ocrEngine: StubOCREngine(document: recognised))
        env.model.ocrOn = true
        env.stub.throwOnCall = 1
        env.stub.errorToThrow = CompressError.ghostscriptFailed("timed out after 300 seconds")
        try await env.addRow()

        env.model.compress()
        try await waitUntil(timeout: 15) { !env.model.isRunning }
        let job = try XCTUnwrap(env.model.jobs.first)
        let row = QueueRowsView.describe(job: job, model: env.model, state: .finished)

        XCTAssertTrue(row.meta.contains("took too long"), row.meta)
        XCTAssertTrue(row.meta.contains("text was added"), row.meta)
    }

    func testARowItsFolderRefusedOffersAnotherFolderForTheWholeList() async throws {
        let env = try HeavyEnv()
        let gate = Gate()
        env.stub.gate = gate
        try await env.addRow()
        let folder = try XCTUnwrap(env.model.outputFolder)
        env.model.compress()
        try await waitUntil(timeout: 10) { env.stub.callCount == 1 }
        try Fixtures.denyingNewEntries(true, at: folder)
        defer { try? Fixtures.denyingNewEntries(false, at: folder) }
        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        let job = try XCTUnwrap(env.model.jobs.first)
        let row = QueueRowsView.describe(job: job, model: env.model, state: .problems)

        XCTAssertEqual(titles(row), ["Choose Folder…", "Skip"])
        let help = try XCTUnwrap(row.actions.button?.help)
        XCTAssertTrue(help.contains("couldn't be saved"), help)
    }

    func testARowSeenToHaveBeenSavedOverGetsANewStampAndOnlyThen() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        let job = ToolJob(url: try Fixtures.bornDigitalPDF())
        model.lookAtOriginal(of: job)
        let first = try XCTUnwrap(QueueByteFormat.stamp(of: job))

        try Data(count: first.size + 1).write(to: job.url)
        XCTAssertEqual(QueueByteFormat.stamp(of: job), first, "drawing does not read the disk again")
        model.lookAtOriginal(of: job)

        XCTAssertNotEqual(QueueByteFormat.stamp(of: job), first, "the preview would stay the old page")
    }

    // MARK: per-file override surfacing (spec §7, DESIGN.md §9 04c)

    /// An overridden queued row's meta gets the accent "Its own settings" — the popover's own
    /// "Reset override" is what clears it. The override has to be one the batch does not already
    /// say (`rebuildScan: false`, against a default of `true`): a field matching the batch is
    /// collapsed away by `setOverride` and leaves no override at all.
    func testOverriddenRowGetsItsOwnSettingsMetaAccent() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)
        model.setOverride(RowOverride(rebuildScan: false), for: job.id)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)
        XCTAssertEqual(descriptor.metaAccent?.text, "Its own settings")
        // The accent itself is too faint for words on a tinted row, and any other colour is a note.
        XCTAssertEqual(descriptor.metaAccent?.colour, Theme.Colors.link)
    }

    /// A row matching the batch (no override) never gets the accent.
    func testUnoverriddenRowHasNoMetaAccent() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)
        XCTAssertNil(descriptor.metaAccent)
    }

    /// The reported repro: open the gear, move the row's quality off the batch's, then put it
    /// back. At that point the row overrides nothing, so no entry survives and the mark goes with
    /// it — it used to stay marked while carrying the batch's own settings.
    func testQualityWalkedBackToTheBatchLeavesNoOverride() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.preset = .balanced
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)

        model.setOverride(RowOverride(preset: .smallestSize), for: job.id)
        XCTAssertEqual(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent?.text,
                       "Its own settings")

        model.setOverride(RowOverride(preset: .balanced), for: job.id)
        XCTAssertNil(model.overrides[job.id], "a row saying what the batch says overrides nothing")
        XCTAssertNil(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent)
    }

    /// Field by field: a quality equal to the batch's preset, an OCR flag equal to the batch's
    /// verb, and a rebuild opt-IN (an absent entry already means "rebuild") each collapse on their
    /// own, and only what genuinely differs is kept.
    func testOverrideFieldsMatchingTheBatchCollapseIndependently() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.preset = .balanced
        model.ocrOn = true
        model.add([try Fixtures.bornDigitalPDF()])
        let id = try XCTUnwrap(model.jobs.first).id

        model.setOverride(RowOverride(preset: .balanced, rebuildScan: true, ocr: true), for: id)
        XCTAssertNil(model.overrides[id], "an override saying only what the batch says is no override")

        model.setOverride(RowOverride(preset: .balanced, rebuildScan: false, ocr: true), for: id)
        XCTAssertEqual(model.overrides[id], RowOverride(rebuildScan: false),
                       "only the field that differs from the batch survives")
    }

    /// An override the verb floor refuses is KEPT — throwing it away destroyed neighbouring fields,
    /// since every control writes the whole `RowOverride` back — but it must not mark the row: the
    /// floor means the row runs exactly what the batch runs, and the toggle reads the effective
    /// verb, so the switch shows OCR on rather than lying about a refusal.
    func testOverrideTheVerbFloorRefusesIsKeptButDoesNotMarkTheRow() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.ocrOn = true
        model.compressOn = false
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)

        model.setOverride(RowOverride(ocr: false), for: job.id)

        XCTAssertEqual(model.overrides[job.id], RowOverride(ocr: false), "kept, not silently dropped")
        XCTAssertTrue(model.effectiveVerbs(for: job.id).ocr, "the floor keeps the row's last verb on")
        XCTAssertNil(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent,
                     "and a row running the batch's settings must not claim its own")
    }

    /// The floor's own path, which the write-time collapse no longer reaches: store a genuine
    /// `ocr: false` while Compress is ON, then turn Compress off. The override survives (it was
    /// legal when written), `effectiveVerbs` floors it so OCR still runs — and the row must stop
    /// claiming settings of its own, because at that point it has none that matter.
    func testOverrideFlooredByALaterCompressToggleStopsMarkingTheRow() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.ocrOn = true
        model.compressOn = true
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)

        model.setOverride(RowOverride(ocr: false), for: job.id)
        XCTAssertEqual(model.overrides[job.id], RowOverride(ocr: false), "legal when written")
        XCTAssertFalse(model.effectiveVerbs(for: job.id).ocr, "and in force while Compress is on")
        XCTAssertEqual(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent?.text,
                       "Its own settings")

        model.compressOn = false

        XCTAssertTrue(model.effectiveVerbs(for: job.id).ocr,
                      "the floor keeps the row's last verb on (spec §6.1)")
        XCTAssertNil(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent,
                     "so the row runs what the batch runs and must not claim otherwise")
        XCTAssertEqual(QueueFooterView.readySubline(model: model),
                       "Your originals stay exactly where they are.",
                       "and the footer must not announce a divergence that no longer exists")
    }

    /// A stored quality survives the batch turning Compress off, and survives a later write to a
    /// DIFFERENT field. Both legs matter: `recompressState`/`publishJobs` read the row's effective
    /// preset with no compress guard, so the row genuinely has settings of its own — and every
    /// control in the per-file popover writes the whole `RowOverride` back, so a rule that judged
    /// the preset by the batch's current verb set took the user's quality with the next tap.
    func testQualityOverrideSurvivesACompressOffBatchAndALaterWriteToAnotherField() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.compressOn = true
        model.ocrOn = true
        model.add([try Fixtures.bornDigitalPDF()])
        let job = try XCTUnwrap(model.jobs.first)

        model.setOverride(RowOverride(preset: .smallestSize), for: job.id)
        model.compressOn = false

        XCTAssertEqual(model.overrides[job.id]?.preset, .smallestSize, "Compress off does not erase it")
        XCTAssertEqual(QueueRowsView.describe(job: job, model: model, state: .ready).metaAccent?.text,
                       "Its own settings")

        // The repro: one tap on the popover's OCR toggle, which writes the whole struct back.
        var current = try XCTUnwrap(model.overrides[job.id])
        current.ocr = false
        model.setOverride(current, for: job.id)

        XCTAssertEqual(model.overrides[job.id]?.preset, .smallestSize,
                       "a write to another field must not take the row's quality with it")
    }

    /// The ready footer's subline notes the divergence iff any row has its own settings — singular
    /// wording is the handoff's pinned string (DESIGN.md §9 04c); several overrides get a
    /// truthful plural, recorded as a divergence (no plural form is pinned).
    func testReadyFooterNotesDivergenceOnlyWhenOverridesExist() throws {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        model.add([try Fixtures.bornDigitalPDF(), try Fixtures.bornDigitalPDF()])
        XCTAssertEqual(model.jobs.count, 2)
        XCTAssertEqual(QueueFooterView.readySubline(model: model), "Your originals stay exactly where they are.")

        model.setOverride(RowOverride(rebuildScan: false), for: model.jobs[0].id)
        XCTAssertEqual(QueueFooterView.readySubline(model: model),
                       "One file has its own settings, so its estimate differs from the batch.")

        model.setOverride(RowOverride(rebuildScan: false), for: model.jobs[1].id)
        XCTAssertEqual(QueueFooterView.readySubline(model: model),
                       "2 files have their own settings, so their estimates differ from the batch.")
    }

    // MARK: a switch that fails

    /// An explicit press must not fail silently.
    func testASwitchToTheOriginalThatFailsSaysSoOnTheRow() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let job = try await env.runToDone()
        // Switching to Original copies the untouched input, which has since been moved away.
        try FileManager.default.removeItem(at: job.url)

        await model.useCard(.originalReference, for: job)

        let message = try XCTUnwrap(model.recompressErrors[job.id])
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .finished)
        XCTAssertEqual(descriptor.metaAccent?.text, message)
        XCTAssertEqual(descriptor.metaAccent?.colour, Theme.Colors.danger)
    }

    // MARK: words on a row

    func testAWaitingRowSaysItWaitsAndShowsItsOwnSize() async throws {
        let env = try HeavyEnv(defaults: try XCTUnwrap(UserDefaults(suiteName: "waiting-\(UUID().uuidString)")))
        let model = env.model
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)
        let job = try XCTUnwrap(model.jobs.first)
        let size = TestSupport.fileSize(env.input)

        let waiting = QueueRowsView.describe(job: job, model: model, state: .working)
        XCTAssertEqual(waiting.meta, "Waiting its turn")
        XCTAssertEqual(waiting.trailing, .status(text: QueueByteFormat.string(size), kind: .queued),
                       "an estimate is not the file's size")
        XCTAssertEqual(QueueRowsView.describe(job: job, model: model, state: .ready).trailing,
                       .sizeColumn(current: QueueByteFormat.string(size),
                                   target: "\u{2248}\(QueueByteFormat.string(size / 2))"),
                       "every estimate wears the same mark")
    }

    func testASavingTooSmallToMentionIsNotClaimed() async throws {
        let env = try HeavyEnv()
        env.stub.script = { _, _ in .init(outcome: .compressed(before: 9_000, after: 8_959),
                                          shippedBytes: 8_959, runnerUpBytes: nil) }
        _ = try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 15) { !env.model.isRunning }

        let row = QueueRowsView.describe(job: try XCTUnwrap(env.model.jobs.first), model: env.model, state: .finished)

        XCTAssertEqual(row.meta, "Compressed")
        XCTAssertEqual(row.trailing, .status(text: QueueByteFormat.string(8_959), kind: .finished))
    }

    func testAFileThatAlreadyHadTextIsCalledSearchable() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/read.pdf"))
        job.state = .done(RowOutcome(originalBytes: 1000, finalBytes: 1000, ocr: .alreadySearchable))

        XCTAssertEqual(QueueRowsView.describe(job: job, model: model, state: .finished).meta, "Already searchable")
    }

    /// Text was wanted, and the version the person switched to has none.
    func testAVersionWithoutTheTextThatWasWantedIsNotAPlainSuccess() async throws {
        let pageText: [Int: [PositionedText]] = [0: [PositionedText(
            text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]]
        let added = RecognisedDocument(pageText: pageText,
                                       geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
                                       pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
        let env = try HeavyEnv(ocrEngine: StubOCREngine(document: added))
        env.model.ocrOn = true
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        let first = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        XCTAssertEqual(first.emphasis, .none, "sanity: the first version can be searched")

        await env.model.useCard(.originalReference, for: job)

        let row = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        XCTAssertEqual(row.meta, "Original version, but not searchable")
        XCTAssertEqual(row.emphasis, .degraded)
        // The original is measured as it is now.
        let size = QueueByteFormat.string(TestSupport.fileSize(env.input))
        XCTAssertEqual(row.trailing, .status(text: size, kind: .warn))
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .note, "no plain success")
        XCTAssertTrue(env.model.settled.details.contains { $0.text == "1 has a note" })
    }

    /// The reading that failed happened while a lost version was being made again.
    func testARebuiltVersionWhoseTextCouldNotBeReadSaysWhy() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        let env = try HeavyEnv(ocrEngine: ocr)
        env.model.ocrOn = true
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        try FileManager.default.removeItem(
            at: try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url))
        ocr.throwOnRecogniseCall = 2

        await env.model.useVersion(.runnerUp, for: job)
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }

        let now = try XCTUnwrap(env.model.jobs.first)
        let row = QueueRowsView.describe(job: now, model: env.model, state: .finished)
        XCTAssertTrue(row.meta.hasPrefix("Text couldn't be read."), row.meta)
        XCTAssertEqual(env.model.standing(of: now), .note)
    }

    func testARowWhoseFileHasGoneSaysSo() {
        let done = QueueRowsView.RowDescriptor(
            meta: "Compressed", trailing: .sizeColumn(current: "4 MB", target: "1 MB", kind: .finished), canOpen: true)

        let gone = QueueRowsView.gone(done, hasResult: true)

        XCTAssertEqual(gone.meta, "The new file has been moved or deleted since.")
        XCTAssertEqual(gone.trailing, .status(text: nil, kind: .warn), "neither a tick nor a size")
        XCTAssertTrue(gone.canOpen, "it can be pressed again once the file is back")
    }

    func testARowIsNoLongerMissingOnceItsFileIsWrittenAgain() {
        var files = jobs("running", "switching", "still")
        files[0].state = .running(0.2)
        let missing = Dictionary(uniqueKeysWithValues: files.map { ($0.id, $0.url) })

        XCTAssertEqual(QueueRowsView.stillMissing(missing, jobs: files, switching: [files[1].id]),
                       [files[2].id: files[2].url])
    }

    // MARK: the scan question on screen

    func testANewScanQuestionOpensNothingByItself() async throws {
        let env = try HeavyEnv()
        addTeardownBlock { @MainActor in OpenedFiles.shared.sheetOpen = false }
        let window = offScreenWindow(QueueView(model: env.model, history: env.history,
                                               showAbout: .constant(false)))
        defer { window.contentView = nil }

        _ = try await env.runToDone()
        XCTAssertEqual(env.model.waitingScans.count, 1, "precondition: a question is waiting")
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertFalse(OpenedFiles.shared.sheetOpen, "something opened over the list")
    }

    // MARK: which buttons a row offers

    private func titles(_ row: QueueRowsView.RowDescriptor) -> [String?] {
        [row.trailing.actions.button?.title, row.trailing.actions.link?.title]
    }

    func testTryAgainIsOfferedOnlyWhereItCanHelp() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        func row(_ message: String) -> QueueRowsView.RowDescriptor {
            var job = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
            job.state = .failed(message)
            return QueueRowsView.describe(job: job, model: model, state: .problems)
        }

        XCTAssertEqual(titles(row("Couldn't be compressed")), ["Try Again", "Skip"])
        XCTAssertEqual(titles(row(RowProblem.unreadableMessage)), [nil, "Skip"], "it will be as damaged next time")
    }

    func testAFileRefusedForItsAttachedFilesIsTriedAgainOnlyWhenTextWouldNowBeAdded() {
        let model = QueueViewModel(engine: nil, history: makeHermeticHistory())
        var job = ToolJob(url: URL(fileURLWithPath: "/tmp/a.pdf"))
        model.compressOn = true

        for message in [AttachedFilesError().localizedDescription, AttachmentTooLargeError().localizedDescription] {
            job.state = .failed(message)
            for (ocr, offered) in [(false, [nil, "Skip"]), (true, ["Try Again", "Skip"])] {
                model.ocrOn = ocr
                XCTAssertEqual(titles(QueueRowsView.describe(job: job, model: model, state: .problems)), offered,
                               "\(message) with text asked for: \(ocr)")
            }
        }
    }

    func testAProtectedFileRefusedForItsAttachedFilesGetsNoTextSoIsNotTriedAgain() async throws {
        let model = try lockedModel()
        model.compressOn = true
        model.ocrOn = true
        let limited = try await add(LockedFixtures.pdf(user: ""), to: model)
        let locked = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(locked.id, with: password)

        for var job in [limited, locked] {
            job.state = .failed(AttachedFilesError().localizedDescription)
            XCTAssertEqual(titles(QueueRowsView.describe(job: job, model: model, state: .problems)), [nil, "Skip"])
        }
    }

    func testAnyRowCanBeRemovedUnlessItIsAtWork() async throws {
        let env = try HeavyEnv()
        let done = try await env.runToDone()
        let waiting = try await env.addRow()
        let job = try XCTUnwrap(env.model.jobs.first { $0.id == waiting })

        XCTAssertTrue(QueueRowsView.describe(job: job, model: env.model, state: .ready).canRemove)
        XCTAssertTrue(QueueRowsView.describe(job: done, model: env.model, state: .ready).canRemove)
        let gate = Gate()
        env.stub.gate = gate
        env.model.compress()
        XCTAssertFalse(QueueRowsView.describe(job: done, model: env.model, state: .working).canRemove)
        await gate.open()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
    }

    func testAScanAsksItsQuestionOnlyWhenTheRowCanAnswerIt() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        try await waitUntil(timeout: 5) { env.model.pendingConsents.contains(job.id) && !env.model.isRunning }
        var asked: ToolJob.ID?

        let silent = QueueRowsView.describe(job: job, model: env.model, state: .finished)
        let asking = QueueRowsView.describe(job: job, model: env.model, state: .finished) { asked = $0 }

        XCTAssertNotNil(silent.capsuleTitle, "the versions stay the way to choose")
        XCTAssertEqual(titles(asking), ["Compare…", nil])
        asking.trailing.actions.button?.action()
        XCTAssertEqual(asked, job.id)
    }

    func testTheVersionsButtonSaysWhyItIsOffDuringARun() async throws {
        let env = try HeavyEnv()
        let done = try await env.runToDone()
        try await waitUntil(timeout: 5) { !env.model.isRunning }
        let gate = Gate()
        env.stub.gate = gate
        _ = try await env.addRow(try Fixtures.bornDigitalPDF())
        env.model.compress()
        try await waitUntil(timeout: 15) { env.model.isRunning }

        let running = QueueRowsView.describe(job: done, model: env.model, state: .working)
        await gate.open()
        try await waitUntil(timeout: 15) { !env.model.isRunning }
        let after = QueueRowsView.describe(job: done, model: env.model, state: .finished)

        XCTAssertNotNil(running.capsuleTitle, "still there to be asked about")
        XCTAssertNotNil(running.versionsOffReason)
        XCTAssertNil(after.versionsOffReason)
    }

    func testTheMenuOffersWhatTheRowCanDo() {
        let done = QueueRowsView.RowDescriptor(meta: "", trailing: .status(text: "1 MB", kind: .finished))
        let moved = QueueRowsView.RowDescriptor(
            meta: "", trailing: .problem(button: .init(title: "Locate…", action: {}), link: .init(title: "Skip", action: {})))

        XCTAssertEqual(QueueRowsView.menu(for: done, savedAs: "a-compressed.pdf", open: {}, reveal: {}).map(\.title),
                       ["Saved as a-compressed.pdf", nil, "Open", "Show in Finder"])
        XCTAssertEqual(QueueRowsView.menu(for: done, open: {}).map(\.title), ["Open"], "no new file to show")
        XCTAssertEqual(QueueRowsView.menu(for: moved, remove: {}).map(\.title),
                       ["Locate…", "Skip", nil, "Remove from List"])
    }

    // MARK: the list's order

    private func jobs(_ names: String...) -> [ToolJob] {
        names.map { ToolJob(url: URL(fileURLWithPath: "/tmp/\($0).pdf")) }
    }

    func testRowsKeepTheirIDWhenTheyMoveUnderAGroup() {
        let files = jobs("a", "b", "c")
        let ids = files.map(\.id)
        let groups = [SettledList.Group(kind: .needsLook, title: "1 needs a look", ids: [ids[2]]),
                      SettledList.Group(kind: .finished, title: "2 finished", ids: [ids[1], ids[0]])]

        XCTAssertEqual(QueueListItem.list(jobs: files, groups: groups).map(\.id),
                       [.heading(.needsLook), .row(ids[2]), .heading(.finished), .row(ids[1]), .row(ids[0])])
        XCTAssertEqual(QueueListItem.list(jobs: files, groups: [.init(kind: .finished, title: nil, ids: ids)])
                        .map(\.id), ids.map { .row($0) }, "a single group has no name")
    }

    func testARunKeepsTheOrderItStartedInAndPutsNewFilesLast() {
        let files = jobs("a", "locked", "c", "added")
        let ids = files.map(\.id)
        let gone = UUID()

        XCTAssertEqual(QueueListItem.list(jobs: files, groups: nil, order: [ids[1], gone, ids[2], ids[0]]).map(\.id),
                       [.row(ids[1]), .row(ids[2]), .row(ids[0]), .row(ids[3])])
    }

    /// Half a point at a time past every edge. A lazy list drops a line as it leaves, so only those
    /// still well in view are given.
    func testANameIsPinnedWhereverTheListIsScrolledTo() {
        let files = jobs("a", "b", "c")
        let items = QueueListItem.list(jobs: files, groups: [
            .init(kind: .needsLook, title: "1 needs a look", ids: [files[0].id]),
            .init(kind: .finished, title: "2 finished", ids: [files[1].id, files[2].id])])
        // Tops: 0, 40, 102, 150, 212.
        let heights: [CGFloat] = [38, 60, 46, 60, 60]
        func pinned(at offset: CGFloat) -> SettledList.Kind? {
            var tops: [QueueListItem.ID: CGFloat] = [:]
            var top = -offset
            for (item, height) in zip(items, heights) {
                if top + height > 1 { tops[item.id] = top }
                top += height + QueueListItem.spacing
            }
            return QueueListItem.group(in: items, before: QueueListItem.next(tops))?.kind
        }

        XCTAssertNil(pinned(at: 0), "at rest the name in the list shows")
        for offset in stride(from: 0.5, through: 200, by: 0.5) {
            // The second name takes over once its own line has started to leave.
            XCTAssertEqual(pinned(at: offset), offset <= 102 ? .needsLook : .finished, "\(offset) pt down")
        }
        XCTAssertNil(QueueListItem.group(in: QueueListItem.list(jobs: files, groups: nil),
                                         before: .row(files[1].id)), "a run at work has no groups")
    }

    func testAScrolledListIsHeldAsARunStartsAndItsRowsStayInPlace() {
        let a = QueueListItem.ID.row(UUID()), b = QueueListItem.ID.row(UUID())
        let ready = QueueListItem.Shown(ids: [.heading(.needsLook), a, .heading(.ready), b], top: .needsLook)
        let fewer = QueueListItem.Shown(ids: [.heading(.ready), b], top: .ready)
        let working = QueueListItem.Shown(ids: [a, b], top: nil)

        XCTAssertTrue(QueueListItem.holds(from: ready, to: working, isAtTop: false))
        XCTAssertFalse(QueueListItem.holds(from: ready, to: working, isAtTop: true), "at the top the rows glide")
        XCTAssertFalse(QueueListItem.holds(from: ready, to: fewer, isAtTop: false), "no run started or ended")

        // The list grows upwards by 24, so a row 50 down is now 74 down: 74 of the 464 left over.
        let place = QueueListItem.Place(id: b, minY: 50, height: 60, listHeight: 500)
        XCTAssertEqual(place.anchor(in: 524), 74.0 / 464, accuracy: 0.0001)
        XCTAssertEqual(QueueListItem.Place(id: b, minY: 5, height: 60, listHeight: 500).anchor(in: 476), 0,
                       "never out of view")
    }

    /// Under Reduce Motion the whole list fades for a regrouping, and must not for one file.
    func testOnlyRowsThatChangePlacesCountAsARegrouping() {
        let a = QueueListItem.ID.row(UUID()), b = QueueListItem.ID.row(UUID()), c = QueueListItem.ID.row(UUID())

        XCTAssertTrue(QueueListItem.reorders([a, b, c], [.heading(.needsLook), c, .heading(.finished), a, b]))
        XCTAssertFalse(QueueListItem.reorders([a, b, c], [a, c]), "one removed")
        XCTAssertFalse(QueueListItem.reorders([a, b], [c, a, b]), "one added on top")
        XCTAssertTrue(QueueListItem.reorders([.heading(.needsLook), a, .heading(.ready), b], [a, b]),
                      "the names went, so every row moves")
    }

    func testTheListFadesOnlyWhereItsRowsCannotTravel() {
        let a = QueueListItem.ID.row(UUID()), b = QueueListItem.ID.row(UUID())
        let working = QueueListItem.Shown(ids: [a, b], top: nil)
        let ended = QueueListItem.Shown(ids: [.heading(.needsLook), b, .heading(.finished), a], top: .needsLook)
        let fine = QueueListItem.Shown(ids: [a, b], top: .finished)
        let fewer = QueueListItem.Shown(ids: [a], top: .finished)
        func fades(_ old: QueueListItem.Shown, _ new: QueueListItem.Shown, atTop: Bool = true,
                   reduceMotion: Bool = false) -> Bool {
            QueueListItem.fades(from: old, to: new, isAtTop: atTop, reduceMotion: reduceMotion)
        }

        XCTAssertFalse(fades(working, ended), "in view, the rows travel")
        XCTAssertTrue(fades(working, ended, atTop: false), "scrolled down, the list goes to the top")
        XCTAssertFalse(fades(working, fine, atTop: false), "nothing to show at the top")
        XCTAssertFalse(fades(working, fine, reduceMotion: true), "changed at once")
        XCTAssertFalse(fades(working, ended, reduceMotion: true), "changed at once")
        XCTAssertTrue(fades(fine, .init(ids: [b, a], top: .finished), reduceMotion: true))
        XCTAssertFalse(fades(fine, fewer, reduceMotion: true), "one row removed fades alone")
        XCTAssertFalse(fades(working, .init(ids: [], top: nil), reduceMotion: true), "the empty screen takes over")
    }

    func testReduceMotionChangesTheListAtOnceAsARunStartsAndEnds() {
        let a = QueueListItem.ID.row(UUID())
        let working = QueueListItem.Shown(ids: [a], top: nil)
        let resting = QueueListItem.Shown(ids: [a], top: .finished)

        XCTAssertTrue(QueueListItem.changesAtOnce(from: working, to: resting, reduceMotion: true))
        XCTAssertTrue(QueueListItem.changesAtOnce(from: resting, to: working, reduceMotion: true))
        XCTAssertFalse(QueueListItem.changesAtOnce(from: working, to: resting, reduceMotion: false))
    }

    func testAListAtItsTopStaysThereWhenGroupNamesComeOrGo() {
        let a = QueueListItem.ID.row(UUID()), b = QueueListItem.ID.row(UUID())
        let working = QueueListItem.Shown(ids: [a, b], top: nil)
        let stopped = QueueListItem.Shown(ids: [.heading(.finished), a, .heading(.notStarted), b], top: .finished)

        XCTAssertTrue(QueueListItem.staysAtTop(from: working, to: stopped, isAtTop: true))
        XCTAssertTrue(QueueListItem.staysAtTop(from: stopped, to: working, isAtTop: true))
        XCTAssertFalse(QueueListItem.staysAtTop(from: working, to: stopped, isAtTop: false))
    }

    /// The scroll place creeps by a point or two on its own while the header glides, and a list then
    /// taken for a scrolled one leaves its first row under a group's name.
    func testAListIsAtItsTopWhileItsFirstRowIsWholeInView() {
        XCTAssertTrue(QueueListItem.isAtTop(contentMinY: 0))
        XCTAssertTrue(QueueListItem.isAtTop(contentMinY: -3.5), "moved by the header, not by the person")
        XCTAssertFalse(QueueListItem.isAtTop(contentMinY: -20), "the first row is cut")
    }

    func testAListAtItsTopGoesBackToItAsARunStartsOrEndsWithTheSameLines() {
        let a = QueueListItem.ID.row(UUID()), b = QueueListItem.ID.row(UUID())
        let ready = QueueListItem.Shown(ids: [a, b], top: .ready)
        let working = QueueListItem.Shown(ids: [a, b], top: nil)

        XCTAssertTrue(QueueListItem.staysAtTop(from: ready, to: working, isAtTop: true))
        XCTAssertTrue(QueueListItem.staysAtTop(from: working, to: ready, isAtTop: true))
        XCTAssertFalse(QueueListItem.staysAtTop(from: ready, to: working, isAtTop: false))
        XCTAssertFalse(QueueListItem.staysAtTop(from: ready, to: .init(ids: [a], top: .ready), isAtTop: true),
                       "one file removed")
    }

    func testTheListReturnsToTheTopOnlyToShowWhatNeedsSomeone() {
        XCTAssertTrue(QueueListItem.returnsToTop(from: nil, to: .needsLook), "a run ended with problems")
        XCTAssertTrue(QueueListItem.returnsToTop(from: .finished, to: .ready), "new files were added")
        XCTAssertFalse(QueueListItem.returnsToTop(from: nil, to: .finished), "all went well")
        XCTAssertFalse(QueueListItem.returnsToTop(from: .finished, to: .needsLook), "Undo on a skipped row")
        XCTAssertFalse(QueueListItem.returnsToTop(from: .ready, to: nil), "a run started")
        XCTAssertFalse(QueueListItem.returnsToTop(from: .ready, to: .ready), "one of the new files was removed")
    }

    // MARK: rows of files that need a password

    private let password = LockedFixtures.password

    func testALockedRowAsksForItsPassword() async throws {
        let model = try lockedModel()
        let job = try await add(LockedFixtures.pdf(), to: model)

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        XCTAssertEqual(descriptor.meta, "Needs a password to open")
        XCTAssertEqual(descriptor.password, QueueRowsView.RowDescriptor.PasswordPrompt())
        XCTAssertNotNil(descriptor.actions.link, "Skip stays")
    }

    func testARowWaitingForItsPasswordDoesNotLookLikeAFailure() async throws {
        let model = try lockedModel()
        let job = try await add(LockedFixtures.pdf(), to: model)

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        XCTAssertEqual(descriptor.emphasis, .none)
        guard case .locked(let link) = descriptor.trailing else {
            return XCTFail("expected no warning mark, got \(descriptor.trailing)")
        }
        XCTAssertEqual(link?.title, "Skip")
    }

    func testALockedRowSaysItIsOpeningWhileThePasswordIsTried() async throws {
        let model = try lockedModel()
        let job = try await add(LockedFixtures.pdf(), to: model)
        let answer = Task { await model.unlock(job.id, with: password) }
        for _ in 0..<1000 where model.passwordChecks[job.id] == nil { await Task.yield() }

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        XCTAssertEqual(descriptor.meta, "Opening…")
        XCTAssertEqual(descriptor.password?.isChecking, true)
        _ = await answer.value
    }

    func testARefusedPasswordIsSaidByTheField() async throws {
        let model = try lockedModel()
        let job = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(job.id, with: "madeup-pass-2")

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        let refusal: String = try XCTUnwrap(model.passwordRefusals[job.id])
        XCTAssertEqual(descriptor.password?.refusal, refusal)
    }

    func testNoPasswordIsAskedForDuringARun() async throws {
        let engine = StubCompressEngine(outcome: .compressed(before: 9000, after: 1200), shippedBytes: 1200,
                                        runnerUpBytes: 0)
        let gate = Gate()
        engine.gate = gate
        let model = try lockedModel(engine: engine)
        let locked = try await add(LockedFixtures.pdf(), to: model)
        try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)
        model.compress()
        XCTAssertTrue(model.isRunning, "precondition")

        let descriptor = QueueRowsView.describe(job: locked, model: model, state: .working)

        XCTAssertNil(descriptor.password)
        XCTAssertEqual(descriptor.meta, "Needs a password to open. You can type it when this run finishes.")
        await gate.open()
        try await waitUntil(timeout: 10) { !model.isRunning }
    }

    func testAnUnlockedRowSaysWhatLockTheNewFileHas() async throws {
        let cases: [(LockedPDF.Lock.Cipher, String)] = [
            (.rc4(bits: 128), "The new file will have the same password."),
            (.aes(bits: 128), "The new file will have the same password, with a weaker lock than the original."),
        ]
        for (cipher, promise) in cases {
            let model = try lockedModel()
            let job = try await add(LockedFixtures.pdf(cipher), to: model)
            _ = await model.unlock(job.id, with: password)

            let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

            XCTAssertNil(descriptor.password)
            XCTAssertTrue(descriptor.meta.hasPrefix("2 pages"), descriptor.meta)
            XCTAssertTrue(descriptor.meta.hasSuffix(promise), descriptor.meta)
            XCTAssertNil(descriptor.actions.link, "an ordinary row has no Skip")
        }
    }

    /// The new file opens with what was typed, which is not what others were given.
    func testAnOwnersPasswordIsNotCalledTheSamePassword() async throws {
        let model = try lockedModel()
        let job = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(job.id, with: LockedFixtures.ownerPassword)

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        XCTAssertFalse(descriptor.meta.contains("same password"), descriptor.meta)
        XCTAssertTrue(descriptor.meta.contains("only with the password you typed"), descriptor.meta)
    }

    func testTextAloneOnAFileWithLimitsSaysSoAndOffersNoSecondTryThatWouldFail() async throws {
        let model = try lockedModel()
        model.compressOn = false
        model.ocrOn = true
        _ = try await add(LockedFixtures.pdf(user: ""), to: model)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }

        let descriptor = QueueRowsView.describe(job: model.jobs[0], model: model, state: .finished)

        XCTAssertTrue(descriptor.meta.contains("a file with limits on its use"), descriptor.meta)
        XCTAssertFalse(descriptor.meta.contains("locked"), descriptor.meta)
        XCTAssertNil(descriptor.actions.button)

        // With compressing asked for, another try has something to do.
        model.compressOn = true
        XCTAssertNotNil(QueueRowsView.describe(job: model.jobs[0], model: model, state: .finished).actions.button)
    }

    func testAnUnlockedRowPromisesNoNewFileWhenOnlyTextIsAskedFor() async throws {
        let model = try lockedModel()
        model.compressOn = false
        model.ocrOn = true
        let job = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(job.id, with: password)

        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

        XCTAssertFalse(descriptor.meta.contains("new file"), descriptor.meta)
    }

    func testTheSettingsOfAFileWithCompressOffSayWhyOCRStaysOn() async throws {
        let env = try HeavyEnv()
        let id = try await env.addRow()
        env.model.compressOn = false
        env.model.ocrOn = true
        ViewProbe.listen(true)
        let window = offScreenWindow(PerFileSettingsPopover(model: env.model, jobID: id))
        defer { ViewProbe.close(window) }
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let tree = ViewProbe.dump(window)

        XCTAssertTrue(tree.contains("Stays on while Compress is off"), tree)
    }

    func testAFinishedRowSaysWhatLockItsNewFileHas() async throws {
        let model = try lockedModel(engine: CompressEngine(runner: SmallLockedRunner()))
        model.ocrOn = true
        // Larger than what comes back, with the same pages to look at.
        let source = try LockedFixtures.adding([(61, "(\(String(repeating: "-", count: 9000)))")],
                                               to: LockedFixtures.pdf(.aes(bits: 128)))
        let job = try await add(source, to: model)
        _ = await model.unlock(job.id, with: password)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }

        let done = try XCTUnwrap(model.jobs.first)
        let descriptor = QueueRowsView.describe(job: done, model: model, state: .finished)

        XCTAssertTrue(descriptor.meta.hasSuffix("\nSame password. Weaker lock than the original. "
            + "No text could be added to a locked file."), descriptor.meta)
    }

    func testARowWithNoNewFileStillSaysNoTextWasAdded() async throws {
        let model = try lockedModel(engine: CompressEngine(runner: SmallLockedRunner()))
        model.ocrOn = true
        // No larger than what comes back.
        let job = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(job.id, with: password)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }

        let done = try XCTUnwrap(model.jobs.first)
        let descriptor = QueueRowsView.describe(job: done, model: model, state: .finished)

        XCTAssertNil(model.deliveredURL(for: done), "precondition")
        XCTAssertTrue(descriptor.meta.hasSuffix("\nNo text could be added to a locked file."), descriptor.meta)
    }

    func testAFileWithOnlyLimitsSaysTheNewOneKeepsThem() async throws {
        let model = try lockedModel()
        let file = try LockedFixtures.pdf(user: "", flags: -3900)
        let job = try await add(file, to: model)

        XCTAssertFalse(RowInspection.of(try Fixtures.bornDigitalPDF(pages: 1), password: nil).keepsLimits)
        XCTAssertFalse(RowInspection.of(try LockedFixtures.pdf(), password: nil).keepsLimits,
                       "that one needs a password")
        let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)
        XCTAssertNil(descriptor.password)
        XCTAssertTrue(descriptor.meta.hasSuffix("The new file keeps the same limits on its use."),
                      descriptor.meta)
    }

    func testARowSaysBeforeStartThatNoTextCanBeAdded() async throws {
        let cases: [(file: URL, compress: Bool, typed: String?, words: String)] = [
            (try LockedFixtures.pdf(), false, nil, "Toolbox can't add text to a locked file."),
            (try LockedFixtures.pdf(), true, nil, "It will be compressed with no text added."),
            (try LockedFixtures.pdf(), false, password, "Toolbox can't add text to a locked file."),
            (try LockedFixtures.pdf(), true, password, "It will be compressed with no text added."),
            (try LockedFixtures.pdf(user: ""), false, nil, "Toolbox can't add text to a file with limits on its use."),
            (try LockedFixtures.pdf(user: ""), true, nil, "It will be compressed with no text added."),
        ]
        for (file, compress, typed, words) in cases {
            let model = try lockedModel()
            model.compressOn = compress
            model.ocrOn = true
            let job = try await add(file, to: model)
            if let typed { _ = await model.unlock(job.id, with: typed) }

            let descriptor = QueueRowsView.describe(job: job, model: model, state: .ready)

            XCTAssertTrue(descriptor.meta.contains(words), descriptor.meta)
            // With only text asked for, no new file is promised.
            XCTAssertEqual(descriptor.meta.contains("new file"), compress && (typed != nil || descriptor.password == nil),
                           descriptor.meta)
        }
    }

    func testAProtectedFilesSettingsOfferNothingThatIsNotApplied() async throws {
        let model = try lockedModel()
        model.ocrOn = true
        let plain = try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)
        let locked = try await add(LockedFixtures.pdf(), to: model)
        _ = await model.unlock(locked.id, with: password)
        let limited = try await add(LockedFixtures.pdf(user: ""), to: model)

        let offered = try await switches(in: model, for: plain.id)
        let ofLocked = try await switches(in: model, for: locked.id)
        let ofLimited = try await switches(in: model, for: limited.id)

        XCTAssertGreaterThan(offered, 0, "precondition")
        XCTAssertEqual(ofLocked, 0)
        XCTAssertEqual(ofLimited, 0)
    }

    func testATextOnlyFilesSettingsOfferNoQualitySharpTextOrEstimate() async throws {
        let model = try lockedModel()
        model.ocrOn = true
        let scan = try await add(Fixtures.imagePDF(), to: model)
        // Sharp text is offered only once the estimator has named the file a scan, after `add` returns.
        try await waitUntil(timeout: 30) { model.inspections[scan.id]?.contentType == .scanColour }
        let before = try await popover(in: model, for: scan.id)
        XCTAssertEqual(before.switches, 2, "precondition: sharp text and OCR")

        model.compressOn = false
        let textOnly = try await popover(in: model, for: scan.id)

        XCTAssertEqual(textOnly.switches, 1)
        for word in ["Smallest", "Sharp text", "Estimate"] {
            XCTAssertTrue(before.words.contains(word), "precondition: \(before.words)")
            XCTAssertFalse(textOnly.words.contains(word), textOnly.words)
        }
    }

    /// The row still says it has its own settings, so there has to be a way to drop them.
    func testATextOnlyFileWithItsOwnQualityCanStillBeReset() async throws {
        let model = try lockedModel()
        model.ocrOn = true
        let plain = try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)
        model.setOverride(RowOverride(preset: .smallestSize), for: plain.id)
        model.compressOn = false

        let words = try await popover(in: model, for: plain.id).words

        XCTAssertTrue(words.contains("Reset override"), words)
        XCTAssertFalse(words.contains("Estimate"), words)
    }

    private func switches(in model: QueueViewModel, for id: ToolJob.ID) async throws -> Int {
        try await popover(in: model, for: id).switches
    }

    private func popover(in model: QueueViewModel,
                         for id: ToolJob.ID) async throws -> (switches: Int, words: String) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: PerFileSettingsPopover(model: model, jobID: id)
            .background(Color.white))
        host.frame = window.contentLayoutRect
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(nanoseconds: 300_000_000)
        func count(_ view: NSView) -> Int {
            (view is NSSwitch ? 1 : 0) + view.subviews.reduce(0) { $0 + count($1) }
        }
        // SwiftUI's own text and buttons have no view to look for, so what is drawn is read.
        // Two pixels a point whatever the screen: at one, Vision drops letters.
        let shot = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width) * 2, pixelsHigh: Int(host.bounds.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        shot.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: shot)
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: XCTUnwrap(shot.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return (count(host), lines.joined(separator: "\n"))
    }

    func testTheHeaderCountsTheSizeOfEveryFile() async throws {
        let model = try lockedModel()
        let locked = try await add(LockedFixtures.pdf(hasImage: true), to: model)
        let plain = try await add(Fixtures.bornDigitalPDF(pages: 1), to: model)

        let bytes = try [locked, plain].reduce(0) { try $0 + XCTUnwrap(QueueByteFormat.size(of: $1)) }

        XCTAssertEqual(model.settled.details.first?.text, QueueByteFormat.string(bytes))
    }

    func testALockedFileWaitingForItsPasswordReadsAsAQueueNotAsAFailure() async throws {
        let model = try lockedModel()
        let locked = try await add(LockedFixtures.pdf(), to: model)
        let size = try QueueByteFormat.string(XCTUnwrap(QueueByteFormat.size(of: locked)))

        XCTAssertEqual(model.settled.headline, "1 file")
        XCTAssertEqual(model.settled.details.map(\.text), [size, "needs a password"])
        XCTAssertEqual(model.settled.mark, .same)
        let words = QueueFooterView.words(model: model)
        XCTAssertEqual(words.title, "1 file needs a password")
        XCTAssertEqual(words.detail, "Type its password to start.")
        XCTAssertEqual(model.settled.nextStep, .start(title: "Start"))
        XCTAssertFalse(model.canStart)

        try await add(LockedFixtures.pdf(), to: model)

        XCTAssertEqual(model.settled.headline, "2 files")
        XCTAssertEqual(model.settled.details.last?.text, "2 need a password")
        XCTAssertEqual(QueueFooterView.words(model: model).title, "2 files need a password")
    }

    func testAFinishedFileWithLimitsIsNotCalledLocked() async throws {
        let model = try lockedModel(engine: CompressEngine(runner: SmallLockedRunner(user: "", flags: -3900)))
        model.ocrOn = true
        let source = try LockedFixtures.adding([(61, "(\(String(repeating: "-", count: 9000)))")],
                                               to: LockedFixtures.pdf(user: "", flags: -3900))
        _ = try await add(source, to: model)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }

        let done = try XCTUnwrap(model.jobs.first)
        let descriptor = QueueRowsView.describe(job: done, model: model, state: .finished)

        XCTAssertTrue(descriptor.meta.hasSuffix("No text could be added to a file with limits on its use."),
                      descriptor.meta)
    }

    func testTheWordsForTheLockFollowWhatWasDone() {
        func words(hasPassword: Bool, _ remarks: [LockedRun.Remark]) -> String? {
            QueueRowsView.lockWords(hasPassword: hasPassword, remarks: remarks)
        }
        XCTAssertEqual(words(hasPassword: true, []), "Same password.")
        XCTAssertEqual(words(hasPassword: true, [.weakerLock]), "Same password. Weaker lock than the original.")
        XCTAssertEqual(words(hasPassword: true, [.lockedWithTypedPassword]), "Locked with the password you typed.",
                       "an owner password typed is not the same one others have")
        XCTAssertEqual(words(hasPassword: false, [.noTextAdded]), "No text could be added to a locked file.")
        XCTAssertNil(words(hasPassword: false, []))
    }

    func testVoiceOverIsToldHowATriedPasswordWent() {
        func said(_ opened: Int, _ refusal: String?) -> String? {
            QueueRowsView.unlockAnnouncement(name: "Lease.pdf", opened: opened, refusal: refusal)
        }
        XCTAssertEqual(said(1, nil), "Lease.pdf unlocked")
        XCTAssertEqual(said(3, nil), "3 files unlocked")
        XCTAssertEqual(said(0, "Try again."), "Try again.")
        XCTAssertNil(said(0, nil))
    }

    func testReturnSendsTheTypedPasswordAndEmptiesTheField() async throws {
        let field = try await PasswordFieldHost()

        field.type("madeup-pass-1")
        field.press("\r", keyCode: 36)

        XCTAssertEqual(field.sent, ["madeup-pass-1"])
        try await waitUntil(timeout: 2) { field.text.isEmpty }
    }

    func testTypingInTheFieldIsHeard() async throws {
        let field = try await PasswordFieldHost()

        field.type("m")

        try await waitUntil(timeout: 2) { field.typings == 1 }
    }

    func testEscapeEmptiesTheFieldAndSendsNothing() async throws {
        let field = try await PasswordFieldHost()

        field.type("madeup-pass-1")
        field.press("\u{1B}", keyCode: 53)

        XCTAssertEqual(field.text, "")
        XCTAssertEqual(field.escapes, 1)
        XCTAssertEqual(field.sent, [])
    }

    func testBothSidesOfAComparisonOfALockedFileDrawItsPage() async throws {
        let (model, job) = try await finishedLockedRow(hasImage: false)

        let view = CompareView(model: model, jobID: job.id, onClose: {})
        let shot = try await snapshot(view, width: 900, height: 640, appearance: .darkAqua)

        // Either side of the line, where only a page is as light as this.
        for x in [390.0, 510.0] {
            XCTAssertTrue(shot.hasSolid(x ... x + 6, 150 ... 450) { $0 > 0.97 }, "no page at \(x)")
        }
    }

    func testTheChangeQualityListShowsALockedFilesPage() async throws {
        let (model, _) = try await finishedLockedRow(hasImage: true)

        let view = ChangeQualityView(model: model, onClose: {})
        let shot = try await snapshot(view, width: 900, height: 640, appearance: .aqua)

        // The grey picture on the page, where the thumbnail of the only file is.
        XCTAssertTrue(shot.hasSolid(36 ... 62, 0 ... 640) { $0 > 0.35 && $0 < 0.6 })
    }

    /// A compressed locked file, with its locked original kept beside it.
    private func finishedLockedRow(hasImage: Bool) async throws -> (QueueViewModel, ToolJob) {
        let model = try lockedModel(engine: CompressEngine(runner: SmallLockedRunner(hasImage: hasImage)))
        let source = try LockedFixtures.adding([(61, "(\(String(repeating: "-", count: 900_000)))")],
                                               to: LockedFixtures.pdf(.aes(bits: 128), hasImage: hasImage))
        let job = try await add(source, to: model)
        _ = await model.unlock(job.id, with: password)
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }
        let done = try XCTUnwrap(model.jobs.first)
        XCTAssertNotNil(model.versions(for: done)?.runnerUp, "precondition")
        return (model, done)
    }

    /// What a view draws once it has had time to read its files, in a window nobody sees.
    private func snapshot(_ view: some View, width: CGFloat, height: CGFloat,
                          appearance: NSAppearance.Name) async throws -> NSBitmapImageRep {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(nanoseconds: 700_000_000)
        let shot = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: shot)
        return shot
    }

    func testALockedFileHasAPreviewOnlyWithItsPassword() throws {
        let file = try LockedFixtures.pdf()
        let size = CGSize(width: 90, height: 120)

        XCTAssertNil(PDFThumbnail.image(of: file, password: nil, pixels: size))
        XCTAssertNil(PDFThumbnail.image(of: file, password: FilePassword(text: "madeup-pass-2"), pixels: size))
        XCTAssertNotNil(PDFThumbnail.image(of: file, password: FilePassword(text: password), pixels: size))
    }

    // MARK: helpers

    private func lockedModel(engine: any Compressing = StubCompressEngine(
        outcome: .compressed(before: 9000, after: 1200), shippedBytes: 1200, runnerUpBytes: 0)) throws -> QueueViewModel {
        let folder = try Fixtures.uniqueURL("locked-rows")
        let output = folder.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let estimator = CompressEstimator(engine: CompressEngine(runner: SmallLockedRunner()),
                                          samples: Slots(count: 1), inspections: Slots(count: 1))
        let model = QueueViewModel(engine: engine, estimator: estimator,
                                   store: RunnerUpStore(rootOverride: folder.appendingPathComponent("cache")),
                                   history: makeHermeticHistory(),
                                   defaults: try XCTUnwrap(UserDefaults(suiteName: "rows-\(UUID().uuidString)")))
        model.outputFolder = output
        return model
    }

    /// Adds a file and waits until it has been looked at.
    @discardableResult
    private func add(_ url: URL, to model: QueueViewModel) async throws -> ToolJob {
        model.add([url])
        let job = try XCTUnwrap(model.jobs.last)
        try await waitUntil(timeout: 5) { model.inspections[job.id] != nil }
        return job
    }

    /// Every `QueueViewModel` this file constructs directly (not via `HeavyEnv`, which already
    /// roots its own) gets a temp-directory `HistoryStore` — never the developer's real
    /// `history.json` (F6's own hermeticity rule).
    private func makeHermeticHistory() -> HistoryStore {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("qvst-\(UUID().uuidString)", isDirectory: true)
        TemporaryFolders.shared.removeAfterTheTest(folder)
        return HistoryStore(directory: folder)
    }

    private func makeView(model: QueueViewModel) -> QueueView {
        QueueView(model: model, history: model.history, showAbout: .constant(false))
    }
}

/// Stands in for Ghostscript: a locked file comes out as a small one with the usual lock.
private struct SmallLockedRunner: GhostscriptRunning {
    var hasImage = false
    var user = LockedFixtures.password
    var flags: Int32 = -4

    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        throw GhostscriptError.launchFailed("no script")
    }

    func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        let output = try XCTUnwrap(arguments.first { $0.hasPrefix("-sOutputFile=") }).dropFirst("-sOutputFile=".count)
        let pages = try XCTUnwrap(PDFDocument(url: readPaths[0])).pageCount
        try Data(contentsOf: LockedFixtures.pdf(user: user, flags: flags, pages: pages, hasImage: hasImage))
            .write(to: URL(fileURLWithPath: String(output)))
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

private extension NSBitmapImageRep {
    /// Whether a block six points square, somewhere within the given points, is all of a brightness.
    func hasSolid(_ x: ClosedRange<CGFloat>, _ y: ClosedRange<CGFloat>, _ matches: (CGFloat) -> Bool) -> Bool {
        let scale = CGFloat(pixelsWide) / size.width
        func pixel(_ point: CGFloat) -> Int { Int(point * scale) }
        let side = pixel(6)
        let columns = pixel(x.lowerBound)..<min(pixel(x.upperBound), pixelsWide)
        // For each column, how many rows in a row have matched.
        var run = [Int](repeating: 0, count: columns.count)
        for row in pixel(y.lowerBound)..<min(pixel(y.upperBound), pixelsHigh) {
            var across = 0
            for (index, column) in columns.enumerated() {
                let colour = colorAt(x: column, y: row)?.usingColorSpace(.sRGB)
                let brightness = colour.map { ($0.redComponent + $0.greenComponent + $0.blueComponent) / 3 }
                run[index] = brightness.map(matches) == true ? run[index] + 1 : 0
                across = run[index] >= side ? across + 1 : 0
                if across >= side { return true }
            }
        }
        return false
    }
}

/// A password field in a window nobody sees, typed into as the keyboard does it.
@MainActor
private final class PasswordFieldHost {
    private var isFocused = false
    private(set) var sent: [String] = []
    private(set) var escapes = 0
    private(set) var typings = 0
    private var window: NSWindow!
    private var field: NSTextField!

    private struct Content: View {
        @FocusState private var focus: ToolJob.ID?
        let id = UUID()
        let focused: () -> Void
        let send: (String) -> Void
        let escape: () -> Void
        let typing: () -> Void

        var body: some View {
            PasswordEntry(fileName: "Lease.pdf", id: id, isChecking: false, refusal: nil, focus: $focus,
                          onSubmit: send, onEscape: escape, onType: typing)
                .onAppear { focus = id }
                .onChange(of: focus) { _, focus in if focus == id { focused() } }
        }
    }

    init() async throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Content(focused: { [weak self] in self?.isFocused = true },
                                                   send: { [weak self] in self?.sent.append($0) },
                                                   escape: { [weak self] in self?.escapes += 1 },
                                                   typing: { [weak self] in self?.typings += 1 }))
        host.frame = window.contentLayoutRect
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Behind everything and unseen: SwiftUI gives the keyboard only in a window that is in.
        window.orderBack(nil)
        window.makeKey()
        // The field takes typing before SwiftUI knows it has the focus, and Escape is lost until it does.
        try await waitUntil(timeout: 5) { self.isFocused }
        field = try XCTUnwrap(Self.textField(in: host))
    }

    var text: String { field.stringValue }

    func type(_ text: String) {
        editor?.insertText(text, replacementRange: NSRange(location: 0, length: 0))
    }

    func press(_ characters: String, keyCode: UInt16) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: keyCode) else { return XCTFail("no event") }
        window.sendEvent(event)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private var editor: NSTextView? { window.firstResponder as? NSTextView }

    private static func textField(in view: NSView) -> NSTextField? {
        (view as? NSTextField) ?? view.subviews.lazy.compactMap { textField(in: $0) }.first
    }
}
