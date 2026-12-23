// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// What a file rebuilt from a scan still says about itself.
final class SourceDetailsTests: XCTestCase {
    private static let information = """
    << /Title <FEFF005400690074006C0065201C> /Author (Some \\(one\\) \\351) /Subject (Subject) /Keywords (one, two) \
    /Creator (Scanner) /Producer (Maker) /CreationDate (D:20200102030405Z) /ModDate (D:20210102030405Z) /Trapped /True /Own#20key (mine) \
    /Odd << /S /JavaScript /JS (bad) >> >>
    """
    private static let everyDetail = """
    /PageMode /UseThumbs /PageLayout /TwoColumnLeft \
    /PageLabels << /Kids [ << /Limits [0 0] /Nums [0 << /S /r /St 4 >>] >> \
    << /Limits [1 9] /Nums [1 << /S /D /P (App-) >> 9 << /S /D >>] >> ] >>
    """

    /// Two pages of 612 by 792 whose corner is at 30, -40. The pages are objects 3 and 4.
    private func source(catalog: String, rotation: Int = 0, extra: [(num: Int, body: Data)] = [],
                        content: String = "0 g 100 150 50 50 re f") throws -> URL {
        func page(_ number: Int) -> (num: Int, body: Data) {
            Fixtures.rawObject(number, "<< /Type /Page /Parent 2 0 R /MediaBox [30 -40 642 752] /Rotate \(rotation) "
                + "/TrimBox [70 100 400 500] /BleedBox [60 90 410 510] /ArtBox [80 110 300 400] "
                + "/CropBox [50 80 420 520] /Contents 5 0 R "
                + "/Resources << /Font << /F << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>")
        }
        let url = try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(catalog) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R 4 0 R ] /Count 2 >>"),
            page(3), page(4),
            Fixtures.rawStream(5, body: Data(content.utf8)),
            Fixtures.rawObject(6, Self.information),
        ] + extra, root: 1, name: "details-\(UUID().uuidString).pdf")
        var data = try Data(contentsOf: url)
        data.replaceSubrange(try XCTUnwrap(data.range(of: Data("/Root 1 0 R".utf8), options: .backwards)),
                             with: Data("/Root 1 0 R /Info 6 0 R".utf8))
        try data.write(to: url)
        return url
    }

    private static let encoded = Result {
        let picture = try ShiftedPages.barsPicture(colour: false, landscape: false)
        return (bitmap: try XCTUnwrap(BilevelScan.binarise(picture)?.cgImage.flatMap(CCITTEncoder.encode)),
                jpeg: try XCTUnwrap(MRCPageEncoder.encodeJPEG(picture, quality: 0.3)))
    }

    /// Both composers, each with its own object numbers for the two pages.
    private func rebuilds(of url: URL) throws -> [(name: String, pages: [Int], data: Data)] {
        let document = try XCTUnwrap(PDFDocument(url: url))
        // As the engine does before it composes; it widens the crop box PDFKit answers with.
        for index in 0..<2 { _ = ScanTextLayer.text(on: try XCTUnwrap(document.page(at: index))) }
        let details = SourceDetails(of: document)
        let page = try XCTUnwrap(document.page(at: 0))
        let size = PDFWriter.displayedSize(mediaBox: page.bounds(for: .mediaBox), rotation: page.rotation)
        let (bitmap, jpeg) = try Self.encoded.get()
        return [
            ("black and white", [3, 6], try BilevelPDFComposer.compose(
                pages: [.init(image: bitmap, size: size), .init(image: bitmap, size: size)], details: details)),
            ("colour", [3, 8], try MRCComposer.compose(
                pages: [.init(content: .mrc(background: jpeg, foreground: jpeg, mask: bitmap), size: size),
                        .init(content: .jpeg(jpeg), size: size)], details: details)),
        ]
    }

    func testARebuiltFileKeepsItsInformationLabelsAndOpeningView() throws {
        let url = try source(catalog: Self.everyDetail)
        let before = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual([0, 1].map { before.page(at: $0)?.label }, ["iv", "App-1"], "the made-up file must have labels")
        for (name, _, data) in try rebuilds(of: url) {
            let after = try XCTUnwrap(PDFDocument(data: data), name)
            let old = try XCTUnwrap(before.documentAttributes), new = try XCTUnwrap(after.documentAttributes, name)
            for key in [PDFDocumentAttribute.titleAttribute, .authorAttribute, .subjectAttribute, .creatorAttribute,
                        .producerAttribute, .creationDateAttribute, .keywordsAttribute] {
                XCTAssertNotNil(old[key], key.rawValue)
                XCTAssertEqual(new[key] as? NSObject, old[key] as? NSObject, "\(name), \(key.rawValue)")
            }
            XCTAssertEqual([0, 1].map { after.page(at: $0)?.label }, ["iv", "App-1"], name)
            for entry in ["/PageMode /UseThumbs", "/PageLayout /TwoColumnLeft", "/Trapped /True", "/Own#20key <6D696E65>"] {
                XCTAssertNotNil(data.range(of: Data(entry.utf8)), "\(name): \(entry)")
            }
        }
    }

    func testARebuiltPageKeepsItsPrintersBoxesAtEveryRotation() throws {
        // Measured by hand from the page's corner, as the reader sees the page.
        let trim = [0: CGRect(x: 40, y: 140, width: 330, height: 400), 90: CGRect(x: 140, y: 242, width: 400, height: 330),
                    180: CGRect(x: 242, y: 252, width: 330, height: 400), 270: CGRect(x: 252, y: 40, width: 400, height: 330)]
        let art = [0: CGRect(x: 50, y: 150, width: 220, height: 290), 90: CGRect(x: 150, y: 342, width: 290, height: 220),
                   180: CGRect(x: 342, y: 352, width: 220, height: 290), 270: CGRect(x: 352, y: 50, width: 290, height: 220)]
        for (rotation, expected) in trim {
            for (name, _, data) in try rebuilds(of: source(catalog: "", rotation: rotation)) {
                let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 1)?.pageRef)
                XCTAssertEqual(page.getBoxRect(.trimBox), expected, "\(name), rotation \(rotation)")
                XCTAssertEqual(page.getBoxRect(.bleedBox), expected.insetBy(dx: -10, dy: -10), "\(name), rotation \(rotation)")
                XCTAssertEqual(page.getBoxRect(.artBox), art[rotation], "\(name), rotation \(rotation)")
            }
        }
    }

    func testARebuiltFileOpensAtTheSamePlace() throws {
        let named = "/Names << /Dests << /Names [(here) << /D [4 0 R /FitH 460] >>] >> >> /Dests << /there [4 0 R /FitB] >>"
        let openings: [(String, Int, String)] = [
            ("/OpenAction [4 0 R /XYZ 130 660 1.5]", 0, "/XYZ 100.0000 700.0000 1.5000"),
            ("/OpenAction [4 0 R /XYZ null 660 null]", 0, "/XYZ null 700.0000 null"),
            ("/OpenAction [4 0 R /XYZ 130 660 1.5]", 90, "/XYZ 700.0000 512.0000 1.5000"),
            ("/OpenAction [4 0 R /XYZ null 660 0]", 90, "/XYZ 700.0000 null 0.0000"),
            ("/OpenAction << /S /GoTo /D [4 0 R /FitR 130 160 330 360] >>", 180, "/FitR 312.0000 392.0000 512.0000 592.0000"),
            ("/OpenAction << /S /GoTo /D (here) >> \(named)", 0, "/FitH 500.0000"),
            ("/OpenAction << /S /GoTo /D /there >> \(named)", 270, "/FitB"),
            ("/OpenAction [1 /Fit]", 0, "/Fit"),
        ]
        for (catalog, rotation, view) in openings {
            for (name, pages, data) in try rebuilds(of: source(catalog: catalog, rotation: rotation)) {
                XCTAssertNotNil(data.range(of: Data("/OpenAction [\(pages[1]) 0 R \(view)]".utf8)),
                                "\(name), rotation \(rotation): \(catalog)")
            }
        }
    }

    func testATreeThatHoldsItselfIsReadOnce() throws {
        let trees = [
            (catalog: "/PageLabels 7 0 R", key: "Nums", entries: "[0 << /S /r >>]",
             copied: "/PageLabels << /Nums [0 << /S /r >>] >>"),
            // The name asked for is not in the tree, so the whole of it is searched.
            (catalog: "/Names << /Dests 7 0 R >> /OpenAction (nowhere)", key: "Names",
             entries: "[(here) [3 0 R /Fit]]", copied: ""),
        ]
        for (catalog, key, entries, copied) in trees {
            let url = try source(catalog: catalog, extra: [
                Fixtures.rawObject(7, "<< /\(key) \(entries) /Kids [7 0 R 7 0 R] >>"),
            ])
            let file = try XCTUnwrap(CGPDFDocument(url as CFURL))
            var names: CGPDFDictionaryRef?, tree: CGPDFDictionaryRef?
            let root = try XCTUnwrap(file.catalog)
            if key == "Nums" {
                CGPDFDictionaryGetDictionary(root, "PageLabels", &tree)
            } else if CGPDFDictionaryGetDictionary(root, "Names", &names), let names {
                CGPDFDictionaryGetDictionary(names, "Dests", &tree)
            }
            XCTAssertEqual(SourceDetails.leaves(of: try XCTUnwrap(tree), key: key).count, 1, key)
            let details = SourceDetails(of: try XCTUnwrap(PDFDocument(url: url)))
            XCTAssertEqual(details.catalog(pageObjects: [3, 4]).trimmingCharacters(in: .whitespaces), copied, key)
        }
    }

    func testAListSharedByManyNodesIsReadOnlySoFar() throws {
        // A hundred nodes share one list of 10,000 entries; its later label for the page is the one that counts.
        let url = try source(catalog: "/PageLabels 7 0 R", extra: [
            Fixtures.rawObject(7, "<< /Kids [\((10..<110).map { "\($0) 0 R" }.joined(separator: " "))] >>"),
            Fixtures.rawObject(8, "[\(String(repeating: "0 << /S /r >> ", count: 4_999))0 << /S /A >>]"),
        ] + (10..<110).map { Fixtures.rawObject($0, "<< /Nums 8 0 R >>") })
        let file = try XCTUnwrap(CGPDFDocument(url as CFURL))
        var tree: CGPDFDictionaryRef?
        CGPDFDictionaryGetDictionary(try XCTUnwrap(file.catalog), "PageLabels", &tree)
        XCTAssertEqual(SourceDetails.leaves(of: try XCTUnwrap(tree), key: "Nums").count, 41)
        let details = SourceDetails(of: try XCTUnwrap(PDFDocument(url: url)))
        XCTAssertEqual(details.catalog(pageObjects: [3, 4]), " /PageLabels << /Nums [0 << /S /A >>] >>")
    }

    func testALongSharedStringIsNotWrittenOutForEveryEntry() throws {
        let long = String(repeating: "a", count: 8_000)
        let cases = [
            (catalog: "/PageLabels << /Nums [\(String(repeating: "0 7 0 R ", count: 2_000))] >>",
             object: "<< /P (\(long)) >>",
             copied: " /PageLabels << /Nums [0 << /P <\(String(repeating: "61", count: 8_000))> >>] >>"),
            // Every name but the last is as long as the one asked for and differs only at its end.
            (catalog: "/OpenAction (\(long)b) /Names << /Dests << /Names "
                + "[\(String(repeating: "7 0 R [4 0 R /Fit] ", count: 2_000))(\(long)b) [3 0 R /Fit]] >> >>",
             object: "(\(long)c)", copied: " /OpenAction [3 0 R /Fit]"),
        ]
        for (catalog, object, copied) in cases {
            let url = try source(catalog: catalog, extra: [Fixtures.rawObject(7, object)])
            let document = try XCTUnwrap(PDFDocument(url: url))
            let started = Date()
            let details = SourceDetails(of: document)
            // Writing the string out for each of the 2,000 entries takes many times this.
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
            XCTAssertEqual(details.catalog(pageObjects: [3, 4]), copied)
        }
    }

    func testNothingThatRunsOrPointsElsewhereIsCopied() throws {
        let actions = ["<< /S /JavaScript /JS (bad) >>", "<< /S /Launch /F (bad) >>", "<< /S /URI /URI (bad) >>",
                       "<< /S /GoToR /F (bad) /D [0 /Fit] >>", "<< /S /Named /N /Print >>", "[99 0 R /Fit]", "[7 /Fit]",
                       "<< /S /GoTo /D (nowhere) >>"]
        for action in actions {
            for (name, _, data) in try rebuilds(of: source(catalog: "/OpenAction \(action) /AA << /WC << /S /JavaScript /JS (bad) >> >>")) {
                XCTAssertNotNil(PDFDocument(data: data), name)
                for trace in ["OpenAction", "JavaScript", "Launch", "URI", "bad", "/AA", "626164", "Odd"] {
                    XCTAssertNil(data.range(of: Data(trace.utf8)), "\(name): \(trace) from \(action)")
                }
            }
        }
        for (name, pages, data) in try rebuilds(of: source(
            catalog: "/OpenAction << /S /GoTo /D [3 0 R /Fit] /Next << /S /JavaScript /JS (bad) >> >>")) {
            XCTAssertNotNil(data.range(of: Data("/OpenAction [\(pages[0]) 0 R /Fit]".utf8)), name)
            XCTAssertNil(data.range(of: Data("JavaScript".utf8)), name)
        }
    }

    // MARK: - Language and viewer preferences

    private static let preferences = [
        "HideToolbar": "true", "HideMenubar": "false", "HideWindowUI": "true", "FitWindow": "true", "CenterWindow": "true",
        "DisplayDocTitle": "true", "NonFullScreenPageMode": "UseThumbs", "Direction": "R2L", "PrintScaling": "None",
        "Duplex": "DuplexFlipLongEdge", "PickTrayByPDFSize": "true",
    ]

    /// What the file made from `catalog` declares, by each composer and by Ghostscript.
    private func declared(from catalog: String, extra: [(num: Int, body: Data)] = [])
        async throws -> [(name: String, language: String?, preferences: [String: String])] {
        // Ghostscript leaves out what nothing points to, so its result is smaller.
        let unused = Fixtures.rawStream(9, body: Data(repeating: 0x2D, count: 200_000))
        // With this much text the page is not taken for a scan, which the engine would rebuild.
        let words = String(repeating: "words ", count: 10)
        let input = try source(catalog: catalog, extra: extra + [unused], content: "BT /F 9 Tf 60 300 Td (\(words)) Tj ET")
        let output = input.deletingLastPathComponent().appendingPathComponent("declared-\(UUID().uuidString).pdf")
        let outcome = try await CompressEngine(runner: GhostscriptRunner())
            .compress(input, preset: .balanced, to: output) { _ in }
        guard case .compressed = outcome.compress else { XCTFail("got \(outcome)"); return [] }
        let results = try rebuilds(of: input).map { ($0.name, $0.data) } + [("Ghostscript", Data(contentsOf: output))]
        return try results.map { name, data in
            let document = try XCTUnwrap(PDFDocument(data: data), name)
            XCTAssertEqual(document.pageCount, 2, name)
            let catalog = try XCTUnwrap(document.documentRef?.catalog, name)
            for key in ["AA", "Own"] {
                var other: CGPDFObjectRef?
                XCTAssertFalse(CGPDFDictionaryGetObject(catalog, key, &other), "\(name): \(key)")
            }
            return (name, document.declaredLanguage.map { String(decoding: $0, as: UTF8.self) }, document.declaredPreferences)
        }
    }

    func testTheLanguageAndHowTheFileIsShownAreKept() async throws {
        let entries = Self.preferences.map { key, value in
            "/\(key) \(["true", "false"].contains(value) ? "" : "/")\(value)"
        }.joined(separator: " ")
        for (name, language, preferences) in try await declared(
            from: "/Lang (en-GB) /ViewerPreferences << \(entries) >> /AA << >> /Own (mine)") {
            XCTAssertEqual(language, "en-GB", name)
            XCTAssertEqual(preferences, Self.preferences, name)
        }
    }

    func testACraftedLanguageOrPreferenceChangesNothingElse() async throws {
        let closing = "en> >> /PUT pdfmark quit ) >> \\ %"
        let hex = closing.utf8.map { String(format: "%02X", $0) }.joined()
        let good = "/ViewerPreferences << /Direction /R2L >>"
        let cases: [(what: String, catalog: String, extra: [(num: Int, body: Data)], language: String?, preferences: [String: String])] = [
            ("bytes that close a string", "/Lang <\(hex)> \(good)", [], closing, ["Direction": "R2L"]),
            ("a huge language", "/Lang (\(String(repeating: "e", count: 1_500_000))) \(good)", [], nil, ["Direction": "R2L"]),
            ("a language of another type", "/Lang [(en)] \(good)", [], nil, ["Direction": "R2L"]),
            ("a language that is itself", "/Lang 7 0 R \(good)", [Fixtures.rawObject(7, "7 0 R")], nil, ["Direction": "R2L"]),
            ("preferences that hold themselves", "/Lang (en) /ViewerPreferences 7 0 R",
             [Fixtures.rawObject(7, "<< /Direction 7 0 R /Duplex [7 0 R] /FitWindow true >>")], "en", ["FitWindow": "true"]),
            ("values that are not allowed", "/Lang (en) /ViewerPreferences << /HideToolbar (true) /FitWindow 1 "
                + "/Direction /R2L#20quit /PrintScaling /#3E#3E /CenterWindow true /NumCopies 9999 "
                + "/Own << /S /JavaScript /JS (bad) >> >>", [], "en", ["CenterWindow": "true"]),
            ("very many preferences", "/Lang (en) /ViewerPreferences << \((0..<50_000).map { "/K\($0) true" }.joined(separator: " ")) "
                + "/HideMenubar true >>", [], "en", ["HideMenubar": "true"]),
        ]
        for (what, catalog, extra, expected, allowed) in cases {
            for (name, language, preferences) in try await declared(from: catalog, extra: extra) {
                XCTAssertEqual(language, expected, "\(what), \(name)")
                XCTAssertEqual(preferences, allowed, "\(what), \(name)")
            }
        }
    }

    // MARK: - Through the engine

    /// A scan of one page, with the details added the way an editor saves a change.
    private func scanWithDetails(colour: Bool) throws -> URL {
        let url = try ShiftedPages.scan(ShiftedPages.barsPicture(colour: colour, landscape: false), origin: .zero,
                                        rotation: 0, extra: "/TrimBox [40 140 370 540]")
        var data = try Data(contentsOf: url)
        let end = String(decoding: data.suffix(60), as: UTF8.self).split(whereSeparator: \.isNewline)
        let previous = try XCTUnwrap(end.dropLast().last)
        var table = "xref\n"
        for (number, body) in [(1, "<< /Type /Catalog /Pages 2 0 R /OpenAction [3 0 R /XYZ 10 700 2] \(Self.everyDetail) >>"),
                               (9, Self.information)] {
            table += "\(number) 1\n" + String(format: "%010d 00000 n \n", data.count)
            data.append(Data("\(number) 0 obj\n\(body)\nendobj\n".utf8))
        }
        let start = data.count
        data.append(Data((table + "trailer\n<< /Size 10 /Root 1 0 R /Info 9 0 R /Prev \(previous) >>\n"
            + "startxref\n\(start)\n%%EOF\n").utf8))
        try data.write(to: url)
        return url
    }

    func testACompressedScanKeepsItsDetails() async throws {
        for colour in [false, true] {
            let input = try scanWithDetails(colour: colour), name = "colour \(colour)"
            let source = try XCTUnwrap(PDFDocument(url: input))
            XCTAssertEqual(source.page(at: 0)?.label, "iv", "the made-up file must have labels")
            let output = input.deletingLastPathComponent().appendingPathComponent("details-out.pdf")
            let started = Date().addingTimeInterval(-1)
            _ = try await CompressEngine(runner: GhostscriptRunner())
                .compress(input, preset: .balanced, to: output) { _ in }

            let data = try Data(contentsOf: output)
            XCTAssertNotNil(data.range(of: Data("CCITTFaxDecode".utf8)), "\(name): not rebuilt")
            let document = try XCTUnwrap(PDFDocument(data: data), name), about = document.documentAttributes ?? [:]
            XCTAssertEqual(about[PDFDocumentAttribute.titleAttribute] as? String, "Title\u{201C}", name)
            XCTAssertEqual(about[PDFDocumentAttribute.creationDateAttribute] as? Date,
                           Date(timeIntervalSince1970: 1_577_934_245), name)
            let changed = try XCTUnwrap(about[PDFDocumentAttribute.modificationDateAttribute] as? Date, name)
            XCTAssertGreaterThanOrEqual(changed, started, name)
            XCTAssertLessThanOrEqual(changed, Date(), name)
            XCTAssertEqual(document.page(at: 0)?.label, "iv", name)
            XCTAssertEqual(document.page(at: 0)?.pageRef?.getBoxRect(.trimBox), CGRect(x: 40, y: 140, width: 330, height: 400), name)
            XCTAssertNotNil(data.range(of: Data("/OpenAction [3 0 R /XYZ 10.0000 700.0000 2.0000]".utf8)), name)
        }
    }
}

extension PDFDocument {
    /// The bytes of the catalogue's `/Lang`.
    var declaredLanguage: Data? {
        var text: CGPDFStringRef?
        guard let catalog = documentRef?.catalog, CGPDFDictionaryGetString(catalog, "Lang", &text), let text else { return nil }
        return Data(bytes: CGPDFStringGetBytePtr(text)!, count: CGPDFStringGetLength(text))
    }

    /// The catalogue's `/ViewerPreferences`, with "?" for a value that is neither a name nor true or false.
    var declaredPreferences: [String: String] {
        var preferences: CGPDFDictionaryRef?
        var found: [String: String] = [:]
        guard let catalog = documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "ViewerPreferences", &preferences), let preferences else { return [:] }
        CGPDFDictionaryApplyBlock(preferences, { key, value, _ in
            var word: UnsafePointer<CChar>?
            var flag: CGPDFBoolean = 0
            if CGPDFObjectGetValue(value, .name, &word), let word {
                found[String(cString: key)] = String(cString: word)
            } else if CGPDFObjectGetValue(value, .boolean, &flag) {
                found[String(cString: key)] = flag == 0 ? "false" : "true"
            } else {
                found[String(cString: key)] = "?"
            }
            return true
        }, nil)
        return found
    }
}
