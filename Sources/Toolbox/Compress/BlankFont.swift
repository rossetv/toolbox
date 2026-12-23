// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// The font a rebuilt page's invisible text is set in where Helvetica's Latin-1 has no code for it.
/// Every character is the same blank glyph, and a Unicode map tells readers what it stands for, as
/// text recognition tools do.
struct BlankFont {
    /// The width of every character at one point. Some readers take it from the font file, not from
    /// the PDF, so the two must agree.
    static let characterWidth: CGFloat = 0.5

    private let codes: [Unicode.Scalar: Int]

    static func needs(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            // A soft hyphen has a code, which readers take for an ordinary hyphen.
            !(0x20...0x7E).contains($0.value) && !(0xA0...0xFF).contains($0.value) || $0.value == 0xAD
        }
    }

    /// Nil when there are more characters than codes.
    init?(for texts: [String]) {
        let characters = Set(texts.flatMap(\.unicodeScalars)).sorted()
        guard characters.count < 0xFFFF else { return nil }
        codes = Dictionary(uniqueKeysWithValues: zip(characters, 1...))
    }

    /// `run` as `PDFWriter.contentStream` would write it, on a page `size` large.
    func contentStream(for run: PositionedText, on size: CGSize, rotation: Int, fontResource: String) -> String {
        let place = PDFWriter.placement(
            for: run, geometry: PageGeometry(mediaBox: CGRect(origin: .zero, size: size), rotation: rotation))
        let matrix = [90: "0 1 -1 0", 180: "-1 0 0 -1", 270: "0 -1 1 0"][place.angle] ?? "1 0 0 1"
        let text = run.text.unicodeScalars.map { String(format: "%04X", codes[$0] ?? 0) }.joined()
        return String(format: "q\nBT\n3 Tr\n/\(fontResource) %.2f Tf\n%.2f Tz\n\(matrix) %.2f %.2f Tm\n<\(text)> Tj\nET\nQ",
                      locale: nil, Double(place.size), Double(place.hScale),
                      Double(place.origin.x), Double(place.origin.y))
    }

    /// The bodies of the font's objects, the font itself first, numbered on from `first`.
    func objects(from first: Int) -> [Data] {
        let characters = codes.sorted { $0.value < $1.value }.map(\.key)
        let ascent = Int((ScanTextLayer.ascent * 1000).rounded()), descent = Int((ScanTextLayer.descent * 1000).rounded())
        func object(_ body: String) -> Data { Data(body.utf8) }
        return [
            object("<< /Type /Font /Subtype /Type0 /BaseFont /Blank /Encoding /Identity-H "
                + "/DescendantFonts [\(first + 1) 0 R] /ToUnicode \(first + 2) 0 R >>"),
            object("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Blank /DW \(Int(Self.characterWidth * 1000)) "
                + "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> "
                + "/FontDescriptor \(first + 3) 0 R /CIDToGIDMap \(first + 4) 0 R >>"),
            BilevelPDFComposer.packedStream(Data(unicodeMap(characters).utf8)),
            object("<< /Type /FontDescriptor /FontName /Blank /Flags 4 /FontBBox [0 -\(descent) 1000 \(ascent)] "
                + "/ItalicAngle 0 /Ascent \(ascent) /Descent -\(descent) /CapHeight \(ascent) /StemV 80 "
                + "/FontFile2 \(first + 5) 0 R >>"),
            BilevelPDFComposer.packedStream(Data((0...characters.count).flatMap { _ in [UInt8(0), 1] })),
            BilevelPDFComposer.packedStream(Self.file, extraKeys: " /Length1 \(Self.file.count)"),
        ]
    }

    private func unicodeMap(_ characters: [Unicode.Scalar]) -> String {
        let lines = characters.enumerated().map { index, character in
            String(format: "<%04X> <", index + 1)
                + String(character).utf16.map { String(format: "%04X", $0) }.joined() + ">"
        }
        // The format allows a hundred lines in one block.
        let blocks = stride(from: 0, to: lines.count, by: 100).map { start -> String in
            let block = lines[start..<min(start + 100, lines.count)]
            return "\(block.count) beginbfchar\n\(block.joined(separator: "\n"))\nendbfchar\n"
        }
        return """
        /CIDInit /ProcSet findresource begin
        12 dict begin
        begincmap
        /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
        /CMapName /Adobe-Identity-UCS def
        /CMapType 2 def
        1 begincodespacerange
        <0000> <FFFF>
        endcodespacerange
        \(blocks.joined())endcmap
        CMapName currentdict /CMap defineresource pop
        end
        end
        """
    }

    /// A TrueType font of two empty glyphs. A font that is only named would do for most readers, but
    /// some then put another in its place, or lose the text when they write the file again.
    private static let file = Data(base64Encoded: "AAEAAAAKAIAAAwAgT1MvMlPiUqMAAACsAAAAYGNtYXAADAAzAAABDAAAACxnbHlmAAAAAAAAATgAAAAEaGVhZIijjtgAAAE8AAAA"
        + "NmhoZWEE+AERAAABdAAAACRobXR4A+gAAAAAAZgAAAAIbG9jYQAAAAAAAAGgAAAABm1heHAAAwAAAAABqAAAACBuYW1lASERagAA"
        + "AcgAAABAcG9zdAADAAEAAAIIAAAAIAADAfQBkAAFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        + "AAAAAABOT05FAEAAAP//AwL/GgAAAwIA5gAAAAAAAAAAAAAAAAAAACAAAAAAAAEAAwABAAAADAAEACAAAAAEAAQAAQAAAAD//wAA"
        + "AAD//wABAAEAAAAAAAAAAAABAAAAAQAAJ5lK8V8PPPUAAwPoAAAAAAAAAAAAAAAAAAAAAAAAAAAB9AMCAAAACAACAAAAAAAAAAEA"
        + "AAMC/xoAAAH0AAAAAAH0AAEAAAAAAAAAAAAAAAAAAAACAfQAAAH0AAAAAAAAAAAAAAABAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAA"
        + "AAAAAAAAAAAABAA2AAMAAQQJAAEACgAAAAMAAQQJAAIACgAAAAMAAQQJAAQACgAAAAMAAQQJAAYACgAAAEIAbABhAG4AawADAAAA"
        + "AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAA") ?? Data()
}
