// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CryptoKit
import PDFKit
import XCTest
@testable import Toolbox

/// Results that lost something of their source, as a wrong update would make them.
final class AddedTextGuardTests: XCTestCase {

    // MARK: updates that lead a reader past an object

    func testAnUpdateThatListsEveryObjectIsWhole() throws {
        let source = try MadeUpPDFs.write().data
        XCTAssertTrue(try isWhole(MadeUpPDFs.listedAnew(source), addedTo: source))
    }

    /// macOS repairs each of these as it is, and stops repairing once a table looks right.
    func testAnUpdateThatListsOnlyWhatASearchFindsIsNotWhole() throws {
        let junk = Data(repeating: 0x6A, count: 1000) + Data("\n".utf8)
        for (name, source) in [
            ("a scan", try MadeUpPDFs.write(unclosed: [22]).data + MadeUpPDFs.wrongStart),
            ("a form field", try MadeUpPDFs.write(unclosed: [23]).data + MadeUpPDFs.wrongStart),
            ("a newer value", try MadeUpPDFs.updated(between: "(\n").data + MadeUpPDFs.wrongStart),
            ("packed fields", try MadeUpPDFs.fieldsPacked(filter: "") + junk),
            ("packed fields, with a list of filters", try MadeUpPDFs.fieldsPacked(filter: "/Filter [/FlateDecode]") + junk),
        ] {
            XCTAssertFalse(try isWhole(MadeUpPDFs.listedAnew(source), addedTo: source), name)
        }
    }

    // MARK: updates that change something

    /// Every other test here changes this result, so it must be whole itself.
    func testTextOnTheRightPagesIsWhole() throws {
        let (source, result, pages, font) = try givenText()
        XCTAssertTrue(try isWhole(result, addedTo: source, pages, font))
    }

    func testAResultWithAnOlderCatalogIsNotWhole() throws {
        var pdf = try MadeUpPDFs.write()
        let catalog = MadeUpPDFs.document()[0].1.replacingOccurrences(of: ">> >> >>", with: ">> >> /Lang (en) >>")
        try pdf.add([(80, catalog)], root: 80, trailer: MadeUpPDFs.trailer)
        XCTAssertFalse(try isWhole(changed(pdf.data, []), addedTo: pdf.data))
    }

    func testAResultWithoutTheTitleIsNotWhole() throws {
        let (source, result, pages, font) = try givenText()
        XCTAssertFalse(try isWhole(changed(result, [], trailer: ""), addedTo: source, pages, font))
    }

    func testAChangeAnywhereElseIsNotWhole() throws {
        let (source, result, pages, font) = try givenText()
        let document = Dictionary(uniqueKeysWithValues: MadeUpPDFs.document())
        for (name, num, old, new) in [
            ("a page's size", 40, "300 303", "300 304"),
            ("a page's notes", 40, "/Annots [43 0 R 44 0 R]", ""),
            ("a page's notes, one gone", 40, "43 0 R 44 0 R", "43 0 R"),
            ("something more on a page", 40, "/MediaBox", "/Rotate 90 /MediaBox"),
            ("fonts on a page without text", 40, "/XObject", "/Font << /\(font) 80 0 R >> /XObject"),
            ("a field's value", 43, "value 3", "value 4"),
            ("an image's length", 42, "/Length 64", "/Length 63"),
            ("the page order", 2, "40 0 R 50 0 R", "50 0 R 40 0 R"),
            ("a page gone", 2, "/Count 7 /Kids [10 0 R 20 0 R 30 0 R 40 0 R", "/Count 6 /Kids [10 0 R 20 0 R 30 0 R"),
            ("a bookmark", 7, "(Start)", "(Begin)"),
            ("a bookmark's place", 7, "[10 0 R", "[20 0 R"),
            ("the author", 3, "(A clerk)", "(Nobody)"),
            ("a note on a page with text", 24, "note 1", "note 2"),
        ] {
            let body = try XCTUnwrap(document[num])
            XCTAssertTrue(body.contains(old), name)
            let other = try changed(result, [(num, body.replacingOccurrences(of: old, with: new)),
                                             (80, PDFWriter.helveticaFontDictBody)])
            XCTAssertFalse(try isWhole(other, addedTo: source, pages, font), name)
        }
    }

    func testAPageThatDidNotGetItsTextIsNotWhole() throws {
        let (source, result, pages, font) = try givenText()
        let page = try XCTUnwrap(MadeUpPDFs.document().first { $0.0 == 20 })
        XCTAssertFalse(try isWhole(changed(result, [page]), addedTo: source, pages, font))
    }

    func testTextOnAnotherPageIsNotWhole() throws {
        let (source, result, pages, font) = try givenText()
        XCTAssertFalse(try isWhole(result, addedTo: source, [2: XCTUnwrap(pages[1]), 1: XCTUnwrap(pages[2])], font))
        XCTAssertFalse(try isWhole(result, addedTo: source, [1: XCTUnwrap(pages[1])], font))
        XCTAssertFalse(try isWhole(result, addedTo: source, [1: XCTUnwrap(pages[1]), 3: XCTUnwrap(pages[2])], font))
    }

    /// The place in the document says one page, the reading came from another.
    func testTextReadFromAnotherPageIsNotWhole() throws {
        let (source, result, pages, font) = try givenText()
        let before = try XCTUnwrap(PDFDocument(data: source)), after = try XCTUnwrap(PDFDocument(data: result))
        let read = try [1: 3, 2: 2].map { place, page in
            (place, AddedTextGuard.Page(source: try XCTUnwrap(before.page(at: page)?.pageRef?.dictionary),
                                        text: try XCTUnwrap(pages[place])))
        }
        XCTAssertFalse(try AddedTextGuard.isWhole(XCTUnwrap(after.documentRef), addedTo: XCTUnwrap(before.documentRef),
                                                  pages: Dictionary(uniqueKeysWithValues: read), font: font))
    }

    /// More arrays than the limit, in three megabytes.
    func testAFileWithTooMuchInItIsNotWhole() throws {
        var pdf = RevisedPDF()
        try pdf.add([(1, "<< /Type /Catalog /Pages 2 0 R /X [\(String(repeating: "[]", count: 1_100_000))] >>"),
                     (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                     (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>")], root: 1)
        XCTAssertFalse(try isWhole(pdf.data, addedTo: pdf.data))
    }

    // MARK: the limit on reading arrays

    /// One array of 100 costs 10,000 to read from one file.
    func testArraysAreLimitedInAllAndInBothFiles() throws {
        let list = "[\(String(repeating: "null ", count: 100))]"
        func file(_ entries: String) throws -> Data {
            var pdf = RevisedPDF()
            try pdf.add([(1, "<< /Type /Catalog /Pages 2 0 R \(entries) >>"),
                         (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                         (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>")], root: 1)
            return pdf.data
        }
        let one = try file("/X \(list)"), two = try file("/X \(list) /Y \(list)")

        XCTAssertTrue(try isWhole(one, addedTo: one, maxArrayWork: 25_000))
        XCTAssertFalse(try isWhole(one, addedTo: one, maxArrayWork: 15_000), "it is read from both files")
        XCTAssertFalse(try isWhole(two, addedTo: two, maxArrayWork: 25_000), "each alone is within the limit")
    }

    func testALongPageTreeCountsTowardsTheLimit() throws {
        var pdf = RevisedPDF()
        let kids = (3..<103).map { "\($0) 0 R" }.joined(separator: " ")
        try pdf.add([(1, "<< /Type /Catalog /Pages 2 0 R >>"), (2, "<< /Type /Pages /Kids [\(kids)] /Count 100 >>")]
                    + (3..<103).map { ($0, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>") }, root: 1)

        XCTAssertTrue(try isWhole(pdf.data, addedTo: pdf.data, maxArrayWork: 50_000))
        // Listing the pages and comparing the list each read it from both files.
        XCTAssertFalse(try isWhole(pdf.data, addedTo: pdf.data, maxArrayWork: 30_000))
    }

    func testALongListOfContentsCountsTowardsTheLimit() throws {
        let body = try XCTUnwrap(MadeUpPDFs.document().first { $0.0 == 20 }).1
        XCTAssertTrue(body.contains("/Contents 21 0 R"))
        let long = body.replacingOccurrences(of: "/Contents 21 0 R",
                                             with: "/Contents [\(String(repeating: "21 0 R ", count: 100))]")
        let (source, result, pages, font) = try givenText(MadeUpPDFs.write(MadeUpPDFs.document(replacing: [20: long])).data)

        XCTAssertTrue(try isWhole(result, addedTo: source, pages, font, maxArrayWork: 50_000))
        XCTAssertFalse(try isWhole(result, addedTo: source, pages, font, maxArrayWork: 15_000))
    }

    // MARK: our own table

    func testAnUpdateWhoseTableIsOffIsNotSound() throws {
        for asStream in [nil, 90] {
            let source = try MadeUpPDFs.write(asStream: asStream).data
            let (_, result, _, _) = try givenText(source)
            func isSound(_ data: Data) throws -> Bool {
                let file = try Fixtures.uniqueURL("update.pdf")
                try data.write(to: file)
                return PDFWriter.updateIsSound(in: file, from: source.count, base: 0)
            }
            XCTAssertTrue(try isSound(result))

            // One byte more in front of the objects moves them, and the table, off their offsets.
            var moved = result
            moved.insert(0x0A, at: source.count)
            XCTAssertFalse(try isSound(moved))
            let start = try PDFWriter.lastStartxref([UInt8](result))
            var movedTable = moved
            movedTable.replaceSubrange(try XCTUnwrap(movedTable.range(of: Data("startxref\n\(start)".utf8))),
                                       with: Data("startxref\n\(start + 1)".utf8))
            XCTAssertFalse(try isSound(movedTable), "the table is found, its objects are not")
        }
    }

    // MARK: helpers

    /// A document given text on pages 1 and 2.
    private func givenText(_ source: Data? = nil) throws
        -> (source: Data, result: Data, pages: [Int: SHA256.Digest], font: String) {
        let source = try source ?? MadeUpPDFs.write().data
        let file = try Fixtures.uniqueURL("source.pdf")
        let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")
        try source.write(to: file)
        let geometry = PageGeometry(mediaBox: CGRect(x: 0, y: 0, width: 300, height: 301), rotation: 0)
        let box = CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.1)
        let added = try PDFWriter().appendTextLayer(
            to: file, output: output,
            pageText: [1: [PositionedText(text: "Invoice", boundingBox: box)],
                       2: [PositionedText(text: "Receipt", boundingBox: box)]],
            geometry: [1: geometry, 2: geometry])
        return (source, try Data(contentsOf: output), added.digests, added.font)
    }

    private func changed(_ data: Data, _ objects: [(Int, String)],
                         trailer: String = MadeUpPDFs.trailer) throws -> Data {
        var pdf = try RevisedPDF(continuing: data)
        try pdf.add(objects + [(99, "null")], root: 1, trailer: trailer)
        return pdf.data
    }

    private func isWhole(_ result: Data, addedTo source: Data, _ pages: [Int: SHA256.Digest] = [:],
                         _ font: String = "", maxArrayWork: Int = AddedTextGuard.maxArrayWork) throws -> Bool {
        let before = try XCTUnwrap(PDFDocument(data: source)), after = try XCTUnwrap(PDFDocument(data: result))
        return try AddedTextGuard.isWhole(
            XCTUnwrap(after.documentRef), addedTo: XCTUnwrap(before.documentRef),
            pages: Dictionary(uniqueKeysWithValues: pages.map { index, text in
                (index, AddedTextGuard.Page(source: try XCTUnwrap(before.page(at: index)?.pageRef?.dictionary), text: text))
            }), font: font, maxArrayWork: maxArrayWork)
    }
}
