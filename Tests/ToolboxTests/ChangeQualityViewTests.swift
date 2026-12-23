// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI
import XCTest
@testable import Toolbox

/// The list of the Change quality screen: what it shows, in which order, and what is ticked.
final class ChangeQualityViewTests: XCTestCase {

    private let files = [("Invoice.pdf", 2_000, CompressPreset.balanced),
                         ("Résumé.pdf", 5_000, .smallestSize),
                         ("Old invoice.pdf", 2_000, .balanced),
                         ("Plans.pdf", 9_000, .balanced)].map { name, bytes, quality in
        QualityChange.File(id: UUID(), name: name, currentBytes: bytes, quality: quality)
    }
    private var ids: [ToolJob.ID] { files.map(\.id) }

    private func names(_ list: ChangeQualityList) -> [String] {
        let change = QualityChange(files: files, picked: .smallestSize, ticked: list.ticked(of: ids), lanes: 1)
        return list.shown(change.rows).map(\.name)
    }

    @MainActor
    func testARowSpeaksItsSizes() {
        func spoken(_ newSize: String?) -> String {
            var row = QualityChange.Row(id: UUID(), name: "Lease.pdf", line: "", currentBytes: 0,
                                        currentSize: "12.3 MB", outcome: .redo, isTicked: true)
            row.newSize = newSize
            row.hasNewFigure = newSize != nil
            return ChangeQualityRow.spokenValue(row, isTickable: false)
        }
        XCTAssertEqual(spoken("2 MB"), "12.3 megabytes, 2 megabytes after")
        XCTAssertEqual(spoken("≤2 MB"), "12.3 megabytes, at most 2 megabytes after")
        XCTAssertEqual(spoken(nil), "12.3 megabytes")
        var unknown = QualityChange.Row(id: UUID(), name: "Lease.pdf", line: "", currentBytes: 0,
                                        currentSize: "12.3 MB", outcome: .redo, isTicked: true)
        unknown.newSize = "Not known"
        XCTAssertEqual(ChangeQualityRow.spokenValue(unknown, isTickable: false),
                       "12.3 megabytes, new size not known")
    }

    private func ticked(_ list: ChangeQualityList) -> [Int] {
        ids.indices.filter { list.ticked(of: ids).contains(ids[$0]) }
    }

    func testTheSearchIgnoresCaseAndAccents() {
        var list = ChangeQualityList()
        list.query = "INVOICE"
        XCTAssertEqual(names(list), ["Invoice.pdf", "Old invoice.pdf"])
        list.query = "resume"
        XCTAssertEqual(names(list), ["Résumé.pdf"])
    }

    func testTheFilterSplitsTheFilesThatChangeFromThoseThatStay() {
        var list = ChangeQualityList()
        list.setTicked(false, [ids[0]])
        list.show = .changing
        XCTAssertEqual(names(list), ["Old invoice.pdf", "Plans.pdf"])
        list.show = .staying
        XCTAssertEqual(names(list), ["Invoice.pdf", "Résumé.pdf"])
    }

    func testLargestFirstKeepsFilesOfOneSizeAsTheyWereAdded() {
        var list = ChangeQualityList()
        list.order = .largest
        XCTAssertEqual(names(list), ["Plans.pdf", "Résumé.pdf", "Invoice.pdf", "Old invoice.pdf"])
    }

    func testAShiftClickGivesTheRunTheTickOfTheClickedRowInTheOrderShown() {
        var list = ChangeQualityList()
        // As listed largest first: 3, 1, 0, 2.
        let shown = [ids[3], ids[1], ids[0], ids[2]]
        list.click(ids[1], extending: false, among: shown)
        list.click(ids[2], extending: true, among: shown)
        XCTAssertEqual(ticked(list), [3])
        list.click(ids[0], extending: true, among: shown)
        XCTAssertEqual(ticked(list), [0, 2, 3])
    }

    func testAShiftClickAfterTheFirstRowLeftTheListTurnsOnlyTheClickedRow() {
        var list = ChangeQualityList()
        list.click(ids[0], extending: false, among: ids)
        list.click(ids[3], extending: true, among: [ids[1], ids[2], ids[3]])
        XCTAssertEqual(ticked(list), [1, 2])
    }

    func testTheTickForAllActsOnTheListedFilesOnly() {
        var list = ChangeQualityList()
        list.setTicked(false, [ids[0], ids[3]])
        let shown = [ids[0], ids[1]]
        XCTAssertEqual(list.mark(of: shown), .some)
        list.toggleAll(shown)
        XCTAssertEqual(list.mark(of: shown), .all)
        XCTAssertEqual(ticked(list), [0, 1, 2])
        list.toggleAll(shown)
        XCTAssertEqual(list.mark(of: shown), .none)
        XCTAssertEqual(ticked(list), [2])
    }

    func testEscapeHasASearchToClearOnlyOnce() {
        var list = ChangeQualityList()
        list.query = "plans"
        XCTAssertTrue(list.clearSearch())
        XCTAssertEqual(list.query, "")
        XCTAssertFalse(list.clearSearch())
    }

    func testTheArrowsGoRoundTheThreeQualities() {
        let all = CompressPreset.allCases
        XCTAssertEqual(ChangeQualityList.quality(-1, from: all[0]), all[2])
        XCTAssertEqual(ChangeQualityList.quality(1, from: all[2]), all[0])
        XCTAssertEqual(ChangeQualityList.quality(1, from: all[0]), all[1])
    }

    func testReturnStartsNothingWhileASearchIsBeingTyped() {
        XCTAssertNil(ChangeQualityView.buttonShortcut(isSearching: true))
        XCTAssertEqual(ChangeQualityView.buttonShortcut(isSearching: false)?.key, .return)
    }
}
