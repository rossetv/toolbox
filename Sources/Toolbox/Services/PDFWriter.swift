// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import CryptoKit
import Foundation

/// One recognised text run and where Vision saw it. `boundingBox` is **Vision-normalised**:
/// origin bottom-left, x/y/width/height in 0…1, measured in the page's **displayed**
/// (rotation-applied) space. `PDFWriter` — not the caller — turns this into PDF user space.
struct PositionedText: Equatable {
    let text: String
    let boundingBox: CGRect
}

/// The geometry `PDFWriter` needs to place a page's text layer: the unrotated `mediaBox`
/// and the page's `/Rotate` (degrees clockwise, 0/90/180/270).
struct PageGeometry: Equatable {
    let mediaBox: CGRect
    let rotation: Int
}

enum PDFWriterError: Error, LocalizedError {
    case cannotRead
    /// Output resolves to the input itself — writing would destroy the user's file.
    case sameFile
    case malformedPDF
    /// A page (or the catalog) we must supersede lives in a structure this writer cannot read —
    /// an object stream with a filter it does not implement, or an object that resolves nowhere.
    /// The file fails inline so the batch continues (spec R2-N3).
    case unsupportedStructure
    /// The input exceeds the per-job bound. Fails that file inline rather than letting one job
    /// consume the machine.
    case inputTooLarge

    var errorDescription: String? {
        switch self {
        case .cannotRead: return "Toolbox couldn't open this PDF, so no text was added."
        case .sameFile: return "The output path would overwrite the input."
        case .malformedPDF: return "Toolbox can't add text to this PDF."
        case .unsupportedStructure:
            return "Toolbox can't add text to this kind of PDF."
        case .inputTooLarge: return "Too large to make searchable. Split it and try again."
        }
    }
}

/// Adds an invisible, selectable OCR text layer to chosen pages **by PDF incremental update**:
/// the original bytes are the verbatim prefix of the output, and only new objects + a new xref
/// section + a trailer with `/Prev` are appended. The original page's image XObject streams are
/// never rewritten, so the rendered appearance is unchanged (spec §6). `PDFWriter` owns the
/// Vision-normalised → PDF-user-space coordinate transform, including `mediaBox` origin and
/// page rotation.
///
/// Locating the page objects uses a byte-level scan (`PDFSyntax`) rather than a full xref
/// parser, so classic-xref, cross-reference-stream and object-stream PDFs all work. Objects
/// packed into an `/ObjStm` are superseded by emitting an **uncompressed top-level object of the
/// same number** — the newest cross-reference entry wins (PDF 32000-1 §7.5.6), so the object
/// stream itself never has to be rewritten.
///
/// Non-Latin scripts: the layer uses base-14 Helvetica + WinAnsi, which extracts ASCII/Latin
/// text. CJK/Arabic would need an embedded font + `/ToUnicode` CMap — a conscious v1 deferral.
struct PDFWriter {

    // MARK: - Structural limits
    //
    // Bounds on what the writer will accept from an untrusted file. Each exists because the
    // unbounded version is reachable from a crafted input: a page tree that is a linear chain of
    // 100k `/Pages` nodes overflows the stack, and a nesting depth of thousands does the same
    // through the dictionary scanners.

    /// Deepest `/Kids` nesting walked before the file is called malformed.
    static let maxPageTreeDepth = 256
    /// Most page-tree nodes visited — and most queued to visit — before the file is called
    /// malformed. Well clear of the 1000-page scans the tool targets.
    static let maxPageTreeNodes = 500_000
    /// Most top-level objects indexed. The index is the one structure that grows with the file
    /// rather than with the page count: two gigabytes of `1 0 obj<<>>endobj` is a hundred
    /// million entries, so without a ceiling the *index* becomes the memory exhaustion.
    static let maxObjects = 5_000_000
    /// Largest input this writer will accept. See `appendTextLayer` for the whole bound.
    static let maxInputBytes = 2 << 30                 // 2 GiB
    /// Highest object generation the format allows, and the widest the appended xref's fixed
    /// `%05ld` field can hold (PDF 32000-1 §7.5.4).
    static let maxGeneration = 65535

    /// Append the text layer, holding **no full copy of the input in memory**.
    ///
    /// This is the OCR path's per-job memory bound, and it is a set of four cooperating limits
    /// rather than one number, because the in-process path has no child to put a cap on:
    ///
    /// 1. The input is memory-mapped *where the platform allows it* — the kernel then pages it in
    ///    and evicts it under pressure, so parsing a 500 MB scan costs no resident copy. This one
    ///    is **conditional, not a guarantee**: `.mappedIfSafe` is best-effort by construction, and
    ///    Foundation declines to map a source it judges unsafe (network and removable volumes are
    ///    the documented cases), falling back to reading the file whole. A scan opened from an SMB
    ///    share or a USB stick therefore *is* fully resident, and limit 4 is the only bound left
    ///    standing for it. Whether a given `Data` ended up mapped is not observable from here, so
    ///    the honest statement is the conditional one rather than a number.
    /// 2. The output is *streamed* — the mapped original is copied to the destination in bounded
    ///    chunks and the appended section written after it, so the writer never materialises the
    ///    file a second (or third) time to grow it.
    /// 3. The object index is bounded by `maxObjects`, the page walk by `maxPageTreeDepth` and
    ///    `maxPageTreeNodes` — the allocations that scale with a *hostile* file rather than an
    ///    honest one.
    /// 4. `maxInputBytes` is the backstop for everything not enumerated above.
    ///
    /// It previously held about three copies at once: `Data(contentsOf:)`, a separate `[UInt8]`,
    /// and the grown output buffer. With `OCRViewModel`'s two concurrent jobs that is six times
    /// the file size resident, which on a large scan is a jetsam kill that takes every other
    /// queued job with it.
    ///
    /// Returns what was added, for `AddedTextGuard` to hold the result to.
    @discardableResult
    func appendTextLayer(to input: URL,
                         output: URL,
                         pageText: [Int: [PositionedText]],
                         geometry: [Int: PageGeometry]) throws -> AddedText {
        // Belt to the engines' own §3.1 guard: `stream` deletes `output` before writing, so
        // writer-level identity here is the last stop before an overwrite of the user's input.
        // Same recipe as the engines' guard — canonical, Unicode-normalised, case-folded — so
        // an APFS case-insensitive alias cannot slip past a byte-equality check.
        guard input.canonical.path.precomposedStringWithCanonicalMapping.lowercased()
                != output.canonical.path.precomposedStringWithCanonicalMapping.lowercased() else {
            throw PDFWriterError.sameFile
        }
        guard let data = try? Data(contentsOf: input, options: .mappedIfSafe) else {
            throw PDFWriterError.cannotRead
        }
        guard data.count <= Self.maxInputBytes else { throw PDFWriterError.inputTooLarge }

        // Pages that actually carry recognised text.
        let targets = pageText.filter { !$0.value.isEmpty }.keys.sorted()
        guard !targets.isEmpty else {
            // Nothing to add — emit the original bytes verbatim (a valid no-op output).
            try Self.stream(data, to: output)
            return AddedText(font: "", digests: [:])
        }

        // Parse inside the mapping. `UnsafeRawBufferPointer` is always zero-based, which keeps
        // every offset in the parser unambiguous.
        let update = try data.withUnsafeBytes { raw in
            try Self.buildIncrementalSection(raw.bindMemory(to: UInt8.self),
                                             baseLength: data.count,
                                             targets: targets,
                                             pageText: pageText,
                                             geometry: geometry)
        }
        try Self.stream(data, to: output, appending: update.bytes)
        guard Self.updateIsSound(in: output, from: data.count, base: update.base) else {
            try? FileManager.default.removeItem(at: output)
            throw PDFWriterError.malformedPDF
        }
        return update.added
    }

    /// Whether, in the bytes written after the first `length`, `startxref` leads to the table and
    /// each of its offsets to the object it names. A reader that finds one wrong may show other
    /// content than macOS does.
    static func updateIsSound(in output: URL, from length: Int, base: Int) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: output) else { return false }
        defer { try? file.close() }
        guard (try? file.seek(toOffset: UInt64(length))) != nil,
              let data = try? file.readToEnd() else { return false }
        let tail = [UInt8](data)
        func position(_ offset: Int) -> Int { offset + base - length }
        func numbers(from start: Int, count: Int) -> (values: [Int], end: Int)? {
            var values: [Int] = [], end = start
            for _ in 0..<count {
                guard let token = PDFSyntax.readToken(tail, from: end),
                      let value = PDFSyntax.parseInt(token.bytes) else { return nil }
                values.append(value)
                end = token.end
            }
            return (values, end)
        }
        func holds(_ num: Int, _ gen: Int, at offset: Int) -> Bool {
            PDFSyntax.matches(tail, at: position(offset), latin1("\(num) \(gen) obj\n"))
        }

        guard let table = (try? lastStartxref(tail)).map(position), table > 0, table < tail.count else {
            return false
        }
        if PDFSyntax.isKeyword(tail, at: table, xrefKW) {
            var i = table + xrefKW.count
            while let (section, end) = numbers(from: i, count: 2) {
                i = end
                for num in section[0]..<(section[0] + section[1]) {
                    guard let (entry, end) = numbers(from: i, count: 2),
                          let inUse = PDFSyntax.readToken(tail, from: end), inUse.bytes == [0x6E],
                          holds(num, entry[1], at: entry[0]) else { return false }
                    i = inUse.end
                }
            }
            return PDFSyntax.isKeyword(tail, at: PDFSyntax.skipSpace(tail, from: i), trailerKW)
        }

        guard let (header, end) = numbers(from: table, count: 2),
              holds(header[0], header[1], at: table + length - base) else { return false }
        let dictAt = PDFSyntax.skipSpace(tail, from: end + objKW.count + 1)
        func array(_ key: String) -> [Int]? {
            guard let range = PDFSyntax.dictValue(of: key, in: tail, dictAt: dictAt) else { return nil }
            return String(decoding: tail[range].dropFirst().dropLast(), as: UTF8.self)
                .split(separator: " ").compactMap { Int($0) }
        }
        guard let widths = array("W"), widths.count == 3, let index = array("Index"),
              let dictEnd = PDFSyntax.endOfDictionary(tail, from: dictAt) else { return false }
        var i = dictEnd + "\nstream\n".utf8.count
        for section in stride(from: 0, to: index.count - 1, by: 2) {
            for num in index[section]..<(index[section] + index[section + 1]) {
                var fields = [0, 0, 0]
                for (field, width) in widths.enumerated() {
                    for _ in 0..<width {
                        guard i < tail.count else { return false }
                        fields[field] = fields[field] << 8 | Int(tail[i])
                        i += 1
                    }
                }
                guard fields[0] == 1, holds(num, fields[2], at: fields[1]) else { return false }
            }
        }
        return PDFSyntax.isKeyword(tail, at: PDFSyntax.skipSpace(tail, from: i), endstreamKW)
    }

    /// Write the mapped original to `output` in bounded chunks, then `extra`.
    private static func stream(_ data: Data, to output: URL, appending extra: Data = Data()) throws {
        do {
            let manager = FileManager.default
            if manager.fileExists(atPath: output.path) { try manager.removeItem(at: output) }
            try Data().write(to: output)
            let handle = try FileHandle(forWritingTo: output)
            var closed = false
            // Best-effort cleanup for the early-throw paths only; the success path closes loudly
            // below — a failed close can mean unflushed bytes, which must surface as an error,
            // not vanish into a `try?`.
            defer { if !closed { try? handle.close() } }

            let chunk = 1 << 22                            // 4 MiB
            var offset = data.startIndex
            while offset < data.endIndex {
                let end = min(offset + chunk, data.endIndex)
                try handle.write(contentsOf: data[offset..<end])
                offset = end
            }
            if !extra.isEmpty { try handle.write(contentsOf: extra) }
            try handle.close()
            closed = true
        } catch {
            throw SaveFailure(error, saving: output)
        }
    }

    /// Everything appended after the original bytes: the new objects, the new xref section and
    /// the trailer. Split out from `appendTextLayer` so the whole parse runs against one byte
    /// buffer and returns only the (small) bytes to append.
    static func buildIncrementalSection<C: RandomAccessCollection>(
        _ bytes: C,
        baseLength: Int,
        targets: [Int],
        pageText: [Int: [PositionedText]],
        geometry: [Int: PageGeometry]) throws -> (bytes: Data, base: Int, added: AddedText)
    where C.Element == UInt8, C.Index == Int {

        let index = try indexObjects(bytes)
        let revision = try newestRevision(bytes, objects: index)
        let root = revision.root
        let pageObjs = try orderedPageObjects(bytes, objects: index, root: root)

        // Allocate above every object number the file could already be using — including any
        // the scan failed to reach, which the trailer's `/Size` still accounts for. Allocating
        // into a number that already exists would make the appended xref silently replace a
        // live object.
        var maxObj = max(index.highestObjectNumber, (revision.size ?? 1) - 1)
        // Every object number reaching this point came through `PDFSyntax.parseInt`, which
        // refuses anything above `maxPlausibleInteger`; the check makes the invariant explicit
        // so `allocate()` can never trap on overflow.
        guard maxObj >= 0, maxObj <= PDFSyntax.maxPlausibleInteger else {
            throw PDFWriterError.malformedPDF
        }
        func allocate() -> Int { maxObj += 1; return maxObj }

        // One shared Helvetica font object for every appended layer.
        let fontObj = allocate()
        // A page that names a font its resources do not define would show it in ours, were the name the
        // same. Names can be in packed parts of the file that are not read, so this one is drawn anew.
        let fontName = "PDFTBox" + UUID().uuidString.suffix(12)

        // Accumulate appended objects; record each object's byte offset in the output.
        var appended = Data()
        appended.append(0x0A)   // separate from the original's trailing %%EOF
        var offsets: [Int: (offset: Int, gen: Int)] = [:]
        var digests: [Int: SHA256.Digest] = [:]

        func emit(objNum: Int, gen: Int, body: [UInt8]) {
            offsets[objNum] = (baseLength + appended.count - revision.base, gen)
            appended.append(contentsOf: latin1("\(objNum) \(gen) obj\n"))
            appended.append(contentsOf: body)
            appended.append(contentsOf: latin1("\nendobj\n"))
        }

        // Font object.
        emit(objNum: fontObj, gen: 0, body: latin1(Self.helveticaFontDictBody))

        for pageIndex in targets {
            // The byte-level page walk must agree with the indices recognition produced. Skipping
            // a missing one would silently discard that page's text — and if the walk merely
            // ORDERED pages differently, the text would land on the wrong page — while the job
            // still reported success. Decline the file so the caller can fall back instead.
            guard let objNum = pageObjs[safe: pageIndex] else {
                throw PDFWriterError.unsupportedStructure
            }
            guard let geo = geometry[pageIndex] else { throw PDFWriterError.malformedPDF }
            let boxes = pageText[pageIndex] ?? []

            guard let page = objectDict(bytes, objects: index, objNum: objNum) else {
                throw PDFWriterError.malformedPDF
            }

            // Build the invisible-text content stream for this page.
            let contentObj = allocate()
            let content = contentStream(for: boxes, geometry: geo, fontResource: fontName)
            let contentBody = latin1(content)
            digests[pageIndex] = SHA256.hash(data: contentBody)
            emit(objNum: contentObj, gen: 0,
                 body: latin1("<< /Length \(contentBody.count) >>\nstream\n") + contentBody
                     + latin1("\nendstream"))

            // Supersede the page dict: append our content ref, ensure our font in /Resources.
            let newPageDict = try superseded(pageDict: page.bytes,
                                             addContent: contentObj,
                                             fontResource: fontName,
                                             fontObj: fontObj,
                                             bytes: bytes,
                                             objects: index,
                                             emit: { emit(objNum: $0, gen: $1, body: $2) })
            emit(objNum: objNum, gen: page.gen, body: newPageDict)
        }

        // The new cross-reference section must be **the same form the file already uses**. A
        // classic table appended to a cross-reference-stream document is not readable: PDFKit
        // refuses the result outright (verified against an object-stream fixture), so such a
        // document gets a cross-reference stream back.
        let trailing = "\(revision.carried) /Prev \(revision.prev)"
        let xrefOffset = baseLength + appended.count - revision.base

        if usesCrossReferenceStream(bytes, lastXref: revision.prev + revision.base) {
            // The stream is itself an indirect object, so it appears in its own table.
            let xrefObj = allocate()
            offsets[xrefObj] = (xrefOffset, 0)
            appended.append(contentsOf: crossReferenceStream(objNum: xrefObj, offsets: offsets,
                                                             root: root, trailing: trailing,
                                                             size: max(xrefObj, maxObj) + 1))
        } else {
            appended.append(contentsOf: latin1(xrefSection(offsets: offsets)))
            let size = (offsets.keys.max() ?? maxObj) + 1
            appended.append(contentsOf: latin1(
                "trailer\n<< /Size \(size) /Root \(root.num) \(root.gen) R\(trailing) >>\n"))
        }
        appended.append(contentsOf: latin1("startxref\n\(xrefOffset)\n%%EOF\n"))
        return (appended, revision.base, AddedText(font: fontName, digests: digests))
    }

    /// Whether the file's most recent cross-reference section is a stream rather than a classic
    /// `xref` table.
    ///
    /// Decided by looking at the section `startxref` actually points at, which is the only
    /// authoritative answer: a hybrid-reference file contains both forms, and only the one the
    /// trailer chain leads to says which the producer meant.
    static func usesCrossReferenceStream<C: RandomAccessCollection>(_ b: C, lastXref: Int) -> Bool
    where C.Element == UInt8, C.Index == Int {
        guard lastXref >= b.startIndex, lastXref < b.endIndex else { return false }
        return !PDFSyntax.isKeyword(b, at: PDFSyntax.skipSpace(b, from: lastXref), Array("xref".utf8))
    }

    /// A cross-reference **stream** (PDF 32000-1 §7.5.8) covering the appended objects, carrying
    /// the trailer fields in its own dictionary.
    ///
    /// Left uncompressed: a `/Filter` is optional here, the table is a few dozen bytes, and one
    /// less encoded thing in the output is one less thing to get wrong.
    private static func crossReferenceStream(objNum: Int,
                                             offsets: [Int: (offset: Int, gen: Int)],
                                             root: (num: Int, gen: Int),
                                             trailing: String,
                                             size: Int) -> [UInt8] {
        let nums = offsets.keys.sorted()

        // Field 2 holds a byte offset, so it must be wide enough for the largest one.
        let largest = offsets.values.map(\.offset).max() ?? 0
        var offsetWidth = 1
        while offsetWidth < 8, largest >= (1 << (8 * offsetWidth)) { offsetWidth += 1 }

        var index = ""
        var table: [UInt8] = []
        var i = 0
        while i < nums.count {
            var j = i
            while j + 1 < nums.count, nums[j + 1] == nums[j] + 1 { j += 1 }
            index += "\(nums[i]) \(j - i + 1) "
            for k in i...j {
                let entry = offsets[nums[k]]!
                table.append(1)                                    // type 1: in use, at an offset
                for shift in stride(from: offsetWidth - 1, through: 0, by: -1) {
                    table.append(UInt8((entry.offset >> (8 * shift)) & 0xFF))
                }
                table.append(UInt8((entry.gen >> 8) & 0xFF))
                table.append(UInt8(entry.gen & 0xFF))
            }
            i = j + 1
        }

        var out = latin1("\(objNum) 0 obj\n")
        out += latin1("<< /Type /XRef /Size \(size) /Root \(root.num) \(root.gen) R\(trailing)"
                    + " /W [ 1 \(offsetWidth) 2 ] /Index [ \(index.trimmingCharacters(in: .whitespaces)) ]"
                    + " /Length \(table.count) >>\nstream\n")
        out += table
        out += latin1("\nendstream\nendobj\n")
        return out
    }

    // MARK: - Coordinate transform (PDFWriter owns it)

    /// The page's size as displayed (rotation applied): width/height swap at 90°/270°.
    static func displayedSize(mediaBox: CGRect, rotation: Int) -> CGSize {
        let r = ((rotation % 360) + 360) % 360
        return (r == 90 || r == 270)
            ? CGSize(width: mediaBox.height, height: mediaBox.width)
            : CGSize(width: mediaBox.width, height: mediaBox.height)
    }

    /// Map a point in **displayed** space (bottom-left origin, points relative to the displayed
    /// page) back to **unrotated PDF user space** (incl. the `mediaBox` origin). This inverts the
    /// viewer's clockwise `/Rotate`. Derived from first principles (see the per-case formulas);
    /// `w`/`h` are the unrotated media width/height.
    static func userPoint(displayed p: CGPoint, mediaBox: CGRect, rotation: Int) -> CGPoint {
        let w = mediaBox.width, h = mediaBox.height
        let r = ((rotation % 360) + 360) % 360
        let local: CGPoint
        switch r {
        case 90:  local = CGPoint(x: w - p.y, y: p.x)          // forward: X=y, Y=w−x
        case 180: local = CGPoint(x: w - p.x, y: h - p.y)      // forward: X=w−x, Y=h−y
        case 270: local = CGPoint(x: p.y, y: h - p.x)          // forward: X=h−y, Y=x
        default:  local = p                                    // 0°: identity
        }
        return CGPoint(x: local.x + mediaBox.minX, y: local.y + mediaBox.minY)
    }

    /// Placement for one normalised box: the baseline origin in user space, the text rotation
    /// (degrees CCW, so the layer reads the same way as the displayed glyphs), the font size
    /// (points) and a horizontal scale that fits the run to the box width.
    static func placement(for box: PositionedText,
                          geometry: PageGeometry) -> (origin: CGPoint, angle: Int, size: CGFloat, hScale: CGFloat) {
        let displayed = displayedSize(mediaBox: geometry.mediaBox, rotation: geometry.rotation)
        let b = box.boundingBox
        // Bottom-left of the box in displayed points → user space (reading start).
        let originDisplayed = CGPoint(x: b.minX * displayed.width, y: b.minY * displayed.height)
        let origin = userPoint(displayed: originDisplayed, mediaBox: geometry.mediaBox, rotation: geometry.rotation)
        let size = max(1, b.height * displayed.height)
        let boxWidthPts = max(1, b.width * displayed.width)
        // Helvetica averages ~0.5 em/char; scale so the run spans the box (selection aligns).
        let natural = max(1, CGFloat(box.text.count) * 0.5 * size)
        let hScale = min(1000, max(1, boxWidthPts / natural * 100))
        let angle = (((geometry.rotation % 360) + 360) % 360)
        return (origin, angle, size, hScale)
    }

    // MARK: - Content stream

    /// The name our font has in the resources of the pages given text, and the digest of the text
    /// drawn on each.
    struct AddedText {
        let font: String
        let digests: [Int: SHA256.Digest]
    }

    /// The base-14 Helvetica/WinAnsi font dictionary the invisible text layer is drawn with. A
    /// literal shared by the incremental-update path (OCR) and the fresh-document path (Rung 2's
    /// `BilevelPDFComposer`), so both emit the identical `/Encoding` — the encoding
    /// `escapePDFString`/`winAnsiWouldLose` are defined against.
    static let helveticaFontDictBody =
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"

    /// True when `escapePDFString` would render `text` lossily — any scalar outside the WinAnsi
    /// Latin-1 range (mapped to `?`) or a dropped control byte. The recompose path (Rung 2)
    /// consults this to **decline** rather than silently degrade a non-Latin OCR layer it cannot
    /// re-embed faithfully (the same CJK/Arabic/Cyrillic v1 limitation this font carries).
    static func winAnsiWouldLose(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            switch scalar {
            case "\\", "(", ")": continue
            default:
                if v >= 0x20 && v <= 0xFF { continue }
                if v == 0x09 { continue }             // tab → space: whitespace, not content loss
                return true
            }
        }
        return false
    }

    static func contentStream(for boxes: [PositionedText],
                              geometry: PageGeometry,
                              fontResource: String) -> String {
        var s = "q\n"
        for box in boxes where !box.text.isEmpty {
            let p = placement(for: box, geometry: geometry)
            let (a, b, c, d) = rotationMatrix(degreesCCW: p.angle)
            let tm = String(format: "%.4f %.4f %.4f %.4f %.2f %.2f Tm",
                            a, b, c, d, p.origin.x, p.origin.y)
            s += "BT\n3 Tr\n"                                   // render mode 3 = invisible
            s += "/\(fontResource) \(fmt(p.size)) Tf\n"
            s += "\(fmt(p.hScale)) Tz\n"
            s += "\(tm)\n"
            s += "(\(escapePDFString(box.text))) Tj\n"
            s += "ET\n"
        }
        s += "Q"
        return s
    }

    /// Rotation matrix (a b c d) for `θ` degrees counter-clockwise.
    private static func rotationMatrix(degreesCCW: Int) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        switch (((degreesCCW % 360) + 360) % 360) {
        case 90:  return (0, 1, -1, 0)
        case 180: return (-1, 0, 0, -1)
        case 270: return (0, -1, 1, 0)
        default:  return (1, 0, 0, 1)
        }
    }

    /// A non-finite coordinate (hostile /MediaBox arithmetic upstream) would print as "nan"/"inf"
    /// — an illegal PDF token that corrupts the whole content stream. Zero is the least-damage
    /// stand-in: the affected glyph box was already garbage, the file stays parseable.
    private static func fmt(_ v: CGFloat) -> String {
        guard v.isFinite else { return "0.00" }
        return String(format: "%.2f", v)
    }

    /// Escape a string for a PDF literal `( )`: backslash-escape `\ ( )`, drop control bytes,
    /// map non-Latin-1 to `?` (WinAnsi/Helvetica cannot render it — a conscious v1 limitation).
    static func escapePDFString(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "(": out += "\\("
            case ")": out += "\\)"
            default:
                let v = scalar.value
                if v >= 0x20 && v <= 0xFF { out.unicodeScalars.append(scalar) }
                else if v == 0x09 { out += " " }
                else { out += "?" }
            }
        }
        return out
    }

    // MARK: - Page-dict supersession

    /// Rewrite a page dict so it also draws our content stream and can resolve our font.
    /// `emit` is used when `/Resources` is an indirect object we must supersede too.
    ///
    /// Works on the dictionary's **bytes**. Splicing a `String` here would reintroduce the
    /// grapheme-cluster trap the byte scanners exist to avoid.
    static func superseded<C: RandomAccessCollection>(
        pageDict: [UInt8],
        addContent contentObj: Int,
        fontResource: String,
        fontObj: Int,
        bytes: C,
        objects: ObjectIndex,
        emit: (Int, Int, [UInt8]) -> Void) throws -> [UInt8]
    where C.Element == UInt8, C.Index == Int {
        var dict = pageDict

        // --- /Contents: make it an array ending in our content ref. ---
        let contentRef = "\(contentObj) 0 R"
        switch PDFSyntax.dictLookup(of: "Contents", in: dict, dictAt: 0) {
        case .found(let range):
            let value = Array(dict[range])
            let replacement: [UInt8]
            if value.first == 0x5B {                            // `[ a 0 R ]` → `[ a 0 R ours ]`
                // Only splice once the terminator is in sight. `PDFSyntax.endOfValue` returns the
                // end of the whole buffer for an unterminated array and still reports `.found`,
                // and `dropLast()` would then eat the enclosing dictionary's own bytes.
                guard value.last == 0x5D else { throw PDFWriterError.unsupportedStructure }
                let inner = trimmed(Array(value.dropFirst().dropLast()))
                replacement = latin1("[ ") + inner + latin1(" \(contentRef) ]")
            } else if let ref = PDFSyntax.parseRef(value) {
                // `/Contents 7 0 R` is legal when object 7 is a stream OR an array of streams.
                // Wrapping the array case gives `[ 7 0 R ours ]` — an array whose first element
                // references an array, a form the format does not define, and one no validator
                // here can see because our own layer still makes the page render with text.
                // A content stream resolves to a dictionary; anything else is the array case.
                guard objectDict(bytes, objects: objects, objNum: ref.num) != nil else {
                    throw PDFWriterError.unsupportedStructure
                }
                replacement = latin1("[ ") + value + latin1(" \(contentRef) ]")
            } else {
                // Neither an array nor a reference: `/Contents` cannot be a direct stream, so this
                // is malformed and not something to guess at.
                throw PDFWriterError.unsupportedStructure
            }
            dict.replaceSubrange(range, with: replacement)
        case .absent:
            dict = insertIntoDict(dict, entry: latin1("/Contents [ \(contentRef) ]"))
        case .unparseable:
            // Inserting a key into a dictionary we could not read risks duplicating a `/Contents`
            // that sits further along, past whatever defeated the scanner. A first-wins reader
            // then draws only our invisible layer and the page's real content vanishes.
            throw PDFWriterError.unsupportedStructure
        }

        // --- /Resources: ensure /Font << /<res> fontObj 0 R >>. ---
        let fontEntry = latin1("/\(fontResource) \(fontObj) 0 R")
        switch PDFSyntax.dictLookup(of: "Resources", in: dict, dictAt: 0) {
        case .found(let range):
            let value = Array(dict[range])
            if value.first == 0x3C {
                let merged = try insertFont(intoResources: value, fontEntry: fontEntry,
                                            bytes: bytes, objects: objects, emit: emit)
                dict.replaceSubrange(range, with: merged)
            } else if let ref = PDFSyntax.parseRef(value) {
                // Supersede the shared resources object, adding our font.
                guard let res = objectDict(bytes, objects: objects, objNum: ref.num) else {
                    throw PDFWriterError.malformedPDF
                }
                emit(ref.num, res.gen,
                     try insertFont(intoResources: res.bytes, fontEntry: fontEntry,
                                    bytes: bytes, objects: objects, emit: emit))
                // page keeps its /Resources ref → nothing else to change
            } else {
                throw PDFWriterError.malformedPDF
            }
        case .absent:
            if let entry = try inheritedResourcesEntry(pageDict: pageDict, fontEntry: fontEntry,
                                                       bytes: bytes, objects: objects, emit: emit) {
                dict = insertIntoDict(dict, entry: entry)
            }
        case .unparseable:
            throw PDFWriterError.unsupportedStructure
        }
        return dict
    }

    /// Place our font for a page that carries no `/Resources` of its own.
    ///
    /// `/Resources` is an **inheritable** page attribute (PDF 32000-1 Table 30): a page omitting it
    /// inherits the nearest ancestor's. Writing a page-level `/Resources` holding only our font
    /// would shadow that inherited dictionary, so every `/XObject`, `/Font` and `/ColorSpace` the
    /// page's own content stream names would stop resolving — the scan renders blank while OCR
    /// reports success. That is the worst failure this writer can have: silent, and it passes
    /// validation.
    ///
    /// Returns the entry to insert into the page dict, or nil when the font was instead added to
    /// the shared resources object the page already inherits.
    private static func inheritedResourcesEntry<C: RandomAccessCollection>(
        pageDict: [UInt8],
        fontEntry: [UInt8],
        bytes: C,
        objects: ObjectIndex,
        emit: (Int, Int, [UInt8]) -> Void) throws -> [UInt8]?
    where C.Element == UInt8, C.Index == Int {
        var node = pageDict
        // Bounded like every other tree walk here: a cyclic `/Parent` chain must not spin.
        for depth in 0..<maxPageTreeDepth {
            guard case .found(let parentRange) = PDFSyntax.dictLookup(of: "Parent", in: node, dictAt: 0),
                  let parent = PDFSyntax.parseRef(Array(node[parentRange])) else {
                // Reaching the top of the tree without finding `/Resources` anywhere means there
                // is genuinely nothing to inherit, so our own dictionary shadows nothing.
                //
                // A PAGE with no `/Parent` at all is a different animal. `/Parent` is required
                // (Table 30), but the input is untrusted and a reader that descends through
                // `/Kids` still resolves inherited resources for such a page — so we cannot prove
                // what it inherits, and guessing is how the shadowing bug happened.
                guard depth > 0 else { throw PDFWriterError.unsupportedStructure }
                return latin1("/Resources << /Font << ") + fontEntry + latin1(" >> >>")
            }
            guard let ancestor = objectDict(bytes, objects: objects, objNum: parent.num) else {
                throw PDFWriterError.unsupportedStructure
            }
            switch PDFSyntax.dictLookup(of: "Resources", in: ancestor.bytes, dictAt: 0) {
            case .found(let range):
                let value = Array(ancestor.bytes[range])
                if value.first == 0x3C {
                    // Inherited as an inline dict: give the page its own copy with ours merged in.
                    // A page-level dict overrides the inherited one, and this copy carries
                    // everything the inherited one carried.
                    let merged = try insertFont(intoResources: value, fontEntry: fontEntry,
                                                bytes: bytes, objects: objects, emit: emit)
                    return latin1("/Resources ") + merged
                }
                if let ref = PDFSyntax.parseRef(value) {
                    // Inherited by reference: add our font to the shared object itself, so every
                    // page inheriting it keeps exactly the resources it already had.
                    guard let res = objectDict(bytes, objects: objects, objNum: ref.num) else {
                        throw PDFWriterError.unsupportedStructure
                    }
                    emit(ref.num, res.gen,
                         try insertFont(intoResources: res.bytes, fontEntry: fontEntry,
                                        bytes: bytes, objects: objects, emit: emit))
                    return nil
                }
                throw PDFWriterError.unsupportedStructure
            case .absent:
                node = ancestor.bytes                          // keep walking up the tree
            case .unparseable:
                throw PDFWriterError.unsupportedStructure
            }
        }
        throw PDFWriterError.unsupportedStructure
    }

    /// Add `fontEntry` to a `<< … >>` resources dict, merging into an existing `/Font`.
    ///
    /// `/Font` may be inline or an indirect reference. Adding a second `/Font` key alongside an
    /// existing one leaves the dictionary with duplicate keys, which PDF 32000-1 §7.3.7 forbids
    /// and readers resolve arbitrarily — a first-wins reader would see only our Helvetica and lose
    /// every font the page actually uses, so its visible text stops rendering.
    private static func insertFont<C: RandomAccessCollection>(
        intoResources res: [UInt8],
        fontEntry: [UInt8],
        bytes: C,
        objects: ObjectIndex,
        emit: (Int, Int, [UInt8]) -> Void) throws -> [UInt8]
    where C.Element == UInt8, C.Index == Int {
        switch PDFSyntax.dictLookup(of: "Font", in: res, dictAt: 0) {
        case .found(let range):
            let value = Array(res[range])
            if value.count >= 4, value[0] == 0x3C, value[1] == 0x3C {
                // Same rule as the `/Contents` array: an unterminated dictionary still reports
                // `.found`, and `dropLast(2)` would then consume the enclosing dict's own `>>`.
                guard value.suffix(2).elementsEqual([0x3E, 0x3E]) else {
                    throw PDFWriterError.unsupportedStructure
                }
                var r = res
                let inner = trimmed(Array(value.dropFirst(2).dropLast(2)))
                r.replaceSubrange(range, with: latin1("<< ") + inner + latin1(" ") + fontEntry + latin1(" >>"))
                return r
            }
            if let ref = PDFSyntax.parseRef(value) {
                // Indirect /Font: supersede the referenced dictionary with ours added, leaving the
                // resources dict pointing at the same object number.
                guard let font = objectDict(bytes, objects: objects, objNum: ref.num),
                      font.bytes.count >= 4, font.bytes[0] == 0x3C, font.bytes[1] == 0x3C else {
                    throw PDFWriterError.unsupportedStructure
                }
                let inner = trimmed(Array(font.bytes.dropFirst(2).dropLast(2)))
                emit(ref.num, font.gen, latin1("<< ") + inner + latin1(" ") + fontEntry + latin1(" >>"))
                return res
            }
            throw PDFWriterError.unsupportedStructure
        case .absent:
            // No /Font at all — the common case for an image-only scan.
            return insertIntoDict(res, entry: latin1("/Font << ") + fontEntry + latin1(" >>"))
        case .unparseable:
            throw PDFWriterError.unsupportedStructure
        }
    }

    /// Insert `entry` immediately after the opening `<<` of a dict.
    private static func insertIntoDict(_ dict: [UInt8], entry: [UInt8]) -> [UInt8] {
        guard dict.count >= 2, dict[0] == 0x3C, dict[1] == 0x3C else { return dict }
        var d = dict
        d.replaceSubrange(0..<2, with: latin1("<< ") + entry + latin1(" "))
        return d
    }

    private static func trimmed(_ b: [UInt8]) -> [UInt8] {
        var lo = 0, hi = b.count
        while lo < hi, PDFSyntax.isWhitespace(b[lo]) { lo += 1 }
        while hi > lo, PDFSyntax.isWhitespace(b[hi - 1]) { hi -= 1 }
        return Array(b[lo..<hi])
    }

    // MARK: - Object index

    /// One top-level `N G obj … endobj`, with the extent that bounds every scan for its content.
    struct IndexedObject: Equatable {
        let gen: Int
        /// First byte of the `N G obj` header.
        let headerStart: Int
        /// First byte after the `obj` keyword.
        let bodyStart: Int
        /// First byte of the closing `endobj` keyword.
        let bodyEnd: Int
    }

    /// Everything an object number can resolve against — the two places an object can live.
    /// An object lifted out of a compressed object stream.
    struct PackedObject: Equatable {
        /// The object's bytes: a dictionary, or a whole number such as a stream's `/Length`.
        let bytes: [UInt8]
        /// Byte position of the containing `/ObjStm`'s own `N G obj` header. This is what makes a
        /// packed definition comparable against a top-level one: recency in a PDF is file order,
        /// and without the container's position there is no way to tell which of two definitions
        /// of the same object number is the live one.
        let containerStart: Int
    }

    struct ObjectIndex {
        /// Objects written as `N G obj … endobj` in the file itself.
        let topLevel: [Int: IndexedObject]
        /// Objects packed into a compressed object stream. A packed object always has generation 0
        /// (PDF 32000-1 §7.5.7).
        let packed: [Int: PackedObject]

        /// The highest object number the file uses, from either place.
        var highestObjectNumber: Int { max(topLevel.keys.max() ?? 0, packed.keys.max() ?? 0) }
    }

    private static let objKW = Array("obj".utf8)
    private static let xrefKW = Array("xref".utf8)
    private static let trailerKW = Array("trailer".utf8)
    private static let endobjKW = Array("endobj".utf8)
    private static let streamKW = Array("stream".utf8)
    private static let endstreamKW = Array("endstream".utf8)

    /// Every object of the file, from both places.
    ///
    /// A stream's `/Length` may be another object, further on in the file or packed in an object
    /// stream, so a first pass cannot know it and has to look for `endstream`. The second pass
    /// has the lengths, so data that holds `endstream` itself cannot end a stream early.
    static func indexObjects<C: RandomAccessCollection>(_ b: C) throws -> ObjectIndex
    where C.Element == UInt8, C.Index == Int {
        func index(_ topLevel: [Int: IndexedObject]) -> ObjectIndex {
            ObjectIndex(topLevel: topLevel, packed: indexObjectStreams(b, topLevel: topLevel))
        }
        let first = index(try indexTopLevelObjects(b))
        let integers = integerObjects(b, in: first)
        guard !integers.isEmpty else { return first }

        let topLevel = try indexTopLevelObjects(b, integers: integers)
        return topLevel == first.topLevel ? first : index(topLevel)
    }

    /// The objects that are whole numbers, as a `/Length` given by reference is.
    private static func integerObjects<C: RandomAccessCollection>(
        _ b: C, in index: ObjectIndex) -> [Int: Int]
    where C.Element == UInt8, C.Index == Int {
        var integers: [Int: Int] = [:]
        for (num, info) in index.topLevel {
            if let token = PDFSyntax.readToken(b, from: info.bodyStart), token.end <= info.bodyEnd {
                integers[num] = PDFSyntax.parseInt(token.bytes)
            }
        }
        for (num, object) in index.packed
        where object.containerStart > index.topLevel[num]?.headerStart ?? -1 {
            integers[num] = PDFSyntax.parseInt(object.bytes)
        }
        return integers
    }

    /// Index every top-level `N G obj … endobj`, in one forward pass that honours PDF's lexical
    /// rules: comments, literal strings and hex strings are skipped, keywords must sit at token
    /// boundaries, and a stream body is skipped by its dictionary's `/Length`.
    ///
    /// Two things this pass deliberately gets right that a substring scan does not. `stream` is
    /// accepted only as a whole token that directly follows its own dictionary and is followed by
    /// an end-of-line, so the `stream` inside `/BaseFont /BitstreamVeraSans` cannot start a
    /// phantom stream body and swallow the object headers after it. And the body's extent comes
    /// from `/Length` wherever that is a usable direct integer, so an `endstream` byte sequence
    /// occurring *inside* attacker-controlled binary image data cannot end the skip early and let
    /// a planted `N G obj` override the file's real object of that number. `integers` holds the
    /// objects known to be whole numbers, for a `/Length` that is a reference.
    static func indexTopLevelObjects<C: RandomAccessCollection>(
        _ b: C, integers: [Int: Int] = [:]) throws -> [Int: IndexedObject]
    where C.Element == UInt8, C.Index == Int {
        var result: [Int: IndexedObject] = [:]
        var open: (num: Int, gen: Int, headerStart: Int, bodyStart: Int)?
        var dictStart: Int?
        var lastDict: Range<Int>?
        var depth = 0
        var i = b.startIndex
        let n = b.endIndex
        var searchEnd = n

        while i < n {
            switch b[i] {
            case 0x25:                                          // comment
                i = PDFSyntax.skipSpace(b, from: i)
            case 0x28:                                          // literal string
                i = PDFSyntax.endOfLiteralString(b, from: i)
            case 0x3C:
                if i + 1 < n, b[i + 1] == 0x3C {
                    if depth == 0 { dictStart = i }
                    depth += 1
                    i += 2
                } else {
                    i = PDFSyntax.endOfHexString(b, from: i)
                }
            case 0x3E where i + 1 < n && b[i + 1] == 0x3E:
                if depth > 0 { depth -= 1 }
                i += 2
                if depth == 0, let s = dictStart { lastDict = s..<i; dictStart = nil }
            case 0x73 where PDFSyntax.isKeyword(b, at: i, streamKW):
                if let d = lastDict, PDFSyntax.skipSpace(b, from: d.upperBound) == i,
                   let end = streamExtentEnd(b, dict: b[d], keywordEnd: i + streamKW.count,
                                             integers: integers, searchEnd: &searchEnd) {
                    i = end
                } else {
                    i += streamKW.count
                }
            case 0x65 where PDFSyntax.isKeyword(b, at: i, endobjKW):
                if let o = open {
                    result[o.num] = IndexedObject(gen: o.gen, headerStart: o.headerStart,
                                                  bodyStart: o.bodyStart, bodyEnd: i)
                    guard result.count <= maxObjects else { throw PDFWriterError.malformedPDF }
                    open = nil
                }
                i += endobjKW.count
            case 0x6F where PDFSyntax.isKeyword(b, at: i, objKW):
                if let h = parseObjHeaderBackwards(b, objAt: i) {
                    open = (h.num, h.gen, h.start, i + objKW.count)
                }
                depth = 0
                dictStart = nil
                lastDict = nil
                i += objKW.count
            default:
                i += 1
            }
        }
        if result.isEmpty { throw PDFWriterError.malformedPDF }
        return result
    }

    /// The index just past `endstream` for the stream whose dictionary is `dict` and
    /// whose `stream` keyword ends at `keywordEnd`, or nil when this is not a stream at all.
    ///
    /// `/Length` is preferred and verified — if `endstream` really is where `/Length` says the
    /// body ends, the extent is trustworthy even for binary payloads. Files with a wrong or
    /// unresolvable `/Length` do exist, so the fallback is a search: see `isSearchedEndstream`.
    /// `searchEnd` is where such a search stops. One that finds nothing brings it down, as every
    /// later one would read the rest of the file again for nothing.
    private static func streamExtentEnd<C: RandomAccessCollection>(
        _ b: C, dict: C.SubSequence, keywordEnd: Int, integers: [Int: Int], searchEnd: inout Int) -> Int?
    where C.Element == UInt8, C.Index == Int {
        // PDF 32000-1 §7.3.8.1: the keyword is followed by CRLF or LF (a lone CR is tolerated).
        var bodyStart = keywordEnd
        guard bodyStart < b.endIndex, b[bodyStart] == 0x0D || b[bodyStart] == 0x0A else { return nil }
        if b[bodyStart] == 0x0D { bodyStart += 1 }
        if bodyStart < b.endIndex, b[bodyStart] == 0x0A { bodyStart += 1 }

        let length = PDFSyntax.dictInt(of: "Length", in: dict, dictAt: dict.startIndex)
            ?? PDFSyntax.dictRef(of: "Length", in: dict, dictAt: dict.startIndex).flatMap { integers[$0.num] }
        if let length,
           let bodyEnd = addingWithinBounds(bodyStart, length, limit: b.endIndex) {
            let after = PDFSyntax.skipSpace(b, from: bodyEnd)
            if endsWithEndstream(b, at: after) { return after + endstreamKW.count }
        }
        var j = bodyStart
        while j < searchEnd {
            if b[j] == 0x65, isSearchedEndstream(b, at: j) { return j + endstreamKW.count }
            j += 1
        }
        searchEnd = min(searchEnd, bodyStart)
        return nil
    }

    /// Whether `endstream` sits at `i`, where the data is known to end. The line break before it
    /// is only a "should" (PDF 32000-1 §7.3.8.1), and Ghostscript leaves it out, so the data's
    /// last byte may touch it.
    private static func endsWithEndstream<C: RandomAccessCollection>(_ b: C, at i: Int) -> Bool
    where C.Element == UInt8, C.Index == Int {
        guard PDFSyntax.matches(b, at: i, endstreamKW) else { return false }
        let after = i + endstreamKW.count
        return after == b.endIndex || !PDFSyntax.isRegular(b[after])
    }

    /// Whether an `endstream` found by searching ends the stream. Without a break before it, it
    /// could as well be data, so then `endobj` must follow, as it does after every stream.
    private static func isSearchedEndstream<C: RandomAccessCollection>(_ b: C, at i: Int) -> Bool
    where C.Element == UInt8, C.Index == Int {
        if PDFSyntax.isKeyword(b, at: i, endstreamKW) { return true }
        return endsWithEndstream(b, at: i)
            && PDFSyntax.isKeyword(b, at: PDFSyntax.skipSpace(b, from: i + endstreamKW.count), endobjKW)
    }

    private static func addingWithinBounds(_ a: Int, _ b: Int, limit: Int) -> Int? {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard !overflow, sum >= 0, sum <= limit else { return nil }
        return sum
    }

    /// From an `obj` keyword at `objAt`, read the preceding `N G` and the header's start.
    /// Object numbers beyond `PDFSyntax.maxPlausibleInteger` are refused here rather than parsed
    /// into `Int.max` and trapped on later.
    private static func parseObjHeaderBackwards<C: RandomAccessCollection>(
        _ b: C, objAt: Int) -> (num: Int, gen: Int, start: Int)?
    where C.Element == UInt8, C.Index == Int {
        var j = objAt - 1
        func skipWS() { while j >= b.startIndex, PDFSyntax.isWhitespace(b[j]) { j -= 1 } }
        func readIntBackwards() -> (value: Int, start: Int)? {
            let end = j
            while j >= b.startIndex, PDFSyntax.isDigit(b[j]) { j -= 1 }
            let start = j + 1
            guard start <= end, let v = PDFSyntax.parseInt(Array(b[start...end])) else { return nil }
            return (v, start)
        }
        skipWS()
        guard let gen = readIntBackwards() else { return nil }
        skipWS()
        guard let num = readIntBackwards() else { return nil }
        // A generation above 65535 is out of specification (PDF 32000-1 §7.5.4), and accepting one
        // would corrupt the output rather than merely mis-read the input: the appended xref writes
        // fixed-width `%010ld %05ld n\r\n` entries, so a six-digit generation makes that entry 21
        // bytes and misaligns every entry after it. A repairing reader may still open the result,
        // which means it ships as delivered corruption instead of a decline.
        guard gen.value <= maxGeneration else { return nil }
        return (num.value, gen.value, num.start)
    }

    /// The dictionary bytes and generation of an object, from wherever it lives.
    ///
    /// The newest definition of an object number is the live one (PDF 32000-1 §7.5.6), and newest
    /// means **later in the file** — so whichever of the two definitions sits further on wins.
    ///
    /// A top-level definition is *not* automatically the later one. An incremental update written
    /// with compressed object streams — which Acrobat and signing tools produce — places the new
    /// copy inside an `/ObjStm` far past an older plain `N G obj` from the base revision.
    /// Preferring top-level unconditionally hands back the stale bytes, and the writer then
    /// re-emits them as the current object: the update's annotations, `/Rotate` or `/Contents`
    /// changes silently revert. The verbatim-prefix invariant does not catch this, because the
    /// loss is in the appended object rather than the preserved prefix.
    ///
    /// The top-level scan is bounded to the object's own `obj … endobj` extent, and required to
    /// *start* there: an unbounded forward search for `<<` runs straight into the next object and
    /// returns that object's dictionary attributed to this object number — from which a non-page
    /// object gets superseded with a page-shaped dictionary, or a bogus `/Root` is taken as the
    /// catalog.
    static func objectDict<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex, objNum: Int) -> (bytes: [UInt8], gen: Int)?
    where C.Element == UInt8, C.Index == Int {
        let packed = objects.packed[objNum]
        func packedDict(_ object: PackedObject) -> [UInt8]? {
            object.bytes.first == 0x3C ? object.bytes : nil
        }
        if let info = objects.topLevel[objNum] {
            // Only when the top-level copy is genuinely the later of the two. The generation
            // stays the top-level one: a packed object is always generation 0 (§7.5.7), but
            // reporting 0 for an object the file declares at a nonzero generation would have the
            // caller re-emit it as `N 0 obj`, and every `N G R` reference in the untouched prefix
            // would stop resolving.
            if let packed, packed.containerStart > info.headerStart {
                return packedDict(packed).map { ($0, info.gen) }
            }
            // Cut to the object: one that never closes would otherwise be read to the file's end.
            let object = b[info.bodyStart..<info.bodyEnd]
            let start = PDFSyntax.skipSpace(object, from: object.startIndex)
            guard let end = PDFSyntax.endOfDictionary(object, from: start) else { return nil }
            return (Array(object[start..<end]), info.gen)
        }
        return packed.flatMap(packedDict).map { ($0, 0) }
    }

    // MARK: - Compressed object streams

    /// Most bytes a file's `/ObjStm` streams may inflate to **in total** — one budget spent across
    /// the whole file, not a per-stream allowance. A stream's compressed size says nothing about
    /// its expanded size, and the file is untrusted.
    static let maxObjectStreamBytes = 64 << 20        // 64 MiB

    /// Every object packed into an `/ObjStm`, keyed by object number.
    ///
    /// A compressed object stream holds whole objects, so a page or catalog living in one is not
    /// a top-level `N G obj` and the scan above cannot see it — which is why such files used to be
    /// refused outright, excluding about a fifth of a representative corpus from OCR.
    ///
    /// Superseding a packed object needs **no re-compression**: an uncompressed top-level
    /// `N 0 obj` in the appended section overrides the packed copy, because the newest
    /// cross-reference entry for an object number is the live one (PDF 32000-1 §7.5.6). Rewriting
    /// the object stream would be strictly harder and riskier for no benefit.
    ///
    /// Object streams this cannot read — an unsupported filter, a predictor, a truncated body —
    /// are skipped rather than fatal. If the skipped stream held an object the writer actually
    /// needed, that surfaces at the point of use as `.unsupportedStructure`; if it did not, the
    /// file OCRs fine and there is nothing to report.
    static func indexObjectStreams<C: RandomAccessCollection>(
        _ b: C, topLevel: [Int: IndexedObject]) -> [Int: PackedObject]
    where C.Element == UInt8, C.Index == Int {
        var packed: [Int: PackedObject] = [:]
        let bare = ObjectIndex(topLevel: topLevel, packed: [:])
        // A per-stream cap alone still lets a file with many object streams inflate without
        // bound, so the budget is spent across the whole file.
        var budget = maxObjectStreamBytes

        // REVERSE file order, keeping the first definition seen — which makes the latest
        // definition win, and spends the budget on the newest streams rather than the oldest.
        //
        // Both halves matter. Recency: when two object streams carry object N, the one later in
        // the file is live. Budget: `maxObjectStreamBytes` is finite, so walking forwards would
        // spend it on the base revision's streams and then refuse the incremental update's — and
        // the definitions left indexed would be precisely the stale ones, re-opening the very bug
        // the ordering exists to prevent. Determinism comes free: `headerStart` is unique per
        // object, so this is a total order regardless of the per-process hash seed.
        let containersNewestFirst = topLevel.sorted { $0.value.headerStart > $1.value.headerStart }
        for (num, container) in containersNewestFirst where budget > 0 {
            guard let obj = objectDict(b, objects: bare, objNum: num),
                  PDFSyntax.dictName(of: "Type", in: obj.bytes, dictAt: 0) == "ObjStm",
                  isPlainFlate(obj.bytes),
                  let count = PDFSyntax.dictInt(of: "N", in: obj.bytes, dictAt: 0),
                  let first = PDFSyntax.dictInt(of: "First", in: obj.bytes, dictAt: 0),
                  count > 0, count <= maxObjects,
                  let body = streamBody(b, topLevel: topLevel, objNum: num),
                  let inflated = PDFFlate.inflate(b[body], limit: budget),
                  first <= inflated.count else { continue }
            budget -= inflated.count

            // The header is `N` pairs of `objectNumber offsetFromFirst`.
            var entries: [(num: Int, offset: Int)] = []
            var cursor = 0
            for _ in 0..<count {
                guard let numTok = PDFSyntax.readToken(inflated, from: cursor),
                      let packedNum = PDFSyntax.parseInt(numTok.bytes),
                      let offTok = PDFSyntax.readToken(inflated, from: numTok.end),
                      let offset = PDFSyntax.parseInt(offTok.bytes),
                      first + offset <= inflated.count else { break }
                entries.append((packedNum, first + offset))
                cursor = offTok.end
            }
            guard cursor <= first else { continue }   // the header must stay inside /First

            // Extents come from the *next* object's offset, so sort by offset first — nothing
            // requires the header to list them in order.
            entries.sort { $0.offset < $1.offset }
            for (i, entry) in entries.enumerated() {
                let end = i + 1 < entries.count ? entries[i + 1].offset : inflated.count
                // One byte more than the object, so that a number running past its end shows.
                let object = inflated[entry.offset..<min(end + 1, inflated.count)]
                let start = PDFSyntax.skipSpace(object, from: entry.offset)
                let objectEnd: Int
                if start + 1 < end, inflated[start] == 0x3C, inflated[start + 1] == 0x3C,
                   let dictEnd = PDFSyntax.endOfDictionary(object, from: start) {
                    objectEnd = dictEnd
                } else if let token = PDFSyntax.readToken(object, from: start),
                          PDFSyntax.parseInt(token.bytes) != nil {
                    objectEnd = token.end
                } else {
                    continue                                  // neither — nothing to use
                }
                guard objectEnd <= end else { continue }
                // First seen wins: containers are walked newest-first, so an earlier revision's
                // copy must not overwrite the one already taken from a later revision.
                if packed[entry.num] == nil {
                    packed[entry.num] = PackedObject(bytes: Array(inflated[start..<objectEnd]),
                                                     containerStart: container.headerStart)
                }
            }
        }
        return packed
    }

    /// `/Filter /FlateDecode` with no `/DecodeParms` predictor. Anything else — an unimplemented
    /// filter, a filter chain, a PNG/TIFF predictor — is refused rather than mis-decoded.
    private static func isPlainFlate(_ dict: [UInt8]) -> Bool {
        guard PDFSyntax.dictName(of: "Filter", in: dict, dictAt: 0) == "FlateDecode" else { return false }
        guard let parms = PDFSyntax.dictValue(of: "DecodeParms", in: dict, dictAt: 0) else { return true }
        let inner = Array(dict[parms])
        guard inner.first == 0x3C else { return false }        // an indirect /DecodeParms: refuse
        let predictor = PDFSyntax.dictInt(of: "Predictor", in: inner, dictAt: 0) ?? 1
        return predictor <= 1
    }

    /// The byte range of a stream object's body, `/Length` preferred and verified.
    static func streamBody<C: RandomAccessCollection>(
        _ b: C, topLevel: [Int: IndexedObject], objNum: Int) -> Range<Int>?
    where C.Element == UInt8, C.Index == Int {
        guard let info = topLevel[objNum] else { return nil }
        let object = b[info.bodyStart..<info.bodyEnd]
        let dictStart = PDFSyntax.skipSpace(object, from: object.startIndex)
        guard let dictEnd = PDFSyntax.endOfDictionary(object, from: dictStart) else { return nil }
        let keyword = PDFSyntax.skipSpace(b, from: dictEnd)
        guard PDFSyntax.isKeyword(b, at: keyword, streamKW) else { return nil }

        var start = keyword + streamKW.count
        guard start < b.endIndex, b[start] == 0x0D || b[start] == 0x0A else { return nil }
        if b[start] == 0x0D { start += 1 }
        if start < b.endIndex, b[start] == 0x0A { start += 1 }

        if let length = resolveLength(b, topLevel: topLevel, dict: object[dictStart..<dictEnd]),
           let end = addingWithinBounds(start, length, limit: b.endIndex),
           endsWithEndstream(b, at: PDFSyntax.skipSpace(b, from: end)) {
            return start..<end
        }
        // A wrong or indirect-and-unresolvable `/Length` happens in the wild; recover by finding
        // the keyword, and drop the EOL the producer put before it.
        var j = start
        while j < info.bodyEnd {
            if b[j] == 0x65, isSearchedEndstream(b, at: j) {
                var end = j
                if end > start, b[end - 1] == 0x0A { end -= 1 }
                if end > start, b[end - 1] == 0x0D { end -= 1 }
                return start..<end
            }
            j += 1
        }
        return nil
    }

    /// `/Length`, following one level of indirect reference.
    private static func resolveLength<C: RandomAccessCollection>(
        _ b: C, topLevel: [Int: IndexedObject], dict: C.SubSequence) -> Int?
    where C.Element == UInt8, C.Index == Int {
        if let direct = PDFSyntax.dictInt(of: "Length", in: dict, dictAt: dict.startIndex) { return direct }
        guard let ref = PDFSyntax.dictRef(of: "Length", in: dict, dictAt: dict.startIndex),
              let info = topLevel[ref.num],
              let token = PDFSyntax.readToken(b, from: info.bodyStart),
              token.end <= info.bodyEnd else { return nil }
        return PDFSyntax.parseInt(token.bytes)
    }

    // MARK: - Document structure

    /// The newest revision's own words, and how an update points back at it.
    struct Revision {
        let root: (num: Int, gen: Int)
        let size: Int?
        /// `/Info` and `/ID` as its trailer writes them, for ours: readers take the title and
        /// author from the newest trailer alone.
        let carried: String
        /// The offset its `startxref` states.
        let prev: Int
        /// The position the file counts its offsets from: not 0 with bytes before `%PDF`.
        let base: Int
    }

    /// Found as a reader finds it, from the final `startxref`. Where that does not lead to a trailer
    /// naming a catalog, the file is damaged: a likely catalog is looked for, and `/Prev` stays as
    /// wrong as the file has it, so that readers go on repairing the file themselves.
    static func newestRevision<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex) throws -> Revision
    where C.Element == UInt8, C.Index == Int {
        let prev = try lastStartxref(b)
        for base in [0, headerStart(b)] {
            if let dictAt = trailer(b, ofSectionAt: prev + base),
               let root = PDFSyntax.dictRef(of: "Root", in: b, dictAt: dictAt),
               objectDict(b, objects: objects, objNum: root.num) != nil {
                return Revision(root: root, size: PDFSyntax.dictInt(of: "Size", in: b, dictAt: dictAt),
                                carried: carriedEntries(b, dictAt: dictAt), prev: prev, base: base)
            }
        }
        // One that names no catalog may leave out the title too, and an older trailer still has it.
        let last = lastTrailerDict(b)
        let older = last.flatMap {
            PDFSyntax.dictRef(of: "Root", in: b, dictAt: $0) == nil ? lastTrailerDict(b, holding: "Info") : nil
        }
        let carried = last.map {
            carriedEntries(b, dictAt: older ?? $0, ["Info"]) + carriedEntries(b, dictAt: $0, ["ID"])
        } ?? latestObject(b, objects: objects, ofType: "XRef").map { carriedEntries($0.dict, dictAt: 0) }
        return Revision(root: try findRoot(b, objects: objects),
                        size: trailerSize(b, objects: objects),
                        carried: carried ?? "", prev: prev, base: 0)
    }

    private static func carriedEntries<C: RandomAccessCollection>(
        _ b: C, dictAt: Int, _ keys: [String] = ["Info", "ID"]) -> String
    where C.Element == UInt8, C.Index == Int {
        guard let end = PDFSyntax.endOfDictionary(b, from: dictAt) else { return "" }
        let dict = b[dictAt..<end]
        return keys.map { key -> String in
            guard let range = PDFSyntax.dictValue(of: key, in: dict, dictAt: dictAt) else { return "" }
            let value = Array(dict[range])
            // An array that never closes takes the rest of the trailer with it.
            guard PDFSyntax.parseRef(value) != nil
                    || PDFSyntax.endOfDictionary(value, from: 0) == value.count
                    || (value.first == 0x5B && value.last == 0x5D) else { return "" }
            return " /\(key) " + (String(bytes: value, encoding: .isoLatin1) ?? "")
        }.joined()
    }

    /// The `/Root` reference: from the last classic `trailer`, else the latest `/Type /XRef`
    /// stream dict, else a scan for `/Type /Catalog`.
    static func findRoot<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex) throws -> (num: Int, gen: Int)
    where C.Element == UInt8, C.Index == Int {
        if let dictAt = lastTrailerDict(b), let ref = PDFSyntax.dictRef(of: "Root", in: b, dictAt: dictAt) {
            return ref
        }
        // XRef-stream file: the object carrying /Type /XRef holds /Root.
        if let xref = latestObject(b, objects: objects, ofType: "XRef"),
           let ref = PDFSyntax.dictRef(of: "Root", in: xref.dict, dictAt: 0) {
            return ref
        }
        // Last resort: the catalog object itself, which may be packed in an object stream.
        if let catalog = latestObject(b, objects: objects, ofType: "Catalog") {
            return (catalog.num, catalog.gen)
        }
        // Sorted, not dictionary order: with two packed catalogs — an object-stream file that has
        // been incrementally updated — hash order would pick a different `/Root` per process
        // launch, and the appended trailer could point at the stale catalog.
        if let num = objects.packed.keys.sorted().first(where: {
            guard let entry = objects.packed[$0] else { return false }
            return PDFSyntax.dictName(of: "Type", in: entry.bytes, dictAt: 0) == "Catalog"
        }) {
            return (num, 0)
        }
        throw PDFWriterError.malformedPDF
    }

    /// `/Size` from the last classic trailer, else from the latest `/Type /XRef` stream dict.
    static func trailerSize<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex) -> Int?
    where C.Element == UInt8, C.Index == Int {
        if let dictAt = lastTrailerDict(b), let size = PDFSyntax.dictInt(of: "Size", in: b, dictAt: dictAt) {
            return size
        }
        guard let xref = latestObject(b, objects: objects, ofType: "XRef") else { return nil }
        return PDFSyntax.dictInt(of: "Size", in: xref.dict, dictAt: 0)
    }

    /// Byte offset of the `<<` opening the file's last `trailer` dictionary, or the last of them that
    /// has the entry `key`.
    private static func lastTrailerDict<C: RandomAccessCollection>(_ b: C, holding key: String? = nil) -> Int?
    where C.Element == UInt8, C.Index == Int {
        let kw = Array("trailer".utf8)
        var i = b.endIndex - kw.count
        var next = b.endIndex
        while i >= b.startIndex {
            if b[i] == 0x74, PDFSyntax.isKeyword(b, at: i, kw) {
                // Up to the next trailer only, or many that never close would each be read to the end.
                let words = b[i..<(key == nil ? b.endIndex : next)]
                let d = PDFSyntax.skipSpace(words, from: i + kw.count)
                let isDict = d + 1 < words.endIndex && words[d] == 0x3C && words[d + 1] == 0x3C
                guard let key else { return isDict ? d : nil }
                if isDict, PDFSyntax.dictValue(of: key, in: words, dictAt: d) != nil { return d }
                next = i
            }
            i -= 1
        }
        return nil
    }

    /// The latest-defined object whose dictionary declares `/Type /<type>`.
    private static func latestObject<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex, ofType type: String) -> (num: Int, gen: Int, dict: [UInt8])?
    where C.Element == UInt8, C.Index == Int {
        var best: (num: Int, gen: Int, dict: [UInt8])?
        var bestOffset = -1
        for (num, info) in objects.topLevel where info.headerStart > bestOffset {
            guard let obj = objectDict(b, objects: objects, objNum: num),
                  PDFSyntax.dictName(of: "Type", in: obj.bytes, dictAt: 0) == type else { continue }
            best = (num, obj.gen, obj.bytes)
            bestOffset = info.headerStart
        }
        return best
    }

    /// Where `%PDF` starts. Readers allow some bytes before it.
    private static func headerStart<C: RandomAccessCollection>(_ b: C) -> Int
    where C.Element == UInt8, C.Index == Int {
        let header = Array("%PDF".utf8)
        return (b.startIndex..<Swift.min(b.endIndex, 1024)).first {
            PDFSyntax.matches(b, at: $0, header)
        } ?? b.startIndex
    }

    /// The trailer of the section at `offset`, or nil when there is no section there. It follows an
    /// `xref` table (a hybrid file's too), or is the cross-reference stream's own dictionary.
    private static func trailer<C: RandomAccessCollection>(_ b: C, ofSectionAt offset: Int) -> Int?
    where C.Element == UInt8, C.Index == Int {
        guard offset >= b.startIndex, offset < b.endIndex else { return nil }
        var i = PDFSyntax.skipSpace(b, from: offset)
        let isTable = PDFSyntax.isKeyword(b, at: i, xrefKW)
        if isTable {
            i += xrefKW.count
            // Nothing but numbers and the letters n and f comes before the word `trailer`.
            while true {
                guard let token = PDFSyntax.readToken(b, from: i) else { return nil }
                i = token.end
                if token.bytes == trailerKW { break }
                guard PDFSyntax.parseInt(token.bytes) != nil || token.bytes == [0x6E]
                        || token.bytes == [0x66] else { return nil }
            }
        } else {
            guard let num = PDFSyntax.readToken(b, from: i), PDFSyntax.parseInt(num.bytes) != nil,
                  let gen = PDFSyntax.readToken(b, from: num.end), PDFSyntax.parseInt(gen.bytes) != nil,
                  let keyword = PDFSyntax.readToken(b, from: gen.end), keyword.bytes == objKW else {
                return nil
            }
            i = keyword.end
        }
        let dictAt = PDFSyntax.skipSpace(b, from: i)
        guard dictAt + 1 < b.endIndex, b[dictAt] == 0x3C, b[dictAt + 1] == 0x3C,
              isTable || PDFSyntax.dictName(of: "Type", in: b, dictAt: dictAt) == "XRef" else {
            return nil
        }
        return dictAt
    }

    /// Ordered leaf page object numbers, walking `/Root → /Pages → /Kids`.
    ///
    /// An explicit stack, not recursion: a page tree that is a linear chain of `/Pages` nodes is
    /// structurally valid PDF and a few megabytes long, and recursing it once per level overflows
    /// the stack and kills the process — taking every other job in the batch with it.
    static func orderedPageObjects<C: RandomAccessCollection>(
        _ b: C, objects: ObjectIndex, root: (num: Int, gen: Int)) throws -> [Int]
    where C.Element == UInt8, C.Index == Int {
        // A catalog that resolves *nowhere* is a structure this writer could not read — an
        // object stream it had to skip — not a malformed file. The distinction is what the user
        // is told, so keep it honest.
        guard let catalog = objectDict(b, objects: objects, objNum: root.num) else {
            throw PDFWriterError.unsupportedStructure
        }
        guard let pagesRef = PDFSyntax.dictRef(of: "Pages", in: catalog.bytes, dictAt: 0) else {
            throw PDFWriterError.malformedPDF
        }
        var pages: [Int] = []
        var visited = Set<Int>()
        var stack: [(num: Int, depth: Int)] = [(pagesRef.num, 0)]
        var nodes = 0

        while let node = stack.popLast() {
            guard !visited.contains(node.num) else { continue }
            visited.insert(node.num)
            nodes += 1
            guard node.depth <= maxPageTreeDepth, nodes <= maxPageTreeNodes else {
                throw PDFWriterError.malformedPDF
            }
            guard let obj = objectDict(b, objects: objects, objNum: node.num) else {
                throw PDFWriterError.unsupportedStructure   // not a top-level dict → likely an ObjStm
            }
            let type = PDFSyntax.dictName(of: "Type", in: obj.bytes, dictAt: 0)
            if type == "Page" {
                pages.append(node.num)
            } else if let kids = PDFSyntax.dictValue(of: "Kids", in: obj.bytes, dictAt: 0) {
                // The node cap has to be spent here, on what is *pushed*: `nodes` counts pops
                // past the `visited` dedupe, so a single `/Kids` naming the same child a hundred
                // million times never reaches it — it just sizes the ref array and the stack to
                // the file. One ref past the cap is enough to refuse, so `parseRefArray` stops
                // there too rather than building the file-sized array to be rejected.
                let refs = PDFSyntax.parseRefArray(Array(obj.bytes[kids]),
                                                   limit: maxPageTreeNodes + 1)
                guard stack.count + refs.count <= maxPageTreeNodes else {
                    throw PDFWriterError.malformedPDF
                }
                // Push in reverse so the stack yields the kids in document order.
                for ref in refs.reversed() {
                    stack.append((ref.num, node.depth + 1))
                }
            } else if type == "Pages" {
                // /Pages with no /Kids — nothing to add
            } else {
                pages.append(node.num)   // untyped leaf
            }
        }
        guard !pages.isEmpty else { throw PDFWriterError.malformedPDF }
        return pages
    }

    /// The scan window for `lastStartxref`. The spec puts `startxref` in the last few dozen
    /// bytes; 64 KiB tolerates trailing junk from sloppy writers while keeping a hostile
    /// 2 GiB file from turning the backward scan into a whole-file walk.
    static let maxStartxrefScanBytes = 65_536

    /// The offset written by the file's final `startxref` (the previous xref, for `/Prev`).
    static func lastStartxref<C: RandomAccessCollection>(_ b: C) throws -> Int
    where C.Element == UInt8, C.Index == Int {
        let kw = Array("startxref".utf8)
        let floor = Swift.max(b.startIndex, b.endIndex - maxStartxrefScanBytes)
        var i = b.endIndex - kw.count
        while i >= floor {
            if b[i] == 0x73, PDFSyntax.isKeyword(b, at: i, kw) {
                guard let tok = PDFSyntax.readToken(b, from: i + kw.count),
                      let v = PDFSyntax.parseInt(tok.bytes) else { throw PDFWriterError.malformedPDF }
                return v
            }
            i -= 1
        }
        throw PDFWriterError.malformedPDF
    }

    /// A classic xref section covering the appended/superseded objects, split into contiguous
    /// subsections (non-contiguous object numbers need multiple `first count` headers).
    private static func xrefSection(offsets: [Int: (offset: Int, gen: Int)]) -> String {
        let nums = offsets.keys.sorted()
        var s = "xref\n"
        var i = 0
        while i < nums.count {
            var j = i
            while j + 1 < nums.count, nums[j + 1] == nums[j] + 1 { j += 1 }
            let first = nums[i], count = j - i + 1
            s += "\(first) \(count)\n"
            for k in i...j {
                let e = offsets[nums[k]]!
                s += String(format: "%010ld %05ld n\r\n", e.offset, e.gen)
            }
            i = j + 1
        }
        return s
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Encode an ASCII/Latin-1 PDF fragment to bytes losslessly (1 byte per scalar).
func latin1(_ s: String) -> [UInt8] { Array(s.data(using: .isoLatin1) ?? Data(s.utf8)) }
