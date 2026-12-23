// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import CoreText
import PDFKit
import XCTest
@testable import Toolbox

/// Blocks whoever waits on it until it is opened, whether or not their task has been cancelled.
private final class ThreadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var _waiting = 0

    var waiting: Int { condition.lock(); defer { condition.unlock() }; return _waiting }

    func wait() {
        condition.lock()
        defer { condition.unlock() }
        _waiting += 1
        while !isOpen { condition.wait() }
        _waiting -= 1
    }

    func open() {
        condition.lock()
        defer { condition.unlock() }
        isOpen = true
        condition.broadcast()
    }
}

/// An analyser stuck on a file, as PDFKit can be, until its gate is opened.
private struct StuckAnalyser: PDFAnalysing {
    let gate: ThreadGate
    func pageCount(_ url: URL) throws -> Int {
        gate.wait()
        return 1
    }
    func classify(_ url: URL) throws -> PDFContentType { .bornDigital }
}

private struct FixedAnalyser: PDFAnalysing {
    var pages = 1
    var type = PDFContentType.bornDigital
    func pageCount(_ url: URL) throws -> Int { pages }
    func classify(_ url: URL) throws -> PDFContentType { type }
}

/// Puts another file in the place of the one it has just looked at.
private struct ReplacingAnalyser: PDFAnalysing {
    let replacement: URL
    func pageCount(_ url: URL) throws -> Int { 3 }
    func classify(_ url: URL) throws -> PDFContentType {
        try Data(contentsOf: replacement).write(to: url)
        return .bornDigital
    }
}

/// An analyser whose `classify` always throws.
private struct FailingAnalyser: PDFAnalysing {
    struct Boom: Error {}
    func pageCount(_ url: URL) throws -> Int { 1 }
    func classify(_ url: URL) throws -> PDFContentType { throw Boom() }
}

/// A sample compression written by the test.
private struct ScriptedEngine: Compressing {
    let script: @Sendable (_ sample: URL, _ preset: CompressPreset) async throws -> RowOutcome
    func compress(_ input: URL, preset: CompressPreset, to output: URL,
                  alternateOutput: URL?, rebuildScan: Bool?,
                  mrcReport: ((MRCDocumentReport) -> Void)?,
                  progress: @escaping (Double) -> Void) async throws -> RowOutcome {
        try await script(input, preset)
    }

    /// Measures `preset` at half the size and never gets to the end of any other.
    static func finishingOnly(_ preset: CompressPreset) -> ScriptedEngine {
        ScriptedEngine { _, asked in
            if asked != preset { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
            return .compressed(before: 1000, after: 500)
        }
    }
}

/// Time that passes only when the test says so.
private final class ManualTimer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: (seconds: TimeInterval, fire: @Sendable () -> Void)] = [:]

    var timer: CompressEstimator.Timer {
        { [self] seconds, fire in
            let id = UUID()
            lock.withLock { pending[id] = (seconds, fire) }
            return { [self] in _ = lock.withLock { pending.removeValue(forKey: id) } }
        }
    }

    /// Fires what was waiting, at this moment, for `seconds` or less.
    func pass(_ seconds: TimeInterval) {
        let due = lock.withLock {
            let due = pending.filter { $0.value.seconds <= seconds }
            for id in due.keys { pending[id] = nil }
            return due.values.map(\.fire)
        }
        due.forEach { $0() }
    }
}

/// Follows an estimate while the test does something else.
private final class Followed: @unchecked Sendable {
    private let lock = NSLock()
    private var _latest = CompressEstimator.Analysis()
    private var _isOver = false

    var latest: CompressEstimator.Analysis { lock.withLock { _latest } }
    var isOver: Bool { lock.withLock { _isOver } }

    init(_ analyses: AsyncStream<CompressEstimator.Analysis>) {
        Task {
            for await analysis in analyses { lock.withLock { _latest = analysis } }
            lock.withLock { _isOver = true }
        }
    }
}

private extension CompressEstimator {
    func lastAnalysis(_ input: URL, mrcEligible: Bool = true, keeps: EngineVariant? = nil) async -> Analysis {
        var last = Analysis()
        for await analysis in analyse(input, mrcEligible: mrcEligible, keeps: keeps,
                                      first: .balanced) { last = analysis }
        return last
    }

    func follow(_ input: URL, first: CompressPreset = .balanced) -> Followed {
        Followed(analyse(input, mrcEligible: true, keeps: nil, first: first))
    }
}

/// Stands in for Ghostscript: hands the input back unchanged, so the engine reports no gain, but
/// not before `release` when it starts out held. Counts the runs in flight and those cancelled.
private final class HoldingRunner: GhostscriptRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _isHeld: Bool
    private var _inFlight = 0
    private var _peak = 0
    private var _cancelled = 0

    var inFlight: Int { lock.withLock { _inFlight } }
    var peak: Int { lock.withLock { _peak } }
    var cancelled: Int { lock.withLock { _cancelled } }

    init(held: Bool = false) {
        _isHeld = held
    }

    func release() { lock.withLock { _isHeld = false } }

    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        lock.withLock { _inFlight += 1; _peak = max(_peak, _inFlight) }
        defer { lock.withLock { _inFlight -= 1 } }
        do {
            repeat { try await Task.sleep(nanoseconds: 5_000_000) } while lock.withLock { _isHeld }
        } catch {
            lock.withLock { _cancelled += 1 }
            throw error
        }
        if let output = arguments.first(where: { $0.hasPrefix("-sOutputFile=") })?.dropFirst(13),
           let input = readPaths.first {
            try FileManager.default.copyItem(at: input, to: URL(fileURLWithPath: String(output)))
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

final class EstimatorTests: XCTestCase {
    /// Only bounds a failure: nothing here is expected to take anywhere near it.
    private let patience: TimeInterval = 30
    /// The estimator's own limit, which a `ManualTimer` test lets pass by hand.
    private let limit: TimeInterval = 10

    // MARK: time limits

    func testWorkThatNeverEndsIsGivenUpOnByTheRealTimer() async throws {
        let gate = ThreadGate()
        defer { gate.open() }
        let estimator = CompressEstimator(analyser: StuckAnalyser(gate: gate), timeBudget: 0.05,
                                          engine: RatioEngine())

        let stuck = estimator.follow(try Fixtures.bornDigitalPDF(pages: 1))

        try await waitUntil(timeout: patience) { stuck.isOver }
        XCTAssertNil(stuck.latest.contentType)
    }

    func testAFileThatHangsWhileItIsReadStillEndsAtTheTimeLimit() async throws {
        let gate = ThreadGate(), time = ManualTimer()
        defer { gate.open() }
        let estimator = CompressEstimator(analyser: StuckAnalyser(gate: gate), timeBudget: limit,
                                          engine: RatioEngine(), timer: time.timer)

        let stuck = estimator.follow(try Fixtures.bornDigitalPDF(pages: 1))
        try await waitUntil(timeout: patience) { gate.waiting == 1 }
        XCTAssertFalse(stuck.isOver)
        time.pass(limit)
        try await waitUntil(timeout: patience) { stuck.isOver }

        XCTAssertNil(stuck.latest.contentType)
        XCTAssertTrue(stuck.latest.estimates.isEmpty)
    }

    func testFilesThatHangWhileTheyAreReadDoNotEndEveryLaterEstimate() async throws {
        let gate = ThreadGate(), time = ManualTimer()
        defer { gate.open() }
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let stuckEstimator = CompressEstimator(analyser: StuckAnalyser(gate: gate), timeBudget: limit,
                                               engine: RatioEngine(), timer: time.timer)
        let stuck = (0..<CompressEstimator.maxConcurrentInspections).map { _ in stuckEstimator.follow(input) }
        try await waitUntil(timeout: patience) { gate.waiting == stuck.count }
        time.pass(limit)
        try await waitUntil(timeout: patience) { stuck.allSatisfy(\.isOver) }

        let healthy = CompressEstimator(analyser: FixedAnalyser(), timeBudget: limit,
                                        engine: RatioEngine(), timer: time.timer).follow(input)
        time.pass(CompressEstimator.stoppingGrace)
        try await waitUntil(timeout: patience) { healthy.isOver }

        XCTAssertEqual(healthy.latest.estimates.count, 3)
    }

    /// The engine must not run a third time beside two runs that have not stopped yet, but two that
    /// never stop must not be the end of all estimates either.
    func testASampleThatIgnoresCancellingKeepsItsSlotOnlyForAWhile() async throws {
        let gate = ThreadGate(), time = ManualTimer()
        defer { gate.open() }
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let stuckEngine = ScriptedEngine { _, _ in
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { gate.wait(); done.resume() }
            }
            return .compressed(before: 1000, after: 500)
        }
        let stuckEstimator = CompressEstimator(analyser: FixedAnalyser(), timeBudget: limit,
                                               engine: stuckEngine, timer: time.timer)
        let stuck = (0..<CompressEstimator.maxConcurrentEstimates).map { _ in stuckEstimator.follow(input) }
        try await waitUntil(timeout: patience) { gate.waiting == stuck.count }
        time.pass(limit)
        try await waitUntil(timeout: patience) { stuck.allSatisfy(\.isOver) }

        let healthy = CompressEstimator(analyser: FixedAnalyser(), timeBudget: limit,
                                        engine: RatioEngine(), timer: time.timer).follow(input)
        try await waitUntil(timeout: patience) { healthy.latest.contentType != nil }
        XCTAssertTrue(healthy.latest.estimates.isEmpty)
        time.pass(CompressEstimator.stoppingGrace)
        try await waitUntil(timeout: patience) { healthy.isOver }

        XCTAssertEqual(healthy.latest.estimates.count, 3)
    }

    /// In a big drop the files at the back wait far longer than the time limit.
    func testWaitingInLineDoesNotCountAgainstTheTimeLimit() async throws {
        let runner = HoldingRunner(held: true), time = ManualTimer()
        defer { runner.release() }
        let estimator = CompressEstimator(timeBudget: limit, engine: CompressEngine(runner: runner),
                                          timer: time.timer)
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let ahead = (0..<CompressEstimator.maxConcurrentEstimates).map { _ in estimator.follow(input) }
        try await waitUntil(timeout: patience) { runner.inFlight == ahead.count }
        let waiting = estimator.follow(input)
        try await waitUntil(timeout: patience) { waiting.latest.contentType != nil }

        time.pass(limit)
        runner.release()
        try await waitUntil(timeout: patience) { waiting.isOver }

        XCTAssertEqual(waiting.latest.estimates.count, 3)
    }

    func testNeverMoreThanTwoSamplesRunAtOnce() async throws {
        let runner = HoldingRunner(held: true)
        defer { runner.release() }
        let estimator = CompressEstimator(engine: CompressEngine(runner: runner), timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF(pages: 1)

        let files = (0..<8).map { _ in estimator.follow(input) }
        try await waitUntil(timeout: patience) {
            runner.inFlight >= 2 && files.allSatisfy { $0.latest.contentType != nil }
        }
        runner.release()
        try await waitUntil(timeout: patience) { files.allSatisfy(\.isOver) }

        XCTAssertEqual(runner.peak, 2)
    }

    func testSampleThatOverrunsIsStoppedAndLeavesNothingBehind() async throws {
        let runner = HoldingRunner(held: true), time = ManualTimer()
        defer { runner.release() }
        let estimator = CompressEstimator(timeBudget: limit, engine: CompressEngine(runner: runner),
                                          timer: time.timer)
        let before = temporaryFolders()

        let file = estimator.follow(try Fixtures.bornDigitalPDF())
        try await waitUntil(timeout: patience) { runner.inFlight == 1 }
        time.pass(limit)
        try await waitUntil(timeout: patience) { file.isOver }

        XCTAssertTrue(file.latest.estimates.isEmpty)
        XCTAssertEqual(file.latest.contentType, .bornDigital)
        try await waitUntil(timeout: patience) { runner.cancelled == 1 && runner.inFlight == 0 }
        try await waitUntil(timeout: patience) { self.temporaryFolders().subtracting(before).isEmpty }
    }

    func testCancellingTheEstimateStopsTheSample() async throws {
        let runner = HoldingRunner(held: true)
        defer { runner.release() }
        let estimator = CompressEstimator(engine: CompressEngine(runner: runner), timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF()
        let before = temporaryFolders()

        let task = Task { await estimator.lastAnalysis(input) }
        try await waitUntil(timeout: patience) { runner.inFlight == 1 }
        task.cancel()
        let analysis = await task.value

        XCTAssertTrue(analysis.estimates.isEmpty)
        try await waitUntil(timeout: patience) { runner.cancelled == 1 }
        try await waitUntil(timeout: patience) { self.temporaryFolders().subtracting(before).isEmpty }
    }

    // MARK: what is reported, and when

    func testWhatAFileIsIsReportedWhileOtherFilesAreStillBeingSampled() async throws {
        let runner = HoldingRunner(held: true)
        defer { runner.release() }
        let estimator = CompressEstimator(engine: CompressEngine(runner: runner), timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let ahead = (0..<CompressEstimator.maxConcurrentEstimates).map { _ in estimator.follow(input) }
        try await waitUntil(timeout: patience) { runner.inFlight == ahead.count }

        let waiting = estimator.follow(input)
        try await waitUntil(timeout: patience) { waiting.latest.contentType == .bornDigital }

        XCTAssertFalse(waiting.isOver)
    }

    func testTheChosenQualityComesFirstAndIsKeptWhenTimeRunsOut() async throws {
        let time = ManualTimer()
        defer { time.pass(limit) }
        let estimator = CompressEstimator(analyser: FixedAnalyser(), timeBudget: limit,
                                          engine: ScriptedEngine.finishingOnly(.maximumQuality),
                                          timer: time.timer)

        let file = estimator.follow(try Fixtures.bornDigitalPDF(pages: 1), first: .maximumQuality)
        try await waitUntil(timeout: patience) { !file.latest.estimates.isEmpty }
        time.pass(limit)
        try await waitUntil(timeout: patience) { file.isOver }

        XCTAssertEqual(Array(file.latest.estimates.keys), [.maximumQuality])
        XCTAssertEqual(file.latest.contentType, .bornDigital)
    }

    func testFailingAnalysisGivesNoEstimate() async throws {
        let estimator = CompressEstimator(analyser: FailingAnalyser(), engine: RatioEngine(),
                                          timer: ManualTimer().timer)

        let analysis = await estimator.lastAnalysis(try Fixtures.bornDigitalPDF(pages: 1))

        XCTAssertTrue(analysis.estimates.isEmpty)
    }

    func testALinkIsEstimatedByTheSizeOfTheFileItPointsTo() async throws {
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let link = input.deletingLastPathComponent().appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
        let halved = ScriptedEngine { _, _ in .compressed(before: 1000, after: 500) }
        let estimator = CompressEstimator(engine: halved, timer: ManualTimer().timer)

        let analysis = await estimator.lastAnalysis(link)

        XCTAssertEqual(analysis.estimates[.balanced]?.predictedBytes,
                       Int((Double(TestSupport.fileSize(input)) * 0.5).rounded()))
    }

    func testFileThatDoesNotShrinkIsEstimatedAtItsOwnSize() async throws {
        let estimator = CompressEstimator(engine: CompressEngine(runner: HoldingRunner()),
                                          timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF()

        let analysis = await estimator.lastAnalysis(input)

        XCTAssertEqual(analysis.estimates.values.map(\.predictedBytes),
                       Array(repeating: TestSupport.fileSize(input), count: 3))
    }

    /// The smaller of a scan's two versions is delivered, unless one kind is always kept.
    func testAScanIsPricedAtTheVersionThatWillBeDelivered() async throws {
        let estimator = CompressEstimator(analyser: FixedAnalyser(type: .scanColour),
                                          engine: Self.photographsWin, timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let size = Double(TestSupport.fileSize(input))

        let smaller = await estimator.lastAnalysis(input)
        let rebuilt = await estimator.lastAnalysis(input, keeps: .mrc)

        XCTAssertEqual(smaller.estimates[.balanced]?.predictedBytes, Int((size * 0.2).rounded()))
        XCTAssertEqual(rebuilt.estimates[.balanced]?.predictedBytes, Int((size * 0.3).rounded()))
    }

    func testAScanThatWillBeRebuiltIsSampledOnOnePage() async throws {
        let input = try smallColourScan(pages: 3)
        let sampled = Sampled()
        let estimator = CompressEstimator(engine: ScriptedEngine { sample, _ in
            sampled.add(PDFDocument(url: sample)?.pageCount ?? 0)
            return .compressed(before: 1000, after: 500)
        }, timer: ManualTimer().timer)

        _ = await estimator.lastAnalysis(input, mrcEligible: true)
        XCTAssertEqual(sampled.takeAll(), [1, 1, 1])
        _ = await estimator.lastAnalysis(input, mrcEligible: false)
        XCTAssertTrue(sampled.takeAll().allSatisfy { $0 > 1 })
    }

    /// The engine rebuilds only a scan it can carry over whole. A one-page sample is what says an
    /// estimate counts on the rebuild; three pages, or the file itself, say it does not.
    func testAScanTheEngineWillNotRebuildIsNotEstimatedAsRebuilt() async throws {
        let plain = try Fixtures.colourTextScanPDF(pages: 2)
        let attached = try Fixtures.attaching("kept", to: plain)
        let undercounted = try Fixtures.threePagePDF(from: plain, undercounted: true)
        let sampled = Sampled()
        for type in [PDFContentType.scanColour, .scanBilevel] {
            let estimator = CompressEstimator(
                analyser: FixedAnalyser(pages: 2, type: type),
                engine: ScriptedEngine { sample, _ in
                    sampled.add(PDFDocument(url: sample)?.pageCount ?? 0)
                    return .compressed(before: 1000, after: 500)
                }, timer: ManualTimer().timer)

            for (input, pages) in [(plain, 1), (attached, 2), (undercounted, 2)] {
                _ = await estimator.lastAnalysis(input)

                XCTAssertEqual(sampled.takeAll(), [pages, pages, pages],
                               "\(type), \(input.lastPathComponent)")
            }
        }
    }

    /// A sample of pages leaves the attached files out, so its ratio would promise to shrink them.
    func testALargeFileWithAttachmentsIsNotEstimatedFromItsPages() async throws {
        let estimator = CompressEstimator(analyser: FixedAnalyser(pages: 3), engine: RatioEngine(),
                                          timer: ManualTimer().timer)
        for (attached, bytes, expected) in [(Attached.toDocument, 600_000, 0), (.toPage, 600_000, 0),
                                            (.nowhere, 600_000, 3), (.toDocument, 1000, 3),
                                            (.missing, 600_000, 3)] {
            let analysis = await estimator.lastAnalysis(try pdf(attached: attached, bytes: bytes))

            XCTAssertEqual(analysis.contentType, .bornDigital)
            XCTAssertEqual(analysis.estimates.count, expected, "\(attached), \(bytes) bytes")
        }
    }

    /// The engine refuses the whole file, which a sample of its pages would not show.
    func testALargeFileWithUncountedPagesIsNotEstimated() async throws {
        // Over the size under which the whole file is run.
        let input = try Fixtures.miscountedGroupPDF(padding: 600_000)
        XCTAssertEqual(PDFDocument(url: input)?.pageCount, 5, "precondition")
        let estimator = CompressEstimator(analyser: FixedAnalyser(pages: 5), engine: RatioEngine(),
                                          timer: ManualTimer().timer)

        let analysis = await estimator.lastAnalysis(input)

        XCTAssertEqual(analysis.estimates.count, 0)
    }

    // MARK: in the queue

    @MainActor
    func testARowShowsItsChosenQualityWhileTheOthersAreStillMeasured() async throws {
        let model = try queue(engine: ScriptedEngine.finishingOnly(.balanced))
        defer { model.jobs.forEach(model.remove) }
        model.add([try Fixtures.bornDigitalPDF(pages: 1)])
        try await waitUntil(timeout: patience) { model.jobs.first?.estimate != nil }
        let job = try XCTUnwrap(model.jobs.first)
        try await waitUntil(timeout: patience) { model.inspections[job.id]?.contentType == .scanColour }

        XCTAssertEqual(model.analysis(for: job)?.isFinal, false)
        let rows = QualityPopover.rows(for: model)
        XCTAssertTrue(QualityPopover.total(rows: rows, candidate: .balanced).text.hasPrefix("about "))
        XCTAssertEqual(QualityPopover.total(rows: rows, candidate: .smallestSize).text, "Estimating…")
    }

    @MainActor
    func testAlwaysRebuildingScansPricesARowAtTheRebuiltVersion() async throws {
        let model = try queue(engine: Self.photographsWin)
        await model.setScanPreference(.sharpText)
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        model.add([input])
        try await waitUntil(timeout: patience) { model.jobs.first?.estimate != nil }

        XCTAssertEqual(model.jobs.first?.estimate?.predictedBytes,
                       Int((Double(TestSupport.fileSize(input)) * 0.3).rounded()))
    }

    @MainActor
    func testAlwaysRealPaperPricesAWaitingScanAtItsRealPaperVersion() async throws {
        let model = try queue(engine: Self.sharpTextWins)
        defer { model.jobs.forEach(model.remove) }
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let size = Double(TestSupport.fileSize(input))
        model.add([input])
        try await waitUntil(timeout: patience) {
            model.jobs.first?.estimate?.predictedBytes == Int((size * 0.2).rounded())
        }

        await model.setScanPreference(.realPaper)

        try await waitUntil(timeout: patience) {
            model.jobs.first?.estimate?.predictedBytes == Int((size * 0.3).rounded())
        }
    }

    @MainActor
    func testAnEstimateThatWasCancelledWritesNoMoreFigures() async throws {
        let gate = ThreadGate(), secondRun = DispatchSemaphore(value: 0), runs = Runs()
        defer { gate.open() }
        let model = try queue(engine: ScriptedEngine { _, _ in
            let run = runs.next()
            if run == 1 {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async { gate.wait(); done.resume() }
                }
            } else {
                if run == 2 { secondRun.signal() }
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
            }
            return .compressed(before: 1000, after: 500)
        })
        defer { model.jobs.forEach(model.remove) }
        model.add([try Fixtures.bornDigitalPDF(pages: 1)])
        try await waitUntil(timeout: patience) {
            gate.waiting == 1 && model.jobs.first.map { model.analysis(for: $0) != nil } == true
        }
        let job = try XCTUnwrap(model.jobs.first)

        // Nothing suspends from here to the override, so the first figure is on its way to the row,
        // but not yet on it, when the estimate is cancelled.
        gate.open()
        XCTAssertEqual(blockThread(until: secondRun), .success)
        model.setOverride(RowOverride(rebuildScan: false), for: job.id)
        try await waitUntil(timeout: patience) { runs.count == 3 }

        XCTAssertEqual(model.analysis(for: job)?.estimates.isEmpty, true)
    }

    /// Halves every file, at once unless it is held, and counts what it is asked.
    private final class SampleEngine: Compressing, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        private var _inFlight = 0
        private var _isHeld: Bool

        init(held: Bool = false) { _isHeld = held }

        var calls: Int { lock.withLock { _calls } }
        var inFlight: Int { lock.withLock { _inFlight } }
        func hold() { lock.withLock { _isHeld = true } }
        func release() { lock.withLock { _isHeld = false } }

        func compress(_ input: URL, preset: CompressPreset, to output: URL,
                      alternateOutput: URL?, rebuildScan: Bool?,
                      mrcReport: ((MRCDocumentReport) -> Void)?,
                      progress: @escaping (Double) -> Void) async throws -> RowOutcome {
            lock.withLock { _calls += 1; _inFlight += 1 }
            defer { lock.withLock { _inFlight -= 1 } }
            while lock.withLock({ _isHeld }) { try await Task.sleep(nanoseconds: 5_000_000) }
            return .compressed(before: 1000, after: 500)
        }
    }

    private func copies(_ count: Int) throws -> [URL] {
        let original = try Fixtures.bornDigitalPDF(pages: 1)
        return try (0..<count).map { number in
            let copy = original.deletingLastPathComponent().appendingPathComponent("copy-\(number).pdf")
            try FileManager.default.copyItem(at: original, to: copy)
            return copy
        }
    }

    private func runEngine() -> StubCompressEngine {
        StubCompressEngine(outcome: .compressed(before: 9_000, after: 1_200), shippedBytes: 1_200,
                           runnerUpBytes: 0)
    }

    @MainActor
    private func figures(_ model: QueueViewModel) -> [Int] {
        model.jobs.map { model.analysis(for: $0)?.estimates.count ?? 0 }
    }

    @MainActor
    private func isPriced(_ model: QueueViewModel) -> Bool {
        model.jobs.allSatisfy { model.analysis(for: $0)?.isFinal == true }
    }

    @MainActor
    func testNothingIsSampledWhileARunIsOnNorAfterItUntilAskedFor() async throws {
        let samples = SampleEngine(held: true), run = runEngine(), gate = Gate()
        run.gate = gate
        let model = try queue(engine: samples, run: run)
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(3))
        try await waitUntil(timeout: patience) { samples.inFlight == 2 }

        model.compress()
        try await waitUntil(timeout: patience) { samples.inFlight == 0 && run.callCount == 3 }
        let sampled = samples.calls
        model.add([try Fixtures.bornDigitalPDF(pages: 1)])
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(samples.calls, sampled, "the file added during the run was sampled")
        samples.release()
        await gate.open()

        try await waitUntil(timeout: patience) { !model.isRunning }
        XCTAssertFalse(model.jobs.contains { model.isPricing($0.id) })
        XCTAssertEqual(samples.calls, sampled)

        model.priceFinishedRows()
        try await waitUntil(timeout: patience) { [self] in figures(model) == [3, 3, 3, 3] && isPriced(model) }
    }

    @MainActor
    func testEstimatesReachTheListAFewTimesASecondHoweverManyArrive() async throws {
        let model = try queue(engine: SampleEngine())
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(30))
        var publishes = 0
        let watch = model.$jobs.dropFirst().sink { _ in publishes += 1 }
        defer { watch.cancel() }
        let start = Date()

        try await waitUntil(timeout: patience) { [self] in model.jobs.allSatisfy { $0.estimate != nil } && isPriced(model) }

        XCTAssertLessThanOrEqual(publishes, Int(Date().timeIntervalSince(start) * 10) + 2)
    }

    @MainActor
    func testFarDownTheListOnlyTheChosenQualityIsPricedUntilItChanges() async throws {
        let samples = SampleEngine()
        let model = try queue(engine: samples)
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(62))
        try await waitUntil(timeout: patience) { [self] in isPriced(model) }
        XCTAssertEqual(figures(model), Array(repeating: 3, count: 60) + [1, 1])
        XCTAssertEqual(samples.calls, 182)

        model.preset = .smallestSize

        try await waitUntil(timeout: patience) { [self] in figures(model).allSatisfy { $0 == 3 } && isPriced(model) }
    }

    @MainActor
    func testAFinishedFileFarDownTheListIsPricedAtEveryQualityOnlyOnceAskedFor() async throws {
        let samples = SampleEngine()
        let model = try queue(engine: samples, run: runEngine())
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(61))
        try await waitUntil(timeout: patience) { [self] in isPriced(model) }
        let sampled = samples.calls

        model.compress()
        try await waitUntil(timeout: patience) { !model.isRunning }
        model.preset = .smallestSize
        XCTAssertFalse(model.jobs.contains { model.isPricing($0.id) })
        XCTAssertEqual(figures(model).last, 1)

        model.priceFinishedRows()
        try await waitUntil(timeout: patience) { [self] in figures(model).allSatisfy { $0 == 3 } && isPriced(model) }
        XCTAssertEqual(samples.calls, sampled + 3, "the files priced already are not sampled again")
    }

    @MainActor
    func testAFinishedFileGivenItsOwnQualityIsNotPricedUnasked() async throws {
        let samples = SampleEngine()
        let model = try queue(engine: samples, run: runEngine())
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(61))
        try await waitUntil(timeout: patience) { [self] in isPriced(model) }
        model.compress()
        try await waitUntil(timeout: patience) { !model.isRunning }

        let last = try XCTUnwrap(model.jobs.last).id
        model.setOverride(RowOverride(preset: .smallestSize), for: last)

        XCTAssertFalse(model.isPricing(last))
    }

    @MainActor
    func testPricingOfFinishedFilesThatIsStoppedKeepsItsFiguresAndIsDoneWhenAskedAgain() async throws {
        let samples = SampleEngine()
        let model = try queue(engine: samples, run: runEngine())
        defer { model.jobs.forEach(model.remove) }
        model.add(try copies(61))
        try await waitUntil(timeout: patience) { [self] in isPriced(model) }
        model.compress()
        try await waitUntil(timeout: patience) { !model.isRunning }
        samples.hold()
        model.priceFinishedRows()
        try await waitUntil(timeout: patience) { samples.inFlight == 1 }

        model.stopPricingFinished()
        try await waitUntil(timeout: patience) { samples.inFlight == 0 }
        XCTAssertFalse(model.jobs.contains { model.isPricing($0.id) })
        XCTAssertEqual(figures(model).last, 1)

        samples.release()
        model.priceFinishedRows()
        try await waitUntil(timeout: patience) { [self] in figures(model).allSatisfy { $0 == 3 } && isPriced(model) }
    }

    /// Far down the list, so that a quality chosen just before Start still has to be priced.
    @MainActor
    private func startWhilePricingAgain(_ model: QueueViewModel, run: StubCompressEngine) async throws {
        model.add(try copies(62))
        try await waitUntil(timeout: patience) { [self] in isPriced(model) }
        model.preset = .smallestSize
        model.compress()
        try await waitUntil(timeout: patience) { run.callCount > 0 }
    }

    @MainActor
    func testAPricingStoppedByARunIsDoneAfterItIsCancelled() async throws {
        let run = runEngine(), gate = Gate()
        run.gate = gate
        let model = try queue(engine: SampleEngine(), run: run)
        defer { model.jobs.forEach(model.remove) }
        try await startWhilePricingAgain(model, run: run)

        model.cancel()
        await gate.open()

        try await waitUntil(timeout: patience) {
            !model.isRunning && model.jobs.allSatisfy { model.analysis(for: $0)?.estimates[.smallestSize] != nil }
        }
    }

    @MainActor
    func testAPricingStoppedByARunIsDoneOnceAskedForAfterIt() async throws {
        let run = runEngine()
        let model = try queue(engine: SampleEngine(), run: run)
        defer { model.jobs.forEach(model.remove) }
        try await startWhilePricingAgain(model, run: run)
        try await waitUntil(timeout: patience) { !model.isRunning }
        XCTAssertFalse(model.jobs.contains { model.isPricing($0.id) })

        model.priceFinishedRows()
        try await waitUntil(timeout: patience) { [self] in figures(model).allSatisfy { $0 == 3 } && isPriced(model) }
    }

    /// A rebuilt scan comes out smaller than one left as photographs.
    private struct RebuildSensitive: Compressing {
        func compress(_ input: URL, preset: CompressPreset, to output: URL,
                      alternateOutput: URL?, rebuildScan: Bool?,
                      mrcReport: ((MRCDocumentReport) -> Void)?,
                      progress: @escaping (Double) -> Void) async throws -> RowOutcome {
            .compressed(before: 1000, after: rebuildScan == false ? 650 : 400)
        }
    }

    @MainActor
    func testARebuildTurnedOffJustBeforeAStoppedRunIsPricedWithoutIt() async throws {
        let run = runEngine(), gate = Gate()
        run.gate = gate
        let model = try queue(engine: RebuildSensitive(), run: run, lanes: 1)
        defer { model.jobs.forEach(model.remove) }
        let files = try copies(2)
        let size = Double(TestSupport.fileSize(files[1]))
        model.add(files)
        try await waitUntil(timeout: patience) {
            model.jobs.last?.estimate?.predictedBytes == Int((size * 0.4).rounded())
        }

        model.setOverride(RowOverride(rebuildScan: false), for: try XCTUnwrap(model.jobs.last).id)
        model.compress()
        try await waitUntil(timeout: patience) { run.callCount == 1 }
        model.cancel()
        await gate.open()

        try await waitUntil(timeout: patience) {
            !model.isRunning && model.jobs.last?.estimate?.predictedBytes == Int((size * 0.65).rounded())
        }
    }

    @MainActor
    func testTurningOnAlwaysRebuildingPricesTheScansAgain() async throws {
        let model = try queue(engine: Self.photographsWin)
        defer { model.jobs.forEach(model.remove) }
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let size = Double(TestSupport.fileSize(input))
        model.add([input])
        try await waitUntil(timeout: patience) {
            model.jobs.first?.estimate?.predictedBytes == Int((size * 0.2).rounded())
        }

        await model.setScanPreference(.sharpText)

        try await waitUntil(timeout: patience) {
            model.jobs.first?.estimate?.predictedBytes == Int((size * 0.3).rounded())
        }
    }

    // MARK: against the real engine

    func testPhotosOnUnevenPagesAreEstimatedCloseToTheRealResult() async throws {
        let input = try textWithPhotos(pages: 8, photoPages: [2, 6])
        XCTAssertGreaterThan(TestSupport.fileSize(input), 500_000, "precondition: large enough to be sampled")
        let before = temporaryFolders()

        let analysis = await CompressEstimator(timer: ManualTimer().timer).lastAnalysis(input)

        for preset in [CompressPreset.balanced, .smallestSize] {
            let real = try await engineBytes(input, preset: preset)
            let predicted = try XCTUnwrap(analysis.estimates[preset]).predictedBytes
            XCTAssertEqual(Double(predicted), Double(real), accuracy: Double(real) * 0.15, "\(preset)")
        }
        try await waitUntil(timeout: patience) { self.temporaryFolders().subtracting(before).isEmpty }
    }

    /// The sample pages alone carry no bookmarks, but the whole file does, so it is never rebuilt
    /// and the estimate must not promise a rebuild's saving.
    func testBookmarkedScanIsNotPricedAsARebuild() async throws {
        let input = try Fixtures.colourTextScanPDF(pages: 1)
        let document = try XCTUnwrap(PDFDocument(url: input))
        for _ in 0..<2 {
            let copy = try XCTUnwrap(document.page(at: 0)?.copy() as? PDFPage)
            document.insert(copy, at: document.pageCount)
        }
        let root = PDFOutline()
        let child = PDFOutline()
        child.label = "Start"
        child.destination = PDFDestination(page: try XCTUnwrap(document.page(at: 0)), at: .zero)
        root.insertChild(child, at: 0)
        document.outlineRoot = root
        let bookmarked = input.deletingLastPathComponent().appendingPathComponent("bookmarked.pdf")
        XCTAssertTrue(document.write(to: bookmarked))
        XCTAssertGreaterThan(TestSupport.fileSize(bookmarked), 500_000, "precondition: large enough to be sampled")

        let analysis = await CompressEstimator(timer: ManualTimer().timer).lastAnalysis(bookmarked)
        let real = try await engineBytes(bookmarked, preset: .balanced)

        XCTAssertEqual(analysis.contentType, .scanColour)
        XCTAssertEqual(Double(try XCTUnwrap(analysis.estimates[.balanced]).predictedBytes), Double(real),
                       accuracy: Double(real) * 0.15)
    }

    func testScanThatIsRebuiltIsEstimatedAtTheRebuiltSize() async throws {
        let input = try smallColourScan(pages: 2)
        let estimator = CompressEstimator(timer: ManualTimer().timer)

        let rebuilt = await estimator.lastAnalysis(input, mrcEligible: true)
        let optedOut = await estimator.lastAnalysis(input, mrcEligible: false)
        let real = try await engineBytes(input, preset: .balanced)

        let withRebuild = try XCTUnwrap(rebuilt.estimates[.balanced]).predictedBytes
        XCTAssertEqual(Double(withRebuild), Double(real), accuracy: Double(real) * 0.05)
        XCTAssertGreaterThan(try XCTUnwrap(optedOut.estimates[.balanced]).predictedBytes, withRebuild,
                             "an opted-out row must predict the larger, Ghostscript-only result")
    }

    /// The recompress prediction (R16) can only tell whether the engine path repeats if it knows
    /// the row's classification, so a successful analysis must surface it alongside the estimates.
    func testAnalysisSurfacesTheContentTypeAlongsideTheEstimates() async throws {
        let estimator = CompressEstimator(timer: ManualTimer().timer)
        let input = try Fixtures.bornDigitalPDF()

        let analysis = await estimator.lastAnalysis(input)

        XCTAssertEqual(analysis.contentType, .bornDigital)
        XCTAssertEqual(analysis.estimates.count, CompressPreset.allCases.count)
    }

    func testMissingInputGivesNeitherContentTypeNorEstimate() async throws {
        let estimator = CompressEstimator(timer: ManualTimer().timer)
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("absent-\(UUID().uuidString).pdf")

        let analysis = await estimator.lastAnalysis(missing)

        XCTAssertNil(analysis.contentType)
        XCTAssertTrue(analysis.estimates.isEmpty)
    }

    // MARK: helpers

    /// The version left as photographs comes out smaller, and the rebuilt one is kept beside it.
    private static let photographsWin = scan(smaller: .plain, larger: .mrc)
    private static let sharpTextWins = scan(smaller: .mrc, larger: .plain)

    private static func scan(smaller: EngineVariant, larger: EngineVariant) -> ScriptedEngine {
        ScriptedEngine { _, _ in
            var outcome = RowOutcome.compressed(before: 1000, after: 200)
            outcome.shippedVariant = smaller
            outcome.runnerUp = RetainedVariant(kind: larger, bytes: 300, searchable: false)
            return outcome
        }
    }

    /// The page counts of the samples an engine was given.
    private final class Sampled: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int] = []
        func add(_ count: Int) { lock.withLock { counts.append(count) } }
        func takeAll() -> [Int] { lock.withLock { defer { counts = [] }; return counts } }
    }

    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func next() -> Int { lock.withLock { _count += 1; return _count } }
    }

    private func blockThread(until semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + patience)
    }

    @MainActor
    private func queue(engine: any Compressing, run: (any Compressing)? = nil,
                       lanes: Int = SystemInfo.performanceCoreCount) throws -> QueueViewModel {
        let folder = try Fixtures.uniqueURL("history")
        return QueueViewModel(
            engine: run,
            estimator: CompressEstimator(analyser: FixedAnalyser(type: .scanColour), engine: engine,
                                         timer: ManualTimer().timer, samples: Slots(count: 2),
                                         inspections: Slots(count: 4)),
            store: RunnerUpStore(rootOverride: folder.appendingPathComponent("cache", isDirectory: true)),
            history: HistoryStore(directory: folder),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "estimator-\(UUID().uuidString)")),
            lanes: lanes)
    }

    /// `missing` is an attachment entry that points at a file that is not there.
    private enum Attached { case toDocument, toPage, nowhere, missing }

    /// Three pages and a file of `bytes` stored in the same PDF.
    private func pdf(attached: Attached, bytes: Int) throws -> URL {
        var rng = Fixtures.RNG()
        let payload = Data((0..<bytes).map { _ in UInt8(rng.next() * 255) })
        let names = attached == .toDocument || attached == .missing
            ? "/Names << /EmbeddedFiles << /Names [ (a.bin) 7 0 R ] >> >>" : ""
        let notes = attached == .toPage ? "/Annots [ 9 0 R ]" : ""
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [ 0 0 612 792 ] /Contents 6 0 R /Resources << >>"
        return try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(names) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R 4 0 R 5 0 R ] /Count 3 >>"),
            Fixtures.rawObject(3, "\(page) >>"),
            Fixtures.rawObject(4, "\(page) \(notes) >>"),
            Fixtures.rawObject(5, "\(page) >>"),
            Fixtures.rawStream(6, body: Data("0.9 g 72 72 468 648 re f".utf8)),
            Fixtures.rawObject(7, "<< /Type /Filespec /F (a.bin) /EF << /F \(attached == .missing ? 99 : 8) 0 R >> >>"),
            Fixtures.rawStream(8, body: payload, extraKeys: "/Type /EmbeddedFile"),
            Fixtures.rawObject(9, "<< /Type /Annot /Subtype /FileAttachment /Rect [ 72 72 90 90 ] /FS 7 0 R >>"),
        ], root: 1, name: "attached.pdf")
    }

    // MARK: locked files

    /// Three pages of which two are sampled, the file being too large to run whole.
    func testAProtectedFileIsMeasuredWithoutWritingAnUnlockedSample() async throws {
        let filler = String(repeating: "x", count: 600_000)
        for password in [LockedFixtures.password, nil] {
            let input = try LockedFixtures.adding(
                [(60, "<< /Length \(filler.count) >>\nstream\n\(filler)\nendstream")],
                to: LockedFixtures.pdf(.aes(bits: 256), user: password ?? "", pages: 3, hasImage: true))
            let runner = WatchingRunner(real: try GhostscriptRunner(), password: password)

            var last = CompressEstimator.Analysis()
            for await analysis in CompressEstimator(engine: CompressEngine(runner: runner)).analyse(
                input, mrcEligible: true, keeps: nil, first: .balanced,
                password: password.map { FilePassword(text: $0) }) { last = analysis }

            let what = password == nil ? "limits only" : "locked"
            XCTAssertEqual(last.estimates.count, CompressPreset.allCases.count, what)
            XCTAssertEqual(runner.samples.map(\.pages), [2, 2, 2], what)
            XCTAssertTrue(runner.samples.allSatisfy(\.isLocked), "\(what): an unlocked file was written")
            XCTAssertFalse(runner.arguments.joined().contains(LockedFixtures.password))
            // The estimate's own folder, not a listing of the one every process shares.
            XCTAssertEqual(runner.folders.filter { FileManager.default.fileExists(atPath: $0.path) }, [], what)
        }
    }

    func testAProtectedFileReachedThroughALinkIsMeasured() async throws {
        for password in [LockedFixtures.password, nil] {
            let source = try LockedFixtures.pdf(user: password ?? "", hasImage: true)
            let link = source.deletingLastPathComponent().appendingPathComponent("link.pdf")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)

            var last = CompressEstimator.Analysis()
            for await analysis in CompressEstimator().analyse(
                link, mrcEligible: true, keeps: nil, first: .balanced,
                password: password.map { FilePassword(text: $0) }) { last = analysis }

            XCTAssertEqual(last.estimates.count, CompressPreset.allCases.count, password == nil ? "limits" : "locked")
        }
    }

    /// Three pages, too large to run whole, that only limit what may be done with them.
    func testAFileThatGetsLimitsBeforeItIsSampledIsNotMeasured() async throws {
        let filler = String(repeating: "x", count: 600_000)
        let limited = try LockedFixtures.adding(
            [(60, "<< /Length \(filler.count) >>\nstream\n\(filler)\nendstream")],
            to: LockedFixtures.pdf(user: "", pages: 3))
        let input = try Fixtures.bornDigitalPDF(pages: 3)
        let engine = ScriptedEngine { sample, _ in
            XCTFail("written without its limits: \(sample.lastPathComponent)")
            throw CompressError.encrypted
        }

        var last: CompressEstimator.Analysis?
        for await analysis in CompressEstimator(analyser: ReplacingAnalyser(replacement: limited), engine: engine)
            .analyse(input, mrcEligible: true, keeps: nil, first: .balanced) { last = analysis }

        XCTAssertEqual(last?.contentType, .bornDigital, "it was looked at first")
        XCTAssertEqual(last?.estimates.isEmpty, true)
    }

    /// Runs the real Ghostscript, noting what it is given.
    private final class WatchingRunner: GhostscriptRunning, @unchecked Sendable {
        private let real: GhostscriptRunner
        private(set) var samples: [(pages: Int, isLocked: Bool)] = []
        private(set) var arguments: [String] = []
        private(set) var folders: [URL] = []

        private let password: String?

        init(real: GhostscriptRunner, password: String?) {
            self.real = real
            self.password = password
        }

        func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            throw GhostscriptError.launchFailed("no script")
        }

        func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            self.arguments += arguments
            folders.append(writePaths[0])
            let files = try FileManager.default.contentsOfDirectory(at: writePaths[0], includingPropertiesForKeys: nil)
            let isLocked = files.allSatisfy {
                guard let file = PDFDocument(url: $0) else { return false }
                return file.isEncrypted && file.isLocked == (password != nil)
            }
            let sample = try LockedPDF(opening: readPaths[0], password: password).document
            samples.append((sample.pageCount, isLocked))
            return try await real.run(arguments: arguments, script: script, readPaths: readPaths,
                                      writePaths: writePaths, onProgress: onProgress)
        }
    }

    private func temporaryFolders() -> Set<String> {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Toolbox")
        return Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
    }

    private func engineBytes(_ input: URL, preset: CompressPreset) async throws -> Int {
        let engine = CompressEngine(runner: try GhostscriptRunner())
        let output = try Fixtures.uniqueURL("engine.pdf")
        return try await engine.compress(input, preset: preset, to: output) { _ in }.finalBytes
    }

    /// Born-digital text, with a different noisy JPEG photo on each of `photoPages`.
    private func textWithPhotos(pages: Int, photoPages: Set<Int>) throws -> URL {
        let url = try Fixtures.uniqueURL("text-with-photos.pdf")
        var media = Fixtures.letter
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for page in 0..<pages {
            context.beginPDFPage(nil)
            for line in 0..<20 {
                let text = NSAttributedString(
                    string: "Page \(page), line \(line): the quick brown fox jumps over the lazy dog.",
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 40, y: 740 - CGFloat(line) * 16)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            if photoPages.contains(page) {
                context.draw(try noisyPhoto(seed: UInt64(page)),
                             in: CGRect(x: 40, y: 40, width: 400, height: 400))
            }
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// Colour pages of text-like bars at 150 dpi, each its own: the smallest scan the engine rebuilds.
    private func smallColourScan(pages: Int) throws -> URL {
        let width = 1275, height = 1650
        var rng = Fixtures.RNG()
        let scans = try (0..<pages).map { _ -> MRCComposer.Page in
            let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            bitmap.setFillColor(CGColor(red: 0.97, green: 0.96, blue: 0.92, alpha: 1))
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
            bitmap.setFillColor(CGColor(red: 0.05, green: 0.08, blue: 0.35, alpha: 1))
            for y in stride(from: 150, to: height - 150, by: 60) {
                var x = 90.0
                while x < Double(width) - 130 {
                    let bar = 14 + rng.next() * 20
                    bitmap.fill(CGRect(x: x, y: Double(y), width: bar, height: 9))
                    x += bar + 8
                }
            }
            let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(try XCTUnwrap(bitmap.makeImage()), quality: 0.95))
            return MRCComposer.Page(content: .jpeg(jpeg), size: Fixtures.letter.size)
        }
        let url = try Fixtures.uniqueURL("small-colour-scan.pdf")
        try MRCComposer.compose(pages: scans).write(to: url)
        return url
    }

    /// A JPEG-backed image, which a PDF context embeds as the JPEG it is.
    private func noisyPhoto(seed: UInt64) throws -> CGImage {
        let side = 1400
        var rng = Fixtures.RNG(seed: seed &+ 7)
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let noise = Int(rng.next() * 60)
                let i = (y * side + x) * 4
                pixels[i] = UInt8(x * 190 / side + noise)
                pixels[i + 1] = UInt8(y * 190 / side + noise)
                pixels[i + 2] = UInt8(100 + noise)
            }
        }
        let bitmap = try XCTUnwrap(pixels.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        })
        let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(bitmap, quality: 0.9))
        let provider = try XCTUnwrap(CGDataProvider(data: jpeg.data as CFData))
        return try XCTUnwrap(CGImage(jpegDataProviderSource: provider, decode: nil,
                                     shouldInterpolate: false, intent: .defaultIntent))
    }
}
