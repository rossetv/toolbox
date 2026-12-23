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
///    either test, yet it is lighter than the threshold and would turn white (`PaleMarks`).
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
        for y in 0..<height {
            let rowStart = y * rowBytes
            let outStart = y * outRow
            for x in 0..<width {
                let o = rowStart + x * bytesPerPixel
                let luminance = (Int(ptr[o]) * 299 + Int(ptr[o + 1]) * 587 + Int(ptr[o + 2]) * 114) / 1000
                if luminance <= threshold {
                    bits[outStart + x / 8] &= ~(UInt8(0x80) >> UInt8(x % 8))   // 0 = black
                }
            }
        }
        let bitmap = BilevelBitmap(width: width, height: height, bytesPerRow: outRow, bits: bits)
        let marks = PaleMarks(pixels: ptr, bytesPerPixel: bytesPerPixel, rowBytes: rowBytes,
                              bitmap: bitmap, threshold: Double(threshold), dpi: dpi)
        return marks.areErased ? nil : bitmap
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

/// Looks for what a reduced page has lost: marks darker than the paper around them that turned white.
///
/// The page is averaged over square cells of 8 pixels at 150 dpi. That is one JPEG block, whose
/// average its compression keeps. Ink and its blurred edge are left out, so what remains of a cell is
/// paper unless something is drawn there, on blank paper or between the lines of a text.
private struct PaleMarks {
    /// Levels below its paper at which a cell counts as marked. A thin line fills only part of a cell:
    /// one a point wide and 16 levels darker than the paper reads 4.
    private static let depth = 4.0
    /// The same limit on a grainy page, in standard deviations of that page's own cells. Each is held
    /// against the brightest of several others, so plain paper often reaches three.
    private static let grainDeviations = 5.0
    /// How many cells away paper is looked for. Further, and soft shading would count as a mark.
    private static let reach = 3
    /// Least share of a cell that must be clear of ink for its average to be used.
    private static let clearShare = 1.0 / 8
    /// Largest share of black that can be grain in a mark close to the threshold.
    private static let speckledShare = 1.0 / 3
    /// Fewest touching cells that make a mark. A speck of dust can touch four, at a corner.
    private static let smallestMark = 5
    /// The average from which what surrounds a scan is a white page, with the noise JPEG leaves there.
    private static let white = 252.0
    /// The outer cells of a page, a quarter of an inch, where the edge of the sheet can show as a line.
    private static let sheetEdge = 5

    private let columns: Int, rows: Int
    /// The average of each cell's pixels clear of ink, and the share of a whole cell they make up.
    private var level: [Double], clear: [Double]
    /// The same average for each quarter of each cell: upper left, upper right, lower left, lower right.
    private var quarterLevel: [Double]
    /// The average of all of each cell's pixels that turned white, and the share that turned black.
    private var white: [Double], black: [Double]
    private let threshold: Double
    /// Levels below its paper at which a whole cell stands out from the page's grain.
    private let grainLimit: Double

    init(pixels: UnsafePointer<UInt8>, bytesPerPixel: Int, rowBytes: Int,
         bitmap: BilevelBitmap, threshold: Double, dpi: CGFloat) {
        let width = bitmap.width, height = bitmap.height
        // Every second pixel each way is enough of a page rendered at 600 dpi.
        let pitch = max(1, Int((dpi / 300).rounded()))
        let samples = max(8, Int((dpi / CGFloat(pitch) * 8 / 150).rounded()))
        let side = samples * pitch
        let columns = (width + side - 1) / side, rows = (height + side - 1) / side
        let ink = bitmap.widened(by: side / 4)
        // Clear pixels are summed by quarters of a cell, whose spread tells the grain.
        var quarters = [(sum: Int, count: Int)](repeating: (0, 0), count: columns * rows * 4)
        var whites = [(sum: Int, count: Int)](repeating: (0, 0), count: columns * rows)
        var blacks = [Int](repeating: 0, count: columns * rows)
        for y in stride(from: 0, to: height, by: pitch) {
            let line = y * bitmap.bytesPerRow
            for half in 0..<columns * 2 {
                var clear = (sum: 0, count: 0), white = (sum: 0, count: 0), black = 0
                for x in stride(from: half * side / 2, to: min(width, (half + 1) * side / 2), by: pitch) {
                    let bit = UInt8(0x80) >> UInt8(x % 8)
                    guard bitmap.bits[line + x / 8] & bit != 0 else {
                        black += 1
                        continue
                    }
                    let pixel = pixels + y * rowBytes + x * bytesPerPixel
                    // The darkest channel: pale blue or yellow ink is nearly white in luminance.
                    let value = Int(min(pixel[0], pixel[1], pixel[2]))
                    white.sum += value
                    white.count += 1
                    if ink[line + x / 8] & bit != 0 {
                        clear.sum += value
                        clear.count += 1
                    }
                }
                let cell = y / side * columns + half / 2
                let quarter = cell * 4 + y % side * 2 / side * 2 + half % 2
                quarters[quarter].sum += clear.sum
                quarters[quarter].count += clear.count
                whites[cell].sum += white.sum
                whites[cell].count += white.count
                blacks[cell] += black
            }
        }

        level = [Double](repeating: 0, count: columns * rows)
        clear = level
        quarterLevel = quarters.map { $0.count > 0 ? Double($0.sum) / Double($0.count) : 255 }
        white = level
        black = level
        var spreads: [Double] = []
        for cell in level.indices {
            let parts = quarters[cell * 4..<cell * 4 + 4]
            let count = parts.reduce(0) { $0 + $1.count }
            clear[cell] = Double(count) / Double(samples * samples)
            black[cell] = Double(blacks[cell]) / Double(blacks[cell] + whites[cell].count)
            if whites[cell].count > 0 { white[cell] = Double(whites[cell].sum) / Double(whites[cell].count) }
            guard count > 0 else { continue }
            let average = Double(parts.reduce(0) { $0 + $1.sum }) / Double(count)
            level[cell] = average
            if count == samples * samples {
                var squares = 0.0
                for part in parts {
                    let quarter: Double = Double(part.sum) / Double(part.count)
                    squares += pow(quarter - average, 2)
                }
                // The average of four quarters varies half as much as one of them.
                let variance: Double = squares / 3
                spreads.append(variance.squareRoot() / 2)
            }
        }
        // Read from the calmest tenth, as a ruled page has lines in most of its cells. The spread of
        // four values falls below 0.44 of the true one a tenth of the time.
        spreads.sort()
        let grain = spreads.isEmpty ? 0 : spreads[spreads.count / 10] / 0.44
        grainLimit = grain * Self.grainDeviations
        self.threshold = threshold
        self.columns = columns
        self.rows = rows
    }

    var areErased: Bool {
        let beyond = beyondTheSheet()
        var marked = level.indices.map { !beyond[$0] && isMarked($0, beyond) }
        clearSheetEdges(&marked)
        for start in marked.indices where marked[start] {
            var patch = [start], size = 0
            marked[start] = false
            while let cell = patch.popLast() {
                size += 1
                if size == Self.smallestMark { return true }
                for next in around(cell) where marked[next] {
                    marked[next] = false
                    patch.append(next)
                }
            }
        }
        return false
    }

    private func isMarked(_ cell: Int, _ beyond: [Bool]) -> Bool {
        let left = paper(from: cell, -1, 0, beyond), right = paper(from: cell, 1, 0, beyond)
        let up = paper(from: cell, 0, -1, beyond), down = paper(from: cell, 0, 1, beyond)
        let brightest = max(left, right, up, down)
        if clear[cell] >= Self.clearShare {
            // Light falls off toward a gutter or an edge, so a step with paper on one side only has to
            // be twice as deep.
            let depth = max(max(min(left, right), min(up, down)) - level[cell], (brightest - level[cell]) / 2)
            if depth > max(Self.depth, grainLimit / clear[cell].squareRoot()) { return true }
        }
        // Grain takes parts of a mark close to the threshold across it. What stays white there is
        // nearer the threshold than the paper; beside real ink it is mostly paper.
        return black[cell] < Self.speckledShare && white[cell] < (threshold + brightest) / 2
    }

    /// The brightest cell within reach one way, or 0.
    private func paper(from cell: Int, _ dx: Int, _ dy: Int, _ beyond: [Bool]) -> Double {
        var brightest = 0.0
        for step in 1...Self.reach {
            let x = cell % columns + dx * step, y = cell / columns + dy * step
            guard x >= 0, y >= 0, x < columns, y < rows, !beyond[y * columns + x] else { break }
            if clear[y * columns + x] >= 2 * Self.clearShare { brightest = max(brightest, level[y * columns + x]) }
        }
        return brightest
    }

    /// The blank surface around a scan's sheet, lighter than the sheet, with the cells its edge runs
    /// through: the white of a larger page, or a scanner's lid. None when anything lies on it, as it is
    /// then paper itself, and none when the sheet may be a tinted area of a lighter page.
    private func beyondTheSheet() -> [Bool] {
        let none = [Bool](repeating: false, count: level.count)
        let besideInk = level.indices.filter { black[$0] > 0 && clear[$0] >= 2 * Self.clearShare }
        guard !besideInk.isEmpty else { return none }
        let paper = besideInk.map { level[$0] }.sorted()[besideInk.count / 2]
        let lighter = paper + max(Self.depth, grainLimit)
        guard besideInk.filter({ level[$0] > lighter }).count < Self.smallestMark else { return none }

        func isAtPageEdge(_ cell: Int) -> Bool {
            let column = cell % columns, row = cell / columns
            return column == 0 || row == 0 || column == columns - 1 || row == rows - 1
        }
        /// The cells that touch those of `found`, one after another, for which `belongs` holds.
        func spread(from found: [Int], _ seen: inout [Bool], _ belongs: (Int) -> Bool) -> [Int] {
            var found = found, next = 0
            for cell in found { seen[cell] = true }
            while next < found.count {
                for cell in around(found[next]) where !seen[cell] && belongs(cell) {
                    seen[cell] = true
                    found.append(cell)
                }
                next += 1
            }
            return found
        }
        var beyond = none
        let blank = spread(from: level.indices.filter { isAtPageEdge($0) && level[$0] > lighter }, &beyond) {
            level[$0] > lighter
        }
        guard !blank.isEmpty else { return none }

        // Only the sheet may be left, in one piece.
        var seen = beyond, pieces: [[Int]] = []
        for cell in level.indices where !seen[cell] {
            let piece = spread(from: [cell], &seen) { _ in true }
            if piece.count >= Self.smallestMark { pieces.append(piece) }
        }
        guard pieces.count == 1 else { return none }
        let blankTotal: Double = blank.reduce(0) { $0 + level[$1] }
        let isWhite = blankTotal / Double(blank.count) >= Self.white
        let isMostOfThePage = pieces[0].count * 2 > level.count && pieces[0].contains(where: isAtPageEdge)
        guard isWhite || isMostOfThePage else { return none }
        for cell in blank { for edge in around(cell) { beyond[edge] = true } }
        return beyond
    }

    /// Takes out what runs unbroken along the whole of one side of the page, close to it, and is either
    /// a thin line, the sheet's own edge, or a shadow that fades inwards.
    private func clearSheetEdges(_ marked: inout [Bool]) {
        /// - Parameters:
        ///   - across: how far apart in a cell the two quarters are that lie side by side across the line.
        ///   - cell: the cell of a line of the band at a place along it.
        func takeOut(_ band: Range<Int>, of lines: Int, along length: Int, across: Int, _ cell: (Int, Int) -> Int) {
            let isFirst = band.lowerBound == 0
            let outward: [Int] = isFirst ? Array(band) : band.reversed()
            let sides: [Int] = isFirst ? [0, across] : [across, 0]
            let innermost: Int = outward[outward.count - 1], inwards: Int = isFirst ? 1 : -1
            var further: [Int] = []
            for step in 1...Self.reach {
                let line: Int = innermost + step * inwards
                if line >= 0, line < lines { further.append(line) }
            }
            let limit = max(Self.depth, grainLimit)
            let found = (0..<length).filter { place in
                let cells = outward.map { cell($0, place) }
                guard cells.contains(where: { marked[$0] }) else { return false }
                // As far as the text, whose cells are not whole.
                let inner: [Int] = Array(further.map { cell($0, place) }.prefix { clear[$0] == 1 })
                let all: [Int] = cells + inner
                let paper: Double = all.map { level[$0] }.max() ?? 0
                func halves(_ cells: [Int]) -> [Double] {
                    var halves: [Double] = []
                    for cell in cells {
                        for side in sides {
                            let quarter: Int = cell * 4 + side
                            let sum: Double = quarterLevel[quarter] + quarterLevel[quarter + 3 - across]
                            halves.append(sum / 2)
                        }
                    }
                    return halves
                }
                // A line is at most two half cells wide, some four points. More is a bar that someone drew.
                if halves(cells).filter({ $0 < paper - limit }).count <= 2 { return true }
                // The edge of a bar is one step, at most split over two half cells.
                // A last cell cut short by the page can have an empty half, which reads 255.
                let steps = halves(all).drop { $0 == 255 }
                let depth: Double = paper - (steps.first ?? paper)
                let largestStep: Double = depth / 3 + grainLimit / 2
                return depth > limit && zip(steps, steps.dropFirst()).allSatisfy { abs($1 - $0) < largestStep }
            }
            guard let first = found.first, let last = found.last, first <= 1, last >= length - 2,
                  found.count * 10 >= length * 9 else { return }
            for place in found { for line in band { marked[cell(line, place)] = false } }
        }
        let wide = min(Self.sheetEdge, columns), high = min(Self.sheetEdge, rows)
        for band in [0..<wide, columns - wide..<columns] {
            takeOut(band, of: columns, along: rows, across: 1) { $1 * columns + $0 }
        }
        for band in [0..<high, rows - high..<rows] {
            takeOut(band, of: rows, along: columns, across: 2) { $0 * columns + $1 }
        }
    }

    private func around(_ cell: Int) -> [Int] {
        let column = cell % columns, row = cell / columns
        var cells: [Int] = []
        for y in max(0, row - 1)...min(rows - 1, row + 1) {
            for x in max(0, column - 1)...min(columns - 1, column + 1) where x != column || y != row {
                cells.append(y * columns + x)
            }
        }
        return cells
    }
}

private extension BilevelBitmap {
    /// The bits with every black pixel widened by `reach` pixels each way.
    func widened(by reach: Int) -> [UInt8] {
        var bits = bits, sideways = bits, covered = 0
        // Each step may leave no gap in what the last one covered, nor pass the byte beside it.
        while covered < reach {
            let step = min(2 * covered + 1, reach - covered, 7), shift = UInt8(step), rest = UInt8(8 - step)
            bits.withUnsafeBufferPointer { from in
                sideways.withUnsafeMutableBufferPointer { to in
                    for y in 0..<height {
                        for i in y * bytesPerRow..<(y + 1) * bytesPerRow {
                            let before = i > y * bytesPerRow ? from[i - 1] : 0xFF
                            let after = i + 1 < (y + 1) * bytesPerRow ? from[i + 1] : 0xFF
                            let right: UInt8 = from[i] >> shift | before << rest
                            let left: UInt8 = from[i] << shift | after >> rest
                            to[i] = from[i] & right & left
                        }
                    }
                }
            }
            sideways.withUnsafeBufferPointer { from in
                bits.withUnsafeMutableBufferPointer { to in
                    for y in 0..<height {
                        let above = max(0, y - step) * bytesPerRow, below = min(height - 1, y + step) * bytesPerRow
                        for i in 0..<bytesPerRow {
                            to[y * bytesPerRow + i] = from[y * bytesPerRow + i] & from[above + i] & from[below + i]
                        }
                    }
                }
            }
            covered += step
        }
        return bits
    }
}
