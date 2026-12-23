// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import Foundation

/// Builds a PDF whose pages are CCITT G4 image XObjects.
///
/// Rung 2 replaces a scanned page with a binarised, fax-encoded image, so the output is a *new*
/// document rather than an edit of the original — which is why this composes bytes directly
/// instead of going through `PDFWriter`'s incremental-update path. The structure is deliberately
/// plain: catalog, page tree, and per page a content stream that paints one full-bleed image.
enum BilevelPDFComposer {

    struct Page {
        let image: CCITTEncoder.Encoded
        /// Page size in PDF points (1/72"), the source page's **displayed** size — width/height
        /// already swapped at 90°/270°. The bitmap is rendered upright (`PDFService.render` bakes
        /// `/Rotate` into the pixels), so the composed page carries no `/Rotate`: its MediaBox is
        /// these displayed dimensions and a viewer shows it the right way up. Re-stamping the
        /// source `/Rotate` here would turn the already-upright scan a second time.
        let size: CGSize
        /// The page's `/CropBox`, in the composed page's own space. Nil when the source has none.
        let crop: CGRect?
        /// The source page's `/UserUnit`, so that the page keeps its size on paper.
        let userUnit: CGFloat
        /// An invisible OCR text layer to re-embed on this page. Empty for a scan with no text.
        /// `PDFWriter.contentStream` — the same emitter the OCR tool uses — sets text that reads
        /// upright on a turned page, so each part is written with its own rotation as the page's.
        let text: [TurnedText]

        init(image: CCITTEncoder.Encoded, size: CGSize, crop: CGRect? = nil, userUnit: CGFloat = 1,
             text: [TurnedText] = []) {
            self.image = image
            self.size = size
            self.crop = crop
            self.userUnit = userUnit
            self.text = text
        }
    }

    enum Failure: Error {
        case noPages
        /// A page whose size is non-finite or not strictly positive — clamping it (the old
        /// behaviour) silently changed the geometry instead of catching the degenerate input.
        case invalidPageSize(CGSize)
        /// A page's content stream held a scalar outside ISO Latin-1 — unreachable, since such text
        /// is written as codes of the blank font.
        case textNotLatin1
        /// The text holds more different characters than one font has codes for.
        case tooManyCharacters
    }

    /// - Parameter details: what the source says about itself, which the new document says too.
    static func compose(pages: [Page], details: SourceDetails? = nil) throws -> Data {
        guard !pages.isEmpty else { throw Failure.noPages }

        var out = Data()
        var offsets: [Int] = [0]          // object 0 is the free head
        func append(_ string: String) { out.append(Data(string.utf8)) }
        func beginObject(_ number: Int) {
            offsets.append(out.count)
            append("\(number) 0 obj\n")
        }

        append("%PDF-1.7\n")
        // A binary comment marks the file as containing binary data, per the PDF convention.
        out.append(Data([0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A]))

        // 1 = catalog, 2 = page tree, then three objects per page, then — only when some page
        // carries an OCR layer to re-embed — one shared Helvetica font object appended last (so no
        // page-object number shifts). `/F0` is that font's resource name on every text page.
        let firstPageObject = 3
        let hasText = pages.contains { !$0.text.isEmpty }
        let fontObject = hasText ? firstPageObject + pages.count * 3 : 0
        let fontResource = "F0"
        // Text outside Latin-1 has a font of its own, in the objects after that one.
        let otherText = pages.flatMap(\.text).flatMap(\.runs).map(\.text).filter(BlankFont.needs)
        guard let blankFont = BlankFont(for: otherText) else { throw Failure.tooManyCharacters }
        let blankFontObject = fontObject + 1
        let blankFontResource = "F1"
        let pageObjects = pages.indices.map { firstPageObject + $0 * 3 }
        let kids = pageObjects.map { "\($0) 0 R" }.joined(separator: " ")

        beginObject(1)
        append("<< /Type /Catalog /Pages 2 0 R\(details?.catalog(pageObjects: pageObjects) ?? "") >>\nendobj\n")

        beginObject(2)
        append("<< /Type /Pages /Kids [\(kids)] /Count \(pages.count) >>\nendobj\n")

        for (index, page) in pages.enumerated() {
            let pageObject = pageObjects[index]
            let contentObject = pageObject + 1
            let imageObject = pageObject + 2

            // Reject a degenerate or non-finite page size rather than clamping it: clamping a
            // tiny page up to 1pt is itself a silent geometry change (a 0.5×0.5pt page would
            // become 1×1 — a 2× stretch), and `max(1, .infinity)` is still infinity, which
            // formats as the non-PDF token "inf". Emitted as reals rather than rounded to whole
            // points: A4 is 595.276 x 841.89pt, and rounding would ship a page up to half a
            // point off the original with the image stretched to match — a silent geometry
            // change on a path that promises not to make one.
            guard page.size.width.isFinite, page.size.height.isFinite,
                  page.size.width > 0, page.size.height > 0 else {
                throw Failure.invalidPageSize(page.size)
            }
            let width = Self.number(page.size.width)
            let height = Self.number(page.size.height)

            let boxes = boxEntries(crop: page.crop, userUnit: page.userUnit) + (details?.pageEntries[index] ?? "")
            let needsBlankFont = page.text.contains { $0.runs.contains { BlankFont.needs($0.text) } }
            let blankFontEntry = needsBlankFont ? " /\(blankFontResource) \(blankFontObject) 0 R" : ""
            let fontEntry = page.text.isEmpty
                ? "" : " /Font << /\(fontResource) \(fontObject) 0 R\(blankFontEntry) >>"
            beginObject(pageObject)
            append("""
            << /Type /Page /Parent 2 0 R /MediaBox [0 0 \(width) \(height)]\(boxes) \
            /Resources << /XObject << /Im0 \(imageObject) 0 R >>\(fontEntry) >> \
            /Contents \(contentObject) 0 R >>
            endobj

            """)

            // Paint the image across the whole page, then the invisible OCR layer (render mode 3)
            // on top via the shared emitter.
            var content = "q\n\(width) 0 0 \(height) 0 0 cm\n/Im0 Do\nQ\n"
            for part in page.text {
                // In the order it was read, which is the order readers give it back in.
                var latin: [PositionedText] = []
                func writeLatin() {
                    guard !latin.isEmpty else { return }
                    content += "\n" + PDFWriter.contentStream(
                        for: latin,
                        geometry: PageGeometry(mediaBox: CGRect(origin: .zero, size: page.size), rotation: part.rotation),
                        fontResource: fontResource)
                    latin = []
                }
                for run in part.runs {
                    guard BlankFont.needs(run.text) else { latin.append(run); continue }
                    writeLatin()
                    content += "\n" + blankFont.contentStream(for: run, on: page.size, rotation: part.rotation,
                                                              fontResource: blankFontResource)
                }
                writeLatin()
            }
            // WinAnsi text carries bytes 0x80…0xFF that must be emitted **one byte each**, not
            // UTF-8-encoded — the font's `/Encoding` is WinAnsi and `/Length` counts stream bytes.
            // Every scalar is ≤ 0xFF here (the rest is written as the blank font's codes), so ISO Latin-1 is an exact, total mapping.
            guard let contentBytes = content.data(using: .isoLatin1) else {
                throw Failure.textNotLatin1                 // unreachable: all scalars ≤ 0xFF
            }
            // A layer placed word by word can be as large as the page's picture, so it is packed.
            let packed = page.text.isEmpty ? nil : Self.zlib(contentBytes)
            let body = packed ?? contentBytes
            beginObject(contentObject)
            append("<< /Length \(body.count)\(packed == nil ? "" : " /Filter /FlateDecode") >>\nstream\n")
            out.append(body)
            append("\nendstream\nendobj\n")

            beginObject(imageObject)
            append("""
            << /Type /XObject /Subtype /Image /Width \(page.image.width) /Height \(page.image.height) \
            /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode \
            /DecodeParms << /K -1 /Columns \(page.image.width) /Rows \(page.image.height) \
            /BlackIs1 \(page.image.blackIs1 ? "true" : "false") >> /Length \(page.image.data.count) >>
            stream

            """)
            out.append(page.image.data)
            append("\nendstream\nendobj\n")
        }

        // The shared font object last, so its number is the highest and no page ref shifts.
        if hasText {
            beginObject(fontObject)
            append("\(PDFWriter.helveticaFontDictBody)\nendobj\n")
        }
        if !otherText.isEmpty {
            for (index, body) in blankFont.objects(from: blankFontObject).enumerated() {
                beginObject(blankFontObject + index)
                out.append(body)
                append("\nendobj\n")
            }
        }

        let information = details?.information
        if let information {
            beginObject(offsets.count)
            append("\(information)\nendobj\n")
        }
        let infoEntry = information == nil ? "" : " /Info \(offsets.count - 1) 0 R"

        let objectCount = offsets.count            // includes the free object 0
        let startxref = out.count
        append("xref\n0 \(objectCount)\n")
        append("0000000000 65535 f \n")
        for offset in offsets.dropFirst() {
            append(xrefEntry(offset: offset))
        }
        append("trailer\n<< /Size \(objectCount) /Root 1 0 R\(infoEntry) >>\nstartxref\n\(startxref)\n%%EOF\n")
        return out
    }

    /// The page dictionary's `/CropBox` and `/UserUnit` entries, each left out when it says nothing.
    static func boxEntries(crop: CGRect?, userUnit: CGFloat) -> String {
        var entries = ""
        if let crop {
            let corners = [crop.minX, crop.minY, crop.maxX, crop.maxY].map(number).joined(separator: " ")
            entries += " /CropBox [\(corners)]"
        }
        if userUnit != 1 { entries += " /UserUnit \(number(userUnit))" }
        return entries
    }

    /// A stream object's body, packed where it can be.
    static func packedStream(_ data: Data, extraKeys: String = "") -> Data {
        let packed = zlib(data), body = packed ?? data
        let filter = packed == nil ? "" : " /Filter /FlateDecode"
        return Data("<< /Length \(body.count)\(filter)\(extraKeys) >>\nstream\n".utf8) + body + Data("\nendstream".utf8)
    }

    /// `data` as `/FlateDecode` reads it: Apple gives bare DEFLATE, which zlib wraps in a two-byte
    /// header and a checksum.
    private static func zlib(_ data: Data) -> Data? {
        guard let deflated = try? (data as NSData).compressed(using: .zlib) else { return nil }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        let checksum = [b >> 8, b & 0xFF, a >> 8, a & 0xFF].map { UInt8($0) }
        return Data([0x78, 0x9C]) + (deflated as Data) + Data(checksum)
    }

    /// A single 20-byte classic-xref entry for an in-use object. `%ld` (not `%d`) is required:
    /// `%d` truncates the 64-bit offset to 32 bits, corrupting the entry for files over 2 GiB.
    static func xrefEntry(offset: Int) -> String {
        String(format: "%010ld 00000 n \n", offset)
    }

    /// A PDF real, written with an explicitly nil locale: the format requires "." as the decimal
    /// separator, which a locale-aware conversion would not guarantee.
    private static func number(_ value: CGFloat) -> String {
        String(format: "%.4f", locale: nil, Double(value))
    }
}
