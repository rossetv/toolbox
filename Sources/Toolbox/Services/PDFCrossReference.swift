// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Where a PDF says its objects are, for a caller that must not take one object for another.
///
/// Where any part of the cross-reference is not as the format has it, there is no answer: macOS then
/// drops all of it and searches the file, and may find another object.
struct PDFCrossReference {
    /// The entries of the newest trailer, by where their values are.
    let trailer: [String: Range<Int>]
    /// What the newest section that knows the object looked for says of it.
    private let place: Place?

    private enum Place {
        case at(Int, generation: Int)
        /// Free, or packed in an object stream.
        case elsewhere
    }

    /// Bounds on a hostile file. The streams of all its sections share the second, as they can overlap.
    private static let maxSections = 1024
    private static let maxStreamBytes = 64 << 20
    private static let maxDictionaryBytes = 16_384
    /// Readers look no further than this for the header.
    private static let maxBytesBeforeHeader = 1024

    /// Reads all of it, and on the way looks for the object that `name` points to in the trailer.
    ///
    /// Offsets count from the start of the file, or from `%PDF` where bytes stand before it. Nil when
    /// both counts make sense.
    init?(_ bytes: UnsafeRawBufferPointer, lookingFor name: String) {
        guard let start = Self.lastStartxref(bytes) else { return nil }
        let header = Array("%PDF-".utf8)
        let skipped = (0..<min(bytes.count, Self.maxBytesBeforeHeader))
            .first { PDFSyntax.matches(bytes, at: $0, header) } ?? 0
        let readings = (skipped == 0 ? [0] : [0, skipped]).compactMap {
            Self(bytes, from: $0, start: start, lookingFor: name)
        }
        guard readings.count == 1 else { return nil }
        self = readings[0]
    }

    /// Reads it with every offset, `start` included, counted from `base`.
    private init?(_ file: UnsafeRawBufferPointer, from base: Int, start: Int, lookingFor name: String) {
        let bytes = UnsafeRawBufferPointer(rebasing: file[base...])
        var budget = Self.maxStreamBytes
        guard let newest = Self.section(at: start, lookingFor: 0, budget: &budget, bytes)?.dictionary else { return nil }
        trailer = newest.mapValues { $0.lowerBound + base..<$0.upperBound + base }
        let number = newest[name].flatMap { PDFSyntax.parseRef(Array(bytes[$0])) }?.num ?? 0
        var place: Place?
        budget = Self.maxStreamBytes
        var seen: Set<Int> = []
        var next: Int? = start
        while let offset = next {
            guard seen.count < Self.maxSections, seen.insert(offset).inserted,
                  let section = Self.section(at: offset, lookingFor: number, budget: &budget, bytes) else { return nil }
            place = place ?? section.place
            // A table for older readers, with a stream beside it that says more.
            if let range = section.dictionary["XRefStm"] {
                guard let stream = PDFSyntax.parseInt(Array(bytes[range])), seen.insert(stream).inserted,
                      let more = Self.section(at: stream, lookingFor: number, budget: &budget, bytes) else { return nil }
                place = place ?? more.place
            }
            next = nil
            if let range = section.dictionary["Prev"] {
                guard let previous = PDFSyntax.parseInt(Array(bytes[range])) else { return nil }
                next = previous
            }
        }
        if case .at(let offset, let generation)? = place { place = .at(offset + base, generation: generation) }
        self.place = place
    }

    /// The number under the last `startxref` in the file, or nil unless the two stand on their own
    /// lines: readers differ on what else counts.
    private static func lastStartxref(_ bytes: UnsafeRawBufferPointer) -> Int? {
        let keyword = Array("startxref".utf8)
        guard var at = bytes.indices.reversed().first(where: { PDFSyntax.matches(bytes, at: $0, keyword) }),
              at == 0 || isEndOfLine(bytes[at - 1]) else { return nil }
        at += keyword.count
        func skip(_ matching: (UInt8) -> Bool) -> Int {
            let start = at
            while at < bytes.count, matching(bytes[at]) { at += 1 }
            return at - start
        }
        func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
        _ = skip(isBlank)
        guard skip(isEndOfLine) > 0 else { return nil }
        let first = at
        _ = skip(PDFSyntax.isDigit)
        let digits = Array(bytes[first..<at])
        _ = skip(isBlank)
        guard at == bytes.count || isEndOfLine(bytes[at]) else { return nil }
        return PDFSyntax.parseInt(digits)
    }

    private static func isEndOfLine(_ byte: UInt8) -> Bool { byte == 0x0A || byte == 0x0D }

    /// Where the header of the object looked for starts, or nil when the file does not say.
    func offset(generation: Int) -> Int? {
        guard case .at(let offset, generation: generation)? = place else { return nil }
        return offset
    }

    /// The entries of the dictionary at `start`, by where their values are, or nil when it cannot be
    /// read, or has a key twice: readers differ on which of the two counts.
    static func entries(at start: Int, _ bytes: UnsafeRawBufferPointer) -> (values: [String: Range<Int>], end: Int)? {
        guard bytes.indices.contains(start) else { return nil }
        let window = UnsafeRawBufferPointer(rebasing: bytes[start..<min(start + maxDictionaryBytes, bytes.count)])
        guard PDFSyntax.matches(window, at: 0, [0x3C, 0x3C]) else { return nil }
        var values: [String: Range<Int>] = [:]
        var at = 2
        while true {
            at = PDFSyntax.skipSpace(window, from: at)
            if PDFSyntax.matches(window, at: at, [0x3E, 0x3E]) { return (values, start + at + 2) }
            guard at < window.count, window[at] == 0x2F else { return nil }
            let key = window[(at + 1)...].prefix(while: PDFSyntax.isRegular)
            let value = PDFSyntax.skipSpace(window, from: key.endIndex)
            let end = PDFSyntax.endOfValue(window, from: value)
            guard end > value, values.updateValue(start + value..<start + end, forKey: String(
                decoding: PDFSyntax.decodeName(Array(key)), as: UTF8.self)) == nil else { return nil }
            at = end
        }
    }

    // MARK: - Sections

    private typealias Section = (dictionary: [String: Range<Int>], place: Place?)

    private static func section(at offset: Int, lookingFor number: Int, budget: inout Int,
                                _ bytes: UnsafeRawBufferPointer) -> Section? {
        guard bytes.indices.contains(offset) else { return nil }
        var cursor = Cursor(bytes: bytes, at: offset)
        return PDFSyntax.isKeyword(bytes, at: offset, Array("xref".utf8))
            ? table(at: &cursor, lookingFor: number)
            : stream(at: &cursor, lookingFor: number, budget: &budget)
    }

    private static func table(at cursor: inout Cursor, lookingFor number: Int) -> Section? {
        let bytes = cursor.bytes
        guard cursor.take("xref") else { return nil }
        var place: Place?
        while !cursor.take("trailer") {
            guard let first = cursor.integer(), let count = cursor.integer() else { return nil }
            cursor.skipWhiteSpace()
            // Twenty bytes a row, or nineteen from writers that end the line with one.
            guard let width = [20, 19].first(where: { hasRows(count, of: $0, at: cursor.at, bytes) }) else { return nil }
            if number > 0, (first..<(first + count)).contains(number) {
                let start = cursor.at + width * (number - first)
                guard place == nil, let offset = PDFSyntax.parseInt(Array(bytes[start..<(start + 10)])),
                      let generation = PDFSyntax.parseInt(Array(bytes[(start + 11)..<(start + 16)])) else { return nil }
                place = bytes[start + 17] == 0x6E ? .at(offset, generation: generation) : .elsewhere
            }
            cursor.at += width * count
        }
        cursor.skipWhiteSpace()
        return entries(at: cursor.at, bytes).map { ($0.values, place) }
    }

    /// Whether `count` rows of `width` bytes stand at `at`: ten digits, five digits and a letter, and
    /// the end of the line.
    private static func hasRows(_ count: Int, of width: Int, at: Int, _ bytes: UnsafeRawBufferPointer) -> Bool {
        guard count <= (bytes.count - at) / width else { return false }
        return stride(from: at, to: at + width * count, by: width).allSatisfy { start in
            bytes[start..<(start + 10)].allSatisfy(PDFSyntax.isDigit) && bytes[start + 10] == 0x20
                && bytes[(start + 11)..<(start + 16)].allSatisfy(PDFSyntax.isDigit) && bytes[start + 16] == 0x20
                && (bytes[start + 17] == 0x6E || bytes[start + 17] == 0x66)
                && bytes[(start + 18)..<(start + width)].allSatisfy(PDFSyntax.isWhitespace)
                && (width == 20 || isEndOfLine(bytes[start + 18]))
        }
    }

    private static func stream(at cursor: inout Cursor, lookingFor number: Int, budget: inout Int) -> Section? {
        let bytes = cursor.bytes
        guard cursor.integer() != nil, cursor.integer() != nil, cursor.take("obj") else { return nil }
        cursor.skipWhiteSpace()
        guard let (values, end) = entries(at: cursor.at, bytes) else { return nil }
        func text(_ key: String) -> String? { values[key].map { String(decoding: bytes[$0], as: UTF8.self) } }
        func integers(_ key: String) -> [Int]? {
            guard let array = text(key), array.hasPrefix("["), array.hasSuffix("]") else { return nil }
            let parts = array.dropFirst().dropLast().split(whereSeparator: \.isWhitespace)
            let numbers = parts.compactMap { PDFSyntax.parseInt(Array($0.utf8)) }
            return numbers.count == parts.count ? numbers : nil
        }
        guard text("Type") == "/XRef", let size = text("Size").flatMap({ PDFSyntax.parseInt(Array($0.utf8)) }),
              let length = text("Length").flatMap({ PDFSyntax.parseInt(Array($0.utf8)) }),
              let widths = integers("W"), widths.count == 3, widths.allSatisfy({ $0 <= 8 }),
              let ranges = values["Index"] == nil ? [0, size] : integers("Index"), ranges.count % 2 == 0 else { return nil }
        cursor.at = end
        guard cursor.take("stream") else { return nil }
        if PDFSyntax.matches(bytes, at: cursor.at, [0x0D]) { cursor.at += 1 }
        guard PDFSyntax.matches(bytes, at: cursor.at, [0x0A]), length < bytes.count - cursor.at else { return nil }
        let body = bytes[(cursor.at + 1)..<(cursor.at + 1 + length)]

        let width = widths.reduce(0, +)
        guard body.count < budget else { return nil }
        let data: [UInt8]
        switch text("Filter") {
        case nil: data = Array(body)
        case "/FlateDecode", "[/FlateDecode]", "[ /FlateDecode ]": data = PDFFlate.inflate(body, limit: budget) ?? []
        default: return nil
        }
        budget -= max(body.count, data.count)
        guard let rows = rows(of: data, width: width, parameters: values["DecodeParms"], bytes) else { return nil }

        var place: Place?
        var row = 0
        for pair in stride(from: 0, to: ranges.count, by: 2) {
            let (first, count) = (ranges[pair], ranges[pair + 1])
            guard count <= rows.count / width - row else { return nil }
            if number > 0, (first..<(first + count)).contains(number) {
                guard place == nil else { return nil }
                var fields: [UInt64] = []
                var at = (row + number - first) * width
                for width in widths {
                    fields.append(rows[at..<(at + width)].reduce(0) { $0 << 8 | UInt64($1) })
                    at += width
                }
                // A file that leaves out the kind means an object in use.
                if widths[0] == 0 || fields[0] == 1 {
                    guard fields[1...].allSatisfy({ $0 <= PDFSyntax.maxPlausibleInteger }) else { return nil }
                    place = .at(Int(fields[1]), generation: Int(fields[2]))
                } else {
                    place = .elsewhere
                }
            }
            row += count
        }
        return (values, place)
    }

    /// The rows of a stream, `width` bytes each, once the PNG predictor most writers use is undone.
    private static func rows(of data: [UInt8], width: Int, parameters: Range<Int>?,
                             _ bytes: UnsafeRawBufferPointer) -> [UInt8]? {
        guard width > 0, !data.isEmpty else { return nil }
        guard var parameters else { return data }
        // One filter may have its parameters in an array too.
        if bytes[parameters.lowerBound] == 0x5B {
            let start = PDFSyntax.skipSpace(bytes, from: parameters.lowerBound + 1)
            guard let (_, end) = entries(at: start, bytes),
                  PDFSyntax.skipSpace(bytes, from: end) == parameters.upperBound - 1 else { return nil }
            parameters = start..<end
        }
        guard let (values, _) = entries(at: parameters.lowerBound, bytes) else { return nil }
        func integer(_ key: String, default value: Int) -> Int? {
            values[key].map { PDFSyntax.parseInt(Array(bytes[$0])) } ?? value
        }
        let predictor = integer("Predictor", default: 1)
        if predictor == 1 { return data }
        guard let predictor, (10...15).contains(predictor), integer("Columns", default: 1) == width,
              integer("Colors", default: 1) == 1, integer("BitsPerComponent", default: 8) == 8,
              data.count % (width + 1) == 0 else { return nil }
        var rows: [UInt8] = []
        rows.reserveCapacity(data.count)
        var above = [UInt8](repeating: 0, count: width)
        for start in stride(from: 0, to: data.count, by: width + 1) {
            let filter = data[start]
            guard filter <= 4 else { return nil }
            var left = 0, corner = 0
            for column in 0..<width {
                let up = Int(above[column])
                let guess: Int
                switch filter {
                case 1: guess = left
                case 2: guess = up
                case 3: guess = (left + up) / 2
                case 4: guess = paeth(left, up, corner)
                default: guess = 0
                }
                above[column] = data[start + 1 + column] &+ UInt8(guess)
                left = Int(above[column])
                corner = up
            }
            rows += above
        }
        return rows
    }

    /// The neighbour nearest to `left + up - corner` (PNG filter 4).
    private static func paeth(_ left: Int, _ up: Int, _ corner: Int) -> Int {
        let toLeft = abs(up - corner), toUp = abs(left - corner), toCorner = abs(left + up - 2 * corner)
        if toLeft <= toUp, toLeft <= toCorner { return left }
        return toUp <= toCorner ? up : corner
    }

    /// Reads tokens that only white space parts, as nothing else may stand between them here.
    private struct Cursor {
        let bytes: UnsafeRawBufferPointer
        var at: Int

        mutating func skipWhiteSpace() {
            while at < bytes.count, PDFSyntax.isWhitespace(bytes[at]) { at += 1 }
        }

        mutating func integer() -> Int? {
            skipWhiteSpace()
            let digits = bytes[at...].prefix(while: PDFSyntax.isDigit)
            at = digits.endIndex
            return at < bytes.count && PDFSyntax.isWhitespace(bytes[at]) ? PDFSyntax.parseInt(Array(digits)) : nil
        }

        mutating func take(_ word: String) -> Bool {
            skipWhiteSpace()
            guard PDFSyntax.isKeyword(bytes, at: at, Array(word.utf8)) else { return false }
            at += word.utf8.count
            return true
        }
    }
}
