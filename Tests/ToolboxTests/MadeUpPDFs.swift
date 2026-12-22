// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
@testable import Toolbox

/// A PDF written revision by revision, each with its cross-reference section: a table, or with
/// `asStream` the stream of that object number.
struct RevisedPDF {
    private(set) var data = Data("%PDF-1.7\n".utf8)
    private var previous: Int?

    init() {}

    /// Goes on from a whole file, to change it further.
    init(continuing data: Data) throws {
        self.data = data
        previous = try PDFWriter.lastStartxref([UInt8](data))
    }

    /// - Parameters:
    ///   - trailer: more entries for the trailer.
    ///   - hybrid: numbers a stream that the table's trailer also points to.
    ///   - unclosed: objects written without their `endobj`.
    ///   - unlisted: written after the objects, and named nowhere.
    ///   - packed: objects put into the object stream of number `pack`, which states `filter` and is
    ///     compressed if that is anything. Only with `asStream` or `hybrid`.
    ///   - size: what the trailer says instead of the right `/Size`.
    mutating func add(_ objects: [(Int, String)], root: Int, trailer more: String = "",
                      asStream number: Int? = nil, hybrid: Int? = nil, unclosed: Set<Int> = [],
                      unlisted: String = "", packed: [(Int, String)] = [], pack: Int = 0,
                      filter: String = "/Filter /FlateDecode", size stated: Int? = nil) throws {
        var offsets: [(Int, Int)] = []
        for (num, body) in objects {
            offsets.append((num, data.count))
            data.append(Data("\(num) 0 obj\n\(body)\n\(unclosed.contains(num) ? "" : "endobj\n")".utf8))
        }
        if !packed.isEmpty {
            var header = "", bodies = ""
            for (num, body) in packed {
                header += "\(num) \(bodies.utf8.count) "
                bodies += body + " "
            }
            let plain = Data((header + bodies).utf8)
            let stored = filter.isEmpty ? plain : try Fixtures.zlibCompress(plain)
            offsets.append((pack, data.count))
            data.append(Data(("\(pack) 0 obj\n<< /Type /ObjStm /N \(packed.count) /First \(header.utf8.count) "
                              + "/Length \(stored.count) \(filter) >>\nstream\n").utf8))
            data.append(stored)
            data.append(Data("\nendstream\nendobj\n".utf8))
        }
        data.append(Data(unlisted.utf8))
        let size = (objects.map(\.0) + packed.map(\.0) + [number ?? 0, hybrid ?? 0, pack]).max()! + 1
        var trailer = "/Size \(stated ?? size) /Root \(root) 0 R \(more)" + (previous.map { " /Prev \($0)" } ?? "")
        if let hybrid {
            let at = data.count
            appendStream(hybrid, [(hybrid, at)], packed: packed.map(\.0), pack: pack, trailer: trailer)
            offsets.append((hybrid, at))
            trailer += " /XRefStm \(at)"
        }
        let start = data.count
        if let number {
            appendStream(number, offsets + [(number, start)], packed: packed.map(\.0), pack: pack, trailer: trailer)
        } else {
            data.append(Data((Self.table(offsets) + "trailer\n<< \(trailer) >>\n").utf8))
        }
        data.append(Data("startxref\n\(start)\n%%EOF\n".utf8))
        previous = start
    }

    /// Small gaps between the numbers are filled, as readers are slow with a great many sections.
    static func table(_ offsets: [(Int, Int)]) -> String {
        let free = "0000000000 65535 f \n"
        var table = "xref\n0 1\n\(free)"
        var rows = "", first = 0, count = 0
        for (num, offset) in offsets.sorted(by: { $0.0 < $1.0 }) {
            if count == 0 || num > first + count + 5 {
                if count > 0 { table += "\(first) \(count)\n\(rows)" }
                (rows, first, count) = ("", num, 0)
            }
            while first + count < num {
                rows += free
                count += 1
            }
            let digits = String(offset)
            rows += String(repeating: "0", count: 10 - digits.count) + digits + " 00000 n \n"
            count += 1
        }
        return table + (count > 0 ? "\(first) \(count)\n\(rows)" : "")
    }

    private mutating func appendStream(_ number: Int, _ offsets: [(Int, Int)], packed: [Int] = [],
                                       pack: Int = 0, trailer: String) {
        var rows = Data()
        func row(_ type: UInt8, _ field: Int, _ last: Int) {
            rows.append(type)
            withUnsafeBytes(of: UInt32(field).bigEndian) { rows.append(contentsOf: $0) }
            rows.append(contentsOf: [UInt8(last >> 8), UInt8(last & 0xFF)])
        }
        for (_, offset) in offsets { row(1, offset, 0) }
        for place in packed.indices { row(2, pack, place) }
        let index = (offsets.map(\.0) + packed).map { "\($0) 1" }.joined(separator: " ")
        data.append(Data(("\(number) 0 obj\n<< /Type /XRef \(trailer) /W [1 4 2] /Index [\(index)] "
                          + "/Length \(rows.count) >>\nstream\n").utf8))
        data.append(rows)
        data.append(Data("\nendstream\nendobj\n".utf8))
    }
}

/// Made-up files of every kind that adding text to has gone wrong with, or could.
enum MadeUpPDFs {

    struct Kind {
        let name: String
        let data: Data
        /// The pages that are given text.
        var pages = [1]
        var pageCount = 7
    }

    static let trailer = "/Info 3 0 R /ID [<6d616465> <7570>]"
    static let wrongStart = Data("startxref\n7\n%%EOF\n".utf8)

    static func page(_ index: Int) -> Int { 10 + index * 10 }

    /// A document with a scan, a form field and a note on every page, an attached file, an outline
    /// and a title. `replacing` puts other bodies in the place of its objects.
    static func document(pages count: Int = 7, replacing: [Int: String] = [:]) -> [(Int, String)] {
        func stream(_ body: String, _ keys: String = "") -> String {
            "<< /Length \(body.utf8.count) \(keys) >>\nstream\n\(body)\nendstream"
        }
        let pages = (0..<count).map(page)
        let fields = pages.map { "\($0 + 3) 0 R" }.joined(separator: " ")
        var objects = [
            (1, "<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R /AcroForm << /Fields [\(fields)] >> "
                + "/Names << /EmbeddedFiles << /Names [(a.txt) 4 0 R] >> >> >>"),
            (2, "<< /Type /Pages /Count \(count) /Kids [\(pages.map { "\($0) 0 R" }.joined(separator: " "))] >>"),
            (3, "<< /Title (The minutes) /Author (A clerk) >>"),
            (4, "<< /Type /Filespec /F (a.txt) /EF << /F 5 0 R >> >>"),
            (5, stream("kept", "/Type /EmbeddedFile")),
            (6, "<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >>"),
            (7, "<< /Title (Start) /Parent 6 0 R /Dest [10 0 R /Fit] >>"),
        ]
        for (index, num) in pages.enumerated() {
            let shade = String(UnicodeScalar(UInt8(0x30 + index % 40)))
            objects += [
                (num, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 \(300 + index % 50)] /Contents \(num + 1) 0 R "
                    + "/Resources << /XObject << /Im \(num + 2) 0 R >> >> /Annots [\(num + 3) 0 R \(num + 4) 0 R] >>"),
                (num + 1, stream("q 200 0 0 100 50 \(20 + index % 50) cm /Im Do Q")),
                (num + 2, stream(String(repeating: shade + "~", count: 32),
                                 "/Type /XObject /Subtype /Image /Width 8 /Height 8 "
                                     + "/ColorSpace /DeviceGray /BitsPerComponent 8")),
                (num + 3, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (field\(index)) /V (value \(index)) "
                    + "/DA (/Helv 12 Tf 0 g) /Rect [20 200 200 220] /P \(num) 0 R >>"),
                (num + 4, "<< /Type /Annot /Subtype /Text /Contents (note \(index)) /Rect [220 200 240 220] >>"),
            ]
        }
        return objects.map { ($0.0, replacing[$0.0] ?? $0.1) }
    }

    static func write(_ objects: [(Int, String)] = document(), trailer: String = trailer, asStream: Int? = nil,
                      hybrid: Int? = nil, unclosed: Set<Int> = [], unlisted: String = "") throws -> RevisedPDF {
        var pdf = RevisedPDF()
        try pdf.add(objects, root: 1, trailer: trailer, asStream: asStream, hybrid: hybrid,
                    unclosed: unclosed, unlisted: unlisted)
        return pdf
    }

    /// `document()` with its form fields in an object stream, and with `updated` a newer value for the
    /// one on page 1 in another.
    static func fieldsPacked(filter: String, updated: Bool = false, hybrid: Bool = false) throws -> Data {
        let fields = Set((0..<7).map { page($0) + 3 })
        var pdf = RevisedPDF()
        try pdf.add(document().filter { !fields.contains($0.0) }, root: 1, trailer: trailer,
                    asStream: hybrid ? nil : 91, hybrid: hybrid ? 91 : nil, packed: document().filter { fields.contains($0.0) }, pack: 90, filter: filter)
        if updated {
            try pdf.add([], root: 1, trailer: trailer, asStream: 93, packed: [(23, newerField)], pack: 92, filter: filter)
        }
        return pdf.data
    }

    /// `document()`, and an update that ends before its table.
    private static func cutOff() throws -> Data {
        try write().data + Data("23 0 obj\n\(newerField)\nendobj\n21 0 obj\n<< /Length 9".utf8)
    }

    /// A field out of our reach in an object stream, under a number that `/Size` says is free.
    static func fieldBeyondTheSize() throws -> Data {
        let objects = document(replacing: [
            1: document()[0].1.replacingOccurrences(of: "23 0 R", with: "93 0 R"),
            20: document().first { $0.0 == 20 }!.1.replacingOccurrences(of: "23 0 R", with: "93 0 R")])
        var pdf = RevisedPDF()
        try pdf.add(objects.filter { $0.0 != 23 }, root: 1, trailer: trailer, asStream: 91,
                    packed: [(93, newerField)], pack: 90, filter: "", size: 92)
        return pdf.data
    }

    /// `document()`, then an update that gives the field on page 1 another value.
    static func updated(between: String = "", trailer second: String = trailer) throws -> RevisedPDF {
        var pdf = try write()
        if !between.isEmpty {
            pdf = try RevisedPDF(continuing: pdf.data + Data(between.utf8))
        }
        try pdf.add([(23, newerField)], root: 1, trailer: second)
        return pdf
    }

    static let newerField = "<< /Type /Annot /Subtype /Widget /FT /Tx /T (field1) /V (a newer value) "
        + "/DA (/Helv 12 Tf 0 g) /Rect [20 200 200 220] /P 20 0 R >>"

    static func pageBody(_ index: Int, resources: String, contents: String? = nil) -> String {
        let num = page(index)
        return "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] \(contents ?? "/Contents \(num + 1) 0 R") "
            + "\(resources) /Annots [\(num + 3) 0 R \(num + 4) 0 R] >>"
    }

    /// Kids of the page tree, with more entries for the tree's root.
    static func pageTree(_ more: String) -> String {
        "<< /Type /Pages /Count 7 /Kids [\((0..<7).map { "\(page($0)) 0 R" }.joined(separator: " "))] \(more) >>"
    }

    /// Whole files. Each gets its text.
    static func sound() throws -> [Kind] {
        let images = "/XObject << /Im 12 0 R >>"
        let font = "/Font << /F1 80 0 R >>"
        let courier = (80, "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>")
        func bare(_ resources: String) -> [Int: String] {
            Dictionary(uniqueKeysWithValues: (0..<7).map { (page($0), pageBody($0, resources: resources)) })
        }
        func contents(_ value: String) -> [Int: String] {
            [20: pageBody(1, resources: "/Resources << /XObject << /Im 22 0 R >> >>", contents: value)]
        }
        let shared = bare("/Resources 81 0 R")
        var packedUpdate = try write()
        try packedUpdate.add([], root: 1, trailer: trailer, asStream: 91, packed: [(23, newerField)], pack: 90)
        var streamUpdate = try write(asStream: 90)
        try streamUpdate.add([], root: 1, trailer: trailer, asStream: 92, packed: [(23, newerField)], pack: 91)
        let inPlace = trailer.replacingOccurrences(of: "3 0 R", with: "<< /Title (The minutes) /Author (A clerk) >>")
        var edited = try write()
        let scan = document().first { $0.0 == 21 }!.1
        try edited.add([(21, scan.replacingOccurrences(of: "100 50", with: "120 40"))], root: 1, trailer: trailer)
        let strange = "BT /PDFTBox 40 Tf 60 100 Td (Seen) Tj ET"
        return [
            Kind(name: "a table", data: try write().data, pages: [0, 1, 6]),
            Kind(name: "a cross-reference stream", data: try write(asStream: 90).data),
            Kind(name: "a table and a cross-reference stream", data: try write(hybrid: 90).data),
            Kind(name: "fields in an object stream", data: try fieldsPacked(filter: "/Filter /FlateDecode")),
            Kind(name: "an update", data: try updated().data),
            Kind(name: "a stray bracket before an update of a field", data: try updated(between: "(\n").data),
            Kind(name: "a table updated with an object stream", data: packedUpdate.data),
            Kind(name: "a stream updated with an object stream", data: streamUpdate.data),
            Kind(name: "resources shared by reference",
                 data: try write(document(replacing: shared) + [courier, (81, "<< \(images) \(font) >>")]).data),
            Kind(name: "a font dictionary shared with the form",
                 data: try write(document(replacing: shared.merging(
                    [1: "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [13 0 R] /DR << /Font 82 0 R >> >> >>"],
                    uniquingKeysWith: { $1 })) + [courier, (81, "<< \(images) /Font 82 0 R >>"),
                                                  (82, "<< /F1 80 0 R >>")]).data),
            Kind(name: "resources shared with the form, with no font yet",
                 data: try write(document(replacing: shared.merging(
                    [1: "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [13 0 R] /DR 81 0 R >> >>"],
                    uniquingKeysWith: { $1 })) + [(81, "<< \(images) >>")]).data),
            Kind(name: "inherited resources written in place",
                 data: try write(document(replacing: bare("").merging(
                    [2: pageTree("/Resources << \(images) \(font) >>")], uniquingKeysWith: { $1 })) + [courier]).data,
                 pages: [1, 2]),
            Kind(name: "inherited resources by reference",
                 data: try write(document(replacing: bare("").merging(
                    [2: pageTree("/Resources 81 0 R")], uniquingKeysWith: { $1 }))
                    + [courier, (81, "<< \(images) \(font) >>")]).data, pages: [1, 2]),
            Kind(name: "a title written in the trailer", data: try write(trailer: inPlace).data),
            Kind(name: "an object stream that is not compressed", data: try fieldsPacked(filter: "")),
            Kind(name: "an object stream with a list of filters", data: try fieldsPacked(filter: "/Filter [/FlateDecode]")),
            Kind(name: "two object streams that are not compressed", data: try fieldsPacked(filter: "", updated: true)),
            Kind(name: "two object streams with a list of filters",
                 data: try fieldsPacked(filter: "/Filter [/FlateDecode]", updated: true)),
            Kind(name: "a table, and fields in an object stream",
                 data: try fieldsPacked(filter: "/Filter /FlateDecode", hybrid: true)),
            Kind(name: "a file attached to a note", data: try write(document(replacing: [
                24: "<< /Type /Annot /Subtype /FileAttachment /Contents (note 1) /FS 4 0 R /Rect [220 200 240 220] >>"])).data),
            Kind(name: "contents edited at the same length", data: edited.data),
            Kind(name: "another page that uses a font of our name, which is nowhere",
                 data: try write(document(replacing: shared.merging(
                    [41: "<< /Length \(strange.utf8.count) >>\nstream\n\(strange)\nendstream"], uniquingKeysWith: { $1 }))
                    + [(81, "<< \(images) >>")]).data),
            Kind(name: "no resources anywhere", data: try write(document(replacing: bare(""))).data),
            Kind(name: "contents in an array", data: try write(document(replacing: contents("/Contents [21 0 R 11 0 R]"))).data),
            Kind(name: "no contents", data: try write(document(replacing: contents(""))).data),
            Kind(name: "a page with no type", data: try write(document(replacing: [
                20: pageBody(1, resources: "/Resources << >>").replacingOccurrences(of: "/Type /Page ", with: "")])).data),
        ]
    }

    /// Damaged files that macOS repairs, and that can still be given text whole.
    static func repairable() throws -> [Kind] {
        let table = try write().data
        let noTable = document().reduce(into: Data("%PDF-1.7\n".utf8)) { data, object in
            data.append(Data("\(object.0) 0 obj\n\(object.1)\nendobj\n".utf8))
        } + Data("trailer\n<< /Size 75 /Root 1 0 R \(trailer) >>\nstartxref\n0\n%%EOF\n".utf8)
        let untyped = document()[0].1.replacingOccurrences(of: "/Type /Catalog ", with: "")
        var shifted = table
        shifted.insert(contentsOf: Data("% edited by hand\n".utf8), at: 9)
        let start = try PDFWriter.lastStartxref([UInt8](table))
        let rootless = table + Data(("xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 75 \(trailer) /Prev \(start) >>\n"
                                     + "startxref\n\(table.count)\n%%EOF\n").utf8)
        let looping = String(decoding: table, as: UTF8.self)
            .replacingOccurrences(of: "\ntrailer\n<< ", with: "\ntrailer\n<< /Prev \(start) ")
        let untitled = trailer.replacingOccurrences(of: "/Info 3 0 R ", with: "")
        let bare = table + Data(("xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 75 \(untitled) /Prev \(start) >>\n"
                                 + "startxref\n\(table.count)\n%%EOF\n").utf8)
        let cut = try cutOff()
        func junk(_ kilobytes: Int) -> Data { Data(repeating: 0x6A, count: kilobytes * 1000) + Data("\n".utf8) }
        func pointing(_ offset: Int) -> Data {
            table + Data("startxref\n\(start + offset)\n%%EOF\n".utf8)
        }
        let oddWord = String(decoding: table, as: UTF8.self).replacingOccurrences(of: "xref\n0 1\n", with: "xref\n0 1 odd\n")
        return [
            Kind(name: "a newest trailer without a root or a title", data: bare),
            Kind(name: "a newest trailer without a root or a title, and a wrong startxref", data: bare + wrongStart),
            Kind(name: "a newest trailer without a title, and a wrong startxref",
                 data: try updated(trailer: untitled).data + wrongStart),
            Kind(name: "an update cut off", data: cut),
            Kind(name: "an update cut off, and 3 KB of junk", data: cut + junk(3)),
            Kind(name: "an update cut off, and 30 KB of junk", data: cut + junk(30)),
            Kind(name: "an object stream that is not compressed, and 30 KB of junk",
                 data: try fieldsPacked(filter: "") + junk(30)),
            Kind(name: "an object stream with a list of filters, and 30 KB of junk",
                 data: try fieldsPacked(filter: "/Filter [/FlateDecode]") + junk(30)),
            Kind(name: "bytes before the header, and a wrong startxref",
                 data: Data("HTTP/1.1 200 OK\n\n".utf8) + table + wrongStart),
            Kind(name: "an odd word in the table", data: Data(oddWord.utf8)),
            Kind(name: "a startxref 2 bytes short", data: pointing(-2)),
            Kind(name: "a startxref 3 bytes short", data: pointing(-3)),
            Kind(name: "a startxref 2 bytes far", data: pointing(2)),
            Kind(name: "a startxref 3 bytes far", data: pointing(3)),
            Kind(name: "a trailer in a comment, and a wrong startxref",
                 data: try updated().data + Data("% trailer << /Root 1 0 R >>\n".utf8) + wrongStart),
            Kind(name: "bytes before the header", data: Data("HTTP/1.1 200 OK\n\n".utf8) + table),
            Kind(name: "rubbish after the end", data: table + Data("<html>Thank you</html>\n".utf8)),
            Kind(name: "a wrong startxref", data: table + wrongStart, pages: [0, 1, 6]),
            Kind(name: "a wrong startxref, updated", data: try updated().data + wrongStart),
            Kind(name: "a line added by hand", data: shifted),
            Kind(name: "a table and a stream, and a wrong startxref", data: try write(hybrid: 90).data + wrongStart),
            Kind(name: "a scan without endobj", data: try write(unclosed: [22]).data + wrongStart),
            Kind(name: "a field without endobj", data: try write(unclosed: [23]).data + wrongStart),
            Kind(name: "a stray bracket between revisions", data: try updated(between: "(\n").data + wrongStart),
            Kind(name: "a trailer and no table", data: noTable),
            Kind(name: "a catalog without a type, and a wrong startxref",
                 data: try write(document(replacing: [1: untyped])).data + wrongStart),
            Kind(name: "a newest trailer without a root",
                 data: rootless),
            Kind(name: "a newest trailer without a root, and a wrong startxref", data: rootless + wrongStart),
            Kind(name: "a trailer that points back at itself", data: Data(looping.utf8)),
        ]
    }

    /// Files that adding text to would lose something of, or that the writer cannot read.
    static func refused() throws -> [Kind] {
        let far = Data(repeating: 0x6A, count: 70_000) + Data("\n".utf8)
        let stale = "20 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 301] >>\nendobj\n"
        let contentsArray = document(replacing: [
            20: pageBody(1, resources: "/Resources << >>", contents: "/Contents 80 0 R")]) + [(80, "[21 0 R]")]
        let table = try write().data
        let start = String(decoding: table, as: UTF8.self).components(separatedBy: "startxref")[0].utf8.count
        let cut = try cutOff()
        var hidden = try RevisedPDF(continuing: table + Data("(\n".utf8))
        try hidden.add([(20, pageBody(1, resources: "/Resources << >> /Rotate 90"))], root: 1, trailer: trailer)
        return [
            Kind(name: "an update cut off, and 70 KB of junk",
                 data: cut + far),
            Kind(name: "an update cut off, and a wrong startxref", data: cut + Data("\n".utf8) + wrongStart),
            Kind(name: "a stray bracket that hides a page's newer revision", data: hidden.data),
            Kind(name: "no startxref", data: table.prefix(start)),
            Kind(name: "a field under a number that the size says is free", data: try fieldBeyondTheSize()),
            Kind(name: "a last trailer that names a missing catalog",
                 data: table + Data("xref\n0 1\n0000000000 65535 f \ntrailer\n<< /Size 75 /Root 8 0 R >>\n".utf8) + wrongStart),
            Kind(name: "a later copy of a page that is not the page", data: try write(unlisted: stale).data),
            Kind(name: "an object stream that is not compressed, and junk", data: try fieldsPacked(filter: "") + far),
            Kind(name: "an object stream with a list of filters, and junk",
                 data: try fieldsPacked(filter: "/Filter [/FlateDecode]") + far),
            Kind(name: "contents by reference to an array", data: try write(contentsArray).data),
        ]
    }

    /// `data` with every object that is found in it listed anew, and no way back to what is not.
    static func listedAnew(_ data: Data) throws -> Data {
        let found = try PDFWriter.indexTopLevelObjects([UInt8](data))
        let start = data.count
        return data + Data((RevisedPDF.table(found.map { ($0.key, $0.value.headerStart) })
            + "trailer\n<< /Size 100 /Root 1 0 R \(trailer) >>\nstartxref\n\(start)\n%%EOF\n").utf8)
    }
}
