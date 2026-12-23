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

/// Re-validates a compressed/OCR'd output before it is called done (spec §5.4). Asserts the
/// output opens, has the **same page count** as the input, and that N sample pages **render
/// without error and are non-blank** — catching blank-page / stream corruption that "it opens"
/// alone would miss. An output whose pages PDFKit returns in another order than its page tree is
/// refused too: the user would see one page twice and another not at all. So is one that does not
/// hold every attached file of the input, byte for byte. It does **not**
/// pixel-compare against the input: lossy compression legitimately changes appearance.
struct OutputValidator {
    let service: PDFService

    init(service: PDFService = PDFService()) {
        self.service = service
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
        if !outputDoc.keepsAttachedFiles(of: inputDoc) {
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
                let input = try Ink(service.render(inPage, maxDimension: 800))
                let output = try Ink(service.render(outPage, maxDimension: 800))
                let inInk = input.share(below: Self.inkLimit)
                let outInk = output.share(below: Self.inkLimit)
                // An input page with no ink to lose gets no RELATIVE test — every ratio against a
                // near-zero denominator is noise — but it still gets the absolute one. Skipping the
                // page outright is how an inverted page hid: the corruption the ceiling exists for
                // is most visible on exactly the pages the floor excludes. Not counted as
                // `compared`: surviving a flood check is not evidence the page carried content, so
                // it must not suppress the widened pass below.
                guard inInk >= Self.contentFloor else {
                    if !Self.agreesWithPaper(input, output, outInk <= Self.floodedInkCeiling) {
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
                if !Self.agreesWithPaper(input, output, kept) { return (compared, false) }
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

    /// Ink fraction above which an INPUT page is deemed to carry real content. With row padding
    /// no longer miscounted (see `inkRatio`), a truly empty page measures 0.0, so this sits just
    /// above zero: measured fixtures are blank 0.0, sparse scan 0.020, text page 0.086, photo 0.90.
    private static let contentFloor = 0.005
    /// The output must retain at least this fraction of the input page's ink; below it, the page
    /// has effectively lost its content (compression corruption). Lossy downsampling preserves the
    /// bulk of a page's ink coverage, so a genuine compressed page stays well above this.
    private static let minRetainedInk = 0.3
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

    /// A sample darker than this carries ink, whatever the paper.
    private static let inkLimit = 245
    /// Paper darker than this may be a picture, whose commonest brightness says nothing of its paper.
    private static let darkestPaper = 216
    /// The furthest a re-encode moves the brightness of light paper (measured: 5, at Smallest).
    private static let maxPaperDrift = 5
    /// Ink this far below the input's paper must still be there in the output, at `keptDepth`. The
    /// gap leaves room for pale ink that a re-encode makes a little paler.
    private static let clearDepth = 11
    private static let keptDepth = 9
    /// The least ink that counts once the paper's own grain is left out: a faint signature
    /// covers 0.002 to 0.004 of a page.
    private static let faintFloor = 0.001

    /// `verdict`, the one reached with `inkLimit`, put right by what light paper shows.
    ///
    /// Paper about as bright as `inkLimit` counts as all ink or as none after a shift too small to
    /// see, so a good page can fail there. On tinted paper, all of it ink, a lost stamp changes
    /// nothing. Ink measured from each page's own paper sees through both.
    private static func agreesWithPaper(_ input: Ink, _ output: Ink, _ verdict: Bool) -> Bool {
        let drift = abs(output.paper - input.paper)
        guard min(input.paper, output.paper) >= darkestPaper, drift <= maxPaperDrift else { return verdict }

        let clearInk = input.share(below: input.paper - clearDepth - drift)
        if clearInk >= contentFloor,
           output.share(below: output.paper - keptDepth) < clearInk * minRetainedInk { return false }
        if verdict { return true }

        let depth = input.grainDepth
        let inInk = input.share(below: input.paper - depth)
        let outInk = output.share(below: output.paper - depth)
        if inInk >= faintFloor, outInk < inInk * minRetainedInk { return false }
        return outInk <= min(max(inInk, contentFloor) * maxRetainedInk, inInk + maxInkGain)
    }
}

/// How many sampled pixels of a page have each brightness, by their darkest channel.
///
/// Rows are addressed via `bytesPerRow` and sampled only across the real `width`. A CGImage
/// row is padded to an alignment boundary (measured here: 2496 vs 618×4 = 2472, i.e. 24 bytes
/// a row), and those padding bytes are zero — walking the buffer flat reads them as black and
/// counts them as ink. That inflated every ratio by roughly the padding fraction (~1%), which
/// is the same order as a blank page's true ink, blinding the blank-page check completely.
private struct Ink {
    private let counts: [Int]
    private let total: Int
    /// The commonest brightness: on a page of text, its paper.
    let paper: Int

    init(_ image: CGImage) {
        let counts = Self.count(image)
        self.counts = counts
        total = counts.reduce(0, +)
        paper = counts.indices.max { counts[$0] < counts[$1] } ?? 0
    }

    /// Fraction of the samples darker than `limit`.
    func share(below limit: Int) -> Double {
        total > 0 ? Double(counts.prefix(max(0, limit)).reduce(0, +)) / Double(total) : 0
    }

    /// How far below the paper its own grain can reach. Ink is darker than paper, so the grain is
    /// read from the bright side, where only paper is.
    var grainDepth: Int {
        var brighter = 0
        let brightest = counts.indices.last { level in
            brighter += counts[level]
            return Double(brighter) >= Double(total) * 0.01
        }
        return min(10, max(3, (brightest ?? paper) - paper + 2))
    }

    private static func count(_ image: CGImage) -> [Int] {
        var counts = [Int](repeating: 0, count: 256)
        guard let data = image.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else { return counts }
        let length = CFDataGetLength(data)
        let bytesPerPixel = max(1, image.bitsPerPixel / 8)
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        guard bytesPerPixel >= 3, length > 0, width > 0, height > 0,
              rowBytes >= width * bytesPerPixel else { return counts }

        // Sample on a square grid so roughly `target` pixels are inspected regardless of size.
        let target = 6000
        let step = max(1, Int((Double(width) * Double(height) / Double(target)).squareRoot()))
        var y = 0
        while y < height {
            let rowStart = y * rowBytes
            var x = 0
            while x < width {
                let o = rowStart + x * bytesPerPixel
                guard o + 2 < length else { break }
                counts[Int(min(ptr[o], ptr[o + 1], ptr[o + 2]))] += 1
                x += step
            }
            y += step
        }
        return counts
    }
}
