// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Adding text to files of many kinds, sound and damaged: each ends up whole, or is refused.
final class DamagedPDFTests: XCTestCase {

    func testEveryKindOfSoundFileGetsItsTextWhole() throws {
        for kind in try MadeUpPDFs.sound() { try assertGetsItsTextWhole(kind) }
    }

    func testEveryDamagedFileThatMacOSRepairsGetsItsTextWhole() throws {
        for kind in try MadeUpPDFs.repairable() { try assertGetsItsTextWhole(kind) }
    }

    func testEveryFileThatWouldLoseSomethingIsRefusedAndNothingIsLeft() throws {
        for kind in try MadeUpPDFs.refused() {
            let file = try write(kind.data)
            let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")
            XCTAssertThrowsError(try addText(to: file, output: output, kind), kind.name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path),
                           ["source.pdf"], kind.name)
            XCTAssertEqual(try Data(contentsOf: file), kind.data, kind.name)
        }
    }

    /// Its hint table is wrong as well, so its pages are read in another order until it grows.
    func testALinearisedFileGetsItsTextWhole() throws {
        let data = try Data(contentsOf: Fixtures.wrongPageOrderPDF())
        try assertGetsItsTextWhole(MadeUpPDFs.Kind(name: "linearised", data: data, pages: [3, 4], pageCount: 6))
    }

    func testAFileThatToolboxAlreadyGaveTextGetsMore() throws {
        let kinds = try MadeUpPDFs.sound().filter { $0.name.contains("shared") || $0.name.contains("inherited") }
        XCTAssertFalse(kinds.isEmpty)
        for kind in kinds {
            let first = try assertGetsItsTextWhole(kind)
            let again = MadeUpPDFs.Kind(name: kind.name + ", again", data: try Data(contentsOf: first), pages: [4])
            try assertGetsItsTextWhole(again)
        }
    }

    /// Its first group holds a page more than it counts, so PDFKit's page 3 is not the tree's.
    func testTextIsNotPutOnAnotherPageThanTheOneItWasReadFrom() throws {
        let file = try Fixtures.miscountedGroupPDF()
        let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")

        let fourth = MadeUpPDFs.Kind(name: "", data: Data(), pages: [3], pageCount: 5)
        if #available(macOS 26, *) {
            XCTAssertThrowsError(try addText(to: file, output: output, fourth))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        } else {
            // Here PDFKit follows the tree's order, so its page 3 is the one the text was read from.
            let other = file.deletingLastPathComponent().appendingPathComponent("fourth.pdf")
            try addText(to: file, output: other, fourth)
            XCTAssertEqual(PDFDocument(url: other)?.page(at: 3)?.string?.contains("Invoice3"), true)
        }

        try addText(to: file, output: output, .init(name: "", data: Data(), pages: [0], pageCount: 5))
        XCTAssertEqual(PDFDocument(url: output)?.page(at: 0)?.string?.contains("Invoice"), true)
    }

    /// It opens without a password, but what the update adds would have to be encrypted too.
    func testAFileEncryptedWithoutAPasswordToOpenItIsRefused() throws {
        let source = try XCTUnwrap(PDFDocument(data: MadeUpPDFs.write().data))
        let file = try write(Data())
        XCTAssertTrue(source.write(to: file, withOptions: [.ownerPasswordOption: "owner"]))
        XCTAssertEqual(PDFDocument(url: file).map { $0.isEncrypted && !$0.isLocked }, true)
        let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")

        XCTAssertThrowsError(try addText(to: file, output: output, .init(name: "encrypted", data: Data()))) {
            XCTAssertEqual($0.localizedDescription, OCRError.validationFailed.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testAnAttachmentOf201MegabytesIsKept() throws {
        var data = Data("%PDF-1.7\n".utf8)
        let size = 201_000_000
        data.append(Data("5 0 obj\n<< /Type /EmbeddedFile /Length \(size) >>\nstream\n".utf8))
        data.append(Data(count: size))
        data.append(Data("\nendstream\nendobj\n".utf8))
        let objects = MadeUpPDFs.document(pages: 1).filter { $0.0 != 5 }
        var offsets = [(5, 9)]
        for (num, body) in objects {
            offsets.append((num, data.count))
            data.append(Data("\(num) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let start = data.count
        data.append(Data((RevisedPDF.table(offsets) + "trailer\n<< /Size 20 /Root 1 0 R \(MadeUpPDFs.trailer) >>\n"
                          + "startxref\n\(start)\n%%EOF\n").utf8))
        let file = try write(data)
        let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")

        try addText(to: file, output: output, .init(name: "large", data: Data(), pages: [0], pageCount: 1))

        XCTAssertEqual(PDFDocument(url: output)?.attachedFileCount, 1)
    }

    /// The identifiers link a file to its other versions.
    func testTheIdentifiersOfTheFileAreKept() throws {
        for kind in [try MadeUpPDFs.write().data, try MadeUpPDFs.write(asStream: 90).data] {
            let output = try assertGetsItsTextWhole(.init(name: "identifiers", data: kind))
            let document = try XCTUnwrap(CGPDFDocument(output as CFURL))
            let identifiers = try XCTUnwrap(document.fileIdentifier)
            var first: CGPDFStringRef?
            XCTAssertTrue(CGPDFArrayGetString(identifiers, 0, &first))
            withExtendedLifetime(document) {
                XCTAssertEqual(first.flatMap(CGPDFStringCopyTextString) as String?, "made")
            }
        }
    }

    // MARK: files updated with an attached PDF, whose own words look like the file's

    func testADamagedUpdatedFileKeepsItsNewestCatalogAndAttachment() throws {
        let data = try updatedWithAttachment("plain text") + MadeUpPDFs.wrongStart
        try assertGetsItsTextWhole(.init(name: "updated", data: data, pages: [0], pageCount: 1))
    }

    /// Without its tables macOS itself may read such a file from the attached one's trailer.
    func testADamagedFileWithATrailerInItsAttachmentIsWholeOrRefused() throws {
        for streams in [false, true] {
            let data = try updatedWithAttachment("%PDF-1.4\ntrailer\n<< /Root 1 0 R >>\n%%EOF", streams: streams)
                + MadeUpPDFs.wrongStart
            let file = try write(data)
            let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")
            do {
                try addText(to: file, output: output, .init(name: "", data: data, pages: [0], pageCount: 1))
                XCTAssertEqual(try WholeFileCheck.losses(from: file, in: output), [])
            } catch {
                XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            }
        }
    }

    /// A 300 point page, updated with a new catalog that shows a 400 point one and attaches a file.
    private func updatedWithAttachment(_ attached: String, streams: Bool = false) throws -> Data {
        var pdf = RevisedPDF()
        try pdf.add([(1, "<< /Type /Catalog /Pages 2 0 R >>"),
                     (2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                     (3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] >>")],
                    root: 1, asStream: streams ? 4 : nil)
        try pdf.add([(6, "<< /Type /Catalog /Pages 7 0 R /Names << /EmbeddedFiles "
                      + "<< /Names [(a.pdf) 9 0 R] >> >> >>"),
                     (7, "<< /Type /Pages /Kids [8 0 R] /Count 1 >>"),
                     (8, "<< /Type /Page /Parent 7 0 R /MediaBox [0 0 400 400] >>"),
                     (9, "<< /Type /Filespec /F (a.pdf) /EF << /F 10 0 R >> >>"),
                     (10, "<< /Length \(attached.utf8.count) >>\nstream\n\(attached)\nendstream")],
                    root: 6, asStream: streams ? 11 : nil)
        return pdf.data
    }

    // MARK: time

    /// Reading on past an object that never closes would take four times as long for twice as many.
    func testTwiceAsManyUnclosedObjectsTakeTwiceAsLong() throws {
        func bytes(_ count: Int, _ body: String) -> [UInt8] {
            Array((0..<count).map { "\($0 + 10) 0 obj\n\(body)\nendobj\n" }.joined().utf8)
        }
        for body in ["<< /Type /ObjStm /A [ 1 2 >>\nstream\nabc\nendstream", "<< /Type /ObjStm /B << /C 1 >>",
                     "<< /Type /ObjStm /N 1 >>\nstream\nabc"] {
            func time(_ count: Int) throws -> Duration {
                let bytes = bytes(count, body)
                return try (0..<3).map { _ in
                    try ContinuousClock().measure {
                        let index = try PDFWriter.indexObjects(bytes)
                        _ = try? PDFWriter.findRoot(bytes, objects: index)
                    }
                }.min()!
            }
            XCTAssertLessThan(try time(4000) / time(1000), 8, body)
        }
    }

    /// Through the writer and the guard alone: looking up every page of so long a file takes PDFKit
    /// half a minute.
    func testTwentyThousandPagesGetTheirTextWhole() throws {
        let sound = try MadeUpPDFs.write(MadeUpPDFs.document(pages: 20_000)).data
        for data in [sound, sound + MadeUpPDFs.wrongStart] {
            let file = try write(data)
            let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")
            let source = try XCTUnwrap(PDFDocument(url: file))
            let box = CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.1)
            var text: [Int: [PositionedText]] = [:], geometry: [Int: PageGeometry] = [:]
            for index in [0, 9999, 19_999] {
                let page = try XCTUnwrap(source.page(at: index))
                text[index] = [PositionedText(text: "Invoice", boundingBox: box)]
                geometry[index] = PageGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: 0)
            }

            let added = try PDFWriter().appendTextLayer(to: file, output: output, pageText: text, geometry: geometry)

            let result = try XCTUnwrap(PDFDocument(url: output))
            let pages = try added.digests.map { index, digest in
                (index, AddedTextGuard.Page(source: try XCTUnwrap(source.page(at: index)?.pageRef?.dictionary), text: digest))
            }
            XCTAssertTrue(try AddedTextGuard.isWhole(XCTUnwrap(result.documentRef), addedTo: XCTUnwrap(source.documentRef),
                                                     pages: Dictionary(uniqueKeysWithValues: pages), font: added.font))
            XCTAssertEqual(result.page(at: 19_999)?.string?.contains("Invoice"), true)
        }
    }

    // MARK: helpers

    private func write(_ data: Data) throws -> URL {
        let file = try Fixtures.uniqueURL("source.pdf")
        try data.write(to: file)
        return file
    }

    private func addText(to file: URL, output: URL, _ kind: MadeUpPDFs.Kind) throws {
        let text = Dictionary(uniqueKeysWithValues: kind.pages.map {
            ($0, [PositionedText(text: "Invoice\($0)", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.4, height: 0.1))])
        })
        try OCREngine().append(RecognisedDocument(pageText: text, geometry: [:], pagesRecognised: text.count,
                                                  pagesSkipped: 0, pageCount: kind.pageCount),
                               to: file, output: output)
    }

    @discardableResult
    private func assertGetsItsTextWhole(_ kind: MadeUpPDFs.Kind) throws -> URL {
        let file = try write(kind.data)
        let output = file.deletingLastPathComponent().appendingPathComponent("searchable.pdf")
        do {
            try addText(to: file, output: output, kind)
        } catch {
            XCTFail("\(kind.name): \(error)")
            return output
        }
        XCTAssertEqual(try WholeFileCheck.losses(from: file, in: output), [], kind.name)
        let result = try XCTUnwrap(PDFDocument(url: output))
        for page in kind.pages {
            XCTAssertEqual(result.page(at: page)?.string?.contains("Invoice\(page)"), true, "\(kind.name), page \(page)")
        }
        return output
    }
}

/// Compares two files by what PDFKit shows of them, page by page. Slow, and apart from the check the
/// app makes: the two share no code, so that they do not share a mistake.
enum WholeFileCheck {

    static func losses(from source: URL, in result: URL) throws -> [String] {
        // One byte more, as a linearised file's hints count only while its length is what it says.
        guard let before = PDFDocument(data: try Data(contentsOf: source) + Data("\n".utf8)),
              let after = PDFDocument(url: result) else { return ["cannot be opened"] }
        guard before.pageCount == after.pageCount else { return ["\(after.pageCount) pages of \(before.pageCount)"] }
        var losses: [String] = []
        for index in 0..<before.pageCount {
            guard let page = before.page(at: index), let kept = after.page(at: index) else {
                losses.append("page \(index) is missing")
                continue
            }
            if notes(page) != notes(kept) { losses.append("fields or notes on page \(index)") }
            if picture(page) != picture(kept) { losses.append("look of page \(index)") }
        }
        if Fixtures.attachedText(in: source) != Fixtures.attachedText(in: result) { losses.append("attachment") }
        for key in [PDFDocumentAttribute.titleAttribute, .authorAttribute]
        where before.documentAttributes?[key] as? String != after.documentAttributes?[key] as? String {
            losses.append(key.rawValue)
        }
        if before.outlineRoot?.child(at: 0)?.label != after.outlineRoot?.child(at: 0)?.label { losses.append("outline") }
        return losses
    }

    private static func notes(_ page: PDFPage) -> [String] {
        page.annotations.map {
            "\($0.type ?? "") \($0.bounds) \($0.fieldName ?? "") \($0.widgetStringValue ?? "") \($0.contents ?? "")"
        }
    }

    private static func picture(_ page: PDFPage) -> Data? {
        let box = page.bounds(for: .mediaBox)
        let width = Int(box.width / 2), height = Int(box.height / 2)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: 0.5, y: 0.5)
        page.draw(with: .mediaBox, to: context)
        return context.data.map { Data(bytes: $0, count: width * height) }
    }
}
