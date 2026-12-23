// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI

/// One page of two versions, laid exactly over each other with a line between them. It holds the
/// two pictures on show and nothing else, and lets them and their documents go with it: give it a
/// new identity for another file.
struct CompareViewer: View {
    struct Source: Equatable {
        let url: URL
        /// Tells a file from another put at the same path, which is then drawn afresh.
        let stamp: FileStamp?
        /// Why there is no page to draw; nil when there is.
        let problem: String?
        let tag: String
    }

    /// What a zoom needs to know about what is on screen.
    struct Stage: Equatable {
        var page: CGSize = .zero
        var viewport: CGSize = .zero
    }

    let left: Source
    let right: Source
    let page: Int
    let lineLabel: String
    /// Opens both versions when they are locked.
    var password: FilePassword? = nil
    @Binding var geometry: CompareGeometry
    @Binding var pageCount: Int
    @Binding var stage: Stage

    private struct Request: Equatable {
        let source: Source
        let page: Int
    }

    /// A picture goes on show only while it answers the current request, so no page outlives its
    /// turn.
    private struct Drawn {
        let request: Request
        let count: Int?
        let image: CGImage?
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var renderer = PageRenderer()
    @State private var drawnLeft: Drawn?
    @State private var drawnRight: Drawn?
    @State private var counts: [URL: Int] = [:]
    @State private var dragged: CGSize = .zero
    @State private var magnified: CGFloat = 1
    @FocusState private var isLineFocused: Bool

    private static let space = "compare"

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let split = size.width * geometry.line / 100
            let leftImage = image(left, drawnLeft)
            let rightImage = image(right, drawnRight)
            let shown = leftImage ?? rightImage
            let pageSize = shown.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
            let frame = geometry.pageFrame(for: pageSize, in: size)
            ZStack(alignment: .topLeading) {
                pane(right, rightImage, drawnRight, frame: frame, in: size, isLeft: false)
                pane(left, leftImage, drawnLeft, frame: frame, in: size, isLeft: true)
                    .mask(alignment: .leading) { Rectangle().frame(width: max(0, split)) }
                tags
                line(height: size.height, width: size.width)
                    .position(x: split, y: size.height / 2)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(Rectangle())
            .coordinateSpace(name: Self.space)
            .gesture(drag(pageSize, in: size))
            .simultaneousGesture(pinch(pageSize, in: size))
            .background(ScrollWheelCatcher { translation, isZoom in
                if isZoom {
                    geometry.zoom(by: exp(translation.height / 200), page: pageSize, in: size)
                } else {
                    geometry.pan(by: translation, page: pageSize, in: size)
                }
            })
            .onChange(of: Stage(page: pageSize, viewport: size), initial: true) { _, new in stage = new }
        }
        .task(id: Request(source: left, page: page)) {
            await draw(Request(source: left, page: page), into: $drawnLeft)
        }
        .task(id: Request(source: right, page: page)) {
            await draw(Request(source: right, page: page), into: $drawnRight)
        }
        .onDisappear { Task { [renderer] in await renderer.close() } }
    }

    private func draw(_ request: Request, into drawn: Binding<Drawn?>) async {
        // Before drawing, so that no more than two pictures are ever held.
        drawn.wrappedValue = nil
        guard request.source.problem == nil else { return }
        let count = await renderer.pageCount(of: request.source.url, password: password?.text)
        guard !Task.isCancelled else { return }
        if let count { counts[request.source.url] = count }
        pageCount = max(counts[left.url] ?? 1, counts[right.url] ?? 1)
        let image = await renderer.image(page: request.page, of: request.source.url, password: password?.text)
        guard !Task.isCancelled else { return }
        drawn.wrappedValue = Drawn(request: request, count: count, image: image)
    }

    private func image(_ source: Source, _ drawn: Drawn?) -> CGImage? {
        drawn?.request == Request(source: source, page: page) ? drawn?.image : nil
    }

    // MARK: the two halves

    private var backdrop: some View {
        ZStack {
            Theme.Colors.background
            // The light background is all but the page's own white.
            if colorScheme == .light { Theme.Colors.track }
        }
    }

    private func pane(_ source: Source, _ image: CGImage?, _ drawn: Drawn?, frame: CGRect,
                      in size: CGSize, isLeft: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            backdrop
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    // The second version fits inside the first one's page.
                    .aspectRatio(contentMode: .fit)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
            } else {
                message(source, drawn)
                    .frame(width: size.width / 2, height: size.height)
                    .offset(x: isLeft ? 0 : size.width / 2)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("\(source.tag), page \(page + 1) of \(pageCount)")
        .accessibilityValue(image == nil ? words(source, drawn) : "")
    }

    private func words(_ source: Source, _ drawn: Drawn?) -> String {
        if let problem = source.problem { return problem }
        guard let drawn, drawn.request == Request(source: source, page: page) else {
            return "Opening the page…"
        }
        guard let count = drawn.count else { return "This version won’t open." }
        return page < count ? "This page can’t be drawn." : "No page \(page + 1) in this version"
    }

    private func message(_ source: Source, _ drawn: Drawn?) -> some View {
        let text = words(source, drawn)
        return VStack(spacing: Theme.Spacing.small) {
            if text == "Opening the page…" { ProgressView().controlSize(.small) }
            Text(text).themeFont(.body13).foregroundStyle(Theme.Colors.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(Theme.Spacing.medium)
    }

    private var tags: some View {
        HStack(alignment: .top) {
            tag(left.tag)
            Spacer(minLength: Theme.Spacing.large)
            tag(right.tag)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A fixed dark fill, so that it reads over any page in either appearance.
    private func tag(_ text: String) -> some View {
        Text(text).themeFont(.microBold).foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Color(hex: 0x1D1D1F, alpha: 0.86), in: Capsule())
            // The edge that keeps it from vanishing into the dark backdrop.
            .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1))
    }

    // MARK: the line

    private func line(height: CGFloat, width: CGFloat) -> some View {
        ZStack {
            Theme.Colors.accent.frame(width: 2)
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                Image(systemName: "chevron.right")
            }
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(Theme.Colors.accentFill, in: Circle())
            .shadow(color: .black.opacity(0.35), radius: 2.5, y: 1)
            .overlay(Circle().inset(by: -4)
                .stroke(isLineFocused ? Theme.Colors.accent : .clear, lineWidth: 2))
        }
        .frame(width: 32, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
            .onChanged { geometry.moveLine(to: $0.location.x / width * 100) }
            // A click must leave no focus ring; the keyboard's own focus still shows one.
            .onEnded { _ in DispatchQueue.main.async { isLineFocused = false } })
        .continuousHover { isInside in (isInside ? NSCursor.resizeLeftRight : NSCursor.arrow).set() }
        .focusable()
        .focused($isLineFocused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press -> KeyPress.Result in
            step(press.key == .leftArrow ? -1 : 1)
            return .handled
        }
        // VoiceOver offers to adjust a slider, and nothing for a shape that is merely adjustable.
        // No adjustable action of its own: that would take the slider's role away again.
        .accessibilityRepresentation {
            Slider(value: Binding(get: { geometry.line }, set: { geometry.moveLine(to: $0) }), in: 0...100) {
                Text(lineLabel)
            }
            .accessibilityValue("\(Int(geometry.line.rounded())) per cent")
        }
    }

    private func step(_ direction: CGFloat) {
        geometry.moveLine(to: geometry.line + direction * CompareGeometry.lineStep)
    }

    // MARK: moving the page

    private func drag(_ page: CGSize, in viewport: CGSize) -> some Gesture {
        DragGesture()
            .onChanged {
                let step = CGSize(width: $0.translation.width - dragged.width,
                                  height: $0.translation.height - dragged.height)
                dragged = $0.translation
                geometry.pan(by: step, page: page, in: viewport)
            }
            .onEnded { _ in dragged = .zero }
    }

    private func pinch(_ page: CGSize, in viewport: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged {
                geometry.zoom(by: $0.magnification / magnified, page: page, in: viewport)
                magnified = $0.magnification
            }
            .onEnded { _ in magnified = 1 }
    }
}

/// The scroll wheel over a view, which SwiftUI does not report before macOS 15. It takes no
/// clicks: a monitor reads the wheel while the pointer is inside.
private struct ScrollWheelCatcher: NSViewRepresentable {
    /// The way the content should move, and whether ⌘ makes it a zoom.
    let action: (CGSize, Bool) -> Void

    final class Catcher: NSView {
        var action: (CGSize, Bool) -> Void = { _, _ in }
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                else { return event }
                // A wheel with notches reports lines, not points.
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
                self.action(CGSize(width: event.scrollingDeltaX * scale,
                                   height: event.scrollingDeltaY * scale),
                            event.modifierFlags.contains(.command))
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }

    func updateNSView(_ view: Catcher, context: Context) { view.action = action }

    static func dismantleNSView(_ view: Catcher, coordinator: ()) { view.stop() }
}
