import XCTest
@testable import Toolbox

/// What the rows, the footer and the list say while finished files are given another quality, and
/// after it.
@MainActor
final class QualityRowTests: XCTestCase {

    /// `count` files finished at Balanced, 4,000 bytes each. Smallest then makes 1,000 bytes, except
    /// of the files named in `useless`, which it cannot make smaller.
    private func finished(_ count: Int, useless: Set<Int> = []) async throws -> HeavyEnv {
        let env = try HeavyEnv(lanes: 1)
        let model = env.model
        let files = try (0..<count).map { _ in try Fixtures.bornDigitalPDF(pages: 1, lines: 2) }
        env.stub.script = { _, preset in
            let bytes = preset == .smallestSize ? 1_000 : 4_000
            return .init(outcome: .compressed(before: 9_000, after: bytes), shippedBytes: bytes,
                         runnerUpBytes: nil)
        }
        model.preset = .balanced
        for file in files { try await env.addRow(file) }
        model.compress()
        try await waitUntil(timeout: 15) { !model.isRunning }
        env.stub.script = { [stub = env.stub] _, _ in
            guard let input = stub.inputs.last, !useless.contains(files.firstIndex(of: input) ?? -1) else {
                return .init(outcome: RowOutcome(originalBytes: 9_000, finalBytes: 9_000,
                                                 compress: .noGain(bytes: 9_000)),
                             shippedBytes: nil, runnerUpBytes: nil)
            }
            return .init(outcome: .compressed(before: 9_000, after: 1_000), shippedBytes: 1_000,
                         runnerUpBytes: nil)
        }
        return env
    }

    private func change(_ env: HeavyEnv, _ indices: [Int]) async throws {
        await env.model.changeQuality(to: .smallestSize, ids: Set(indices.map { env.model.jobs[$0].id }))
        try await waitUntil(timeout: 15) { !env.model.isRunning }
    }

    private func row(_ index: Int, _ env: HeavyEnv,
                     state: QueueScreenState = .finished) -> QueueRowsView.RowDescriptor {
        QueueRowsView.describe(job: env.model.jobs[index], model: env.model, state: state)
    }

    private func size(_ bytes: Int) -> String { QueueByteFormat.string(bytes) }

    func testEachFileSaysWhatTheChangeDidToIt() async throws {
        let env = try await finished(3, useless: [1])

        try await change(env, [0, 1])

        XCTAssertEqual(row(0, env).meta, "Now Smallest, was Balanced")
        XCTAssertEqual(row(0, env).trailing,
                       .sizeColumn(current: size(4_000), target: size(1_000), kind: .finished))
        XCTAssertEqual(row(1, env).meta, "Smallest couldn't make it any smaller, so it's still Balanced")
        XCTAssertEqual(row(1, env).trailing, .status(text: size(4_000), kind: .unchanged))
        XCTAssertEqual(row(2, env).meta, "Stayed Balanced")
        XCTAssertEqual(row(2, env).trailing, .status(text: size(4_000), kind: .unchanged))
        XCTAssertEqual(env.model.settled.details.map(\.text),
                       ["1 file changed to Smallest, 3 KB smaller than before. 2 stayed as they were."])
    }

    func testAChangeAtWorkListsItsOwnFilesAndSaysWhereEachStands() async throws {
        let env = try await finished(3)
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate
        let ids = model.jobs.map(\.id)

        await model.changeQuality(to: .smallestSize, ids: [ids[0], ids[1]])
        try await waitUntil(timeout: 15) { env.stub.callCount == 4 }

        XCTAssertEqual(row(0, env, state: .working).meta, "Making it again in Smallest…")
        XCTAssertEqual(row(1, env, state: .working).meta, "Waiting. Still Balanced")
        XCTAssertEqual(row(1, env, state: .working).trailing, .status(text: size(4_000), kind: .queued))
        XCTAssertEqual(QueueFooterView.changeHeadline(model: model), "0 of 2 files done")
        let listed = QueueListItem.list(jobs: model.jobs, groups: nil, order: ids,
                                        changing: model.qualityRun.map { Set($0.before.keys) })
        XCTAssertEqual(listed.map(\.id), [.row(ids[0]), .row(ids[1]), .rest])
        guard case .rest(let folded) = listed.last else { return XCTFail("no line for the other files") }
        XCTAssertEqual(QueueListItem.restLine(folded), "1 other file stays as it is")

        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }
        XCTAssertEqual(QueueFooterView.changeHeadline(model: model), "2 of 2 files done")
    }

    func testAStoppedChangeSaysWhatItDidNotReachAndOffersToFinish() async throws {
        let env = try await finished(3)
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate

        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)))
        try await waitUntil(timeout: 15) { env.stub.callCount == 4 }
        model.cancel()
        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        XCTAssertEqual((0...2).map { row($0, env).meta }, Array(repeating: "Not reached, still Balanced", count: 3))
        XCTAssertEqual(model.settled.headline, "Stopped after 0 of 3 files")
        XCTAssertEqual(model.settled.nextStep, .start(title: "Change the Other 3"))
    }

    func testCancelIsAtTheBottomOnlyWhileNothingElseHoldsIt() async throws {
        let env = try await finished(2)
        let model = env.model
        let gate = Gate()
        env.stub.gate = gate
        await model.changeQuality(to: .smallestSize, ids: Set(model.jobs.map(\.id)))
        XCTAssertTrue(model.isChangingQuality)
        XCTAssertFalse(QueueFooterView.offersCancel(model: model, state: .working), "it is at the top")
        await gate.open()
        try await waitUntil(timeout: 15) { !model.isRunning }

        // Putting kept versions back is no run, so the window is the finished one.
        let back = Task { await model.changeQuality(to: .balanced, ids: Set(model.jobs.map(\.id))) }
        while !model.isPuttingKeptVersionsBack { await Task.yield() }
        XCTAssertTrue(QueueFooterView.offersCancel(model: model, state: .finished))
        model.cancel()
        await back.value

        XCTAssertFalse(QueueFooterView.offersCancel(model: model, state: .finished))
        XCTAssertEqual(row(1, env).meta, "Not reached, still Smallest")
    }

    func testAFailedChangeSaysWhyAndTriesThatFileAgain() async throws {
        let env = try await finished(2)
        let model = env.model
        env.stub.errorToThrow = CompressError.validationFailed
        env.stub.throwOnCall = 3

        try await change(env, [0, 1])

        let failed = row(0, env)
        XCTAssertEqual(failed.meta, model.recompressErrors[model.jobs[0].id])
        XCTAssertNil(failed.metaAccent, "the reason is not said twice")
        XCTAssertEqual(failed.emphasis, .problemDanger)
        XCTAssertEqual(failed.trailing, .status(text: size(4_000), kind: .problem))
        XCTAssertEqual(failed.actions.button?.title, "Try Again")

        failed.actions.button?.action()
        try await waitUntil(timeout: 15) { !model.isRunning && model.qualityStanding(of: model.jobs[0].id) == .changed }

        XCTAssertEqual(row(0, env).meta, "Now Smallest, was Balanced")
        XCTAssertNil(row(0, env).actions.button)
    }

    func testAnUnansweredScanSaysSoAmongTheFinishedFilesAndOffersToCompare() async throws {
        let env = try HeavyEnv()
        let job = try await env.runToDone()
        let model = env.model
        try await waitUntil(timeout: 5) { model.isScanUnanswered(job.id) }
        model.postponeScan(job.id)
        var compared: ToolJob.ID?

        let row = QueueRowsView.describe(job: model.jobs[0], model: model, state: .finished) { compared = $0 }

        XCTAssertEqual(row.meta, "Two good results. Keep one of them")
        XCTAssertEqual(row.trailing.actions.button?.title, "Compare…")
        row.trailing.actions.button?.action()
        XCTAssertEqual(compared, job.id)
        XCTAssertEqual(model.settled.groups.map(\.kind), [.finished])
    }
}
