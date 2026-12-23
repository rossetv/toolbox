// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI
import XCTest
@testable import Toolbox

/// What the comparison screen says about two versions of a file, and what it offers.
@MainActor
final class CompareSidesTests: XCTestCase {

    private typealias Situation = CompareSides.Situation

    private func fact(_ key: VersionCardKey, _ variant: EngineVariant, _ name: String, bytes: Int = 250,
                      quality: String? = nil, state: VersionFact.State = .held,
                      isOutdated: Bool = false) -> VersionFact {
        let version = FileVersion(url: URL(fileURLWithPath: "/nowhere.pdf"), bytes: bytes,
                                  preset: .balanced, variant: variant)
        return VersionFact(key: key, version: version, name: name, quality: quality, state: state,
                           isFromAnotherOriginal: isOutdated)
    }

    /// A scan with real paper in use and sharp text beside it.
    private func scan(isAsking: Bool, sharp: VersionFact.State = .held) -> Situation {
        Situation(isAsking: isAsking, facts: [
            fact(.shipped, .plain, "Real paper", bytes: 400, quality: "Balanced"),
            fact(.runnerUp, .mrc, "Sharp text", bytes: 250, quality: "Balanced", state: sharp),
            fact(.originalReference, .original, "Original", bytes: 1_000),
        ], originalBytes: 1_000)
    }

    private func sides(_ situation: Situation) throws -> CompareSides {
        try XCTUnwrap(CompareSides(situation))
    }

    func testAFirstQuestionPutsSharpTextLeftWhicheverIsInUse() throws {
        let sides = try sides(scan(isAsking: true))

        XCTAssertEqual([sides.left.key, sides.right.key], [.runnerUp, .shipped])
        XCTAssertEqual([sides.left.buttonTitle, sides.right.buttonTitle],
                       ["Keep sharp text", "Keep real paper"])
        XCTAssertEqual([sides.left.change, sides.right.change], ["75% smaller", "60% smaller"])
        XCTAssertEqual(sides.lineLabel, "Line between Sharp text and Real paper")
        XCTAssertTrue(sides.choices.isEmpty)
    }

    func testAVersionMadeFromAnOlderOriginalSaysSoWhateverItIs() throws {
        for variant in [EngineVariant.mrc, .plain, .original] {
            let situation = Situation(isAsking: false, facts: [
                fact(.shipped, .mrc, "Sharp text", isOutdated: true),
                fact(.runnerUp, variant, "Other", isOutdated: true),
            ], originalBytes: 1_000)

            let sides = try sides(situation)

            for side in [sides.left, sides.right] {
                XCTAssertTrue(side.detail.contains("Made from the original before it changed."),
                              "\(variant): \(side.detail)")
            }
        }
    }

    func testAnOriginalEditedSinceIsDescribedAsItIsNow() throws {
        var situation = Situation(isAsking: false, facts: [
            fact(.shipped, .plain, "Balanced", bytes: 400, isOutdated: true),
            fact(.originalReference, .original, "Original", bytes: 1_000_000, isOutdated: true),
        ], originalBytes: 1_000_000)
        situation.originalBytesNow = 3_000_000

        let original = try sides(situation).right

        XCTAssertEqual(original.size, QueueByteFormat.string(3_000_000))
        XCTAssertEqual(original.detail,
                       "The file as it is now. It was changed after this version was made.")
    }

    func testAFileThatDidNotShrinkNeverClaimsASaving() {
        XCTAssertEqual(CompareSides.change(from: 1_000, to: 1_120), "12% bigger")
        XCTAssertEqual(CompareSides.change(from: 1_000, to: 998), "same size")
        XCTAssertEqual(CompareSides.change(from: 1_000, to: 1_002), "same size")
    }

    func testALaterChangeSetsTheVersionInUseAgainstThePickedOne() throws {
        var situation = scan(isAsking: false)

        let first = try sides(situation)
        XCTAssertEqual([first.left.key, first.right.key], [.shipped, .runnerUp])
        XCTAssertNil(first.left.buttonTitle)
        XCTAssertEqual(first.left.detail, "In use now.")
        XCTAssertEqual(first.right.buttonTitle, "Use this one")
        XCTAssertEqual(first.choices.map(\.title), ["Sharp text · Balanced", "Original"])

        situation.compareWith = .originalReference
        let picked = try sides(situation)
        XCTAssertEqual(picked.right.key, .originalReference)
        XCTAssertEqual(picked.right.change, "full size")
        XCTAssertEqual(picked.choices.map(\.isSelected), [false, true])
    }

    func testTwoVersionsOfOneNameAreToldApart() throws {
        let situation = Situation(isAsking: false, facts: [
            fact(.shipped, .mrc, "Sharp text", quality: "Smallest"),
            fact(.runnerUp, .mrc, "Sharp text", bytes: 300_000, quality: "Balanced"),
            fact(.previous, .mrc, "Sharp text", bytes: 400_000, quality: "Balanced"),
        ], originalBytes: 1_000_000)

        let sides = try sides(situation)

        XCTAssertEqual(sides.left.tag, "Sharp text · Smallest")
        XCTAssertEqual(sides.right.tag, "Sharp text · Balanced")
        XCTAssertEqual(Set(sides.choices.map(\.title)).count, 2)
    }

    func testAFileThatIsNotAScanIsNeverCalledRealPaper() throws {
        let situation = Situation(isAsking: false, facts: [
            fact(.shipped, .plain, "Smallest"),
            fact(.originalReference, .original, "Original"),
        ], originalBytes: 1_000)

        let sides = try sides(situation)

        XCTAssertEqual(sides.left.heading, "Smallest")
        XCTAssertEqual(sides.right.detail, "The file as you gave it to Toolbox.")
    }

    func testAVersionThatCannotComeBackSaysWhyAndIsNotOffered() throws {
        let reasons: [(VersionFact.State, String)] = [
            (.lost(remakeAt: .smallestSize),
             "No longer kept. Set the quality to \(CompressPreset.smallestSize.title) to make it again."),
            (.lost(remakeAt: nil), "No longer kept."),
            (.originalGone, "The original was moved or deleted."),
            (.originalChanged, "The original has changed, so this version can't be made again."),
        ]
        for (state, reason) in reasons {
            for isAsking in [true, false] {
                var situation = scan(isAsking: isAsking, sharp: state)
                situation.compareWith = .runnerUp
                let sides = try sides(situation)
                let sharp = isAsking ? sides.left : sides.right
                XCTAssertEqual(sharp.detail, reason)
                XCTAssertFalse(sharp.isButtonEnabled, reason)
                XCTAssertNotNil(sharp.pageProblem, reason)
            }
        }
    }

    func testARunHoldsBackALaterChangeButNotAFirstAnswer() throws {
        var later = scan(isAsking: false)
        later.isRunning = true
        let change = try sides(later)
        XCTAssertFalse(change.right.isButtonEnabled)
        XCTAssertEqual(change.right.detail, "You can switch when this run finishes.")

        var question = scan(isAsking: true)
        question.isRunning = true
        question.isSwitching = true
        let ask = try sides(question)
        XCTAssertTrue(ask.left.isButtonEnabled)
        XCTAssertTrue(ask.right.isButtonEnabled)
    }

    func testAMissingSecondVersionIsMadeAgainOnlyWhenNothingElseIsGoingOn() throws {
        var question = scan(isAsking: true, sharp: .remake)
        XCTAssertTrue(try sides(question).left.isButtonEnabled)
        XCTAssertEqual(try sides(question).left.detail, "Has to be made again.")

        question.isRunning = true
        let ask = try sides(question)
        XCTAssertFalse(ask.left.isButtonEnabled, "a run holds the engine")
        XCTAssertTrue(ask.right.isButtonEnabled, "keeping what is in use needs no work")
    }

    func testAVersionBeingMadeAgainShowsItsProgressAndStaysOnShow() throws {
        var situation = scan(isAsking: false, sharp: .remake)
        situation.compareWith = .originalReference
        situation.isSwitching = true
        situation.remaking = 0.4

        let sides = try sides(situation)

        XCTAssertEqual(sides.right.key, .runnerUp)
        XCTAssertEqual(sides.right.progress, 0.4)
        XCTAssertNil(sides.left.progress)
        XCTAssertFalse(sides.right.isButtonEnabled)
        XCTAssertEqual(sides.right.detail, "Making it again…")
    }

    func testNothingIsOfferedForAMovedFileOrDuringAnUpdate() throws {
        for isAsking in [true, false] {
            var moved = scan(isAsking: isAsking)
            moved.isFinishedFileThere = false
            var updating = scan(isAsking: isAsking)
            updating.isUpdating = true
            for situation in [moved, updating] {
                let sides = try sides(situation)
                XCTAssertFalse(sides.left.isButtonEnabled)
                XCTAssertFalse(sides.right.isButtonEnabled)
            }
        }
    }

    func testAnotherHoldOnTheFileStopsALaterChange() throws {
        var situation = scan(isAsking: false)
        situation.isSwitching = true

        let sides = try sides(situation)

        XCTAssertFalse(sides.right.isButtonEnabled)
        XCTAssertEqual(sides.right.detail, "This file is switching version.")
    }

    func testSearchingIsMentionedOnlyWhenTheTwoDiffer() throws {
        var situation = scan(isAsking: true)
        situation.searchable = [.shipped: true, .runnerUp: true]
        XCTAssertFalse(try sides(situation).left.detail.contains("search"))

        situation.searchable = [.shipped: false, .runnerUp: true]
        let sides = try sides(situation)
        XCTAssertTrue(sides.left.detail.hasSuffix("You can search its text."))
        XCTAssertTrue(sides.right.detail.hasSuffix("You can’t search its text."))
    }

    // MARK: the screen

    func testTheLineIsASliderThatSaysWhereItIs() async throws {
        final class Held { var geometry = CompareGeometry() }
        let held = Held()
        let gone = CompareViewer.Source(url: URL(fileURLWithPath: "/nowhere.pdf"), stamp: nil,
                                        problem: "Gone.", tag: "A")
        ViewProbe.listen(true)
        let window = offScreenWindow(CompareViewer(
            left: gone, right: gone, page: 0, lineLabel: "Line between A and B",
            geometry: Binding(get: { held.geometry }, set: { held.geometry = $0 }),
            pageCount: .constant(1), stage: .constant(CompareViewer.Stage())))
        defer { ViewProbe.close(window) }
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let tree = ViewProbe.dump(window)
        let line = try XCTUnwrap(ViewProbe.elements(window).first {
            ViewProbe.text($0, "accessibilityRole") == "AXSlider"
        }, tree)
        XCTAssertTrue(tree.contains("Line between A and B"), tree)
        XCTAssertTrue(tree.contains("50 per cent"), tree)
        _ = line.perform(NSSelectorFromString("accessibilityPerformIncrement"))
        try await waitUntil(timeout: 2) { held.geometry.line > 50 }
    }

    func testTheNextScansNameIsNotCutOffByTheMoveOfFocus() {
        let words = CompareView.nextScanAnnouncement("Lease.pdf")

        XCTAssertEqual(String(words.characters), "Next scan: Lease.pdf")
        XCTAssertEqual(words.accessibilitySpeechAnnouncementPriority, .high)
    }

    func testReturnIsDoneWhenChangingAVersionAndAnswersNoQuestion() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        var closed = 0
        func pressReturn() async throws -> Bool {
            let window = offScreenWindow(CompareView(model: env.model, jobID: job.id, onClose: { closed += 1 }))
            defer { ViewProbe.close(window) }
            try await Task.sleep(nanoseconds: 300_000_000)
            return try ViewProbe.pressReturn(in: window)
        }

        let tookItWhileAsking = try await pressReturn()
        XCTAssertFalse(tookItWhileAsking)
        XCTAssertTrue(env.model.isScanUnanswered(job.id))

        await env.model.resolveConsent(job.id, keeping: .mrc)
        let tookItAfter = try await pressReturn()

        XCTAssertTrue(tookItAfter)
        try await waitUntil(timeout: 2) { closed == 1 }
    }

    func testTheWordsAroundThePageCountWhatIsLeft() {
        XCTAssertEqual(CompareSides.status(more: 0, progress: nil), "")
        XCTAssertEqual(CompareSides.status(more: 2, progress: 0.42),
                       "· 2 more after this · still working, 42%")
        XCTAssertEqual(CompareSides.bannerTitle(1), "One scan came out two ways")
        XCTAssertEqual(CompareSides.bannerTitle(3), "3 scans came out two ways")
    }
}
