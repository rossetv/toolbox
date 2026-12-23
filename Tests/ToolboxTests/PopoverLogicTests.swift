// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI
import XCTest
@testable import Toolbox

/// The pure logic behind the popovers/sheets (Track P-B): every named function here is what a
/// SwiftUI body reads from, so asserting the function is asserting the screen without driving a
/// live view hierarchy — the same split `QueueViewModel` uses for its own static helpers
/// (`readingPageLabel`, `compressLegLabel`, `smoothedETA`).
@MainActor
final class PopoverLogicTests: XCTestCase {

    // MARK: QualityPopover

    func testQualityPopoverBatchTotalSumsPerPresetEstimates() {
        let rows = [
            QualityPopover.RowInput(overridePreset: nil, estimates: [
                .smallestSize: SizeEstimate(predictedBytes: 100, isFallback: false),
                .balanced: SizeEstimate(predictedBytes: 200, isFallback: false),
                .maximumQuality: SizeEstimate(predictedBytes: 400, isFallback: false),
            ]),
            QualityPopover.RowInput(overridePreset: nil, estimates: [
                .smallestSize: SizeEstimate(predictedBytes: 50, isFallback: false),
                .balanced: SizeEstimate(predictedBytes: 90, isFallback: false),
                .maximumQuality: SizeEstimate(predictedBytes: 180, isFallback: false),
            ]),
        ]
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .smallestSize), 150)
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .balanced), 290)
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .maximumQuality), 580)
    }

    /// The totals are of the same files at every quality.
    func testQualityPopoverCountsAFinishedFileAtItsOwnSizeWhereItWouldNotRunAgain() {
        let estimate = [CompressPreset.smallestSize: SizeEstimate(predictedBytes: 100, isFallback: false)]
        let rows = [
            QualityPopover.RowInput(overridePreset: nil, estimates: estimate,
                                    runsAt: [.smallestSize], currentBytes: 300),
            QualityPopover.RowInput(overridePreset: nil, estimates: [:], runsAt: [], currentBytes: 40),
        ]

        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .smallestSize), 140)
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .balanced), 340)
    }

    func testQualityPopoverNamesAFileWhoseOutcomeCannotBeTold() {
        let known = QualityPopover.RowInput(overridePreset: nil, estimates: [
            .maximumQuality: SizeEstimate(predictedBytes: 200_000, isFallback: false),
        ])
        let unclear = QualityPopover.RowInput(overridePreset: nil, estimates: [:], isEstimating: true,
                                              currentBytes: 50_000, unclear: [.maximumQuality])

        XCTAssertEqual(QualityPopover.totalText(rows: [known, unclear], candidate: .maximumQuality),
                       "\(QueueByteFormat.string(200_000)) + 1 not known")
        XCTAssertEqual(QualityPopover.totalText(rows: [unclear], candidate: .maximumQuality), "Not known")
    }

    /// An overridden row never moves off its own preset, whichever candidate the popover is
    /// asking about — the override always wins (spec §6.1).
    func testQualityPopoverBatchTotalRespectsRowOverrides() {
        let rows = [
            QualityPopover.RowInput(overridePreset: .maximumQuality, estimates: [
                .smallestSize: SizeEstimate(predictedBytes: 100, isFallback: false),
                .balanced: SizeEstimate(predictedBytes: 200, isFallback: false),
                .maximumQuality: SizeEstimate(predictedBytes: 400, isFallback: false),
            ]),
        ]
        // Asking about "Smallest" for the batch must not drag the overridden row along.
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .smallestSize), 400)
        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .maximumQuality), 400)
    }

    /// A sum that left out a file with no estimate would be too low for the batch.
    func testQualityPopoverShowsTheInputSizeWhenAnyEstimateIsUnknown() {
        let known = QualityPopover.RowInput(overridePreset: nil, estimates: [
            .balanced: SizeEstimate(predictedBytes: 200, isFallback: false),
        ], inputBytes: 1_000_000)
        for estimates in [nil, [:]] as [[CompressPreset: SizeEstimate]?] {
            let rows = [known, QualityPopover.RowInput(overridePreset: nil, estimates: estimates,
                                                       inputBytes: 2_000_000)]
            XCTAssertNil(QualityPopover.batchTotal(rows: rows, candidate: .balanced))
            XCTAssertEqual(QualityPopover.totalText(rows: rows, candidate: .balanced),
                           "\(QueueByteFormat.string(3_000_000)) total")
        }
    }

    func testQualityPopoverShowsADashRatherThanATotalThatLeavesAFileOut() {
        let unread = [QualityPopover.RowInput(overridePreset: nil, estimates: nil, inputBytes: 1_000_000),
                      QualityPopover.RowInput(overridePreset: nil, estimates: nil, inputBytes: nil)]
        XCTAssertEqual(QualityPopover.totalText(rows: unread, candidate: .balanced), "—")
        XCTAssertEqual(QualityPopover.totalText(rows: [], candidate: .balanced), "—")
    }

    func testQualityPopoverTotalsOnlyTheFilesStillToRun() async throws {
        let env = try HeavyEnv()
        _ = try await env.runToDone()
        func running() -> Int {
            QualityPopover.rows(for: env.model).filter { $0.runsAt.contains(env.model.preset) }.count
        }
        XCTAssertEqual(running(), 0)

        try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))

        XCTAssertEqual(running(), 1)
    }

    func testAFinishedFileWhoseOriginalHasGoneIsCountedAtTheSizeItHas() async throws {
        let env = try HeavyEnv(before: 50_000_000)
        try await env.runToDone()
        try await env.waitForEveryEstimate()
        try FileManager.default.removeItem(at: env.input)

        let rows = QualityPopover.rows(for: env.model)

        XCTAssertEqual(CompressPreset.allCases.map { QualityPopover.batchTotal(rows: rows, candidate: $0) },
                       Array(repeating: HeavyEnv.heavyBytes, count: 3))
    }

    func testAFileThatWasAlreadyAsSmallAsItCouldBeIsStillCounted() async throws {
        let env = try HeavyEnv()
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 9_000, compress: .noGain(bytes: 9_000)),
                  shippedBytes: nil, runnerUpBytes: nil)
        }
        try await env.addRow()
        env.model.compress()
        try await waitUntil(timeout: 10) { !env.model.isRunning }

        let rows = QualityPopover.rows(for: env.model)

        XCTAssertEqual(QualityPopover.batchTotal(rows: rows, candidate: .balanced), 9_000)
        XCTAssertNotEqual(QualityPopover.totalText(rows: rows, candidate: .balanced), "—")
    }

    /// Such a file never gets an estimate, so counting it would hide every total for good.
    func testQualityPopoverLeavesOutFilesThatWillNotRun() async throws {
        let env = try HeavyEnv()
        try await env.addRow()
        let skipped = try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        let locked = try await env.addRow(Fixtures.encryptedPDF())
        let damaged = try await env.addRow(Fixtures.corruptPDF())
        try await waitUntil(timeout: 30) {
            [locked, damaged].allSatisfy { env.model.inspections[$0]?.problem != nil }
        }
        env.model.setSkipped(true, for: skipped)

        XCTAssertEqual(QualityPopover.rows(for: env.model).map(\.inputBytes), [TestSupport.fileSize(env.input)])
    }

    func testEachQualityTotalsTheFilesARunAtItWouldProcessWhicheverIsChosen() async throws {
        let env = try HeavyEnv()
        _ = try await env.runToDone()
        try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        env.model.priceFinishedRows()
        try await waitUntil(timeout: 30) {
            env.model.jobs.allSatisfy { env.model.analysis(for: $0)?.isFinal == true }
        }
        func totals() -> [String] {
            let rows = QualityPopover.rows(for: env.model)
            return CompressPreset.allCases.map { QualityPopover.totalText(rows: rows, candidate: $0) }
        }
        let withBalancedChosen = totals()

        env.model.preset = .smallestSize

        XCTAssertEqual(totals(), withBalancedChosen)
        XCTAssertEqual(QualityPopover.rows(for: env.model).filter { $0.runsAt.contains(.smallestSize) }.count, 2)
    }

    /// The files' own size there would read as "this quality shrinks nothing".
    func testQualityPopoverSaysAnEstimateIsStillComing() {
        let row = QualityPopover.RowInput(
            overridePreset: nil,
            estimates: [.balanced: SizeEstimate(predictedBytes: 200_000, isFallback: false)],
            inputBytes: 1_000_000, isEstimating: true)

        XCTAssertEqual(QualityPopover.totalText(rows: [row], candidate: .balanced), QueueByteFormat.string(200_000))
        XCTAssertFalse(QualityPopover.totalText(rows: [row], candidate: .smallestSize)
            .contains(QueueByteFormat.string(1_000_000)))
    }

    func testAQualityNotPricedYetShowsNoFigureRatherThanTheFilesOwnSize() {
        let row = QualityPopover.RowInput(
            overridePreset: nil,
            estimates: [.balanced: SizeEstimate(predictedBytes: 200_000, isFallback: false)],
            inputBytes: 1_000_000)

        XCTAssertEqual(QualityPopover.totalText(rows: [row], candidate: .smallestSize), "—")
    }

    func testQualityPopoverSizesTheFileALinkPointsAt() async throws {
        let env = try HeavyEnv()
        let link = try Fixtures.uniqueURL("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: env.input)

        try await env.addRow(link)

        XCTAssertEqual(QualityPopover.rows(for: env.model).map(\.inputBytes), [TestSupport.fileSize(env.input)])
    }

    /// A total too wide for its row wraps the text beside it, and the row jumps in height when
    /// the shorter estimate replaces it.
    func testQualityPopoverKeepsItsHeightWhileEstimatesAreUnknown() {
        func height(_ row: QualityPopover.RowInput, selected: CompressPreset) -> CGFloat {
            NSHostingView(rootView: QualityPopover.presetList(rows: [row], selected: selected,
                                                              select: { _ in })).fittingSize.height
        }
        let estimate = SizeEstimate(predictedBytes: 1_000_000, isFallback: false)
        let predicted = QualityPopover.RowInput(
            overridePreset: nil,
            estimates: [.smallestSize: estimate, .balanced: estimate, .maximumQuality: estimate])
        for selected in CompressPreset.allCases {
            for bytes in [888_800_000, 88_880_000_000] {
                let unknown = QualityPopover.RowInput(overridePreset: nil, estimates: nil, inputBytes: bytes)
                XCTAssertEqual(height(unknown, selected: selected), height(predicted, selected: selected),
                               "\(selected), \(bytes) bytes")
            }
            let coming = QualityPopover.RowInput(overridePreset: nil, estimates: nil, inputBytes: 1_000_000,
                                                 isEstimating: true)
            XCTAssertEqual(height(coming, selected: selected), height(predicted, selected: selected), "\(selected)")
        }
    }

    // MARK: OCRPopover

    /// Vision's `.fast` recognition covers only the six Latin-script curated languages —
    /// Chinese, Japanese and Korean need `.accurate`. The popover must refuse Fast for exactly
    /// the same set the VM clamps, never a second, independently-maintained list.
    func testOCRPopoverDisablesFastForCJKLanguages() {
        for code in ["zh-Hans", "ja-JP", "ko-KR"] {
            XCTAssertTrue(OCRPopover.fastDisabled(languages: [code]),
                         "\(code) cannot be read at Fast")
        }
        XCTAssertTrue(OCRPopover.fastDisabled(languages: ["en-US", "ja-JP"]),
                     "one unsupported language is enough to disable Fast")
    }

    func testOCRPopoverLeavesFastEnabledForLatinScripts() {
        for code in ["en-US", "de-DE", "es-ES", "fr-FR", "it-IT", "pt-BR"] {
            XCTAssertFalse(OCRPopover.fastDisabled(languages: [code]),
                          "\(code) reads fine at Fast")
        }
        XCTAssertFalse(OCRPopover.fastDisabled(languages: []), "auto-detect never disables Fast")
    }

    // MARK: PerFileSettingsPopover — rebuild-toggle domain (spec §7, pinned)

    func testRebuildToggleHiddenOnNonScanColourRows() {
        for contentType: PDFContentType? in [.bornDigital, .mixedColour, .scanBilevel, nil] {
            for preset in CompressPreset.allCases {
                XCTAssertEqual(
                    PerFileSettingsPopover.rebuildToggleDomain(contentType: contentType, preset: preset),
                    .hidden, "\(String(describing: contentType)) at \(preset) must hide the toggle")
            }
        }
    }

    func testRebuildToggleDisabledAtMaximumQuality() {
        XCTAssertEqual(
            PerFileSettingsPopover.rebuildToggleDomain(contentType: .scanColour, preset: .maximumQuality),
            .disabledAtMaximumQuality)
    }

    func testRebuildToggleEnabledOnScanColourBelowMaximumQuality() {
        XCTAssertEqual(
            PerFileSettingsPopover.rebuildToggleDomain(contentType: .scanColour, preset: .balanced), .enabled)
        XCTAssertEqual(
            PerFileSettingsPopover.rebuildToggleDomain(contentType: .scanColour, preset: .smallestSize), .enabled)
    }

    // MARK: the quality popover's prices

    func testTheQualityPopoverPricesFinishedFilesOnlyWhileItIsOpen() async throws {
        // Samples that never finish, so a price asked for stays visibly on its way.
        let samples = StubCompressEngine(outcome: .compressed(before: 100, after: 50),
                                         shippedBytes: 50, runnerUpBytes: 0)
        let gate = Gate()
        samples.gate = gate
        addTeardownBlock { await gate.open() }
        let env = try HeavyEnv(sampleEngine: samples)
        let job = try await env.runToDone()
        XCTAssertFalse(env.model.isPricing(job.id), "precondition: nothing is priced unasked")

        let window = offScreenWindow(QualityPopover(model: env.model))
        try await waitUntil(timeout: 5) { env.model.isPricing(job.id) }
        window.contentView = nil

        try await waitUntil(timeout: 5) { !env.model.isPricing(job.id) }
    }

    private func fileVersion(_ bytes: Int, variant: EngineVariant = .plain) -> FileVersion {
        FileVersion(url: URL(fileURLWithPath: "/tmp/\(UUID().uuidString).pdf"),
                   bytes: bytes, preset: .balanced, variant: variant)
    }

    // MARK: VersionPreview

    func testAParkedVersionOpensAsAReadOnlyCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let slot = folder.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data("parked".utf8).write(to: slot)
        let version = FileVersion(url: slot, bytes: 6, preset: .balanced, variant: .mrc)
        let original = folder.appendingPathComponent("lease.pdf")

        for key in [VersionCardKey.runnerUp, .previous] {
            let opened = try await VersionPreview.url(for: key, version: version, named: "Sharp text",
                                                      of: original)
            defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }

            XCTAssertNotEqual(opened.path, slot.path)
            XCTAssertEqual(opened.lastPathComponent, "lease (Sharp text).pdf")
            XCTAssertEqual(try Data(contentsOf: opened), Data("parked".utf8))
            XCTAssertFalse(FileManager.default.isWritableFile(atPath: opened.path))
        }
    }

    func testAParkedVersionOfALockedFileStillOpens() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let slot = folder.appendingPathComponent("slot.pdf")
        try Data("parked".utf8).write(to: slot)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: slot.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: slot.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let version = FileVersion(url: slot, bytes: 6, preset: .balanced, variant: .original)

        let opened = try await VersionPreview.url(for: .previous, version: version, named: "Original",
                                                  of: slot)
        defer { try? FileManager.default.removeItem(at: opened.deletingLastPathComponent()) }

        XCTAssertFalse(FileManager.default.isLocked(opened), "a locked copy could never be removed")
    }

    func testTheDeliveredFileAndTheOriginalOpenAsTheyAre() async throws {
        for key in [VersionCardKey.shipped, .originalReference] {
            let version = fileVersion(100)
            let opened = try await VersionPreview.url(for: key, version: version, named: "Original",
                                                      of: version.url)
            XCTAssertEqual(opened, version.url)
        }
    }

    // MARK: model-level wiring

    /// Tapping the already-in-use card is inert (`useCard`'s `.shipped` arm is a documented
    /// no-op) — a model-level test, since the popover's own tap handler always calls through.
    func testUseCardOnShippedRowIsInert() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let before = env.model.versions(for: job)
        XCTAssertNotNil(before)
        await env.model.useCard(.shipped, for: job)
        XCTAssertEqual(env.model.versions(for: job), before)
    }

    // MARK: the two ways a scan came out

    func testAScanPairIsFoundWhicheverWayIsInUse() {
        let mrc = fileVersion(410_000, variant: .mrc)
        let plain = fileVersion(680_000, variant: .plain)
        for (shipped, runnerUp) in [(mrc, plain), (plain, mrc)] {
            let row = RowVersions(originalBytes: 1_870_000, lastAttemptPreset: .balanced,
                                  shipped: shipped, runnerUp: runnerUp, previous: nil)

            XCTAssertEqual(row.scanPair?.sharp.url, mrc.url)
            XCTAssertEqual(row.scanPair?.paper.url, plain.url)
            XCTAssertEqual(row.scanPair?.shipped.url, shipped.url)
        }
    }

    func testAFileWithoutBothWaysIsNotAScanPair() {
        let noRunnerUp = RowVersions(originalBytes: 1000, lastAttemptPreset: .balanced,
                                     shipped: fileVersion(400, variant: .mrc), runnerUp: nil, previous: nil)
        XCTAssertNil(noRunnerUp.scanPair)

        // The original set beside a version is no second way.
        let originalPark = RowVersions(originalBytes: 1000, lastAttemptPreset: .balanced,
                                       shipped: fileVersion(400, variant: .mrc),
                                       runnerUp: fileVersion(1000, variant: .original), previous: nil)
        XCTAssertNil(originalPark.scanPair)
    }

    // MARK: RecentBatchesSheet / EmptyStateView (F6b: successCount/failureNote)

    private func historyBatch(fileCount: Int = 3, presetTitle: String? = "Balanced",
                              compressOn: Bool = true, ocrOn: Bool = false,
                              savedBytes: Int = 21_200_000, searchableCount: Int = 0,
                              successCount: Int = 3, failureNote: String? = nil,
                              problem: Bool = false) -> HistoryBatch {
        HistoryBatch(folderName: "Contracts", folderURL: URL(fileURLWithPath: "/tmp/Contracts"),
                    fileCount: fileCount, presetTitle: presetTitle, compressOn: compressOn, ocrOn: ocrOn,
                    savedBytes: savedBytes, searchableCount: searchableCount,
                    successCount: successCount, failureNote: failureNote,
                    partial: false, problem: problem, cancelled: false)
    }

    func testRecentBatchesSubtitleComposesTimePresetAndSearchable() {
        let batch = historyBatch(fileCount: 3, searchableCount: 1)
        let subtitle = RecentBatchesSheet.subtitle(for: batch)
        XCTAssertTrue(subtitle.contains("Balanced"))
        XCTAssertTrue(subtitle.contains("one made searchable"))
    }

    func testRecentBatchesSubtitleOCROnlyReadsOCROnly() {
        let batch = historyBatch(fileCount: 12, presetTitle: nil, compressOn: false, ocrOn: true,
                                 savedBytes: 0, searchableCount: 12, successCount: 12)
        let subtitle = RecentBatchesSheet.subtitle(for: batch)
        XCTAssertTrue(subtitle.contains("OCR only"))
        XCTAssertTrue(subtitle.contains("all searchable"))
    }

    /// The handoff's screen-11 card copy ("14:22 · Smallest · one was password-locked") — the
    /// note IS the batch's own recorded failure cause, not a fabricated one.
    func testRecentBatchesSubtitleProblemReadsFailureNote() {
        let batch = historyBatch(fileCount: 5, successCount: 4, failureNote: "one was password-locked",
                                 problem: true)
        XCTAssertTrue(RecentBatchesSheet.subtitle(for: batch).contains("one was password-locked"))
    }

    /// A batch recorded before `failureNote` existed (on-disk schema predates F6b) decodes with
    /// `failureNote == nil` — the subtitle must still say SOMETHING honest, never crash or blank.
    func testRecentBatchesSubtitleProblemWithoutNoteFallsBackToGenericAttention() {
        let batch = historyBatch(failureNote: nil, problem: true)
        XCTAssertTrue(RecentBatchesSheet.subtitle(for: batch).contains("some files needed attention"))
    }

    /// Binding carry: an OCR-only/no-saving batch's trailing figure reads grey "no change",
    /// never a bare "0 MB".
    func testRecentBatchesSavedTextReadsNoChangeForZeroSavings() {
        XCTAssertEqual(RecentBatchesSheet.savedText(historyBatch(savedBytes: 0)), "no change")
        XCTAssertNotEqual(RecentBatchesSheet.savedText(historyBatch(savedBytes: 21_200_000)), "no change")
    }

    /// "4 of 5 files in Invoices" (screens 01/11): the title itself carries the success/total
    /// split — `HistoryBatch.displayTitle`, shared by both `RecentBatchesSheet.title(for:)` and
    /// `EmptyStateView`'s history-strip card.
    func testHistoryBatchDisplayTitleShowsSuccessOfTotalWhenSomeRowsDidNotDeliver() {
        let batch = historyBatch(fileCount: 5, successCount: 4)
        XCTAssertEqual(batch.displayTitle, "4 of 5 files in Contracts")
        XCTAssertEqual(RecentBatchesSheet.title(for: batch), "4 of 5 files in Contracts")
    }

    /// A clean batch (every row delivered) keeps the plain "M files in <folder>" line — no
    /// spurious "3 of 3".
    func testHistoryBatchDisplayTitleReadsPlainCountWhenEveryRowDelivered() {
        let batch = historyBatch(fileCount: 3, successCount: 3)
        XCTAssertEqual(batch.displayTitle, "3 files in Contracts")
    }

    /// The empty-state strip's own card copy (screen 01): "11:05 · one was password-locked" when
    /// the batch recorded a failure note, falling back to the generic line otherwise.
    func testEmptyStateSubtitleUsesFailureNoteWhenPresent() {
        let batch = historyBatch(failureNote: "one was password-locked", problem: true)
        XCTAssertTrue(EmptyStateView.subtitle(for: batch).contains("one was password-locked"))
    }

    func testEmptyStateSubtitleWithoutFailureNoteFallsBackToNeedsAttention() {
        let batch = historyBatch(failureNote: nil, problem: true)
        XCTAssertTrue(EmptyStateView.subtitle(for: batch).contains("needs attention"))
    }

    /// Screen 01's icon parallax is driven by the pointer's offset from the centre of the whole
    /// content area, normalised to ±1 — the handoff's own normalisation, which is what bounds the
    /// tilt to ±11°/±13° and the drift to ±7pt. A shipped build once fed this the 76pt icon frame
    /// instead of the stage, which put the input near ±5 and sheared the icon off its stack.
    func testEmptyStateParallaxNormalisesAgainstTheStageAndClamps() {
        let stage = CGSize(width: 900, height: 508)
        let centre = ParallaxAppIcon.normalise(CGPoint(x: 450, y: 254), in: stage)
        XCTAssertEqual(centre.x, 0, accuracy: 0.0001)
        XCTAssertEqual(centre.y, 0, accuracy: 0.0001)

        let corner = ParallaxAppIcon.normalise(CGPoint(x: 900, y: 0), in: stage)
        XCTAssertEqual(corner.x, 1, accuracy: 0.0001)
        XCTAssertEqual(corner.y, -1, accuracy: 0.0001)

        // `onContinuousHover` can report a location just outside the bounds; it must not push the
        // tilt past the handoff's envelope.
        let outside = ParallaxAppIcon.normalise(CGPoint(x: 4000, y: -900), in: stage)
        XCTAssertEqual(outside.x, 1, accuracy: 0.0001)
        XCTAssertEqual(outside.y, -1, accuracy: 0.0001)

        // A zero-sized stage (first layout pass) must rest, not divide by zero.
        XCTAssertEqual(ParallaxAppIcon.normalise(CGPoint(x: 10, y: 10), in: .zero), .zero)
    }

    func testRecentBatchesDayLabelTodayYesterdayAndOlder() {
        let calendar = Calendar.current
        let now = Date()
        XCTAssertEqual(RecentBatchesSheet.dayLabel(now, now: now, calendar: calendar), "TODAY")
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        XCTAssertEqual(RecentBatchesSheet.dayLabel(yesterday, now: now, calendar: calendar), "YESTERDAY")
        let lastWeek = calendar.date(byAdding: .day, value: -8, to: now)!
        let label = RecentBatchesSheet.dayLabel(lastWeek, now: now, calendar: calendar)
        XCTAssertNotEqual(label, "TODAY")
        XCTAssertNotEqual(label, "YESTERDAY")
    }
}
