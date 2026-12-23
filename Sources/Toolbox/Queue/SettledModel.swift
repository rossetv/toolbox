// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import Foundation

extension QueueViewModel {
    /// Worked out once per change however many views read it.
    var settled: SettledList { SettledCache.shared.list(for: self) }

    func standing(of job: ToolJob) -> RowStanding {
        let standing = recordedStanding(of: job)
        // With nothing finished, a stopped run's rows are simply ready again.
        guard standing == .notStarted,
              !jobs.contains(where: { if case .done = $0.state { true } else { false } }) else { return standing }
        return .ready
    }

    /// The new file the row points at, or nil when there is none.
    func deliveredURL(for job: ToolJob) -> URL? {
        switch job.state {
        case .done, .running: return versions(for: job)?.shipped?.url ?? job.resultURL
        case .queued, .analysing, .failed: return nil
        }
    }

    func skipAllBlocked() {
        for job in jobs where standing(of: job) == .blocked { setSkipped(true, for: job.id) }
    }

    func tryAgain(_ id: ToolJob.ID) {
        // A row that lost a switch: starting it afresh would discard
        // the files its message points to.
        guard let job = jobs.first(where: { $0.id == id }), case .failed = job.state,
              switchFailures[id] == nil else { return }
        locate(id, at: job.url)
    }

    func locate(_ id: ToolJob.ID, at url: URL) {
        guard jobs.contains(where: { $0.id == id }) else { return }
        startAgain([(id, url)])
    }

    /// Begins each row afresh on its file.
    func startAgain(_ rows: [(id: ToolJob.ID, url: URL)]) {
        guard !isRunning, !rows.isEmpty else { return }
        // In a list that has not run yet, the run is the person's to start.
        let hasRun = jobs.contains {
            switch $0.state {
            case .done, .failed: true
            case .queued, .analysing, .running: false
            }
        }
        for row in rows {
            QueueByteFormat.forgetSize(of: row.id)
            rebind(row.id, to: row.url)
        }
        // Start runs everything that waits, so it is pressed here only when this is all there is.
        if hasRun, healthyQueuedCount == rows.count, armedCount == 0, !jobs.contains(where: isUnread) {
            compress()
        }
    }

    fileprivate func makeSettledList() -> SettledList {
        SettledList(files: jobs.map(settledFile), seconds: lastRunSeconds, canStart: canStart,
                    armed: armedCount, startTitle: QueueFooterView.startTitle(model: self),
                    readyNote: QueueFooterView.readySubline(model: self))
    }

    private func recordedStanding(of job: ToolJob) -> RowStanding {
        switch job.state {
        case .queued, .analysing:
            if skippedRows.contains(job.id) { return .skipped }
            if inspections[job.id]?.problem != nil { return .blocked }
            return stoppedRows.contains(job.id) ? .notStarted : .ready
        case .running:
            return .switching
        case .failed:
            return skippedRows.contains(job.id) ? .skipped : .blocked
        case .done(let outcome):
            if switchesInFlight.contains(job.id) { return .switching }
            // Only while it is still waiting: it may have been unticked since. Ahead of a question,
            // so that the row still counts as not redone.
            if stoppedRedos[job.id] != nil, case .armed = recompressState(for: job) { return .notRedone }
            if isScanUnanswered(job.id) { return .question }
            if recompressErrors[job.id] != nil { return .note }
            let searchable = versions(for: job)?.searchableByCard[.shipped]
            if isUnread(job) { return .notRead }
            // False means text was wanted and the file in use has none.
            if searchable == false || (outcome.isDegraded && searchable != true) { return .note }
            guard deliveredURL(for: job) != nil else { return .same }
            if versions(for: job)?.shipped?.lacksFormFields == true { return .note }
            // Asked to make it smaller and it came out bigger. Text alone always adds a little.
            let sizes = displayedSizes(for: job) ?? (outcome.originalBytes, outcome.finalBytes)
            return outcome.compress != nil && sizes.after > sizes.before ? .note : .done
        }
    }

    private func settledFile(_ job: ToolJob) -> SettledList.File {
        var file = SettledList.File(id: job.id, standing: recordedStanding(of: job), source: job.url)
        file.hasNote = noteIsFailure(job.id)
        file.readQueued = queuedReads.contains(job.id)
        file.hasQuestion = isScanUnanswered(job.id)
        switch job.state {
        case .queued, .analysing:
            file.problem = inspections[job.id]?.problem
            file.awaitsPassword = file.problem == .locked
            file.originalBytes = QueueByteFormat.size(of: job)
            if file.standing == .ready || file.standing == .notStarted {
                if effectiveVerbs(for: job.id).compress {
                    file.claim = forecast(for: job, at: effectivePreset(for: job.id))
                    file.isSizeNotKnown = file.claim == nil && !isPricing(job.id)
                        && analysis(for: job)?.isFinal == true
                }
            }
        case .running, .done:
            let row = versions(for: job)
            file.delivered = deliveredURL(for: job)
            if let shipped = row?.shipped { file.compressed = shipped.variant != .original }
            file.madeSearchable = Self.madeSearchable(row)
            var sizes = displayedSizes(for: job)
            // A row being switched reads as running; the store still has its sizes.
            if case .done(let outcome) = job.state {
                sizes = sizes ?? (outcome.originalBytes, outcome.finalBytes)
                // A rescued row (text added, compression failed) has no entry in the store.
                if row == nil, case .added = outcome.ocr { file.madeSearchable = true }
                file.alreadySearchable = outcome.compress == nil && outcome.ocr == .alreadySearchable
            }
            file.originalBytes = sizes?.before
            file.deliveredBytes = sizes?.after
            if let run = qualityRun, let standing = qualityStanding(of: job.id) {
                file.change = .init(target: run.target, standing: standing, bytesBefore: run.before[job.id]?.bytes)
            }
        case .failed(let message):
            file.originalBytes = QueueByteFormat.size(of: job)
            file.problem = RowProblem.fromRunTimeFailure(message)
            file.awaitsPassword = file.problem == .locked
            file.lost = switchFailures[job.id] != nil
            file.offersRetry = file.problem == .notAllowed
        }
        return file
    }
}

/// Holds the last `SettledList` until the model says it is about to change.
@MainActor
private final class SettledCache {
    static let shared = SettledCache()

    private weak var model: QueueViewModel?
    private var list: SettledList?
    /// The updater changes the start button's words without the model publishing anything.
    private var wasUpdating = false
    private var watch: AnyCancellable?

    func list(for model: QueueViewModel) -> SettledList {
        if model !== self.model {
            self.model = model
            list = nil
            watch = model.objectWillChange.sink { [weak self] _ in self?.list = nil }
        }
        if let list, wasUpdating == model.isUpdatingNow { return list }
        let made = model.makeSettledList()
        list = made
        wasUpdating = model.isUpdatingNow
        return made
    }
}
