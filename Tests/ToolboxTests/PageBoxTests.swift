// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// What a compressed scan keeps of its page beside the picture: the crop, the size on paper and
/// where its invisible words lie.
final class PageBoxTests: XCTestCase {
    private static let origin = CGPoint(x: 30, y: -40)

    /// - Parameter ghostscript: false hands the engine a copy of the source as Ghostscript's
    ///   result, so that any smaller rebuild ships.
    private func compress(_ input: URL, _ preset: CompressPreset,
                          ghostscript: Bool = true) async throws -> (outcome: RowOutcome, url: URL) {
        let output = input.deletingLastPathComponent().appendingPathComponent("out-\(UUID().uuidString).pdf")
        let runner: any GhostscriptRunning = try ghostscript
            ? GhostscriptRunner() : TestSupport.BytesRunner(bytes: Data(contentsOf: input))
        let outcome = try await CompressEngine(runner: runner).compress(input, preset: preset, to: output) { _ in }
        return (outcome, output)
    }

    /// On macOS 15 a page whose document is gone counts its characters one off.
    private var opened: [PDFDocument] = []

    private func onlyPage(_ url: URL) throws -> PDFPage {
        let document = try XCTUnwrap(PDFDocument(url: url), "nothing was delivered")
        opened.append(document)
        return try XCTUnwrap(document.page(at: 0))
    }

    private func scan(colour: Bool = false, rotation: Int = 0, overlay: String = "", font: String = "Helvetica",
                      extra: String = "") throws -> URL {
        let picture = try ShiftedPages.barsPicture(colour: colour, landscape: rotation % 180 != 0)
        return try ShiftedPages.scan(picture, origin: Self.origin, rotation: rotation, overlay: overlay,
                                     font: font, extra: extra)
    }

    // MARK: - Crop

    /// `crop` is measured from the page's own corner.
    private func cropBox(_ crop: CGRect) -> String {
        let r = crop.offsetBy(dx: Self.origin.x, dy: Self.origin.y)
        return "/CropBox [ \(r.minX) \(r.minY) \(r.maxX) \(r.maxY) ]"
    }

    private func visibleSize(_ page: PDFPage) -> CGSize {
        PDFWriter.displayedSize(mediaBox: page.bounds(for: .cropBox), rotation: page.rotation)
    }

    private func assertShowsWhatItsSourceShows(_ output: URL, _ input: URL, _ name: String) throws {
        let source = try onlyPage(input), result = try onlyPage(output)
        XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("CCITTFaxDecode".utf8)), "\(name): not rebuilt")
        XCTAssertEqual(visibleSize(result).width, visibleSize(source).width, accuracy: 0.01, name)
        XCTAssertEqual(visibleSize(result).height, visibleSize(source).height, accuracy: 0.01, name)
        for box in [PDFDisplayBox.cropBox, .mediaBox] {
            let before = MRCInvariantTests.viewerInkGrid(source, box: box)
            let after = MRCInvariantTests.viewerInkGrid(result, box: box)
            XCTAssertEqual(before.grid.isEmpty, after.grid.isEmpty, name)
            guard !before.grid.isEmpty else { continue }
            XCTAssertGreaterThan(before.ink, 0.01, "\(name): the made-up scan must show its bars")
            XCTAssertLessThan(MRCInvariantTests.gridDistance(before.grid, after.grid), 0.01, name)
        }
    }

    private static let inside = CGRect(x: 60, y: 190, width: 400, height: 510)

    func testARebuiltPageKeepsItsCropAtEveryRotation() async throws {
        for rotation in ShiftedPages.rotations {
            let input = try scan(rotation: rotation, extra: cropBox(Self.inside))
            let (_, output) = try await compress(input, .balanced, ghostscript: false)
            try assertShowsWhatItsSourceShows(output, input, "rotation \(rotation)")
        }
    }

    func testAnOddCropBoxShowsWhatItShowedBefore() async throws {
        let boxes = ["reaching outside": CGRect(x: -50, y: 300, width: 400, height: 900),
                     "larger than the page": CGRect(x: -50, y: -50, width: 900, height: 900),
                     "outside": CGRect(x: 700, y: 900, width: 100, height: 100),
                     "empty": CGRect(x: 100, y: 100, width: 0, height: 200)]
        for (name, box) in boxes {
            let input = try scan(rotation: 90, extra: cropBox(box))
            let (_, output) = try await compress(input, .balanced, ghostscript: false)
            try assertShowsWhatItsSourceShows(output, input, name)
        }
    }

    func testARebuildThatBeatsGhostscriptKeepsTheCrop() async throws {
        let input = try scan(extra: cropBox(Self.inside))
        let (_, output) = try await compress(input, .smallestSize)
        try assertShowsWhatItsSourceShows(output, input, "black and white")
    }

    func testARebuiltColourScanKeepsItsCrop() async throws {
        let input = try scan(colour: true, rotation: 270, extra: cropBox(Self.inside))
        let (outcome, output) = try await compress(input, .balanced)
        XCTAssertEqual(outcome.shippedVariant, .mrc)
        try assertShowsWhatItsSourceShows(output, input, "colour")
    }

    // MARK: - Size on paper

    func testAPageMeasuredInLargerUnitsKeepsItsSizeOnPaper() async throws {
        for colour in [false, true] {
            let input = try scan(colour: colour, extra: "/UserUnit 2")
            let (outcome, output) = try await compress(input, .smallestSize)
            XCTAssertEqual(outcome.shippedVariant, .plain)
            let page = try onlyPage(output)
            var unit: CGPDFReal = 1
            if let dictionary = page.pageRef?.dictionary { CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit) }
            XCTAssertEqual(page.bounds(for: .mediaBox).width * unit, ShiftedPages.size.width * 2, accuracy: 0.5,
                           "colour \(colour)")
        }
    }

    // MARK: - Invisible words

    /// The page's words, each with its box as the reader sees it, measured from the page's corner.
    /// Ghostscript turns a page upright, so the page's own space may differ from its source's.
    private func words(_ page: PDFPage) -> [(text: String, box: CGRect)] {
        let text = (page.string ?? "") as NSString
        let media = page.bounds(for: .mediaBox)
        let upright = CGRect(origin: .zero, size: PDFWriter.displayedSize(mediaBox: media, rotation: page.rotation))
        func turned(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(origin: PDFWriter.userPoint(displayed: CGPoint(x: x - media.minX, y: y - media.minY),
                                               mediaBox: upright, rotation: -page.rotation), size: .zero)
        }
        var found: [(text: String, box: CGRect)] = []
        for match in try! NSRegularExpression(pattern: "\\S+")
            .matches(in: text as String, range: NSRange(location: 0, length: text.length)) {
            let box = page.selection(for: match.range)?.bounds(for: page) ?? .null
            found.append((text.substring(with: match.range), turned(box.minX, box.minY).union(turned(box.maxX, box.maxY))))
        }
        return found
    }

    /// Compresses again and again, each time harder so that the result is smaller than its source.
    private func assertWordsStay(in input: URL, count: Int, rebuilt: Bool, _ name: String = "") async throws {
        let before = try words(onlyPage(input))
        XCTAssertEqual(before.count, count, "\(name): the made-up page must hold its words")
        var current = input, passes = 0
        for preset in [CompressPreset.maximumQuality, .balanced, .smallestSize] {
            let (outcome, output) = try await compress(current, preset, ghostscript: !rebuilt)
            guard case .compressed = outcome.compress else { continue }
            passes += 1
            current = output
            if rebuilt {
                XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("CCITTFaxDecode".utf8)), name)
            }
            let after = try words(onlyPage(output))
            XCTAssertEqual(after.map(\.text), before.map(\.text), "\(name), pass \(passes)")
            for (old, new) in zip(before, after) {
                let off = max(abs(old.box.minX - new.box.minX), abs(old.box.maxX - new.box.maxX),
                              abs(old.box.minY - new.box.minY), abs(old.box.maxY - new.box.maxY))
                XCTAssertLessThan(off, 0.75, "\(name), pass \(passes): \(old.text) \(old.box) is now \(new.box)")
            }
        }
        XCTAssertGreaterThanOrEqual(passes, rebuilt ? 2 : 1, name)
    }

    private func recognising(_ input: URL, rotation: Int = 0) throws -> URL {
        let lines = [("RIVER STONE BRIDGE", 0.7), ("little hill, ill fit (12.50)", 0.6), ("Wam", 0.5)]
        let layer = lines.map { text, y in
            PositionedText(text: text, boundingBox: CGRect(x: 0.1, y: y, width: 0.5, height: 0.03))
        }
        let output = input.deletingLastPathComponent().appendingPathComponent("read-\(UUID().uuidString).pdf")
        try OCREngine().append(RecognisedDocument(pageText: [0: layer], geometry: [:], pagesRecognised: 1,
                                                  pagesSkipped: 0, pageCount: 1), to: input, output: output)
        return output
    }

    private static func invisible(_ text: String, size: Double, stretch: Double = 100, at x: Double, _ y: Double,
                                  turned: Bool = false) -> String {
        "BT 3 Tr /F0 \(size) Tf \(stretch) Tz \(turned ? "0 1 -1 0" : "1 0 0 1") \(x) \(y) Tm (\(text)) Tj ET\n"
    }

    func testRecognisedWordsStayPutHoweverOftenAScanIsCompressed() async throws {
        try await assertWordsStay(in: recognising(scan()), count: 9, rebuilt: true)
    }

    func testRecognisedWordsStayPutOnATurnedPage() async throws {
        for rotation in [90, 180, 270] {
            try await assertWordsStay(in: recognising(scan(rotation: rotation)), count: 9, rebuilt: false,
                                      "rotation \(rotation)")
        }
    }

    func testRecognisedWordsStayPutOnAColourScan() async throws {
        try await assertWordsStay(in: recognising(scan(colour: true)), count: 9, rebuilt: false)
    }

    /// Other scanning software places every word by itself, in its own font.
    func testWordsPlacedByOtherSoftwareStayPut() async throws {
        let overlay = Self.invisible("RIVER", size: 11, stretch: 130, at: 90, 600)
            + Self.invisible("ill", size: 11, stretch: 70, at: 180, 600)
            + Self.invisible("mighty", size: 11, at: 200, 600)
            + Self.invisible("Wide", size: 9, at: 400, 600)
            + Self.invisible("second line of it", size: 14, at: 90, 560)
        for font in ["Times-Roman", "Courier"] {
            try await assertWordsStay(in: scan(overlay: overlay, font: font), count: 8, rebuilt: true, font)
        }
    }

    func testSidewaysWordsOnAnUprightPageStayPut() async throws {
        let overlay = Self.invisible("RIVER STONE", size: 20, at: 300, 300, turned: true)
        try await assertWordsStay(in: scan(overlay: overlay), count: 2, rebuilt: false)
    }

    func testWordsUnderTheCropAreKeptAsTheirPixelsAre() async throws {
        let overlay = Self.invisible("hidden words", size: 12, at: 90, 700)
            + Self.invisible("shown words", size: 12, at: 150, 400)
        let input = try scan(overlay: overlay, extra: cropBox(CGRect(x: 60, y: 190, width: 400, height: 400)))
        let (_, output) = try await compress(input, .balanced, ghostscript: false)
        XCTAssertEqual(try words(onlyPage(output)).map(\.text), ["shown", "words"])
        var data = try Data(contentsOf: output)
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data("/CropBox".utf8))), with: Data("/NoCrops".utf8))
        try data.write(to: output)
        XCTAssertEqual(try words(onlyPage(output)).map(\.text), ["hidden", "words", "shown", "words"])
    }
}
