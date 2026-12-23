// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

@MainActor
final class AppMenuTests: XCTestCase {

    private func makeModel(gate: Gate? = nil) -> (QueueViewModel, StubCompressEngine) {
        let engine = StubCompressEngine(outcome: .compressedHeavy(before: 9000, after: 100, runnerUpBytes: 0),
                                        shippedBytes: 100, runnerUpBytes: 0)
        engine.gate = gate
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("menu-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let suite = "menu-\(UUID())"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let model = QueueViewModel(engine: engine, store: RunnerUpStore(rootOverride: folder),
                                   history: HistoryStore(directory: folder),
                                   defaults: UserDefaults(suiteName: suite)!)
        model.outputFolder = folder
        return (model, engine)
    }

    private func menu(_ model: QueueViewModel, sheetOpen: Bool = false) -> FileMenu {
        FileMenu(model: model, sheetOpen: sheetOpen)
    }

    private func addFile(to model: QueueViewModel) throws {
        let url = try Fixtures.bornDigitalPDF(pages: 1)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        model.add([url])
    }

    func testAnEmptyListCanOnlyBeAddedTo() {
        let (model, _) = makeModel()

        let file = menu(model)

        XCTAssertTrue(file.canAdd)
        XCTAssertTrue(file.canShowRecentBatches)
        XCTAssertFalse(file.canStart)
        XCTAssertFalse(file.canCancel)
        XCTAssertFalse(file.canClear)
    }

    func testASheetBlocksEverythingThatWouldChangeTheQueueUnderIt() throws {
        let (model, _) = makeModel()
        try addFile(to: model)
        XCTAssertTrue(menu(model).canStart)

        let file = menu(model, sheetOpen: true)

        XCTAssertFalse(file.canAdd)
        XCTAssertFalse(file.canStart)
        XCTAssertFalse(file.canClear)
        XCTAssertFalse(file.canShowRecentBatches)
        XCTAssertFalse(file.canShowAbout)
        XCTAssertTrue(menu(model).canShowAbout)
    }

    func testChangeQualityIsOnlyOfferedOnAFinishedListWithNoSheetOverIt() async throws {
        let (model, _) = makeModel()
        try addFile(to: model)
        let appMenu = AppMenu(openedFiles: OpenedFiles())
        appMenu.connect(model, UpdateChecker())
        var opened = 0
        func follow(sheetOpen: Bool) {
            appMenu.follow(sheetOpen: sheetOpen, closeSheet: {}, showRecentBatches: {},
                           changeQuality: { opened += 1 })
        }
        follow(sheetOpen: false)
        appMenu.changeQuality()
        XCTAssertEqual(opened, 0, "nothing is compressed yet")

        model.compress()
        try await waitUntil(timeout: 5) { !model.isRunning && appMenu.file.canChangeQuality }

        follow(sheetOpen: true)
        appMenu.changeQuality()
        XCTAssertEqual(opened, 0)

        follow(sheetOpen: false)
        appMenu.changeQuality()
        XCTAssertEqual(opened, 1)
    }

    func testASheetKeepsCancelFromStoppingTheRunBehindIt() async throws {
        let gate = Gate()
        let (model, _) = makeModel(gate: gate)
        try addFile(to: model)
        model.compress()
        XCTAssertTrue(menu(model).canCancel)

        XCTAssertFalse(menu(model, sheetOpen: true).canCancel)

        model.cancel()
        await gate.open()
        try await waitUntil(timeout: 5) { !model.isRunning }
    }

    private final class ClosableWindow: NSWindow {
        var closes = 0
        var alert: NSWindow?
        override var attachedSheet: NSWindow? { alert }
        override func performClose(_ sender: Any?) { closes += 1 }
    }

    func testAnAlertHoldsTheMenusAndCloseUntilItIsAnswered() throws {
        let (model, _) = makeModel()
        try addFile(to: model)
        let appMenu = AppMenu(openedFiles: OpenedFiles())
        appMenu.connect(model, UpdateChecker())
        var opened = 0, abouts = 0, sheetCloses = 0
        func follow(sheetOpen: Bool) {
            appMenu.follow(sheetOpen: sheetOpen, closeSheet: { sheetCloses += 1 },
                           showRecentBatches: { opened += 1 }, changeQuality: {})
        }
        follow(sheetOpen: false)
        let window = ClosableWindow()
        window.alert = NSWindow()
        defer { window.alert = nil }

        appMenu.showRecentBatches()
        appMenu.showAbout { abouts += 1 }
        appMenu.clearList()
        appMenu.close(window: window)
        follow(sheetOpen: true)
        appMenu.close(window: window)

        XCTAssertEqual(opened, 0)
        XCTAssertEqual(abouts, 0)
        XCTAssertEqual(model.jobs.count, 1)
        XCTAssertEqual(window.closes, 0)
        XCTAssertEqual(sheetCloses, 0, "the sheet under the alert stays")

        window.alert = nil
        appMenu.close(window: window)
        XCTAssertEqual(sheetCloses, 1)
    }

    /// A banner already on screen has no change of its own to speak of.
    func testCheckingForAnUpdateThatIsThereAsksTheBannerToSpeak() async {
        let release = #"{"tag_name":"v999.0","html_url":"https://github.com/rossetv/toolbox/releases/tag/v999.0"}"#
        let checker = UpdateChecker(fetchLatest: { Data(release.utf8) })
        let asked = expectation(forNotification: UpdateBannerView.askedFor, object: nil)

        await ToolboxCommands.checkForUpdates(checker).value

        await fulfillment(of: [asked], timeout: 1)
    }

    func testCloseTakesTheSheetFirstAndTheWindowNext() {
        let menu = AppMenu(openedFiles: OpenedFiles())
        let window = ClosableWindow()
        var sheetCloses = 0
        menu.follow(sheetOpen: true, closeSheet: { sheetCloses += 1 }, showRecentBatches: {},
                    changeQuality: {})

        menu.close(window: window)
        XCTAssertEqual(sheetCloses, 1)
        XCTAssertEqual(window.closes, 0, "closing the window quits the app and loses the list")

        menu.follow(sheetOpen: false, closeSheet: { sheetCloses += 1 }, showRecentBatches: {},
                    changeQuality: {})
        menu.close(window: window)
        XCTAssertEqual(sheetCloses, 1)
        XCTAssertEqual(window.closes, 1)
    }

    /// The quit question against a real run: it counts the files, and the quit waits for the run
    /// to be over.
    func testStopAndQuitQuitsOnlyOnceTheRunIsOver() async throws {
        let gate = Gate()
        let (model, _) = makeModel(gate: gate)
        try addFile(to: model)
        model.compress()
        XCTAssertTrue(menu(model).canCancel)

        let guardian = QuitGuard()
        guardian.watch(model)
        var asked = ""
        var runningAtQuit: Bool?
        guardian.comeForward = {}
        guardian.confirmStop = { asked = $0; return true }
        guardian.finishQuit = { _ in runningAtQuit = model.isRunning }

        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)
        XCTAssertEqual(asked, "Stop working on 1 file?")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(runningAtQuit, "the run is still held, so the quit must not have happened")
        await gate.open()
        try await waitUntil(timeout: 5) { runningAtQuit != nil }
        XCTAssertEqual(runningAtQuit, false)
    }

    func testASecondCopyOfAnotherVersionNamesTheRunningOne() {
        let notice = ToolboxApp.alreadyRunningNotice(running: "1.0", opening: "1.1")

        XCTAssertEqual(notice?.title, "Toolbox 1.0 is already running")
        XCTAssertNil(ToolboxApp.alreadyRunningNotice(running: "1.0", opening: "1.0"))
        XCTAssertNil(ToolboxApp.alreadyRunningNotice(running: nil, opening: "1.1"))
    }
}
