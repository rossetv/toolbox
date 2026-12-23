// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
import PDFKit

/// A protected PDF, opened: it tells Ghostscript how to open the file and lock the result the same
/// way, and proves that the result came out so.
///
/// PDFKit only reads here. What it locks loses attachments, tags and form data on some systems.
struct LockedPDF {

    /// What a file asks of whoever opens it.
    enum Protection: Equatable {
        /// Opens for anyone, with no limits.
        case open
        /// Opens for anyone, but is encrypted to limit what they may do with it.
        case limited(Lock)
        case needsPassword(Lock)
        /// The file could not be read well enough to say.
        case unknown
    }

    /// The lock on a file, as far as it could be read. Reading it takes no password.
    struct Lock: Equatable {
        enum Cipher: Equatable {
            case rc4(bits: Int)
            case aes(bits: Int)
        }

        /// Nil when unknown.
        var cipher: Cipher?
        /// What someone without the owner password may do, or nil when unknown: the flags of `/P`, as
        /// revision 3 of the lock reads them. PDFKit's own `accessPermissions` misses some limits,
        /// such as "no changes" on its own.
        var limits: Int32?

        /// Whether the result will have a weaker lock than this one, or nil when unknown. Ghostscript
        /// writes RC4 with 128 bits, whatever the source had.
        var resultIsWeaker: Bool? {
            switch cipher {
            case .aes: return true
            case .rc4: return false
            case nil: return nil
            }
        }
    }

    /// None of these holds the password.
    enum Failure: Error, Equatable, LocalizedError {
        case unreadable
        case needsPassword
        case wrongPassword
        /// A password was given for a file that opens without one, so nothing says it is right.
        case needsNoPassword
        /// Outside printable ASCII, the locks disagree on how a password is written, and PDFKit
        /// refuses some correct ones.
        case unusablePassword
        /// The result would open with more than this password, which the source does not.
        case passwordTooLong
        /// Its lock, or the limits that come with it, could be mistaken for others.
        case uncertainProtection
        case cannotLock

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "The PDF is corrupt or could not be opened."
            case .needsPassword:
                return RowProblem.lockedMessage
            case .wrongPassword:
                return "That password didn't open this file. Try again."
            case .needsNoPassword:
                return "This file opens without a password."
            case .unusablePassword:
                return "Toolbox can't use a password with accents or letters from other alphabets. "
                    + "This file hasn't been changed."
            case .passwordTooLong:
                return "Toolbox can't lock the new file with a password this long. "
                    + "This file hasn't been changed."
            case .uncertainProtection:
                return "Toolbox can't read this file's protection safely. This file hasn't been changed. "
                    + "A new copy from whoever made it may work."
            case .cannotLock:
                return "Toolbox couldn't lock the new file, so it wasn't saved. "
                    + "Your original hasn't been changed."
            }
        }
    }

    /// The name of the private copy that Ghostscript is given.
    static let copyName = "in.pdf"

    let url: URL
    /// The unlocked document, with every page at its own index.
    let document: PDFDocument
    private let password: String?
    /// Nil when the file has no lock, or one whose limits could not be read, and so cannot be kept.
    private let limits: Int32?

    /// Whether the password is the owner's, which lifts the limits. Also true when the file has one
    /// password for both.
    var isOpenedByOwner: Bool { password != nil && document.permissionsStatus == .owner }

    /// - Parameter password: nil for a file that opens for anyone.
    init(opening url: URL, password: String? = nil) throws {
        if let password {
            guard password.utf8.allSatisfy((0x20...0x7E).contains) else { throw Failure.unusablePassword }
            guard !password.isEmpty else { throw Failure.wrongPassword }
        }
        self.url = url.canonical
        self.password = password
        document = try Self.open(url, password: password)
        guard document.isEncrypted, case .found(let lock) = Self.lock(of: url) else {
            limits = nil
            return
        }
        limits = lock.limits
        if let password, limits != nil, password.utf8.count >= Self.maxPasswordBytes {
            switch lock.cipher {
            case .rc4, .aes(bits: 128): break
            default: throw Failure.passwordTooLong
            }
        }
    }

    /// Every lock before AES-256 takes this much of a password and ignores the rest. So one this long
    /// already opens with anything added to it.
    private static let maxPasswordBytes = 32

    /// Whether the file is encrypted, with a password or only to limit what may be done with it.
    static func isProtected(_ url: URL) -> Bool { PDFDocument(url: url)?.isEncrypted == true }

    static func protection(of url: URL) -> Protection {
        guard let document = PDFDocument(url: url) else { return .unknown }
        let found = lock(of: url)
        guard document.isEncrypted else {
            switch found {
            case .absent: return .open
            case .found: return .unknown
            case .unreadable: return mentionsEncryption(url) ? .unknown : .open
            }
        }
        var lock = Lock()
        if case .found(let read) = found { lock = read }
        return document.isLocked ? .needsPassword(lock) : .limited(lock)
    }

    // MARK: - Locking the result

    /// The PostScript that makes Ghostscript lock what it writes, then open this file. It holds the
    /// password, so it may only go to `GhostscriptRunning.run(script:)`.
    ///
    /// The result opens with the password this was opened with, and gives the same rights: the
    /// owner's when it was the owner's here. Otherwise nobody knows the owner password.
    func script() throws -> Data {
        guard let limits else { throw document.isEncrypted ? Failure.uncertainProtection : .cannotLock }
        // In hexadecimal no character has to be escaped.
        func string(_ bytes: some Sequence<UInt8>) -> String {
            "<" + bytes.map { String(format: "%02x", $0) }.joined() + ">"
        }
        let user = string((password ?? "").utf8.prefix(Self.maxPasswordBytes))
        let owner = isOpenedByOwner ? user
            : string((0..<Self.maxPasswordBytes).map { _ in UInt8.random(in: .min ... .max) })
        return Data("""
            << /OwnerPassword \(owner) /UserPassword \(user) /EncryptionR 3 /KeyLength 128 \
            /Permissions \(limits) >> setpagedevice
            /PDFPassword \(user) def
            \(string(url.path.utf8)) run

            """.utf8)
    }

    /// Reads `result` back from disk and throws unless it is locked as `script` asked and has every
    /// page. Ghostscript reports success for a file it could not open.
    func check(_ result: URL) throws {
        guard let limits, let closed = PDFDocument(url: result), closed.isEncrypted,
              closed.isLocked == (password != nil),
              password == nil || !closed.unlock(withPassword: ""),
              case .found(let lock) = Self.lock(of: result),
              lock == Lock(cipher: .rc4(bits: 128), limits: limits),
              let opened = try? Self.open(result, password: password),
              opened.permissionsStatus == (isOpenedByOwner ? .owner : .user),
              // Whatever the bytes seemed to say, the source has these limits.
              !Self.grants(opened, moreThan: document) else { throw Failure.cannotLock }
        guard opened.pageCount > 0, opened.pageCount == document.pageCount else { throw CompressError.validationFailed }
    }

    /// Whether macOS allows anything on `result` that it denies on `source`.
    static func grants(_ result: PDFDocument, moreThan source: PDFDocument) -> Bool {
        result.accessPermissions.rawValue & ~source.accessPermissions.rawValue != 0
    }

    // MARK: - Opening

    private static func open(_ url: URL, password: String?) throws -> PDFDocument {
        func unlocked(_ document: PDFDocument?) throws -> PDFDocument {
            guard let document else { throw Failure.unreadable }
            guard document.isLocked else {
                guard password == nil else { throw Failure.needsNoPassword }
                return document
            }
            guard let password else { throw Failure.needsPassword }
            guard document.unlock(withPassword: password), !document.isLocked else {
                throw Failure.wrongPassword
            }
            return document
        }
        let document = try unlocked(PDFDocument(url: url))
        guard PDFDocument.isLinearised(url), document.hasMisplacedPages() else { return document }
        let reread = try unlocked(PDFDocument(data: PDFDocument.dataWithoutHints(url)))
        guard !reread.hasMisplacedPages() else { throw Failure.unreadable }
        return reread
    }
}

// MARK: - Reading what a file says about its lock

extension LockedPDF {

    private enum LockLookup {
        case absent
        case found(Lock)
        case unreadable
    }

    /// The lock named by the file's last trailer, from the bytes: PDFKit does not tell its strength.
    private static func lock(of url: URL) -> LockLookup {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return .unreadable }
        return lock(in: data)
    }

    private static func lock(in data: Data) -> LockLookup {
        data.withUnsafeBytes { bytes in
            guard let file = PDFCrossReference(bytes, lookingFor: "Encrypt") else { return .unreadable }
            guard let value = file.trailer["Encrypt"] else { return .absent }
            guard let reference = PDFSyntax.parseRef(Array(bytes[value])) else {
                let lock = lock(at: value.lowerBound, bytes) ?? Lock()
                return .found(isTheOnlyLock(lock, named: nil, bytes) ? lock : Lock())
            }
            let number = Array(String(reference.num).utf8)
            // Number 0 is never an object.
            guard reference.num > 0, let offset = file.offset(generation: reference.gen),
                  PDFSyntax.matches(bytes, at: offset, number),
                  let body = body(of: reference, numberAt: offset..<(offset + number.count), bytes),
                  let lock = lock(at: body, bytes),
                  isTheOnlyLock(lock, named: reference, bytes) else { return .found(Lock()) }
            // Where macOS mends a file, it takes the last object with the number.
            let locks = locks(inObject: reference, bytes)
            return .found(!locks.isEmpty && locks.allSatisfy { $0 == lock } ? lock : Lock())
        }
    }

    /// Whether every `/Encrypt` in the file, wherever a reader might start, names this lock: the
    /// object at `reference`, or a dictionary in place that says the same.
    private static func isTheOnlyLock(_ lock: Lock, named reference: (num: Int, gen: Int)?,
                                      _ bytes: UnsafeRawBufferPointer) -> Bool {
        let name = Array("Encrypt".utf8)
        var dictionaries = 0
        for slash in bytes.indices where bytes[slash] == 0x2F {
            // Each letter may be written as three bytes, `#` and its number.
            let written = bytes[(slash + 1)...].prefix(3 * name.count + 1).prefix(while: PDFSyntax.isRegular)
            guard PDFSyntax.decodeName(Array(written)) == name else { continue }
            // Comments may go on for ever, so only so much is read after each name.
            let end = min(written.endIndex + maxBytesBeforeValue, bytes.count)
            let after = UnsafeRawBufferPointer(rebasing: bytes[written.endIndex..<end])
            let value = PDFSyntax.skipSpace(after, from: 0)
            // Two bytes tell what the value is.
            guard value + 1 < after.count || end == bytes.count else { return false }
            guard value < after.count else { continue }
            if PDFSyntax.matches(after, at: value, [0x3C, 0x3C]) {
                dictionaries += 1
                guard dictionaries <= maxVersions, self.lock(at: written.endIndex + value, bytes) == lock else {
                    return false
                }
            } else if PDFSyntax.isInteger([after[value]]) || after[value] == 0x2B || after[value] == 0x2D {
                guard let named = PDFSyntax.parseRef(Array(after)), let reference, named == reference else {
                    return false
                }
            }
        }
        return true
    }

    private static func mentionsEncryption(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return true }
        return data.range(of: Data("/Encrypt".utf8)) != nil
    }

    /// The lock in each version of the object with this number, or none when there are too many. The
    /// encryption dictionary may not be packed in an object stream (PDF 32000-1 §7.5.7).
    private static func locks(inObject reference: (num: Int, gen: Int), _ bytes: UnsafeRawBufferPointer) -> [Lock] {
        let number = Array(String(reference.num).utf8)
        var locks: [Lock] = []
        var versions = 0
        var from = 0
        while from < bytes.count, let base = bytes.baseAddress,
              let match = memmem(base + from, bytes.count - from, number, number.count) {
            let start = UnsafeRawPointer(match) - base
            from = start + number.count
            guard let body = body(of: reference, numberAt: start..<from, bytes) else { continue }
            versions += 1
            guard versions <= maxVersions else { return [] }
            if let lock = lock(at: body, bytes) { locks.append(lock) }
        }
        return locks
    }

    /// Where the object starts whose header has its number at `number`, or nil when that is no such
    /// header. Only white space may part a header, however much: macOS finds no other when it mends a file.
    private static func body(of reference: (num: Int, gen: Int), numberAt number: Range<Int>,
                             _ bytes: UnsafeRawBufferPointer) -> Int? {
        func skipWhiteSpace(from index: Int) -> Int {
            bytes[index...].firstIndex { !PDFSyntax.isWhitespace($0) } ?? bytes.count
        }
        var first = number.lowerBound
        while first > 0, bytes[first - 1] == 0x30 { first -= 1 }
        guard first == 0 || !PDFSyntax.isDigit(bytes[first - 1]) else { return nil }
        let generation = skipWhiteSpace(from: number.upperBound)
        guard generation > number.upperBound else { return nil }
        let digits = bytes[generation...].prefix(while: PDFSyntax.isDigit)
        guard PDFSyntax.parseInt(Array(digits)) == reference.gen else { return nil }
        let keyword = skipWhiteSpace(from: digits.endIndex)
        guard keyword > digits.endIndex, PDFSyntax.isKeyword(bytes, at: keyword, Array("obj".utf8)) else { return nil }
        return keyword + 3
    }

    /// Bounds on a file that repeats the object, or never ends it: each version is read apart.
    private static let maxVersions = 16
    private static let maxDictionaryBytes = 16_384
    private static let maxBytesBeforeValue = 256

    private static func dictionary(after index: Int, _ bytes: UnsafeRawBufferPointer) -> Int? {
        let start = PDFSyntax.skipSpace(bytes, from: index)
        return PDFSyntax.matches(bytes, at: start, [0x3C, 0x3C]) ? start : nil
    }

    /// The lock described by the encryption dictionary at `index` (PDF 32000-2 §7.6), or nil when
    /// there is no dictionary. What it says in a way not understood here stays unknown.
    private static func lock(at index: Int, _ bytes: UnsafeRawBufferPointer) -> Lock? {
        let end = min(index + maxDictionaryBytes, bytes.count)
        let bytes = UnsafeRawBufferPointer(rebasing: bytes[index..<end])
        guard let dictionary = dictionary(after: 0, bytes) else { return nil }
        guard PDFCrossReference.entries(at: dictionary, bytes) != nil else { return Lock() }
        guard PDFSyntax.dictName(of: "Filter", in: bytes, dictAt: dictionary) == "Standard" else { return Lock() }
        return Lock(cipher: cipher(at: dictionary, bytes), limits: limits(at: dictionary, bytes))
    }

    private static func cipher(at dictionary: Int, _ bytes: UnsafeRawBufferPointer) -> Lock.Cipher? {
        let length = PDFSyntax.dictInt(of: "Length", in: bytes, dictAt: dictionary)
        switch PDFSyntax.dictInt(of: "V", in: bytes, dictAt: dictionary) {
        case 1: return .rc4(bits: 40)
        case 2: return .rc4(bits: length ?? 40)
        case 4, 5:
            guard let name = PDFSyntax.dictName(of: "StmF", in: bytes, dictAt: dictionary),
                  name == PDFSyntax.dictName(of: "StrF", in: bytes, dictAt: dictionary),
                  let filters = PDFSyntax.dictValue(of: "CF", in: bytes, dictAt: dictionary),
                  let filter = PDFSyntax.dictValue(of: name, in: bytes, dictAt: filters.lowerBound) else { return nil }
            switch PDFSyntax.dictName(of: "CFM", in: bytes, dictAt: filter.lowerBound) {
            case "V2": return length.map(Lock.Cipher.rc4)
            case "AESV2": return .aes(bits: 128)
            case "AESV3": return .aes(bits: 256)
            default: return nil
            }
        default: return nil
        }
    }

    /// The flags of `/P` (PDF 32000-2 table 22), as revision 3 and later read them.
    private static func limits(at dictionary: Int, _ bytes: UnsafeRawBufferPointer) -> Int32? {
        guard let revision = PDFSyntax.dictInt(of: "R", in: bytes, dictAt: dictionary),
              let value = PDFSyntax.dictValue(of: "P", in: bytes, dictAt: dictionary),
              // Some writers leave out the sign.
              let flags = Int(String(decoding: bytes[value], as: UTF8.self)),
              (Int(Int32.min)...Int(UInt32.max)).contains(flags) else { return nil }
        var limits = Int32(truncatingIfNeeded: flags)
        if revision < 3 {
            // These rights had no bit of their own yet, and went with an earlier one: filling in forms
            // with notes, reading aloud with copying, moving pages with changes, sharp printing with printing.
            for (later, earlier) in [(9, 6), (10, 5), (11, 4), (12, 3)] {
                let bit = Int32(1) << (later - 1)
                if limits & (1 << (earlier - 1)) != 0 { limits |= bit } else { limits &= ~bit }
            }
        }
        return limits
    }
}

extension LockedPDF: CustomReflectable {
    /// Printing or dumping a value lists its properties, and one of them is the password.
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
