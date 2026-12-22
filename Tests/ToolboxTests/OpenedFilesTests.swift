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
