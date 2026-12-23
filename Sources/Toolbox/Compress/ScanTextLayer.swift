// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreText
import PDFKit

/// Text that reads upright once its page is turned clockwise by `rotation` degrees: 0, 90, 180 or
/// 270. The runs are normalised to the page so turned.
struct TurnedText: Equatable {
    let rotation: Int
    var runs: [PositionedText]
}

/// Reads the invisible text of a scanned page so that a rebuilt page can carry it, every word
/// selectable where it was.
enum ScanTextLayer {
    private struct Word {
        let text: String
        /// On the page turned so that the word reads upright.
        let box: CGRect
        /// Degrees counter-clockwise from the page's own x axis to the direction the word reads in.
        let angle: Int
    }

    /// The page's text for the upright page that is rebuilt from it. Empty when the page has none.
    /// Nil when it cannot be carried over faithfully: a character that is unreadable or reads from
    /// right to left, or a word without a place.
    ///
    /// Leaves `page` with a crop box as large as its media box: PDFKit's copy of a page shares it.
    static func text(on page: PDFPage) -> [TurnedText]? {
        guard let visible = read(page) else { return nil }
        let mediaBox = page.bounds(for: .mediaBox)
        guard page.pageRef?.getBoxRect(.cropBox) != mediaBox else { return visible }
        // PDFKit leaves out what the crop box hides. Those pixels are kept, and so are their words.
        // Writing the page again can cost a font its letters.
        guard let whole = uncropped(page, read), holds(whole, wordsOf: visible) else { return visible }
        return whole
    }

    /// What `read` finds on the page when nothing is cropped away.
    ///
    /// Leaves `page` with a crop box as large as its media box: PDFKit's copy of a page shares it.
    static func uncropped<Value>(_ page: PDFPage, _ read: (PDFPage) -> Value?) -> Value? {
        autoreleasepool {
            guard let copy = page.copy() as? PDFPage else { return nil }
            copy.setBounds(page.bounds(for: .mediaBox), for: .cropBox)
            // Before macOS 27 a wider box only counts once the page has been written and read again.
            let single = PDFDocument()
            single.insert(copy, at: 0)
            guard let written = single.dataRepresentation().flatMap(PDFDocument.init(data:)) else { return nil }
            // On macOS 15 a page whose document is gone counts its characters one off.
            return withExtendedLifetime(written) { written.page(at: 0).flatMap(read) }
        }
    }

    private static func holds(_ whole: [TurnedText], wordsOf visible: [TurnedText]) -> Bool {
        func words(_ text: [TurnedText]) -> String { text.flatMap(\.runs).map(\.text).joined(separator: " ") }
        let all = words(whole)
        return words(visible).split(separator: " ").allSatisfy(all.contains)
    }

    private static func read(_ page: PDFPage) -> [TurnedText]? {
        guard page.string?.isEmpty == false else { return [] }
        let mediaBox = page.bounds(for: .mediaBox), rotation = page.rotation
        guard mediaBox.width > 0, mediaBox.height > 0,
              let all = page.string as NSString?,
              let selection = page.selection(for: mediaBox) else { return nil }
        func box(_ range: NSRange) -> CGRect? {
            guard let box = page.selection(for: range)?.bounds(for: page),
                  box.width > 0, box.height > 0, box.minX.isFinite, box.minY.isFinite else { return nil }
            return box
        }
        // Nil when both characters lie at one place, as in a word of one letter.
        func angle(from first: Int, to last: Int) -> Int? {
            guard let a = box(NSRange(location: first, length: 1)),
                  let b = box(NSRange(location: last, length: 1)) else { return nil }
            let x = b.midX - a.midX, y = b.midY - a.midY
            guard x != 0 || y != 0 else { return nil }
            return abs(x) >= abs(y) ? (x > 0 ? 0 : 180) : (y > 0 ? 90 : 270)
        }
        var text: [TurnedText] = []
        var places: [String: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            let ranges = (0..<line.numberOfTextRanges(on: page))
                .flatMap { wordRanges(in: all, line.range(at: $0, on: page)) }
            guard let first = ranges.first, let last = ranges.last else { continue }
            let lineAngle = angle(from: first.location, to: NSMaxRange(last) - 1) ?? rotation
            var words: [Word] = []
            for range in ranges {
                let word = all.substring(with: range)
                guard canBeWritten(word), let place = box(range) else { return nil }
                // Some files hold their text twice. Set twice again, readers would run the two together.
                if places[word, default: []].contains(where: { isSamePlace($0, place) }) { continue }
                places[word, default: []].append(place)
                let wordAngle = angle(from: range.location, to: NSMaxRange(range) - 1) ?? lineAngle
                words.append(Word(text: word, box: CompressEngine.turned(place, on: mediaBox, by: wordAngle),
                                  angle: wordAngle))
            }
            guard let firstWord = words.first else { continue }
            let whole = Word(text: words.map(\.text).joined(separator: " "),
                             box: words.dropFirst().reduce(firstWord.box) { $0.union($1.box) },
                             angle: firstWord.angle)
            // One run a line is smaller, and it is exact for a line set in one stretch of Helvetica,
            // as this app writes them. Other layers are carried word by word.
            let pieces = !BlankFont.needs(whole.text) && holds(words, in: whole) ? [whole] : words
            for (index, piece) in pieces.enumerated() {
                // Without the space, readers join words that lie close together.
                let run = run(piece, trailing: index < pieces.count - 1 ? " " : "",
                              on: PDFWriter.displayedSize(mediaBox: mediaBox, rotation: piece.angle))
                let turn = (((piece.angle - rotation) % 360) + 360) % 360
                if text.last?.rotation == turn {
                    text[text.count - 1].runs.append(run)
                } else {
                    text.append(TurnedText(rotation: turn, runs: [run]))
                }
            }
        }
        return text.isEmpty ? nil : text
    }

    /// False for what stands in for letters that could not be read, and for scripts written from right
    /// to left: readers give those in reading order, against the direction they are set in.
    private static func canBeWritten(_ word: String) -> Bool {
        !word.contains("\u{2022}\u{2022}") && word.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0..<0x20, 0xFFFD, 0x590...0x8FF, 0x200F, 0xFB1D...0xFDFF, 0xFE70...0xFEFF,
                 0x10800...0x10FFF, 0x1E800...0x1EFFF: return false
            default: return true
            }
        }
    }

    private static func isSamePlace(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        return shared.width * shared.height > max(a.width * a.height, b.width * b.height) / 2
    }

    private static func wordRanges(in text: NSString, _ range: NSRange) -> [NSRange] {
        guard NSMaxRange(range) <= text.length else { return [] }
        var found: [NSRange] = [], start: Int?
        for index in range.location...NSMaxRange(range) {
            let isInWord = index < NSMaxRange(range) && !(Unicode.Scalar(text.character(at: index))
                .map(CharacterSet.whitespacesAndNewlines.contains) ?? false)
            if isInWord {
                start = start ?? index
            } else if let from = start {
                found.append(NSRange(location: from, length: index - from))
                start = nil
            }
        }
        return found
    }

    /// Whether every word lies where `line`, set as one stretch of Helvetica, would put it.
    private static func holds(_ words: [Word], in line: Word) -> Bool {
        let scale = line.box.width / max(naturalWidth(line.text), .leastNonzeroMagnitude)
        let tolerance = line.box.height * 0.03
        var before = ""
        return words.allSatisfy { word in
            guard word.angle == line.angle else { return false }
            let start = line.box.minX + naturalWidth(before) * scale
            before += word.text
            let end = line.box.minX + naturalWidth(before) * scale
            before += " "
            return abs(start - word.box.minX) <= tolerance && abs(end - word.box.maxX) <= tolerance
        }
    }

    /// The run that `PDFWriter.placement` sets so that `word` is selected at its own box again.
    ///
    /// PDFKit gives a box from the font's descent to its ascent, while `placement` takes the bottom
    /// of a box as the baseline and its height as the font size, and guesses the width of the text
    /// at half its size a character.
    private static func run(_ word: Word, trailing: String, on page: CGSize) -> PositionedText {
        let natural = max(naturalWidth(word.text), .leastNormalMagnitude)
        let size = word.box.height / (ascent + descent)
        let text = word.text + trailing
        let guessed = CGFloat(text.count) * 0.5 * (word.box.width / natural)
        return PositionedText(text: text, boundingBox: CGRect(
            x: word.box.minX / page.width,
            y: (word.box.minY + size * descent) / page.height,
            width: guessed / page.width,
            height: size / page.height))
    }

    /// One point tall, so that its measures are fractions of the font size.
    private static let helvetica = CTFontCreateWithName("Helvetica" as CFString, 1, nil)
    static let ascent = CTFontGetAscent(helvetica), descent = CTFontGetDescent(helvetica)

    /// The width at one point of `text`, all in the font that is written for it.
    private static func naturalWidth(_ text: String) -> CGFloat {
        guard !BlankFont.needs(text) else { return CGFloat(text.unicodeScalars.count) * BlankFont.characterWidth }
        let characters = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        CTFontGetGlyphsForCharacters(helvetica, characters, &glyphs, characters.count)
        return CGFloat(CTFontGetAdvancesForGlyphs(helvetica, .horizontal, glyphs, nil, glyphs.count))
    }
}
