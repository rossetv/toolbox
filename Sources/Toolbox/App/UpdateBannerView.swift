// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// The update banner (design screen 11): a strip under the titlebar carrying the new version,
/// a link to the release notes and the self-update's state and controls (`SelfUpdater`).
/// `RootView` decides whether it shows at all.
struct UpdateBannerView: View {
    /// Where the version the person dismissed for good is kept, so a newer release raises the
    /// banner again.
    static let dismissKey = "bannerDismissed"
    /// Posted when the person checks for an update and there is one. A banner already up has no
    /// change of its own to speak of, so it says its words again.
    static let askedFor = Notification.Name("updateAskedFor")

    /// Caps the content's width, so the button stays near the words on a wide window.
    private static let contentWidth: CGFloat = 852

    let release: UpdateChecker.Release
    /// Values, not closures: calling a closure registers no SwiftUI dependency, so the button
    /// would look live until something unrelated redrew the banner.
    let isBusy: Bool
    let hasList: Bool
    @ObservedObject var updater: SelfUpdater
    let onClose: (Close) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCancelling = false
    @State private var isHoveringDismiss = false

    // MARK: - Phase → what the banner says

    struct Content: Equatable {
        var headline: String
        var message: String?
        var isWarning = false
        var progress: Progress?
        var button: Action?
        var isButtonEnabled = true
        var close = Close.none
    }

    struct Progress: Equatable {
        var label: String
        /// Nil where there is no honest fraction to draw.
        var fraction: Double?
        var percent: Int?
        var isIndeterminate = false
    }

    enum Action: Equatable {
        case update, tryAgain, restart, restartInstalled, downloadPage
        case showSavedCopy(URL)

        var title: String {
            switch self {
            case .update: return "Update"
            case .tryAgain: return "Try Again"
            case .restart: return "Restart to update"
            case .restartInstalled: return "Restart"
            case .downloadPage: return "Download…"
            case .showSavedCopy: return "Show in Finder"
            }
        }
    }

    enum Close: Equatable {
        /// × that keeps this version dismissed.
        case dismissVersion
        /// × that lasts until the app is next opened.
        case hideForNow
        case cancel
        case none
    }

    /// An update already begun keeps its own version, whatever has been released since.
    static func shownVersion(phase: SelfUpdater.Phase, working: String?, latest: String) -> String {
        phase == .idle ? latest : working ?? latest
    }

    static func isHidden(_ version: String, dismissed: String, hiddenForNow: String?) -> Bool {
        version == dismissed || version == hiddenForNow
    }

    static func content(for phase: SelfUpdater.Phase, version: String, isBusy: Bool,
                        hasList: Bool, isCancelling: Bool = false) -> Content {
        let available = "A newer version \(version) is available"
        let failed = "Version \(version) wasn't installed"

        func running(_ label: String, fraction: Double? = nil, percent: Int? = nil,
                     isIndeterminate: Bool = false, canCancel: Bool) -> Content {
            var progress = Progress(label: label, fraction: fraction, percent: percent,
                                    isIndeterminate: isIndeterminate)
            if isCancelling { progress = Progress(label: "Cancelling…", isIndeterminate: true) }
            return Content(headline: "Updating to \(version)…", progress: progress,
                           close: canCancel && !isCancelling ? .cancel : .none)
        }

        switch phase {
        case .idle, .blockedByRun:
            return Content(headline: available,
                           message: isBusy ? "You can update when this batch finishes." : nil,
                           button: .update, isButtonEnabled: !isBusy, close: .dismissVersion)
        case .downloading(let fraction):
            // No bar until the first percent: an empty track beside "Downloading…" looks hung.
            return fraction > 0
                ? running("Downloading…", fraction: fraction,
                          percent: Int((fraction * 100).rounded()), canCancel: true)
                : running("Downloading…", canCancel: true)
        case .verifying:
            return running("Verifying…", isIndeterminate: true, canCancel: true)
        case .installing:
            return running("Installing…", isIndeterminate: true, canCancel: false)
        case .relaunching:
            return running("Restarting…", isIndeterminate: true, canCancel: false)
        case .installed:
            let message = isBusy ? "You can restart when this batch finishes."
                : hasList ? "Restarting clears your list." : "Restart Toolbox to start using it."
            return Content(headline: "Version \(version) is installed", message: message,
                           button: .restartInstalled, isButtonEnabled: !isBusy, close: .hideForNow)
        case .readyToRestart:
            let message = isBusy ? "You can restart to update when this batch finishes."
                : hasList ? "Restarting clears your list." : nil
            return Content(headline: "Version \(version) is ready to install", message: message,
                           button: .restart, isButtonEnabled: !isBusy, close: .cancel)
        case .degradedToReleasePage(let reason):
            return Content(headline: available, message: reason, isWarning: true,
                           button: .downloadPage, close: .hideForNow)
        case .failed(let message, let canRetry, let offersDownload):
            let wait = canRetry && isBusy ? " You can try again when this batch finishes." : ""
            return Content(headline: failed, message: message + wait, isWarning: true,
                           button: canRetry ? .tryAgain : offersDownload ? .downloadPage : nil,
                           isButtonEnabled: !(canRetry && isBusy), close: .hideForNow)
        case .restoreFailed(let message, let savedCopy):
            return Content(headline: failed, message: message, isWarning: true,
                           button: .showSavedCopy(savedCopy), close: .none)
        }
    }

    /// What VoiceOver is told when the banner arrives or changes. A run and a list are left out, so
    /// that neither has it said again, and a download says one thing however far it has got.
    static func announcement(for phase: SelfUpdater.Phase, version: String,
                             isCancelling: Bool = false) -> String {
        let content = content(for: phase, version: version, isBusy: false, hasList: false,
                              isCancelling: isCancelling)
        if let progress = content.progress { return progress.label }
        return [content.headline, content.message].compactMap { $0 }.joined(separator: ". ")
    }

    private var shownVersion: String {
        Self.shownVersion(phase: updater.phase, working: updater.version, latest: release.version)
    }

    private var content: Content {
        Self.content(for: updater.phase, version: shownVersion, isBusy: isBusy,
                     hasList: hasList, isCancelling: isCancelling)
    }

    // MARK: - Chrome

    var body: some View {
        let content = content
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(Theme.Colors.accent)
                .accessibilityHidden(true)
            words(content)
                .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .trailing) {
                // Invisible sizer: the strip is the button's height in every phase, so the
                // button → bar swap never changes it.
                PrimaryButton(title: "Update", isEnabled: false, compact: true, action: {})
                    .hidden()
                    .accessibilityHidden(true)
                if let progress = content.progress {
                    progressGroup(progress)
                        .transition(entrance)
                } else if let action = content.button {
                    PrimaryButton(title: action.title, isEnabled: content.isButtonEnabled,
                                  compact: true) { perform(action) }
                        .transition(entrance)
                }
            }
            closeControl(content.close)
        }
        // Keyed on the stage label, not the phase, so per-percent ticks stay with the bar's
        // own fill animation.
        .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: content.progress?.label)
        .frame(maxWidth: Self.contentWidth)
        .padding(.vertical, 9)
        .padding(.horizontal, Theme.Spacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.accent.opacity(0.09))
        // Opaque underneath: it can fade over the queue, whose words must not show through.
        .background(.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.Colors.hairline).frame(height: 0.5)
        }
        // `ViewThatFits` places the words late: ungrouped, they skip the banner's slide.
        .geometryGroup()
        .onChange(of: updater.phase) { _, phase in
            if !phase.isActiveUpdate { isCancelling = false }
        }
        .onChange(of: spokenWords, initial: true) { _, words in
            AccessibilityNotification.Announcement(words).post()
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.askedFor)) { _ in
            AccessibilityNotification.Announcement(spokenWords).post()
        }
    }

    private var spokenWords: String {
        Self.announcement(for: updater.phase, version: shownVersion, isCancelling: isCancelling)
    }

    /// The headline and link, with the message beside them while it fits on the line and on a
    /// line of its own, wrapped in full, when it does not.
    private func words(_ content: Content) -> some View {
        let title = HStack(spacing: Theme.Spacing.small) {
            Text(content.headline)
                .themeFont(.body13)
                .foregroundStyle(Theme.Colors.text)
                .fixedSize()
            LinkButton(title: "See what changed") {
                NSWorkspace.shared.open(release.pageURL)
            }
            .fixedSize()
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.small) {
                title
                if let message = content.message {
                    messageLine(message, isWarning: content.isWarning).fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                title
                if let message = content.message {
                    messageLine(message, isWarning: content.isWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func messageLine(_ message: String, isWarning: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if isWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.Colors.danger)
                    .accessibilityLabel("Warning")
            }
            Text(message)
                .themeFont(.caption)
                .foregroundStyle(isWarning ? Theme.Colors.text : Theme.Colors.textSecondary)
                .textSelection(.enabled)   // a saved copy's path is worth copying
        }
    }

    private var entrance: AnyTransition {
        .opacity.combined(with: .scale(scale: 0.92))
    }

    private func perform(_ action: Action) {
        switch action {
        case .update, .tryAgain: Task { await updater.update(release: release) }
        case .restart, .restartInstalled: Task { await updater.restartToUpdate() }
        case .downloadPage: NSWorkspace.shared.open(release.pageURL)
        case .showSavedCopy(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @ViewBuilder private func closeControl(_ close: Close) -> some View {
        switch close {
        case .cancel:
            LinkButton(title: "Cancel") {
                // Stopping a check takes a moment; say so rather than look stuck.
                isCancelling = updater.phase.isActiveUpdate
                updater.cancel()
            }
        case .dismissVersion, .hideForNow:
            Button { onClose(close) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHoveringDismiss ? Theme.Colors.textSecondary : Theme.Colors.textTertiary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(isHoveringDismiss ? Theme.Colors.fill : .clear))
                    .contentShape(Circle())
            }
            .buttonStyle(MotionButtonStyle())
            .clearsClickFocus()
            .continuousHover($isHoveringDismiss)
            .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: isHoveringDismiss)
            .pointingHandCursor()
            .accessibilityLabel("Dismiss this update")
            .help(close == .dismissVersion ? "Don't show this version again" : "Hide for now")
        case .none:
            EmptyView()
        }
    }

    private func progressGroup(_ progress: Progress) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            ZStack(alignment: .trailing) {
                // Sizer at the widest readout, so the percent gaining digits never shoves the
                // cluster sideways. Hidden from VoiceOver too, or "100%" leaks into the group.
                Text("Downloading… 100%").themeFont(.caption).monospacedDigit()
                    .hidden()
                    .accessibilityHidden(true)
                Text(progress.percent.map { "\(progress.label) \($0)%" } ?? progress.label)
                    .themeFont(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Theme.Colors.textSecondary)
            }
            .fixedSize()
            if let fraction = progress.fraction {
                CapsuleProgressBar(fraction: fraction)
                    .frame(width: 150)
            } else if progress.isIndeterminate {
                IndeterminateBar()
                    .frame(width: 150)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(progress.percent.map { "\($0) percent" } ?? "")
    }
}

/// A soft accent glint crossing an empty track, for work with no measurable fraction. Still,
/// and evenly tinted, under Reduce Motion. Driven by the clock, so a redraw or a view arriving
/// mid-slide cannot strand it.
private struct IndeterminateBar: View {
    private static let period: TimeInterval = 1.4

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Capsule()
            .fill(Theme.Colors.track)
            .overlay {
                if reduceMotion {
                    Theme.Colors.accent.opacity(0.4)
                } else {
                    GeometryReader { geo in
                        TimelineView(.animation) { timeline in
                            let turn = timeline.date.timeIntervalSinceReferenceDate
                                .truncatingRemainder(dividingBy: Self.period) / Self.period
                            let glint = geo.size.width * 0.5
                            LinearGradient(colors: [.clear, Theme.Colors.accent, .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: glint)
                                .offset(x: -glint + (geo.size.width + glint) * turn)
                        }
                    }
                }
            }
            .clipShape(Capsule())
            .frame(height: 6)
    }
}

#Preview("UpdateBannerView") {
    UpdateBannerView(
        release: UpdateChecker.Release(
            version: "1.4",
            pageURL: URL(string: "https://github.com/rossetv/toolbox/releases/tag/v1.4")!,
            dmgURL: nil),
        isBusy: false,
        hasList: false,
        updater: SelfUpdater(isBusy: { false }),
        onClose: { _ in })
    .frame(width: 900)
    .background(Theme.Colors.surface)
}
