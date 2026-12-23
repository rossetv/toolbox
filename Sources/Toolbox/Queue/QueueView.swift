// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which of the design's screens the window is currently showing (handoff README §Screens).
/// Derived, never stored: re-deriving on every read is what keeps this from disagreeing with the
/// model it is computed from.
enum QueueScreenState: Equatable {
    /// Screen 01 — nothing queued yet.
    case empty
    /// Screen 03 — queued (and possibly problem) rows, nothing has run yet.
    case ready
    /// Screen 05 — a batch is in flight (D2: any number of rows may be active at once).
    case working
    /// Screen 06 — every row finished cleanly (no failures, no lingering unresolved problem).
    case finished
    /// Screen 10 — at least one row failed, or a problem row from add-time inspection was never
    /// resolved before the rest of the batch completed.
    case problems
}

/// The main window's single content view (handoff: "the window is one thing"). Hosts every
/// screen the design specifies as one state machine over `QueueViewModel` + `HistoryStore`, and
/// constructs what it presents over itself directly — `ChangeQualityView`, `CompareView`,
/// `RecentBatchesSheet`, `AboutView` — since all of them live in this module. `QualityPopover`,
/// `OCRPopover`, `PerFileSettingsPopover` are constructed by
/// `QueueHeaderView`/`QueueRowsView` themselves, each with exactly one caller. `showAbout` is the
/// one genuinely externally-owned piece of state — `QueueView` presents the About sheet off it,
/// the `⋯` menu's "About Toolbox" item and `ToolboxApp`'s app-menu command both toggle the SAME
/// binding.
struct QueueView: View {
    @ObservedObject var model: QueueViewModel
    @ObservedObject var history: HistoryStore
    let showAbout: Binding<Bool>

    init(model: QueueViewModel, history: HistoryStore, showAbout: Binding<Bool>) {
        self.model = model
        self.history = history
        self.showAbout = showAbout
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTargeted = false
    @State private var draggedCount = 1
    @State private var activeSheet: QueueSheet?
    /// Owned here, not by `QueueHeaderView`, so `QueueRowsView` — a sibling — can dim off the
    /// same state (spec §7, DESIGN.md §9 04/04b: "the queue behind dims to 40% while open").
    @State private var qualityPresented = false
    @State private var ocrPresented = false
    /// Counts the lists that have been emptied, so files added while the last list's exit is still
    /// running get a new queue screen instead of reviving the old one with its leaving rows.
    @State private var listsEmptied = 0
    @State private var isListAtTop = true

    var screenState: QueueScreenState {
        Self.screenState(jobs: model.jobs, isRunning: model.isRunning, inspections: model.inspections,
                         skipped: model.skippedRows)
    }

    var body: some View {
        VStack(spacing: 0) {
            if screenState == .empty {
                // The empty state's own centred stack sits exactly where the drag-over screen puts
                // its fan and headline, so both were legible through each other while a drag was
                // over the window. It steps aside for the duration (DESIGN.md §9 02).
                EmptyStateView(history: history, isDropTargeted: isTargeted, notice: model.notPDFNotice) {
                    model.add(FilePicker.choosePDFs())
                }
                // The window becoming (or ceasing to be) a queue is the biggest change it makes:
                // the new side settles a few points rather than cutting.
                .transition(.emptyScreen(reduceMotion: reduceMotion))
            } else {
                // Hidden at once, not `.identity`: SwiftUI keeps a removed screen, redrawn with no
                // files, until the exits of the rows and texts inside it have finished.
                queueScreen
                    .transition(.asymmetric(
                        insertion: .swapping(.opacity.combined(with: .offset(y: -10)), reduceMotion: reduceMotion),
                        removal: .opacity.animation(nil)))
                    .id(listsEmptied)
            }
        }
        // A string that changes in place cuts; the default cross-fade draws old and new together.
        .contentTransition(.identity)
        // Scopes one spring to everything the screen change touches — the empty↔queue swap above,
        // and the header's height with the list below it. Deliberately NOT
        // `.id(screenState)`: that would also swap the sides, but by tearing the subtree down and
        // rebuilding it, throwing away every `@State` behind it — each row's rendered thumbnail,
        // the chrome views' entrance flags, the sweep offsets — and re-parsing every PDF on the
        // way from ready to working.
        // Nothing animates on the way to empty; the empty screen's transition carries its own fade.
        // Nor over a scrolled list after a run: a header gliding taller would leave a blank strip
        // under it.
        .animation(screenState == .empty || (!isListAtTop && screenState != .working)
                   ? nil : Theme.Motion.standardCurve(reduceMotion: reduceMotion),
                   value: screenState)
        .onChange(of: screenState == .empty) { _, isEmpty in
            if isEmpty { listsEmptied += 1 }
        }
        .background(Theme.Colors.surface)
        .overlay {
            ZStack {
                if isTargeted {
                    DragOverlayView(fileCount: draggedCount).transition(DragOverlayView.cover)
                }
            }
            // Opacity only, so Reduce Motion keeps it.
            .animation(.linear(duration: 0.2), value: isTargeted)
        }
        .onDrop(of: [.fileURL], delegate: QueueDropDelegate(
            isTargeted: $isTargeted, draggedCount: $draggedCount,
            sheetPresented: { activeSheet != nil },
            onDrop: { acceptDrop($0) }
        ))
        // A drop adds its files one at a time, so the line is read out once its count has settled.
        .task(id: model.notPDFRejections) {
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil,
                  let line = model.notPDFNotice else { return }
            AccessibilityNotification.Announcement(line).post()
        }
        // The modality a system sheet gave for free, restored by hand: presenting in-window put
        // every control behind the dim back within reach of the keyboard (a `QueueRow` is
        // focusable and answers Return by opening the file) and of VoiceOver, while
        // the dim only ever stopped the mouse. Applied BEFORE the sheet overlay
        // below, so it covers the screen underneath and never the sheet itself.
        .disabled(activeSheet != nil)
        .accessibilityHidden(activeSheet != nil)
        // An IN-WINDOW overlay, not `.sheet(...)`: the dim below and `SheetChrome`'s card, 52pt
        // below the titlebar (DESIGN.md §9 11), are the whole modal — so a system sheet
        // wrapped that card in a second window-shaped container, which is what read as a stray
        // frame around About/Recent batches/Change quality. Presenting here also puts every sheet
        // control back inside the main window, so `WindowSetup`'s stray-focus-ring net covers them.
        //
        // One optional enum drives it — NOT four booleans, which is a known SwiftUI failure mode
        // when stacked as `.sheet(isPresented:)` modifiers. `.id(sheet.id)` is load-bearing and
        // carries over from the `.sheet(item:)` this replaces: it forces a clean teardown+rebuild
        // on every id change, including one file's comparison → another's, which a bare `if let`
        // would not — SwiftUI would reuse the view and its `@State` across two different rows.
        // The dim and the fade belong to the container, which stays while one sheet replaces
        // another: only the card inside changes, the old one leaving at once.
        .overlay {
            if let sheet = activeSheet {
                ZStack {
                    if !sheet.fillsWindow { Color.black.opacity(Self.sheetDim).ignoresSafeArea() }
                    sheetContent(sheet)
                        .id(sheet.id)
                        .transition(.identity)
                }
                .transition(.opacity)
            }
        }
        .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion), value: activeSheet)
        // Bridges the externally-owned `showAbout` binding (shared with `ToolboxApp`'s app-menu
        // command) onto the single sheet surface, both directions. Each branch only writes when the
        // value would actually change, so the two handlers below settle in one hop and never ping-pong.
        .onChange(of: showAbout.wrappedValue) { _, isShowing in
            if isShowing {
                // About never replaces an open sheet: it would throw away what was chosen there.
                if activeSheet == nil {
                    activeSheet = .about
                } else if activeSheet != .about {
                    showAbout.wrappedValue = false
                }
            } else if case .about = activeSheet {
                activeSheet = nil
            }
        }
        .onChange(of: activeSheet) { _, newValue in
            if case .about = newValue {
                if !showAbout.wrappedValue { showAbout.wrappedValue = true }
            } else if showAbout.wrappedValue {
                showAbout.wrappedValue = false
            }
        }
        .onChange(of: activeSheet, initial: true) { _, sheet in
            AppMenu.shared.follow(sheetOpen: sheet != nil, closeSheet: { activeSheet = nil },
                                  showRecentBatches: { activeSheet = .recentBatches },
                                  changeQuality: { activeSheet = .changeQuality })
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.lookForReturnedFiles()
        }
    }

    /// One presented sheet, plus the Escape path a system sheet used to give for free.
    @ViewBuilder
    private func sheetContent(_ sheet: QueueSheet) -> some View {
        let close = { activeSheet = nil }
        Group {
            switch sheet {
            case .changeQuality: ChangeQualityView(model: model, onClose: close)
            case .recentBatches: RecentBatchesSheet(history: history, onClose: close)
            case .about: AboutView(onClose: close)
            case .compare(let id): CompareView(model: model, jobID: id, onClose: close)
            }
        }
        .escapeToDismiss(depth: .sheet, close)
    }

    /// Screens 03/05/06/10 — header, rows, footer. One property rather than an inline `else`
    /// branch so the branch can carry a transition without burying it in the body.
    private var queueScreen: some View {
        VStack(spacing: 0) {
            QueueHeaderView(
                model: model, state: screenState,
                onAdd: { model.add(FilePicker.choosePDFs()) },
                onClear: { model.clearList() },
                onChooseFolder: { if let folder = FilePicker.chooseFolder() { model.outputFolder = folder } },
                onRecentBatches: { activeSheet = .recentBatches },
                onAbout: { showAbout.wrappedValue = true },
                onCancel: { model.cancel() },
                qualityPresented: $qualityPresented, ocrPresented: $ocrPresented
            )
            // Over the list, which may take its new place at once while the header is still moving.
            .background(Theme.Colors.surface)
            .zIndex(1)
            Divider().zIndex(1)
            if !model.waitingScans.isEmpty {
                ScanBanner(count: model.waitingScans.count) {
                    if let first = model.waitingScans.first { activeSheet = .compare(first) }
                }
            }
            QueueRowsView(model: model, state: screenState,
                          onCompare: { activeSheet = .compare($0) }, onAtTop: { isListAtTop = $0 })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .opacity(Self.rowsDimOpacity(qualityOpen: qualityPresented, ocrOpen: ocrPresented))
                .noticeLine(model.notPDFNotice)
            Divider()
            QueueFooterView(
                model: model, state: screenState,
                onStart: { model.compress() },
                onCancel: { model.cancel() },
                onChangeQuality: { activeSheet = .changeQuality },
                onAddMore: { model.add(FilePicker.choosePDFs()) }
            )
        }
    }

    /// Drop is accepted in EVERY screen state, including mid-run (spec §6.5) — a thin, directly
    /// testable seam: `.onDrop`'s closures cannot be invoked from a unit test, but a plain method
    /// can. `model.add` itself carries no state guard, so this never gates on `screenState`.
    ///
    /// The one deliberate exception to "drop works everywhere": while `FilePicker`'s Choose
    /// Files/Choose Folder panel is up. That panel is a synchronous, blocking `NSOpenPanel.runModal()`
    /// call (`FilePicker.swift`) — a drop accepted underneath it mutates the queue while the modal
    /// session is still live and left the panel unable to
    /// dismiss, Escape/Cancel dead, reproduced live. `NSApp.modalWindow` is non-nil for exactly the
    /// duration of that `runModal()` call, so it's read as the default here — overridable so the
    /// gate itself (`shouldAcceptDrop`) is testable without a real panel on screen.
    @discardableResult
    func acceptDrop(_ urls: [URL], modalWindowPresented: Bool = NSApp.modalWindow != nil) -> Bool {
        guard Self.shouldAcceptDrop(modalWindowPresented: modalWindowPresented,
                                    sheetPresented: activeSheet != nil) else { return false }
        model.add(urls)
        return true
    }

    /// Pure gate backing `acceptDrop`: refuse while a modal panel (`FilePicker`) is presented, since
    /// it — not the drop target underneath — is the active affordance. An in-window sheet counts as
    /// well and must be passed explicitly: `NSApp.modalWindow` is nil for one by construction (no
    /// modal session exists), and a screen like Change quality snapshots the queue when it opens —
    /// a drop landing underneath it would leave that snapshot describing a queue that has moved.
    static func shouldAcceptDrop(modalWindowPresented: Bool, sheetPresented: Bool) -> Bool {
        !modalWindowPresented && !sheetPresented
    }

    /// Pure state-selection (`QueueViewStateTests`): empty until the first file lands; ready until
    /// anything has reached a terminal state; working while a batch runs; otherwise finished when
    /// every terminal row succeeded cleanly, problems when at least one failed row or unresolved
    /// problem row (a locked/missing/unreadable file, or a run-time failure, the user has neither
    /// fixed nor skipped past) is left behind once the rest of the batch has finished. Every row
    /// is classified once via `QueueRowPartition.classify` — the one shared predicate
    /// `QueueViewModel.healthyQueuedCount` also derives from, so a skip resolves a row
    /// identically everywhere. A
    /// skipped failed row or skipped problem row is resolved-by-skip and excluded from both
    /// `hasFailed` and `hasUnresolvedProblem`.
    ///
    /// `allFinished` is NOT this function: a skipped problem row stays `.queued` forever (it is
    /// never included in a run), which would make `allFinished` permanently false in exactly the
    /// state screen 10 depicts — so this is derived independently, from the jobs themselves.
    ///
    /// Add More on a finished OR problems batch (spec §7) appends a clean `.queued` row — no
    /// problem, not skipped — alongside the batch's terminal rows. That row is real, runnable
    /// work the idle queue is sitting on, so it must pull the screen back to `.ready` (mixed
    /// done+pending, or failed/skipped+pending, rows on screen 03) rather than leaving it on
    /// `.finished`/`.problems`, where the footer has no Start affordance and the new file could
    /// never run. A genuine unresolved failure or problem still wins over this and reports
    /// `.problems`, same as before — a clean pending row never launders those away.
    static func screenState(jobs: [ToolJob], isRunning: Bool,
                            inspections: [ToolJob.ID: RowInspection],
                            skipped: Set<ToolJob.ID> = []) -> QueueScreenState {
        guard !jobs.isEmpty else { return .empty }
        if isRunning { return .working }
        var hasFailed = false
        var hasTerminal = false
        var hasUnresolvedProblem = false
        var hasCleanPending = false
        for job in jobs {
            switch QueueRowPartition.classify(job: job, inspections: inspections, skipped: skipped) {
            case .delivered, .failedSkipped:
                hasTerminal = true
            case .failedActionable:
                hasTerminal = true
                hasFailed = true
            case .problemUnresolved:
                hasUnresolvedProblem = true
            case .problemSkipped:
                break
            case .cleanPending:
                hasCleanPending = true
            case .cleanSkipped:
                break   // parked by skip, same as a skipped problem row: not runnable, not attention-needing
            case .transient:
                break   // unreachable once `isRunning` is false, kept for exhaustiveness
            }
        }
        guard hasTerminal else { return .ready }
        if hasCleanPending, !hasFailed, !hasUnresolvedProblem { return .ready }
        return (hasFailed || hasUnresolvedProblem) ? .problems : .finished
    }

    static let sheetDim = 0.22

    /// The rows area's opacity while the Quality or OCR popover is open (spec §7, DESIGN.md §9
    /// 04/04b — "the queue behind dims to 40% while open"; the handoff HTML dims the rows list
    /// alone, identically for both popovers, never the header/footer/separators). No animation
    /// is applied at the call site, so this is unanimated under Reduce Motion and otherwise
    /// alike — the handoff's own rows dim carries no transition either.
    static func rowsDimOpacity(qualityOpen: Bool, ocrOpen: Bool) -> Double {
        (qualityOpen || ocrOpen) ? 0.4 : 1.0
    }
}

extension View {
    /// A passing line over the foot of this view. An overlay, so nothing moves as it comes and
    /// goes; a fade only, so it is the same under Reduce Motion.
    func noticeLine(_ line: String?) -> some View {
        overlay(alignment: .bottom) {
            ZStack {
                if let line {
                    Text(line)
                        .themeFont(.meta)
                        .foregroundStyle(Theme.Colors.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Theme.Colors.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.Colors.stroke, lineWidth: 1))
                        .padding(Theme.Spacing.medium)
                        .transition(.opacity)
                }
            }
            .animation(.linear(duration: 0.2), value: line != nil)
            .allowsHitTesting(false)
        }
    }
}

/// Shows `content`. When `turn` goes up, what was there stays on top, as it last looked, and fades
/// away over the new content, which is complete from the first frame: nothing is ever blank.
struct CrossFade<Content: View>: View {
    /// Only ever goes up: the older of two sides is the one on top.
    let turn: Int
    @ViewBuilder let content: () -> Content

    var body: some View {
        // The two sides may differ in height, and share their lower edge.
        ZStack(alignment: .bottom) {
            content()
                .background(Theme.Colors.surface)
                .id(turn)
                .zIndex(-Double(turn))
                // The same with Reduce Motion: nothing moves.
                .transition(.asymmetric(
                    insertion: .identity,
                    removal: .opacity.animation(.easeInOut(duration: 0.25))))
        }
    }
}

extension AnyTransition {
    /// For content that replaces other content in the same place: the outgoing side fades out
    /// before the incoming one starts, so two texts are never readable on top of each other.
    static func swapping(_ entrance: AnyTransition = .opacity, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(insertion: entrance.animation(Theme.Motion.standard.delay(swapExit)),
                           removal: .opacity.animation(.easeOut(duration: swapExit)))
    }

    /// The empty screen's: nothing to wait for, since the queue screen is hidden at once. With
    /// Reduce Motion a short fade in, so it is no hard cut.
    static func emptyScreen(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else {
            return .asymmetric(insertion: .opacity.animation(.easeOut(duration: Theme.Motion.hover)),
                               removal: .identity)
        }
        return .asymmetric(insertion: .opacity.combined(with: .offset(y: 10)).animation(Theme.Motion.standard),
                           removal: .opacity.animation(.easeOut(duration: swapExit)))
    }

    private static let swapExit = 0.08
}

/// The single presentation surface for every sheet and full-window screen `QueueView` owns — see the doc comment on the
/// `.overlay` that presents it for why this replaces four separately-toggled
/// `.sheet(isPresented:)` modifiers.
private enum QueueSheet: Identifiable, Equatable {
    case changeQuality
    case recentBatches
    case about
    case compare(ToolJob.ID)

    /// Covers the whole window itself, where the others are cards over a dim.
    var fillsWindow: Bool {
        switch self {
        case .changeQuality, .compare: return true
        case .recentBatches, .about: return false
        }
    }

    var id: String {
        switch self {
        case .changeQuality: return "changeQuality"
        case .recentBatches: return "recentBatches"
        case .about: return "about"
        case .compare(let jobID): return "compare-\(jobID)"
        }
    }
}

/// Backs the drag-over screen (02): tracks whether the pointer holds files over the window and,
/// unlike the simple `.onDrop(of:isTargeted:perform:)` closure form, how many — `DropInfo` only
/// exposes the dragged item count while hovering, through `itemProviders(for:)`, which the
/// closure form never surfaces at all.
private struct QueueDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    @Binding var draggedCount: Int
    /// Read at drop time, not captured at construction: the delegate is rebuilt on every body
    /// pass, but the drag that lands may have begun before the sheet opened.
    let sheetPresented: () -> Bool
    let onDrop: ([URL]) -> Void

    /// EVERY entry point asks the gate, not just `performDrop`: gating the drop alone still let a
    /// refused drag light up the whole drag-over screen and carry a copy cursor, then reject on
    /// release — the same "promise acceptance, deliver nothing" failure the `performDrop` comment
    /// below describes, reached one method earlier. `validateDrop` is implemented rather than left
    /// to its default because AppKit does not document that a false return suppresses the others.
    func validateDrop(info: DropInfo) -> Bool { accepts }

    func dropEntered(info: DropInfo) {
        guard accepts else { return }
        isTargeted = true
        draggedCount = max(1, info.itemProviders(for: [.fileURL]).count)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard accepts else { return DropProposal(operation: .forbidden) }
        draggedCount = max(1, info.itemProviders(for: [.fileURL]).count)
        return DropProposal(operation: .copy)
    }

    /// The gate, read fresh: a drag can begin before a sheet opens and land after it has.
    private var accepts: Bool {
        QueueView.shouldAcceptDrop(modalWindowPresented: NSApp.modalWindow != nil,
                                   sheetPresented: sheetPresented())
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        // The modal gate (`QueueView.shouldAcceptDrop`) must be evaluated HERE, synchronously,
        // not inside the async `loadObject` completion below: AppKit reads this return value
        // immediately to decide the drop's accept/reject animation, so returning `true`
        // unconditionally animates acceptance even while the Choose Files/Folder panel is up —
        // the exact case the gate exists for — and silently drops the files with no feedback.
        guard accepts else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in onDrop([url]) }
            }
        }
        return true
    }
}

#Preview("Queue – Ready") {
    let model = QueueViewModel()
    return QueueView(model: model, history: model.history, showAbout: .constant(false))
        .frame(width: 900, height: 640)
}
