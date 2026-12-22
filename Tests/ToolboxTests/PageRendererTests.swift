// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import PDFKit
import XCTest
@testable import Toolbox

/// Drawing one page of a version, and placing it under the comparison line.
final class PageRendererTests: XCTestCase {

    // MARK: drawing

    func testAPageIsDrawnAt300DPI() async throws {
        let url = try Self.page()
        let image = await PageRenderer().image(page: 0, of: url)
        XCTAssertEqual(image?.width, 2550)
        XCTAssertEqual(image?.height, 3300)
    }

    func testAHugePageIsDrawnWithinThePixelCap() async throws {
        let url = try Self.page(media: "0 0 14000 9999")
        let drawn = await PageRenderer().image(page: 0, of: url)
        let image = try XCTUnwrap(drawn)
        XCTAssertLessThanOrEqual(image.width * image.height, Int(PageRenderer.maxPixels))
        XCTAssertGreaterThan(image.width * image.height, Int(PageRenderer.maxPixels * 0.99))
    }

    func testAbsurdPageBoxesNeitherOverflowNorTrap() {
        let huge = PageRenderer.rasterSize(displayed: CGSize(width: 1e200, height: 1e200))
        XCTAssertEqual(huge?.width ?? 0, 3000, accuracy: 1)
        XCTAssertEqual(huge?.height ?? 0, 3000, accuracy: 1)
        for bad in [CGSize(width: CGFloat.infinity, height: 792), CGSize(width: 612, height: CGFloat.nan),
                    CGSize(width: 0, height: 792), CGSize(width: 14400, height: 0.02),
                    CGSize(width: 1e300, height: 1)] {
            XCTAssertNil(PageRenderer.rasterSize(displayed: bad), "\(bad)")
        }
    }

    func testATurnedPageComesOutAsViewersShowIt() async throws {
        // The mark is at the bottom left of the sheet, which a quarter turn takes to the top left.
        let url = try Self.page(extra: "/Rotate 90")
        let drawn = await PageRenderer().image(page: 0, of: url)
        let image = try XCTUnwrap(drawn)
        XCTAssertEqual([image.width, image.height], [3300, 2550])
        XCTAssertTrue(Self.isDark(image, x: 0.05, y: 0.05))
        XCTAssertFalse(Self.isDark(image, x: 0.05, y: 0.95))
    }

    func testACroppedOrShiftedPageLinesUpWithAPlainOne() async throws {
        let cropped = try Self.page(extra: "/CropBox [ 200 200 400 400 ]")
        let shifted = try Self.page(media: "100 200 712 992", mark: CGPoint(x: 100, y: 200))
        for url in [cropped, shifted] {
            let drawn = await PageRenderer().image(page: 0, of: url)
            let image = try XCTUnwrap(drawn)
            XCTAssertEqual([image.width, image.height], [2550, 3300])
            XCTAssertTrue(Self.isDark(image, x: 0.05, y: 0.95), url.path)
            XCTAssertFalse(Self.isDark(image, x: 0.95, y: 0.05), url.path)
        }
    }

    func testAFileThatWillNotOpenGivesNothing() async throws {
        let renderer = PageRenderer()
        let missing = try Fixtures.uniqueURL("missing.pdf")
        for url in [missing, try Fixtures.corruptPDF(), try Fixtures.encryptedPDF()] {
            let count = await renderer.pageCount(of: url)
            let image = await renderer.image(page: 0, of: url)
            XCTAssertNil(count, url.lastPathComponent)
            XCTAssertNil(image, url.lastPathComponent)
        }
    }

    func testALockedFileIsDrawnWithItsPasswordOnly() async throws {
        let renderer = PageRenderer()
        let url = try Fixtures.encryptedPDF(userPassword: "secret")
        let wrong = await renderer.image(page: 0, of: url, password: "guess")
        let right = await renderer.image(page: 0, of: url, password: "secret")
        XCTAssertNil(wrong)
        XCTAssertNotNil(right)
    }

    func testAPageThatIsNotThereGivesNothing() async throws {
        let renderer = PageRenderer()
        let url = try Self.page()
        for index in [-1, 1] {
            let image = await renderer.image(page: index, of: url)
            XCTAssertNil(image)
        }
    }

    func testEachPageNumberIsTheSameSheetInAFileWithAWrongHintTable() async throws {
        // The fixture's page 5 is 550 points wide.
        let image = await PageRenderer().image(page: 4, of: try Fixtures.wrongPageOrderPDF())
        XCTAssertEqual(image?.width, 2291)
    }

    func testACancelledDrawingDeliversNothing() async throws {
        let renderer = PageRenderer()
        let url = try Self.page()
        _ = await renderer.pageCount(of: url)
        let image = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await renderer.image(page: 0, of: url)
        }.value
        XCTAssertNil(image)
    }

    func testAnotherFilePutAtTheSamePathIsDrawnAfresh() async throws {
        let renderer = PageRenderer()
        let url = try Self.page()
        _ = await renderer.image(page: 0, of: url)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: Self.page(media: "0 0 612 612"))
        let image = await renderer.image(page: 0, of: url)
        XCTAssertEqual(image?.height, 2550)
    }

    func testARewrittenFileBehindALinkIsDrawnAfresh() async throws {
        let renderer = PageRenderer()
        let target = try Self.page()
        let link = target.deletingLastPathComponent().appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        _ = await renderer.image(page: 0, of: link)
        _ = try FileManager.default.replaceItemAt(target, withItemAt: Self.page(media: "0 0 612 612"))
        let image = await renderer.image(page: 0, of: link)
        XCTAssertEqual(image?.height, 2550)
    }

    func testClosingLetsGoOfTheDocuments() async throws {
        let renderer = PageRenderer()
        for url in [try Self.page(), try Self.page()] {
            _ = await renderer.image(page: 0, of: url)
        }
        let open = await renderer.documents.count
        await renderer.close()
        let left = await renderer.documents.count
        XCTAssertEqual([open, left], [2, 0])
    }

    // MARK: placing

    private let sheet = CGSize(width: 1000, height: 1400)
    private let window = CGSize(width: 1000, height: 500)

    func testThePageStartsCentredWithItsTopShowing() {
        let geometry = CompareGeometry()
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window),
                       CGRect(x: 80, y: 0, width: 840, height: 1176))
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: CGSize(width: 2000, height: 500)).width, 900)
    }

    func testZoomGoesByStepsBetweenItsLimits() {
        var geometry = CompareGeometry()
        geometry.zoom(by: CompareGeometry.zoomStep, page: sheet, in: window)
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window).width, 1176, accuracy: 0.001)
        geometry.zoom(by: 100, page: sheet, in: window)
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window).width, 2200)
        geometry.zoom(by: 0.001, page: sheet, in: window)
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window).width, 150)
    }

    func testZoomKeepsWhatIsInTheMiddle() {
        var geometry = CompareGeometry()
        geometry.pan(by: CGSize(width: 0, height: -300), page: sheet, in: window)
        let before = geometry.pageFrame(for: sheet, in: window)
        geometry.zoom(by: 2, page: sheet, in: window)
        let after = geometry.pageFrame(for: sheet, in: window)
        XCTAssertEqual((250 - after.minY) / after.height, (250 - before.minY) / before.height,
                       accuracy: 0.001)
    }

    func testTheFirstZoomKeepsTheMiddleOfAPageThatFits() {
        var geometry = CompareGeometry()
        let landscape = CGSize(width: 1400, height: 1000), viewport = CGSize(width: 1000, height: 700)
        geometry.zoom(by: CompareGeometry.zoomStep, page: landscape, in: viewport)
        XCTAssertEqual(geometry.pageFrame(for: landscape, in: viewport).midY, 350, accuracy: 0.001)
    }

    func testADragStopsAtTheEdgesAndComesBackAtOnce() {
        var geometry = CompareGeometry()
        geometry.pan(by: CGSize(width: 50, height: -5000), page: sheet, in: window)
        let bottom = geometry.pageFrame(for: sheet, in: window)
        // The page fits across, so it stays centred.
        XCTAssertEqual(bottom.minX, 80)
        XCTAssertEqual(bottom.maxY, 500, accuracy: 0.001)
        geometry.pan(by: CGSize(width: 0, height: 10), page: sheet, in: window)
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window).minY, bottom.minY + 10, accuracy: 0.001)
    }

    func testAnotherPageShowsItsTopAtTheSameZoom() {
        var geometry = CompareGeometry()
        geometry.zoom(by: 2, page: sheet, in: window)
        geometry.pan(by: CGSize(width: 200, height: -900), page: sheet, in: window)
        geometry.showTop()
        XCTAssertEqual(geometry.pageFrame(for: sheet, in: window),
                       CGRect(x: -340, y: 0, width: 1680, height: 2352))
    }

    func testTheLineStaysOnThePage() {
        var geometry = CompareGeometry()
        XCTAssertEqual(geometry.line, 50)
        geometry.moveLine(to: -4)
        XCTAssertEqual(geometry.line, 0)
        geometry.moveLine(to: 104)
        XCTAssertEqual(geometry.line, 100)
    }

    // MARK: helpers

    /// A one-page file, white but for a black square whose bottom left corner is at `mark`.
    private static func page(media: String = "0 0 612 792", extra: String = "",
                             mark: CGPoint = .zero) throws -> URL {
        try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [ \(media) ] \(extra) "
                                  + "/Contents 4 0 R /Resources << >> >>"),
            Fixtures.rawStream(4, body: Data("0 g \(mark.x) \(mark.y) 100 100 re f".utf8)),
        ], root: 1, name: "page.pdf")
    }

    /// Whether the pixel at these fractions of the picture, from its top left, is dark.
    private static func isDark(_ image: CGImage, x: CGFloat, y: CGFloat) -> Bool {
        var grey: UInt8 = 255
        let at = CGRect(x: -(CGFloat(image.width) * x).rounded(.down),
                        y: -(CGFloat(image.height) * (1 - y)).rounded(.down),
                        width: CGFloat(image.width), height: CGFloat(image.height))
        CGContext(data: &grey, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue)?.draw(image, in: at)
        return grey < 128
    }
}
