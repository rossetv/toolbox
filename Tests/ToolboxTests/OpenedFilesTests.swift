// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// Fails the test, rather than crashing the run, when there is nothing to take.
private func takeFirst<T>(_ list: inout [T]) throws -> T {
    try XCTUnwrap(list.isEmpty ? nil : list.removeFirst())
}

@MainActor
final class OpenedFilesTests: XCTestCase {

    private let file = URL(fileURLWithPath: "/tmp/a.pdf")
    private var modal = false
    private var deferred: [@MainActor () -> Void] = []
    private var added: [[URL]] = []

    private func makeFiles() -> OpenedFiles {
        OpenedFiles(isModal: { self.modal }, later: { self.deferred.append($0) })
    }

    func testFilesOpenedAtLaunchJoinTheListOnceThereIsOne() {
        let files = makeFiles()
        files.open([file])
        XCTAssertEqual(added, [])

        files.connect { self.added.append($0) }
        XCTAssertEqual(added, [[file]])
    }

    func testFilesOpenedWhileRunningJoinAtOnce() {
        let files = makeFiles()
        files.connect { self.added.append($0) }

        files.open([file])

        XCTAssertEqual(added, [[file]])
    }

    /// Left to SwiftUI, this event closes the only window, and with it the app.
    func testAnOpenEventInTheRunningAppKeepsTheWindowAndDeliversTheFiles() throws {
        OpenedFiles.shared.connect { self.added.append($0) }
        addTeardownBlock { @MainActor in OpenedFiles.shared.connect { _ in } }
        let shown = NSApp.windows.filter(\.isVisible)
        let other = URL(fileURLWithPath: "/tmp/b.pdf")
        let files = NSAppleEventDescriptor.list()
        files.insert(NSAppleEventDescriptor(fileURL: file), at: 0)
        files.insert(NSAppleEventDescriptor(fileURL: other), at: 0)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenDocuments),
            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(files, forKeyword: keyDirectObject)
        var reply = AppleEvent()

        let status = NSAppleEventManager.shared().dispatchRawAppleEvent(
            try XCTUnwrap(event.aeDesc), withRawReply: &reply,
            handlerRefCon: UnsafeMutableRawPointer(bitPattern: 1)!)

        XCTAssertEqual(OSStatus(status), noErr)
        XCTAssertEqual(added.map { $0.map(\.path) }, [[file.path, other.path]])
        XCTAssertEqual(NSApp.windows.filter(\.isVisible), shown)
    }

    func testFilesOpenedUnderASheetWaitForItToClose() throws {
        let files = makeFiles()
        files.connect { self.added.append($0) }
        files.sheetOpen = true
        files.open([file])
        XCTAssertEqual(added, [])

        files.sheetOpen = false
        try takeFirst(&deferred)()
        XCTAssertEqual(added, [[file]])
    }

    func testFilesOpenedUnderAFilePanelWaitForItToClose() throws {
        let files = makeFiles()
        files.connect { self.added.append($0) }
        modal = true
        files.open([file])
        XCTAssertEqual(added, [])

        modal = false
        try takeFirst(&deferred)()
        XCTAssertEqual(added, [[file]])
    }
}

@MainActor
final class SecondCopyTests: XCTestCase {

    private let one = URL(fileURLWithPath: "/tmp/a.pdf")
    private let two = URL(fileURLWithPath: "/tmp/b.pdf")
    private var events: [String] = []
    private var told: [(title: String, detail: String)] = []
    private var answers: [@MainActor (Bool) -> Void] = []
    private var timeouts: [@MainActor () -> Void] = []
    private var inDock = true
    private var toldFromDock: [Bool] = []
    private var openedDuringNotice: [[URL]] = []
    private var noneRunning = false
    private var quitsUnderNotice = false
    private weak var copy: SecondCopy?

    private func secondCopy(takesFiles: Bool = true, running: String = "1.0", opening: String = "1.0") -> SecondCopy {
        let second = SecondCopy(
            running: .init(
                version: running, takesFiles: takesFiles,
                bringForward: { self.events.append("forward") },
                open: { files, answer in
                    self.events.append("open " + files.map(\.lastPathComponent).joined(separator: " "))
                    self.answers.append(answer)
                }),
            version: opening,
            leaveDock: { self.inDock = false },
            tell: {
                self.told.append(($0, $1))
                self.toldFromDock.append(self.inDock)
                if self.quitsUnderNotice { self.noneRunning = true }
                // The alert runs the event loop, so files can be opened while it shows.
                if !self.openedDuringNotice.isEmpty, let copy = self.copy {
                    self.open(self.openedDuringNotice.removeFirst(), in: copy)
                }
            },
            quit: { self.events.append("quit") },
            later: { _, block in self.timeouts.append(block) },
            noneRunning: { self.noneRunning },
            startOwn: { files, answer in
                self.events.append("start " + files.map(\.lastPathComponent).joined(separator: " "))
                self.answers.append(answer)
            })
        copy = second
        return second
    }

    private func open(_ urls: [URL], in copy: SecondCopy) {
        copy.application(NSApp, open: urls)
    }

    private func launch(_ copy: SecondCopy) {
        copy.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    }

    func testTheFilesItWasOpenedWithArePassedOnBeforeItQuits() throws {
        let second = secondCopy()
        open([one, two], in: second)
        launch(second)
        XCTAssertEqual(events, ["forward", "open a.pdf b.pdf"])

        try takeFirst(&answers)(true)

        XCTAssertEqual(events, ["forward", "open a.pdf b.pdf", "quit"])
        XCTAssertTrue(told.isEmpty)
    }

    func testWithNoFilesItBringsTheRunningCopyForwardAndQuits() {
        launch(secondCopy())

        XCTAssertEqual(events, ["forward", "quit"])
        XCTAssertTrue(told.isEmpty)
    }

    func testAFileOpenedWhileTheFirstAreOnTheirWayFollowsAndNoneGoesTwice() throws {
        let second = secondCopy()
        open([one], in: second)
        launch(second)
        open([one, two], in: second)

        try takeFirst(&answers)(true)
        XCTAssertEqual(events, ["forward", "open a.pdf", "open b.pdf"])
        try takeFirst(&answers)(true)

        XCTAssertEqual(events, ["forward", "open a.pdf", "open b.pdf", "quit"])
    }

    func testAFailedHandOverIsSaidBeforeItQuits() throws {
        let second = secondCopy()
        open([one], in: second)
        launch(second)

        try takeFirst(&answers)(false)

        XCTAssertEqual(told.map(\.title), ["Toolbox is already running"])
        XCTAssertEqual(told.map(\.detail), ["Your PDF was not passed to it. Add it in the Toolbox window."])
        XCTAssertEqual(events, ["forward", "open a.pdf", "forward", "quit"])
    }

    func testAHandOverThatIsNeverAnsweredIsGivenUpAndSaid() throws {
        let second = secondCopy()
        open([one, two], in: second)
        launch(second)

        try takeFirst(&timeouts)()

        XCTAssertEqual(told.map(\.detail), [
            "Your PDFs may not have been passed to it. Add any that are missing from the Toolbox window.",
        ])
        XCTAssertEqual(events.last, "quit")
        // An answer that comes after all changes nothing.
        try takeFirst(&answers)(true)
        XCTAssertEqual(events.filter { $0 == "quit" }.count, 1)
    }

    /// A release from before the app opened PDFs closes its window, and quits, when sent one.
    func testAnOlderCopyThatCannotTakeFilesIsSentNone() {
        let second = secondCopy(takesFiles: false, running: "0.9")
        open([one], in: second)
        launch(second)

        XCTAssertEqual(events, ["forward", "forward", "quit"])
        XCTAssertEqual(told.map(\.title), ["Toolbox 0.9 is already running"])
        XCTAssertEqual(told.map(\.detail),
                       ["Your PDF was not passed to it. Quit it first, then open version 1.0 again."])
    }

    func testAnotherVersionIsStillNamedWhenTheFilesArrived() throws {
        let second = secondCopy(running: "0.9")
        open([one], in: second)
        launch(second)

        try takeFirst(&answers)(true)

        XCTAssertEqual(told.map(\.detail), ["Quit it first, then open version 1.0 again."])
    }

    func testAFileOpenedWhileTheNoticeShowsIsHandedOverBeforeItQuits() throws {
        let second = secondCopy(running: "0.9")
        openedDuringNotice = [[two]]
        launch(second)

        XCTAssertEqual(events, ["forward", "forward", "open b.pdf"])
        try takeFirst(&answers)(true)

        XCTAssertEqual(events, ["forward", "forward", "open b.pdf", "quit"])
        // The other version has been named once, and is not named again.
        XCTAssertEqual(told.count, 1)
    }

    func testAFileThatFailedAndIsOpenedAgainUnderTheNoticeIsTriedAgain() throws {
        let second = secondCopy()
        open([one], in: second)
        openedDuringNotice = [[one]]
        launch(second)

        try takeFirst(&answers)(false)
        XCTAssertEqual(events, ["forward", "open a.pdf", "forward", "open a.pdf"])
        try takeFirst(&answers)(true)

        XCTAssertEqual(events.last, "quit")
        XCTAssertEqual(told.count, 1)
    }

    /// It may still arrive, and would then be in the list twice.
    func testAFileWhoseHandOverWasOnlyLateIsNotSentAgain() throws {
        let second = secondCopy()
        open([one], in: second)
        openedDuringNotice = [[one]]
        launch(second)

        try takeFirst(&timeouts)()

        XCTAssertEqual(events, ["forward", "open a.pdf", "forward", "quit"])
    }

    /// Sent to the path of the copy that quit, the files would start that release again.
    func testOnceTheRunningCopyHasQuitUnderTheNoticeThisOneIsStartedWithTheFiles() throws {
        let second = secondCopy(takesFiles: false, running: "0.9")
        openedDuringNotice = [[two]]
        quitsUnderNotice = true
        launch(second)

        XCTAssertEqual(events, ["forward", "forward", "start b.pdf"])
        try takeFirst(&answers)(true)
        XCTAssertEqual(events.last, "quit")
        XCTAssertEqual(told.count, 1)
    }

    func testLaterFilesDoNotGoBackToTheCopyThatQuit() throws {
        let second = secondCopy(running: "0.9")
        noneRunning = true
        open([one], in: second)
        launch(second)
        // The copy just started is now one that runs.
        noneRunning = false
        open([two], in: second)

        try takeFirst(&answers)(true)
        try takeFirst(&answers)(true)

        XCTAssertEqual(events, ["forward", "start a.pdf", "start b.pdf", "quit"])
        XCTAssertTrue(told.isEmpty, "a copy that has quit is not said to be running")
    }

    func testAFileOpenedWhileTheNoticeShowsIsCountedWhenTheRunningCopyCannotTakeIt() {
        let second = secondCopy(takesFiles: false, running: "0.9")
        open([one], in: second)
        openedDuringNotice = [[one, two]]
        launch(second)

        XCTAssertEqual(told.map(\.detail), [
            "Your PDF was not passed to it. Quit it first, then open version 1.0 again.",
            "Your PDFs were not passed to it. Quit it first, then open version 1.0 again.",
        ])
        XCTAssertEqual(events.filter { $0 == "quit" }.count, 1)
        XCTAssertEqual(events.last, "quit")
    }

    /// The running copy is picked among those with a Dock icon.
    func testItHasNoDockIconByTheTimeItShowsANotice() {
        let second = secondCopy(takesFiles: false)
        open([one], in: second)
        launch(second)

        XCTAssertEqual(toldFromDock, [false])
    }

    func testOfSeveralRunningCopiesTheEarliestLaunchedIsPicked() throws {
        let alive = ProcessInfo.processInfo.processIdentifier
        let earlier = Process()
        earlier.executableURL = URL(fileURLWithPath: "/bin/sleep")
        earlier.arguments = ["30"]
        try earlier.run()
        addTeardownBlock { earlier.terminate() }
        let other = earlier.processIdentifier
        let launched = [alive: Date(timeIntervalSince1970: 2), other: Date(timeIntervalSince1970: 1)]

        XCTAssertEqual(SecondCopy.runningCopy(
            among: [(alive, .regular), (other, .regular)], me: 0, launched: { launched[$0] }), other)
    }

    /// An update's new copy starts while the old one can still be listed as running.
    func testACopyWhoseProcessHasEndedIsNotTheRunningOne() throws {
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        let alive = ProcessInfo.processInfo.processIdentifier

        XCTAssertNil(SecondCopy.runningCopy(among: [(ended.processIdentifier, .regular)], me: 0))
        XCTAssertEqual(SecondCopy.runningCopy(
            among: [(ended.processIdentifier, .regular), (alive, .regular)], me: 0), alive)
    }

    func testNeitherItselfNorACopyWithNoDockIconIsTheRunningOne() {
        let me = ProcessInfo.processInfo.processIdentifier

        XCTAssertNil(SecondCopy.runningCopy(among: [(me, .regular)], me: me))
        XCTAssertNil(SecondCopy.runningCopy(among: [(me, .accessory)], me: 0))
    }
}
