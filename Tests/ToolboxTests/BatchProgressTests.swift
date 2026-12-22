// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import XCTest
@testable import Toolbox

// Re-homing note (plan F5c, step 1): `BatchProgressTextTests` predated the redesign's per-row leg
// labels; its subject, `batchProgressText`, died along with its own file at I1b's `CompressView`
// deletion. Its three assertions were superseded by tests in THIS file as follows:
//   - `testCountsTheFileCurrentlyBeingProcessed` -> superseded by the aggregation tests below:
//     `BatchProgress.fraction` sums the batch's rows directly, so there is no "N of M" string left
//     to re-derive at all.
//   - `testClampsWhenEveryFileHasFinished` -> superseded by `testReadingPageLabelClampsAtPageCount`,
//     the exact same off-by-one shape (a late tick can report past the true count) now guarding
//     `legLabel`'s "Reading page N of M" instead of the old batch-wide "N of M…".
//   - `testUsesTheVerbItIsGiven` -> superseded by the per-leg label tests
//     (`testCompressLegLabelSwitchesAtRungCeiling`, `testReadingPageLabelClampsAtPageCount`):
//     `legLabel` chooses its own verb from the row's state ("Compressing…" / "Rebuilding scan…" /
//     "Reading page N of M"), never a caller-supplied one.
//
/// `BatchProgress` (the Working/Finished header's aggregate figures) and `QueueViewModel`'s
/// per-row progress surfaces (spec §6.8): leg composition (a two-leg row's ring is one continuous
/// fill, never two resets), the per-leg active-meta label, the per-leg and per-batch ETA gates,
/// row duration, measured page rate, and the savings-sum exclusion (spec §6.5).
@MainActor
final class BatchProgressTests: XCTestCase {

    // MARK: pure arithmetic — no live run needed

    func testReadingPageLabelClampsAtPageCount() {
        XCTAssertEqual(QueueViewModel.readingPageLabel(rawFraction: 0, pageCount: 3),
                       "Reading page 1 of 3", "never page 0 — the first page is already under way")
        XCTAssertEqual(QueueViewModel.readingPageLabel(rawFraction: 2.0 / 3.0, pageCount: 3),
                       "Reading page 2 of 3")
        XCTAssertEqual(QueueViewModel.readingPageLabel(rawFraction: 1.0, pageCount: 3),
                       "Reading page 3 of 3")
        // The regression the old `batchProgressText` clamp test documented: the job can reach
        // `.done` a MainActor hop before its published state stops reading as `.running`, so a
        // late tick's fraction can round past the true page count.
        XCTAssertEqual(QueueViewModel.readingPageLabel(rawFraction: 1.2, pageCount: 4),
                       "Reading page 4 of 4")
    }

    func testCompressLegLabelSwitchesAtRungCeiling() {
        XCTAssertEqual(QueueViewModel.compressLegLabel(rawFraction: 0.2, attemptsRebuild: true),
                       "Compressing…")
        XCTAssertEqual(QueueViewModel.compressLegLabel(
            rawFraction: CompressEngine.rungProgressCeiling, attemptsRebuild: true),
            "Rebuilding scan…")
        XCTAssertEqual(QueueViewModel.compressLegLabel(rawFraction: 0.9, attemptsRebuild: true),
                       "Rebuilding scan…")
        // A row that never attempts the rebuild has no ceiling to cross (the engine's own
        // `gsProgressCeiling` is 1.0 in that branch) — it reads "Compressing…" throughout, even
        // past where an eligible row would already have switched.
        XCTAssertEqual(QueueViewModel.compressLegLabel(rawFraction: 0.9, attemptsRebuild: false),
                       "Compressing…")
    }

    func testRowETANilBeforeTenPercentOfLeg() {
        XCTAssertNil(QueueViewModel.legETASeconds(rawFraction: 0.05, elapsed: 5),
                     "under 10% of the leg — nothing honest to say yet")
        XCTAssertNil(QueueViewModel.legETASeconds(rawFraction: 0, elapsed: 100))
        XCTAssertEqual(QueueViewModel.legETASeconds(rawFraction: 0.1, elapsed: 1), 9)
        XCTAssertEqual(QueueViewModel.legETASeconds(rawFraction: 0.5, elapsed: 5), 5)
    }

    func testBatchETANilBeforeTenPercent() {
        let (eta, rate) = QueueViewModel.smoothedETA(fraction: 0.05, elapsed: 1,
                                                      previousRate: nil, previousETA: nil)
        XCTAssertNil(eta)
        XCTAssertNil(rate, "no rate recorded either — nothing to smooth toward next tick")
    }

    /// Spec §6.8's "monotonic display": under a steady real rate the smoothed ETA must never tick
    /// UP while the batch runs, even as the EMA settles from its first, unsmoothed reading.
    func testBatchETAIsMonotonicNonIncreasing() {
        var rate: Double?
        var lastETA: Int?
        var seen: [Int] = []
        for tick in 1...9 {
            let fraction = Double(tick) / 10
            let elapsed = Double(tick)
            let (eta, newRate) = QueueViewModel.smoothedETA(fraction: fraction, elapsed: elapsed,
                                                             previousRate: rate, previousETA: lastETA)
            rate = newRate
            if let eta {
                if let last = seen.last {
                    XCTAssertLessThanOrEqual(eta, last, "tick \(tick): the countdown must not rise")
                }
                seen.append(eta)
            }
            lastETA = eta
        }
        XCTAssertFalse(seen.isEmpty)
    }

    // MARK: environment (mirrors `QueuePassTests`' own env, kept local to this file)

    /// A recognition that succeeds cleanly — enough for a rescue's or a noGain+OCR row's own OCR
    /// leg to deliver without complicating what these tests are actually checking.
    private func recognition() -> RecognisedDocument {
        RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1)
    }

    // MARK: aggregation and persistence (live run — the existing stubs report no interim progress,
    // so these observe the batch transitioning between whole-row completions rather than a
    // continuous sweep; that is enough to exercise the summing itself)

    func testBatchProgressSurvivesBatchEnd() async throws {
        let env = try HeavyEnv()
        let model = env.model
        XCTAssertNil(model.batchProgress, "nothing to show before any batch has ever run")
        _ = try await env.addRow()

        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        let progress = try XCTUnwrap(model.batchProgress,
                                    "batchProgress must survive the run ending, not vanish with it")
        XCTAssertEqual(progress.fraction, 1.0, accuracy: 0.0001)

        model.clearFinished()
        XCTAssertNil(model.batchProgress, "cleared once the queue that batch touched is emptied")
    }

    /// Two rows: one is rescued (its compress call throws before ever reaching the shared gate)
    /// and finishes on its own; the other has written its output and is now held on that SAME
    /// gate — so exactly one of the two reads `.done` while the batch stays open, proving the
    /// fraction sums across BOTH rows rather than reporting either one alone.
    func testBatchProgressAggregatesAcrossRows() async throws {
        let ocr = StubOCREngine(document: recognition())
        let env = try HeavyEnv(ocrEngine: ocr)
        let model = env.model
        model.ocrOn = true
        let gate = Gate()
        env.stub.gate = gate
        env.stub.throwOnCall = 1
        env.stub.errorToThrow = CompressError.ghostscriptFailed("gs died")
        model.add(try (0..<2).map { _ in try Fixtures.imagePDF() })
        try await waitUntil(timeout: 10) { model.jobs.count == 2 }

        model.compress()
        try await waitUntil(timeout: 15) {
            model.jobs.filter { if case .done = $0.state { return true }; return false }.count == 1
        }
        var progress = try XCTUnwrap(model.batchProgress)
        XCTAssertEqual(progress.fraction, 0.5, accuracy: 0.0001,
                       "one row finished, the other still `.running(0)` on the held gate")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        progress = try XCTUnwrap(model.batchProgress)
        XCTAssertEqual(progress.fraction, 1.0, accuracy: 0.0001)
    }

    func testRowDurationRecordedAtCompletion() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await env.addRow()
        XCTAssertNil(model.rowDuration(for: id), "no duration before the row has ever run")

        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        let duration = try XCTUnwrap(model.rowDuration(for: id))
        XCTAssertGreaterThanOrEqual(duration, 0)
    }

    func testMeasuredPageRateRecordedAfterRun() async throws {
        let env = try HeavyEnv()
        let model = env.model
        let id = try await env.addRow()
        let job = try XCTUnwrap(model.jobs.first(where: { $0.id == id }))
        try await waitUntil(timeout: 5) { model.pageCount(for: job) != nil }
        XCTAssertNil(model.measuredPageRate(for: id), "nothing measured before the row has run")

        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        let rate = try XCTUnwrap(model.measuredPageRate(for: id),
                                 "a `.done` row with a known page count must expose a rate")
        XCTAssertGreaterThanOrEqual(rate, 0)
    }

    /// Spec §6.5: `savedSoFarBytes` sums COMPRESSED rows only. Three rows share one batch (compress
    /// + OCR both on) so each disposition is exercised in the same run: call 1 ships a genuine
    /// compress+OCR delivery (saves 9,000 − 1,200 = 7,800 bytes); call 2 throws a compress-specific
    /// error and is rescued (an OCR-only delivery — no `VersionStore` entry at all); call 3 comes
    /// back `.noGain` with OCR on (the noGain+OCR sibling — recorded with `shipped: nil`). Which
    /// physical row lands on which call number is not deterministic under concurrency, but the
    /// SUM is: exactly one call is ever "the first", so exactly 7,800 bytes are ever claimed,
    /// whichever row triggered it.
    func testOCROnlyAndRescuedRowsExcludedFromSavedSoFar() async throws {
        let ocr = StubOCREngine(document: recognition())
        let env = try HeavyEnv(ocrEngine: ocr)
        let model = env.model
        model.ocrOn = true
        env.stub.throwOnCall = 2
        env.stub.errorToThrow = CompressError.ghostscriptFailed("gs died")
        env.stub.script = { call, _ in
            switch call {
            case 1:
                return .init(outcome: .compressed(before: 9_000, after: 1_200),
                            shippedBytes: 1_200, runnerUpBytes: nil)
            default:
                return .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
            }
        }
        model.add(try (0..<3).map { _ in try Fixtures.imagePDF() })
        try await waitUntil(timeout: 10) { model.jobs.count == 3 }

        model.compress()
        try await waitUntil(timeout: 20) { !model.isRunning }

        XCTAssertEqual(model.batchProgress?.savedSoFarBytes, 7_800,
                      "only the genuinely-compressed row contributes; the rescue and the " +
                      "noGain+OCR row are both grey, no-change deliveries")
    }

    // MARK: the bar and the time left

    func testTimeLeftIsNeverZeroWhileWorkIsLeft() {
        XCTAssertEqual(QueueViewModel.legETASeconds(rawFraction: 0.999, elapsed: 1), 1)
        XCTAssertEqual(QueueViewModel.smoothedETA(fraction: 0.99, elapsed: 1,
                                                  previousRate: nil, previousETA: nil).etaSeconds, 1)
    }

    func testARedoRunOpensEmptyAndACancelDoesNotFillTheBar() async throws {
        let env = try HeavyEnv()
        let model = env.model
        model.preset = .balanced
        _ = try await env.addRow()
        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }

        let gate = Gate()
        env.stub.gate = gate
        model.preset = .smallestSize
        model.compress()
        XCTAssertEqual(model.batchProgress?.fraction, 0, "the last run's full bar is not this run's")

        try await waitUntil(timeout: 10) { env.stub.callCount == 2 }
        model.cancel()
        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        XCTAssertEqual(model.batchProgress?.fraction, 0, "nothing was redone")
    }

    func testABigFileIsMoreOfTheWorkThanASmallOne() async throws {
        let small = try Fixtures.bornDigitalPDF(pages: 1, lines: 2)
        let big = try Fixtures.imagePDF()
        let engine = HeldEngine { $0 == big }
        let model = try heldModel(engine)
        model.add([small, big])
        try await waitUntil(timeout: 10) { model.jobs.count == 2 }
        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }

        let smallBytes = Double(try Data(contentsOf: small).count)
        let bigBytes = Double(try Data(contentsOf: big).count)
        XCTAssertEqual(try XCTUnwrap(model.batchProgress).fraction,
                       smallBytes / (smallBytes + bigBytes), accuracy: 0.0001)

        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
    }

    func testTimeLeftRisesWhenFilesJoin() async throws {
        let files = try (0..<6).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 != files[0] }
        let model = try heldModel(engine)
        model.add(Array(files[0..<2]))
        try await waitUntil(timeout: 10) { model.jobs.count == 2 }
        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }
        let before = try XCTUnwrap(model.batchProgress?.etaSeconds)

        try await Task.sleep(nanoseconds: 800_000_000)
        model.add(Array(files[2...]))

        XCTAssertGreaterThan(try XCTUnwrap(model.batchProgress?.etaSeconds), before)
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
    }

    func testTheHeaderNeverPromisesLessThanTheSlowestRow() async throws {
        let files = try (0..<2).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 == files[1] }
        engine.heldProgress = 0.11
        let model = try heldModel(engine)
        model.add(files)
        try await waitUntil(timeout: 10) { model.jobs.count == 2 }
        model.compress()
        let slow = model.jobs[1].id
        try await waitUntil(timeout: 15) {
            model.runFinishedCount == 1 && model.rowETASeconds(for: slow) != nil
        }

        // Publishes afresh, so both figures are of one moment, however late the wait woke.
        model.setArmedExclusions([])
        let header = try XCTUnwrap(model.batchProgress?.etaSeconds)
        XCTAssertGreaterThanOrEqual(header + 1, try XCTUnwrap(model.rowETASeconds(for: slow)))
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
    }

    /// Reads the first file it is given in a second and holds the rest.
    private struct OneReadThenHeld: OCRing {
        let base: StubOCREngine
        let gate = Gate()

        func recognise(_ input: URL, options: OCROptions,
                       progress: @escaping (Double) -> Void) async throws -> RecognisedDocument {
            // No progress: a held read must say nothing about how fast reading is.
            let document = try await base.recognise(input, options: options, progress: { _ in })
            if base.recogniseCallCount == 1 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
            } else {
                await gate.wait()
                try Task.checkCancellation()
            }
            return document
        }

        func append(_ recognised: RecognisedDocument, to target: URL, output: URL) throws {
            try base.append(recognised, to: target, output: output)
        }
    }

    func testTheTimeLeftCountsTheFilesStillToBeRead() async throws {
        let ocr = OneReadThenHeld(base: StubOCREngine(document: recognition()))
        let env = try HeavyEnv(ocrEngine: ocr)
        let model = env.model
        model.ocrOn = true
        model.add(try (0..<8).map { _ in try Fixtures.imagePDF() })
        try await waitUntil(timeout: 10) {
            model.jobs.count == 8 && model.jobs.allSatisfy { model.pageCount(for: $0) != nil }
        }

        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }

        // Seven one-page files left, two at a time, at a second a page or more.
        let left = try XCTUnwrap(model.batchProgress?.etaSeconds)
        XCTAssertGreaterThanOrEqual(left, 4)
        model.cancel()
        await ocr.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        XCTAssertEqual(model.batchProgress?.etaSeconds, left)
    }

    /// Reads `atOnce` straight away, as a file with its own text is, and `slow` once `slowGate`
    /// opens, and holds the rest. By name, since reads do not start in list order.
    private struct ReadByName: OCRing {
        let base: StubOCREngine
        let atOnce: URL
        let slow: URL
        let slowGate = Gate()
        let gate = Gate()

        func recognise(_ input: URL, options: OCROptions,
                       progress: @escaping (Double) -> Void) async throws -> RecognisedDocument {
            if input == slow {
                await slowGate.wait()
            } else if input != atOnce {
                await gate.wait()
                try Task.checkCancellation()
            }
            return base.document
        }

        func append(_ recognised: RecognisedDocument, to target: URL, output: URL) throws {
            try base.append(recognised, to: target, output: output)
        }
    }

    /// The time left in a text-only run once `finished` files are done. The two `scans` take both
    /// reading slots, `waiting` then line up behind them in order, and the first scan takes a second.
    private func timeLeft(scans: [URL], waiting: [URL], text: URL,
                          until finished: Int) async throws -> Int {
        let ocr = ReadByName(base: StubOCREngine(document: recognition()), atOnce: text, slow: scans[0])
        let env = try HeavyEnv(ocrEngine: ocr)
        let model = env.model
        model.ocrOn = true
        model.compressOn = false
        model.add(scans)
        try await waitUntil(timeout: 10) { model.jobs.allSatisfy { model.pageCount(for: $0) != nil } }
        model.compress()
        try await waitUntil(timeout: 15) {
            model.jobs.allSatisfy { model.legLabel(for: $0.id)?.hasPrefix("Reading") == true }
        }
        for url in waiting {
            model.add([url])
            let id = try XCTUnwrap(model.jobs.last).id
            try await waitUntil(timeout: 10) {
                model.legLabel(for: id) == "Waiting to read"
                    && model.jobs.allSatisfy { model.pageCount(for: $0) != nil }
            }
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await ocr.slowGate.open()
        try await waitUntil(timeout: 15) { model.runFinishedCount == finished }
        let left = try XCTUnwrap(model.batchProgress?.etaSeconds)
        model.cancel()
        await ocr.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        return left
    }

    func testALongTextFileWaitingBehindAScanAddsNoReadingTime() async throws {
        let text = try Fixtures.bornDigitalPDF(pages: 200, lines: 1)
        // The scan that is read is the big file, so the bar moves far enough to give a time.
        let scans = [try Fixtures.imagePDF(), try Fixtures.blankPDF()]

        let left = try await timeLeft(scans: scans, waiting: [try Fixtures.blankPDF(), text],
                                      text: text, until: 1)

        // Two one-page scans are left, two at a time, at about a second a page.
        XCTAssertLessThan(left, 20)
    }

    func testAQuickTextFileDoesNotHurryTheScansStillToBeRead() async throws {
        let text = try Fixtures.bornDigitalPDF(pages: 200, lines: 1)
        let scans = [try Fixtures.blankPDF(), try Fixtures.blankPDF(pages: 30)]

        let left = try await timeLeft(scans: scans, waiting: [text], text: text, until: 2)

        // Thirty pages left, at a second a page or more.
        XCTAssertGreaterThanOrEqual(left, 10)
    }

    func testCancelHoldsTheBarAndTheTimeLeftWhereTheyWere() async throws {
        let files = try (0..<2).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 == files[1] }
        engine.heldProgress = 0.6
        let model = try heldModel(engine)
        model.add(files)
        try await waitUntil(timeout: 10) { model.jobs.count == 2 }
        model.compress()
        try await waitUntil(timeout: 15) {
            model.runFinishedCount == 1 && (model.batchProgress?.fraction ?? 0) > 0.7
        }
        let before = try XCTUnwrap(model.batchProgress)

        model.cancel()
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertEqual(model.batchProgress?.fraction, before.fraction)
        XCTAssertEqual(model.batchProgress?.etaSeconds, before.etaSeconds)
    }
}

/// An engine that holds the files `holds` names until `gate` opens, after reporting
/// `heldProgress` on them half a second in. Delivers 100 bytes; `failure` makes every call throw.
final class HeldEngine: Compressing, @unchecked Sendable {
    let gate = Gate()
    private let holds: @Sendable (URL) -> Bool
    var heldProgress: Double?
    var failure: Error?

    init(holds: @escaping @Sendable (URL) -> Bool = { _ in false }) {
        self.holds = holds
    }

    func compress(_ input: URL, preset: CompressPreset, to output: URL,
                  alternateOutput: URL?, rebuildScan: Bool?,
                  mrcReport: ((MRCDocumentReport) -> Void)?,
                  progress: @escaping (Double) -> Void) async throws -> RowOutcome {
        if let failure { throw failure }
        if holds(input) {
            if let heldProgress {
                try await Task.sleep(nanoseconds: 500_000_000)
                progress(heldProgress)
            }
            await gate.wait()
            try Task.checkCancellation()
        }
        try Data(repeating: 0x48, count: 100).write(to: output)
        return .compressed(before: 9_000, after: 100)
    }
}

/// A view model on `engine`, saving into its own temporary folder.
@MainActor
func heldModel(_ engine: HeldEngine, history: HistoryStore? = nil) throws -> QueueViewModel {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("held-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = QueueViewModel(engine: engine,
                               store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache")),
                               history: history ?? HistoryStore(directory: root))
    model.outputFolder = root
    return model
}
