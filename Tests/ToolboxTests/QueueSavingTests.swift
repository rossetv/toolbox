// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// What the queue does to the files people have: edits, taken names, locks and full disks, all made
/// for real in a temporary folder.
@MainActor
final class QueueSavingTests: XCTestCase {

    // MARK: a queue on a folder of its own

    /// The stub copies what it is given, where the engine resolves a link first.
    private struct ResolvingReader: OCRing {
        let stub: StubOCREngine

        func recognise(_ input: URL, options: OCROptions,
                       progress: @escaping (Double) -> Void) async throws -> RecognisedDocument {
            try await stub.recognise(input, options: options, progress: progress)
        }

        func append(_ recognised: RecognisedDocument, to target: URL, output: URL) throws {
            try stub.append(recognised, to: target.canonical, output: output)
        }
    }

    /// Acts once, at one step of putting a file in place.
    private final class Moment: @unchecked Sendable {
        private let lock = NSLock()
        private var armed: (step: RunnerUpStore.ReplaceStep, act: () -> Void)?

        func at(_ step: RunnerUpStore.ReplaceStep, _ act: @escaping () -> Void) {
            lock.withLock { armed = (step, act) }
        }

        func reached(_ step: RunnerUpStore.ReplaceStep) {
            let act: (() -> Void)? = lock.withLock {
                guard let armed, armed.step == step else { return nil }
                self.armed = nil
                return armed.act
            }
            act?()
        }
    }

    @MainActor
    private struct Desk {
        let model: QueueViewModel
        let engine: StubCompressEngine
        let reader: StubOCREngine
        let moment: Moment
        let input: URL
        let out: URL
        let cache: URL

        var job: ToolJob { model.jobs[0] }
        var row: RowVersions? { model.versions(for: job) }
        var note: String { model.recompressErrors[job.id] ?? "" }

        func shipped() throws -> FileVersion { try XCTUnwrap(row?.shipped) }

        func run() async throws {
            model.compress()
            try await settle()
        }

        func settle() async throws {
            try await waitUntil(timeout: 10) { !model.isRunning && model.switchesInFlight.isEmpty }
        }

        func change(to preset: CompressPreset) async throws {
            model.preset = preset
            try await run()
        }

        func names(in folder: URL) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        }
    }

    private let notes = Data("my own notes".utf8)

    private func folder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("queue-saving-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        TemporaryFolders.shared.removeAfterTheTest(url.deletingLastPathComponent())
        return url
    }

    /// With `linked`, what is added is a symbolic link to the original.
    private func desk(text: Bool = false, runs: [String] = ["HELLO"], cache: URL? = nil,
                      linked: Bool = false) throws -> Desk {
        let out = try folder("out")
        let root = out.deletingLastPathComponent()
        let input = root.appendingPathComponent("report.pdf")
        try FileManager.default.copyItem(at: try Fixtures.blankPDF(), to: input)
        let engine = StubCompressEngine(outcome: .compressedHeavy(before: 9_000, after: 1_200, runnerUpBytes: 3_400),
                                        shippedBytes: 1_200, runnerUpBytes: 3_400)
        let box = CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04)
        let reader = StubOCREngine(document: RecognisedDocument(
            pageText: [0: runs.map { PositionedText(text: $0, boundingBox: box) }],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        reader.growthBytes = 10
        let moment = Moment()
        let cache = cache ?? root.appendingPathComponent("cache", isDirectory: true)
        let model = QueueViewModel(
            engine: engine, ocrEngine: ResolvingReader(stub: reader), estimator: CompressEstimator(engine: RatioEngine()),
            store: RunnerUpStore(rootOverride: cache) { moment.reached($0) },
            history: HistoryStore(directory: root.appendingPathComponent("history", isDirectory: true)))
        model.outputFolder = out
        model.ocrOn = text
        let link = root.appendingPathComponent("link.pdf")
        if linked { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input) }
        model.add([linked ? link : input])
        return Desk(model: model, engine: engine, reader: reader, moment: moment,
                    input: input, out: out, cache: cache)
    }

    private func finished(text: Bool = false) async throws -> Desk {
        let desk = try desk(text: text)
        try await desk.run()
        return desk
    }

    private func replaceOriginal(_ desk: Desk) throws {
        try Data(contentsOf: try Fixtures.blankPDF(pages: 2)).write(to: desk.input, options: .atomic)
    }

    private func setLocked(_ locked: Bool, _ url: URL) {
        try? FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: url.path)
    }

    /// The file the row named before holds `content` still, and the row has gone on under a new name.
    private func assertLeftBehind(_ desk: Desk, _ old: URL, _ content: Data,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: old), content, file: file, line: line)
        let now = try desk.shipped()
        XCTAssertNotEqual(now.url, old, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: now.url).count, now.bytes, file: file, line: line)
    }

    // MARK: an edit saved while a file is put in place

    func testAnEditSavedAsTheFirstResultArrivesIsNotOurs() async throws {
        let desk = try desk()
        let url = try XCTUnwrap(desk.model.reservedDelivery(for: desk.job.id))
        let notes = notes
        desk.moment.at(.renamed) { try? notes.write(to: url) }
        try await desk.run()

        try await desk.change(to: .smallestSize)

        try assertLeftBehind(desk, url, notes)
    }

    func testAnEditSavedAsAQualityChangeArrivesIsNotOurs() async throws {
        let desk = try await finished()
        let url = try desk.shipped().url
        let notes = notes
        desk.moment.at(.renamed) { try? notes.write(to: url) }
        try await desk.change(to: .smallestSize)

        try await desk.change(to: .maximumQuality)

        try assertLeftBehind(desk, url, notes)
    }

    func testAnEditSavedWhileTheOldVersionIsKeptStaysAndTheNewOneGoesBesideIt() async throws {
        let desk = try await finished()
        let url = try desk.shipped().url
        let notes = notes
        desk.moment.at(.copied) { try? notes.write(to: url) }

        try await desk.change(to: .smallestSize)

        try assertLeftBehind(desk, url, notes)
        XCTAssertFalse(desk.model.noteIsFailure(desk.job.id), desk.note)
    }

    func testAnEditSavedDuringASwitchStaysAndTheVersionGoesBesideIt() async throws {
        for card in [VersionCardKey.runnerUp, .originalReference] {
            let desk = try await finished()
            let url = try desk.shipped().url
            let notes = notes
            desk.moment.at(.copied) { try? notes.write(to: url) }

            await desk.model.useCard(card, for: desk.job)

            try assertLeftBehind(desk, url, notes)
            XCTAssertFalse(try desk.names(in: desk.out).contains { $0.hasPrefix(".toolbox-") })
        }
    }

    func testAnEditSavedAsASwitchArrivesIsNotOurs() async throws {
        for card in [VersionCardKey.runnerUp, .originalReference] {
            let desk = try await finished()
            let url = try desk.shipped().url
            let notes = notes
            desk.moment.at(.renamed) { try? notes.write(to: url) }
            await desk.model.useCard(card, for: desk.job)

            await desk.model.useVersion(card == .runnerUp ? .runnerUp : .previous, for: desk.job)

            try assertLeftBehind(desk, url, notes)
        }
    }

    func testAnEditSavedAsTheTextArrivesIsNotOurs() async throws {
        let desk = try desk(text: true)
        let url = try XCTUnwrap(desk.model.reservedDelivery(for: desk.job.id))
        let notes = notes
        // The first file placed is the compressed one: the copy step comes only with the text.
        desk.moment.at(.copied) { desk.moment.at(.renamed) { try? notes.write(to: url) } }
        try await desk.run()

        try await desk.change(to: .smallestSize)

        try assertLeftBehind(desk, url, notes)
    }

    // MARK: a name taken meanwhile

    private func holdThenTake(_ desk: Desk, reading: Bool) async throws -> URL {
        let gate = Gate()
        if reading { desk.reader.gate = gate } else { desk.engine.gate = gate }
        let url = try XCTUnwrap(desk.model.reservedDelivery(for: desk.job.id))
        desk.model.compress()
        try await waitUntil(timeout: 10) {
            (reading ? desk.reader.recogniseCallCount : desk.engine.callCount) == 1
        }
        // A stub that writes to the name itself has it already.
        try? FileManager.default.removeItem(at: url)
        try notes.write(to: url)
        await gate.open()
        try await desk.settle()
        return url
    }

    func testANameTakenWhileCompressingGivesTheNextFreeOne() async throws {
        let desk = try desk()

        let taken = try await holdThenTake(desk, reading: false)

        try assertLeftBehind(desk, taken, notes)
        XCTAssertEqual(try desk.shipped().url.lastPathComponent, "report-compressed-1.pdf")
        XCTAssertEqual(try desk.names(in: desk.out), ["report-compressed-1.pdf", "report-compressed.pdf"])
    }

    func testANameTakenWhileReadingGivesTheNextFreeOne() async throws {
        let desk = try desk(text: true)
        desk.model.compressOn = false

        let taken = try await holdThenTake(desk, reading: true)

        XCTAssertEqual(try Data(contentsOf: taken), notes)
        let delivered = try XCTUnwrap(desk.model.deliveredURL(for: desk.job))
        XCTAssertEqual(delivered.lastPathComponent, "report-ocr-1.pdf")
        XCTAssertGreaterThan(TestSupport.fileSize(delivered), TestSupport.fileSize(desk.input))
        XCTAssertEqual(try desk.names(in: desk.out), ["report-ocr-1.pdf", "report-ocr.pdf"])
    }

    // MARK: why a file could not be saved

    func testAResultThatCannotBeSavedSaysWhyAndLeavesNothing() async throws {
        let desk = try desk()
        let gate = Gate()
        desk.engine.gate = gate
        desk.model.compress()
        try await waitUntil(timeout: 10) { desk.engine.callCount == 1 }
        try Fixtures.denyingNewEntries(true, at: desk.out)
        await gate.open()
        try await desk.settle()
        try Fixtures.denyingNewEntries(false, at: desk.out)

        guard case .failed(let why) = desk.job.state else { return XCTFail("\(desk.job.state)") }
        XCTAssertTrue(why.contains("no permission"), why)
        XCTAssertEqual(try desk.names(in: desk.out), [])
        XCTAssertEqual(try desk.names(in: desk.cache), [], "nor a second version of nothing")
    }

    func testTextThatCannotBeSavedSaysWhy() async throws {
        let desk = try desk(text: true)
        let gate = Gate()
        desk.reader.gate = gate
        desk.model.compress()
        try await waitUntil(timeout: 10) { desk.reader.recogniseCallCount == 1 }
        try Fixtures.denyingNewEntries(true, at: desk.out)
        defer { try? Fixtures.denyingNewEntries(false, at: desk.out) }
        await gate.open()
        try await desk.settle()

        guard case .done(let outcome) = desk.job.state, case .failed(let why) = outcome.ocr else {
            return XCTFail("\(desk.job.state)")
        }
        XCTAssertTrue(why.contains("no permission"), why)
        XCTAssertEqual(TestSupport.fileSize(try desk.shipped().url), 1_200)
    }

    func testAQualityChangeThatCannotBeSavedSaysWhy() async throws {
        let desk = try await finished()
        desk.engine.throwOnCall = 2
        desk.engine.errorToThrow = SaveFailure(CocoaError(.fileWriteOutOfSpace), saving: try desk.shipped().url)

        try await desk.change(to: .smallestSize)

        XCTAssertTrue(desk.note.contains("Not enough space on “out”"), desk.note)
        XCTAssertTrue(desk.note.contains("Balanced"), desk.note)
    }

    func testALockedFileIsLeftAndTheRowSaysItIsLocked() async throws {
        let desk = try await finished()
        let url = try desk.shipped().url
        let before = try Data(contentsOf: url)
        setLocked(true, url)
        defer { setLocked(false, url) }

        await desk.model.useVersion(.runnerUp, for: desk.job)
        XCTAssertTrue(desk.note.contains("locked in Finder"), desk.note)
        await desk.model.useCard(.originalReference, for: desk.job)
        XCTAssertTrue(desk.note.contains("locked in Finder"), desk.note)
        try await desk.change(to: .smallestSize)
        XCTAssertTrue(desk.note.contains("locked in Finder"), desk.note)

        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(FileManager.default.isLocked(url))
        XCTAssertEqual(try desk.shipped().bytes, before.count)
        XCTAssertEqual(try desk.names(in: desk.out), [url.lastPathComponent])
    }

    func testAFailureDoesNotPromiseAVersionWhoseFileHasGone() async throws {
        let failures: [(Desk) async throws -> Void] = [
            { desk in
                try FileManager.default.removeItem(at: desk.out)
                try await desk.change(to: .smallestSize)
            },
            { desk in
                try FileManager.default.removeItem(at: try desk.shipped().url)
                await desk.model.useCard(.originalReference, for: desk.job)
            },
        ]
        for fail in failures {
            let desk = try await finished()

            try await fail(desk)

            XCTAssertFalse(desk.note.isEmpty)
            XCTAssertFalse(desk.note.contains("You still have"), desk.note)
        }
    }

    func testAnEngineFailureWithWordsForAPersonShowsThem() async throws {
        let desk = try desk()
        desk.engine.throwOnCall = 1
        desk.engine.errorToThrow = CompressError.ghostscriptFailed("exit 1", summary: "This took too long.")

        try await desk.run()

        guard case .failed(let why) = desk.job.state else { return XCTFail("\(desk.job.state)") }
        XCTAssertEqual(why, "This took too long.")
    }

    func testAddingAFailedFileAgainStartsItsRowAfresh() async throws {
        let desk = try desk()
        desk.engine.throwOnCall = 1
        try await desk.run()

        desk.model.add([desk.input])

        XCTAssertEqual(desk.model.jobs.count, 1)
        try await desk.run()
        XCTAssertEqual(try desk.shipped().bytes, 1_200)
    }

    // MARK: no room for the version taken away

    /// A disk of its own, small enough to fill.
    private func smallDisk() throws -> (mount: URL, eject: () -> Void) {
        let image = try folder("disk").appendingPathComponent("small.dmg")
        let mount = image.deletingLastPathComponent().appendingPathComponent("mount", isDirectory: true)
        func hdiutil(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments + ["-quiet"]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try hdiutil(["create", "-size", "4m", "-fs", "HFS+", "-volname", "small", image.path])
        try hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", mount.path])
        return (mount, { try? hdiutil(["detach", mount.path, "-force"]) })
    }

    private func fill(_ disk: URL) throws {
        let file = disk.appendingPathComponent("filler")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        for size in [65_536, 512] {
            while (try? handle.write(contentsOf: Data(count: size))) != nil { try handle.synchronize() }
        }
    }

    func testASwitchToTheOriginalWithNoRoomForTheOldVersionChangesNothing() async throws {
        let disk = try smallDisk()
        defer { disk.eject() }
        let desk = try desk(cache: disk.mount.appendingPathComponent("cache", isDirectory: true))
        try await desk.run()
        let before = try desk.shipped()
        let content = try Data(contentsOf: before.url)
        try fill(disk.mount)

        await desk.model.useCard(.originalReference, for: desk.job)

        XCTAssertEqual(try desk.shipped(), before)
        XCTAssertEqual(try Data(contentsOf: before.url), content)
        XCTAssertTrue(desk.note.contains("startup disk is full"), desk.note)
        XCTAssertEqual(try desk.names(in: desk.out), [before.url.lastPathComponent])
    }

    /// The version kept before is all there is left to go back to.
    func testAQualityChangeWithNoRoomForTheOldVersionStillOffersTheOneBefore() async throws {
        let disk = try smallDisk()
        defer { disk.eject() }
        let desk = try desk(cache: disk.mount.appendingPathComponent("cache", isDirectory: true))
        desk.engine.script = { _, _ in
            .init(outcome: .compressed(before: 9_000, after: 1_200), shippedBytes: 1_200, runnerUpBytes: nil)
        }
        try await desk.run()
        try await desk.change(to: .smallestSize)
        let kept = try XCTUnwrap(desk.row?.previous)
        try fill(disk.mount)

        try await desk.change(to: .maximumQuality)

        XCTAssertEqual(try desk.shipped().preset, .maximumQuality)
        XCTAssertTrue(desk.note.contains("could not be kept"), desk.note)
        XCTAssertEqual(desk.row?.previous, kept)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.url.path))
    }

    // MARK: another original

    func testAQualityChangeAfterTheOriginalWasReplacedKeepsTheOldResult() async throws {
        let desk = try await finished()
        let old = try desk.shipped().url
        let content = try Data(contentsOf: old)
        try replaceOriginal(desk)

        try await desk.change(to: .smallestSize)

        try assertLeftBehind(desk, old, content)
        XCTAssertTrue(desk.note.contains("The original has changed"), desk.note)
        XCTAssertFalse(desk.model.noteIsFailure(desk.job.id))
    }

    func testChoosingAReplacedOriginalKeepsTheOldResult() async throws {
        let desk = try await finished()
        let old = try desk.shipped().url
        let content = try Data(contentsOf: old)
        try replaceOriginal(desk)

        await desk.model.useCard(.originalReference, for: desk.job)

        try assertLeftBehind(desk, old, content)
        XCTAssertEqual(try Data(contentsOf: try desk.shipped().url), try Data(contentsOf: desk.input))
    }

    /// The copy of an original is a result like any other.
    func testAQualityChangeKeepsTheCopyOfAnOriginalSinceReplaced() async throws {
        let desk = try await finished()
        await desk.model.useCard(.originalReference, for: desk.job)
        let old = try desk.shipped().url
        let content = try Data(contentsOf: old)
        try replaceOriginal(desk)

        try await desk.change(to: .smallestSize)

        try assertLeftBehind(desk, old, content)
    }

    func testAVersionOfAReplacedOriginalIsNotMadeAgain() async throws {
        let desk = try await finished()
        let before = try desk.shipped()
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))
        try replaceOriginal(desk)

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(desk.engine.callCount, 1, "refused before the engine starts")
        XCTAssertEqual(try desk.shipped(), before)
        XCTAssertTrue(desk.note.contains("The original has changed"), desk.note)
    }

    func testTheOldQualityOfAReplacedOriginalIsMadeNewRatherThanSwitchedTo() async throws {
        let desk = try await finished()
        try await desk.change(to: .smallestSize)
        desk.model.preset = .balanced
        XCTAssertEqual(desk.model.recompressState(for: desk.job), .instantSwitch(.balanced))

        try replaceOriginal(desk)

        XCTAssertEqual(desk.model.recompressState(for: desk.job), .armed(.balanced))
    }

    /// A different size for each quality, so that one result can be told from another.
    private func sizeByQuality(_ desk: Desk) {
        desk.engine.script = { _, preset in
            let bytes = [CompressPreset.balanced: 1_200, .smallestSize: 800, .maximumQuality: 2_000][preset]!
            return .init(outcome: .compressed(before: 9_000, after: bytes), shippedBytes: bytes,
                         runnerUpBytes: nil)
        }
    }

    /// Whether the original is replaced before or after the newer result, and even once it has gone.
    func testAVersionOfAnotherOriginalIsPutBesideTheFileInUseNeverOverIt() async throws {
        for (isRedone, isGone) in [(true, false), (true, true), (false, false)] {
            let desk = try desk()
            sizeByQuality(desk)
            try await desk.run()
            try await desk.change(to: .smallestSize)
            try replaceOriginal(desk)
            if isRedone { try await desk.change(to: .maximumQuality) }
            if isGone { try FileManager.default.removeItem(at: desk.input) }
            let inUse = try desk.shipped().url
            let content = try Data(contentsOf: inUse)

            await desk.model.useVersion(.previous, for: desk.job)

            try assertLeftBehind(desk, inUse, content)
            XCTAssertEqual(try desk.shipped().bytes, 1_200)
            XCTAssertTrue(desk.note.contains("The original has changed"), desk.note)
        }
    }

    /// Whether the copy of the old original is the file in use or a version kept beside it.
    func testACopyOfAnOriginalSinceReplacedDoesNotStandInForIt() async throws {
        for isParked in [false, true] {
            let desk = try await finished()
            await desk.model.useCard(.originalReference, for: desk.job)
            if isParked { try await desk.change(to: .smallestSize) }
            let inUse = try desk.shipped().url
            let content = try Data(contentsOf: inUse)
            try replaceOriginal(desk)
            XCTAssertEqual(desk.row?.cards.last?.key, .originalReference)

            await desk.model.useCard(.originalReference, for: desk.job)

            try assertLeftBehind(desk, inUse, content)
            XCTAssertEqual(try Data(contentsOf: try desk.shipped().url), try Data(contentsOf: desk.input))
        }
    }

    func testAQualityIsMadeRatherThanAnsweredWithTheCopyOfTheOriginal() async throws {
        let desk = try await finished()
        await desk.model.useCard(.originalReference, for: desk.job)
        try await desk.change(to: .smallestSize)

        desk.model.preset = .balanced

        XCTAssertEqual(desk.model.recompressState(for: desk.job), .armed(.balanced))
    }

    // MARK: making a version again

    /// A finished row whose second version has gone, being made again and held in the engine or,
    /// with `reading`, in the read that follows.
    private func rebuilding(reading: Bool = false) async throws -> (desk: Desk, gate: Gate) {
        let desk = try await finished(text: reading)
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))
        let gate = Gate()
        if reading { desk.reader.gate = gate } else { desk.engine.gate = gate }
        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await waitUntil(timeout: 10) {
            reading ? desk.reader.recogniseCallCount == 2 : desk.engine.callCount == 2
        }
        return (desk, gate)
    }

    func testCancellingARebuildLeavesTheFileAndNothingElse() async throws {
        for reading in [false, true] {
            let (desk, gate) = try await rebuilding(reading: reading)
            let before = try desk.shipped()
            let content = try Data(contentsOf: before.url)

            desk.model.cancel()
            await gate.open()
            try await desk.settle()

            XCTAssertEqual(try desk.shipped(), before)
            XCTAssertEqual(try Data(contentsOf: before.url), content)
            XCTAssertEqual(try desk.names(in: desk.out), [before.url.lastPathComponent])
            XCTAssertEqual(try desk.names(in: desk.cache), [])
            XCTAssertEqual(desk.row?.searchableByCard[.shipped], reading ? true : nil)
        }
    }

    func testARebuildKeepsTheVersionItTakesAway() async throws {
        let (desk, gate) = try await rebuilding()
        let content = try Data(contentsOf: try desk.shipped().url)
        XCTAssertEqual(try desk.names(in: desk.out).count, 1, "made in the cache, not in their folder")

        await gate.open()
        try await desk.settle()

        XCTAssertEqual(try desk.shipped().bytes, 3_400)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(desk.row?.runnerUp?.url)), content)
    }

    func testARebuiltVersionWithoutItsTextSaysWhyAndKeepsTheSearchableOne() async throws {
        let desk = try await finished(text: true)
        XCTAssertEqual(desk.row?.searchableByCard[.shipped], true)
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))
        desk.reader.appendShouldThrow = true

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(try desk.shipped().bytes, 3_400)
        XCTAssertEqual(desk.row?.searchableByCard[.runnerUp], true)
        guard case .done(let outcome) = desk.job.state, case .failed = outcome.ocr else {
            return XCTFail("the row must say why the version in use has no text")
        }
    }

    func testAVersionThatHadTextIsReadAgainWithTextTurnedOff() async throws {
        let desk = try await finished(text: true)
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))
        desk.model.ocrOn = false

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(desk.row?.searchableByCard[.shipped], true)
        XCTAssertEqual(desk.reader.recogniseCallCount, 2)
    }

    /// The slot's own quality, not that of the version in use.
    func testAVersionIsMadeAgainAtTheQualityItHad() async throws {
        let desk = try await finished()
        try await desk.change(to: .smallestSize)
        await desk.model.useVersion(.previous, for: desk.job)
        XCTAssertEqual(try desk.shipped().preset, .balanced)
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(desk.engine.presets.last, .smallestSize)
        XCTAssertEqual(try desk.shipped().preset, .smallestSize)
    }

    /// A finished row whose second version is a copy of the original, parked by the engine.
    private func rowWithAParkedOriginal() async throws -> Desk {
        let desk = try desk()
        desk.engine.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 1_200,
                                      compress: .compressed(before: 9_000, after: 1_200),
                                      shippedVariant: .mrc,
                                      runnerUp: RetainedVariant(kind: .original, bytes: 9_000,
                                                                searchable: false)),
                  shippedBytes: 1_200, runnerUpBytes: 9_000)
        }
        try await desk.run()
        try FileManager.default.removeItem(at: try XCTUnwrap(desk.row?.runnerUp?.url))
        return desk
    }

    func testAVanishedCopyOfTheOriginalIsCopiedAgainWithoutTheEngine() async throws {
        let desk = try await rowWithAParkedOriginal()

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(desk.engine.callCount, 1)
        XCTAssertEqual(try desk.shipped().variant, .original)
        XCTAssertEqual(try Data(contentsOf: try desk.shipped().url), try Data(contentsOf: desk.input))
    }

    func testAVanishedCopyOfAReplacedOriginalIsNotMadeFromTheNewOne() async throws {
        let desk = try await rowWithAParkedOriginal()
        let before = try desk.shipped()
        try replaceOriginal(desk)

        await desk.model.useVersion(.runnerUp, for: desk.job)
        try await desk.settle()

        XCTAssertEqual(try desk.shipped(), before)
        XCTAssertEqual(try desk.names(in: desk.cache), [])
        XCTAssertTrue(desk.note.contains("The original has changed"), desk.note)
    }

    // MARK: text that cannot be written

    func testAPageNumberDoesNotCarryAPageOfLostLettersPast() async throws {
        let desk = try desk(text: true, runs: ["page", "СПРАВКА О ДОХОДАХ", "中文文档"])

        try await desk.run()

        XCTAssertEqual(desk.reader.appendCallCount, 0)
        XCTAssertEqual(desk.row?.searchableByCard[.shipped], false)
    }

    // MARK: a form

    /// A one-page PDF with one field, of the kind named.
    private func form(_ field: String = "Tx") throws -> Data {
        try form(objects: ["<< /Type /Annot /Subtype /Widget /FT /\(field) /T (field) "
                           + "/Rect [ 72 700 300 720 ] >>"])
    }

    /// A one-page PDF whose form lists the first of `objects`, numbered from 4. Unlisted, the file
    /// has no form list and object 4 is only drawn on the page.
    private func form(objects: [String], listed: Bool = true) throws -> Data {
        let list = listed ? "/AcroForm << /Fields [ 4 0 R ] >>" : ""
        let drawn = listed ? "" : "/Annots [ 4 0 R ]"
        return try Data(contentsOf: Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R \(list) >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [ 0 0 612 792 ] \(drawn) >>"),
        ] + objects.enumerated().map { Fixtures.rawObject($0.offset + 4, $0.element) },
                                             root: 1, name: "form"))
    }

    /// A finished row for `source`, whose new file holds `result`.
    private func compressed(_ source: Data, to result: Data) async throws -> Desk {
        let desk = try desk()
        try source.write(to: desk.input)
        desk.engine.script = { _, _ in
            .init(outcome: .compressed(before: 9_000, after: result.count), shippedBytes: result.count,
                  runnerUpBytes: nil, shippedPayload: result)
        }
        try await desk.run()
        return desk
    }

    private func words(_ desk: Desk) -> String {
        QueueRowsView.describe(job: desk.job, model: desk.model, state: .finished).meta
    }

    private var plain: Data { get throws { try Data(contentsOf: Fixtures.blankPDF()) } }

    func testAFormThatLostItsFieldsSaysSoAsANote() async throws {
        let desk = try await compressed(try form(), to: try plain)

        XCTAssertTrue(words(desk).contains("form fields"), words(desk))
        XCTAssertEqual(desk.model.standing(of: desk.job), .note)
        XCTAssertFalse(desk.model.noteIsFailure(desk.job.id))

        await desk.model.useCard(.originalReference, for: desk.job)

        XCTAssertFalse(words(desk).contains("form fields"), "the original still has them")
    }

    func testNoFieldsAreReportedLostWhereNoneWere() async throws {
        let cases = [(try form(), try form()), (try plain, try plain), (try form("Sig"), try plain)]
        for (source, result) in cases {
            let desk = try await compressed(source, to: result)

            XCTAssertFalse(words(desk).contains("form fields"), words(desk))
        }
    }

    func testNestedSignaturesAndPushButtonsAreNotFieldsToFillIn() async throws {
        let forms = [
            ["<< /FT /Sig /T (parent) /Kids [ 5 0 R ] >>", "<< /Parent 4 0 R /T (child) >>"],
            ["<< /T (parent) /Kids [ 5 0 R ] >>", "<< /Parent 4 0 R /T (child) /FT /Sig >>"],
            ["<< /FT /Btn /Ff 65536 /T (button) >>"],
            ["<< /FT /Btn /Ff 65536 /T (parent) /Kids [ 5 0 R ] >>", "<< /Parent 4 0 R >>"],
            ["<< /T (loop) /Kids [ 4 0 R ] >>"],
        ]
        for objects in forms {
            let desk = try await compressed(try form(objects: objects), to: try plain)

            XCTAssertFalse(words(desk).contains("form fields"), "\(objects): \(words(desk))")
        }
    }

    func testAFieldThatTakesItsKindFromItsParentIsOneToFillIn() async throws {
        let forms = [
            ["<< /FT /Tx /T (parent) /Kids [ 5 0 R ] >>", "<< /Parent 4 0 R /T (child) >>"],
            ["<< /FT /Btn /T (tick) >>"],
        ]
        for objects in forms {
            let desk = try await compressed(try form(objects: objects), to: try plain)

            XCTAssertTrue(words(desk).contains("form fields"), "\(objects): \(words(desk))")
        }
    }

    func testFieldsDrawnOnAPageWithNoFormListCount() async throws {
        let widget = "/Type /Annot /Subtype /Widget /Rect [ 72 700 300 720 ]"
        let fields = [["<< \(widget) /FT /Tx /T (name) >>"],
                      ["<< \(widget) /Parent 5 0 R >>", "<< /FT /Tx /T (name) /Kids [ 4 0 R ] >>"]]
        let others = [["<< \(widget) /FT /Sig /T (sign) >>"],
                      ["<< /Type /Annot /Subtype /Link /Rect [ 72 700 300 720 ] >>"],
                      ["<< \(widget) /Parent 4 0 R >>"]]
        for objects in fields {
            let desk = try await compressed(try form(objects: objects, listed: false), to: try plain)
            XCTAssertTrue(words(desk).contains("form fields"), "\(objects): \(words(desk))")
        }
        for objects in others {
            let desk = try await compressed(try form(objects: objects, listed: false), to: try plain)
            XCTAssertFalse(words(desk).contains("form fields"), "\(objects): \(words(desk))")
        }
    }

    func testAFormRedoneAtAnotherQualitySaysItAgain() async throws {
        let desk = try await compressed(try form(), to: try plain)

        try await desk.change(to: .smallestSize)

        XCTAssertTrue(words(desk).contains("form fields"), words(desk))
    }

    // MARK: a linked original

    private nonisolated func isPlainFile(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            == .typeRegular
    }

    func testTheOriginalChosenForALinkedFileIsItsOwnCopy() async throws {
        let desk = try desk(linked: true)
        try await desk.run()
        let original = try Data(contentsOf: desk.input)

        await desk.model.useCard(.originalReference, for: desk.job)

        let shipped = try desk.shipped()
        XCTAssertTrue(isPlainFile(shipped.url), "a link was delivered")
        XCTAssertEqual(shipped.bytes, original.count)
        try notes.write(to: shipped.url)
        XCTAssertEqual(try Data(contentsOf: desk.input), original)
    }

    func testALinkedRowIsSizedByTheFileItPointsTo() async throws {
        let desk = try desk(linked: true)
        let size = try Data(contentsOf: desk.input).count
        XCTAssertEqual(QueueByteFormat.size(of: desk.job), size)
        desk.model.compressOn = false
        desk.model.ocrOn = true

        try await desk.run()

        XCTAssertEqual(desk.row?.originalBytes, size)
    }

    func testALinkedOriginalIsCompressedFromACopyOfTheFile() async throws {
        let input = try Fixtures.blankPDF()
        let link = input.deletingLastPathComponent().appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
        let seen = Seen()
        let engine = CompressEngine(runner: Refusing { [self] in seen.isPlainFile = isPlainFile($0) })

        _ = try? await engine.compress(link, preset: .balanced,
                                       to: input.deletingLastPathComponent().appendingPathComponent("out.pdf"),
                                       progress: { _ in })

        XCTAssertEqual(seen.isPlainFile, true)
    }

    // MARK: a locked original

    private struct Refusing: GhostscriptRunning {
        let staged: @Sendable (URL) -> Void

        func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            readPaths.forEach(staged)
            return ProcessResult(exitCode: 1, stdout: "", stderr: "")
        }
    }

    func testTheWorkFolderOfALockedOriginalIsRemoved() async throws {
        let input = try Fixtures.blankPDF()
        setLocked(true, input)
        defer { setLocked(false, input) }
        let seen = Seen()
        let engine = CompressEngine(runner: Refusing { seen.url = $0 })

        _ = try? await engine.compress(input, preset: .balanced,
                                       to: input.deletingLastPathComponent().appendingPathComponent("out.pdf"),
                                       progress: { _ in })

        let work = try XCTUnwrap(seen.url).deletingLastPathComponent()
        defer {
            setLocked(false, work.appendingPathComponent("in.pdf"))
            try? FileManager.default.removeItem(at: work)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))
        XCTAssertTrue(FileManager.default.isLocked(input), "their lock stays")
    }

    private final class Seen: @unchecked Sendable {
        var url: URL?
        var isPlainFile: Bool?
    }

    func testTheCopyOfALockedOriginalIsNotLocked() async throws {
        let desk = try desk()
        try await desk.run()
        // Locking changes no fact the stamp holds, so the original still counts as the same.
        setLocked(true, desk.input)
        defer { setLocked(false, desk.input) }

        await desk.model.useCard(.originalReference, for: desk.job)

        let shipped = try desk.shipped()
        XCTAssertEqual(shipped.variant, .original)
        XCTAssertFalse(FileManager.default.isLocked(shipped.url))
        XCTAssertEqual(try desk.names(in: desk.out), [shipped.url.lastPathComponent])
    }
}
