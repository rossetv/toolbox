// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// `HistoryStore` (spec §6.9): the recent-batches history, schema-versioned on disk, distinct
/// from `RunnerUpStore`'s cache root (purged at quit) — this one is the persisted exception.
/// Every test below passes a temp directory: never the developer's real `history.json`.
@MainActor
final class HistoryStoreTests: XCTestCase {

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("history-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        TemporaryFolders.shared.removeAfterTheTest(root)
        return root
    }

    private func batch(savedBytes: Int = 100, date: Date = Date(),
                       folderName: String = "Contracts", successCount: Int = 3,
                       failureNote: String? = nil) -> HistoryBatch {
        HistoryBatch(date: date, folderName: folderName,
                    folderURL: URL(fileURLWithPath: "/tmp/\(folderName)"),
                    fileCount: 3, presetTitle: "Balanced", compressOn: true, ocrOn: false,
                    savedBytes: savedBytes, searchableCount: 0,
                    successCount: successCount, failureNote: failureNote,
                    partial: false, problem: false, cancelled: false)
    }

    // MARK: round-trip

    func testRoundTrip() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        let entry = batch(savedBytes: 4_096)
        store.record(entry)
        store.moveTotal(by: 4_096)

        let reloaded = HistoryStore(directory: root)
        XCTAssertEqual(reloaded.batches, [entry])
        XCTAssertEqual(reloaded.lifetimeSavedBytes, 4_096)
    }

    /// `successCount`/`failureNote` (F6b) round-trip like every other field — a batch with a
    /// recorded failure note survives encode/decode intact.
    func testRoundTripPreservesSuccessCountAndFailureNote() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        let entry = HistoryBatch(folderName: "Invoices", folderURL: URL(fileURLWithPath: "/tmp/Invoices"),
                                 fileCount: 5, presetTitle: "Balanced", compressOn: true, ocrOn: false,
                                 savedBytes: 1_000, searchableCount: 0,
                                 successCount: 4, failureNote: "one was password-locked",
                                 partial: false, problem: true, cancelled: false)
        store.record(entry)

        let reloaded = HistoryStore(directory: root)
        let decoded = try XCTUnwrap(reloaded.batches.first)
        XCTAssertEqual(decoded.successCount, 4)
        XCTAssertEqual(decoded.failureNote, "one was password-locked")
        XCTAssertEqual(decoded, entry)
    }

    /// The schema stays version 1 (unshipped): `successCount`/`failureNote` are additive, so an
    /// on-disk batch recorded before F6b (missing both keys) must still decode — defaulting to 0
    /// and nil — rather than corrupting the whole envelope. Built by encoding a real batch (so
    /// `Date`/`URL`'s own encoding is exactly what production writes) and then stripping the two
    /// new keys, rather than hand-guessing their on-disk shape.
    func testDecodeDefaultsSuccessCountAndFailureNoteWhenAbsent() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        store.record(batch(savedBytes: 500))
        store.moveTotal(by: 500)
        let fileURL = root.appendingPathComponent("history.json")

        var envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        var batches = try XCTUnwrap(envelope["batches"] as? [[String: Any]])
        batches[0]["successCount"] = nil
        batches[0]["failureNote"] = nil
        envelope["batches"] = batches
        try JSONSerialization.data(withJSONObject: envelope).write(to: fileURL)

        let reloaded = HistoryStore(directory: root)
        let decoded = try XCTUnwrap(reloaded.batches.first)
        XCTAssertEqual(decoded.successCount, 0)
        XCTAssertNil(decoded.failureNote)
        XCTAssertEqual(reloaded.lifetimeSavedBytes, 500)
    }

    /// An entry says what its run did. A file redone in a second run would count twice in the total.
    func testBatchesAreNewestFirstAndDoNotMoveTheLifetimeTotal() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        let first = batch(savedBytes: 100)
        let second = batch(savedBytes: 200)
        store.moveTotal(by: 200)
        store.record(first)
        store.record(second)

        XCTAssertEqual(store.batches.map(\.id), [second.id, first.id])
        XCTAssertEqual(store.lifetimeSavedBytes, 200)
    }

    // MARK: clear list (spec §6.9)

    func testClearListPreservesLifetime() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        store.record(batch(savedBytes: 500))
        store.moveTotal(by: 500)

        store.clearList()

        XCTAssertTrue(store.batches.isEmpty)
        XCTAssertEqual(store.lifetimeSavedBytes, 500, "lifetime survives clearing the list")

        // Persisted too — a relaunch must not resurrect the cleared list or forget the lifetime total.
        let reloaded = HistoryStore(directory: root)
        XCTAssertTrue(reloaded.batches.isEmpty)
        XCTAssertEqual(reloaded.lifetimeSavedBytes, 500)
    }

    // MARK: retention (spec §6.9: newest 200)

    func testRetentionTrimsToTwoHundredKeepingTheNewest() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        var recorded: [HistoryBatch] = []
        for i in 0..<(HistoryStore.retentionLimit + 1) {
            let entry = batch(savedBytes: i)
            recorded.append(entry)
            store.record(entry)
            store.moveTotal(by: i)
        }

        XCTAssertEqual(store.batches.count, HistoryStore.retentionLimit)
        // Newest-first: the very first recorded batch (oldest) must have fallen off the end.
        XCTAssertEqual(store.batches.first?.id, recorded.last?.id)
        XCTAssertFalse(store.batches.contains { $0.id == recorded.first!.id },
                       "the oldest batch must be trimmed past the retention cap")
        // The lifetime counter is unaffected by trimming — it is a running total, not a sum over
        // the retained list.
        let expectedLifetime = (0...HistoryStore.retentionLimit).reduce(0, +)
        XCTAssertEqual(store.lifetimeSavedBytes, expectedLifetime)
    }

    /// The retention cap must also apply to a decoded envelope, not just to `record(_:)`: a
    /// hand-edited or corrupted `history.json` holding more than `retentionLimit` batches must not
    /// be adopted wholesale.
    func testDecodingClampsAnOverCapEnvelopeToTheRetentionLimit() throws {
        let root = try tempRoot()
        let fileURL = root.appendingPathComponent("history.json")
        let overCap = (0..<(HistoryStore.retentionLimit + 5)).map { batch(savedBytes: $0) }
        var envelope: [String: Any] = ["version": 1, "lifetimeSavedBytes": 0]
        envelope["batches"] = try overCap.map { batch -> [String: Any] in
            let data = try JSONEncoder().encode(batch)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        try JSONSerialization.data(withJSONObject: envelope).write(to: fileURL)

        let store = HistoryStore(directory: root)
        XCTAssertEqual(store.batches.count, HistoryStore.retentionLimit)
    }

    /// `folderURL` crosses a trust boundary (the on-disk envelope) on its way to
    /// `NSWorkspace.open`/`activateFileViewerSelecting` — a non-file URL must fail to decode
    /// rather than being handed to those APIs, which dispatch any scheme's registered handler.
    func testDecodingRejectsANonFileFolderURL() throws {
        let root = try tempRoot()
        let fileURL = root.appendingPathComponent("history.json")
        let entry = batch()
        let data = try JSONEncoder().encode(entry)
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict["folderURL"] = "https://example.com/evil"
        let envelope: [String: Any] = ["version": 1, "batches": [dict], "lifetimeSavedBytes": 0]
        try JSONSerialization.data(withJSONObject: envelope).write(to: fileURL)

        let store = HistoryStore(directory: root)
        XCTAssertTrue(store.batches.isEmpty, "a non-file folderURL must be dropped, not adopted")
    }

    // MARK: day grouping

    func testGroupedByDaySeparatesCalendarDaysNewestFirst() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        let calendar = Calendar.current
        // Anchored at noon (never Date()) so the -2h "earlier" batch below can never cross a
        // calendar-day boundary regardless of the wall-clock time the suite runs at.
        let today = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!

        let todayEarlier = batch(date: calendar.date(byAdding: .hour, value: -2, to: today)!)
        let todayLater = batch(date: today)
        let yesterdayBatch = batch(date: yesterday)
        // Recorded oldest-first; `batches` itself keeps newest-first via `record`'s prepend.
        store.record(yesterdayBatch)
        store.record(todayEarlier)
        store.record(todayLater)

        let grouped = store.groupedByDay
        XCTAssertEqual(grouped.count, 2, "today's two batches and yesterday's one form two days")
        XCTAssertEqual(grouped[0].batches.map(\.id), [todayLater.id, todayEarlier.id],
                       "today's day-group keeps the newest-first order, today first")
        XCTAssertEqual(grouped[1].batches.map(\.id), [yesterdayBatch.id])
    }

    // MARK: schema version (spec §6.9: foreign version → empty start, never overwritten early)

    func testCorruptFileStartsEmpty() throws {
        let root = try tempRoot()
        try Data("not json".utf8).write(to: root.appendingPathComponent("history.json"))

        let store = HistoryStore(directory: root)

        XCTAssertTrue(store.batches.isEmpty)
        XCTAssertEqual(store.lifetimeSavedBytes, 0)
    }

    func testForeignVersionStartsEmptyAndDoesNotOverwriteUntilNextRecord() throws {
        let root = try tempRoot()
        let fileURL = root.appendingPathComponent("history.json")
        let foreignJSON = """
        {"version": 99, "batches": [], "lifetimeSavedBytes": 123456, "somethingFutureVersionsAdded": true}
        """
        try Data(foreignJSON.utf8).write(to: fileURL)
        let originalBytes = try Data(contentsOf: fileURL)

        let store = HistoryStore(directory: root)
        XCTAssertTrue(store.batches.isEmpty)
        XCTAssertEqual(store.lifetimeSavedBytes, 0, "never adopt a foreign version's fields")

        // Never overwrite until the next record: the foreign file must survive untouched.
        XCTAssertEqual(try Data(contentsOf: fileURL), originalBytes)

        store.record(batch(savedBytes: 10))
        let afterRecord = try Data(contentsOf: fileURL)
        XCTAssertNotEqual(afterRecord, originalBytes,
                          "a record after the foreign read now owns the file")
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: afterRecord) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("history-backup-1.json")),
                       originalBytes, "the foreign file is kept beside the new one")
    }

    // MARK: damaged files

    func testOneBadEntryIsDroppedAndTheRestAndTheLifetimeTotalSurvive() throws {
        let root = try tempRoot()
        let fileURL = root.appendingPathComponent("history.json")
        let store = HistoryStore(directory: root)
        let good = batch(savedBytes: 100)
        store.record(good)
        store.record(batch(savedBytes: 200))
        store.moveTotal(by: 300)
        var envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        var batches = try XCTUnwrap(envelope["batches"] as? [[String: Any]])
        batches[0]["fileCount"] = "three"
        envelope["batches"] = batches
        try JSONSerialization.data(withJSONObject: envelope).write(to: fileURL)
        let damaged = try Data(contentsOf: fileURL)

        let reloaded = HistoryStore(directory: root)
        XCTAssertEqual(reloaded.batches, [good])
        XCTAssertEqual(reloaded.lifetimeSavedBytes, 300)

        reloaded.clearList()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("history-backup-1.json")),
                       damaged)
    }

    func testEveryUnreadableFileIsKeptUnderItsOwnName() throws {
        let root = try tempRoot()
        for text in ["first damage", "second damage"] {
            try Data(text.utf8).write(to: root.appendingPathComponent("history.json"))
            HistoryStore(directory: root).record(batch())
        }

        for (name, text) in [("history-backup-1.json", "first damage"),
                             ("history-backup-2.json", "second damage")] {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8),
                           text)
        }
    }

    func testMissingFileStartsEmpty() throws {
        let root = try tempRoot()
        let store = HistoryStore(directory: root)
        XCTAssertTrue(store.batches.isEmpty)
        XCTAssertEqual(store.lifetimeSavedBytes, 0)
    }

    // MARK: what a run records

    private func add(_ urls: [URL], to model: QueueViewModel) async throws {
        let expected = model.jobs.count + urls.count
        model.add(urls)
        try await waitUntil(timeout: 10) { model.jobs.count == expected }
    }

    private func run(_ model: QueueViewModel) async throws {
        model.compress()
        try await waitUntil(timeout: 20) { !model.isRunning }
    }

    func testAFileWithNothingToGainCountsAsDone() async throws {
        let env = try HeavyEnv()
        env.stub.script = { _, _ in
            .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
        }
        try await add([env.input], to: env.model)
        try await run(env.model)

        let entry = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([entry.successCount, entry.fileCount], [1, 1])
        XCTAssertNil(entry.failureNote)
    }

    func testARedoneFileCountsAsDoneBesideANewOne() async throws {
        let env = try HeavyEnv()
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)

        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        let entry = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([entry.successCount, entry.fileCount], [2, 2])
    }

    /// One smaller file and no second version.
    private func compresses(_ env: HeavyEnv, to bytes: @escaping @Sendable (Int) -> Int) {
        env.stub.script = { call, _ in
            .init(outcome: .compressed(before: 9_000, after: bytes(call)),
                  shippedBytes: bytes(call), runnerUpBytes: nil)
        }
    }

    func testAQualityChangeWithFilesAddedRecordsTheWholeSaving() async throws {
        let env = try HeavyEnv()
        compresses(env) { $0 == 1 ? 3_000 : 1_000 }
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)

        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        XCTAssertEqual(env.history.batches.map(\.savedBytes), [16_000, 6_000], "each says what its run did")
        XCTAssertEqual(env.history.lifetimeSavedBytes, 16_000, "the first file's saving counted once")
    }

    func testASavingLostAndWonBackIsCountedOnce() async throws {
        let env = try HeavyEnv()
        compresses(env) { [1: 1_000, 3: 5_000, 5: 1_000][$0] ?? 9_000 }
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)

        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)
        // Only the first file is redone, so the calls come in a known order.
        env.model.preset = .maximumQuality
        keepAsItIs(1, in: env.model)
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        XCTAssertEqual(env.model.displayedSizes(for: env.model.jobs[0])?.after, 1_000)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 8_000)
    }

    func testAnAnswerNeverAddsASavingTheTotalAlreadyHolds() async throws {
        let env = try HeavyEnv()
        env.stub.script = { call, _ in
            // The second call is the added file, which has nothing to gain.
            guard call != 2 else {
                return .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
            }
            let (plain, rebuilt) = call == 1 ? (1_000, 5_000) : (5_000, 1_000)
            return .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: plain,
                                             compress: .compressed(before: 9_000, after: plain),
                                             shippedVariant: .plain,
                                             runnerUp: RetainedVariant(kind: .mrc, bytes: rebuilt,
                                                                       searchable: false)),
                         shippedBytes: plain, runnerUpBytes: rebuilt)
        }
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)
        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 4_000, "the file as it is now")

        await env.model.resolveConsent(env.model.jobs[0].id, keeping: .mrc)

        XCTAssertEqual(env.history.batches.map(\.savedBytes), [8_000, 8_000])
        XCTAssertEqual(env.history.lifetimeSavedBytes, 8_000)
    }

    /// A scan whose two versions the script sizes by call. The second call is a file with nothing
    /// to gain.
    private func twoVersions(_ env: HeavyEnv, _ sizes: [Int: (plain: Int, rebuilt: Int)]) {
        env.stub.script = { call, _ in
            guard let size = sizes[call] else {
                return .init(outcome: .noGain(bytes: 9_000), shippedBytes: nil, runnerUpBytes: nil)
            }
            return .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: size.plain,
                                             compress: .compressed(before: 9_000, after: size.plain),
                                             shippedVariant: .plain,
                                             runnerUp: RetainedVariant(kind: .mrc, bytes: size.rebuilt,
                                                                       searchable: false)),
                         shippedBytes: size.plain, runnerUpBytes: size.rebuilt)
        }
    }

    /// Gives a finished file the quality it has as its own, so the batch moving leaves it alone.
    private func keepAsItIs(_ index: Int, in model: QueueViewModel) {
        let job = model.jobs[index]
        model.setOverride(RowOverride(preset: model.versions(for: job)?.rowPreset), for: job.id)
    }

    /// Redoes the first file alone, then takes its rebuilt version.
    private func redoFirstAlone(_ env: HeavyEnv) async throws {
        env.model.preset = .maximumQuality
        keepAsItIs(1, in: env.model)
        try await run(env.model)
    }

    func testTheTotalHoldsOneSavingThroughRedosAndAnswers() async throws {
        let env = try HeavyEnv()
        twoVersions(env, [1: (3_000, 4_000), 3: (1_000, 4_000), 4: (4_000, 1_000)])
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)
        let id = env.model.jobs[0].id
        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 8_000)

        await env.model.resolveConsent(id, keeping: .mrc)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 5_000)

        try await redoFirstAlone(env)
        await env.model.resolveConsent(id, keeping: .mrc)

        XCTAssertEqual(env.history.lifetimeSavedBytes, 8_000)
    }

    func testChoosingAnotherVersionInTheMenuMovesTheTotal() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        let job = env.model.jobs[0]
        XCTAssertEqual(env.history.lifetimeSavedBytes, 9_000 - HeavyEnv.heavyBytes)

        await env.model.useVersion(.runnerUp, for: job)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 9_000 - HeavyEnv.normalBytes)

        await env.model.useCard(.originalReference, for: job)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 0, "an original saves nothing")

        await env.model.useVersion(.previous, for: job)
        XCTAssertEqual(env.model.versions(for: job)?.shipped?.bytes, HeavyEnv.normalBytes)
        XCTAssertGreaterThan(env.history.lifetimeSavedBytes, 0)
    }

    func testAVersionMadeAgainMovesTheTotalOnceItIsInUse() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        let job = env.model.jobs[0]
        try FileManager.default.removeItem(at: try XCTUnwrap(env.model.versions(for: job)?.runnerUp?.url))

        await env.model.useVersion(.runnerUp, for: job)
        try await waitUntil(timeout: 5) { env.model.switchesInFlight.isEmpty }

        XCTAssertEqual(env.history.lifetimeSavedBytes, 9_000 - HeavyEnv.normalBytes)
    }

    /// The one that lands beside an edited file takes another way through.
    func testChoosingTheOriginalBesideAnEditedFileMovesTheTotal() async throws {
        let env = try HeavyEnv()
        try await env.runToDone()
        let job = env.model.jobs[0]
        try Data("my own notes".utf8).write(to: try XCTUnwrap(env.model.versions(for: job)?.shipped?.url))

        await env.model.useCard(.originalReference, for: job)

        XCTAssertEqual(env.history.lifetimeSavedBytes, 0)
    }

    func testAnAnswerTakingBackMoreThanTheLastRunAddedLeavesTheTotalTrue() async throws {
        let env = try HeavyEnv()
        twoVersions(env, [1: (3_000, 8_000), 3: (1_000, 8_000), 5: (1_000, 8_000)])
        env.model.preset = .balanced
        try await add([env.input], to: env.model)
        try await run(env.model)
        let id = env.model.jobs[0].id
        env.model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        await env.model.resolveConsent(id, keeping: .mrc)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 1_000)

        env.model.preset = .maximumQuality
        keepAsItIs(1, in: env.model)
        try await add([try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        XCTAssertEqual(env.history.lifetimeSavedBytes, 8_000)
    }

    func testAnAnswerGivenAfterTheRunCorrectsTheSaving() async throws {
        let env = try HeavyEnv()
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 3_000,
                                      compress: .compressed(before: 9_000, after: 3_000),
                                      shippedVariant: .plain,
                                      runnerUp: RetainedVariant(kind: .mrc, bytes: 4_000,
                                                                searchable: false)),
                  shippedBytes: 3_000, runnerUpBytes: 4_000)
        }
        try await add([env.input], to: env.model)
        try await run(env.model)
        XCTAssertEqual(env.history.batches.first?.savedBytes, 6_000)

        await env.model.resolveConsent(env.model.jobs[0].id, keeping: .mrc)

        XCTAssertEqual(env.history.batches.first?.savedBytes, 5_000)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 5_000)
    }

    func testAnAnswerGivenWhileAStoppedReadIsFinishedStillCorrectsTheSaving() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [:], geometry: [:], pagesRecognised: 0, pagesSkipped: 0, pageCount: 1))
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        let env = try HeavyEnv(ocrEngine: ocr)
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 3_000,
                                      compress: .compressed(before: 9_000, after: 3_000),
                                      shippedVariant: .plain,
                                      runnerUp: RetainedVariant(kind: .mrc, bytes: 4_000,
                                                                searchable: false)),
                  shippedBytes: 3_000, runnerUpBytes: 4_000)
        }
        env.model.ocrOn = true
        try await add([env.input], to: env.model)
        try await run(env.model)
        let id = env.model.jobs[0].id
        let gate = Gate()
        ocr.gate = gate
        env.model.compress()
        try await waitUntil(timeout: 10) { ocr.recogniseCallCount == 2 }

        let answer = Task { await env.model.resolveConsent(id, keeping: .mrc) }
        try await waitUntil(timeout: 10) { env.model.pendingConsents.isEmpty }
        await gate.open()
        await answer.value
        try await waitUntil(timeout: 10) { !env.model.isRunning }

        XCTAssertEqual(env.history.batches.first?.savedBytes, 5_000)
        XCTAssertEqual(env.history.lifetimeSavedBytes, 5_000)
    }

    func testASavingTooSmallToMentionIsNotRecorded() async throws {
        let env = try HeavyEnv()
        compresses(env) { _ in 8_998 }
        try await add([env.input], to: env.model)
        try await run(env.model)

        XCTAssertEqual(env.history.batches.first?.savedBytes, 0)
    }

    func testFinishingAStoppedReadCorrectsTheEntry() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        let gate = Gate()
        ocr.gate = gate
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        let env = try HeavyEnv(ocrEngine: ocr)
        compresses(env) { _ in 1_000 }
        env.model.ocrOn = true
        try await add([env.input], to: env.model)
        env.model.compress()
        try await waitUntil(timeout: 10) { ocr.recogniseCallCount == 1 }
        env.model.cancel()
        await gate.open()
        try await waitUntil(timeout: 10) { !env.model.isRunning }
        let stopped = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([stopped.cancelled, stopped.partial], [true, true])
        XCTAssertEqual(stopped.searchableCount, 0)

        try await run(env.model)

        XCTAssertEqual(env.history.batches.count, 1)
        let finished = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([finished.cancelled, finished.partial], [false, false])
        XCTAssertEqual(finished.searchableCount, 1)
        XCTAssertNil(finished.failureNote)
    }

    func testARunThatLeftAFilePartWayStaysStoppedOnceItsReadIsFinished() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [:], geometry: [:], pagesRecognised: 0, pagesSkipped: 0, pageCount: 1))
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        let files = try (0..<2).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 == files[1] }
        let root = try tempRoot()
        let history = HistoryStore(directory: root)
        let model = QueueViewModel(engine: engine, ocrEngine: ocr,
                                   store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache")),
                                   history: history)
        model.outputFolder = root
        model.ocrOn = true
        try await add(files, to: model)
        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }
        model.cancel()
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        try await run(model)

        let stopped = try XCTUnwrap(history.batches.last)
        XCTAssertTrue(stopped.cancelled)
        XCTAssertEqual(stopped.failureNote, "cancelled, one not started")
    }

    func testAnEntrysFiguresAreKeptOnlyWhileOneOfItsFilesIsListed() async throws {
        let env = try HeavyEnv()
        compresses(env) { _ in 1_000 }
        try await add([env.input, try Fixtures.imagePDF()], to: env.model)
        try await run(env.model)

        env.model.remove(env.model.jobs[0])
        XCTAssertEqual(env.model.counted.count, 2)

        env.model.remove(env.model.jobs[0])
        XCTAssertTrue(env.model.counted.isEmpty)
    }

    func testTheNoteCountsFailuresAndSaysTheirRealCause() async throws {
        let engine = HeldEngine()
        engine.failure = CocoaError(.fileWriteNoPermission)
        let history = HistoryStore(directory: try tempRoot())
        let gone = try Fixtures.imagePDF()
        for (files, moved, note) in [([try Fixtures.imagePDF(), try Fixtures.imagePDF()], nil, "2 failed"),
                                     ([gone], gone, "one had moved")] as [([URL], URL?, String)] {
            let model = try heldModel(engine, history: history)
            try await add(files, to: model)
            if let moved { try FileManager.default.removeItem(at: moved) }
            try await run(model)
            XCTAssertEqual(history.batches.first?.failureNote, note)
        }
    }

    func testACancelledRunSaysWhatWasSkippedAndNeverStarted() async throws {
        let width = SystemInfo.performanceCoreCount
        // One file finishes, `width` are held, two never get a turn; one more is skipped.
        let files = try (0..<(width + 4)).map { _ in try Fixtures.bornDigitalPDF(pages: 1, lines: 2) }
        let engine = HeldEngine { $0 != files[0] }
        let history = HistoryStore(directory: try tempRoot())
        let model = try heldModel(engine, history: history)
        try await add(files, to: model)
        model.setSkipped(true, for: model.jobs[width + 3].id)
        model.compress()
        try await waitUntil(timeout: 20) {
            model.runFinishedCount == 1
                && model.jobs.filter { if case .running = $0.state { return true }; return false }.count == width
        }
        model.cancel()
        await engine.gate.open()
        try await waitUntil(timeout: 20) { !model.isRunning }

        let entry = try XCTUnwrap(history.batches.first)
        XCTAssertTrue(entry.cancelled)
        XCTAssertEqual(entry.successCount, 1)
        XCTAssertEqual(entry.failureNote, "cancelled, one skipped, \(width + 2) not started")
        XCTAssertEqual([entry.successCount, entry.fileCount], [1, width + 3])
    }

    func testTheSavingRecordedIsTheDeliveredVersions() async throws {
        let suite = "history-saving-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = try HeavyEnv(defaults: defaults)
        await env.model.setScanPreference(.sharpText)
        // The photographs are delivered first and the rebuilt scan parked beside them.
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 3_000,
                                      compress: .compressed(before: 9_000, after: 3_000),
                                      shippedVariant: .plain,
                                      runnerUp: RetainedVariant(kind: .mrc, bytes: 4_000,
                                                                searchable: false)),
                  shippedBytes: 3_000, runnerUpBytes: 4_000)
        }
        try await add([env.input], to: env.model)
        try await run(env.model)
        try await waitUntil(timeout: 10) {
            env.model.jobs.first.flatMap { env.model.displayedSizes(for: $0) }?.after == 4_000
        }

        XCTAssertEqual(env.history.batches.first?.savedBytes, 5_000)
    }

    func testANoteAboutAFileThatWasDeliveredIsNotAFailure() async throws {
        let history = HistoryStore(directory: try tempRoot())
        let model = try heldModel(HeldEngine(), history: history)
        model.preset = .balanced
        let gone = try Fixtures.imagePDF()
        try await add([try Fixtures.imagePDF(), gone], to: model)
        try await run(model)
        // Edited since delivery: the redo keeps it, says so, and writes beside it.
        let edited = try XCTUnwrap(model.jobs.first?.resultURL)
        try Data("edited".utf8).write(to: edited)
        try FileManager.default.removeItem(at: gone)

        model.preset = .smallestSize
        try await add([try Fixtures.imagePDF()], to: model)
        try await run(model)

        let entry = try XCTUnwrap(history.batches.first)
        XCTAssertEqual(entry.failureNote, "one had moved")
        XCTAssertEqual([entry.successCount, entry.fileCount], [2, 3])
    }

    func testAFileThatFailedEarlierAndWasSkippedIsNotReportedAgain() async throws {
        let engine = HeldEngine()
        engine.failure = CocoaError(.fileWriteNoPermission)
        let history = HistoryStore(directory: try tempRoot())
        let model = try heldModel(engine, history: history)
        try await add([try Fixtures.imagePDF()], to: model)
        try await run(model)
        model.setSkipped(true, for: model.jobs[0].id)

        engine.failure = nil
        try await add([try Fixtures.imagePDF()], to: model)
        try await run(model)

        XCTAssertEqual(history.batches.count, 2)
        XCTAssertNil(history.batches.first?.failureNote)
    }

    func testACancelledRunCountsARedoThatNeverStarted() async throws {
        let files = try (0..<3).map { _ in try Fixtures.imagePDF() }
        let engine = HeldEngine { $0 == files[2] }
        let history = HistoryStore(directory: try tempRoot())
        let model = try heldModel(engine, history: history)
        model.preset = .balanced
        try await add([files[0]], to: model)
        try await run(model)

        model.preset = .smallestSize
        try await add([files[1], files[2]], to: model)
        model.compress()
        try await waitUntil(timeout: 15) { model.runFinishedCount == 1 }
        model.cancel()
        await engine.gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        let entry = try XCTUnwrap(history.batches.first)
        XCTAssertEqual(entry.failureNote, "cancelled, one not started")
        XCTAssertEqual([entry.successCount, entry.fileCount], [1, 3])
    }
}
