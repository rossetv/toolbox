// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// The window's bottom bar: while a run is on, what has been saved and Cancel; otherwise where
/// things stand (the estimate, or where the new files are) and the next step.
struct QueueFooterView: View {
    @ObservedObject var model: QueueViewModel
    let state: QueueScreenState
    let onStart: () -> Void
    let onCancel: () -> Void
    let onChangeQuality: () -> Void
    let onAddMore: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var folderMenu = PopUpMenu.Anchor()
    /// The last estimate that covered every file then ready.
    @State private var held: Estimate?

    var body: some View {
        HStack(spacing: Theme.Spacing.medium) {
            words.frame(maxWidth: .infinity, alignment: .leading)
            // The buttons keep their words on one line; the text beside them gives way.
            trailing.fixedSize()
        }
        // Swapped in one frame, so old and new words never show through each other.
        .id(state == .working)
        .transition(.identity)
        .padding(.horizontal, Theme.Spacing.large)
        .padding(.vertical, Theme.Spacing.medium)
        .background(Theme.Colors.surface)
        .onChange(of: measured, initial: true) { _, new in
            if let new { held = new }
        }
    }

    /// What was just chosen for every scan takes the place of the usual words, except where a
    /// change of quality or a broken install has more to say.
    private var words: some View {
        Group {
            if let notice = model.scanNotice, state != .empty, model.loadError == nil,
               !(state == .working && model.isChangingQuality) {
                noticeLines(notice).transition(.swapping(reduceMotion: reduceMotion))
            } else {
                leading.transition(.swapping(reduceMotion: reduceMotion))
            }
        }
        .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion), value: model.scanNotice)
    }

    private func noticeLines(_ notice: ScanNotice) -> some View {
        let words = Self.noticeWords(notice)
        return VStack(alignment: .leading, spacing: 1) {
            Text(words.title).themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
                .lineLimit(1).truncationMode(.middle)
                .help(words.title)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let also = words.also {
                    Text(also).themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                        .lineLimit(1)
                        .help(also)
                }
                // The sentence gives way before the way back does.
                LinkButton(title: "Ask me each time instead", compact: true) {
                    Task { await model.setScanPreference(.ask) }
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var leading: some View {
        switch state {
        case .empty:
            EmptyView()
        case .working:
            if model.isChangingQuality {
                lines(Self.changeHeadline(model: model),
                      "Each file keeps its current version until the new one is ready.")
            } else {
                // D2's recorded copy divergence (spec §6.8): concurrency stayed P-core parallel,
                // so the handoff's "one core at a time" line would be false.
                lines(Self.workingHeadline(model: model),
                      "Toolbox works several files at once on your Mac's fastest cores.")
            }
        case .ready, .finished, .problems:
            let words = Self.words(model: model)
            let title = isEstimate
                ? Self.estimateLine(Estimate(line: words.title, ids: readyIDs),
                                    waiting: isMeasuring, held: held)
                : words.title
            lines(title, words.detail)
        }
    }

    private func lines(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
                .lineLimit(1).truncationMode(.middle)
                .help(title)
            Text(detail).themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                .lineLimit(2)
                .help(detail)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if Self.offersCancel(model: model, state: state) {
            cancelButton
        } else if state == .ready || state == .finished || state == .problems {
            let list = model.settled
            HStack(spacing: Theme.Spacing.small) {
                if list.offersChangeQuality {
                    SecondaryButton(title: "Change Quality\u{2026}", action: onChangeQuality)
                }
                switch list.nextStep {
                case .start(let title):
                    if list.offersFinder { finderButton(list.folders, primary: false) }
                    PrimaryButton(title: title, isEnabled: model.canStart, action: onStart)
                case .showInFinder:
                    finderButton(list.folders, primary: true)
                case .addFiles:
                    PrimaryButton(title: "Add Files\u{2026}", action: onAddMore)
                case .rowHasIt:
                    SecondaryButton(title: "Add Files\u{2026}", action: onAddMore)
                }
            }
        }
    }

    /// Whether this bar holds Cancel. A change of quality that is running has its own at the top of
    /// the window; while it only puts kept versions back there is none but this one.
    static func offersCancel(model: QueueViewModel, state: QueueScreenState) -> Bool {
        switch state {
        case .empty: false
        case .working: !model.isChangingQuality
        case .ready, .finished, .problems: model.isRebuildingVersion || model.isPuttingKeptVersionsBack
        }
    }

    private var cancelButton: some View {
        SecondaryButton(title: model.isStopping ? "Stopping\u{2026}" : "Cancel", action: onCancel)
            .disabled(model.isStopping)
    }

    @ViewBuilder
    private func finderButton(_ folders: [SettledList.DeliveredFolder], primary: Bool) -> some View {
        let several = folders.count > 1
        let title = several ? "Show in Finder \u{25BE}" : "Show in Finder"
        let action = { several ? chooseFolder(folders) : folders.first.map(Self.show) ?? () }
        Group {
            if primary {
                PrimaryButton(title: title, action: action)
            } else {
                SecondaryButton(title: title, action: action)
            }
        }
        .background(folderMenu.marker)
        .accessibilityLabel("Show in Finder")
        .accessibilityHint(several ? "Opens a menu of folders" : "")
    }

    // MARK: Show in Finder

    private func chooseFolder(_ folders: [SettledList.DeliveredFolder]) {
        PopUpMenu.show(zip(Self.folderTitles(folders), folders).map { title, folder in
            .action(title: title, run: { Self.show(folder) })
        }, below: folderMenu)
    }

    /// Looked at only when asked for, so drawing never touches the disk.
    private static func show(_ folder: SettledList.DeliveredFolder) {
        let found = reveal(folder) { FileManager.default.fileExists(atPath: $0.path) }
        if let open = found.open {
            NSWorkspace.shared.open(open)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(found.select)
        }
    }

    /// The files still there to select, or the folder to open when none are.
    static func reveal(_ folder: SettledList.DeliveredFolder,
                       exists: (URL) -> Bool) -> (select: [URL], open: URL?) {
        let present = folder.files.filter(exists)
        return (present, present.isEmpty ? folder.url : nil)
    }

    /// Each folder by name and count, with its parent where two share a name.
    static func folderTitles(_ folders: [SettledList.DeliveredFolder]) -> [String] {
        let names = folders.map(\.url.lastPathComponent)
        return zip(folders, names).map { folder, name in
            let shared = names.filter { $0 == name }.count > 1
            let parent = folder.url.deletingLastPathComponent().lastPathComponent
            let shown = shared ? "\(parent) \u{203A} \(name)" : name
            return "\(shown) (\(QueueByteFormat.count(folder.files.count, "file")))"
        }
    }

    // MARK: what the left-hand side says

    static func noticeWords(_ notice: ScanNotice) -> (title: String, also: String?) {
        let kind = notice.kept == .mrc ? "sharp text" : "real paper"
        let count = notice.alsoWaiting
        let also = count == 0 ? nil : "Also used for the \(count) that \(count == 1 ? "was" : "were") waiting."
        return ("Colour scans now keep \(kind), without asking", also)
    }

    struct Estimate: Equatable {
        let line: String
        let ids: Set<ToolJob.ID>
    }

    static func words(model: QueueViewModel) -> (title: String, detail: String) {
        words(model.settled, loadError: model.loadError, verbsOn: model.compressOn || model.ocrOn)
    }

    static func words(_ list: SettledList, loadError: String?,
                      verbsOn: Bool) -> (title: String, detail: String) {
        if loadError != nil {
            return ("Part of Toolbox is missing",
                    "It can't work on your files. Download Toolbox again.")
        }
        if !verbsOn, case .start = list.nextStep {
            return (list.place, "Choose Compress or OCR to start.")
        }
        return (list.place, list.placeDetail)
    }

    /// Keeps the last saving on screen while files added since are still being measured, so the
    /// figure does not fall back to a bare total and then return.
    static func estimateLine(_ current: Estimate, waiting: Bool, held: Estimate?) -> String {
        guard waiting, let held, held.line.contains("\u{2192}"), held.ids.isSubset(of: current.ids)
        else { return current.line }
        return held.line
    }

    private var isEstimate: Bool {
        model.loadError == nil && model.settled.groups.contains { $0.kind == .ready }
    }

    private var readyIDs: Set<ToolJob.ID> {
        Set(model.settled.groups.filter { $0.kind == .ready || $0.kind == .notStarted }.flatMap(\.ids))
    }

    private var isMeasuring: Bool { Self.isMeasuring(readyIDs, model: model) }

    /// Whether an estimate is still being worked out: a finished analysis may have none to give.
    static func isMeasuring(_ ids: Set<ToolJob.ID>, model: QueueViewModel) -> Bool {
        model.jobs.contains {
            ids.contains($0.id) && $0.estimate == nil && model.effectiveVerbs(for: $0.id).compress
                && model.analysis(for: $0)?.isFinal != true
        }
    }

    /// The estimate worth remembering: one that covers every ready file.
    private var measured: Estimate? {
        guard state != .working, isEstimate, !isMeasuring else { return nil }
        return Estimate(line: model.settled.place, ids: readyIDs)
    }

    // MARK: pure, testable copy

    /// Screen 03's subline: the divergence note (DESIGN.md §9 04c) whenever any row has its
    /// own per-file settings, else the plain originals-are-safe reassurance. Only the singular
    /// wording is pinned by the handoff; a truthful plural is a recorded divergence.
    static func readySubline(model: QueueViewModel) -> String {
        // `differsFromBatch`, not a count of `overrides` entries: a stored field the batch has
        // since floored away changes nothing about the run, and a footer line announcing a
        // divergence that no longer exists is the same lie the row's mark used to tell.
        let overridden = model.jobs.filter { model.differsFromBatch($0.id) }.count
        guard overridden > 0 else { return "Your originals stay exactly where they are." }
        // The second clause is verb-aware: with Compress off, `describeQueued` renders no estimate
        // on any row (it shows the same size either side), so promising that one "differs from the
        // batch" points at a figure that is not on screen. The divergence itself is still real —
        // the row carries settings of its own — so the first clause stands either way.
        guard model.compressOn else {
            return overridden == 1 ? "One file has its own settings."
                                   : "\(overridden) files have their own settings."
        }
        if overridden == 1 {
            return "One file has its own settings, so its estimate differs from the batch."
        }
        return "\(overridden) files have their own settings, so their estimates differ from the batch."
    }

    /// While `canStart` is refused by an in-flight update (spec §6.10's other mutual-exclusion
    /// direction), the ordinary batch caption would read as live when it can't be pressed. Honest
    /// short copy — a recorded divergence, since the handoff has no line for this state.
    static func startTitle(model: QueueViewModel) -> String {
        if model.isUpdatingNow { return "Updating\u{2026}" }
        if model.continuesQualityChange {
            let left = model.armedCount
            return left == 1 ? "Change the Other File" : "Change the Other \(left)"
        }
        // `healthyQueuedCount`, never `pendingCount`: the latter counts every queued/analysing row,
        // including an unresolved problem row (locked/missing/unreadable) that `compress()` never
        // actually runs — this caption must count the same rows the run does.
        let queued = model.healthyQueuedCount, armed = model.armedCount
        // Start reads these too, so a button that counts the files counts them.
        let reads = armed > 0 ? model.jobs.filter(model.isUnread).count : 0
        if reads > 0 { return "Start \(queued + armed + reads)" }
        if queued > 0, armed > 0 { return "Compress \(queued) \u{00B7} Recompress \(armed)" }
        if armed > 0 { return "Recompress \(QueueByteFormat.count(armed, "PDF"))" }
        return "Start"
    }

    /// How far a change of quality has got, over all the files it set out to change.
    static func changeHeadline(model: QueueViewModel) -> String {
        let ids = model.qualityRun.map { Array($0.before.keys) } ?? []
        let done = ids.filter {
            switch model.qualityStanding(of: $0) {
            case .waiting, .remaking: false
            default: true
            }
        }.count
        return "\(done) of \(QueueByteFormat.count(ids.count, "file")) done"
    }

    /// "N MB saved so far" — never "0 MB saved" (spec §6.3's forbidden string): an all-OCR batch
    /// (or one still too early to have shipped a compressed row) reads the searchable count
    /// instead (`testAllOCRBatchFooterNeverSaysZeroSaved`).
    static func workingHeadline(model: QueueViewModel) -> String {
        let saved = model.batchProgress?.savedSoFarBytes ?? 0
        if saved > 0 { return "\(QueueByteFormat.string(saved)) saved so far" }
        let searchable = model.searchableRowCount
        guard searchable > 0 else { return "Working…" }
        return "\(QueueByteFormat.count(searchable, "file")) made searchable so far"
    }
}

#Preview("Footer – Ready") {
    QueueFooterView(model: QueueViewModel(), state: .ready,
                    onStart: {}, onCancel: {}, onChangeQuality: {}, onAddMore: {})
        .frame(width: 900)
}
