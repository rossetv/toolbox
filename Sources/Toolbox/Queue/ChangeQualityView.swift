// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI

/// Another quality for finished files, over the whole window: three qualities with their totals,
/// and below them each file with what it would become and a tick to leave it out. The queue is not
/// touched until the change is pressed.
struct ChangeQualityView: View {
    @ObservedObject var model: QueueViewModel
    let onClose: () -> Void

    private enum Field: Hashable {
        case cards, search, row(ToolJob.ID)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The facts, as the disk had them on opening or when the app last came forward.
    @State private var files: [QualityChange.File] = []
    @State private var thumbnails: [ToolJob.ID: URL] = [:]
    @State private var picked: CompressPreset?
    @State private var list = ChangeQualityList()
    /// What was on screen when it was left: the queue moves on while the screen closes.
    @State private var frozen: QualityChange?
    @State private var cardsSettled = false
    @FocusState private var focus: Field?
    @AccessibilityFocusState private var isTitleFocused: Bool

    private var change: QualityChange {
        frozen ?? model.qualityChange(of: model.repriced(files), to: picked,
                                    ticked: list.ticked(of: files.map(\.id)))
    }

    /// More than this many files get the search and the filter.
    private var isSearchable: Bool { files.count > 8 }

    var body: some View {
        let change = self.change
        let shown = list.shown(change.rows)
        let shownIDs = shown.map(\.id)
        VStack(spacing: 0) {
            header(change)
            Divider()
            if files.count > 1 {
                toolbar(change, shownIDs)
                Theme.Colors.hairline.frame(height: 1)
            }
            rows(shown)
            Divider()
            footer(change)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.surface)
        .background(shortcuts(shownIDs))
        .allowsHitTesting(frozen == nil)
        .onAppear {
            load()
            isTitleFocused = true
            withAnimation(Theme.Motion.standardCurve(reduceMotion: reduceMotion)) { cardsSettled = true }
        }
        .onDisappear { if frozen == nil { model.stopPricingFinished() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if frozen == nil { load() }
        }
        .onChange(of: picked) {
            let footer = self.change.footer
            AccessibilityNotification.Announcement("\(footer.title). \(footer.detail)").post()
        }
        // In front of whatever Escape the presenter registers, so that the search goes first.
        .escapeToDismiss(depth: .popover) { if !list.clearSearch() { leave() } }
    }

    // MARK: header

    private func header(_ change: QualityChange) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text("Change quality").themeFont(.windowHeadline).foregroundStyle(Theme.Colors.text)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
                Text(change.summary).themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
                Spacer(minLength: 0)
            }
            cards(change)
        }
        .padding(EdgeInsets(top: 20, leading: 24, bottom: 16, trailing: 24))
    }

    private func cards(_ change: QualityChange) -> some View {
        let keyboardCard = picked ?? change.cards.first?.quality
        return HStack(spacing: 12) {
            ForEach(change.cards, id: \.quality) { card in
                ChangeQualityCard(card: card, isSelected: picked == card.quality,
                                  isFocused: focus == .cards && keyboardCard == card.quality) {
                    picked = card.quality
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .focusable()
        .focused($focus, equals: .cards)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .upArrow, .rightArrow, .downArrow]) { press -> KeyPress.Result in
            guard let keyboardCard else { return .ignored }
            let steps = press.key == .leftArrow || press.key == .upArrow ? -1 : 1
            picked = ChangeQualityList.quality(steps, from: keyboardCard)
            return .handled
        }
        .onKeyPress(.space) { () -> KeyPress.Result in
            picked = keyboardCard
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quality")
        .opacity(cardsSettled ? 1 : 0)
        .offset(y: cardsSettled || reduceMotion ? 0 : -6)
    }

    // MARK: the tick for all, the filter and the search

    private func toolbar(_ change: QualityChange, _ shownIDs: [ToolJob.ID]) -> some View {
        let mark = list.mark(of: shownIDs)
        return HStack(spacing: 10) {
            Button { list.toggleAll(shownIDs) } label: {
                ChangeQualityTick(mark: mark).contentShape(Rectangle())
            }
            .buttonStyle(MotionButtonStyle())
            .clearsClickFocus()
            .disabled(shownIDs.isEmpty)
            .help(shownIDs.isEmpty ? "No files are listed." : "")
            .accessibilityLabel(shownIDs.count < files.count ? "Tick all shown" : "Tick all")
            .accessibilityValue(mark == .all ? "Ticked" : mark == .some ? "Some ticked" : "Not ticked")
            Text(change.tickSummary(showing: shownIDs) ?? "")
                .themeFont(.body13).foregroundStyle(Theme.Colors.textSecondary)
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.small)
            if isSearchable {
                filterMenu
                searchField
            }
        }
        .padding(EdgeInsets(top: 8, leading: 36, bottom: 8, trailing: 24))
        .frame(minHeight: 42)
    }

    private var filterMenu: some View {
        Menu {
            // What changes is only known once a quality is picked.
            if picked != nil {
                Picker("Show", selection: $list.show) {
                    ForEach(ChangeQualityList.Show.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            }
            Picker("Order", selection: $list.order) {
                ForEach(ChangeQualityList.Order.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Text(list.show.title).themeFont(.body13)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Filter and order")
        .accessibilityValue("\(list.show.title), \(list.order.title)")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.Colors.textTertiary)
                .accessibilityHidden(true)
            TextField("Find a file", text: $list.query)
                .textFieldStyle(.plain)
                .font(Theme.Typography.body13.font)
                .focused($focus, equals: .search)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(width: 190)
        .background(Theme.Colors.fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(focus == .search ? Theme.Colors.accent : .clear, lineWidth: 2))
    }

    // MARK: the files

    private func rows(_ shown: [QualityChange.Row]) -> some View {
        let shownIDs = shown.map(\.id)
        let isTickable = files.count > 1
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(shown, id: \.id) { row in
                        let toggle = {
                            list.click(row.id, extending: NSEvent.modifierFlags.contains(.shift),
                                       among: shownIDs)
                        }
                        ChangeQualityRow(row: row, thumbnail: thumbnails[row.id],
                                         password: model.password(for: row.id), isTickable: isTickable,
                                         isFocused: focus == .row(row.id)) {
                            toggle()
                            // After AppKit has given the click its focus, or the ring would stay.
                            DispatchQueue.main.async { focus = nil }
                        }
                        .focusable(isTickable)
                        .focused($focus, equals: .row(row.id))
                        .focusEffectDisabled()
                        .onKeyPress(.space) { () -> KeyPress.Result in
                            toggle()
                            return .handled
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow]) { press -> KeyPress.Result in
                            guard let index = shownIDs.firstIndex(of: row.id) else { return .ignored }
                            let next = index + (press.key == .upArrow ? -1 : 1)
                            guard shownIDs.indices.contains(next) else { return .handled }
                            proxy.scrollTo(shownIDs[next])
                            // A row not built yet cannot take the focus until it has been.
                            DispatchQueue.main.async { focus = .row(shownIDs[next]) }
                            return .handled
                        }
                    }
                    if shown.isEmpty {
                        Text(list.query.isEmpty ? "No files here." : "No file name contains “\(list.query)”.")
                            .themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
                            .padding(Theme.Spacing.medium)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: footer

    private func footer(_ change: QualityChange) -> some View {
        let reason = blockedReason(change)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(change.footer.title).themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
                Text(reason ?? change.footer.detail)
                    .themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, Theme.Spacing.small)
            SecondaryButton(title: "Cancel", action: leave)
            PrimaryButton(title: change.buttonTitle, isEnabled: reason == nil, action: apply)
                .keyboardShortcut(Self.buttonShortcut(isSearching: focus == .search))
                .help(reason ?? "")
                .accessibilityHint(reason ?? "")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(minHeight: 69)
    }

    /// Why the change cannot be pressed; nil when it can.
    private func blockedReason(_ change: QualityChange) -> String? {
        // Once the screen is closing, the change itself is what keeps the queue busy.
        change.disabledReason ?? (frozen != nil || model.canChangeQuality ? nil
            : "Toolbox is still working on your files.")
    }

    // MARK: keys and actions

    /// The key that presses the change.
    static func buttonShortcut(isSearching: Bool) -> KeyboardShortcut? {
        isSearching ? nil : .defaultAction
    }

    /// ⌘A and ⌘F, on buttons nobody sees.
    private func shortcuts(_ shownIDs: [ToolJob.ID]) -> some View {
        Group {
            Button("Tick all") { list.setTicked(true, shownIDs) }
                .keyboardShortcut("a")
                // In the search field it selects the text.
                .disabled(files.count < 2 || focus == .search)
            Button("Find a file") { focus = .search }
                .keyboardShortcut("f")
                .disabled(!isSearchable)
        }
        .focusable(false)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func load() {
        // First, so that a file still to be priced reads as being priced.
        model.priceFinishedRows()
        files = model.qualityFiles()
        let ids = Set(files.map(\.id))
        thumbnails = Dictionary(uniqueKeysWithValues: model.jobs.filter { ids.contains($0.id) }.map {
            ($0.id, QueueRowsView.urlToOpen(for: $0, model: model))
        })
    }

    private func leave() {
        guard frozen == nil else { return }
        frozen = change
        model.stopPricingFinished()
        onClose()
    }

    private func apply() {
        let change = self.change
        guard frozen == nil, let picked, blockedReason(change) == nil else { return }
        leave()
        Task { [model] in await model.changeQuality(to: picked, ids: Set(change.changingIDs)) }
    }
}

#Preview("ChangeQualityView") {
    ChangeQualityView(model: QueueViewModel(engine: nil), onClose: {})
        .frame(width: 900, height: 608)
}
