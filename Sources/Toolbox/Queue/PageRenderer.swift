// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import Foundation
import PDFKit

/// Draws single pages of a file's versions, off the main thread and one at a time. It keeps each
/// version's document until `close()` and no picture: the caller holds the ones on show. It only
/// ever reads.
actor PageRenderer {
    static let dpi: CGFloat = 300
    /// About A4 at 300 dpi, which is 36 MB a picture.
    static let maxPixels: CGFloat = 9_000_000

    // Drawing a page blocks, so it has a thread of its own, not one of the cooperative pool's.
    private let queue = DispatchSerialQueue(label: "ie.rosset.toolbox.page-renderer",
                                            qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private(set) var documents: [URL: (stamp: Stamp, document: PDFDocument)] = [:]

    /// Tells a file from another put at the same path, as switching versions does.
    struct Stamp: Equatable {
        let file, size: Int
        let modified: Date
    }

    /// The pixel size to draw a page shown at `displayed` points, or nil when there is none.
    static func rasterSize(displayed: CGSize) -> CGSize? {
        let width = displayed.width, height = displayed.height
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        // One root for each side: the area of an absurd page box is infinite.
        let scale = min(dpi / 72, maxPixels.squareRoot() / width.squareRoot() / height.squareRoot())
        let size = CGSize(width: (width * scale).rounded(.down),
                          height: (height * scale).rounded(.down))
        guard size.width >= 1, size.height >= 1 else { return nil }
        return size
    }

    /// Nil when the file will not open (gone, damaged, or locked and `password` does not open it)
    /// or the task is cancelled.
    func pageCount(of url: URL, password: String? = nil) -> Int? {
        document(url, password: password)?.pageCount
    }

    /// The page as a viewer shows it, turned as it says and with its whole media box, so that a
    /// cropped original lines up with a rebuild of it. Nil as for `pageCount`, or when there is no
    /// such page to draw. A caller still checks for cancellation before showing the picture.
    func image(page index: Int, of url: URL, password: String? = nil) -> CGImage? {
        guard let document = document(url, password: password), !Task.isCancelled,
              index >= 0, index < document.pageCount, let page = document.page(at: index)
        else { return nil }
        let displayed = PDFWriter.displayedSize(mediaBox: page.bounds(for: .mediaBox),
                                                rotation: page.rotation)
        guard let size = Self.rasterSize(displayed: displayed) else { return nil }
        let image = autoreleasepool { Self.draw(page, shownAt: displayed, pixels: size) }
        return Task.isCancelled ? nil : image
    }

    /// Not `PDFService.render`, which takes the media box's origin off a second time: `draw` has
    /// already done it.
    private static func draw(_ page: PDFPage, shownAt displayed: CGSize, pixels: CGSize) -> CGImage? {
        guard let context = CGContext(data: nil,
                                      width: Int(pixels.width), height: Int(pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: pixels))
        context.scaleBy(x: pixels.width / displayed.width, y: pixels.height / displayed.height)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    func close() {
        documents = [:]
    }

    private func document(_ url: URL, password: String?) -> PDFDocument? {
        guard !Task.isCancelled else { return nil }
        // Not `resourceValues`, which a `URL` caches.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let file = attributes?[.systemFileNumber] as? Int,
              let size = attributes?[.size] as? Int,
              let modified = attributes?[.modificationDate] as? Date else {
            documents[url] = nil
            return nil
        }
        let stamp = Stamp(file: file, size: size, modified: modified)
        if let kept = documents[url], kept.stamp == stamp { return kept.document }
        documents[url] = nil
        // A linearised file can hand back another page than asked, and then the two sides of a
        // comparison would not be the same page.
        let opened = PDFDocument.isLinearised(url) ? PDFDocument.inPageOrder(url)
                                                   : PDFDocument(url: url)
        guard let opened, !opened.isLocked || opened.unlock(withPassword: password ?? "") else {
            return nil
        }
        documents[url] = (stamp, opened)
        return opened
    }
}
