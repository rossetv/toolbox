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
    /// "Locate…" points a row at another file; a failed read is not remembered.
    @MainActor private static var stamps: [ToolJob.ID: (url: URL, stamp: FileStamp)] = [:]

    /// For a file that changed, or a row pointed at another one that may sit at the same path.
    @MainActor static func forgetSize(of id: ToolJob.ID) {
        stamps[id] = nil
    }

    @MainActor static func size(of job: ToolJob) -> Int? {
        stamp(of: job)?.size
    }

    @MainActor static func stamp(of job: ToolJob) -> FileStamp? {
        if let known = stamps[job.id], known.url == job.url { return known.stamp }
        guard let stamp = FileStamp(job.url) else { return nil }
        stamps[job.id] = (job.url, stamp)
        return stamp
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
    /// How many files a change of quality leaves alone, folded into one line while it works.
    case rest(Int)

    enum ID: Hashable {
        case heading(SettledList.Kind)
        case row(ToolJob.ID)
        case rest
    }

    var id: ID {
        switch self {
        case .heading(let group): return .heading(group.kind)
        case .row(let job): return .row(job.id)
        case .rest: return .rest
        }
    }

    /// `groups` is nil while a run works. The files then keep `order`, the one they had when it
    /// started, so nothing changes places until the results are in; files added since follow.
    /// `changing` are the files of a change of quality at work: only they are listed.
    static func list(jobs: [ToolJob], groups: [SettledList.Group]?, order: [ToolJob.ID] = [],
                     changing: Set<ToolJob.ID>? = nil) -> [QueueListItem] {
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        guard let groups else {
            let known = Set(order)
            let all = order.compactMap { byID[$0] } + jobs.filter { !known.contains($0.id) }
            guard let changing else { return all.map(QueueListItem.row) }
            let shown = all.filter { changing.contains($0.id) }
            return shown.map(QueueListItem.row) + (shown.count < all.count ? [.rest(all.count - shown.count)] : [])
        }
        return groups.flatMap { group in
            (group.title == nil ? [] : [.heading(group)]) + group.ids.compactMap { byID[$0].map(QueueListItem.row) }
        }
    }

    static func restLine(_ count: Int) -> String {
        count == 1 ? "1 other file stays as it is" : "\(count) other files stay as they are"
    }

    /// The space between two lines.
    static let spacing: CGFloat = 2

    /// The first line below the top edge, of those drawn, by the height of their tops.
    static func next(_ tops: [ID: CGFloat]) -> ID? {
        tops.filter { $0.value > -0.25 }.min { $0.value < $1.value }?.key
    }

    /// The group under the top edge: that of the line before `next`. Told by the order and not by
    /// that line itself, which a lazy list drops as it leaves.
    static func group(in items: [QueueListItem], before next: ID?) -> SettledList.Group? {
        var current: SettledList.Group?
        for item in items {
            if item.id == next { return current }
            if case .heading(let group) = item { current = group }
        }
        return nil
    }

    /// Whether lines changed places, rather than some files only coming or going. A group's name
    /// coming or going moves every line after it.
    static func reorders(_ old: [ID], _ new: [ID]) -> Bool {
        func isHeading(_ id: ID) -> Bool { if case .heading = id { true } else { false } }
        let before = Set(old), after = Set(new)
        return old.filter(isHeading) != new.filter(isHeading)
            || old.filter(after.contains) != new.filter(before.contains)
    }

    /// Files that need a look when a run ends, and new files, are at the top: go there to show
    /// them. Nil stands for a run at work.
    static func returnsToTop(from old: SettledList.Kind?, to new: SettledList.Kind?) -> Bool {
        old != new && (old == nil ? new == .needsLook : new == .ready)
    }

    /// Whether the new list takes the old one's place in a fade instead of its rows travelling:
    /// with Reduce Motion when rows change places during a run or at rest, and otherwise only when
    /// it is shown from the top and the old one was not.
    static func fades(from old: Shown, to new: Shown, isAtTop: Bool, reduceMotion: Bool) -> Bool {
        guard !new.ids.isEmpty, !changesAtOnce(from: old, to: new, reduceMotion: reduceMotion) else { return false }
        if reduceMotion, reorders(old.ids, new.ids) { return true }
        return !isAtTop && returnsToTop(from: old.top, to: new.top)
    }

    /// The empty line above the first one.
    static func lead(hasHeadings: Bool) -> CGFloat {
        (hasHeadings ? GroupHeading.space : Theme.Spacing.medium) - spacing
    }

    /// Whether the list is at its top: some of its empty first line is in view. Not at exactly 0,
    /// since the scroll place creeps by a few points on its own while the header above changes
    /// height.
    static func isAtTop(contentMinY: CGFloat) -> Bool {
        contentMinY > -lead(hasHeadings: true)
    }

    /// Whether group names come or go, or a run starts or ends. A list at its top is then scrolled
    /// back to it, or it would keep its first row in place and leave that row under the pinned
    /// name. At every start and end, so that what the header adds to the scroll place never sums up.
    static func staysAtTop(from old: Shown, to new: Shown, isAtTop: Bool) -> Bool {
        func headings(_ ids: [ID]) -> [ID] { ids.filter { if case .heading = $0 { true } else { false } } }
        return isAtTop && (headings(old.ids) != headings(new.ids) || (old.top == nil) != (new.top == nil))
    }

    /// Whether the list changes at once, with no travel and no fade: with Reduce Motion as a run
    /// starts or ends, or the old rows and the new would show through each other.
    static func changesAtOnce(from old: Shown, to new: Shown, reduceMotion: Bool) -> Bool {
        reduceMotion && !new.ids.isEmpty && (old.top == nil) != (new.top == nil)
    }

    /// Whether a scrolled list takes its new lines at once, held where it is, as a run starts or
    /// ends: names coming or going above would throw the rows in view about.
    static func holds(from old: Shown, to new: Shown, isAtTop: Bool) -> Bool {
        !isAtTop && (old.top == nil) != (new.top == nil) && reorders(old.ids, new.ids)
    }

    /// A row in view when the list changed.
    struct Place: Equatable {
        let id: ID
        let minY: CGFloat
        let height: CGFloat
        /// The list's height then.
        let listHeight: CGFloat

        /// Where to scroll the row to, as a share of the list's height, so that it stays where it is
        /// in the window. The list's lower edge never moves, so a taller list starts higher up.
        func anchor(in newHeight: CGFloat) -> CGFloat {
            guard newHeight > height else { return 0 }
            return min(1, max(0, (minY + newHeight - listHeight) / (newHeight - height)))
        }
    }

    /// What the list showed: its lines, and its first group, nil for a run at work.
    struct Shown: Equatable {
        let ids: [ID]
        let top: SettledList.Kind?
    }
}

/// Where the list is scrolled to. On its own, so scrolling redraws only the pinned name and not the
/// rows.
@Observable
private final class TopEdge {
    /// The first line below the edge.
    private(set) var next: QueueListItem.ID?
    @ObservationIgnored var isAtTop = true
    @ObservationIgnored var listHeight: CGFloat = 0
    /// The lines drawn.
    @ObservationIgnored private(set) var frames: [QueueListItem.ID: CGRect] = [:]

    func move(_ id: QueueListItem.ID, to frame: CGRect?) {
        frames[id] = frame
        // With none below the edge, the last one known still tells the group.
        if let found = QueueListItem.next(frames.mapValues(\.minY)), found != next { next = found }
    }

    /// The first whole row in view that is also in `ids`.
    func place(in ids: [QueueListItem.ID]) -> QueueListItem.Place? {
        let kept = Set(ids)
        let rows = frames.filter { id, frame in
            if case .row = id { frame.minY >= 0 && kept.contains(id) } else { false }
        }
        return rows.min { $0.value.minY < $1.value.minY }.map {
            .init(id: $0.key, minY: $0.value.minY, height: $0.value.height, listHeight: listHeight)
        }
    }
}

/// What the list showed last. Kept up while the list is drawn, not after it, so a fade starts in
/// the same frame as the change it covers.
@MainActor
private final class ListHistory {
    /// The files' order when no run was at work.
    private(set) var order: [ToolJob.ID] = []
    private(set) var turn = 0
    /// Of the list of this turn. The one fading out keeps its own.
    private(set) var edge = TopEdge()
    /// Counts the changes that hold the list where it is.
    private(set) var holds = 0
    /// Whether the last change of lines was one of them.
    private(set) var isHeld = false
    /// The row to keep in place, in a new list or a held one; nil for the top.
    private(set) var place: QueueListItem.Place?
    /// Counts the changes after which the list is scrolled to its top.
    private(set) var tops = 0
    private var shown: QueueListItem.Shown?

    func items(jobs: [ToolJob], groups: [SettledList.Group]?,
               changing: Set<ToolJob.ID>?) -> [QueueListItem] {
        if let groups { order = groups.flatMap(\.ids) }
        return QueueListItem.list(jobs: jobs, groups: groups, order: order, changing: changing)
    }

    func show(_ new: QueueListItem.Shown, reduceMotion: Bool) {
        defer { shown = new }
        guard let old = shown, old != new else { return }
        isHeld = false
        if QueueListItem.changesAtOnce(from: old, to: new, reduceMotion: reduceMotion) {
            isHeld = true
            if edge.isAtTop || QueueListItem.returnsToTop(from: old.top, to: new.top) {
                tops += 1
            } else {
                place = edge.place(in: new.ids)
                holds += 1
            }
        } else if QueueListItem.fades(from: old, to: new, isAtTop: edge.isAtTop, reduceMotion: reduceMotion) {
            let startsAtTop = edge.isAtTop || QueueListItem.returnsToTop(from: old.top, to: new.top)
            place = startsAtTop ? nil : edge.place(in: new.ids)
            edge = TopEdge()
            turn += 1
        } else if QueueListItem.holds(from: old, to: new, isAtTop: edge.isAtTop) {
            place = edge.place(in: new.ids)
            isHeld = true
            holds += 1
        } else if QueueListItem.staysAtTop(from: old, to: new, isAtTop: edge.isAtTop) {
            tops += 1
        }
    }
}

private struct GroupHeading: View {
    static let space: CGFloat = 14

    let group: SettledList.Group
    let isWide: Bool
    /// The space above the name.
    var space = Self.space
    let onSkipAll: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            SectionLabel(group.title ?? "")
                .accessibilityLabel(group.title ?? "")
                .accessibilityAddTraits(.isHeader)
            if !isWide { Spacer(minLength: 0) }
            if group.offersSkipAll {
                LinkButton(title: "Skip All", action: onSkipAll)
            }
            if isWide { Spacer(minLength: 0) }
        }
        .padding(.horizontal, 12)
        .padding(.top, space)
        .padding(.bottom, 8)
    }
}

/// The current group's name, held at the top edge while its rows scroll by. The name in the list
/// is the one VoiceOver and the keyboard reach.
private struct PinnedHeading: View {
    let items: [QueueListItem]
    let edge: TopEdge
    let isWide: Bool
    let onSkipAll: () -> Void

    var body: some View {
        if let group = QueueListItem.group(in: items, before: edge.next) {
            GroupHeading(group: group, isWide: isWide, onSkipAll: onSkipAll)
                .focusable(false)
                .padding(.horizontal, Theme.Spacing.large)
                .background(Theme.Colors.surface)
                // One element first: hiding the group alone left the labelled name inside it.
                .accessibilityElement(children: .ignore)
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
    /// Opens a finished file's versions side by side, from its versions button and its question.
    /// Without it a row neither offers the button nor asks.
    var onCompare: ((ToolJob.ID) -> Void)? = nil
    /// Told as the list leaves or reaches its top.
    var onAtTop: (Bool) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var perFileJobID: ToolJob.ID?
    /// The file each row was last asked for and that was not there.
    @State private var missing: [ToolJob.ID: URL] = [:]
    @State private var history = ListHistory()
    /// The row whose password field has the keyboard.
    @FocusState private var passwordFocus: ToolJob.ID?

    var body: some View {
        let groups = state == .working ? nil : model.settled.groups
        let changing = state == .working && model.isChangingQuality
            ? model.qualityRun.map { Set($0.before.keys) } : nil
        let items = history.items(jobs: model.jobs, groups: groups, changing: changing)
        let _ = history.show(.init(ids: items.map(\.id), top: groups?.first?.kind), reduceMotion: reduceMotion)
        let turn = history.turn, edge = history.edge
        let risen = Set(groups?.first { $0.kind == .needsLook }?.ids ?? [])
        let stillMissing = Self.stillMissing(missing, jobs: model.jobs, switching: model.switchesInFlight)
        GeometryReader { area in
            CrossFade(turn: turn) {
                list(items, risen: risen, edge: edge, height: area.size.height,
                     isWide: area.size.width - 2 * Theme.Spacing.large >= 1100)
                    .frame(width: area.size.width, height: area.size.height)
            }
            // The header above may change height in the same frame. A list fading out keeps its
            // size, so held at the bottom it stays where it was.
            .frame(width: area.size.width, height: area.size.height, alignment: .bottom)
        }
        .onChange(of: stillMissing) { _, new in missing = new }
    }

    private func list(_ items: [QueueListItem], risen: Set<ToolJob.ID>, edge: TopEdge,
                      height: CGFloat, isWide: Bool) -> some View {
        let ids = items.map(\.id)
        let place = history.place
        let hasHeadings = if case .heading = items.first { true } else { false }
        return ScrollViewReader { scroller in
            ScrollView {
                // Lazy, so a long queue builds and animates only the rows on screen. One flat
                // `ForEach`: a row changing `Section` would be removed and built again.
                LazyVStack(spacing: QueueListItem.spacing) {
                    // A lazy stack keeps its first line in view where it is when others come above
                    // it. This one is always first, so a list at its top stays there.
                    Color.clear.frame(height: QueueListItem.lead(hasHeadings: hasHeadings))
                    ForEach(items) { item in
                        let isFirst = item.id == ids.first
                        line(item, isFirst: isFirst, isWide: isWide)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .scrollView) } action: {
                                // The first name's space is the empty line: with it, the name
                                // starts where the pinned one does.
                                edge.move(item.id, to: isFirst && hasHeadings
                                    ? $0.offsetBy(dx: 0, dy: -GroupHeading.space) : $0)
                            }
                            .onDisappear { edge.move(item.id, to: nil) }
                            .zIndex(Self.depth(of: item, risen: risen))
                    }
                    if state == .ready || (state != .working && model.jobs.count <= 5) {
                        // The not-a-PDF line lies over it.
                        dropHint
                            .opacity(model.notPDFNotice == nil ? 1 : 0)
                            .animation(.linear(duration: 0.2), value: model.notPDFNotice == nil)
                            .accessibilityHidden(model.notPDFNotice != nil)
                            .transition(.swapping(reduceMotion: reduceMotion))
                    }
                }
                .padding(.horizontal, Theme.Spacing.large)
                .padding(.bottom, Theme.Spacing.medium)
                .id(Self.topID)
                .onGeometryChange(for: Bool.self) {
                    QueueListItem.isAtTop(contentMinY: $0.frame(in: .scrollView).minY)
                } action: {
                    edge.isAtTop = $0
                    onAtTop($0)
                }
            }
            .overlay(alignment: .top) {
                PinnedHeading(items: items, edge: edge, isWide: isWide, onSkipAll: model.skipAllBlocked)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { edge.listHeight = $0 }
            .onAppear { keep(place, in: height, with: scroller) }
            .onChange(of: history.holds) { keep(place, in: height, with: scroller) }
            .onChange(of: history.tops) { scroller.scrollTo(Self.topID, anchor: .top) }
        }
        // On the scroll view, not its content: the clamp after a removal at the bottom of a
        // long list must move with the rows.
        // Keyed on the identities and their order rather than on `model.jobs` itself: the queue
        // mutates from a dozen places across the view model (add, remove, skip, clearList,
        // the run's own state writes), and animating in the view layer keeps every one of them
        // from having to remember a `withAnimation`. Progress writes don't change the id
        // list, so a running batch doesn't re-trigger this.
        // Under Reduce Motion the other rows jump, and only once a removed row has faded.
        .animation(history.isHeld ? nil
                                : reduceMotion ? .linear(duration: 0.001).delay(Theme.Motion.hover)
                                : Theme.Motion.standard,
                   value: ids)
        // A refusal makes its row taller.
        .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion), value: model.passwordRefusals)
    }

    /// The whole content, so that scrolling to it shows the space above the first row too.
    private static let topID = "top"

    private func keep(_ place: QueueListItem.Place?, in height: CGFloat, with scroller: ScrollViewProxy) {
        guard let place else { return }
        scroller.scrollTo(place.id, anchor: UnitPoint(x: 0.5, y: place.anchor(in: height)))
    }

    /// Lines cross while they travel. Rows pass over the groups' names, and the rows that rise over
    /// the other rows; of two names, the lower group's covers the one it takes the place of.
    private static func depth(of item: QueueListItem, risen: Set<ToolJob.ID>) -> Double {
        switch item {
        case .rest: return 0
        case .row(let job): return risen.contains(job.id) ? 2 : 1
        case .heading(let group):
            switch group.kind {
            case .needsLook: return 0.1
            case .ready: return 0.2
            case .finished: return 0.3
            case .notRedone: return 0.35
            case .notStarted: return 0.4
            case .skipped: return 0.5
            }
        }
    }

    /// Each line is opaque, so two that cross are never read through each other. At rest the
    /// backing is the window's own colour.
    @ViewBuilder
    private func line(_ item: QueueListItem, isFirst: Bool, isWide: Bool) -> some View {
        switch item {
        case .heading(let group):
            GroupHeading(group: group, isWide: isWide, space: isFirst ? 0 : GroupHeading.space + 8,
                         onSkipAll: model.skipAllBlocked)
                .background(Theme.Colors.surface)
                .transition(.opacity)
        case .row(let job):
            row(for: job, isWide: isWide)
                .background(Theme.Colors.surface)
                // The handoff lands dropped rows rising into place; a removed row puffs
                // out (see `RowPoof`) rather than the list snapping shut under the pointer.
                .transition(.asymmetric(
                    insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 26)),
                    removal: rowRemoval
                ))
        case .rest(let count):
            Text(QueueListItem.restLine(count)).themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.large)
                .background(Theme.Colors.surface)
                .transition(.opacity)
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
                .accessibilityHidden(true)
            Text("Drop more PDFs anywhere in this window").themeFont(.meta)
        }
        .foregroundStyle(Theme.Colors.textTertiary)
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.large)
    }

    // MARK: row composition

    @ViewBuilder
    private func row(for job: ToolJob, isWide: Bool) -> some View {
        let isGone = missing[job.id].map { $0 == Self.urlToOpen(for: job, model: model) } ?? false
        let described = Self.describe(job: job, model: model, state: state, onChoose: onCompare)
        let descriptor = isGone ? Self.gone(described, hasResult: model.deliveredURL(for: job) != nil) : described
        let open: (() -> Void)? = descriptor.canOpen
            ? { use(job) { NSWorkspace.shared.open($0) } } : nil
        let settings: (() -> Void)? = descriptor.canConfigure ? { perFileJobID = job.id } : nil
        let versions: (() -> Void)? = descriptor.capsuleTitle != nil && descriptor.versionsOffReason == nil
            ? onCompare.map { compare in { compare(job.id) } } : nil
        let remove: (() -> Void)? = descriptor.canRemove ? { model.remove(job) } : nil
        let hasResult = if case .done = job.state { true } else { false }
        let delivered = model.deliveredURL(for: job)
        let reveal: (() -> Void)? = descriptor.canOpen && delivered != nil
            ? { use(job) { NSWorkspace.shared.activateFileViewerSelecting([$0]) } } : nil
        QueueRow(
            name: job.url.lastPathComponent,
            meta: descriptor.meta,
            metaAccent: descriptor.metaAccent,
            fileURL: job.url,
            fileStamp: QueueByteFormat.stamp(of: job),
            filePassword: model.password(for: job.id),
            password: descriptor.password.map { asked in
                RowPassword(id: job.id, isChecking: asked.isChecking, refusal: asked.refusal,
                            focus: $passwordFocus, typing: { model.passwordTyped(for: job.id) },
                            submit: { unlock(job, with: $0) })
            },
            emphasis: descriptor.emphasis,
            metaLineLimit: descriptor.metaLineLimit,
            speech: Self.speech(for: descriptor, hasResult: hasResult, open: open, reveal: reveal,
                                settings: settings, versions: versions, remove: remove,
                                enterPassword: { passwordFocus = job.id }),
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
            controls: descriptor.controls,
            menu: Self.menu(for: descriptor, savedAs: delivered?.lastPathComponent, open: open,
                            reveal: reveal, settings: settings, versions: versions, remove: remove),
            actions: actions(for: descriptor),
            isWide: isWide,
            onRemove: remove,
            onReveal: reveal,
            versionsCapsuleTitle: descriptor.capsuleTitle,
            onVersionsCapsule: versions,
            versionsOffReason: descriptor.versionsOffReason
        ) {
            AnyView(trailing(for: descriptor)
                .id(descriptor.trailing.shape)
                // At once: the ×, the buttons and the name move into the old one's place.
                .transition(.identity))
        }
    }

    /// Without the rows whose file is being written again.
    static func stillMissing(_ missing: [ToolJob.ID: URL], jobs: [ToolJob],
                             switching: Set<ToolJob.ID>) -> [ToolJob.ID: URL] {
        guard !missing.isEmpty else { return missing }
        let running = Set(jobs.filter { if case .running = $0.state { true } else { false } }.map(\.id))
        return missing.filter { !running.contains($0.key) && !switching.contains($0.key) }
    }

    private func unlock(_ job: ToolJob, with typed: String) {
        Task {
            let opened = await model.unlock(job.id, with: typed)
            if let words = Self.unlockAnnouncement(name: job.url.lastPathComponent, opened: opened.count,
                                                   refusal: model.passwordRefusals[job.id]) {
                AccessibilityNotification.Announcement(words).post()
            }
        }
    }

    /// What VoiceOver is told once a password has been tried; nil when there is nothing to say.
    static func unlockAnnouncement(name: String, opened: Int, refusal: String?) -> String? {
        switch opened {
        case 0: return refusal
        case 1: return "\(name) unlocked"
        default: return "\(opened) files unlocked"
        }
    }

    /// Hands the row's file to `action`, or has the row say that the file is not there.
    private func use(_ job: ToolJob, _ action: (URL) -> Void) {
        let url = Self.urlToOpen(for: job, model: model)
        if FileManager.default.fileExists(atPath: url.path) {
            missing[job.id] = nil
            action(url)
        } else {
            missing[job.id] = url
            AccessibilityNotification.Announcement(
                Self.goneMessage(hasResult: model.deliveredURL(for: job) != nil)).post()
        }
    }

    /// A size, or the time left, beside the status mark. The time is a plain figure; a size has the
    /// weight of the row's name.
    private func status(_ text: String?, _ kind: StatusIndicator.Kind) -> some View {
        let isTime = if case .active = kind { true } else { false }
        let isStrong = kind == .finished || kind == .warn
        return HStack(spacing: 9) {
            if let text {
                Text(text).themeFont(isTime ? .body13 : .rowName)
                    .foregroundStyle(isStrong ? Theme.Colors.text : Theme.Colors.textTertiary)
                    .lineLimit(1).fixedSize()
            }
            StatusIndicator(kind: kind)
        }
    }

    /// The figures and mark at the row's end. Hidden from VoiceOver: the row's value says them.
    @ViewBuilder
    private func trailing(for descriptor: RowDescriptor) -> some View {
        Group {
            switch descriptor.trailing {
            case .sizeColumn(let current, let target, let kind, let sameSize):
                HStack(spacing: 9) {
                    QueueRowSizeColumn(current: current, target: target, sameSize: sameSize)
                    if let kind { StatusIndicator(kind: kind) }
                }
            case .status(let text, let kind):
                status(text, kind)
            case .working(let fraction, let secondsLeft):
                status(secondsLeft.map { "\(DurationText.short($0)) left" }, .active(fraction))
            case .problem:
                StatusIndicator(kind: .problem)
            case .question(_, let current, let target):
                HStack(spacing: 9) {
                    QueueRowSizeColumn(current: current, target: target, sameSize: false)
                    StatusIndicator(kind: .warn)
                }
            case .locked:
                Image(systemName: "lock.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.Colors.textTertiary)
                    .frame(width: 18, height: 18)
            case .skipped:
                Color.clear.frame(width: 18, height: 18)
            }
        }
        .accessibilityHidden(true)
    }

    private func actions(for descriptor: RowDescriptor) -> AnyView? {
        let (button, link) = descriptor.actions
        guard button != nil || link != nil else { return nil }
        return AnyView(HStack(spacing: 14) {
            if let button { SecondaryButton(title: button.title, action: button.action).help(button.help ?? "") }
            if let link { LinkButton(title: link.title, action: link.action) }
        }
        .id(descriptor.trailing.shape)
        .transition(.identity))
    }

    // MARK: pure, testable derivation

    /// One row's presentation, entirely determined by the model — the piece `QueueViewStateTests`
    /// exercises directly (a SwiftUI body cannot be unit-tested; this can).
    struct RowDescriptor: Equatable {
        enum Trailing: Equatable {
            case sizeColumn(current: String, target: String, kind: StatusIndicator.Kind? = nil, sameSize: Bool = false)
            case status(text: String?, kind: StatusIndicator.Kind)
            case working(Double, secondsLeft: Int?)
            /// `button` puts the problem right; `link` leaves the file out.
            case problem(button: RowAction?, link: RowAction?)
            /// Waiting for its file's password: nothing has failed yet.
            case locked(link: RowAction?)
            case question(RowAction, current: String, target: String)
            case skipped(onUndo: RowAction?)

            /// Which controls the slot holds: a change of these replaces the slot, while a change
            /// of figures alone updates it in place.
            var shape: Int {
                switch self {
                case .sizeColumn(_, _, let kind, _): return kind == nil ? 0 : 1
                case .status, .working: return 2
                case .problem: return 3
                case .question: return 4
                case .skipped: return 5
                case .locked: return 6
                }
            }

            var actions: (button: RowAction?, link: RowAction?) {
                switch self {
                case .problem(let button, let link): return (button, link)
                case .question(let compare, _, _): return (compare, nil)
                case .skipped(let link), .locked(let link): return (nil, link)
                case .sizeColumn, .status, .working: return (nil, nil)
                }
            }

            static func == (lhs: Trailing, rhs: Trailing) -> Bool {
                switch (lhs, rhs) {
                case (.sizeColumn(let a, let b, let d, let i), .sizeColumn(let e, let f, let h, let j)):
                    return a == e && b == f && d == h && i == j
                case (.status(let a, let b), .status(let c, let d)):
                    return a == c && b == d
                case (.working(let a, let b), .working(let c, let d)):
                    return a == c && b == d
                case (.question(let a, let b, let c), .question(let d, let e, let f)):
                    return a.title == d.title && b == e && c == f
                case (.problem, .problem), (.skipped, .skipped), (.locked, .locked):
                    return lhs.actions.button?.title == rhs.actions.button?.title
                        && lhs.actions.link?.title == rhs.actions.link?.title
                default:
                    return false
                }
            }
        }

        /// A named action — equality compares titles only (closures aren't `Equatable`), which is
        /// all a descriptor-shape test needs.
        struct RowAction {
            let title: String
            /// What pressing it does beyond what the title says.
            var help: String? = nil
            let action: () -> Void
        }

        var meta: String
        var metaLineLimit: Int? = 2
        /// The colour is the register: `.link` for a remark such as "Its own settings"; any other
        /// is a note about what happened (red for a failure), which gets lines of its own and stays
        /// while a version is being chosen. Nil when the row has no such text.
        var metaAccent: (text: String, colour: Color)? = nil
        var emphasis: QueueRow<AnyView>.Emphasis = .none
        var trailing: Trailing
        /// Another try at what failed on a finished file: its change of quality, or its text.
        var retry: RowAction? = nil
        var canOpen = false
        var canConfigure = false
        var canRemove = false
        var controls = QueueRow<AnyView>.Controls.waiting
        /// This row carries per-file settings — the gear goes accent and stops hiding until hover
        /// (spec §7, DESIGN.md §9 04c), so the queue shows which rows have left the batch without
        /// the user sweeping the pointer down the list.
        var isOverridden = false
        var capsuleTitle: String? = nil
        /// Why the versions cannot be changed just now; nil when they can.
        var versionsOffReason: String? = nil
        /// Said in place of "Ready", for a row that has no status mark.
        var spokenState = "Ready"
        /// Set while the row asks for its file's password.
        var password: PasswordPrompt? = nil

        /// The row's own buttons, which stay on screen.
        var actions: (button: RowAction?, link: RowAction?) {
            (trailing.actions.button ?? retry, trailing.actions.link)
        }

        static func == (lhs: RowDescriptor, rhs: RowDescriptor) -> Bool {
            lhs.meta == rhs.meta
                && lhs.metaLineLimit == rhs.metaLineLimit
                && lhs.metaAccent?.text == rhs.metaAccent?.text
                && lhs.metaAccent?.colour == rhs.metaAccent?.colour
                && lhs.emphasis == rhs.emphasis
                && lhs.trailing == rhs.trailing && lhs.retry?.title == rhs.retry?.title
                && lhs.canOpen == rhs.canOpen
                && lhs.canConfigure == rhs.canConfigure && lhs.canRemove == rhs.canRemove
                && lhs.controls == rhs.controls
                && lhs.isOverridden == rhs.isOverridden
                && lhs.capsuleTitle == rhs.capsuleTitle
                && lhs.versionsOffReason == rhs.versionsOffReason
                && lhs.spokenState == rhs.spokenState
                && lhs.password == rhs.password
        }

        struct PasswordPrompt: Equatable {
            var isChecking = false
            var refusal: String? = nil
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
    /// A finished scan with a question asks it only when `onChoose` can answer it.
    static func describe(job: ToolJob, model: QueueViewModel, state: QueueScreenState,
                         onChoose: ((ToolJob.ID) -> Void)? = nil) -> RowDescriptor {
        let standing = model.standing(of: job)
        if standing == .skipped { return describeSkipped(job: job, model: model) }
        let asks = standing == .question
            || standing == .notRedone && model.isScanUnanswered(job.id)
        switch job.state {
        case .queued, .analysing:
            return describeQueued(job: job, model: model, state: state)
        case .running(let fraction):
            return describeRunning(job: job, model: model, state: state, fraction: fraction)
        case .done:
            let compare = asks && state != .working ? onChoose.map { choose in { choose(job.id) } } : nil
            return describeDone(job: job, model: model, state: state, compare: compare)
        case .failed(let message):
            return describeFailed(job: job, model: model, message: message)
        }
    }

    /// Pressing a row only ever opens a result. Everything that changes the queue is a named
    /// action, offered when its control applies.
    static func speech(for descriptor: RowDescriptor, hasResult: Bool,
                       open: (() -> Void)? = nil, reveal: (() -> Void)? = nil,
                       settings: (() -> Void)? = nil,
                       versions: (() -> Void)? = nil, remove: (() -> Void)? = nil,
                       enterPassword: (() -> Void)? = nil) -> RowSpeech {
        var speech = RowSpeech(value: spokenValue(descriptor))
        func offer(_ title: String, _ run: (() -> Void)?) {
            if let run { speech.actions.append(RowSpeech.Action(title: title, run: run)) }
        }
        func offer(_ action: RowDescriptor.RowAction?) {
            if let action { offer(action.title, action.action) }
        }
        if hasResult { speech.open = open } else { offer("Open", open) }
        if descriptor.password != nil { offer("Enter password", enterPassword) }
        offer("Show in Finder", reveal)
        offer("Settings", settings)
        offer("Versions", versions)
        offer(descriptor.actions.button)
        offer(descriptor.actions.link)
        offer("Remove", remove)
        if let versions = descriptor.capsuleTitle { speech.value += ", \(versions)" }
        if let refusal = descriptor.password?.refusal { speech.value += ", \(refusal)" }
        return speech
    }

    /// What a right-click, Space and the row's … button offer.
    static func menu(for descriptor: RowDescriptor, savedAs: String? = nil,
                     open: (() -> Void)? = nil, reveal: (() -> Void)? = nil,
                     settings: (() -> Void)? = nil, versions: (() -> Void)? = nil,
                     remove: (() -> Void)? = nil) -> [PopUpMenu.Item] {
        func item(_ title: String, detail: String? = nil, _ run: (() -> Void)?) -> PopUpMenu.Item? {
            run.map { .action(title: title, detail: detail, run: $0) }
        }
        let (button, link) = descriptor.actions
        let sections: [[PopUpMenu.Item]] = [
            [savedAs.map { .heading("Saved as \($0)") }].compactMap { $0 },
            [item("Open", open), item("Show in Finder", reveal)].compactMap { $0 },
            [button, link].compactMap { $0.map { .action(title: $0.title, detail: $0.help, run: $0.action) } },
            [item("Settings…", settings), item("Versions…", versions)].compactMap { $0 },
            [item("Remove from List", detail: "Files on your Mac stay where they are.", remove)].compactMap { $0 },
        ].filter { !$0.isEmpty }
        return Array(sections.joined(separator: [.divider]))
    }

    private static func spokenValue(_ descriptor: RowDescriptor) -> String {
        var parts: [String] = []
        switch descriptor.trailing {
        case .sizeColumn(let current, let target, let kind, let sameSize):
            parts += spokenSizes(current: current, target: target, sameSize: sameSize)
            // Only a row in a run is waiting; a kindless one has not been started.
            parts.append(kind.map(StatusIndicator.spokenStatus) ?? descriptor.spokenState)
        case .status(let text, let kind):
            if let text, !text.isEmpty { parts.append(spokenSize(text)) }
            parts.append(StatusIndicator.spokenStatus(kind))
        case .working(let fraction, let secondsLeft):
            parts.append(StatusIndicator.spokenStatus(.active(fraction)))
            if let secondsLeft { parts.append("\(DurationText.spoken(secondsLeft)) left") }
        case .problem:
            parts.append(StatusIndicator.spokenStatus(.problem))
        case .question(_, let current, let target):
            parts += spokenSizes(current: current, target: target, sameSize: false)
            parts.append("Needs a choice")
        case .locked:
            parts.append("Waiting for a password")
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

    /// The figure on screen with its unit in words: "≈2.2 MB" is "about 2.2 megabytes", "≤2.2 MB"
    /// "at most 2.2 megabytes".
    static func spokenSize(_ text: String) -> String {
        var spoken = text
        var prefix = ""
        for (sign, words) in [("\u{2248}", "about "), ("\u{2264}", "at most ")] where spoken.hasPrefix(sign) {
            spoken.removeFirst()
            prefix = words
        }
        for (short, word) in [(" KB", "kilobyte"), (" MB", "megabyte"), (" GB", "gigabyte")]
        where spoken.hasSuffix(short) {
            let number = String(spoken.dropLast(short.count))
            spoken = "\(number) \(word)\(number.split(separator: " ").last == "1" ? "" : "s")"
        }
        return prefix + spoken
    }

    /// The row after its file was asked for and was not there.
    static func gone(_ descriptor: RowDescriptor, hasResult: Bool) -> RowDescriptor {
        var overlaid = descriptor
        overlaid.meta = goneMessage(hasResult: hasResult)
        overlaid.metaLineLimit = 2
        overlaid.emphasis = .degraded
        // Its size was the size of a file that is no longer there.
        if hasResult { overlaid.trailing = .status(text: nil, kind: .warn) }
        return overlaid
    }

    static func goneMessage(hasResult: Bool) -> String {
        "\(hasResult ? "The new file" : "This file") has been moved or deleted since."
    }

    // MARK: queued / analysing

    private static func describeQueued(job: ToolJob, model: QueueViewModel,
                                       state: QueueScreenState) -> RowDescriptor {
        let inspection = model.inspections[job.id]
        if let problem = inspection?.problem {
            return describeProblem(job: job, model: model, problem: problem, meta: inspection?.metaLine ?? "")
        }
        let inputBytes = QueueByteFormat.size(of: job)
        if state == .working {
            return RowDescriptor(meta: "Waiting its turn",
                                 trailing: .status(text: inputBytes.map(QueueByteFormat.string), kind: .queued),
                                 canOpen: true, controls: .none)
        }
        // Per-file override (spec §7, DESIGN.md §9 04c): an overridden row's meta gets the
        // accent "Its own settings" — the popover's own "Reset override" is what clears it.
        let isOverridden = model.differsFromBatch(job.id)
        let current = inputBytes.map(QueueByteFormat.string) ?? "—"
        let trailing: RowDescriptor.Trailing
        var textCaveat: String?
        if !model.effectiveVerbs(for: job.id).compress {
            // No compress leg, so no size-change projection to promise: OCR alone never shrinks a
            // file, and advertising a drop the row will not deliver is dishonest.
            trailing = .sizeColumn(current: current, target: current, sameSize: true)
        } else if let claim = model.forecast(for: job, at: model.effectivePreset(for: job.id)), inputBytes != nil {
            trailing = .sizeColumn(current: current, target: claim.text)
            textCaveat = claim.textCaveat
        } else {
            trailing = .sizeColumn(current: current, target: "—")
        }
        var descriptor = RowDescriptor(
            meta: inspection?.metaLine ?? "Queued",
            metaAccent: isOverridden ? (text: "Its own settings", colour: Theme.Colors.link) : nil,
            trailing: trailing, canOpen: true, canConfigure: true, canRemove: true, isOverridden: isOverridden)
        let isLimitsOnly = inspection?.keepsLimits == true
        if isLimitsOnly || model.password(for: job.id) != nil, let line = inspection?.metaLine, !line.isEmpty {
            var sentences = ["\(line)."]
            let text = noTextWords(job, model: model, isLimitsOnly: isLimitsOnly)
            if let text { sentences.append(text) }
            // Only a compressed file is made from a protected one.
            if model.effectiveVerbs(for: job.id).compress {
                if isLimitsOnly {
                    sentences.append("The new file keeps the same limits on its use.")
                } else {
                    let isKept = inspection?.lock?.resultIsWeaker == false
                    let promise = inspection?.isOpenedByOwner == true
                        ? "The new file opens only with the password you typed"
                        : "The new file will have the same password"
                    sentences.append(promise + (isKept ? "." : ", with a weaker lock than the original."))
                }
            }
            descriptor.meta = sentences.joined(separator: " ")
            descriptor.metaLineLimit = 3
        }
        if model.standing(of: job) == .notStarted {
            descriptor.meta = "Not started"
            descriptor.spokenState = "Not started"
        }
        if let textCaveat { descriptor.meta += " \u{00B7} \(textCaveat)" }
        return descriptor
    }

    /// What becomes of the text asked for on a protected file, which none can be added to.
    private static func noTextWords(_ job: ToolJob, model: QueueViewModel, isLimitsOnly: Bool) -> String? {
        let verbs = model.effectiveVerbs(for: job.id)
        guard verbs.ocr else { return nil }
        return verbs.compress ? "It will be compressed with no text added."
            : "Toolbox can't add text to \(TextOnLockedFileError.kind(isLimitsOnly: isLimitsOnly))."
    }

    /// Locked/moved/unreadable rows (spec §6.6/§7). A locked row asks for its password, a moved
    /// one offers "Locate…", and an unreadable file can only be skipped.
    private static func describeProblem(job: ToolJob, model: QueueViewModel,
                                        problem: RowProblem, meta: String) -> RowDescriptor {
        let locate = problem != .missing ? nil
            : idleAction("Locate…", model: model) { locateViaOpenPanel(job, model: model) }
        var descriptor = RowDescriptor(meta: meta, emphasis: .problemDanger,
                                       trailing: .problem(button: locate, link: skip(job, model: model)),
                                       canRemove: isRemovable(job, model: model), controls: .none)
        guard problem == .locked else { return descriptor }
        if model.isWaitingForPassword(job) {
            descriptor.emphasis = .none
            descriptor.trailing = .locked(link: descriptor.trailing.actions.link)
        }
        // A password is only taken between runs.
        if model.isRunning {
            descriptor.meta = "Needs a password to open. You can type it when this run finishes."
        } else {
            let isChecking = model.passwordChecks[job.id] != nil
            if isChecking {
                descriptor.meta = "Opening…"
            } else if let text = noTextWords(job, model: model, isLimitsOnly: false) {
                descriptor.meta = "\(meta). \(text)"
                descriptor.metaLineLimit = 3
            }
            descriptor.password = .init(isChecking: isChecking, refusal: model.passwordRefusals[job.id])
        }
        return descriptor
    }

    private static func describeSkipped(job: ToolJob, model: QueueViewModel) -> RowDescriptor {
        var descriptor = RowDescriptor(
            meta: "Skipped. The original hasn't been changed.",
            trailing: .skipped(onUndo: idleAction("Undo", model: model) { model.setSkipped(false, for: job.id) }),
            canRemove: isRemovable(job, model: model), controls: .none)
        // Only this message says where the person's file is.
        if case .failed(let message) = job.state, model.switchFailures[job.id] != nil {
            descriptor.meta = message
            descriptor.metaLineLimit = nil
        }
        return descriptor
    }

    private static func skip(_ job: ToolJob, model: QueueViewModel) -> RowDescriptor.RowAction? {
        idleAction("Skip", model: model) { model.setSkipped(true, for: job.id) }
    }

    /// Any row may go, unless something is at work on its files.
    private static func isRemovable(_ job: ToolJob, model: QueueViewModel) -> Bool {
        !model.isRunning && !model.switchesInFlight.contains(job.id)
    }

    /// Everything that changes the queue refuses mid-run (`setSkipped`/`remove`/`rebind`'s own
    /// `!isRunning` guards): the affordance is absent for the run's duration and reappears once
    /// it ends, rather than sitting on screen as a silently-refused no-op button (DESIGN.md §11,
    /// DECISIONS 2026-08-01 "Problem-row affordances hidden mid-run").
    private static func idleAction(_ title: String, model: QueueViewModel,
                                   action: @escaping () -> Void) -> RowDescriptor.RowAction? {
        model.isRunning ? nil : RowDescriptor.RowAction(title: title, action: action)
    }

    /// "Locate…": an NSOpenPanel restricted to PDFs, pointing the row at whatever the user picks.
    private static func locateViaOpenPanel(_ job: ToolJob, model: QueueViewModel) {
        guard let url = FilePicker.choosePDFs().first else { return }
        model.locate(job.id, at: url)
    }

    /// "Choose Folder…": the panel is app-modal, so menus and drops wait until it is answered.
    private static func chooseAnotherFolder(for id: ToolJob.ID, model: QueueViewModel) {
        let message = "Choose where to save the files not saved yet. Finished files stay where they are."
        guard let folder = model.pickFolder(message, "Use Folder") else { return }
        model.tryAgain(id, savingIn: folder)
    }

    // MARK: running

    private static func describeRunning(job: ToolJob, model: QueueViewModel, state: QueueScreenState,
                                        fraction: Double) -> RowDescriptor {
        // Outside a run, the only work on a row is making the version it was asked to switch to.
        let isSwitching = state != .working && model.switchesInFlight.contains(job.id)
        var meta = isSwitching ? "Switching version…" : model.legLabel(for: job.id) ?? "Working…"
        // Reading keeps its own words, which count the pages.
        if let run = model.qualityRun, model.qualityStanding(of: job.id) == .remaking,
           !meta.localizedCaseInsensitiveContains("read") {
            meta = "Making it again in \(run.target.title)…"
        }
        return RowDescriptor(meta: meta,
                             emphasis: .active,
                             trailing: .working(fraction, secondsLeft: model.rowETASeconds(for: job.id)),
                             controls: .none)
    }

    // MARK: done

    private static func notRedoneLine(_ job: ToolJob, model: QueueViewModel) -> String? {
        model.standing(of: job) == .notRedone
            ? "Not redone at \(model.effectivePreset(for: job.id).title)." : nil
    }

    /// The model's note rides beside a finished row's own line rather than replacing it: the row's
    /// result stays on screen and openable, and a button press never fails silently. `compare` is
    /// there while the row has a scan's question to answer.
    private static func describeDone(job: ToolJob, model: QueueViewModel, state: QueueScreenState,
                                     compare: (() -> Void)?) -> RowDescriptor {
        guard case .done(let outcome) = job.state else { fatalError("describeDone requires a .done job") }
        let row = model.versions(for: job)
        let hasNewFile = model.deliveredURL(for: job) != nil
        let sizes = model.displayedSizes(for: job) ?? (before: outcome.originalBytes, after: outcome.finalBytes)
        let words = compare != nil ? (meta: "Two good results. Keep one of them", isNote: true)
            : doneWords(job: job, model: model, outcome: outcome, hasNewFile: hasNewFile,
                        sizes: sizes, isWorking: state == .working)
        var standing = compare == nil && model.hasQualityToChange(job) ? model.qualityStanding(of: job.id) : nil
        // A row with no new file has nothing to have stayed at.
        if !hasNewFile, standing == .noSmaller || standing == .stayed || standing == .notReached { standing = nil }
        let change = standing.flatMap { changeWords(job, model: model, standing: $0) }
        let joined = model.recompressErrors[job.id]
        // Where a new file went is not a failure: it stays on the neutral line, apart from one.
        let moved = model.movedNotes[job.id].flatMap { moved in
            joined.flatMap { $0 != moved && $0.hasPrefix(moved) ? moved : nil }
        }
        let note = moved.map { joined?.dropFirst($0.count).trimmingCharacters(in: .whitespaces) ?? "" } ?? joined
        let forms = row?.shipped?.lacksFormFields == true
            ? "This copy’s form fields can’t be filled in any more." : nil
        let notRedone = standing == .notReached ? nil : notRedoneLine(job, model: model)
        let isNote = words.isNote || note != nil || forms != nil || notRedone != nil
        let kind: StatusIndicator.Kind
        switch standing {
        case .failed: kind = .problem
        case .waiting: kind = .queued
        case .noSmaller, .notReached, .stayed: kind = isNote ? .warn : .unchanged
        case .changed, .remaking, nil: kind = isNote ? .warn : hasNewFile ? .finished : .unchanged
        }

        // After a change, "before" is the file as the change found it, not the original.
        let was = standing == .changed ? model.qualityRun?.before[job.id]?.bytes : nil
        let before = QueueByteFormat.string(was ?? sizes.before), after = QueueByteFormat.string(sizes.after)
        let showsBoth: Bool
        switch standing {
        case .changed: showsBoth = before != after
        case nil, .remaking: showsBoth = hasNewFile && before != after && (isNote || smaller(sizes) != nil)
        case .waiting, .noSmaller, .failed, .notReached, .stayed: showsBoth = false
        }
        let trailing: RowDescriptor.Trailing
        if let compare {
            trailing = .question(.init(title: "Compare…", action: compare), current: before, target: after)
        } else if showsBoth {
            trailing = .sizeColumn(current: before, target: after, kind: kind)
        } else {
            trailing = .status(text: hasNewFile ? after : before, kind: kind)
        }

        let retry: RowDescriptor.RowAction?
        if model.canTryChangeAgain(job.id) {
            retry = .init(title: "Try Again", action: { Task { await model.tryChangeAgain(job.id) } })
        } else if model.canRetryRead(job.id) {
            retry = .init(title: "Try Again", action: { model.retryRead(job.id) })
        } else {
            retry = nil
        }

        // A failed change says why in place of the row's usual words.
        let isFailed = standing == .failed
        let first = isFailed ? note ?? "This file couldn't be changed." : change ?? words.meta
        // What the file lacks is still said beside what the change did.
        let lacks = (change != nil || isFailed) && words.isNote ? words.meta : nil
        // An original brought back has its own lock, not the new file's.
        let lock = lockWords(hasPassword: hasNewFile && row?.shipped?.variant != .original
                                && model.password(for: job.id) != nil,
                             isLimitsOnly: model.password(for: job.id) == nil,
                             remarks: model.lockRemarks(for: job.id))
        let more = [lacks, notRedone, moved, forms, lock].compactMap { $0 }
        let emphasis: QueueRow<AnyView>.Emphasis = compare != nil ? .question
            : isFailed ? .problemDanger : isNote ? .degraded : .none
        return RowDescriptor(
            meta: ([first] + more).joined(separator: "\n"),
            metaLineLimit: more.isEmpty ? 3 : nil,
            metaAccent: (isFailed ? nil : note).map {
                (text: $0, colour: model.noteIsFailure(job.id) ? Theme.Colors.danger : Theme.Colors.textSecondary)
            },
            emphasis: emphasis, trailing: trailing, retry: retry, canOpen: true,
            canRemove: isRemovable(job, model: model),
            controls: state == .working || compare != nil ? .none : .settled,
            capsuleTitle: compare == nil ? capsuleTitle(row) : nil,
            versionsOffReason: model.isRunning ? "You can change the version when this run has finished."
                : model.switchesInFlight.contains(job.id) ? "This file is switching version." : nil)
    }

    /// What a finished row says about the lock of its new file.
    static func lockWords(hasPassword: Bool, isLimitsOnly: Bool = false,
                          remarks: [LockedRun.Remark]) -> String? {
        // An owner password typed replaces the one others may have been given.
        let same = hasPassword && !remarks.contains(.lockedWithTypedPassword) ? ["Same password."] : []
        let words = same + remarks.map { $0.text(isLimitsOnly: isLimitsOnly) }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    /// What the last change of quality did, or is doing, to a finished file; nil where the row's
    /// own words say it.
    private static func changeWords(_ job: ToolJob, model: QueueViewModel,
                                    standing: QualityRun.Standing) -> String? {
        guard let run = model.qualityRun, let row = model.versions(for: job) else { return nil }
        let now = row.madeAt?.title ?? "Original"
        switch standing {
        case .changed:
            return run.before[job.id].map { "Now \(now), was \($0.quality?.title ?? "Original")" }
        case .noSmaller: return "\(run.target.title) couldn't make it any smaller, so it's still \(now)"
        case .notReached: return "Not reached, still \(now)"
        case .stayed:
            return model.isOriginalMissing(for: job)
                ? "The original was moved or deleted. It's still \(now)" : "Stayed \(now)"
        case .waiting: return "Waiting. Still \(now)"
        case .remaking, .failed: return nil
        }
    }

    /// What became of a finished file, and whether that is a note rather than a plain success.
    private static func doneWords(job: ToolJob, model: QueueViewModel, outcome: RowOutcome, hasNewFile: Bool,
                                  sizes: (before: Int, after: Int),
                                  isWorking: Bool) -> (meta: String, isNote: Bool) {
        let row = model.versions(for: job)
        // The STORE before `outcome`: a change-quality re-run or a switch never touches
        // `job.state`, so the outcome keeps saying what the first run did. The store says whether
        // the file the person has now can be searched; nil when nothing was read here.
        let searchable = row?.searchableByCard[.shipped]
        // A version with no text at all says that, not that some of its pages lack it.
        let isWithoutText = searchable == false
            && outcome.ocr == .failed(QueueViewModel.somePagesUnwritable)
        if outcome.isDegraded, searchable != true, !isWithoutText {
            // While Toolbox updates, the footer's button names no run to press.
            var start: String? = "Start"
            if model.isUpdatingNow { start = nil }
            else if case .start(let title) = model.settled.nextStep { start = title }
            return (degradedWords(outcome, hasNewFile: hasNewFile,
                                  canStillBeRead: model.standing(of: job) == .notRead,
                                  readQueued: model.queuedReads.contains(job.id), start: start,
                                  refusal: model.attachmentRefusals[job.id]), true)
        }
        guard hasNewFile else {
            let isReadable = outcome.compress == nil && outcome.ocr == .alreadySearchable
            return (isReadable ? "Already searchable" : "Already as small as it can be", false)
        }
        guard let shipped = row?.shipped else {
            // Only text was added, so there is no saving to speak of.
            if outcome.compress == nil { return ("Made searchable", false) }
            if outcome.compress == .skipped(problem: .compressTimedOut) { return (tookTooLongButRead, true) }
            return ("Now searchable, but couldn't be made smaller", true)
        }
        // Text was wanted and the version in use has none.
        let lacksText = searchable == false
        let but = lacksText ? ", but not searchable" : ""
        if shipped.variant == .original { return ("Original version\(but)", lacksText) }
        if sizes.after > sizes.before {
            return (searchable == true ? "Now searchable, but couldn't be made smaller"
                : "Couldn't be made smaller\(lacksText ? " or searchable" : "")", true)
        }
        let verb = shipped.variant == .mrc ? "Sharp text" : "Compressed"
        if isWorking, !lacksText, let duration = model.rowDuration(for: job.id) {
            // The honest-progress rule (spec §6.8) floors here too: "finished in 0 seconds" reads
            // as a broken timer rather than a fast one.
            let seconds = Int(duration.rounded())
            let time = seconds < 1 ? "under a second" : DurationText.spoken(seconds)
            return ("\(smaller(sizes) ?? verb) · finished in \(time)", false)
        }
        let did = verb + (searchable == true ? " and searchable" : but)
        return ([did, smaller(sizes)].compactMap { $0 }.joined(separator: " · "), lacksText)
    }

    /// "78% smaller", or nil when the saving is not worth a figure.
    private static func smaller(_ sizes: (before: Int, after: Int)) -> String? {
        guard SettledList.saving(before: sizes.before, after: sizes.after) != nil else { return nil }
        let percent = Int(((1 - Double(sizes.after) / Double(sizes.before)) * 100).rounded())
        return percent < 1 ? nil : "\(min(percent, 99))% smaller"
    }

    private static let tookTooLongButRead = "Compressing took too long, but the text was added"

    /// Finished rows where one of the two legs did not do its part (spec §6.5/§7).
    private static func degradedWords(_ outcome: RowOutcome, hasNewFile: Bool, canStillBeRead: Bool,
                                      readQueued: Bool, start: String?, refusal: String?) -> String {
        if outcome.compress == .skipped(problem: .compressTimedOut) {
            switch outcome.ocr {
            case .added: return tookTooLongButRead
            case .alreadySearchable: return "Compressing took too long. It was already searchable"
            case .tooFaint: return "Compressing took too long, and too faint to read"
            case .failed(QueueViewModel.somePagesUnwritable):
                return "Compressing took too long. \(QueueViewModel.somePagesUnwritable)"
            default: return "Compressing took too long"
            }
        }
        if case .skipped = outcome.compress {
            // With no new file, why there is none matters more than what the read found.
            if !hasNewFile, let refusal { return refusal }
            switch outcome.ocr {
            case .added: return "Now searchable, but couldn't be made smaller"
            case .alreadySearchable: return "Already searchable, but couldn't be made smaller"
            case .tooFaint: return "Couldn't be made smaller, and too faint to read"
            case .failed(QueueViewModel.somePagesUnwritable):
                return "Couldn't be made smaller. \(QueueViewModel.somePagesUnwritable)"
            default: return "Couldn't be made smaller"
            }
        }
        switch outcome.ocr {
        case .cancelled where readQueued:
            // Asked for, so nothing stopped it, even when it can no longer be read.
            guard canStillBeRead else { return "Not searchable" }
            return start.map { "Will be read when you press \($0)" } ?? "Will be read once Toolbox has updated"
        case .cancelled:
            return "Not searchable\(canStillBeRead ? " yet" : ""): stopped before reading"
        case .tooFaint where hasNewFile:
            return "Too faint to read, so it can't be searched"
        case .tooFaint:
            return outcome.compress == nil ? "Too faint to read, so no new file was made"
                : "Already as small as it can be, but too faint to read"
        case .failed(QueueViewModel.somePagesUnwritable):
            return QueueViewModel.somePagesUnwritable
        case .failed(let reason):
            return "Text couldn't be read. \(reason)"
        default:
            return "Not searchable"
        }
    }

    /// The versions button renders only when there is another version to choose.
    private static func capsuleTitle(_ row: RowVersions?) -> String? {
        guard let row, row.count > 1,
              row.runnerUp != nil || row.previous != nil || row.leftAnEditedFile else { return nil }
        return row.nameInUse
    }

    // MARK: failed (run-time terminal failure)

    /// A row whose job ended `.failed` — `CompressLegFailure`/`OpenGuard`'s run-time catch/
    /// encrypted/corrupt. `OpenGuard`'s run-time inspection is the "second net" (spec §6.6): a
    /// file that moved, locked, or became unreadable between add and run raises the exact same
    /// condition inspection would have caught, so it renders through `describeProblem` — same
    /// copy, same tint, same affordances (including "Locate…" on a moved row) as the add-time
    /// path, never the raw engine string. A genuine run-time-only failure (Ghostscript,
    /// validation, the save folder) keeps its own message, and trying again can help.
    private static func describeFailed(job: ToolJob, model: QueueViewModel, message: String) -> RowDescriptor {
        // A file that may not be read keeps "Try Again": its permissions can be put right.
        if let problem = RowProblem.fromRunTimeFailure(message), problem != .notAllowed {
            // None of these is a compress failure, so `problemCopy` is never nil here — `message`
            // is a defensive fallback only, never live.
            return describeProblem(job: job, model: model, problem: problem, meta: problem.problemCopy ?? message)
        }
        // A switch that lost its file: the message says where the file is, so it is never cut, and
        // starting again would discard what it points to.
        let isLost = model.switchFailures[job.id] != nil
        // Another try on the same settings could only be refused again.
        let verbs = model.effectiveVerbs(for: job.id)
        // Only a file that isn't protected gets its text when compressing is refused.
        let isProtected = model.password(for: job.id) != nil || model.inspections[job.id]?.keepsLimits == true
        let isFutile = TextOnLockedFileError.isMessage(message) && !verbs.compress
            || [AttachedFilesError().errorDescription, AttachmentTooLargeError().errorDescription].contains(message)
                && verbs.compress && (!verbs.ocr || isProtected)
        var retry: RowDescriptor.RowAction?
        if isLost || isFutile {
            retry = nil
        } else if model.offersAnotherFolder(for: job) {
            // Choosing the same folder again tries it again, once it has been put right.
            retry = idleAction("Choose Folder…", model: model) { chooseAnotherFolder(for: job.id, model: model) }
            retry?.help = "Choose another folder for the files that couldn't be saved. "
                + "Finished files stay where they are."
        } else {
            retry = idleAction("Try Again", model: model) { model.tryAgain(job.id) }
        }
        return RowDescriptor(meta: message, metaLineLimit: isLost ? nil : 3, emphasis: .problemDanger,
                             trailing: .problem(button: retry, link: skip(job, model: model)),
                             canRemove: isRemovable(job, model: model), controls: .none)
    }
}

#Preview("Rows – mixed") {
    QueueRowsView(model: QueueViewModel(), state: .ready)
        .frame(width: 900, height: 400)
        .background(Theme.Colors.surface)
}
