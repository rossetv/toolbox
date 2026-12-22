// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import CryptoKit
import Foundation
import PDFKit

/// A protected PDF, opened: it makes the unlocked copies the engines work on, and locks a finished
/// file again the way this one is locked.
///
/// The engines, Ghostscript and `OutputValidator` must never be given a file that is still locked:
/// they read it as blank pages and report success. Every copy made here is unlocked, so `folder`
/// must be private to the app, and only what `seal` returns may leave it.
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

            fileprivate var strength: Int {
                switch self {
                case .rc4(let bits): return bits
                case .aes(let bits): return 1000 + bits
                }
            }
        }

        /// Nil when unknown.
        var cipher: Cipher?
        /// What someone without the owner password may do, or nil when unknown. PDFKit's own
        /// `accessPermissions` misses some limits, such as "no changes" on its own.
        var allowed: CGPDFAccessPermissions?

        /// Whether a file from `seal` has a weaker lock than this one, or nil when unknown.
        var sealIsWeaker: Bool? {
            guard let cipher, let written = LockedPDF.writtenCipher else { return nil }
            return cipher.strength > written.strength
        }
    }

    /// Something of the document that PDFKit may leave behind when it writes a copy. Up to macOS 26
    /// it draws every page anew, and drops much of what lies beside them.
    enum Part: String, CaseIterable {
        case form
        case attachments
        case bookmarks
        case links
        case notes = "notes and media"
        case pageNumbers = "page numbering"
        case tags = "accessibility tags"
        case layers
        case other = "document settings"
    }

    /// None of these holds the password.
    enum Failure: Error, Equatable, LocalizedError {
        case unreadable
        case needsPassword
        case wrongPassword
        /// A password was given for a file that opens without one, so nothing says it is right.
        case needsNoPassword
        /// PDFKit refuses some correct passwords outside ASCII, and writes a file that opens for
        /// anyone when asked to lock with one.
        case unusablePassword
        case cannotCopy
        /// This system's PDFKit cannot copy or lock the file without dropping these.
        case wouldLose([Part])
        case cannotLock

        var errorDescription: String? {
            switch self {
            case .unreadable:
                return "The PDF is corrupt or could not be opened."
            case .needsPassword:
                return "Needs a password to open."
            case .wrongPassword:
                return "That password didn't open this file. Try again."
            case .needsNoPassword:
                return "This file opens without a password."
            case .unusablePassword:
                return "Toolbox can't use a password with accents or letters from other alphabets. "
                    + "This file hasn't been changed."
            case .cannotCopy:
                return "Toolbox couldn't make a complete copy of this file to work on. "
                    + "It hasn't been changed."
            case .wouldLose(let parts):
                return "Toolbox can't work on this file without losing its "
                    + "\(parts.map(\.rawValue).formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))). "
                    + "It hasn't been changed."
            case .cannotLock:
                return "Toolbox couldn't lock the new file, so it wasn't saved. "
                    + "Your original hasn't been changed."
            }
        }
    }

    /// The unlocked document, with every page at its own index.
    let document: PDFDocument
    private let password: String?
    private let isProtected: Bool
    /// Nil when the file has limits that could not be read, and so cannot be kept.
    private let allowed: CGPDFAccessPermissions?

    /// - Parameter password: nil for a file that opens for anyone.
    init(opening url: URL, password: String? = nil) throws {
        if let password {
            guard password.utf8.allSatisfy({ $0 < 0x80 }) else { throw Failure.unusablePassword }
            guard !password.isEmpty else { throw Failure.wrongPassword }
        }
        self.password = password
        document = try Self.open(url, password: password)
        isProtected = document.isEncrypted
        // The owner password lifts the limits, and the result opens with that password alone.
        if !document.isEncrypted || document.permissionsStatus == .owner {
            allowed = Self.everything
        } else if case .found(let lock) = Self.lock(of: url) {
            allowed = lock.allowed.map(Self.writable)
        } else {
            allowed = nil
        }
    }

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

    // MARK: - Copies

    /// A new file in `folder` that opens for anyone and keeps the whole document, or `.wouldLose`.
    /// It is still encrypted, behind an owner password nobody knows, so nothing can be appended to it.
    func openedCopy(in folder: URL) throws -> URL {
        try Self.write(document, in: folder, options: Self.options(allowing: Self.everything),
                       otherwise: .cannotCopy) { copy in
            try Self.compare(try Self.open(copy, password: nil), with: document)
        }
    }

    /// A new file in `folder` with no encryption at all, which text can be appended to.
    ///
    /// Throws `.wouldLose` when it could only be made page by page and the document has parts that
    /// would not survive that. Not counted: how the file asks to be shown, its XMP metadata and
    /// custom properties, page thumbnails, the exact outline of a web link, a transparency group around
    /// a whole page, and the order the Tab key follows.
    func plainCopy(in folder: URL) throws -> URL {
        // PDFKit drops an AES-256 lock opened with the user password, and keeps every other.
        if let whole = try? writePlain(document, in: folder) { return whole }

        let parts = Self.parts(of: document)
        guard parts.isEmpty else { throw Failure.wouldLose(parts) }
        let pages = PDFDocument()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index)?.copy() as? PDFPage else { throw Failure.cannotCopy }
            pages.insert(page, at: index)
        }
        pages.documentAttributes = document.documentAttributes
        return try writePlain(pages, in: folder)
    }

    private func writePlain(_ plain: PDFDocument, in folder: URL) throws -> URL {
        try Self.write(plain, in: folder, options: [:], otherwise: .cannotCopy) { copy in
            guard Self.protection(of: copy) == .open else { throw Failure.cannotCopy }
            try Self.compare(try Self.open(copy, password: nil), with: document)
        }
    }

    // MARK: - Locking

    /// A new file in `folder` with the content of `finished`, locked with the password and limits
    /// this file was opened with. It is read back from disk first: when anything about it is in
    /// doubt it is deleted, and this throws: `.wouldLose` when PDFKit dropped something of `finished`,
    /// else `.cannotLock`, also when the limits of this file are unknown.
    func seal(_ finished: URL, in folder: URL) throws -> URL {
        guard isProtected, let allowed else { throw Failure.cannotLock }
        let content = try Self.open(finished, password: nil)
        var options = Self.options(allowing: allowed)
        if let password { options[.userPasswordOption] = password }
        return try Self.write(content, in: folder, options: options, otherwise: .cannotLock) { sealed in
            guard let closed = PDFDocument(url: sealed), closed.isEncrypted,
                  closed.isLocked == (password != nil),
                  password == nil || !closed.unlock(withPassword: ""),
                  case .found(let lock) = Self.lock(of: sealed), lock.allowed == allowed else { throw Failure.cannotLock }
            switch lock.cipher {
            case .rc4(let bits), .aes(let bits): guard bits >= 128 else { throw Failure.cannotLock }
            case nil: throw Failure.cannotLock
            }
            let opened = try Self.open(sealed, password: password)
            guard opened.permissionsStatus == .user else { throw Failure.cannotLock }
            try Self.compare(opened, with: content)
        }
    }

    private static let everything: CGPDFAccessPermissions = [
        .allowsLowQualityPrinting, .allowsHighQualityPrinting, .allowsDocumentChanges,
        .allowsDocumentAssembly, .allowsContentCopying, .allowsContentAccessibility,
        .allowsCommenting, .allowsFormFieldEntry,
    ]

    /// The lock PDFKit writes on this system: AES with 128 bits up to macOS 26, but RC4 on macOS 27.
    private static let writtenCipher: Lock.Cipher? = {
        let blank = PDFDocument()
        blank.insert(PDFPage(), at: 0)
        // A document made here may be written with another lock than one read from a file.
        guard let file = blank.dataRepresentation(), let read = PDFDocument(data: file),
              let data = read.dataRepresentation(options: options(allowing: everything)),
              case .found(let lock) = lock(in: data) else { return nil }
        return lock.cipher
    }()

    /// `allowed` without the rights that Core Graphics only writes together with one that is
    /// forbidden: a limit may become tighter, never looser.
    private static func writable(_ allowed: CGPDFAccessPermissions) -> CGPDFAccessPermissions {
        var writable = allowed
        if !allowed.contains(.allowsContentAccessibility) { writable.remove(.allowsContentCopying) }
        if !allowed.contains(.allowsFormFieldEntry) { writable.remove(.allowsCommenting) }
        if !writable.contains(.allowsCommenting) { writable.remove(.allowsDocumentChanges) }
        return writable
    }

    /// Asks for 128 bits: Core Graphics documents 40 as its default, and answers 256 with 40 or
    /// with no file.
    private static func options(allowing allowed: CGPDFAccessPermissions) -> [PDFDocumentWriteOption: Any] {
        [
            .ownerPasswordOption: UUID().uuidString,
            .accessPermissionsOption: allowed.rawValue,
            PDFDocumentWriteOption(rawValue: kCGPDFContextEncryptionKeyLength as String): 128,
        ]
    }

    /// Writes `document` to a new file in `folder`, which is left there only if `check` does not throw.
    /// PDFKit's own answer is no proof: it is true for a file it failed to lock.
    private static func write(_ document: PDFDocument, in folder: URL,
                              options: [PDFDocumentWriteOption: Any], otherwise failure: Failure,
                              check: (URL) throws -> Void) throws -> URL {
        let url = folder.appendingPathComponent("\(UUID().uuidString).pdf")
        do {
            guard document.write(to: url, withOptions: options) else { throw failure }
            try check(url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            if case Failure.wouldLose = error { throw error }
            throw failure
        }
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

    // MARK: - Comparing

    /// Throws unless `copy` holds the pages of `original`, in the same order and with the same text
    /// and looks, and everything `original` has beside its pages. When only the latter is missing it
    /// throws `.wouldLose`.
    static func compare(_ copy: PDFDocument, with original: PDFDocument) throws {
        let count = original.pageCount
        guard count > 0, copy.pageCount == count, !original.holdsUncountedPages,
              !copy.hasMisplacedPages() else { throw Failure.cannotCopy }
        var lost = Set(entries(of: original).subtracting(entries(of: copy)).map(\.part))
        if !copy.keepsAttachedFiles(of: original) { lost.insert(.attachments) }
        if bookmarks(of: copy) != bookmarks(of: original) { lost.insert(.bookmarks) }

        let drawn = Set(PDFService.sampleIndices(count: count, sample: 3))
        for index in 0..<count {
            try autoreleasepool {
                guard let new = copy.page(at: index), let old = original.page(at: index),
                      hasSameLayout(new, old), characters(of: new) == characters(of: old) else {
                    throw Failure.cannotCopy
                }
                // PDFKit may draw a page anew. Its instructions then differ, so its looks must not.
                let isRedrawn = instructions(of: new) != instructions(of: old)
                guard hasSameImages(new, old, redrawn: isRedrawn),
                      !(isRedrawn || drawn.contains(index)) || looksSame(new, old) else {
                    throw Failure.cannotCopy
                }
                lost.formUnion(lostNotes(new, old))
                if linkedPages(from: new, in: copy) != linkedPages(from: old, in: original) { lost.insert(.links) }
            }
        }
        guard lost.isEmpty else { throw Failure.wouldLose(Part.allCases.filter(lost.contains)) }
    }

    private static func characters(of page: PDFPage) -> String {
        (page.string ?? "").components(separatedBy: .whitespacesAndNewlines).joined()
    }

    private static func hasSameLayout(_ new: PDFPage, _ old: PDFPage) -> Bool {
        // PDFKit rounds the sizes it writes.
        func isClose(_ a: CGRect, _ b: CGRect) -> Bool {
            zip([a.minX, a.minY, a.width, a.height], [b.minX, b.minY, b.width, b.height])
                .allSatisfy { abs($0 - $1) < 0.01 }
        }
        return isClose(new.bounds(for: .mediaBox), old.bounds(for: .mediaBox))
            && isClose(new.bounds(for: .cropBox), old.bounds(for: .cropBox))
            && new.rotation == old.rotation
    }

    /// The title of each bookmark with its depth and the page it leads to, or nil when there are too
    /// many to follow.
    private static func bookmarks(of document: PDFDocument) -> [String]? {
        guard let root = document.outlineRoot else { return [] }
        var found: [String] = []
        var pending = [(bookmark: root, depth: 0)]
        while let (bookmark, depth) = pending.popLast() {
            guard found.count < maxBookmarks else { return nil }
            let page = bookmark.destination?.page.map(document.index(for:)) ?? -1
            found.append("\(depth) \(page) \(bookmark.label ?? "")")
            for index in 0..<bookmark.numberOfChildren {
                if let child = bookmark.child(at: index) { pending.append((child, depth + 1)) }
            }
        }
        return found.count == 1 ? [] : found
    }

    private static let maxBookmarks = 100_000

    private static func linkedPages(from page: PDFPage, in document: PDFDocument) -> [Int] {
        guard noteCount(page) > 0 else { return [] }
        return page.annotations.compactMap { $0.destination?.page.map(document.index(for:)) }
    }

    /// The parts of which a note on `old` is missing on `new`, or has lost an entry.
    private static func lostNotes(_ new: PDFPage, _ old: PDFPage) -> Set<Part> {
        func notes(_ page: PDFPage) -> [CGPDFDictionaryRef] {
            page.pageRef?.dictionary.flatMap(noteList).map(Self.notes) ?? []
        }
        let newNotes = notes(new), oldNotes = notes(old)
        guard newNotes.count == oldNotes.count else { return Set(oldNotes.map(part)) }
        return Set(zip(newNotes, oldNotes).filter { new, old in
            guard name("Subtype", in: new) == name("Subtype", in: old),
                  Set(keys(of: new)).union(ignoredNoteKeys).isSuperset(of: keys(of: old)) else { return true }
            var newAction: CGPDFDictionaryRef?
            var oldAction: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(old, "A", &oldAction), let oldAction else { return false }
            guard CGPDFDictionaryGetDictionary(new, "A", &newAction), let newAction else { return true }
            return name("S", in: newAction) != name("S", in: oldAction)
                || !Set(keys(of: newAction)).isSuperset(of: keys(of: oldAction))
        }.map { part(of: $1) })
    }

    /// How a note is stored, dated and outlined, but not what it says or does.
    private static let ignoredNoteKeys: Set<String> = [
        "P", "M", "NM", "StructParent", "BS", "H", "QuadPoints", "Popup",
    ]

    /// Whether two pages come out the same when drawn, but for traces of rounding.
    private static func looksSame(_ new: PDFPage, _ old: PDFPage) -> Bool {
        func drawing(of page: PDFPage) -> Data? {
            (try? PDFService().render(page, maxDimension: 200))?.dataProvider?.data as Data?
        }
        guard let new = drawing(of: new), let old = drawing(of: old), new.count == old.count else { return false }
        guard new != old else { return true }
        let difference = zip(new, old).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(difference) <= Double(new.count) * maxMeanDifference
    }

    /// In levels of 255. A redrawn page of shadings measured 0.17, and a sparse scan (2% ink) that
    /// came out blank would measure 5. Text is compared for itself.
    private static let maxMeanDifference = 0.25

    /// A digest of what draws the page.
    private static func instructions(of page: PDFPage) -> Data {
        var streams: [CGPDFStreamRef] = []
        var single: CGPDFStreamRef?
        var several: CGPDFArrayRef?
        if let page = page.pageRef?.dictionary {
            if CGPDFDictionaryGetStream(page, "Contents", &single), let single {
                streams = [single]
            } else if CGPDFDictionaryGetArray(page, "Contents", &several), let several {
                for index in 0..<CGPDFArrayGetCount(several) {
                    var stream: CGPDFStreamRef?
                    if CGPDFArrayGetStream(several, index, &stream), let stream { streams.append(stream) }
                }
            }
        }
        var hash = SHA256()
        for stream in streams {
            var format = CGPDFDataFormat.raw
            hash.update(data: (CGPDFStreamCopyData(stream, &format) as Data?) ?? Data("undecoded".utf8))
        }
        return Data(hash.finalize())
    }

    /// Whether two pages name the same images. Scanned pages are often drawn by the same
    /// instructions, down to the name of their one image.
    private static func hasSameImages(_ new: PDFPage, _ old: PDFPage, redrawn: Bool) -> Bool {
        let new = images(on: new), old = images(on: old)
        guard redrawn else { return new == old }
        // PDFKit stores some anew, but copies a JPEG as it is or not at all.
        return new.map(\.size) == old.map(\.size)
            && Set(new.filter(\.isEncoded).map(\.digest)).isSubset(of: old.map(\.digest))
    }

    private struct Image: Equatable {
        let size: [Int]
        let digest: Data
        let isEncoded: Bool
    }

    private static func images(on page: PDFPage) -> [Image] {
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        guard let page = page.pageRef?.dictionary,
              CGPDFDictionaryGetDictionary(page, "Resources", &resources), let resources,
              CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return [] }
        var images: [Image] = []
        CGPDFDictionaryApplyBlock(objects, { _, value, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream),
                  name("Subtype", in: dictionary) == "Image" else { return true }
            autoreleasepool {
                var format = CGPDFDataFormat.raw
                let data = (CGPDFStreamCopyData(stream, &format) as Data?) ?? Data("undecoded".utf8)
                let size = ["Width", "Height"].map { key in
                    var number: CGPDFInteger = 0
                    CGPDFDictionaryGetInteger(dictionary, key, &number)
                    return number
                }
                images.append(Image(size: size, digest: Data(SHA256.hash(data: data)), isEncoded: format != .raw))
            }
            return true
        }, nil)
        return images.sorted { ($0.size + $0.digest.map(Int.init)).lexicographicallyPrecedes($1.size + $1.digest.map(Int.init)) }
    }

    private static func noteCount(_ page: PDFPage) -> Int {
        page.pageRef?.dictionary.flatMap(noteList).map(CGPDFArrayGetCount) ?? 0
    }

    private static func noteList(of page: CGPDFDictionaryRef) -> CGPDFArrayRef? {
        var notes: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(page, "Annots", &notes) ? notes : nil
    }

    private static func notes(in list: CGPDFArrayRef) -> [CGPDFDictionaryRef] {
        (0..<CGPDFArrayGetCount(list)).compactMap { index in
            var note: CGPDFDictionaryRef?
            return CGPDFArrayGetDictionary(list, index, &note) ? note : nil
        }
    }

    private static func name(_ key: String, in dictionary: CGPDFDictionaryRef) -> String? {
        var name: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &name), let name else { return nil }
        return String(cString: name)
    }
}

// MARK: - Reading what a file says about itself

extension LockedPDF {

    /// What in `document` copying it page by page would leave behind, or break.
    private static func parts(of document: PDFDocument) -> [Part] {
        var parts = Set(entries(of: document).map(\.part))
        // Pages may share one list of notes, so that reading it for each would never end.
        var seen: Set<CGPDFArrayRef> = []
        for index in 0..<document.pageCount {
            autoreleasepool {
                if let list = document.page(at: index)?.pageRef?.dictionary.flatMap(noteList),
                   seen.insert(list).inserted {
                    parts.formUnion(notes(in: list).filter { !isPlainWebLink($0) }.map(part))
                }
            }
        }
        return Part.allCases.filter(parts.contains)
    }

    /// An entry of the catalog or of a page that PDFKit may drop.
    private struct Entry: Hashable {
        let part: Part
        let name: String
    }

    private static func entries(of document: PDFDocument) -> Set<Entry> {
        guard let catalog = document.documentRef?.catalog else { return [Entry(part: .other, name: "")] }
        var entries: Set<Entry> = []
        for key in keys(of: catalog) {
            var value: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(catalog, key, &value)
            let within = value.map(keys) ?? []
            switch key {
            case "AcroForm":
                // Many files carry the empty shell of a form.
                var fields: CGPDFArrayRef?
                if let value, CGPDFDictionaryGetArray(value, "Fields", &fields), let fields,
                   CGPDFArrayGetCount(fields) == 0, !within.contains("XFA") { continue }
                let count = fields.map(CGPDFArrayGetCount) ?? 0
                entries.insert(Entry(part: .form, name: "\(count) fields"))
                for entry in within { entries.insert(Entry(part: .form, name: entry)) }
            case "Outlines":
                if value != nil, !within.contains("First") { continue }
                entries.insert(Entry(part: .bookmarks, name: key))
            case "Names":
                for name in within {
                    let part: Part = name == "EmbeddedFiles" ? .attachments : name == "Dests" ? .links : .other
                    entries.insert(Entry(part: part, name: "Names/\(name)"))
                }
            case "Collection", "AF": entries.insert(Entry(part: .attachments, name: key))
            case "Dests": entries.insert(Entry(part: .links, name: key))
            case "PageLabels": entries.insert(Entry(part: .pageNumbers, name: key))
            case "StructTreeRoot": entries.insert(Entry(part: .tags, name: key))
            case "OCProperties": entries.insert(Entry(part: .layers, name: key))
            case "OpenAction":
                // A place to open at, unless it is an action, which may be a script.
                if value != nil { entries.insert(Entry(part: .other, name: key)) }
            case "Type", "Pages", "Version", "Extensions", "PageMode", "PageLayout",
                 "ViewerPreferences", "Metadata": continue
            default: entries.insert(Entry(part: .other, name: key))
            }
        }
        for index in 0..<document.pageCount {
            autoreleasepool {
                let page = document.page(at: index)?.pageRef?.dictionary
                for key in page.map(keys) ?? ["unreadable"] where !keptPageKeys.contains(key) {
                    entries.insert(Entry(part: .other, name: "\(index)/\(key)"))
                }
            }
        }
        return entries
    }

    private static let keptPageKeys: Set<String> = [
        "Type", "Parent", "Resources", "Contents", "Annots", "Rotate", "LastModified", "Thumb",
        "Metadata", "Group", "StructParents", "Tabs", "MediaBox", "CropBox", "BleedBox", "TrimBox", "ArtBox",
    ]

    /// The only note known to survive a copy page by page: PDFKit writes the others anew without all
    /// they had.
    private static func isPlainWebLink(_ note: CGPDFDictionaryRef) -> Bool {
        let entries = keys(of: note)
        guard name("Subtype", in: note) == "Link", !entries.contains("Dest"), !entries.contains("AA") else { return false }
        guard entries.contains("A") else { return true }
        var action: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(note, "A", &action), let action else { return false }
        return name("S", in: action) == "URI" && !keys(of: action).contains("Next")
    }

    private static func part(of note: CGPDFDictionaryRef) -> Part {
        switch name("Subtype", in: note) {
        case "Link": return .links
        case "Widget": return .form
        case "FileAttachment": return .attachments
        default: return .notes
        }
    }

    private static func keys(of dictionary: CGPDFDictionaryRef) -> [String] {
        var keys: [String] = []
        CGPDFDictionaryApplyBlock(dictionary, { key, _, _ in
            keys.append(String(cString: key))
            return true
        }, nil)
        return keys
    }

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
            guard let trailer = lastTrailer(of: data, bytes) else { return .unreadable }
            switch PDFSyntax.dictLookup(of: "Encrypt", in: bytes, dictAt: trailer) {
            case .absent: return .absent
            case .unparseable: return .unreadable
            case .found(let value):
                guard let reference = PDFSyntax.parseRef(Array(bytes[value])) else {
                    return .found(lock(at: value.lowerBound, bytes) ?? Lock())
                }
                // An older version of the object, or bytes that only look like it, may say otherwise.
                let locks = locks(inObject: reference, of: data, bytes)
                guard let first = locks.first, locks.allSatisfy({ $0 == first }) else { return .found(Lock()) }
                return .found(first)
            }
        }
    }

    private static func mentionsEncryption(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return true }
        return data.range(of: Data("/Encrypt".utf8)) != nil
    }

    /// Where the dictionary starts that `startxref` leads to: a classic trailer, or the one of a
    /// cross-reference stream.
    private static func lastTrailer(of data: Data, _ bytes: UnsafeRawBufferPointer) -> Int? {
        guard let table = try? PDFWriter.lastStartxref(bytes), bytes.indices.contains(table) else { return nil }
        let start = PDFSyntax.skipSpace(bytes, from: table)
        if PDFSyntax.isKeyword(bytes, at: start, Array("xref".utf8)) {
            guard let trailer = data.range(of: Data("trailer".utf8), in: start..<data.count) else { return nil }
            return dictionary(after: trailer.upperBound, bytes)
        }
        guard let number = PDFSyntax.readToken(bytes, from: start), PDFSyntax.isInteger(number.bytes),
              let generation = PDFSyntax.readToken(bytes, from: number.end),
              PDFSyntax.isInteger(generation.bytes),
              let keyword = PDFSyntax.readToken(bytes, from: generation.end),
              keyword.bytes == Array("obj".utf8),
              let stream = dictionary(after: keyword.end, bytes),
              PDFSyntax.dictName(of: "Type", in: bytes, dictAt: stream) == "XRef" else { return nil }
        return stream
    }

    /// The lock in each version of the object with this number, or none when there are too many. The
    /// encryption dictionary may not be packed in an object stream (PDF 32000-1 §7.5.7).
    private static func locks(inObject reference: (num: Int, gen: Int), of data: Data,
                              _ bytes: UnsafeRawBufferPointer) -> [Lock] {
        let header = Data("\(reference.num) \(reference.gen) obj".utf8)
        var locks: [Lock] = []
        var versions = 0
        var from = 0
        while let match = data.range(of: header, in: from..<data.count) {
            from = match.upperBound
            guard PDFSyntax.isKeyword(bytes, at: match.lowerBound, Array(header)) else { continue }
            versions += 1
            guard versions <= maxVersions else { return [] }
            if let lock = lock(at: match.upperBound, bytes) { locks.append(lock) }
        }
        return locks
    }

    /// Bounds on a file that repeats the object, or never ends it: each version is read apart.
    private static let maxVersions = 16
    private static let maxDictionaryBytes = 16_384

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
        guard PDFSyntax.dictName(of: "Filter", in: bytes, dictAt: dictionary) == "Standard" else { return Lock() }
        return Lock(cipher: cipher(at: dictionary, bytes), allowed: limits(at: dictionary, bytes))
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

    /// What `/P` allows (PDF 32000-2 table 22).
    private static func limits(at dictionary: Int, _ bytes: UnsafeRawBufferPointer) -> CGPDFAccessPermissions? {
        guard let revision = PDFSyntax.dictInt(of: "R", in: bytes, dictAt: dictionary),
              let value = PDFSyntax.dictValue(of: "P", in: bytes, dictAt: dictionary),
              // Some writers leave out the sign.
              let flags = Int(String(decoding: bytes[value], as: UTF8.self)),
              (Int(Int32.min)...Int(UInt32.max)).contains(flags) else { return nil }
        func allows(_ bit: Int) -> Bool { flags & (1 << (bit - 1)) != 0 }
        // Before revision 3, a right with a later bit went with one of the first four.
        func allows(_ bit: Int, before: Int) -> Bool { allows(revision >= 3 ? bit : before) }

        var allowed: CGPDFAccessPermissions = []
        if allows(3) { allowed.insert(.allowsLowQualityPrinting) }
        if allows(3) && allows(12, before: 3) { allowed.insert(.allowsHighQualityPrinting) }
        if allows(4) { allowed.insert(.allowsDocumentChanges) }
        if allows(11, before: 4) { allowed.insert(.allowsDocumentAssembly) }
        if allows(5) { allowed.insert(.allowsContentCopying) }
        if allows(10, before: 5) { allowed.insert(.allowsContentAccessibility) }
        if allows(6) { allowed.insert(.allowsCommenting) }
        if allows(9, before: 6) { allowed.insert(.allowsFormFieldEntry) }
        return allowed
    }
}

extension LockedPDF: CustomReflectable {
    /// Printing or dumping a value lists its properties, and one of them is the password.
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
