import XCTest
@testable import Toolbox

/// Scans that came out two ways: which version is kept without the person saying so, which questions
/// still wait, and what each kept version would take to choose.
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

    private func facts(_ model: QueueViewModel, _ id: ToolJob.ID) throws -> [VersionCardKey: VersionFact] {
        Dictionary(uniqueKeysWithValues: model.versionFacts(for: try job(model, id)).map { ($0.key, $0) })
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

    func testAnAnswerGivenInAnOlderReleaseSinceIsTheOneKept() throws {
        let defaults = try defaults()
        ScanPreference.realPaper.save(to: defaults)

        defaults.set(true, forKey: "rebuildScansWithoutAsking")
        XCTAssertEqual(ScanPreference.saved(in: defaults), .sharpText)
        XCTAssertEqual(ScanPreference.saved(in: defaults), .sharpText, "and it is kept from then on")

        ScanPreference.realPaper.save(to: defaults)
        XCTAssertEqual(ScanPreference.saved(in: defaults), .realPaper)
        defaults.set(false, forKey: "rebuildScansWithoutAsking")
        XCTAssertEqual(ScanPreference.saved(in: defaults), .ask)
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

    // MARK: what is said once every scan is chosen for

    func testChoosingForEveryScanWithAnAnswerSaysSoAndCountsTheOthersWaiting() async throws {
        let env = try env()
        let model = env.model
        let first = try await finishedRow(env)
        _ = try await finishedRow(env, try Fixtures.blankPDF())

        await model.resolveConsent(first, keeping: .plain)
        await model.setScanPreference(.realPaper, announcing: true)

        XCTAssertEqual(model.scanNotice, ScanNotice(kept: .plain, alsoWaiting: 1))
    }

    func testAPostponedScanSettledAlongWithAnAnswerIsCounted() async throws {
        let env = try env(), model = env.model
        let first = try await finishedRow(env)
        let second = try await finishedRow(env, try Fixtures.blankPDF())
        model.postponeScan(second)

        await model.resolveConsent(first, keeping: .plain)
        await model.setScanPreference(.realPaper, announcing: true)

        XCTAssertEqual(model.scanNotice?.alsoWaiting, 1)
    }

    func testAScanThatCouldNotBeSettledIsNotCounted() async throws {
        let env = try env(), model = env.model
        let first = try await finishedRow(env)
        let second = try await finishedRow(env, try Fixtures.blankPDF())
        let paper = try XCTUnwrap(try row(model, second).runnerUp?.url)

        await model.resolveConsent(first, keeping: .plain)
        try FileManager.default.removeItem(at: paper)
        await model.setScanPreference(.realPaper, announcing: true)

        XCTAssertEqual(model.scanNotice?.alsoWaiting, 0)
    }

    func testWhatWasSaidGoesOnceItIsOutOfDate() async throws {
        let env = try env()
        let model = env.model
        let id = try await finishedRow(env)
        func says(until act: () async throws -> Void) async throws -> ScanNotice? {
            await model.setScanPreference(.realPaper, announcing: true)
            XCTAssertNotNil(model.scanNotice, "precondition")
            try await act()
            return model.scanNotice
        }

        var after = try await says { await model.setScanPreference(.ask) }
        XCTAssertNil(after, "back to asking")
        after = try await says { await model.setScanPreference(.sharpText) }
        XCTAssertNil(after, "chosen from the menu, which shows its own tick")
        after = try await says { await model.useCard(.runnerUp, for: try job(model, id)) }
        XCTAssertNil(after, "a version chosen by hand")
        after = try await says { _ = try await finishedRow(env, try Fixtures.blankPDF()) }
        XCTAssertNil(after, "a new run reports itself")
        let added = try Fixtures.blankPDF()
        after = try await says { model.add([added]) }
        XCTAssertNil(after, "files added, whose estimate it would hide")
        after = try await says { model.remove(try XCTUnwrap(model.jobs.last)) }
        XCTAssertNil(after, "a file removed")
        after = try await says { model.clearList() }
        XCTAssertNil(after, "the list it spoke of has gone")
    }

    // MARK: a choice by hand beside a saved answer

    private func untilSwitching(_ model: QueueViewModel) async {
        while model.switchesInFlight.isEmpty { await Task.yield() }
    }

    func testASavedAnswerGivenDuringASwitchByHandLeavesThatChoice() async throws {
        let env = try env(), model = env.model
        let id = try await finishedRow(env)
        let job = try job(model, id)

        let choice = Task { await model.useVersion(.runnerUp, for: job) }
        await untilSwitching(model)
        await model.setScanPreference(.sharpText)
        _ = await choice.value

        XCTAssertEqual(try row(model, id).shipped?.variant, .plain)
        XCTAssertTrue(model.pendingConsents.isEmpty)
    }

    func testASavedAnswerGivenWhileTheChosenVersionIsMadeAgainLeavesThatChoice() async throws {
        let env = try env(), model = env.model
        let first = try await finishedRow(env)
        let second = try await finishedRow(env, try Fixtures.blankPDF())
        try FileManager.default.removeItem(at: try XCTUnwrap(row(model, first).runnerUp?.url))
        let gate = Gate()
        env.stub.gate = gate
        await model.useVersion(.runnerUp, for: try job(model, first))
        XCTAssertTrue(model.isRebuildingVersion, "precondition")

        let always = Task { await model.setScanPreference(.sharpText) }
        try await waitUntil(timeout: 5) { !model.pendingConsents.contains(second) }
        XCTAssertEqual(model.pendingConsents, [first], "the others are settled without waiting for it")
        await gate.open()
        await always.value
        try await waitUntil(timeout: 5) { model.switchesInFlight.isEmpty }

        XCTAssertEqual(try row(model, first).shipped?.variant, .plain)
        XCTAssertTrue(model.pendingConsents.isEmpty)
    }

    func testAnAnswerByHandDuringASavedOneHasTheLastWord() async throws {
        let env = try env(), model = env.model
        let id = try await finishedRow(env)

        let always = Task { await model.setScanPreference(.realPaper) }
        await untilSwitching(model)
        await model.resolveConsent(id, keeping: .mrc)
        await always.value

        XCTAssertEqual(try row(model, id).shipped?.variant, .mrc)
        XCTAssertTrue(model.pendingConsents.isEmpty)
    }

    func testAVersionChosenWhileASavedAnswerSwitchesTheRowIsTheOneInUse() async throws {
        for (key, variant) in [(VersionCardKey.originalReference, EngineVariant.original), (.runnerUp, .plain)] {
            let env = try env(), model = env.model
            let id = try await finishedRow(env)
            let job = try job(model, id)

            let always = Task { await model.setScanPreference(.realPaper) }
            await untilSwitching(model)
            await model.useCard(key, for: job)
            await always.value

            XCTAssertEqual(try row(model, id).shipped?.variant, variant)
        }
    }

    func testASavedAnswerGivenAsAFreshPairLandsSettlesThatPair() async throws {
        let env = try env(), model = env.model
        model.preset = .balanced
        let id = try await finishedRow(env)
        model.preset = .smallestSize
        model.compress()
        await untilSwitching(model)
        await model.setScanPreference(.realPaper)
        try await waitUntil(timeout: 15) { !model.isRunning && model.switchesInFlight.isEmpty }

        let shipped = try XCTUnwrap(row(model, id).shipped)
        XCTAssertEqual(shipped.variant, .plain)
        XCTAssertEqual(shipped.preset, .smallestSize)
        XCTAssertTrue(model.pendingConsents.isEmpty)
    }

    func testAnAnswerThatCannotBeCarriedOutLeavesTheQuestion() async throws {
        let env = try env(), model = env.model
        let id = try await finishedRow(env)
        let folder = try XCTUnwrap(row(model, id).shipped?.url).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        await model.resolveConsent(id, keeping: .plain)
        XCTAssertNotNil(model.recompressErrors[id])
        XCTAssertEqual(model.waitingScans, [id])
        await model.setScanPreference(.realPaper)
        XCTAssertEqual(model.waitingScans, [id])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        await model.setScanPreference(.realPaper)
        XCTAssertEqual(try row(model, id).shipped?.variant, .plain)
        XCTAssertTrue(model.pendingConsents.isEmpty)
    }

    // MARK: which questions wait

    func testAScanWithAVersionGoneFromDiskIsNeitherCountedNorSettledUntilItIsBack() async throws {
        let env = try env(), model = env.model
        let id = try await finishedRow(env)
        let parked = try XCTUnwrap(row(model, id).runnerUp?.url)
        let shipped = try XCTUnwrap(row(model, id).shipped?.url)

        for url in [parked, shipped] {
            let away = url.appendingPathExtension("away")
            try FileManager.default.moveItem(at: url, to: away)
            model.lookForReturnedFiles()
            XCTAssertEqual(model.waitingScans, [])

            await model.setScanPreference(.realPaper)
            XCTAssertEqual(model.pendingConsents, [id])
            XCTAssertNil(model.recompressErrors[id])
            XCTAssertEqual(try row(model, id).shipped?.variant, .mrc)

            try FileManager.default.moveItem(at: away, to: url)
            model.lookForReturnedFiles()
            XCTAssertEqual(model.waitingScans, [id])
        }
    }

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

    func testUnderAlwaysRealPaperASharpFilesSavingSaysNothingOfTheNextQuality() async throws {
        let env = try HeavyEnv(before: 50_000_000, contentType: .scanColour, defaults: try defaults())
        let model = env.model
        model.preset = .balanced
        await model.setScanPreference(.realPaper)
        let id = try await finishedRow(env)
        await model.useVersion(.runnerUp, for: try job(model, id))
        XCTAssertEqual(try row(model, id).shipped?.variant, .mrc, "precondition")
        try await env.waitForEveryEstimate()

        let job = try job(model, id)
        XCTAssertEqual(model.prediction(for: job, at: .smallestSize),
                       model.analysis(for: job)?.estimates[.smallestSize]?.predictedBytes)
    }

    // MARK: names

    func testSharpTextAndRealPaperAreOnlyTheTwoWaysOfOneScan() async throws {
        let env = try env()
        env.model.preset = .balanced
        let id = try await finishedRow(env)

        let facts = try facts(env.model, id)

        XCTAssertEqual(facts[.shipped]?.name, "Sharp text")
        XCTAssertEqual(facts[.shipped]?.quality, CompressPreset.balanced.title)
        XCTAssertEqual(facts[.runnerUp]?.name, "Real paper")
        XCTAssertEqual(facts[.originalReference]?.name, "Original")
        XCTAssertNil(facts[.originalReference]?.quality)
    }

    func testAFileWithNoRebuildIsNamedByItsQuality() async throws {
        let env = try env()
        env.stub.script = { _, _ in
            .init(outcome: .compressed(before: 9_000, after: 3_000), shippedBytes: 3_000, runnerUpBytes: nil)
        }
        env.model.preset = .balanced
        let id = try await finishedRow(env)

        let shipped = try facts(env.model, id)[.shipped]

        XCTAssertEqual(shipped?.name, CompressPreset.balanced.title)
        XCTAssertNil(shipped?.quality, "the name says it already")
    }

    // MARK: what each version would take

    func testALostSecondVersionIsMadeAgainOnlyWhileItsOriginalIsAsItWas() async throws {
        let env = try env()
        let model = env.model
        let id = try await finishedRow(env)
        XCTAssertEqual(try facts(model, id)[.runnerUp]?.state, .held)

        try FileManager.default.removeItem(at: try XCTUnwrap(row(model, id).runnerUp?.url))
        XCTAssertEqual(try facts(model, id)[.runnerUp]?.state, .remake)

        try Data("another document".utf8).write(to: env.input)
        let replaced = try facts(model, id)
        XCTAssertEqual(replaced[.runnerUp]?.state, .originalChanged)
        XCTAssertEqual(replaced[.shipped]?.state, .held)
        XCTAssertEqual(replaced[.shipped]?.isFromAnotherOriginal, true)
        XCTAssertEqual(replaced[.originalReference]?.isFromAnotherOriginal, true)

        try FileManager.default.removeItem(at: env.input)
        let gone = try facts(model, id)
        XCTAssertEqual(gone[.runnerUp]?.state, .originalGone)
        XCTAssertEqual(gone[.originalReference]?.state, .originalGone)
    }

    func testALostSharpTextVersionIsNotMadeAgainOnceTheRebuildIsTurnedOff() async throws {
        let env = try env()
        let model = env.model
        let id = try await finishedRow(env)
        await model.useVersion(.runnerUp, for: try job(model, id))
        try FileManager.default.removeItem(at: try XCTUnwrap(row(model, id).runnerUp?.url))
        XCTAssertEqual(try facts(model, id)[.runnerUp]?.state, .remake)

        model.setOverride(RowOverride(rebuildScan: false), for: id)

        XCTAssertEqual(try facts(model, id)[.runnerUp]?.state, .lost(remakeAt: nil))
    }

    func testAVersionOfAnotherDocumentIsStillToldAsOneOnceTheOriginalHasGone() async throws {
        let env = try env()
        let model = env.model
        model.preset = .balanced
        let id = try await finishedRow(env)
        model.preset = .smallestSize
        try await finish(model)
        try Data(contentsOf: try Fixtures.bornDigitalPDF(pages: 2)).write(to: env.input)
        model.preset = .maximumQuality
        try await finish(model)
        try FileManager.default.removeItem(at: env.input)

        let facts = try facts(model, id)

        XCTAssertEqual(facts[.previous]?.isFromAnotherOriginal, true)
        XCTAssertEqual(facts[.shipped]?.isFromAnotherOriginal, false)
    }

    func testALostPreviousVersionNamesTheQualityThatWouldMakeItAgain() async throws {
        let env = try env()
        let model = env.model
        model.preset = .balanced
        let id = try await finishedRow(env)
        model.preset = .smallestSize
        try await finish(model)

        try FileManager.default.removeItem(at: try XCTUnwrap(row(model, id).previous?.url))

        XCTAssertEqual(try facts(model, id)[.previous]?.state, .lost(remakeAt: .balanced))
    }

    func testALostPreviousSharpTextIsNotPromisedOnceTheRebuildIsTurnedOff() async throws {
        let env = try env(), model = env.model
        model.preset = .balanced
        let id = try await finishedRow(env)
        model.preset = .smallestSize
        try await finish(model)
        try FileManager.default.removeItem(at: try XCTUnwrap(row(model, id).previous?.url))

        model.setOverride(RowOverride(rebuildScan: false), for: id)

        XCTAssertEqual(try facts(model, id)[.previous]?.state, .lost(remakeAt: nil))
        await model.useVersion(.previous, for: try job(model, id))
        XCTAssertEqual(model.recompressErrors[id], "That version is no longer available.")
    }

    // MARK: the finished file

    func testAMovedFinishedFileIsFoundWithoutFailingTheRow() async throws {
        let env = try env()
        let model = env.model
        let id = try await finishedRow(env)
        let saved = try XCTUnwrap(row(model, id).shipped?.url)
        let elsewhere = saved.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: saved, to: elsewhere)

        XCTAssertFalse(model.isFinishedFileThere(id))
        XCTAssertEqual(try facts(model, id)[.shipped]?.state, .lost(remakeAt: nil))
        let switched = await model.useCardIfStillSaved(.runnerUp, for: try job(model, id))

        XCTAssertFalse(switched)
        guard case .done = try job(model, id).state else { return XCTFail("the row must not fail") }
        XCTAssertNil(model.recompressErrors[id])

        try FileManager.default.moveItem(at: elsewhere, to: saved)
        let again = await model.useCardIfStillSaved(.runnerUp, for: try job(model, id))

        XCTAssertTrue(again)
        XCTAssertEqual(try row(model, id).shipped?.variant, .plain)
    }
}
