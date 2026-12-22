// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Adding text to files that do not say correctly where their own structure is.
final class DamagedPDFTests: XCTestCase {

    func testBytesBeforeTheHeaderThatShiftEveryOffset() throws {
        let data = Data("HTTP/1.1 200 OK\nContent-Type: application/pdf\n\n".utf8) + Self.onePage().data
        try assertTextIsAdded(to: data, pageWidth: 300)
    }

    func testRubbishAfterTheEndOfTheFile() throws {
        let data = Self.onePage().data + Data("<html><body>Thank you</body></html>\n".utf8)
        try assertTextIsAdded(to: data, pageWidth: 300)
    }

    func testAStartxrefThatPointsNowhere() throws {
        let data = Self.onePage().data + Data("startxref\n7\n%%EOF\n".utf8)
        try assertTextIsAdded(to: data, pageWidth: 300)
    }

    func testALineAddedByHandThatMovesEveryObject() throws {
        var data = Self.onePage().data
        data.insert(contentsOf: Data("% edited by hand\n".utf8), at: 9)
        try assertTextIsAdded(to: data, pageWidth: 300)
    }

    func testAHybridFileWithATableAndACrossReferenceStream() throws {
        try assertTextIsAdded(to: Self.onePage(hybrid: 9).data, pageWidth: 300)
    }

    func testAHybridFileWhoseStartxrefPointsNowhere() throws {
        let data = Self.onePage(hybrid: 9).data + Data("startxref\n7\n%%EOF\n".utf8)
        try assertTextIsAdded(to: data, pageWidth: 300)
    }

    /// The search for trailers must pass over an attached PDF's own.
    func testADamagedUpdatedFileKeepsItsNewestCatalogAndAttachment() throws {
        let pdf = Self.updatedWithAttachment("%PDF-1.4\ntrailer\n<< /Root 1 0 R >>\n%%EOF")

        let output = try assertTextIsAdded(to: pdf.data + Data("startxref\n7\n%%EOF\n".utf8), pageWidth: 400)

        XCTAssertEqual(PDFDocument(url: output)?.attachedFileCount, 1)
    }

    /// Without tables, macOS itself takes the attached PDF's trailer here and shows the old page,
    /// so the file is ambiguous. Sound, it keeps its newest state (`OCREngineTests`).
    func testADamagedFileThatMacOSReadsFromItsAttachmentIsRefused() throws {
        let pdf = Self.updatedWithAttachment("%PDF-1.4\ntrailer\n<< /Root 1 0 R >>\n%%EOF", streams: true)

        assertRefused(pdf.data + Data("startxref\n7\n%%EOF\n".utf8))
    }

    /// The search passes over the comment, macOS's reader does not: the two disagree.
    func testADamagedFileThatMacOSReadsDifferentlyIsRefused() throws {
        let pdf = Self.updatedWithAttachment("plain text")

        assertRefused(pdf.data + Data("% trailer << /Root 1 0 R >>\nstartxref\n7\n%%EOF\n".utf8))
    }

    func testALastTrailerNamingACatalogThatIsNotThereIsRefused() throws {
        let data = Self.onePage().data
            + Data("xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 9 /Root 8 0 R >>\nstartxref\n7\n%%EOF\n".utf8)
        assertRefused(data)
    }

    // MARK: fixtures

    private static func onePage(stream: Int? = nil, hybrid: Int? = nil) -> RevisedPDF {
        var pdf = RevisedPDF()
        pdf.add([(1, "<< /Type /Catalog /Pages 2 0 R >>"),
                 (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                 (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>")],
                root: 1, asStream: stream, hybrid: hybrid)
        return pdf
    }

    /// A 300 point page, updated with a new catalog that shows a 400 point one and attaches a file.
    private static func updatedWithAttachment(_ attached: String, streams: Bool = false) -> RevisedPDF {
        var pdf = onePage(stream: streams ? 4 : nil)
        pdf.add([(6, "<< /Type /Catalog /Pages 7 0 R /Names << /EmbeddedFiles "
                  + "<< /Names [(a.pdf) 9 0 R] >> >> >>"),
                 (7, "<< /Type /Pages /Kids [8 0 R] /Count 1 >>"),
                 (8, "<< /Type /Page /Parent 7 0 R /MediaBox [0 0 400 400] >>"),
                 (9, "<< /Type /Filespec /F (a.pdf) /EF << /F 10 0 R >> >>"),
                 (10, "<< /Length \(attached.utf8.count) >>\nstream\n\(attached)\nendstream")],
                root: 6, asStream: streams ? 11 : nil)
        return pdf
    }

    private func addText(to data: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("damaged.pdf")
        let output = folder.appendingPathComponent("searchable.pdf")
        try data.write(to: file)
        let run = PositionedText(text: "Invoice", boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1))
        let recognised = RecognisedDocument(pageText: [0: [run]], geometry: [:], pagesRecognised: 1,
                                            pagesSkipped: 0, pageCount: 1)
        try OCREngine().append(recognised, to: file, output: output)
        return output
    }

    @discardableResult
    private func assertTextIsAdded(to data: Data, pageWidth: CGFloat) throws -> URL {
        let output = try addText(to: data)
        let page = try XCTUnwrap(PDFDocument(url: output)?.page(at: 0))
        XCTAssertEqual(page.bounds(for: .mediaBox).width, pageWidth)
        XCTAssertTrue(page.string?.contains("Invoice") == true)
        // The update itself must be found by following it, with no search.
        XCTAssertFalse(try PDFWriter.newestRevision([UInt8](Data(contentsOf: output))).searched)
        return output
    }

    private func assertRefused(_ data: Data) {
        XCTAssertThrowsError(try addText(to: data)) {
            XCTAssertEqual($0.localizedDescription, PDFWriterError.malformedPDF.localizedDescription)
        }
    }
}

/// A PDF written revision by revision, each with its cross-reference section: a table, or with
/// `asStream` the stream of that object number. `hybrid` numbers a stream that the table's trailer
/// also points to.
struct RevisedPDF {
    private(set) var data = Data("%PDF-1.7\n".utf8)
    private var previous: Int?

    mutating func add(_ objects: [(Int, String)], root: Int, asStream number: Int? = nil,
                      hybrid: Int? = nil, unlisted: String = "") {
        var offsets: [(Int, Int)] = []
        for (num, body) in objects {
            offsets.append((num, data.count))
            data.append(Data("\(num) 0 obj\n\(body)\nendobj\n".utf8))
        }
        data.append(Data(unlisted.utf8))
        let size = (objects.map(\.0) + [number ?? 0, hybrid ?? 0]).max()! + 1
        var trailer = "/Size \(size) /Root \(root) 0 R" + (previous.map { " /Prev \($0)" } ?? "")
        if let hybrid {
            let at = data.count
            appendStream(hybrid, [(hybrid, at)], trailer: trailer)
            offsets.append((hybrid, at))
            trailer += " /XRefStm \(at)"
        }
        let start = data.count
        if let number {
            appendStream(number, offsets + [(number, start)], trailer: trailer)
        } else {
            var table = "xref\n0 1\n0000000000 65535 f \n"
            for (num, offset) in offsets {
                table += "\(num) 1\n" + String(format: "%010d 00000 n \n", offset)
            }
            data.append(Data((table + "trailer\n<< \(trailer) >>\n").utf8))
        }
        data.append(Data("startxref\n\(start)\n%%EOF\n".utf8))
        previous = start
    }

    private mutating func appendStream(_ number: Int, _ offsets: [(Int, Int)], trailer: String) {
        var rows = Data()
        for (_, offset) in offsets {
            rows.append(1)
            withUnsafeBytes(of: UInt32(offset).bigEndian) { rows.append(contentsOf: $0) }
            rows.append(contentsOf: [0, 0])
        }
        let index = offsets.map { "\($0.0) 1" }.joined(separator: " ")
        data.append(Data(("\(number) 0 obj\n<< /Type /XRef \(trailer) /W [1 4 2] /Index [\(index)] "
                          + "/Length \(rows.count) >>\nstream\n").utf8))
        data.append(rows)
        data.append(Data("\nendstream\nendobj\n".utf8))
    }
}
