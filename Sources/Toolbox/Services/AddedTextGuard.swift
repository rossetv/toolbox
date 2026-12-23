// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import CryptoKit
import Foundation

/// Whether a PDF that was given text still holds all the source holds, as macOS reads both.
///
/// The writer keeps the source's bytes, but its new revision can lead readers away from some of
/// them: to an older catalog, a stale page, or past an object it did not know of. So both documents
/// are walked in step from the catalog and `/Info`, and everything is compared by value. A stream
/// is compared by its dictionary, `/Length` included, and never unpacked.
///
/// A page that was given text must differ, by our content stream at the end and our font in its
/// resources. Nothing else may, but the resources such a page shares show the font everywhere.
struct AddedTextGuard {

    /// Most dictionaries, arrays and streams walked. Core Graphics keeps each one it has read, about
    /// 3 KB for the pair, so without a ceiling the walk is a way to use up the memory.
    static let maxContainers = 1_000_000
    /// Most entries compared. A crafted file can have one large array compared many times over.
    static let maxValues = 20_000_000
    /// Most spent reading arrays in both files, each read costing its length squared: before macOS 26
    /// an entry takes longer to read the further in it is, and this stops at about a minute.
    static var maxArrayWork: Int {
        if #available(macOS 26, *) { return .max }
        return 40_000_000_000
    }

    /// A page that was given text.
    struct Page {
        /// The page as it was found in the source, to hold the page tree to.
        let source: CGPDFDictionaryRef
        /// The digest of the content that draws its text.
        let text: SHA256.Digest
    }

    private struct Pair<Reference: Hashable>: Hashable {
        let source: Reference
        let result: Reference
    }

    private enum Container {
        case dictionary(CGPDFDictionaryRef?, CGPDFDictionaryRef)
        case array(CGPDFArrayRef, CGPDFArrayRef)
    }

    private var pending: [Container] = []
    private var seen: Set<Pair<CGPDFDictionaryRef>> = []
    private var seenArrays: Set<Pair<CGPDFArrayRef>> = []
    private var valuesLeft = maxValues
    private var arrayWorkLeft: Int
    private let containerLimit: Int
    /// The name our font has.
    private let font: String
    /// The resources of the pages that were given text, and the fonts in them.
    private var grownResources: Set<Pair<CGPDFDictionaryRef>> = []
    private var grownFonts: Set<Pair<CGPDFDictionaryRef>> = []

    private init(font: String, containerLimit: Int, maxArrayWork: Int) {
        self.font = font
        self.containerLimit = containerLimit
        arrayWorkLeft = maxArrayWork
    }

    /// - Parameters:
    ///   - pages: the pages that were given text, by their place in the document.
    ///   - font: the name of the font in their resources.
    static func isWhole(_ result: CGPDFDocument, addedTo source: CGPDFDocument, pages: [Int: Page],
                        font: String, maxContainers: Int = maxContainers,
                        maxArrayWork: Int = maxArrayWork) -> Bool {
        var walk = AddedTextGuard(font: font, containerLimit: maxContainers, maxArrayWork: maxArrayWork)
        guard let before = source.catalog, let after = result.catalog,
              let leavesBefore = walk.leaves(under: before), let leavesAfter = walk.leaves(under: after),
              leavesBefore.count == leavesAfter.count else { return false }

        // The pages with text come first: what they share must be known before anything reaches it.
        for (index, page) in pages.sorted(by: { $0.key < $1.key }) {
            guard leavesBefore.indices.contains(index), leavesBefore[index] == page.source,
                  walk.admitText(on: leavesAfter[index], of: page.source, text: page.text) else {
                return false
            }
        }
        switch (source.info, result.info) {
        case (nil, nil): break
        case let (before?, after?): guard walk.queue(before, after) else { return false }
        default: return false
        }
        return walk.queue(before, after) && walk.run()
    }

    private var hasRoom: Bool { seen.count + seenArrays.count <= containerLimit }

    /// Takes what reading an array of `count` entries from one file costs from `left`. Call it
    /// before the read: false, with nothing taken, when there is not that much left.
    static func canRead(_ count: Int, within left: inout Int) -> Bool {
        let (work, overflow) = count.multipliedReportingOverflow(by: count)
        guard !overflow, work <= left else { return false }
        left -= work
        return true
    }

    /// Leaves a pair for `run`, once however many times it is reached. False past the limit.
    private mutating func queue(_ before: CGPDFDictionaryRef, _ after: CGPDFDictionaryRef) -> Bool {
        if seen.insert(Pair(source: before, result: after)).inserted { pending.append(.dictionary(before, after)) }
        return hasRoom
    }

    private mutating func queue(_ before: CGPDFArrayRef, _ after: CGPDFArrayRef) -> Bool {
        if seenArrays.insert(Pair(source: before, result: after)).inserted { pending.append(.array(before, after)) }
        return hasRoom
    }

    private mutating func run() -> Bool {
        while let next = pending.popLast() {
            switch next {
            case let .dictionary(before, after):
                guard compare(before, after) else { return false }
            case let .array(before, after):
                let count = CGPDFArrayGetCount(before)
                // Both files' arrays are read.
                guard CGPDFArrayGetCount(after) == count, Self.canRead(count, within: &arrayWorkLeft),
                      Self.canRead(count, within: &arrayWorkLeft),
                      compare(before, after, count: count) else { return false }
            }
        }
        return true
    }

    // MARK: - Pages with text

    /// Compares one page that was given text with its source, and notes the resources it may add to.
    private mutating func admitText(on after: CGPDFDictionaryRef, of before: CGPDFDictionaryRef,
                                    text: SHA256.Digest) -> Bool {
        // The same page can stand in the tree twice.
        guard seen.insert(Pair(source: before, result: after)).inserted else { return true }
        guard compare(before, after, except: ["Contents", "Resources"]),
              contents(of: after, are: before, plus: text) else { return false }

        let resourcesBefore = Self.resources(of: before)
        guard let resourcesAfter = Self.resources(of: after),
              let fontsAfter = Self.dictionary("Font", in: resourcesAfter),
              let added = Self.dictionary(font, in: fontsAfter),
              Self.isOurFont(added) else { return false }
        let fontsBefore = resourcesBefore.flatMap { Self.dictionary("Font", in: $0) }
        if let resourcesBefore {
            grownResources.insert(Pair(source: resourcesBefore, result: resourcesAfter))
        }
        if let fontsBefore { grownFonts.insert(Pair(source: fontsBefore, result: fontsAfter)) }
        // A page's own copy of what it inherited is reached from nowhere else.
        if let resourcesBefore { return queue(resourcesBefore, resourcesAfter) }
        pending.append(.dictionary(nil, resourcesAfter))
        return true
    }

    private mutating func contents(of after: CGPDFDictionaryRef, are before: CGPDFDictionaryRef,
                                   plus text: SHA256.Digest) -> Bool {
        var streams: [CGPDFObjectRef] = []
        var object: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(before, "Contents", &object), let object {
            var array: CGPDFArrayRef?
            if CGPDFObjectGetValue(object, .array, &array), let array {
                let count = CGPDFArrayGetCount(array)
                guard Self.canRead(count, within: &arrayWorkLeft) else { return false }
                for index in 0..<count {
                    var stream: CGPDFObjectRef?
                    guard CGPDFArrayGetObject(array, index, &stream), let stream else { return false }
                    streams.append(stream)
                }
            } else {
                streams = [object]
            }
        }
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(after, "Contents", &array), let array,
              CGPDFArrayGetCount(array) == streams.count + 1,
              Self.canRead(streams.count + 1, within: &arrayWorkLeft) else { return false }
        for (index, stream) in streams.enumerated() {
            var kept: CGPDFObjectRef?
            guard CGPDFArrayGetObject(array, index, &kept), let kept,
                  isSame(stream, kept) else { return false }
        }
        // Ours says only how long it is, so there is nothing to unpack in reading it.
        var added: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFArrayGetStream(array, streams.count, &added), let added,
              let dictionary = CGPDFStreamGetDictionary(added), CGPDFDictionaryGetCount(dictionary) == 1,
              let data = CGPDFStreamCopyData(added, &format) else { return false }
        return SHA256.hash(data: data as Data) == text
    }

    private static func isOurFont(_ font: CGPDFDictionaryRef) -> Bool {
        let entries = ["Type": "Font", "Subtype": "Type1", "BaseFont": "Helvetica",
                       "Encoding": "WinAnsiEncoding"]
        return CGPDFDictionaryGetCount(font) == entries.count && entries.allSatisfy { key, value in
            var name: UnsafePointer<CChar>?
            return CGPDFDictionaryGetName(font, key, &name) && name.map { String(cString: $0) } == value
        }
    }

    // MARK: - Comparing

    /// Every entry of `before` must be in `after`, and nothing more than a page with text brings.
    private mutating func compare(_ before: CGPDFDictionaryRef?, _ after: CGPDFDictionaryRef,
                                  except: Set<String> = []) -> Bool {
        var known: Set<String> = []
        for (key, value) in before.map(Self.entries) ?? [] {
            known.insert(key)
            guard !except.contains(key) else { continue }
            var kept: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(after, key, &kept), let kept {
                guard isSame(value, kept) else { return false }
            } else if CGPDFObjectGetType(value) != .null {
                return false
            }
        }
        let pair = before.map { Pair(source: $0, result: after) }
        return Self.entries(after).allSatisfy { key, value in
            if known.contains(key) || except.contains(key) || CGPDFObjectGetType(value) == .null { return true }
            // `admitText` has looked at the font itself.
            if let pair, grownFonts.contains(pair) { return key == font }
            // Resources with no source of their own are the ones a page got for our font.
            guard key == "Font", pair.map(grownResources.contains) ?? true,
                  let fonts = Self.dictionary(key, in: after) else { return false }
            return Self.entries(fonts).map(\.key) == [font]
        }
    }

    private mutating func compare(_ before: CGPDFArrayRef, _ after: CGPDFArrayRef, count: Int) -> Bool {
        for index in 0..<count {
            var value: CGPDFObjectRef?, kept: CGPDFObjectRef?
            let found = CGPDFArrayGetObject(before, index, &value)
            guard CGPDFArrayGetObject(after, index, &kept) == found else { return false }
            if let value, let kept, !isSame(value, kept) { return false }
        }
        return true
    }

    /// Compares two values, leaving what is inside them for later.
    private mutating func isSame(_ before: CGPDFObjectRef, _ after: CGPDFObjectRef) -> Bool {
        valuesLeft -= 1
        let type = CGPDFObjectGetType(before)
        guard valuesLeft > 0, CGPDFObjectGetType(after) == type else { return false }

        func both<Value>(_ empty: Value) -> (Value, Value)? {
            var first = empty, second = empty
            guard CGPDFObjectGetValue(before, type, &first),
                  CGPDFObjectGetValue(after, type, &second) else { return nil }
            return (first, second)
        }
        switch type {
        case .null:
            return true
        case .boolean:
            return both(CGPDFBoolean(0)).map { $0.0 == $0.1 } ?? false
        case .integer:
            return both(CGPDFInteger(0)).map { $0.0 == $0.1 } ?? false
        case .real:
            return both(CGPDFReal(0)).map { $0.0 == $0.1 } ?? false
        case .name:
            guard case let (first?, second?)? = both(UnsafePointer<CChar>?.none) else { return false }
            return strcmp(first, second) == 0
        case .string:
            guard case let (first?, second?)? = both(CGPDFStringRef?.none) else { return false }
            let length = CGPDFStringGetLength(first)
            guard CGPDFStringGetLength(second) == length else { return false }
            guard length > 0 else { return true }
            guard let bytes = CGPDFStringGetBytePtr(first),
                  let kept = CGPDFStringGetBytePtr(second) else { return false }
            return memcmp(bytes, kept, length) == 0
        case .array:
            guard case let (first?, second?)? = both(CGPDFArrayRef?.none) else { return false }
            return queue(first, second)
        case .dictionary:
            guard case let (first?, second?)? = both(CGPDFDictionaryRef?.none) else { return false }
            return queue(first, second)
        case .stream:
            guard case let (first?, second?)? = both(CGPDFStreamRef?.none),
                  let before = CGPDFStreamGetDictionary(first),
                  let after = CGPDFStreamGetDictionary(second) else { return false }
            return queue(before, after)
        @unknown default:
            return false
        }
    }

    // MARK: - Reading

    private static func entries(_ dictionary: CGPDFDictionaryRef) -> [(key: String, value: CGPDFObjectRef)] {
        var entries: [(key: String, value: CGPDFObjectRef)] = []
        CGPDFDictionaryApplyBlock(dictionary, { key, value, _ in
            entries.append((String(cString: key), value))
            return true
        }, nil)
        return entries
    }

    private static func dictionary(_ key: String, in parent: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var dictionary: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(parent, key, &dictionary) ? dictionary : nil
    }

    /// The page's own resources, or those it inherits.
    private static func resources(of page: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var node = page
        for _ in 0..<PDFWriter.maxPageTreeDepth {
            if let resources = dictionary("Resources", in: node) { return resources }
            guard let parent = dictionary("Parent", in: node) else { return nil }
            node = parent
        }
        return nil
    }

    /// The pages in page-tree order, or nil when the tree cannot be read. The same node may legally
    /// stand in it twice, so a tree that holds itself is stopped by the limit.
    private mutating func leaves(under catalog: CGPDFDictionaryRef) -> [CGPDFDictionaryRef]? {
        guard let root = Self.dictionary("Pages", in: catalog) else { return nil }
        var leaves: [CGPDFDictionaryRef] = []
        var pending = [root]
        var nodes = 1
        while let node = pending.popLast() {
            var kids: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(node, "Kids", &kids), let kids else {
                var type: UnsafePointer<CChar>?
                // An empty group is no page. A page is not required to say that it is one.
                if CGPDFDictionaryGetName(node, "Type", &type), let type, strcmp(type, "Pages") == 0 { continue }
                leaves.append(node)
                continue
            }
            let count = CGPDFArrayGetCount(kids)
            nodes += count
            guard nodes <= Self.maxContainers, Self.canRead(count, within: &arrayWorkLeft) else { return nil }
            for index in (0..<count).reversed() {
                var kid: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(kids, index, &kid), let kid else { return nil }
                pending.append(kid)
            }
        }
        return leaves
    }
}
