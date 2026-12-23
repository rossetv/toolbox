// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// What changing the quality of finished files would do, as the rows, cards, footer and button say it.
final class QualityChangeTests: XCTestCase {

    // MARK: files

    /// A file finished at Balanced, sizes in thousands of bytes.
    private func file(_ name: String, _ now: Int = 4_000, quality: CompressPreset? = .balanced,
                      smallest: Int? = nil, high: Int? = nil, seconds: Double? = 10) -> QualityChange.File {
        var claims: [CompressPreset: SizeClaim] = [:]
        claims[.smallestSize] = smallest.map { .about($0 * 1_000) }
        claims[.maximumQuality] = high.map { .about($0 * 1_000) }
        return QualityChange.File(id: UUID(), name: name, pageCount: 24, currentBytes: now * 1_000,
                                  quality: quality, claims: claims, seconds: seconds)
    }

    private func change(_ files: [QualityChange.File], _ picked: CompressPreset? = .smallestSize,
                        unticked: [QualityChange.File] = [], lanes: Int = 3,
                        updating: Bool = false) -> QualityChange {
        QualityChange(files: files, picked: picked,
                      ticked: Set(files.map(\.id)).subtracting(unticked.map(\.id)),
                      lanes: lanes, isUpdating: updating)
    }

    private func card(_ change: QualityChange, _ quality: CompressPreset = .smallestSize) -> QualityChange.Card {
        change.cards.first { $0.quality == quality }!
    }

    // MARK: before a pick

    func testNothingPickedAsksForAQualityAndOffersNoChange() {
        let files = [file("a", 4_000), file("b", 1_000)]
        let change = change(files, nil, unticked: [files[1]])
        XCTAssertEqual(change.summary, "2 files, 5 MB now")
        XCTAssertEqual(change.footer, .init(title: "5 MB now",
                                            detail: "Pick a quality to see what each file becomes."))
        XCTAssertEqual(change.buttonTitle, "Change files")
        XCTAssertEqual(change.disabledReason, change.footer.detail)
        XCTAssertEqual(change.rows.map(\.line), ["24 pages · Balanced", "24 pages · Balanced"])
        XCTAssertEqual(change.rows.map(\.newSize), [nil, nil])
    }

    func testNowIsTaggedOnTheQualitiesFilesAreAtAndAnOriginalCountsForNone() {
        var own = file("own", quality: .maximumQuality)
        own.ownQuality = .maximumQuality
        let change = change([file("a"), file("b"), own, file("original", quality: nil)], nil)
        XCTAssertEqual(change.cards.map(\.now), [nil, "2 now", "1 now"])
        XCTAssertEqual(change.rows[2].line, "24 pages · High quality, set just for this file")
        XCTAssertEqual(change.rows[3].line, "24 pages · Original")
        XCTAssertEqual(self.change([file("a"), file("b")], nil).cards.map(\.now), [nil, "Now", nil])
    }

    func testAFileSwitchedBackToItsOriginalIsMadeAgainAtAnyQuality() {
        for quality in CompressPreset.allCases {
            let change = change([file("a", quality: nil)], quality)
            XCTAssertEqual(change.rows[0].outcome, .redo)
        }
    }

    // MARK: what each file would do

    func testOnlyTickedFilesThatWouldComeOutDifferentAreChanged() {
        var tried = file("tried")
        tried.tried = [.smallestSize]
        var missing = file("missing")
        missing.isOriginalMissing = true
        var own = file("own", quality: .maximumQuality, smallest: 2_000)
        own.ownQuality = .maximumQuality
        let redo = file("redo", smallest: 2_000)
        let off = file("off", smallest: 2_000)
        let change = change([redo, own, file("same", quality: .smallestSize), tried, missing, off],
                            unticked: [off])

        XCTAssertEqual(change.changingIDs, [redo.id, own.id])
        XCTAssertEqual(change.buttonTitle, "Change 2 files")
        XCTAssertNil(change.disabledReason)
        XCTAssertEqual(change.tickSummary, "5 of 6 files ticked")
        XCTAssertEqual(change.rows.map(\.line), [
            "24 pages · about 10 seconds",
            "24 pages · about 10 seconds · replaces its own High quality",
            "Already Smallest",
            "Tried before, can't get any smaller",
            "The original was moved or deleted, so this stays as it is",
            "Not ticked, stays Balanced",
        ])
        XCTAssertEqual(change.rows.map(\.newSize), ["≈2 MB", "≈2 MB", nil, nil, nil, nil])
        XCTAssertEqual(change.footer.title, "24 MB → about 20 MB")
        XCTAssertTrue(change.footer.detail.hasPrefix("2 files change, 4 stay as they are. "))
        XCTAssertEqual(card(change).total, "about 20 MB")
        XCTAssertEqual(card(change).difference, "4 MB smaller")
    }

    func testAVersionKeptFromEarlierShowsItsExactSizeEvenWithTheOriginalGone() {
        var held = file("held", 6_800, smallest: 5_000)
        held.held = .init(quality: .smallestSize, bytes: 3_900_000)
        held.tried = [.smallestSize]
        held.isOriginalMissing = true
        let change = change([held])
        XCTAssertEqual(change.rows[0].line, "Ready at once, kept from earlier")
        XCTAssertEqual(change.rows[0].newSize, "3.9 MB")
        XCTAssertEqual(card(change).total, "3.9 MB")
        XCTAssertEqual(change.footer, .init(title: "6.8 MB → 3.9 MB",
                                            detail: "Ready at once, kept from earlier."))
    }

    func testAKeptVersionBesideARemadeFileIsNotCalledMadeAgain() {
        var held = file("held")
        held.held = .init(quality: .smallestSize, bytes: 1_000_000)
        let change = change([held, file("redo", smallest: 2_000)])
        XCTAssertTrue(change.footer.detail.hasSuffix(
            "1 is kept from earlier, 1 is made again from your original, in about 10 seconds."))
    }

    func testAFileWithNothingToSayAboutItsRemakingStillHasALine() {
        var bare = file("a", seconds: nil)
        bare.pageCount = nil
        XCTAssertEqual(change([bare]).rows[0].line, "Made again from your original")
    }

    func testAFilteredListCountsItsTicksApartFromAll() {
        let files = [file("a"), file("b"), file("c"), file("d")]
        let change = change(files, unticked: [files[0], files[3]])
        XCTAssertEqual(change.tickSummary(showing: [files[0].id, files[1].id]),
                       "1 of 2 shown ticked, 2 of 4 in all")
        XCTAssertEqual(change.tickSummary(showing: files.map(\.id)), "2 of 4 files ticked")
    }

    // MARK: the time

    func testTheTimeIsTheWorkSharedOutButNeverLessThanTheLongestFile() {
        let files = [file("a", seconds: 40), file("b", seconds: 40), file("c", seconds: 40)]
        XCTAssertTrue(change(files, lanes: 2).footer.detail
            .hasSuffix("Made again from your originals, in about 1 minute."))
        XCTAssertTrue(change(files, lanes: 8).footer.detail.hasSuffix("in about 40 seconds."))
    }

    func testAFileThatWasNeverTimedLeavesTheTimeOut() {
        let change = change([file("a"), file("b", seconds: nil)])
        XCTAssertEqual(change.rows[1].line, "24 pages")
        XCTAssertTrue(change.footer.detail.hasSuffix("Made again from your originals."))
    }

    // MARK: sizes not known

    func testAFileWithNoSizeIsLeftOutOfTheTotalAndNamed() {
        let change = change([file("a", smallest: 2_000), file("b", 1_000)])
        XCTAssertEqual(change.rows[1].newSize, "Not known")
        XCTAssertEqual(card(change).total, "about 2 MB")
        XCTAssertEqual(card(change).difference, "plus 1 not known")
        XCTAssertEqual(change.footer.title, "4 MB → about 2 MB, plus 1 not known")
        XCTAssertNil(change.disabledReason)
    }

    func testAFileThatMayNotShrinkIsCountedAtTheMostItCanBe() {
        var ceiling = file("ceiling", 1_000)
        ceiling.claims = [.maximumQuality: .atMost(5_000_000)]
        ceiling.ownQuality = .smallestSize

        let change = change([file("grows", high: 6_000), ceiling], .maximumQuality)

        XCTAssertEqual(change.rows[1].newSize, "≤5 MB")
        XCTAssertEqual(change.rows[1].line,
                       "24 pages · about 10 seconds · replaces its own Smallest · may stay as it is")
        XCTAssertEqual(card(change, .maximumQuality).total, "up to about 11 MB")
        XCTAssertEqual(card(change, .maximumQuality).difference, "may be larger")
        XCTAssertEqual(change.footer.title, "5 MB → up to about 11 MB")
        XCTAssertTrue(change.footer.detail.hasSuffix(" 1 may stay as it is."), change.footer.detail)

        let alone = self.change([ceiling], .maximumQuality)
        XCTAssertEqual(alone.footer.title, "1 MB → up to 5 MB", "with no rough figure in it, a hard limit")
    }

    func testACeilingUnderTheSizeNowIsNoLargerThanNow() {
        var ceiling = file("a", 4_000, quality: nil)
        ceiling.claims = [.maximumQuality: .atMost(4_000_000)]
        XCTAssertEqual(card(change([ceiling], .maximumQuality), .maximumQuality).difference, "no larger than now")
    }

    func testOnlyAHardLimitUnderTheSizeNowSaysNoLargerThanNow() {
        var ceiling = file("a", 4_000)
        ceiling.claims = [.maximumQuality: .atMost(4_000_000)]
        let rough = change([ceiling, file("b", 4_000, high: 1_000)], .maximumQuality)
        XCTAssertEqual(card(rough, .maximumQuality).difference, "may be smaller")

        ceiling.claims = [.maximumQuality: .atMost(4_010_000)]
        XCTAssertEqual(card(change([ceiling], .maximumQuality), .maximumQuality).difference, "may be larger")
    }

    func testWhereTextIsAddedATotalNotUnderTheSizeNowIsNotCalledSmaller() {
        var ceiling = file("a", 4_000)
        ceiling.claims = [.maximumQuality: .atMostBeforeText(4_000_000)]
        XCTAssertEqual(card(change([ceiling], .maximumQuality), .maximumQuality).difference, "may be larger")
    }

    /// Every kind of file at once, 40 of each.
    func testTwoHundredAndFortyMixedFilesAreTheSameOnBothSides() {
        let kinds: [(Int) -> QualityChange.File] = [
            { self.file("figure \($0)", 1_000, high: 2_000) },
            { index in
                var file = self.file("ceiling \(index)", 1_000)
                file.claims = [.maximumQuality: .atMost(3_000_000)]
                return file
            },
            { index in
                var file = self.file("kept \(index)", 1_000)
                file.held = .init(quality: .maximumQuality, bytes: 1_500_000)
                return file
            },
            { self.file("already \($0)", 1_000, quality: .maximumQuality) },
            { index in
                var file = self.file("gone \(index)", 1_000)
                file.isOriginalMissing = true
                return file
            },
            { self.file("no estimate \($0)", 1_000) },
        ]
        let groups = kinds.map { make in (0..<40).map(make) }
        let files = groups.flatMap { $0 }

        // 80 + 120 + 60 + 40 + 40 MB, against 200 now without the 40 left out.
        let all = change(files, .maximumQuality)
        XCTAssertEqual(all.footer.title, "200 MB → up to about 340 MB, plus 40 not known")
        XCTAssertEqual(card(all, .maximumQuality).total, "up to about 340 MB")
        XCTAssertEqual(card(all, .maximumQuality).difference, "plus 40 not known")

        let unticked = change(files, .maximumQuality, unticked: groups[1] + groups[5])
        XCTAssertEqual(unticked.footer.title, "240 MB → about 300 MB")

        let noFigures = change(files, .maximumQuality, unticked: groups[0] + groups[5])
        XCTAssertEqual(noFigures.footer.title, "240 MB → up to 340 MB")

        let onlyKept = change(files, .maximumQuality, unticked: groups[0] + groups[1] + groups[5])
        XCTAssertEqual(onlyKept.footer.title, "240 MB → 260 MB")
    }

    func testAFilesOwnSettingThatTheChangeReplacesIsSaidOnItsRow() {
        var unapplied = file("unapplied")
        unapplied.ownQuality = .maximumQuality
        var kept = file("kept", quality: .maximumQuality)
        kept.ownQuality = .maximumQuality
        kept.held = .init(quality: .smallestSize, bytes: 1_000_000)
        var agreeing = file("agreeing")
        agreeing.ownQuality = .smallestSize

        let change = change([unapplied, kept, agreeing])

        XCTAssertEqual(change.rows.map(\.line), [
            "24 pages · about 10 seconds · replaces its own High quality",
            "Ready at once, kept from earlier · replaces its own High quality",
            "24 pages · about 10 seconds",
        ])
    }

    func testWithNoSizeKnownNoTotalIsGiven() {
        let change = change([file("a")])
        XCTAssertEqual(card(change).total, "Size not known")
        XCTAssertEqual(change.footer.title, "4 MB → size not known until it's made")
        XCTAssertNil(change.disabledReason)
    }

    func testWithOnlyTheUnchangedSizesKnownTheCardGivesThoseAndNamesTheRest() {
        let change = change([file("there", quality: .smallestSize), file("unknown")])
        XCTAssertEqual(card(change).total, "4 MB")
        XCTAssertEqual(card(change).difference, "plus 1 not known")
        XCTAssertEqual(change.footer.title, "8 MB → size not known until it's made")
    }

    func testASizeStillBeingWorkedOutSaysSoAndTheChangeCanStillBeMade() {
        var pending = file("b")
        pending.isPricing = true
        let change = change([file("a", smallest: 2_000), pending])
        XCTAssertEqual(change.rows.map(\.newSize), ["≈2 MB", "Estimating…"])
        XCTAssertEqual(card(change).total, "Estimating…")
        XCTAssertEqual(change.footer.title, "8 MB → still estimating")
        XCTAssertNil(change.disabledReason)
    }

    // MARK: cards

    func testACardSaysWhetherTheTotalIsLargerOrAboutTheSame() {
        let change = change([file("a", 4_000, quality: .smallestSize, high: 9_000)], nil)
        XCTAssertEqual(card(change, .maximumQuality).difference, "5 MB larger")
        XCTAssertEqual(card(change, .smallestSize).difference, "no change")
        let close = self.change([file("a", 4_000, smallest: 3_990)])
        XCTAssertEqual(card(close).difference, "about the same size")
    }

    // MARK: nothing to do

    func testNothingWouldChangeSaysWhyAndTheButtonIsOff() {
        var tried = file("tried")
        tried.tried = [.smallestSize]
        var missing = file("missing")
        missing.isOriginalMissing = true
        let same = file("same", quality: .smallestSize)
        let cases: [([QualityChange.File], String)] = [
            ([same, same], "All 2 files are already Smallest."),
            ([tried, tried], "All 2 files can't get any smaller. Smallest was tried before."),
            ([missing, missing],
             "The originals have moved or been deleted. Your finished files are safe."),
            ([same, tried], "Each file says why in the list."),
        ]
        for (files, why) in cases {
            // The same facts twice need two ids.
            let files = files.map { file in
                var copy = self.file(file.name, quality: file.quality)
                copy.tried = file.tried
                copy.isOriginalMissing = file.isOriginalMissing
                return copy
            }
            let change = change(files)
            XCTAssertEqual(change.footer, .init(title: "Nothing would change", detail: why))
            XCTAssertEqual(change.disabledReason, why)
            XCTAssertEqual(change.buttonTitle, "Change files")
        }
    }

    func testTheReasonNamesOnlyTheTickedFiles() {
        let files = [file("a", quality: .smallestSize), file("b", quality: .smallestSize), file("c")]
        XCTAssertEqual(change(files, unticked: [files[2]]).footer.detail,
                       "The 2 ticked files are already Smallest.")
        XCTAssertEqual(change(files, unticked: [files[1], files[2]]).footer.detail,
                       "The ticked file is already Smallest.")
    }

    func testNoTicksAsksForSome() {
        let files = [file("a"), file("b")]
        let change = change(files, unticked: files)
        XCTAssertEqual(change.footer, .init(title: "No files ticked",
                                            detail: "Tick the files you want in Smallest."))
        XCTAssertEqual(change.disabledReason, change.footer.detail)
    }

    func testOneFileIsSpokenOfAsTheFileAndHasNoTicks() {
        let only = file("a", quality: .smallestSize)
        XCTAssertNil(change([only]).tickSummary)
        XCTAssertEqual(change([only]).summary, "1 file, 4 MB now")
        XCTAssertEqual(change([only]).buttonTitle, "Change file")
        XCTAssertEqual(change([only]).footer.detail, "This file is already Smallest.")
        XCTAssertEqual(change([only], nil).footer.detail,
                       "Pick a quality to see what the file becomes.")
        XCTAssertEqual(change([file("b")]).buttonTitle, "Change 1 file")
    }

    func testWhileToolboxUpdatesItselfTheChangeWaits() {
        let change = change([file("a", smallest: 2_000)], updating: true)
        XCTAssertEqual(change.buttonTitle, "Change 1 file")
        XCTAssertEqual(change.footer.title, "4 MB → about 2 MB")
        XCTAssertEqual(change.disabledReason,
                       "Toolbox is updating itself. You can change files once that's finished.")
    }
}
