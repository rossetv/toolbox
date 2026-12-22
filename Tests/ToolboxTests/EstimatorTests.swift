// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreText
import PDFKit
import XCTest
@testable import Toolbox

/// An analyser that sleeps before returning, so that an analysis takes a known time without
/// needing a genuinely pathological input.
private struct SlowAnalyser: PDFAnalysing {
    let delay: TimeInterval
    func pageCount(_ url: URL) throws -> Int {
        Thread.sleep(forTimeInterval: delay)
        return 1
    }
    func classify(_ url: URL) throws -> PDFContentType {
        Thread.sleep(forTimeInterval: delay)
        return .scanColour
    }
}

/// An analyser whose `classify` always throws — exercises the "analysis fails" path
/// distinctly from the "analysis too slow" one.
private struct FailingAnalyser: PDFAnalysing {
    struct Boom: Error {}
    func pageCount(_ url: URL) throws -> Int { 1 }
    func classify(_ url: URL) throws -> PDFContentType { throw Boom() }
}

/// Stands in for Ghostscript: holds for `delay`, then hands the input back unchanged, so the
/// engine reports no gain. Counts the runs in flight and those that were cancelled.
private final class HoldingRunner: GhostscriptRunning, @unchecked Sendable {
    private let delay: TimeInterval
    private let lock = NSLock()
    private var _inFlight = 0
    private var _peak = 0
    private var _cancelled = 0

    var inFlight: Int { lock.lock(); defer { lock.unlock() }; return _inFlight }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return _peak }
    var cancelled: Int { lock.lock(); defer { lock.unlock() }; return _cancelled }

    init(delay: TimeInterval = 0) {
        self.delay = delay
    }

    private func count(_ change: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change()
    }

    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        count { _inFlight += 1; _peak = max(_peak, _inFlight) }
        defer { count { _inFlight -= 1 } }
        do {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        } catch {
            count { _cancelled += 1 }
            throw error
        }
        if let output = arguments.first(where: { $0.hasPrefix("-sOutputFile=") })?.dropFirst(13),
           let input = readPaths.first {
            try FileManager.default.copyItem(at: input, to: URL(fileURLWithPath: String(output)))
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

final class EstimatorTests: XCTestCase {

    func testEstimateReturnsWithinTheTimeBox() async throws {
        let estimator = CompressEstimator()
        let input = try Fixtures.imagePDF()

        let start = Date()
        let analysis = await estimator.analyse(input, mrcEligible: true)
        let estimate = try XCTUnwrap(analysis.estimates[.balanced])
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 10, "estimate took \(elapsed)s — it must arrive inside its time limit")
        XCTAssertGreaterThan(estimate.predictedBytes, 0)
    }

    func testFastAnalysisIsNotFlaggedFallback() async throws {
        let estimator = CompressEstimator()
        let input = try Fixtures.bornDigitalPDF()

        let analysis = await estimator.analyse(input, mrcEligible: true)
        let estimate = try XCTUnwrap(analysis.estimates[.balanced])

        XCTAssertFalse(estimate.isFallback)
    }

    func testAnalysisThatOverrunsTheTimeBoxGivesNoEstimate() async throws {
        let estimator = CompressEstimator(analyser: SlowAnalyser(delay: 0.75), timeBudget: 0.05)
        let input = try Fixtures.imagePDF()

        let analysis = await estimator.analyse(input, mrcEligible: true)

        XCTAssertNil(analysis.contentType)
        XCTAssertTrue(analysis.estimates.isEmpty)
    }

    /// A drop far larger than the number analysed at once: the files at the back of the line wait
    /// longer than the whole time box, which must not count against them.
    func testWaitingInLineDoesNotCountAgainstTheTimeBox() async throws {
        let estimator = CompressEstimator(analyser: SlowAnalyser(delay: 0.025), timeBudget: 1,
                                          engine: CompressEngine(runner: HoldingRunner()))
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let files = CompressEstimator.maxConcurrentEstimates * 15

        let estimated = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<files {
                group.addTask {
                    let analysis = await estimator.analyse(input, mrcEligible: true)
                    return analysis.estimates[.balanced]?.isFallback == false
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }

        XCTAssertEqual(estimated, files)
    }

    func testFailingAnalysisGivesNoEstimate() async throws {
        let estimator = CompressEstimator(analyser: FailingAnalyser(), timeBudget: 0.5)
        let input = try Fixtures.imagePDF()

        let analysis = await estimator.analyse(input, mrcEligible: true)

        XCTAssertTrue(analysis.estimates.isEmpty)
    }

    func testNeverMoreThanTwoSamplesRunAtOnce() async throws {
        let runner = HoldingRunner(delay: 0.02)
        let estimator = CompressEstimator(timeBudget: 30, engine: CompressEngine(runner: runner))
        let input = try Fixtures.bornDigitalPDF(pages: 1)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = await estimator.analyse(input, mrcEligible: true) }
            }
        }

        XCTAssertEqual(runner.peak, 2)
    }

    func testFileThatDoesNotShrinkIsEstimatedAtItsOwnSize() async throws {
        let estimator = CompressEstimator(engine: CompressEngine(runner: HoldingRunner()))
        let input = try Fixtures.bornDigitalPDF()

        let analysis = await estimator.analyse(input, mrcEligible: true)

        XCTAssertEqual(analysis.estimates.values.map(\.predictedBytes),
                       Array(repeating: TestSupport.fileSize(input), count: 3))
    }

    func testSampleThatOverrunsIsStoppedAndGivesNoEstimate() async throws {
        let runner = HoldingRunner(delay: 60)
        let estimator = CompressEstimator(timeBudget: 2, engine: CompressEngine(runner: runner))
        let input = try Fixtures.bornDigitalPDF()
        let before = temporaryFolders()

        let analysis = await estimator.analyse(input, mrcEligible: true)

        XCTAssertTrue(analysis.estimates.isEmpty)
        XCTAssertEqual(analysis.contentType, .bornDigital)
        XCTAssertEqual(runner.cancelled, 1)
        XCTAssertEqual(runner.inFlight, 0)
        XCTAssertEqual(temporaryFolders().subtracting(before), [])
    }

    func testCancellingTheEstimateStopsTheSample() async throws {
        let runner = HoldingRunner(delay: 60)
        let estimator = CompressEstimator(timeBudget: 60, engine: CompressEngine(runner: runner))
        let input = try Fixtures.bornDigitalPDF()
        let before = temporaryFolders()

        let task = Task { await estimator.analyse(input, mrcEligible: true) }
        try await waitUntil(timeout: 5) { runner.inFlight == 1 }
        task.cancel()
        let analysis = await task.value

        XCTAssertTrue(analysis.estimates.isEmpty)
        try await waitUntil(timeout: 5) { runner.cancelled == 1 }
        try await waitUntil(timeout: 5) { self.temporaryFolders().subtracting(before).isEmpty }
    }

    // MARK: against the real engine

    func testPhotosOnUnevenPagesAreEstimatedCloseToTheRealResult() async throws {
        let input = try textWithPhotos(pages: 8, photoPages: [1, 5])
        XCTAssertGreaterThan(TestSupport.fileSize(input), 500_000, "precondition: large enough to be sampled")
        let before = temporaryFolders()

        let start = Date()
        let analysis = await CompressEstimator(timeBudget: 60).analyse(input, mrcEligible: true)
        print("sampled estimate took \(Date().timeIntervalSince(start))s")

        for preset in [CompressPreset.balanced, .smallestSize] {
            let real = try await engineBytes(input, preset: preset)
            let predicted = try XCTUnwrap(analysis.estimates[preset]).predictedBytes
            XCTAssertEqual(Double(predicted), Double(real), accuracy: Double(real) * 0.15, "\(preset)")
        }
        XCTAssertEqual(temporaryFolders().subtracting(before).count, 0)
    }

    /// The sample pages alone carry no bookmarks, but the whole file does, so it is never rebuilt
    /// and the estimate must not promise a rebuild's saving.
    func testBookmarkedScanIsNotPricedAsARebuild() async throws {
        let input = try Fixtures.colourTextScanPDF(pages: 1)
        let document = try XCTUnwrap(PDFDocument(url: input))
        for _ in 0..<2 {
            let copy = try XCTUnwrap(document.page(at: 0)?.copy() as? PDFPage)
            document.insert(copy, at: document.pageCount)
        }
        let root = PDFOutline()
        let child = PDFOutline()
        child.label = "Start"
        child.destination = PDFDestination(page: try XCTUnwrap(document.page(at: 0)), at: .zero)
        root.insertChild(child, at: 0)
        document.outlineRoot = root
        let bookmarked = input.deletingLastPathComponent().appendingPathComponent("bookmarked.pdf")
        XCTAssertTrue(document.write(to: bookmarked))
        XCTAssertGreaterThan(TestSupport.fileSize(bookmarked), 500_000, "precondition: large enough to be sampled")

        let analysis = await CompressEstimator(timeBudget: 60).analyse(bookmarked, mrcEligible: true)
        let real = try await engineBytes(bookmarked, preset: .balanced)

        XCTAssertEqual(analysis.contentType, .scanColour)
        XCTAssertEqual(Double(try XCTUnwrap(analysis.estimates[.balanced]).predictedBytes), Double(real),
                       accuracy: Double(real) * 0.15)
    }

    func testScanThatIsRebuiltIsEstimatedAtTheRebuiltSize() async throws {
        let input = try smallColourScan()
        let estimator = CompressEstimator(timeBudget: 60)

        let start = Date()
        let rebuilt = await estimator.analyse(input, mrcEligible: true)
        print("whole-file scan estimate took \(Date().timeIntervalSince(start))s")
        let optedOut = await estimator.analyse(input, mrcEligible: false)
        let real = try await engineBytes(input, preset: .balanced)

        let withRebuild = try XCTUnwrap(rebuilt.estimates[.balanced]).predictedBytes
        XCTAssertEqual(Double(withRebuild), Double(real), accuracy: Double(real) * 0.02)
        XCTAssertGreaterThan(try XCTUnwrap(optedOut.estimates[.balanced]).predictedBytes, withRebuild,
                             "an opted-out row must predict the larger, Ghostscript-only result")
    }

    /// The recompress prediction (R16) can only tell whether the engine path repeats if it knows
    /// the row's classification, so a successful analysis must surface it alongside the estimates.
    func testAnalysisSurfacesTheContentTypeAlongsideTheEstimates() async throws {
        let estimator = CompressEstimator()
        let input = try Fixtures.bornDigitalPDF()

        let analysis = await estimator.analyse(input, mrcEligible: true)

        XCTAssertEqual(analysis.contentType, .bornDigital)
        XCTAssertEqual(analysis.estimates.count, CompressPreset.allCases.count)
    }

    func testMissingInputGivesNeitherContentTypeNorEstimate() async throws {
        let estimator = CompressEstimator()
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("absent-\(UUID().uuidString).pdf")

        let analysis = await estimator.analyse(missing, mrcEligible: true)

        XCTAssertNil(analysis.contentType)
        XCTAssertTrue(analysis.estimates.isEmpty)
    }

    // MARK: helpers

    private func temporaryFolders() -> Set<String> {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Toolbox")
        return Set((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
    }

    private func engineBytes(_ input: URL, preset: CompressPreset) async throws -> Int {
        let engine = CompressEngine(runner: try GhostscriptRunner())
        let output = try Fixtures.uniqueURL("engine.pdf")
        return try await engine.compress(input, preset: preset, to: output) { _ in }.finalBytes
    }

    /// Born-digital text, with a different noisy JPEG photo on each of `photoPages`.
    private func textWithPhotos(pages: Int, photoPages: Set<Int>) throws -> URL {
        let url = try Fixtures.uniqueURL("text-with-photos.pdf")
        var media = Fixtures.letter
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for page in 0..<pages {
            context.beginPDFPage(nil)
            for line in 0..<20 {
                let text = NSAttributedString(
                    string: "Page \(page), line \(line): the quick brown fox jumps over the lazy dog.",
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 40, y: 740 - CGFloat(line) * 16)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            if photoPages.contains(page) {
                context.draw(try noisyPhoto(seed: UInt64(page)),
                             in: CGRect(x: 40, y: 40, width: 400, height: 400))
            }
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// One colour page of text-like bars at 150 dpi: the smallest scan the engine rebuilds.
    private func smallColourScan() throws -> URL {
        let width = 1275, height = 1650
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(CGColor(red: 0.97, green: 0.96, blue: 0.92, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.setFillColor(CGColor(red: 0.05, green: 0.08, blue: 0.35, alpha: 1))
        var rng = Fixtures.RNG()
        for y in stride(from: 150, to: height - 150, by: 60) {
            var x = 90.0
            while x < Double(width) - 130 {
                let bar = 14 + rng.next() * 20
                bitmap.fill(CGRect(x: x, y: Double(y), width: bar, height: 9))
                x += bar + 8
            }
        }
        let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(try XCTUnwrap(bitmap.makeImage()), quality: 0.95))
        let url = try Fixtures.uniqueURL("small-colour-scan.pdf")
        try MRCComposer.compose(pages: [.init(content: .jpeg(jpeg), size: Fixtures.letter.size)]).write(to: url)
        return url
    }

    /// A JPEG-backed image, which a PDF context embeds as the JPEG it is.
    private func noisyPhoto(seed: UInt64) throws -> CGImage {
        let side = 1400
        var rng = Fixtures.RNG(seed: seed &+ 7)
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side {
                let noise = Int(rng.next() * 60)
                let i = (y * side + x) * 4
                pixels[i] = UInt8(x * 190 / side + noise)
                pixels[i + 1] = UInt8(y * 190 / side + noise)
                pixels[i + 2] = UInt8(100 + noise)
            }
        }
        let bitmap = try XCTUnwrap(pixels.withUnsafeMutableBytes {
            CGContext(data: $0.baseAddress, width: side, height: side, bitsPerComponent: 8,
                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        })
        let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(bitmap, quality: 0.9))
        let provider = try XCTUnwrap(CGDataProvider(data: jpeg.data as CFData))
        return try XCTUnwrap(CGImage(jpegDataProviderSource: provider, decode: nil,
                                     shouldInterpolate: false, intent: .defaultIntent))
    }
}
