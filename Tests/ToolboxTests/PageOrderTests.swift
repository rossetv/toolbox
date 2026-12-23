// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// The files attached to a document through the `/AF` of its catalogue or of another object.
final class PageOrderTests: XCTestCase {
    static let tagged = "/StructTreeRoot 13 0 R /MarkInfo << /Marked true >>"
    static let listed = "/Names << /EmbeddedFiles << /Names [(a.txt) 6 0 R] >> >>"

    /// One page with an image, larger than it needs to be. Object 6 is a file specification that holds
    /// "kept", 8 another one of the same file, and 9 one that holds no file. Objects 11 and 12 hold
    /// themselves, and 12 associates the file. Object 13 is a tag tree, 14 a tag in it that associates the
    /// file.
    static func associating(_ catalog: String = "", page: String = "", image: String = "",
                            content: String = "") throws -> URL {
        try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(catalog) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents 4 0 R "
                + "/Resources << /XObject << /I 10 0 R >> >> \(page) >>"),
            Fixtures.rawStream(4, body: Data("0 g 100 150 50 50 re f q 50 0 0 50 20 20 cm /I Do Q".utf8), extraKeys: content),
            Fixtures.rawStream(5, body: Data(repeating: 0x2D, count: 200_000)),
            Fixtures.rawObject(6, "<< /Type /Filespec /F (a.txt) /AFRelationship /Data /EF << /F 7 0 R >> >>"),
            Fixtures.rawStream(7, body: Data("kept".utf8), extraKeys: "/Type /EmbeddedFile"),
            Fixtures.rawObject(8, "<< /Type /Filespec /F (a.txt) /EF << /F 7 0 R >> >>"),
            Fixtures.rawObject(9, "<< /Type /Filespec /F (elsewhere.txt) >>"),
            Fixtures.rawStream(10, body: Data([0x80]), extraKeys: "/Type /XObject /Subtype /Image /Width 1 /Height 1 "
                + "/ColorSpace /DeviceGray /BitsPerComponent 8 \(image)"),
            Fixtures.rawObject(11, "[11 0 R 12 0 R 99 0 R null]"),
            Fixtures.rawObject(12, "<< /Self 12 0 R /Up 11 0 R /AF [6 0 R] >>"),
            Fixtures.rawObject(13, "<< /Type /StructTreeRoot /K 15 0 R >>"),
            Fixtures.rawObject(14, "<< /S /Formula /P 15 0 R /AF [6 0 R] >>"),
            Fixtures.rawObject(15, "<< /S /Document /P 13 0 R /K [14 0 R] >>"),
        ], root: 1, name: "associated-\(UUID().uuidString).pdf")
    }

    func testAnAssociatedFileCountsAsAttached() throws {
        let cases: [(catalog: String, count: Int)] = [
            ("/AF [6 0 R]", 1), ("/AF 6 0 R", 1), ("/AF [6 0 R 6 0 R]", 1), ("/AF [6 0 R] \(Self.listed)", 1),
            ("/AF [9 0 R null 7 (a.txt) 99 0 R]", 0), ("/AF (a.txt)", 0), ("", 0),
        ]
        for (catalog, count) in cases {
            let document = try XCTUnwrap(PDFDocument(url: Self.associating(catalog)))
            XCTAssertEqual(document.attachedFileCount, count, catalog)
        }
    }

    func testAnAssociatedFileIsKeptOnlyWhereItsContentsAre() throws {
        func document(_ catalog: String) throws -> PDFDocument {
            try XCTUnwrap(PDFDocument(url: Self.associating(catalog)))
        }
        let source = try document("/AF [6 0 R]")
        XCTAssertFalse(try document("").keepsAttachedFiles(of: source))
        XCTAssertTrue(try document(Self.listed).keepsAttachedFiles(of: source))
        // Two entries for one file are still one file to keep.
        XCTAssertTrue(try document(Self.listed).keepsAttachedFiles(of: document("/AF [8 0 R] \(Self.listed)")))
    }

    func testAFileAssociatedWithAnyObjectMustBeKept() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        let listed = try XCTUnwrap(PDFDocument(url: Self.associating(Self.listed)))
        let holders: [(name: String, source: URL)] = [
            ("page", try Self.associating(page: "/AF [6 0 R]")),
            ("page, without a list", try Self.associating(page: "/AF 6 0 R")),
            ("image", try Self.associating(image: "/AF [6 0 R]")),
            ("content stream", try Self.associating(content: "/AF [6 0 R]")),
            ("note", try Self.associating(page: "/Annots [<< /Type /Annot /Subtype /Square /Rect [0 0 9 9] /AF [6 0 R] >>]")),
            ("page of a tagged document", try Self.associating(Self.tagged, page: "/AF [6 0 R]")),
            ("marked content", try Self.associating(page: "/Group << /Properties << /M << /MCAF [6 0 R] >> >> >>")),
            ("behind objects that hold themselves", try Self.associating(page: "/PieceInfo 11 0 R")),
        ]
        for (name, url) in holders {
            let source = try XCTUnwrap(PDFDocument(url: url), name)
            XCTAssertFalse(none.keepsAttachedFiles(of: source), name)
            XCTAssertTrue(listed.keepsAttachedFiles(of: source), name)
            XCTAssertTrue(source.keepsAttachedFiles(of: source), name)
        }
    }

    /// Compressing drops the tags as a whole, and a file only they hold is a part of them.
    func testAFileOnlyTheTagsHoldIsNotAskedFor() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        let ways: [(name: String, source: URL)] = [
            ("tag tree", try Self.associating(Self.tagged)),
            ("bookmark of a tag", try Self.associating("\(Self.tagged) /Outlines << /First << /Title (a) /SE 14 0 R >> >>")),
            ("link to a tag", try Self.associating(Self.tagged, page: "/Annots [<< /Type /Annot /Subtype /Link "
                + "/Rect [0 0 9 9] /P 3 0 R /A << /S /GoTo /D [3 0 R /Fit] /SD [14 0 R /Fit] >> >>]")),
        ]
        for (name, url) in ways {
            XCTAssertTrue(none.keepsAttachedFiles(of: try XCTUnwrap(PDFDocument(url: url))), name)
        }
    }

    func testAnObjectThatAssociatesNoFileAsksForNone() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        for entry in ["/AF [9 0 R null 7 (a.txt) 99 0 R]", "/AF 99 0 R", "/AF /Data", "/Group << /AF << /S /Transparency >> >>"] {
            let source = try XCTUnwrap(PDFDocument(url: Self.associating(page: entry)))
            XCTAssertTrue(none.keepsAttachedFiles(of: source), entry)
        }
    }

    private static let note = "/Annots [<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 9 9] /FS 6 0 R >>]"

    func testANoteCountsOnlyOnAPageOfThePageTree() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        let elsewhere = [
            ("removed page a link targets", "/OpenAction << /S /GoTo /D [<< /Type /Page \(Self.note) >> /Fit] >>"),
            ("template page", "/Names << /Templates << /Names [(t) << /Type /Template \(Self.note) >>] >> >>"),
        ]
        for (name, catalog) in elsewhere {
            let source = try XCTUnwrap(PDFDocument(url: Self.associating(catalog)), name)
            XCTAssertTrue(none.keepsAttachedFiles(of: source), name)
        }
    }

    func testAPageIsNotTakenForATag() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        let source = try XCTUnwrap(PDFDocument(url: Self.associating(Self.tagged, page: "/P 15 0 R \(Self.note)")))
        XCTAssertFalse(none.keepsAttachedFiles(of: source))

        // Nor is the node above it, which alone leads to the page.
        let above = try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(Self.tagged.replacingOccurrences(of: "13 0", with: "5 0")) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 /P 5 0 R >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] \(Self.note) >>"),
            Fixtures.rawObject(5, "<< /Type /StructTreeRoot >>"),
            Fixtures.rawObject(6, "<< /Type /Filespec /F (a.txt) /EF << /F 7 0 R >> >>"),
            Fixtures.rawStream(7, body: Data("kept".utf8)),
        ], root: 1, name: "above.pdf")
        XCTAssertFalse(none.keepsAttachedFiles(of: try XCTUnwrap(PDFDocument(url: above))), "the node above")
    }

    // MARK: a search given up, as one through very long arrays is before macOS 26

    /// An array of 100 entries, which costs 10,000 to read.
    private static let longList = "/PieceInfo [\(String(repeating: "0 ", count: 100))]"

    func testAResultIsRefusedAsUnsafeWhereItsFilesCannotBeSearchedFor() throws {
        let file = try Self.associating(page: Self.longList)
        XCTAssertTrue(try OutputValidator(maxSearchWork: 20_000).validate(input: file, output: file))
        XCTAssertThrowsError(try OutputValidator(maxSearchWork: 5_000).validate(input: file, output: file)) {
            guard case CompressError.validationFailed = $0 else { return XCTFail("\($0)") }
        }
    }

    /// Such a list is read twice: for the files it names, and for what else it holds.
    func testAListOfAssociatedFilesCountsTowardsTheLimit() throws {
        let file = try Self.associating(page: "/AF [\(String(repeating: "null ", count: 100))]")
        let document = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertTrue(try document.hasEveryAttachedFile(of: document, maxSearchWork: 25_000))
        XCTAssertThrowsError(try document.hasEveryAttachedFile(of: document, maxSearchWork: 15_000))
    }

    /// The answer also words why a result was refused, so it must not blame files never looked for.
    func testASearchGivenUpNamesNoLostFile() throws {
        let none = try XCTUnwrap(PDFDocument(url: Self.associating()))
        let source = try XCTUnwrap(PDFDocument(url: Self.associating(page: "/AF 6 0 R \(Self.longList)")))
        XCTAssertFalse(none.keepsAttachedFiles(of: source, maxSearchWork: 20_000))
        XCTAssertTrue(none.keepsAttachedFiles(of: source, maxSearchWork: 5_000))
    }
}
