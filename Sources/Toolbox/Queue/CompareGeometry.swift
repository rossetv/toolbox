// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics

/// Where the page sits when two versions of it are compared, and where the line crosses it.
/// A new value for each file.
struct CompareGeometry: Equatable {
    static let pageWidths: ClosedRange<CGFloat> = 150...2200
    static let zoomStep: CGFloat = 1.4
    /// What one press of an arrow key moves the line by, in per cent.
    static let lineStep: CGFloat = 4

    /// How far across the viewport the line is, in per cent.
    private(set) var line: CGFloat = 50
    /// The page's width once zoomed. Until then it follows the window.
    private var zoomedWidth: CGFloat?
    /// The point of the page, in fractions of it, to show in the middle of the viewport, as far as
    /// the page's edges allow.
    private var centre = CGPoint(x: 0.5, y: 0)

    /// The page's frame in the viewport: centred along a side on which it fits, and leaving no gap
    /// along one on which it does not. Only the proportions of `page` count.
    func pageFrame(for page: CGSize, in viewport: CGSize) -> CGRect {
        let width = zoomedWidth ?? Self.allowed(min(viewport.width * 0.84, 900))
        let height = page.width > 0 ? width * page.height / page.width : 0
        return CGRect(x: Self.origin(width, in: viewport.width, centre: centre.x),
                      y: Self.origin(height, in: viewport.height, centre: centre.y),
                      width: width, height: height)
    }

    mutating func zoom(by factor: CGFloat, page: CGSize, in viewport: CGSize) {
        let frame = holdPlace(page, in: viewport)
        zoomedWidth = Self.allowed(frame.width * factor)
    }

    /// Moves the page by `translation` points, as a drag does.
    mutating func pan(by translation: CGSize, page: CGSize, in viewport: CGSize) {
        let frame = holdPlace(page, in: viewport)
        if frame.width > viewport.width { centre.x -= translation.width / frame.width }
        if frame.height > viewport.height { centre.y -= translation.height / frame.height }
    }

    /// Back to the top of the page, at the same zoom, for another page.
    mutating func showTop() {
        centre = CGPoint(x: 0.5, y: 0)
    }

    mutating func moveLine(to percent: CGFloat) {
        line = min(max(percent, 0), 100)
    }

    /// Takes the centre from what is on show, so that a move starts from there and not from a
    /// point past an edge. A page that fits along a side is centred on it.
    private mutating func holdPlace(_ page: CGSize, in viewport: CGSize) -> CGRect {
        let frame = pageFrame(for: page, in: viewport)
        centre.x = frame.width > viewport.width ? (viewport.width / 2 - frame.minX) / frame.width : 0.5
        centre.y = frame.height > viewport.height ? (viewport.height / 2 - frame.minY) / frame.height : 0.5
        return frame
    }

    private static func allowed(_ width: CGFloat) -> CGFloat {
        min(max(width, pageWidths.lowerBound), pageWidths.upperBound)
    }

    private static func origin(_ length: CGFloat, in room: CGFloat, centre: CGFloat) -> CGFloat {
        guard length > room else { return (room - length) / 2 }
        return min(0, max(room - length, room / 2 - centre * length))
    }
}
