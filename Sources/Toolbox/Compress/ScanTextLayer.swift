// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreText
import PDFKit

/// Reads the invisible text of a scanned page so that a rebuilt page can carry it, every word
/// selectable where it was.
enum ScanTextLayer {
    private struct Word {
        let text: String
        let box: CGRect
    }

    /// The page's text as runs for `PDFWriter.contentStream`, normalised to the page as displayed.
    /// Empty when the page has none. Nil when it cannot be carried over faithfully: on a turned
    /// page, with a character the WinAnsi layer would lose, or in a line that does not read from
    /// left to right.
    ///
    /// Leaves `page` with a crop box as large as its media box: PDFKit's copy of a page shares it.
    static func runs(on page: PDFPage) -> [PositionedText]? {
        let mediaBox = page.bounds(for: .mediaBox)
        guard page.pageRef?.getBoxRect(.cropBox) != mediaBox else { return read(page, mediaBox: mediaBox) }
        // PDFKit leaves out what the crop box hides. Those pixels are kept, and so are their words.
        // Before macOS 27 a wider box only counts once the page has been written and read again.
        return autoreleasepool {
            guard let copy = page.copy() as? PDFPage else { return nil }
            copy.setBounds(mediaBox, for: .cropBox)
            let single = PDFDocument()
            single.insert(copy, at: 0)
            guard let whole = single.dataRepresentation().flatMap(PDFDocument.init(data:)) else { return nil }
            // On macOS 15 a page whose document is gone counts its characters one off.
            return withExtendedLifetime(whole) {
                guard let runs = whole.page(at: 0).flatMap({ read($0, mediaBox: mediaBox) }),
                      !runs.isEmpty || page.string?.isEmpty != false else { return nil }
                return runs
            }
        }
    }

    private static func read(_ page: PDFPage, mediaBox: CGRect) -> [PositionedText]? {
        guard page.string?.isEmpty == false else { return [] }
        guard page.rotation % 360 == 0, mediaBox.width > 0, mediaBox.height > 0,
              let all = page.string as NSString?,
              let selection = page.selection(for: mediaBox) else { return nil }
        func box(_ range: NSRange) -> CGRect? {
            page.selection(for: range)?.bounds(for: page)
        }
        var runs: [PositionedText] = []
        for line in selection.selectionsByLine() {
            var words: [Word] = []
            for index in 0..<line.numberOfTextRanges(on: page) {
                for range in wordRanges(in: all, line.range(at: index, on: page)) {
                    let text = all.substring(with: range)
                    guard !PDFWriter.winAnsiWouldLose(text), let place = box(range),
                          readsRightwards(from: box(NSRange(location: range.location, length: 1)),
                                          to: box(NSRange(location: NSMaxRange(range) - 1, length: 1))),
                          words.last.map({ readsRightwards(from: $0.box, to: place) }) ?? true
                    else { return nil }
                    words.append(Word(text: text, box: place))
                }
            }
            guard let first = words.first else { continue }
            let whole = Word(text: words.map(\.text).joined(separator: " "),
                             box: words.dropFirst().reduce(first.box) { $0.union($1.box) })
            // One run a line is smaller, and it is exact for a line set in one stretch of Helvetica,
            // as this app writes them. Other layers are carried word by word.
            let pieces = holds(words, in: whole) ? [whole] : words
            for (index, piece) in pieces.enumerated() {
                // Without the space, readers join words that lie close together.
                let space = index < pieces.count - 1 ? " " : ""
                guard let run = run(piece, trailing: space, mediaBox: mediaBox) else { return nil }
                runs.append(run)
            }
        }
        return runs.isEmpty ? nil : runs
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

    /// Whether the second box follows the first along a line that reads from left to right. The same
    /// box twice, as a word of one letter gives, does.
    private static func readsRightwards(from first: CGRect?, to last: CGRect?) -> Bool {
        guard let first, let last else { return false }
        return last.midX - first.midX >= abs(last.midY - first.midY)
    }

    /// Whether every word lies where `line`, set as one stretch of Helvetica, would put it.
    private static func holds(_ words: [Word], in line: Word) -> Bool {
        let scale = line.box.width / max(naturalWidth(line.text), .leastNonzeroMagnitude)
        let tolerance = line.box.height * 0.03
        var before = ""
        return words.allSatisfy { word in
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
    private static func run(_ word: Word, trailing: String, mediaBox: CGRect) -> PositionedText? {
        let natural = naturalWidth(word.text)
        guard word.box.width > 0, word.box.height > 0, natural > 0 else { return nil }
        let size = word.box.height / (CTFontGetAscent(helvetica) + CTFontGetDescent(helvetica))
        let text = word.text + trailing
        let guessed = CGFloat(text.count) * 0.5 * (word.box.width / natural)
        return PositionedText(text: text, boundingBox: CGRect(
            x: (word.box.minX - mediaBox.minX) / mediaBox.width,
            y: (word.box.minY + size * CTFontGetDescent(helvetica) - mediaBox.minY) / mediaBox.height,
            width: guessed / mediaBox.width,
            height: size / mediaBox.height))
    }

    /// One point tall, so that its measures are fractions of the font size.
    private static let helvetica = CTFontCreateWithName("Helvetica" as CFString, 1, nil)

    /// The width of `text` in Helvetica at one point.
    private static func naturalWidth(_ text: String) -> CGFloat {
        let characters = Array(text.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        CTFontGetGlyphsForCharacters(helvetica, characters, &glyphs, characters.count)
        return CGFloat(CTFontGetAdvancesForGlyphs(helvetica, .horizontal, glyphs, nil, glyphs.count))
    }
}
