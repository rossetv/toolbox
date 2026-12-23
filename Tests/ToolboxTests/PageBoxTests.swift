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

    private func scan(colour: Bool = false, origin: CGPoint = PageBoxTests.origin, rotation: Int = 0,
                      overlay: String = "", font: String = "Helvetica",
                      fontObjects: [(num: Int, body: Data)] = [], extra: String = "") throws -> URL {
        let picture = try ShiftedPages.barsPicture(colour: colour, landscape: rotation % 180 != 0)
        return try ShiftedPages.scan(picture, origin: origin, rotation: rotation, overlay: overlay,
                                     font: font, fontObjects: fontObjects, extra: extra)
    }

    // MARK: - Crop

    /// `crop` is measured from the page's own corner.
    private func cropBox(_ crop: CGRect, origin: CGPoint = PageBoxTests.origin) -> String {
        let r = crop.offsetBy(dx: origin.x, dy: origin.y)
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
        for (colour, unit) in [(false, 2.0), (true, 1.25)] {
            let input = try scan(colour: colour, extra: "/UserUnit \(unit)")
            let (outcome, output) = try await compress(input, .balanced)
            XCTAssertEqual(outcome.shippedVariant, colour ? .mrc : .plain)
            let page = try onlyPage(output)
            var kept: CGPDFReal = 1
            if let dictionary = page.pageRef?.dictionary { CGPDFDictionaryGetNumber(dictionary, "UserUnit", &kept) }
            XCTAssertEqual(page.bounds(for: .mediaBox).width * kept, ShiftedPages.size.width * unit, accuracy: 0.5)

            // The sharp layer: its pixels over the inches the page really measures.
            let text = String(decoding: try Data(contentsOf: output), as: UTF8.self)
            let height = try XCTUnwrap(text.range(of: "/Rows [0-9]+", options: .regularExpression), "not rebuilt")
            let rows = try XCTUnwrap(Double(text[height].dropFirst(6)))
            XCTAssertGreaterThanOrEqual(rows / (11 * unit), CompressEngine.minBilevelDPI, "colour \(colour)")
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

    /// Readers may list the words in another order, so each is matched with the nearest of its name.
    private func assertSamePlaces(_ before: [(text: String, box: CGRect)], _ after: [(text: String, box: CGRect)],
                                  _ name: String) {
        XCTAssertEqual(after.map(\.text).sorted(), before.map(\.text).sorted(), name)
        for old in before {
            let off = after.filter { $0.text == old.text }.map { new in
                max(abs(old.box.minX - new.box.minX), abs(old.box.maxX - new.box.maxX),
                    abs(old.box.minY - new.box.minY), abs(old.box.maxY - new.box.maxY))
            }.min()
            XCTAssertLessThan(off ?? .infinity, 0.75, "\(name): \(old.text) \(old.box) moved")
        }
    }

    /// Compresses again and again, each time harder so that the result is smaller than its source.
    private func assertWordsStay(in input: URL, where source: URL? = nil, count: Int, rebuilt: Bool,
                                 _ name: String = "") async throws {
        let before = try words(onlyPage(source ?? input))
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
            assertSamePlaces(before, try words(onlyPage(output)), "\(name), pass \(passes)")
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

    /// - Parameter angle: the way the text reads, counter-clockwise from the page's bottom edge.
    private static func invisible(_ text: String, size: Double, stretch: Double = 100, at x: Double, _ y: Double,
                                  angle: Int = 0) -> String {
        let matrix = [0: "1 0 0 1", 90: "0 1 -1 0", 180: "-1 0 0 -1", 270: "0 -1 1 0"][angle] ?? ""
        return "BT 3 Tr /F0 \(size) Tf \(stretch) Tz \(matrix) \(x) \(y) Tm (\(text)) Tj ET\n"
    }

    func testRecognisedWordsStayPutHoweverOftenAScanIsCompressed() async throws {
        try await assertWordsStay(in: recognising(scan()), count: 9, rebuilt: true)
    }

    func testRecognisedWordsStayPutOnATurnedPage() async throws {
        for rotation in [90, 180, 270] {
            try await assertWordsStay(in: recognising(scan(rotation: rotation)), count: 9, rebuilt: true,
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

    func testLinesReadingOtherWaysStayPut() async throws {
        let overlay = Self.invisible("plain line", size: 12, at: 90, 650)
            + Self.invisible("RIVER STONE", size: 14, at: 300, 300, angle: 90)
            + Self.invisible("margin note", size: 10, stretch: 80, at: 560, 500, angle: 270)
            + Self.invisible("over turned", size: 12, at: 400, 200, angle: 180)
            + Self.invisible("7", size: 12, at: 330, 20)
        for rotation in [0, 90] {
            try await assertWordsStay(in: scan(rotation: rotation, overlay: overlay), count: 9, rebuilt: true,
                                      "rotation \(rotation)")
        }
    }

    func testATextLayerWrittenTwiceIsKeptOnceInItsPlace() async throws {
        let layer = Self.invisible("RIVER STONE BRIDGE", size: 14, at: 90, 650)
            + Self.invisible("second line of it", size: 12, at: 90, 600)
        try await assertWordsStay(in: scan(overlay: layer + layer), where: scan(overlay: layer), count: 7,
                                  rebuilt: true)
    }

    // MARK: - Invisible words on a cropped page

    /// The words of the page with its crop taken off. The other name has as many letters, so nothing
    /// in the file moves.
    private func allWords(_ url: URL) throws -> [(text: String, box: CGRect)] {
        var data = try Data(contentsOf: url)
        while let entry = data.range(of: Data("/CropBox".utf8)) {
            data.replaceSubrange(entry, with: Data("/NoCrops".utf8))
        }
        let copy = url.deletingLastPathComponent().appendingPathComponent("whole-\(UUID().uuidString).pdf")
        try data.write(to: copy)
        return try words(onlyPage(copy))
    }

    func testWordsStayPutWhereverThePageStarts() async throws {
        for rotation in ShiftedPages.rotations {
            for origin in [CGPoint(x: 300, y: 200), CGPoint(x: -30, y: -40)] {
                for cropped in [false, true] {
                    let crop = cropped ? cropBox(Self.inside, origin: origin) : ""
                    let input = try recognising(scan(origin: origin, rotation: rotation, extra: crop))
                    let (_, output) = try await compress(input, .smallestSize, ghostscript: false)
                    let name = "rotation \(rotation), origin \(origin), cropped \(cropped)"
                    XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("CCITTFaxDecode".utf8)), name)
                    let before = try allWords(input)
                    XCTAssertEqual(before.count, 9, name)
                    assertSamePlaces(before, try allWords(output), name)
                }
            }
        }
    }

    /// An empty font, as text recognition tools embed it: every character is one blank glyph, and
    /// only the Unicode map tells what it stands for.
    private static let blankFont = "AAEAAAAKAIAAAwAgT1MvMlPiUt8AAACsAAAAYGNtYXAADAAzAAABDAAAACxnbHlmAAAAAAAAATgAAAAEaGVhZIbli9IAAAE8AAAA"
        + "NmhoZWEFFgEvAAABdAAAACRobXR4A+gAAAAAAZgAAAAIbG9jYQAAAAAAAAGgAAAABm1heHAAAwAAAAABqAAAACBuYW1lAeISfAAA"
        + "AcgAAABIcG9zdAADAAEAAAIQAAAAIAADAfQBkAAFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        + "AAAAAABOT05FAEAAAP//AyD/OAAAAyAAyAAAAAAAAAAAAAAAAAAAACAAAAAAAAEAAwABAAAADAAEACAAAAAEAAQAAQAAAAD//wAA"
        + "AAD//wABAAEAAAAAAAAAAAABAAAAAQAAJdtHzV8PPPUAAwPoAAAAAAAAAAAAAAAAAAAAAAAAAAAB9AMgAAAACAACAAAAAAAAAAEA"
        + "AAMg/zgAAAH0AAAAAAH0AAEAAAAAAAAAAAAAAAAAAAACAfQAAAH0AAAAAAAAAAAAAAABAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAA"
        + "AAAAAAAAAAAABAA2AAMAAQQJAAEAEgAAAAMAAQQJAAIAEgAAAAMAAQQJAAQAEgAAAAMAAQQJAAYAEgAAAEcAbAB5AHAAaABMAGUA"
        + "cwBzAAMAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAA="

    static func blankFontObjects(embedded: Bool) throws -> [(num: Int, body: Data)] {
        let map = """
        /CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def 1 begincodespacerange <0000> <FFFF> endcodespacerange
        1 beginbfrange <0000> <FFFF> <0000> endbfrange endcmap end end
        """
        let glyphs = Data((0..<65536).flatMap { _ in [UInt8(0), 1] })
        let file = try XCTUnwrap(Data(base64Encoded: blankFont))
        return [
            Fixtures.rawObject(6, "<< /Type /Font /Subtype /Type0 /BaseFont /GlyphLess /Encoding /Identity-H "
                + "/DescendantFonts [ 7 0 R ] /ToUnicode 8 0 R >>"),
            Fixtures.rawObject(7, "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /GlyphLess /DW 500 "
                + "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> "
                + "/FontDescriptor 9 0 R /CIDToGIDMap 10 0 R >>"),
            Fixtures.rawStream(8, body: Data(map.utf8)),
            Fixtures.rawObject(9, "<< /Type /FontDescriptor /FontName /GlyphLess /Flags 5 /FontBBox [ 0 0 500 1000 ] "
                + "/ItalicAngle 0 /Ascent 1000 /Descent -1 /CapHeight 1000 /StemV 80 "
                + (embedded ? "/FontFile2 11 0 R " : "") + ">>"),
            Fixtures.rawStream(10, body: glyphs),
            Fixtures.rawStream(11, body: file, extraKeys: "/Length1 \(file.count)"),
        ]
    }

    /// A word in the blank font, `width` points wide.
    private func blank(_ word: String, width: Double, at x: Double, _ y: Double) -> String {
        let codes = (word + " ").utf16.map { String(format: "%04X", $0) }.joined()
        let stretch = width / (Double(word.utf16.count) * 5) * 100
        return "BT 3 Tr 1 0 0 1 \(x) \(y) Tm /F0 10 Tf \(stretch) Tz [ <\(codes)> ] TJ ET\n"
    }

    func testWordsInABlankFontStayPut() async throws {
        let overlay = blank("hidden", width: 40, at: 90, 700) + blank("RIVER", width: 38, at: 150, 400)
            + blank("little", width: 22, at: 194, 400) + blank("stone", width: 27, at: 150, 380)
        for embedded in [true, false] {
            for cropped in [false, true] {
                let name = "embedded \(embedded), cropped \(cropped)"
                let crop = cropped ? cropBox(CGRect(x: 60, y: 190, width: 400, height: 400)) : ""
                let input = try scan(overlay: overlay, fontObjects: Self.blankFontObjects(embedded: embedded),
                                     extra: crop)
                let before = try words(onlyPage(input))
                XCTAssertEqual(before.count, cropped ? 3 : 4, "\(name): the made-up page must hold its words")
                let (_, output) = try await compress(input, .balanced, ghostscript: false)
                XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("CCITTFaxDecode".utf8)), name)
                assertSamePlaces(before, try words(onlyPage(output)), name)
                XCTAssertTrue(try allWords(output).allSatisfy { ["hidden", "RIVER", "little", "stone"].contains($0.text) }, name)
            }
        }
    }

    // MARK: - Characters outside Latin-1

    private static let otherWords = ["\u{201C}RIVER\u{201D}", "stone\u{2014}bridge", "\u{20AC}12\u{2026}", "na\u{EF}ve",
                                     "\u{153}uvre\u{2019}s", "\u{17D}i\u{17E}ek", "\u{440}\u{435}\u{43A}\u{430}", "\u{6A4B}\u{6881}"]

    private func scanOfOtherWords(_ words: [String] = PageBoxTests.otherWords) throws -> URL {
        let overlay = words.enumerated().map { index, word in
            blank(word, width: 50, at: index % 2 == 0 ? 90 : 143, 650 - Double(index / 2) * 30)
        }.joined()
        return try scan(overlay: overlay, fontObjects: Self.blankFontObjects(embedded: true))
    }

    func testCharactersOutsideLatinOneStayPutAndDoNotStopARebuild() async throws {
        let input = try scanOfOtherWords()
        XCTAssertEqual(try words(onlyPage(input)).map(\.text), Self.otherWords, "the made-up page must hold its words")
        try await assertWordsStay(in: input, count: Self.otherWords.count, rebuilt: true)
    }

    /// Ghostscript reads the rebuilt page twice over: when it is compressed again, and as text.
    func testOtherReadersFindCharactersOutsideLatinOne() async throws {
        let (_, output) = try await compress(scanOfOtherWords(), .balanced, ghostscript: false)
        let rebuilt = try XCTUnwrap(PDFDocument(url: output))
        for word in Self.otherWords {
            XCTAssertEqual(rebuilt.findString(word, withOptions: .literal).count, 1, word)
        }

        let folder = output.deletingLastPathComponent().canonical, source = output.canonical
        func run(_ device: String, to name: String) async throws -> URL {
            let result = folder.appendingPathComponent(name)
            let end = try await GhostscriptRunner().run(
                arguments: ["-sDEVICE=\(device)", "-sOutputFile=\(result.path)", source.path],
                readPaths: [source], writePaths: [folder], onProgress: nil)
            XCTAssertEqual(end.exitCode, 0, end.stderr)
            return result
        }
        let rewritten = try await run("pdfwrite", to: "rewritten.pdf")
        assertSamePlaces(try words(onlyPage(output)), try words(onlyPage(rewritten)), "Ghostscript's copy")
        let text = try await String(contentsOf: run("txtwrite", to: "read.txt"), encoding: .utf8)
        for word in Self.otherWords { XCTAssertTrue(text.contains(word), "\(word) in \(text)") }
    }

    /// The scan is left to Ghostscript, here a copy of it, which saves nothing.
    func testTextThatCannotBeWrittenAgainIsNotGuessed() async throws {
        for word in ["\u{5D2}\u{5E9}\u{5E8}", "lost\u{FFFD}letter"] {
            let (outcome, output) = try await compress(scanOfOtherWords(["RIVER", word]), .balanced, ghostscript: false)
            guard case .noGain = outcome.compress else { return XCTFail("\(word): \(outcome)") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), word)
        }
    }
}
