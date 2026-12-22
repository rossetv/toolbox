// Tests/ToolboxTests/CompressPresetTests.swift
// SPDX-License-Identifier: AGPL-3.0-or-later
import PDFKit
import XCTest
@testable import Toolbox

final class CompressPresetTests: XCTestCase {

    /// Task 0 pins explicit JPEG encoding: gs's AutoFilter would silently re-decide the codec
    /// and ignore any QFactor we set, so both AutoFilter switches must be off and the filter
    /// forced to DCTEncode for every preset.
    func testEveryPresetDisablesAutoFilterAndForcesDCTEncode() {
        for preset in CompressPreset.allCases {
            let args = preset.gsArguments()
            XCTAssertTrue(args.contains("-dAutoFilterColorImages=false"), preset.rawValue)
            XCTAssertTrue(args.contains("-dAutoFilterGrayImages=false"), preset.rawValue)
            XCTAssertTrue(args.contains("-dColorImageFilter=/DCTEncode"), preset.rawValue)
            XCTAssertTrue(args.contains("-dGrayImageFilter=/DCTEncode"), preset.rawValue)
        }
    }

    /// Full-array snapshots: any argument drift is a deliberate, test-visible decision.
    func testBalancedArgumentSnapshot() {
        XCTAssertEqual(CompressPreset.balanced.gsArguments(), [
            "-sDEVICE=pdfwrite",
            "-dCompatibilityLevel=1.7",
            "-dPDFSETTINGS=/ebook",
            "-dDownsampleColorImages=true",
            "-dColorImageDownsampleType=/Bicubic",
            "-dColorImageResolution=150",
            "-dDownsampleGrayImages=true",
            "-dGrayImageDownsampleType=/Bicubic",
            "-dGrayImageResolution=150",
            "-dDownsampleMonoImages=true",
            "-dMonoImageDownsampleType=/Subsample",
            "-dMonoImageResolution=300",
            "-dAutoFilterColorImages=false",
            "-dAutoFilterGrayImages=false",
            "-dColorImageFilter=/DCTEncode",
            "-dGrayImageFilter=/DCTEncode",
            "-dSubsetFonts=true",
            "-dCompressFonts=true",
            "-dDetectDuplicateImages=true",
            "-dFastWebView=false",
            "-dAutoRotatePages=/None",
            "-dConvertCMYKImagesToRGB=true",
        ])
    }

    /// Full-array snapshot for `.smallestSize` (/screen, 100 DPI colour/grey, 300 DPI mono,
    /// QFactor flags identical, CMYK still converted).
    func testSmallestSizeArgumentSnapshot() {
        XCTAssertEqual(CompressPreset.smallestSize.gsArguments(), [
            "-sDEVICE=pdfwrite",
            "-dCompatibilityLevel=1.7",
            "-dPDFSETTINGS=/screen",
            "-dDownsampleColorImages=true",
            "-dColorImageDownsampleType=/Bicubic",
            "-dColorImageResolution=100",
            "-dDownsampleGrayImages=true",
            "-dGrayImageDownsampleType=/Bicubic",
            "-dGrayImageResolution=100",
            "-dDownsampleMonoImages=true",
            "-dMonoImageDownsampleType=/Subsample",
            "-dMonoImageResolution=300",
            "-dAutoFilterColorImages=false",
            "-dAutoFilterGrayImages=false",
            "-dColorImageFilter=/DCTEncode",
            "-dGrayImageFilter=/DCTEncode",
            "-dSubsetFonts=true",
            "-dCompressFonts=true",
            "-dDetectDuplicateImages=true",
            "-dFastWebView=false",
            "-dAutoRotatePages=/None",
            "-dConvertCMYKImagesToRGB=true",
        ])
    }

    /// Full-array snapshot for `.maximumQuality` (/printer, 300 DPI colour/grey, 600 DPI mono,
    /// QFactor flags identical, no CMYK conversion — preserves print intent).
    func testMaximumQualityArgumentSnapshot() {
        XCTAssertEqual(CompressPreset.maximumQuality.gsArguments(), [
            "-sDEVICE=pdfwrite",
            "-dCompatibilityLevel=1.7",
            "-dPDFSETTINGS=/printer",
            "-dDownsampleColorImages=true",
            "-dColorImageDownsampleType=/Bicubic",
            "-dColorImageResolution=300",
            "-dDownsampleGrayImages=true",
            "-dGrayImageDownsampleType=/Bicubic",
            "-dGrayImageResolution=300",
            "-dDownsampleMonoImages=true",
            "-dMonoImageDownsampleType=/Subsample",
            "-dMonoImageResolution=600",
            "-dAutoFilterColorImages=false",
            "-dAutoFilterGrayImages=false",
            "-dColorImageFilter=/DCTEncode",
            "-dGrayImageFilter=/DCTEncode",
            "-dSubsetFonts=true",
            "-dCompressFonts=true",
            "-dDetectDuplicateImages=true",
            "-dFastWebView=false",
            "-dAutoRotatePages=/None",
        ])
    }

    /// The distiller-params fragment carries the per-preset QFactor into both image dicts.
    func testDistillerParamsCarryPresetQFactor() {
        for preset in CompressPreset.allCases {
            let ps = preset.gsDistillerParams()
            let q = "/QFactor \(preset.jpegQFactor)"
            XCTAssertEqual(ps.components(separatedBy: q).count, 3,
                           "\(preset.rawValue): QFactor must appear in ColorImageDict and GrayImageDict")
            XCTAssertTrue(ps.hasSuffix("setdistillerparams"))
            XCTAssertTrue(ps.contains("/ColorImageDict"))
            XCTAssertTrue(ps.contains("/GrayImageDict"))
        }
    }

    /// Ordering guarantee the engine relies on: QFactor tightens monotonically from
    /// maximumQuality to smallestSize.
    func testQFactorOrdering() {
        XCTAssertLessThan(CompressPreset.maximumQuality.jpegQFactor, CompressPreset.balanced.jpegQFactor)
        XCTAssertLessThanOrEqual(CompressPreset.balanced.jpegQFactor, CompressPreset.smallestSize.jpegQFactor)
    }

    // MARK: - Pages, through the bundled Ghostscript

    /// Whatever the preset, page N of the result is page N of the original, the same way up, both
    /// as Ghostscript wrote it and once text has been added to it. PDFKit is asked because it is
    /// what Preview shows, and it reads parts of the file that other readers ignore.
    func testEveryPageStaysInPlaceAndTheRightWayUp() async throws {
        let input = try mixedPDF()
        let original = try XCTUnwrap(PDFDocument(url: input))
        let runner = try GhostscriptRunner()
        for preset in CompressPreset.allCases {
            let folder = input.deletingLastPathComponent()
            let compressed = folder.appendingPathComponent("\(preset.rawValue).pdf")
            let result = try await runner.run(
                arguments: preset.gsArguments()
                    + ["-sOutputFile=\(compressed.path)", "-c", preset.gsDistillerParams(), "-f", input.path],
                readPaths: [input], writePaths: [folder], onProgress: nil)
            XCTAssertEqual(result.exitCode, 0, result.stderr)
            let doc = try XCTUnwrap(PDFDocument(url: compressed))
            try assertSamePages(doc, original, "\(preset.rawValue), compressed")

            var text: [Int: [PositionedText]] = [:]
            var geometry: [Int: PageGeometry] = [:]
            for i in 0..<doc.pageCount {
                let page = try XCTUnwrap(doc.page(at: i))
                text[i] = [PositionedText(text: "ADDED\(i + 1)",
                                          boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.05))]
                geometry[i] = PageGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: page.rotation)
            }
            let searchable = folder.appendingPathComponent("\(preset.rawValue)-text.pdf")
            do {
                try PDFWriter().appendTextLayer(to: compressed, output: searchable,
                                                pageText: text, geometry: geometry)
            } catch {
                XCTFail("\(preset.rawValue): adding text failed: \(error)")
                continue
            }
            let withText = try XCTUnwrap(PDFDocument(url: searchable))
            try assertSamePages(withText, original, "\(preset.rawValue), with text")
            for i in 0..<withText.pageCount {
                XCTAssertTrue(withText.page(at: i)?.string?.contains("ADDED\(i + 1)") ?? false,
                              "\(preset.rawValue): page \(i + 1) did not get its own text")
            }
        }
    }

    private func assertSamePages(_ doc: PDFDocument, _ original: PDFDocument, _ what: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(doc.pageCount, original.pageCount, what, file: file, line: line)
        for i in 0..<min(doc.pageCount, original.pageCount) {
            let page = try XCTUnwrap(doc.page(at: i)), source = try XCTUnwrap(original.page(at: i))
            XCTAssertTrue(page.string?.contains("NUMBER\(i + 1)") ?? false,
                          "\(what): page \(i + 1) is not the right page", file: file, line: line)
            let got = displayed(page), want = displayed(source)
            XCTAssertEqual(got.width, want.width, accuracy: 1,
                           "\(what): page \(i + 1) is turned", file: file, line: line)
            XCTAssertEqual(got.height, want.height, accuracy: 1,
                           "\(what): page \(i + 1) is turned", file: file, line: line)
            XCTAssertEqual(try darkCorner(page), try darkCorner(source),
                           "\(what): page \(i + 1) is not the same way up", file: file, line: line)
        }
    }

    private func displayed(_ page: PDFPage) -> CGSize {
        PDFWriter.displayedSize(mediaBox: page.bounds(for: .mediaBox), rotation: page.rotation)
    }

    /// Which quarter of the page, as shown, holds the black square every page of `mixedPDF` has.
    private func darkCorner(_ page: PDFPage) throws -> Int {
        let side = 40
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let size = displayed(page)
        context.scaleBy(x: CGFloat(side) / size.width, y: CGFloat(side) / size.height)
        page.draw(with: .mediaBox, to: context)
        let pixels = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: side * side)
        let inset = 5
        let corners = [(inset, inset), (side - inset, inset), (inset, side - inset), (side - inset, side - inset)]
        let levels = corners.map { pixels[$0.1 * side + $0.0] }
        return try XCTUnwrap(levels.indices.min { levels[$0] < levels[$1] })
    }

    /// Plain text first, then photo pages of another size, then more pages: upright, holding
    /// sideways text, and with a `/Rotate` of their own.
    private func mixedPDF() throws -> URL {
        let url = try Fixtures.uniqueURL("mixed.pdf").canonical
        var portrait = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &portrait, nil) else {
            throw Fixtures.FixtureError.contextCreation
        }
        for number in 1...9 {
            let hasPhoto = number == 2 || number == 4
            var box = hasPhoto ? CGRect(x: 0, y: 0, width: 842, height: 1191) : portrait
            context.beginPage(mediaBox: &box)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: box.height * 0.8, width: box.width * 0.2, height: box.height * 0.2))
            if hasPhoto {
                context.draw(try photo(seed: number), in: CGRect(x: 60, y: 420, width: 700, height: 450))
            }
            let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "NUMBER\(number) harbour lantern ledger", attributes: [.font: font]))
            context.saveGState()
            if number == 5 || number == 6 {
                context.translateBy(x: 400, y: 100)
                context.rotate(by: .pi / 2)
            } else {
                context.translateBy(x: 100, y: 200)
            }
            for row in 0..<10 {
                context.textPosition = CGPoint(x: 0, y: CGFloat(row) * 18)
                CTLineDraw(line, context)
            }
            context.restoreGState()
            context.endPage()
        }
        context.closePDF()

        let doc = try XCTUnwrap(PDFDocument(url: url))
        for (index, rotation) in [(6, 90), (7, 180), (8, 270)] { doc.page(at: index)?.rotation = rotation }
        let turned = url.deletingLastPathComponent().appendingPathComponent("mixed-turned.pdf")
        XCTAssertTrue(doc.write(to: turned))
        return turned
    }

    private func photo(seed: Int) throws -> CGImage {
        let width = 900, height = 580
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for step in 0..<60 {
            let k = step * 37 + seed * 101
            context.setFillColor(red: CGFloat(k % 97) / 97, green: CGFloat(k % 61) / 61,
                                 blue: CGFloat(k % 43) / 43, alpha: 1)
            context.fillEllipse(in: CGRect(x: k * 7 % width - 80, y: k * 13 % height - 80,
                                           width: 60 + k % 240, height: 60 + k % 200))
        }
        return try XCTUnwrap(context.makeImage())
    }
}
