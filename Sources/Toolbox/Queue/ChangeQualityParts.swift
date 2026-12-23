// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI

/// One of the three qualities, with what the files would come to at it.
struct ChangeQualityCard: View {
    let card: QualityChange.Card
    let isSelected: Bool
    /// The keyboard is on this card.
    let isFocused: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    Text(card.quality.title).themeFont(.captionBold).foregroundStyle(Theme.Colors.text)
                    if let now = card.now { CapsuleBadge(text: now) }
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Theme.Colors.accentFill, in: Circle())
                            .transition(reduceMotion ? .identity : .scale(scale: 0.4))
                    }
                }
                .frame(height: 20)
                Text(QualityPopover.subtitle(for: card.quality))
                    .themeFont(.meta)
                    .foregroundStyle(isSelected ? Theme.Colors.textSecondary : Theme.Colors.textTertiary)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(card.total).themeFont(.sheetTitle).foregroundStyle(Theme.Colors.text)
                    Text(card.difference).themeFont(.meta)
                        .foregroundStyle(isSelected ? Theme.Colors.textSecondary : Theme.Colors.textTertiary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(EdgeInsets(top: 11, leading: 14, bottom: 11, trailing: 14))
            .background(isSelected ? Theme.Colors.accent.opacity(0.08)
                        : (isHovering ? Theme.Colors.fill : Theme.Colors.background), in: shape)
            .overlay(shape.strokeBorder(isSelected ? Theme.Colors.accent : .clear, lineWidth: 2))
            .overlay(shape.inset(by: -3).stroke(isFocused ? Theme.Colors.accent : .clear, lineWidth: 2))
            .contentShape(shape)
        }
        .buttonStyle(MotionButtonStyle())
        // The three are one stop for the keyboard, which the arrows move inside.
        .focusable(false)
        .pointingHandCursor()
        .continuousHover($isHovering)
        .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: isHovering)
        .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion), value: isSelected)
        .accessibilityLabel([card.quality.title, card.now, QualityPopover.subtitle(for: card.quality)]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue([QueueRowsView.spokenSize(card.total), card.difference]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// The square tick of a row, and of the tick for all.
struct ChangeQualityTick: View {
    let mark: ChangeQualityList.Mark

    var body: some View {
        let box = RoundedRectangle(cornerRadius: 4.5, style: .continuous)
        ZStack {
            box.fill(mark == .none ? .clear : Theme.Colors.accentFill)
            box.strokeBorder(mark == .none ? Theme.Colors.textTertiary : .clear, lineWidth: 1)
            if mark != .none {
                Image(systemName: mark == .all ? "checkmark" : "minus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 16, height: 16)
    }
}

/// One file: its tick, why it changes or stays, and its size now and after.
struct ChangeQualityRow: View {
    let row: QualityChange.Row
    let thumbnail: URL?
    /// Opens `thumbnail` when it is locked.
    var password: FilePassword? = nil
    /// A single file has no tick: there is nothing to leave out.
    let isTickable: Bool
    let isFocused: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 0) {
            if isTickable {
                ChangeQualityTick(mark: row.isTicked ? .all : .none).padding(.trailing, 12)
            }
            PDFThumbnail(url: thumbnail, width: 26, password: password).padding(.trailing, 13)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
                    .truncationMode(.middle)
                    .help(row.name)
                Text(row.line).themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                    .help(row.line)
            }
            .lineLimit(1)
            Spacer(minLength: 20)
            sizes.lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(isHovering && isTickable ? Theme.Colors.background : .clear, in: shape)
        .overlay(shape.strokeBorder(isFocused ? Theme.Colors.accent : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture { if isTickable { toggle() } }
        .continuousHover($isHovering)
        .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: isHovering)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.name). \(row.line)")
        .accessibilityValue(Self.spokenValue(row, isTickable: isTickable))
        .accessibilityAddTraits(isTickable ? [.isToggle] : [])
        .accessibilityAction { if isTickable { toggle() } }
    }

    private var sizes: some View {
        HStack(spacing: 10) {
            if let newSize = row.newSize {
                Text(row.currentSize).themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textTertiary)
                figure(newSize, isStrong: row.hasNewFigure)
            } else {
                figure(row.currentSize, isStrong: false)
            }
        }
    }

    private func figure(_ text: String, isStrong: Bool) -> some View {
        Text(text).themeFont(isStrong ? .bodyStrong : .body13)
            .foregroundStyle(isStrong ? Theme.Colors.text : Theme.Colors.textTertiary)
            .frame(minWidth: 78, alignment: .trailing)
    }

    static func spokenValue(_ row: QualityChange.Row, isTickable: Bool) -> String {
        var parts = isTickable ? [row.isTicked ? "Ticked" : "Not ticked"] : []
        parts.append(QueueRowsView.spokenSize(row.currentSize))
        if let newSize = row.newSize {
            parts.append(row.hasNewFigure ? "\(QueueRowsView.spokenSize(newSize)) after"
                         : newSize == "Not known" ? "new size not known" : newSize)
        }
        return parts.joined(separator: ", ")
    }
}
