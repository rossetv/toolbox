// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import PDFKit

/// What a document says about itself beside its pages' pictures, for a file rebuilt from it: its
/// title and other information, language, page labels, opening view, viewer preferences, and trim,
/// bleed and art boxes.
///
/// Only names, numbers and strings are copied, never an object of the old file. Of the actions a file
/// can run when it is opened, only going to a page is kept.
struct SourceDetails {
    /// The body of the information dictionary, nil when there is nothing in it.
    let information: String?
    /// For each page, the entries of its dictionary.
    let pageEntries: [String]
    private let catalogEntries: String
    private let opening: (page: Int, view: String)?

    init(of document: PDFDocument) {
        let source = document.documentRef
        let pages = (0..<document.pageCount).map { source?.page(at: $0 + 1) }
        pageEntries = pages.map { $0.map(Self.boxes) ?? "" }
        information = source?.info.flatMap(Self.information)
        let catalog = source?.catalog
        catalogEntries = catalog.map { Self.labels($0, pageCount: pages.count) + Self.view($0) + Self.declarations($0) } ?? ""
        opening = catalog.flatMap { Self.opening($0, pages: pages) }
    }

    /// The catalogue's entries, once each page's object has its number in the new file.
    func catalog(pageObjects: [Int]) -> String {
        guard let opening, pageObjects.indices.contains(opening.page) else { return catalogEntries }
        return catalogEntries + " /OpenAction [\(pageObjects[opening.page]) 0 R \(opening.view)]"
    }

    /// The PostScript that gives Ghostscript's result what Ghostscript itself drops: the language and the
    /// viewer preferences. Nil when `document` has neither.
    static func postScript(for document: PDFDocument) -> String? {
        let entries = document.documentRef?.catalog.map(declarations) ?? ""
        return entries.isEmpty ? nil : "[{Catalog} <<\(entries) >> /PUT pdfmark"
    }

    // MARK: - Pages

    private static func boxes(of page: CGPDFPage) -> String {
        let boxes: [(String, CGPDFBox)] = [("TrimBox", .trimBox), ("BleedBox", .bleedBox), ("ArtBox", .artBox)]
        return boxes.map { key, box in
            var corners: CGPDFArrayRef?
            guard let dictionary = page.dictionary, CGPDFDictionaryGetArray(dictionary, key, &corners) else { return "" }
            let place = CompressEngine.turned(page.getBoxRect(box), on: page.getBoxRect(.mediaBox),
                                              by: Int(page.rotationAngle))
            let numbers = [place.minX, place.minY, place.maxX, place.maxY]
            guard numbers.allSatisfy(\.isFinite) else { return "" }
            return " /\(key) [\(numbers.map(number).joined(separator: " "))]"
        }.joined()
    }

    // MARK: - Information

    private static func information(_ dictionary: CGPDFDictionaryRef) -> String? {
        var entries: [String] = []
        var changed: CGPDFObjectRef?
        CGPDFDictionaryApplyBlock(dictionary, { key, value, _ in
            var text: CGPDFStringRef?
            var word: UnsafePointer<CChar>?
            if strcmp(key, "ModDate") == 0 { return true }
            if CGPDFObjectGetValue(value, .string, &text), let text {
                entries.append("\(name(key)) \(string(text))")
            } else if CGPDFObjectGetValue(value, .name, &word), let word {
                entries.append("\(name(key)) \(name(word))")
            }
            return true
        }, nil)
        // The file is made now, so it cannot have been changed last when its source was.
        if CGPDFDictionaryGetObject(dictionary, "ModDate", &changed) { entries.append("/ModDate (\(now()))") }
        return entries.isEmpty ? nil : "<< \(entries.sorted().joined(separator: " ")) >>"
    }

    private static func now() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "'D:'yyyyMMddHHmmss'Z'"
        return format.string(from: Date())
    }

    // MARK: - Page labels

    private static func labels(_ catalog: CGPDFDictionaryRef, pageCount: Int) -> String {
        var tree: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "PageLabels", &tree), let tree else { return "" }
        var labels: [Int: String] = [:]
        // Backwards, so that the label which counts for a page comes first and no other is written out.
        for leaf in leaves(of: tree, key: "Nums").reversed() {
            for index in stride(from: 0, to: CGPDFArrayGetCount(leaf) - 1, by: 2).reversed() {
                var page: CGPDFInteger = 0
                var label: CGPDFDictionaryRef?
                guard CGPDFArrayGetInteger(leaf, index, &page), (0..<pageCount).contains(page), labels[page] == nil,
                      CGPDFArrayGetDictionary(leaf, index + 1, &label), let label else { continue }
                var entries = ""
                if let style = word(label, "S", of: ["D", "R", "r", "A", "a"]) { entries += " /S /\(style)" }
                var prefix: CGPDFStringRef?
                if CGPDFDictionaryGetString(label, "P", &prefix), let prefix { entries += " /P \(string(prefix))" }
                var start: CGPDFInteger = 0
                if CGPDFDictionaryGetInteger(label, "St", &start), start >= 1 { entries += " /St \(start)" }
                labels[page] = "<<\(entries) >>"
            }
        }
        guard !labels.isEmpty else { return "" }
        let sorted = labels.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        return " /PageLabels << /Nums [\(sorted.joined(separator: " "))] >>"
    }

    // MARK: - Opening view

    private static func view(_ catalog: CGPDFDictionaryRef) -> String {
        var entries = ""
        if let mode = word(catalog, "PageMode", of: ["UseNone", "UseOutlines", "UseThumbs", "FullScreen", "UseOC",
                                                     "UseAttachments"]) {
            entries += " /PageMode /\(mode)"
        }
        if let layout = word(catalog, "PageLayout", of: ["SinglePage", "OneColumn", "TwoColumnLeft", "TwoColumnRight",
                                                         "TwoPageLeft", "TwoPageRight"]) {
            entries += " /PageLayout /\(layout)"
        }
        return entries
    }

    // MARK: - Language and viewer preferences

    /// Longer than any real language tag, also in two-byte characters.
    private static let longestLanguage = 100

    /// This text also goes into a PostScript program, so nothing of the file is in it but the language in
    /// hexadecimal, and words from the lists here.
    private static func declarations(_ catalog: CGPDFDictionaryRef) -> String {
        var entries = ""
        var language: CGPDFStringRef?
        if CGPDFDictionaryGetString(catalog, "Lang", &language), let language,
           (1...longestLanguage).contains(CGPDFStringGetLength(language)) {
            entries += " /Lang \(string(language))"
        }
        var preferences: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "ViewerPreferences", &preferences), let preferences else { return entries }
        var kept = ""
        for key in ["HideToolbar", "HideMenubar", "HideWindowUI", "FitWindow", "CenterWindow", "DisplayDocTitle",
                    "PickTrayByPDFSize"] {
            var isOn: CGPDFBoolean = 0
            if CGPDFDictionaryGetBoolean(preferences, key, &isOn) { kept += " /\(key) \(isOn != 0)" }
        }
        let words: [(key: String, allowed: Set<String>)] = [
            ("NonFullScreenPageMode", ["UseNone", "UseOutlines", "UseThumbs", "UseOC"]),
            ("Direction", ["L2R", "R2L"]),
            ("PrintScaling", ["None", "AppDefault"]),
            ("Duplex", ["Simplex", "DuplexFlipShortEdge", "DuplexFlipLongEdge"]),
        ]
        for (key, allowed) in words {
            if let word = word(preferences, key, of: allowed) { kept += " /\(key) /\(word)" }
        }
        return kept.isEmpty ? entries : entries + " /ViewerPreferences <<\(kept) >>"
    }

    private static func opening(_ catalog: CGPDFDictionaryRef, pages: [CGPDFPage?]) -> (page: Int, view: String)? {
        var place: CGPDFObjectRef?
        var action: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "OpenAction", &action), let action {
            guard word(action, "S", of: ["GoTo"]) != nil,
                  CGPDFDictionaryGetObject(action, "D", &place) else { return nil }
        } else {
            guard CGPDFDictionaryGetObject(catalog, "OpenAction", &place) else { return nil }
        }
        guard let target = place.flatMap({ destination($0, in: catalog) }) else { return nil }

        var dictionary: CGPDFDictionaryRef?
        var index: CGPDFInteger = 0
        if CGPDFArrayGetDictionary(target, 0, &dictionary) {
            guard let found = pages.firstIndex(where: { $0?.dictionary == dictionary }) else { return nil }
            index = found
        } else if !CGPDFArrayGetInteger(target, 0, &index) {
            return nil
        }
        guard pages.indices.contains(index), let page = pages[index] else { return nil }
        return (index, view(target, on: page))
    }

    /// The destination `place` stands for, itself or by its name.
    private static func destination(_ place: CGPDFObjectRef, in catalog: CGPDFDictionaryRef) -> CGPDFArrayRef? {
        /// A named destination is an array, or a dictionary around one.
        func array(_ object: CGPDFObjectRef?) -> CGPDFArrayRef? {
            guard let object else { return nil }
            var array: CGPDFArrayRef?
            if CGPDFObjectGetValue(object, .array, &array) { return array }
            var dictionary: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(object, .dictionary, &dictionary), let dictionary,
                  CGPDFDictionaryGetArray(dictionary, "D", &array) else { return nil }
            return array
        }
        var named: CGPDFObjectRef?
        var old: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(place, .name, &old), let old {
            var destinations: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(catalog, "Dests", &destinations), let destinations,
                  CGPDFDictionaryGetObject(destinations, old, &named) else { return nil }
            return array(named)
        }
        var wanted: CGPDFStringRef?
        guard CGPDFObjectGetValue(place, .string, &wanted), let wanted else { return array(place) }
        var names: CGPDFDictionaryRef?
        var tree: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "Dests", &tree), let tree else { return nil }
        for leaf in leaves(of: tree, key: "Names") {
            for index in stride(from: 0, to: CGPDFArrayGetCount(leaf) - 1, by: 2) {
                var key: CGPDFStringRef?
                if CGPDFArrayGetString(leaf, index, &key), let key, same(key, wanted),
                   CGPDFArrayGetObject(leaf, index + 1, &named) {
                    return array(named)
                }
            }
        }
        return nil
    }

    /// How the page is shown, in the space of the rebuilt page, which is upright and starts at 0,0.
    private static func view(_ target: CGPDFArrayRef, on page: CGPDFPage) -> String {
        var kind: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(target, 1, &kind), let kind else { return "/Fit" }
        let media = page.getBoxRect(.mediaBox), rotation = Int(page.rotationAngle)
        /// Nil where the file says to leave that measure as it is.
        func value(_ index: Int) -> CGFloat? {
            var value: CGPDFReal = 0
            return CGPDFArrayGetNumber(target, index, &value) && value.isFinite ? value : nil
        }
        func text(_ value: CGFloat?) -> String { value.map(number) ?? "null" }

        let kindName = String(cString: kind)
        switch kindName {
        case "XYZ":
            let x = value(2), y = value(3)
            let corner = CompressEngine.turned(CGRect(x: x ?? media.minX, y: y ?? media.minY, width: 0, height: 0),
                                               on: media, by: rotation)
            let onItsSide = rotation % 180 != 0
            let left = (onItsSide ? y : x) == nil ? nil : corner.minX
            let top = (onItsSide ? x : y) == nil ? nil : corner.minY
            return "/XYZ \(text(left)) \(text(top)) \(text(value(4)))"
        case "FitR":
            guard let left = value(2), let bottom = value(3), let right = value(4), let top = value(5) else { return "/Fit" }
            let area = CompressEngine.turned(CGRect(x: left, y: bottom, width: right - left, height: top - bottom),
                                             on: media, by: rotation)
            return "/FitR \([area.minX, area.minY, area.maxX, area.maxY].map(number).joined(separator: " "))"
        // One edge of a turned page says nothing about which way the reader sees it.
        case "FitH" where rotation == 0, "FitBH" where rotation == 0:
            return "/\(kindName) \(text(value(2).map { $0 - media.minY }))"
        case "FitV" where rotation == 0, "FitBV" where rotation == 0:
            return "/\(kindName) \(text(value(2).map { $0 - media.minX }))"
        case "FitB", "FitBH", "FitBV":
            return "/FitB"
        default:
            return "/Fit"
        }
    }

    // MARK: - Reading and writing

    /// The arrays a name or number tree holds under `key`.
    static func leaves(of tree: CGPDFDictionaryRef, key: String) -> [CGPDFArrayRef] {
        var found: [CGPDFArrayRef] = [], entries = 0
        var seen: Set<CGPDFDictionaryRef> = []   // a damaged tree may hold itself
        // Nodes can share one long list, of kids or of entries, so the walk has limits too.
        var pending = [tree], visitsLeft = 10_000
        while let node = pending.popLast(), visitsLeft > 0, entries <= 400_000 {
            guard seen.insert(node).inserted else { continue }
            visitsLeft -= 1
            var leaf: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, key, &leaf), let leaf {
                found.append(leaf)
                entries += CGPDFArrayGetCount(leaf)
            }
            var kids: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(node, "Kids", &kids), let kids else { continue }
            for index in 0..<min(CGPDFArrayGetCount(kids), visitsLeft) {
                var kid: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(kids, index, &kid), let kid { pending.append(kid) }
            }
        }
        return found
    }

    private static func word(_ dictionary: CGPDFDictionaryRef, _ key: String, of allowed: Set<String>) -> String? {
        var word: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &word), let word else { return nil }
        let text = String(cString: word)
        return allowed.contains(text) ? text : nil
    }

    private static func same(_ one: CGPDFStringRef, _ other: CGPDFStringRef) -> Bool {
        let length = CGPDFStringGetLength(one)
        return length == CGPDFStringGetLength(other)
            && memcmp(CGPDFStringGetBytePtr(one), CGPDFStringGetBytePtr(other), length) == 0
    }

    /// The same bytes, so whichever encoding the text is in stays as it is.
    private static func string(_ string: CGPDFStringRef) -> String {
        let bytes = UnsafeBufferPointer(start: CGPDFStringGetBytePtr(string), count: CGPDFStringGetLength(string))
        return "<" + bytes.map { String(format: "%02X", $0) }.joined() + ">"
    }

    private static func name(_ name: UnsafePointer<CChar>) -> String {
        "/" + UnsafeRawBufferPointer(start: name, count: strlen(name)).map { byte in
            let character = Character(Unicode.Scalar(byte))
            return character.isASCII && (character.isLetter || character.isNumber)
                ? String(character) : String(format: "#%02X", byte)
        }.joined()
    }

    private static func number(_ value: CGFloat) -> String {
        String(format: "%.4f", locale: nil, Double(value))
    }
}
