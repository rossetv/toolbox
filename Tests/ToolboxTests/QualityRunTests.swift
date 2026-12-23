import Combine
import XCTest
@testable import Toolbox

/// Giving finished files another quality: which files on disk are written again, and which never are.
@MainActor
final class QualityRunTests: XCTestCase {

    /// Delivers a size of its own for each quality, and holds or fails the files it is told to.
    private final class FileEngine: Compressing, @unchecked Sendable {
        private let lock = NSLock()
        private var _inputs: [URL] = []
        private var _held: Set<URL> = []
        private var _failing: Set<URL> = []
        private var _useless: Set<CompressPreset> = []
        private var _scans: Set<URL> = []
        let gate = Gate()

        var inputs: [URL] {
            get { lock.withLock { _inputs } }
            set { lock.withLock { _inputs = newValue } }
        }
        var held: Set<URL> {
            get { lock.withLock { _held } }
            set { lock.withLock { _held = newValue } }
        }
        var failing: Set<URL> {
            get { lock.withLock { _failing } }
            set { lock.withLock { _failing = newValue } }
        }
        /// Qualities that make no file smaller.
        var useless: Set<CompressPreset> {
            get { lock.withLock { _useless } }
            set { lock.withLock { _useless = newValue } }
        }

        /// Files that come out two ways.
        var scans: Set<URL> {
            get { lock.withLock { _scans } }
            set { lock.withLock { _scans = newValue } }
        }

        static func bytes(_ preset: CompressPreset) -> Int {
            switch preset {
            case .smallestSize: return 700
            case .balanced: return 1_200
            case .maximumQuality: return 2_000
            }
        }

        func compress(_ input: URL, preset: CompressPreset, to output: URL,
                      alternateOutput: URL?, rebuildScan: Bool?,
                      mrcReport: ((MRCDocumentReport) -> Void)?,
                      progress: @escaping (Double) -> Void) async throws -> RowOutcome {
            lock.withLock { _inputs.append(input) }
            if held.contains(input) {
                progress(0.95)
                await gate.wait()
                try Task.checkCancellation()
            }
            if failing.contains(input) { throw CompressError.validationFailed }
            if useless.contains(preset) {
                return RowOutcome(originalBytes: 90_000, finalBytes: 90_000, compress: .noGain(bytes: 90_000))
            }
            let bytes = Self.bytes(preset)
            try Data(repeating: 0x48, count: bytes).write(to: output)
            if scans.contains(input), let alternateOutput {
                try Data(repeating: 0x50, count: bytes + 100).write(to: alternateOutput)
                return .compressedHeavy(before: 90_000, after: bytes, runnerUpBytes: bytes + 100)
            }
            return .compressed(before: 90_000, after: bytes)
        }
    }

    private struct ScanAnalyser: PDFAnalysing {
        func pageCount(_ url: URL) throws -> Int { 1 }
        func classify(_ url: URL) throws -> PDFContentType { .scanColour }
    }

    private struct Env {
        let model: QueueViewModel
        let engine: FileEngine
        let history: HistoryStore
        let output: URL
    }

    private func env(ocr: (any OCRing)? = nil, lanes: Int = 1) throws -> Env {
        let root = try Fixtures.uniqueURL("cache").deletingLastPathComponent()
        let output = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let engine = FileEngine(), history = HistoryStore(directory: root)
        let model = QueueViewModel(
            engine: engine, ocrEngine: ocr,
            estimator: CompressEstimator(analyser: ScanAnalyser(), engine: RatioEngine(),
                                         samples: Slots(count: 2), inspections: Slots(count: 4)),
            store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache", isDirectory: true)),
            history: history,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "quality-run-\(UUID().uuidString)")),
            lanes: lanes)
        model.outputFolder = output
        return Env(model: model, engine: engine, history: history, output: output)
    }

    private func files(_ count: Int) throws -> [URL] {
        try (0..<count).map { _ in try Fixtures.bornDigitalPDF(pages: 1, lines: 2) }
    }

    private func finish(_ model: QueueViewModel) async throws {
        try await waitUntil(timeout: 15) { !model.isRunning }
    }

    /// `count` files finished at Balanced, with nothing asked of the engine since.
    private func finished(_ count: Int, _ env: Env) async throws -> [URL] {
        let files = try files(count)
        env.model.preset = .balanced
        env.model.add(files)
        env.model.compress()
        try await finish(env.model)
        env.engine.inputs = []
        return files
    }

    /// `count` files at Smallest, each with its Balanced version kept, but for those at `lost`.
    private func changedOnce(_ count: Int, lost: Set<Int> = [], _ env: Env) async throws -> [URL] {
        let files = try await finished(count, env), model = env.model
        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)))
        try await finish(model)
        for index in lost {
            try FileManager.default.removeItem(
                at: try XCTUnwrap(model.versions(for: model.jobs[index])?.previous?.url))
        }
        env.engine.inputs = []
        return files
    }

    /// Presses Cancel as soon as the first of the kept versions is back in place.
    private func changeAndCancelAfterTheFirst(_ env: Env) async throws {
        let model = env.model
        var held = 0, isCancelled = false
        let watch = model.$switchesInFlight.sink { switching in
            if switching.count < held, !isCancelled {
                isCancelled = true
                model.cancel()
            }
            held = switching.count
        }
        await model.changeQuality(to: .balanced, ids: Set(model.jobs.map(\.id)))
        watch.cancel()
        XCTAssertTrue(isCancelled, "precondition")
        try await finish(model)
    }

    private func standings(_ model: QueueViewModel) -> [QualityRun.Standing?] {
        model.jobs.map { model.qualityStanding(of: $0.id) }
    }

    private func id(_ index: Int, _ model: QueueViewModel) -> ToolJob.ID { model.jobs[index].id }

    private func shipped(_ index: Int, _ model: QueueViewModel) throws -> FileVersion {
        try XCTUnwrap(model.versions(for: model.jobs[index])?.shipped)
    }

    /// The delivered file's size on disk, which must be the size its row gives.
    private func delivered(_ index: Int, _ model: QueueViewModel) throws -> Int {
        let version = try shipped(index, model)
        XCTAssertEqual(TestSupport.fileSize(version.url), version.bytes)
        return version.bytes
    }

    private func isQueued(_ index: Int, _ model: QueueViewModel) -> Bool {
        switch model.jobs[index].state {
        case .queued, .analysing: return true
        default: return false
        }
    }

    private let balanced = FileEngine.bytes(.balanced), smallest = FileEngine.bytes(.smallestSize)

    // MARK: only the ticked files

    func testAChangeOfQualityTouchesOnlyTheTickedFinishedFiles() async throws {
        let env = try env(), model = env.model
        let files = try await finished(2, env)
        let locked = try Fixtures.encryptedPDF()
        let others = try [locked] + self.files(2)
        model.add(others)
        try await waitUntil(timeout: 10) { model.inspections[self.id(2, model)]?.problem == .locked }
        model.setSkipped(true, for: id(3, model))
        let originals = try (files + others).map { try Data(contentsOf: $0) }

        // Every row but the second: the blocked, skipped and waiting ones are not a change's to take.
        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)).subtracting([id(1, model)]))
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[0]])
        XCTAssertEqual(try delivered(0, model), smallest)
        XCTAssertEqual(try delivered(1, model), balanced)
        XCTAssertEqual((2...4).map { isQueued($0, model) }, [true, true, true])
        XCTAssertEqual(try (files + others).map { try Data(contentsOf: $0) }, originals)
        XCTAssertEqual(model.armedCount, 0, "Start must not offer the file that was left out")
        XCTAssertEqual((0...1).map { model.qualityStanding(of: id($0, model)) }, [.changed, .stayed])
        XCTAssertEqual(model.qualityRun?.before[id(0, model)], .init(quality: .balanced, bytes: balanced))
    }

    func testAChangeLeavesAFileWithOnlyTextAddedAndAReadStillOwedAlone() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [0: [PositionedText(text: "HELLO",
                                          boundingBox: CGRect(x: 0.1, y: 0.8, width: 0.5, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: Fixtures.letter, rotation: 0)],
            pagesRecognised: 1, pagesSkipped: 0, pageCount: 1))
        let env = try env(ocr: ocr), model = env.model
        // Text only.
        model.compressOn = false
        model.ocrOn = true
        model.add(try files(1))
        model.compress()
        try await finish(model)
        // Compressed, its read stopped.
        model.compressOn = true
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 2
        model.add(try files(1))
        model.compress()
        try await finish(model)
        // Compressed alone.
        model.add(try files(1))
        model.setOverride(RowOverride(ocr: false), for: id(2, model))
        ocr.throwOnRecogniseCall = 3
        model.compress()
        try await finish(model)
        XCTAssertTrue(model.isUnread(model.jobs[1]), "precondition")
        let reads = ocr.recogniseCallCount
        env.engine.inputs = []

        await model.changeQuality(to: .smallestSize, ids: [id(0, model), id(2, model)])
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [model.jobs[2].url])
        XCTAssertEqual(ocr.recogniseCallCount, reads)
        XCTAssertTrue(model.isUnread(model.jobs[1]))
    }

    func testAFileDroppedDuringAChangeJoinsItAndTheOnesWaitingDoNot() async throws {
        let env = try env(), model = env.model
        let files = try await finished(1, env)
        let new = try self.files(2)
        model.add([new[0]])
        env.engine.held = [files[0]]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await waitUntil(timeout: 10) { env.engine.inputs.count == 1 }
        XCTAssertTrue(model.isChangingQuality)

        model.add([new[1]])
        XCTAssertFalse(model.isChangingQuality)
        await env.engine.gate.open()
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[0], new[1]])
        XCTAssertTrue(isQueued(1, model))
        XCTAssertEqual(try delivered(2, model), smallest)
    }

    func testAFileLeftOutIsOfferedAgainOnceAQualityIsChosenForItOrTheBatch() async throws {
        let env = try env(), model = env.model
        _ = try await finished(3, env)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        func armed() -> [Int] { (0..<3).filter { index in model.armedJobs.contains { $0.id == id(index, model) } } }

        model.setOverride(RowOverride(ocr: true), for: id(1, model))
        XCTAssertEqual(armed(), [], "reading its text says nothing about its quality")
        model.setOverride(RowOverride(preset: .maximumQuality), for: id(1, model))
        XCTAssertEqual(armed(), [1])
        model.setOverride(RowOverride(preset: .smallestSize), for: id(2, model))
        XCTAssertEqual(armed(), [1, 2], "the batch's own quality, chosen for the file")

        await model.changeQuality(to: .maximumQuality, ids: [id(0, model)])
        try await finish(model)
        XCTAssertEqual(armed(), [])
        model.preset = .smallestSize
        XCTAssertTrue(armed().contains(2), "another batch quality offers every file again")
    }

    func testAFilesOwnQualityIsClearedOnlyOnceItsChangeHasSucceeded() async throws {
        let env = try env(), model = env.model
        let files = try await finished(3, env)
        for index in 0..<3 { model.setOverride(RowOverride(preset: .maximumQuality), for: id(index, model)) }
        func own() -> [CompressPreset?] { (0..<3).map { model.overrides[id($0, model)]?.preset } }
        env.engine.failing = [files[1]]
        env.engine.held = [files[2]]

        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)))
        try await waitUntil(timeout: 10) { env.engine.inputs.count == 3 }
        model.cancel()
        await env.engine.gate.open()
        try await finish(model)

        XCTAssertEqual(own(), [nil, .maximumQuality, .maximumQuality])
        XCTAssertEqual(model.armedJobs.map(\.id), [id(2, model)], "the stopped change is still on offer")
        XCTAssertEqual(model.recompressState(for: model.jobs[2]), .armed(.smallestSize))

        env.engine.held = []
        model.compress()
        try await finish(model)
        XCTAssertEqual(try delivered(2, model), smallest)
        XCTAssertEqual(own(), [nil, .maximumQuality, nil])
        model.preset = .balanced
        XCTAssertEqual(model.effectivePreset(for: id(1, model)), .maximumQuality,
                       "another batch quality leaves the file its own")
    }

    /// A file with its own High quality, whose change to Smallest failed.
    private func failedChangeOfAFileWithItsOwnQuality(_ env: Env) async throws -> ToolJob.ID {
        let files = try await finished(1, env), model = env.model
        let file = id(0, model)
        model.setOverride(RowOverride(preset: .maximumQuality), for: file)
        env.engine.failing = [files[0]]
        await model.changeQuality(to: .smallestSize, ids: [file])
        try await finish(model)
        return file
    }

    func testAFailedChangeTriedAgainClearsTheFilesOwnQualityOnceItSucceeds() async throws {
        let env = try env(), model = env.model
        let file = try await failedChangeOfAFileWithItsOwnQuality(env)
        model.preset = .smallestSize
        env.engine.failing = []

        await model.tryChangeAgain(file)
        try await finish(model)

        XCTAssertEqual(try delivered(0, model), smallest)
        XCTAssertNil(model.overrides[file]?.preset)
    }

    func testAFilesOwnQualityIsClearedWhenItsKeptVersionIsPutBack() async throws {
        let env = try env(), model = env.model
        _ = try await changedOnce(1, env)
        model.setOverride(RowOverride(preset: .maximumQuality), for: id(0, model))

        await model.changeQuality(to: .balanced, ids: [id(0, model)])
        try await finish(model)

        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertNil(model.overrides[id(0, model)]?.preset)
    }

    func testAFileThatWouldComeOutNoSmallerIsToldApartFromOneNotPricedYet() async throws {
        let gainsNothing = StubCompressEngine(outcome: .noGain(bytes: 1_000), shippedBytes: 0, runnerUpBytes: 0)
        let env = try HeavyEnv(contentType: .bornDigital, sampleEngine: gainsNothing)
        try await env.runToDone()
        XCTAssertEqual(try XCTUnwrap(env.model.qualityFiles().first).claims, [:])

        try await env.waitForEveryEstimate()

        XCTAssertEqual(try XCTUnwrap(env.model.qualityFiles().first).claims[.maximumQuality],
                       .atMost(TestSupport.fileSize(env.input)))
    }

    func testAFileNeverMadeSmallerIsNamedAsTheOriginalItStillIs() async throws {
        let env = try env(), model = env.model
        env.engine.useless = [.balanced, .maximumQuality]
        model.preset = .balanced
        model.add(try files(1))
        model.compress()
        try await finish(model)
        func change(to quality: CompressPreset) async throws {
            await model.changeQuality(to: quality, ids: [id(0, model)])
            try await finish(model)
        }

        try await change(to: .maximumQuality)
        XCTAssertNil(model.qualityFiles().first?.quality)

        try await change(to: .smallestSize)
        XCTAssertEqual(QueueRowsView.describe(job: model.jobs[0], model: model, state: .finished).meta,
                       "Now Smallest, was Original")
    }

    // MARK: stopping

    /// Three files, those at `own` with a quality of their own, whose change to Smallest is stopped
    /// while the file at `stop` is being made.
    private func assertAStopKeepsEveryFileNotDone(own: Set<Int>, stop: Int) async throws {
        let env = try env(), model = env.model
        let files = try await finished(3, env)
        for index in own { model.setOverride(RowOverride(preset: .maximumQuality), for: id(index, model)) }
        env.engine.held = [files[stop]]
        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)))
        try await waitUntil(timeout: 10) { env.engine.inputs.count == stop + 1 }
        model.cancel()
        await env.engine.gate.open()
        try await finish(model)

        let left = (stop..<3).map { id($0, model) }
        let what = "own \(own.sorted()), stopped at \(stop)"
        XCTAssertEqual(left.map { model.qualityStanding(of: $0) },
                       left.map { _ in .notReached }, what)
        XCTAssertEqual(model.armedJobs.map(\.id), left, what)
        XCTAssertTrue(model.continuesQualityChange, what)

        env.engine.held = []
        model.compress()
        try await finish(model)
        XCTAssertEqual(try (0..<3).map { try delivered($0, model) }, [smallest, smallest, smallest], what)
        XCTAssertEqual((0..<3).map { model.overrides[id($0, model)]?.preset }, [nil, nil, nil], what)
    }

    func testAStoppedChangeKeepsFilesWithTheirOwnQuality() async throws {
        for own in [Set([0, 1, 2]), Set([0, 2])] {
            for stop in [0, 1] { try await assertAStopKeepsEveryFileNotDone(own: own, stop: stop) }
        }
    }

    func testAStoppedChangeOffersOnlyTheTickedFilesItDidNotReach() async throws {
        let env = try env(), model = env.model
        let files = try await finished(4, env)
        env.engine.held = [files[1]]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model), id(1, model), id(2, model)])
        try await waitUntil(timeout: 10) { env.engine.inputs.count == 2 }
        XCTAssertEqual((0...3).map { model.qualityStanding(of: id($0, model)) },
                       [.changed, .remaking, .waiting, .stayed])
        model.cancel()
        await env.engine.gate.open()
        try await finish(model)

        XCTAssertEqual(model.armedJobs.map(\.id), [id(1, model), id(2, model)])
        XCTAssertEqual(try (0...3).map { try delivered($0, model) }, [smallest, balanced, balanced, balanced])
        XCTAssertEqual((0...3).map { model.qualityStanding(of: id($0, model)) },
                       [.changed, .notReached, .notReached, .stayed])

        // Start goes on with the change, and not with a file that needs a password.
        model.add([try Fixtures.encryptedPDF()])
        try await waitUntil(timeout: 10) { model.inspections[self.id(4, model)]?.problem == .locked }
        XCTAssertTrue(model.continuesQualityChange)
        env.engine.inputs = []
        model.compress()
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[1], files[2]])
        XCTAssertEqual((0...3).map { model.qualityStanding(of: id($0, model)) },
                       [.changed, .changed, .changed, .stayed])
        XCTAssertTrue(isQueued(4, model))
    }

    func testCancelWhileKeptVersionsArePutBackLeavesTheRestForStart() async throws {
        let env = try env(), model = env.model
        let files = try await changedOnce(3, lost: [2], env)

        try await changeAndCancelAfterTheFirst(env)

        XCTAssertEqual(env.engine.inputs, [], "nothing is made again after a cancel")
        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [balanced, smallest, smallest])
        XCTAssertEqual(standings(model), [.changed, .notReached, .notReached])
        XCTAssertFalse(model.isStopping)
        XCTAssertTrue(model.continuesQualityChange)
        XCTAssertEqual(model.armedCount, 2)

        // The version kept needs no original.
        try FileManager.default.removeItem(at: files[1])
        model.compress()
        try await waitUntil(timeout: 10) { [self] in standings(model) == [.changed, .changed, .changed] }
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[2]])
        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [balanced, balanced, balanced])
    }

    func testNothingIsOfferedAgainWhileKeptVersionsArePutBack() async throws {
        let env = try env(), model = env.model
        _ = try await changedOnce(2, env)

        let change = Task { await model.changeQuality(to: .balanced, ids: Set(model.jobs.map(\.id))) }
        while model.switchesInFlight.isEmpty { await Task.yield() }
        XCTAssertTrue(model.isPuttingKeptVersionsBack, "precondition")
        XCTAssertEqual(model.jobs.map { model.recompressState(for: $0) }, [.none, .none])

        await change.value
        XCTAssertEqual(try (0...1).map { try delivered($0, model) }, [balanced, balanced])
    }

    func testAnAnswerForEveryScanDuringAChangeLeavesTheNewQualityInUse() async throws {
        let env = try env(), model = env.model
        let files = try files(1)
        env.engine.scans = Set(files)
        model.preset = .balanced
        model.add(files)
        model.compress()
        try await finish(model)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        XCTAssertEqual(model.waitingScans, [id(0, model)], "precondition")

        let change = Task { await model.changeQuality(to: .balanced, ids: [id(0, model)]) }
        while model.switchesInFlight.isEmpty { await Task.yield() }
        await model.setScanPreference(.realPaper)
        await change.value

        XCTAssertEqual(try shipped(0, model).preset, .balanced)
        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .changed)
    }

    /// One scan at Smallest, its question open and its Balanced version kept.
    private func scanAtSmallest(_ env: Env) async throws -> ToolJob.ID {
        let model = env.model, files = try files(1)
        env.engine.scans = Set(files)
        model.preset = .balanced
        model.add(files)
        model.compress()
        try await finish(model)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        XCTAssertEqual(model.waitingScans, [id(0, model)], "precondition")
        return id(0, model)
    }

    /// Makes the scan again at Balanced, and calls `meanwhile` as the run takes the row to put the
    /// new pair in place.
    private func remake(_ scan: ToolJob.ID, _ env: Env,
                        meanwhile: @escaping @MainActor () -> [Task<Void, Never>]) async throws {
        let model = env.model
        try FileManager.default.removeItem(
            at: try XCTUnwrap(model.versions(for: model.jobs[0])?.previous?.url))
        var tasks: [Task<Void, Never>] = []
        let watch = model.$switchesInFlight.sink { switching in
            if switching.contains(scan), tasks.isEmpty { tasks = meanwhile() }
        }
        await model.changeQuality(to: .balanced, ids: [scan])
        try await finish(model)
        watch.cancel()
        XCTAssertFalse(tasks.isEmpty, "precondition")
        for task in tasks { await task.value }
        try await waitUntil(timeout: 10) { model.switchesInFlight.isEmpty }
    }

    func testAnAnswerThatWaitedOutAChangeOfQualityDoesNotUndoIt() async throws {
        let env = try env(), model = env.model
        let scan = try await scanAtSmallest(env)

        let change = Task { await model.changeQuality(to: .balanced, ids: [scan]) }
        while model.switchesInFlight.isEmpty { await Task.yield() }
        await model.resolveConsent(scan, keeping: .plain)
        await change.value

        XCTAssertEqual(try shipped(0, model).preset, .balanced)
        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.qualityStanding(of: scan), .changed)
        XCTAssertEqual(model.waitingScans, [], "the version kept beside it is of the other quality")
    }

    func testAnAnswerAboutTheOldPairLeavesTheRemadeOneToBeChosen() async throws {
        let env = try env(), model = env.model
        let scan = try await scanAtSmallest(env)

        try await remake(scan, env) { [Task { await model.resolveConsent(scan, keeping: .plain) }] }

        XCTAssertEqual(try shipped(0, model).preset, .balanced)
        XCTAssertEqual(try shipped(0, model).variant, .mrc, "as the run delivered it")
        XCTAssertEqual(model.waitingScans, [scan])
    }

    func testAnAnswerForEveryScanSettlesTheRemadePairAnOldAnswerLeftAlone() async throws {
        let env = try env(), model = env.model
        let scan = try await scanAtSmallest(env)

        try await remake(scan, env) {
            [Task { await model.resolveConsent(scan, keeping: .mrc) },
             Task { await model.setScanPreference(.realPaper) }]
        }

        XCTAssertEqual(try shipped(0, model).preset, .balanced)
        XCTAssertEqual(try shipped(0, model).variant, .plain)
        XCTAssertEqual(model.waitingScans, [])
    }

    func testStartPutsBackTheKeptVersionsACancelLeftAlongWithNewFiles() async throws {
        let env = try env(), model = env.model
        _ = try await changedOnce(2, env)
        try await changeAndCancelAfterTheFirst(env)
        let new = try files(1)
        model.add(new)

        model.compress()
        XCTAssertFalse(model.canStart, "a second press must not start another run")
        try await waitUntil(timeout: 10) { [self] in !model.canStart && !isQueued(2, model) && !model.isRunning }

        XCTAssertEqual(env.engine.inputs, new)
        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [balanced, balanced, balanced])
    }

    func testAQuitWhileKeptVersionsArePutBackIsNotHeldUp() async throws {
        let env = try env(), model = env.model
        let files = try await changedOnce(3, lost: [2], env)
        env.engine.held = [files[2]]
        let guardian = QuitGuard()
        var quits = false
        guardian.watch(model)
        guardian.comeForward = {}
        guardian.confirmStop = { _ in true }
        guardian.finishQuit = { quits = $0 }

        let change = Task { await model.changeQuality(to: .balanced, ids: Set(model.jobs.map(\.id))) }
        while model.switchesInFlight.isEmpty { await Task.yield() }
        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)

        // Well inside the time a quit waits at most.
        try await waitUntil(timeout: 4) { quits }
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(env.engine.inputs, [])
        await change.value
    }

    func testAChangeDoesNotWaitForAVersionBeingMadeAgainOnAnotherFile() async throws {
        let env = try env(), model = env.model
        let files = try files(3)
        env.engine.scans = [files[2]]
        model.preset = .balanced
        model.add(files)
        model.compress()
        try await finish(model)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model), id(1, model)])
        try await finish(model)
        // The second has to be made again, and so has the other version of the third.
        try FileManager.default.removeItem(at: try XCTUnwrap(model.versions(for: model.jobs[1])?.previous?.url))
        try FileManager.default.removeItem(at: try XCTUnwrap(model.versions(for: model.jobs[2])?.runnerUp?.url))
        env.engine.held = [files[2]]

        let change = Task { await model.changeQuality(to: .balanced, ids: [id(0, model), id(1, model)]) }
        while model.switchesInFlight.isEmpty { await Task.yield() }
        await model.useVersion(.runnerUp, for: model.jobs[2])
        XCTAssertTrue(model.isRebuildingVersion, "precondition")

        try await waitUntil(timeout: 10) { [self] in
            (0...1).allSatisfy { model.qualityStanding(of: id($0, model)) == .changed } && !model.isRunning
        }
        XCTAssertTrue(model.isRebuildingVersion)
        await env.engine.gate.open()
        await change.value
        try await waitUntil(timeout: 10) { model.switchesInFlight.isEmpty }
        XCTAssertEqual(try shipped(2, model).variant, .plain)
        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [balanced, balanced, balanced + 100])
    }

    func testAnOrdinaryRunEndsTheChange() async throws {
        let env = try env(), model = env.model
        _ = try await finished(1, env)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        model.add(try files(1))
        model.compress()
        try await finish(model)

        XCTAssertNil(model.qualityRun)
    }

    // MARK: a file that fails

    func testAFileThatFailsKeepsItsVersionAndIsTriedAgainAlone() async throws {
        let env = try env(), model = env.model
        let files = try await finished(3, env)
        env.engine.failing = [files[0]]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model), id(1, model)])
        try await finish(model)

        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [balanced, smallest, balanced])
        XCTAssertEqual(model.armedCount, 0, "the footer must not offer it as well")
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .failed)
        XCTAssertNotNil(model.recompressErrors[id(0, model)])
        XCTAssertEqual((0...2).map { model.canTryChangeAgain(id($0, model)) }, [true, false, false])

        env.engine.failing = []
        env.engine.inputs = []
        await model.tryChangeAgain(id(0, model))
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[0]])
        XCTAssertEqual(try (0...2).map { try delivered($0, model) }, [smallest, smallest, balanced])
        XCTAssertEqual((0...2).map { model.qualityStanding(of: id($0, model)) }, [.changed, .changed, .stayed])
        XCTAssertNil(model.recompressErrors[id(0, model)])
        XCTAssertFalse(model.canTryChangeAgain(id(0, model)))
    }

    func testAKeptVersionThatCannotBePutBackLeavesBothVersionsAndIsTriedAgain() async throws {
        let env = try env(), model = env.model
        let files = try await finished(1, env)
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        let kept = try XCTUnwrap(model.versions(for: model.jobs[0])?.previous?.url)
        try Fixtures.denyingNewEntries(true, at: env.output)

        await model.changeQuality(to: .balanced, ids: [id(0, model)])

        try Fixtures.denyingNewEntries(false, at: env.output)
        XCTAssertEqual(try delivered(0, model), smallest)
        XCTAssertEqual(TestSupport.fileSize(kept), balanced)
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .failed)
        XCTAssertNotNil(model.recompressErrors[id(0, model)])

        env.engine.inputs = []
        // The version kept needs no original.
        try FileManager.default.removeItem(at: files[0])
        await model.tryChangeAgain(id(0, model))

        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .changed)
        XCTAssertEqual(env.engine.inputs, [])
    }

    func testTryingAgainAfterALaterChangeKeepsTheFilesOfThatChange() async throws {
        let env = try env(), model = env.model
        let files = try await finished(2, env)
        env.engine.failing = [files[0]]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        await model.changeQuality(to: .smallestSize, ids: [id(1, model)])
        try await finish(model)

        env.engine.failing = []
        await model.tryChangeAgain(id(0, model))
        try await finish(model)

        XCTAssertEqual(standings(model), [.changed, .changed])
        XCTAssertEqual(model.qualityRun?.before[id(1, model)], .init(quality: .balanced, bytes: balanced))
    }

    func testAFailedFileWhoseOriginalHasGoneIsNotOfferedAnotherTry() async throws {
        let env = try env(), model = env.model
        let files = try await finished(1, env)
        env.engine.failing = [files[0]]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)
        XCTAssertTrue(model.canTryChangeAgain(id(0, model)), "precondition")

        try FileManager.default.removeItem(at: files[0])

        XCTAssertFalse(model.canTryChangeAgain(id(0, model)))
    }

    func testAQualityThatMakesAFileNoSmallerLeavesItAsItWas() async throws {
        let env = try env(), model = env.model
        _ = try await finished(1, env)
        env.engine.useless = [.smallestSize]
        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])
        try await finish(model)

        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .noSmaller)
        XCTAssertEqual(model.qualityFiles().first?.tried, [.smallestSize])
    }

    // MARK: versions and files that have gone

    func testKeptVersionsArePutBackAndTheRestMadeAgain() async throws {
        let env = try env(), model = env.model
        let files = try await finished(4, env)
        let ids = Set(model.jobs.map(\.id))
        await model.changeQuality(to: .smallestSize, ids: ids)
        try await finish(model)
        env.engine.inputs = []
        // The second has lost its kept version, the third its delivered file, the fourth its original.
        try FileManager.default.removeItem(at: try XCTUnwrap(model.versions(for: model.jobs[1])?.previous?.url))
        try FileManager.default.removeItem(at: try shipped(2, model).url)
        try FileManager.default.removeItem(at: files[3])

        await model.changeQuality(to: .balanced, ids: ids)
        try await finish(model)

        XCTAssertEqual(env.engine.inputs, [files[1], files[2]])
        XCTAssertEqual(try (0...3).map { try delivered($0, model) }, Array(repeating: balanced, count: 4))
        XCTAssertEqual(model.jobs.map { model.qualityStanding(of: $0.id) },
                       Array(repeating: .changed, count: 4))
    }

    func testAKeptVersionOfAnotherDocumentIsNotPutBackOnceTheOriginalHasGone() async throws {
        let env = try env(), model = env.model
        let files = try await changedOnce(1, env)
        try Data(contentsOf: try Fixtures.bornDigitalPDF(pages: 2, lines: 5)).write(to: files[0])
        await model.changeQuality(to: .maximumQuality, ids: [id(0, model)])
        try await finish(model)
        let inUse = try shipped(0, model)
        XCTAssertEqual(inUse.preset, .maximumQuality, "precondition")
        XCTAssertEqual(model.versions(for: model.jobs[0])?.previous?.preset, .balanced, "precondition")
        try FileManager.default.removeItem(at: files[0])

        XCTAssertNil(model.qualityFiles().first?.held)
        await model.changeQuality(to: .balanced, ids: [id(0, model)])
        XCTAssertEqual(try shipped(0, model), inUse)

        model.preset = .balanced
        XCTAssertNotEqual(model.recompressState(for: model.jobs[0]), .instantSwitch(.balanced))
    }

    func testAFileWhoseOriginalHasGoneIsNotSentToTheRun() async throws {
        let env = try env(), model = env.model
        let files = try await finished(1, env)
        try FileManager.default.removeItem(at: files[0])
        XCTAssertEqual(model.qualityFiles().first?.isOriginalMissing, true)

        await model.changeQuality(to: .smallestSize, ids: [id(0, model)])

        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.preset, .balanced, "a press that changes nothing leaves the batch as it was")
    }

    func testAFileSwitchedToItsOriginalCanBeMadeAtTheQualityItHad() async throws {
        let env = try env(), model = env.model
        let files = try await finished(1, env)
        await model.useCard(.originalReference, for: model.jobs[0])
        try FileManager.default.removeItem(at: try XCTUnwrap(model.versions(for: model.jobs[0])?.previous?.url))
        XCTAssertNil(try XCTUnwrap(model.qualityFiles().first).quality)
        XCTAssertEqual(model.armedCount, 0, "switching to the original asks for nothing")

        env.engine.held = [files[0]]
        await model.changeQuality(to: .balanced, ids: [id(0, model)])
        try await waitUntil(timeout: 10) { env.engine.inputs.count == 1 }
        model.cancel()
        await env.engine.gate.open()
        try await finish(model)
        XCTAssertEqual(model.armedCount, 1, "stopped, it is still to be made")

        env.engine.held = []
        model.compress()
        try await finish(model)
        XCTAssertEqual(try delivered(0, model), balanced)
        XCTAssertEqual(model.qualityStanding(of: id(0, model)), .changed)
    }

    // MARK: scans that cannot be rebuilt

    private func scans() throws -> [URL] {
        let scan = try Fixtures.colourTextScanPDF(pages: 1)
        return [scan, try Fixtures.attaching("kept", to: scan)]
    }

    func testAScanWithAnAttachedFileIsNotSaidToBeRebuilt() async throws {
        let env = try env(lanes: 2), model = env.model
        let files = try scans()
        model.preset = .balanced
        model.add(files)
        try await waitUntil(timeout: 15) {
            model.jobs.allSatisfy {
                model.inspections[$0.id]?.rebuildable != nil && model.analysis(for: $0)?.contentType != nil
            }
        }
        env.engine.held = Set(files)
        model.compress()
        try await waitUntil(timeout: 10) { model.jobs.allSatisfy { model.legLabel(for: $0.id) != nil } }
        try await waitUntil(timeout: 10) {
            model.jobs.map { model.legLabel(for: $0.id) } == ["Rebuilding scan…", "Compressing…"]
        }
        await env.engine.gate.open()
        try await finish(model)
    }

    func testAScanWithAnAttachedFileIsPricedByWhatItsLastRunMade() async throws {
        let env = try env(lanes: 2), model = env.model
        model.preset = .balanced
        model.add(try scans())
        try await waitUntil(timeout: 15) {
            model.jobs.allSatisfy {
                model.inspections[$0.id]?.rebuildable != nil && model.analysis(for: $0)?.isFinal == true
            }
        }
        model.compress()
        try await finish(model)

        // Estimated at 30 to 50 against Balanced, which came out at `balanced` bytes.
        let attached = try XCTUnwrap(model.qualityFiles().last?.claims[.smallestSize])
        XCTAssertEqual(Double(attached.bytes), Double(balanced) * 0.6, accuracy: 2)
    }

    // MARK: what the history says

    func testAStoppedRunIsCalledStoppedOnlyWhileOneOfItsOwnFilesIsUnfinished() async throws {
        let ocr = StubOCREngine(document: RecognisedDocument(
            pageText: [:], geometry: [:], pagesRecognised: 0, pagesSkipped: 1, pageCount: 1))
        ocr.recogniseError = CancellationError()
        ocr.throwOnRecogniseCall = 1
        let env = try env(ocr: ocr), model = env.model
        model.ocrOn = true
        _ = try await finished(1, env)
        XCTAssertTrue(model.isUnread(model.jobs[0]), "precondition")

        // One new file is finished; only the read owed to the run before is stopped.
        let gate = Gate()
        ocr.gate = gate
        model.add(try files(1))
        model.setOverride(RowOverride(ocr: false), for: id(1, model))
        model.compress()
        try await waitUntil(timeout: 10) { model.runFinishedCount == 1 && ocr.recogniseCallCount == 2 }
        model.cancel()
        await gate.open()
        try await finish(model)
        let whole = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([whole.successCount, whole.fileCount], [1, 1])
        XCTAssertFalse(whole.cancelled)
        XCTAssertNil(whole.failureNote)

        // One of two new files is not.
        let new = try files(2)
        model.ocrOn = false
        env.engine.held = [new[1]]
        model.add(new)
        model.compress()
        try await waitUntil(timeout: 10) { env.engine.inputs.last == new[1] }
        model.cancel()
        await env.engine.gate.open()
        try await finish(model)
        let cut = try XCTUnwrap(env.history.batches.first)
        XCTAssertEqual([cut.successCount, cut.fileCount], [1, 2])
        XCTAssertTrue(cut.cancelled)
        XCTAssertEqual(cut.failureNote, "cancelled, one not started")
    }
}
