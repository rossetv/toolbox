// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Every way the queue makes, replaces or keeps a file, for an original that is protected. What is
/// proven is what lies in the folders, also while the work goes on: that is what a quit would leave.
@MainActor
final class LockedQueueTests: XCTestCase {
    private static let otherPassword = "madeup-pass-2"

    // MARK: - The first run

    func testARunDeliversAndKeepsOnlyLockedFiles() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            let id = try await env.add(kind)

            try await env.run()

            let row = try XCTUnwrap(env.row(id), kind.rawValue)
            XCTAssertEqual(row.shipped?.variant, .plain, kind.rawValue)
            XCTAssertEqual(row.runnerUp?.variant, .original, kind.rawValue)
            XCTAssertEqual(try env.names(in: env.output), ["in-compressed.pdf"], kind.rawValue)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(row.runnerUp).url), try env.source(id), kind.rawValue)
            XCTAssertEqual(env.model.lockRemarks(for: id), [.weakerLock, .noTextAdded], kind.rawValue)
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    func testARealRunDeliversOnlyLockedFiles() async throws {
        let env = try Env(runner: GhostscriptRunner())
        env.model.ocrOn = true
        let id = try await env.add(.password, file: LockedFixtures.pdf(.aes(bits: 256), hasImage: true))
        try await env.run()
        XCTAssertEqual(env.row(id)?.shipped?.variant, .plain)
        try env.assertEverythingIsLocked(.password, files: 2)
    }

    func testTextAloneIsDeclined() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            env.model.compressOn = false
            let id = try await env.add(kind)

            try await env.run()

            let words = kind == .password ? "a locked file" : "a file with limits on its use"
            XCTAssertEqual(env.failure(id)?.contains("can't add text to \(words)"), true, kind.rawValue)
            XCTAssertNil(env.model.reservedDelivery(for: id), kind.rawValue)
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 0)
        }
    }

    func testNoGrowthWithTextIsClaimedForAProtectedFile() async throws {
        for kind in Kind.allCases {
            let env = try Env(estimatingProtected: true), model = env.model
            model.ocrOn = true
            let id = try await env.add(kind)
            try await waitUntil(timeout: 10) { (try? env.job(id)).flatMap(model.analysis)?.isFinal == true }
            let original = try QueueByteFormat.string(XCTUnwrap(QueueByteFormat.size(of: env.job(id))))

            let row = try QueueRowsView.describe(job: env.job(id), model: model, state: .ready)
            XCTAssertEqual(row.trailing, .sizeColumn(current: original, target: "≤\(original)"), kind.rawValue)
            XCTAssertFalse(row.meta.contains("grow"), "\(kind): \(row.meta)")
            XCTAssertEqual(model.settled.place, "\(original) total", kind.rawValue)
            XCTAssertEqual(try PerFileSettingsPopover.estimateText(for: env.job(id), model: model), "≤\(original)",
                           kind.rawValue)
            XCTAssertEqual(QualityPopover.total(rows: QualityPopover.rows(for: model), candidate: model.preset).text,
                           "up to \(original)", kind.rawValue)

            try await env.run()
            model.priceFinishedRows()
            try await waitUntil(timeout: 10) { !model.isPricing(id) }
            let change = model.qualityChange(of: model.qualityFiles(), to: .maximumQuality, ticked: [id])
            XCTAssertEqual(change.rows.first?.newSize, "≤\(original)", kind.rawValue)
            XCTAssertTrue(change.footer.title.hasSuffix("up to \(original)"), "\(kind): \(change.footer.title)")
        }
    }

    func testAFailedCompressionIsNotMadeUpForWithText() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            env.runner.isFailing = true
            let id = try await env.add(kind)

            try await env.run()

            XCTAssertNotNil(env.failure(id), kind.rawValue)
            XCTAssertFalse(env.model.needsPassword(id), kind.rawValue)
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 0)

            // Tried again, it needs no password typed again.
            env.runner.isFailing = false
            env.model.tryAgain(id)
            try await env.settle()
            XCTAssertEqual(env.row(id)?.shipped?.variant, .plain, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    func testAResultThatIsNotSmallerIsNotDelivered() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            env.runner.isLarge = true
            let id = try await env.add(kind)

            try await env.run()

            let size = try env.source(id).count
            XCTAssertEqual(env.outcome(id)?.compress, .noGain(bytes: size), kind.rawValue)
            XCTAssertEqual(env.model.lockRemarks(for: id), [.noTextAdded], kind.rawValue)
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 0)
        }
    }

    func testAStoppedRunLeavesNothingAndIsStartedAgainWithoutAsking() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            let id = try await env.add(kind)

            try await env.cancel { env.model.compress() }

            XCTAssertEqual(env.model.pendingJobs.map(\.id), [id], kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 0)

            try await env.run()
            XCTAssertEqual(env.row(id)?.shipped?.variant, .plain, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    // MARK: - A finished file

    func testAnotherQualityKeepsTheOldVersionLockedAndPutsItBack() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            let id = try await env.finish(kind)
            let first = try env.delivered(id)

            try await env.cancel { Task { await env.model.changeQuality(to: .smallestSize, ids: [id]) } }
            XCTAssertEqual(try env.delivered(id), first, "\(kind) stopped")
            try env.assertEverythingIsLocked(kind, files: 2)

            // Start carries on with it.
            try await env.run()
            let second = try env.delivered(id)
            XCTAssertEqual(env.row(id)?.shipped?.preset, .smallestSize, kind.rawValue)
            XCTAssertNotEqual(second, first, kind.rawValue)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(env.row(id)?.previous).url), first, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 3)

            await env.model.changeQuality(to: .balanced, ids: [id])
            try await env.settle()
            XCTAssertEqual(try env.delivered(id), first, kind.rawValue)
            XCTAssertEqual(env.runner.runs, 3, "\(kind): the kept version was made again")
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 3)
        }
    }

    func testSwitchingToTheOriginalAndBackMovesOnlyLockedFiles() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            let id = try await env.finish(kind)
            let first = try env.delivered(id)

            await env.model.useCard(.runnerUp, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), try env.source(id), kind.rawValue)
            XCTAssertEqual(env.model.lockRemarks(for: id), [], "\(kind): the original has its own lock")
            try env.assertEverythingIsLocked(kind, files: 2)

            await env.model.useCard(.runnerUp, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), first, kind.rawValue)
            XCTAssertEqual(env.model.lockRemarks(for: id), [.weakerLock], kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)

            // Copied again from where the person keeps it.
            try FileManager.default.removeItem(at: XCTUnwrap(env.row(id)?.runnerUp).url)
            await env.model.useCard(.runnerUp, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), try env.source(id), kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    func testVersionsAreKeptAndPutBackAfterTheCacheFolderWasRemoved() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            try FileManager.default.removeItem(at: env.cache)
            let id = try await env.finish(kind)
            XCTAssertEqual(env.row(id)?.runnerUp?.variant, .original, kind.rawValue)
            let first = try env.delivered(id)

            try FileManager.default.removeItem(at: env.cache)
            await env.model.useCard(.runnerUp, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), try env.source(id), kind.rawValue)
            await env.model.useCard(.runnerUp, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), first, kind.rawValue)
        }
    }

    func testAProtectedFileAddedThroughALinkLandsWhereAnOrdinaryOneDoes() async throws {
        let env = try Env()
        env.model.outputFolder = nil
        let links = env.folder.appendingPathComponent("links", isDirectory: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        var ids: [ToolJob.ID] = []
        for (name, file) in [("ordinary.pdf", try env.ordinary()), ("password.pdf", try Kind.password.file()),
                             ("limits.pdf", try Kind.limits.file())] {
            let link = links.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            ids.append(try await env.addRow(link))
        }
        _ = await env.model.unlock(ids[1], with: LockedFixtures.password)

        try await env.run()

        for id in ids {
            let delivered = try XCTUnwrap(env.row(id)?.shipped, env.failure(id) ?? "no result").url
            XCTAssertEqual(delivered.deletingLastPathComponent().canonical, links.canonical, delivered.lastPathComponent)
        }
    }

    /// With no copy of the original kept from the run.
    func testTheOriginalTakenFromWhereItIsStaysLocked() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            let id = try await env.add(kind)
            env.model.setOverride(RowOverride(rebuildScan: false), for: id)
            try await env.run()
            let first = try env.delivered(id)
            try env.assertEverythingIsLocked(kind, files: 1)

            await env.model.useCard(.originalReference, for: try env.job(id))
            XCTAssertEqual(try env.delivered(id), try env.source(id), kind.rawValue)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(env.row(id)?.previous).url), first, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    func testAVersionThatHasGoneIsMadeAgainLocked() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            let id = try await env.finish(kind)
            await env.model.useCard(.runnerUp, for: try env.job(id))
            try FileManager.default.removeItem(at: XCTUnwrap(env.row(id)?.runnerUp).url)
            let job = try env.job(id)

            try await env.cancel { Task { await env.model.useCard(.runnerUp, for: job) } }
            XCTAssertEqual(try env.delivered(id), try env.source(id), "\(kind) stopped")
            try env.assertEverythingIsLocked(kind, files: 1)

            await env.model.useCard(.runnerUp, for: job)
            try await env.settle()
            XCTAssertEqual(env.row(id)?.shipped?.variant, .plain, kind.rawValue)
            XCTAssertEqual(env.runner.runs, 3, kind.rawValue)
            XCTAssertEqual(env.model.lockRemarks(for: id), [.weakerLock, .noTextAdded], kind.rawValue)
            XCTAssertEqual(env.ocr.recogniseCallCount, 0, kind.rawValue)
            try env.assertEverythingIsLocked(kind, files: 2)
        }
    }

    /// The text still owed to a file does not go into the locked one that takes its place.
    func testAReadStillOwedIsNotDoneOnceTheOriginalIsProtected() async throws {
        for kind in Kind.allCases {
            let env = try Env()
            env.model.ocrOn = true
            let id = try await env.addRow(env.ordinary())
            env.ocr.recogniseError = CancellationError()
            env.ocr.throwOnRecogniseCall = 1
            try await env.run()
            XCTAssertTrue(env.model.isUnread(try env.job(id)), "precondition")
            let first = try env.delivered(id)

            try Data(contentsOf: kind.file()).write(to: env.job(id).url)
            await env.model.changeQuality(to: .smallestSize, ids: [id])
            try await env.settle()

            switch kind {
            case .password:
                XCTAssertEqual(try env.delivered(id), first)
                XCTAssertEqual(env.model.recompressErrors[id]?.contains("The original has changed"), true)
            case .limits:
                XCTAssertEqual(env.row(id)?.shipped?.preset, .smallestSize)
                XCTAssertFalse(env.model.isUnread(try env.job(id)))
                XCTAssertFalse(env.model.canStart)
            }
            XCTAssertEqual(env.ocr.recogniseCallCount, 1, kind.rawValue)
            XCTAssertEqual(env.watch.unlocked, [], kind.rawValue)
        }
    }

    /// The stand-in for Ghostscript drops the form.
    func testALockedFormThatLostItsFieldsSaysSo() async throws {
        let env = try Env()
        let form = try LockedFixtures.adding([(60, "(\(String(repeating: "-", count: 4000)))")],
                                             to: LockedFixtures.pdf(crossReferenceStream: true, hasPackedForm: true),
                                             asStream: 80)
        let id = try await env.add(.password, file: form)
        try await env.run()
        XCTAssertEqual(env.row(id)?.shipped?.lacksFormFields, true)
        XCTAssertEqual(env.row(id)?.runnerUp?.lacksFormFields, false)
    }

    // MARK: - Another file in its place

    func testAFileChangedSinceItsPasswordWasTypedAsksAgainAndTheOthersAreDone() async throws {
        let env = try Env()
        let changed = try await env.add(.password)
        try env.replace(changed)

        env.model.compress()
        XCTAssertFalse(env.model.isRunning, "there was nothing else to run")
        XCTAssertTrue(env.model.needsPassword(changed))

        let same = try await env.add(.password)
        try await env.run()
        XCTAssertEqual(env.row(same)?.shipped?.variant, .plain)
        XCTAssertNil(env.row(changed))
        XCTAssertTrue(env.model.needsPassword(changed))
        try env.assertEverythingIsLocked(.password, files: 2)

        _ = await env.model.unlock(changed, with: Self.otherPassword)
        try await env.run()
        XCTAssertEqual(env.row(changed)?.shipped?.variant, .plain)
        XCTAssertEqual(env.watch.unlocked, [])
    }

    /// Also when the change does not show on the file: its size, date and number stay.
    func testAFileChangedDuringTheRunAsksAgain() async throws {
        for keepsDate in [false, true] {
            let env = try Env(lanes: 1)
            let first = try await env.add(.password)
            let second = try await env.add(.password)
            let hold = Gate()
            env.runner.gate = hold
            env.model.compress()
            try await waitUntil(timeout: 5) { env.runner.runs == 1 }
            try env.replace(second, keepingDate: keepsDate)
            await hold.open()
            try await env.settle()

            XCTAssertEqual(env.row(first)?.shipped?.variant, .plain)
            XCTAssertTrue(env.model.needsPassword(second), "date kept: \(keepsDate)")
            // Only where nothing on the file showed the change was the old password tried on it.
            XCTAssertEqual(env.model.passwordRefusals[second],
                           keepsDate ? "That password no longer opens this file."
                                     : "This file has changed. Type its password again.", "date kept: \(keepsDate)")
            env.model.passwordTyped(for: second)
            XCTAssertNil(env.model.passwordRefusals[second], "it has been read once something is typed")
            XCTAssertEqual(env.history.batches.first?.failureNote, "one was password-locked")
            try env.assertEverythingIsLocked(.password, files: 2)

            let opened = await env.model.unlock(second, with: Self.otherPassword)
            XCTAssertEqual(opened, [second])
            try await env.run()
            XCTAssertEqual(env.row(second)?.shipped?.variant, .plain)
            XCTAssertEqual(env.watch.unlocked, [])
        }
    }

    // MARK: - Beside other files

    func testNothingWrittenOrSaidHoldsThePasswordAndTheHistoryIsReadBackTrue() async throws {
        let env = try Env()
        env.model.ocrOn = true
        let done = try await env.add(.password)
        let ordinary = try await env.addRow(env.ordinary())
        let asked = try await env.addRow(LockedFixtures.pdf(user: Self.otherPassword))

        try await env.run()

        XCTAssertEqual(env.row(done)?.shipped?.variant, .plain)
        XCTAssertEqual(env.outcome(ordinary)?.ocr, .added(pages: 1, skipped: 0))
        XCTAssertTrue(env.model.needsPassword(asked))
        XCTAssertEqual(env.watch.unlocked, [])

        var shown = "\(env.model.recompressErrors) \(env.model.passwordRefusals) \(env.defaults.dictionaryRepresentation())"
        dump(env.model.jobs, to: &shown)
        dump(env.history.batches, to: &shown)
        for file in try env.everyFile() { shown += String(decoding: try Data(contentsOf: file), as: UTF8.self) }
        XCTAssertFalse(shown.contains("madeup-pass"))

        // As the next launch reads it, when no password is known.
        let saved = try XCTUnwrap(HistoryStore(directory: env.folder.appendingPathComponent("history")).batches.first)
        XCTAssertEqual(saved.fileCount, 3)
        XCTAssertEqual(saved.successCount, 2)
        XCTAssertEqual(saved.searchableCount, 1)
        XCTAssertEqual(saved.failureNote, "one was password-locked")
        XCTAssertGreaterThan(saved.savedBytes, 0)
    }
}

// MARK: - Helpers

private enum Kind: String, CaseIterable {
    case password, limits

    var user: String { self == .password ? LockedFixtures.password : "" }

    /// Larger than what the stand-in for Ghostscript makes of it.
    func file(user: String? = nil) throws -> URL {
        let file = try LockedFixtures.adding([(60, "(\(String(repeating: "-", count: 4000)))")],
                                             to: LockedFixtures.pdf(.aes(bits: 128), user: user ?? self.user))
        // A whole second, which can be set again exactly.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: file.path)
        return file
    }
}

@MainActor
private struct Env {
    let model: QueueViewModel
    let runner: LockingRunner
    let ocr: StubOCREngine
    let watch: LockWatch
    let history: HistoryStore
    let defaults: UserDefaults
    let folder: URL
    let output: URL
    let cache: URL

    /// - Parameter estimatingProtected: has protected files estimated, each at no saving.
    init(runner real: GhostscriptRunner? = nil, lanes: Int = 2, estimatingProtected: Bool = false) throws {
        folder = try Fixtures.uniqueURL("queue")
        output = folder.appendingPathComponent("out", isDirectory: true)
        cache = folder.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("Toolbox", isDirectory: true)
        let watch = LockWatch([output, cache, work])
        self.watch = watch
        runner = LockingRunner(watch: watch)
        ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO", boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        history = HistoryStore(directory: folder.appendingPathComponent("history", isDirectory: true))
        defaults = try XCTUnwrap(UserDefaults(suiteName: "locked-\(UUID().uuidString)"))
        let engine = CompressEngine(runner: real ?? runner, copyVersion: {
            try FileManager.default.copyItem(at: $0, to: $1)
            watch.look()
        })
        let sampler = LockingRunner(watch: watch)
        sampler.isLarge = true
        let sampling: any Compressing = estimatingProtected ? CompressEngine(runner: sampler) : RatioEngine()
        model = QueueViewModel(engine: engine, ocrEngine: ocr, estimator: CompressEstimator(engine: sampling),
                               store: RunnerUpStore(rootOverride: cache, afterStep: { _ in watch.look() }),
                               history: history, defaults: defaults, lanes: lanes)
        model.outputFolder = output
    }

    @discardableResult
    func addRow(_ url: URL) async throws -> ToolJob.ID {
        model.add([url])
        let id = try XCTUnwrap(model.jobs.last).id
        try await waitUntil(timeout: 5) { model.inspections[id] != nil }
        return id
    }

    /// Adds a protected file, with its password typed.
    func add(_ kind: Kind, file: URL? = nil) async throws -> ToolJob.ID {
        let id = try await addRow(file ?? kind.file())
        if kind == .password {
            let opened = await model.unlock(id, with: LockedFixtures.password)
            XCTAssertEqual(opened, [id], "precondition")
        }
        return id
    }

    func finish(_ kind: Kind) async throws -> ToolJob.ID {
        let id = try await add(kind)
        try await run()
        XCTAssertEqual(row(id)?.shipped?.variant, .plain, "precondition")
        return id
    }

    /// A plain file that can be made smaller.
    func ordinary() throws -> URL {
        let url = try Fixtures.bornDigitalPDF(pages: 1)
        let smaller = try Data(contentsOf: url)
        runner.plainResult = smaller
        try (smaller + Data(repeating: 0x0A, count: 900)).write(to: url)
        return url
    }

    /// Puts a file with another password in its place, without the row being told.
    func replace(_ id: ToolJob.ID, keepingDate: Bool = false) throws {
        let url = try job(id).url
        let other = try Data(contentsOf: Kind.password.file(user: "madeup-pass-2"))
        guard keepingDate else { return try other.write(to: url) }
        let before = try XCTUnwrap(FileStamp(url))
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: other)
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: before.modified], ofItemAtPath: url.path)
        XCTAssertEqual(FileStamp(url), before, "precondition")
    }

    func run() async throws {
        XCTAssertTrue(model.canStart, "precondition")
        model.compress()
        try await settle()
    }

    /// Waits until nothing is at work.
    func settle() async throws {
        try await waitUntil(timeout: 20) {
            !model.isRunning && model.switchesInFlight.isEmpty && !model.isPuttingKeptVersionsBack
        }
    }

    /// Cancels the work once Ghostscript has made its file and has yet to end.
    func cancel(_ work: () -> Void) async throws {
        let hold = Gate()
        let runs = runner.runs
        runner.gate = hold
        work()
        try await waitUntil(timeout: 5) { runner.runs == runs + 1 }
        watch.look()
        model.cancel()
        await hold.open()
        runner.gate = nil
        try await settle()
    }

    func job(_ id: ToolJob.ID) throws -> ToolJob { try XCTUnwrap(model.jobs.first { $0.id == id }) }
    func row(_ id: ToolJob.ID) -> RowVersions? { model.jobs.first { $0.id == id }.flatMap { model.versions(for: $0) } }
    func source(_ id: ToolJob.ID) throws -> Data { try Data(contentsOf: job(id).url) }
    func delivered(_ id: ToolJob.ID) throws -> Data { try Data(contentsOf: XCTUnwrap(row(id)?.shipped).url) }

    func outcome(_ id: ToolJob.ID) -> RowOutcome? {
        if case .done(let outcome)? = model.jobs.first(where: { $0.id == id })?.state { return outcome }
        return nil
    }

    func failure(_ id: ToolJob.ID) -> String? {
        if case .failed(let message)? = model.jobs.first(where: { $0.id == id })?.state { return message }
        return nil
    }

    func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    func everyFile() throws -> [URL] {
        let all = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        return try all.compactMap { $0 as? URL }.filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
    }

    /// What is in the output folder and the cache now is that many whole files with this lock, and
    /// nothing without one was ever seen there or in the temporary folder.
    func assertEverythingIsLocked(_ kind: Kind, files count: Int, line: UInt = #line) throws {
        watch.look()
        XCTAssertEqual(watch.unlocked, [], kind.rawValue, line: line)
        let files = try [output, cache].flatMap { folder in try names(in: folder).map { folder.appendingPathComponent($0) } }
        XCTAssertEqual(files.count, count, "\(kind): \(files.map(\.lastPathComponent))", line: line)
        for file in files {
            let document = try XCTUnwrap(PDFDocument(url: file), "\(kind): \(file.lastPathComponent)", line: line)
            XCTAssertTrue(document.isEncrypted, "\(kind): \(file.lastPathComponent)", line: line)
            XCTAssertEqual(document.isLocked, kind == .password, "\(kind): \(file.lastPathComponent)", line: line)
            if kind == .password { XCTAssertTrue(document.unlock(withPassword: kind.user), line: line) }
            XCTAssertEqual(document.pageCount, 2, line: line)
        }
        if count > 0 { XCTAssertGreaterThan(watch.lockedCount, 0, "nothing was watched", line: line) }
    }
}

/// Looks into folders, whenever it is told and all the time in between, for the document of
/// `LockedFixtures` without its lock.
private final class LockWatch: @unchecked Sendable {
    private let folders: [URL]
    private let lock = NSLock()
    private var found: Set<String> = []
    private var seen: Set<String> = []

    var unlocked: [String] { lock.withLock { found.sorted() } }
    var lockedCount: Int { lock.withLock { seen.count } }

    init(_ folders: [URL]) {
        self.folders = folders
        Thread.detachNewThread { [weak self] in
            while let self {
                self.look()
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
    }

    func look() {
        for folder in folders {
            for case let file as URL in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) ?? .init() {
                guard let data = try? Data(contentsOf: file), !data.isEmpty else { continue }
                let document = PDFDocument(data: data)
                let text = document?.page(at: 0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                lock.withLock {
                    if document?.isEncrypted == true {
                        seen.insert(file.path)
                    } else if text == "Page 1" || data.range(of: Data("(Page 1) Tj".utf8)) != nil {
                        found.insert(file.path)
                    }
                }
            }
        }
    }
}

/// Stands in for Ghostscript. A protected file comes out as a smaller one with the usual lock, a
/// little different each time.
private final class LockingRunner: GhostscriptRunning, @unchecked Sendable {
    private let watch: LockWatch
    private let lock = NSLock()
    private var _runs = 0
    private var _gate: Gate?
    /// Set these before a run.
    var isFailing = false
    var isLarge = false
    var plainResult: Data?

    var runs: Int { lock.withLock { _runs } }
    /// Holds a run once its file is written.
    var gate: Gate? {
        get { lock.withLock { _gate } }
        set { lock.withLock { _gate = newValue } }
    }

    init(watch: LockWatch) { self.watch = watch }

    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        try await finish(plainResult ?? unlocked(readPaths[0]), arguments)
    }

    func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        guard !isFailing else { return ProcessResult(exitCode: 1, stdout: "", stderr: "") }
        let source = try XCTUnwrap(PDFDocument(url: readPaths[0]))
        // Whichever password the script gives is the one it asks for.
        let user = !source.isLocked ? "" : ["madeup-pass-1", "madeup-pass-2"].first {
            script.range(of: Data($0.utf8.map { String(format: "%02x", $0) }.joined().utf8)) != nil
        } ?? ""
        let result = isLarge ? try LockedFixtures.adding([(61, "(\(String(repeating: "-", count: 9000)))")],
                                                         to: LockedFixtures.pdf(user: user))
            : try LockedFixtures.pdf(user: user, preamble: "%\(runs)\n")
        return try await finish(Data(contentsOf: result), arguments)
    }

    /// What Ghostscript makes of a file that opens for anyone when no lock is asked for.
    private func unlocked(_ source: URL) throws -> Data {
        let document = try XCTUnwrap(PDFDocument(url: source))
        let copy = PDFDocument()
        for index in 0..<document.pageCount {
            copy.insert(try XCTUnwrap(document.page(at: index)?.copy() as? PDFPage), at: index)
        }
        return try XCTUnwrap(copy.dataRepresentation())
    }

    private func finish(_ result: Data, _ arguments: [String]) async throws -> ProcessResult {
        let output = try XCTUnwrap(arguments.first { $0.hasPrefix("-sOutputFile=") }).dropFirst("-sOutputFile=".count)
        try result.write(to: URL(fileURLWithPath: String(output)))
        watch.look()
        lock.withLock { _runs += 1 }
        await gate?.wait()
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}
