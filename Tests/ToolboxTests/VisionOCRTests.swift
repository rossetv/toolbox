// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreText
import os
import XCTest
@testable import Toolbox

final class VisionOCRTests: XCTestCase {

    // MARK: real Vision

    func testVerySmallPrintThatGivesNothingWholeIsStillRead() async throws {
        let url = try Self.scanPDF([try Self.smallPrintScan()])
        defer { try? FileManager.default.removeItem(at: url) }
        let real = VisionOCR().read
        let wholeLines = OSAllocatedUnfairLock(initialState: [Int]())
        // A generous limit: Vision's first use on a machine can take many seconds, and other tests
        // hold the limit itself.
        let engine = OCREngine(vision: VisionOCR(read: { image, options in
            let lines = try real(image, options)
            if image.width >= 2000 { wholeLines.withLock { $0.append(lines.count) } }
            return lines
        }, secondReadingLimit: 600))

        let recognised = try await engine.recognise(url, options: OCROptions()) { _ in }

        XCTAssertEqual(wholeLines.withLock { $0 }, [0], "the page must give nothing whole")
        let text = recognised.pageText.values.joined().map(\.text).joined(separator: " ").lowercased()
        let found = Self.vocabulary.filter { text.contains($0) }
        XCTAssertGreaterThan(found.count, Self.vocabulary.count / 2, "read: \(text.prefix(200))")
    }

    func testPagesWithNothingToReadStayEmpty() async throws {
        let url = try Self.scanPDF([try Self.barsScan(), try Self.bitmap().image()])
        defer { try? FileManager.default.removeItem(at: url) }

        let recognised = try await OCREngine().recognise(url, options: OCROptions()) { _ in }

        XCTAssertTrue(recognised.pageText.isEmpty)
    }

    // MARK: the second reading

    func testAWordOnASeamComesOnceWhereItIsOnThePage() async throws {
        // A 200 x 300 page: cells are 100 x 100, so the two top parts are x 0...106 and 94...200.
        // "seam" lies at x 98...104, y 20...30 from the top, inside both.
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let ocr = VisionOCR(read: { _, _ in
            switch calls.withLock({ count in count += 1; return count }) {
            case 1:
                return [Self.line("(kept), seam.", [("kept", CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.1)),
                                                    ("seam", CGRect(x: 98.0 / 106, y: 76.0 / 106,
                                                                    width: 6.0 / 106, height: 10.0 / 106))])]
            case 2:
                return [Self.line("seam.", [("seam", CGRect(x: 4.0 / 106, y: 76.0 / 106,
                                                            width: 6.0 / 106, height: 10.0 / 106))])]
            default:
                return []
            }
        })

        let runs = try await ocr.recogniseInParts(try Self.blankImage(), options: OCROptions()).runs

        XCTAssertEqual(runs.map(\.text), ["(kept", "seam."])
        let seam = try XCTUnwrap(runs.last?.boundingBox)
        XCTAssertEqual(seam.minX, 98.0 / 200, accuracy: 0.001)
        XCTAssertEqual(seam.minY, 270.0 / 300, accuracy: 0.001)
        XCTAssertEqual(seam.width, 6.0 / 200, accuracy: 0.001)
        XCTAssertEqual(seam.height, 10.0 / 300, accuracy: 0.001)
    }

    func testAStalledSecondReadingEndsAtItsLimitAndReadsNoFurtherPart() async throws {
        let gate = DispatchSemaphore(value: 0)
        let first = expectation(description: "first part read")
        let second = expectation(description: "a further part read")
        second.isInverted = true
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let ocr = VisionOCR(read: { _, _ in
            if calls.withLock({ count in count += 1; return count }) == 1 {
                first.fulfill()
                gate.wait()
            } else {
                second.fulfill()
            }
            return []
        }, secondReadingLimit: 0.2)

        let reading = try await ocr.recogniseInParts(try Self.blankImage(), options: OCROptions())

        XCTAssertTrue(reading.timedOut)
        XCTAssertTrue(reading.runs.isEmpty)
        await fulfillment(of: [first], timeout: 2)
        gate.signal()
        await fulfillment(of: [second], timeout: 0.2)
    }

    func testTheLimitKeepsThePartsAlreadyRead() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let ocr = VisionOCR(read: { _, _ in
            guard calls.withLock({ count in count += 1; return count }) == 1 else {
                gate.wait()
                return []
            }
            return [Self.line("early", [("early", CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.1))])]
        }, secondReadingLimit: 0.5)

        let reading = try await ocr.recogniseInParts(try Self.blankImage(), options: OCROptions())

        XCTAssertTrue(reading.timedOut)
        XCTAssertEqual(reading.runs.map(\.text), ["early"])
    }

    func testTwoStalledPagesEndSecondReadingsForTheDocument() async throws {
        let url = try Self.scanPDF([CGImage](repeating: try Self.bitmap().image(), count: 4))
        defer { try? FileManager.default.removeItem(at: url) }
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { gate.signal() } }
        let parts = OSAllocatedUnfairLock(initialState: 0)
        let engine = OCREngine(vision: VisionOCR(read: { image, _ in
            // A part is narrower than the 2,480 pixels a page is rendered at.
            if image.width < 2000 {
                parts.withLock { $0 += 1 }
                gate.wait()
            }
            return []
        }, secondReadingLimit: 0.2))

        _ = try await engine.recognise(url, options: OCROptions()) { _ in }

        // Two, not one: a page may only be slow.
        XCTAssertEqual(parts.withLock { $0 }, 2)
    }

    func testTheLimitFiresThoughEveryPooledThreadIsBlocked() async throws {
        let gate = DispatchSemaphore(value: 0)
        let threads = 80   // more than the shared pool will ever start
        let release = { for _ in 0..<threads { gate.signal() } }
        // A thread of its own, so that a limit which needs the pool still ends the test.
        let watchdog = Thread {
            Thread.sleep(forTimeInterval: 4)
            release()
        }
        defer { release() }   // the pool must be free again for the next test
        for _ in 0..<threads { DispatchQueue.global(qos: .userInitiated).async { gate.wait() } }
        watchdog.start()
        let ocr = VisionOCR(read: { _, _ in [] }, secondReadingLimit: 0.2)
        let image = try Self.blankImage()
        let started = Date()

        _ = try await ocr.recogniseInParts(image, options: OCROptions())

        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testCancelEndsAStalledSecondReading() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let started = expectation(description: "first part read")
        started.assertForOverFulfill = false
        let ocr = VisionOCR(read: { _, _ in
            started.fulfill()
            gate.wait()
            return []
        })
        let image = try Self.blankImage()
        let task = Task { try await ocr.recogniseInParts(image, options: OCROptions()) }
        await fulfillment(of: [started], timeout: 5)

        task.cancel()

        do {
            _ = try await task.value
            XCTFail("a cancelled reading must throw")
        } catch is CancellationError {}
    }

    func testAWholePageErrorIsNotReadAgain() async throws {
        let url = try Self.scanPDF([try Self.bitmap().image()])
        defer { try? FileManager.default.removeItem(at: url) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let engine = OCREngine(vision: VisionOCR(read: { _, _ in
            calls.withLock { $0 += 1 }
            throw CocoaError(.featureUnsupported)
        }))

        do {
            _ = try await engine.recognise(url, options: OCROptions()) { _ in }
            XCTFail("the error must reach the caller")
        } catch {}

        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    // MARK: fixtures

    private static let vocabulary = ["council", "garden", "budget", "letters", "northern", "winter",
                                     "repairs", "drainage", "treasurer", "payment", "harvest", "market"]

    private static func line(_ text: String, _ words: [(String, CGRect)]) -> VisionOCR.Line {
        VisionOCR.Line(text: text, boundingBox: words.dropFirst().reduce(words[0].1) { $0.union($1.1) }) {
            words.map { VisionOCR.Word(range: text.range(of: $0.0)!, boundingBox: $0.1) }
        }
    }

    private static func blankImage() throws -> CGImage {
        try XCTUnwrap(bitmap(width: 200, height: 300).makeImage())
    }

    /// A white grey-scale page, A4 at 200 dpi unless said otherwise.
    private static func bitmap(width: Int = 1653, height: Int = 2339) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    /// Fills an A4 page, from the top down to `bottom` and across to `right`, with words in 4 pt,
    /// calling `draw` with each word and its place in points.
    private static func layOut(in context: CGContext, bottom: CGFloat = 36, right: CGFloat = 559,
                               draw: (CTLine, CGFloat, CGPoint) -> Void) {
        context.scaleBy(x: 200.0 / 72, y: 200.0 / 72)
        let font = CTFontCreateWithName("Helvetica" as CFString, 4, nil)
        var next = 0
        for y in stride(from: CGFloat(802), to: bottom, by: -4.6) {
            var x: CGFloat = 36
            while true {
                let word = vocabulary[(next * 7 + next / 12) % vocabulary.count]
                let attributed = NSAttributedString(string: word, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font])
                let line = CTLineCreateWithAttributedString(attributed)
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                if x + width > right { break }
                draw(line, width, CGPoint(x: x, y: y))
                x += width + 1.1
                next += 1
            }
        }
    }

    /// A grainy black-and-white scan with a block of 4 pt print at its top left.
    private static func smallPrintScan() throws -> CGImage {
        let context = try bitmap()
        layOut(in: context, bottom: 700, right: 290) { line, _, point in
            context.textPosition = point
            CTLineDraw(line, context)
        }
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var seed: UInt64 = 7
        func random(_ n: Int) -> Int {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return Int(seed % UInt64(n))
        }
        for i in 0..<(context.width * context.height) {
            var value = Int(Double(pixels[i]) * 0.85 + 20) + random(21) + random(21) - 20
            if random(1500) == 0 { value = 60 }
            pixels[i] = value < 160 ? 0 : 255
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// The same layout with a solid bar where each word would be.
    private static func barsScan() throws -> CGImage {
        let context = try bitmap()
        context.setFillColor(gray: 0.1, alpha: 1)
        layOut(in: context) { _, width, point in
            context.fill(CGRect(x: point.x, y: point.y, width: width, height: 2.2))
        }
        return try XCTUnwrap(context.makeImage())
    }

    private static func scanPDF(_ pages: [CGImage]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString).pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for page in pages {
            pdf.beginPDFPage(nil)
            pdf.draw(page, in: box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return url
    }
}

private extension CGContext {
    func image() throws -> CGImage { try XCTUnwrap(makeImage()) }
}
