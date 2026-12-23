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

/// PDFKit trusts the hint table of a "fast web view" (linearised) file, and Ghostscript can write a
/// wrong one. `page(at:)` then returns one page twice and never returns another, although the file
/// holds them all. Reading such a document page by page loses a page, so anything that carries the
/// pages of a user's file into a result opens it through `inPageOrder(_:sample:)`.
extension PDFDocument {

    /// The document at `url` with every page at its own index, or nil when it cannot be opened or
    /// PDFKit cannot be made to read it in order. The file itself is never written to.
    ///
    /// - Parameter sample: check only the pages `PDFService.sampleIndices` picks for this sample
    ///   size, for a caller that reads no others. Looking up every page of a long document is slow.
    /// - Parameter page: check only the page at this index.
    static func inPageOrder(_ url: URL, sample: Int? = nil, page: Int? = nil) -> PDFDocument? {
        guard let document = PDFDocument(url: url) else { return nil }
        guard document.hasMisplacedPages(sample: sample, page: page) else { return document }
        guard let data = try? dataWithoutHints(url), let reread = PDFDocument(data: data),
              !reread.hasMisplacedPages(sample: sample, page: page) else { return nil }
        return reread
    }

    /// Whether the file may hold a hint table, which only a linearised one does. It says so in its
    /// first object, and still does after something was appended to it.
    static func isLinearised(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 1024) else { return false }
        return head.range(of: Data("/Linearized".utf8)) != nil
    }

    /// The file's bytes plus one newline. A linearised file states its own length, so readers
    /// ignore the hint table of one that has grown and walk the page tree instead.
    static func dataWithoutHints(_ url: URL) throws -> Data {
        var data = try Data(contentsOf: url)
        data.append(0x0A)
        return data
    }

    /// Whether PDFKit returns, at any checked index, another page than the page tree holds there.
    /// False when the tree cannot be read, or disagrees with PDFKit on the number of pages: there
    /// is then nothing sound to compare with.
    func hasMisplacedPages(sample: Int? = nil, page only: Int? = nil) -> Bool {
        guard let expected = pageTreeLeaves(), expected.count == pageCount else { return false }
        let indices = only.map { [$0] }
            ?? PDFService.sampleIndices(count: pageCount, sample: sample ?? pageCount)
        return indices.filter(expected.indices.contains).contains { index in
            autoreleasepool { page(at: index)?.pageRef?.dictionary != expected[index] }
        }
    }

    /// Whether the page tree can be read and holds as many pages as PDFKit counts. When it does
    /// not, there may be pages that PDFKit never returns.
    var hasSoundPageTree: Bool { pageTreeLeaves()?.count == pageCount }

    /// Whether the page tree holds pages beyond those PDFKit counts, and so never returns.
    var holdsUncountedPages: Bool { (pageTreeLeaves()?.count ?? 0) > pageCount }

    /// Whether the catalog makes the document a portfolio: a cover around its attached files.
    var isPortfolio: Bool {
        var collection: CGPDFDictionaryRef?
        guard let catalog = documentRef?.catalog else { return false }
        return CGPDFDictionaryGetDictionary(catalog, "Collection", &collection)
    }

    /// How many files are attached to the document as a whole (not through a page or anything on it).
    var attachedFileCount: Int {
        Self.holdingFiles(fileSpecifications)
    }

    private static func holdingFiles(_ specifications: [CGPDFDictionaryRef]) -> Int {
        specifications.filter { !fileStreams(of: $0).isEmpty }.count
    }

    /// False when an attached file is larger than `keepsAttachedFiles` will compare.
    func canCompareAttachedFiles(largest: Int = largestComparedFile) -> Bool {
        attachedFileDigests(largest: largest) != nil
    }

    static var largestComparedFile: Int { 200_000_000 }

    /// Whether every file attached to `source`, as a whole, as a note on a page or by association with
    /// any object but a tag, is in this document byte for byte. Ghostscript can cut one short, or drop it, and
    /// still report success.
    ///
    /// - Parameter largest: comparing a file holds all of it in memory, so one that unpacks to more
    ///   bytes than this counts as not kept.
    func keepsAttachedFiles(of source: PDFDocument, largest: Int = largestComparedFile) -> Bool {
        // Only the listed ones are counted: a file can be associated as well, by an entry of its own, and
        // is whole when its contents are here.
        guard Self.holdingFiles(listedSpecifications) >= Self.holdingFiles(source.listedSpecifications),
              let expected = source.attachedFileDigests(largest: largest) else { return false }
        return expected.isEmpty
            || attachedFileDigests(largest: largest).map(expected.isSubset) == true
    }

    /// One digest for each different attached file, read one at a time as they can be large. Nil
    /// when one is larger than `largest`.
    private func attachedFileDigests(largest: Int) -> Set<Data>? {
        var digests: Set<Data> = []
        var seen: Set<CGPDFStreamRef> = []
        for stream in (listedSpecifications + noteSpecifications + associatedSpecifications).flatMap(Self.fileStreams)
        where seen.insert(stream).inserted {
            let small = autoreleasepool { () -> Bool in
                // The size the file states, where it does, saves unpacking one that is too large.
                let dictionary = CGPDFStreamGetDictionary(stream)
                var parameters: CGPDFDictionaryRef?
                var stated: CGPDFInteger = 0
                if let dictionary, CGPDFDictionaryGetDictionary(dictionary, "Params", &parameters),
                   let parameters, CGPDFDictionaryGetInteger(parameters, "Size", &stated),
                   stated > largest {
                    return false
                }
                var format = CGPDFDataFormat.raw
                if let data = CGPDFStreamCopyData(stream, &format) {
                    guard CFDataGetLength(data) <= largest else { return false }
                    digests.insert(Data(SHA256.hash(data: data as Data)))
                } else {
                    // Core Graphics cannot decode it, so only its stored length can be compared.
                    var length: CGPDFInteger = 0
                    if let dictionary {
                        CGPDFDictionaryGetInteger(dictionary, "Length", &length)
                    }
                    digests.insert(Data("undecoded \(length)".utf8))
                }
                return true
            }
            guard small else { return nil }
        }
        return digests
    }

    /// The file specifications of the document as a whole, each once.
    private var fileSpecifications: [CGPDFDictionaryRef] {
        let listed = listedSpecifications
        var seen = Set(listed)
        // Those the catalogue associates with the document need not be listed among its attached files.
        let associated = documentRef?.catalog.map { Self.specifications(in: $0, key: "AF") } ?? []
        return listed + associated.filter { seen.insert($0).inserted }
    }

    /// Those associated with any object: the catalogue, a page, an image and so on. Not with a tag, as
    /// compressing drops the tags as a whole, and reading those of a long document takes much memory.
    private var associatedSpecifications: [CGPDFDictionaryRef] {
        guard let catalog = documentRef?.catalog else { return [] }
        var specifications: [CGPDFDictionaryRef] = []
        // Objects refer back to each other, so each is read once. A list of what is left to read, as
        // recursion could run out of stack.
        var seenDictionaries: Set<CGPDFDictionaryRef> = [catalog]
        var seenArrays: Set<CGPDFArrayRef> = []
        var dictionaries = [catalog]
        var arrays: [CGPDFArrayRef] = []
        var tags: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "StructTreeRoot", &tags), let tags { seenDictionaries.insert(tags) }

        func add(_ value: CGPDFObjectRef) {
            switch CGPDFObjectGetType(value) {
            case .dictionary:
                var dictionary: CGPDFDictionaryRef?
                if CGPDFObjectGetValue(value, .dictionary, &dictionary), let dictionary,
                   seenDictionaries.insert(dictionary).inserted { dictionaries.append(dictionary) }
            case .stream:
                var stream: CGPDFStreamRef?
                if CGPDFObjectGetValue(value, .stream, &stream), let stream,
                   let dictionary = CGPDFStreamGetDictionary(stream),
                   seenDictionaries.insert(dictionary).inserted { dictionaries.append(dictionary) }
            case .array:
                var array: CGPDFArrayRef?
                if CGPDFObjectGetValue(value, .array, &array), let array,
                   seenArrays.insert(array).inserted { arrays.append(array) }
            default:
                break
            }
        }
        while true {
            if let dictionary = dictionaries.popLast() {
                // A bookmark or a link can lead to a tag past the root.
                if let tags, Self.isTag(dictionary, under: tags) { continue }
                CGPDFDictionaryApplyBlock(dictionary, { key, value, _ -> Bool in
                    // The second is for a stretch of a page's content.
                    if strcmp(key, "AF") == 0 || strcmp(key, "MCAF") == 0 {
                        specifications += Self.specifications(in: dictionary, key: String(cString: key))
                    }
                    add(value)
                    return true
                }, nil)
            } else if let array = arrays.popLast() {
                CGPDFArrayApplyBlock(array, { _, value, _ -> Bool in
                    add(value)
                    return true
                }, nil)
            } else {
                return specifications
            }
        }
    }

    /// Whether `dictionary` is a tag: its parents, one after another, end at `root`.
    private static func isTag(_ dictionary: CGPDFDictionaryRef, under root: CGPDFDictionaryRef) -> Bool {
        var node = dictionary
        for _ in 0..<1000 {   // damaged ones may be their own parents
            var parent: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(node, "P", &parent), let parent else { return false }
            if parent == root { return true }
            node = parent
        }
        return false
    }

    /// The file specifications `dictionary` has under `key`: one, or a list.
    private static func specifications(in dictionary: CGPDFDictionaryRef, key: String) -> [CGPDFDictionaryRef] {
        var single: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, key, &single), let single { return [single] }
        var several: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, key, &several), let several else { return [] }
        return (0..<CGPDFArrayGetCount(several)).compactMap { index in
            var specification: CGPDFDictionaryRef?
            return CGPDFArrayGetDictionary(several, index, &specification) ? specification : nil
        }
    }

    /// Those in the list of attached files.
    private var listedSpecifications: [CGPDFDictionaryRef] {
        var names: CGPDFDictionaryRef?
        var files: CGPDFDictionaryRef?
        guard let catalog = documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &files), let files else { return [] }
        var specifications: [CGPDFDictionaryRef] = []
        var seen: Set<CGPDFDictionaryRef> = []   // a damaged tree may hold itself
        var pending = [files]
        while let node = pending.popLast() {
            guard seen.insert(node).inserted else { continue }
            var entries: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Names", &entries), let entries {
                // Names and file specifications alternate.
                for index in stride(from: 1, to: CGPDFArrayGetCount(entries), by: 2) {
                    var specification: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(entries, index, &specification), let specification {
                        specifications.append(specification)
                    }
                }
            }
            var kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Kids", &kids), let kids {
                for index in 0..<CGPDFArrayGetCount(kids) {
                    var kid: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(kids, index, &kid), let kid { pending.append(kid) }
                }
            }
        }
        return specifications
    }

    /// The file specifications of the attachment notes on the pages.
    private var noteSpecifications: [CGPDFDictionaryRef] {
        // Looking each page up by its number is slow in a long flat tree, so the tree is walked once.
        // The lookup is left for a tree that disagrees with the page count.
        let leaves = pageTreeLeaves()
        let pages = leaves?.count == pageCount ? leaves ?? [] : (0..<pageCount).compactMap {
            documentRef?.page(at: $0 + 1)?.dictionary
        }
        var specifications: [CGPDFDictionaryRef] = []
        for page in pages {
            var notes: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(page, "Annots", &notes), let notes else { continue }
            for index in 0..<CGPDFArrayGetCount(notes) {
                var note: CGPDFDictionaryRef?
                var specification: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(notes, index, &note), let note,
                   CGPDFDictionaryGetDictionary(note, "FS", &specification), let specification {
                    specifications.append(specification)
                }
            }
        }
        return specifications
    }

    /// The files a specification holds. An entry pointing at nothing holds none.
    private static func fileStreams(of specification: CGPDFDictionaryRef) -> [CGPDFStreamRef] {
        var contents: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(specification, "EF", &contents), let contents else { return [] }
        return ["F", "UF", "Unix", "Mac", "DOS"].compactMap { key in
            var stream: CGPDFStreamRef?
            return CGPDFDictionaryGetStream(contents, key, &stream) ? stream : nil
        }
    }

    /// The page dictionaries in page-tree order, or nil when the tree cannot be read. It stops at the
    /// first page beyond `pageCount`, so a longer result means the tree holds more. The same node
    /// may legally appear twice, so cycles are stopped by the limits, not by remembering nodes.
    private func pageTreeLeaves() -> [CGPDFDictionaryRef]? {
        let count = pageCount
        var root: CGPDFDictionaryRef?
        guard let catalog = documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "Pages", &root), let root else { return nil }

        var leaves: [CGPDFDictionaryRef] = []
        leaves.reserveCapacity(count)
        var visitsLeft = 1_000_000

        func collect(_ node: CGPDFDictionaryRef, depth: Int) -> Bool {
            visitsLeft -= 1
            guard visitsLeft > 0, depth < 100 else { return false }
            var kids: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(node, "Kids", &kids), let kids else {
                var type: UnsafePointer<Int8>?
                // An empty group is no page. A page is not required to say that it is one.
                if CGPDFDictionaryGetName(node, "Type", &type), let type, strcmp(type, "Pages") == 0 {
                    return true
                }
                leaves.append(node)
                return leaves.count <= count
            }
            for index in 0..<CGPDFArrayGetCount(kids) {
                var kid: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(kids, index, &kid), let kid,
                      collect(kid, depth: depth + 1) else { return false }
            }
            return true
        }
        guard collect(root, depth: 0) || leaves.count > count else { return nil }
        return leaves
    }
}
