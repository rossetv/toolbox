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

    private func row(_ claims: [CompressPreset: SizeClaim], own: CompressPreset? = nil) -> QualityPopover.RowInput {
        QualityPopover.RowInput(overridePreset: own, claims: claims)
    }

    private func totals(_ rows: [QualityPopover.RowInput]) -> [String] {
        CompressPreset.allCases.map { QualityPopover.total(rows: rows, candidate: $0).text }
    }

    func testQualityPopoverTotalsTheClaimsAtEachQuality() {
        XCTAssertEqual(totals([
            row([.smallestSize: .about(1_000_000), .balanced: .about(2_000_000), .maximumQuality: .atMost(4_000_000)]),
            row([.smallestSize: .about(500_000), .balanced: .atMost(3_000_000), .maximumQuality: .atMost(3_000_000)]),
        ]), ["about 1.5 MB", "up to about 5 MB", "up to 7 MB"])
    }

    /// The totals are of the same files at every quality.
    func testQualityPopoverCountsAFinishedFileAtItsOwnSizeWhereItWouldNotRunAgain() {
        let rows = [
            QualityPopover.RowInput(overridePreset: nil, claims: [.smallestSize: .about(1_000_000)],
                                    runsAt: [.smallestSize], currentBytes: 3_000_000),
            QualityPopover.RowInput(overridePreset: nil, claims: [:], runsAt: [], currentBytes: 400_000),
        ]

        XCTAssertEqual(totals(rows), ["about 1.4 MB", "3.4 MB", "3.4 MB"])
    }

    /// An overridden row never moves off its own preset, whichever candidate the popover is
    /// asking about — the override always wins (spec §6.1).
    func testQualityPopoverBatchTotalRespectsRowOverrides() {
        let claims: [CompressPreset: SizeClaim] = [.smallestSize: .about(1_000_000), .balanced: .about(2_000_000),
                                                   .maximumQuality: .about(4_000_000)]
        XCTAssertEqual(totals([row(claims, own: .maximumQuality)]), Array(repeating: "about 4 MB", count: 3))
    }

    func testQualityPopoverLeavesOutAFileWithNoEstimateAndNamesIt() {
        let known = row([.balanced: .about(2_000_000)])
        let total = QualityPopover.total(rows: [known, row([:])], candidate: .balanced)
        XCTAssertEqual(total.text, "about 2 MB")
        XCTAssertEqual(total.leftOut, "plus 1 not known")
        XCTAssertEqual(QualityPopover.total(rows: [row([:])], candidate: .balanced).text, "Not known")
        XCTAssertEqual(QualityPopover.total(rows: [], candidate: .balanced).text, "—")
    }

    func testQualityPopoverGivesTheUnchangedSizesAndNamesTheRest() {
        let finished = QualityPopover.RowInput(overridePreset: nil, claims: [:], runsAt: [], currentBytes: 1_000_000)
        let total = QualityPopover.total(rows: [finished, row([:])], candidate: .balanced)
        XCTAssertEqual(total.text, "1 MB")
        XCTAssertEqual(total.leftOut, "plus 1 not known")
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

        XCTAssertEqual(totals(rows), Array(repeating: QueueByteFormat.string(HeavyEnv.heavyBytes), count: 3))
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

        XCTAssertEqual(QualityPopover.total(rows: rows, candidate: .balanced).text, QueueByteFormat.string(9_000))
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

        XCTAssertEqual(env.model.jobs.count, 4)
        XCTAssertEqual(QualityPopover.rows(for: env.model).count, 1)
    }

    func testEachQualityTotalsTheFilesARunAtItWouldProcessWhicheverIsChosen() async throws {
        let env = try HeavyEnv()
        _ = try await env.runToDone()
        try await env.addRow(Fixtures.bornDigitalPDF(pages: 1))
        env.model.priceFinishedRows()
        try await waitUntil(timeout: 30) {
            env.model.jobs.allSatisfy { env.model.analysis(for: $0)?.isFinal == true }
        }
        let withBalancedChosen = totals(QualityPopover.rows(for: env.model))

        env.model.preset = .smallestSize

        XCTAssertEqual(totals(QualityPopover.rows(for: env.model)), withBalancedChosen)
        XCTAssertEqual(QualityPopover.rows(for: env.model).filter { $0.runsAt.contains(.smallestSize) }.count, 2)
    }

    func testQualityPopoverSaysAnEstimateIsStillComing() {
        let row = QualityPopover.RowInput(overridePreset: nil, claims: [.balanced: .about(200_000)], isEstimating: true)

        XCTAssertEqual(totals([row]), ["Estimating…", "about 200 KB", "Estimating…"])
    }

    /// Far down a long list only the chosen quality is priced, which is not the same as not known.
    func testAQualityNotPricedYetShowsADash() {
        var alone = row([.balanced: .about(200_000)])
        alone.isPricedAlone = true
        XCTAssertEqual(totals([alone]), ["—", "about 200 KB", "—"])
    }

    /// A link's own few bytes would make a ceiling of every estimate.
    func testQualityPopoverSizesTheFileALinkPointsAt() async throws {
        let env = try HeavyEnv()
        let link = try Fixtures.uniqueURL("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: env.input)

        try await env.addRow(link)
        try await env.waitForEveryEstimate(asking: false)

        XCTAssertEqual(QualityPopover.rows(for: env.model).first?.claims[.balanced],
                       .about(TestSupport.fileSize(env.input) / 2))
    }

    /// A total too wide for its row wraps the text beside it, and the row jumps in height when
    /// the shorter estimate replaces it.
    func testQualityPopoverKeepsItsHeightWhileEstimatesAreUnknown() {
        func height(_ rows: [QualityPopover.RowInput], selected: CompressPreset) -> CGFloat {
            NSHostingView(rootView: QualityPopover.presetList(rows: rows, selected: selected,
                                                              select: { _ in })).fittingSize.height
        }
        let short = row(Dictionary(uniqueKeysWithValues: CompressPreset.allCases.map { ($0, .exact(1_000_000)) }))
        for selected in CompressPreset.allCases {
            for bytes in [272_200_000, 88_880_000_000] {
                let figure = row(Dictionary(uniqueKeysWithValues: CompressPreset.allCases.map { ($0, .about(bytes)) }))
                let ceiling = row(Dictionary(uniqueKeysWithValues: CompressPreset.allCases.map { ($0, .atMost(1)) }))
                for rows in [[figure, ceiling], [figure, ceiling, row([:])]] {
                    XCTAssertEqual(height(rows, selected: selected), height([short], selected: selected),
                                   "\(selected), \(QualityPopover.total(rows: rows, candidate: selected).text)")
                }
            }
            let coming = QualityPopover.RowInput(overridePreset: nil, claims: [:], isEstimating: true)
            XCTAssertEqual(height([coming], selected: selected), height([short], selected: selected), "\(selected)")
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

    func testOCRLanguageCanBeSetBackToAutomatic() {
        XCTAssertEqual(OCRPopover.languageName(for: []), "Automatic")
        XCTAssertEqual(OCRPopover.languageName(for: ["de-DE"]), "German")
        XCTAssertEqual(OCRPopover.languages(named: "German"), ["de-DE"])
        XCTAssertTrue(OCRPopover.languageDisplayNames.contains("Automatic"))
        XCTAssertEqual(OCRPopover.languages(named: "Automatic"), [])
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

    func testNoTotalIsShownUntilSomethingHasBeenSaved() {
        XCTAssertNil(RecentBatchesSheet.totalSaved(0))
        XCTAssertNotNil(RecentBatchesSheet.totalSaved(21_200_000))
    }

    func testAFolderThatIsGoneIsSaidToBeMissing() throws {
        let folder = try Fixtures.uniqueURL("Contracts")
        func message() -> String? {
            EmptyStateView.missingFolderMessage(for: HistoryBatch(
                folderName: "Contracts", folderURL: folder, fileCount: 1, presetTitle: nil, compressOn: true,
                ocrOn: false, savedBytes: 0, searchableCount: 0, successCount: 1, failureNote: nil,
                partial: false, problem: false, cancelled: false))
        }
        XCTAssertEqual(message()?.contains("Contracts"), true)

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertNil(message())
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
