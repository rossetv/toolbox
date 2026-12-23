// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI
import XCTest
@testable import Toolbox

/// What the strips above and below the list promise, count and say aloud, and the mark a stopped
/// run is remembered by.
@MainActor
final class HeaderFooterTests: XCTestCase {

    func testTheFooterSaysWhatIsNowKeptAndHowManyWereWaiting() {
        func words(_ kept: EngineVariant, _ alsoWaiting: Int) -> [String?] {
            let words = QueueFooterView.noticeWords(ScanNotice(kept: kept, alsoWaiting: alsoWaiting))
            return [words.title, words.also]
        }
        XCTAssertEqual(words(.mrc, 0), ["Colour scans now keep sharp text, without asking", nil])
        XCTAssertEqual(words(.plain, 1), ["Colour scans now keep real paper, without asking",
                                          "Also used for the 1 that was waiting."])
        XCTAssertEqual(words(.mrc, 3).last, "Also used for the 3 that were waiting.")
    }

    // MARK: the footer

    func testASkippedFileIsLeftOutOfTheEstimate() async throws {
        // Both limits only end a run that would never finish: estimates still going from earlier
        // tests are waited for first.
        let env = try HeavyEnv(timeBudget: 60)
        try await env.addRow()
        let skipped = try await env.addRow(try Fixtures.imagePDF())
        try await waitUntil(timeout: 60) { env.model.jobs.allSatisfy { $0.estimate != nil } }
        env.model.setSkipped(true, for: skipped)

        let title = QueueFooterView.words(model: env.model).title

        let kept = try XCTUnwrap(QueueByteFormat.size(of: env.model.jobs[0]))
        XCTAssertTrue(title.hasPrefix("\(QueueByteFormat.string(kept)) \u{2192} about"), title)
    }

    func testAnEstimateThatNeverArrivesIsNotWaitedFor() async throws {
        // No time at all to measure in, so the analysis ends with nothing.
        let env = try HeavyEnv(timeBudget: 0)
        let id = try await env.addRow()
        try await waitUntil(timeout: 15) {
            env.model.jobs.first.flatMap { env.model.analysis(for: $0) }?.isFinal == true
        }
        XCTAssertNil(env.model.jobs[0].estimate)

        XCTAssertFalse(QueueFooterView.isMeasuring([id], model: env.model))
    }

    func testAMissingPartOfTheAppIsSaidInsteadOfAnEstimate() {
        let words = QueueFooterView.words(readyList(), loadError: "Ghostscript is missing", verbsOn: true)

        XCTAssertTrue(words.title.contains("missing"), words.title)
        XCTAssertTrue(words.detail.contains("Download"), words.detail)
    }

    func testWithBothVerbsOffTheFooterSaysWhatToChoose() {
        let words = QueueFooterView.words(readyList(), loadError: nil, verbsOn: false)

        XCTAssertEqual(words.detail, "Choose Compress or OCR to start.")
    }

    func testTheEstimateStaysWhileAnAddedFileIsStillBeingMeasured() {
        let first = UUID(), second = UUID()
        let held = QueueFooterView.Estimate(line: "1 MB \u{2192} about 500 KB", ids: [first])
        let now = QueueFooterView.Estimate(line: "3 MB total", ids: [first, second])

        XCTAssertEqual(QueueFooterView.estimateLine(now, waiting: true, held: held), held.line)
        XCTAssertEqual(QueueFooterView.estimateLine(now, waiting: false, held: held), now.line)
    }

    func testAnEstimateForFilesSinceRemovedIsNotKept() {
        let held = QueueFooterView.Estimate(line: "1 MB \u{2192} about 500 KB", ids: [UUID()])
        let now = QueueFooterView.Estimate(line: "3 MB total", ids: [UUID()])

        XCTAssertEqual(QueueFooterView.estimateLine(now, waiting: true, held: held), now.line)
    }

    // MARK: folders

    func testFoldersWithTheSameNameAreToldApart() {
        let folders = [folder("/a/Contracts", files: 2), folder("/b/Contracts", files: 1),
                       folder("/b/Scans", files: 1)]

        XCTAssertEqual(QueueFooterView.folderTitles(folders),
                       ["a \u{203A} Contracts (2 files)", "b \u{203A} Contracts (1 file)", "Scans (1 file)"])
    }

    func testShowInFinderSelectsOnlyFilesStillThereAndElseOpensTheFolder() {
        let two = folder("/a/Contracts", files: 2)

        let some = QueueFooterView.reveal(two) { $0 == two.files[1] }
        let none = QueueFooterView.reveal(two) { _ in false }

        XCTAssertEqual(some.select, [two.files[1]])
        XCTAssertNil(some.open)
        XCTAssertEqual(none.select, [])
        XCTAssertEqual(none.open, two.url)
    }

    // MARK: the header

    func testTheWorkingTitleCountsTheFilesInTheRunNotTheList() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        try await env.addRow(try Fixtures.imagePDF())
        env.model.compress()

        XCTAssertEqual(QueueHeaderView.workingTitle(model: env.model), "Working on 1 file")

        try await waitUntil(timeout: 5) { !env.model.isRunning }
    }

    func testALongWaitReadsInMinutes() {
        XCTAssertFalse(QueueHeaderView.workingStatus(fraction: 0.4, etaSeconds: 25, isStopping: true)
            .contains("left"), "no time is promised once stopping")
        let status = QueueHeaderView.workingStatus(fraction: 0.4, etaSeconds: 200)

        XCTAssertEqual(status, "40% \u{00B7} about 3 min left")
    }

    func testTheSpokenResultHasNoArrowAndSaysWhereTheFilesAre() {
        var file = SettledList.File(id: UUID(), standing: .done,
                                    source: URL(fileURLWithPath: "/files/Lease.pdf"), originalBytes: 2_000_000)
        file.delivered = URL(fileURLWithPath: "/files/Lease-compressed.pdf")
        file.deliveredBytes = 1_000_000
        file.compressed = true

        let spoken = QueueHeaderView.spoken(SettledList(files: [file]))

        XCTAssertTrue(spoken.hasPrefix("1 MB lighter. 2 MB to 1 MB"), spoken)
        XCTAssertTrue(spoken.contains("Saved as Lease-compressed.pdf"), spoken)
    }

    func testOnlyTheEndOfARunIsAnnounced() {
        XCTAssertTrue(QueueHeaderView.announces(from: .working, to: .finished))
        XCTAssertTrue(QueueHeaderView.announces(from: .working, to: .ready))
        XCTAssertFalse(QueueHeaderView.announces(from: .finished, to: .problems))
        XCTAssertFalse(QueueHeaderView.announces(from: .working, to: .empty))
    }

    func testAWaitingScanIsAskedAboutInTheSameBreathAsTheResult() {
        let spoken = QueueHeaderView.spoken(readyList(), waitingScans: 1)

        XCTAssertTrue(spoken.hasSuffix(". \(CompareSides.bannerTitle(1))"), spoken)
        XCTAssertFalse(QueueHeaderView.spoken(readyList()).contains("two ways"))
    }

    /// An icon's own name is not what a control is for.
    func testTheHeaderControlsAreNamedForWhatTheyDo() async throws {
        let env = try HeavyEnv()
        try await env.addRow()
        ViewProbe.listen(true)
        let window = offScreenWindow(QueueHeaderView(
            model: env.model, state: .ready, onAdd: {}, onClear: {}, onChooseFolder: {}, onRecentBatches: {},
            onAbout: {}, onCancel: {}, qualityPresented: .constant(false), ocrPresented: .constant(false)))
        defer { ViewProbe.close(window) }
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let names = ViewProbe.elements(window).flatMap {
            [ViewProbe.text($0, "accessibilityLabel"), ViewProbe.text($0, "accessibilityTitle")]
        }

        let tree = ViewProbe.dump(window)
        XCTAssertTrue(names.contains { $0.hasPrefix("Save destination") }, tree)
        // The folder's own name, which the menu shows.
        XCTAssertTrue(names.contains { $0.hasPrefix("out") }, tree)
        XCTAssertTrue(names.contains("Add files"), tree)
        XCTAssertFalse(names.contains { $0.localizedCaseInsensitiveContains("arrow") || $0.contains("+") }, tree)
    }

    func testACutFolderNameIsStillSpokenInFull() async throws {
        let env = try HeavyEnv()
        try await env.addRow()
        let folder = "Household paperwork and receipts to keep for the accountant, second half"
        env.model.outputFolder = URL(fileURLWithPath: "/nowhere/\(folder)", isDirectory: true)
        XCTAssertNotEqual(QueueHeaderView.shortFolderName(folder), folder)
        ViewProbe.listen(true)
        let window = offScreenWindow(QueueHeaderView(
            model: env.model, state: .ready, onAdd: {}, onClear: {}, onChooseFolder: {}, onRecentBatches: {},
            onAbout: {}, onCancel: {}, qualityPresented: .constant(false), ocrPresented: .constant(false)))
        defer { ViewProbe.close(window) }
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let tree = ViewProbe.dump(window)

        XCTAssertTrue(tree.contains(folder), tree)
    }

    /// A card may wrap its line of facts, but only between them.
    func testARecentBatchsFactsAreNeverBrokenInTwo() {
        XCTAssertEqual(BatchCard.unbroken("11:25 \u{00B7} one was password-locked, 2 failed"),
                       "11:25\u{00A0}\u{00B7} one\u{00A0}was\u{00A0}password\u{2011}locked, 2\u{00A0}failed")
    }

    // MARK: About

    func testReturnClosesAbout() async throws {
        var isClosed = false
        let window = offScreenWindow(AboutView(onClose: { isClosed = true }))
        defer { ViewProbe.close(window) }
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(try ViewProbe.pressReturn(in: window))
        try await waitUntil(timeout: 2) { isClosed }
    }

    // MARK: history

    func testAStoppedRunGetsNoGreenTickAndSaysItStopped() {
        let stopped = batch(cancelled: true)

        XCTAssertEqual(EmptyStateView.icon(for: stopped), .unchanged)
        XCTAssertEqual(EmptyStateView.icon(for: batch(cancelled: false)), .finished)
        XCTAssertTrue(EmptyStateView.subtitle(for: stopped).contains("stopped"))
        XCTAssertTrue(RecentBatchesSheet.subtitle(for: stopped).contains("stopped"))
    }

    func testAFewBytesAreNotCalledASaving() {
        let entry = HistoryBatch(folderName: "Contracts", folderURL: URL(fileURLWithPath: "/files/Contracts"),
                                 fileCount: 1, presetTitle: "Balanced", compressOn: true, ocrOn: false,
                                 savedBytes: 2, searchableCount: 0, partial: false, problem: false,
                                 cancelled: false)

        XCTAssertFalse(EmptyStateView.subtitle(for: entry).contains("smaller"))
    }

    func testAStoppedRunSaysItStoppedOnlyOnce() {
        let stopped = batch(cancelled: true, note: "cancelled, 2 not started")

        for subtitle in [EmptyStateView.subtitle(for: stopped), RecentBatchesSheet.subtitle(for: stopped)] {
            XCTAssertTrue(subtitle.contains("stopped"), subtitle)
            XCTAssertFalse(subtitle.contains("cancelled"), subtitle)
            XCTAssertTrue(subtitle.contains("2 not started"), subtitle)
        }
    }

    func testTheHistoryStripKeepsTheSavingBesideAProblem() {
        let subtitle = EmptyStateView.subtitle(for: batch(cancelled: false, note: "one was password-locked"))

        XCTAssertTrue(subtitle.contains("21.2 MB smaller"), subtitle)
        XCTAssertTrue(subtitle.contains("one was password-locked"), subtitle)
    }

    // MARK: fixtures

    private func readyList() -> SettledList {
        SettledList(files: [SettledList.File(id: UUID(), standing: .ready,
                                             source: URL(fileURLWithPath: "/files/a.pdf"),
                                             originalBytes: 2_000_000, claim: .about(1_000_000))])
    }

    private func folder(_ path: String, files: Int) -> SettledList.DeliveredFolder {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return SettledList.DeliveredFolder(url: url, files: (0..<files).map { url.appendingPathComponent("\($0).pdf") })
    }

    private func batch(cancelled: Bool, note: String? = nil) -> HistoryBatch {
        HistoryBatch(folderName: "Contracts", folderURL: URL(fileURLWithPath: "/files/Contracts"),
                     fileCount: 3, presetTitle: "Balanced", compressOn: true, ocrOn: false,
                     savedBytes: 21_200_000, searchableCount: 0, successCount: 2, failureNote: note,
                     partial: false, problem: note != nil, cancelled: cancelled)
    }
}

/// A view as VoiceOver and the keyboard find it, with no window in front.
@MainActor
enum ViewProbe {
    /// SwiftUI builds no tree until something says it is listening.
    static func listen(_ isListening: Bool) {
        for attribute in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            NSApp.accessibilitySetValue(isListening, forAttribute: NSAccessibility.Attribute(rawValue: attribute))
        }
    }

    static func elements(_ window: NSWindow) -> [NSObject] {
        func walk(_ element: NSObject, _ depth: Int) -> [NSObject] {
            let selector = NSSelectorFromString("accessibilityChildren")
            guard depth < 30, element.responds(to: selector),
                  let children = element.perform(selector)?.takeUnretainedValue() as? [NSObject]
            else { return [element] }
            return [element] + children.flatMap { walk($0, depth + 1) }
        }
        return window.contentView.map { walk($0, 0) } ?? []
    }

    static func text(_ element: NSObject, _ name: String) -> String {
        let selector = NSSelectorFromString(name)
        guard element.responds(to: selector), let value = element.perform(selector)?.takeUnretainedValue()
        else { return "" }
        return "\(value)"
    }

    static func dump(_ window: NSWindow) -> String {
        elements(window).map { element in
            ["accessibilityRole", "accessibilityLabel", "accessibilityTitle", "accessibilityValue",
             "accessibilityValueDescription"].map { text(element, $0) }.joined(separator: "|")
        }.joined(separator: "\n")
    }

    /// Whether anything in the window took the key.
    static func pressReturn(in window: NSWindow) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        return window.performKeyEquivalent(with: event)
    }

    /// Takes the view out first, so that it hears that it has gone.
    static func close(_ window: NSWindow) {
        window.contentView = nil
        window.close()
        listen(false)
    }
}
