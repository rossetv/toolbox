// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// The window's top strip: the file count, verb chips and save destination while files are ready,
/// the progress bar while a run is on, and otherwise the result and its detail line. Owns the `⋯` button and its three-item menu (Recent batches…,
/// Where files are saved…, About Toolbox) in every state that shows it.
struct QueueHeaderView: View {
    @ObservedObject var model: QueueViewModel
    let state: QueueScreenState

    let onAdd: () -> Void
    let onClear: () -> Void
    let onChooseFolder: () -> Void
    let onRecentBatches: () -> Void
    let onAbout: () -> Void
    let onCancel: () -> Void

    /// Owned by `QueueView`, not here: the rows area's dim (spec §7, DESIGN.md §9 04/04b —
    /// "the queue behind dims to 40% while open") needs this same open state, and a sibling
    /// view can only read it if it isn't buried in this view's own `@State`.
    @Binding var qualityPresented: Bool
    @Binding var ocrPresented: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringEllipsis = false
    @State private var isHoveringDestination = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // "3 files" → "Working on 3 files" → "32.6 MB lighter" is a different title row each
            // time, not edited copy: each settles down from a little above once the last has gone,
            // the handoff's own `landHead`. The animation is `QueueView`'s, scoped to `screenState`.
            titleRow
                .transition(fading(.opacity.combined(with: .offset(y: -8))))
            if showsChips {
                HStack(spacing: 8) {
                    VerbChip(title: "Compress", suffix: model.compressOn ? model.preset.title : nil,
                             isOn: model.compressOn, icon: Image(systemName: "arrow.down.right.and.arrow.up.left"),
                             toggle: { model.compressOn.toggle() },
                             openOptions: model.compressOn ? { qualityPresented = true } : nil)
                        // Anchored to the chip itself, not the header's full-width container: a
                        // `.popover` attaches to whatever view carries the modifier, so leaving it
                        // on the outer `VStack` (below) opened the popover centred in the window
                        // rather than pinned to the Compress chip (DESIGN.md §9 04).
                        .popover(isPresented: $qualityPresented) { QualityPopover(model: model) }
                    VerbChip(title: "OCR", suffix: model.ocrOn ? ocrLanguageDisplay : nil,
                             isOn: model.ocrOn, icon: Image(systemName: "doc.text.magnifyingglass"),
                             toggle: { model.ocrOn.toggle() },
                             openOptions: model.ocrOn ? { ocrPresented = true } : nil)
                        // Anchored to the chip itself, not the header's full-width container: see
                        // the identical note on the Compress chip above (DESIGN.md §9 04).
                        .popover(isPresented: $ocrPresented) { OCRPopover(model: model) }
                    Spacer(minLength: Theme.Spacing.small)
                    saveDestinationMenu
                }
                // On the pair, not each chip: a neighbour has to move in step with a pill that is
                // growing or shrinking, or the two overlap.
                .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion),
                           value: [model.compressOn, model.ocrOn])
                .transition(fading(.opacity.combined(with: .offset(y: -6))))
            }
            if state == .working, let progress = model.batchProgress {
                CapsuleProgressBar(fraction: progress.fraction)
                    // The bar takes the chips' place as Start is pressed: it grows out of the
                    // hairline rather than appearing at full height.
                    .transition(.swapping(.opacity.combined(with: .scale(scale: 0.4, anchor: .leading)),
                                          reduceMotion: reduceMotion))
            }
        }
        .padding(.horizontal, Theme.Spacing.large)
        .padding(.top, 20)
        .padding(.bottom, showsChips ? 14 : state == .working ? 16 : 11)
        .onChange(of: state) { old, new in
            guard Self.announces(from: old, to: new) else { return }
            AccessibilityNotification.Announcement(Self.spoken(model.settled)).post()
        }
    }

    private var showsChips: Bool {
        state != .empty && state != .working && model.settled.groups.contains { $0.kind == .ready }
    }

    /// With Reduce Motion nothing slides, but what arrives still fades in.
    private func fading(_ entrance: AnyTransition) -> AnyTransition {
        guard reduceMotion else { return .swapping(entrance, reduceMotion: false) }
        return .asymmetric(insertion: .opacity.animation(.easeOut(duration: Theme.Motion.hover)),
                           removal: .identity)
    }

    @ViewBuilder
    private var titleRow: some View {
        switch state {
        case .empty: EmptyView()
        case .working: workingTitleRow
        case .ready, .finished, .problems:
            let list = model.settled
            if showsChips { readyTitleRow(list) } else { resultTitle(list) }
        }
    }

    // MARK: Files ready to start

    private func readyTitleRow(_ list: SettledList) -> some View {
        row {
            headline(list.headline)
            Text(list.details.map(\.text).joined(separator: " \u{00B7} "))
                .themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
        } links: {
            links(list)
        }
    }

    // MARK: A result

    private func resultTitle(_ list: SettledList) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            row {
                HeadlineMark(mark: list.mark).id(list.mark)
                headline(list.headline)
            } links: {
                links(list)
            }
            Text(Self.line(list.details))
                .themeFont(.body13).foregroundStyle(Theme.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Self.spoken(list.details.map(\.text).joined(separator: ", ")))
        }
    }

    private static func line(_ details: [SettledList.Detail]) -> AttributedString {
        var line = AttributedString()
        for (index, detail) in details.enumerated() {
            if index > 0 { line += AttributedString(" \u{00B7} ") }
            var part = AttributedString(detail.text)
            if detail.isStrong {
                part.inlinePresentationIntent = .stronglyEmphasized
                part.foregroundColor = Theme.Colors.text
            }
            line += part
        }
        return line
    }

    /// The title and its links on one line, so the links never float above the headline.
    private func row(@ViewBuilder title: () -> some View,
                     @ViewBuilder links: () -> some View) -> some View {
        HStack(spacing: 10) {
            title()
            Spacer(minLength: Theme.Spacing.small)
            HStack(spacing: 18) { links() }.fixedSize()
        }
        .frame(minHeight: 28)
    }

    private func headline(_ text: String) -> some View {
        Text(text)
            .themeFont(.windowHeadline).foregroundStyle(Theme.Colors.text)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func links(_ list: SettledList) -> some View {
        if list.offersAdd { LinkButton(title: "+ Add", action: onAdd) }
        if model.canClearFinished { LinkButton(title: "Clear", action: onClear) }
        ellipsisMenu
    }

    /// The headline, detail line and where the files are, as one thing to hear.
    static func spoken(_ list: SettledList) -> String {
        spoken(([list.headline] + list.details.map(\.text) + [list.place])
            .filter { !$0.isEmpty }.joined(separator: ". "))
    }

    private static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2192}", with: "to")
    }

    /// Only the end of a run is news; the list changing afterwards is the person's own doing.
    static func announces(from old: QueueScreenState, to new: QueueScreenState) -> Bool {
        old == .working && new != .working && new != .empty
    }

    private var ocrLanguageDisplay: String {
        // `languages` empty means auto-detect (OCROptions.swift), same fallback
        // `PerFileSettingsPopover.ocrStateLine` already uses — "English" here disagreed with
        // the row subtitle's honest "Automatic" for the same untouched default.
        guard let code = model.ocrOptions.languages.first,
              let entry = OCROptions.curatedLanguages.first(where: { $0.code == code }) else {
            return "Automatic"
        }
        return entry.display
    }

    @ViewBuilder
    private var saveDestinationMenu: some View {
        let folderName = model.outputFolder?.lastPathComponent
        let destinationLabel = folderName ?? "Saving beside the originals"
        Menu {
            Button("Beside the originals") { model.outputFolder = nil }
            Button("Choose folder…", action: onChooseFolder)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.doc").font(.system(size: 11))
                // Cut in the string: a menu's label ignores a width limit and truncation mode.
                Text(folderName.map { Self.shortFolderName($0) } ?? destinationLabel).themeFont(.body13)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            // Handoff: `transition:color .15s`, hovering `text3` → `text2`.
            .foregroundStyle(isHoveringDestination ? Theme.Colors.textSecondary : Theme.Colors.textTertiary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .continuousHover($isHoveringDestination)
        .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: isHoveringDestination)
        .accessibilityLabel("Save destination, \(destinationLabel)")
        .accessibilityHint("Opens a menu to change where files are saved")
        .help(model.outputFolder?.path ?? "")
    }

    /// Cut in the middle, so both the start and the telling end of a long name survive. By width,
    /// not length: CJK and wide capitals take far more room per character.
    static func shortFolderName(_ name: String, maxWidth: CGFloat = 220) -> String {
        // The size of `.body13`.
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13)]
        func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: attributes).width <= maxWidth }
        guard !fits(name) else { return name }
        var cut = "…"
        for kept in 1..<max(1, name.count) {
            let longer = "\(name.prefix(kept - kept / 2))…\(name.suffix(kept / 2))"
            guard fits(longer) else { break }
            cut = longer
        }
        return cut
    }

    // MARK: Working (screen 05)

    private var workingTitleRow: some View {
        row {
            headline(Self.workingTitle(model: model))
            if let progress = model.batchProgress {
                Text(Self.workingStatus(fraction: progress.fraction, etaSeconds: progress.etaSeconds))
                    .themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
            }
        } links: {
            if model.isStopping {
                Text("Stopping\u{2026}").themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary)
            } else {
                LinkButton(title: "Cancel", action: onCancel)
            }
        }
    }

    /// The files in this run, not every row in the list.
    static func workingTitle(model: QueueViewModel) -> String {
        "Working on \(QueueByteFormat.count(model.runTotalCount, "file"))"
    }

    /// Never 100%: a row's own fraction can round to it before the row has landed.
    static func workingStatus(fraction: Double, etaSeconds: Int?) -> String {
        let percent = min(99, Int((fraction * 100).rounded()))
        guard let etaSeconds else { return "\(percent)%" }
        return "\(percent)% \u{00B7} about \(DurationText.short(etaSeconds)) left"
    }

    /// Delivered-of-total (spec §7): the numerator counts only rows that actually delivered
    /// (terminal `.done`) — a `.failed` row never ran to completion and an unresolved problem row
    /// never joined the run at all, so neither counts as "done" even though the batch is over.
    /// Threads the real `inspections`/`skipped` through `QueueRowPartition.classify` — the shared
    /// predicate, not synthesised empty state — even though `.delivered` ignores both today: a
    /// future change to what "delivered" means only has this one call site to get right.
    static func problemsHeadline(jobs: [ToolJob], inspections: [ToolJob.ID: RowInspection] = [:],
                                 skipped: Set<ToolJob.ID> = []) -> String {
        let done = jobs.filter { QueueRowPartition.classify(job: $0, inspections: inspections, skipped: skipped) == .delivered }.count
        return "\(done) of \(jobs.count) files done"
    }

    /// Rows needing the user's attention: a run-time failure, or an add-time problem
    /// (locked/missing/unreadable), that was never skipped or fixed — mirrors
    /// `QueueView.screenState`'s own `hasFailed`/`hasUnresolvedProblem` via the same shared
    /// `QueueRowPartition.classify`, so a skipped failed/problem row (resolved-by-skip) drops out
    /// of this count exactly as it drops out of `.problems`, never stranding the header's claim.
    static func problemsSubtitle(jobs: [ToolJob], inspections: [ToolJob.ID: RowInspection],
                                 skipped: Set<ToolJob.ID> = [], savedSoFarBytes: Int) -> String {
        let needAttention = jobs.filter { job in
            switch QueueRowPartition.classify(job: job, inspections: inspections, skipped: skipped) {
            case .failedActionable, .problemUnresolved: return true
            case .delivered, .failedSkipped, .problemSkipped, .cleanPending, .cleanSkipped, .transient: return false
            }
        }.count
        let savedPart = savedSoFarBytes > 0 ? "\(QueueByteFormat.string(savedSoFarBytes)) saved. " : ""
        return needAttention == 1 ? "\(savedPart)One file needs something from you."
                                  : "\(savedPart)\(needAttention) files need something from you."
    }

    private var ellipsisMenu: some View {
        Menu {
            Button("Recent batches…", action: onRecentBatches)
            Button("Where files are saved…", action: onChooseFolder)
            Button("About Toolbox", action: onAbout)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHoveringEllipsis ? Theme.Colors.text : Theme.Colors.textSecondary)
                .frame(width: 28, height: 28)
                // Handoff: `transition:background .15s`, the fill deepening on hover. A `Menu`
                // has no `configuration.isPressed` to read, so this and `saveDestinationMenu`
                // are hover-only — the two native `Menu`s (DESIGN.md §4.3) are the only
                // interactive surfaces in the app without a press state.
                .background(isHoveringEllipsis ? Theme.Colors.fill : Theme.Colors.background,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        // The ⋯ IS the affordance; AppKit's disclosure chevron beside it is redundant chrome and
        // widens the square hit area into a lopsided rectangle. (The save-destination menu keeps
        // its chevron — there the "⌄" is part of the labelled control, DESIGN.md §9 03.)
        .menuIndicator(.hidden)
        .fixedSize()
        .continuousHover($isHoveringEllipsis)
        .animation(Theme.Motion.hoverCurve(reduceMotion: reduceMotion), value: isHoveringEllipsis)
        .accessibilityLabel("More")
    }
}

/// The result's mark, which VoiceOver skips: the headline beside it already says it.
private struct HeadlineMark: View {
    let mark: SettledList.Mark

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hasAppeared = false

    var body: some View {
        shape
            .frame(width: 22, height: 22)
            // DESIGN.md §8's `checkPop`.
            .scaleEffect(hasAppeared || reduceMotion ? 1 : 0.4)
            .onAppear {
                guard !reduceMotion else { hasAppeared = true; return }
                withAnimation(.spring(response: Theme.Motion.checkPop, dampingFraction: 0.58)) { hasAppeared = true }
            }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var shape: some View {
        switch mark {
        case .done: disc(Theme.Colors.success, "checkmark", .white)
        case .note: disc(Theme.Colors.warn, "exclamationmark", Color(hex: 0x1D1D1F))
        case .same: disc(Theme.Colors.textTertiary, "minus", Theme.Colors.surface)
        case .stopped: disc(Theme.Colors.textTertiary, "pause.fill", Theme.Colors.surface)
        case .blocked:
            Image(systemName: "exclamationmark.triangle.fill")
                .resizable().scaledToFit().foregroundStyle(Theme.Colors.danger)
        }
    }

    private func disc(_ tint: Color, _ symbol: String, _ ink: Color) -> some View {
        ZStack {
            Circle().fill(tint)
            Image(systemName: symbol).font(.system(size: 11, weight: .bold)).foregroundStyle(ink)
        }
    }
}

#Preview("Header – Ready") {
    QueueHeaderView(model: QueueViewModel(), state: .ready,
                    onAdd: {}, onClear: {}, onChooseFolder: {}, onRecentBatches: {}, onAbout: {}, onCancel: {},
                    qualityPresented: .constant(false), ocrPresented: .constant(false))
        .frame(width: 900)
        .background(Theme.Colors.surface)
}
