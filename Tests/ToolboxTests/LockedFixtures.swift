// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CommonCrypto
import CoreGraphics
import CoreText
import CryptoKit
import Foundation

/// Made-up protected PDFs. CoreGraphics writes the older locks; the AES-256 one of PDF 2.0, which
/// it can read but not write, is written here byte by byte.
enum LockedFixtures {
    static let password = "madeup-pass-1"
    static let ownerPassword = "madeup-owner-9"

    static let everything = CGPDFAccessPermissions(rawValue: 255)

    /// Pages that say "Page one", "Page two" and "Page three", locked by CoreGraphics.
    ///
    /// - Parameter user: nil for a file that opens for anyone, with limits.
    /// - Parameter keyLength: 40 or 128.
    static func pdf(user: String? = password, keyLength: Int = 128,
                    allowed: CGPDFAccessPermissions = everything) throws -> URL {
        let url = try Fixtures.uniqueURL("locked.pdf")
        var info: [CFString: Any] = [
            kCGPDFContextOwnerPassword: ownerPassword,
            kCGPDFContextEncryptionKeyLength: keyLength,
            kCGPDFContextAccessPermissions: allowed.rawValue,
        ]
        if let user { info[kCGPDFContextUserPassword] = user }
        var box = CGRect(x: 0, y: 0, width: 300, height: 400)
        guard let context = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for word in ["one", "two", "three"] {
            context.beginPDFPage(nil)
            let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
            let text = NSAttributedString(string: "Page \(word)", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ])
            context.textPosition = CGPoint(x: 40, y: 200)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// Two pages, "Page one" and "Page two", locked with AES-256 (PDF 2.0, revision 6).
    ///
    /// - Parameter flags: the `/P` entry.
    /// - Parameter hasParts: with a form, an attached file, a bookmark, a named place, page labels,
    ///   tags, and a link from the first page to the second.
    static func aes256PDF(user: String = password, flags: Int32 = -4, hasParts: Bool = false,
                          crossReferenceStream: Bool = false) throws -> URL {
        let lock = AES256Lock(user: user, owner: ownerPassword, flags: flags)
        func page(_ content: Int, notes: String) -> String {
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents \(content) 0 R "
                + "/Resources << /Font << /F 7 0 R >> >> \(notes) >>"
        }
        let parts = "/Outlines 8 0 R /AcroForm << /Fields [10 0 R] >> /Names << /EmbeddedFiles "
            + "<< /Names [\(lock.string("note.txt")) 11 0 R] >> /Dests << /Names [\(lock.string("place")) [4 0 R /Fit]] >> >> "
            + "/PageLabels << /Nums [0 << /S /r >>] >> /StructTreeRoot 13 0 R"
        var objects = [
            Data("<< /Type /Catalog /Pages 2 0 R \(hasParts ? parts : "") >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>".utf8),
            Data(page(5, notes: hasParts ? "/Annots [10 0 R 14 0 R]" : "").utf8),
            Data(page(6, notes: "").utf8),
            lock.stream(Data("BT /F 24 Tf 40 200 Td (Page one) Tj ET".utf8)),
            lock.stream(Data("BT /F 24 Tf 40 200 Td (Page two) Tj ET".utf8)),
            Data("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".utf8),
        ]
        if hasParts {
            objects += [
                Data("<< /Type /Outlines /First 9 0 R /Last 9 0 R /Count 1 >>".utf8),
                Data("<< /Title \(lock.string("One")) /Parent 8 0 R /Dest [3 0 R /Fit] >>".utf8),
                Data(("<< /Type /Annot /Subtype /Widget /FT /Tx /T \(lock.string("field")) "
                    + "/V \(lock.string("typed")) /Rect [40 40 140 60] /P 3 0 R >>").utf8),
                Data(("<< /Type /Filespec /F \(lock.string("note.txt")) /UF \(lock.string("note.txt")) "
                    + "/EF << /F 12 0 R >> >>").utf8),
                lock.stream(Data("made-up attachment".utf8)),
                Data("<< /Type /StructTreeRoot >>".utf8),
                Data("<< /Type /Annot /Subtype /Link /Rect [40 80 140 100] /Dest [4 0 R /Fit] >>".utf8),
            ]
        }
        return try file(objects, encryption: lock.dictionary, crossReferenceStream: crossReferenceStream)
    }

    /// `objects`, numbered from 1 with a catalog first, locked with AES-256. The strings in them must not
    /// matter, as they are not encrypted.
    static func aes256PDF(_ objects: [Object]) throws -> URL {
        let lock = AES256Lock(user: password, owner: ownerPassword, flags: -4)
        return try file(objects.map { object in
            switch object {
            case .plain(let text): return Data(text.utf8)
            case .stream(let body, let entries): return lock.stream(body, entries: entries)
            }
        }, encryption: lock.dictionary, crossReferenceStream: false)
    }

    enum Object {
        case plain(String)
        case stream(Data, entries: String)
    }

    /// One empty page whose lock is described by `encryption`. No password opens it.
    static func shell(encryption: String, crossReferenceStream: Bool = false) throws -> URL {
        try file([
            Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),
            Data("<< /Type /Pages /Kids [3 0 R] /Count 1 >>".utf8),
            Data("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] >>".utf8),
        ], encryption: encryption, crossReferenceStream: crossReferenceStream)
    }

    /// The objects in order from number 1, then the encryption dictionary as the last of them.
    private static func file(_ objects: [Data], encryption: String, crossReferenceStream: Bool) throws -> URL {
        var out = Data("%PDF-2.0\n".utf8)
        var offsets: [Int] = []
        for object in objects + [Data(encryption.utf8)] {
            offsets.append(out.count)
            out += Data("\(offsets.count) 0 obj\n".utf8) + object + Data("\nendobj\n".utf8)
        }
        let table = out.count
        let id = "<00112233445566778899aabbccddeeff>"
        let trailer = "/Root 1 0 R /Encrypt \(offsets.count) 0 R /ID [\(id) \(id)]"
        if crossReferenceStream {
            var entries = Data([0, 0, 0, 0, 0])
            for offset in offsets + [table] {
                entries.append(1)
                withUnsafeBytes(of: UInt32(offset).bigEndian) { entries.append(contentsOf: $0) }
            }
            let count = offsets.count + 2
            out += Data(("\(count - 1) 0 obj\n<< /Type /XRef /Size \(count) /W [1 4 0] \(trailer) "
                + "/Length \(entries.count) >>\nstream\n").utf8)
            out += entries + Data("\nendstream\nendobj\n".utf8)
        } else {
            out += Data("xref\n0 \(offsets.count + 1)\n0000000000 65535 f \n".utf8)
            for offset in offsets { out += Data(String(format: "%010d 00000 n \n", offset).utf8) }
            out += Data("trailer\n<< /Size \(offsets.count + 1) \(trailer) >>\n".utf8)
        }
        out += Data("startxref\n\(table)\n%%EOF\n".utf8)
        let url = try Fixtures.uniqueURL("locked.pdf")
        try out.write(to: url)
        return url
    }
}

/// The standard security handler at revision 6 (PDF 32000-2 §7.6.4). The salts and vectors, which
/// a real file takes at random, are fixed here.
private struct AES256Lock {
    let dictionary: String
    private let fileKey = Data((0..<32).map { UInt8($0 &* 7 &+ 3) })
    private let vector = Data((0..<16).map { UInt8($0 &* 11 &+ 5) })

    init(user: String, owner: String, flags: Int32) {
        let user = Data(user.utf8), owner = Data(owner.utf8)
        let check = Data("checksal".utf8), salt = Data("key-salt".utf8)
        let u = Self.hash(user, salt: check, user: Data()) + check + salt
        let ue = Self.aes(fileKey, key: Self.hash(user, salt: salt, user: Data()))
        let o = Self.hash(owner, salt: check, user: u) + check + salt
        let oe = Self.aes(fileKey, key: Self.hash(owner, salt: salt, user: u))
        let permissions = withUnsafeBytes(of: flags.littleEndian) { Data($0) }
            + Data([255, 255, 255, 255]) + Data("Tadbabcd".utf8)
        let perms = Self.aes(permissions, key: fileKey, options: kCCOptionECBMode)
        dictionary = "<< /Filter /Standard /V 5 /R 6 /Length 256 /CF << /StdCF << /CFM /AESV3 /Length 32 "
            + "/AuthEvent /DocOpen >> >> /StmF /StdCF /StrF /StdCF /O \(Self.hex(o)) /U \(Self.hex(u)) "
            + "/OE \(Self.hex(oe)) /UE \(Self.hex(ue)) /Perms \(Self.hex(perms)) /P \(flags) >>"
    }

    func string(_ text: String) -> String { Self.hex(sealed(Data(text.utf8))) }

    func stream(_ body: Data, entries: String = "") -> Data {
        let body = sealed(body)
        return Data("<< /Length \(body.count) \(entries) >>\nstream\n".utf8) + body + Data("\nendstream".utf8)
    }

    private func sealed(_ data: Data) -> Data {
        vector + Self.aes(data, key: fileKey, vector: vector, options: kCCOptionPKCS7Padding)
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
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var written = 0
        let status = out.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { data in
                key.withUnsafeBytes { key in
                    vector.withUnsafeBytes { vector in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(options),
                                key.baseAddress, key.count, vector.baseAddress,
                                data.baseAddress, data.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        precondition(status == kCCSuccess)
        return Data(out.prefix(written))
    }

    private static func hex(_ data: Data) -> String {
        "<" + data.map { String(format: "%02x", $0) }.joined() + ">"
    }
}
