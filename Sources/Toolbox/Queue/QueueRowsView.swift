// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// A removed row's exit state, driven from `progress` 0 (untouched) → 1 (gone). The row squeezes
/// vertically far more than it narrows — the direction the list is closing anyway, so the two
/// motions agree — drifts up a few points, blurs, and fades: a puff rather than a snap. A uniform
/// scale was tried first and reads as wrong at row width: a 900pt-wide element shrinking towards
/// its centre pulls the eye sideways, away from the gap actually closing.
private struct RowPoof: ViewModifier {
    /// 0…1. `AnyTransition.modifier` only ever hands this the two ends; interpolation between
    /// them is the animation's.
    let progress: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 1 - 0.02 * progress, y: 1 - 0.12 * progress, anchor: .center)
            .offset(y: -5 * progress)
            .blur(radius: 9 * progress)
            .opacity(1 - progress)
    }
}

/// Byte formatting shared by the header/rows/footer copy — one place so a figure never reads
/// differently two lines apart.
enum QueueByteFormat {
    /// Views ask on every redraw, so each file is read once. The URL is part of the key because
    /// "Find it…" points a row at another file; a failed read is not remembered.
    @MainActor private static var sizes: [ToolJob.ID: (url: URL, bytes: Int)] = [:]

    /// For a row pointed at another file that may sit at the same path.
    @MainActor static func forgetSize(of id: ToolJob.ID) {
        sizes[id] = nil
    }

    @MainActor static func size(of job: ToolJob) -> Int? {
        if let known = sizes[job.id], known.url == job.url { return known.bytes }
        // A fresh URL value: `URL` caches resource values of its own.
        let url = URL(fileURLWithPath: job.url.path)
        guard let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        sizes[job.id] = (job.url, bytes)
        return bytes
    }

    static func string(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// "N noun(s)" — the pluralisation ternary retyped at every count site in the queue UI
    /// (CODE_GUIDELINES.md §8.2: one owner per behaviour).
    static func count(_ n: Int, _ singular: String) -> String {
        "\(n) \(singular)\(n == 1 ? "" : "s")"
    }
}

/// One line of the list: the name of a group, or a file. A file has the same id under every group,
/// so its row travels instead of being taken out and built again.
enum QueueListItem: Identifiable {
    case heading(SettledList.Group)
    case row(ToolJob)

    enum ID: Hashable {
        case heading(SettledList.Kind)
        case row(ToolJob.ID)
    }

    var id: ID {
        switch self {
        case .heading(let group): return .heading(group.kind)
        case .row(let job): return .row(job.id)
        }
    }

    /// `groups` is nil while a run works: the files then keep the order they were added in.
    static func list(jobs: [ToolJob], groups: [SettledList.Group]?) -> [QueueListItem] {
        guard let groups else { return jobs.map(QueueListItem.row) }
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        return groups.flatMap { group in
            (group.title == nil ? [] : [.heading(group)]) + group.ids.compactMap { byID[$0].map(QueueListItem.row) }
        }
    }

    /// The group whose lines are passing under the top edge.
    static func group(in items: [QueueListItem], crossing: Set<ID>) -> SettledList.Group? {
        var current: SettledList.Group?
        for item in items {
            if case .heading(let group) = item { current = group }
            if crossing.contains(item.id) { return current }
        }
        return nil
    }

    /// Whether lines present both times changed places, rather than some only coming or going.
    static func reorders(_ old: [ID], _ new: [ID]) -> Bool {
        let before = Set(old), after = Set(new)
        return old.filter(after.contains) != new.filter(before.contains)
    }

    /// Files that need a look when a run ends, and new files, are at the top: go there to show
    /// them. Nil stands for a run at work.
    static func returnsToTop(from old: SettledList.Kind?, to new: SettledList.Kind?) -> Bool {
        old == nil ? new == .needsLook : new == .ready
    }
}

/// The lines passing under the list's top edge. On its own, so scrolling redraws only the pinned
/// name and not the rows.
@Observable
private final class TopEdge {
    var crossing: Set<QueueListItem.ID> = []
}

private struct GroupHeading: View {
    let group: SettledList.Group
    let onSkipAll: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            SectionLabel(group.title ?? "")
                .accessibilityLabel(group.title ?? "")
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if group.offersSkipAll {
                LinkButton(title: "Skip All", action: onSkipAll)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }
}

/// The current group's name, held at the top edge while its rows scroll by. The name in the list
/// is the one VoiceOver and the keyboard reach.
private struct PinnedHeading: View {
    let items: [QueueListItem]
    let edge: TopEdge
    let onSkipAll: () -> Void

    var body: some View {
        if let group = QueueListItem.group(in: items, crossing: edge.crossing) {
            GroupHeading(group: group, onSkipAll: onSkipAll)
                .focusable(false)
                .padding(.horizontal, Theme.Spacing.large)
                .background(Theme.Colors.surface)
                .accessibilityHidden(true)
                .transaction { $0.animation = nil }
        }
    }
}

/// The scrollable queue list: every row across screens 03 (ready)/05 (working)/06 (finished)/10
/// (problems), one shape (`QueueRow`) whose trailing content and copy this view composes per row
/// from the model (`displayedSizes`/`searchableByCard[.shipped]`, never `job.state`'s
/// `RowOutcome` alone — the outcome is stale after a re-run and disagrees by design on the
/// all-lossy path).
struct QueueRowsView: View {
    @ObservedObject var model: QueueViewModel
    let state: QueueScreenState

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var perFileJobID: ToolJob.ID?
    @State private var versionsJobID: ToolJob.ID?
    @State private var edge = TopEdge()
    /// Counts the regroupings to fade under Reduce Motion.
    @State private var regroupings = 0

    private static let spacing: CGFloat = 2
    private static let listID = "list"

    var body: some View {
        let groups = state == .working ? nil : model.settled.groups
        let items = QueueListItem.list(jobs: model.jobs, groups: groups)
        let ids = items.map(\.id)
        let hasHeadings = if case .heading = items.first { true } else { false }
        ScrollViewReader { scroller in
            ScrollView {
                // Lazy, so a long queue builds and animates only the rows on screen. One flat
                // `ForEach`: a row changing `Section` would be removed and built again.
                LazyVStack(spacing: Self.spacing) {
                    ForEach(items) { item in
                        line(item, isFirst: item.id == ids.first)
                            .onGeometryChange(for: Bool.self) { line in
                                let frame = line.frame(in: .scrollView)
                                return frame.minY < 0 && frame.maxY + Self.spacing > 0
                            } action: { isCrossing in
                                if isCrossing {
                                    edge.crossing.insert(item.id)
                                } else {
                                    edge.crossing.remove(item.id)
                                }
                            }
                            .onDisappear { edge.crossing.remove(item.id) }
                    }
                    if state == .ready || (state != .working && model.jobs.count <= 5) {
                        dropHint
                            .transition(.swapping(reduceMotion: reduceMotion))
                    }
                }
                .padding(.horizontal, Theme.Spacing.large)
                .padding(.top, hasHeadings ? 0 : Theme.Spacing.medium)
                .padding(.bottom, Theme.Spacing.medium)
                .id(Self.listID)
            }
            .overlay(alignment: .top) {
                PinnedHeading(items: items, edge: edge, onSkipAll: model.skipAllBlocked)
            }
            .onChange(of: groups?.first?.kind) { old, new in
                if QueueListItem.returnsToTop(from: old, to: new) {
                    scroller.scrollTo(Self.listID, anchor: .top)
                }
            }
        }
        // On the scroll view, not its content: the clamp after a removal at the bottom of a
        // long list must move with the rows.
        // Keyed on the identities and their order rather than on `model.jobs` itself: the queue
        // mutates from a dozen places across the view model (add, remove, skip, clearFinished,
        // the run's own state writes), and animating in the view layer keeps every one of them
        // from having to remember a `withAnimation`. Progress writes don't change the id
        // list, so a running batch doesn't re-trigger this.
        // Under Reduce Motion the other rows jump, and only once a removed row has faded.
        .animation(reduceMotion ? .linear(duration: 0.001).delay(Theme.Motion.hover)
                                : Theme.Motion.standard,
                   value: ids)
        // Under Reduce Motion the list fades out, the rows jump while it is hidden, and it fades
        // back in.
        .keyframeAnimator(initialValue: 1.0, trigger: regroupings) { list, opacity in
            list.opacity(opacity)
        } keyframes: { _ in
            LinearKeyframe(0, duration: Theme.Motion.hover)
            LinearKeyframe(0, duration: 0.05)
            LinearKeyframe(1, duration: 0.2)
        }
        .onChange(of: ids) { old, new in
            if reduceMotion, QueueListItem.reorders(old, new) { regroupings += 1 }
        }
    }

    @ViewBuilder
    private func line(_ item: QueueListItem, isFirst: Bool) -> some View {
        switch item {
        case .heading(let group):
            GroupHeading(group: group, onSkipAll: model.skipAllBlocked)
                .padding(.top, isFirst ? 0 : 8)
                .transition(.opacity)
        case .row(let job):
            row(for: job)
                // The handoff lands dropped rows rising into place; a removed row puffs
                // out (see `RowPoof`) rather than the list snapping shut under the pointer.
                .transition(.asymmetric(
                    insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 26)),
                    removal: rowRemoval
                ))
        }
    }

    /// `RowPoof` on its own fast ease-out, deliberately shorter than the standard spring the rows
    /// below close the gap on: measured on a screen recording, the ghost is gone in ~0.24s while
    /// the gap is still closing, so the two read as one gesture instead of a snap. Under Reduce
    /// Motion it is a plain fade: the row still leaves visibly, with no transform (DESIGN.md §8).
    private var rowRemoval: AnyTransition {
        guard !reduceMotion else { return .opacity.animation(.linear(duration: Theme.Motion.hover)) }
        return .modifier(active: RowPoof(progress: 1), identity: RowPoof(progress: 0))
            .animation(.easeOut(duration: Theme.Motion.rowPoof))
    }

    private var dropHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.down.to.line").font(.system(size: 11))
            Text("Drop more PDFs anywhere in this window").themeFont(.meta)
        }
        .foregroundStyle(Theme.Colors.textTertiary)
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.large)
    }

    // MARK: row composition

    @ViewBuilder
    private func row(for job: ToolJob) -> some View {
        let base = Self.describe(job: job, model: model, state: state)
        let descriptor = Self.overlaidForVersionChoice(base, isChoosing: versionsJobID == job.id)
        let open: (() -> Void)? = descriptor.canOpen
            ? { NSWorkspace.shared.open(Self.urlToOpen(for: job, model: model)) } : nil
        let settings: (() -> Void)? = descriptor.canConfigure ? { perFileJobID = job.id } : nil
        let versions: (() -> Void)? = descriptor.capsuleTitle != nil ? { versionsJobID = job.id } : nil
        let remove: (() -> Void)? = descriptor.canRemove ? { model.remove(job) } : nil
        let hasResult = if case .done = job.state { true } else { false }
        QueueRow(
            name: job.url.lastPathComponent,
            meta: descriptor.meta,
            metaAccent: descriptor.metaAccent,
            fileURL: job.url,
            emphasis: descriptor.emphasis,
            metaLineLimit: descriptor.metaLineLimit,
            speech: Self.speech(for: descriptor, hasResult: hasResult, open: open,
                                settings: settings, versions: versions, remove: remove),
            onOpen: open,
            onGear: settings,
            gearIsMarked: descriptor.isOverridden,
            // Anchored to the gear button itself (see `QueueRow`'s doc comment on this param) —
            // attaching this externally to the whole row, as before, opened it centred in the
            // window instead of tailed on the gear.
            gearPopoverPresented: descriptor.canConfigure
                ? Binding(get: { perFileJobID == job.id }, set: { if !$0 { perFileJobID = nil } }) : nil,
            gearPopoverContent: descriptor.canConfigure
                ? { AnyView(PerFileSettingsPopover(model: model, jobID: job.id)) } : nil,
            onRemove: remove,
            versionsCapsuleTitle: descriptor.capsuleTitle,
            isVersionsCapsuleOpen: versionsJobID == job.id,
            onVersionsCapsule: versions,
            // Anchored to the capsule button itself (see `QueueRow`'s doc comment on this param) —
            // attaching this externally to the whole row, as before, opened it centred in the
            // window instead of tailed on the capsule.
            versionsPopoverPresented: descriptor.capsuleTitle != nil
                ? Binding(get: { versionsJobID == job.id }, set: { if !$0 { versionsJobID = nil } }) : nil,
            versionsPopoverContent: descriptor.capsuleTitle != nil
                ? { AnyView(VersionsPopoverContent(model: model, jobID: job.id)) } : nil
        ) {
            AnyView(trailing(for: job, descriptor: descriptor)
                .id(descriptor.trailing.shape)
                .transition(.swapping(reduceMotion: reduceMotion)))
        }
        // A row that loses its capsule — a failed switch drops it to `.failed`, a re-run to
        // `.running` — takes its popover with it, so the binding above that clears this never
        // fires. Left set, the id would silently re-enter "choosing" the moment the row finished
        // and got its capsule back.
        .onChange(of: descriptor.capsuleTitle == nil) { _, lostCapsule in
            if lostCapsule, versionsJobID == job.id { versionsJobID = nil }
        }
    }

    /// `.active`'s live ETA reads as a plain figure (`.body13`); every other slot's size figure
    /// is the row-name weight (matches the component's own preview gallery).
    private func statusTextFont(_ kind: StatusIndicator.Kind) -> Theme.Typography {
        if case .active = kind { return .body13 }
        return .rowName
    }

    private func statusTextColor(_ kind: StatusIndicator.Kind) -> Color {
        switch kind {
        case .queued, .active, .unchanged: return Theme.Colors.textTertiary
        case .finished, .warn: return Theme.Colors.text
        }
    }

    /// Explicit `AnyView`, not an opaque `some View`: the five branches are genuinely
    /// heterogeneous view types, and erasing here — once, at this one seam — is what lets
    /// `QueueRow<Trailing>`'s generic parameter resolve cleanly instead of the whole call chain
    /// (this method's callers, `QueueRow`'s own modifier chain) fighting over a single opaque type.
    private func trailing(for job: ToolJob, descriptor: RowDescriptor) -> AnyView {
        switch descriptor.trailing {
        case .sizeColumn(let current, let target, let kind, let sameSize):
            let column = QueueRowSizeColumn(current: current, target: target, sameSize: sameSize)
            if let kind {
                return AnyView(HStack(spacing: 9) {
                    column
                    StatusIndicator(kind: kind)
                }
                .accessibilityHidden(true))
            } else {
                return AnyView(column.accessibilityHidden(true))
            }
        case .status(let text, let kind):
            return AnyView(HStack(spacing: 9) {
                if let text {
                    Text(text).themeFont(statusTextFont(kind)).foregroundStyle(statusTextColor(kind))
                        .lineLimit(1).fixedSize()
                }
                StatusIndicator(kind: kind)
            }
            .accessibilityHidden(true))
        case .problem(let primary, let link):
            return AnyView(HStack(spacing: 10) {
                if let primary {
                    SecondaryButton(title: primary.title, action: primary.action)
                }
                if let link {
                    LinkButton(title: link.title, action: link.action)
                }
            })
        case .problemPair(let first, let second):
            return AnyView(HStack(spacing: 10) {
                if let first {
                    LinkButton(title: first.title, action: first.action)
                }
                if let second {
                    LinkButton(title: second.title, action: second.action)
                }
            })
        case .skipped(let onUndo):
            return AnyView(HStack(spacing: 10) {
                Text("Skipped").themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                    .accessibilityHidden(true)
                if let onUndo {
                    LinkButton(title: onUndo.title, action: onUndo.action)
                }
            })
        }
    }

    // MARK: pure, testable derivation

    /// One row's presentation, entirely determined by the model — the piece `QueueViewStateTests`
    /// exercises directly (a SwiftUI body cannot be unit-tested; this can).
    struct RowDescriptor: Equatable {
        enum Trailing: Equatable {
            case sizeColumn(current: String, target: String, kind: StatusIndicator.Kind? = nil, sameSize: Bool = false)
            case status(text: String?, kind: StatusIndicator.Kind)
            case problem(primary: RowAction?, link: RowAction?)
            case problemPair(RowAction?, RowAction?)
            case skipped(onUndo: RowAction?)

            /// Which controls the slot holds: a change of these replaces the slot, while a change
            /// of figures alone updates it in place.
            var shape: Int {
                switch self {
                case .sizeColumn(_, _, let kind, _): return kind == nil ? 0 : 1
                case .status: return 2
                case .problem: return 3
                case .problemPair: return 4
                case .skipped: return 5
                }
            }

            static func == (lhs: Trailing, rhs: Trailing) -> Bool {
                switch (lhs, rhs) {
                case (.sizeColumn(let a, let b, let d, let i), .sizeColumn(let e, let f, let h, let j)):
                    return a == e && b == f && d == h && i == j
                case (.status(let a, let b), .status(let c, let d)):
                    return a == c && b == d
                case (.problem(let a, let b), .problem(let c, let d)):
                    return a?.title == c?.title && b?.title == d?.title
                case (.problemPair(let a, let b), .problemPair(let c, let d)):
                    return a?.title == c?.title && b?.title == d?.title
                case (.skipped(let a), .skipped(let b)):
                    return a?.title == b?.title
                default:
                    return false
                }
            }
        }

        /// A named action — equality compares titles only (closures aren't `Equatable`), which is
        /// all a descriptor-shape test needs.
        struct RowAction {
            let title: String
            let action: () -> Void
        }

        var meta: String
        var metaLineLimit = 2
        /// `.danger` for a `recompressErrors` note (R12); `.accent` (the `QueueRow` default) for
        /// every other use — e.g. "Its own settings". Nil when the row has no accent text at all.
        /// The colour is the register: `choosingVersion` reads it to tell a failure from a remark.
        var metaAccent: (text: String, colour: Color)? = nil
        var emphasis: QueueRow<AnyView>.Emphasis = .none
        var trailing: Trailing
        var canOpen = false
        var canConfigure = false
        var canRemove = false
        /// This row carries per-file settings — the gear goes accent and stops hiding until hover
        /// (spec §7, DESIGN.md §9 04c), so the queue shows which rows have left the batch without
        /// the user sweeping the pointer down the list.
        var isOverridden = false
        var capsuleTitle: String? = nil

        static func == (lhs: RowDescriptor, rhs: RowDescriptor) -> Bool {
            lhs.meta == rhs.meta
                && lhs.metaLineLimit == rhs.metaLineLimit
                && lhs.metaAccent?.text == rhs.metaAccent?.text
                && lhs.metaAccent?.colour == rhs.metaAccent?.colour
                && emphasisEqual(lhs.emphasis, rhs.emphasis)
                && lhs.trailing == rhs.trailing && lhs.canOpen == rhs.canOpen
                && lhs.canConfigure == rhs.canConfigure && lhs.canRemove == rhs.canRemove
                && lhs.isOverridden == rhs.isOverridden
                && lhs.capsuleTitle == rhs.capsuleTitle
        }

        /// `QueueRow.Emphasis` (`QueueComponents.swift`) has no associated values but was
        /// never declared `Equatable` there — this file cannot add the conformance (out of
        /// scope), so a plain case-by-case comparison stands in for it.
        private static func emphasisEqual(_ a: QueueRow<AnyView>.Emphasis, _ b: QueueRow<AnyView>.Emphasis) -> Bool {
            switch (a, b) {
            case (.none, .none), (.degraded, .degraded),
                 (.problemDanger, .problemDanger), (.problemWarn, .problemWarn):
                return true
            default:
                return false
            }
        }
    }

    /// The file `onOpen`/Return should open: the shipped version when one exists, else whatever
    /// the queue itself delivered, else the original (mirrors the pre-redesign `CompressView`'s
    /// own fallback chain) — the STORE is asked first, since a recompressed no-gain row has a
    /// delivered file while `job.resultURL` stays nil.
    static func urlToOpen(for job: ToolJob, model: QueueViewModel) -> URL {
        model.versions(for: job)?.shipped?.url ?? job.resultURL ?? job.url
    }

    /// Builds one row's descriptor. `model` methods only — never `job.state`'s `RowOutcome` for a
    /// size or a searchability word (the model's values are never stale; the job state's can be).
    static func describe(job: ToolJob, model: QueueViewModel, state: QueueScreenState) -> RowDescriptor {
        switch job.state {
        case .queued, .analysing:
            return describeQueued(job: job, model: model, state: state)
        case .running(let fraction):
            return describeRunning(job: job, model: model, fraction: fraction)
        case .done:
            return describeDone(job: job, model: model, state: state)
        case .failed(let message):
            return describeFailed(job: job, model: model, message: message)
        }
    }

    /// Pressing a row only ever opens a result. Everything that changes the queue is a named
    /// action, offered when its control applies.
    static func speech(for descriptor: RowDescriptor, hasResult: Bool,
                       open: (() -> Void)? = nil, settings: (() -> Void)? = nil,
                       versions: (() -> Void)? = nil, remove: (() -> Void)? = nil) -> RowSpeech {
        var speech = RowSpeech(value: spokenValue(descriptor.trailing))
        func offer(_ title: String, _ run: (() -> Void)?) {
            if let run { speech.actions.append(RowSpeech.Action(title: title, run: run)) }
        }
        func offer(_ action: RowDescriptor.RowAction?) {
            if let action { offer(action.title, action.action) }
        }
        if hasResult { speech.open = open } else { offer("Open", open) }
        offer("Settings", settings)
        offer("Versions", versions)
        switch descriptor.trailing {
        case .problem(let first, let second), .problemPair(let first, let second):
            offer(first)
            offer(second)
        case .skipped(let undo):
            offer(undo)
        case .sizeColumn, .status:
            break
        }
        offer("Remove", remove)
        if let versions = descriptor.capsuleTitle { speech.value += ", \(versions)" }
        return speech
    }

    private static func spokenValue(_ trailing: RowDescriptor.Trailing) -> String {
        var parts: [String] = []
        switch trailing {
        case .sizeColumn(let current, let target, let kind, let sameSize):
            parts += spokenSizes(current: current, target: target, sameSize: sameSize)
            // Only a row in a run is waiting; a kindless one has not been started.
            parts.append(kind.map(StatusIndicator.spokenStatus) ?? "Ready")
        case .status(let text, let kind):
            if case .active = kind {
                parts.append(StatusIndicator.spokenStatus(kind))
                if let text, let seconds = Int(text.dropLast("s left".count)) {
                    parts.append("\(QueueByteFormat.count(seconds, "second")) left")
                }
            } else {
                if let text, !text.isEmpty { parts.append(spokenSize(text)) }
                parts.append(StatusIndicator.spokenStatus(kind))
            }
        case .problem, .problemPair:
            parts.append(StatusIndicator.spokenStatus(.warn))
        case .skipped:
            parts.append("Skipped")
        }
        return parts.joined(separator: ", ")
    }

    static func spokenSizes(current: String, target: String, sameSize: Bool) -> [String] {
        var parts: [String] = []
        if current != "—" { parts.append(spokenSize(current)) }
        if !sameSize, target != "—" { parts.append("\(spokenSize(target)) after") }
        return parts
    }

    /// The figure on screen with its unit in words: "≈2.2 MB" is "about 2.2 megabytes".
    static func spokenSize(_ text: String) -> String {
        var spoken = text
        var prefix = ""
        if let first = spoken.first, first == "\u{2248}" || first == "~" {
            spoken.removeFirst()
            prefix = "about "
        }
        for (short, word) in [(" KB", "kilobyte"), (" MB", "megabyte"), (" GB", "gigabyte")]
        where spoken.hasSuffix(short) {
            let number = String(spoken.dropLast(short.count))
            spoken = "\(number) \(word)\(number == "1" ? "" : "s")"
        }
        return prefix + spoken
    }

    /// The overlay a row wears while its OWN versions popover is open (DESIGN.md §9 07): the meta
    /// reads "Choosing a version" in place of whatever the row would otherwise say.
    ///
    /// The danger accent survives it. That accent is the `recompressErrors` note, and the tap that
    /// opened this popover is precisely what writes one — `useVersion`/`useOriginalReference` arm
    /// their failures through `reportKeptVersion` — so blanking it renders a failure the user's own
    /// press just caused as nothing at all until they dismiss the popover, which is the silent
    /// failure R12 forbids. The informational register ("Its own settings") still yields: it
    /// describes the row's settings, not the outcome of a press, and nothing is lost by deferring
    /// it to the popover the user is already reading.
    static func choosingVersion(_ descriptor: RowDescriptor) -> RowDescriptor {
        var overlaid = descriptor
        overlaid.meta = "Choosing a version"
        overlaid.metaLineLimit = 2
        if descriptor.metaAccent?.colour != Theme.Colors.danger { overlaid.metaAccent = nil }
        return overlaid
    }

    /// The overlay, applied ONLY while the row is still a finished row with versions to choose
    /// between. A switch can fail hard — `reportSwitchFailure` puts the row into `.failed`, whose
    /// descriptor carries its message as the META with no accent at all — and that row loses its
    /// versions capsule, so the popover binding that clears `versionsJobID` never fires. Without
    /// this guard the overlay then blanks the one line naming where the user's file was stranded
    /// and pins the row to "Choosing a version" for good, with no popover left to close.
    static func overlaidForVersionChoice(_ descriptor: RowDescriptor, isChoosing: Bool) -> RowDescriptor {
        guard isChoosing, descriptor.capsuleTitle != nil else { return descriptor }
        return choosingVersion(descriptor)
    }

    // MARK: queued / analysing

    private static func describeQueued(job: ToolJob, model: QueueViewModel,
                                       state: QueueScreenState) -> RowDescriptor {
        let inspection = model.inspections[job.id]
        if let problem = inspection?.problem {
            return describeProblem(job: job, model: model, problem: problem, meta: inspection?.metaLine ?? "")
        }
        let meta = inspection?.metaLine ?? "Queued"
        if state == .working {
            // Not yet started while siblings run (screen 05's "Next" queued row).
            let current = job.estimate.map { QueueByteFormat.string($0.predictedBytes) }
                ?? QueueByteFormat.size(of: job).map(QueueByteFormat.string) ?? ""
            return RowDescriptor(meta: "Next", trailing: .status(text: current, kind: .queued), canOpen: true)
        }
        // Per-file override (spec §7, DESIGN.md §9 04c): an overridden row's meta gets the
        // accent "Its own settings" — the popover's own "Reset override" is what clears it.
        let isOverridden = model.differsFromBatch(job.id)
        let metaAccent: (text: String, colour: Color)? = isOverridden
            ? (text: "Its own settings", colour: Theme.Colors.accent) : nil
        guard model.effectiveVerbs(for: job.id).compress else {
            // No compress leg, so no size-change projection to promise: OCR alone never shrinks a
            // file, and advertising a drop the row will not deliver is dishonest.
            let sizeText = QueueByteFormat.size(of: job).map(QueueByteFormat.string) ?? "—"
            return RowDescriptor(meta: meta, metaAccent: metaAccent,
                                  trailing: .sizeColumn(current: sizeText, target: sizeText, sameSize: true),
                                  canOpen: true, canConfigure: true, canRemove: true,
                                  isOverridden: isOverridden)
        }
        let inputBytes = QueueByteFormat.size(of: job)
        guard let estimate = job.estimate, let inputBytes else {
            let current = inputBytes.map(QueueByteFormat.string) ?? "—"
            return RowDescriptor(meta: meta, metaAccent: metaAccent,
                                  trailing: .sizeColumn(current: current, target: "—"),
                                  canOpen: true, canConfigure: true, canRemove: true,
                                  isOverridden: isOverridden)
        }
        let marker = estimate.isFallback ? "~" : "\u{2248}"
        return RowDescriptor(
            meta: meta, metaAccent: metaAccent,
            trailing: .sizeColumn(current: QueueByteFormat.string(inputBytes),
                                  target: "\(marker)\(QueueByteFormat.string(estimate.predictedBytes))"),
            canOpen: true, canConfigure: true, canRemove: true, isOverridden: isOverridden
        )
    }

    /// Locked/moved/unreadable rows (spec §6.6/§7). Password unlock is deferred (D3, non-goal §3):
    /// the locked row gets Skip/Remove only, never an "Enter password…" affordance. "Unreadable"
    /// gets the same Skip/Remove treatment as locked (recorded divergence) — it names a file
    /// that IS present but is not a usable PDF, which "Find it…" (a re-pick for a file that has
    /// MOVED) does not describe; "Moved or renamed" is the one case with an in-app fix, so it
    /// alone gets `.problemWarn` + "Find it…".
    private static func describeProblem(job: ToolJob, model: QueueViewModel,
                                        problem: RowProblem, meta: String) -> RowDescriptor {
        let skip = idleAction("Skip", model: model) { model.setSkipped(true, for: job.id) }
        let remove = idleAction("Remove", model: model) { model.remove(job) }
        if model.skippedRows.contains(job.id) {
            let undo = idleAction("Undo", model: model) { model.setSkipped(false, for: job.id) }
            return RowDescriptor(meta: meta, emphasis: .degraded, trailing: .skipped(onUndo: undo))
        }
        switch problem {
        case .missing:
            let findIt = idleAction("Find it…", model: model) { rebindViaOpenPanel(job, model: model) }
            return RowDescriptor(meta: meta, emphasis: .problemWarn, trailing: .problem(primary: findIt, link: remove))
        case .locked, .unreadable:
            return RowDescriptor(meta: meta, emphasis: .problemDanger, trailing: .problemPair(skip, remove))
        case .compressFailed:
            // Unreachable from add-time inspection — never produced here.
            return RowDescriptor(meta: meta, emphasis: .problemDanger, trailing: .problemPair(skip, remove))
        }
    }

    /// Skip/Remove/Undo/"Find it…" all refuse mid-run (`setSkipped`/`remove`/`rebind`'s own
    /// `!isRunning` guards): the affordance is absent for the run's duration and reappears once
    /// it ends, rather than sitting on screen as a silently-refused no-op button (DESIGN.md §11,
    /// DECISIONS 2026-08-01 "Problem-row affordances hidden mid-run").
    private static func idleAction(_ title: String, model: QueueViewModel,
                                   action: @escaping () -> Void) -> RowDescriptor.RowAction? {
        model.isRunning ? nil : RowDescriptor.RowAction(title: title, action: action)
    }

    /// "Find it…": an NSOpenPanel restricted to PDFs, rebinding the row to whatever the user
    /// picks (spec §7 — refused mid-run inside `rebind` itself).
    private static func rebindViaOpenPanel(_ job: ToolJob, model: QueueViewModel) {
        guard let url = FilePicker.choosePDFs().first else { return }
        QueueByteFormat.forgetSize(of: job.id)
        model.rebind(job.id, to: url)
    }

    // MARK: running

    private static func describeRunning(job: ToolJob, model: QueueViewModel, fraction: Double) -> RowDescriptor {
        let leg = model.legLabel(for: job.id) ?? "Working…"
        let etaText = model.rowETASeconds(for: job.id).map { "\($0)s left" }
        return RowDescriptor(meta: leg, metaAccent: nil, emphasis: .active,
                             trailing: .status(text: etaText, kind: .active(fraction)))
    }

    // MARK: done

    /// `recompressErrors` (`QueueViewModel`) rides beside a `.done` row's own meta rather than
    /// replacing it (R12: an explicit button press — recompress, change-quality re-run, or a
    /// versions-popover switch — never fails silently, and the row's result stays displayed and
    /// openable throughout). `metaAccent` is otherwise unused for a `.done` row, so this is the one
    /// site that needs to know about the dictionary at all.
    private static func describeDone(job: ToolJob, model: QueueViewModel, state: QueueScreenState) -> RowDescriptor {
        var descriptor = describeDoneCore(job: job, model: model, state: state)
        if let message = model.recompressErrors[job.id] {
            descriptor.metaAccent = (text: message, colour: Theme.Colors.danger)
        }
        return descriptor
    }

    private static func describeDoneCore(job: ToolJob, model: QueueViewModel, state: QueueScreenState) -> RowDescriptor {
        guard case .done(let outcome) = job.state else { fatalError("describeDone requires a .done job") }
        let row = model.versions(for: job)
        // Binding carry #1's other edge: a change-quality re-run (`commit()`) never touches
        // `job.state`, so `outcome` can be arbitrarily stale once the STORE has moved on — a row
        // whose first pass cancelled before reading stays `outcome.isDegraded == true` forever,
        // even after a later re-run's OCR leg lands a confirmed-searchable shipped file. A noGain
        // (or verb-off) row gets a store entry too (`ingestCompletedJobs`'s `.noGain`/`nil` arms)
        // — only a `.skipped` compress leg never arms one, per that arm's own note — so this guard
        // does NOT hold because degraded rows lack an entry; it holds because none of the degraded
        // noGain outcomes ever set `searchableByCard[.shipped]` true. Wherever the store DOES hold
        // a confirmed-searchable shipped card, that fact is fresher than any `.cancelled`/
        // `.tooFaint`/`.failed` OCR reading baked into `outcome`, so it wins.
        if outcome.isDegraded && row?.searchableByCard[.shipped] != true {
            return describeDegraded(job: job, model: model, outcome: outcome)
        }
        guard let sizes = model.displayedSizes(for: job) else {
            // No shipped version: a compress-only no-gain row (truly nothing changed), or the
            // noGain+OCR-added sibling (`row` recorded, `shipped` nil — spec §6.5's grey sizes).
            let isSearchable = row?.searchableByCard[.shipped] == true
            let meta = isSearchable ? "Already optimised · made searchable" : "Already optimised"
            // DESIGN.md §9 06 / spec §6.5: a no-op (or OCR-only) finished row shows a grey SIZE
            // PAIR keyed on its actual bytes, no savings claim — the same arrowless same-size
            // treatment the change-quality sheet's nothing-to-change rows use
            // (`QueueRowSizeColumn.sameSize`), not a single figure.
            let sizeText = row.map { QueueByteFormat.string($0.originalBytes) } ?? "—"
            return RowDescriptor(meta: meta, emphasis: .none,
                                 trailing: .sizeColumn(current: sizeText, target: sizeText,
                                                        kind: .unchanged, sameSize: true),
                                 canOpen: true, capsuleTitle: capsuleTitle(row))
        }
        let isSearchable = row?.searchableByCard[.shipped] == true
        let meta: String
        var metaLineLimit = 2
        if sizes.after > sizes.before {
            // Spec §6.3's specified divergence: the design has no "grew" state.
            meta = "Searchable now · grew slightly"
        } else {
            let percent = ScanConsentSheet.percentText(bytes: sizes.after, originalBytes: sizes.before)
            if isSearchable {
                // The STORE's shipped variant, never `outcome.shippedVariant`:
                // a change-quality re-run overwrites the store's card but leaves `outcome` as the
                // FIRST run left it, so a Balanced-MRC row re-run at Maximum quality (a plain gs
                // file) would otherwise still read "Rebuilt".
                let verb = row?.shipped?.variant == .mrc ? "Rebuilt" : "Compressed"
                meta = "\(verb) and searchable · \(percent)"
            } else if state == .working, let duration = model.rowDuration(for: job.id) {
                // The honest-progress rule (spec §6.8) floors here too: a sub-second row rounds
                // to zero, and "finished in 0 seconds" reads as a broken timer rather than a fast one.
                let seconds = Int(duration.rounded())
                let durationText = seconds < 1 ? "under a second" : QueueByteFormat.count(seconds, "second")
                meta = "\(percent) · finished in \(durationText)"
            } else {
                // The STORE's shipped file first: it is the authoritative
                // delivered path, ahead of the reservation ledger or the queue's own `resultURL`.
                let name = row?.shipped?.url.lastPathComponent
                    ?? model.reservedDelivery(for: job.id)?.lastPathComponent
                    ?? job.resultURL?.lastPathComponent ?? job.url.lastPathComponent
                meta = "\(percent) · saved as \(name)"
                metaLineLimit = 1
            }
        }
        return RowDescriptor(
            meta: meta, metaLineLimit: metaLineLimit, emphasis: .none,
            trailing: .sizeColumn(current: QueueByteFormat.string(sizes.before),
                                  target: QueueByteFormat.string(sizes.after),
                                  kind: .finished),
            canOpen: true, capsuleTitle: capsuleTitle(row)
        )
    }

    /// Rescued/tooFaint/cancelled-between-legs/read-failure-after-delivery rows (spec §6.5/§7):
    /// delivered, but with an honest caveat — `.degraded` emphasis (no tint), `StatusIndicator
    /// .warn`. Copy per the plan's recorded divergences where one is pinned; composed, with an
    /// owner note, where none exists.
    private static func describeDegraded(job: ToolJob, model: QueueViewModel, outcome: RowOutcome) -> RowDescriptor {
        let sizes = model.displayedSizes(for: job)
        let meta: String
        if case .skipped = outcome.compress {
            // The compress-failure OCR rescue.
            switch outcome.ocr {
            case .added: meta = "Couldn't be compressed — made searchable instead"
            default: meta = "Couldn't be compressed"   // .alreadySearchable/.tooFaint: rescue leg shipped nothing
            }
        } else if case .noGain = outcome.compress {
            // No compression needed, but OCR leg produced a degraded outcome (spec §6.5, DESIGN.md §11).
            // The spec pins "Already optimised · too faint to read" for `.tooFaint`, the only OCR
            // outcome a noGain row's `.done` state can actually carry: `.added`/`.alreadySearchable`
            // aren't degraded at all (`RowOutcome.isDegraded`), and `.cancelled`/`.failed` can't reach
            // a noGain row here either — its OCR leg always runs with `delivers: true` (a noGain
            // compress leg never sets `state.delivered`), so a cancellation or read failure aborts the
            // whole job to `.failed` (`ocrLeg`'s `guard delivers else { return nil }`) before a `.done`
            // outcome can exist. `default` is defensive only, never a live state.
            switch outcome.ocr {
            case .tooFaint:
                meta = "Already optimised · too faint to read"
            default:
                meta = "Already optimised"
            }
        } else if outcome.ocr == .cancelled {
            meta = "Compressed · not searchable — cancelled before reading"
        } else if outcome.ocr == .tooFaint {
            // Distinguish: compress-carrying rows say "compressed", OCR-only rows (compress nil)
            // are honest about having never been compressed (spec §6.5).
            if outcome.compress != nil {
                meta = "Too faint to read — compressed, but not searchable"
            } else {
                meta = "Too faint to read — not searchable"
            }
        } else if case .failed(let reason) = outcome.ocr {
            // No handoff/spec string for a read that fails AFTER a successful compress delivery
            // (recorded divergence): names the compress fact plus the OCR failure reason.
            meta = "Compressed, but not searchable — \(reason)"
        } else {
            meta = "Compressed, but not searchable"
        }
        // `displayedSizes` is nil for the whole rescue family (compress `.skipped` never gets a
        // `VersionStore` row) — never stale to read `outcome.finalBytes` directly
        // there, because a row with no store entry can never re-arm and so never disagrees with
        // this figure later (the one documented exception to the model-vs-outcome staleness rule above).
        let sizeText = sizes.map { QueueByteFormat.string($0.after) } ?? QueueByteFormat.string(outcome.finalBytes)
        return RowDescriptor(meta: meta, emphasis: .degraded,
                             trailing: .status(text: sizeText, kind: .warn),
                             canOpen: true, capsuleTitle: capsuleTitle(model.versions(for: job)))
    }

    /// The versions capsule renders only when a parked version exists (component doc comment).
    private static func capsuleTitle(_ row: RowVersions?) -> String? {
        guard let row, row.runnerUp != nil || row.previous != nil else { return nil }
        return row.capsuleTitle
    }

    // MARK: failed (run-time terminal failure)

    /// A row whose job ended `.failed` — `CompressLegFailure`/`OpenGuard`'s run-time catch/
    /// encrypted/corrupt. `OpenGuard`'s run-time inspection is the "second net" (spec §6.6): a
    /// file that moved, locked, or became unreadable between add and run raises the exact same
    /// condition inspection would have caught, so it renders through `describeProblem` — same
    /// copy, same tint, same affordances (including "Find it…" on a moved row) as the add-time
    /// path, never the raw engine string. A genuine run-time-only failure (Ghostscript,
    /// validation) has no add-time equivalent: the Global Constraints pin Skip/Remove for exactly
    /// that family ("Couldn't be compressed" + Skip/Remove), and its message stays as-is.
    private static func describeFailed(job: ToolJob, model: QueueViewModel, message: String) -> RowDescriptor {
        if let problem = RowProblem.fromRunTimeFailure(message) {
            // `fromRunTimeFailure` only ever produces .locked/.missing/.unreadable, so
            // `problemCopy` is never nil here — `message` is a defensive fallback only, never live.
            return describeProblem(job: job, model: model, problem: problem, meta: problem.problemCopy ?? message)
        }
        if model.skippedRows.contains(job.id) {
            let undo = idleAction("Undo", model: model) { model.setSkipped(false, for: job.id) }
            return RowDescriptor(meta: message, emphasis: .degraded, trailing: .skipped(onUndo: undo))
        }
        let skip = idleAction("Skip", model: model) { model.setSkipped(true, for: job.id) }
        let remove = idleAction("Remove", model: model) { model.remove(job) }
        return RowDescriptor(meta: message, emphasis: .problemDanger, trailing: .problemPair(skip, remove))
    }
}

#Preview("Rows – mixed") {
    QueueRowsView(model: QueueViewModel(), state: .ready)
        .frame(width: 900, height: 400)
        .background(Theme.Colors.surface)
}
