// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class SaveFailureTests: XCTestCase {
    /// A full disk cannot be staged, so the errors Foundation raises for one are fed in directly.
    func testFullDiskIsNamedWhicheverWayFoundationReportsIt() {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("out.pdf")
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let wrapped = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: posix])

        for error in [CocoaError(.fileWriteOutOfSpace), posix, wrapped] as [Error] {
            XCTAssertEqual(SaveFailure(error, saving: destination).reason, .diskFull, "\(error)")
        }
    }

    func testExclusiveMoveRefusesATakenNameAndLeavesBothFiles() throws {
        let source = try Fixtures.uniqueURL("ours")
        let destination = source.deletingLastPathComponent().appendingPathComponent("theirs")
        try Data("ours".utf8).write(to: source)
        try Data("theirs".utf8).write(to: destination)

        XCTAssertThrowsError(try FileManager.default.moveItemExclusively(at: source, to: destination)) {
            XCTAssertEqual(SaveFailure($0, saving: destination).reason, .nameTaken, "\($0)")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("ours".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("theirs".utf8))
    }

    /// `moveItem` checks the name and then renames, so a file that arrives in between is replaced.
    func testExclusiveMoveNeverGoesThroughTheCheckThenRenameMove() throws {
        final class LateArrival: FileManager {
            var moved = false
            override func moveItem(at source: URL, to destination: URL) throws {
                moved = true
                try Data("theirs".utf8).write(to: destination)
                try super.moveItem(at: source, to: destination)
            }
        }
        let files = LateArrival()
        let source = try Fixtures.uniqueURL("ours")
        try Data("ours".utf8).write(to: source)

        try files.moveItemExclusively(at: source,
                                      to: source.deletingLastPathComponent().appendingPathComponent("free"))

        XCTAssertFalse(files.moved)
    }

    // The two-step move serves volumes without exclusive rename, which no test can mount.

    func testClaimedRenameRefusesATakenNameAndLeavesBothFiles() throws {
        let source = try Fixtures.uniqueURL("ours")
        let destination = source.deletingLastPathComponent().appendingPathComponent("theirs")
        try Data("ours".utf8).write(to: source)
        try Data("theirs".utf8).write(to: destination)

        XCTAssertThrowsError(try FileManager.default.renameOverClaimedName(at: source, to: destination)) {
            XCTAssertEqual(SaveFailure($0, saving: destination).reason, .nameTaken, "\($0)")
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("ours".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("theirs".utf8))
    }

    func testClaimedRenameMovesTheFileToAFreeName() throws {
        let source = try Fixtures.uniqueURL("ours")
        let destination = source.deletingLastPathComponent().appendingPathComponent("free")
        try Data("ours".utf8).write(to: source)

        try FileManager.default.renameOverClaimedName(at: source, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), Data("ours".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testClaimedRenameThatFailsLeavesNoEmptyFileBehind() throws {
        let missing = try Fixtures.uniqueURL("gone")
        let destination = missing.deletingLastPathComponent().appendingPathComponent("free")

        XCTAssertThrowsError(try FileManager.default.renameOverClaimedName(at: missing, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testRefusalIsNamedEvenWhenTheFolderLooksWritable() {
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("out.pdf")
        let denied = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        let refused = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        let wrapped = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: refused])

        for error in [CocoaError(.fileWriteNoPermission), denied, wrapped] as [Error] {
            XCTAssertEqual(SaveFailure(error, saving: destination).reason, .noPermission, "\(error)")
        }
    }

    /// The failed row offers "Try Again", so the file need not be added a second time.
    func testAFailureAsksToTryAgainNotToAddTheFileAgain() {
        let message = SaveFailure(CocoaError(.fileWriteNoPermission),
                                  saving: URL(fileURLWithPath: "/nowhere/out.pdf")).localizedDescription

        XCTAssertFalse(message.contains("add the file"), message)
        XCTAssertTrue(message.contains("try again"), message)
    }

    func testMessageNamesTheFolderAndNeverTheTemporaryFile() {
        let destination = URL(fileURLWithPath: "/nowhere/Invoices/.toolbox-1234.pdf")
        let error = CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: destination.path])

        let message = SaveFailure(error, saving: destination).localizedDescription

        XCTAssertEqual(message,
                       "The folder “Invoices” no longer exists. Choose another, then try again.")
    }

    func testSummaryIsFreeOfTheTemporaryFileAndTheAdviceToAddAgain() throws {
        let destination = try Fixtures.uniqueURL(".toolbox-1234.pdf")

        for code in [EEXIST, ENOSPC, EACCES] {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                                userInfo: [NSFilePathErrorKey: destination.path])
            let summary = SaveFailure(error, saving: destination).summary

            XCTAssertFalse(summary.contains(".toolbox-1234"), summary)
            XCTAssertFalse(summary.contains("add the file"), summary)
        }
    }
}
