// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

final class LockedRunTests: XCTestCase {
    private let password = LockedFixtures.password
    private let ownerPassword = LockedFixtures.ownerPassword
    private var temporary: URL!
    private var delivery: URL!
    private var output: URL { delivery.appendingPathComponent("out.pdf") }
    private var original: URL { delivery.appendingPathComponent("original.pdf") }

    override func setUpWithError() throws {
        temporary = try Fixtures.uniqueURL("temporary")
        delivery = try Fixtures.uniqueURL("delivery")
        for folder in [temporary!, delivery!] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    // MARK: - A result

    /// The source is locked in Finder too, which its copies must not be.
    func testALockedFileComesOutSmallerAndLockedBesideACopyOfItsSource() async throws {
        let source = try LockedFixtures.pdf(.aes(bits: 128), hasImage: true)
        let bytes = try Data(contentsOf: source)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: source.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: source.path) }

        let finished = try await run(source, engine: CompressEngine(runner: GhostscriptRunner()))

        let size = TestSupport.fileSize(output)
        XCTAssertLessThan(size, bytes.count)
        XCTAssertEqual(finished, .init(
            outcome: RowOutcome(originalBytes: bytes.count, finalBytes: size,
                                compress: .compressed(before: bytes.count, after: size), shippedVariant: .plain,
                                runnerUp: RetainedVariant(kind: .original, bytes: bytes.count, searchable: false)),
            remarks: [.weakerLock]))
        let result = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertTrue(result.isLocked)
        XCTAssertTrue(result.unlock(withPassword: password))
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertFalse(FileManager.default.isLocked(original))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try names(in: source.deletingLastPathComponent()), [source.lastPathComponent])
        XCTAssertEqual(try names(in: delivery), ["original.pdf", "out.pdf"])
        XCTAssertEqual(try workFolders(), [])
    }

    func testAProtectedFileReachedThroughALinkIsCompressedAndItsCopyIsAFile() async throws {
        for (user, typed) in [(password, password), ("", nil)] {
            let source = try padded(LockedFixtures.pdf(user: user))
            let link = source.deletingLastPathComponent().appendingPathComponent("link.pdf")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
            let result = delivery.appendingPathComponent("result\(user).pdf")
            let kept = delivery.appendingPathComponent("kept\(user).pdf")

            let finished = try await run(link, password: typed, engine: engine(writing: LockedFixtures.pdf(user: user)),
                                         to: result, original: kept)

            XCTAssertNotNil(finished.outcome.runnerUp, user)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: kept.path)[.type] as? FileAttributeType,
                           .typeRegular, user)
            XCTAssertEqual(try Data(contentsOf: kept), try Data(contentsOf: source), user)
        }
    }

    func testTheRowIsToldWhatIsDifferentAboutTheNewLock() async throws {
        let cases: [(source: URL, typed: String?, result: URL, remarks: [LockedRun.Remark])] = [
            (try LockedFixtures.pdf(.aes(bits: 256)), password, try LockedFixtures.pdf(), [.weakerLock]),
            (try LockedFixtures.pdf(.rc4(bits: 40)), password, try LockedFixtures.pdf(), []),
            (try LockedFixtures.pdf(), ownerPassword, try LockedFixtures.pdf(user: ownerPassword),
             [.lockedWithTypedPassword]),
            (try LockedFixtures.pdf(user: ""), nil, try LockedFixtures.pdf(user: ""), []),
            (try LockedFixtures.pdf(.aes(bits: 128), user: ""), nil, try LockedFixtures.pdf(user: ""), [.weakerLock]),
        ]
        for (index, test) in cases.enumerated() {
            let finished = try await run(padded(test.source), password: test.typed, engine: engine(writing: test.result),
                                         to: delivery.appendingPathComponent("\(index).pdf"), original: nil)
            XCTAssertEqual(finished.remarks, test.remarks, "case \(index)")
            XCTAssertNil(finished.outcome.runnerUp, "case \(index)")
        }
    }

    func testAnOriginalThatCouldNotBeKeptIsNotOffered() async throws {
        struct Refused: Error {}
        let engine = CompressEngine(runner: StubRunner(result: try Data(contentsOf: LockedFixtures.pdf())),
                                    copyVersion: { _, _ in throw Refused() })
        let finished = try await run(padded(LockedFixtures.pdf()), engine: engine)
        XCTAssertNil(finished.outcome.runnerUp)
        XCTAssertEqual(try names(in: delivery), ["out.pdf"])
    }

    func testTheWorkIsHiddenFromOthersAndLocked() async throws {
        var permissions: Int?
        var locked: [Bool] = []
        let engine = try engine(writing: LockedFixtures.pdf()) { folder in
            permissions = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
            locked = try self.names(in: folder).map {
                PDFDocument(url: folder.appendingPathComponent($0))?.isLocked == true
            }
        }
        _ = try await run(padded(LockedFixtures.pdf()), engine: engine)
        XCTAssertEqual(permissions, 0o700)
        XCTAssertEqual(locked, [true, true])
    }

    func testWhatACrashLeavesIsRemovedAtTheNextLaunch() async throws {
        let temporary = try XCTUnwrap(temporary)
        var left = true
        let engine = try engine(writing: LockedFixtures.pdf()) { folder in
            LaunchSweep.sweep(temporary, launchedAt: .distantFuture, me: getpid(), running: { [] }, hdiutil: { _ in nil })
            left = FileManager.default.fileExists(atPath: folder.path)
        }
        _ = try? await run(padded(LockedFixtures.pdf()), engine: engine)
        XCTAssertFalse(left)
    }

    // MARK: - No result

    func testAResultAsLargeAsItsSourceIsNotKept() async throws {
        let source = try LockedFixtures.pdf()
        let finished = try await run(source, addingText: true, engine: engine(writing: source))
        let size = TestSupport.fileSize(source)
        XCTAssertEqual(finished, .init(outcome: RowOutcome(originalBytes: size, finalBytes: size, compress: .noGain(bytes: size)),
                                       remarks: [.noTextAdded]))
        try assertNothingLeft()
    }

    func testTextIsLeftOutOfAResultAndNeverAddedAlone() async throws {
        let source = try padded(LockedFixtures.pdf())
        await assertFails(source, preset: nil, addingText: true, engine: try engine(writing: source), "add text")
        try assertNothingLeft()

        let finished = try await run(source, addingText: true, engine: engine(writing: LockedFixtures.pdf()))
        XCTAssertEqual(finished.remarks, [.noTextAdded])
    }

    func testAFileThatCannotBeDoneIsRefusedBeforeItIsCompressed() async throws {
        let notAPDF = try Fixtures.uniqueURL("words.pdf")
        try Data("only words".utf8).write(to: notAPDF)
        let locked = try LockedFixtures.pdf()
        let refusals: [(source: URL, typed: String?, reason: String)] = [
            (notAPDF, password, RowProblem.unreadableMessage),
            (locked.deletingLastPathComponent().appendingPathComponent("gone.pdf"), password, RowProblem.missingMessage),
            (locked, "madeup-pass-2", "didn't open this file"),
            (locked, nil, RowProblem.lockedMessage),
        ]
        for (source, typed, reason) in refusals {
            let runner = StubRunner(result: try Data(contentsOf: locked))
            await assertFails(source, password: typed, engine: CompressEngine(runner: runner), reason)
            XCTAssertEqual(runner.runs, 0, reason)
            try assertNothingLeft(reason)
        }
    }

    func testAResultThatLostSomethingIsNotDelivered() async throws {
        let locked = try LockedFixtures.pdf(hasImage: true)
        let source = try LockedFixtures.attaching("kept", to: padded(locked))
        let blank = [(6, "<< /Length 0 >>\nstream\n\nendstream")]
        let unsafe = CompressError.validationFailed.localizedDescription
        let losses: [(result: URL, reason: String)] = [
            (locked, "files attached"),
            (try LockedFixtures.adding(blank, to: LockedFixtures.attaching("kept", to: locked)), unsafe),
            (try LockedFixtures.pdf(user: "madeup-pass-2"), "couldn't lock the new file"),
            (try Fixtures.bornDigitalPDF(pages: 2), "couldn't lock the new file"),
        ]
        for (result, reason) in losses {
            await assertFails(source, engine: try engine(writing: result), reason)
            try assertNothingLeft(reason)
        }
        let holders: [(Int, String)] = [
            (1, "<< /Type /Catalog /Pages 2 0 R /AF [50 0 R] >>"),
            (5, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] /Contents 6 0 R /AF [50 0 R] "
                + "/Resources << /Font << /F 3 0 R >> /XObject << /I 4 0 R >> >> >>"),
            (4, "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 "
                + "/AF [50 0 R] /Length 1 >>\nstream\n-\nendstream"),
        ]
        for holder in holders {
            let associated = try LockedFixtures.adding([
                holder,
                (50, "<< /Type /Filespec /F (a.txt) /EF << /F 51 0 R >> >>"),
                (51, "<< /Type /EmbeddedFile /Length 4 >>\nstream\nkept\nendstream"),
            ], to: padded(locked))
            await assertFails(associated, engine: try engine(writing: locked), "files attached")
            try assertNothingLeft("only associated, by object \(holder.0)")
        }
    }

    func testACancelLeavesNothing() async throws {
        let engine = try engine(writing: LockedFixtures.pdf()) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let source = try padded(LockedFixtures.pdf())
        let cancelled = Task { try await self.run(source, engine: engine) }
        do {
            _ = try await cancelled.value
            XCTFail("not cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        try assertNothingLeft()
    }

    func testAResultNeverTakesTheNameOfItsSource() async throws {
        let source = try padded(LockedFixtures.pdf())
        let bytes = try Data(contentsOf: source)
        do {
            _ = try await run(source, engine: engine(writing: LockedFixtures.pdf()), to: source)
            XCTFail("written over its source")
        } catch {
            XCTAssertEqual((error as? SaveFailure)?.reason, .nameTaken, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try names(in: source.deletingLastPathComponent()), [source.lastPathComponent])
        try assertNothingLeft()
    }

    // MARK: - Helpers

    /// Puts `result` where Ghostscript would, then does `then` with the private folder.
    private final class StubRunner: GhostscriptRunning, @unchecked Sendable {
        private let result: Data
        private let then: (URL) throws -> Void
        private(set) var runs = 0

        init(result: Data, then: @escaping (URL) throws -> Void = { _ in }) {
            self.result = result
            self.then = then
        }

        func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            throw GhostscriptError.launchFailed("no script")
        }

        func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            runs += 1
            let output = try XCTUnwrap(arguments.first { $0.hasPrefix("-sOutputFile=") })
            try result.write(to: URL(fileURLWithPath: String(output.dropFirst("-sOutputFile=".count))))
            try then(writePaths[0])
            return ProcessResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func engine(writing result: URL, then: @escaping (URL) throws -> Void = { _ in }) throws -> CompressEngine {
        CompressEngine(runner: StubRunner(result: try Data(contentsOf: result), then: then))
    }

    private func run(_ source: URL, password: String?, preset: CompressPreset? = .balanced, addingText: Bool = false,
                     engine: CompressEngine, to output: URL, original: URL?) async throws -> LockedRun.Finished {
        try await LockedRun(engine: engine, temporary: temporary).run(
            source, password: password, preset: preset, addingText: addingText,
            to: output, keepingOriginalAt: original) { _ in }
    }

    private func run(_ source: URL, addingText: Bool = false, engine: CompressEngine,
                     to output: URL? = nil) async throws -> LockedRun.Finished {
        try await run(source, password: password, addingText: addingText, engine: engine,
                      to: output ?? self.output, original: original)
    }

    private func assertFails(_ source: URL, password: String? = LockedFixtures.password, preset: CompressPreset? = .balanced,
                             addingText: Bool = false, engine: @autoclosure () throws -> CompressEngine,
                             _ reason: String, line: UInt = #line) async {
        do {
            let finished = try await run(source, password: password, preset: preset, addingText: addingText,
                                         engine: engine(), to: output, original: original)
            XCTFail("\(reason): got \(finished)", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(reason), "\(reason): \(error.localizedDescription)", line: line)
        }
    }

    private func assertNothingLeft(_ what: String = "", line: UInt = #line) throws {
        XCTAssertEqual(try names(in: delivery), [], what, line: line)
        XCTAssertEqual(try workFolders(), [], what, line: line)
    }

    private func workFolders() throws -> [String] {
        let folder = temporary.appendingPathComponent("Toolbox")
        return FileManager.default.fileExists(atPath: folder.path) ? try names(in: folder) : []
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// The same file, a little longer.
    private func padded(_ file: URL) throws -> URL {
        try LockedFixtures.adding([(60, "(\(String(repeating: "-", count: 600)))")], to: file)
    }
}
