// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import XCTest
@testable import Toolbox

/// Each test goes through the wiring the window makes, and fails when the line it needs is gone.
@MainActor
final class AppWiringTests: XCTestCase {

    private var model: QueueViewModel!
    private var updater: SelfUpdater!
    private var checker: UpdateChecker!
    private var gate: Gate!
    private let quitGuard = QuitGuard()
    private let openedFiles = OpenedFiles(isModal: { false })
    private lazy var menu = AppMenu(openedFiles: openedFiles)
    private var wiring: Set<AnyCancellable> = []

    /// Answers nothing, so a download stays a download.
    private final class SilentProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {}
        override func stopLoading() {}
    }

    override func setUp() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wiring-\(UUID())")
        let bundle = folder.appendingPathComponent("Applications/Toolbox.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let suite = "wiring-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            try? FileManager.default.removeItem(at: folder)
            UserDefaults().removePersistentDomain(forName: suite)
        }

        gate = Gate()
        let engine = StubCompressEngine(outcome: .compressedHeavy(before: 9000, after: 100, runnerUpBytes: 0),
                                        shippedBytes: 100, runnerUpBytes: 0)
        engine.gate = gate
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [SilentProtocol.self]
        updater = SelfUpdater(isBusy: { [unowned self] in model.isBusyForUpdate },
                              sessionConfiguration: session, bundleURL: bundle,
                              allowedApplicationsRoots: [bundle.deletingLastPathComponent()],
                              relaunch: { _, _ in }, defaults: defaults)
        // A folder of its own: the store empties it.
        let store = RunnerUpStore(rootOverride: folder.appendingPathComponent("cache"))
        model = QueueViewModel(engine: engine, store: store,
                               history: HistoryStore(directory: folder), defaults: defaults,
                               isUpdating: { [unowned self] in updater.phase.isActiveUpdate })
        model.outputFolder = folder
        checker = UpdateChecker(fetchLatest: {
            Data(#"{"tag_name": "v2.0", "html_url": "https://github.com/x/y"}"#.utf8)
        })
        wiring = AppWiring.connect(model: model, updater: updater, updateChecker: checker,
                                   quitGuard: quitGuard, openedFiles: openedFiles, menu: menu)
    }

    override func tearDown() async throws {
        wiring = []
        updater.cancel()
        model.cancel()
        await gate.open()
        try await waitUntil(timeout: 5) { [model] in model?.isRunning == false }
    }

    private let release = UpdateChecker.Release(
        version: "2.0", pageURL: URL(string: "https://github.com/x/y")!,
        dmgURL: URL(string: "https://github.com/x/y/Toolbox.dmg")!)

    private func openFile() throws {
        let url = try Fixtures.bornDigitalPDF(pages: 1)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        openedFiles.open([url])
    }

    func testAnOpenedFileJoinsTheList() throws {
        try openFile()

        XCTAssertEqual(model.jobs.count, 1)
    }

    func testTheMenusFollowTheWindow() {
        XCTAssertTrue(menu.file.canAdd)
        XCTAssertTrue(menu.updateChecker === checker)
    }

    func testStartIsBlockedExactlyWhileAnUpdateDownloads() async throws {
        try openFile()
        try await waitUntil(timeout: 2) { self.menu.file.canStart }
        var announced = 0
        let watch = model.objectWillChange.sink { announced += 1 }
        defer { watch.cancel() }

        let download = Task { await updater.update(release: release) }
        try await waitUntil(timeout: 2) { !self.menu.file.canStart }
        XCTAssertTrue(model.isUpdatingNow)
        XCTAssertGreaterThan(announced, 0, "the footer redraws only when the queue says it changed")

        updater.cancel()
        await download.value
        try await waitUntil(timeout: 2) { self.menu.file.canStart }
    }

    func testAQuitCountsTheFilesOfTheRunAndStopsThem() async throws {
        try openFile()
        model.compress()
        var asked = ""
        quitGuard.comeForward = {}
        quitGuard.confirmStop = { asked = $0; return true }
        var quit = false
        quitGuard.finishQuit = { quit = $0 }

        XCTAssertEqual(quitGuard.shouldTerminate(), .terminateLater)
        XCTAssertEqual(asked, "Stop working on 1 file?")
        XCTAssertTrue(updater.quitIsWaiting(), "the updater must not reopen an app that is quitting")
        await gate.open()
        try await waitUntil(timeout: 5) { quit }
    }

    func testAnUpdateRefusedForARunIsOfferedAgainOnceTheRunIsOver() async throws {
        try openFile()
        model.compress()
        await updater.update(release: release)
        XCTAssertEqual(updater.phase, .blockedByRun)

        await gate.open()

        try await waitUntil(timeout: 5) { self.updater.phase == .idle }
    }

    func testANewerReleaseClearsWhatWasSaidOfTheLastOne() async throws {
        try openFile()
        model.compress()
        await updater.update(release: release)
        XCTAssertEqual(updater.phase, .blockedByRun)

        await checker.check(currentVersion: "1.0")

        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(updater.phase, .idle)
    }

    func testADismissedVersionHidesOnlyItsOffer() {
        func shows(_ phase: SelfUpdater.Phase) -> Bool {
            RootView.showsBanner(latest: "2.0", phase: phase, dismissed: "2.0", hiddenForNow: nil)
        }

        XCTAssertFalse(shows(.idle))
        XCTAssertTrue(shows(.installing))
        XCTAssertTrue(shows(.restoreFailed(message: "", savedCopy: URL(fileURLWithPath: "/nowhere"))),
                      "it says where the person's app went")
    }
}
