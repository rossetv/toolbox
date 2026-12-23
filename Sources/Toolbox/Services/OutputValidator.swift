// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import Foundation
import PDFKit

/// The files attached to the PDF cannot be shown to have come through, because one of them is too
/// large to compare.
struct AttachmentTooLargeError: LocalizedError {
    var errorDescription: String? { "Has an attached file too large to check. Left unchanged." }
}

/// Re-validates a compressed/OCR'd output before it is called done (spec §5.4). Asserts the output
/// opens, has the **same page count** as the input, and that N sample pages **render without error
/// and are non-blank** — catching blank-page / stream corruption that "it opens" alone would miss.
/// So is a page on which something drawn is gone, however little of the page it was; what only came
/// out paler is not. An output whose pages PDFKit returns in another order than its page tree is
/// refused too: the user would see one page twice and another not at all. So is one that does not
/// hold every attached file of the input, byte for byte. It does **not** pixel-compare against the
/// input: lossy compression legitimately changes appearance.
struct OutputValidator {
    let service: PDFService
    private let maxSearchWork: Int

    init(service: PDFService = PDFService(), maxSearchWork: Int = PDFDocument.maxSearchWork) {
        self.service = service
        self.maxSearchWork = maxSearchWork
    }

    /// - Parameter password: opens both files. Without one, neither may need one. Whether the lock is
    ///   the right one is for `LockedPDF.check` to say.
    func validate(input: URL, output: URL, password: String? = nil, samplePages: Int = 3) throws -> Bool {
        guard let inputDoc = Self.reference(input, password: password),
              let outputDoc = PDFDocument(url: output), outputDoc.isLocked == (password != nil),
              password.map(outputDoc.unlock(withPassword:)) ?? true else {
            return false
        }
        guard outputDoc.pageCount > 0, outputDoc.pageCount == inputDoc.pageCount,
              !(PDFDocument.isLinearised(output) && outputDoc.hasMisplacedPages()) else {
            return false
        }
        if try !outputDoc.hasEveryAttachedFile(of: inputDoc, maxSearchWork: maxSearchWork) {
            guard inputDoc.canCompareAttachedFiles() else { throw AttachmentTooLargeError() }
            return false
        }
        return try keepsInk(of: inputDoc, in: outputDoc, samplePages: samplePages)
    }

    private static func reference(_ input: URL, password: String?) -> PDFDocument? {
        if let password { return try? LockedPDF(opening: input, password: password).document }
        // An input that cannot be read in order is still a fair, if weaker, reference.
        // Only a wrong hint table can be put right, and checking every page of a long file is slow.
        let ordered = PDFDocument.isLinearised(input) ? PDFDocument.inPageOrder(input) : nil
        return ordered ?? PDFDocument(url: input)
    }

    /// Whether N sample pages of `outputDoc` render with about the ink they have in `inputDoc`, which
    /// must have as many pages.
    func keepsInk(of inputDoc: PDFDocument, in outputDoc: PDFDocument, samplePages: Int = 3) throws -> Bool {
        // Returns how many of `indices` actually carried content to compare (see the loop body),
        // and whether every one of those comparisons passed.
        func check(_ indices: [Int]) throws -> (compared: Int, ok: Bool) {
            var compared = 0
            for i in indices {
                guard let outPage = outputDoc.page(at: i),
                      let inPage = inputDoc.page(at: i) else { return (compared, false) }
                // Per-page render/release. Detect content-loss corruption by comparing ink to the
                // SAME input page, NOT against an absolute floor: a legitimately sparse page (a
                // few lines of text with wide margins) renders below any fixed "blank" threshold
                // yet is valid, so a fixed floor falsely rejects it. Instead: if the input page
                // carried real content and the output kept less than `minRetainedInk` of it, the
                // output lost its content → corrupt.
                let shown = Self.visible(inPage, at: 800)
                let inImage = try Self.crop(service.render(inPage, maxDimension: 800), to: shown)
                let outImage = try Self.crop(service.render(outPage, maxDimension: 800), to: shown)
                let inSquares = Squares(inImage), outSquares = Squares(outImage)
                if inSquares.haveLostAMark(in: outSquares) {
                    return (compared, false)
                }
                let inInk = Self.inkRatio(inImage), outInk = Self.inkRatio(outImage)
                // An input page with no ink to lose gets no RELATIVE test — every ratio against a
                // near-zero denominator is noise — but it still gets the absolute one. Skipping the
                // page outright is how an inverted page hid: the corruption the ceiling exists for
                // is most visible on exactly the pages the floor excludes. Not counted as
                // `compared`: surviving a flood check is not evidence the page carried content, so
                // it must not suppress the widened pass below.
                guard inInk >= Self.contentFloor else {
                    if outInk > Self.floodedInkCeiling, !Self.keepsInkOnItsPaper(inSquares, outSquares) {
                        return (compared, false)
                    }
                    continue
                }
                compared += 1
                // Bounded upwards too, by whichever of the two ceilings binds first. A one-sided
                // floor passes the worst corruption there is: an inverted or ink-flooded page
                // measures near 1.0 and sails through, so any future polarity or bitstream
                // regression would be delivered as a success rather than falling back. Compression
                // never multiplies a page's ink; this only catches damage. The RELATIVE ceiling
                // alone is blind on a dense page — its headroom grows with the denominator, so the
                // denser the page the bigger the flood it tolerates — which is what `maxInkGain`
                // closes.
                let kept = outInk >= inInk * Self.minRetainedInk
                    && outInk <= min(inInk * Self.maxRetainedInk, inInk + Self.maxInkGain)
                if kept { continue }
                // Fine print and thin rules are too small a part of a square to show in the second
                // look, so ink that is dark on any light paper must have been kept.
                let darkInk = Self.inkRatio(inImage, below: Self.darkInkLimit)
                if darkInk >= Self.contentFloor,
                   Self.inkRatio(outImage, below: Self.darkInkLimit) < darkInk * Self.minRetainedInk {
                    return (compared, false)
                }
                if !Self.keepsInkOnItsPaper(inSquares, outSquares) { return (compared, false) }
            }
            return (compared, true)
        }

        let indices = PDFService.sampleIndices(count: outputDoc.pageCount,
                                               sample: min(outputDoc.pageCount, samplePages))
        let (compared, ok) = try check(indices)
        guard ok else { return false }
        if compared > 0 { return true }

        // Every sampled INPUT page rendered below the content floor: `.sampleIndices` always
        // includes just the first and last page, so a document whose only real content sits
        // strictly between them can reach here with no content signal at all — "opens + same
        // page count" is not proof of anything. Widen before passing: a document that is genuinely
        // blank throughout (no comparable page anywhere) still passes, but real content hiding
        // outside the narrow sample gets its chance to be checked. The widened pass is an evenly
        // spread sample of at most `maxWidenedPages`, NOT the whole document: every page costs two
        // renders, so widening to a 2000-page scan is minutes of uninterruptible work for a check
        // that only needs to find one comparable page. No cancellation checks in here: every
        // production caller runs this inside `offloadBlocking`, where there is no current task
        // and a check would be a silent no-op — the bounded sample IS the responsiveness story,
        // and the callers hold their own post-await checks.
        let wideIndices = PDFService.sampleIndices(count: outputDoc.pageCount,
                                                   sample: min(outputDoc.pageCount, Self.maxWidenedPages))
        guard wideIndices.count > indices.count else { return true }   // nothing new to check
        let (_, wideOk) = try check(wideIndices)
        return wideOk
    }

    /// Ink fraction above which an INPUT page is deemed to carry real content. A blank white page
    /// measures 0.0, so this sits just above zero: measured fixtures are blank 0.0, sparse scan
    /// 0.020, text page 0.086, photo 0.90. Paper darker than the limit in `inkRatio` counts as ink.
    private static let contentFloor = 0.005
    /// The output must retain at least this fraction of the input page's ink; below it, the page
    /// has effectively lost its content (compression corruption). Lossy downsampling preserves the
    /// bulk of dark ink on white paper. A mark that keeps less than this of its darkness is gone.
    fileprivate static let minRetainedInk = 0.3
    /// The ceiling half of the same test. Deliberately generous — binarising a soft greyscale scan
    /// legitimately thickens strokes — while still an order of magnitude below an inversion, which
    /// turns a sparse page's ink ratio from roughly 0.02 to roughly 0.98.
    private static let maxRetainedInk = 3.0
    /// The other half of the ceiling: the most ink, in absolute page fraction, a re-encode may
    /// ADD. It exists because `maxRetainedInk` is a ratio, and a ratio's headroom scales with the
    /// page — the denser the input, the larger the flood it tolerates. Measured: an input page at
    /// 0.41 flooded to solid black reads 1.00, a ratio of 2.44, so the relative ceiling passes the
    /// exact corruption it was written to catch. No legitimate re-encode darkens a page by 35
    /// points of its area: binarising a soft greyscale scan thickens strokes and JPEG/CCITT
    /// artefact noise speckles the margins, but both stay in the low single digits (measured here:
    /// a dark page re-encoded darker gains 0.035), while a polarity or bitstream regression turns
    /// half the page or more. The two bind on either side of an input ink of 0.175 — below it the
    /// ratio is tighter, above it this is.
    ///
    /// Accepted limit: a page that was ALREADY near-black (a full-bleed photo at 0.90) flooded to
    /// 1.00 gains only 0.10 and still passes. Ink alone cannot separate those two pages, and
    /// false-rejecting every dark photo is the worse trade — the sparse and mid-density pages that
    /// make up a scan carry the signal instead.
    private static let maxInkGain = 0.35
    /// The ceiling for a page the relative test cannot judge (input ink below `contentFloor`).
    /// Absolute, because there is no meaningful denominator: measured, such a page's legitimate
    /// output is 0.0 (blank) to 0.001 (a folio number reads 0.0003), while the flood this catches
    /// — an inversion or a bitstream regression — reads 0.98 to 1.00. Half the page is nowhere
    /// near either population, so it cannot false-reject and cannot miss a flood.
    private static let floodedInkCeiling = 0.5
    /// Page cap on the widened pass. Every widened page costs two 800 px renders, so the whole
    /// document is not an option on the thousand-page scans this tool exists for; a spread sample
    /// this size is ample to find one comparable page in a document that has any.
    private static let maxWidenedPages = 64

    /// The most a page's paper may change, in levels of 255, for its ink to be measured from the
    /// paper. Paper this close to white may come back white; a page with more tint may not.
    private static let maxPaperChange = 10.0
    /// Darker than any paper the second look takes, with its grain.
    private static let darkInkLimit = 215

    /// The ink test again, for a page that failed it, with ink measured from each page's own paper.
    ///
    /// Paper about as bright as the limit in `inkRatio` counts as all ink or as none after a change
    /// nobody can see, and grain has the same effect.
    private static func keepsInkOnItsPaper(_ input: Squares, _ output: Squares) -> Bool {
        guard let before = input.paper, let after = output.paper,
              abs(before - after) <= maxPaperChange else { return false }
        let depth = input.inkDepth
        let inInk = input.share(darkerThanPaperBy: depth), outInk = output.share(darkerThanPaperBy: depth)
        if inInk >= contentFloor, outInk < inInk * minRetainedInk { return false }
        return outInk <= min(max(inInk, contentFloor) * maxRetainedInk, inInk + maxInkGain)
    }

    /// The part of a page that viewers show, in pixels of its image when that is `maxDimension` long.
    private static func visible(_ page: PDFPage, at maxDimension: CGFloat) -> CGRect {
        let toImage = page.transform(for: .mediaBox)
        let whole = page.bounds(for: .mediaBox).applying(toImage)
        let shown = page.bounds(for: .cropBox).applying(toImage)
        let scale = maxDimension / max(whole.width, whole.height, 1)
        return CGRect(x: (shown.minX - whole.minX) * scale, y: (whole.maxY - shown.maxY) * scale,
                      width: shown.width * scale, height: shown.height * scale)
    }

    /// The pixels whose middle is inside `area`, or the whole image where there are none. Ghostscript
    /// drops what lies outside the crop box, which would count as lost.
    private static func crop(_ image: CGImage, to area: CGRect) -> CGImage {
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let inside = area.insetBy(dx: 0.5, dy: 0.5).integral.intersection(whole)
        guard inside != whole, !inside.isEmpty, let part = image.cropping(to: inside),
              // A cropped image shares its parent's bytes, so it is drawn into bytes of its own.
              let context = CGContext(data: nil, width: part.width, height: part.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        return context.makeImage() ?? image
    }

    /// Fraction of sampled pixels that carry ink (are not near-white).
    ///
    /// Rows are addressed via `bytesPerRow` and sampled only across the real `width`. A CGImage
    /// row is padded to an alignment boundary (measured here: 2496 vs 618×4 = 2472, i.e. 24 bytes
    /// a row), and those padding bytes are zero — walking the buffer flat reads them as black and
    /// counts them as ink. That inflated every ratio by roughly the padding fraction (~1%), which
    /// is the same order as a blank page's true ink, blinding the blank-page check completely.
    private static func inkRatio(_ image: CGImage, below limit: Int = 245) -> Double {
        guard let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return 0 }
        let length = CFDataGetLength(data)
        let bytesPerPixel = max(1, image.bitsPerPixel / 8)
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        guard bytesPerPixel >= 3, length > 0, width > 0, height > 0,
              rowBytes >= width * bytesPerPixel else { return 0 }

        // Sample on a square grid so roughly `target` pixels are inspected regardless of size.
        let target = 6000
        let step = max(1, Int((Double(width) * Double(height) / Double(target)).squareRoot()))
        var nonWhite = 0
        var total = 0
        var y = 0
        while y < height {
            let rowStart = y * rowBytes
            var x = 0
            while x < width {
                let o = rowStart + x * bytesPerPixel
                guard o + 2 < length else { break }
                if Int(ptr[o]) < limit || Int(ptr[o + 1]) < limit || Int(ptr[o + 2]) < limit { nonWhite += 1 }
                total += 1
                x += step
            }
            y += step
        }
        return total > 0 ? Double(nonWhite) / Double(total) : 0
    }
}

/// A rendered page as the average brightness of small squares, by the darkest channel. Averages
/// hold through JPEG and through resampling, and they even out grain.
private struct Squares {
    /// In pixels of the 800 a page is rendered at: 1.5 mm on A4, about one JPEG block of the result.
    private static let side = 4
    /// How far a square looks for paper, in squares: 3.5 inches on A4, so that a mark up to seven
    /// inches across is found. Further, and light that is uneven over the whole page would count.
    private static let paperReach = 60
    /// The least a mark is darker than its paper, in levels of 255. A strong JPEG moves pale areas
    /// by six.
    private static let markDepth = 12.0
    /// How far below the page's paper a square counts as ink, however smooth the paper.
    private static let leastInkDepth = 6.0
    /// The least of both on a grainy page, as a multiple of how much its plain squares differ.
    private static let grainMargin = 6.0
    /// Fewest connected squares that make a mark; dust covers fewer.
    private static let smallestMark = 5

    private let columns: Int
    private let rows: Int
    private let levels: [Double]

    init(_ image: CGImage) {
        let side = Self.side, width = image.width, height = image.height, rowBytes = image.bytesPerRow
        let bytesPerPixel = image.bitsPerPixel / 8
        columns = width / side
        rows = height / side
        guard bytesPerPixel >= 3, columns > 0, rows > 0, let data = image.dataProvider?.data,
              let pixels = CFDataGetBytePtr(data), CFDataGetLength(data) >= rowBytes * height else {
            levels = []
            return
        }
        var sums = [Int](repeating: 0, count: columns * rows)
        for y in 0..<rows * side {
            for column in 0..<columns {
                var sum = 0
                var o = y * rowBytes + column * side * bytesPerPixel
                for _ in 0..<side {
                    sum += Int(min(pixels[o], pixels[o + 1], pixels[o + 2]))
                    o += bytesPerPixel
                }
                sums[y / side * columns + column] += sum
            }
        }
        levels = sums.map { Double($0) / Double(side * side) }
    }

    /// The brightness three quarters of the squares do not pass: between lines and in margins, there
    /// is that much paper on a page of text. Nil for a page too narrow to measure.
    var paper: Double? { levels.isEmpty ? nil : Self.value(at: 0.75, of: levels.sorted()) }

    /// How far below the paper a square is ink and not grain.
    var inkDepth: Double { max(Self.leastInkDepth, Self.grainMargin * depths().grain) }

    func share(darkerThanPaperBy depth: Double) -> Double {
        let limit = (paper ?? 0) - depth
        return Double(levels.filter { $0 < limit }.count) / Double(max(1, levels.count))
    }

    /// Whether something drawn is gone from `output`.
    ///
    /// It is gone when connected squares, darker than the paper on both sides of them, have come
    /// back about as bright as their paper. A shadow at the edge has paper on one side only.
    func haveLostAMark(in output: Squares) -> Bool {
        guard columns == output.columns, rows == output.rows, levels.count == output.levels.count else { return false }
        // Nearly every page ends here: a mark cannot go without its squares getting brighter.
        let leastRise = Self.markDepth * (1 - OutputValidator.minRetainedInk)
        guard levels.indices.lazy.filter({ output.levels[$0] - levels[$0] >= leastRise })
            .prefix(Self.smallestMark).count == Self.smallestMark else { return false }

        let before = depths(), after = output.depths()
        let limit = max(Self.markDepth, Self.grainMargin * before.grain)
        /// What is left of a square's mark. Paper that got brighter or darker around it can mislead
        /// either measure, so the kinder one counts.
        func left(_ square: Int) -> Double {
            max(after.depths[square], before.depths[square] - (output.levels[square] - levels[square]))
        }
        var gone = before.depths.indices.map { square in
            before.depths[square] > limit
                && left(square) < before.depths[square] * OutputValidator.minRetainedInk
        }
        /// Whether a square touches nothing about as dark that is still there. Beside what stays, it may
        /// be the soft edge of a photo or a line, drawn again a little sharper.
        func standsClear(_ square: Int) -> Bool {
            let brightest = levels[square] + leastRise
            return !neighbours(of: square).contains { output.levels[$0] < brightest }
        }
        for start in gone.indices where gone[start] {
            var pending = [start], patch = Set([start]), around = Set<Int>()
            gone[start] = false
            while let square = pending.popLast() {
                for next in neighbours(of: square) {
                    around.insert(next)
                    guard gone[next] else { continue }
                    gone[next] = false
                    patch.insert(next)
                    pending.append(next)
                }
            }
            guard patch.filter(standsClear).count >= Self.smallestMark else { continue }
            let had = patch.reduce(0) { $0 + before.depths[$1] }
            // The mark may have moved or blurred into the squares around it, so what they gained
            // counts. What they had is other ink, such as the line a signature stands on.
            let gained = around.subtracting(patch).reduce(0) { $0 + max(0, after.depths[$1] - before.depths[$1]) }
            let kept = patch.reduce(gained) { $0 + max(0, left($1)) }
            if kept < had * OutputValidator.minRetainedInk { return true }
        }
        return false
    }

    /// The square itself and those that touch it.
    private func neighbours(of square: Int) -> [Int] {
        let row = square / columns, column = square % columns
        return (max(0, row - 1)...min(rows - 1, row + 1)).flatMap { y in
            (max(0, column - 1)...min(columns - 1, column + 1)).map { y * columns + $0 }
        }
    }

    /// How far each square is below the paper on both sides of it, along its row or its column. Plain
    /// paper reads about 0; `grain` says how much it varies.
    private func depths() -> (depths: [Double], grain: Double) {
        let lightest = levels.max() ?? 0
        func paper(from column: Int, _ row: Int, _ dx: Int, _ dy: Int) -> Double {
            var brightest = 0.0
            for step in 1...Self.paperReach {
                guard brightest < lightest else { break }
                let x = column + dx * step, y = row + dy * step
                guard x >= 0, y >= 0, x < columns, y < rows else { break }
                brightest = max(brightest, levels[y * columns + x])
            }
            return brightest
        }
        var depths = levels
        for row in 0..<rows {
            for column in 0..<columns {
                let around = max(min(paper(from: column, row, 1, 0), paper(from: column, row, -1, 0)),
                                 min(paper(from: column, row, 0, 1), paper(from: column, row, 0, -1)))
                depths[row * columns + column] = around - levels[row * columns + column]
            }
        }
        // Read from the brighter squares, as the others may hold ink.
        let sorted = depths.sorted()
        let usual = Self.value(at: 0.25, of: sorted)
        return (depths.map { $0 - usual }, usual - Self.value(at: 0.05, of: sorted))
    }

    private static func value(at share: Double, of sorted: [Double]) -> Double {
        sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))]
    }
}
