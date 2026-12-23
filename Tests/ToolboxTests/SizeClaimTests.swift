// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class SizeClaimTests: XCTestCase {

    func testAnEstimateIsAFigureOnlyWellUnderTheOriginalAndOtherwiseTheOriginalsSize() {
        for (original, addsText) in [(1, false), (7, true), (21_417, false), (21_417, true), (5_000_000_000, false)] {
            let sizes = [0, 1, 50, 84, 85, 86, 99, 100, 101, 300].map { original * $0 / 100 }
            for estimate in sizes {
                for scaled in sizes {
                    let what = "estimate \(estimate), scaled \(scaled), original \(original)"
                    let claim = SizeClaim(estimate: estimate, scaled: scaled, original: original, addsText: addsText)
                    switch claim {
                    case .about(let bytes):
                        XCTAssertEqual(bytes, scaled, what)
                        XCTAssertLessThan(Double(max(estimate, scaled)), Double(original) * 0.85, what)
                    case .atMost(let bytes), .atMostBeforeText(let bytes):
                        XCTAssertEqual(bytes, original, what)
                        XCTAssertEqual(claim == .atMost(original), !addsText, what)
                        XCTAssertGreaterThanOrEqual(Double(max(estimate, scaled)), Double(original) * 0.85, what)
                    case .exact: XCTFail("nothing is made yet: \(what)")
                    }
                }
            }
        }
    }

    func testEveryClaimIsSpokenInWords() {
        let claims: [SizeClaim] = [.exact(2_000_000), .about(2_000_000), .atMost(2_000_000), .atMostBeforeText(2_000_000)]
        XCTAssertEqual(claims.map { QueueRowsView.spokenSize($0.text) },
                       ["2 megabytes", "about 2 megabytes", "at most 2 megabytes", "about 2 megabytes"])
        var total = SizeTotal()
        total.add(.about(400_000))
        total.add(.atMost(600_000))
        XCTAssertEqual(QueueRowsView.spokenSize(total.text), "up to about 1 megabyte")
    }
}

/// What the model claims of its files, as the change screen, the popover and the list say it.
@MainActor
final class SizeClaimOnScreenTests: XCTestCase {
    private let added = RecognisedDocument(pageText: [0: []], geometry: [:], pagesRecognised: 1,
                                           pagesSkipped: 0, pageCount: 1)

    private func env(_ sample: RowOutcome = .noGain(bytes: 1_000), ocr: StubOCREngine? = nil) throws -> HeavyEnv {
        let env = try HeavyEnv(contentType: .bornDigital,
                               sampleEngine: StubCompressEngine(outcome: sample, shippedBytes: 0, runnerUpBytes: 0),
                               ocrEngine: ocr,
                               defaults: try XCTUnwrap(UserDefaults(suiteName: "claims-\(UUID().uuidString)")))
        env.model.ocrOn = ocr != nil
        return env
    }

    private func change(_ model: QueueViewModel, to quality: CompressPreset = .maximumQuality) -> QualityChange {
        model.qualityChange(of: model.qualityFiles(), to: quality, ticked: Set(model.jobs.map(\.id)))
    }

    private func popover(_ model: QueueViewModel, _ quality: CompressPreset = .maximumQuality) -> String {
        QualityPopover.total(rows: QualityPopover.rows(for: model), candidate: quality).text
    }

    private func waitingRow(_ model: QueueViewModel) throws -> QueueRowsView.RowDescriptor.Trailing {
        QueueRowsView.describe(job: try XCTUnwrap(model.jobs.first), model: model, state: .ready).trailing
    }

    private func grow(_ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x20, count: 3_000_000))
    }

    /// The text goes on top of whatever was made, which may be nearly the original already.
    func testWithTextToAddNoLimitIsClaimedAnywhere() async throws {
        let env = try env(ocr: StubOCREngine(document: added)), model = env.model
        let original = QueueByteFormat.string(TestSupport.fileSize(env.input))
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)
        XCTAssertEqual(popover(model), "up to about \(original)")
        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: original, target: "≈\(original)"))
        let row = QueueRowsView.describe(job: model.jobs[0], model: model, state: .ready)
        XCTAssertTrue(row.meta.hasSuffix(" · may stay as it is, or grow with its text"), row.meta)
        XCTAssertEqual(model.settled.place, "up to about \(original)")

        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }
        try await env.waitForEveryEstimate()

        let change = change(model)
        XCTAssertEqual(change.rows[0].newSize, "≈\(original)")
        XCTAssertTrue(change.rows[0].line.hasSuffix("may stay as it is, or grow with its text"), change.rows[0].line)
        XCTAssertTrue(change.footer.title.hasSuffix("up to about \(original)"), change.footer.title)
        XCTAssertEqual(popover(model), "up to about \(original)")
    }

    func testAFileGivenTextButNotMadeSmallerCountsAtTheSizeItCameOutAt() async throws {
        let ocr = StubOCREngine(document: added)
        ocr.growthBytes = 2_000_000
        let env = try env(ocr: ocr), model = env.model
        let original = TestSupport.fileSize(env.input)
        env.stub.script = { _, _ in .init(outcome: .noGain(bytes: original), shippedBytes: nil, runnerUpBytes: nil) }
        try await env.addRow()
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }

        let delivered = QueueByteFormat.string(original + 2_000_000)
        XCTAssertEqual(change(model).rows[0].currentSize, delivered)
        XCTAssertEqual(popover(model, model.preset), delivered)
    }

    func testAFileAlreadyAboveItsOriginalsSizeIsNeverHeldToLess() async throws {
        let ocr = StubOCREngine(document: added)
        ocr.growthBytes = 2_000_000
        let env = try env(ocr: ocr), model = env.model
        let original = TestSupport.fileSize(env.input)
        env.stub.script = { _, _ in .init(outcome: .noGain(bytes: original), shippedBytes: nil, runnerUpBytes: nil) }
        try await env.addRow()
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }
        model.ocrOn = false
        try await env.waitForEveryEstimate()

        let delivered = QueueByteFormat.string(original + 2_000_000)
        let change = change(model)
        XCTAssertEqual(change.rows[0].newSize, "≤\(delivered)")
        XCTAssertEqual(change.footer.title, "\(delivered) → up to \(delivered)")
        XCTAssertEqual(popover(model), "up to \(delivered)")
    }

    func testAnOriginalEditedSinceClaimsNothingUntilItIsEstimatedAfresh() async throws {
        let env = try env(), model = env.model
        try await env.runToDone()
        try await env.waitForEveryEstimate()
        XCTAssertEqual(change(model).rows[0].newSize, "≤\(QueueByteFormat.string(TestSupport.fileSize(env.input)))")

        try grow(env.input)
        XCTAssertEqual(change(model).rows[0].newSize, "Not known")
        XCTAssertEqual(popover(model), "Not known")

        model.priceFinishedRows()
        XCTAssertEqual(change(model).rows[0].newSize, "Estimating…")
        try await waitUntil(timeout: 5) { !model.isPricing(model.jobs[0].id) }
        XCTAssertEqual(change(model).rows[0].newSize, "≤\(QueueByteFormat.string(TestSupport.fileSize(env.input)))")
    }

    /// Drawing never looks at the disk, which a slow volume would stall.
    func testAWaitingFileEditedSinceIsEstimatedAfreshWhenTheAppComesForward() async throws {
        let env = try env(), model = env.model
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)
        try await waitUntil(timeout: 5) { model.analysis(for: model.jobs[0])?.isFinal == true }

        // Added up, not read again: a URL holds on to the size it first gave until the run loop turns.
        let original = TestSupport.fileSize(env.input)
        let before = QueueByteFormat.string(original), now = QueueByteFormat.string(original + 3_000_000)
        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: before, target: "≤\(before)"))
        try grow(env.input)
        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: before, target: "≤\(before)"))

        model.lookForReturnedFiles()
        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: now, target: "—"))
        try await waitUntil(timeout: 5) { model.analysis(for: model.jobs[0])?.isFinal == true }
        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: now, target: "≤\(now)"))
        XCTAssertEqual(model.settled.place, "\(now) total")
    }

    func testAFinishedFilesEditIsFoundWhenTheAppComesForward() async throws {
        let env = try env(), model = env.model
        try await env.runToDone()
        try await env.waitForEveryEstimate()

        try grow(env.input)
        model.lookForReturnedFiles()

        XCTAssertNil(model.forecast(for: model.jobs[0], at: .maximumQuality))
    }

    func testAnEditIsFoundWhenARunStarts() async throws {
        let env = try env(), model = env.model
        try await env.runToDone()
        try await env.waitForEveryEstimate()
        try await env.addRow(try Fixtures.imagePDF())

        try grow(env.input)
        model.compress()

        XCTAssertNil(model.forecast(for: model.jobs[0], at: .maximumQuality))
        try await waitUntil(timeout: 10) { !model.isRunning }
    }

    func testAFirstRunThatMayGainNothingSaysTheSameInTheRowAndThePopover() async throws {
        let env = try env(), model = env.model
        let original = QueueByteFormat.string(TestSupport.fileSize(env.input))
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)

        XCTAssertEqual(try waitingRow(model), .sizeColumn(current: original, target: "≤\(original)"))
        XCTAssertEqual(PerFileSettingsPopover.estimateText(for: model.jobs[0], model: model), "≤\(original)")
        XCTAssertEqual(popover(model), "up to \(original)")
        XCTAssertEqual(model.settled.place, "\(original) total")
    }

    /// Two files, the second added once the first is priced, so that `samples` can be set for it alone.
    private func pricedFile() async throws -> (env: HeavyEnv, samples: StubCompressEngine) {
        let samples = StubCompressEngine(outcome: .noGain(bytes: 1_000), shippedBytes: 0, runnerUpBytes: 0)
        let env = try HeavyEnv(contentType: .bornDigital, sampleEngine: samples,
                               defaults: try XCTUnwrap(UserDefaults(suiteName: "claims-\(UUID().uuidString)")))
        env.model.ocrOn = false
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)
        return (env, samples)
    }

    private func addSecondFile(_ env: HeavyEnv) async throws {
        try await env.addRow(try Fixtures.imagePDF())
        try await waitUntil(timeout: 5) { env.model.analysis(for: env.model.jobs[1])?.isFinal == true }
    }

    func testAFileWithNoEstimateIsNamedBesideTheTotalOfTheRest() async throws {
        let (env, samples) = try await pricedFile(), model = env.model
        let first = QueueByteFormat.string(TestSupport.fileSize(env.input))
        samples.throwOnCall = samples.callCount + 1
        try await addSecondFile(env)

        XCTAssertEqual(model.settled.place, "\(first) → up to \(first), plus 1 not known")
    }

    /// Its chosen quality is measured before the sample of the next one fails.
    func testAQualityWithNoEstimateForOneFileNamesIt() async throws {
        let (env, samples) = try await pricedFile(), model = env.model
        samples.throwOnCall = samples.callCount + 2
        try await addSecondFile(env)

        let total = QualityPopover.total(rows: QualityPopover.rows(for: model), candidate: .maximumQuality)
        XCTAssertEqual(total.leftOut, "plus 1 not known")
    }

    /// It is not run, so the first run's total neither adds it in nor names it as not known.
    func testAFileWaitingForItsPasswordIsNoPartOfTheFirstRunsTotal() async throws {
        let env = try env(.compressed(before: 1_000, after: 300)), model = env.model
        try await env.addRow()
        try await env.waitForEveryEstimate(asking: false)
        let alone = model.settled.place
        XCTAssertTrue(alone.contains("\u{2192}"), "precondition: \(alone)")

        let locked = try await env.addRow(Fixtures.encryptedPDF())
        try await waitUntil(timeout: 5) {
            model.inspections[locked]?.problem == .locked && !model.isPricing(locked)
        }

        XCTAssertEqual(model.settled.place, alone)
    }

    func testAFileStillBeingEstimatedIsNotCalledNotKnown() async throws {
        let (env, samples) = try await pricedFile(), model = env.model
        let gate = Gate()
        samples.gate = gate
        let second = try Fixtures.imagePDF()
        try await env.addRow(second)

        let both = TestSupport.fileSize(env.input) + TestSupport.fileSize(second)
        XCTAssertEqual(model.settled.place, "\(QueueByteFormat.string(both)) total")
        await gate.open()
    }

    func testAVersionKeptFromEarlierCountsAtItsOwnSizeInThePopoverToo() async throws {
        let env = try env(.compressed(before: 1_000, after: 500)), model = env.model
        env.stub.script = { call, _ in
            let bytes = call == 1 ? 300_000 : 700_000
            return .init(outcome: .compressed(before: 9_000_000, after: bytes), shippedBytes: bytes, runnerUpBytes: nil)
        }
        model.preset = .balanced
        try await env.addRow()
        model.compress()
        try await waitUntil(timeout: 10) { !model.isRunning }
        await model.changeQuality(to: .maximumQuality, ids: Set(model.jobs.map(\.id)))
        try await waitUntil(timeout: 10) { !model.isRunning }

        XCTAssertEqual(change(model, to: .balanced).cards[1].total, "300 KB")
        XCTAssertEqual(popover(model, .balanced), "300 KB")
        XCTAssertEqual(popover(model, .maximumQuality), "700 KB")
    }
}
