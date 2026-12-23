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

final class OutputValidatorTests: XCTestCase {
    private let validator = OutputValidator()

    func testEqualCountNonBlankPasses() throws {
        let input = try Fixtures.bornDigitalPDF(pages: 2)
        let output = try Fixtures.bornDigitalPDF(pages: 2)
        XCTAssertTrue(try validator.validate(input: input, output: output, samplePages: 2))
    }

    /// The file is whole, so nothing else gives it away: only page 5 is not where it belongs.
    func testOutputPDFKitWouldShowInTheWrongOrderFails() throws {
        let output = try Fixtures.wrongPageOrderPDF()
        XCTAssertFalse(try validator.validate(input: output, output: output, samplePages: 1))
    }

    /// Trees a damaged file can hold must neither hang the check nor fail a file that passed before.
    func testUnusualPageTreesStillValidate() throws {
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"
        let trees: [(name: String, objects: [String])] = [
            ("a page listed twice", ["<< /Type /Pages /Kids [3 0 R 4 0 R 3 0 R] /Count 3 >>", page, page]),
            ("a tree that holds itself", ["<< /Type /Pages /Kids [3 0 R 2 0 R] /Count 2 >>", page]),
            ("nodes that double at every level",
             ["<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 1 >>", page]
                + (4..<64).map { "<< /Type /Pages /Kids [\($0 + 1) 0 R \($0 + 1) 0 R] /Count 0 >>" }
                + ["<< /Type /Pages /Kids [] /Count 0 >>"]),
        ]
        for tree in trees {
            let bodies = ["<< /Type /Catalog /Pages 2 0 R >>"] + tree.objects
            let file = try Fixtures.rawPDF(bodies.enumerated().map { Fixtures.rawObject($0 + 1, $1) },
                                           root: 1, name: "tree.pdf")
            XCTAssertTrue(try validator.validate(input: file, output: file), tree.name)
        }
    }

    func testOutputWithFewerAttachedFilesFails() throws {
        let page = try Fixtures.bornDigitalPDF(pages: 1)
        let two = try Fixtures.attaching("kept", to: page, names: ["a.txt", "b.txt"])
        let one = try Fixtures.attaching("kept", to: page, names: ["a.txt"])
        XCTAssertFalse(try validator.validate(input: two, output: one))
        XCTAssertTrue(try validator.validate(input: two, output: two))
    }

    func testAFileAttachedToAPageMustComeThroughWhole() throws {
        func file(_ contents: String) throws -> URL {
            try Fixtures.rawPDF([
                Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
                Fixtures.rawObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
                Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [4 0 R] >>"),
                Fixtures.rawObject(4, "<< /Type /Annot /Subtype /FileAttachment /Rect [10 10 30 30] /FS 5 0 R >>"),
                Fixtures.rawObject(5, "<< /Type /Filespec /F (a.txt) /EF << /F 6 0 R >> >>"),
                Fixtures.rawStream(6, body: Data(contents.utf8)),
            ], root: 1, name: "note.pdf")
        }
        let input = try file("the whole file")
        XCTAssertFalse(try validator.validate(input: input, output: file("the whole")))
        XCTAssertTrue(try validator.validate(input: input, output: input))
    }

    func testALockedResultIsJudgedLikeAnyOther() throws {
        let password = LockedFixtures.password
        let input = try LockedFixtures.attaching("kept", to: LockedFixtures.pdf(hasImage: true))
        XCTAssertTrue(try validator.validate(input: input, output: input, password: password))
        // It opens freely, but its limits are a lock as well.
        let limited = try LockedFixtures.pdf(user: "", flags: -3904)
        XCTAssertTrue(try validator.validate(input: limited, output: limited))

        let wrong = [
            "a page missing": try LockedFixtures.attaching("kept", to: LockedFixtures.pdf(pages: 1, hasImage: true)),
            "a page gone blank": try LockedFixtures.adding([(6, "<< /Length 0 >>\nstream\n\nendstream")], to: input),
            "no attached file": try LockedFixtures.pdf(hasImage: true),
            "an attached file changed": try LockedFixtures.attaching("lost", to: LockedFixtures.pdf(hasImage: true)),
            "another password": try LockedFixtures.attaching("kept", to: LockedFixtures.pdf(user: "madeup-pass-2", hasImage: true)),
        ]
        for (what, output) in wrong {
            XCTAssertFalse(try validator.validate(input: input, output: output, password: password), what)
        }
        XCTAssertFalse(try validator.validate(input: input, output: input), "judged without being opened")
    }

    /// Looking up each page of a long flat tree by its number takes many seconds.
    func testNotesInAManyPagedFileAreFoundQuickly() throws {
        let count = 20_000
        let page = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10]"
        let last = count + 2
        func file(_ contents: String) throws -> PDFDocument {
            let kids = (3...last).map { "\($0) 0 R" }.joined(separator: " ")
            let objects = [
                Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
                Fixtures.rawObject(2, "<< /Type /Pages /Kids [\(kids)] /Count \(count) >>"),
            ] + (3..<last).map { Fixtures.rawObject($0, "\(page) >>") } + [
                Fixtures.rawObject(last, "\(page) /Annots [\(last + 1) 0 R] >>"),
                Fixtures.rawObject(last + 1, "<< /Type /Annot /Subtype /FileAttachment /Rect [1 1 3 3] /FS \(last + 2) 0 R >>"),
                Fixtures.rawObject(last + 2, "<< /Type /Filespec /F (a.txt) /EF << /F \(last + 3) 0 R >> >>"),
                Fixtures.rawStream(last + 3, body: Data(contents.utf8)),
            ]
            return try XCTUnwrap(PDFDocument(url: Fixtures.rawPDF(objects, root: 1, name: "long.pdf")))
        }
        let source = try file("the whole file")
        let cut = try file("the whole")

        let start = Date()
        XCTAssertTrue(source.keepsAttachedFiles(of: source))
        XCTAssertFalse(cut.keepsAttachedFiles(of: source), "the note on the last page was not compared")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testAnAttachedFileTooLargeToCompareIsNotCountedAsKept() throws {
        let page = try Fixtures.bornDigitalPDF(pages: 1)
        let file = try Fixtures.attaching(String(repeating: "x", count: 1000), to: page)
        let document = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertTrue(document.keepsAttachedFiles(of: document, largest: 1000))
        XCTAssertFalse(document.keepsAttachedFiles(of: document, largest: 999))
    }

    /// The stated size is read before anything is unpacked.
    func testAnAttachedFileThatSaysItIsHugeIsRefused() throws {
        let file = try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R /Names << /EmbeddedFiles "
                               + "<< /Names [(a.txt) 4 0 R] >> >> >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"),
            Fixtures.rawObject(4, "<< /Type /Filespec /F (a.txt) /EF << /F 5 0 R >> >>"),
            Fixtures.rawStream(5, body: Data("small".utf8), extraKeys: "/Params << /Size 900000000 >>"),
        ], root: 1, name: "huge.pdf")
        XCTAssertThrowsError(try validator.validate(input: file, output: file)) {
            XCTAssertTrue($0.localizedDescription.contains("too large to check"), $0.localizedDescription)
        }
    }

    func testPageCountMismatchFails() throws {
        let input = try Fixtures.bornDigitalPDF(pages: 3)
        let output = try Fixtures.bornDigitalPDF(pages: 2)
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 3))
    }

    func testBlankOutputFails() throws {
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let output = try Fixtures.blankPDF(pages: 1)
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 1))
    }

    /// Regression: a legitimately sparse page (few lines, wide margins) renders below any fixed
    /// "blank" threshold but is valid content — it must NOT be rejected. The old absolute-floor
    /// heuristic falsely failed this, silently dropping real compress jobs.
    func testSparseContentValidates() throws {
        let input = try Fixtures.bilevelPDF()
        let output = try Fixtures.bilevelPDF()
        XCTAssertTrue(try validator.validate(input: input, output: output, samplePages: 1))
    }

    /// A genuinely blank input paired with a blank output is not corruption (no content was lost).
    func testBlankInputBlankOutputPasses() throws {
        let input = try Fixtures.blankPDF(pages: 1)
        let output = try Fixtures.blankPDF(pages: 1)
        XCTAssertTrue(try validator.validate(input: input, output: output, samplePages: 1))
    }

    /// Regression: `PDFService.sampleIndices` always includes just the first and last page, so a
    /// document whose only real content sits strictly between them can have every SAMPLED input
    /// page render below the content floor. The old code then returned true on "opens + same
    /// page count" alone, with zero actual content comparisons. It must widen the check until it
    /// has compared at least one real page, and must catch corruption there.
    func testCorruptionOnAnUnsampledPageIsCaught() throws {
        let input = try Self.multiPagePDF(contentOnPage: 2, pages: 5)
        let output = try Self.multiPagePDF(contentOnPage: nil, pages: 5)   // page 2's content lost
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 2),
                      "content lost on an unsampled page must still be caught")
    }

    /// Regression: the ceiling half of the validation (`maxRetainedInk`). An output carrying far
    /// MORE ink than its input is corruption — an inversion, or a bilevel/MRC polarity
    /// regression — even though nothing was lost, and a floor-only check waves it through.
    /// Measured on these fixtures: the input bar reads 0.015, the flooded output 1.00, so the
    /// comparison is 66× the 3.0 ceiling.
    func testInkFloodedOutputFails() throws {
        let input = try Self.pagesPDF([[Self.bar]], label: "sparse")
        let output = try Self.pagesPDF([[Fixtures.letter]], label: "flooded")
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 1),
                       "an output with far more ink than its input is corruption, not compression")
    }

    /// Regression: the ceiling used to be skipped along with the floor. A page whose INPUT reads
    /// below `contentFloor` (here a folio-sized mark, 0.0003) took the `continue` meant for
    /// "nothing here to lose" and was never compared in EITHER direction — so the same page
    /// arriving inverted to solid black passed, and one dense page elsewhere in the sample was
    /// enough to return true without ever widening. The floor exists to spare blank-page noise a
    /// meaningless ratio; it was never meant to excuse a flood.
    func testInvertedPageBelowTheContentFloorIsStillCaught() throws {
        let input = try Self.pagesPDF([[Self.block], [Self.folio]], label: "near-blank-page")
        let output = try Self.pagesPDF([[Self.block], [Fixtures.letter]], label: "page-inverted")
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 2),
                       "a near-blank page returned as solid black must fail validation")
    }

    /// Regression: the RELATIVE ceiling alone cannot see a flood on a DENSE page. Measured on
    /// these fixtures the input block reads 0.4104 and the same page flooded to solid black reads
    /// 1.0000 — a ratio of 2.44, comfortably inside `maxRetainedInk` (3.0), so the worst
    /// corruption there is sailed through on exactly the pages that carry the most content. The
    /// absolute `maxInkGain` cap is what catches it: 1.0000 − 0.4104 = 0.59 of the page turned
    /// black in a "re-encode".
    func testDenseInkFloodedOutputFails() throws {
        let input = try Self.pagesPDF([[Self.block]], label: "dense")
        let output = try Self.pagesPDF([[Fixtures.letter]], label: "dense-flooded")
        XCTAssertFalse(try validator.validate(input: input, output: output, samplePages: 1),
                       "a dense page flooded to solid black must fail even though the ratio is < 3×")
    }

    /// The counterweight to `testDenseInkFloodedOutputFails`: a page that was already dark — a
    /// full-bleed photo — and stays dark through the re-encode must still pass. Measured 0.8891
    /// in, 0.9243 out (a gain of 0.035), an order of magnitude inside `maxInkGain`, so the
    /// absolute cap cannot start rejecting legitimately dark scans.
    func testLegitimatelyDarkPageStaysValid() throws {
        let input = try Self.pagesPDF([[Self.darkPage]], label: "dark-in")
        let output = try Self.pagesPDF([[Self.thickenedDarkPage]], label: "dark-out")
        XCTAssertTrue(try validator.validate(input: input, output: output, samplePages: 1),
                      "a dark page that stays dark is a re-encode, not a flood")
    }

    /// A near-blank input page whose output is legitimately near-blank too must still pass — the
    /// flood ceiling must not become the absolute floor `testSparseContentValidates` forbids.
    func testNearBlankPageStaysValid() throws {
        let input = try Self.pagesPDF([[Self.block], [Self.folio]], label: "near-blank-in")
        let output = try Self.pagesPDF([[Self.block], [Self.folio]], label: "near-blank-out")
        XCTAssertTrue(try validator.validate(input: input, output: output, samplePages: 2))
    }

    /// Paper at the ink limit reads as part ink. A re-encode that darkens or lightens it by a shade
    /// turns it to all ink or to none, with nothing lost.
    func testPaperThatCrossesTheInkLimitIsNoDamage() throws {
        for marks in [[], [Self.bar, CGRect(x: 100, y: 100, width: 300, height: 80)]] {
            let input = try Self.scanPDF(grey: 245, grain: 2, marks: marks, ink: 40)
            for (paper, grain) in [(242, 0), (245, 0), (247, 1)] {
                let output = try Self.scanPDF(grey: paper, grain: grain, marks: marks, ink: 40)
                XCTAssertTrue(try validator.validate(input: input, output: output),
                              "paper \(paper), \(marks.count) marks")
            }
        }
    }

    func testAPaleMarkThatGoesMissingIsCaughtOnAnyLightPaper() throws {
        let papers: [(name: String, colour: [Int], grain: Int)] = [
            ("white", [255, 255, 255], 0), ("slightly grey", [248, 248, 248], 2),
            ("grey at the ink limit", [245, 245, 245], 2), ("cream", [255, 247, 230], 3),
            ("pale blue", [224, 240, 255], 3),
        ]
        for paper in papers {
            func scan(_ marks: [CGRect], drift: Int) throws -> URL {
                try Self.scanPDF(paper.colour.map { $0 - drift }, grain: paper.grain, marks: marks,
                                 ink: paper.colour.map { $0 - 20 - drift })
            }
            let input = try scan([Self.bar], drift: 0)
            XCTAssertTrue(try validator.validate(input: input, output: scan([Self.bar], drift: 2)), paper.name)
            XCTAssertFalse(try validator.validate(input: input, output: scan([], drift: 2)), paper.name)
        }
    }

    /// Smooth paper hides nothing, so a mark only a little darker than it counts.
    func testAVeryFaintMarkOnSmoothPaperIsCaughtWhenLost() throws {
        let input = try Self.scanPDF(grey: 248, marks: [Self.bar], ink: 241)
        XCTAssertFalse(try validator.validate(input: input, output: Self.scanPDF(grey: 248)))
        XCTAssertTrue(try validator.validate(input: input, output: input))
    }

    func testATintedPageThatComesBackWhiteIsCaught() throws {
        let white = try Self.scanPDF(grey: 255)
        for (paper, grain) in [(230, 0), (240, 2), (245, 2)] {
            for marks in [[], [Self.bar]] {
                let input = try Self.scanPDF(grey: paper, grain: grain, marks: marks, ink: 40)
                XCTAssertFalse(try validator.validate(input: input, output: white),
                               "paper \(paper), \(marks.count) marks")
            }
        }
    }

    func testPaperAtTheInkLimitThatFillsWithInkIsCaught() throws {
        let input = try Self.scanPDF(grey: 247, grain: 3)
        let output = try Self.scanPDF(grey: 247, marks: [CGRect(x: 50, y: 50, width: 500, height: 450)], ink: 40)
        XCTAssertFalse(try validator.validate(input: input, output: output))
    }

    /// The commonest brightness of a picture is not its paper, so it excuses nothing.
    func testAPictureThatLosesItsPalePartsIsCaught() throws {
        let dark = [CGRect(x: 100, y: 100, width: 400, height: 240)]
        let input = try Self.scanPDF(grey: 236, grain: 6, marks: dark, ink: 200)
        let output = try Self.scanPDF(grey: 250, grain: 3, marks: dark, ink: 200)
        XCTAssertFalse(try validator.validate(input: input, output: output))
    }

    private static let block = CGRect(x: 100, y: 100, width: 400, height: 500)   // ink 0.41
    private static let bar = CGRect(x: 100, y: 400, width: 400, height: 20)      // ink 0.015
    private static let folio = CGRect(x: 300, y: 40, width: 12, height: 10)      // ink 0.0003
    private static let darkPage = CGRect(x: 16, y: 21, width: 580, height: 750)  // ink 0.8891
    private static let thickenedDarkPage = CGRect(x: 11, y: 13, width: 590, height: 765)  // ink 0.9243

    /// A `pages`-page PDF that is blank everywhere except `contentOnPage` (a solid black block),
    /// or blank everywhere if `contentOnPage` is nil.
    private static func multiPagePDF(contentOnPage index: Int?, pages: Int) throws -> URL {
        let content = (0..<pages).map { $0 == index ? [Self.block] : [] }
        return try pagesPDF(content, label: "multi-\(index.map(String.init) ?? "blank")")
    }

    /// One page per element, each carrying that element's rectangles filled black (an empty
    /// element is a blank page).
    private static func pagesPDF(_ pages: [[CGRect]], label: String) throws -> URL {
        let url = try Fixtures.uniqueURL("\(label)-\(UUID().uuidString).pdf")
        var media = Fixtures.letter
        guard let ctx = CGContext(url as CFURL, mediaBox: &media, nil) else {
            throw Fixtures.FixtureError.contextCreation
        }
        for rects in pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            for rect in rects { ctx.fill(rect) }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url.canonical
    }

    private static func scanPDF(grey: Int, grain: Int = 0, marks: [CGRect] = [], ink: Int = 0) throws -> URL {
        try scanPDF([grey, grey, grey], grain: grain, marks: marks, ink: [ink, ink, ink])
    }

    /// One scanned sheet: paper of a colour (0 to 255 a channel) whose brightness varies by up to
    /// `grain` either way, with flat marks on it. Its pixels are the ones the validator renders.
    private static func scanPDF(_ paper: [Int], grain: Int, marks: [CGRect], ink: [Int]) throws -> URL {
        var sheet = CGRect(x: 0, y: 0, width: 618, height: 800)
        let url = try Fixtures.uniqueURL("scan.pdf")
        guard let bitmap = CGContext(data: nil, width: 618, height: 800, bitsPerComponent: 8, bytesPerRow: 618 * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self),
              let ctx = CGContext(url as CFURL, mediaBox: &sheet, nil) else {
            throw Fixtures.FixtureError.contextCreation
        }
        var rng = Fixtures.RNG()
        let band = 618 * 50
        for pixel in 0..<band {
            let shade = grain == 0 ? 0 : Int(rng.next() * Double(2 * grain + 1)) - grain
            for channel in 0..<3 {
                pixels[pixel * 4 + channel] = UInt8(max(0, min(255, paper[channel] + shade)))
            }
        }
        for copy in 1..<16 { memcpy(pixels + copy * band * 4, pixels, band * 4) }
        let parts = ink.map { CGFloat($0) / 255 }
        bitmap.setFillColor(CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: parts + [1])!)
        marks.forEach { bitmap.fill($0) }
        guard let image = bitmap.makeImage() else { throw Fixtures.FixtureError.contextCreation }
        ctx.beginPDFPage(nil)
        ctx.draw(image, in: sheet)
        ctx.endPDFPage()
        ctx.closePDF()
        return url.canonical
    }
}
