import XCTest
@testable import Toolbox

/// Scans that came out two ways: which version is kept without the person saying so, which questions
/// still wait.
@MainActor
final class ScanChoiceTests: XCTestCase {

    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    private func defaults() throws -> UserDefaults {
        let suite = "toolbox.tests.\(UUID().uuidString)"
        suites.append(suite)
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    /// Every scan comes out as sharp text in use, with real paper kept beside it.
    private func env(isUpdating: @escaping () -> Bool = { false }) throws -> HeavyEnv {
        try HeavyEnv(defaults: try defaults(), isUpdating: isUpdating)
    }

    private func finish(_ model: QueueViewModel) async throws {
        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning && model.switchesInFlight.isEmpty }
    }

    private func finishedRow(_ env: HeavyEnv, _ url: URL? = nil) async throws -> ToolJob.ID {
        let id = try await env.addRow(url)
        try await finish(env.model)
        return id
    }

    private func job(_ model: QueueViewModel, _ id: ToolJob.ID) throws -> ToolJob {
        try XCTUnwrap(model.jobs.first { $0.id == id })
    }

    private func row(_ model: QueueViewModel, _ id: ToolJob.ID) throws -> RowVersions {
        try XCTUnwrap(model.versions(for: try job(model, id)))
    }

    // MARK: the saved answer

    func testASavedAnswerIsReadAsItWasGiven() throws {
        let untouched = try defaults()
        XCTAssertEqual(ScanPreference.saved(in: untouched), .ask)

        let switchedOff = try defaults()
        switchedOff.set(false, forKey: "rebuildScansWithoutAsking")
        XCTAssertEqual(ScanPreference.saved(in: switchedOff), .ask)

        let switchedOn = try defaults()
        switchedOn.set(true, forKey: "rebuildScansWithoutAsking")
        XCTAssertEqual(ScanPreference.saved(in: switchedOn), .sharpText)

        ScanPreference.realPaper.save(to: switchedOn)
        XCTAssertEqual(ScanPreference.saved(in: switchedOn), .realPaper,
                       "the old setting never overrides a later answer")
        ScanPreference.ask.save(to: switchedOn)
        XCTAssertEqual(ScanPreference.saved(in: switchedOn), .ask)
    }

    func testAnAnswerOutlivesTheSessionThatGaveIt() async throws {
        let defaults = try defaults()
        let first = try HeavyEnv(defaults: defaults)
        await first.model.setScanPreference(.realPaper)

        let second = try HeavyEnv(defaults: defaults)

        XCTAssertEqual(second.model.scanPreference, .realPaper)
    }

    // MARK: settling

    func testAlwaysRealPaperSettlesEveryWaitingScanAndKeepsTheSharpOne() async throws {
        let env = try env()
        let model = env.model
        let first = try await finishedRow(env)
        let second = try await finishedRow(env, try Fixtures.blankPDF())
        model.postponeScan(second)

        await model.setScanPreference(.ask)
        XCTAssertEqual(model.pendingConsents, [first, second], "asking settles nothing")

        await model.setScanPreference(.realPaper)

        XCTAssertTrue(model.pendingConsents.isEmpty)
        for id in [first, second] {
            let row = try row(model, id)
            XCTAssertEqual(row.shipped?.variant, .plain)
            XCTAssertEqual(TestSupport.fileSize(try XCTUnwrap(row.shipped?.url)), HeavyEnv.normalBytes)
            XCTAssertEqual(row.runnerUp?.variant, .mrc)
            XCTAssertEqual(TestSupport.fileSize(try XCTUnwrap(row.runnerUp?.url)), HeavyEnv.heavyBytes,
                           "the version not kept can still be chosen")
        }
    }

    func testAScanFinishedUnderAlwaysRealPaperIsNotAskedAbout() async throws {
        let env = try env()
        await env.model.setScanPreference(.realPaper)

        let id = try await finishedRow(env)

        XCTAssertTrue(env.model.pendingConsents.isEmpty)
        XCTAssertEqual(try row(env.model, id).shipped?.variant, .plain)
    }

    func testNothingIsSettledWhileAnUpdateIsInstalling() async throws {
        var updating = false
        let env = try env(isUpdating: { updating })
        let id = try await finishedRow(env)

        updating = true
        await env.model.setScanPreference(.realPaper)

        XCTAssertEqual(env.model.pendingConsents, [id])
        XCTAssertEqual(try row(env.model, id).shipped?.variant, .mrc)
    }

    func testAVersionPutInUseByHandAnswersTheQuestion() async throws {
        let env = try env()
        let model = env.model
        let id = try await finishedRow(env)

        await model.useVersion(.runnerUp, for: try job(model, id))
        XCTAssertTrue(model.pendingConsents.isEmpty)
        await model.setScanPreference(.sharpText)

        XCTAssertEqual(try row(model, id).shipped?.variant, .plain,
                       "a saved answer never takes back what was chosen by hand")
    }

    // MARK: which questions wait

    func testAPostponedQuestionIsNotCountedUntilTheScanComesOutAgain() async throws {
        let env = try env()
        let model = env.model
        model.preset = .balanced
        let first = try await finishedRow(env)
        let second = try await finishedRow(env, try Fixtures.blankPDF())

        model.postponeScan(first)

        XCTAssertEqual(model.waitingScans, [second])
        XCTAssertTrue(model.isScanUnanswered(first), "its row still offers it")

        model.preset = .smallestSize
        try await finish(model)

        XCTAssertEqual(model.waitingScans, [first, second])
    }

    func testAPairThatNoLongerResolvesIsNeitherCountedNorSettled() async throws {
        let env = try env()
        let model = env.model
        model.preset = .balanced
        let id = try await finishedRow(env)
        // The next quality comes out as sharp text with only a copy of the original beside it.
        env.stub.script = { _, _ in
            .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 700,
                                      compress: .compressed(before: 9_000, after: 700),
                                      shippedVariant: .mrc,
                                      runnerUp: RetainedVariant(kind: .original, bytes: 9_000,
                                                                searchable: false)),
                  shippedBytes: 700, runnerUpBytes: 9_000)
        }
        model.preset = .smallestSize
        try await finish(model)

        XCTAssertTrue(model.waitingScans.isEmpty)
        XCTAssertFalse(model.isScanUnanswered(id))

        await model.setScanPreference(.realPaper)

        XCTAssertTrue(model.pendingConsents.isEmpty)
        XCTAssertEqual(try row(model, id).shipped?.variant, .mrc)
    }
}
