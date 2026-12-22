// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

@MainActor
final class QuitGuardTests: XCTestCase {

    private func quitGuard(files: @escaping () -> Int, answer: Bool) -> (QuitGuard, asked: () -> [String]) {
        let guardian = QuitGuard()
        var asked: [String] = []
        guardian.filesInProgress = files
        guardian.comeForward = {}
        guardian.confirmStop = { asked.append($0); return answer }
        return (guardian, { asked })
    }

    func testAnIdleQuitAsksNothing() {
        let (guardian, asked) = quitGuard(files: { 0 }, answer: false)

        XCTAssertEqual(guardian.shouldTerminate(), .terminateNow)
        XCTAssertEqual(asked(), [])
    }

    func testKeepWorkingCancelsTheQuitAndLeavesTheWorkRunning() {
        let (guardian, asked) = quitGuard(files: { 2 }, answer: false)
        var stopped = false
        guardian.stopWork = { stopped = true }

        XCTAssertEqual(guardian.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(asked(), ["Stop working on 2 files?"])
        XCTAssertFalse(stopped)
        XCTAssertEqual(guardian.shouldTerminate(), .terminateCancel, "a later quit asks again")
        XCTAssertEqual(asked().count, 2)
    }

    func testTheAppComesForwardBeforeItAsks() {
        let guardian = QuitGuard()
        var steps: [String] = []
        guardian.filesInProgress = { 1 }
        guardian.comeForward = { steps.append("forward") }
        guardian.confirmStop = { _ in steps.append("ask"); return false }

        _ = guardian.shouldTerminate()

        XCTAssertEqual(steps, ["forward", "ask"])
    }

    private final class Presses: NSObject {
        var titles: [String] = []
        @objc func pressed(_ sender: NSButton) { titles.append(sender.title) }
    }

    /// The real alert, never shown: its buttons report here instead of ending it.
    func testReturnEscapeAndCommandPeriodAllKeepWorking() throws {
        let alert = QuitGuard.alert("Stop?")
        let presses = Presses()
        for button in alert.buttons {
            button.target = presses
            button.action = #selector(Presses.pressed)
        }
        func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> Bool {
            alert.window.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: 0, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)))
        }

        XCTAssertEqual(alert.buttons.map(\.title), ["Keep Working", "Stop and Quit"])
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\r", ""])
        XCTAssertTrue(try press("\u{1b}"))
        XCTAssertTrue(try press(".", .command))
        XCTAssertEqual(presses.titles, ["Keep Working", "Keep Working"])
    }

    func testAnOpenSheetLeavesEscapeToTheQuestionInFrontOfIt() {
        XCTAssertTrue(EscapeResponders.takes(keyCode: 53, under: nil))
        XCTAssertFalse(EscapeResponders.takes(keyCode: 53, under: NSWindow()))
    }

    func testStopAndQuitWaitsForTheWorkToEndBeforeQuitting() async throws {
        var files = 1
        var quit = false
        var stopped = false
        let (guardian, _) = quitGuard(files: { files }, answer: true)
        guardian.stopWork = { stopped = true }
        guardian.finishQuit = { quit = $0 }

        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)
        XCTAssertTrue(stopped)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(quit, "quitting now would lose the finished files from history")

        files = 0
        try await waitUntil(timeout: 2) { quit }
    }

    func testAWorkThatNeverEndsStillQuits() async throws {
        var quit = false
        let (guardian, _) = quitGuard(files: { 1 }, answer: true)
        guardian.finishQuit = { quit = $0 }
        guardian.limit = 0.1

        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)
        try await waitUntil(timeout: 2) { quit }
    }

    func testAQuitDuringTheSwapAsksNothingAndWaitsForItToEnd() async throws {
        var isSwapping = true
        var reply: Bool?
        // A version being rebuilt as well: it must not hold the quit once the swap is over.
        let (guardian, asked) = quitGuard(files: { 1 }, answer: false)
        guardian.isSwapping = { isSwapping }
        guardian.finishQuit = { reply = $0 }
        guardian.limit = 0   // the limit for queued work must not cut a swap short

        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)
        XCTAssertEqual(asked(), [])
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(reply, "quitting mid-swap can leave no app in place")

        isSwapping = false
        try await waitUntil(timeout: 2) { reply != nil }
        XCTAssertEqual(reply, true)
    }

    func testAFailedRestoreKeepsTheAppOpenOnceThenLetsItQuit() async throws {
        var phase = SelfUpdater.Phase.installing
        var reply: Bool?
        let (guardian, _) = quitGuard(files: { 0 }, answer: false)
        guardian.isSwapping = { phase == .installing }
        guardian.updatePhase = { phase }
        guardian.finishQuit = { reply = $0 }

        XCTAssertEqual(guardian.shouldTerminate(), .terminateLater)
        phase = .restoreFailed(message: "", savedCopy: URL(fileURLWithPath: "/nowhere"))
        try await waitUntil(timeout: 2) { reply != nil }
        XCTAssertEqual(reply, false)
        XCTAssertEqual(guardian.shouldTerminate(), .terminateNow)
    }

    private final class WindowDelegate: NSObject, NSWindowDelegate {
        var resized: () -> Void = {}
        func windowDidResize(_ notification: Notification) { resized() }
    }

    func testABusyCloseIsRefusedAndAnIdleOnePasses() {
        var busy = true
        let guardian = CloseGuard(original: nil) { !busy }
        let window = NSWindow()

        XCTAssertFalse(guardian.windowShouldClose(window))
        busy = false
        XCTAssertTrue(guardian.windowShouldClose(window))
    }

    func testOtherDelegateCallsStillArriveAfterTheirOwnerLetsGo() {
        var resized = false
        var original: WindowDelegate? = WindowDelegate()
        original?.resized = { resized = true }
        let guardian: NSWindowDelegate = CloseGuard(original: original) { true }
        original = nil

        guardian.windowDidResize?(Notification(name: NSWindow.didResizeNotification))

        XCTAssertTrue(resized)
    }
}
