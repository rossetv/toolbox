// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Pages whose media box does not start at 0,0, as scanners and cropping tools write them.
enum ShiftedPages {
    static let size = CGSize(width: 612, height: 792)
    static let origins = [CGPoint.zero, CGPoint(x: 30, y: -40), CGPoint(x: -300, y: -200),
                          CGPoint(x: 900, y: 1200)]
    static let rotations = [0, 90, 180, 270]

    /// Four grey quadrants, as fractions of white: top left, top right, bottom right, bottom left.
    static let greys = [0.1, 0.35, 0.6, 0.85]

    static func quadrants(origin: CGPoint, rotation: Int, crop: CGRect? = nil) throws -> URL {
        let w = size.width / 2, h = size.height / 2
        let corners = [(0, h), (w, h), (w, 0), (0, 0)]
        let content = zip(greys, corners).map { grey, corner in
            "\(grey) g \(origin.x + corner.0) \(origin.y + corner.1) \(w) \(h) re f"
        }.joined(separator: "\n")
        return try page(origin: origin, rotation: rotation, crop: crop, content: content)
    }

    static func blank(origin: CGPoint, rotation: Int) throws -> URL {
        try page(origin: origin, rotation: rotation, crop: nil, content: "")
    }

    /// One page that is a single picture, placed so that a viewer shows `picture` upright.
    /// `overlay` is drawn after it with the font `/F0`, which is object 6 when `fontObjects` are given, and `extra` goes into the page's dictionary.
    static func scan(_ picture: CGImage, origin: CGPoint, rotation: Int, overlay: String = "",
                     font: String = "Helvetica", fontObjects: [(num: Int, body: Data)] = [],
                     extra: String = "") throws -> URL {
        let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(picture, quality: 0.95))
        let m = placement(origin: origin, rotation: rotation)
        return try page(origin: origin, rotation: rotation, crop: nil,
                        content: "q \(m.a) \(m.b) \(m.c) \(m.d) \(m.tx) \(m.ty) cm /Im0 Do Q \(overlay)",
                        font: font, fontObjects: fontObjects, extra: extra, image: Fixtures.rawStream(5, body: jpeg.data, extraKeys: "/Type /XObject /Subtype /Image "
                            + "/Width \(picture.width) /Height \(picture.height) /ColorSpace /DeviceRGB "
                            + "/BitsPerComponent 8 /Filter /DCTDecode"))
    }

    /// Takes the unit square, as the reader sees it, to where it lies on the unrotated page.
    static func placement(origin: CGPoint, rotation: Int) -> CGAffineTransform {
        let w = size.width, h = size.height, x = origin.x, y = origin.y
        switch rotation {
        case 90: return CGAffineTransform(a: 0, b: h, c: -w, d: 0, tx: x + w, ty: y)
        case 180: return CGAffineTransform(a: -w, b: 0, c: 0, d: -h, tx: x + w, ty: y + h)
        case 270: return CGAffineTransform(a: 0, b: -h, c: w, d: 0, tx: x, ty: y + h)
        default: return CGAffineTransform(a: w, b: 0, c: 0, d: h, tx: x, ty: y)
        }
    }

    /// Bars standing in for text, all in the top half and short of the right edge, so a page
    /// that is shifted or turned never looks like itself.
    static func barsPicture(colour: Bool, landscape: Bool) throws -> CGImage {
        try picture(colour: colour, landscape: landscape) { bitmap, width, height in
            var y = height - 160
            while y > height / 2 {
                var x: CGFloat = 100, step = 0
                while x < width * 0.7 {
                    let bar = CGFloat(18 + (step * 7) % 26)
                    bitmap.fill(CGRect(x: x, y: y, width: bar, height: 12))
                    x += bar + 10
                    step += 1
                }
                y -= colour ? 84 : 44
            }
        }
    }

    /// Where `addingWords` puts its line, as fractions of the page the reader sees.
    static let wordsBox = CGRect(x: 0.1, y: 0.7, width: 0.5, height: 0.03)

    static func addingWords(to input: URL) throws -> URL {
        let output = input.deletingLastPathComponent().appendingPathComponent("words-\(UUID().uuidString).pdf")
        let words = PositionedText(text: "RIVER STONE BRIDGE", boundingBox: wordsBox)
        try OCREngine().append(RecognisedDocument(pageText: [0: [words]], geometry: [:], pagesRecognised: 1,
                                                  pagesSkipped: 0, pageCount: 1),
                               to: input, output: output)
        return output
    }

    private static func picture(colour: Bool, landscape: Bool,
                                ink: (CGContext, CGFloat, CGFloat) -> Void) throws -> CGImage {
        let width = landscape ? 2200 : 1700, height = landscape ? 1700 : 2200
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(colour ? CGColor(red: 0.97, green: 0.96, blue: 0.92, alpha: 1)
                                   : CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.setFillColor(colour ? CGColor(red: 0.05, green: 0.08, blue: 0.35, alpha: 1)
                                   : CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ink(bitmap, CGFloat(width), CGFloat(height))
        return try XCTUnwrap(bitmap.makeImage())
    }

    private static func page(origin: CGPoint, rotation: Int, crop: CGRect?, content: String,
                             font: String = "Helvetica", fontObjects: [(num: Int, body: Data)] = [],
                             extra: String = "",
                             image: (num: Int, body: Data)? = nil) throws -> URL {
        func box(_ r: CGRect) -> String { "[ \(r.minX) \(r.minY) \(r.maxX) \(r.maxY) ]" }
        let cropBox = crop.map { " /CropBox \(box($0.offsetBy(dx: origin.x, dy: origin.y)))" } ?? ""
        let f0 = fontObjects.isEmpty
            ? "<< /Type /Font /Subtype /Type1 /BaseFont /\(font) /Encoding /WinAnsiEncoding >>" : "6 0 R"
        let resources = image == nil ? "<< >>" : "<< /XObject << /Im0 5 0 R >> /Font << /F0 \(f0) >> >>"
        var objects = [
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox \(box(CGRect(origin: origin, size: size)))"
                + "\(cropBox) /Rotate \(rotation) /Contents 4 0 R /Resources \(resources) \(extra) >>"),
            Fixtures.rawStream(4, body: Data(content.utf8)),
        ]
        if let image { objects.append(image) }
        objects += fontObjects
        return try Fixtures.rawPDF(objects, root: 1, name: "shifted-\(UUID().uuidString).pdf")
    }
}

final class PageOriginTests: XCTestCase {
    private func greyLevels(of image: CGImage) throws -> [[Double]] {
        let width = image.width, height = image.height
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        return (0..<height).map { y in (0..<width).map { Double(pixels[y * width + $0]) / 255 } }
    }

    /// The grey just inside every corner of every quadrant, in the order of `ShiftedPages.greys`,
    /// so a page moved by a few hundredths of its size reads differently.
    private func corners(of image: CGImage) throws -> [Double] {
        let levels = try greyLevels(of: image)
        let quadrants: [(left: Double, top: Double)] = [(0, 0), (0.5, 0), (0.5, 0.5), (0, 0.5)]
        let insets: [(x: Double, y: Double)] = [(0.03, 0.03), (0.47, 0.03), (0.47, 0.47), (0.03, 0.47)]
        var found: [Double] = []
        for quadrant in quadrants {
            for inset in insets {
                let row = Int((quadrant.top + inset.y) * Double(image.height))
                let column = Int((quadrant.left + inset.x) * Double(image.width))
                found.append(levels[row][column])
            }
        }
        return found
    }

    /// The box around everything drawn, as fractions of the page from its bottom left.
    private func inkBox(of image: CGImage) throws -> CGRect {
        let levels = try greyLevels(of: image)
        let rows = levels.indices.filter { y in levels[y].contains { $0 < 0.6 } }
        let columns = levels[0].indices.filter { x in levels.contains { $0[x] < 0.6 } }
        let left = try XCTUnwrap(columns.first, "nothing is drawn"), right = try XCTUnwrap(columns.last)
        let top = try XCTUnwrap(rows.first), bottom = try XCTUnwrap(rows.last)
        let width = CGFloat(image.width), height = CGFloat(image.height)
        return CGRect(x: CGFloat(left) / width, y: 1 - CGFloat(bottom + 1) / height,
                      width: CGFloat(right + 1 - left) / width, height: CGFloat(bottom + 1 - top) / height)
    }

    private func thumbnail(of page: PDFPage, rotation: Int) throws -> CGImage {
        let size = rotation % 180 == 0 ? ShiftedPages.size : CGSize(width: 792, height: 612)
        return try XCTUnwrap(page.thumbnail(of: size, for: .mediaBox)
            .cgImage(forProposedRect: nil, context: nil, hints: nil))
    }

    private func assertShowsQuadrants(_ image: CGImage, rotation: Int, _ message: String) throws {
        let turned = (0..<4).map { ShiftedPages.greys[($0 + 4 - rotation / 90) % 4] }
        let expected = turned.flatMap { Array(repeating: $0, count: 4) }
        let found = try corners(of: image)
        XCTAssertTrue(zip(found, expected).allSatisfy { abs($0 - $1) < 0.08 },
                      "\(message): \(found.map { ($0 * 100).rounded() / 100 })")
    }

    private func forEachPage(_ check: (PDFPage, Int, String) throws -> Void) throws {
        for rotation in ShiftedPages.rotations {
            for origin in ShiftedPages.origins {
                for crop in [nil, CGRect(x: 60, y: 90, width: 400, height: 500)] {
                    let url = try ShiftedPages.quadrants(origin: origin, rotation: rotation, crop: crop)
                    try check(XCTUnwrap(PDFDocument(url: url)?.page(at: 0)), rotation,
                              "origin \(origin), rotation \(rotation), cropped \(crop != nil)")
                }
            }
        }
    }

    func testAPageIsDrawnWholeWhereverItsBoxStarts() throws {
        try forEachPage { page, rotation, name in
            let image = try PDFService().render(page, maxDimension: 400)
            try assertShowsQuadrants(image, rotation: rotation, name)
        }
    }

    /// Text recognition and the row previews draw with `thumbnail`.
    func testAThumbnailShowsAPageWholeWhereverItsBoxStarts() throws {
        try forEachPage { page, rotation, name in
            try assertShowsQuadrants(thumbnail(of: page, rotation: rotation), rotation: rotation, name)
        }
    }

    /// The found text is invisible; drawn visibly instead, it shows where a reader would select it.
    func testFoundTextLiesOnItsWordsWhereverThePageStarts() throws {
        for rotation in ShiftedPages.rotations {
            for origin in ShiftedPages.origins {
                let output = try ShiftedPages.addingWords(to: ShiftedPages.blank(origin: origin, rotation: rotation))
                var data = try Data(contentsOf: output)
                data.replaceSubrange(try XCTUnwrap(data.range(of: Data("3 Tr".utf8))), with: Data("0 Tr".utf8))
                let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
                let found = try inkBox(of: thumbnail(of: page, rotation: rotation))
                let place = ShiftedPages.wordsBox, name = "origin \(origin), rotation \(rotation): \(found)"
                XCTAssertEqual(found.minX, place.minX, accuracy: 0.02, name)
                XCTAssertEqual(found.minY, place.minY, accuracy: 0.01, name)
                XCTAssertLessThan(found.maxY, place.maxY + 0.01, name)
                XCTAssertEqual(found.maxX, place.maxX, accuracy: 0.15, name)
            }
        }
    }
}

final class PageOriginCompressTests: XCTestCase {
    private func compress(_ input: URL, _ preset: CompressPreset) async throws -> (outcome: RowOutcome, page: PDFPage) {
        let output = input.deletingLastPathComponent().appendingPathComponent("out-\(UUID().uuidString).pdf")
        let outcome = try await CompressEngine(runner: GhostscriptRunner())
            .compress(input, preset: preset, to: output) { _ in }
        return (outcome, try XCTUnwrap(PDFDocument(url: output)?.page(at: 0), "\(outcome)"))
    }

    /// Compared through `thumbnail`, so a fault in the app's own drawing cannot hide itself.
    private func assertLooksLikeItsSource(colour: Bool, _ preset: CompressPreset, origin: CGPoint,
                                          rotation: Int, ships variant: EngineVariant) async throws {
        let picture = try ShiftedPages.barsPicture(colour: colour, landscape: rotation % 180 != 0)
        let input = try ShiftedPages.scan(picture, origin: origin, rotation: rotation)
        let (outcome, after) = try await compress(input, preset)
        XCTAssertEqual(outcome.shippedVariant, variant)
        let before = try XCTUnwrap(PDFDocument(url: input)?.page(at: 0))
        let source = MRCInvariantTests.viewerInkGrid(before), result = MRCInvariantTests.viewerInkGrid(after)
        XCTAssertGreaterThan(source.ink, 0.02, "the made-up scan must show its bars")
        XCTAssertLessThan(MRCInvariantTests.gridDistance(source.grid, result.grid), 0.01,
                          "ink \(source.ink) became \(result.ink)")
    }

    func testABlackAndWhiteScanKeepsItsPlaceWhenCompressed() async throws {
        try await assertLooksLikeItsSource(colour: false, .balanced, origin: CGPoint(x: 100, y: 200),
                                           rotation: 90, ships: .plain)
    }

    func testAScanFarFromTheOriginIsNotCompressedToABlankPage() async throws {
        try await assertLooksLikeItsSource(colour: false, .maximumQuality, origin: CGPoint(x: 900, y: 1200),
                                           rotation: 0, ships: .plain)
    }

    func testARebuiltColourScanKeepsItsPlace() async throws {
        try await assertLooksLikeItsSource(colour: true, .balanced, origin: CGPoint(x: -100, y: -200),
                                           rotation: 0, ships: .mrc)
    }

    /// Ghostscript's result starts at 0,0, and the output check used to call that lost content.
    func testASoundGhostscriptResultIsNotRefusedForAMovedOrigin() async throws {
        try await assertLooksLikeItsSource(colour: true, .smallestSize, origin: CGPoint(x: 100, y: 200),
                                           rotation: 0, ships: .plain)
    }

    func testRecognisedTextStaysOnItsWordsWhenAScanIsCompressed() async throws {
        let picture = try ShiftedPages.barsPicture(colour: false, landscape: false)
        let scan = try ShiftedPages.scan(picture, origin: CGPoint(x: -100, y: 200), rotation: 0)
        let (_, page) = try await compress(ShiftedPages.addingWords(to: scan), .balanced)
        let lines = page.selection(for: page.bounds(for: .mediaBox))?.selectionsByLine() ?? []
        let line = try XCTUnwrap(lines.first { $0.string?.contains("RIVER STONE BRIDGE") == true })
        let found = line.bounds(for: page), place = ShiftedPages.wordsBox
        XCTAssertEqual(found.minX, place.minX * ShiftedPages.size.width, accuracy: 15)
        XCTAssertEqual(found.midY, place.midY * ShiftedPages.size.height, accuracy: 15)
    }
}
