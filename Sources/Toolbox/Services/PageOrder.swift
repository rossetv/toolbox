// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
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
    static func inPageOrder(_ url: URL, sample: Int? = nil) -> PDFDocument? {
        guard let document = PDFDocument(url: url) else { return nil }
        guard document.hasMisplacedPages(sample: sample) else { return document }
        guard let data = try? dataWithoutHints(url), let reread = PDFDocument(data: data),
              !reread.hasMisplacedPages(sample: sample) else { return nil }
        return reread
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
    func hasMisplacedPages(sample: Int? = nil) -> Bool {
        guard let expected = pageTreeLeaves() else { return false }
        let indices = PDFService.sampleIndices(count: pageCount, sample: sample ?? pageCount)
        return indices.contains { index in
            autoreleasepool { page(at: index)?.pageRef?.dictionary != expected[index] }
        }
    }

    /// Whether the page tree can be read and holds as many pages as PDFKit counts. When it does
    /// not, there may be pages that PDFKit never returns.
    var hasSoundPageTree: Bool { pageTreeLeaves() != nil }

    /// Whether the catalog makes the document a portfolio: a cover around its attached files.
    var isPortfolio: Bool {
        var collection: CGPDFDictionaryRef?
        guard let catalog = documentRef?.catalog else { return false }
        return CGPDFDictionaryGetDictionary(catalog, "Collection", &collection)
    }

    /// How many files are attached to the document as a whole (not through an annotation on a page).
    var attachedFileCount: Int {
        var names: CGPDFDictionaryRef?
        var files: CGPDFDictionaryRef?
        guard let catalog = documentRef?.catalog,
              CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &files), let files else { return 0 }
        var count = 0
        var seen: Set<CGPDFDictionaryRef> = []   // a damaged tree may hold itself
        var pending = [files]
        while let node = pending.popLast() {
            guard seen.insert(node).inserted else { continue }
            var entries: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Names", &entries), let entries {
                // Names and file specifications alternate.
                for index in stride(from: 1, to: CGPDFArrayGetCount(entries), by: 2) {
                    var specification: CGPDFDictionaryRef?
                    var contents: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(entries, index, &specification), let specification,
                       CGPDFDictionaryGetDictionary(specification, "EF", &contents) { count += 1 }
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
        return count
    }

    /// The page dictionaries in page-tree order, or nil when the tree is damaged. The same node may
    /// legally appear twice, so cycles are stopped by the limits, not by remembering nodes.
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
        guard collect(root, depth: 0), leaves.count == count else { return nil }
        return leaves
    }
}
