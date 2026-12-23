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
        let passes = try validator.validate(input: output, output: output, samplePages: 1)
        if #available(macOS 26, *) {
            XCTAssertFalse(passes)
        } else {
            // Here PDFKit returns these pages in order, so the file is sound.
            XCTAssertTrue(passes)
        }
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
            let passes = try validator.validate(input: file, output: file)
            if #available(macOS 26, *) {
                XCTAssertTrue(passes, tree.name)
            } else {
                // Here PDFKit cannot open some of these, and what cannot be opened does not pass.
                XCTAssertEqual(passes, PDFDocument(url: file) != nil, tree.name)
            }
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

    /// Paper about as bright as the ink limit counts as all ink or as none after a change nobody sees.
    func testPaperThatCrossesTheInkLimitIsNoLoss() throws {
        for marks in [[], Self.lines] {
            for (paper, grain, after) in [(246, 4, 242), (248, 0, 242), (246, 4, 255)] {
                let input = try Self.scanPDF(paper: paper, grain: grain, marks: marks)
                XCTAssertTrue(try validator.validate(input: input, output: Self.scanPDF(paper: after, marks: marks)),
                              "paper \(paper) to \(after), \(marks.count) marks")
            }
        }
    }

    func testPaperWithMoreTintMayNotComeBackWhite() throws {
        let input = try Self.scanPDF(paper: 240, marks: Self.lines)
        XCTAssertFalse(try validator.validate(input: input, output: Self.scanPDF(paper: 255, marks: Self.lines)))
    }

    /// On paper at the ink limit, too, the page must neither lose a broad pale panel nor fill up.
    func testPaperThatCrossesTheInkLimitExcusesNoDamage() throws {
        let panel = Mark(CGRect(x: 60, y: 60, width: 500, height: 330), 236)
        let input = try Self.scanPDF(paper: 246, grain: 4, marks: [panel])
        XCTAssertTrue(try validator.validate(input: input, output: Self.scanPDF(paper: 250, marks: [panel])))
        XCTAssertFalse(try validator.validate(input: input, output: Self.scanPDF(paper: 250)))

        let sparse = try Self.scanPDF(paper: 248, grain: 4, marks: Self.lines)
        let flood = Mark(CGRect(x: 60, y: 60, width: 500, height: 660), 0)
        XCTAssertFalse(try validator.validate(input: sparse, output: Self.scanPDF(paper: 255, marks: Self.lines + [flood])))
    }

    func testAMarkThatIsGoneIsCaughtOnAnyPaper() throws {
        for (paper, grain) in [(255, 0), (246, 4), (225, 4)] {
            func scan(_ depth: Int?, lighter: Int = 0) throws -> URL {
                let stamp = depth.map { [Mark(Self.stamp, paper + lighter - $0)] } ?? []
                return try Self.scanPDF(paper: paper + lighter, grain: grain, marks: Self.lines + stamp)
            }
            let input = try scan(24)
            XCTAssertFalse(try validator.validate(input: input, output: scan(nil)), "gone from paper \(paper)")
            XCTAssertTrue(try validator.validate(input: input, output: scan(12)), "paler on paper \(paper)")
        }
        // Paler on paper that got lighter: the stamp is close to what the paper was.
        let input = try Self.scanPDF(paper: 230, marks: Self.lines + [Mark(Self.stamp, 210)])
        let output = try Self.scanPDF(paper: 240, marks: Self.lines + [Mark(Self.stamp, 228)])
        XCTAssertTrue(try validator.validate(input: input, output: output))
    }

    func testGrainAndDustThatAreGoneAreNoLoss() throws {
        let smooth = try Self.scanPDF(paper: 225, marks: Self.lines)
        for seed: UInt64 in 1...3 {
            let grainy = try Self.scanPDF(paper: 225, grain: 14, grainSize: 12, seed: seed, marks: Self.lines)
            XCTAssertTrue(try validator.validate(input: grainy, output: smooth), "seed \(seed)")
        }

        let dust = (0..<12).map { Mark(CGRect(x: 40 + $0 * 44, y: 200, width: 8, height: 8), 60) }
        let dusty = try Self.scanPDF(paper: 225, marks: Self.lines + dust)
        XCTAssertTrue(try validator.validate(input: dusty, output: smooth))
    }

    func testAShadowAtThePagesEdgeMayGo() throws {
        let shadow = Mark(CGRect(x: 0, y: 0, width: 40, height: 800), 205)
        let input = try Self.scanPDF(paper: 255, marks: Self.lines + [shadow])
        XCTAssertTrue(try validator.validate(input: input, output: Self.scanPDF(paper: 255, marks: Self.lines)))
    }

    func testAMarkMayBlurOrMoveALittle() throws {
        func scan(_ line: Mark...) throws -> URL { try Self.scanPDF(paper: 255, marks: Self.lines + line) }
        let input = try scan(Mark(CGRect(x: 100, y: 200, width: 300, height: 4), 200))
        XCTAssertTrue(try validator.validate(input: input, output: scan(Mark(CGRect(x: 100, y: 196, width: 300, height: 4), 200))))

        // The blurred edge of the block leaves no clean paper beside the line, which is still there.
        let block = Mark(CGRect(x: 0, y: 208, width: 616, height: 120), 40)
        let gap = CGRect(x: 0, y: 204, width: 616, height: 4), line = CGRect(x: 0, y: 200, width: 616, height: 4)
        XCTAssertTrue(try validator.validate(input: scan(block, Mark(line, 210)),
                                             output: scan(block, Mark(gap, 221), Mark(line, 220))))
    }

    /// Ghostscript drops what lies outside the crop box, where no viewer shows it.
    func testOnlyWhatThePageShowsCanBeLost() throws {
        for rotation in [0, 90] {
            func scan(_ marks: [Mark]) throws -> URL {
                try Self.cropped(to: CGRect(x: 0, y: 160, width: 616, height: 640), rotation: rotation,
                                 marks: Self.lines + marks)
            }
            let output = try scan([])
            let outside = Mark(CGRect(x: 100, y: 40, width: 200, height: 60), 200)
            XCTAssertTrue(try validator.validate(input: scan([outside]), output: output), "turned by \(rotation)")
            XCTAssertFalse(try validator.validate(input: scan([Mark(Self.stamp, 200)]), output: output),
                           "turned by \(rotation)")
        }
    }

    /// Most of the page's ink lies outside this crop, so it is all gone from a sound result.
    func testAPageCroppedToASmallPartIsNoLoss() throws {
        for rotation in [0, 90] {
            let area = CGRect(x: 60, y: 410, width: 480, height: 56)
            let input = try Self.cropped(to: area, rotation: rotation, marks: Self.lines)
            let output = try Self.cropped(to: area, rotation: rotation, marks: Self.lines.filter { area.contains($0.rect) })
            let blank = try Self.cropped(to: area, rotation: rotation, marks: [])
            XCTAssertTrue(try validator.validate(input: input, output: output), "turned by \(rotation)")
            XCTAssertFalse(try validator.validate(input: input, output: blank), "turned by \(rotation)")
        }
    }

    /// Dots, like fine print, are so small a part of the paper that they only make it look less white.
    func testAPageOfFineDotsThatComesBackBlankIsCaught() throws {
        let dots = stride(from: 40, to: 760, by: 4).flatMap { y in
            stride(from: 0, to: 616, by: 4).map { Mark(CGRect(x: $0, y: y, width: 1, height: 1), 120) }
        }
        let input = try Self.scanPDF(paper: 255, marks: dots)
        XCTAssertTrue(try validator.validate(input: input, output: input))
        XCTAssertFalse(try validator.validate(input: input, output: Self.scanPDF(paper: 255)))
    }

    func testALargeBlockIsAMarkAndUnevenLightIsNot() throws {
        let block = Mark(CGRect(x: 60, y: 60, width: 300, height: 300), 60)
        XCTAssertFalse(try validator.validate(input: Self.scanPDF(paper: 255, marks: Self.lines + [block]),
                                              output: Self.scanPDF(paper: 255, marks: Self.lines)))

        // A soft shadow across the middle, 13 levels at its deepest and 4.6 inches wide on A4.
        let light = stride(from: 120, to: 680, by: 8).map { y -> Mark in
            let depth = 13 * (1 - Double(abs(y + 4 - 400)) / 280)
            return Mark(CGRect(x: 0, y: y, width: 616, height: 8), 225 - Int(depth.rounded()))
        }
        XCTAssertTrue(try validator.validate(input: Self.scanPDF(paper: 225, marks: light + Self.lines),
                                             output: Self.scanPDF(paper: 225, marks: Self.lines)))
    }

    func testAMarkThatTouchesInkWhichStaysIsCaughtWhenLost() throws {
        let line = Mark(CGRect(x: 100, y: 300, width: 400, height: 4), 40)
        let strokes = (0..<5).map { Mark(CGRect(x: 200 + $0 * 12, y: 280, width: 4, height: 52), 40) }
        let words = (0..<8).map { Mark(CGRect(x: 100 + $0 * 40, y: 212, width: 28, height: 8), 40) }
        let box = Mark(CGRect(x: 88, y: 200, width: 328, height: 32), 225)
        // Each square of this stroke is close to a bullet or to a square that is.
        let bullets = (0..<6).map { Mark(CGRect(x: 104, y: 100 + $0 * 24, width: 8, height: 8), 40) }
        let stroke = Mark(CGRect(x: 100, y: 100, width: 4, height: 136), 60)
        let cases = [("signature", [line] + strokes, [line]), ("box", [box] + words, words),
                     ("stroke", [stroke] + bullets, bullets)]
        for (what, marks, left) in cases {
            let input = try Self.scanPDF(paper: 255, marks: Self.lines + marks)
            XCTAssertTrue(try validator.validate(input: input, output: input), what)
            XCTAssertFalse(try validator.validate(input: input, output: Self.scanPDF(paper: 255, marks: Self.lines + left)),
                           what)
        }
    }

    /// Drawn again, the soft edge of a photo is sharper, and the squares it runs through get brighter.
    func testAPhotoWithMarginsMayBeDrawnAgain() throws {
        let space = CGColorSpaceCreateDeviceRGB()
        let photo = try XCTUnwrap(CGContext(data: nil, width: 1700, height: 2200, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let colours = [CGColor(red: 0.85, green: 0.35, blue: 0.2, alpha: 1),
                       CGColor(red: 0.15, green: 0.4, blue: 0.75, alpha: 1)]
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: space, colors: colours as CFArray, locations: nil))
        photo.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1700, y: 2200), options: [])

        let input = try Fixtures.uniqueURL("photo.pdf"), output = try Fixtures.uniqueURL("drawn-again.pdf")
        var page = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
        let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &page, nil))
        context.beginPDFPage(nil)
        context.draw(try XCTUnwrap(photo.makeImage()), in: page.insetBy(dx: 36, dy: 36))
        context.endPDFPage()
        context.closePDF()
        try TestSupport.tinyValidPDF(matching: input, maxDimension: 842 / 72 * 200).write(to: output)
        XCTAssertTrue(try validator.validate(input: input, output: output))
    }

    private static func cropped(to area: CGRect, rotation: Int, marks: [Mark]) throws -> URL {
        let document = try XCTUnwrap(PDFDocument(url: scanPDF(paper: 255, marks: marks)))
        let page = try XCTUnwrap(document.page(at: 0))
        page.setBounds(area, for: .cropBox)
        page.rotation = rotation
        let url = try Fixtures.uniqueURL("cropped.pdf")
        XCTAssertTrue(document.write(to: url))
        return url
    }

    private struct Mark {
        let rect: CGRect, level: Int
        init(_ rect: CGRect, _ level: Int) { (self.rect, self.level) = (rect, level) }
    }
    private static let lines = (0..<14).map { Mark(CGRect(x: 80, y: 420 + $0 * 24, width: 440, height: 8), 40) }
    private static let stamp = CGRect(x: 340, y: 220, width: 160, height: 60)

    /// One scanned sheet: grey paper whose brightness varies by up to `grain` either way, with flat
    /// marks on it. Its pixels are the ones the validator renders.
    private static func scanPDF(paper: Int, grain: Int = 0, grainSize: Int = 1, seed: UInt64 = 1,
                                marks: [Mark] = []) throws -> URL {
        let width = 616, height = 800
        var sheet = CGRect(x: 0, y: 0, width: width, height: height)
        let url = try Fixtures.uniqueURL("scan.pdf")
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                     space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let ctx = CGContext(url as CFURL, mediaBox: &sheet, nil) else {
            throw Fixtures.FixtureError.contextCreation
        }
        func fill(_ rect: CGRect, _ level: Int) {
            bitmap.setFillColor(gray: CGFloat(level) / 255, alpha: 1)
            bitmap.fill(rect)
        }
        fill(sheet, paper)
        if grain > 0 {
            var rng = Fixtures.RNG(seed: seed &* 0x9E3779B97F4A7C15)
            for y in stride(from: 0, to: height, by: grainSize) {
                for x in stride(from: 0, to: width, by: grainSize) {
                    let level = paper + Int(rng.next() * Double(2 * grain + 1)) - grain
                    fill(CGRect(x: x, y: y, width: grainSize, height: grainSize), min(255, level))
                }
            }
        }
        for mark in marks { fill(mark.rect, mark.level) }
        guard let image = bitmap.makeImage() else { throw Fixtures.FixtureError.contextCreation }
        ctx.beginPDFPage(nil)
        ctx.draw(image, in: sheet)
        ctx.endPDFPage()
        ctx.closePDF()
        return url.canonical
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
}
