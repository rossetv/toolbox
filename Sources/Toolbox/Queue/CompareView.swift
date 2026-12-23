// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import SwiftUI

/// Two versions of a finished file over the whole window, one page at a time, to choose which to
/// keep. A scan still waiting for its answer is asked about, and the next one follows; any other
/// file has its version in use set against the rest.
struct CompareView: View {
    @ObservedObject var model: QueueViewModel
    let onClose: () -> Void

    /// What the queue and the disk said about the file, looked up outside `body`.
    private struct Loaded {
        let name: String
        let originalURL: URL
        let originalBytes: Int
        let searchable: [VersionCardKey: Bool]
        let facts: [VersionFact]
        let isThere: Bool
        let stamps: [VersionCardKey: FileStamp]
    }

    /// A choice pressed and not yet seen through.
    private struct Pressed {
        /// The row's note as it was, to tell a new one.
        let note: String?
        let shipped: FileVersion?
        /// The kind a scan's answer keeps.
        var kind: EngineVariant?
        /// What to remember once a version that had to be made again is in place.
        var preference: ScanPreference?
    }

    /// What one press of Up or Down moves a zoomed page by, in points.
    private static let panStep: CGFloat = 80

    @AccessibilityFocusState private var isTitleFocused: Bool
    @State private var jobID: ToolJob.ID
    @State private var isAsking = false
    /// Opened on a question, so leaving this file goes on to the next one.
    @State private var startedAsking = false
    @State private var loaded: Loaded?
    @State private var compareWith: VersionCardKey?
    @State private var lastTried: VersionCardKey?
    @State private var pressed: Pressed?
    @State private var isForEveryScan = false
    @State private var couldNotOpen = false
    @State private var geometry = CompareGeometry()
    @State private var page = 0
    @State private var pageCount = 1
    @State private var stage = CompareViewer.Stage()
    /// Kept as it was while the screen closes.
    @State private var isLeaving = false

    init(model: QueueViewModel, jobID: ToolJob.ID, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _jobID = State(initialValue: jobID)
    }

    private var job: ToolJob? { model.jobs.first { $0.id == jobID } }

    private var sides: CompareSides? {
        guard let loaded else { return nil }
        let isSwitching = model.switchesInFlight.contains(jobID)
        var remaking: Double?
        if isSwitching, !model.isRunning, case .running(let fraction) = job?.state { remaking = fraction }
        return CompareSides(CompareSides.Situation(
            isAsking: isAsking, facts: loaded.facts, originalBytes: loaded.originalBytes,
            originalBytesNow: loaded.stamps[.originalReference]?.size,
            searchable: loaded.searchable, compareWith: compareWith,
            isFinishedFileThere: loaded.isThere, isRunning: model.isRunning,
            isSwitching: isSwitching || pressed != nil, isUpdating: model.isUpdatingNow,
            remaking: remaking))
    }

    var body: some View {
        let sides = self.sides
        VStack(spacing: 0) {
            header
            if let sides, let loaded {
                if !sides.choices.isEmpty { pickers(sides) }
                Divider()
                CompareViewer(left: source(sides.left, loaded), right: source(sides.right, loaded),
                              page: page, lineLabel: sides.lineLabel, password: model.password(for: jobID),
                              geometry: $geometry,
                              pageCount: $pageCount, stage: $stage)
                    .id(jobID)
                Divider()
                if let notice { alert(notice) }
                HStack(spacing: 0) {
                    column(sides.left)
                    Theme.Colors.sep.frame(width: 1)
                    column(sides.right)
                }
                .fixedSize(horizontal: false, vertical: true)
                Divider()
                footer(sides, loaded)
            } else {
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.surface)
        .background(pageKeys)
        .allowsHitTesting(!isLeaving)
        .onAppear { show(jobID, isFirst: true) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            load()
        }
        // Compared in memory only: the facts themselves are read from the disk in `load`.
        .onChange(of: job.flatMap { model.versions(for: $0) }) { load() }
        .onChange(of: model.isRunning) { load() }
        .onChange(of: model.switchesInFlight.contains(jobID)) { _, isHeld in
            if !isHeld, pressed != nil { settle() } else { load() }
        }
        // Another version to compare with may have fewer pages than the one before.
        .onChange(of: pageCount) { if page >= pageCount { turn(to: pageCount - 1) } }
        // Answered or withdrawn by something other than a press here.
        .onChange(of: model.isScanUnanswered(jobID)) { _, isUnanswered in
            if isAsking, !isUnanswered, pressed == nil { advance() }
        }
        // In front of whatever Escape the presenter registers.
        .escapeToDismiss(depth: .popover) { isAsking ? decideLater() : advance() }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: Theme.Spacing.medium) {
            VStack(alignment: .leading, spacing: 1) {
                Text(isAsking ? "Which one do you want to keep?" : "Change version")
                    .themeFont(.sheetTitle).foregroundStyle(Theme.Colors.text)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
                HStack(spacing: 6) {
                    Text(loaded?.name ?? "")
                        .lineLimit(1).truncationMode(.middle)
                        .help(loaded?.name ?? "")
                    Text(CompareSides.status(
                        more: isAsking ? model.waitingScans.filter { $0 != jobID }.count : 0,
                        progress: model.isRunning ? model.runProgress : nil))
                        .lineLimit(1).fixedSize()
                }
                .font(Theme.Typography.body13.font)
                .monospacedDigit()
                .foregroundStyle(Theme.Colors.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            tools
            SecondaryButton(title: isAsking ? "Decide later" : "Done") {
                isAsking ? decideLater() : advance()
            }
            // Return must not answer a question.
            .keyboardShortcut(isAsking ? nil : .defaultAction)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var tools: some View {
        HStack(spacing: 4) {
            if pageCount > 1 {
                tool("chevron.left", "Previous page", isEnabled: page > 0) { turn(to: page - 1) }
                Text("Page \(page + 1) of \(pageCount)")
                    .themeFont(.body13).foregroundStyle(Theme.Colors.textSecondary)
                tool("chevron.right", "Next page", isEnabled: page < pageCount - 1) { turn(to: page + 1) }
                Spacer().frame(width: Theme.Spacing.medium)
            }
            tool("minus", "Zoom out") { zoom(by: 1 / CompareGeometry.zoomStep) }
            tool("plus", "Zoom in") { zoom(by: CompareGeometry.zoomStep) }
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Page view")
    }

    private func tool(_ symbol: String, _ label: String, isEnabled: Bool = true,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isEnabled ? Theme.Colors.textSecondary : Theme.Colors.textTertiary)
                .opacity(isEnabled ? 1 : 0.5)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(MotionButtonStyle(hoverOpacity: Theme.Motion.linkHoverOpacity))
        .clearsClickFocus()
        .disabled(!isEnabled)
        .help(label)
        .accessibilityLabel(label)
    }

    private func pickers(_ sides: CompareSides) -> some View {
        HStack(spacing: 6) {
            Text("Compare with")
                .themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
                .padding(.trailing, 4)
            ForEach(sides.choices, id: \.key) { choice in
                Button { compareWith = choice.key } label: {
                    Text(choice.title).themeFont(.microBold)
                        .foregroundStyle(choice.isSelected ? Theme.Colors.surface : Theme.Colors.text)
                        .lineLimit(1)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(choice.isSelected ? Theme.Colors.text : Theme.Colors.fill, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(MotionButtonStyle())
                .clearsClickFocus()
                .disabled(sides.right.progress != nil)
                .accessibilityAddTraits(choice.isSelected ? [.isSelected] : [])
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 0, leading: 24, bottom: 12, trailing: 24))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Compare with")
    }

    private func source(_ side: CompareSides.Side, _ loaded: Loaded) -> CompareViewer.Source {
        let url = loaded.facts.first { $0.key == side.key }?.version.url ?? loaded.originalURL
        return CompareViewer.Source(url: url, stamp: loaded.stamps[side.key],
                                    problem: side.pageProblem, tag: side.tag)
    }

    // MARK: under the page

    private struct Notice {
        let text: String
        let button: String?
        let action: () -> Void
    }

    /// A file that has moved, or else what the row says about the file.
    private var notice: Notice? {
        if loaded?.isThere == false {
            return Notice(text: CompareSides.movedNotice, button: "Look again", action: load)
        }
        guard let text = model.recompressErrors[jobID] else { return nil }
        guard let lastTried, pressed == nil, model.noteIsFailure(jobID), !model.isRunning else {
            return Notice(text: text, button: nil, action: {})
        }
        return Notice(text: text, button: "Try again") { isAsking ? keep(lastTried) : use(lastTried) }
    }

    private func alert(_ notice: Notice) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Theme.Colors.danger)
                .accessibilityHidden(true)
            Text(notice.text).themeFont(.body13).foregroundStyle(Theme.Colors.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let button = notice.button { SecondaryButton(title: button, action: notice.action) }
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        .background(Theme.Colors.danger.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
        .padding(EdgeInsets(top: 12, leading: 24, bottom: 0, trailing: 24))
    }

    private func column(_ side: CompareSides.Side) -> some View {
        HStack(spacing: Theme.Spacing.medium) {
            VStack(alignment: .leading, spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) { heading(side); figures(side) }
                    VStack(alignment: .leading, spacing: 1) { heading(side); figures(side) }
                }
                // The bar takes the words' place: a taller column would move the page above it.
                Text(side.detail).themeFont(.meta).foregroundStyle(Theme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(side.progress == nil ? 1 : 0)
                    .overlay(alignment: .leading) {
                        if let progress = side.progress {
                            HStack(spacing: Theme.Spacing.small) {
                                CapsuleProgressBar(fraction: progress)
                                // A run has its own Cancel, and this one would end both.
                                if !model.isRunning {
                                    LinkButton(title: "Cancel", compact: true) { model.cancel() }
                                }
                            }
                        }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let title = side.buttonTitle {
                PrimaryButton(title: title, isEnabled: side.isButtonEnabled) {
                    isAsking ? keep(side.key) : use(side.key)
                }
                .fixedSize()
                .accessibilityHint(side.isButtonEnabled ? "" : side.detail)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(side.heading)
    }

    private func heading(_ side: CompareSides.Side) -> some View {
        Text(side.heading).themeFont(.rowName).foregroundStyle(Theme.Colors.text).lineLimit(1)
    }

    private func figures(_ side: CompareSides.Side) -> some View {
        (Text(side.size).themeFont(.bodyStrong).foregroundStyle(Theme.Colors.text)
            + Text(side.change.isEmpty ? "" : " · \(side.change)")
            .themeFont(.body13).foregroundStyle(Theme.Colors.textTertiary))
            .lineLimit(1)
    }

    private func footer(_ sides: CompareSides, _ loaded: Loaded) -> some View {
        HStack(spacing: Theme.Spacing.medium) {
            if isAsking {
                Toggle(isOn: $isForEveryScan) {
                    Text("Do this for every colour scan from now on")
                        .themeFont(.body13).foregroundStyle(Theme.Colors.text)
                }
                .toggleStyle(.checkbox)
                .clearsClickFocus()
            } else {
                Text("Other versions are kept until you quit Toolbox.")
                    .themeFont(.meta).foregroundStyle(Theme.Colors.textTertiary)
            }
            Spacer(minLength: Theme.Spacing.small)
            if couldNotOpen {
                Text("Couldn’t open them. Try again.")
                    .themeFont(.meta).foregroundStyle(Theme.Colors.danger)
            }
            let both = [sides.left, sides.right]
            if both.allSatisfy({ $0.pageProblem == nil }) {
                LinkButton(title: "Open both in Preview") {
                    // Each copy takes the name its side has on the page.
                    let versions = loaded.facts.compactMap { fact in
                        both.first { $0.key == fact.key }.map { (key: fact.key, version: fact.version, name: $0.tag) }
                    }
                    Task { couldNotOpen = !(await VersionPreview.open(versions, of: loaded.originalURL)) }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
        .frame(minHeight: 42)
    }

    /// The keys that work wherever the focus is, on buttons nobody sees.
    private var pageKeys: some View {
        Group {
            Button("Move the line left") { geometry.moveLine(to: geometry.line - CompareGeometry.lineStep) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Move the line right") { geometry.moveLine(to: geometry.line + CompareGeometry.lineStep) }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("Move up the page") { pan(by: Self.panStep) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("Move down the page") { pan(by: -Self.panStep) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("Previous page") { turn(to: page - 1) }
                .keyboardShortcut(.pageUp, modifiers: [])
                .disabled(page == 0)
            Button("Next page") { turn(to: page + 1) }
                .keyboardShortcut(.pageDown, modifiers: [])
                .disabled(page >= pageCount - 1)
            Button("Zoom in") { zoom(by: CompareGeometry.zoomStep) }
                .keyboardShortcut("+")
            // The same key without Shift.
            Button("Zoom in") { zoom(by: CompareGeometry.zoomStep) }
                .keyboardShortcut("=")
            Button("Zoom out") { zoom(by: 1 / CompareGeometry.zoomStep) }
                .keyboardShortcut("-")
        }
        .focusable(false)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: moving about

    private func show(_ id: ToolJob.ID, isFirst: Bool = false) {
        jobID = id
        isAsking = model.isScanUnanswered(id)
        if isFirst { startedAsking = isAsking }
        loaded = nil
        compareWith = nil
        lastTried = nil
        pressed = nil
        isForEveryScan = false
        couldNotOpen = false
        geometry = CompareGeometry()
        page = 0
        pageCount = 1
        load()
        isTitleFocused = true
        // The title's words are the same for the next scan, so its name is said. `load` may have
        // moved on again, and said that one.
        if !isFirst, jobID == id, !isLeaving, let name = loaded?.name {
            AccessibilityNotification.Announcement(Self.nextScanAnnouncement(name)).post()
        }
    }

    static func nextScanAnnouncement(_ name: String) -> AttributedString {
        var words = AttributedString("Next scan: \(name)")
        // Focus moves to the title in the same breath, and would cut a plain announcement off.
        words.accessibilitySpeechAnnouncementPriority = .high
        return words
    }

    /// Reads the facts again, from the queue and the disk.
    private func load() {
        guard !isLeaving else { return }
        // A file cleared from the list, or one whose versions can no longer be offered.
        guard let job, let row = model.versions(for: job) else { return advance() }
        let facts = model.versionFacts(for: job)
        loaded = Loaded(
            name: job.url.lastPathComponent, originalURL: job.url, originalBytes: row.originalBytes,
            searchable: row.searchableByCard, facts: facts, isThere: model.isFinishedFileThere(job.id),
            stamps: Dictionary(uniqueKeysWithValues: facts.compactMap { fact in
                FileStamp(fact.version.url).map { (fact.key, $0) }
            }))
        // A press that left no pair is seen to when it is over.
        if sides == nil, !(isAsking && pressed != nil) { advance() }
    }

    private func turn(to new: Int) {
        page = new
        geometry.showTop()
    }

    private func zoom(by factor: CGFloat) {
        geometry.zoom(by: factor, page: stage.page, in: stage.viewport)
    }

    /// Down the screen for a positive distance, which shows what is higher up the page.
    private func pan(by distance: CGFloat) {
        geometry.pan(by: CGSize(width: 0, height: distance), page: stage.page, in: stage.viewport)
    }

    private func decideLater() {
        guard !isLeaving else { return }
        model.postponeScan(jobID)
        advance()
    }

    /// On to the next scan that is waiting, or away.
    private func advance() {
        guard !isLeaving else { return }
        if startedAsking, let next = model.waitingScans.first(where: { $0 != jobID }) {
            show(next)
        } else {
            leave()
        }
    }

    private func leave() {
        guard !isLeaving else { return }
        isLeaving = true
        onClose()
    }

    // MARK: choosing

    /// The answer to a scan's question.
    private func keep(_ key: VersionCardKey) {
        guard pressed == nil, let fact = loaded?.facts.first(where: { $0.key == key }) else { return }
        let id = jobID
        let kind = fact.version.variant
        let preference: ScanPreference? = isForEveryScan ? (kind == .mrc ? .sharpText : .realPaper) : nil
        // A version that has gone is made again by the switch itself.
        if key != .shipped, fact.state != .held { return use(key, preference: preference) }
        guard model.isFinishedFileThere(id) else { return load() }
        // The row is being read or re-run: the answer waits for that, and nobody need watch.
        let waitsItsTurn = model.switchesInFlight.contains(id)
        lastTried = key
        pressed = Pressed(note: model.recompressErrors[id], shipped: nil, kind: kind)
        let answer = Task { [model] in
            await model.resolveConsent(id, keeping: kind)
            if let preference { await model.setScanPreference(preference, announcing: true) }
        }
        if waitsItsTurn { return advance() }
        Task {
            await answer.value
            if jobID == id { settle() }
        }
    }

    /// Another version put in use.
    private func use(_ key: VersionCardKey, preference: ScanPreference? = nil) {
        guard pressed == nil, let job else { return }
        guard model.isFinishedFileThere(job.id) else { return load() }
        lastTried = key
        pressed = Pressed(note: model.recompressErrors[job.id],
                          shipped: model.versions(for: job)?.shipped, preference: preference)
        Task {
            await model.useCardIfStillSaved(key, for: job)
            // A version being made again is seen through when the row is let go.
            if jobID == job.id, !model.switchesInFlight.contains(job.id) { settle() }
        }
    }

    /// The switch is over: go on where it did what was asked and has nothing to add, and otherwise
    /// stay with what the row says.
    private func settle() {
        guard let pressed, !isLeaving else { return }
        self.pressed = nil
        let shipped = job.flatMap { model.versions(for: $0)?.shipped }
        let isDone = pressed.kind.map { shipped?.variant == $0 } ?? (shipped != pressed.shipped)
        if isDone, let preference = pressed.preference {
            Task { [model] in await model.setScanPreference(preference, announcing: true) }
        }
        let isAnswered = !model.isScanUnanswered(jobID)
        let note = model.recompressErrors[jobID]
        if isDone, isAnswered, note == nil || note == pressed.note { return advance() }
        // The question has had its answer, so what is left is a change of version.
        if isAsking, isAnswered {
            isAsking = false
            compareWith = lastTried
        }
        load()
    }
}

#Preview("CompareView") {
    CompareView(model: QueueViewModel(engine: nil), jobID: UUID(), onClose: {})
        .frame(width: 900, height: 608)
}
