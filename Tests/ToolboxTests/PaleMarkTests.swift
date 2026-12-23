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

/// A scan with a grey stamp through the real engine: the result keeps the stamp, or there is none.
final class PaleMarkTests: XCTestCase {

    func testAStampIsKeptAtEveryQuality() async throws {
        let input = try scanPDF(pages: 1, stamped: 0)
        XCTAssertEqual(try PDFService().classify(input), .scanBilevel, "or the black and white rebuild is not tried")
        for preset in CompressPreset.allCases {
            let output = try await compressed(input, preset, GhostscriptRunner())
            if preset == .smallestSize { XCTAssertNotNil(output, "Ghostscript makes this one smaller") }
            if let output { try assertStamped(output, page: 0, "\(preset)") }
        }
    }

    /// The check on the finished file samples three pages of forty, and the fifth is none of them.
    /// Ghostscript's result is a copy of the source here, so a rebuild would be what is delivered.
    func testAStampOnAPageNobodySamplesIsKept() async throws {
        let input = try scanPDF(pages: 40, stamped: 4)
        XCTAssertEqual(try PDFService().classify(input), .scanBilevel, "or the black and white rebuild is not tried")
        XCTAssertFalse(PDFService.sampleIndices(count: 40, sample: 3).contains(4))
        let runner = TestSupport.BytesRunner(bytes: try Data(contentsOf: input))
        if let output = try await compressed(input, .balanced, runner) {
            try assertStamped(output, page: 4, "page 5 of 40")
        }
    }

    // MARK: helpers

    private static let stamp = CGRect(x: 330, y: 120, width: 170, height: 60)

    /// The file made, or nil where the engine kept the original.
    private func compressed(_ input: URL, _ preset: CompressPreset,
                            _ runner: any GhostscriptRunning) async throws -> URL? {
        let output = try Fixtures.uniqueURL("result.pdf")
        _ = try await CompressEngine(runner: runner).compress(input, preset: preset, to: output) { _ in }
        return FileManager.default.fileExists(atPath: output.path) ? output : nil
    }

    private func assertStamped(_ url: URL, page index: Int, _ name: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let document = try XCTUnwrap(PDFDocument(url: url))
        let image = try PDFService().render(try XCTUnwrap(document.page(at: index)), maxDimension: 842)
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        var darker = 0, all = 0
        for y in Int(842 - Self.stamp.maxY)..<Int(842 - Self.stamp.minY) {
            for x in Int(Self.stamp.minX)..<Int(Self.stamp.maxX) {
                all += 1
                if data[y * image.bytesPerRow + x * 4] < 230 { darker += 1 }
            }
        }
        // The bars of the stamp cover about a third of its box.
        XCTAssertGreaterThan(Double(darker) / Double(all), 0.2, "\(name): the stamp is gone", file: file, line: line)
    }

    /// A4 pages scanned in grey at 200 dpi: black words on light paper, and on one page a grey stamp.
    private func scanPDF(pages: Int, stamped: Int) throws -> URL {
        let plain = try jpeg(stamped: false), marked = try jpeg(stamped: true)
        let url = try Fixtures.uniqueURL("scan.pdf")
        try MRCComposer.compose(pages: (0..<pages).map {
            MRCComposer.Page(content: .jpeg($0 == stamped ? marked : plain), size: CGSize(width: 595, height: 842))
        }).write(to: url)
        return url
    }

    private func jpeg(stamped: Bool) throws -> MRCComposer.JPEGImage {
        let scale = 200.0 / 72
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(595 * scale), height: Int(842 * scale), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        func fill(_ level: CGFloat, _ rect: CGRect) {
            context.setFillColor(CGColor(red: level / 255, green: level / 255, blue: level / 255, alpha: 1))
            context.fill(rect)
        }
        fill(246, CGRect(x: 0, y: 0, width: 595, height: 842))
        var rng = Fixtures.RNG()
        for line in 0..<28 {
            for word in 0..<18 {
                fill(20, CGRect(x: 60 + Double(word) * 26, y: 780 - Double(line) * 20,
                                width: 8 + rng.next() * 12, height: 5))
            }
        }
        if stamped {
            for bar in 0..<5 {
                fill(205, CGRect(x: Self.stamp.minX, y: Self.stamp.minY + Double(bar) * 13,
                                 width: Self.stamp.width, height: 5))
            }
        }
        return try XCTUnwrap(MRCPageEncoder.encodeJPEG(try XCTUnwrap(context.makeImage()), quality: 0.75))
    }
}
