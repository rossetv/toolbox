// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import CoreGraphics
import Foundation
import PDFKit

/// Drives the unified queue (spec §6.1): owns the `ToolQueue`, the verb set (Compress / OCR) and
/// its options, the selected preset/output folder, the per-row overrides, and the engines. It
/// mirrors the queue's jobs so the view re-renders on state changes. Every queued file gets a
/// time-boxed `CompressEstimator` prediction, shown until the real run overtakes it with live
/// progress and a real before/after (both driven by `ToolQueue`'s own `JobState`).
///
/// `ToolQueue.jobs` is the source of truth for lifecycle state (queued/running/done/failed);
/// this view model never mutates it. Instead it publishes its own `jobs` — value-copies of the
/// queue's jobs with the locally-tracked estimate (and an `.analysing` overlay while that
/// estimate is in flight) merged in — so the estimate/analysing bookkeeping stays entirely on
/// this side of the shared `ToolQueue` contract.
///
/// Delivery names are reserved when a file is ADDED, not at run start (spec §6.5) — that is what
/// makes drag-during-run safe, and it is why `ToolQueue.add` no longer needs its own guard.
@MainActor
final class QueueViewModel: ObservableObject {
    @Published var preset: CompressPreset = .balanced {
        didSet {
            guard preset != oldValue else { return }
            // Changing preset is the user saying "never mind that one, what about this?" — a
            // message about the previous target is now stale. Until they do, it stands, ARMED ROW
            // OR NOT: a failed attempt leaves the row armed at the same preset, and suppressing
            // the message there would mean an explicit button press failed silently.
            recompressErrors = [:]
            restingRows = []
            forgetReplacedSettingsForAnotherQuality()
            forgetStopsForAnotherQuality()
            // Cleared BEFORE the reestimate, which is the only republish this observer needs:
            // `reestimatePendingJobs()`'s whole body is `publishJobs()`, so a trailing call would
            // publish the same state twice.
            reestimatePendingJobs()
        }
    }
    @Published var outputFolder: URL? {
        didSet {
            guard outputFolder != oldValue else { return }
            invalidateReservations()
        }
    }

    // MARK: the verb set (spec §6.1)

    /// The batch verbs. At least one on ⇒ Start enabled; zero ⇒ `canStart` refuses (the chip UI
    /// enforces the same floor visually).
    @Published var compressOn = true {
        didSet {
            guard compressOn != oldValue else { return }
            invalidateReservations()
        }
    }
    @Published var ocrOn = false {
        didSet {
            guard ocrOn != oldValue else { return }
            invalidateReservations()
        }
    }
    /// Language and accuracy for the OCR leg, clamped on write — see `clampingAccuracy`.
    @Published var ocrOptions = OCROptions() {
        didSet {
            let clamped = Self.clampingAccuracy(ocrOptions)
            // Terminates after one extra pass: the clamped value is its own fixed point, so the
            // re-entrant `didSet` this triggers takes the `else` branch and stops.
            if clamped != ocrOptions { ocrOptions = clamped }
        }
    }

    /// Per-row overrides of the batch settings (spec §6.1). Sparse: a row with nothing overridden
    /// has no entry at all, which is the state "Reset override" restores.
    @Published private(set) var overrides: [ToolJob.ID: RowOverride] = [:]
    /// What add-time inspection found per row (spec §6.6).
    @Published private(set) var inspections: [ToolJob.ID: RowInspection] = [:]
    /// Rows the user has skipped on the Problems screen: excluded from the run and from
    /// `canStart`'s healthy count, but left in the list.
    @Published private(set) var skippedRows: Set<ToolJob.ID> = []
    /// Finished rows a change of quality left out or failed on. Start leaves them alone too, until
    /// the batch's quality changes or the row is given one of its own.
    private var restingRows: Set<ToolJob.ID> = []
    /// Files with a quality of their own that a change of quality stands in for, until the batch's
    /// quality changes. The setting is cleared only once the file has been made.
    private var replacedSettings: [ToolJob.ID: CompressPreset] = [:]
    /// The last change of quality, until an ordinary run begins.
    @Published private(set) var qualityRun: QualityRun?
    /// Rows a change of quality failed on, each with the quality it was for.
    @Published private(set) var failedChanges: [ToolJob.ID: CompressPreset] = [:]
    /// Versions kept from earlier are being put back, ahead of the run for the other files.
    /// `cancel()` stops this too.
    private(set) var isPuttingKeptVersionsBack = false
    /// The files the run after them is to make again, while they are.
    private(set) var waitingToBeRemade: Set<ToolJob.ID> = []
    /// Cancelled while they were: no file not yet reached is changed.
    private var isChangeStopped = false
    private typealias Change = (id: ToolJob.ID, target: CompressPreset)

    // MARK: the scan-rebuild consent queue (spec §7 Scan choice)

    /// Rows whose scan came out two ways and are waiting for the user's choice, oldest first. Each
    /// entry arrives as its own file's delivery completes, mid-run (spec §7), so the scans can be
    /// chosen between while the rest are still being compressed.
    @Published private(set) var pendingConsents: [ToolJob.ID] = []

    /// The waiting questions the person has put off: the rows still offer them.
    @Published private(set) var postponedScans: Set<ToolJob.ID> = []

    /// The waiting questions with a version gone from the disk when it was last looked at.
    @Published private var scansMissingAVersion: Set<ToolJob.ID> = []
    /// Rows whose question the person has answered, until that answer has taken effect.
    private var answersUnderWay: Set<ToolJob.ID> = []
    /// Rows a saved preference is switching.
    private var settlingByPreference: Set<ToolJob.ID> = []

    /// What a scan that came out two ways keeps, remembered between launches. Choose with
    /// `setScanPreference`, which also answers the questions already waiting.
    @Published private(set) var scanPreference: ScanPreference {
        didSet {
            scanPreference.save(to: defaults)
            if oldValue != scanPreference { priceScansAgain() }
        }
    }

    private let defaults: UserDefaults
    /// Set when every scan is chosen for along with an answer, and dropped once something newer
    /// has been done.
    @Published private(set) var scanNotice: ScanNotice?

    @Published private(set) var jobs: [ToolJob] = []
    @Published private(set) var isRunning = false {
        didSet { updateActivity() }
    }
    @Published private(set) var loadError: String?
    /// Says that files which are not PDFs were left out of what was just added; it goes by itself.
    @Published private(set) var notPDFNotice: String?
    /// Goes up each time the line is said anew, so that the same words twice can be said twice.
    @Published private(set) var notPDFRejections = 0
    var noticeDuration = Duration.seconds(5)
    /// Calls to `add` closer together than this are one addition, as a drop hands its files over
    /// one at a time.
    var additionGap = Duration.seconds(1)
    private var arrivals = (taken: 0, leftOut: 0)
    private var lastArrival = ContinuousClock.now
    private var noticeTask: Task<Void, Never>?
    /// Asks the person for a folder. Tests replace it, as they must show no panel.
    var pickFolder: @MainActor (_ message: String, _ prompt: String) -> URL? = FilePicker.chooseFolder
    /// Rows whose new file was refused by the folder it was meant for, and which folder that was.
    private var refusedByFolder: [ToolJob.ID: String] = [:]
    /// Why compressing was refused, for a row that asked for text too.
    private(set) var attachmentRefusals: [ToolJob.ID: String] = [:]
    /// Rows whose delivered or parked files are being moved or written: a switch (the R10 re-run
    /// and every plain instant swap), a read added later, a re-run's commit. Membership is
    /// the re-entrancy/mutual-exclusion guard (`useVersion`, `compress`, `clearList`); only
    /// `rerunProgress` drives the busy overlay.
    @Published private(set) var switchesInFlight: Set<ToolJob.ID> = []
    /// Work waiting its turn at a row's files, oldest first.
    private var switchWaiters: [ToolJob.ID: [CheckedContinuation<Void, Never>]] = [:]

    let queue = ToolQueue()
    var isKeepingAwake: Bool { activity != nil }
    private var activity: NSObjectProtocol?
    private let engine: (any Compressing)?
    /// The OCR seam (spec §6.1's absorbed `OCRViewModel`). Injected here so the job body's OCR leg
    /// can be stubbed exactly as the compress leg is; the leg itself is the single-pass task's.
    private let ocrEngine: (any OCRing)?
    private let estimator: CompressEstimator
    private let store: RunnerUpStore
    /// The recent-batches history (spec §6.9). Exposed (not `private`) — `QueueView` holds it as
    /// an `@ObservedObject` of its own (a nested `ObservableObject`'s changes do not propagate
    /// through this view model's own `objectWillChange`), and `RecentBatchesSheet` reads it the
    /// same way. Constructed once, here, and never a second instance.
    let history: HistoryStore
    /// The display authority for every row's versions (R14). Owns the preset each version was
    /// produced at, so a later batch can never rewrite a finished row's preset, and it is the only
    /// path that discards a parked file.
    private let versionStore: VersionStore
    private var cancellable: AnyCancellable?
    /// Whether `SelfUpdater` is mid-swap (spec §6.10's mutual exclusion, the other direction from
    /// `isBusy`): a batch started AFTER the update begins would have `gs` yanked from under it and
    /// the run killed unannounced. Wired from `updater.phase`'s active states in `RootView`;
    /// defaults closed so every other construction site (tests, previews) is unaffected.
    private let isUpdating: () -> Bool
    /// How much the run works at once.
    let lanes: Int

    /// The preset each in-flight queue job was dispatched at, consumed once when the job's outcome
    /// is ingested into the store. Not display state — the store owns that.
    private var pendingPresets: [ToolJob.ID: CompressPreset] = [:]
    /// What each of a row's files can honestly claim, as the OCR leg found out, held until the
    /// row's versions have been RECORDED: `VersionStore.record` replaces a row wholesale, so a flag
    /// written from the job body would be thrown away by the ingest that follows it. Consumed with
    /// `pendingPresets`, and absent for a row whose OCR leg never ran — which is exactly the state
    /// "no searchability claim in either direction" (spec §6.4).
    private var pendingSearchable: [ToolJob.ID: [VersionCardKey: Bool]] = [:]
    /// Whether a lost version is being made again, which can be cancelled like a run.
    var isRebuildingVersion: Bool { !rerunProgress.isEmpty }
    /// Progress fraction for a job in the R10 re-run path, overlaid onto its published state.
    private var rerunProgress: [ToolJob.ID: Double] = [:] {
        didSet {
            if rerunProgress.isEmpty, !isRunning { isStopping = false }
            updateActivity()
        }
    }
    /// MRC reports produced by an R10 re-run (spec §6's debugging record), overlaid onto the
    /// published job since the re-run bypasses `ToolQueue.run` and never touches `queue.jobs`.
    private var rerunReports: [ToolJob.ID: MRCDocumentReport] = [:]
    /// Rows whose switch could not be honoured, with the message the row shows in place of its
    /// outcome. A row with a retained runner-up states in its capsule which version is on disk and
    /// how big it is; when that claim can no longer be backed — the delivered file is gone, or the
    /// swap left it parked under a hidden name — the row must say so rather than keep labelling a
    /// file that is not there (the stale-label bug class: heavy content under "Normal compression"
    /// and gs's bytes).
    private(set) var switchFailures: [ToolJob.ID: String] = [:]
    /// Every name one row owns. Queue-lifetime (spec §6.5): reserved when the file is ADDED,
    /// recomputed when a mutable input changes while idle, released when the row leaves the queue.
    private struct Reservation: Equatable {
        /// Where this row's single delivered file will land. Optional because a row can ship
        /// nothing at all — the rescue's no-delivery outcomes release it mid-run.
        var delivered: URL?
        /// The runner-up name, reserved only for a row whose compress leg could retain a second
        /// variant. Only a job that actually retains one writes the file; the rest just hold it.
        var alternate: URL?
    }
    private var reservations: [ToolJob.ID: Reservation] = [:]
    /// Names that work in flight will write to and that no row's record shows yet. A file can be
    /// added at any moment, so a name held only by the work itself would be given out twice.
    private var heldNames: Set<String> = []

    /// The batch settings a run locks at its start (spec §6.5). Non-nil for exactly the duration
    /// of a run: every one of that run's jobs — the ones added while it is live included — reads
    /// its destination, verbs and preset from here, so settings the user moves mid-run cannot
    /// retarget work already in flight.
    private struct RunSettings: Equatable {
        let preset: CompressPreset
        let compressOn: Bool
        let ocrOn: Bool
        let folder: URL?
    }
    private var lockedRun: RunSettings?

    /// The settings in force right now: the run's lock while one is in flight, the live values
    /// otherwise. Deliberately one accessor rather than two paths — arming already stands down for
    /// the duration of a run (`recompressState`'s `!isRunning` guard), so the lock cannot distort
    /// anything the user can still act on.
    private var activeSettings: RunSettings {
        lockedRun ?? RunSettings(preset: preset, compressOn: compressOn,
                                 ocrOn: ocrOn, folder: outputFolder)
    }

    /// A recompress attempt that came back with no saving. Dies with the row (Clear finished /
    /// remove) and with the session; never persisted.
    ///
    /// Keyed by the row's effective preset AND its verb set (spec §6.1): a no-gain compress says
    /// nothing about a run that also reads the text, so a verb change must re-open the row rather
    /// than leave it wearing a verdict a different run produced.
    private struct FutileAttempt: Hashable {
        let id: ToolJob.ID
        let preset: CompressPreset
        let compress: Bool
        let ocr: Bool
    }
    private var futileAttempts: Set<FutileAttempt> = []

    private func futileKey(_ id: ToolJob.ID, at preset: CompressPreset) -> FutileAttempt {
        let verbs = effectiveVerbs(for: id)
        return FutileAttempt(id: id, preset: preset, compress: verbs.compress, ocr: verbs.ocr)
    }

    /// Whether `id` already came back with no saving at `preset` under its current verb set — the
    /// same closed-set check `recompressState` itself makes, exposed so a caller pricing a
    /// quality that is not the chosen one can treat that row as unchanged too, rather than
    /// re-predicting a number the row already proved wrong.
    func isFutileAttempt(_ id: ToolJob.ID, at preset: CompressPreset) -> Bool {
        futileAttempts.contains(futileKey(id, at: preset))
    }
    /// Per-row messages that must NOT replace the row's result — the row keeps its result and its
    /// versions and carries the message beside them. Distinct from `switchFailures`, which puts the
    /// row into `.failed` precisely because that row can no longer back what it was claiming.
    @Published private(set) var recompressErrors: [ToolJob.ID: String] = [:]
    /// The notes above that say which version was kept, as they were written. A switch that lands
    /// clears these and leaves every other note to be read.
    private var keptVersionNotes: [ToolJob.ID: String] = [:]
    /// The notes that name the new file a row moved to, which later notes are added to.
    private(set) var movedNotes: [ToolJob.ID: String] = [:]

    /// One armed row's fully-allocated recompress: where it reads from, what it writes into, and
    /// the two cache slots its result may claim. Every path here comes from the up-front serial
    /// reservation pass — nothing is allocated once the concurrent work has started (R11).
    private struct RecompressPlan {
        let id: ToolJob.ID
        let url: URL
        let target: CompressPreset
        /// Where the result is delivered: the row's EXISTING result path, or — for a row that
        /// shipped nothing — a freshly reserved name from the current folder.
        let output: URL
        /// The engine never overwrites, so the result is written here and landed afterwards.
        let temp: URL
        /// The cache slot the version being replaced is parked into.
        let parked: URL
        let runnerUp: URL
    }

    /// Live progress for a row in the direct recompress path, overlaid onto the published job while
    /// `job.state` stays `.done` — the row's displayed state flips only at commit time (R8).
    private var recompressProgress: [ToolJob.ID: Double] = [:]
    /// The outcome of a row whose text was read after its own pass: the queue still holds the one
    /// that says the read was cancelled.
    private var readOutcomes: [ToolJob.ID: RowOutcome] = [:]
    /// What the original looked like when each row's own pass began, held until its versions are
    /// recorded with it.
    private var pendingSources: [ToolJob.ID: FileStamp] = [:]
    private var pendingLostFields: [ToolJob.ID: LostFields] = [:]

    // `recompressErrors` already exists (Task 4) and is reused here unchanged: deliberately NOT a
    // `.failed` state, because R12 requires the previous result to stay displayed and openable, so
    // the message rides beside the row's result instead of replacing it.

    /// The phase-2 task group's handle, so an in-flight recompress is cancelled too.
    private var recompressTask: Task<Void, Never>?
    /// The resumed reads', which run beside the other phases.
    private var readTask: Task<Void, Never>?
    /// The rebuilds of a version that has gone, so that they stop with everything else.
    private var rebuildTasks: [ToolJob.ID: Task<Void, Never>] = [:]
    /// Run-scoped cancellation flag, set by `cancel()` and cleared at the START of every run (R9).
    /// Two mechanisms cover the two windows a cancel can land in:
    /// 1. this flag + the guard before phase 2 stops the recompress phase ever STARTING after a
    ///    cancel that landed during phase 1 — `queue.run` returns normally on cancel, so without
    ///    the guard phase 2 begins as if nothing happened;
    /// 2. `recompressTask.cancel()` unwinds recompresses already in flight: it cancels the phase's
    ///    unstructured task, which propagates to its task-group children, so `Task.isCancelled` is
    ///    true inside `recompress` and its `try Task.checkCancellation()` throws before the commit.
    /// The flag is not merely a mirror of `Task.isCancelled`: `await task.value` on a
    /// non-throwing `Task` does not unwind on cancellation, so the explicit guard is load-bearing
    /// rather than decoration.
    private var runCancelled = false
    /// From Cancel until the run, or the version being made again, has unwound.
    @Published private(set) var isStopping = false
    /// Waiting rows a stopped run left behind.
    @Published private(set) var stoppedRows: Set<ToolJob.ID> = []
    /// Finished rows whose redo a stop kept from running, each with the quality it was for.
    @Published private(set) var stoppedRedos: [ToolJob.ID: CompressPreset] = [:]
    /// Rows asked to be read again, waiting for Start: nothing stopped them.
    @Published private(set) var queuedReads: Set<ToolJob.ID> = []
    private var lastRun: (seconds: Double, ids: Set<ToolJob.ID>)?
    /// How long the last run took, while it covered every finished file in the list.
    var lastRunSeconds: Double? {
        guard let lastRun, jobs.allSatisfy({
            if case .done = $0.state { lastRun.ids.contains($0.id) } else { true }
        }) else { return nil }
        return lastRun.seconds
    }
    /// Rows of the current run that have reached a terminal point. A recompress row is `.done`
    /// from beginning to end (R8), so its state cannot carry this. Task 10 reads it for the
    /// progress bar and does NOT re-declare it; this is its single declaration, placed where the
    /// first writer lives.
    private var runCompleted: Set<ToolJob.ID> = []
    /// The redone and resumed rows the run got to, and those where that work did not come off.
    /// `recompressErrors` cannot say: it also carries notes about files that were delivered.
    private var runRedoStarted: Set<ToolJob.ID> = []
    private var runRedoFailed: Set<ToolJob.ID> = []
    /// Redone and resumed rows that fell short: the queue's outcome is the first pass's.
    private var runRedoDegraded: Set<ToolJob.ID> = []
    /// Scan questions answered during the run, which the run may or may not record.
    private var runAnswered: Set<ToolJob.ID> = []
    /// Rows the run only reads, having been compressed before it.
    private var runReadOnly: Set<ToolJob.ID> = []
    /// The waiting rows this run leaves out, until one is dropped again.
    private var runSkipped: Set<ToolJob.ID> = []
    /// Rows holding a reading slot, rows whose read is over, and what the finished reads took.
    private var readingRows: Set<ToolJob.ID> = []
    private var readRows: Set<ToolJob.ID> = []
    private var readSeconds = 0.0
    private var readPages = 0.0
    /// Rows whose read was refused because their files are no longer what it needs.
    private var refusedReads: Set<ToolJob.ID> = []

    /// The rows of the run currently in flight — queued and armed alike. The progress bar's
    /// denominator: a recompress of 2 rows among 5 finished ones must open at 0%, not 60%.
    @Published private(set) var runIDs: [ToolJob.ID] = []

    /// This run's QUEUED rows. Deliberately NOT `runIDs`, which also holds the armed rows: an
    /// armed row is `.done` from beginning to end (R8), so a state-driven sweep over `runIDs`
    /// would count every armed row as finished on the first emission after the run started — a
    /// 1-queued + 1-armed run would open its bar at 50%, the exact failure `runIDs` exists to
    /// prevent. Armed rows are recorded by `recompress` itself, the only thing that knows when
    /// one has genuinely finished.
    private var runQueuedIDs: Set<ToolJob.ID> = []
    /// The input size of each row in the run: a big file is more of the work than a small one.
    private var runWeights: [ToolJob.ID: Double] = [:]

    // MARK: batch progress + ETA (spec §6.8/§7)

    /// The Working/Finished header's aggregate figures. Persists after the batch ends until the
    /// queue is cleared — `clearList()` resets it — because screen 06 reads `savedSoFarBytes`
    /// as its "N MB lighter" headline, the same figure the Working header showed live.
    @Published private(set) var batchProgress: BatchProgress?

    /// One row's active leg (spec §6.8). Compress and OCR each report their OWN raw 0...1
    /// progress; a two-leg row's per-row ring must show ONE continuous fill, never two resets, so
    /// every progress tick is mapped into a sub-range of the composed fraction `job.state`
    /// publishes — the compress leg into `[0, width]`, the OCR leg into `[width, 1]` (or the
    /// whole `[0, 1]` when a row runs only one leg).
    private enum Leg: Equatable { case compress, waitingToRead, ocr }

    /// Where a row's CURRENT leg maps into that composed fraction, and when it began. Set exactly
    /// ONCE per leg — never per tick, which would need an actor hop the engines' background-queue
    /// progress callbacks cannot legitimately take (`ToolQueue.process`'s own report closure is the
    /// sanctioned shape for that hop, and it already owns the composed value). `legLabel` and
    /// `rowETASeconds` recover the leg's own raw progress by INVERTING the published composed
    /// fraction against this span — reading the same number the ring shows, never a second one
    /// that could disagree with it.
    private struct LegSpan: Equatable {
        let leg: Leg
        /// Where this leg begins in the composed 0...1 fraction.
        let start: Double
        /// The slice of the composed range this leg owns. Always > 0 — a leg that never runs
        /// never gets a span.
        let width: Double
        let began: Date
    }
    private var legSpans: [ToolJob.ID: LegSpan] = [:]

    /// The even split a two-leg row's composed ring divides into. The exact ratio has no display
    /// consequence beyond where the visible seam falls between the two fills — every other
    /// computation reads the leg's own raw progress, recovered by inverting this same split.
    private static let compressLegWeight = 0.5

    /// This row's own wall-clock start (`runPass`'s first line) and total completed duration,
    /// recorded once — and only once — the queue reports it `.done` (never `.failed`: a failed
    /// row proves nothing about how long finishing would have taken). Renders screen 05's
    /// "finished in 12 seconds".
    private var rowStartTimes: [ToolJob.ID: Date] = [:]
    private var rowDurations: [ToolJob.ID: TimeInterval] = [:]
    /// The compress leg's OWN elapsed time, recorded when it completes — whether or not an OCR
    /// leg follows. `measuredPageRate` divides THIS by page count, never the whole row's
    /// duration: the change-quality preview re-runs compress alone, and OCR (the far slower
    /// leg) would badly over-predict its time if the two were conflated.
    private var compressLegDurations: [ToolJob.ID: TimeInterval] = [:]

    /// The row ids the current (or most recently run) batch is made of. Deliberately NOT `runIDs`:
    /// that resets to empty at the end of `compress()`'s task (see its own doc), which would make
    /// `batchProgress` vanish the instant the batch finishes instead of persisting until the queue
    /// is cleared.
    private var batchRowIDs: Set<ToolJob.ID> = []
    private var batchStartTime: Date?
    /// The ETA smoothing's own running state (`Self.smoothedETA`'s pure arithmetic), reset at
    /// every batch start. Kept here, not on `BatchProgress`, because that type must stay a plain
    /// value snapshot — the smoothing needs to persist ACROSS snapshots.
    private var etaSmoothedRate: Double?
    private var lastDisplayedETASeconds: Int?
    private var lastBatchFraction: Double?

    /// "Reading page N of M" (spec §6.8). `n` is clamped into `1...pageCount`: the job can reach
    /// `.done` a MainActor hop before its state stops being read as `.running` (the same regression
    /// `batchProgressText`'s old clamp test documented), and an unclamped read would print "page 5
    /// of 4". Pure and static so it is directly testable without a live run.
    static func readingPageLabel(rawFraction: Double, pageCount: Int) -> String {
        let n = min(pageCount, max(1, Int((rawFraction * Double(pageCount)).rounded())))
        return "Reading page \(n) of \(pageCount)"
    }

    /// The compress leg's active-meta label (spec §6.8 "per rung"): "Compressing…" while the gs
    /// pass runs, "Rebuilding scan…" once the row's raw compress-leg progress crosses
    /// `CompressEngine.rungProgressCeiling` — the SAME threshold the engine composes its own
    /// progress against, never an independently-guessed one. A row that does not attempt the
    /// rebuild has an effective ceiling of 1.0 (the engine's own `gsProgressCeiling` in that
    /// branch), so `attemptsRebuild: false` reads "Compressing…" throughout — it never crosses a
    /// threshold that, for it, does not exist.
    static func compressLegLabel(rawFraction: Double, attemptsRebuild: Bool) -> String {
        attemptsRebuild && rawFraction >= CompressEngine.rungProgressCeiling
            ? "Rebuilding scan…" : "Compressing…"
    }

    /// A row's own ETA to finish its CURRENT leg — nil before 10% of the LEG's own raw progress
    /// has elapsed (spec §6.8: the gate is per leg, never per batch). Deliberately un-smoothed:
    /// a leg is one short measurement, unlike the batch figure's longer-running rate.
    static func legETASeconds(rawFraction: Double, elapsed: TimeInterval) -> Int? {
        guard rawFraction >= 0.1, elapsed > 0 else { return nil }
        let rate = rawFraction / elapsed
        guard rate > 0 else { return nil }
        return max(1, Int(((1 - rawFraction) / rate).rounded()))
    }

    /// The batch header's ETA (spec §6.8): an exponentially-smoothed completed-fraction rate, nil
    /// before 10% and once nothing is left, never 0, and clamped to never increase from
    /// `previousETA` (a late slow tick must not make the countdown jump back up). Pure: takes and returns the smoothing
    /// state explicitly rather than mutating instance state, so it is testable without a live run.
    static func smoothedETA(fraction: Double, elapsed: TimeInterval, previousRate: Double?,
                           previousETA: Int?) -> (etaSeconds: Int?, rate: Double?) {
        guard fraction >= 0.1, fraction < 1, elapsed > 0 else { return (nil, previousRate) }
        let instantaneous = fraction / elapsed
        guard instantaneous > 0 else { return (nil, previousRate) }
        // A fixed 0.3 weight on the newest reading: enough to track a genuine slowdown/speedup
        // within a few ticks without letting one noisy tick swing the displayed countdown.
        let smoothing = 0.3
        let rate = previousRate.map { smoothing * instantaneous + (1 - smoothing) * $0 } ?? instantaneous
        var seconds = max(1, Int(((1 - fraction) / rate).rounded()))
        if let previousETA { seconds = min(seconds, previousETA) }
        return (seconds, rate)
    }

    /// The queue's own jobs, unmodified — `jobs` above is derived from this plus the local
    /// estimate/analysing state below.
    private var rawJobs: [ToolJob] = []
    /// The passwords typed, for as long as their rows are listed. Never published or saved.
    private var unlockedFiles: [ToolJob.ID: UnlockedFile] = [:]
    /// What a row says about the lock of its result, with the original that result was made from.
    private var lockNotes: [ToolJob.ID: (remarks: [LockedRun.Remark], source: FileStamp?)] = [:]
    /// The rows whose password is being tried now.
    @Published private(set) var passwordChecks: [ToolJob.ID: UUID] = [:]
    /// Why the last password typed for a row was not taken, in words for the row.
    @Published private(set) var passwordRefusals: [ToolJob.ID: String] = [:]
    /// Rows are leaving the queue one by one: their state is swept once, after the last.
    private var isClearing = false
    /// The app is quitting: nothing more is started, and no password is taken.
    private var isShutDown = false
    /// Per-job analysis — every preset's prediction plus the classification behind them, computed
    /// once, so changing preset is a lookup and the recompress prediction (R16) can tell whether
    /// the engine path repeats.
    private var analyses: [UUID: CompressEstimator.Analysis] = [:]
    /// The file each of those was made from, as it was then.
    private var estimatedFrom: [ToolJob.ID: FileStamp] = [:]
    /// Each original as the disk last had it. Drawing goes by this, so that a slow volume never
    /// stalls it.
    private var originalsSeen: [ToolJob.ID: FileStamp] = [:]
    private var analysingIDs: Set<UUID> = []
    private var estimationTasks: [UUID: Task<Void, Never>] = [:]
    /// Waiting rows this far down the list are priced for the chosen quality alone.
    private static let rowsPricedInFull = 60
    private(set) var chosenAlone: Set<UUID> = []
    private var isPublishOwed = false

    /// Production entry point: resolves the real Ghostscript-backed engine.
    convenience init(estimator: CompressEstimator = CompressEstimator(),
                     store: RunnerUpStore? = nil, history: HistoryStore? = nil,
                     isUpdating: @escaping () -> Bool = { false }) {
        let engine: (any Compressing)?
        let error: String?
        if let runner = try? GhostscriptRunner() {
            engine = CompressEngine(runner: runner)
            error = nil
        } else {
            engine = nil
            error = "Ghostscript is missing from the app bundle — the app cannot compress."
        }
        self.init(engine: engine, ocrEngine: OCREngine(), estimator: estimator, store: store,
                 history: history, isUpdating: isUpdating)
        self.loadError = error
    }

    /// Test seam: inject stub engines (and an override-rooted store) so the queue's legs, the
    /// runner-up switch and the lifecycle can be driven without invoking the real MRC or Vision
    /// pipelines.
    init(engine: (any Compressing)?,
         ocrEngine: (any OCRing)? = OCREngine(),
         estimator: CompressEstimator = CompressEstimator(),
         store: RunnerUpStore? = nil,
         history: HistoryStore? = nil,
         defaults: UserDefaults = .standard,
         isUpdating: @escaping () -> Bool = { false },
         lanes: Int = SystemInfo.performanceCoreCount) {
        self.lanes = lanes
        self.engine = engine
        self.ocrEngine = ocrEngine
        self.estimator = estimator
        self.defaults = defaults
        self.isUpdating = isUpdating
        self.scanPreference = ScanPreference.saved(in: defaults)
        // Built here (not as a default argument) because a default value expression is evaluated in
        // a nonisolated context, and `RunnerUpStore.init`/`HistoryStore.init` are `@MainActor`.
        let store = store ?? RunnerUpStore()
        self.store = store
        self.history = history ?? HistoryStore()
        // Sweep anything a previous run left in the cache before this session reserves into it (R15).
        store.sweepStale()
        self.versionStore = VersionStore(cache: store)
        // No `.receive(on:)` hop: `ToolQueue` and this view model are both `@MainActor`, so the
        // publisher already announces synchronously on this actor. Adding a RunLoop hop here
        // previously caused a real bug — Combine's `sink` replays the CURRENT value at
        // subscription time (the empty array from `init`), and `.receive(on: RunLoop.main)`
        // can deliver that stale replay *after* a same-tick `add()` has already scheduled
        // estimates for jobs the stale snapshot doesn't know about yet, so
        // `pruneStaleEstimateState()` wrongly cancelled brand-new estimation tasks. Subscribing
        // synchronously means `rawJobs` is never behind what `queue.jobs` already reflects.
        cancellable = queue.$jobs.sink { [weak self] jobs in
            guard let self, !self.isClearing else { return }
            self.queueChanged(jobs)
        }
    }

    private func queueChanged(_ jobs: [ToolJob]) {
        rawJobs = jobs
        ingestCompletedJobs()
        recordTerminalRunRows()
        recordRowDurations()
        pruneStaleEstimateState()
        publishJobs()
    }

    /// Hold off idle sleep for as long as a run or a version rebuild is going on.
    private func updateActivity() {
        let busy = isRunning || !rerunProgress.isEmpty
        if busy, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "Processing PDF files")
        } else if !busy, let held = activity {
            ProcessInfo.processInfo.endActivity(held)
            activity = nil
        }
    }

    /// Move every newly-finished queue job's result into the version store — the one place a
    /// queue-driven outcome becomes display state. `pendingPresets` is consumed here, so this is
    /// idempotent across the many republishes a single batch produces.
    private func ingestCompletedJobs() {
        for job in rawJobs {
            guard case .done(let outcome) = job.state,
                  let preset = pendingPresets[job.id] else { continue }
            pendingPresets[job.id] = nil
            let searchable = pendingSearchable.removeValue(forKey: job.id)
            let source = pendingSources.removeValue(forKey: job.id)
            let lost = pendingLostFields.removeValue(forKey: job.id) ?? LostFields()
            switch outcome.compress {
            case .compressed(let before, _):
                guard let url = job.resultURL else { continue }
                // `finalBytes`, never the compress leg's `after`: the OCR append grows the file the
                // user actually has, and the commit re-stat'd it (`RowOutcome.finalBytes`' own
                // ownership note). A card showing the pre-append number is the wrong number.
                let shipped = FileVersion(url: url, bytes: outcome.finalBytes, preset: preset,
                                          variant: outcome.shippedVariant ?? .plain, source: source,
                                          lacksFormFields: lost.shipped)
                // Whether a second version exists is the DESCRIPTOR's answer, never the winner's
                // (spec §5's R7 reversal: keying on which variant shipped is the asymmetry the
                // redesign removes). The parked file's kind comes from the descriptor too — the
                // engine already decided whether it parked the gs output or the untouched input.
                if let retained = outcome.runnerUp {
                    guard let alternate = job.alternateURL else { continue }
                    versionStore.record(RowVersions(originalBytes: before, lastAttemptPreset: preset,
                                                    shipped: shipped,
                                                    runnerUp: FileVersion(url: alternate,
                                                                          bytes: retained.bytes,
                                                                          preset: preset,
                                                                          variant: retained.kind,
                                                                          source: source,
                                                                          lacksFormFields: lost.parked),
                                                    previous: nil),
                                        for: job.id)
                } else {
                    versionStore.record(RowVersions(originalBytes: before, lastAttemptPreset: preset,
                                                    shipped: shipped,
                                                    runnerUp: nil, previous: nil),
                                        for: job.id)
                }
                recordRowProvenance(job, searchable: searchable)
                // Last, and only here: the other two arms ship no compress artefact at all, so
                // neither can hold the pair of scan variants the choice is between.
                surfaceConsent(for: job.id)
            case .noGain(let bytes):
                // Nothing shipped, but the attempt still fixes the row's preset (R1). A wholesale
                // `record` is safe here: only `.queued` rows ever reach this path, and a row
                // holding a previous version is `.done` and can never re-enter the queue.
                versionStore.record(RowVersions(originalBytes: bytes, lastAttemptPreset: preset,
                                                shipped: nil, runnerUp: nil, previous: nil),
                                    for: job.id)
                recordRowProvenance(job, searchable: searchable)
                // R6: a first-run no-gain at P0 records (job, P0) as futile exactly as a
                // recompress no-gain does.
                futileAttempts.insert(futileKey(job.id, at: preset))
            case .skipped:
                // A rescued row (spec §6.5) delivers a file that carries no compression and is
                // never recorded in the VersionStore (`describeDegraded` reads
                // `outcome.finalBytes` directly for exactly this reason) — there is no version
                // PAIR to offer and no saving to claim, and no card exists for this leg's
                // searchability flags to land on.
                continue
            case nil:
                // An OCR-only row (Compress chip off) still ships a real, possibly-searchable
                // file and needs a store entry exactly like `.noGain` above: with no compress
                // artefact there is no version pair and no saving to claim, but `describeDone`
                // reads `displayedSizes`/`searchableByCard` off the store to render the OCR-only
                // delivery honestly (spec §6.5's grey sizes, "Already optimised · made
                // searchable") — without an entry it can only lie ("Already optimised", blank
                // size) about a file this pass just made searchable.
                versionStore.record(RowVersions(originalBytes: outcome.originalBytes,
                                                lastAttemptPreset: preset,
                                                shipped: nil, runnerUp: nil, previous: nil),
                                    for: job.id)
                recordRowProvenance(job, searchable: searchable)
            }
        }
    }

    /// The facts only the completed job knows, written onto the row AFTER `record` has replaced its
    /// versions wholesale: where the untouched input lives (the Original that is always
    /// offered, spec §6.4) and what each of the row's files can honestly claim.
    ///
    /// `setOriginalURL` runs for every recorded row, OCR or not — the Original is a property of
    /// the row, not of the verb set. A no-gain row records one too: it ships nothing today, but a
    /// later re-run can give it a shipped version, and the Original must not be missing then.
    private func recordRowProvenance(_ job: ToolJob, searchable: [VersionCardKey: Bool]?) {
        versionStore.setOriginalURL(job.url, for: job.id)
        for (card, isSearchable) in searchable ?? [:] {
            versionStore.setSearchable(isSearchable, card: card, for: job.id)
        }
    }

    // MARK: the scan-rebuild consent (spec §7 Scan choice)

    /// The scans still to be asked about, oldest first: those not put off whose two versions are
    /// both still the choice, and were on disk when last looked for.
    var waitingScans: [ToolJob.ID] {
        pendingConsents.filter {
            !postponedScans.contains($0) && !scansMissingAVersion.contains($0) && isScanUnanswered($0)
        }
    }

    private func lookForWaitingScans() {
        let missing = Set(pendingConsents.filter { id in
            guard let pair = versionStore.versions(for: id)?.scanPair else { return false }
            return [pair.sharp, pair.paper].contains { !FileManager.default.fileExists(atPath: $0.url.path) }
        })
        if missing != scansMissingAVersion { scansMissingAVersion = missing }
    }

    /// Whether this row still has its question to answer, put off or not.
    func isScanUnanswered(_ id: ToolJob.ID) -> Bool {
        pendingConsents.contains(id) && switchFailures[id] == nil
            && versionStore.versions(for: id)?.scanPair != nil
    }

    func postponeScan(_ id: ToolJob.ID) {
        if pendingConsents.contains(id) { postponedScans.insert(id) }
    }

    /// Remember what to do with such scans. Anything but asking also answers every waiting one
    /// whose versions are there. What the person chose for a file is never taken back.
    ///
    /// `announcing` has the footer say so, for a choice made where nothing else shows it.
    func setScanPreference(_ preference: ScanPreference, announcing: Bool = false) async {
        scanPreference = preference
        scanNotice = announcing ? preference.variant.map { ScanNotice(kept: $0, alsoWaiting: 0) } : nil
        guard let kept = preference.variant, !isUpdating() else { return }
        defer { lookForWaitingScans() }
        // A file being read or made again can take minutes, which the others need not wait for.
        let busy = switchesInFlight
        let waiting = pendingConsents
        for id in waiting.filter({ !busy.contains($0) }) + waiting.filter(busy.contains) {
            // Chosen again while an earlier file waited its turn.
            guard scanPreference == preference else { return }
            if isScanUnanswered(id) {
                // Nothing is said again once something newer has dropped the note.
                if await settle(id, keeping: kept), scanPreference == preference {
                    scanNotice?.alsoWaiting += 1
                }
            } else {
                // Another version is in use by now, which no preference takes away.
                pendingConsents.removeAll { $0 == id }
            }
        }
    }

    /// Answers a waiting question by the saved preference. The question stays until that is done, so
    /// that a version chosen by hand meanwhile can answer it first.
    private func settle(_ id: ToolJob.ID, keeping kept: EngineVariant) async -> Bool {
        await waitToSwitch(id)
        guard pendingConsents.contains(id), scanPreference.variant == kept, isFinishedFileThere(id),
              let pair = versionStore.versions(for: id)?.scanPair,
              pair.shipped.variant == kept || FileManager.default.fileExists(
                atPath: (kept == .mrc ? pair.sharp : pair.paper).url.path) else {
            endSwitch(id)
            return false
        }
        settlingByPreference.insert(id)
        let isKept = await keep(kept, for: id)
        settlingByPreference.remove(id)
        return isKept
    }

    /// Puts back a question whose answer did not take effect, while there is still a choice.
    private func askAgain(_ id: ToolJob.ID, at place: Int) {
        guard switchFailures[id] == nil, versionStore.versions(for: id)?.scanPair != nil else { return }
        if !pendingConsents.contains(id) {
            pendingConsents.insert(id, at: min(place, pendingConsents.count))
        }
        lookForWaitingScans()
    }

    /// Ask about this row's scan, or, where the person has chosen for every scan, settle it.
    private func surfaceConsent(for id: ToolJob.ID) {
        // The DESCRIPTOR decides what the pair is, never which of the two won the size gate. The
        // untouched original parked beside a bloated result is not one.
        guard let pair = versionStore.versions(for: id)?.scanPair else { return }
        // A new pair is a new question, whatever was put off about the last one.
        postponedScans.remove(id)
        scansMissingAVersion.remove(id)
        guard let kept = scanPreference.variant else {
            // One entry per row: the question reads the row's CURRENT versions.
            if !pendingConsents.contains(id) { pendingConsents.append(id) }
            return
        }
        pendingConsents.removeAll { $0 == id }
        // An answer still waiting its turn is about to choose between these two.
        guard pair.shipped.variant != kept, !answersUnderWay.contains(id) else { return }
        // The guard is taken HERE, synchronously, and never inside the task: a switch or a Clear
        // could otherwise get between.
        guard beginSwitch(id) else {
            // Something else was already waiting for the row: look again after it.
            Task {
                await waitToSwitch(id)
                endSwitch(id)
                surfaceConsent(for: id)
            }
            return
        }
        settlingByPreference.insert(id)
        Task {
            let isKept = await keep(kept, for: id)
            settlingByPreference.remove(id)
            if !isKept { askAgain(id, at: .max) }
        }
    }

    /// Take the row's switch guard, or refuse because something else already holds it. Every
    /// caller that hands the actual switch to a task must take it in its own synchronous prefix —
    /// a flag set after the first suspension is not a guard (`useVersion`'s note).
    /// `endSwitch` is the one release.
    private func beginSwitch(_ id: ToolJob.ID) -> Bool {
        guard !switchesInFlight.contains(id) else { return false }
        switchesInFlight.insert(id)
        return true
    }

    /// Take the row's switch guard for a version chosen by hand. The person's choice comes after a
    /// preference that is switching the row, so it waits for that; anything else refuses it, and so
    /// does a choice already waiting.
    private func beginSwitchByHand(_ id: ToolJob.ID) async -> Bool {
        guard settlingByPreference.remove(id) != nil else { return beginSwitch(id) }
        await waitToSwitch(id)
        return true
    }

    /// Take the row's switch guard, waiting for whatever holds it: for work that must happen
    /// rather than be refused. Read the row's versions only after this returns.
    private func waitToSwitch(_ id: ToolJob.ID) async {
        if beginSwitch(id) { return }
        await withCheckedContinuation { switchWaiters[id, default: []].append($0) }
    }

    /// Release the guard, straight to the next waiter where there is one, so that nothing else can
    /// get in between.
    private func endSwitch(_ id: ToolJob.ID) {
        // A name taken beside a file the user changed is only the row's if a version landed there.
        if let shipped = versionStore.versions(for: id)?.shipped {
            reservations[id]?.delivered = shipped.url
        }
        guard let next = switchWaiters[id]?.first else {
            switchesInFlight.remove(id)
            return
        }
        switchWaiters[id]?.removeFirst()
        if switchWaiters[id]?.isEmpty == true { switchWaiters[id] = nil }
        next.resume()
    }

    /// The person's answer to a scan's question. Both files are already on disk, so the choice is
    /// an instant version switch.
    ///
    /// The row leaves the queue before the switch is attempted, so that no preference answers it
    /// meanwhile. A failure is reported beside the row and puts the question back.
    func resolveConsent(_ id: ToolJob.ID, keeping kind: EngineVariant) async {
        // Ahead of the removal: a choice refused here is still the user's to make. A question
        // already answered is not: two taps on the buttons must land one switch.
        guard !isUpdating(), let place = pendingConsents.firstIndex(of: id) else { return }
        scanNotice = nil
        pendingConsents.remove(at: place)
        answersUnderWay.insert(id)
        let quality = versionStore.versions(for: id)?.shipped?.preset
        // The row may be being read or re-run: the answer waits for that and then takes effect.
        await waitToSwitch(id)
        // Unless the file's quality was changed meanwhile: the second version may be of the old
        // one, and taking it would undo the change.
        if let row = versionStore.versions(for: id), row.shipped?.preset != quality {
            answersUnderWay.remove(id)
            endSwitch(id)
            // A new pair is a new question. A kept version put back has no second of its quality.
            if let pair = row.scanPair, pair.sharp.preset == pair.paper.preset { surfaceConsent(for: id) }
            return
        }
        let isKept = await keep(kind, for: id)
        answersUnderWay.remove(id)
        if !isKept { askAgain(id, at: place) }
    }

    /// Put `kind` in use and record what that changes. The caller holds the row's guard, which this
    /// releases. Returns whether `kind` is in use, which answers the row's question.
    private func keep(_ kind: EngineVariant, for id: ToolJob.ID) async -> Bool {
        let isKept = await keepVariant(kind, for: id)
        if isKept { pendingConsents.removeAll { $0 == id } }
        // A run still on records what was chosen, or corrects the earlier entry when it ends.
        if runIDs.contains(id) {
            runAnswered.insert(id)
        } else {
            settleTotal([id])
            correctHistory(for: id)
        }
        return isKept
    }

    /// Make `kind` the delivered file, when the row is not already shipping it. The caller holds
    /// the row's `switchesInFlight` membership (`beginSwitch`); this releases it.
    ///
    /// Runs mid-batch on a row whose own delivery is complete and banked, so it relies on that
    /// membership rather than `useVersion`'s `!isRunning` guard: that guard exists to keep a switch
    /// away from a recompress commit for the same row, and this row's work is over. Membership is
    /// also what keeps a later popover switch, and `⊗ Clear`, from interleaving with this one.
    private func keepVariant(_ kind: EngineVariant, for id: ToolJob.ID) async -> Bool {
        defer { endSwitch(id) }
        guard let job = jobs.first(where: { $0.id == id }),
              let row = versions(for: job), let shipped = row.shipped else { return false }
        if shipped.variant == kind { return true }
        guard let parked = row.runnerUp, parked.variant == kind else { return false }

        do {
            try await makeShipped(.runnerUp, for: job)
        } catch {
            // The delivered file is exactly as it was, so there is nothing to unwind — only to
            // report. An explicit choice never fails silently, and the version they still
            // have is named so the message is actionable.
            reportKeptVersion(id, error)
            return false
        }
        publishJobs()
        return true
    }

    /// Every QUEUED row of this run that has reached a terminal state. Separate from
    /// `ingestCompletedJobs` on purpose: that path is outcome-driven and `.failed` carries no
    /// outcome, so a failure would never be counted and the bar would stall for ever one row
    /// short of 1. Membership is also what keeps rows finished by an EARLIER batch out — they are
    /// `.done` too, and counting them would push `runFinishedCount` past `runIDs.count`.
    private func recordTerminalRunRows() {
        for job in rawJobs where runQueuedIDs.contains(job.id) {
            switch job.state {
            case .done, .failed: runCompleted.insert(job.id)
            case .queued, .analysing, .running: continue
            }
        }
    }

    // MARK: batch progress + ETA (spec §6.8/§7)

    /// This row's total wall-clock time, the instant the queue reports it `.done`. Recorded once
    /// (guarded by `rowDurations[job.id] == nil`) and never for `.failed` — see `rowDurations`'
    /// own doc.
    private func recordRowDurations() {
        for job in rawJobs {
            guard rowDurations[job.id] == nil, let start = rowStartTimes[job.id],
                  case .done = job.state else { continue }
            rowDurations[job.id] = Date().timeIntervalSince(start)
        }
    }

    /// Bytes saved so far: rows whose compress leg actually shipped a smaller file, summed from
    /// `VersionStore` — the display authority — never from `job.state`'s own `RowOutcome`, which
    /// stays the row's ORIGINAL pass outcome for ever once a recompress has landed (R8: a
    /// recompressed row is `.done` throughout, and only `VersionStore` learns of its new size).
    /// A rescue, a noGain and an OCR-only row all record no `shipped` version (spec §6.5) and so
    /// contribute nothing here — never assumed present, always read through the optional.
    private var savedSoFarBytes: Int {
        queue.jobs.reduce(0) { total, job in
            guard let row = versionStore.versions(for: job.id), let shipped = row.shipped else {
                return total
            }
            return total + (row.originalBytes - shipped.bytes)
        }
    }

    // MARK: recent-batches history (spec §6.9)

    /// What one row put into its history entry, so that a later change to the row can correct it.
    struct Counted {
        let entry: UUID
        var saved: Int
        var searchable: Bool
        var partial: Bool
        var unread: Bool
    }
    private(set) var counted: [ToolJob.ID: Counted] = [:]
    /// Entries with files left unfinished, which finishing a read cannot complete.
    private var cutShortEntries: Set<UUID> = []
    /// What the lifetime total holds for each file. Kept apart from the entries, which say what
    /// their runs did.
    private var totalHolds: [ToolJob.ID: Int] = [:]

    /// Nothing for a saving too small to mention, or for a file that grew with its text.
    private func savedBytes(by job: ToolJob) -> Int {
        displayedSizes(for: job).flatMap {
            SettledList.saving(before: $0.before, after: $0.after) == nil ? nil : $0.before - $0.after
        } ?? 0
    }

    /// Moves the lifetime total to what each of these files saves now, so that each counts once.
    private func settleTotal(_ ids: Set<ToolJob.ID>) {
        var change = 0
        for job in queue.jobs where ids.contains(job.id) && switchFailures[job.id] == nil {
            guard case .done = job.state else { continue }
            let saved = savedBytes(by: job)
            change += saved - totalHolds[job.id, default: 0]
            totalHolds[job.id] = saved
        }
        history.moveTotal(by: change)
    }

    private func count(_ job: ToolJob, _ outcome: RowOutcome, in entry: UUID) -> Counted {
        let saved = savedBytes(by: job)
        let searchable: Bool
        if let row = versionStore.versions(for: job.id) {
            searchable = Self.madeSearchable(row)
        } else if case .added = outcome.ocr {
            // A file rescued or only read has no versions; its outcome is all there is.
            searchable = true
        } else {
            searchable = false
        }
        return Counted(entry: entry, saved: saved, searchable: searchable,
                       partial: outcome.isDegraded, unread: outcome.ocr == .cancelled)
    }

    /// A late answer to a scan's question, or a read finished later, changes what an entry says.
    private func correctHistory(for id: ToolJob.ID) {
        guard let old = counted[id], var batch = history.batches.first(where: { $0.id == old.entry }),
              let job = queue.jobs.first(where: { $0.id == id }),
              let outcome = latestOutcome(for: id) else { return }
        let new = count(job, outcome, in: old.entry)
        counted[id] = new
        batch.savedBytes = max(0, batch.savedBytes + new.saved - old.saved)
        batch.searchableCount += (new.searchable ? 1 : 0) - (old.searchable ? 1 : 0)
        let rows = counted.values.filter { $0.entry == batch.id }
        batch.partial = rows.contains(where: \.partial)
        // Nothing of a stopped run is left to do.
        if old.unread, batch.cancelled, !cutShortEntries.contains(batch.id),
           !rows.contains(where: \.unread) {
            batch.failureNote = batch.noteBesideStopped
            batch.cancelled = false
        }
        history.amend(batch)
    }

    /// Record this pass into `history`, reading `lockedRun`/`runQueuedIDs` before `compress()`'s
    /// own tail clears them.
    ///
    /// The files and the saving are those of every row the run compressed, redone ones with their
    /// whole saving. A file only read again belongs to the entry that compressed it. A pass with no
    /// freshly queued rows is not a new batch and records nothing.
    /// Returns the rows the new entry counts: none when it records nothing.
    private func recordBatchHistory(skipped: Int) -> Set<ToolJob.ID> {
        guard let settings = lockedRun, let batchStart = batchStartTime else { return [] }
        let jobsByID = Dictionary(uniqueKeysWithValues: queue.jobs.map { ($0.id, $0) })
        // Counted in the total, and named in the note.
        let neverStarted = Set(runIDs.filter { id in
            guard runQueuedIDs.contains(id) else { return !runRedoStarted.contains(id) }
            guard let job = jobsByID[id], isStillQueued(job) else { return false }
            return (rowStartTimes[id] ?? .distantPast) < batchStart
        })
        guard !runQueuedIDs.isSubset(of: neverStarted) else { return [] }
        let entry = UUID()
        var rows: [ToolJob.ID: Counted] = [:]
        var searchableCount = 0
        var successCount = 0
        var failures: [FailureCause] = []
        var partial = false
        // `runIDs`' order, so the causes are named in the list's order.
        for id in runIDs {
            guard let job = jobsByID[id] else { continue }
            if case .failed = job.state {
                failures.append(failureCause(of: job))
                continue
            }
            // Cancelled before it was done.
            guard runCompleted.contains(id), case .done(let outcome) = job.state else { continue }
            // A switch that lost the delivered file leaves the row done in the queue.
            if runRedoFailed.contains(id) || switchFailures[id] != nil {
                failures.append(failureCause(of: job))
                continue
            }
            if runReadOnly.contains(id) {
                if runRedoDegraded.contains(id) { partial = true }
                continue
            }
            // Nothing to gain is still a file dealt with.
            successCount += 1
            var row = count(job, latestOutcome(for: id) ?? outcome, in: entry)
            let isNew = runQueuedIDs.contains(id)
            if !isNew { row.partial = runRedoDegraded.contains(id) }
            rows[id] = row
            if row.searchable { searchableCount += 1 }
            if row.partial { partial = true }
        }
        // A cancelled run with nothing done leaves no trace (spec §6.9).
        guard !runCancelled || successCount > 0 else { return [] }
        // `runIDs` lists this run's queued rows before its armed ones, and `runQueuedIDs` is
        // non-empty (guarded above), so its first member here is always a genuinely queued row.
        guard let firstID = runIDs.first(where: { runQueuedIDs.contains($0) }),
              let representative = jobsByID[firstID] else { return [] }
        // `settings.folder` is the locked save destination; nil resolves the same way
        // `FileNaming.output` resolves a nil folder — beside the first file's own input.
        let folderURL = settings.folder ?? representative.url.deletingLastPathComponent()
        counted.merge(rows) { _, new in new }
        // One that could not be read is still named, as a failure.
        let onlyRead = runReadOnly.subtracting(runRedoFailed)
        let fileCount = runIDs.filter { !onlyRead.contains($0) }.count
        // A file stopped part way is as unfinished as one never started.
        if successCount + failures.count < fileCount { cutShortEntries.insert(entry) }
        // A file whose read was cut short is not finished either. Only the reads owed to an earlier
        // entry being stopped leaves this one whole.
        let isStopped = runCancelled
            && (cutShortEntries.contains(entry) || rows.values.contains(where: \.unread))
        // What the list calls not started is every new file left waiting, under way or not. Only
        // with none of those is it the redos that never began.
        let left = runQueuedIDs.filter { id in
            !runSkipped.contains(id) && jobsByID[id].map(isStillQueued) == true
        }.count
        history.record(HistoryBatch(
            id: entry, folderName: folderURL.lastPathComponent, folderURL: folderURL,
            fileCount: fileCount,
            presetTitle: settings.compressOn ? settings.preset.title : nil,
            compressOn: settings.compressOn, ocrOn: settings.ocrOn,
            savedBytes: rows.values.reduce(0) { $0 + $1.saved }, searchableCount: searchableCount,
            successCount: successCount,
            failureNote: batchNote(stopped: isStopped, failures: failures, skipped: skipped,
                                   notStarted: left > 0 ? left : neverStarted.subtracting(runQueuedIDs).subtracting(runReadOnly).count),
            partial: partial, problem: !failures.isEmpty, cancelled: isStopped))
        return Set(rows.keys)
    }

    private enum FailureCause: CaseIterable {
        case locked, moved, unreadable, other
    }

    private func failureCause(of job: ToolJob) -> FailureCause {
        if inspections[job.id]?.problem == .locked { return .locked }
        // Locked since it was added, or changed since its password was typed.
        if case .failed(let message) = job.state, RowProblem.fromRunTimeFailure(message) == .locked { return .locked }
        // Looked at now: the file may have gone since it was added.
        if !FileManager.default.fileExists(atPath: job.url.path) { return .moved }
        let problem = inspections[job.id]?.problem
        return problem == .unreadable || problem == .notAllowed ? .unreadable : .other
    }

    /// The batch card's phrase for what did not go to plan (design screens 01/11), or nil.
    private func batchNote(stopped: Bool, failures: [FailureCause], skipped: Int,
                           notStarted: Int) -> String? {
        var parts: [String] = stopped ? ["cancelled"] : []
        func count(_ n: Int) -> String { n == 1 ? "one" : "\(n)" }
        for cause in FailureCause.allCases {
            let n = failures.filter { $0 == cause }.count
            guard n > 0 else { continue }
            switch cause {
            case .locked: parts.append("\(count(n)) \(n == 1 ? "was" : "were") password-locked")
            case .moved: parts.append("\(count(n)) had moved")
            case .unreadable: parts.append("\(count(n)) couldn't be read")
            case .other: parts.append("\(count(n)) failed")
            }
        }
        if skipped > 0 { parts.append("\(count(skipped)) skipped") }
        if notStarted > 0 { parts.append("\(count(notStarted)) not started") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Recompute the published `batchProgress`. Called at the end of every `publishJobs()`; the
    /// smoothing state only advances when the fraction has genuinely changed — `publishJobs()`
    /// re-runs on every queue tick, including ones this batch has nothing to do with, and letting
    /// the ETA's EMA walk on unchanged input would defeat its own monotonic-display guarantee.
    private func updateBatchProgress() {
        // Empty only before the first batch ever ran, or once `clearList()` has emptied the
        // queue of every row the last batch touched (`pruneStaleEstimateState`'s sweep) — either
        // way, nothing to show.
        guard !batchRowIDs.isEmpty, let start = batchStartTime else {
            batchProgress = nil
            return
        }
        // From Cancel on, both stay where they were: the rows stopped part way go back to queued.
        if runCancelled, let held = batchProgress {
            batchProgress = BatchProgress(fraction: held.fraction, etaSeconds: held.etaSeconds,
                                          savedSoFarBytes: savedSoFarBytes)
            return
        }
        // Once the run is over the bar stays where the work got to: a row that was waiting to be
        // redone is still shown as done.
        if isRunning, runProgress != lastBatchFraction {
            let (eta, rate) = Self.smoothedETA(fraction: runProgress,
                                               elapsed: Date().timeIntervalSince(start),
                                               previousRate: etaSmoothedRate,
                                               previousETA: lastDisplayedETASeconds)
            etaSmoothedRate = rate
            lastDisplayedETASeconds = eta
            lastBatchFraction = runProgress
        }
        // The batch cannot be over before the slowest row on screen.
        let slowestRow = jobs.compactMap { job -> Int? in
            guard case .running = job.state else { return nil }
            return rowETASeconds(for: job.id)
        }.max() ?? 0
        // The rate so far says nothing of reading that has yet to start, which is far slower.
        let reading = isRunning ? readingSecondsLeft() ?? 0 : 0
        batchProgress = BatchProgress(fraction: lastBatchFraction ?? 0,
                                      etaSeconds: lastDisplayedETASeconds.map {
                                          max($0, slowestRow, reading)
                                      },
                                      savedSoFarBytes: savedSoFarBytes)
    }

    /// How long the run's reading still to come will take at the rate seen so far, or nil when no
    /// page has been read or none is left.
    private func readingSecondsLeft() -> Int? {
        var seconds = readSeconds
        var done = readPages
        var left = 0.0
        var rows = 0
        // A file with text of its own reads almost at once: it is left out of the figure and the rate.
        for id in runIDs where !runCompleted.contains(id) && !readRows.contains(id)
            && effectiveVerbs(for: id).ocr && inspections[id]?.hasTextLayer != true {
            let pages = Double(inspections[id]?.pageCount ?? 1)
            var read = 0.0
            if readingRows.contains(id), let span = legSpans[id],
               case .running(let composed) = jobs.first(where: { $0.id == id })?.state {
                let raw = min(1, max(0, (composed - span.start) / span.width))
                // As for a row's own time left, too little of a leg says nothing.
                if raw >= 0.1 {
                    seconds += Date().timeIntervalSince(span.began)
                    done += raw * pages
                    read = raw
                }
            }
            left += pages * (1 - read)
            rows += 1
        }
        guard done > 0, left > 0 else { return nil }
        let together = Double(min(Self.ocrConcurrency, rows))
        return max(1, Int((seconds / done * left / together).rounded(.up)))
    }

    /// Whether this row's compress leg attempts the scan rebuild (Rung 2/3) — mirrors
    /// `CompressEngine`'s own `wantsMRC`/`wantsBilevel` derivation (spec §6.7) from the same
    /// inputs available here: the ESTIMATOR's own analysis, which can legitimately never arrive
    /// (it is time-boxed), never the engine's runtime classification. This is a display label,
    /// not a delivery decision, so an absent analysis just reads as "assume no rebuild" — the
    /// same "Compressing…" a born-digital document gets.
    private func attemptsScanRebuild(for id: ToolJob.ID) -> Bool {
        guard let contentType = analyses[id]?.contentType,
              inspections[id]?.canRebuild(contentType) != false else { return false }
        if contentType == .scanBilevel { return true }
        return contentType == .scanColour
            && (overrides[id]?.rebuildScan ?? true)
            && effectivePreset(for: id) != .maximumQuality
    }

    /// The compress leg's active-meta line, or "Reading page N of M" during OCR (spec §6.8) — nil
    /// when the row is not currently running.
    func legLabel(for id: ToolJob.ID) -> String? {
        guard case .running(let composed) = jobs.first(where: { $0.id == id })?.state,
              let span = legSpans[id], span.width > 0 else { return nil }
        let raw = min(1, max(0, (composed - span.start) / span.width))
        switch span.leg {
        case .waitingToRead:
            return "Waiting to read"
        case .ocr:
            guard let pages = inspections[id]?.pageCount, pages > 0 else { return nil }
            return Self.readingPageLabel(rawFraction: raw, pageCount: pages)
        case .compress:
            return Self.compressLegLabel(rawFraction: raw, attemptsRebuild: attemptsScanRebuild(for: id))
        }
    }

    /// Seconds until this row's CURRENT leg finishes, or nil before 10% of it has elapsed (spec
    /// §6.8's per-leg gate) — recovered by inverting the composed fraction `job.state` already
    /// publishes against the leg's own span, never a second, independently-tracked fraction.
    func rowETASeconds(for id: ToolJob.ID) -> Int? {
        guard case .running(let composed) = jobs.first(where: { $0.id == id })?.state,
              let span = legSpans[id], span.width > 0 else { return nil }
        let raw = min(1, max(0, (composed - span.start) / span.width))
        return Self.legETASeconds(rawFraction: raw, elapsed: Date().timeIntervalSince(span.began))
    }

    /// This row's total processing time, recorded once the queue reports it `.done` — nil for a
    /// row still in flight, still queued, or that ultimately failed (screen 05's "finished in 12
    /// seconds").
    func rowDuration(for id: ToolJob.ID) -> TimeInterval? { rowDurations[id] }

    /// Seconds per page from this row's own completed compress leg (spec §6.7: the change-
    /// quality duration preview derives "about Ns" from the row's own measured run, never a
    /// fabrication). Nil unless the row is `.done`: one that ultimately failed proves nothing
    /// about its compress leg's speed, whatever partial time got recorded for it.
    func measuredPageRate(for id: ToolJob.ID) -> Double? {
        guard case .done = jobs.first(where: { $0.id == id })?.state,
              let duration = compressLegDurations[id],
              let pages = inspections[id]?.pageCount, pages > 0 else { return nil }
        return duration / Double(pages)
    }

    // MARK: effective per-row settings (spec §6.1)

    /// The preset this row will run at: its own override, else the batch's (locked while a run is
    /// in flight). Every preset-keyed structure reads through here — arming, futility, the
    /// displayed estimate and the provenance recorded against the delivered version — so an
    /// overridden row can never be measured against a preset it was not compressed at.
    func effectivePreset(for id: ToolJob.ID, batch: CompressPreset? = nil) -> CompressPreset {
        replacedSettings[id] ?? overrides[id]?.preset ?? batch ?? activeSettings.preset
    }

    /// A change still going keeps them all, to clear each as its file is made.
    private func forgetReplacedSettingsForAnotherQuality() {
        let kept = replacedSettings.filter { $0.value == preset }
        guard !isRunning, !isPuttingKeptVersionsBack, kept.count < replacedSettings.count else { return }
        replacedSettings = kept
        forgetStopsForAnotherQuality()
    }

    private func clearReplacedSetting(_ id: ToolJob.ID, madeAt quality: CompressPreset) {
        guard replacedSettings[id] == quality, var own = overrides[id] else { return }
        replacedSettings[id] = nil
        own.preset = nil
        overrides[id] = own.isEmpty ? nil : own
    }

    /// The verbs this row will run, with the per-row floor applied (spec §6.1): an override may
    /// never empty a row's verb set, so an `ocr: false` on a Compress-off batch is refused and the
    /// row keeps its last verb. A batch with no verbs at all is a different rule — `canStart`
    /// refuses it — and manufacturing one here would contradict the disabled Start button.
    func effectiveVerbs(for id: ToolJob.ID) -> (compress: Bool, ocr: Bool) {
        let settings = activeSettings
        let ocr = overrides[id]?.ocr ?? settings.ocrOn
        if !settings.compressOn && !ocr { return (false, settings.ocrOn) }
        return (settings.compressOn, ocr)
    }

    /// Whether this row's EFFECTIVE settings differ from the batch's — the question the row's
    /// "Its own settings" mark and the ready footer's divergence line actually ask. NOT the same
    /// as "an entry exists in `overrides`": `collapsingBatchMatches` can only judge a field as it
    /// is written, and the batch moves afterwards — turning Compress off floors a stored
    /// `ocr: false` back on (`effectiveVerbs`), at which point the entry is still there but the row
    /// runs exactly what the batch runs. Asking the effective values keeps the mark honest however
    /// the state was reached.
    func differsFromBatch(_ id: ToolJob.ID) -> Bool {
        let settings = activeSettings
        // The preset leg is NOT gated on the compress verb, though it briefly was: `recompressState`
        // and `publishJobs` both read `effectivePreset(for:)` with no such guard, so a row can be
        // armed to re-run at its own quality on a batch whose Compress verb is off. A row carrying a quality the batch does not have has settings of
        // its own whether or not this run consumes them.
        //
        // The OCR leg asks `effectiveVerbs`, not the stored field, so the verb floor is accounted
        // for: an override the floor refuses leaves the row running exactly what the batch runs,
        // and an unmarked row is then the truth.
        return effectivePreset(for: id) != settings.preset
            || effectiveVerbs(for: id).ocr != settings.ocrOn
            || (overrides[id]?.rebuildScan ?? true) != true
    }

    /// A field that says exactly what the batch already says is NOT an override: it is dropped
    /// here, so a row whose every field matches the batch keeps no entry at all and goes back to
    /// following the batch — including when the batch later moves. Without this, walking a row's
    /// quality away from the batch and back left it marked "Its own settings" while carrying
    /// settings identical to the batch's, which is the mark saying something untrue.
    ///
    /// Compared against `activeSettings`, NEVER the published `preset`/`ocrOn`: those two are what
    /// `effectivePreset(for:)`/`effectiveVerbs(for:)` fall back to when a field is absent, and mid-
    /// run they are the run's lock rather than the live values. Collapsing against the live value
    /// while a run held a different lock would drop a field the row's effective settings still need.
    ///
    /// `rebuildScan`'s batch value is the constant every read site defaults to (`?? true`), so an
    /// explicit `true` is indistinguishable from no entry and collapses on the same terms.
    private func collapsingBatchMatches(_ override: RowOverride) -> RowOverride {
        let settings = activeSettings
        var collapsed = override
        if collapsed.preset == settings.preset { collapsed.preset = nil }
        if collapsed.ocr == settings.ocrOn { collapsed.ocr = nil }
        if collapsed.rebuildScan == true { collapsed.rebuildScan = nil }
        // Nothing here judges a field by whether the batch's CURRENT verb set happens to consume
        // it. Two such rules were tried — drop an `ocr: false` the verb floor would refuse, drop a
        // preset while Compress is off — and both destroyed user settings, because every control
        // in the per-file popover writes the WHOLE `RowOverride` back: with Compress off, one tap
        // on the OCR toggle silently took the row's stored quality with it. Whether a
        // field is worth MARKING the row for is `differsFromBatch`'s question, asked at read time
        // where it costs nothing to be wrong.
        return collapsed
    }

    /// Replace one row's overrides; `nil` (or an override that says nothing the batch does not
    /// already say) is "no override". The row's reservation follows, because both the delivered
    /// suffix and the runner-up name derive from the row's effective settings (spec §6.5).
    func setOverride(_ override: RowOverride?, for id: ToolJob.ID) {
        let collapsed = override.map(collapsingBatchMatches)
        let normalised = (collapsed?.isEmpty ?? true) ? nil : collapsed
        // Compared as it was asked for: the batch's own quality, chosen for this row, counts too.
        let isWantedAgain = override?.preset != overrides[id]?.preset && restingRows.remove(id) != nil
        if isWantedAgain { failedChanges[id] = nil }
        guard overrides[id] != normalised else {
            if isWantedAgain { publishJobs() }
            return
        }
        let rebuildChanged = (overrides[id]?.rebuildScan ?? true) != (normalised?.rebuildScan ?? true)
        overrides[id] = normalised
        forgetStopsForAnotherQuality()
        invalidateReservation(for: id)
        // The analysis is cached per FILE but priced against the row's rebuild opt-out (spec
        // §6.7), so a flip must re-price the row — the sibling of the reservation invalidation
        // above. Only a `rebuildScan` change: a preset change is priced from the same analysis
        // (every preset is predicted in one pass), and re-analysing on one would blank the whole
        // list back into its "analysing" state on every click. Unlike the reservation, a row that
        // has already shipped is re-priced too: `prediction` reads these same estimates, and a
        // stale rebuild-path figure there is an over-promise.
        if rebuildChanged, !isRunning, let job = queue.jobs.first(where: { $0.id == id }) {
            // A finished row's figures only predict its re-run, so the other path's must not stay.
            if case .done = job.state { analyses[id] = nil }
            scheduleEstimate(for: job)
        } else {
            // A finished file's figures wait until they are asked for.
            priceTheChosenQuality(of: queue.jobs.filter { $0.id == id && !isDone($0) })
        }
        publishJobs()
    }

    /// A stopped or failed redo is no longer wanted once its row is set to another quality.
    private func forgetStopsForAnotherQuality() {
        stoppedRedos = stoppedRedos.filter { effectivePreset(for: $0.key) == $0.value }
        failedChanges = failedChanges.filter { effectivePreset(for: $0.key) == $0.value }
    }

    /// Vision's `.fast` recognition covers only the six Latin-script entries of
    /// `OCROptions.curatedLanguages`; Chinese, Japanese and Korean need `.accurate` (recorded on
    /// `OCROptions` itself, read from `supportedRecognitionLanguages()`). A Fast request naming one
    /// of them either fails or reads nothing, so the pairing is clamped at this surface — where the
    /// user can see the control snap back — rather than silently corrected inside the engine.
    private static let accurateOnlyLanguages: Set<String> = ["zh-Hans", "ja-JP", "ko-KR"]

    static func clampingAccuracy(_ options: OCROptions) -> OCROptions {
        guard options.accuracy == .fast,
              options.languages.contains(where: { accurateOnlyLanguages.contains($0) }) else {
            return options
        }
        var clamped = options
        clamped.accuracy = .accurate
        return clamped
    }

    // MARK: the reservation ledger (spec §6.5)

    /// The delivered file's name for a row, or nil when the row has none reserved.
    func reservedDelivery(for id: ToolJob.ID) -> URL? { reservations[id]?.delivered }

    /// The runner-up name for a row, or nil when its effective settings can produce no second
    /// variant.
    func reservedAlternate(for id: ToolJob.ID) -> URL? { reservations[id]?.alternate }

    /// Reserve a fresh delivery name under `suffix`, releasing whatever the row held. The ledger's
    /// ONLY mid-run mutation (spec §6.5's compress-failure rescue and its noGain sibling), and the
    /// reason that switch is race-free: it runs on this actor, through the same allocator every
    /// other reservation uses, so the rescue's `-ocr.pdf` cannot collide with a concurrent add's.
    ///
    /// Returns nil only when the row has left the queue under the caller — the caller then has
    /// nothing to deliver and must fail or abandon that job rather than write to a fabricated name.
    @discardableResult
    func reserveDelivery(suffix: String, for id: ToolJob.ID) -> URL? {
        guard let job = queue.jobs.first(where: { $0.id == id }) else { return nil }
        var keys = reservedKeys(excluding: [id])
        // Only the DELIVERY name changes: the row keeps its runner-up reservation, so put that key
        // back before allocating over the top of it.
        if let alternate = reservations[id]?.alternate {
            keys.insert(FileNaming.reservationKey(for: alternate))
        }
        let delivered = FileNaming.output(for: job.url, suffix: suffix,
                                          folder: activeSettings.folder, reserving: &keys)
        reservations[id, default: Reservation()].delivered = delivered
        return delivered
    }

    /// Give up a row's delivery name — the row ships nothing (spec §6.5's `.alreadySearchable` /
    /// `.tooFaint` no-delivery dispositions). Its runner-up reservation is untouched.
    func releaseDelivery(for id: ToolJob.ID) {
        reservations[id]?.delivered = nil
    }

    /// Give up a row's runner-up name too. Paired with `releaseDelivery` on the paths where the
    /// compress leg produced nothing at all — spec §6.5's "BOTH reservations are released" — so a
    /// row that ships nothing holds no name at all.
    func releaseAlternate(for id: ToolJob.ID) {
        reservations[id]?.alternate = nil
    }

    /// Every filename the queue currently owns, as reservation keys.
    ///
    /// Three sources, all load-bearing: the names held for work in flight, the live ledger, and
    /// every version a row still holds. The last because a row's files can be missing from
    /// disk while the row still owns their paths. The
    /// `.originalReference` card is deliberately EXCLUDED: it names the user's own input file,
    /// which no output ever lands on, and seeding it would push unrelated allocations onto a
    /// suffixed name for nothing.
    private func reservedKeys(excluding ids: Set<ToolJob.ID> = []) -> Set<String> {
        var keys = heldNames
        for (rowID, reservation) in reservations where !ids.contains(rowID) {
            if let delivered = reservation.delivered {
                keys.insert(FileNaming.reservationKey(for: delivered))
            }
            if let alternate = reservation.alternate {
                keys.insert(FileNaming.reservationKey(for: alternate))
            }
        }
        for job in queue.jobs {
            for card in versionStore.versions(for: job.id)?.cards ?? []
            where card.key != .originalReference {
                keys.insert(FileNaming.reservationKey(for: card.version.url))
            }
        }
        return keys
    }

    /// Reserve (or re-reserve) every name one row's effective settings can produce.
    ///
    /// The delivered suffix is pinned by spec §6.5: a run including Compress delivers
    /// `-compressed.pdf`, an OCR-only run `-ocr.pdf`. The runner-up name is reserved whenever the
    /// compress leg could retain a second variant — deliberately NOT gated on the content
    /// classification or the preset, because the classification is not known at add time (the
    /// estimator's analysis is async and time-boxed) and an unused reservation costs nothing,
    /// whereas a missing one is the race the ledger exists to close. Only the explicit
    /// `rebuildScan: false` opt-out removes it, because that is the one input the user has already
    /// decided.
    ///
    /// A batch PRESET change is deliberately not an invalidation trigger: it appears nowhere in
    /// §6.5's list, and neither the suffix nor the runner-up name keys on it.
    private func reserve(_ jobs: [ToolJob]) {
        // One set of taken names for the lot: building it per row compares every row with every
        // other, on the main thread.
        var keys = reservedKeys(excluding: Set(jobs.map(\.id)))
        for job in jobs { reserve(job, taking: &keys) }
    }

    private func reserve(_ job: ToolJob, taking keys: inout Set<String>) {
        let verbs = effectiveVerbs(for: job.id)
        let delivered = FileNaming.output(for: job.url,
                                          suffix: verbs.compress ? "compressed" : "ocr",
                                          folder: activeSettings.folder, reserving: &keys)
        let alternate = verbs.compress && overrides[job.id]?.rebuildScan != false
            ? store.reserveURL(for: job.url, reserving: &keys)
            : nil
        reservations[job.id] = Reservation(delivered: delivered, alternate: alternate)
    }

    /// Recompute one row's reservation after a mutable input changed while the queue is idle.
    ///
    /// A row that has already DELIVERED is left alone: its name is the file on disk, so
    /// re-allocating would both hand it a spuriously suffixed name (the allocator skips existing
    /// files) and detach the ledger from `VersionStore.shipped.url`. That is R11's pin-to-the-
    /// existing-result-path rule, in the one new place the ledger could break it.
    private func invalidateReservation(for id: ToolJob.ID) {
        guard !isRunning,
              versionStore.versions(for: id)?.shipped == nil,
              let job = queue.jobs.first(where: { $0.id == id }) else { return }
        reserve([job])
    }

    private func invalidateReservations() {
        guard !isRunning else { return }
        reserve(queue.jobs.filter { versionStore.versions(for: $0.id)?.shipped == nil })
    }

    var hasQueuedWork: Bool {
        jobs.contains { if case .queued = $0.state { return true } else { return false } }
    }

    var runTotalCount: Int { runIDs.count }
    var runFinishedCount: Int { runCompleted.count }

    var runProgress: Double {
        var done = 0.0
        var total = 0.0
        for job in jobs {
            guard let weight = runWeights[job.id] else { continue }
            total += weight
            if runCompleted.contains(job.id) {
                done += weight
            } else if case .running(let fraction) = job.state {
                done += weight * fraction
            }
        }
        return total > 0 ? min(1, done / total) : 0
    }

    private func weight(of job: ToolJob) -> Double {
        Double(max(1, fileBytes(job.url) ?? 1))
    }

    /// Rows waiting to be compressed for the first time: a finished or failed row beside them
    /// already ran, and Start does nothing to it.
    var pendingJobs: [ToolJob] {
        jobs.filter { job in
            switch job.state {
            case .queued, .analysing: return true
            case .running, .done, .failed: return false
            }
        }
    }

    var pendingCount: Int { pendingJobs.count }

    /// Whether Start may run — the one gate `compress()` and the view that offers it must agree on
    /// (CODE_GUIDELINES.md §8.2).
    ///
    /// Two floors beyond the mechanical ones (spec §6.1/§7): zero verbs disables Start outright,
    /// and the queued half of the work must contain at least one HEALTHY row — a file that could
    /// not be opened at add time, or one the user has skipped, is not work this batch can do. Armed
    /// rows count on their own: a re-run of finished rows is a legitimate batch with nothing queued.
    ///
    /// `!isUpdating()` closes the OTHER direction of spec §6.10's mutual exclusion: `isBusy` (in
    /// `SelfUpdater`) refuses an update while a batch runs, but nothing previously refused a batch
    /// started AFTER the update began — the aside-swap + terminate would then land mid-batch.
    var canStart: Bool {
        canChangeQuality && (compressOn || ocrOn) && passwordChecks.isEmpty
            && (healthyQueuedCount > 0 || armedCount > 0 || !unreadJobs.isEmpty)
    }

    /// Whether finished files can be given another quality: nothing else may be at work.
    var canChangeQuality: Bool {
        engine != nil && !isRunning && switchesInFlight.isEmpty && !isUpdating()
    }

    private var unreadJobs: [ToolJob] { jobs.filter(isUnread) }

    /// A delivered row whose read was cancelled before it gave an answer: Start reads it without
    /// compressing again. A row armed for a re-run is read by that instead.
    func isUnread(_ job: ToolJob) -> Bool {
        guard case .done(let outcome) = job.state, outcome.ocr == .cancelled,
              effectiveVerbs(for: job.id).ocr, !refusedReads.contains(job.id),
              let row = versions(for: job), let shipped = row.shipped,
              // Set back to the untouched input, which is never written to.
              shipped.variant != .original,
              row.searchableByCard[.shipped] == nil,
              // Looked for each time, so a file that comes back is offered again.
              FileManager.default.fileExists(atPath: job.url.path),
              FileManager.default.fileExists(atPath: shipped.url.path) else { return false }
        if case .armed = recompressState(for: job) { return false }
        return true
    }

    /// The one place `startTitle`'s copy reads the same fact `canStart` refuses on — internal
    /// (not private) so the view's caption can stay honest without re-deriving the closure call.
    var isUpdatingNow: Bool { isUpdating() }

    /// Queued rows this batch could actually work on. A row whose inspection has not landed yet
    /// counts as healthy — the run-time `OpenGuard` pass is the second net, and refusing Start
    /// while a background inspection settles would make the button flicker.
    ///
    /// Internal, not private (mirrors `isUpdatingNow`): `startTitle`'s "Compress N" figure must
    /// count the same rows `canStart`/`compress()` actually run, never `pendingCount` — which
    /// includes an unresolved problem row (locked/missing/unreadable) that never joins the run.
    var healthyQueuedCount: Int {
        jobs.filter { QueueRowPartition.classify(job: $0, inspections: inspections, skipped: skippedRows) == .cleanPending }
            .count
    }

    /// Whether the list may be emptied: nothing may be at work on its files.
    var canClearList: Bool {
        !isRunning && switchesInFlight.isEmpty && !isUpdating() && !jobs.isEmpty
    }

    /// Accepted at any time, a live run included (spec §6.5's drag-during-run). The race the old
    /// `isRunning` guard closed is gone: names are reserved HERE, one row at a time on this actor,
    /// so a row that joins a live batch carries a reserved name exactly like every other row —
    /// against the settings that run locked, never against settings the user has moved since.
    func add(_ urls: [URL]) {
        // `isFileURL` is required, not decorative: a drag can deliver a remote URL (http, ftp),
        // which would otherwise be handed to the engine as if it were a local path.
        let dropped = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "pdf" }
        noteArrivals(taken: dropped.count, leftOut: urls.count - dropped.count)
        guard !dropped.isEmpty else { return }
        scanNotice = nil
        // A finished row still to be read, or not yet done with by this run, would give the same
        // file a second output.
        let waiting = Set(unreadJobs.map(\.id))
            .union(runIDs.filter { !runCompleted.contains($0) })
        let listed = Dictionary(queue.jobs.filter {
                                    !isFinished($0)
                                        || waiting.contains($0.id) && !hasChangedSinceResult($0)
                                }
                                    .map { ($0.url.canonical.path, $0) },
                                uniquingKeysWith: { first, _ in first })
        // A failed row made nothing, so the same file starts it afresh rather than sit beside it.
        let failed = isRunning ? [:] : Dictionary(queue.jobs.filter {
                                                      if case .failed = $0.state { return true }
                                                      return false
                                                  }
                                                      .map { ($0.url.canonical.path, $0.id) },
                                                  uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        var pdfs: [URL] = []
        for url in dropped {
            let path = url.canonical.path
            guard seen.insert(path).inserted else { continue }
            if let job = listed[path] {
                lookAgain(at: job)
            } else if let id = failed[path] {
                QueueByteFormat.forgetSize(of: id)
                rebind(id, to: url)
            } else {
                pdfs.append(url)
            }
        }
        // Rows looked at again show it even when nothing new was dropped with them.
        defer { publishJobs() }
        guard !pdfs.isEmpty else { return }
        let beforeIDs = Set(queue.jobs.map(\.id))
        queue.add(pdfs)
        let added = queue.jobs.filter { !beforeIDs.contains($0.id) }
        reserve(added)
        for job in added {
            if isRunning { joinRun(job) }
            scheduleEstimate(for: job)
            inspect(job)
        }
    }

    private func noteArrivals(taken: Int, leftOut: Int) {
        guard taken + leftOut > 0 else { return }
        let now = ContinuousClock.now
        if now - lastArrival >= additionGap { arrivals = (0, 0) }
        lastArrival = now
        arrivals.taken += taken
        arrivals.leftOut += leftOut
        guard arrivals.leftOut > 0 else { return }
        var line = "Only PDFs can be added"
        if arrivals.taken > 0 {
            let were = arrivals.leftOut == 1 ? "was" : "were"
            line += ". \(QueueByteFormat.count(arrivals.leftOut, "file")) \(were) left out."
        }
        // A PDF of the same addition changes the words; a later one leaves the line alone.
        guard leftOut > 0 || line != notPDFNotice else { return }
        notPDFNotice = line
        notPDFRejections += 1
        noticeTask?.cancel()
        noticeTask = Task { [weak self, noticeDuration] in
            try? await Task.sleep(for: noticeDuration)
            guard !Task.isCancelled else { return }
            self?.forgetArrivals()
        }
    }

    private func forgetArrivals() {
        noticeTask?.cancel()
        arrivals = (0, 0)
        notPDFNotice = nil
    }

    private func hasChangedSinceResult(_ job: ToolJob) -> Bool {
        Self.isFromAnotherOriginal(versionStore.versions(for: job.id)?.shipped, now: FileStamp(job.url))
    }

    /// Whether the original has been replaced or edited since `version` was made from it. False when
    /// either is unknown.
    private static func isFromAnotherOriginal(_ version: FileVersion?, now: FileStamp?) -> Bool {
        version?.isFromAnotherOriginal(than: now) == true
    }

    /// A row joining the run in flight needs everything `compress()` seeds for the rows that
    /// started with it, or it would ingest with no recorded preset and stall the progress bar.
    private func joinRun(_ job: ToolJob) {
        pendingPresets[job.id] = effectivePreset(for: job.id)
        runIDs.append(job.id)
        runQueuedIDs.insert(job.id)
        batchRowIDs.insert(job.id)
        runWeights[job.id] = weight(of: job)
        // More work: the time left may rise, so the countdown starts over.
        etaSmoothedRate = nil
        lastDisplayedETASeconds = nil
    }

    /// A waiting file with a problem, or a skipped one, dropped again: it may have been repaired or
    /// unlocked, and it is wanted after all. What was found before stands until the new answer.
    private func lookAgain(at job: ToolJob) {
        if forgetPasswordIfChanged(job) { analyses[job.id] = nil }
        guard isStillQueued(job),
              skippedRows.contains(job.id) || inspections[job.id]?.problem != nil else { return }
        skippedRows.remove(job.id)
        if runSkipped.remove(job.id) != nil {
            joinRun(job)
            queue.include(job.id)
        }
        scheduleEstimate(for: job)
        inspect(job)
    }

    /// The Problems screen's Skip: the row stays in the list, untouched, but is excluded from the
    /// run and from `canStart`'s healthy count. Refused mid-run — the run's excluded set is
    /// snapshotted at its start, so a later change could not reach it anyway.
    func setSkipped(_ skipped: Bool, for id: ToolJob.ID) {
        guard !isRunning else { return }
        if skipped { skippedRows.insert(id) } else { skippedRows.remove(id) }
    }

    /// "Find it…" — re-point a row at a file the user has located (spec §7's Problems screen).
    ///
    /// A FULL state reset, not a URL swap: the row is describing a different document, so every
    /// fact the previous file produced goes with it — inspection (and its problem), versions,
    /// futility, the analysis behind its estimate, and any recorded failure. The row's `id`
    /// survives, which is what keeps its overrides and its place in the queue.
    func rebind(_ id: ToolJob.ID, to url: URL) {
        guard !isRunning, url.isFileURL,
              queue.jobs.contains(where: { $0.id == id }) else { return }
        queue.rebind(id, to: url)
        // The same file, tried again, does not ask for its password again.
        let isAnotherFile = unlockedFiles[id].map { $0.stamp != FileStamp(url) } == true
        if isAnotherFile { unlockedFiles[id] = nil }
        passwordChecks[id] = nil
        passwordRefusals[id] = isAnotherFile ? Self.changedSincePasswordTyped : nil
        inspections[id] = nil
        skippedRows.remove(id)
        stoppedRows.remove(id)
        recompressErrors[id] = nil
        switchFailures[id] = nil
        rerunReports[id] = nil
        readOutcomes[id] = nil
        refusedReads.remove(id)
        restingRows.remove(id)
        replacedSettings[id] = nil
        failedChanges[id] = nil
        qualityRun = qualityRun?.keeping { $0 != id }
        lockNotes[id] = nil
        versionStore.discardRow(id)
        futileAttempts = futileAttempts.filter { $0.id != id }
        // The old file's leg/duration measurements describe a document this row no longer names.
        legSpans[id] = nil
        rowStartTimes[id] = nil
        rowDurations[id] = nil
        compressLegDurations[id] = nil
        // Cleared BEFORE the fresh analysis is scheduled: left standing, the old file's numbers
        // would price the new one until the estimator caught up.
        analyses[id] = nil
        invalidateReservation(for: id)
        guard let job = queue.jobs.first(where: { $0.id == id }) else { return }
        scheduleEstimate(for: job)
        inspect(job)
        publishJobs()
    }

    // MARK: looking again

    /// Nothing watches the disk, so files that were away or edited are looked for when the app comes
    /// forward.
    func lookForReturnedFiles() {
        lookForWaitingScans()
        for job in queue.jobs {
            guard lookAtOriginal(of: job) != nil, isStillQueued(job) else { continue }
            let problem = inspections[job.id]?.problem
            guard problem == .missing || problem == .notAllowed || isEstimateOutdated(job) else { continue }
            scheduleEstimate(for: job)
            inspect(job)
        }
        askAgainAboutChangedFiles()
        // Start and the list's words are worked out from the disk only when something changes.
        publishJobs()
    }

    /// Whether a finished file whose text could not be added or read can be given another try.
    func canRetryRead(_ id: ToolJob.ID) -> Bool {
        guard !isRunning, !switchesInFlight.contains(id), !isUpdating(),
              let job = jobs.first(where: { $0.id == id }), case .done(let outcome) = job.state,
              effectiveVerbs(for: id).ocr, let row = versions(for: job), let shipped = row.shipped,
              shipped.variant != .original else { return false }
        let searchable = row.searchableByCard[.shipped]
        switch outcome.ocr {
        // A second read would come to the same.
        case .tooFaint, .cancelled, .failed(Self.unwritableAlphabet), .failed(Self.somePagesUnwritable),
             .failed(OriginalChangedError.message):
            return false
        case .failed:
            guard searchable != true else { return false }
        default:
            guard searchable == false else { return false }
        }
        guard FileManager.default.fileExists(atPath: job.url.path),
              versionStore.isAsDelivered(shipped.url) else { return false }
        if case .armed = recompressState(for: job) { return false }
        return true
    }

    /// Reads that file again: at once when nothing else is waiting, or else with the rest at Start.
    func retryRead(_ id: ToolJob.ID) {
        guard canRetryRead(id), var outcome = latestOutcome(for: id) else { return }
        // Not read yet, which is what Start picks up.
        outcome.ocr = .cancelled
        readOutcomes[id] = outcome
        versionStore.setSearchable(nil, card: .shipped, for: id)
        refusedReads.remove(id)
        queuedReads.insert(id)
        publishJobs()
        // Start runs everything that waits, so it is pressed here only when this is all there is.
        if healthyQueuedCount == 0, armedCount == 0, unreadJobs.count == 1 { compress() }
    }

    // MARK: what a row offers

    /// A locked file, one a run left locked included: it waits for its password and has not failed.
    func isWaitingForPassword(_ job: ToolJob) -> Bool {
        switch job.state {
        case .queued, .analysing: return inspections[job.id]?.problem == .locked
        case .failed(let message): return RowProblem.fromRunTimeFailure(message) == .locked
        default: return false
        }
    }

    /// Whether this row failed because of the folder it was saving to, so that another would do.
    func offersAnotherFolder(for job: ToolJob) -> Bool {
        guard case .failed = job.state, switchFailures[job.id] == nil else { return false }
        return refusedByFolder[job.id] != nil
    }

    /// Saves in `folder` from now on, and tries again every file refused by the folder that
    /// refused this one.
    func tryAgain(_ id: ToolJob.ID, savingIn folder: URL) {
        guard !isRunning, let refusing = refusedByFolder[id] else { return }
        let again = jobs.filter {
            refusedByFolder[$0.id] == refusing && offersAnotherFolder(for: $0) && !skippedRows.contains($0.id)
        }
        outputFolder = folder
        startAgain(again.map { ($0.id, $0.url) })
    }

    // MARK: add-time inspection (spec §6.6)

    /// Page count, a text-layer sample and open-failure detection, resolved off the main actor as
    /// files are added. `contentType` is not resolved here — it comes from the estimator's own
    /// time-boxed analysis and is merged in by `scheduleEstimate` when (and if) it lands.
    ///
    /// `OpenGuard`'s run-time inspection stays as the second net: files can move or lock between
    /// add and run, and the Problems screen covers both moments.
    private func inspect(_ job: ToolJob) {
        let url = job.url
        let id = job.id
        let unlocked = unlockedFiles[id]
        let password = currentPassword(for: job)
        Task.detached(priority: .utility) {
            let found = RowInspection.of(url, password: password)
            await MainActor.run { [weak self] in
                guard let self, self.queue.jobs.contains(where: { $0.id == id && $0.url == url }),
                      // Unlocked since, or its password was forgotten: that was looked at apart.
                      self.unlockedFiles[id] == unlocked
                else { return }   // the row was removed, or rebound onto a different file
                if found.problem == .locked {
                    self.unlockedFiles[id] = nil
                } else {
                    self.passwordRefusals[id] = nil
                }
                self.inspections[id] = found
                self.inspections[id]?.contentType = self.analyses[id]?.contentType
                self.publishJobsSoon()
            }
        }
    }

    // MARK: locked files

    private struct UnlockedFile: Equatable {
        let password: FilePassword
        /// The file that the password opened.
        let stamp: FileStamp
    }

    /// Said when the password was tried and refused.
    static let passwordNoLongerOpens = "That password no longer opens this file."
    /// Said when the file changed and nothing has tried the password on it, which may still open it.
    static let changedSincePasswordTyped = "This file has changed. Type its password again."

    /// Something is being typed for the row: why it was asked again has been read.
    func passwordTyped(for id: ToolJob.ID) {
        if [Self.passwordNoLongerOpens, Self.changedSincePasswordTyped].contains(passwordRefusals[id]) {
            passwordRefusals[id] = nil
        }
    }

    /// Whether the row waits for a password. One can be typed when no run is on.
    func needsPassword(_ id: ToolJob.ID) -> Bool {
        guard !isShutDown, let job = queue.jobs.first(where: { $0.id == id }),
              !skippedRows.contains(id) else { return false }
        switch job.state {
        case .queued: return inspections[id]?.problem == .locked
        case .failed(let message): return RowProblem.fromRunTimeFailure(message) == .locked
        default: return false
        }
    }

    /// What opens the row's finished files, which are locked as the original was.
    func password(for id: ToolJob.ID) -> FilePassword? { unlockedFiles[id]?.password }

    /// What opens the row's original, or nil once that is not the file the password was typed for.
    func currentPassword(for job: ToolJob) -> FilePassword? {
        guard let unlocked = unlockedFiles[job.id], unlocked.stamp == FileStamp(job.url) else { return nil }
        return unlocked.password
    }

    /// What the row says about the lock of the file in use. Nothing for the original itself, nor for
    /// a version made from another file than these were noted for.
    func lockRemarks(for id: ToolJob.ID) -> [LockedRun.Remark] {
        guard let note = lockNotes[id] else { return [] }
        // Nothing smaller came out of it.
        guard let shipped = versionStore.versions(for: id)?.shipped else { return note.remarks }
        return shipped.variant != .original && shipped.source == note.source ? note.remarks : []
    }

    private func noteLock(_ remarks: [LockedRun.Remark], madeFrom source: FileStamp?, for id: ToolJob.ID) {
        lockNotes[id] = remarks.isEmpty ? nil : (remarks, source)
    }

    /// A protected original: one that needs a password, or that only limits what may be done with it.
    private struct Protection {
        /// Nil for a file that opens for anyone.
        let password: FilePassword?
    }

    /// How the file is protected, looked at now. Nil for an ordinary one. Throws when it needs a
    /// password and the one typed was for another file, or none was.
    private func protection(of url: URL, for id: ToolJob.ID) async throws -> Protection? {
        let found = try await offloadBlocking { () -> (isProtected: Bool, needsPassword: Bool) in
            let document = PDFDocument(url: url)
            return (document?.isEncrypted == true, document?.isLocked == true)
        }
        guard found.isProtected else { return nil }
        guard found.needsPassword else { return Protection(password: nil) }
        guard let unlocked = unlockedFiles[id] else { throw CompressError.encrypted }
        guard unlocked.stamp == FileStamp(url) else {
            passwordRefusals[id] = Self.changedSincePasswordTyped
            throw CompressError.encrypted
        }
        return Protection(password: unlocked.password)
    }

    private struct Made {
        var outcome: RowOutcome
        var remarks: [LockedRun.Remark] = []
        var report: MRCDocumentReport?
    }

    /// Compresses a row's original. Every file made from a protected one comes from here, locked.
    private func make(from original: URL, protection: Protection?, for id: ToolJob.ID, preset: CompressPreset,
                      addingText: Bool, to output: URL, alternate: URL?, engine: any Compressing,
                      progress: @escaping (Double) -> Void) async throws -> Made {
        guard let protection else {
            var report: MRCDocumentReport?
            // The ROW's rebuild decision, never the batch's and never nil: a per-file opt-out that
            // reached the reservation but not the engine would rebuild the very scan the user
            // excluded (spec §7's per-file settings).
            let outcome = try await engine.compress(original, preset: preset, to: output,
                                                    alternateOutput: alternate,
                                                    rebuildScan: overrides[id]?.rebuildScan,
                                                    mrcReport: { report = $0 }, progress: progress)
            return Made(outcome: outcome, report: report)
        }
        guard let engine = engine as? CompressEngine else { throw LockedPDF.Failure.cannotLock }
        do {
            let finished = try await LockedRun(engine: engine).run(
                original, password: protection.password?.text, preset: preset, addingText: addingText,
                to: output, keepingOriginalAt: alternate, progress: progress)
            return Made(outcome: finished.outcome, remarks: finished.remarks)
        } catch LockedPDF.Failure.needsPassword, LockedPDF.Failure.wrongPassword {
            // Another file has taken its place since it was looked at.
            if protection.password != nil { passwordRefusals[id] = Self.passwordNoLongerOpens }
            throw CompressError.encrypted
        }
    }

    /// Tries a password on a row that needs one and, when it is right, on the others that do. A
    /// refusal is in `passwordRefusals`.
    ///
    /// - Returns: the rows it opened.
    @discardableResult
    func unlock(_ id: ToolJob.ID, with typed: String) async -> Set<ToolJob.ID> {
        guard !isRunning, needsPassword(id), passwordChecks[id] == nil,
              let job = queue.jobs.first(where: { $0.id == id }) else { return [] }
        let password = FilePassword(text: typed)
        let check = UUID()
        passwordChecks[id] = check
        passwordRefusals[id] = nil
        let answer = await Self.open(job.url, with: password)
        // Another file by now, or no row at all.
        guard passwordChecks[id] == check else { return [] }
        passwordChecks[id] = nil
        guard !isRunning, needsPassword(id) else { return [] }
        switch answer {
        case .success(let opened):
            accept(opened, for: id)
        case .failure(let failure):
            switch failure {
            // It is not the file it was when it was found to be locked.
            case .needsNoPassword, .needsPassword:
                startAfresh(id)
            case .unreadable:
                startAfresh(id)
                passwordRefusals[id] = failure.errorDescription
            default:
                passwordRefusals[id] = failure.errorDescription
            }
            return []
        }

        var unlocked: Set = [id]
        for other in queue.jobs where needsPassword(other.id) {
            guard case .success(let opened) = await Self.open(other.url, with: password) else { continue }
            guard !isRunning else { break }
            guard needsPassword(other.id), passwordChecks[other.id] == nil,
                  queue.jobs.contains(where: { $0.id == other.id && $0.url == other.url }) else { continue }
            accept(opened, for: other.id)
            unlocked.insert(other.id)
        }
        return unlocked
    }

    private typealias OpenedFile = (file: UnlockedFile, inspection: RowInspection)

    private static func open(_ url: URL, with password: FilePassword) async -> Result<OpenedFile, LockedPDF.Failure> {
        do {
            return .success(try await offloadBlocking { () throws -> OpenedFile in
                guard let stamp = FileStamp(url) else { throw LockedPDF.Failure.unreadable }
                let file = try LockedPDF(opening: url, password: password.text)
                // Fails when the lock cannot be kept, which is better said now than in the run.
                _ = try file.script()
                guard file.document.pageCount > 0 else { throw LockedPDF.Failure.unreadable }
                let inspection = RowInspection(of: file)
                guard FileStamp(url) == stamp else { throw LockedPDF.Failure.needsPassword }
                return (UnlockedFile(password: password, stamp: stamp), inspection)
            })
        } catch {
            return .failure(error as? LockedPDF.Failure ?? .unreadable)
        }
    }

    private func accept(_ opened: OpenedFile, for id: ToolJob.ID) {
        if let job = queue.jobs.first(where: { $0.id == id }), case .failed = job.state { startAfresh(id) }
        guard let job = queue.jobs.first(where: { $0.id == id }) else { return }
        unlockedFiles[id] = opened.file
        passwordRefusals[id] = nil
        analyses[id] = nil
        inspections[id] = opened.inspection
        scheduleEstimate(for: job)
        publishJobs()
    }

    /// Looks at the row's file as if it had just been added.
    private func startAfresh(_ id: ToolJob.ID) {
        guard let job = queue.jobs.first(where: { $0.id == id }) else { return }
        QueueByteFormat.forgetSize(of: id)
        if case .failed = job.state { return rebind(id, to: job.url) }
        analyses[id] = nil
        scheduleEstimate(for: job)
        inspect(job)
        publishJobs()
    }

    /// Forgets the password of a waiting file that has changed on disk since it was typed. The
    /// caller looks at the file again.
    private func forgetPasswordIfChanged(_ job: ToolJob) -> Bool {
        guard isStillQueued(job), let unlocked = unlockedFiles[job.id],
              let now = FileStamp(job.url), now != unlocked.stamp else { return false }
        unlockedFiles[job.id] = nil
        // Taken back if the new file turns out to need none.
        passwordRefusals[job.id] = Self.changedSincePasswordTyped
        // Until it has been looked at, so that no run takes it.
        inspections[job.id] = RowInspection(problem: .locked)
        return true
    }

    private func askAgainAboutChangedFiles() {
        for job in queue.jobs where forgetPasswordIfChanged(job) { startAfresh(job.id) }
    }

    /// Takes a row off the list. Its delivered file stays where it is.
    func remove(_ job: ToolJob) {
        // A row being redone or switched still shows as done in the queue, and removing it would
        // discard the files that work is using.
        guard !isRunning, !switchesInFlight.contains(job.id) else { return }
        scanNotice = nil
        queue.remove(job.id)
    }

    /// Takes every row off the list at once. Delivered and original files stay where they are.
    func clearList() {
        // A row being redone or switched still shows as done in the queue, and removing it would
        // discard the files that work is using.
        guard canClearList else { return }
        scanNotice = nil
        forgetArrivals()
        // The sweep after the last removal drops each row's parked versions and reserved names.
        isClearing = true
        for job in queue.jobs { queue.remove(job.id) }
        isClearing = false
        lastRun = nil
        queueChanged(queue.jobs)
    }

    private func isFinished(_ job: ToolJob) -> Bool {
        switch job.state {
        case .done, .failed: return true
        default: return false
        }
    }

    /// True only when every row has finished AND nothing is armed: an armed row is pending work,
    /// so the success banner, "Reveal in Finder" and "Compress More" must all stand down (R4).
    var allFinished: Bool {
        guard !jobs.isEmpty, !isRunning, armedCount == 0 else { return false }
        return jobs.allSatisfy { job in
            switch job.state {
            case .done, .failed: return true
            case .queued, .analysing, .running: return false
            }
        }
    }

    /// Page count for a job, once add-time inspection has resolved it.
    func pageCount(for job: ToolJob) -> Int? { inspections[job.id]?.pageCount }

    func compress() {
        askAgainAboutChangedFiles()
        // Also refused while a switch is in flight: it is still rewriting the shipped path it owns,
        // and a fresh run here would work on the same files.
        guard let engine, canStart else {
            // A file may have gone since the button was drawn: draw it again.
            publishJobs()
            return
        }
        let carriesOn = continuesQualityChange
        if !carriesOn { qualityRun = nil }
        // Read while nothing runs: arming is suppressed for the duration of a run (R9).
        makeChanges(armedJobs.map { ($0.id, effectivePreset(for: $0.id)) }, isQualityChange: carriesOn,
                    engine: engine)
    }

    /// Whether Start would only finish a change of quality that was stopped.
    var continuesQualityChange: Bool {
        guard let qualityRun, healthyQueuedCount == 0, unreadJobs.isEmpty else { return false }
        let armed = armedJobs
        return !armed.isEmpty && armed.allSatisfy {
            qualityRun.before[$0.id] != nil && stoppedRedos[$0.id] == qualityRun.target
        }
    }

    /// Begin a run: `redos` are the finished rows to make again, each with its quality. A change of
    /// quality is those alone; any other run takes the waiting files and the owed reads as well.
    private func start(_ redos: [(job: ToolJob, target: CompressPreset)], isQualityChange: Bool,
                       engine: any Compressing) {
        scanNotice = nil
        // The run's settings lock here, before anything reads them (spec §6.5): every job of this
        // batch — including any added while it is live — resolves its destination, verb set and
        // preset through `activeSettings`, so a control the user moves mid-run cannot retarget
        // work already in flight.
        lockedRun = RunSettings(preset: preset, compressOn: compressOn,
                                ocrOn: ocrOn, folder: outputFolder)
        // Delivery names are already allocated — every row reserved its own at ADD time (spec
        // §6.5), which is what makes drag-during-run safe. What still has to be allocated here is
        // the RECOMPRESS phase's per-attempt artefacts, so this seeds the same key set the ledger
        // was built against: every live reservation, plus every row's existing versions. That
        // second half matters because a `previous` (or `runnerUp`) file can be absent while its row
        // still owns that path, so an allocation here must be kept off it by the reservation, never
        // by the file happening to exist now.
        let owned = reservedKeys()
        var reserved = owned
        for job in queue.jobs { lookAtOriginal(of: job) }
        // Only the rows this batch will actually run: `ToolQueue.execute` picks up `.queued` jobs
        // only, so recording a preset against a finished row from an earlier batch would
        // misattribute it — and a later R10 re-run would rewrite that row's delivered file under a
        // preset it was never compressed at. The preset is the ROW's (spec §6.1): an overridden
        // row records what it actually ran at, or `recompressState` reads it against the wrong one.
        // Every other waiting row is kept out of the queue's own pass too.
        runSkipped = Set(queue.jobs.filter {
            isStillQueued($0) && (isQualityChange || skippedRows.contains($0.id))
        }.map(\.id))
        let runnableIDs = queue.jobs
            .filter { isStillQueued($0) && !runSkipped.contains($0.id) }
            .map(\.id)
        for id in runnableIDs { pendingPresets[id] = effectivePreset(for: id) }
        stoppedRows.subtract(runnableIDs)
        let plans: [RecompressPlan] = redos.map { job, target in
            let shipped = versionStore.versions(for: job.id)?.shipped
            // R11: the row's own result path, even if "Save to" changed since. A row that shipped
            // nothing (no-gain) has none, so it takes the name it reserved at add time — every row
            // in the queue has one. Allocating a second time from the same `reserved` ledger would
            // collide with the ledger's own entry and hand the row `<name>-compressed-1.pdf`.
            let output = shipped?.url ?? reservedDelivery(for: job.id)
                ?? FileNaming.output(for: job.url, suffix: "compressed",
                                     folder: activeSettings.folder, reserving: &reserved)
            return RecompressPlan(
                id: job.id, url: job.url, target: target, output: output,
                temp: WorkFiles.hiddenFile(.recompress, beside: output),
                parked: versionStore.reservePreviousURL(for: job.url, reserving: &reserved),
                runnerUp: store.reserveURL(for: job.url, reserving: &reserved))
        }
        // Beside those of a version being made again on a file this run leaves alone.
        let planned = reserved.subtracting(owned)
        heldNames.formUnion(planned)
        let queuedIDs = runnableIDs
        let unread = isQualityChange ? [] : unreadJobs.map(\.id)
        queuedReads.subtract(unread)
        runReadOnly = Set(unread)
        // The batch's runner-up names, snapshotted from the ledger for a cancel's discard sweep.
        let alternates = Dictionary(uniqueKeysWithValues: queuedIDs.compactMap { id in
            reservations[id]?.alternate.map { (id, $0) }
        })
        runIDs = queuedIDs + plans.map(\.id) + unread
        // The queued subset is tracked separately: see `runQueuedIDs`. An armed row is `.done`
        // throughout, so only `recompress` may mark one finished.
        runQueuedIDs = Set(queuedIDs)
        // Per-run state, cleared at the START of the run: the messages of the run before are stale
        // the moment a new one begins, and the cancel flag must not outlive the run that set it.
        // Scoped to the rows THIS run actually touches (`runIDs`, just computed above), not every
        // key in the dict: `confirm`'s instant-switch loop can record a failure note on a row that
        // — precisely because its switch failed — never joins `runnableIDs`/`armedJobs` and so
        // never appears in `runIDs` (R12). A blanket reset here wiped that note before the user
        // ever saw it, the instant the same press's `compress()` call ran.
        let enteringRunIDs = Set(runIDs)
        recompressErrors = recompressErrors.filter { !enteringRunIDs.contains($0.key) }
        runCompleted = []
        runRedoStarted = []
        runRedoFailed = []
        runRedoDegraded = []
        runAnswered = []
        readingRows = []
        readRows = []
        readSeconds = 0
        readPages = 0
        runCancelled = false
        // `batchRowIDs` — unlike `runIDs` — is deliberately NOT reset when this run ends, so
        // `batchProgress` keeps describing it until `clearList()` clears the queue. The
        // smoothing state resets fresh here: a new batch's rate has nothing to do with the last.
        batchRowIDs = Set(runIDs)
        batchStartTime = Date()
        etaSmoothedRate = nil
        lastDisplayedETASeconds = nil
        lastBatchFraction = nil
        let entering = queue.jobs.filter { enteringRunIDs.contains($0.id) }
        runWeights = Dictionary(uniqueKeysWithValues: entering.map { ($0.id, weight(of: $0)) })
        isRunning = true
        holdEstimates()
        // Each read takes a place of the run's width, so that no more runs at once than without them.
        // With a single place, one read and one file still run side by side.
        runHasFiles = !queuedIDs.isEmpty || !plans.isEmpty
        holdLanes(forReads: unread.count)
        // From the start, or a row would read as given up on until its read begins.
        for id in unread {
            recompressProgress[id] = 0
            legSpans[id] = LegSpan(leg: .waitingToRead, start: 0, width: 1, began: Date())
        }
        // Now, or the last run's full bar shows until the first row reports.
        publishJobs()
        Task {
            // Phase 1 — the queued rows, through the shared queue: one pass per file, both legs.
            let pass: (ToolJob, @escaping @Sendable (Double) -> Void) async throws -> JobResult = { job, report in
                self.refusedByFolder[job.id] = nil
                do {
                    return try await self.runPass(job, engine: engine, report: report)
                } catch let failure as SaveFailure
                    where failure.reason == .noPermission || failure.reason == .folderGone {
                    let folder = self.activeSettings.folder ?? job.url.deletingLastPathComponent()
                    self.refusedByFolder[job.id] = folder.canonicalPath
                    throw failure
                }
            }
            // The reads owed are not kept waiting by the rest.
            async let reads: Void = runReadPhase(unread)
            await queue.run(pass, maxConcurrent: lanes, skipping: runSkipped)
            // Phase 2 — the armed rows, through the engine directly. SERIALISED after phase 1, not
            // alongside it: running both mechanisms at once would put 2 × the batch width of gs
            // processes on the machine, and the spec bounds the total to one normal batch. One
            // button, one bar, one cancel — and the bound holds by construction (Risk 2).
            // `runRecompressPhase` opens with the `runCancelled` guard, which is what makes a
            // cancel landing during phase 1 stop the run here instead of starting phase 2.
            await runRecompressPhase(plans, engine: engine)
            await reads
            // Files added after the queue's pass had ended are still this run's to process. A
            // version still being put in place is waited for, so the history records what was
            // delivered.
            while true {
                if !runCancelled,
                   queue.jobs.contains(where: { isStillQueued($0) && !runSkipped.contains($0.id) }) {
                    await queue.run(pass, maxConcurrent: lanes, skipping: runSkipped)
                } else if let id = runIDs.first(where: switchesInFlight.contains) {
                    await waitToSwitch(id)
                    endSwitch(id)
                } else {
                    break
                }
            }
            // Only once every leg has unwound: a row that delivered keeps both its files, however
            // late its second one is recorded.
            if runCancelled {
                let unfinished = Set(queue.jobs.filter {
                    if case .done = $0.state { return false }
                    return true
                }.map(\.id))
                // A row that failed gave the name back; a finished one may own the file now. Worked
                // out once: it looks at every name in the queue, on the main thread.
                let owned = reservedKeys(excluding: unfinished)
                for (id, url) in alternates where unfinished.contains(id)
                    && !owned.contains(FileNaming.reservationKey(for: url)) {
                    store.discard(url)
                }
            }
            // Read `lockedRun`/`runQueuedIDs` for the history entry BEFORE the resets below clear
            // them (spec §6.9) — this is the batch's one true "end", reached whether it ran to
            // completion or was cut short by `cancel()`.
            let recorded = recordBatchHistory(skipped: runSkipped.intersection(skippedRows).count)
            for id in runAnswered.subtracting(recorded) { correctHistory(for: id) }
            settleTotal(runCompleted.union(runAnswered))
            // A cancel before the read phase leaves its rows still waiting.
            if runCancelled {
                for id in unread { recompressProgress[id] = nil }
                publishJobs()
            }
            if runCancelled {
                stoppedRows.formUnion(queue.jobs.filter {
                    runQueuedIDs.contains($0.id) && isStillQueued($0) && !runSkipped.contains($0.id)
                }.map(\.id))
                for plan in plans where !runCompleted.contains(plan.id) {
                    stoppedRedos[plan.id] = plan.target
                }
            }
            if isQualityChange {
                for plan in plans where runRedoFailed.contains(plan.id) {
                    noteFailedChange(plan.id, to: plan.target)
                }
            }
            lastRun = runCancelled ? nil : batchStartTime.map { (Date().timeIntervalSince($0), Set(runIDs)) }
            heldNames.subtract(planned)
            lockedRun = nil
            runIDs = []
            runQueuedIDs = []
            runWeights = [:]
            runSkipped = []
            // Matches the reset above: left uncleared here, `runCompleted` would keep the finished
            // run's ids until the NEXT `compress()` zeroes it at its own start — a stale collection
            // outliving the run it was scoped to.
            runCompleted = []
            isStopping = false
            isRunning = false
            forgetReplacedSettingsForAnotherQuality()
            resumeEstimates()
            // A row still waiting takes its names afresh under the live settings: a cancelled
            // compress-less rescue gave its `-compressed` name up, and settings moved mid-run
            // were not applied.
            reserve(queue.jobs.filter(isStillQueued))
        }
    }

    // MARK: a change of quality for finished files

    /// Give the finished files among `ids` another quality, and the batch with them. A version kept
    /// from earlier is put back; the others are made again. No other file is touched, and those
    /// left out are not offered again until the batch's quality changes or they get their own.
    func changeQuality(to target: CompressPreset, ids: Set<ToolJob.ID>) async {
        guard canChangeQuality, let engine else {
            publishJobs()
            return
        }
        // Looked at afresh: the disk may have changed since the files were ticked.
        let files = qualityFiles()
        let changing = qualityChange(of: files, to: target, ticked: ids).changingIDs
        guard !changing.isEmpty else {
            publishJobs()
            return
        }
        preset = target
        for id in changing where overrides[id]?.preset != nil { replacedSettings[id] = target }
        restingRows = Set(files.map(\.id)).subtracting(changing)
        stoppedRedos = stoppedRedos.filter { !restingRows.contains($0.key) }
        qualityRun = QualityRun(target: target, files: files.filter { changing.contains($0.id) },
                                listed: jobs.map(\.id))
        await makeChanges(changing.map { ($0, target) }, isQualityChange: true, engine: engine)?.value
    }

    /// This looks at the disk: without its original, a file can only take a version kept from earlier.
    func canTryChangeAgain(_ id: ToolJob.ID) -> Bool {
        guard canChangeQuality, let target = failedChanges[id] else { return false }
        return !qualityChange(of: qualityFiles(only: [id]), to: target, ticked: [id]).changingIDs.isEmpty
    }

    /// The same change once more for the one file it failed on.
    func tryChangeAgain(_ id: ToolJob.ID) async {
        guard canTryChangeAgain(id), let target = failedChanges[id], let engine else {
            // The original may have gone since the button was drawn: draw it again.
            publishJobs()
            return
        }
        let files = qualityFiles(only: [id])
        // The change it belonged to may have been ended by an ordinary run, or followed by another
        // to the same quality, whose files stay counted.
        if let run = qualityRun, run.target == target {
            qualityRun = run.adding(files)
        } else {
            qualityRun = QualityRun(target: target, files: files, listed: jobs.map(\.id))
        }
        restingRows.remove(id)
        await makeChanges([(id, target)], isQualityChange: true, engine: engine)?.value
    }

    /// Gives finished files their new quality: versions kept from earlier are put back, then a run
    /// makes the others again. An ordinary run takes the waiting files and the owed reads as well.
    ///
    /// Returns the work of putting versions back, or nil when there are none and the run has begun.
    @discardableResult
    private func makeChanges(_ changes: [Change], isQualityChange: Bool,
                             engine: any Compressing) -> Task<Void, Never>? {
        let ids = Set(changes.map(\.id))
        stoppedRedos = stoppedRedos.filter { !ids.contains($0.key) }
        failedChanges = failedChanges.filter { !ids.contains($0.key) }
        isChangeStopped = false
        let listed = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        let kept = changes.filter { change in
            // Without its delivered file there is nothing to swap with: it is made again.
            guard let job = listed[change.id], let row = versions(for: job),
                  isFinishedFileThere(change.id) else { return false }
            return keptVersion(of: row, original: job.url)?.preset == change.target
        }
        guard !kept.isEmpty else {
            startChanges(changes, isQualityChange: isQualityChange, engine: engine)
            return nil
        }
        // All of them at once, or Start could come between two.
        for change in kept { _ = beginSwitch(change.id) }
        waitingToBeRemade = ids.subtracting(kept.map(\.id))
        isPuttingKeptVersionsBack = true
        return Task {
            var settled: Set<ToolJob.ID> = []
            for (id, target) in kept {
                guard !isChangeStopped, let job = jobs.first(where: { $0.id == id }),
                      isFinishedFileThere(id) else {
                    endSwitch(id)
                    continue
                }
                settled.insert(id)
                if await putInUse(.previous, for: job) {
                    clearReplacedSetting(id, madeAt: target)
                } else {
                    noteFailedChange(id, to: target)
                }
            }
            let rest = changes.filter { !settled.contains($0.id) }
            // A switch asked for meanwhile on one of these is let finish, as both write its files.
            while !isChangeStopped, let id = rest.first(where: { switchesInFlight.contains($0.id) })?.id {
                await waitToSwitch(id)
                endSwitch(id)
            }
            isPuttingKeptVersionsBack = false
            waitingToBeRemade = []
            if !isRebuildingVersion { isStopping = false }
            startChanges(rest, isQualityChange: isQualityChange, engine: engine)
        }
    }

    private func startChanges(_ changes: [Change], isQualityChange: Bool, engine: any Compressing) {
        guard !isChangeStopped, !isUpdating() else {
            for (id, target) in changes { stoppedRedos[id] = target }
            forgetReplacedSettingsForAnotherQuality()
            publishJobs()
            return
        }
        let listed = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        let redos = changes.compactMap { change -> (job: ToolJob, target: CompressPreset)? in
            guard let job = listed[change.id], hasQualityToChange(job) else { return nil }
            return (job, change.target)
        }
        guard !redos.isEmpty || (!isQualityChange && (healthyQueuedCount > 0 || !unreadJobs.isEmpty)) else {
            forgetReplacedSettingsForAnotherQuality()
            publishJobs()
            return
        }
        start(redos, isQualityChange: isQualityChange, engine: engine)
    }

    private func noteFailedChange(_ id: ToolJob.ID, to target: CompressPreset) {
        failedChanges[id] = target
        restingRows.insert(id)
    }

    /// Whether the run under way is only a change of quality: a file dropped meanwhile joins it.
    var isChangingQuality: Bool { isRunning && qualityRun != nil && runQueuedIDs.isEmpty }

    /// Where a finished file stands in the last change of quality, or nil without one.
    func qualityStanding(of id: ToolJob.ID) -> QualityRun.Standing? {
        guard let qualityRun else { return nil }
        // A file added since the change was asked for was never part of it.
        guard qualityRun.before[id] != nil else { return qualityRun.listed.contains(id) ? .stayed : nil }
        if isRunning, runIDs.contains(id), !runCompleted.contains(id) {
            return recompressProgress[id] == nil ? .waiting : .remaking
        }
        if failedChanges[id] != nil { return .failed }
        if stoppedRedos[id] != nil { return .notReached }
        guard let row = versionStore.versions(for: id) else { return .stayed }
        if let shipped = row.shipped, shipped.preset == qualityRun.target, shipped.variant != .original {
            return .changed
        }
        if isPuttingKeptVersionsBack { return .waiting }
        return isFutileAttempt(id, at: qualityRun.target) ? .noSmaller : .stayed
    }

    func cancel() {
        // Set FIRST: `queue.cancel()` can let phase 1 return before the next line runs, and the
        // phase-2 guard reads this flag.
        runCancelled = true
        isChangeStopped = isPuttingKeptVersionsBack
        isStopping = isRunning || isRebuildingVersion || isPuttingKeptVersionsBack
        queue.cancel()          // unwinds the queue's own task
        recompressTask?.cancel()// unwinds recompresses already in flight
        readTask?.cancel()
        for task in rebuildTasks.values { task.cancel() }
    }

    /// For a quit that is going ahead: stops all work, the estimates too, and forgets every password.
    func shutDown() {
        isShutDown = true
        cancel()
        for task in estimationTasks.values { task.cancel() }
        estimationTasks = [:]
        unlockedFiles = [:]
        // A password being tried is not kept when its answer comes.
        passwordChecks = [:]
    }

    /// Which of a run's two files have lost the form fields the original had.
    private struct LostFields {
        var shipped = false
        var parked = false
    }

    /// - Parameter password: opens the original and what was made from it.
    private func lostFields(of original: URL, shipped: URL, parked: URL?, password: FilePassword?) async -> LostFields {
        let lost = try? await offloadBlocking {
            guard Self.hasFormFields(original, password: password) else { return LostFields() }
            func lacks(_ url: URL) -> Bool {
                FileManager.default.fileExists(atPath: url.path) && !Self.hasFormFields(url, password: password)
            }
            return LostFields(shipped: lacks(shipped), parked: parked.map(lacks) ?? false)
        }
        return lost ?? LostFields()
    }

    /// Whether the PDF has a field a person could fill in. A signature's place is not one, or every
    /// signed file would be called a form, and nor is a push button.
    private nonisolated static func hasFormFields(_ url: URL, password: FilePassword?) -> Bool {
        guard let document = CGPDFDocument(url as CFURL) else { return false }
        if let password, !document.isUnlocked { document.unlockWithPassword(password.text) }
        guard let catalog = document.catalog else { return false }
        var form: CGPDFDictionaryRef?
        var list: CGPDFArrayRef?
        if CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
           CGPDFDictionaryGetArray(form, "Fields", &list), let list, CGPDFArrayGetCount(list) > 0 {
            return hasFillableField(in: list)
        }
        // Some files draw their fields on the pages and list none, and readers fill those in too.
        return (0..<document.numberOfPages).contains { index in
            var notes: CGPDFArrayRef?
            guard let page = document.page(at: index + 1)?.dictionary,
                  CGPDFDictionaryGetArray(page, "Annots", &notes), let notes else { return false }
            return (0..<CGPDFArrayGetCount(notes)).contains { index in
                var note: CGPDFDictionaryRef?
                var subtype: UnsafePointer<Int8>?
                guard CGPDFArrayGetDictionary(notes, index, &note), let note,
                      CGPDFDictionaryGetName(note, "Subtype", &subtype), let subtype,
                      strcmp(subtype, "Widget") == 0 else { return false }
                // It takes from its parents what it does not say itself.
                var type: String?
                var flags: CGPDFInteger?
                var field: CGPDFDictionaryRef? = note
                for _ in 0..<32 {
                    guard let current = field else { break }
                    type = type ?? fieldType(of: current)
                    flags = flags ?? fieldFlags(of: current)
                    field = nil
                    CGPDFDictionaryGetDictionary(current, "Parent", &field)
                }
                return isFillable(type: type, flags: flags)
            }
        }
    }

    private nonisolated static func hasFillableField(in list: CGPDFArrayRef) -> Bool {
        // The tree is the file's own: it can loop, or go deeper than the stack.
        var seen: Set<CGPDFDictionaryRef> = []
        func search(_ fields: CGPDFArrayRef, type: String?, flags: CGPDFInteger?, depth: Int) -> Bool {
            depth < 32 && (0..<CGPDFArrayGetCount(fields)).contains { index in
                var field: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(fields, index, &field), let field,
                      seen.insert(field).inserted else { return false }
                // A field takes from its parent what it does not say itself.
                let type = fieldType(of: field) ?? type
                let flags = fieldFlags(of: field) ?? flags
                var kids: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(field, "Kids", &kids), let kids, CGPDFArrayGetCount(kids) > 0 {
                    return search(kids, type: type, flags: flags, depth: depth + 1)
                }
                return isFillable(type: type, flags: flags)
            }
        }
        return search(list, type: nil, flags: nil, depth: 0)
    }

    private nonisolated static func fieldType(of field: CGPDFDictionaryRef) -> String? {
        var name: UnsafePointer<Int8>?
        guard CGPDFDictionaryGetName(field, "FT", &name), let name else { return nil }
        return String(cString: name)
    }

    private nonisolated static func fieldFlags(of field: CGPDFDictionaryRef) -> CGPDFInteger? {
        var flags: CGPDFInteger = 0
        return CGPDFDictionaryGetInteger(field, "Ff", &flags) ? flags : nil
    }

    private nonisolated static func isFillable(type: String?, flags: CGPDFInteger?) -> Bool {
        let isPushButton = type == "Btn" && (flags ?? 0) & (1 << 16) != 0
        return (type == "Tx" || type == "Ch" || type == "Btn") && !isPushButton
    }

    /// The engine writes the second version best-effort and describes it even when that copy
    /// failed. A version with no file behind it is not offered.
    private func droppingUnwrittenRunnerUp(_ outcome: RowOutcome, at url: URL?) -> RowOutcome {
        if let url, FileManager.default.fileExists(atPath: url.path) { return outcome }
        var outcome = outcome
        outcome.runnerUp = nil
        return outcome
    }

    // MARK: the single pass (spec §6.2/§6.4/§6.5/§6.8)

    /// What the compress leg left behind for the OCR leg to work with, and the result the row ships
    /// if nothing further happens. Carried as one value because its four fields only ever travel
    /// together — every early return below is `state.result`.
    private struct PassState {
        var outcome: RowOutcome
        /// The file this row delivers, once one exists. A no-gain (or failed) compress leg writes
        /// nothing, so it stays nil until the OCR leg delivers on its own.
        var delivered: URL?
        /// The retained second variant's file — attached whenever the DESCRIPTOR says one was kept,
        /// never keyed on which variant won the gate (spec §5's R7 reversal).
        var runnerUpFile: URL?
        var mrcReport: MRCDocumentReport?

        var result: JobResult {
            JobResult(outcome, outputURL: delivered, alternateURL: runnerUpFile,
                      mrcReport: mrcReport)
        }
    }

    /// One file's whole journey through the queue: compress first (Rungs 2/3 rasterise pages, which
    /// would destroy a pre-existing text layer — spec §6.2), the cancellation boundary, then OCR.
    ///
    /// Runs on this actor inside `ToolQueue`'s task group, so every ledger read and write here is
    /// serialised against every other row's; only the engines leave the actor.
    private func runPass(_ job: ToolJob, engine: any Compressing,
                         report: @escaping @Sendable (Double) -> Void) async throws -> JobResult {
        let verbs = effectiveVerbs(for: job.id)
        var state: PassState
        // The row's own wall-clock start (spec §6.8's "finished in 12 seconds") — set once, here,
        // regardless of which leg(s) this row runs.
        rowStartTimes[job.id] = Date()
        attachmentRefusals[job.id] = nil
        pendingSources[job.id] = FileStamp(job.url)
        let protection: Protection?
        do {
            protection = try await self.protection(of: job.url, for: job.id)
            try Task.checkCancellation()
            if let protection, !verbs.compress {
                throw TextOnLockedFileError(isLimitsOnly: protection.password == nil)
            }
        } catch {
            // As when a read fails: a row that will deliver nothing holds no name.
            if !(error is CancellationError) {
                releaseDelivery(for: job.id)
                releaseAlternate(for: job.id)
            }
            throw error
        }
        // No text goes into a locked file, nor is a failed compression made up for with it.
        let readsText = verbs.ocr && protection == nil

        if verbs.compress {
            // Read from the LEDGER, not from a snapshot: a row that joined this batch after it
            // started reserved its name at add time and is in no snapshot taken here. A row with no
            // reservation at all fails loudly rather than silently allocating a second, racing name
            // from inside the concurrent run (see `MissingOutputReservationError`).
            guard let output = reservedDelivery(for: job.id) else {
                throw MissingOutputReservationError()
            }
            // Hidden until it is whole and has a name: the reserved one may be taken meanwhile.
            let temp = WorkFiles.hiddenFile(.pass, beside: output)
            try WorkFiles.shared.claim(temp)
            defer { WorkFiles.shared.release(temp) }
            defer { try? FileManager.default.removeItem(at: temp) }
            let alternate = reservedAlternate(for: job.id)
            // Before the first await, per the concurrency-retrofit lesson: a row launched into a
            // batch that is already cancelling must not start an engine run.
            try Task.checkCancellation()
            // The compress leg's own composed slice (spec §6.8's continuous per-row fill): the
            // WHOLE range when nothing follows, else the leading half — the OCR leg takes the
            // rest. Captured as plain `Double`s (trivially `Sendable`) so the wrapped `progress`
            // closure below needs no actor hop per tick — only this ONE write, here, is isolated.
            let compressWeight = readsText ? Self.compressLegWeight : 1.0
            legSpans[job.id] = LegSpan(leg: .compress, start: 0, width: compressWeight, began: Date())
            let compressLegStarted = Date()
            do {
                let made = try await make(from: job.url, protection: protection, for: job.id,
                                          preset: effectivePreset(for: job.id), addingText: verbs.ocr,
                                          to: temp, alternate: alternate, engine: engine) { raw in
                    report(min(1, max(0, raw)) * compressWeight)
                }
                state = PassState(outcome: droppingUnwrittenRunnerUp(made.outcome, at: alternate),
                                  mrcReport: made.report)
                // Recorded on this, the SUCCESS path, only: a leg that threw (the rescue below)
                // completed nothing, and `measuredPageRate` must never be fed a partial measurement
                // as though it were a genuine one.
                compressLegDurations[job.id] = Date().timeIntervalSince(compressLegStarted)
                switch made.outcome.compress {
                case .noGain:
                    break       // writes nothing, so there is no output file to point at
                default:
                    pendingLostFields[job.id] = await lostFields(of: job.url, shipped: temp,
                                                                 parked: alternate,
                                                                 password: protection?.password)
                    do {
                        state.delivered = try await land(temp, as: output, of: job.url, for: job.id)
                    } catch {
                        // Nothing was delivered for it to be the second version of.
                        if let alternate { store.discard(alternate) }
                        throw error
                    }
                    // Attached whenever the DESCRIPTOR says a second variant was retained, never
                    // keyed on which one won the gate (spec §5's R7 reversal).
                    if state.outcome.runnerUp != nil { state.runnerUpFile = alternate }
                }
                noteLock(made.remarks, madeFrom: pendingSources[job.id], for: job.id)
            } catch let error as CompressError {
                switch error {
                case .ghostscriptFailed, .validationFailed:
                    // The file is readable — gs or validation failed on it. With the OCR verb on the
                    // row is RESCUED rather than failed (spec §6.5): the compress leg is recorded as
                    // skipped and the read runs against the original. With the verb off there is
                    // nothing to rescue it with.
                    guard readsText else { throw CompressLegFailure(cause: error) }
                    var problem = RowProblem.compressFailed
                    // How the engine words a run it gave up on, which has no case of its own.
                    if case .ghostscriptFailed(let why, _) = error, why.hasPrefix("timed out") {
                        problem = .compressTimedOut
                    }
                    let bytes = fileBytes(job.url) ?? 0
                    state = PassState(outcome: RowOutcome(originalBytes: bytes, finalBytes: bytes,
                                                          compress: .skipped(problem: problem)))
                case .encrypted, .corrupt, .sameInputOutput:
                    // `encrypted`/`corrupt`: OCR would fail identically, so the whole job fails.
                    // `sameInputOutput` is an internal guard and never rescues (spec §6.5's
                    // CompressError partition).
                    throw error
                }
            } catch where readsText && (error is AttachedFilesError || error is AttachmentTooLargeError) {
                // Adding text leaves the attached files where they are.
                let bytes = fileBytes(job.url) ?? 0
                attachmentRefusals[job.id] = error.localizedDescription
                state = PassState(outcome: RowOutcome(originalBytes: bytes, finalBytes: bytes,
                                                      compress: .skipped(problem: .compressFailed)))
            }
        } else {
            let bytes = fileBytes(job.url) ?? 0
            state = PassState(outcome: RowOutcome(originalBytes: bytes, finalBytes: bytes))
        }

        guard readsText else { return state.result }
        // The leg boundary. A compress delivery is atomic and complete, so a cancel landing here
        // keeps and banks it — "no partial output" binds WITHIN a leg, never across them — and the
        // row records why it is not searchable rather than reporting no OCR leg at all (spec §6.5).
        // A row that delivered NOTHING has nothing to bank, so it takes the queue's own cancel
        // semantics instead and returns to `.queued`: reporting it finished would mark a file the
        // batch never touched as done, under a caveat about a leg that never ran.
        if Task.isCancelled {
            guard state.delivered != nil else { throw CancellationError() }
            state.outcome.ocr = .cancelled
            return state.result
        }
        do {
            return try await runOCRLeg(job, state: state, report: report)
        } catch is UnwritableTextLayerError where attachmentRefusals[job.id] != nil {
            // Failing the row would drop why it was not compressed, and offer a retry of both.
            state.outcome.ocr = .failed(Self.unwritableAlphabet)
            return state.result
        }
    }

    /// The OCR leg: recognise ONCE from the ORIGINAL — better input than any compressed variant,
    /// and the results serve every variant the job delivers (spec §6.4) — then append the layer to
    /// each of them. Bounded to two files at a time (spec §6.8).
    private func runOCRLeg(_ job: ToolJob, state initial: PassState,
                           report: @escaping @Sendable (Double) -> Void) async throws -> JobResult {
        guard let ocrEngine else { throw MissingOCREngineError() }
        var state = initial
        // The OCR leg's own composed slice — the trailing half when a compress leg ran before it,
        // else the whole range (spec §6.8's continuous per-row fill). `effectiveVerbs` is a pure
        // function of already-current state, so recomputing it here (rather than threading it
        // through as a parameter) costs nothing and stays consistent with `runPass`'s own read.
        let ocrVerbs = effectiveVerbs(for: job.id)
        let ocrStart = ocrVerbs.compress ? Self.compressLegWeight : 0.0
        let ocrWidth = ocrVerbs.compress ? (1.0 - Self.compressLegWeight) : 1.0
        // Whether this leg is the only thing the row will deliver: the compress leg failed (the
        // rescue), found nothing to gain (its sibling), or was never on. Such a file carries no
        // compression, so it ships as `<name>-ocr.pdf` — naming it `-compressed` would be the lie
        // (spec §6.5).
        let destination: URL
        if let compressed = state.delivered {
            destination = compressed
        } else if state.outcome.compress == nil {
            // An OCR-only run reserved `<name>-ocr.pdf` at add time already.
            guard let reserved = reservedDelivery(for: job.id) else {
                throw MissingOutputReservationError()
            }
            destination = reserved
        } else {
            destination = try switchedDelivery(for: job.id)
        }
        // Deliberately derived from the binding above rather than re-tested later: `state.delivered`
        // is assigned as soon as this leg lands its own file, so a second read of it would answer
        // differently half way through.
        let ocrDelivers = state.delivered == nil

        // Two files read at once, whatever the batch width: in-flight 300-DPI rasters plus the
        // recognised runs they produce are already hundreds of megabytes at width 2 (the bound
        // `OCRViewModel` pinned, inherited here with its rationale).
        await acquireOCRSlot(for: job.id, start: ocrStart, width: ocrWidth)
        defer { releaseOCRSlot(for: job.id) }
        // Cancelled while waiting, with nothing delivered: the file was never started.
        if Task.isCancelled, ocrDelivers {
            rowStartTimes[job.id] = nil
            releaseDelivery(for: job.id)
            releaseAlternate(for: job.id)
            throw CancellationError()
        }

        // `delivers: true` means this leg is the ONLY thing the row will ship: a recognise or
        // append failure here must fail the whole job and give back both reserved names, exactly
        // as no rescue at all would (spec §6.5). `delivers: false` means a compress leg already
        // shipped something, so any OCR failure here degrades gracefully — kept file, honest
        // caveat, no manufactured claim.
        let flags = try await ocrLeg(for: job.id, recognising: job.url,
                                     compressedFrom: pendingSources[job.id],
                                     ocrEngine: ocrEngine,
                                     delivers: ocrDelivers,
                                     shippedSource: ocrDelivers ? job.url : destination,
                                     shippedDestination: destination,
                                     runnerUpFile: state.runnerUpFile,
                                     outcome: &state.outcome,
                                     report: { raw in report(ocrStart + min(1, max(0, raw)) * ocrWidth) },
                                     releaseOnFailure: { [self] in
                                         releaseDelivery(for: job.id)
                                         releaseAlternate(for: job.id)
                                     })
        guard let flags else { return state.result }
        // The ledger, not `destination`: a name found taken is changed as the file lands.
        if ocrDelivers { state.delivered = reservedDelivery(for: job.id) }
        pendingSearchable[job.id] = flags
        return state.result
    }

    /// The shared recognise → label → append sequence behind every OCR leg — the batch pass above
    /// and every re-run path (`rerunOCRLeg`) — so the searchability/flag/append rules (spec §6.4,
    /// amended 2026-07-30) live in exactly ONE place. `delivers` is the one real behavioural fork:
    /// when true, this leg is the row's only source of output, so a failure releases whatever it
    /// reserved (`releaseOnFailure`) and is rethrown; when false, a failure degrades gracefully —
    /// the row keeps whatever it already shipped and carries an honest caveat instead. Returns nil
    /// when the leg produced no flags to record (a genuine failure on the non-delivering path, or
    /// an OCR-only run that turned out to need no rescue at all).
    ///
    /// `compressed` is what the original looked like when the file being added to was made from it:
    /// the text of a different document must never land on it. A leg that delivers adds to the
    /// original itself, so there it is what the original looks like as the read begins.
    private func ocrLeg(for id: ToolJob.ID, recognising original: URL,
                        compressedFrom compressed: FileStamp?,
                        ocrEngine: any OCRing, delivers: Bool,
                        shippedSource: URL, shippedDestination: URL, runnerUpFile: URL?,
                        outcome: inout RowOutcome, report: @escaping @Sendable (Double) -> Void,
                        releaseOnFailure: () -> Void) async throws -> [VersionCardKey: Bool]? {
        let source = delivers ? FileStamp(original) : compressed
        // A missing original is the read's own failure to report.
        func originalHasChanged() -> Bool {
            guard let now = FileStamp(original) else { return false }
            return now != source
        }
        guard !originalHasChanged() else {
            outcome.ocr = .failed(OriginalChangedError.message)
            return nil
        }
        let recognised: RecognisedDocument
        do {
            recognised = try await ocrEngine.recognise(original, options: ocrOptions) { raw in
                report(raw)
            }
        } catch {
            // A read that failed AFTER a compress delivery never fails the job: the file is kept
            // and banked, and the row carries the caveat (spec §7's degraded family). No
            // searchability flags are written — a failed read is evidence of nothing, and a
            // manufactured "not searchable" would be as false as a manufactured "searchable".
            outcome.ocr = error is CancellationError
                ? .cancelled
                : .failed(error.localizedDescription)
            guard delivers else { return nil }
            // Nothing was delivered and nothing will be: both names go back and the row fails with
            // the original untouched — the worst case is identical to no rescue at all (spec §6.5).
            releaseOnFailure()
            throw error
        }

        // Again, since it can be replaced while it is being read.
        guard !originalHasChanged() else {
            outcome.ocr = .failed(OriginalChangedError.message)
            guard delivers else { return nil }
            releaseOnFailure()
            throw ChangedWhileReadError()
        }
        outcome.ocr = recognised.outcome
        // The Original reference row, and any parked variant that IS the original, are labelled
        // from the OUTCOME (spec §6.4, amended 2026-07-30): the engine returns `.alreadySearchable`
        // only after every page passed `pageHasText`, so that is the one evidence-backed claim. The
        // original itself is never appended to.
        let originalIsSearchable = recognised.outcome == .alreadySearchable
        var flags: [VersionCardKey: Bool] = [.originalReference: originalIsSearchable]
        // Read before any mutation below (this leg only ever touches `.bytes`, never `.kind`, but
        // capturing it here keeps the labelling decision independent of what follows either way).
        let retainedKind = outcome.runnerUp?.kind

        // Nothing to append, for three reasons the row must not confuse: every page already reads,
        // nothing usable was found, or the WinAnsi text layer this writer emits would lose most of
        // the letters — a page of `?` that passes every validation and misrepresents the user's
        // document.
        let layerIsUnwritable = recognised.textLayerWouldBeLost
        if layerIsUnwritable { outcome.ocr = .failed(Self.unwritableAlphabet) }
        guard case .added = recognised.outcome, !layerIsUnwritable else {
            if delivers {
                releaseOnFailure()
                // `.alreadySearchable`/`.tooFaint` deliver nothing and take the OCR-only pipeline's
                // own disposition; an unwritable layer had nothing else to hand over, so it fails.
                guard !layerIsUnwritable else { throw UnwritableTextLayerError() }
                return nil
            }
            // Every card carries the ORIGINAL's own answer here, because nothing was appended and
            // nothing was rebuilt out of something that reads differently. `.alreadySearchable` is
            // the engine's statement that every page already carried extractable text
            // (`RecognisedDocument.outcome`), and each variant that can exist beside that outcome
            // keeps the text: gs's arguments strip none (`CompressPreset.gsArguments`), Rung 2
            // re-embeds an extracted layer and verifies it or declines to gs
            // (`CompressEngine.bilevelCompress`), and Rung 3's R2 structural sweep refuses any
            // text-bearing page outright (`MRCClassifier.structure`). A hard-coded `false` denied
            // searchability of a delivered file that provably still reads — the criterion-3 lie
            // §6.4's Original labelling was already amended to kill, one card over. Every other
            // outcome on this arm (`.tooFaint`, a layer that cannot be written) leaves it false,
            // exactly as before.
            flags[.shipped] = originalIsSearchable
            // The parked `.original` is labelled from the outcome by §6.4's own rule; a retained
            // compress variant is labelled from the same evidence, by the paragraph above.
            if retainedKind != nil { flags[.runnerUp] = originalIsSearchable }
            return flags
        }

        // With some pages left out, a file with the layer is claimed neither way.
        let isPartial = !recognised.unwritablePages.isEmpty
        if isPartial { outcome.ocr = .failed(Self.somePagesUnwritable) }
        let claim: Bool? = isPartial ? nil : true

        do {
            let bytes = try await appendLayer(recognised, using: ocrEngine,
                                              reading: shippedSource, writing: shippedDestination,
                                              of: original, for: id,
                                              unless: { delivers && originalHasChanged() })
            flags[.shipped] = claim
            // The engine reported the COMPRESS artefact's size and the append has just grown the
            // file the user actually gets (`RowOutcome.finalBytes`' ownership note).
            if let bytes { outcome.finalBytes = bytes }
        } catch {
            if delivers {
                releaseOnFailure()
                throw error
            }
            // A variant that cannot carry the layer is labelled honestly and is never a job failure
            // (spec §6.4): the compress artefact stands exactly as it was delivered.
            if error is DeliveredFileChangedError {
                outcome.ocr = .failed(error.localizedDescription)
            } else {
                flags[.shipped] = false
                outcome.ocr = .failed(Self.words(for: error)
                                      ?? "Toolbox couldn't add the text to this PDF.")
            }
        }

        if let runnerUpFile, let retainedKind {
            if retainedKind == .original {
                flags[.runnerUp] = originalIsSearchable
            } else {
                do {
                    let bytes = try await appendLayer(recognised, using: ocrEngine,
                                                      reading: runnerUpFile, writing: runnerUpFile,
                                                      of: original, for: id)
                    flags[.runnerUp] = claim
                    // The two ways a scan came out must be measured at the same moment.
                    if let bytes { outcome.runnerUp?.bytes = bytes }
                } catch {
                    flags[.runnerUp] = false
                }
            }
        }
        return flags
    }

    /// Append one variant's copy of the layer. The engine only ever READS `source`, so the result
    /// goes to a temp beside the destination and is landed atomically — replacing the variant when
    /// it is being enriched in place, or arriving as a fresh file when this leg IS the delivery.
    /// Returns the size of what was written.
    private func appendLayer(_ recognised: RecognisedDocument, using ocrEngine: any OCRing,
                             reading source: URL, writing destination: URL,
                             of original: URL, for id: ToolJob.ID,
                             unless sourceHasChanged: () -> Bool = { false }) async throws -> Int? {
        let fm = FileManager.default
        let temp = WorkFiles.hiddenFile(.ocr, beside: destination)
        try WorkFiles.shared.claim(temp)
        defer { WorkFiles.shared.release(temp) }
        // Unlocked first: a copy of a locked file is locked too, and would stay behind.
        defer {
            fm.unlockCopy(at: temp)
            try? fm.removeItem(at: temp)
        }
        // Off the cooperative pool (§6.1): the append writes the whole file and reads it back to
        // validate, and parking a pool thread here would starve every other job in the batch.
        do {
            try await offloadBlocking { try ocrEngine.append(recognised, to: source, output: temp) }
        } catch {
            // The change is the reason, not whatever the append made of it.
            throw sourceHasChanged() ? ChangedWhileReadError() : saveFailure(error, saving: destination)
        }
        guard !sourceHasChanged() else { throw ChangedWhileReadError() }
        let bytes = fileBytes(temp)
        if source != destination {
            _ = try await land(temp, as: destination, suffix: "ocr", of: original, for: id)
        } else if versionStore.wasDelivered(destination) {
            guard let stamp = versionStore.deliveredStamp(destination) else {
                throw DeliveredFileChangedError()
            }
            // The same file without its text is no version to offer.
            var keys = reservedKeys()
            let slot = store.reserveURL(for: destination, suffix: "before-text", reserving: &keys)
            defer { store.discard(slot) }
            do {
                let written = try await store.replace(destination, with: temp, expecting: stamp,
                                                      parking: slot, parkingRequired: false)
                versionStore.noteDelivered(destination, as: written.stamp)
            } catch RunnerUpStore.ReplaceError.changed {
                throw DeliveredFileChangedError()
            }
        } else {
            _ = try fm.replaceItemAt(destination, withItemAt: temp)
        }
        return bytes
    }

    /// Gives a finished hidden file `name`, or the next free one when another file has taken it.
    private func land(_ temp: URL, as name: URL, suffix: String = "compressed",
                      of original: URL, for id: ToolJob.ID) async throws -> URL {
        let landed = try await store.land(temp, as: name) {
            nameBeside(name, suffix: suffix, of: original, for: id)
        }
        reservations[id, default: Reservation()].delivered = landed.url
        versionStore.noteDelivered(landed.url, as: landed.stamp)
        return landed.url
    }

    /// A failed write in words that name the folder, where they say more than the error does.
    private func saveFailure(_ error: Error, saving destination: URL) -> Error {
        let failure = error as? SaveFailure ?? SaveFailure(error, saving: destination)
        guard store.holds(destination) else { return failure.reason == .other ? error : failure }
        return failure.reason == .diskFull ? SaveFailure.startupDiskFull : error
    }

    /// Why a file could not be saved, for a row that keeps what it had. Nil for an error with
    /// nothing to say to a person.
    private static func words(for error: Error) -> String? {
        switch error {
        case RunnerUpStore.ReplaceError.changed:
            // One that is still there takes a new name instead.
            return "The compressed file is no longer where it was saved, so nothing was changed."
        case let refusal as RunnerUpStore.ReplaceError:
            return refusal.localizedDescription
        case let failure as SaveFailure where failure.reason != .other:
            return failure.summary
        case CompressError.encrypted:
            // It opened when this row was done.
            return OriginalChangedError.message
        case let failure as LockedPDF.Failure:
            return failure.errorDescription
        default:
            return nil
        }
    }

    /// Why compressing failed, in the words a file's first run would use.
    private static func cause(of error: Error) -> String? {
        switch error {
        case let failure as CompressError:
            switch failure {
            case .ghostscriptFailed, .validationFailed:
                return CompressLegFailure(cause: failure).errorDescription
            case .encrypted, .corrupt, .sameInputOutput:
                return failure.errorDescription
            }
        default:
            return (error as? LocalizedError)?.errorDescription
        }
    }

    /// Give back the `-compressed` name and take `<name>-ocr.pdf` instead — the ledger's ONE mid-run
    /// mutation (spec §6.5), through the same main-actor allocator every other reservation uses, so
    /// the rescue's name cannot collide with a concurrent add's.
    private func switchedDelivery(for id: ToolJob.ID) throws -> URL {
        guard let url = reserveDelivery(suffix: "ocr", for: id) else {
            throw MissingOutputReservationError()
        }
        return url
    }

    /// A file's size on disk, or nil when it cannot be measured — never a fabricated zero, which
    /// would read as "this file is empty" on a row and flip `RowOutcome.grew` on its own.
    private func fileBytes(_ url: URL) -> Int? {
        // A link reports its own size, not that of the file it points to.
        try? url.canonical.resourceValues(forKeys: [.fileSizeKey]).fileSize
    }

    /// The OCR leg's two slots (spec §6.8). Main-actor state throughout — every acquire and release
    /// happens on this actor — so the count needs no lock.
    private static let ocrConcurrency = 2
    private static let unwritableAlphabet = "Toolbox can't add this alphabet yet."
    static let somePagesUnwritable = "Some pages aren't searchable. \(unwritableAlphabet)"
    private var ocrLegsInFlight = 0
    private var ocrLegWaiters: [CheckedContinuation<Void, Never>] = []

    /// Take a slot, suspending until one frees. The wait is deliberately not cancellable: every
    /// holder releases on unwind, so the queue always drains, and a leg resumed after a cancel
    /// simply observes it at its own next checkpoint.
    private func acquireOCRSlot(for id: ToolJob.ID, start: Double, width: Double) async {
        if ocrLegsInFlight < Self.ocrConcurrency {
            ocrLegsInFlight += 1
        } else {
            legSpans[id] = LegSpan(leg: .waitingToRead, start: start, width: width, began: Date())
            publishJobs()
            await withCheckedContinuation { continuation in
                ocrLegWaiters.append(continuation)
            }
        }
        readingRows.insert(id)
        // Begins with the slot, so the row's time left never counts the wait.
        legSpans[id] = LegSpan(leg: .ocr, start: start, width: width, began: Date())
        publishJobs()
    }

    /// Hand the slot straight to the next waiter rather than decrementing and re-incrementing — the
    /// gap between the two would let a third leg in ahead of one already queued.
    private func releaseOCRSlot(for id: ToolJob.ID) {
        readingRows.remove(id)
        readRows.insert(id)
        if !Task.isCancelled, let span = legSpans[id], inspections[id]?.hasTextLayer != true,
           let pages = inspections[id]?.pageCount {
            readSeconds += Date().timeIntervalSince(span.began)
            readPages += Double(pages)
        }
        if ocrLegWaiters.isEmpty {
            ocrLegsInFlight -= 1
        } else {
            ocrLegWaiters.removeFirst().resume()
        }
    }

    // MARK: the direct-engine recompress (R8/R10–R13)

    /// The armed rows, through the engine directly. A sliding window of the same width as a normal
    /// batch, mirroring `ToolQueue.execute` — launch the next as each finishes, never add-all,
    /// which would ignore the cap.
    private func runRecompressPhase(_ plans: [RecompressPlan], engine: any Compressing) async {
        // The gate that makes Cancel work during phase 1. `queue.cancel()` cancels the queue's own
        // task and `queue.run` then returns NORMALLY, so without this the recompress phase would
        // start as though the cancel had never happened — and `recompressTask` is nil for the whole
        // of phase 1, which is why cancelling that alone cannot cover this window.
        guard !runCancelled, !plans.isEmpty else { return }
        let task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                var iterator = plans.makeIterator()
                var running = 0
                while true {
                    // Asked each time: a read that ends gives its place back.
                    let width = await self?.freeLanes ?? 1
                    while running < width, !Task.isCancelled, let plan = iterator.next() {
                        running += 1
                        group.addTask { await self?.recompress(plan, engine: engine) }
                    }
                    guard await group.next() != nil else { break }
                    running -= 1
                }
            }
        }
        recompressTask = task
        await task.value
        recompressTask = nil
    }

    private var freeLanes: Int { max(1, lanes - queue.lanesHeld) }

    /// Whether the run has new files or redos beside the reads still owed.
    private var runHasFiles = false

    /// How many of the reads still owed run at once: one place is left for a file where there is one.
    private var readsAtOnce: Int {
        runHasFiles ? min(Self.ocrConcurrency, max(1, lanes - 1)) : Self.ocrConcurrency
    }

    private func holdLanes(forReads count: Int) {
        queue.lanesHeld = min(count, readsAtOnce)
    }

    /// The rows whose read was cancelled: the OCR leg alone, onto the files they already delivered.
    private func runReadPhase(_ ids: [ToolJob.ID]) async {
        defer { holdLanes(forReads: 0) }
        guard !runCancelled, !ids.isEmpty else { return }
        let atOnce = readsAtOnce
        let task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for id in ids.prefix(atOnce) { group.addTask { await self?.readText(id) } }
                var waiting = ids.dropFirst(atOnce).makeIterator()
                var left = ids.count
                while await group.next() != nil {
                    // After a cancel too: each returns at once, and takes down its row's progress.
                    if let id = waiting.next() { group.addTask { await self?.readText(id) } }
                    left -= 1
                    await self?.holdLanes(forReads: left)
                }
            }
        }
        readTask = task
        await task.value
        readTask = nil
    }

    private func readText(_ id: ToolJob.ID) async {
        await waitToSwitch(id)
        var finished = false
        defer {
            recompressProgress[id] = nil
            if finished { runCompleted.insert(id) }
            endSwitch(id)
            publishJobs()
        }
        guard !Task.isCancelled,
              let job = queue.jobs.first(where: { $0.id == id }),
              case .done(var outcome) = job.state,
              let row = versionStore.versions(for: id), let shipped = row.shipped else { return }
        func refuse(_ note: String) {
            recompressErrors[id] = note
            // A missing file is not held against the row: `unreadJobs` looks for it itself.
            if FileManager.default.fileExists(atPath: job.url.path),
               FileManager.default.fileExists(atPath: shipped.url.path) {
                refusedReads.insert(id)
            }
            runRedoStarted.insert(id)
            runRedoFailed.insert(id)
            finished = true
        }
        func obstacle() -> String? {
            guard FileManager.default.fileExists(atPath: job.url.path) else {
                return "The original file is no longer where it was. Add it again from where it is now."
            }
            // A file that is not the one delivered is the user's now, and is not written to.
            guard versionStore.isAsDelivered(shipped.url) else {
                return "The compressed file has moved or changed, so no text was added. "
                    + "Add the original again for a new one."
            }
            return nil
        }
        if let note = obstacle() {
            refuse(note)
            return
        }
        // What is parked now, which a version switch may have changed since the pass.
        let parked = row.runnerUp.map {
            RetainedVariant(kind: $0.variant, bytes: $0.bytes, searchable: false)
        }
        // One made from another original does not get this one's text.
        // Nor is it added a second time to a version that has it.
        let readsParked = row.runnerUp?.source == shipped.source && row.searchableByCard[.runnerUp] != true
        outcome.runnerUp = readsParked ? parked : nil
        outcome.finalBytes = shipped.bytes
        let searchable = await rerunOCRLeg(
            for: id, original: job.url, compressedFrom: shipped.source,
            winner: shipped.url, runnerUp: readsParked ? row.runnerUp?.url : nil,
            from: 0, outcome: &outcome,
            started: { runRedoStarted.insert(id) },
            report: { [weak self] fraction in
                Task { @MainActor in
                    guard let self, self.recompressProgress[id] != nil else { return }
                    self.recompressProgress[id] = fraction
                    self.publishJobs()
                }
            })
        guard outcome.ocr != .cancelled else { return }
        // A file that went while it waited or was being read is offered again once it is back.
        if case .failed = outcome.ocr,
           !FileManager.default.fileExists(atPath: job.url.path)
            || !FileManager.default.fileExists(atPath: shipped.url.path),
           let note = obstacle() {
            refuse(note)
            return
        }
        finished = true
        if outcome.isDegraded { runRedoDegraded.insert(id) }
        if !readsParked { outcome.runnerUp = parked }
        readOutcomes[id] = outcome
        versionStore.setShipped(FileVersion(url: shipped.url, bytes: outcome.finalBytes,
                                            preset: shipped.preset, variant: shipped.variant,
                                            source: shipped.source,
                                            lacksFormFields: shipped.lacksFormFields),
                                for: id)
        // `setShipped` moves the row's preset to the file's; a later no-gain attempt must stand.
        versionStore.recordAttempt(row.lastAttemptPreset, for: id)
        if let parked = row.runnerUp, let bytes = outcome.runnerUp?.bytes {
            versionStore.setSlot(.runnerUp, to: FileVersion(url: parked.url, bytes: bytes,
                                                            preset: parked.preset,
                                                            variant: parked.variant,
                                                            source: parked.source,
                                                            lacksFormFields: parked.lacksFormFields),
                                 for: id)
        }
        for (card, isSearchable) in searchable {
            versionStore.setSearchable(isSearchable, card: card, for: id)
        }
        correctHistory(for: id)
    }

    /// A recompress attempt's two reserved artefacts — `plan.temp` and `plan.runnerUp` — neither of
    /// which was committed. Shared by every exit path of `recompress` and `commit` that leaves
    /// nothing landed: a "can't happen" branch is not a reason to leak a cache file and a
    /// dot-temp for the rest of the session.
    private func discardArtefacts(of plan: RecompressPlan) {
        try? FileManager.default.removeItem(at: plan.temp)
        store.discard(plan.runnerUp)
    }

    /// The OCR leg of the two NON-batch call sites — the quality re-run and the switch re-run
    /// (spec §6.4: "quality re-runs / change-quality regeneration: the regenerated file gets the
    /// layer re-applied"). It is `runOCRLeg`'s sequence with the parts a re-run cannot reach
    /// removed: the compress leg has already delivered, so there is no contingency name to reserve
    /// and no reservation to release, and the row's own file is never at stake.
    ///
    /// Recognises ONCE from the ORIGINAL — better input than any regenerated variant, and the same
    /// runs serve both files — then appends to the regenerated winner and to a retained runner-up,
    /// never to the untouched original, re-stating what it wrote onto `outcome`.
    ///
    /// The returned map is what each regenerated card can honestly claim. An ABSENT key means this
    /// re-run produced no evidence about that file (the verb was off, or the read failed), and the
    /// caller drops the row's old claim rather than carrying it onto new bytes — the flags describe
    /// the BYTES, and a claim inherited from the file this one replaced is the lie §6.4 forbids.
    private func rerunOCRLeg(for id: ToolJob.ID, original: URL, compressedFrom source: FileStamp?,
                             winner: URL, runnerUp: URL?,
                             from sliceStart: Double? = nil,
                             evenWithTextOff: Bool = false,
                             outcome: inout RowOutcome,
                             started: () -> Void = {},
                             report: @escaping @Sendable (Double) -> Void)
        async -> [VersionCardKey: Bool] {
        guard evenWithTextOff || effectiveVerbs(for: id).ocr, let ocrEngine else { return [:] }
        // By default the trailing half of the row's composed ring — the compress leg took the
        // leading half (`runPass`'s split, which the re-run paths mirror so the row's label and ETA
        // describe the leg actually running rather than the one its last batch left behind).
        let start = sliceStart ?? Self.compressLegWeight
        let width = 1 - start
        // The same width-2 bound the batch leg takes: a re-run phase runs one engine call per
        // performance core, and the recognised runs behind each are hundreds of megabytes.
        await acquireOCRSlot(for: id, start: start, width: width)
        defer { releaseOCRSlot(for: id) }
        // The wait for a slot outlasts a Cancel.
        guard !Task.isCancelled else {
            outcome.ocr = .cancelled
            return [:]
        }
        started()

        // A re-run always follows a compress leg that already delivered `winner` (the only caller,
        // `recompress`, invokes this after `case .compressed = outcome.compress`), so this leg never
        // delivers on its own — `delivers: false` takes the shared function's graceful-degradation
        // path throughout (`runOCRLeg`'s own rule), and there is nothing to release on failure.
        do {
            return try await ocrLeg(for: id, recognising: original, compressedFrom: source,
                                    ocrEngine: ocrEngine,
                                    delivers: false,
                                    shippedSource: winner, shippedDestination: winner,
                                    runnerUpFile: runnerUp,
                                    outcome: &outcome,
                                    report: { raw in report(start + min(1, max(0, raw)) * width) },
                                    releaseOnFailure: {}) ?? [:]
        } catch {
            // Unreachable: `delivers: false` never throws. Kept as a defensive fallback so this
            // stays non-throwing if that ever changed.
            return [:]
        }
    }

    private func recompress(_ plan: RecompressPlan, engine: any Compressing) async {
        let fm = FileManager.default
        defer { WorkFiles.shared.release(plan.temp) }
        runRedoStarted.insert(plan.id)
        // A recompress always reads the ORIGINAL input (D2 — never the compressed output), so a
        // missing original stops this row before it starts; its shipped result and versions stay
        // exactly as they are, and the rest of the batch is unaffected (R10).
        guard fm.fileExists(atPath: plan.url.path) else {
            recompressErrors[plan.id] = "The original file is no longer where it was"
            runRedoFailed.insert(plan.id)
            runCompleted.insert(plan.id)
            publishJobs()
            return
        }
        recompressProgress[plan.id] = 0
        publishJobs()
        let id = plan.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.recompressProgress[id] != nil else { return }
                self.recompressProgress[id] = fraction
                self.publishJobs()
            }
        }
        let source = FileStamp(plan.url)
        // The compress leg's own slice of this row's ring: the whole range when nothing follows it,
        // else the leading half — the OCR leg takes the rest (`runPass`'s split).
        let wantsText = effectiveVerbs(for: plan.id).ocr
        legSpans[plan.id] = LegSpan(leg: .compress, start: 0, width: wantsText ? Self.compressLegWeight : 1,
                                    began: Date())
        do {
            try WorkFiles.shared.claim(plan.temp)
            let protection = try await self.protection(of: plan.url, for: plan.id)
            // No text goes into a locked file.
            let compressWeight = wantsText && protection == nil ? Self.compressLegWeight : 1.0
            legSpans[plan.id] = LegSpan(leg: .compress, start: 0, width: compressWeight, began: Date())
            let made = try await make(from: plan.url, protection: protection, for: plan.id, preset: plan.target,
                                      addingText: wantsText, to: plan.temp, alternate: plan.runnerUp,
                                      engine: engine) { raw in
                report(min(1, max(0, raw)) * compressWeight)
            }
            var outcome = made.outcome
            // The engine may return normally after its own final checkpoint (`CompressEngine`'s
            // last `Task.checkCancellation()` precedes the rename-and-return), so a cancel landing
            // in that window arrives here as a successful outcome — committing it would overwrite
            // the file the user already has, which is exactly what R9 forbids.
            try Task.checkCancellation()
            outcome = droppingUnwrittenRunnerUp(outcome, at: plan.runnerUp)
            // The layer goes back onto what this run just regenerated (spec §6.4). A no-gain (or
            // skipped) verdict wrote no artefact, so there is nothing to append to and nothing to
            // commit — `commit`'s own arms take those.
            var searchable: [VersionCardKey: Bool] = [:]
            if case .compressed = outcome.compress, protection == nil {
                searchable = await rerunOCRLeg(for: plan.id, original: plan.url,
                                               compressedFrom: source, winner: plan.temp,
                                               runnerUp: outcome.runnerUp == nil ? nil : plan.runnerUp,
                                               outcome: &outcome, report: report)
                // The second leg boundary, on the same rule as the first: a cancel that landed
                // inside the read must not reach the commit.
                try Task.checkCancellation()
            }
            let lost = await lostFields(of: plan.url, shipped: plan.temp, parked: plan.runnerUp,
                                        password: protection?.password)
            await waitToSwitch(plan.id)
            do {
                defer { endSwitch(plan.id) }
                try Task.checkCancellation()
                try await commit(outcome, plan: plan, source: source, report: made.report,
                                 searchable: searchable, lost: lost, isLocked: protection != nil)
                if case .compressed = outcome.compress {
                    noteLock(made.remarks, madeFrom: source, for: plan.id)
                }
                if case .compressed = outcome.compress, !runRedoFailed.contains(plan.id) {
                    clearReplacedSetting(plan.id, madeAt: plan.target)
                }
                if outcome.isDegraded { runRedoDegraded.insert(plan.id) }
            }
            // R13: a result larger than the version they had still ships — they chose the quality —
            // with honest sizes. The engine guarantees it is smaller than the ORIGINAL; anything
            // else came back `.noGain`.
            //
            // Last, once both descriptions are recorded and the row is released: the question and the
            // saved preference read the row's versions, and the latter switches them. A re-run's
            // pair is a FRESH choice: a quality says nothing about how the page looks (spec §7).
            if case .compressed = outcome.compress { surfaceConsent(for: plan.id) }
        } catch is CancellationError {
            // Cancelled. On the throwing path the engine's atomic-write contract left no output;
            // on the post-checkpoint path its result exists at plan.temp (and, when the engine
            // produced one, its alternate at plan.runnerUp) — the two lines below remove both.
            // Nothing was committed either way,
            // so the row keeps its previous result (R9).
            discardArtefacts(of: plan)
            recompressProgress[plan.id] = nil
            publishJobs()
            return
        } catch {
            discardArtefacts(of: plan)
            runRedoFailed.insert(plan.id)
            // An explicit button press NEVER fails silently (R12), and the version they kept is
            // named so the message is actionable. Every error reaching here left the shipped file
            // exactly as it was. A no-gain row has no shipped file at all (`ingestCompletedJobs`'s
            // `.noGain` arm records `shipped: nil`), so it must not be told it "kept" a version it
            // never received.
            let why = Self.words(for: error) ?? Self.cause(of: error)
            if let shipped = versionStore.versions(for: plan.id)?.shipped {
                // The original in use was never made at a quality.
                let kept = versionStore.versions(for: plan.id)?.madeAt.map { "\($0.title) version" }
                    ?? "original"
                if isFinishedFileThere(plan.id) {
                    noteKept(plan.id, why.map { "\($0) You still have your \(kept)." }
                        ?? "Recompress failed — kept your \(kept)")
                } else {
                    // With the saved file gone, "your file" can only be read as that one.
                    noteKept(plan.id, why?.replacingOccurrences(of: "Your file is unchanged.",
                                                                with: "Your original is unchanged.")
                        ?? "Recompress failed.")
                }
            } else if let why, error is LockedPDF.Failure || why == OriginalChangedError.message {
                recompressErrors[plan.id] = why
            } else {
                recompressErrors[plan.id] = why.map {
                    $0.contains("unchanged") ? $0 : "\($0) This file is unchanged."
                }
                    ?? "Recompress failed — this file is unchanged"
            }
        }
        recompressProgress[plan.id] = nil
        runCompleted.insert(plan.id)
        publishJobs()
    }

    /// Land one recompress outcome. The version the user has is copied to its cache slot
    /// before the fresh result takes its name, so it survives every failure path; a no-gain commits
    /// nothing and clears nothing.
    ///
    /// `async` because the file transfers below must not run on the main actor, while every state
    /// mutation here stays on it, in runs uninterrupted between the awaits. Two things can now
    /// interleave at those awaits and neither changes an outcome: another row's commit, which
    /// touches only its own id and its own pre-reserved paths; and `cancel()`, which only flags and
    /// cancels: its discard sweep runs after every phase and covers the batch's runner-up names,
    /// never the separate reservation a plan carries. A cancel does not reach a replacement already
    /// begun, which runs to completion.
    ///
    /// `searchable` is what THIS re-run's OCR leg observed, per card. Every card it regenerated is
    /// relabelled from it, and a card the map has no entry for loses its claim rather than keeping
    /// the replaced file's (`rerunOCRLeg`'s note).
    private func commit(_ outcome: RowOutcome, plan: RecompressPlan, source: FileStamp?,
                        report: MRCDocumentReport?,
                        searchable: [VersionCardKey: Bool], lost: LostFields,
                        isLocked: Bool) async throws {
        let fm = FileManager.default
        // Both early returns below are unreachable by construction — a plan is only built for an
        // ARMED row, and `recompressState`'s own `guard let row = versions(for: job)` means a row
        // with no store entry never arms (a no-gain row DOES get an entry, with `shipped: nil`);
        // and `CompressEngine` never returns an outcome without a compress leg — and both clean up
        // anyway: an early return that leaves the temp file and the runner-up reservation behind
        // would leak them for the session, and a "can't happen" is not a reason to leak.
        guard let row = versionStore.versions(for: plan.id) else {
            discardArtefacts(of: plan)
            return
        }
        let shippedBytes: Int
        let variant: EngineVariant
        var runnerUp: FileVersion?
        switch outcome.compress {
        case .compressed:
            // `finalBytes`, never the compress leg's `after`: the OCR leg's append grows the file
            // the user actually receives and re-stats it, and the ingest path records the shipped
            // card from that same number (`RowOutcome.finalBytes`' ownership note). A card showing
            // the pre-append figure is the wrong number.
            shippedBytes = outcome.finalBytes
            // Both facts come from the outcome itself: the winner from `shippedVariant`, and
            // whether anything was parked from the DESCRIPTOR — re-deriving the parked file's kind
            // from its byte count here is how the R7 asymmetry creeps back in (spec §5).
            variant = outcome.shippedVariant ?? .plain
            if let retained = outcome.runnerUp {
                runnerUp = FileVersion(url: plan.runnerUp, bytes: retained.bytes,
                                       preset: plan.target, variant: retained.kind,
                                       source: source, lacksFormFields: lost.parked)
            }
        case .noGain:
            // Nothing was written, so there is nothing to commit — and nothing to clear. The
            // shipped version, its URL and its parked versions all stay (R12); the attempt is
            // recorded so re-selecting this preset shows the futile caption rather than re-running
            // a known-futile job (R6).
            discardArtefacts(of: plan)
            futileAttempts.insert(futileKey(plan.id, at: plan.target))
            versionStore.recordAttempt(plan.target, for: plan.id)
            return
        case .skipped, nil:
            // A recompress always runs the compress leg, so neither a skipped leg nor an absent
            // one can reach here — cleaned up regardless, as above.
            discardArtefacts(of: plan)
            return
        }
        // The row's file now: a version chosen since the plan was made can have moved it.
        let current = row.shipped?.url ?? plan.output
        // The result of another document is not a version of this one to be replaced by it.
        let isAnotherOriginal = Self.isFromAnotherOriginal(row.shipped, now: source)
        var delivered: URL?
        if let old = row.shipped, !isAnotherOriginal, versionStore.isAsDelivered(current),
           let stamp = versionStore.deliveredStamp(current) {
            do {
                let written = try await store.replace(current, with: plan.temp, expecting: stamp,
                                                      parking: plan.parked, parkingRequired: false)
                versionStore.noteDelivered(current, as: written.stamp)
                delivered = current
                // With no room for the old version, the one kept before it is still there to offer.
                if written.parked {
                    // Replacing the previous slot discards the file the old occupant held —
                    // the cache never accumulates superseded versions.
                    versionStore.setSlot(.previous,
                                         to: FileVersion(url: plan.parked, bytes: old.bytes,
                                                         preset: old.preset, variant: old.variant,
                                                         source: old.source,
                                                         lacksFormFields: old.lacksFormFields),
                                         for: plan.id)
                    // The demoted file's claim travels into the slot with it — CARRIED, never
                    // recomputed: its bytes have not changed, and this re-run read nothing about
                    // them. An absent claim carries across as absent, which also clears whatever
                    // the slot's last occupant left.
                    versionStore.setSearchable(row.searchableByCard[.shipped], card: .previous,
                                               for: plan.id)
                } else if old.variant != .original {
                    // A copy of the original can be taken again; a result cannot.
                    recompressErrors[plan.id] = "Your previous \(old.preset.title) version "
                        + "could not be kept."
                }
            } catch RunnerUpStore.ReplaceError.changed {
                // Saved into or moved since: it takes a name below.
            }
        }
        if delivered == nil {
            // A file still under the row's name is the user's own, another document's result or the
            // copy that only had text added, and stays. That copy's name is no name for a
            // compressed file even once it has gone.
            let isTaken = fm.fileExists(atPath: current.path)
                || row.shipped == nil && versionStore.wasDelivered(current)
            let name = isTaken ? nameBeside(current, of: plan.url, for: plan.id) : current
            delivered = try await land(plan.temp, as: name, of: plan.url, for: plan.id)
        }
        let destination = delivered ?? current
        versionStore.setShipped(FileVersion(url: destination, bytes: shippedBytes,
                                            preset: plan.target, variant: variant, source: source,
                                            lacksFormFields: lost.shipped),
                                for: plan.id)
        forgetRefusedRead(plan.id)
        versionStore.setOriginalBytes(outcome.originalBytes, for: plan.id)
        versionStore.setSlot(.runnerUp, to: runnerUp, for: plan.id)
        if runnerUp == nil {
            store.discard(plan.runnerUp)
            // A question with one answer is no question: this re-run kept no second variant, so a
            // sheet still queued from the row's earlier delivery would offer a choice between two
            // files when only one now exists.
            pendingConsents.removeAll { $0 == plan.id }
        }
        // Every card this re-run regenerated is relabelled from ITS OWN append result; a card with
        // no entry loses its claim rather than keeping the replaced file's (spec §6.4). The
        // Original reference is the exception in both directions: the file is untouched, so this
        // run's reading of it is written when there is one and its earlier answer stands when
        // there is not.
        versionStore.setSearchable(searchable[.shipped], card: .shipped, for: plan.id)
        versionStore.setSearchable(searchable[.runnerUp], card: .runnerUp, for: plan.id)
        if let original = searchable[.originalReference] {
            versionStore.setSearchable(original, card: .originalReference, for: plan.id)
        }
        if let report { rerunReports[plan.id] = report }
        if row.shipped != nil, destination != current {
            noteMoved(plan.id, from: current, to: destination, originalChanged: isAnotherOriginal)
        }
        noteReading(outcome.ocr, for: plan.id, isLocked: isLocked)
    }

    /// The queue's outcome is the first pass's, so what a later read found is kept here: it is why
    /// a version without the text says so, after a switch too.
    private func noteReading(_ reading: OCROutcome?, for id: ToolJob.ID, isLocked: Bool = false) {
        guard reading != .cancelled, var outcome = latestOutcome(for: id) else { return }
        // Nil is a file made without text: what an earlier read found says nothing about it, while
        // a read still owed stays owed.
        if reading == nil {
            switch outcome.ocr {
            case .failed, .tooFaint: break
            // Text never goes into a locked file, so none is owed to it.
            case .cancelled where isLocked: break
            default: return
            }
        }
        let wasUnread = outcome.ocr == .cancelled
        outcome.ocr = reading
        readOutcomes[id] = outcome
        if wasUnread { correctHistory(for: id) }
    }

    private func latestOutcome(for id: ToolJob.ID) -> RowOutcome? {
        if let read = readOutcomes[id] { return read }
        guard case .done(let outcome)? = queue.jobs.first(where: { $0.id == id })?.state else { return nil }
        return outcome
    }

    // MARK: per-file estimate

    /// The caller publishes, once for however many rows it schedules.
    private func scheduleEstimate(for job: ToolJob, inFull: Bool = false) {
        estimationTasks[job.id]?.cancel()
        // Nothing is sampled while a run is on: it is asked again once the run ends.
        guard !isRunning, !isShutDown else {
            estimationTasks[job.id] = nil
            analysingIDs.remove(job.id)
            analyses[job.id]?.isFinal = false
            return
        }
        analysingIDs.insert(job.id)
        let alone = !inFull && isFarDownTheList(job)
        if alone { chosenAlone.insert(job.id) } else { chosenAlone.remove(job.id) }
        // The estimator prices every preset in one pass, so the preset half of the rebuild rule
        // is its own; what only this side knows is the row's opt-out (spec §6.7 honesty — a row
        // that will not be rebuilt must not be priced from the rebuild's reduction).
        let mrcEligible = overrides[job.id]?.rebuildScan ?? true
        let password = currentPassword(for: job)
        let source = lookAtOriginal(of: job)
        if isEstimateOutdated(job) { analyses[job.id] = nil }

        estimationTasks[job.id] = Task { [weak self] in
            guard let self else { return }
            var latest = CompressEstimator.Analysis()
            for await analysis in self.estimator.analyse(job.url, mrcEligible: mrcEligible,
                                                         keeps: self.scanPreference.variant,
                                                         first: self.effectivePreset(for: job.id),
                                                         onlyFirst: alone, password: password) {
                // What was on its way at the cancel describes a file or settings the row has left.
                guard !Task.isCancelled else { return }
                latest = analysis
                // A row being priced again keeps its old figures until there is a new one.
                if self.analyses[job.id] == nil || !latest.estimates.isEmpty {
                    self.analyses[job.id] = latest
                    self.estimatedFrom[job.id] = source
                }
                self.inspections[job.id]?.contentType = latest.contentType
                self.publishJobsSoon()
            }
            guard !Task.isCancelled else { return }
            latest.isFinal = true
            self.analyses[job.id] = latest
            self.estimatedFrom[job.id] = source
            // Inspection's second pass (spec §6.6): the classification behind the Ready screen's
            // meta line only exists once this analysis lands, and it can legitimately never land
            // (the analysis is time-boxed). The two writes race in either order — the inspection
            // reads `analyses` when it lands first, this patches it when it lands second.
            self.inspections[job.id]?.contentType = latest.contentType
            self.analysingIDs.remove(job.id)
            self.estimationTasks[job.id] = nil
            self.publishJobsSoon()
        }
    }

    /// Looks at the disk, so never call it to draw.
    @discardableResult
    func lookAtOriginal(of job: ToolJob) -> FileStamp? {
        let stamp = FileStamp(job.url)
        // The rows and the footer hold the size they first read. A file now missing keeps it.
        if let stamp, stamp != originalsSeen[job.id] { QueueByteFormat.forgetSize(of: job.id) }
        originalsSeen[job.id] = stamp
        return stamp
    }

    private func isEstimateOutdated(_ job: ToolJob) -> Bool {
        guard analyses[job.id] != nil, let source = estimatedFrom[job.id],
              let seen = originalsSeen[job.id] else { return false }
        return seen != source
    }

    /// A colour scan is priced at the version that would be delivered, which the rebuild preference
    /// decides.
    private func priceScansAgain() {
        for job in queue.jobs where analyses[job.id]?.contentType == .scanColour
            || analyses[job.id]?.isFinal != true {
            if case .failed = job.state { continue }
            if isDone(job) {
                // Its old figures must not stay, and new ones are for when they are asked for.
                analyses[job.id] = CompressEstimator.Analysis(contentType: analyses[job.id]?.contentType)
                guard estimationTasks[job.id] != nil else { continue }
            }
            scheduleEstimate(for: job)
        }
        publishJobs()
    }

    private func isFarDownTheList(_ job: ToolJob) -> Bool {
        isStillQueued(job)
            && !queue.jobs.lazy.filter { self.isStillQueued($0) }.prefix(Self.rowsPricedInFull)
                .contains { $0.id == job.id }
    }

    private func holdEstimates() {
        for (id, task) in estimationTasks {
            task.cancel()
            // A row being priced again still has its old figures, and is owed new ones.
            analyses[id]?.isFinal = false
        }
        estimationTasks = [:]
        analysingIDs = []
    }

    private func resumeEstimates() {
        for job in queue.jobs where owesEstimate(job) { scheduleEstimate(for: job) }
        publishJobs()
    }

    /// A finished file has its size: figures for making it again wait until they are asked for.
    private func owesEstimate(_ job: ToolJob) -> Bool {
        guard isStillQueued(job) else { return false }
        guard let analysis = analyses[job.id], analysis.isFinal else { return true }
        return chosenAlone.contains(job.id) && analysis.estimates[effectivePreset(for: job.id)] == nil
    }

    /// Prices the finished files at every quality, where that is not done yet: for a view that
    /// shows what another quality would make of them.
    func priceFinishedRows() {
        guard !isRunning else { return }
        for job in queue.jobs where hasQualityToChange(job) { lookAtOriginal(of: job) }
        for job in queue.jobs where hasQualityToChange(job) && estimationTasks[job.id] == nil
            && (analyses[job.id]?.isFinal != true || chosenAlone.contains(job.id) || isEstimateOutdated(job))
            // Given up on now, it would not be asked for again once the file is back.
            && !isOriginalMissing(for: job) {
            scheduleEstimate(for: job, inFull: true)
        }
        publishJobs()
    }

    /// That view has gone. The figures it got are kept, and the rest are owed again.
    func stopPricingFinished() {
        for job in queue.jobs where isDone(job) {
            guard let task = estimationTasks.removeValue(forKey: job.id) else { continue }
            task.cancel()
            analysingIDs.remove(job.id)
            analyses[job.id]?.isFinal = false
        }
        publishJobs()
    }

    func isPricing(_ id: ToolJob.ID) -> Bool { estimationTasks[id] != nil }

    /// Prices in full the rows that have no figure for the quality now chosen for them.
    private func priceTheChosenQuality(of jobs: [ToolJob]) {
        for job in jobs where chosenAlone.contains(job.id)
            && analyses[job.id]?.estimates[effectivePreset(for: job.id)] == nil {
            scheduleEstimate(for: job, inFull: true)
        }
    }

    /// Estimates and inspections arrive several times a file, and each publish redraws the list.
    private func publishJobsSoon() {
        guard !isPublishOwed else { return }
        isPublishOwed = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.isPublishOwed = false
            self?.publishJobs()
        }
    }

    /// A preset change is a republish for a row that has a figure for every quality: analysing
    /// again would blank the whole list into its "analysing" state on every preset click.
    private func reestimatePendingJobs() {
        priceTheChosenQuality(of: queue.jobs.filter { !isDone($0) })
        publishJobs()
    }

    private func isDone(_ job: ToolJob) -> Bool {
        if case .done = job.state { return true }
        return false
    }

    private func isStillQueued(_ job: ToolJob) -> Bool {
        if case .queued = job.state { return true }
        return false
    }

    /// Drop estimate/analysing bookkeeping for jobs no longer in the queue (e.g. after
    /// `clearList()`), so it never grows unbounded across a long session.
    private func pruneStaleEstimateState() {
        let liveIDs = Set(rawJobs.map(\.id))
        analyses = analyses.filter { liveIDs.contains($0.key) }
        estimatedFrom = estimatedFrom.filter { liveIDs.contains($0.key) }
        originalsSeen = originalsSeen.filter { liveIDs.contains($0.key) }
        analysingIDs = analysingIDs.filter { liveIDs.contains($0) }
        chosenAlone = chosenAlone.filter { liveIDs.contains($0) }
        versionStore.retain(only: liveIDs)
        // `pendingPresets` takes over `jobPresets`' in-flight role and, unlike it, is consumed on
        // ingest — but only for a `.done` job. A `.failed` job never reaches `ingestCompletedJobs`'s
        // switch, so its entry is never consumed and would outlive the row without this line.
        // `recompressErrors` is cleared only at the start of the next run and on a preset change,
        // neither of which fires when a row is simply removed.
        pendingPresets = pendingPresets.filter { liveIDs.contains($0.key) }
        pendingSearchable = pendingSearchable.filter { liveIDs.contains($0.key) }
        // The banner counts this list, so an id nothing backs any more would
        // ask about a file that is gone — and `⊗ Clear` reaches rows that are still queued for one.
        pendingConsents = pendingConsents.filter { liveIDs.contains($0) }
        postponedScans = postponedScans.filter { liveIDs.contains($0) }
        // The reservation ledger is queue-lifetime, so this sweep IS its release path (spec §6.5):
        // a row cleared or removed gives its names straight back, and re-adding a same-named file
        // is not pushed onto `-compressed-1.pdf` by an entry nothing owns any more.
        reservations = reservations.filter { liveIDs.contains($0.key) }
        overrides = overrides.filter { liveIDs.contains($0.key) }
        inspections = inspections.filter { liveIDs.contains($0.key) }
        unlockedFiles = unlockedFiles.filter { liveIDs.contains($0.key) }
        lockNotes = lockNotes.filter { liveIDs.contains($0.key) }
        passwordChecks = passwordChecks.filter { liveIDs.contains($0.key) }
        passwordRefusals = passwordRefusals.filter { liveIDs.contains($0.key) }
        skippedRows = skippedRows.filter { liveIDs.contains($0) }
        stoppedRows = stoppedRows.filter { liveIDs.contains($0) }
        stoppedRedos = stoppedRedos.filter { liveIDs.contains($0.key) }
        queuedReads = queuedReads.filter { liveIDs.contains($0) }
        // A removed row's figures still count towards its entry while another of its rows is listed.
        let liveEntries = Set(counted.filter { liveIDs.contains($0.key) }.map(\.value.entry))
        counted = counted.filter { liveEntries.contains($0.value.entry) }
        cutShortEntries.formIntersection(liveEntries)
        totalHolds = totalHolds.filter { liveIDs.contains($0.key) }
        restingRows = restingRows.filter { liveIDs.contains($0) }
        replacedSettings = replacedSettings.filter { liveIDs.contains($0.key) }
        failedChanges = failedChanges.filter { liveIDs.contains($0.key) }
        if let run = qualityRun, !liveIDs.isSuperset(of: run.before.keys) {
            qualityRun = run.keeping { liveIDs.contains($0) }
        }
        recompressErrors = recompressErrors.filter { liveIDs.contains($0.key) }
        keptVersionNotes = keptVersionNotes.filter { liveIDs.contains($0.key) }
        rerunReports = rerunReports.filter { liveIDs.contains($0.key) }
        readOutcomes = readOutcomes.filter { liveIDs.contains($0.key) }
        refusedReads = refusedReads.filter { liveIDs.contains($0) }
        movedNotes = movedNotes.filter { liveIDs.contains($0.key) }
        pendingSources = pendingSources.filter { liveIDs.contains($0.key) }
        pendingLostFields = pendingLostFields.filter { liveIDs.contains($0.key) }
        switchFailures = switchFailures.filter { liveIDs.contains($0.key) }
        futileAttempts = futileAttempts.filter { liveIDs.contains($0.id) }
        // `switchesInFlight` gates `compress()`/`canCompress`/`clearList()` (a416a19/0edc769):
        // an id orphaned here — e.g. a row cleared mid-switch — would leave those refused for the
        // rest of the session even after the re-run's own tail has nothing left to clear it with.
        switchesInFlight = switchesInFlight.filter { liveIDs.contains($0) }
        rerunProgress = rerunProgress.filter { liveIDs.contains($0.key) }
        // Batch progress bookkeeping (spec §6.8): a row cleared or removed carries none of this
        // with it, and `batchRowIDs` emptying out entirely is exactly how `clearList()` makes
        // `batchProgress` go back to nil (`updateBatchProgress`'s own guard).
        legSpans = legSpans.filter { liveIDs.contains($0.key) }
        rowStartTimes = rowStartTimes.filter { liveIDs.contains($0.key) }
        rowDurations = rowDurations.filter { liveIDs.contains($0.key) }
        compressLegDurations = compressLegDurations.filter { liveIDs.contains($0.key) }
        batchRowIDs = batchRowIDs.filter { liveIDs.contains($0) }
        for (id, task) in estimationTasks where !liveIDs.contains(id) {
            task.cancel()
            estimationTasks[id] = nil
        }
    }

    /// Rebuild the published `jobs` from `rawJobs` plus the local estimate/analysing overlay.
    /// Never overrides a state the queue has already moved past `.queued` (running/done/failed
    /// stay exactly as the queue reports them).
    private func publishJobs() {
        jobs = rawJobs.map { job in
            var display = job
            // Keyed by the ROW's effective preset (spec §6.1): the batch preset's estimate on an
            // overridden row is two different numbers for one file, so the fix belongs here rather
            // than at each site that renders it.
            display.estimate = analyses[job.id]?.estimates[effectivePreset(for: job.id)]
            if let rerunReport = rerunReports[job.id] { display.mrcReport = rerunReport }
            if let read = readOutcomes[job.id] { display.state = .done(read) }
            if let failure = switchFailures[job.id] {
                // Deliberately ahead of the re-run overlay: a failure recorded by the re-run's own
                // tail lands while the id is still in `switchesInFlight`, and the row must show
                // the failure rather than a progress bar for work that has stopped. The row drops
                // its capsule and byte badge with the outcome, which is the point — they described
                // a file that is no longer there.
                display.state = .failed(failure)
            } else if let fraction = recompressProgress[job.id] {
                display.state = .running(fraction)
            } else if let fraction = rerunProgress[job.id] {
                // R10 re-run overlay: the queue still reports the job `.done`, but the switch is
                // re-computing it, so the row shows progress until the re-run lands. Only the
                // genuine engine re-run populates `rerunProgress` (set by `rerunForSwitch`); a
                // plain instant swap only sets `switchesInFlight` as a re-entrancy guard and must
                // keep rendering the row's normal `.done`/`.doneHeavy` state throughout (R4/R7).
                display.state = .running(fraction)
            } else if analysingIDs.contains(job.id), isStillQueued(job) {
                display.state = .analysing
            }
            return display
        }
        updateBatchProgress()
    }

    // MARK: derived arming (R1/R3/R6/R7)

    /// What selecting the current preset means for one finished row (R1/R6/R7). Derived on every
    /// read from the row's versions and futile records — never stored, so re-selecting the row's
    /// own preset disarms it with nothing to unwind (R3).
    enum RowRecompressState: Equatable {
        case none
        /// This row already came back with no saving at that preset; saying so beats re-running it.
        case futile(CompressPreset)
        /// The parked previous version was made at that preset — switch, don't recompute.
        case instantSwitch(CompressPreset)
        /// Will recompress at that preset when the button is pressed.
        case armed(CompressPreset)
    }

    /// - Parameter batch: the batch quality to answer for; nil means the chosen one.
    func recompressState(for job: ToolJob, batch: CompressPreset? = nil) -> RowRecompressState {
        // Nothing arms mid-run: the selector is disabled for the duration (R9), and an armed row
        // whose file is being rewritten underneath it would be describing a moving target.
        guard !isRunning else { return .none }
        // Nor while kept versions are put back: nothing can start, and the list is drawn after each
        // one, when looking for every row's files would hold the change up.
        guard !isPuttingKeptVersionsBack else { return .none }
        // Another batch quality would arm these again.
        guard !restingRows.contains(job.id) || (batch ?? preset) != preset else { return .none }
        guard hasQualityToChange(job), let row = versions(for: job) else { return .none }
        // The ROW's preset, not the batch's (spec §6.1): an overridden row is armed against what
        // it would actually run at, and equals the batch preset whenever it overrides nothing.
        let target = effectivePreset(for: job.id, batch: batch)
        // Ahead of the row-preset check on purpose: a row that came back no-gain at its own preset
        // must show the futile caption rather than read as a plain, unremarkable finished row.
        if futileAttempts.contains(futileKey(job.id, at: target)) { return .futile(target) }
        // Asked for on purpose and not made yet, which its own quality or a kept version would hide.
        if stoppedRedos[job.id] == target,
           row.shipped?.variant == .original || !isFinishedFileThere(job.id) { return .armed(target) }
        if row.rowPreset == target { return .none }
        // The parked FILE, never the record alone. A slot is routinely recorded with nothing behind
        // it, as the cache can be emptied from outside, so offering `.instantSwitch` off the record advertises a
        // switch the row cannot honour, and pressing it would put a failure note on a row the user
        // never selected. Falling through to `.armed` is the honest answer: the
        // version can only come back by being made again. Checked on every read rather than cached,
        // exactly as `isOriginalMissing` is and for the same reason — there is no file watcher, so
        // a stored answer would go stale silently — and reached only by a row whose parked preset
        // already matches the target.
        // One that a stopped change did not get to is Start's to put back, so it reads as armed.
        if row.previous?.preset == target, stoppedRedos[job.id] != target,
           keptVersion(of: row, original: job.url) != nil {
            return .instantSwitch(target)
        }
        return .armed(target)
    }

    /// Whether the row is a finished file that can be compressed again. A failed one never is (its
    /// recourse is adding the file again), nor one whose compress leg never ran or was skipped, nor
    /// one whose delivered file could not be backed any more.
    func hasQualityToChange(_ job: ToolJob) -> Bool {
        guard case .done(let outcome) = job.state else { return false }
        switch outcome.compress {
        case nil, .skipped: return false
        case .compressed, .noGain: return versions(for: job) != nil
        }
    }

    /// The rows one press would recompress (R5's M).
    var armedJobs: [ToolJob] {
        jobs.filter { if case .armed = recompressState(for: $0) { return true }; return false }
    }

    var armedCount: Int { armedJobs.count }

    // MARK: the armed row's prediction (R16)

    /// The analysis behind a row's estimates — exposed so the prediction's calibration can be
    /// asserted against the same numbers the row displays.
    func analysis(for job: ToolJob) -> CompressEstimator.Analysis? { analyses[job.id] }

    /// A recompress reads the original, so a row without it cannot be made again. Looked for on
    /// every call: there is no file watcher, and a stored answer would go stale.
    func isOriginalMissing(for job: ToolJob) -> Bool {
        !FileManager.default.fileExists(atPath: job.url.path)
    }

    /// The row's predicted size at `target`, or nil when no confident number can be given.
    func prediction(for job: ToolJob, at target: CompressPreset) -> Int? {
        if case .about(let bytes) = forecast(for: job, at: target) { return bytes }
        return nil
    }

    /// The size of the file a finished row has now. One that was made no smaller can still have been
    /// given text.
    func bytesInUse(_ job: ToolJob, _ row: RowVersions) -> Int {
        row.shipped?.bytes ?? latestOutcome(for: job.id)?.finalBytes ?? row.originalBytes
    }

    /// What running the row at `target` is expected to give, or nil when that is not known.
    ///
    /// The estimator's figure is calibrated by what the engine actually did, but only when the
    /// same path is expected to run again: the row's `rebuildScan` opt-out, `.scanColour` and a
    /// preset other than `.maximumQuality`. A ratio learned on one path does not transfer to the
    /// other.
    ///
    /// Nil too when the file was last seen edited since it was estimated.
    func forecast(for job: ToolJob, at target: CompressPreset) -> SizeClaim? {
        guard let analysis = analyses[job.id],
              let raw = analysis.estimates[target]?.predictedBytes,
              let original = originalsSeen[job.id], original == estimatedFrom[job.id] else { return nil }
        let row = versions(for: job)
        if row == nil, isDone(job) { return nil }
        let addsText = effectiveVerbs(for: job.id).ocr && !analysis.isProtected
        let inUse = row.map { bytesInUse(job, $0) } ?? 0
        let unscaled = SizeClaim(estimate: raw, scaled: raw, original: original.size, inUse: inUse,
                                 addsText: addsText)
        // No scaling makes a figure of it.
        guard case .about = unscaled else { return unscaled }

        // What the last run did to another document says nothing about this one.
        if let shipped = row?.shipped, !shipped.isFromAnotherOriginal(than: original),
           // A shipped `.original` is the untouched input, not an engine result — there is no
           // observed ratio in it to calibrate with.
           shipped.variant != .original,
           // `contentType` is nil when the analysis timed out or failed — `Analysis`'s own doc
           // says a caller reasoning about the engine path (R16) must not assume one. A shipped
           // `.mrc` variant is only ever produced on a `.scanColour` row, so that gives an
           // effective classification even when the analysis itself came back unknown; otherwise
           // withhold calibration rather than silently reading "unknown" as "not scanColour".
           let classification = analysis.contentType ?? (shipped.variant == .mrc ? .scanColour : nil) {
            let targetWantsMRC = (overrides[job.id]?.rebuildScan ?? true)
                && classification == .scanColour && target != .maximumQuality
                && inspections[job.id]?.canRebuild(.scanColour) != false
                // Rebuilt all the same, but the other version is the one delivered and priced.
                && scanPreference != .realPaper
            let shippedWasMRC = shipped.variant == .mrc
            if targetWantsMRC == shippedWasMRC {
                // Qualities are measured one at a time: the shipped one's figure may still be coming.
                guard let baseline = analysis.estimates[shipped.preset]?.predictedBytes,
                      baseline > 0 else { return nil }
                let scaled = Int((Double(shipped.bytes) / Double(baseline)) * Double(raw))
                return SizeClaim(estimate: raw, scaled: scaled, original: original.size, inUse: inUse,
                                 addsText: addsText)
            }
        }
        return unscaled
    }

    // MARK: heavy-version switch (R8–R11)

    /// The versions available for `job`, or nil when the row has none to show. A row whose switch
    /// could not be honoured stops advertising versions it can no longer back (the stale-label bug class above).
    func versions(for job: ToolJob) -> RowVersions? {
        guard switchFailures[job.id] == nil else { return nil }
        return versionStore.versions(for: job.id)
    }

    /// Rows OCR MADE searchable — the copy this feeds ("N files are now searchable", "made
    /// searchable") claims an action, so a file that arrived with a text layer of its own does not
    /// count however searchable the delivered file is. Still the STORE's flags, never
    /// `job.state`'s outcome, which is stale after a re-run and disagrees by design on the
    /// all-lossy path; the original's own flag is what separates "we did this" from "it was
    /// already so". The header and the footer read THIS figure, so those two cannot disagree; the
    /// banked history record derives itself from the same `madeSearchable` predicate but reads the
    /// store directly, since a row mid-switch-failure is deliberately invisible to `versions(for:)`.
    var searchableRowCount: Int {
        jobs.filter { Self.madeSearchable(versions(for: $0)) }.count
    }

    /// Shared by `searchableRowCount` and the history record, so the live figure and the banked one
    /// can never be derived two different ways.
    static func madeSearchable(_ row: RowVersions?) -> Bool {
        guard let row else { return false }
        return row.searchableByCard[.shipped] == true && row.searchableByCard[.originalReference] != true
    }


    /// The before/after byte pair `job` contributes to the batch totals, or nil when the row has
    /// shipped nothing (queued/running/failed/no-gain/OCR). `after` is always the SHIPPED version's
    /// size, so a switch or a recompress keeps the totals in step with the row's own badge.
    func displayedSizes(for job: ToolJob) -> (before: Int, after: Int)? {
        guard let row = versions(for: job), let shipped = row.shipped else { return nil }
        return (row.originalBytes, shipped.bytes)
    }

    /// Puts one of a file's offered versions in use, one entry point for all four display
    /// keys. The partition is total, and each arm owns its own guarding:
    ///
    /// - `.shipped` is already in use — no guard, no insert, no state change;
    /// - `.runnerUp`/`.previous` delegate to `useVersion`, which checks AND sets `switchesInFlight`
    ///   in its own synchronous prefix. Taking that guard here as well would make every delegated
    ///   switch a silent no-op: a re-entrancy flag set twice is not double safety;
    /// - `.originalReference` is this type's own sequence, and takes the guard itself — no
    ///   `rerunForSwitch` hand-off exists on that path, so nothing else would ever clear it.
    func useCard(_ key: VersionCardKey, for job: ToolJob) async {
        if key != .shipped { scanNotice = nil }
        switch key {
        case .shipped: return
        case .runnerUp: await useVersion(.runnerUp, for: job)
        case .previous: await useVersion(.previous, for: job)
        case .originalReference: await useOriginalReference(for: job)
        }
    }

    /// `useCard` for a view that offers to look again: false, with nothing done or recorded against
    /// the row, when the finished file is not where it was saved.
    @discardableResult
    func useCardIfStillSaved(_ key: VersionCardKey, for job: ToolJob) async -> Bool {
        guard isFinishedFileThere(job.id) else { return false }
        await useCard(key, for: job)
        return true
    }

    /// Switch the row back to its untouched input (design screen 07 makes the Original row a radio
    /// target). The original is COPIED — never moved, never appended to, never parked: it stays
    /// exactly where the user keeps it (spec §6.4).
    ///
    /// With no room to keep the version it takes away, the switch is refused and nothing changes.
    private func useOriginalReference(for job: ToolJob) async {
        guard !isRunning, !isUpdating() else { return }
        // Checked and set in this synchronous prefix, before anything is waited for — a second tap
        // must observe the guard already taken.
        guard await beginSwitchByHand(job.id) else { return }
        defer { endSwitch(job.id) }
        guard let row = versions(for: job),
              let shipped = row.shipped,
              let originalURL = row.originalURL,
              // Already in use: a second switch would list the original twice and park it over the
              // compressed version the first switch preserved. A copy made before the original
              // changed is not the original.
              shipped.variant != .original
                || Self.isFromAnotherOriginal(shipped, now: FileStamp(originalURL)) else { return }

        let fm = FileManager.default
        guard fm.fileExists(atPath: shipped.url.path) else {
            reportKeptVersion(job.id, RunnerUpStore.ReplaceError.changed)
            return
        }
        let temp = WorkFiles.hiddenFile(.original, beside: shipped.url)
        // Refused only once a quit has begun.
        guard (try? WorkFiles.shared.claim(temp)) != nil else { return }
        defer { WorkFiles.shared.release(temp) }
        defer { try? fm.removeItem(at: temp) }
        // Before the copy: an original saved during it then counts as changed, never as this one.
        let source = FileStamp(originalURL)
        do {
            try await offloadBlocking {
                defer { FileManager.default.unlockCopy(at: temp) }
                // A link would be copied as a link, and saving into it would change the original.
                try FileManager.default.copyItem(at: originalURL.canonical, to: temp)
            }
        } catch {
            // Nothing has moved; record nothing. An explicit button press never fails silently
            // (R12), and the version they still have is named so the message is actionable.
            reportKeptVersion(job.id, SaveFailure(error, saving: shipped.url))
            return
        }

        // The input may have been replaced since it was added: what was copied is its size now.
        let originalBytes = fileBytes(temp) ?? row.originalBytes
        let isAnotherOriginal = Self.isFromAnotherOriginal(shipped, now: source)

        func landBeside() async {
            do {
                let free = try await land(temp, as: nameBeside(shipped.url, of: job.url, for: job.id),
                                          of: job.url, for: job.id)
                versionStore.setOriginalBytes(originalBytes, for: job.id)
                versionStore.setShipped(FileVersion(url: free, bytes: originalBytes, preset: row.rowPreset,
                                                    variant: .original, source: source),
                                        for: job.id)
                versionStore.setSearchable(row.searchableByCard[.originalReference],
                                           card: .shipped, for: job.id)
                noteMoved(job.id, from: shipped.url, to: free, originalChanged: isAnotherOriginal)
                settleTotal([job.id])
                publishJobs()
            } catch {
                reportKeptVersion(job.id, error)
            }
        }
        guard !isAnotherOriginal, versionStore.isAsDelivered(shipped.url),
              let stamp = versionStore.deliveredStamp(shipped.url) else {
            await landBeside()
            return
        }

        // Where the displaced file goes. `.previous` is its natural home, but taking that slot when
        // it is OCCUPIED DISCARDS the version parked there (`setSlot`'s R14 rule) — one tap turning
        // a three-card row into two, under a popover header promising the switch stays available
        // until quit. The runner-up slot is free in exactly that case, so the park uses it and all
        // three versions survive; the two-slot cap (spec §5) is respected either way, because this
        // fills the free slot rather than evicting an offered version. With both slots occupied
        // there is nowhere left and the R14 discard stands.
        let slot: VersionSlot = row.previous != nil && row.runnerUp == nil ? .runnerUp : .previous
        var reserved = reservedKeys()
        // Each slot's own suffix keeps the two apart in the shared cache root (`reserveURL`'s note).
        let parked = slot == .runnerUp
            ? store.reserveURL(for: job.url, reserving: &reserved)
            : versionStore.reservePreviousURL(for: job.url, reserving: &reserved)
        let parkedName = FileNaming.reservationKey(for: parked)
        heldNames.insert(parkedName)
        defer { heldNames.remove(parkedName) }
        let written: (stamp: FileStamp?, parked: Bool)
        do {
            written = try await store.replace(shipped.url, with: temp, expecting: stamp,
                                              parking: parked, parkingRequired: true)
        } catch RunnerUpStore.ReplaceError.changed where fm.fileExists(atPath: shipped.url.path) {
            await landBeside()
            return
        } catch {
            // Refused with the shipped file exactly as it was: nothing to unwind or to record.
            reportKeptVersion(job.id, error)
            return
        }
        versionStore.noteDelivered(shipped.url, as: written.stamp)

        // Replacing the slot discards whatever the old occupant held (R14) — which is why the slot
        // above is chosen to be an empty one wherever the row has one.
        versionStore.setSlot(slot,
                             to: FileVersion(url: parked, bytes: shipped.bytes,
                                             preset: shipped.preset, variant: shipped.variant,
                                             source: shipped.source,
                                             lacksFormFields: shipped.lacksFormFields),
                             for: job.id)
        versionStore.setOriginalBytes(originalBytes, for: job.id)
        versionStore.setShipped(FileVersion(url: shipped.url, bytes: originalBytes,
                                            preset: row.rowPreset, variant: .original,
                                            source: source),
                                for: job.id)
        // The flags describe the BYTES, so they travel with them — onto the card the file actually
        // landed in, never the slot name this path used to assume — but ONLY when the row has flags
        // at all: on a compress-only row a `?? false` default here would manufacture a claim the
        // row has no evidence for in either direction (spec §6.4). Nor is one made up for a result
        // that was claimed neither way.
        if !row.searchableByCard.isEmpty {
            versionStore.setSearchable(row.searchableByCard[.shipped],
                                       card: slot == .runnerUp ? .runnerUp : .previous, for: job.id)
            versionStore.setSearchable(row.searchableByCard[.originalReference] ?? false,
                                       card: .shipped, for: job.id)
        }
        clearNotesSettledBySwitch(job.id)
        settleTotal([job.id])
        publishJobs()
    }

    /// The switch to a parked version. Instant when the parked file still
    /// exists; if the RUNNER-UP has vanished, honestly re-runs the job and applies the requested
    /// switch on completion (R10).
    ///
    /// Returns whether the switch LANDED synchronously — the only truthful seam for a caller
    /// that needs to know without inferring it from a side-effect dictionary some failure arms
    /// never touch. A hand-off to
    /// `rerunForSwitch` has not landed by the time this returns — the re-run's own tail decides
    /// that later — so it reports `false` here too, same as every other non-landed arm.
    @discardableResult
    func useVersion(_ slot: VersionSlot, for job: ToolJob) async -> Bool {
        // R9's sixth mutating control: a row can still read `.doneHeavy` between `compress()`
        // starting and phase 2 reaching it, so without this guard a switch here could start a
        // second engine run for the same file phase 2's commit is about to replace.
        guard !isRunning, !isUpdating() else { return false }
        // Re-entrancy guard: a second tap (either slot) before the
        // first switch lands would otherwise interleave two swaps on the same paths off-main-actor.
        // `switchesInFlight` is `@Published`, so inserting/removing it already republishes the
        // view on its own — no `publishJobs()` call is needed purely to reflect membership.
        // Must be checked and set in this synchronous prefix, before anything is waited for.
        func version(in slot: VersionSlot) -> FileVersion? {
            slot == .runnerUp ? versions(for: job)?.runnerUp : versions(for: job)?.previous
        }
        let wanted = version(in: slot)
        guard await beginSwitchByHand(job.id) else { return false }
        // A preference that was switching the row may have moved the version to another place.
        func isWanted(_ version: FileVersion?) -> Bool {
            guard let version, let wanted else { return false }
            return version.variant == wanted.variant && version.preset == wanted.preset
                && version.bytes == wanted.bytes && version.source == wanted.source
        }
        let places: [VersionSlot] = [slot, .runnerUp, .previous]
        guard let place = places.first(where: { isWanted(version(in: $0)) }) else {
            endSwitch(job.id)
            return isWanted(versions(for: job)?.shipped)
        }
        return await putInUse(place, for: job)
    }

    /// The switch itself. The caller holds the row's guard, which this releases.
    private func putInUse(_ slot: VersionSlot, for job: ToolJob) async -> Bool {
        guard let row = versions(for: job),
              let shipped = row.shipped,
              let parked = slot == .runnerUp ? row.runnerUp : row.previous else {
            endSwitch(job.id)
            return false
        }
        // What an earlier press said is not about this one.
        clearKeptNote(job.id)
        // Cleared before every return except the hand-off to `rerunForSwitch`, which owns clearing
        // it itself once its (possibly still in-flight) work actually finishes. Every other return
        // path below already calls `publishJobs()` for its own reason, so the defer does not need to.
        var handedOffToRerun = false
        defer {
            if !handedOffToRerun {
                endSwitch(job.id)
            }
        }

        // Everything below assumes the delivered file is still where this row says it is. The user
        // may have deleted or moved it outside the app (there is no file watcher).
        guard FileManager.default.fileExists(atPath: shipped.url.path) else {
            reportSwitchFailure(job.id, "The compressed file is no longer where it was saved, "
                                      + "so there is no version to switch to.")
            return false
        }

        // An "Original" is only a copy, so one that has gone is copied again, with no engine run.
        if parked.variant == .original, !FileManager.default.fileExists(atPath: parked.url.path) {
            guard await copyOriginalAgain(to: parked, for: job) else { return false }
        }

        if FileManager.default.fileExists(atPath: parked.url.path) {
            do {
                try await makeShipped(slot, for: job)
                settleTotal([job.id])
                publishJobs()   // no state moved, but the row's badge/capsule read from the store
                return true
            } catch {
                // The switch did not happen and the shipped file is unchanged. Everything below
                // exists for ONE cause — the parked file raced away — so take it only on evidence.
                // A read-only output folder, a locked file or an unmounted share throws here with
                // the parked file perfectly intact. Assuming it vanished would burn a re-run over a
                // live runner-up, over a failure the user can simply retry.
                if FileManager.default.fileExists(atPath: parked.url.path) {
                    reportKeptVersion(job.id, error)
                    return false
                }
            }
        }

        // Only the runner-up can be regenerated: a re-run reproduces the row's OWN preset, which by
        // definition is not the previous version's, so re-running for a vanished PREVIOUS version
        // would hand the user a different file under its label. The shipped result is perfectly
        // fine here — only the parked copy is gone — so this is a message beside the row, never a
        // `.failed` state that would hide a good result.
        guard slot == .runnerUp else {
            // The RECORD stays. Every route here has already established that the file is gone, so
            // clearing the slot discards nothing (`setSlot`'s `cache.discard` is a no-op on an
            // absent path) — it only erases the row's own memory that a version at that preset ever
            // existed, which is the very thing this message tells the user to recompress back, and
            // it pulls the card out from under the pointer that just clicked it. Keeping it
            // advertises nothing false either: the one place a fileless slot could be pressed on
            // the user's behalf is `recompressState`'s `.instantSwitch`, which now proves the file
            // is there before it offers the switch. It is also what R11 asks for — the reservation
            // seeding in `compress()` states that a parked file may be permanently absent while its
            // row still OWNS that path, and that an allocation must be kept off it by the record
            // rather than by the file happening to exist. Dropping the slot frees a name the row
            // still owns; the version still listed simply re-reports this same message.
            // Offered only where it can be done: not at the quality in use, which has nothing to redo,
            // and not for a copy of the original, which no quality makes.
            let canRemake = parked.preset != row.rowPreset && parked.variant != .original
                && !isRebuildRuledOut(for: parked, of: job.id)
                && !isFutileAttempt(job.id, at: parked.preset)
                && FileStamp(job.url) != nil && !Self.isFromAnotherOriginal(parked, now: FileStamp(job.url))
            noteKept(job.id, "That version is no longer available"
                     + (canRemake ? " — recompress at \(parked.preset.title) to get it back." : "."))
            publishJobs()
            return false
        }
        // The KIND the user asked for, never a "wants the heavy one" flag: with the R7 asymmetry
        // removed the vanished runner-up is `.mrc`, `.plain` or `.original`, and the re-run's tail
        // maps the regenerated pair onto that kind (spec §5). The hand-off itself has not landed
        // anything yet — the re-run finishes later, off this call's stack — so this reports `false`
        // too. There is no single dictionary a caller can poll for the eventual answer: the
        // re-run's own tail surfaces its outcome through `publishJobs` alone — a landed switch
        // clears `recompressErrors`, a stopped one writes nothing, and every other failure leaves a
        // note. A caller needing the eventual result must not infer "landed" from there being none.
        handedOffToRerun = rerunForSwitch(job, wanting: parked)
        return false
    }

    /// Puts a parked copy of the original back, unless the original is no longer the one it was.
    private func copyOriginalAgain(to parked: FileVersion, for job: ToolJob) async -> Bool {
        let original = job.url.canonical
        do {
            try await offloadBlocking {
                RunnerUpStore.makeFolder(parked.url.deletingLastPathComponent())
                try FileManager.default.copyItem(at: original, to: parked.url)
                FileManager.default.unlockCopy(at: parked.url)
            }
        } catch {
            store.discard(parked.url)
            if FileManager.default.fileExists(atPath: original.path) {
                reportKeptVersion(job.id, saveFailure(error, saving: parked.url))
            } else {
                noteKept(job.id, "The original file is no longer where it was, "
                                 + "so that version can't be made again.")
                publishJobs()
            }
            return false
        }
        // Looked at after the copy, so that a save made during it counts.
        guard parked.source == nil || FileStamp(original) == parked.source else {
            store.discard(parked.url)
            noteKept(job.id, "The original has changed, so that version can't be made again.")
            publishJobs()
            return false
        }
        return true
    }

    // MARK: the delivered file

    /// The next free name beside a file that stays, which the row takes from here on.
    private func nameBeside(_ url: URL, suffix: String = "compressed", of original: URL,
                            for id: ToolJob.ID) -> URL {
        var keys = reservedKeys()
        let free = FileNaming.output(for: original, suffix: suffix,
                                     folder: url.deletingLastPathComponent(), reserving: &keys)
        reservations[id, default: Reservation()].delivered = free
        return free
    }

    /// Whether a row's note reports something that did not happen. Saying only where the new file
    /// went does not.
    func noteIsFailure(_ id: ToolJob.ID) -> Bool {
        recompressErrors[id] != nil && recompressErrors[id] != movedNotes[id]
    }

    /// Make the version parked in `slot` the delivered one. A delivered file the user has changed
    /// stays where it is, and the version is written under a new name.
    private func makeShipped(_ slot: VersionSlot, for job: ToolJob) async throws {
        let original = job.url
        // The original may have been replaced since the version was made.
        let now = try? await offloadBlocking { FileStamp(original) }
        guard let row = versionStore.versions(for: job.id), let shipped = row.shipped,
              let parked = slot == .runnerUp ? row.runnerUp : row.previous else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: shipped.url.path) else { throw RunnerUpStore.ReplaceError.changed }
        var isSwitched = false
        // A version of another document never takes this one's place, nor this one's another's.
        let isAnotherOriginal = Self.isFromAnotherOriginal(shipped, now: now)
            || Self.isFromAnotherOriginal(parked, now: now)
            // Which still shows when the original itself has gone.
            || Self.isFromAnotherOriginal(parked, now: shipped.source)
        if !isAnotherOriginal, versionStore.isAsDelivered(shipped.url),
           let stamp = versionStore.deliveredStamp(shipped.url) {
            do {
                let written = try await store.switchVersions(shipped: shipped.url, runnerUp: parked.url,
                                                             expecting: stamp)
                versionStore.noteDelivered(shipped.url, as: written.stamp)
                // `swapShipped` also permutes the searchability flags, which describe the bytes.
                versionStore.swapShipped(with: slot, for: job.id)
                clearNotesSettledBySwitch(job.id)
                isSwitched = true
            } catch RunnerUpStore.ReplaceError.changed where fm.fileExists(atPath: shipped.url.path) {
                // Saved into since it was looked at above.
            }
        }
        if !isSwitched {
            let temp = WorkFiles.hiddenFile(.switching, beside: shipped.url)
            try WorkFiles.shared.claim(temp)
            defer { WorkFiles.shared.release(temp) }
            defer { try? fm.removeItem(at: temp) }
            do {
                try await offloadBlocking {
                    defer { FileManager.default.unlockCopy(at: temp) }
                    try FileManager.default.copyItem(at: parked.url, to: temp)
                }
            } catch {
                throw SaveFailure(error, saving: shipped.url)
            }
            let free = try await land(temp, as: nameBeside(shipped.url, of: original, for: job.id),
                                      of: original, for: job.id)
            versionStore.ship(slot, at: free, for: job.id)
            clearNotesSettledBySwitch(job.id)
            noteMoved(job.id, from: shipped.url, to: free, originalChanged: isAnotherOriginal)
        }
        if let now, now != parked.source { versionStore.setOriginalBytes(now.size, for: job.id) }
    }

    private func noteMoved(_ id: ToolJob.ID, from kept: URL, to new: URL, originalChanged: Bool = false) {
        let why = originalChanged ? "The original has changed, so \(kept.lastPathComponent) was kept."
            : "You changed \(kept.lastPathComponent), so it was left as it is."
        let note = "The new version is \(new.lastPathComponent). \(why)"
        movedNotes[id] = note
        recompressErrors[id] = note
    }

    private func noteKept(_ id: ToolJob.ID, _ message: String) {
        let moved = movedNotes[id].flatMap { recompressErrors[id]?.hasPrefix($0) == true ? $0 : nil }
        recompressErrors[id] = [moved, message].compactMap { $0 }.joined(separator: " ")
        keptVersionNotes[id] = message
    }

    /// Call once a switch has landed and the row's versions say so. A retry that succeeds must not
    /// leave the previous attempt's failure note.
    private func clearNotesSettledBySwitch(_ id: ToolJob.ID) {
        // A version the person has put in use answers the row's question, which no preference may
        // then answer otherwise.
        pendingConsents.removeAll { $0 == id }
        forgetRefusedRead(id)
        clearKeptNote(id)
        failedChanges[id] = nil
    }

    /// Drops what was said about a version that was kept, and leaves where a new file went.
    private func clearKeptNote(_ id: ToolJob.ID) {
        guard var note = recompressErrors[id], let kept = keptVersionNotes.removeValue(forKey: id) else { return }
        note = note.replacingOccurrences(of: kept, with: "").trimmingCharacters(in: .whitespaces)
        recompressErrors[id] = note.isEmpty ? nil : note
    }

    /// A refused read says nothing about another version, which may have been made from the
    /// original as it is now, or written afresh: Start may offer to read that one.
    private func forgetRefusedRead(_ id: ToolJob.ID) {
        refusedReads.remove(id)
        if case .failed(OriginalChangedError.message) = readOutcomes[id]?.ocr { readOutcomes[id] = nil }
    }

    /// Record a switch that could not be honoured, so the row reports it instead of continuing to
    /// advertise a version pair it can no longer back.
    private func reportSwitchFailure(_ id: ToolJob.ID, _ message: String) {
        switchFailures[id] = message
        publishJobs()
    }

    /// The version in use by name, with its size where another shares the name.
    private func keptName(_ id: ToolJob.ID) -> String {
        guard let row = versionStore.versions(for: id), let shipped = row.shipped else { return "current" }
        let name = row.name(of: shipped)
        guard [row.runnerUp, row.previous].contains(where: { $0.map(row.name(of:)) == name }) else { return name }
        return "\(name) · \(ByteCountFormatter.string(fromByteCount: Int64(shipped.bytes), countStyle: .file))"
    }

    private func stillInUse(_ id: ToolJob.ID) -> String {
        "\u{201C}\(keptName(id))\u{201D} is still the version in use."
    }

    /// Whether the file in use is still where it was saved. It looks at the disk and records nothing.
    func isFinishedFileThere(_ id: ToolJob.ID) -> Bool {
        guard let url = versionStore.versions(for: id)?.shipped?.url else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// The one message for a switch attempt that failed with the shipped file left exactly as it was.
    private func reportKeptVersion(_ id: ToolJob.ID, _ error: Error) {
        let why = Self.words(for: error)
        if isFinishedFileThere(id) {
            noteKept(id, why.map { "\($0) \(stillInUse(id))" }
                ?? "Switch failed. \(stillInUse(id)) Try again.")
        } else {
            noteKept(id, why ?? "Switch failed. Try again.")
        }
        publishJobs()
    }

    /// R10 tail: reached only when the runner-up is genuinely gone — either absent before the swap
    /// was attempted, or confirmed absent by `useVersion`'s re-check after `switchVersions` threw.
    /// Re-run this one job directly through the engine (not the batch queue) to make that version
    /// again, then apply the switch the user asked for. Returns whether it took over the row —
    /// `useVersion` already holds `switchesInFlight` membership for the row (its re-entrancy
    /// guard), so `false` tells the caller it must be the one to clear it.
    private func rerunForSwitch(_ job: ToolJob, wanting wanted: FileVersion) -> Bool {
        guard let engine else { return false }
        // One asked for while another stops has not been cancelled itself.
        isStopping = false
        rerunProgress[job.id] = 0
        publishJobs()

        rebuildTasks[job.id] = Task {
            await regenerateForSwitch(job, engine: engine, wanting: wanted)
            rebuildTasks[job.id] = nil
            rerunProgress[job.id] = nil
            endSwitch(job.id)
            publishJobs()
        }
        return true
    }

    /// The re-run itself: make the row's pair again in the cache, put the version that was asked for
    /// in its slot, then switch to it like any other. The delivered file is not touched before that
    /// switch, which keeps it, so a re-run that is stopped or fails costs nothing.
    ///
    /// Split out of `rerunForSwitch` so each failure arm can return straight into ONE tail: the
    /// bookkeeping that ends a re-run — the row's guard membership and its progress overlay — has
    /// to run on every path, including the arms that report and stop.
    private func regenerateForSwitch(_ job: ToolJob, engine: any Compressing,
                                     wanting wanted: FileVersion) async {
        let id = job.id
        let slot = wanted.url
        let fm = FileManager.default
        // The one message for "the version you asked for is not there and cannot be made again": it
        // rides BESIDE the row's result rather than replacing it. An explicit button press never
        // fails silently. Asked when it is noted: what is in use by then.
        func unavailable() -> String {
            "That version is no longer available."
                + (isFinishedFileThere(id) ? " \(stillInUse(id))" : "")
        }
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                guard let self, self.rerunProgress[id] != nil else { return }
                self.rerunProgress[id] = fraction
                self.publishJobs()
            }
        }
        let source = wanted.source ?? FileStamp(job.url)
        func originalHasChanged() -> Bool {
            guard let source, let now = FileStamp(job.url) else { return false }
            return now != source
        }
        let changed = "The original has changed, so that version can't be made again."
        guard !originalHasChanged() else {
            noteKept(id, changed)
            return
        }

        var keys = reservedKeys()
        let winner = store.reserveURL(for: job.url, suffix: "rebuild", reserving: &keys)
        let winnerName = FileNaming.reservationKey(for: winner)
        heldNames.insert(winnerName)
        // The engine writes its second version best-effort, never over a file that has come back
        // here meanwhile, which would then pass for the one made now.
        store.discard(slot)
        var isReady = false
        defer {
            store.discard(winner)
            if !isReady { store.discard(slot) }
            heldNames.remove(winnerName)
        }
        // The compress leg's slice of the row's ring, exactly as the batch and quality-re-run paths
        // divide it — a row re-running here shows a label and an ETA for the leg actually in
        // flight, not the one its last batch left behind.
        // Text the lost version had is read again, whether or not text is still on.
        let parkedText = versionStore.versions(for: id)?.searchableByCard[.runnerUp]
        let hadText = parkedText == true
            || parkedText == nil && latestOutcome(for: id)?.ocr == .failed(Self.somePagesUnwritable)
        let wantsText = hadText || effectiveVerbs(for: id).ocr
        legSpans[id] = LegSpan(leg: .compress, start: 0, width: wantsText ? Self.compressLegWeight : 1, began: Date())
        let protection: Protection?
        let made: Made
        do {
            protection = try await self.protection(of: job.url, for: id)
            // No text goes into a locked file.
            let compressWeight = wantsText && protection == nil ? Self.compressLegWeight : 1.0
            legSpans[id] = LegSpan(leg: .compress, start: 0, width: compressWeight, began: Date())
            made = try await make(from: job.url, protection: protection, for: id, preset: wanted.preset,
                                  addingText: wantsText, to: winner, alternate: slot, engine: engine) { raw in
                report(min(1, max(0, raw)) * compressWeight)
            }
        } catch {
            // Stopped, which needs no note. The slot names a file that is gone, as it did on the way
            // in — the row keeps offering a switch the user can retry.
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            if let failure = saveFailure(error, saving: slot) as? SaveFailure, failure == .startupDiskFull {
                reportKeptVersion(id, failure)
            } else {
                noteKept(id, unavailable())
            }
            return
        }
        guard !Task.isCancelled else { return }

        // Which of the two came back as the kind that was asked for is the descriptor's answer
        // alone, never "the hybrid must have".
        var outcome = made.outcome
        let file: URL
        if case .compressed = outcome.compress, (outcome.shippedVariant ?? .plain) == wanted.variant {
            file = winner
        } else if case .compressed = outcome.compress, let retained = outcome.runnerUp,
                  retained.kind == wanted.variant {
            file = slot
            outcome.finalBytes = retained.bytes
        } else {
            // The engine no longer makes it (an opt-out since, say), so the slot must stop
            // advertising it.
            versionStore.setSlot(.runnerUp, to: nil, for: id)
            noteKept(id, unavailable())
            return
        }
        // A copy that was not written keeps its slot: the next switch can make it again.
        guard fm.fileExists(atPath: file.path) else {
            reportKeptVersion(id, CocoaError(.fileNoSuchFile))
            return
        }
        outcome.runnerUp = nil
        let lost = await lostFields(of: job.url, shipped: file, parked: nil, password: protection?.password)

        // The untouched original is never added to, and reads as it did before.
        var searchable = versionStore.versions(for: id)?.searchableByCard[.runnerUp]
        if wanted.variant != .original, protection == nil {
            let read = await rerunOCRLeg(for: id, original: job.url, compressedFrom: source,
                                         winner: file, runnerUp: nil, evenWithTextOff: hadText,
                                         outcome: &outcome, report: report)
            searchable = read[.shipped]
            if let original = read[.originalReference] {
                versionStore.setSearchable(original, card: .originalReference, for: id)
            }
        }
        // A read that was stopped returns like any other, and its version has no text.
        guard !Task.isCancelled, outcome.ocr != .cancelled else { return }
        guard !originalHasChanged() else {
            noteKept(id, changed)
            return
        }
        if file == winner {
            store.discard(slot)
            do {
                try fm.moveItem(at: winner, to: slot)
            } catch {
                noteKept(id, unavailable())
                return
            }
        }
        isReady = true
        // The same URL, so re-recording the slot discards nothing (`VersionStore`'s documented
        // exception).
        versionStore.setSlot(.runnerUp,
                             to: FileVersion(url: slot, bytes: outcome.finalBytes, preset: wanted.preset,
                                             variant: wanted.variant, source: source,
                                             lacksFormFields: lost.shipped),
                             for: id)
        versionStore.setSearchable(searchable, card: .runnerUp, for: id)
        // No question is queued here, deliberately: the user has just named the variant they
        // want, so there is no choice left to put to them.
        do {
            try await makeShipped(.runnerUp, for: job)
        } catch {
            reportKeptVersion(id, error)
            return
        }
        // With text off nothing was read, and a rebuilt version is as unread as the one it replaces.
        if let reading = outcome.ocr { noteReading(reading, for: id) }
        noteLock(made.remarks, madeFrom: source, for: id)
        rerunReports[id] = made.report
        settleTotal([id])
    }
}

/// A compress-specific failure (`ghostscriptFailed`/`validationFailed`) on a row whose OCR verb is
/// OFF: there is no second leg to rescue it with, so the row fails.
struct CompressLegFailure: LocalizedError {
    let cause: CompressError

    var errorDescription: String? {
        // Ghostscript's own diagnosis means nothing to a person, unlike a summary written for one.
        if case .ghostscriptFailed(_, let summary?) = cause { return summary }
        return CompressError.validationFailed.errorDescription
    }
}

/// Most of the text would be lost in `PDFWriter`'s WinAnsi text layer, and this row had
/// nothing but that layer to deliver. Skipping the append is the honest answer everywhere (spec
/// §6.4's label rule); with no compress artefact to fall back on there is simply nothing to hand
/// over, so the row fails saying why.
struct UnwritableTextLayerError: LocalizedError {
    var errorDescription: String? {
        "The text in this file uses characters Toolbox can't add to a PDF yet."
    }
}

/// The delivered file is no longer what was written, so nothing more is written to it.
struct DeliveredFileChangedError: LocalizedError {
    var errorDescription: String? { "You changed the compressed file, so no text was added." }
}

/// The original is no longer the document the compressed file was made from, so its text is not
/// added to that file.
struct OriginalChangedError: LocalizedError {
    static let message = "The original has changed since. Add it again to use the new one."
    var errorDescription: String? { Self.message }
}

/// The original was replaced or edited between being read and having its text added, and the row had
/// nothing else to deliver.
struct ChangedWhileReadError: LocalizedError {
    var errorDescription: String? {
        "This file changed while it was being read. Add it again to use the new one."
    }
}

/// The OCR verb was on for a row but no OCR engine was injected. Only reachable through the test
/// seam — production always resolves one — and the row fails loudly rather than silently dropping
/// a verb the user asked for.
struct MissingOCREngineError: LocalizedError {
    var errorDescription: String? { "The text reader is unavailable." }
}

/// The compression capability `QueueViewModel` depends on — a seam so tests can stub the engine
/// without invoking the real MRC pipeline. `CompressEngine` is the sole production implementation.
/// `Sendable` because the job body that calls it is handed to `ToolQueue`'s task group.
protocol Compressing: Sendable {
    func compress(_ input: URL,
                  preset: CompressPreset,
                  to output: URL,
                  alternateOutput: URL?,
                  rebuildScan: Bool?,
                  mrcReport: ((MRCDocumentReport) -> Void)?,
                  progress: @escaping (Double) -> Void) async throws -> RowOutcome
}

extension CompressEngine: Compressing {}
