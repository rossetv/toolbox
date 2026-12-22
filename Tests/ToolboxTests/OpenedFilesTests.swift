// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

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

    func testFilesOpenedUnderASheetWaitForItToClose() {
        let files = makeFiles()
        files.connect { self.added.append($0) }
        files.sheetOpen = true
        files.open([file])
        XCTAssertEqual(added, [])

        files.sheetOpen = false
        deferred.removeFirst()()
        XCTAssertEqual(added, [[file]])
    }

    func testFilesOpenedUnderAFilePanelWaitForItToClose() {
        let files = makeFiles()
        files.connect { self.added.append($0) }
        modal = true
        files.open([file])
        XCTAssertEqual(added, [])

        modal = false
        deferred.removeFirst()()
        XCTAssertEqual(added, [[file]])
    }
}
