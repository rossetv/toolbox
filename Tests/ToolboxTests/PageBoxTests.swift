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

    private func onlyPage(_ url: URL) throws -> PDFPage {
        try XCTUnwrap(PDFDocument(url: url)?.page(at: 0), "nothing was delivered")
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
}
