// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import Foundation

/// A page reduced to one bit per pixel, rows packed MSB-first with **0 = black** — the
/// `DeviceGray` convention, so the bits drop straight into a 1-bit `CGImage`.
struct BilevelBitmap: Equatable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    /// One bit per pixel, MSB first: 1 is white, 0 is black — `/DeviceGray` semantics.
    let bits: [UInt8]

    /// The bitmap as a 1-bit `/DeviceGray` image, ready for CCITT encoding.
    var cgImage: CGImage? {
        guard width > 0, height > 0, bits.count >= bytesPerRow * height else { return nil }
        guard let provider = CGDataProvider(data: Data(bits) as CFData) else { return nil }
        return CGImage(width: width,
                       height: height,
                       bitsPerComponent: 1,
                       bitsPerPixel: 1,
                       bytesPerRow: bytesPerRow,
                       space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider,
                       decode: nil,
                       shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}

/// Deciding whether a rendered page is *visually* two-tone, and reducing it to one bit per
/// pixel if it is. This is the front of Rung 2 (spec §5.1): `.scanBilevel` is **content-based**
/// (R2-N5), so an 8-bit greyscale scan that looks black-and-white qualifies and gets binarised —
/// which is what makes CCITT G4 possible on it, and where the large win lives.
///
/// **Binarisation is irreversible in appearance terms, so the gate is deliberately strict and
/// fails closed.** Two independent conditions, both of which a genuine document scan passes
/// comfortably and a photograph does not, and a third that looks for what those two let through:
///
/// 1. **Near-greyscale.** Almost no pixel may carry real colour. Luminance alone is not enough:
///    saturated yellow has luminance 226 and would sail through an extremes-only test, so a
///    yellow-on-white page would binarise to a blank sheet.
/// 2. **Two-tone luminance.** Almost every pixel must sit near black or near white; the
///    anti-aliased edges of glyphs are the only material occupants of the middle.
/// 3. **Nothing pale would vanish.** A grey stamp or a pencilled signature is too small to fail
///    either test, yet it is lighter than the threshold and would turn white (`erasesAMark`).
///
/// The page-level gate is applied per page and any failure sends the **whole document** back to
/// Rung 1 — per-page routing inside one document is v1.1 (spec §5.1).
enum BilevelScan {

    /// Fraction of pixels that must be near-black or near-white.
    static let extremeFraction = 0.92
    /// Luminance at or below which a pixel counts as near-black.
    static let darkCeiling = 40
    /// Luminance at or above which a pixel counts as near-white.
    static let lightFloor = 215
    /// Largest channel spread (max − min) a pixel may have and still count as grey. 25, not 40:
    /// inked stamps and pale security patterns live in the 25–40 band (the same band the MRC
    /// classifier's moderate-chroma gate exists for — DECISIONS.md 2026-07-24), and a ceiling of
    /// 40 was blind to them.
    static let chromaCeiling = 25
    /// Fraction of pixels allowed to carry real colour. A stamp, signature or logo occupies well
    /// under 2 % of a page's pixels, so the old 0.02 allowance binarised pages that visibly carry
    /// colour. Measured basis (2026-07-27), at both resolutions the gate runs at — the
    /// classifier's 1500 px sample and the Rung-2 page loop's `bilevelDPI` render (~3508 px for
    /// A4 at 300 DPI): one damaged field document whose inked stamps were flattened reads
    /// 0.011–0.019 at spread > 25 across both; three genuine B/W scan documents (including
    /// noisy/JPEG-cast pages) read ≤ 0.0019 at 1500 px and ≤ 0.0027 at engine resolution — so
    /// 0.005 sits ≥ 1.8× clear of both sides at both resolutions (2.2× on the colour side,
    /// 1.85× on the B/W side at engine resolution). Calibration basis is one
    /// separating document (n=1) plus three B/W documents (n=3) and the synthetic regression
    /// fixture; the residual risk is a B/W corpus outlier declining to Rung 1, which costs
    /// bytes, never quality.
    static let chromaFraction = 0.005

    /// Side of the square cells the page is averaged over to find pale marks, in inches: 8 pixels of
    /// a 150 dpi scan. That is one JPEG block, whose average its compression keeps.
    private static let cellSide: CGFloat = 8.0 / 150
    /// How far a cell looks for paper, in inches. Further, and the uneven light of a scanner would
    /// count; nearer, and the middle of a pale box would find no paper.
    private static let paperReach: CGFloat = 1
    /// Share of a cell that may turn black and still leave it judged, so that grain in a mark close
    /// to the threshold does not hide it.
    private static let speckShare = 0.02
    /// Levels below its paper at which a cell counts as marked. A pencil line fills only part of a
    /// cell: one a point wide and 16 levels darker than the paper reads 4. Print showing
    /// through from the back reads less while it is under some ten levels.
    private static let markDepth = 4.0
    /// The same limit on a grainy page, in standard deviations of that page's own cells: with some
    /// 35,000 cells on an A4 page, fewer would mark plain paper.
    private static let grainDeviations = 5.0
    /// Fewest connected cells that make a mark. A speck of dust can touch four, at a corner.
    private static let smallestMark = 5
    /// Cells from one part of a mark to the next across ink: 18 points, a line of 12-point text with
    /// its spacing.
    private static let lineOfText = 5

    /// What one pass over a rendered page measures.
    struct PageStatistics: Equatable {
        /// 256-bin luminance histogram over the sampled pixels.
        let histogram: [Int]
        let sampled: Int
        let extremes: Int
        let chromatic: Int

        /// Both gate conditions. See the type comment for why each exists.
        var isNearBilevel: Bool {
            guard sampled > 0 else { return false }
            return Double(extremes) / Double(sampled) > extremeFraction
                && Double(chromatic) / Double(sampled) <= chromaFraction
        }
    }

    /// Measure a rendered RGB page.
    ///
    /// Rows are addressed through `bytesPerRow` and read only across the real `width`. A
    /// `CGImage` row is padded to an alignment boundary and those padding bytes are zero:
    /// walking the buffer flat reads them as pure black, which counts them as "extreme" and
    /// biases the result **towards** declaring a page bilevel — precisely the wrong direction
    /// for a decision that then destroys the page's greys.
    static func analyse(_ image: CGImage) -> PageStatistics? {
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return nil }
        let length = CFDataGetLength(data)
        let bytesPerPixel = max(1, image.bitsPerPixel / 8)
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        guard bytesPerPixel >= 3, length > 0, width > 0, height > 0,
              rowBytes >= width * bytesPerPixel else { return nil }

        var histogram = [Int](repeating: 0, count: 256)
        var sampled = 0, extremes = 0, chromatic = 0
        for y in 0..<height {
            let rowStart = y * rowBytes
            for x in 0..<width {
                let o = rowStart + x * bytesPerPixel
                guard o + 2 < length else { break }
                let r = Int(ptr[o]), g = Int(ptr[o + 1]), b = Int(ptr[o + 2])
                let luminance = (r * 299 + g * 587 + b * 114) / 1000
                histogram[luminance] += 1
                sampled += 1
                if luminance <= darkCeiling || luminance >= lightFloor { extremes += 1 }
                if max(r, max(g, b)) - min(r, min(g, b)) > chromaCeiling { chromatic += 1 }
            }
        }
        return PageStatistics(histogram: histogram, sampled: sampled,
                              extremes: extremes, chromatic: chromatic)
    }

    /// Whether a rendered page is visually near-two-tone (spec R2-N5).
    static func isNearBilevel(_ image: CGImage) -> Bool {
        analyse(image)?.isNearBilevel ?? false
    }

    /// Reduce a rendered RGB page to one bit per pixel, or `nil` if the page **fails the gate** —
    /// the gate and the reduction are one call so no caller can binarise an ungated page.
    ///
    /// - Parameter dpi: the resolution `image` was rendered at.
    static func binarise(_ image: CGImage, dpi: CGFloat = 300) -> BilevelBitmap? {
        guard let stats = analyse(image), stats.isNearBilevel,
              let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else { return nil }
        let length = CFDataGetLength(data)
        let bytesPerPixel = max(1, image.bitsPerPixel / 8)
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        // Fail CLOSED on a short buffer rather than open: this is a destructive rebuild (the
        // page is about to be replaced by whatever this produces), so a data provider shorter
        // than the image it claims to back must abort, not silently return a bitmap padded with
        // white for the rows it couldn't read. Hoisted to a single upfront guard rather than a
        // per-row break, which left every unread row as pre-filled white — a wrong answer
        // returned as success. Unreachable with real CoreGraphics buffers.
        guard length >= rowBytes * height else { return nil }
        let threshold = otsuThreshold(stats.histogram)

        let outRow = (width + 7) / 8
        var bits = [UInt8](repeating: 0xFF, count: outRow * height)      // start all-white
        var cells = Cells(width: width, height: height, side: max(8, Int((dpi * cellSide).rounded())))
        for y in 0..<height {
            let rowStart = y * rowBytes
            let outStart = y * outRow
            for column in 0..<cells.columns {
                var brightness = 0
                for x in column * cells.side..<min(width, (column + 1) * cells.side) {
                    let o = rowStart + x * bytesPerPixel
                    let r = Int(ptr[o]), g = Int(ptr[o + 1]), b = Int(ptr[o + 2])
                    // The darkest channel: pale blue or yellow ink is nearly white in luminance.
                    brightness += min(r, g, b)
                    if (r * 299 + g * 587 + b * 114) / 1000 <= threshold {
                        bits[outStart + x / 8] &= ~(UInt8(0x80) >> UInt8(x % 8))   // 0 = black
                        cells.addBlack(x: x, y: y)
                    }
                }
                cells.brightness[y / cells.side * cells.columns + column] += brightness
            }
        }
        guard !erasesAMark(cells) else { return nil }
        return BilevelBitmap(width: width, height: height, bytesPerRow: outRow, bits: bits)
    }

    /// The page in square cells, the last row and column cut short by its edge.
    private struct Cells {
        let width: Int, height: Int, side: Int
        let columns: Int, rows: Int
        /// The sum of each cell's pixels.
        var brightness: [Int]
        /// Pixels turned black in each cell or within a quarter of a cell of it, where the blurred
        /// edge of ink would pass for a pale mark.
        private(set) var black: [Int]

        init(width: Int, height: Int, side: Int) {
            self.width = width
            self.height = height
            self.side = side
            columns = (width + side - 1) / side
            rows = (height + side - 1) / side
            brightness = [Int](repeating: 0, count: columns * rows)
            black = brightness
        }

        mutating func addBlack(x: Int, y: Int) {
            let near = side / 4
            for row in max(0, y - near) / side...min(height - 1, y + near) / side {
                for column in max(0, x - near) / side...min(width - 1, x + near) / side {
                    black[row * columns + column] += 1
                }
            }
        }

        func pixels(row: Int, column: Int) -> Int {
            min(side, width - column * side) * min(side, height - row * side)
        }
    }

    /// Whether the cells that stay white hold something darker than the paper around it, which would
    /// be gone from the page.
    ///
    /// A cell is compared with the paper on both sides of it, along its row or its column. The shadow
    /// at a page's edge, or a scan placed on a white page, has paper on one side only and is no mark.
    private static func erasesAMark(_ cells: Cells) -> Bool {
        let columns = cells.columns, rows = cells.rows
        let reach = Int(paperReach / cellSide)
        /// Each cell's average, nil where it holds ink.
        var levels = [Double?](repeating: nil, count: columns * rows)
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = row * columns + column, pixels = Double(cells.pixels(row: row, column: column))
                if Double(cells.black[cell]) <= pixels * speckShare {
                    levels[cell] = Double(cells.brightness[cell]) / pixels
                }
            }
        }

        /// The brightest cell one way, up to the first with ink.
        func paper(from column: Int, _ row: Int, _ dx: Int, _ dy: Int) -> Double {
            var brightest = 0.0
            for step in 1...reach {
                let x = column + dx * step, y = row + dy * step
                guard x >= 0, y >= 0, x < columns, y < rows, let level = levels[y * columns + x] else { break }
                brightest = max(brightest, level)
            }
            return brightest
        }
        var depths = [Double](repeating: 0, count: columns * rows)
        var measured: [Double] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let cell = row * columns + column
                guard let level = levels[cell] else { continue }
                let around = max(min(paper(from: column, row, 1, 0), paper(from: column, row, -1, 0)),
                                 min(paper(from: column, row, 0, 1), paper(from: column, row, 0, -1)))
                guard around > 0 else { continue }
                depths[cell] = around - level
                measured.append(depths[cell])
            }
        }
        guard !measured.isEmpty else { return false }

        // Medians, so that the marks themselves do not count as grain.
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        let usual = median(measured)
        let deviation = median(measured.map { abs($0 - usual) }) * 1.48
        let limit = max(markDepth, usual + grainDeviations * deviation)

        for start in depths.indices where depths[start] > limit {
            var patch = [start], size = 0
            depths[start] = 0
            while let cell = patch.popLast() {
                size += 1
                if size == smallestMark { return true }
                let row = cell / columns, column = cell % columns
                for (dx, dy) in [(1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1)] {
                    for step in 1...lineOfText {
                        let x = column + dx * step, y = row + dy * step
                        guard x >= 0, y >= 0, x < columns, y < rows else { break }
                        let next = y * columns + x
                        if depths[next] > limit {
                            depths[next] = 0
                            patch.append(next)
                        }
                        // Goes on only through ink, which cuts a mark drawn across it into pieces.
                        guard levels[next] == nil else { break }
                    }
                }
            }
        }
        return false
    }

    /// Otsu's method: the threshold maximising between-class variance over the histogram.
    ///
    /// Chosen over a fixed 50 % cut because a scan's paper is rarely white and its ink rarely
    /// black — a fixed threshold turns a slightly-grey background into solid ink (or loses light
    /// text entirely), while Otsu lands in the empty valley the gate has already proved exists.
    ///
    /// On a two-tone page that valley is *wide*, so every threshold across it scores identically
    /// and "first maximum wins" returns a value hard against the ink mode — where a single grain
    /// speck one level lighter than the darkest ink turns white. The **midpoint of the maximal
    /// plateau** is the standard remedy and the reason the plateau is tracked rather than a
    /// single best index.
    static func otsuThreshold(_ histogram: [Int]) -> Int {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return 127 }
        var sum = 0.0
        for (value, count) in histogram.enumerated() { sum += Double(value) * Double(count) }

        var sumBackground = 0.0, weightBackground = 0
        var plateauStart = 127, plateauEnd = 127, bestVariance = -1.0
        for t in 0..<256 {
            weightBackground += histogram[t]
            guard weightBackground > 0 else { continue }
            let weightForeground = total - weightBackground
            guard weightForeground > 0 else { break }
            sumBackground += Double(t) * Double(histogram[t])
            let meanBackground = sumBackground / Double(weightBackground)
            let meanForeground = (sum - sumBackground) / Double(weightForeground)
            let delta = meanBackground - meanForeground
            let variance = Double(weightBackground) * Double(weightForeground) * delta * delta
            if variance > bestVariance {
                bestVariance = variance
                plateauStart = t
                plateauEnd = t
            } else if variance == bestVariance {
                plateauEnd = t
            }
        }
        return (plateauStart + plateauEnd) / 2
    }
}
