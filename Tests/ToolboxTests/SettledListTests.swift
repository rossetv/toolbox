// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// What the window says about a list nothing is running on: each state's words, groups and next
/// step, then the facts the view model feeds it.
@MainActor
final class SettledListTests: XCTestCase {

    // MARK: rows

    /// A finished row, `before` and `after` in thousands of bytes.
    private func done(_ name: String, _ before: Int, _ after: Int, _ standing: RowStanding = .done,
                      from: String = "Contracts", to: String? = nil) -> SettledList.File {
        var file = row(name, standing, before, from: from)
        file.delivered = URL(fileURLWithPath: "/files/\(to ?? from)/\(name)-compressed.pdf")
        file.deliveredBytes = after * 1_000
        file.compressed = true
        return file
    }

    private func row(_ name: String, _ standing: RowStanding, _ kilobytes: Int = 1_000,
                     from: String = "Contracts") -> SettledList.File {
        SettledList.File(id: UUID(), standing: standing,
                         source: URL(fileURLWithPath: "/files/\(from)/\(name).pdf"),
                         originalBytes: kilobytes * 1_000)
    }

    private func blocked(_ name: String, _ problem: RowProblem?) -> SettledList.File {
        var file = row(name, .blocked)
        file.problem = problem
        return file
    }

    private func textOnly(_ name: String, to: String = "Small PDFs") -> SettledList.File {
        var file = done(name, 1_000, 1_040, to: to)
        file.delivered = URL(fileURLWithPath: "/files/\(to)/\(name)-ocr.pdf")
        file.compressed = false
        file.madeSearchable = true
        return file
    }

    private func five() -> [SettledList.File] {
        var lease = done("Lease", 18_700, 4_100)
        lease.madeSearchable = true
        return [lease, done("Plans", 12_400, 3_900), done("Quote", 9_600, 4_800),
                done("Schedule", 6_300, 2_300), done("Boiler", 1_200, 500)]
    }

    private func texts(_ list: SettledList) -> [String] { list.details.map(\.text) }
    private func titles(_ list: SettledList) -> [String?] { list.groups.map(\.title) }

    // MARK: everything fine

    func testEveryFileDoneLeadsWithTheSavingAndSaysWhereTheFilesAre() {
        let list = SettledList(files: five(), seconds: 12)

        XCTAssertEqual(list.headline, "32.6 MB lighter")
        XCTAssertEqual(texts(list), ["48.2 MB \u{2192} 15.6 MB", "1 made searchable", "took 12 seconds"])
        XCTAssertEqual(list.mark, .done)
        XCTAssertEqual(list.place, "5 new files in Contracts")
        XCTAssertEqual(list.placeDetail, "Beside the originals, with \u{201C}-compressed\u{201D} added to the name.")
        XCTAssertEqual(list.groups.map(\.kind), [.finished])
        XCTAssertEqual(titles(list), [nil], "a single group has no name")
        XCTAssertEqual(list.nextStep, .showInFinder)
        XCTAssertTrue(list.offersFinder)
        XCTAssertTrue(list.offersChangeQuality)
        XCTAssertTrue(list.offersAdd)
    }

    func testOneFileIsNamedWithItsFolder() {
        var lease = done("Lease", 18_700, 4_100)
        lease.madeSearchable = true
        let beside = SettledList(files: [lease])
        let chosen = SettledList(files: [done("Lease", 18_700, 4_100, to: "Small PDFs")])

        XCTAssertEqual(beside.headline, "14.6 MB lighter")
        XCTAssertEqual(texts(beside), ["18.7 MB \u{2192} 4.1 MB", "now searchable"])
        XCTAssertEqual(beside.place, "Saved as Lease-compressed.pdf")
        XCTAssertEqual(beside.placeDetail, "In Contracts, beside the original.")
        XCTAssertEqual(chosen.placeDetail, "In Small PDFs, the folder you chose.")
    }

    func testSeveralFoldersAreCountedAndListed() {
        let list = SettledList(files: [done("a", 2_000, 1_000, from: "House"),
                                       done("b", 2_000, 1_000, from: "Work"),
                                       done("c", 2_000, 1_000, from: "House")])

        XCTAssertEqual(list.place, "3 new files in 2 folders")
        XCTAssertEqual(list.placeDetail, "Each one is beside its original.")
        XCTAssertEqual(list.folders.map(\.url.lastPathComponent), ["House", "Work"])
        XCTAssertEqual(list.folders.map { $0.files.count }, [2, 1])
    }

    func testTextOnlyRunSaysSearchableNotSmaller() {
        let five = (1...5).map { textOnly("f\($0)") }
        let list = SettledList(files: five, seconds: 95)

        XCTAssertEqual(list.headline, "5 files are now searchable")
        XCTAssertEqual(texts(list), ["You can search, select and copy their text", "took 2 minutes"])
        XCTAssertEqual(list.place, "5 new files in Small PDFs")
        XCTAssertEqual(list.placeDetail, "The folder you chose. Your originals haven't moved.")
        XCTAssertFalse(list.offersChangeQuality, "nothing was compressed")

        let one = SettledList(files: [textOnly("Lease")])
        XCTAssertEqual(one.headline, "Your file is now searchable")
        XCTAssertEqual(texts(one), ["You can search, select and copy its text"])
    }

    func testNotesLeadTheFinishedRows() {
        var files = five()
        files[2].standing = .note
        files[3].standing = .note
        let list = SettledList(files: files, seconds: 12)

        XCTAssertEqual(list.mark, .done)
        XCTAssertEqual(texts(list).suffix(2), ["2 have a note", "took 12 seconds"])
        XCTAssertEqual(list.groups.first?.ids, [2, 3, 0, 1, 4].map { files[$0].id })
    }

    func testARedoOrSwitchThatFailedTakesAwayTheTick() {
        var files = five()
        files[1].standing = .note
        files[1].hasNote = true

        XCTAssertEqual(SettledList(files: files).mark, .note)
    }

    // MARK: nothing needed doing

    func testNothingNeededNeverClaimsASavingOrANewFile() {
        let list = SettledList(files: (1...5).map { row("f\($0)", .same) })

        XCTAssertEqual(list.headline, "Nothing needed doing")
        XCTAssertEqual(texts(list), ["All 5 files are already as small as they can be"])
        XCTAssertEqual(list.mark, .same)
        XCTAssertEqual(list.place, "No new files were made")
        XCTAssertEqual(list.placeDetail, "Nothing on your Mac has changed.")
        XCTAssertEqual(list.nextStep, .addFiles)
        XCTAssertFalse(list.offersFinder)
        XCTAssertFalse(list.offersChangeQuality)
        XCTAssertFalse(list.offersAdd, "the next step already is adding")

        let one = SettledList(files: [row("a", .same, 42)])
        XCTAssertEqual(texts(one), ["This file is already as small as it can be"])
        XCTAssertEqual(one.place, "No new file was made")
    }

    func testAFileThatWasAlreadySearchableIsNotCalledSmall() {
        var file = row("a", .same)
        file.alreadySearchable = true

        XCTAssertEqual(texts(SettledList(files: [file])), ["This file is already searchable"])
    }

    func testASavingTooSmallToMentionIsNotMentioned() {
        XCTAssertNil(SettledList.saving(before: 1_000_000, after: 999_500), "under 1 KB")
        XCTAssertNil(SettledList.saving(before: 900_000_000, after: 899_200_000), "under 0.1%")
        XCTAssertNil(SettledList.saving(before: 4_140_000, after: 4_110_000), "both read 4.1 MB")
        XCTAssertNil(SettledList.saving(before: 1_000, after: 2_000))
        XCTAssertEqual(SettledList.saving(before: 42_000, after: 41_000), 1_000)

        let list = SettledList(files: [done("a", 4_140, 4_110)])
        XCTAssertEqual(list.headline, "1 file done")
        XCTAssertEqual(texts(list), [])
    }

    func testTheSavingAgreesWithTheTwoSizesShown() {
        // 18.74 and 4.16 MB read 18.7 and 4.2, so the saving is their difference.
        XCTAssertEqual(SettledList.saving(before: 18_740_000, after: 4_160_000), 14_500_000)
    }

    // MARK: some need a look

    func testFilesThatNeedALookRiseToTheTop() {
        var files = five()
        files[1] = blocked("tax", .locked)
        files[3] = blocked("holiday", .unreadable)
        let list = SettledList(files: files)

        XCTAssertEqual(list.headline, "3 of 5 files done")
        XCTAssertEqual(list.details, [.init(text: "20.1 MB lighter"),
                                      .init(text: "2 files need a look", isStrong: true)])
        XCTAssertEqual(list.mark, .note)
        XCTAssertEqual(titles(list), ["2 need a look", "3 finished"])
        XCTAssertEqual(list.groups.first?.ids, [files[1].id, files[3].id])
        XCTAssertEqual(list.groups.map(\.offersSkipAll), [true, false])
        XCTAssertEqual(list.nextStep, .showInFinder)
    }

    func testASingleProblemHasNoSkipAll() {
        var files = five()
        files[1] = blocked("tax", .locked)
        let list = SettledList(files: files)

        XCTAssertEqual(list.details.last?.text, "1 file needs a look")
        XCTAssertEqual(titles(list), ["1 needs a look", "4 finished"])
        XCTAssertEqual(list.groups.map(\.offersSkipAll), [false, false])
    }

    func testSkippedRowsGoToTheirOwnGroupAndCountAsNotDone() {
        var files = five()
        files[1] = row("tax", .skipped)
        let list = SettledList(files: files)

        XCTAssertEqual(list.headline, "4 of 5 files done")
        XCTAssertEqual(texts(list).last, "1 skipped")
        XCTAssertEqual(list.mark, .done)
        XCTAssertEqual(titles(list), ["4 finished", "1 skipped"])
    }

    func testAllFailedGivesTheReasons() {
        let list = SettledList(files: [blocked("a", .locked), blocked("b", .locked), blocked("c", .unreadable),
                                       blocked("d", .missing), blocked("e", nil)])

        XCTAssertEqual(list.headline, "None of the 5 files could be done")
        XCTAssertEqual(texts(list), ["2 need a password", "1 moved or renamed",
                                     "1 isn't a readable PDF", "1 couldn't be done"])
        XCTAssertEqual(list.mark, .blocked)
        XCTAssertEqual(list.place, "No new files were made")
        XCTAssertEqual(list.nextStep, .addFiles)
    }

    func testSkippedFilesAreNotSaidToHaveFailed() {
        XCTAssertEqual(SettledList(files: [row("a", .skipped), row("b", .skipped)]).headline,
                       "2 files skipped")
        XCTAssertEqual(SettledList(files: [row("a", .skipped)]).headline, "1 file skipped")
    }

    func testAFileStillWaitingForItsPasswordIsNotSaidToHaveFailed() {
        let list = SettledList(files: [waiting("a"), blocked("b", .unreadable)])

        XCTAssertEqual(list.headline, "2 files need a look")
    }

    func testAFileThatMayNotBeReadIsCountedAmongTheReasons() {
        let list = SettledList(files: [blocked("a", .notAllowed), blocked("b", .unreadable)])

        XCTAssertEqual(texts(list), ["1 isn't a readable PDF", "1 can't be opened"])
    }

    func testTheOnlyFileLeavesTheNextStepToItsRowWhenTheRowHasOne() {
        let moved = SettledList(files: [blocked("old", .missing)])

        XCTAssertEqual(moved.headline, "This file couldn't be done")
        XCTAssertEqual(texts(moved), ["Your original hasn't been changed"])
        XCTAssertEqual(moved.nextStep, .rowHasIt)
        XCTAssertFalse(moved.offersAdd)
        XCTAssertEqual(SettledList(files: [blocked("a", nil)]).nextStep, .rowHasIt, "Try Again")
        XCTAssertEqual(SettledList(files: [blocked("a", .locked)]).nextStep, .addFiles)
        XCTAssertEqual(SettledList(files: [blocked("a", .unreadable)]).nextStep, .addFiles)
    }

    func testASkippedFileIsNotCountedAsOneThatCouldNotBeDone() {
        let list = SettledList(files: [row("a", .skipped), blocked("b", .missing)])

        XCTAssertEqual(list.headline, "1 file needs a look")
        XCTAssertEqual(texts(list), ["1 moved or renamed", "1 skipped"])
    }

    private func waiting(_ name: String) -> SettledList.File {
        var file = blocked(name, .locked)
        file.awaitsPassword = true
        return file
    }

    func testOnlyFilesWaitingForAPasswordOrSkippedAreStillAQueue() {
        let list = SettledList(files: [waiting("a"), row("b", .skipped)], canStart: false)

        XCTAssertEqual(list.headline, "2 files")
        XCTAssertEqual(texts(list), ["2 MB", "1 needs a password", "1 skipped"])
        XCTAssertEqual(list.place, "1 file needs a password")
        XCTAssertEqual(list.nextStep, .start(title: "Start"))
    }

    func testALockedFileLeftByARunIsStillCountedAsNotDone() {
        let list = SettledList(files: [done("a", 3_000, 1_000), waiting("b")])

        XCTAssertFalse(list.waitsForPassword)
        XCTAssertEqual(list.headline, "1 of 2 files done")
        XCTAssertEqual(texts(list).last, "1 file needs a look")
    }

    func testALostSwitchClaimsNothingAboutWhatIsOnTheMac() {
        var file = blocked("a", nil)
        file.lost = true
        let list = SettledList(files: [file])

        XCTAssertEqual(list.place, "")
        XCTAssertEqual(list.placeDetail, "")
        XCTAssertEqual(list.nextStep, .addFiles, "trying again would discard what the row points to")
    }

    func testOnlyAFileThatCouldNotBeDoneGetsTheRedMark() {
        XCTAssertEqual(SettledList(files: [row("a", .same), row("b", .skipped)]).mark, .note)
        XCTAssertEqual(SettledList(files: [row("a", .same), blocked("b", .missing)]).mark, .blocked)
        XCTAssertEqual(SettledList(files: [row("a", .same), waiting("b")]).mark, .note)
    }

    func testAFileThatGotNoNewFileAndANoteIsNotCalledNothingToDo() {
        let list = SettledList(files: [row("faint", .note)])

        XCTAssertEqual(list.headline, "Nothing new was made")
        XCTAssertEqual(list.mark, .note)

        var searchable = row("a", .same)
        searchable.alreadySearchable = true
        XCTAssertEqual(SettledList(files: [searchable, row("faint", .note)]).headline, "Nothing new was made")
        XCTAssertEqual(SettledList(files: [row("faint", .note), blocked("b", .locked)]).headline,
                       "1 file needs a look")
    }

    // MARK: stopped part way

    func testAStoppedRunSaysHowFarItGot() {
        let files = [done("a", 3_000, 1_000), done("b", 3_000, 1_000), blocked("c", .locked)]
            + (1...4).map { row("w\($0)", .notStarted) }
        let list = SettledList(files: files)

        XCTAssertEqual(list.headline, "Stopped after 3 of 7 files")
        XCTAssertEqual(texts(list), ["4 MB lighter so far", "the other 4 haven't been touched",
                                     "1 file needs a look"])
        XCTAssertEqual(list.mark, .stopped)
        XCTAssertEqual(titles(list), ["1 needs a look", "2 finished", "4 not started"])
        XCTAssertEqual(list.nextStep, .start(title: "Start the Other 4"))
        XCTAssertEqual(list.place, "2 new files in Contracts")
        XCTAssertTrue(list.offersFinder)
    }

    func testTheButtonAfterAStopCountsTheFilesStillToBeRead() {
        let list = SettledList(files: [done("a", 3_000, 1_000, .notRead), row("b", .notStarted),
                                       row("c", .notStarted)])

        XCTAssertEqual(list.nextStep, .start(title: "Start the Other 3"))
    }

    func testTheFilesStillToBeReadAreNamedBesideTheButtonThatCountsThem() {
        let stopped = SettledList(files: [done("a", 3_000, 1_000, .notRead), row("b", .notStarted)])
        let added = SettledList(files: [done("a", 3_000, 1_000, .notRead), row("b", .notStarted),
                                        row("c", .ready)])

        XCTAssertEqual(stopped.nextStep, .start(title: "Start the Other 2"))
        XCTAssertTrue(texts(stopped).contains("1 still to be read"), "\(texts(stopped))")
        XCTAssertEqual(added.nextStep, .start(title: "Start 3"))
        XCTAssertTrue(texts(added).contains("1 still to be read"), "\(texts(added))")
    }

    func testAStoppedRunWithNoSavingStartsTheSentenceProperly() {
        let list = SettledList(files: [row("a", .same), row("b", .notStarted)])

        XCTAssertEqual(texts(list), ["The other file hasn't been touched"])
    }

    func testAFileAddedAfterAStopIsStartedAndCountedWithTheRest() {
        let list = SettledList(files: [done("a", 3_000, 1_000), row("b", .notStarted), row("c", .notStarted),
                                       row("d", .ready)])

        XCTAssertEqual(list.nextStep, .start(title: "Start 3"))
        XCTAssertTrue(texts(list).contains("2 not started"), "\(texts(list))")
        XCTAssertTrue(list.place.hasPrefix("3 MB "), list.place)
    }

    func testStoppedWithNothingFinishedIsTheReadyScreenAgain() {
        let list = SettledList(files: [row("a", .notStarted), row("b", .notStarted)])

        XCTAssertEqual(list.headline, "2 files")
        XCTAssertEqual(texts(list), ["2 MB", "Stopped. Nothing was changed."])
        XCTAssertEqual(list.groups.map(\.kind), [.ready])
        XCTAssertEqual(list.nextStep, .start(title: "Start"))
        XCTAssertEqual(SettledList(files: [row("a", .notStarted)]).headline, "1 file",
                       "never \u{201C}0 of 1\u{201D}")
    }

    // MARK: more to do

    private func ready(_ name: String, _ kilobytes: Int, guess: Int) -> SettledList.File {
        var file = row(name, .ready, kilobytes)
        file.claim = .about(guess * 1_000)
        return file
    }

    func testAFileGivenANumberIsNotSaidToHaveTheSuffixAlone() {
        var numbered = done("b", 3_000, 1_000)
        numbered.delivered = URL(fileURLWithPath: "/files/Contracts/b-compressed-1.pdf")

        let list = SettledList(files: [done("a", 3_000, 1_000), numbered])

        XCTAssertEqual(list.placeDetail, "Beside the originals, with \u{201C}-compressed\u{201D} added to the name, "
                       + "and a number where that name was taken.")
    }

    func testAStoppedRedoIsCountedApartFromTheFilesNotStarted() {
        let list = SettledList(files: [done("a", 3_000, 1_000), done("b", 3_000, 1_000, .notRedone),
                                       row("c", .notStarted)],
                               armed: 1, startTitle: "Compress 1 \u{00B7} Recompress 1")

        XCTAssertEqual(list.headline, "Stopped after 1 of 3 files")
        XCTAssertEqual(texts(list), ["4 MB lighter so far", "the other file hasn't been touched", "1 not redone"])
        XCTAssertEqual(titles(list), ["1 finished", "1 not redone", "1 not started"])
        XCTAssertEqual(list.nextStep, .start(title: "Compress 1 \u{00B7} Recompress 1"))
        XCTAssertEqual(list.mark, .stopped)
    }

    func testAStoppedRedoStillNamesTheFilesToBeRead() {
        let list = SettledList(files: [done("a", 3_000, 1_000, .notRead), done("b", 3_000, 1_000, .notRedone)],
                               armed: 1, startTitle: "Recompress 1 PDF")

        XCTAssertEqual(texts(list), ["4 MB lighter so far", "1 not redone", "1 still to be read"])
    }

    func testStartIsSaidToAddTextToTheFinishedFilesStillUnread() {
        let unread = done("a", 3_000, 1_000, .notRead)

        let one = SettledList(files: [unread, ready("c", 3_200, guess: 1_400)])
        let two = SettledList(files: [unread, done("b", 3_000, 1_000), ready("c", 3_200, guess: 1_400)])

        XCTAssertEqual(one.placeDetail, "Text will also be added to the file you already did.")
        XCTAssertEqual(two.placeDetail, "Text will also be added to 1 of the 2 files you already did.")

        let all = SettledList(files: [unread, done("b", 3_000, 1_000, .notRead), ready("c", 3_200, guess: 1_400)])
        XCTAssertEqual(all.placeDetail, "Text will also be added to the 2 files you already did.")
    }

    func testAddedFilesWaitAboveTheFinishedOnes() {
        let list = SettledList(files: five() + [ready("Garden", 6_200, guess: 2_100),
                                                ready("Fence", 3_200, guess: 1_400)])

        XCTAssertEqual(list.headline, "2 new files")
        XCTAssertEqual(texts(list), ["9.4 MB"])
        XCTAssertEqual(titles(list), ["2 ready to start", "5 finished"])
        XCTAssertEqual(list.place, "9.4 MB \u{2192} about 3.5 MB")
        XCTAssertEqual(list.placeDetail, "The 5 files you already did stay as they are.")
        XCTAssertEqual(list.nextStep, .start(title: "Start"))
        XCTAssertTrue(list.offersFinder)
        XCTAssertFalse(list.offersChangeQuality)
    }

    func testFilesAboutToBeRedoneAreNotSaidToStay() {
        let list = SettledList(files: five() + [ready("Garden", 6_200, guess: 2_100)], armed: 3,
                               startTitle: "Compress 1 \u{00B7} Recompress 3", readyNote: "A note.")

        XCTAssertEqual(list.placeDetail, "A note.")
        XCTAssertEqual(list.nextStep, .start(title: "Compress 1 \u{00B7} Recompress 3"))
    }

    func testRowsWaitingToBeRedoneMakeStartTheNextStep() {
        let list = SettledList(files: five(), armed: 5, startTitle: "Recompress 5 PDFs")

        XCTAssertEqual(list.headline, "32.6 MB lighter")
        XCTAssertEqual(list.nextStep, .start(title: "Recompress 5 PDFs"))
        XCTAssertTrue(list.offersChangeQuality, "the quality can be changed back")
        XCTAssertFalse(SettledList(files: five() + [ready("Garden", 6_200, guess: 2_100)], armed: 5)
            .offersChangeQuality, "the header offers it beside files that are ready")
    }

    func testAListNeverRunCountsItsFilesAndOnlyEstimatesWhatItCan() {
        var unknown = row("b", .ready, 2_000)
        unknown.claim = nil
        let list = SettledList(files: [ready("a", 1_000, guess: 400), unknown])

        XCTAssertEqual(list.headline, "2 files")
        XCTAssertEqual(list.place, "3 MB total")
        XCTAssertEqual(list.placeDetail, "Your originals stay exactly where they are.")
    }

    /// Text goes on top, so the size the files have now would promise too much.
    func testFilesThatMayOnlyGrowWithTheirTextAreNotGivenAPlainTotal() {
        var file = row("a", .ready, 1_000)
        file.claim = .atMostBeforeText(1_000_000)

        XCTAssertEqual(SettledList(files: [file]).place, "up to about 1 MB")
    }

    func testFilesNotYetReadOfferToFinish() {
        var files = five()
        files[0].standing = .notRead
        files[0].madeSearchable = false
        let list = SettledList(files: files)

        XCTAssertEqual(texts(list).last, "Stopped before the text of 1 file was read")
        XCTAssertEqual(list.mark, .stopped)
        XCTAssertEqual(list.nextStep, .start(title: "Finish Reading"))
        XCTAssertEqual(SettledList(files: files, canStart: false).nextStep, .showInFinder,
                       "no button that would do nothing")
    }

    func testAReadLeftForStartIsNotCountedAsStopped() {
        var files = five()
        files[0].standing = .notRead
        files[0].readQueued = true

        XCTAssertFalse(texts(SettledList(files: files)).contains { $0.hasPrefix("Stopped") })
    }

    func testAnUnansweredScanLeadsTheFinishedFiles() {
        var files = five()
        files[4].standing = .question
        let list = SettledList(files: files, seconds: 12)

        XCTAssertEqual(list.groups.map(\.kind), [.finished])
        XCTAssertEqual(list.groups.first?.ids.first, files[4].id)
        XCTAssertEqual(list.mark, .note)
        XCTAssertEqual(texts(list), ["48.2 MB \u{2192} 15.6 MB", "1 made searchable", "took 12 seconds"])
    }

    // MARK: after a change of quality

    /// A finished file a change to Smallest set out to change, `was` and `now` in thousands of bytes.
    private func changed(_ name: String, was: Int, now: Int,
                         _ standing: QualityRun.Standing = .changed) -> SettledList.File {
        var file = done(name, was * 3, now, standing == .notReached ? .notRedone : .done)
        file.change = .init(target: .smallestSize, standing: standing, bytesBefore: was * 1_000)
        return file
    }

    private func left(_ name: String) -> SettledList.File {
        var file = done(name, 3_000, 1_000)
        file.change = .init(target: .smallestSize, standing: .stayed)
        return file
    }

    func testTheFinishedScreenSaysWhatAChangeDidInPlaceOfTheTotals() {
        let list = SettledList(files: [changed("Lease", was: 4_000, now: 2_000),
                                       changed("Plans", was: 1_000, now: 900),
                                       changed("Form", was: 500, now: 500, .noSmaller),
                                       left("Quote"), left("Scan")], seconds: 12)

        XCTAssertEqual(texts(list),
                       ["2 files changed to Smallest, 2.1 MB smaller than before. 3 stayed as they were."])
    }

    func testAChangeSaysWhetherItMadeTheFilesLargerOrBarelyDifferent() {
        XCTAssertEqual(texts(SettledList(files: [changed("Lease", was: 2_000, now: 3_000)])),
                       ["1 file changed to Smallest, 1 MB larger than before."])
        XCTAssertEqual(texts(SettledList(files: [changed("Lease", was: 2_000, now: 1_990), left("Quote")])),
                       ["1 file changed to Smallest, about the same size as before. 1 stayed as it was."])
    }

    func testAChangeThatFailedOnAFileSaysSoAndTakesAwayTheTick() {
        var failed = changed("Scan", was: 1_000, now: 1_000, .failed)
        failed.standing = .note
        failed.hasNote = true
        let list = SettledList(files: [changed("Lease", was: 4_000, now: 2_000), failed])

        XCTAssertEqual(texts(list),
                       ["1 file changed to Smallest, 2 MB smaller than before. 1 file couldn't be changed."])
        XCTAssertEqual(list.mark, .note)
    }

    func testAStoppedChangeCountsOnlyTheFilesItSetOutToChange() {
        let list = SettledList(files: [changed("Lease", was: 4_000, now: 2_000),
                                       changed("Plans", was: 1_000, now: 1_000, .notReached),
                                       changed("Scan", was: 1_000, now: 1_000, .notReached),
                                       left("Quote")])

        XCTAssertEqual(list.headline, "Stopped after 1 of 3 files")
        XCTAssertEqual(texts(list), ["1 file changed to Smallest, 2 MB smaller than before. "
                                     + "2 files weren't reached and keep the version they had."])
        XCTAssertEqual(list.mark, .stopped)
    }

    func testAChangeStoppedBeforeItsFirstFileSaysNothingChanged() {
        let list = SettledList(files: [changed("Lease", was: 1_000, now: 1_000, .notReached), left("Quote")])

        XCTAssertEqual(list.headline, "Stopped after 0 of 1 file")
        XCTAssertEqual(texts(list), ["Nothing changed yet. 1 file wasn't reached and keeps the version it had."])
    }

    func testAChangeStillAtWorkIsNotSummedUp() {
        let list = SettledList(files: [changed("Lease", was: 4_000, now: 2_000),
                                       changed("Plans", was: 1_000, now: 1_000, .waiting)])

        XCTAssertFalse(texts(list).contains { $0.contains("changed to") }, texts(list).joined())
    }

    func testASwitchInProgressOffersNoQualityChange() {
        var files = five()
        files[0].standing = .switching

        XCTAssertFalse(SettledList(files: files).offersChangeQuality)
    }

    // MARK: durations

    func testLongTimesAreNeverALongRunOfSeconds() {
        XCTAssertEqual([1, 45, 240, 3_599, 3_900].map(DurationText.short),
                       ["1 s", "45 s", "4 min", "1 h", "1 h 5 min"])
        XCTAssertEqual([1, 12, 240, 3_599, 3_900].map(DurationText.spoken),
                       ["1 second", "12 seconds", "4 minutes", "1 hour", "1 hour 5 minutes"])
    }

    // MARK: what the view model feeds it

    private func finished(_ env: HeavyEnv) async throws {
        try await waitUntil(timeout: 15) { !env.model.isRunning }
    }

    private func nothingGained(_ env: HeavyEnv) {
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 9_000, compress: .noGain(bytes: 9_000)),
                  shippedBytes: nil, runnerUpBytes: nil)
        }
    }

    /// One smaller file and no second version, so no scan question follows.
    private func compresses(_ env: HeavyEnv) {
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 90_000, finalBytes: 1_200,
                                      compress: .compressed(before: 90_000, after: 1_200)),
                  shippedBytes: 1_200, runnerUpBytes: nil)
        }
    }

    func testARedoThatAStopKeptFromRunningIsNotShownAsDone() async throws {
        let env = try HeavyEnv()
        let model = env.model
        compresses(env)
        model.preset = .balanced
        try await env.addRow()
        model.compress()
        try await finished(env)
        let gate = Gate()
        env.stub.gate = gate
        model.preset = .smallestSize
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 2 }
        model.cancel()
        await gate.open()
        try await finished(env)

        XCTAssertEqual(model.standing(of: model.jobs[0]), .notRedone)
        let words = QueueRowsView.describe(job: model.jobs[0], model: model, state: .finished).meta
        XCTAssertTrue(words.contains("Not redone at Smallest"), words)
        model.preset = .balanced
        XCTAssertEqual(model.standing(of: model.jobs[0]), .done, "nothing is left to redo")

        model.preset = .smallestSize
        model.compress()
        try await finished(env)
        XCTAssertEqual(model.standing(of: model.jobs[0]), .done)
    }

    func testAStoppedRedoOfScansWithAQuestionIsCountedAndStillAsks() async throws {
        let env = try HeavyEnv(defaults: try XCTUnwrap(UserDefaults(suiteName: "settled-\(UUID().uuidString)")))
        let model = env.model
        model.preset = .balanced
        for index in 1...3 {
            let url = env.input.deletingLastPathComponent().appendingPathComponent("scan\(index).pdf")
            try FileManager.default.copyItem(at: env.input, to: url)
            try await env.addRow(url)
        }
        model.compress()
        try await finished(env)
        let gate = Gate()
        env.stub.gate = gate
        model.preset = .smallestSize
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount > 3 }
        model.cancel()
        await gate.open()
        try await finished(env)

        let list = model.settled
        XCTAssertEqual(list.headline, "Stopped after 0 of 3 files")
        XCTAssertEqual(list.details.map(\.text).filter { $0.contains("redone") }, ["3 not redone"])
        XCTAssertEqual(list.groups.map(\.kind), [.notRedone])
        XCTAssertEqual(list.groups.first?.ids.count, 3)
        XCTAssertEqual(list.nextStep, .start(title: "Recompress 3 PDFs"))
        for job in model.jobs {
            let row = QueueRowsView.describe(job: job, model: model, state: .finished, onChoose: { _ in })
            guard case .question = row.trailing else { return XCTFail("the question can't be reached") }
            XCTAssertTrue(row.meta.contains("Not redone at Smallest"), row.meta)
        }
    }

    func testAStopIsForgottenOnceTheQualityIsPutBack() async throws {
        let env = try HeavyEnv()
        let model = env.model
        compresses(env)
        model.preset = .balanced
        try await env.addRow()
        model.compress()
        try await finished(env)
        let gate = Gate()
        env.stub.gate = gate
        model.preset = .smallestSize
        model.compress()
        try await waitUntil(timeout: 15) { env.stub.callCount == 2 }
        model.cancel()
        await gate.open()
        try await finished(env)

        model.preset = .balanced
        model.preset = .smallestSize

        XCTAssertEqual(model.standing(of: model.jobs[0]), .done)
        XCTAssertFalse(model.settled.headline.hasPrefix("Stopped"), model.settled.headline)
    }

    func testAFinishedRowPointsAtItsNewFile() async throws {
        let env = try HeavyEnv()
        compresses(env)
        try await env.addRow()
        env.model.compress()
        try await finished(env)
        let job = try XCTUnwrap(env.model.jobs.first)

        XCTAssertEqual(env.model.standing(of: job), .done)
        XCTAssertEqual(env.model.deliveredURL(for: job), env.model.versions(for: job)?.shipped?.url)
        XCTAssertEqual(env.model.settled.headline, "89 KB lighter")
        XCTAssertEqual(env.model.settled.folders.first?.files, [try XCTUnwrap(env.model.deliveredURL(for: job))])
    }

    func testAScanWithTwoVersionsAsksBeforeItIsDone() async throws {
        let env = try HeavyEnv(defaults: try XCTUnwrap(UserDefaults(suiteName: "settled-\(UUID().uuidString)")))
        let job = try await env.runToDone()

        XCTAssertEqual(env.model.standing(of: job), .question)
        await env.model.resolveConsent(job.id, keeping: .mrc)
        XCTAssertEqual(env.model.standing(of: job), .done)
    }

    func testARowWithNothingToGainHasNoNewFile() async throws {
        let env = try HeavyEnv()
        nothingGained(env)
        try await env.addRow()
        env.model.compress()
        try await finished(env)
        let job = try XCTUnwrap(env.model.jobs.first)

        XCTAssertEqual(env.model.standing(of: job), .same)
        XCTAssertNil(env.model.deliveredURL(for: job))
        XCTAssertEqual(env.model.settled.headline, "Nothing needed doing")
    }

    func testATextOnlyRunTakesItsSizesFromTheOutcome() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        let env = try HeavyEnv(ocrEngine: ocr)
        ocr.growthBytes = 500
        env.model.compressOn = false
        env.model.ocrOn = true
        try await env.addRow()
        env.model.compress()
        try await finished(env)
        let job = try XCTUnwrap(env.model.jobs.first)

        XCTAssertEqual(env.model.standing(of: job), .done, "a text layer adding bytes is not a note")
        XCTAssertEqual(env.model.deliveredURL(for: job)?.lastPathComponent.hasSuffix("-ocr.pdf"), true)
        XCTAssertEqual(env.model.settled.headline, "Your file is now searchable")
    }

    func testARowStoppedBeforeItWasReadIsNotSearchableYet() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [:], geometry: [:], pagesRecognised: 0, pagesSkipped: 0, pageCount: 1))
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        let env = try HeavyEnv(ocrEngine: ocr)
        compresses(env)
        env.model.ocrOn = true
        try await env.addRow()
        env.model.compress()
        try await finished(env)

        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .notRead)
        XCTAssertEqual(env.model.settled.mark, .stopped)

        // With its original gone Start would not read it, so nothing may say that it would.
        try FileManager.default.removeItem(at: env.input)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .note)
    }

    func testAStoppedRunSaysSoAtOnceAndMarksTheRowsItLeft() async throws {
        let files = try (0..<2).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 == files[1] }
        let model = try heldModel(engine)
        model.add(files)
        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }

        model.cancel()
        XCTAssertTrue(model.isStopping, "said before the run has unwound")
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertFalse(model.isStopping)
        XCTAssertEqual(model.jobs.map { model.standing(of: $0) }, [.done, .notStarted])
        XCTAssertEqual(model.settled.headline, "Stopped after 1 of 2 files")
        XCTAssertFalse(model.settled.details.contains { $0.text.hasPrefix("took") })

        model.rebind(model.jobs[1].id, to: files[1])
        XCTAssertEqual(model.standing(of: model.jobs[1]), .ready, "found again, it is a new file")
    }

    func testAFinishedRunSaysHowLongItTook() async throws {
        let env = try HeavyEnv()
        compresses(env)
        try await env.addRow()
        env.model.compress()
        try await finished(env)

        XCTAssertEqual(env.model.settled.details.last?.text.hasPrefix("took "), true)
    }

    func testARunOfOneFileDoesNotSayHowLongTheWholeListTook() async throws {
        let env = try HeavyEnv()
        compresses(env)
        env.stub.throwOnCall = 1
        try await env.addRow()
        try await env.addRow(Fixtures.imagePDF())
        env.model.compress()
        try await finished(env)
        let failed = try XCTUnwrap(env.model.jobs.first { env.model.standing(of: $0) == .blocked })

        env.model.tryAgain(failed.id)
        try await waitUntil(timeout: 15) { env.stub.callCount == 3 && !env.model.isRunning }

        XCTAssertEqual(env.model.jobs.map { env.model.standing(of: $0) }, [.done, .done])
        XCTAssertFalse(env.model.settled.details.contains { $0.text.hasPrefix("took") })
    }

    func testTryAgainLeavesALostSwitchAlone() async throws {
        let env = try HeavyEnv(defaults: try XCTUnwrap(UserDefaults(suiteName: "settled-\(UUID().uuidString)")))
        let job = try await env.runToDone()
        await env.model.resolveConsent(job.id, keeping: .mrc)
        try FileManager.default.removeItem(at: try XCTUnwrap(env.model.deliveredURL(for: job)))
        await env.model.useVersion(.runnerUp, for: job)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .blocked)

        env.model.tryAgain(job.id)

        XCTAssertFalse(env.model.isRunning)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .blocked)
        XCTAssertEqual(env.model.settled.place, "", "nothing is claimed about a file that was lost")
    }

    func testALostSwitchIsLeftAloneEvenWhenTheFirstRunMadeNoFile() async throws {
        let env = try HeavyEnv(defaults: try XCTUnwrap(UserDefaults(suiteName: "settled-\(UUID().uuidString)")))
        await env.model.setScanPreference(.sharpText)
        env.stub.script = { call, _ in
            guard call > 1 else {
                return .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
            }
            return .init(outcome: .compressedHeavy(before: 9_000, after: 1_200, runnerUpBytes: 3_400),
                         shippedBytes: 1_200, runnerUpBytes: 3_400)
        }
        env.model.preset = .balanced
        try await env.addRow()
        env.model.compress()
        try await finished(env)
        env.model.preset = .smallestSize
        env.model.compress()
        try await finished(env)
        let job = try XCTUnwrap(env.model.jobs.first)
        try FileManager.default.removeItem(at: try XCTUnwrap(env.model.deliveredURL(for: job)))
        await env.model.useVersion(.runnerUp, for: job)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .blocked)

        env.model.tryAgain(job.id)

        XCTAssertFalse(env.model.isRunning)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .blocked)
        let row = QueueRowsView.describe(job: env.model.jobs[0], model: env.model, state: .finished)
        XCTAssertNil(row.trailing.actions.button)
        XCTAssertNil(row.metaLineLimit, "where the file is must never be cut")
    }

    func testSkipAllSkipsEveryBlockedRowAndTheListFollows() async throws {
        let env = try HeavyEnv()
        let folder = FileManager.default.temporaryDirectory
        try await env.addRow(folder.appendingPathComponent("\(UUID().uuidString)-a.pdf"))
        try await env.addRow(folder.appendingPathComponent("\(UUID().uuidString)-b.pdf"))
        try await waitUntil(timeout: 5) { env.model.inspections.count == 2 }
        XCTAssertEqual(env.model.settled.groups.map(\.kind), [.needsLook])

        env.model.skipAllBlocked()

        XCTAssertEqual(env.model.jobs.map { env.model.standing(of: $0) }, [.skipped, .skipped])
        XCTAssertEqual(env.model.settled.groups.map(\.kind), [.skipped], "worked out again after a change")
    }

    func testTryAgainRunsTheOnlyFailedRowAgain() async throws {
        let env = try HeavyEnv()
        compresses(env)
        env.stub.throwOnCall = 1
        let id = try await env.addRow()
        env.model.compress()
        try await finished(env)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .blocked)

        env.model.tryAgain(id)
        try await waitUntil(timeout: 15) { env.stub.callCount == 2 && !env.model.isRunning }

        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.input.path))
    }

    func testTryAgainBesideWaitingFilesOnlyQueuesTheRow() async throws {
        let env = try HeavyEnv()
        env.stub.throwOnCall = 1
        let id = try await env.addRow()
        env.model.compress()
        try await finished(env)
        try await env.addRow(Fixtures.imagePDF())

        env.model.tryAgain(id)

        XCTAssertFalse(env.model.isRunning, "pressing Try Again must not start the other file")
        XCTAssertEqual(env.model.jobs.map { env.model.standing(of: $0) }, [.ready, .ready])
    }

    private func addMovedFile(_ env: HeavyEnv) async throws -> ToolJob {
        let gone = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        let id = try await env.addRow(gone)
        try await waitUntil(timeout: 5) { env.model.inspections[id]?.problem == .missing }
        return try XCTUnwrap(env.model.jobs.first { $0.id == id })
    }

    func testLocatingAFileInAListThatHasNotRunStartsNothing() async throws {
        let env = try HeavyEnv()
        compresses(env)
        let moved = try await addMovedFile(env)

        env.model.locate(moved.id, at: env.input)

        XCTAssertFalse(env.model.isRunning, "the person has not pressed Start")
        XCTAssertEqual(env.model.jobs.first?.url, env.input)
        XCTAssertEqual(env.model.standing(of: env.model.jobs[0]), .ready)
        try await finished(env)
    }

    func testLocatingTheOnlyMovedFileOfAFinishedListRunsIt() async throws {
        let env = try HeavyEnv()
        compresses(env)
        try await env.addRow(try Fixtures.imagePDF())
        env.model.compress()
        try await finished(env)
        let moved = try await addMovedFile(env)

        env.model.locate(moved.id, at: env.input)
        try await waitUntil(timeout: 15) { env.stub.callCount == 2 && !env.model.isRunning }

        XCTAssertEqual(env.model.jobs.map { env.model.standing(of: $0) }, [.done, .done])
    }
}
