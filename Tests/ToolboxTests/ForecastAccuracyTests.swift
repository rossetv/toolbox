// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import CoreText
import XCTest
@testable import Toolbox

/// What the change screen says a quality will give, held against what the real engine then does.
@MainActor
final class ForecastAccuracyTests: XCTestCase {

    func testNoRunGivesMoreThanItsCeilingAndPlainFilesComeOutNearTheirFigures() async throws {
        let plain = [
            try scan([noise(0, quality: 0.6)]),
            try scan((0..<4).map { try noise($0, quality: 0.75) }),
            try scan((0..<3).map { try letter($0) }),
            try scan([letter(0)]),
            try Fixtures.bornDigitalPDF(pages: 40, lines: 40),
            try Fixtures.bornDigitalPDF(pages: 2, lines: 40),
        ]
        let page = try letter(0)
        // A scan is priced from one page, and Ghostscript stores a picture that repeats only once.
        // So the figure for these can be far out either way, and only their ceilings are checked.
        let repeating = [try scan([page, page]), try copies(of: page, count: 2)]

        let root = try Fixtures.uniqueURL("cache").deletingLastPathComponent()
        let model = QueueViewModel(
            engine: CompressEngine(runner: try GhostscriptRunner()),
            estimator: CompressEstimator(samples: Slots(count: 2), inspections: Slots(count: 4)),
            store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache", isDirectory: true)),
            history: HistoryStore(directory: root),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "forecast-\(UUID().uuidString)")))
        model.outputFolder = root
        model.preset = .smallestSize
        model.add(plain + repeating)
        let ids = Set(model.jobs.map(\.id))
        func finish() async throws { try await waitUntil(timeout: 120) { !model.isRunning } }
        func sizes() throws -> [Int] {
            try model.jobs.map { job in
                let row = try XCTUnwrap(model.versions(for: job))
                return row.shipped?.bytes ?? row.originalBytes
            }
        }
        func price() async throws {
            model.priceFinishedRows()
            try await waitUntil(timeout: 120) { model.jobs.allSatisfy { !model.isPricing($0.id) } }
        }
        /// Each file's claim at a quality, and the words for all of them.
        func promises(_ quality: CompressPreset) throws -> [SizeClaim] {
            let change = model.qualityChange(of: model.qualityFiles(), to: quality, ticked: ids)
            for row in change.rows where row.outcome == .redo { XCTAssertFalse(row.line.contains("stays"), row.line) }
            return try model.jobs.map { try XCTUnwrap(model.forecast(for: $0, at: quality), "\(quality)") }
        }

        model.compress()
        try await finish()
        let smallest = try sizes()
        try await price()
        let balancedFromSmallest = try promises(.balanced), highFromSmallest = try promises(.maximumQuality)

        await model.changeQuality(to: .balanced, ids: ids)
        try await finish()
        let balanced = try sizes()
        try await price()
        let smallestFromBalanced = try model.jobs.map { try XCTUnwrap(model.forecast(for: $0, at: .smallestSize)) }
        let highFromBalanced = try promises(.maximumQuality)

        await model.changeQuality(to: .maximumQuality, ids: ids)
        try await finish()
        let high = try sizes()

        for (what, claims, actual) in [("Smallest to Balanced", balancedFromSmallest, balanced),
                                       ("Smallest to High", highFromSmallest, high),
                                       ("Balanced to Smallest", smallestFromBalanced, smallest),
                                       ("Balanced to High", highFromBalanced, high)] {
            var ceilings = SizeTotal(), ceilingFilesGave = 0
            for (index, (claim, bytes)) in zip(claims, actual).enumerated() {
                switch claim {
                case .about(let figure) where index < plain.count:
                    XCTAssertEqual(Double(figure), Double(bytes), accuracy: Double(bytes) * 0.15, "\(what), file \(index)")
                case .atMost(let most):
                    XCTAssertLessThanOrEqual(bytes, most, "\(what), file \(index)")
                    ceilings.add(claim)
                    ceilingFilesGave += bytes
                case .atMostBeforeText: XCTFail("no text is added here: \(what), file \(index)")
                case .about, .exact: break
                }
            }
            // With rough figures in it a total is rough too, and says so.
            XCTAssertLessThanOrEqual(ceilingFilesGave, ceilings.bytes, what)
        }
        XCTAssertGreaterThan(highFromSmallest.filter { if case .atMost = $0 { return true }; return false }.count, 0)
        XCTAssertGreaterThan(balancedFromSmallest.filter { if case .about = $0 { return true }; return false }.count, 0)
    }

    /// The text is added after the size was settled, so a file that gains nothing comes out larger.
    func testAScanGivenTextIsNeverHeldToItsOriginalsSize() async throws {
        let root = try Fixtures.uniqueURL("cache").deletingLastPathComponent()
        let model = QueueViewModel(
            engine: CompressEngine(runner: try GhostscriptRunner()),
            estimator: CompressEstimator(samples: Slots(count: 2), inspections: Slots(count: 4)),
            store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache", isDirectory: true)),
            history: HistoryStore(directory: root),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "forecast-\(UUID().uuidString)")))
        model.outputFolder = root
        model.ocrOn = true
        model.preset = .maximumQuality
        let input = try scan([noise(0, quality: 0.6, words: "HARBOUR LANTERN")])
        model.add([input])
        try await waitUntil(timeout: 60) { model.jobs.first.map { model.analysis(for: $0)?.isFinal == true } ?? false }
        let original = TestSupport.fileSize(input)
        XCTAssertEqual(model.forecast(for: model.jobs[0], at: .maximumQuality), .atMostBeforeText(original))

        model.compress()
        try await waitUntil(timeout: 60) { !model.isRunning }

        let row = try XCTUnwrap(model.versions(for: model.jobs[0]))
        XCTAssertGreaterThan(model.bytesInUse(model.jobs[0], row), original, "or this shows nothing about the text")
    }

    // MARK: made-up pages

    private typealias Page = (jpeg: Data, width: Int, height: Int)

    private func noise(_ page: Int, quality: Double, words: String? = nil) throws -> Page {
        let side = 1200
        var rng = Fixtures.RNG(seed: UInt64(page) + 7)
        return try jpeg(width: side, height: side, quality: quality, words: words) { x, y in
            (Double(x * 190 / side) + rng.next() * 60, Double(y * 190 / side) + rng.next() * 60, 5 + rng.next() * 60)
        }
    }

    /// Lines of dark words on pale paper under a blue letterhead, at 100 dpi.
    private func letter(_ page: Int) throws -> Page {
        var rng = Fixtures.RNG(seed: UInt64(page) + 7)
        let ink = (0..<34).map { _ in (0..<110).map { _ in rng.next() < 0.6 } }
        return try jpeg(width: 850, height: 1100, quality: 0.6) { x, y in
            let grain = rng.next() * 10
            if (600..<750).contains(x), (40..<95).contains(y) { return (13 + grain, 76 + grain, 191 + grain) }
            let line = (y - 130) / 27, letter = (x - 70) / 6
            let isInk = (0..<34).contains(line) && y >= 130 && (y - 130) % 27 < 11
                && (0..<110).contains(letter) && x >= 70 && (x - 70) % 6 < 4 && ink[line][letter]
            let tone = (isInk ? 15 : 240) + grain
            return (tone, tone, tone)
        }
    }

    private func jpeg(width: Int, height: Int, quality: Double, words: String? = nil,
                      _ colour: (_ x: Int, _ y: Int) -> (Double, Double, Double)) throws -> Page {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (red, green, blue) = colour(x, y), i = (y * width + x) * 4
                pixels[i] = UInt8(min(255, red))
                pixels[i + 1] = UInt8(min(255, green))
                pixels[i + 2] = UInt8(min(255, blue))
            }
        }
        let bitmap = try XCTUnwrap(pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            if let context, let words {
                let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 100, nil)
                let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
                let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: white] as CFDictionary
                if let string = CFAttributedStringCreate(nil, words as CFString, attributes) {
                    context.textPosition = CGPoint(x: 60, y: height / 2)
                    CTLineDraw(CTLineCreateWithAttributedString(string), context)
                }
            }
            return context?.makeImage()
        })
        return (try XCTUnwrap(MRCPageEncoder.encodeJPEG(bitmap, quality: quality)).data, width, height)
    }

    /// Pages that hold the same picture share one copy of it.
    private func scan(_ pages: [Page]) throws -> URL {
        let url = try Fixtures.uniqueURL("scan.pdf")
        var media = Fixtures.letter
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        for page in pages {
            let provider = try XCTUnwrap(CGDataProvider(data: page.jpeg as CFData))
            let image = try XCTUnwrap(CGImage(jpegDataProviderSource: provider, decode: nil,
                                              shouldInterpolate: false, intent: .defaultIntent))
            context.beginPDFPage(nil)
            context.draw(image, in: media)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// The same picture on every page, stored again for each.
    private func copies(of page: Page, count: Int) throws -> URL {
        let numbers = (0..<count).map { 3 + $0 * 3 }
        let kids = numbers.map { "\($0) 0 R" }.joined(separator: " ")
        let image = "/Type /XObject /Subtype /Image /Width \(page.width) /Height \(page.height) "
            + "/BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /DCTDecode"
        return try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Count \(count) /Kids [ \(kids) ] >>"),
        ] + numbers.flatMap { number in [
            Fixtures.rawObject(number, "<< /Type /Page /Parent 2 0 R /MediaBox [ 0 0 612 792 ] "
                + "/Contents \(number + 1) 0 R /Resources << /XObject << /I \(number + 2) 0 R >> >> >>"),
            Fixtures.rawStream(number + 1, body: Data("q 612 0 0 792 0 0 cm /I Do Q".utf8)),
            Fixtures.rawStream(number + 2, body: page.jpeg, extraKeys: image),
        ] }, root: 1, name: "copies.pdf")
    }
}
