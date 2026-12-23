// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CommonCrypto
import CryptoKit
import Foundation
@testable import Toolbox

/// Made-up protected PDFs, written byte by byte: which locks the system writes changes with its
/// version, and it never writes AES-256.
enum LockedFixtures {
    static let password = "madeup-pass-1"
    static let ownerPassword = "madeup-owner-9"

    static let ciphers: [LockedPDF.Lock.Cipher] = [.rc4(bits: 40), .rc4(bits: 128), .aes(bits: 128), .aes(bits: 256)]

    /// Pages that say "Page 1", "Page 2" and so on. The first also shows a large grey image of noise when
    /// `hasImage`.
    ///
    /// - Parameter user: empty for a file that opens for anyone, with limits.
    /// - Parameter flags: the `/P` entry.
    /// - Parameter hasPackedForm: whether it has a form with one field, in an object stream, where only
    ///   the password reaches it. It takes a cross-reference stream.
    /// - Parameter preamble: written between the header and the first object.
    static func pdf(_ cipher: LockedPDF.Lock.Cipher = .rc4(bits: 128), user: String = password,
                    owner: String = ownerPassword, flags: Int32 = -4, pages: Int = 2, hasImage: Bool = false,
                    crossReferenceStream: Bool = false, hasPackedForm: Bool = false, rows: StreamRows = StreamRows(),
                    preamble: String = "") throws -> URL {
        let lock: FixtureLock
        switch cipher {
        case .rc4(let bits): lock = .legacy(bits: bits, usesAES: false, user: user, owner: owner, flags: flags)
        case .aes(bits: 128): lock = .legacy(bits: 128, usesAES: true, user: user, owner: owner, flags: flags)
        case .aes: lock = .aes256(user: user, owner: owner, flags: flags)
        }
        let kids = (0..<pages).map { "\(5 + 2 * $0) 0 R" }.joined(separator: " ")
        var objects: [Object] = [
            .plain("<< /Type /Catalog /Pages 2 0 R >>"),
            .plain("<< /Type /Pages /Kids [\(kids)] /Count \(pages) >>"),
            .plain("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
        ]
        let side = hasImage ? 600 : 1
        var noise: UInt32 = 1
        objects.append(.stream(Data((0..<side * side).map { _ -> UInt8 in
            noise = noise &* 1_664_525 &+ 1_013_904_223
            return 100 + UInt8(noise >> 27)
        }), entries: "/Type /XObject /Subtype /Image /Width \(side) /Height \(side) "
            + "/ColorSpace /DeviceGray /BitsPerComponent 8"))
        for page in 0..<pages {
            let image = hasImage && page == 0 ? "q 200 0 0 200 40 20 cm /I Do Q " : ""
            objects += [
                .plain("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents \(6 + 2 * page) 0 R "
                    + "/Resources << /Font << /F 3 0 R >> /XObject << /I 4 0 R >> >> >>"),
                .stream(Data("\(image)BT /F 24 Tf 40 300 Td (Page \(page + 1)) Tj ET".utf8), entries: ""),
            ]
        }
        if hasPackedForm {
            // The lock and the cross-reference stream come between the two.
            let number = objects.count + 4
            objects[0] = .plain("<< /Type /Catalog /Pages 2 0 R /AcroForm \(number) 0 R >>")
            let header = "\(number) 0 "
            objects.append(.stream(Data("\(header)<< /Fields [<< /FT /Tx /Rect [10 10 90 30] >>] >>".utf8),
                                   entries: "/Type /ObjStm /N 1 /First \(header.utf8.count)"))
        }
        return try file(objects, lock: lock, crossReferenceStream: crossReferenceStream,
                        packedIn: hasPackedForm ? objects.count : nil, rows: rows, preamble: preamble)
    }

    /// One empty page whose lock is described by `encryption`. No password opens it.
    static func shell(encryption: String, crossReferenceStream: Bool = false) throws -> URL {
        try file([
            .plain("<< /Type /Catalog /Pages 2 0 R >>"),
            .plain("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"),
            .plain("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] >>"),
        ], lock: FixtureLock(dictionary: encryption) { body, _ in body }, crossReferenceStream: crossReferenceStream)
    }

    /// How the rows of a cross-reference stream are written.
    struct StreamRows {
        /// The PNG filter of every row. Most writers take each row less the one above it.
        var filter: UInt8 = 2
        var widths = [1, 4, 0]
        var parametersInArray = false
        /// Written as the place of the lock, when not where it is.
        var lockOffset: UInt64?
    }

    /// `file` with an update that adds these objects, or puts them in the place of others. They are
    /// written as they are, so what is in their streams reads as noise.
    ///
    /// - Parameter number: of the stream that the update has in the place of a table.
    static func adding(_ objects: [(Int, String)], to file: URL, asStream number: Int? = nil) throws -> URL {
        let data = try Data(contentsOf: file)
        let text = String(decoding: data, as: Unicode.ASCII.self)
        func last(_ pattern: String) throws -> String {
            let regex = try NSRegularExpression(pattern: pattern)
            guard let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                  let range = Range(match.range, in: text) else { throw Fixtures.FixtureError.missingResource }
            return String(text[range])
        }
        let root = try last(#"/Root \d+"#).dropFirst("/Root ".count)
        let lock = try last(#"/Encrypt \d+ 0 R"#) + " " + last(#"/ID\s*\[[^\]]*\]"#)
        var pdf = try RevisedPDF(continuing: data)
        try pdf.add(objects, root: Int(root) ?? 0, trailer: lock, asStream: number, size: 100)
        let url = try Fixtures.uniqueURL(LockedPDF.copyName)
        try pdf.data.write(to: url)
        return url
    }

    /// `file` with one file attached to the document as a whole, as a portfolio when `portfolio`.
    static func attaching(_ contents: String, to file: URL, portfolio: Bool = false) throws -> URL {
        try adding([
            (1, "<< /Type /Catalog /Pages 2 0 R \(portfolio ? "/Collection << /View /D >> " : "")"
                + "/Names << /EmbeddedFiles << /Names [(a.txt) 50 0 R] >> >> >>"),
            (50, "<< /Type /Filespec /F (a.txt) /EF << /F 51 0 R >> >>"),
            (51, "<< /Type /EmbeddedFile /Length \(contents.utf8.count) >>\nstream\n\(contents)\nendstream"),
        ], to: file)
    }

    private enum Object {
        /// The strings in it must not matter, as they are not encrypted.
        case plain(String)
        case stream(Data, entries: String)
    }

    fileprivate static let id = Data((0..<16).map { UInt8($0 * 17) })

    /// The objects in order from number 1, then the encryption dictionary as the last of them.
    ///
    /// - Parameter packedIn: the object stream that holds one more object, numbered after all others.
    private static func file(_ objects: [Object], lock: FixtureLock, crossReferenceStream: Bool, packedIn: Int? = nil,
                             rows: StreamRows = StreamRows(), preamble: String = "") throws -> URL {
        var out = Data("%PDF-2.0\n\(preamble)".utf8)
        var offsets: [Int] = []
        for object in objects + [.plain(lock.dictionary)] {
            offsets.append(out.count)
            out += Data("\(offsets.count) 0 obj\n".utf8)
            switch object {
            case .plain(let text): out += Data(text.utf8)
            case .stream(let body, let entries):
                let body = lock.encrypt(body, offsets.count)
                out += Data("<< /Length \(body.count) \(entries) >>\nstream\n".utf8) + body + Data("\nendstream".utf8)
            }
            out += Data("\nendobj\n".utf8)
        }
        let table = out.count
        let trailer = "/Root 1 0 R /Encrypt \(offsets.count) 0 R /ID [\(id.asPDFString) \(id.asPDFString)]"
        if crossReferenceStream {
            var places = offsets.map { UInt64($0) } + [UInt64(table)]
            if let offset = rows.lockOffset { places[offsets.count - 1] = offset }
            let width = rows.widths.reduce(0, +)
            var entries = Data()
            var above = [UInt8](repeating: 0, count: width)
            var listed: [[UInt64]] = [[0, 0, 0]] + places.map { [1, $0, 0] }
            if let packedIn { listed.append([2, UInt64(packedIn), 0]) }
            for fields in listed {
                let row = zip(fields, rows.widths).flatMap { value, width in
                    withUnsafeBytes(of: value.bigEndian) { Array($0.suffix(width)) }
                }
                entries += [rows.filter] + filtered(row, above: above, by: rows.filter)
                above = row
            }
            entries = try Fixtures.zlibCompress(entries)
            let count = offsets.count + 2
            let filter = rows.parametersInArray ? "[/FlateDecode]" : "/FlateDecode"
            let parameters = "<< /Predictor 12 /Columns \(width) >>"
            out += Data(("\(count - 1) 0 obj\n<< /Type /XRef /Size \(listed.count) "
                + "/W [\(rows.widths.map(String.init).joined(separator: " "))] \(trailer) /Filter \(filter) "
                + "/DecodeParms \(rows.parametersInArray ? "[ \(parameters) ]" : parameters) "
                + "/Length \(entries.count) >>\nstream\n").utf8)
            out += entries + Data("\nendstream\nendobj\n".utf8)
        } else {
            out += Data("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n".utf8)
            for offset in offsets { out += Data(String(format: "%010d 00000 n \n", offset).utf8) }
            out += Data("trailer\n<< /Size \(offsets.count + 1) \(trailer) >>\n".utf8)
        }
        out += Data("startxref\n\(table)\n%%EOF\n".utf8)
        let url = try Fixtures.uniqueURL(LockedPDF.copyName)
        try out.write(to: url)
        return url
    }
}

/// One row as a PNG filter writes it, a byte to the pixel.
private func filtered(_ row: [UInt8], above: [UInt8], by filter: UInt8) -> [UInt8] {
    row.indices.map { column in
        let left = column > 0 ? Int(row[column - 1]) : 0
        let up = Int(above[column])
        let corner = column > 0 ? Int(above[column - 1]) : 0
        let guess = left + up - corner
        let paeth = [left, up, corner].min { abs(guess - $0) < abs(guess - $1) } ?? 0
        return row[column] &- UInt8([0, left, up, (left + up) / 2, paeth][Int(filter)])
    }
}

/// The standard security handler (PDF 32000-2 §7.6.4). The salts and vectors, which a real file takes
/// at random, are fixed here.
private struct FixtureLock {
    let dictionary: String
    /// Encrypts the body of the object with this number.
    let encrypt: (Data, Int) -> Data

    private static let vector = Data((0..<16).map { UInt8($0 &* 11 &+ 5) })

    private static func sealed(_ data: Data, key: Data) -> Data {
        vector + aes(data, key: key, vector: vector, options: kCCOptionPKCS7Padding)
    }

    /// Revision 2 with 40 bits, revision 3 with 128, or revision 4 for AES with 128.
    static func legacy(bits: Int, usesAES: Bool, user: String, owner: String, flags: Int32) -> FixtureLock {
        let revision = usesAES ? 4 : bits == 40 ? 2 : 3
        let filler = Data([0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
                           0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A])
        func padded(_ password: String) -> Data { Data((Data(password.utf8) + filler).prefix(32)) }
        func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }
        func key(from data: Data) -> Data {
            var hash = md5(data)
            if revision >= 3 { for _ in 0..<50 { hash = md5(hash) } }
            return Data(hash.prefix(bits / 8))
        }
        func scrambled(_ data: Data, _ key: Data) -> Data {
            (0..<(revision >= 3 ? 20 : 1)).reduce(data) { data, round in
                crypt(data, key: Data(key.map { $0 ^ UInt8(round) }), algorithm: kCCAlgorithmRC4)
            }
        }
        let o = scrambled(padded(user), key(from: padded(owner)))
        let fileKey = key(from: padded(user) + o + withUnsafeBytes(of: flags.littleEndian) { Data($0) } + LockedFixtures.id)
        let u = revision == 2 ? scrambled(filler, fileKey)
            : scrambled(md5(filler + LockedFixtures.id), fileKey) + Data(count: 16)
        let filters = usesAES ? "/CF << /StdCF << /CFM /AESV2 /Length 16 /AuthEvent /DocOpen >> >> /StmF /StdCF /StrF /StdCF" : ""
        return FixtureLock(dictionary: "<< /Filter /Standard /V \(usesAES ? 4 : revision - 1) /R \(revision) /Length \(bits) "
            + "\(filters) /O \(o.asPDFString) /U \(u.asPDFString) /P \(flags) >>") { body, number in
            let salted = fileKey + Data([UInt8(number & 0xFF), UInt8(number >> 8 & 0xFF), 0, 0, 0])
                + Data((usesAES ? "sAlT" : "").utf8)
            let key = Data(md5(salted).prefix(min(bits / 8 + 5, 16)))
            return usesAES ? sealed(body, key: key) : crypt(body, key: key, algorithm: kCCAlgorithmRC4)
        }
    }

    /// Revision 6, of PDF 2.0.
    static func aes256(user: String, owner: String, flags: Int32) -> FixtureLock {
        let fileKey = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
        let user = Data(user.utf8), owner = Data(owner.utf8)
        let check = Data("checksal".utf8), salt = Data("key-salt".utf8)
        let u = hash(user, salt: check, user: Data()) + check + salt
        let ue = aes(fileKey, key: hash(user, salt: salt, user: Data()))
        let o = hash(owner, salt: check, user: u) + check + salt
        let oe = aes(fileKey, key: hash(owner, salt: salt, user: u))
        let permissions = withUnsafeBytes(of: flags.littleEndian) { Data($0) }
            + Data([255, 255, 255, 255]) + Data("Tadbabcd".utf8)
        let perms = aes(permissions, key: fileKey, options: kCCOptionECBMode)
        return FixtureLock(dictionary: "<< /Filter /Standard /V 5 /R 6 /Length 256 /CF << /StdCF << /CFM /AESV3 /Length 32 "
            + "/AuthEvent /DocOpen >> >> /StmF /StdCF /StrF /StdCF /O \(o.asPDFString) /U \(u.asPDFString) "
            + "/OE \(oe.asPDFString) /UE \(ue.asPDFString) /Perms \(perms.asPDFString) /P \(flags) >>") { body, _ in
            sealed(body, key: fileKey)
        }
    }

    /// Algorithm 2.B.
    private static func hash(_ password: Data, salt: Data, user: Data) -> Data {
        var key = Data(SHA256.hash(data: password + salt + user))
        var round = 0
        while true {
            let block = password + key + user
            var repeated = Data()
            for _ in 0..<64 { repeated += block }
            let mixed = aes(repeated, key: Data(key.prefix(16)), vector: Data(key.dropFirst(16).prefix(16)))
            switch mixed.prefix(16).reduce(0, { $0 + Int($1) }) % 3 {
            case 0: key = Data(SHA256.hash(data: mixed))
            case 1: key = Data(SHA384.hash(data: mixed))
            default: key = Data(SHA512.hash(data: mixed))
            }
            round += 1
            if round >= 64, Int(mixed[mixed.count - 1]) <= round - 32 { return Data(key.prefix(32)) }
        }
    }

    private static func aes(_ data: Data, key: Data, vector: Data = Data(count: 16), options: Int = 0) -> Data {
        crypt(data, key: key, algorithm: kCCAlgorithmAES, vector: vector, options: options)
    }

    private static func crypt(_ data: Data, key: Data, algorithm: Int, vector: Data = Data(count: 16),
                              options: Int = 0) -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var written = 0
        let status = out.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { data in
                key.withUnsafeBytes { key in
                    vector.withUnsafeBytes { vector in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(algorithm), CCOptions(options),
                                key.baseAddress, key.count, vector.baseAddress,
                                data.baseAddress, data.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        precondition(status == kCCSuccess)
        return Data(out.prefix(written))
    }
}

private extension Data {
    var asPDFString: String { "<" + map { String(format: "%02x", $0) }.joined() + ">" }
}
