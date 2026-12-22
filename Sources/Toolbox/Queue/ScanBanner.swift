// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI

/// Says how many scans are waiting to be chosen between, for the person to start when they like.
struct ScanBanner: View {
    let count: Int
    let onChoose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSettled = false

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text(CompareSides.bannerTitle(count))
                    .themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
                Text("Have a look and pick the one you like.")
                    .themeFont(.meta).foregroundStyle(Theme.Colors.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            PrimaryButton(title: "Choose", compact: true, action: onChoose)
        }
        .padding(EdgeInsets(top: 11, leading: 16, bottom: 11, trailing: 12))
        .background(Theme.Colors.accent.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
        .padding(EdgeInsets(top: 14, leading: 24, bottom: 0, trailing: 24))
        .opacity(isSettled || reduceMotion ? 1 : 0)
        .offset(y: isSettled || reduceMotion ? 0 : -6)
        .onAppear {
            withAnimation(Theme.Motion.standardCurve(reduceMotion: reduceMotion)) { isSettled = true }
        }
    }
}

#Preview("ScanBanner") {
    ScanBanner(count: 3, onChoose: {})
        .frame(width: 900)
        .background(Theme.Colors.surface)
}
