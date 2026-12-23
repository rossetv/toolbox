// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// The files attached to a document through its catalogue's `/AF`.
final class PageOrderTests: XCTestCase {
    static let listed = "/Names << /EmbeddedFiles << /Names [(a.txt) 6 0 R] >> >>"

    /// One page, larger than it needs to be. Object 6 is a file specification that holds "kept", 8 another
    /// one of the same file, and 9 one that holds no file.
    static func associating(_ catalog: String) throws -> URL {
        try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(catalog) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents 4 0 R /Resources << >> >>"),
            Fixtures.rawStream(4, body: Data("0 g 100 150 50 50 re f".utf8)),
            Fixtures.rawStream(5, body: Data(repeating: 0x2D, count: 200_000)),
            Fixtures.rawObject(6, "<< /Type /Filespec /F (a.txt) /AFRelationship /Data /EF << /F 7 0 R >> >>"),
            Fixtures.rawStream(7, body: Data("kept".utf8), extraKeys: "/Type /EmbeddedFile"),
            Fixtures.rawObject(8, "<< /Type /Filespec /F (a.txt) /EF << /F 7 0 R >> >>"),
            Fixtures.rawObject(9, "<< /Type /Filespec /F (elsewhere.txt) >>"),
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
}
