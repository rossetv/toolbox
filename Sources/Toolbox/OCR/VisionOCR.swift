// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import Foundation
import Vision
import os

/// On-device text recognition over one rendered page image (spec §6). Returns Vision's
/// **normalised** bounding boxes verbatim (origin bottom-left, 0…1) — `PDFWriter`, not this
/// type, maps them into PDF user space. Runs entirely on-device (no network), honouring the
/// privacy contract.
struct VisionOCR {

    /// One recognised line, in the coordinates of the image that was read.
    struct Line {
        let text: String
        let boundingBox: CGRect
        /// Asked for only when a line has to be cut.
        let words: () -> [Word]
    }

    struct Word {
        let range: Range<String.Index>
        let boundingBox: CGRect
    }

    /// One Vision request over one image. It blocks its thread.
    var read: @Sendable (CGImage, OCROptions) throws -> [Line] = VisionOCR.readWithVision
    /// For the whole second reading of a page. A slow or busy Mac can take tens of seconds, and
    /// Vision has been seen to stall for minutes inside one request.
    var secondReadingLimit: TimeInterval = 60

    /// Recognise text in `image`. `options.accuracy` selects the recognition level and
    /// `options.languages` (empty = auto-detect) the recognition languages.
    func recognise(_ image: CGImage, options: OCROptions) async throws -> [PositionedText] {
        try await withCheckedThrowingContinuation { continuation in
            // Vision's request is synchronous CPU/ANE work — run it off the cooperative pool so
            // the ToolQueue concurrency cap stays real (ToolQueue's suspend-on-blocking contract).
            DispatchQueue.global(qos: .userInitiated).async { [read] in
                continuation.resume(with: Result {
                    try read(image, options).map { PositionedText(text: $0.text, boundingBox: $0.boundingBox) }
                })
            }
        }
    }

    /// A second reading of a page that gave nothing whole, in 2 x 3 overlapping parts. When it
    /// outlasts `secondReadingLimit`, returns the parts read by then and says so.
    func recogniseInParts(_ image: CGImage,
                          options: OCROptions) async throws -> (runs: [PositionedText], timedOut: Bool) {
        let (ended, continuation) = AsyncStream.makeStream(of: Bool.self)    // true: at the limit
        let found = OSAllocatedUnfairLock(initialState: [PositionedText]())
        // A request that has stalled cannot be interrupted, so nothing here waits for its thread:
        // the thread is left to finish by itself and reads no further part.
        let abandoned = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global(qos: .userInitiated).async { [read] in
            for row in 0..<Self.rows {
                for column in 0..<Self.columns {
                    guard !abandoned.withLock({ $0 }) else { return }
                    // A part that cannot be read leaves the page as the whole reading left it.
                    let part = (try? Self.readPart(column: column, row: row, of: image) {
                        try read($0, options)
                    }) ?? []
                    found.withLock { $0 += part }
                }
            }
            continuation.yield(false)
            continuation.finish()
        }
        Self.limits.asyncAfter(deadline: .now() + secondReadingLimit) {
            continuation.yield(true)
            continuation.finish()
        }
        defer { abandoned.withLock { $0 = true } }
        // Also returns as soon as the task is cancelled.
        var iterator = ended.makeAsyncIterator()
        let timedOut = await iterator.next() ?? false
        try Task.checkCancellation()
        return (found.withLock { $0 }, timedOut)
    }

    /// A queue of its own gets a thread even when stalled requests have filled the shared pool.
    private static let limits = DispatchQueue(label: "Toolbox.VisionOCR.limits")

    private static let columns = 2
    private static let rows = 3
    /// How far a part reaches past its cell on each side, as a share of the cell.
    private static let overlap: CGFloat = 0.06

    /// The words of one part whose centres lie in its own cell, so that a word in the overlap is
    /// kept once. Boxes are returned in the coordinates of the whole image.
    private static func readPart(column: Int, row: Int, of image: CGImage,
                                 read: (CGImage) throws -> [Line]) throws -> [PositionedText] {
        let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let cell = CGSize(width: page.width / CGFloat(columns), height: page.height / CGFloat(rows))
        // Pixels, origin top-left, as `cropping(to:)` takes them.
        let part = CGRect(x: CGFloat(column) * cell.width, y: CGFloat(row) * cell.height,
                          width: cell.width, height: cell.height)
            .insetBy(dx: -cell.width * overlap, dy: -cell.height * overlap)
            .integral.intersection(page)
        guard let crop = image.cropping(to: part) else { return [] }

        // Vision's boxes: 0...1, origin bottom-left.
        func onPage(_ box: CGRect) -> CGRect {
            CGRect(x: (part.minX + box.minX * part.width) / page.width,
                   y: (page.height - part.maxY + box.minY * part.height) / page.height,
                   width: box.width * part.width / page.width,
                   height: box.height * part.height / page.height)
        }
        func isOwn(_ box: CGRect) -> Bool {
            let centre = onPage(box)
            return min(Int(centre.midX * CGFloat(columns)), columns - 1) == column
                && min(Int((1 - centre.midY) * CGFloat(rows)), rows - 1) == row
        }

        return try read(crop).compactMap { line in
            var words = line.words()
            if words.isEmpty {
                words = [Word(range: line.text.startIndex..<line.text.endIndex, boundingBox: line.boundingBox)]
            }
            let kept = words.filter { isOwn($0.boundingBox) }
            guard let first = kept.first, let last = kept.last else { return nil }
            if kept.count == words.count {
                return PositionedText(text: line.text, boundingBox: onPage(line.boundingBox))
            }
            // Punctuation before the line's first word or after its last goes with that word.
            let start = first.range.lowerBound == words.first?.range.lowerBound
                ? line.text.startIndex : first.range.lowerBound
            let end = last.range.upperBound == words.last?.range.upperBound
                ? line.text.endIndex : last.range.upperBound
            let box = kept.dropFirst().reduce(first.boundingBox) { $0.union($1.boundingBox) }
            return PositionedText(text: String(line.text[start..<end]), boundingBox: onPage(box))
        }
    }

    @Sendable
    private static func readWithVision(_ image: CGImage, options: OCROptions) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = options.accuracy == .fast ? .fast : .accurate
        request.usesLanguageCorrection = true
        if options.languages.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else {
            request.recognitionLanguages = options.languages
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first,
                  !candidate.string.isEmpty else { return nil }
            let text = candidate.string
            return Line(text: text, boundingBox: observation.boundingBox) {
                var words: [Word] = []
                text.enumerateSubstrings(in: text.startIndex..., options: [.byWords, .substringNotRequired]) { _, range, _, _ in
                    let box = (try? candidate.boundingBox(for: range))?.boundingBox
                    words.append(Word(range: range, boundingBox: box ?? observation.boundingBox))
                }
                return words
            }
        }
    }
}
