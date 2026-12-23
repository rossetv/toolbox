// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// The code that removes files from a person's own folders.
final class WorkFilesTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var person: URL!
    private var records: URL!

    override func setUpWithError() throws {
        root = try Fixtures.uniqueURL("work").canonical
        person = root.appendingPathComponent("Documents", isDirectory: true)
        records = root.appendingPathComponent("hidden-files", isDirectory: true)
        try fm.createDirectory(at: person, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    /// What one launch of the app sees.
    private func launch() -> WorkFiles { WorkFiles(records: records) }

    /// A hidden file written down and made, by a launch that then ends without releasing it.
    private func crashLeaving(_ kind: WorkFiles.Hidden = .delivery, in folder: URL? = nil) throws -> URL {
        let file = WorkFiles.hiddenFile(kind, beside: (folder ?? person).appendingPathComponent("report.pdf"))
        try launch().claim(file)
        try Data("left".utf8).write(to: file)
        return file
    }

    private func written() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: records.path)) ?? []).sorted()
    }

    /// A record as someone tampering with it, or a fault, might leave it.
    private func writeRecord(_ name: String, saying path: String) throws {
        try fm.createDirectory(at: records, withIntermediateDirectories: true)
        try Data(path.utf8).write(to: records.appendingPathComponent(name))
    }

    private func sweep(alone: Bool = true) {
        launch().sweepRecorded { alone }
    }

    func testWhatACrashLeftIsRemovedAtTheNextLaunchAndForgotten() throws {
        let left = try WorkFiles.Hidden.allCases.map { try crashLeaving($0) }
        let kept = person.appendingPathComponent("report.pdf")
        try Data("mine".utf8).write(to: kept)

        sweep()

        XCTAssertEqual(left.filter { fm.fileExists(atPath: $0.path) }, [])
        XCTAssertEqual(written(), [])
        XCTAssertTrue(fm.fileExists(atPath: kept.path))
    }

    func testARecordHoldsThePathAndNothingElse() throws {
        let file = try crashLeaving()

        let record = records.appendingPathComponent(String(file.lastPathComponent.dropFirst()))
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), file.path)
    }

    func testAFileThatWasNeverWrittenDownIsNeverTouched() throws {
        _ = try crashLeaving()
        let others = [WorkFiles.hiddenFile(.delivery, beside: person.appendingPathComponent("a.pdf")),
                      person.appendingPathComponent(".toolbox-notes.pdf")]
        for file in others { try Data("mine".utf8).write(to: file) }

        sweep()

        XCTAssertEqual(others.filter { fm.fileExists(atPath: $0.path) }, others)
    }

    func testARecordThatDoesNotNameOneOfOurFilesRemovesNothing() throws {
        let id = UUID().uuidString
        let subfolder = person.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: subfolder, withIntermediateDirectories: true)
        let mine = person.appendingPathComponent("report.pdf")
        let similar = [".toolbox-notes.pdf", ".toolbox-\(id.lowercased()).pdf", ".toolbox-\(id).pdf.bak",
                       ".toolbox-mine-\(id).pdf", "toolbox-\(id).pdf"].map(person.appendingPathComponent)
        for file in similar + [mine] { try Data("mine".utf8).write(to: file) }
        // Each similar name is recorded as if it were ours.
        for file in similar {
            try writeRecord(String(file.lastPathComponent.drop { $0 == "." }), saying: file.path)
        }
        let ours = ".toolbox-\(UUID().uuidString).pdf"
        let real = person.appendingPathComponent(ours)
        try Data("mine".utf8).write(to: real)
        // A record under our name that points elsewhere, or by a roundabout way.
        try writeRecord(String(ours.dropFirst()), saying: mine.path)
        sweep()
        try writeRecord(String(ours.dropFirst()), saying: subfolder.path + "/../" + ours)
        sweep()
        try writeRecord(String(ours.dropFirst()), saying: "Documents/" + ours)
        sweep()

        for file in similar + [mine, real] {
            XCTAssertTrue(fm.fileExists(atPath: file.path), file.lastPathComponent)
        }
        XCTAssertEqual(written(), [], "a record that cannot be true is dropped")
    }

    func testALinkInPlaceOfOurFileStaysAndSoDoesWhatItPointsTo() throws {
        let file = try crashLeaving()
        let mine = person.appendingPathComponent("report.pdf")
        try Data("mine".utf8).write(to: mine)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: mine)

        sweep()

        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), mine.path)
        XCTAssertTrue(fm.fileExists(atPath: mine.path))
        XCTAssertEqual(written(), [])
    }

    func testAFolderOfThatNameStaysWithWhatItHolds() throws {
        let file = try crashLeaving()
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        let inside = file.appendingPathComponent("mine.pdf")
        try Data("mine".utf8).write(to: inside)

        sweep()

        XCTAssertTrue(fm.fileExists(atPath: inside.path))
    }

    func testAFolderSwappedForALinkIsNotFollowed() throws {
        let folder = person.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try crashLeaving(in: folder)
        let elsewhere = person.appendingPathComponent("elsewhere", isDirectory: true)
        try fm.moveItem(at: folder, to: elsewhere)
        try fm.createSymbolicLink(at: folder, withDestinationURL: elsewhere)

        sweep()

        XCTAssertTrue(fm.fileExists(atPath: elsewhere.appendingPathComponent(file.lastPathComponent).path))
        XCTAssertEqual(written().count, 1)
    }

    /// As on a disk that is not mounted.
    func testAFolderThatIsNotThereKeepsItsRecordForNextTime() throws {
        let file = ".toolbox-\(UUID().uuidString).pdf"
        let folder = "/Volumes/toolbox-test-\(UUID().uuidString)"
        try writeRecord(String(file.dropFirst()), saying: "\(folder)/out/\(file)")

        sweep()

        XCTAssertEqual(written(), [String(file.dropFirst())])
        XCTAssertFalse(fm.fileExists(atPath: folder))
    }

    func testNothingIsRemovedWhileAnotherCopyRuns() throws {
        let file = try crashLeaving()

        sweep(alone: false)

        XCTAssertTrue(fm.fileExists(atPath: file.path))
        XCTAssertEqual(written().count, 1)
    }

    func testACopyThatStartsDuringTheSweepStopsIt() throws {
        let left = [try crashLeaving(), try crashLeaving()]
        var looks = 0

        launch().sweepRecorded {
            looks += 1
            return looks == 1
        }

        XCTAssertEqual(left.filter { fm.fileExists(atPath: $0.path) }.count, 1)
    }

    func testAFileStillInUseIsNotSwept() throws {
        let files = launch()
        let file = WorkFiles.hiddenFile(.pass, beside: person.appendingPathComponent("report.pdf"))
        try files.claim(file)
        try Data().write(to: file)

        files.sweepRecorded { true }

        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    func testTheRecordGoesOnlyOnceTheFileHas() throws {
        let files = launch()
        let file = WorkFiles.hiddenFile(.pass, beside: person.appendingPathComponent("report.pdf"))
        try files.claim(file)
        try Data().write(to: file)

        files.release(file)
        XCTAssertEqual(written().count, 1)

        try fm.removeItem(at: file)
        files.release(file)
        XCTAssertEqual(written(), [])
    }

    func testAQuitRemovesFilesAndFoldersLockedOnesTooAndNothingIsMadeAfterIt() throws {
        let files = launch()
        let folder = root.appendingPathComponent("private", isDirectory: true)
        try files.makeFolder(folder)
        let copy = folder.appendingPathComponent("in.pdf")
        try Data("secret".utf8).write(to: copy)
        let file = WorkFiles.hiddenFile(.ocr, beside: person.appendingPathComponent("report.pdf"))
        try files.claim(file)
        try Data().write(to: file)
        for locked in [copy, file] {
            try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        }

        files.removeAll()

        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertThrowsError(try files.makeFolder(folder))
        XCTAssertThrowsError(try files.claim(file))
        XCTAssertFalse(fm.fileExists(atPath: folder.path))
        XCTAssertEqual(written().count, 1, "settled at the next launch")
        sweep()
        XCTAssertEqual(written(), [])
    }

    func testAQuitEndsGhostscript() async throws {
        let files = launch()
        let saved = WorkFiles.shared
        WorkFiles.shared = files
        defer { WorkFiles.shared = saved }
        let started = expectation(description: "gs is running")
        let runner = try GhostscriptRunner()
        let run = Task {
            try await runner.run(arguments: ["-sDEVICE=nullpage", "-c", "(Page 1\\n) print flush {} loop"],
                                 readPaths: [], writePaths: [], onProgress: { _ in started.fulfill() })
        }
        await fulfillment(of: [started], timeout: 20)
        let asked = Date()

        files.removeAll()

        let result = await run.result
        XCTAssertLessThan(Date().timeIntervalSince(asked), 10)
        XCTAssertNotEqual(try? result.get().exitCode, 0)
    }

    func testNoHiddenFileIsMadeByADeliveryAfterAQuit() async throws {
        let saved = WorkFiles.shared
        WorkFiles.shared = launch()
        defer { WorkFiles.shared = saved }
        let staged = root.appendingPathComponent("staged.pdf")
        try Data("made".utf8).write(to: staged)
        let shipped = person.appendingPathComponent("shipped.pdf")
        try Data("old".utf8).write(to: shipped)
        let scan = try Fixtures.textImagePDF()
        WorkFiles.shared.removeAll()

        XCTAssertThrowsError(try CompressEngine.deliver(staged, to: person.appendingPathComponent("out.pdf")))
        let store = await RunnerUpStore(rootOverride: root.appendingPathComponent("cache"))
        do {
            _ = try await store.switchVersions(shipped: shipped, runnerUp: staged,
                                               expecting: try XCTUnwrap(FileStamp(shipped)))
            XCTFail("switched")
        } catch is CancellationError {}
        do {
            _ = try await OCREngine().ocr(scan, to: person.appendingPathComponent("text.pdf"),
                                          options: OCROptions(), progress: { _ in })
            XCTFail("delivered")
        } catch is CancellationError {}

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: person.path), ["shipped.pdf"])
    }

    func testAQuitRemovesTheCopiesMadeForPreview() async throws {
        let saved = WorkFiles.shared
        WorkFiles.shared = launch()
        defer { WorkFiles.shared = saved }
        let parked = root.appendingPathComponent("parked.pdf")
        try Data("version".utf8).write(to: parked)
        let copy = try await VersionPreview.url(
            for: .runnerUp, version: FileVersion(url: parked, bytes: 7, preset: .balanced, variant: .original),
            named: "Original", of: person.appendingPathComponent("report.pdf"))

        WorkFiles.shared.removeAll()

        XCTAssertFalse(fm.fileExists(atPath: copy.path))
    }
}
