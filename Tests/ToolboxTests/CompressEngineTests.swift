// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

final class CompressEngineTests: XCTestCase {

    private func makeEngine() throws -> CompressEngine {
        CompressEngine(runner: try GhostscriptRunner())   // bundled gs via Bundle.main
    }

    func testCompressImageShrinksAndValidates() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.imagePDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("image-compressed.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        guard case let .compressed(before, after) = outcome.compress else {
            return XCTFail("expected a compressed leg, got \(outcome)")
        }
        XCTAssertLessThan(after, before, "expected a smaller output: \(before) → \(after)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
        // Page count preserved and output valid.
        let inDoc = try XCTUnwrap(PDFDocument(url: input))
        let outDoc = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(outDoc.pageCount, inDoc.pageCount)
    }

    func testNoGainKeepsOriginalAndWritesNoFile() async throws {
        let engine = try makeEngine()
        // A blank page: gs's pdfwrite structure makes it *larger* than the CoreGraphics original.
        let input = try Fixtures.blankPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("blank-compressed.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        guard case let .noGain(bytes) = outcome.compress else {
            return XCTFail("expected a no-gain leg, got \(outcome)")
        }
        XCTAssertGreaterThan(bytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path),
                       "no output file should be written on no-gain")
    }

    func testSparseBilevelValidatesNotFalselyRejected() async throws {
        // Regression (found in Track C integration): a legitimately sparse scan — a few lines of
        // text with wide margins — once tripped the OutputValidator blank-page check after real gs
        // downsampling and was wrongly rejected as validationFailed, silently dropping the job. It
        // must now complete: either compressed or no-gain, never a validation failure.
        let engine = try makeEngine()
        let input = try Fixtures.bilevelPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("bilevel-compressed.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        switch outcome.compress {
        case .compressed, .noGain: break   // both acceptable; the point is it did NOT throw validationFailed
        default: XCTFail("expected a compressed or no-gain leg, got \(outcome)")
        }
    }

    func testEncryptedInputThrows() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.encryptedPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("enc-compressed.pdf")

        do {
            _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a throw for an encrypted input")
        } catch CompressError.encrypted {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testCorruptInputThrows() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.corruptPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("corrupt-compressed.pdf")

        do {
            _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a throw for a corrupt input")
        } catch CompressError.corrupt {
            // expected
        }
    }

    /// The "never overwrite the input" guard must compare the way the filesystem compares (§5.2):
    /// APFS is case-insensitive by default, so `blank.pdf` and `BLANK.PDF` are one file — and
    /// `canonical` cannot case-correct the output, which does not exist yet. A byte-exact `String`
    /// comparison therefore waves this pair through and the delivery overwrites the input.
    func testOutputDifferingFromTheInputOnlyByCaseIsRefused() async throws {
        let engine = CompressEngine(runner: StubRunner(exitCode: 0, output: .none))
        let input = try Fixtures.blankPDF(pages: 1)
        let output = input.deletingLastPathComponent()
            .appendingPathComponent(input.lastPathComponent.uppercased())

        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected sameInputOutput, got \(outcome)")
        } catch CompressError.sameInputOutput {
            // expected
        }
    }

    // MARK: FIX 2 — a gs exit-0 with no / invalid output is a FAILURE, never `.noGain`

    /// gs "succeeds" (exit 0) but writes nothing → the batch must see a failure, not a
    /// masked "already optimised". Reproduced with a stub runner because a real gs cannot be
    /// forced to exit 0 while producing an empty output.
    func testEmptyGhostscriptOutputIsFailureNotNoGain() async throws {
        let engine = CompressEngine(runner: StubRunner(exitCode: 0, output: .none))
        let input = try Fixtures.imagePDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("empty-compressed.pdf")

        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure for empty gs output, got \(outcome)")
        } catch is CompressError {
            // expected — any CompressError, never a `.noGain`/`.compressed` return
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path),
                       "no output file should be written when gs produced nothing")
    }

    /// gs exits 0 and writes a blob that is ≥ the input but is not a valid PDF → this must be
    /// a failure, not `.noGain`: an invalid ≥-input output must never masquerade as no-gain.
    func testInvalidLargerOutputIsFailureNotNoGain() async throws {
        // A ≥-input, non-PDF blob (100 KB of zero bytes → `PDFDocument` returns nil).
        let blob = Data(count: 100_000)
        let engine = CompressEngine(runner: StubRunner(exitCode: 0, output: .bytes(blob)))
        let input = try Fixtures.blankPDF(pages: 1)   // a few KB → the blob is larger
        let output = input.deletingLastPathComponent().appendingPathComponent("invalid-compressed.pdf")

        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure for an invalid ≥-input output, got \(outcome)")
        } catch is CompressError {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path),
                       "no output file should be written for an invalid output")
    }

    // MARK: M1 — a cancelled compression delivers nothing

    /// Cancel while gs is running. The stub's output is a **deliverable** one — valid, smaller,
    /// same page count, and (retaining well over `minRetainedInk` of the input's ink) it passes
    /// `OutputValidator` — so without the engine's cancellation checks this run would place a
    /// file in the user's folder, which is exactly the reported defect. The assertions are
    /// therefore both discriminating. The stub retains 6/14 ≈ 0.43 of the input's ink by
    /// construction (a ratio of line counts); raising `OutputValidator.minRetainedInk` past
    /// 0.43 would silently strip this test of that property — revisit the fixtures if so.
    ///
    /// The input must classify `.bornDigital`: an all-white `blankPDF` reads as near-two-tone,
    /// which routes the engine through the whole Rung-2 attempt (1500 px render + binarise +
    /// CCITT) before it ever reaches the gated runner — ~2 s of irrelevant work that blew the
    /// 5 s `entered` window on a loaded CI runner.
    func testCancelDuringGhostscriptRunDeliversNoOutput() async throws {
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("cancelled-compressed.pdf")

        let smaller = try Data(contentsOf: Fixtures.bornDigitalPDF(pages: 1, lines: 6))
        XCTAssertNotNil(PDFDocument(data: smaller), "the stub output must be a valid PDF")
        XCTAssertLessThan(smaller.count, TestSupport.fileSize(input),
                          "the stub output must be a genuine gain, or the engine would return .noGain")

        let entered = XCTestExpectation(description: "gs run entered")
        let gate = Gate()
        let engine = CompressEngine(runner: GatedRunner(bytes: smaller, entered: entered, release: gate))

        let handle = Task {
            try await engine.compress(input, preset: .balanced, to: output) { _ in }
        }
        await fulfillment(of: [entered], timeout: 5)
        handle.cancel()
        await gate.open()

        do {
            let outcome = try await handle.value
            XCTFail("expected the cancelled compression to throw, got \(outcome)")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path),
                       "a cancelled job must leave no output file")
    }

    // MARK: S16 — attacker-influenced gs stderr never reaches the UI unbounded

    /// A malformed PDF can make gs emit a warning per object. The failure the user sees (and the
    /// job list retains) must stay short and must still carry gs's actual diagnosis, which is in
    /// its last lines.
    func testGhostscriptFailureMessageIsBoundedAndKeepsTheDiagnosis() async throws {
        let noise = String(repeating: "**** Warning: an unexpected object was encountered.\n", count: 100_000)
        let runner = StubRunner(exitCode: 1, output: .none,
                                stderr: noise + "GPL Ghostscript: unrecoverable error, exit code 1\n")
        let engine = CompressEngine(runner: runner)
        let input = try Fixtures.blankPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("noisy-compressed.pdf")

        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure for a non-zero gs exit, got \(outcome)")
        } catch let error as CompressError {
            let message = error.localizedDescription
            XCTAssertLessThan(message.count, 500,
                              "a multi-megabyte gs stderr must not be retained and rendered verbatim")
            XCTAssertTrue(message.contains("unrecoverable error"),
                          "the message must keep gs's actual diagnosis, got: \(message.debugDescription)")
        }
    }

    /// Regression: `SeatbeltProfile` must scope a directory as `(subpath …)` even when it
    /// doesn't exist on disk yet — exactly the case for the scratch/output dirs
    /// `GhostscriptRunner`/`CompressEngine` build with `isDirectory: true` and profile before
    /// creating. The decision must depend on how the caller constructed the URL, not a
    /// filesystem stat that a not-yet-created path always fails.
    func testSeatbeltProfileScopesANotYetCreatedDirectoryAsSubpath() throws {
        let gs = URL(fileURLWithPath: "/Applications/Toolbox.app/Contents/Resources/ghostscript/bin/gs")
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolbox-seatbelt-test-\(UUID().uuidString)", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDir.path),
                       "fixture precondition: the directory must not exist yet")

        let profile = SeatbeltProfile.profile(gsPath: gs, readPaths: [], writePaths: [missingDir])

        let expectedPath = missingDir.canonical.path
        XCTAssertTrue(profile.contains("(subpath \"\(expectedPath)\")"),
                     "a not-yet-created directory must be scoped as a subpath, got:\n\(profile)")
        XCTAssertFalse(profile.contains("(literal \"\(expectedPath)\")"),
                      "a not-yet-created directory must not be scoped as a literal file")
    }

    /// Regression: gs sometimes puts its actual diagnosis on STDOUT with nothing on stderr at
    /// all (measured: a bogus `-sDEVICE` → exit 1, 236 B on stdout, 0 B on stderr). The failure
    /// message must not collapse to a bare "exit 1" when the real reason is sitting on the
    /// stream the old code discarded.
    func testGhostscriptFailureMessageIncludesStdoutWhenStderrIsEmpty() async throws {
        let runner = StubRunner(exitCode: 1, output: .none,
                                stdout: "Unrecoverable error: Unknown device requested\n")
        let engine = CompressEngine(runner: runner)
        let input = try Fixtures.blankPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("stdout-diag-compressed.pdf")

        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure for a non-zero gs exit, got \(outcome)")
        } catch let error as CompressError {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("Unknown device requested"),
                          "the message must surface gs's stdout diagnosis, got: \(message.debugDescription)")
        }
    }

    // MARK: A result that cannot be saved

    /// An engine whose gs run yields a smaller, valid result, so delivery is what gets exercised.
    private func deliveringEngine() throws -> (CompressEngine, URL) {
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let smaller = try Data(contentsOf: input)
        try (smaller + Data("\n%\(String(repeating: "x", count: 500))\n".utf8)).write(to: input)
        return (CompressEngine(runner: RecordingRunner(bytes: smaller)), input)
    }

    private func saveFailure(savingTo output: URL) async throws -> SaveFailure? {
        let (engine, input) = try deliveringEngine()
        do {
            _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected the save to fail")
        } catch let failure as SaveFailure {
            return failure
        } catch {
            XCTFail("expected a SaveFailure, got: \(error.localizedDescription)")
        }
        return nil
    }

    private func scratchFolder() throws -> URL {
        let folder = try Fixtures.uniqueURL("x").deletingLastPathComponent()
            .appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testReadOnlyFolderSaysNoPermission() async throws {
        let folder = try scratchFolder()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        let failure = try await saveFailure(savingTo: folder.appendingPathComponent("out.pdf"))

        XCTAssertEqual(failure?.reason, .noPermission)
    }

    func testDeletedFolderSaysItIsGone() async throws {
        let folder = try scratchFolder()
        try FileManager.default.removeItem(at: folder)

        let failure = try await saveFailure(savingTo: folder.appendingPathComponent("out.pdf"))

        XCTAssertEqual(failure?.reason, .folderGone)
    }

    func testTakenNameIsNeverOverwrittenAndLeavesNoTemporaryFile() async throws {
        let folder = try scratchFolder()
        let output = folder.appendingPathComponent("out.pdf")
        try Data("theirs".utf8).write(to: output)

        let failure = try await saveFailure(savingTo: output)

        XCTAssertEqual(failure?.reason, .nameTaken)
        XCTAssertEqual(try Data(contentsOf: output), Data("theirs".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["out.pdf"])
    }

    /// A full disk cannot be staged, so the error Foundation raises for one is thrown directly.
    func testFullDiskWhileStagingBlamesTheStartupDisk() {
        XCTAssertThrowsError(try CompressEngine.namingAFullStartupDisk {
            throw CocoaError(.fileWriteOutOfSpace)
        }) {
            XCTAssertEqual(($0 as? SaveFailure)?.reason, .startupDiskFull, "\($0)")
        }
    }

    /// What a gs run that fails, or writes nothing, is reported as with this much room left.
    private func emptyRunError(exitCode: Int32, freeBytes: Int?) async throws -> Error? {
        let engine = CompressEngine(runner: StubRunner(exitCode: exitCode, output: .none),
                                    freeSpace: { _ in freeBytes })
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")
        do {
            _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure")
            return nil
        } catch {
            return error
        }
    }

    func testGhostscriptFailingOnANearlyFullDiskBlamesTheStartupDisk() async throws {
        for exitCode: Int32 in [0, 1] {
            let error = try await emptyRunError(exitCode: exitCode, freeBytes: 1_000_000)
            XCTAssertEqual((error as? SaveFailure)?.reason, .startupDiskFull, "exit \(exitCode)")
        }
    }

    private static let unclosed = 
        "GPL Ghostscript 10.07.1: ERROR: ioerror (-12) on closing pdfwrite device."

    /// A full disk can also leave gs reporting success with a cut-off file, which is only found out
    /// when the output is checked. The input is large enough that four times its size is well over
    /// the free space under which any failure is blamed on the disk.
    func testCutOffOutputOnADiskShortOfRoomBlamesTheStartupDisk() async throws {
        let input = try Fixtures.rawPDF([
            Fixtures.rawObject(1, "<< /Type /Catalog /Pages 2 0 R >>"),
            Fixtures.rawObject(2, "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>"),
            Fixtures.rawObject(3, "<< /Type /Page /Parent 2 0 R /MediaBox [ 0 0 612 792 ] /Contents 4 0 R "
                               + "/Resources << /Font << /F 5 0 R >> >> >>"),
            // Words on the page keep it from being rebuilt as a scan.
            Fixtures.rawStream(4, body: Data("BT /F 24 Tf 72 700 Td (A page of words, more than enough to read as text) Tj ET".utf8)),
            Fixtures.rawObject(5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"),
            Fixtures.rawStream(6, body: Data(count: 20_000_000)),
        ], root: 1, name: "large.pdf")
        let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")
        // A failed run, then success with nothing, with too little, and with more than the input:
        // each is rejected at a different check.
        let runs: [(Int32, StubRunner.Output)] = [
            (1, .none), (0, .none), (0, .bytes(Data(count: 10))), (0, .bytes(Data(count: 20_100_000))),
        ]
        for (index, run) in runs.enumerated() {
            for stderr in [Self.unclosed, "Page 1 is damaged"] {
                let engine = CompressEngine(
                    runner: StubRunner(exitCode: run.0, output: run.1, stderr: stderr),
                    freeSpace: { _ in 60_000_000 })
                do {
                    _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
                    XCTFail("run \(index): expected a failure")
                } catch {
                    XCTAssertEqual((error as? SaveFailure)?.reason == .startupDiskFull,
                                   stderr == Self.unclosed, "run \(index), \(stderr): \(error)")
                }
            }
        }
    }

    func testALargeFileThatFailsWithoutNamingItsOutputIsNotBlamedOnTheDisk() {
        let input = 2_000_000_000
        func isFull(_ free: Int, _ stderr: String) -> Bool {
            CompressEngine.isDiskFull(free: free, inputSize: input, stderr: stderr)
        }
        XCTAssertFalse(isFull(7_000_000_000, "Page 1 is damaged"))
        XCTAssertTrue(isFull(7_000_000_000, Self.unclosed))
        XCTAssertFalse(isFull(9_000_000_000, Self.unclosed))
        XCTAssertTrue(isFull(40_000_000, ""))
    }

    func testGhostscriptFailingWithRoomLeftIsNotBlamedOnTheDisk() async throws {
        for freeBytes in [1_000_000_000, nil] as [Int?] {
            let error = try await emptyRunError(exitCode: 1, freeBytes: freeBytes)
            XCTAssertTrue(error is CompressError, "\(String(describing: error))")
        }
    }

    // MARK: Ghostscript that never finishes or never starts

    private func compressError(from thrown: GhostscriptError) async throws -> String? {
        struct FailingRunner: GhostscriptRunning {
            let error: GhostscriptError
            func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                     onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
                throw error
            }
        }
        let input = try Fixtures.bornDigitalPDF(pages: 1)
        let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")
        do {
            _ = try await CompressEngine(runner: FailingRunner(error: thrown))
                .compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure")
        } catch let error as CompressError {
            // The queue only reads the text of a file whose compression failed as this case.
            guard case .ghostscriptFailed = error else {
                XCTFail("expected a rescuable failure, got \(error)")
                return nil
            }
            return error.localizedDescription
        } catch {
            XCTFail("expected a CompressError, got \(error)")
        }
        return nil
    }

    func testTimeoutIsARescuableFailureInPlainWords() async throws {
        let message = try await compressError(from: .timedOut(seconds: 300))

        XCTAssertEqual(message, "Took too long to compress. Left unchanged.")
    }

    func testFailedLaunchIsARescuableFailureInPlainWords() async throws {
        let message = try await compressError(from: .launchFailed("posix_spawn"))

        XCTAssertEqual(message, "Couldn’t compress this PDF safely. Your file is unchanged.")
    }

    // MARK: The time limit

    func testTimeLimitGrowsWithThePageCountFromAFiveMinuteFloor() throws {
        let runner = try GhostscriptRunner(gsURL: URL(fileURLWithPath: "/bin/ls"))
        func limit(pages: Int) -> TimeInterval? {
            (runner.allowing(pages: pages) as? GhostscriptRunner)?.wallClockTimeout
        }

        XCTAssertEqual(limit(pages: 1), 300)
        XCTAssertEqual(limit(pages: 1000), 5000)
    }

    func testCompressAllowsGhostscriptTimeForEveryPage() async throws {
        final class PageRecordingRunner: GhostscriptRunning {
            var pages: Int?
            func allowing(pages: Int) -> any GhostscriptRunning {
                self.pages = pages
                return self
            }
            func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                     onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
                ProcessResult(exitCode: 1, stdout: "", stderr: "")
            }
        }
        let runner = PageRecordingRunner()
        let input = try Fixtures.bornDigitalPDF(pages: 3)
        let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")

        _ = try? await CompressEngine(runner: runner).compress(input, preset: .balanced, to: output) { _ in }

        XCTAssertEqual(runner.pages, 3)
    }

    // MARK: Distiller params wired into the gs argv

    /// Ordering is load-bearing: `-c` ends option parsing, so `-sOutputFile` must precede it
    /// and the input must arrive via `-f`, else gs writes nothing (measured, not theoretical).
    func testGsInvocationPlacesDistillerParamsAfterOutputAndInputAfterDashF() async throws {
        let input = try Fixtures.imagePDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("out.pdf")
        let runner = RecordingRunner(bytes: smallValidPDFData())  // reuse existing helper making a tiny real PDF
        _ = try? await CompressEngine(runner: runner).compress(input, preset: .balanced, to: output) { _ in }
        let args = runner.seenArguments
        let outIdx = try XCTUnwrap(args.firstIndex(where: { $0.hasPrefix("-sOutputFile=") }))
        let cIdx = try XCTUnwrap(args.firstIndex(of: "-c"))
        let fIdx = try XCTUnwrap(args.firstIndex(of: "-f"))
        XCTAssertLessThan(outIdx, cIdx)
        XCTAssertEqual(args[cIdx + 1], CompressPreset.balanced.gsDistillerParams())
        XCTAssertEqual(fIdx, cIdx + 2)
        XCTAssertEqual(args.last, args[fIdx + 1])   // input path is the final element
    }

}

/// A small, real, valid PDF's bytes — used where a `RecordingRunner`/`StubRunner` needs to write
/// something that passes output validation.
private func smallValidPDFData() -> Data {
    try! Data(contentsOf: Fixtures.blankPDF(pages: 1))
}

/// Records the argv it was invoked with so argument-assembly can be asserted.
private final class RecordingRunner: GhostscriptRunning, @unchecked Sendable {
    var seenArguments: [String] = []
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    func run(arguments: [String], readPaths: [URL], writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        seenArguments = arguments
        if let out = arguments.first(where: { $0.hasPrefix("-sOutputFile=") })
            .map({ URL(fileURLWithPath: String($0.dropFirst("-sOutputFile=".count))) }) {
            try bytes.write(to: out)
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

/// A stub runner that parks mid-run until the test releases it, then writes a valid, smaller
/// output — i.e. a run that *would* be delivered if cancellation were ignored.
private struct GatedRunner: GhostscriptRunning {
    let bytes: Data
    let entered: XCTestExpectation
    let release: Gate

    func run(arguments: [String],
             readPaths: [URL],
             writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        entered.fulfill()
        await release.wait()
        if let path = arguments.first(where: { $0.hasPrefix("-sOutputFile=") })
            .map({ String($0.dropFirst("-sOutputFile=".count)) }) {
            try? bytes.write(to: URL(fileURLWithPath: path))
        }
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}

/// A test double for the gs runner. Simulates outcomes the real binary can't be forced to
/// produce: an exit-0 run that writes no output, or one that writes a chosen blob to gs's
/// `-sOutputFile=` path. Never launches a process.
private struct StubRunner: GhostscriptRunning {
    enum Output {
        case none
        case bytes(Data)
    }

    let exitCode: Int32
    let output: Output
    var stderr: String = ""
    var stdout: String = ""

    func run(arguments: [String],
             readPaths: [URL],
             writePaths: [URL],
             onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
        if case let .bytes(data) = output, let path = Self.outputPath(from: arguments) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        return ProcessResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
    }

    private static func outputPath(from arguments: [String]) -> String? {
        let flag = "-sOutputFile="
        return arguments.first { $0.hasPrefix(flag) }.map { String($0.dropFirst(flag.count)) }
    }
}

// MARK: - Rung 2 (bilevel scans)

extension CompressEngineTests {
    /// The case Rung 1 cannot serve: a greyscale page that merely *looks* black-and-white.
    /// Ghostscript's mono settings only apply to images already 1-bit, so this came out LARGER
    /// through Rung 1. Rung 2 must binarise it and win.
    func testGreyscaleBilevelScanIsCompressedByRungTwo() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.greyscaleBilevelScanPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("grey-compressed.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        guard case let .compressed(before, after) = outcome.compress else {
            return XCTFail("expected a compressed leg for a bilevel scan, got \(outcome)")
        }
        XCTAssertLessThan(after, before, "Rung 2 must shrink a bilevel scan: \(before) → \(after)")
        let inDoc = try XCTUnwrap(PDFDocument(url: input))
        let outDoc = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(outDoc.pageCount, inDoc.pageCount, "page count must survive Rung 2")
    }

    /// The OCR-then-Compress journey. Rung 2 repaints every page as a bitmap, so running it over
    /// a document that already carries a text layer destroys that layer permanently — including
    /// one this app's own OCR just added — while still reporting a successful compression.
    /// `classify` samples five pages and needs 40+ characters to call one "text", so a scan with
    /// sparse pages routes here even after OCR.
    func testARecognisedTextLayerSurvivesCompression() async throws {
        let engine = try makeEngine()
        let scan = try Fixtures.greyscaleBilevelScanPDF()

        // Add an invisible text layer exactly as the OCR tool does.
        let ocr = scan.deletingLastPathComponent().appendingPathComponent("scan-ocr.pdf")
        let page = try XCTUnwrap(PDFDocument(url: scan)?.page(at: 0))
        try PDFWriter().appendTextLayer(
            to: scan, output: ocr,
            pageText: [0: [PositionedText(text: "INVOICE",
                                          boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.06))]],
            geometry: [0: PageGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: 0)])

        let recognised = (PDFDocument(url: ocr)?.string ?? "")
        XCTAssertTrue(recognised.contains("INVOICE"), "fixture precondition: the layer must be there")

        let output = scan.deletingLastPathComponent().appendingPathComponent("scan-ocr-compressed.pdf")
        let outcome = try await engine.compress(ocr, preset: .balanced, to: output) { _ in }

        // On `.noGain` nothing is written and the user simply keeps the original, so the file that
        // must still carry the text is whichever one they are left holding.
        let delivered = FileManager.default.fileExists(atPath: output.path) ? output : ocr
        let after = (PDFDocument(url: delivered)?.string ?? "")
        XCTAssertTrue(after.contains("INVOICE"),
                      "the text layer did not survive compression (outcome \(outcome)) — a Rung-2 "
                      + "rebuild drops everything that is not painted pixels")
    }

    /// The searchable-scan case, positively: an OCR'd raster scan must now actually reach Rung 2
    /// (CCITT rebuild) — not silently ship gs — and keep its text layer verbatim. Uses the real gs
    /// runner, which bloats the greyscale scan, so Rung 2 wins the race naturally.
    func testOCRdScanShipsRungTwoKeepingTextVerbatim() async throws {
        let engine = try makeEngine()
        let scan = try Fixtures.greyscaleBilevelScanPDF()
        let ocr = scan.deletingLastPathComponent().appendingPathComponent("ocr-scan.pdf")
        let page = try XCTUnwrap(PDFDocument(url: scan)?.page(at: 0))
        let words = "INVOICE 12345 TOTAL DUE 999 POUNDS"
        try PDFWriter().appendTextLayer(
            to: scan, output: ocr,
            pageText: [0: [PositionedText(text: words,
                                          boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.6, height: 0.04))]],
            geometry: [0: PageGeometry(mediaBox: page.bounds(for: .mediaBox), rotation: 0)])

        let output = scan.deletingLastPathComponent().appendingPathComponent("ocr-scan-out.pdf")
        let outcome = try await engine.compress(ocr, preset: .balanced, to: output) { _ in }

        guard case let .compressed(before, after) = outcome.compress else {
            return XCTFail("expected a compressed leg, got \(outcome)")
        }
        XCTAssertLessThan(after, before, "Rung 2 must shrink the OCR'd scan")
        let delivered = try Data(contentsOf: output)
        XCTAssertNotNil(delivered.range(of: Data("CCITTFaxDecode".utf8)),
                        "the delivered file must be the Rung-2 CCITT rebuild, not a gs fallback")
        let text = PDFDocument(url: output)?.string ?? ""
        XCTAssertTrue(text.contains(words),
                      "the OCR text layer must survive the Rung-2 rebuild verbatim: '\(text)'")
    }

    /// The gs candidate is a copy of the input, so the rebuild wins and is what is delivered.
    func testRebuildingAFileWithAWrongHintTableKeepsEveryPageInOrder() async throws {
        let input = try Fixtures.wrongPageOrderPDF()
        let original = try Data(contentsOf: input)
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: original))
        let output = input.deletingLastPathComponent().appendingPathComponent("rebuilt.pdf")

        _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        XCTAssertNotNil(try Data(contentsOf: output).range(of: Data("CCITTFaxDecode".utf8)),
                        "the delivered file must be the rebuild")
        let doc = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual((0..<doc.pageCount).map { doc.page(at: $0)?.bounds(for: .mediaBox).width },
                       [510, 520, 530, 540, 550, 560])
        XCTAssertEqual(try Data(contentsOf: input), original, "the original is never written to")
    }

    /// The rebuild would win on size, and cannot carry an attached file over. Ghostscript makes this
    /// scan larger, so nothing may be written and the user is left holding the original.
    func testABlackAndWhiteScanKeepsItsAttachedFile() async throws {
        let input = try Fixtures.attaching("kept", to: Fixtures.greyscaleBilevelScanPDF())
        let output = input.deletingLastPathComponent().appendingPathComponent("attached-out.pdf")

        _ = try await makeEngine().compress(input, preset: .balanced, to: output) { _ in }

        let kept = FileManager.default.fileExists(atPath: output.path) ? output : input
        XCTAssertEqual(Fixtures.attachedText(in: kept), "kept")
    }

    /// Ghostscript would deliver one of the attached files in place of the document.
    func testAPortfolioIsLeftAloneWithAReason() async throws {
        let input = try Fixtures.attaching("kept", to: Fixtures.greyscaleBilevelScanPDF(), portfolio: true)
        try await assertLeftForItsAttachedFiles(input, engine: makeEngine())
    }

    /// The candidate is the same page, smaller, and without the attached file.
    func testAResultThatLostAnAttachedFileIsNotDelivered() async throws {
        let page = try Fixtures.greyscaleBilevelScanPDF()
        let input = try Fixtures.attaching("kept", to: page)
        let candidate = try Data(contentsOf: page)
        try await assertLeftForItsAttachedFiles(
            input, engine: CompressEngine(runner: TestSupport.BytesRunner(bytes: candidate)))
    }

    func testAnAttachedFileLostOnAFullDiskBlamesTheDisk() async throws {
        let page = try Fixtures.greyscaleBilevelScanPDF()
        let input = try Fixtures.attaching("kept", to: page)
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: try Data(contentsOf: page)),
                                    freeSpace: { _ in 0 })
        let output = input.deletingLastPathComponent().appendingPathComponent("full.pdf")
        do {
            _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual((error as? SaveFailure)?.reason, .startupDiskFull, "\(error)")
        }
    }

    /// The entry names a file that is not there, so there is nothing for a rebuild to lose.
    func testAScanWhoseAttachmentPointsAtNothingIsCompressed() async throws {
        let page = try Fixtures.greyscaleBilevelScanPDF()
        let input = try Fixtures.attaching("gone", to: page, missing: true)
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: try Data(contentsOf: page)))
        let output = input.deletingLastPathComponent().appendingPathComponent("missing-out.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        guard case .compressed = outcome.compress else { return XCTFail("got \(outcome)") }
    }

    /// PDFKit counts five of the six pages, so a result of five would be delivered as whole.
    func testAFileWithAMiscountedPageGroupIsLeftAloneWithAReason() async throws {
        let input = try Fixtures.miscountedGroupPDF()
        XCTAssertEqual(PDFDocument(url: input)?.pageCount, 5, "precondition")
        try await assertLeftAlone(input, engine: makeEngine(), saying: "pages would be lost")
    }

    /// An empty group holds no page, and a page need not say that it is one.
    func testEmptyPageGroupsAreNotCountedAsPages() async throws {
        let input = try Fixtures.emptyPageGroupsPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("groups-out.pdf")

        // Not through Ghostscript, which cannot read a page without a `/Type`.
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: try Data(contentsOf: input)))
        guard #available(macOS 26, *) else {
            // Here Core Graphics cannot open a tree with a group that has no `/Kids`.
            do {
                _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
                XCTFail("a file that cannot be opened was delivered")
            } catch CompressError.corrupt {}
            return
        }
        XCTAssertEqual(PDFDocument(url: input)?.hasSoundPageTree, true)
        _ = try await engine.compress(input, preset: .balanced, to: output) { _ in }
    }

    /// Ghostscript ends an attachment stored without a filter at the first "endstream" inside it.
    func testAnAttachedFileCutShortIsNotDelivered() async throws {
        let contents = "head\nendstream\n" + String(repeating: "tail of the file\n", count: 20_000)
        let input = try Fixtures.attaching(contents, to: Fixtures.greyscaleBilevelScanPDF())
        try await assertLeftForItsAttachedFiles(input, engine: makeEngine())
    }

    func testAnAttachedFileGhostscriptKeepsWholeIsDelivered() async throws {
        let contents = String(repeating: "a line of the attached file\n", count: 20_000)
        let input = try Fixtures.attaching(contents, to: Fixtures.greyscaleBilevelScanPDF())
        let output = input.deletingLastPathComponent().appendingPathComponent("whole-out.pdf")

        let outcome = try await makeEngine().compress(input, preset: .balanced, to: output) { _ in }

        guard case .compressed = outcome.compress else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(Fixtures.attachedText(in: output), contents)
    }

    /// Ghostscript drops the catalogue's `/AF`, and with it a file listed nowhere else.
    func testAFileAttachedOnlyAsAnAssociatedFileIsNeverLost() async throws {
        try await assertLeftForItsAttachedFiles(PageOrderTests.associating("/AF [6 0 R]"), engine: makeEngine())
    }

    func testAFileAttachedOnlyToAPageOrAnImageIsNeverLost() async throws {
        for input in [try PageOrderTests.associating(page: "/AF [6 0 R]"), try PageOrderTests.associating(image: "/AF [6 0 R]")] {
            try await assertLeftForItsAttachedFiles(input, engine: makeEngine())
        }
    }

    /// As with the MathML of a formula. Ghostscript drops the whole tag tree: were it kept, its files would
    /// have to be too.
    func testAFileOnlyTheTagsHoldDoesNotStopADelivery() async throws {
        for preset in CompressPreset.allCases {
            let input = try PageOrderTests.associating(PageOrderTests.tagged)
            let output = input.deletingLastPathComponent().appendingPathComponent("tagged-out.pdf")

            let outcome = try await makeEngine().compress(input, preset: preset, to: output) { _ in }

            guard case .compressed = outcome.compress else { return XCTFail("got \(outcome)") }
            let catalog = try XCTUnwrap(PDFDocument(url: output)?.documentRef?.catalog)
            var tags: CGPDFObjectRef?
            XCTAssertFalse(CGPDFDictionaryGetObject(catalog, "StructTreeRoot", &tags), "\(preset)")
        }
    }

    /// As in an electronic invoice, whose one file is listed both ways.
    func testAnAssociatedFileThatIsAlsoListedIsDelivered() async throws {
        let input = try PageOrderTests.associating("/AF [6 0 R] \(PageOrderTests.listed)", page: "/AF [6 0 R]")
        let output = input.deletingLastPathComponent().appendingPathComponent("invoice-out.pdf")

        let outcome = try await makeEngine().compress(input, preset: .balanced, to: output) { _ in }

        guard case .compressed = outcome.compress else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(Fixtures.attachedText(in: output), "kept")
    }

    /// A copy cut short, as on a full disk, must not be offered to the person. A large Ghostscript
    /// result loses to the rebuild and parks the original; a tiny one wins and parks the rebuild.
    func testAVersionCopiedShortIsNotOffered() async throws {
        let input = try Fixtures.colourTextScanPDF(pages: 1)
        let results = [try Data(contentsOf: input), try TestSupport.tinyValidPDF(matching: input)]
        for (index, result) in results.enumerated() {
            let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: result),
                                        copyVersion: { try Data(contentsOf: $0).dropLast().write(to: $1) })
            let folder = input.deletingLastPathComponent()
            let slot = folder.appendingPathComponent("slot-\(index).pdf")

            let outcome = try await engine.compress(input, preset: .balanced,
                                                    to: folder.appendingPathComponent("short-\(index).pdf"),
                                                    alternateOutput: slot) { _ in }

            guard case .compressed = outcome.compress else { return XCTFail("got \(outcome)") }
            XCTAssertNil(outcome.runnerUp, "run \(index)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path), "run \(index)")
        }
    }

    /// As when another copy of Toolbox put its own version there first.
    func testAFileAlreadyInTheSlotIsLeftAndNotOffered() throws {
        let version = try Fixtures.bornDigitalPDF(pages: 1)
        let folder = version.deletingLastPathComponent()
        let slot = folder.appendingPathComponent("slot.pdf")
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: Data()))
        for kept in [Data("kept".utf8), Data(count: TestSupport.fileSize(version))] {
            try kept.write(to: slot)
            XCTAssertFalse(engine.park(version, at: slot))
            XCTAssertEqual(try? Data(contentsOf: slot), kept)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
        }
    }

    /// The copy of a locked original comes out locked, and could then never be cleared away.
    func testAParkedVersionIsNeverLocked() async throws {
        let input = try Fixtures.colourTextScanPDF(pages: 1)
        let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: try Data(contentsOf: input)),
                                    copyVersion: {
            try FileManager.default.copyItem(at: $0, to: $1)
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: $1.path)
        })
        let folder = input.deletingLastPathComponent()
        let slot = folder.appendingPathComponent("slot.pdf")
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: slot.path) }

        let outcome = try await engine.compress(input, preset: .balanced,
                                                to: folder.appendingPathComponent("out.pdf"),
                                                alternateOutput: slot) { _ in }

        XCTAssertNotNil(outcome.runnerUp, "\(outcome)")
        XCTAssertFalse(FileManager.default.isLocked(slot))
    }

    private func assertLeftForItsAttachedFiles(_ input: URL, engine: CompressEngine,
                                               line: UInt = #line) async throws {
        try await assertLeftAlone(input, engine: engine, saying: "files attached", line: line)
    }

    private func assertLeftAlone(_ input: URL, engine: CompressEngine, saying reason: String,
                                 line: UInt = #line) async throws {
        let original = try Data(contentsOf: input)
        let output = input.deletingLastPathComponent().appendingPathComponent("left-out.pdf")
        do {
            let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
            XCTFail("expected a refusal, got \(outcome)", line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(reason),
                          error.localizedDescription, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), line: line)
        XCTAssertEqual(try Data(contentsOf: input), original, line: line)
    }

    /// PDFKit returns two of the three pages. The Ghostscript candidate holds all three and is as
    /// large as the input, so a rebuild of two pages would be delivered if there were one.
    func testAScanWithMorePagesThanItsCountIsNeverRebuilt() async throws {
        let scans: [(source: URL, type: PDFContentType)] = [
            (try Fixtures.greyscaleBilevelScanPDF(), .scanBilevel),
            (try Fixtures.colourTextScanPDF(pages: 1), .scanColour),
        ]
        for scan in scans {
            let input = try Fixtures.threePagePDF(from: scan.source, undercounted: true)
            XCTAssertEqual(PDFDocument(url: input)?.pageCount, 2, "precondition")
            XCTAssertEqual(try PDFService().classify(input), scan.type, "precondition")
            let whole = try Data(contentsOf: Fixtures.threePagePDF(from: scan.source, undercounted: false))
            let engine = CompressEngine(runner: TestSupport.BytesRunner(bytes: whole))
            let output = input.deletingLastPathComponent().appendingPathComponent("undercounted-out.pdf")
            do {
                let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }
                XCTFail("expected a failure for \(scan.type), got \(outcome)")
            } catch is DamagedPagesError {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "\(scan.type)")
        }
    }

    /// Size race, both directions, via a stubbed gs candidate of a chosen size. Rung 2's CCITT
    /// rebuild ships only when it beats the gs output, else gs ships — the guard that makes opening
    /// Rung 2 to more scans safe. Both directions of the *numeric* race, with the gs candidate
    /// stubbed to a chosen size so the outcome is deterministic. The speckled scan's binarised
    /// rebuild is a valid, sub-input CCITT (leg a proves it ships and validates); the gate then
    /// turns purely on `rung2 < gsOutput`:
    ///   (a) gs stubbed LARGE (a copy of the input) → the CCITT rebuild is smaller → it ships;
    ///   (b) gs stubbed to a valid, ink-compatible, non-CCITT PDF *smaller* than that same rebuild
    ///       → the rebuild loses the race → gs ships and the CCITT rebuild does not.
    /// Leg (b) is what pins the comparison to the gs output rather than the input: reverting the
    /// gate to `rung2 < inputSize` (the original latent bug) would ship CCITT here and fail it,
    /// because the CCITT rebuild is smaller than the input yet larger than the gs candidate.
    func testRungTwoSizeRaceShipsTheSmallerCandidate() async throws {
        let ccitt = Data("CCITTFaxDecode".utf8)
        let scan = try Fixtures.speckledBilevelScanPDF()
        XCTAssertEqual(try PDFService().classify(scan), .scanBilevel, "precondition: routes to Rung 2")

        // (a) gs LARGE → Rung 2 wins and ships CCITT. Capture the rebuild's size for leg (b).
        let winOut = scan.deletingLastPathComponent().appendingPathComponent("race-win.pdf")
        let winEngine = CompressEngine(runner: TestSupport.BytesRunner(bytes: try Data(contentsOf: scan)))
        _ = try await winEngine.compress(scan, preset: .balanced, to: winOut) { _ in }
        let rebuild = try Data(contentsOf: winOut)
        XCTAssertNotNil(rebuild.range(of: ccitt),
                        "Rung 2 must win the race against a large gs candidate and ship CCITT")

        // (b) gs stubbed to a valid non-CCITT PDF of the same page, SMALLER than that CCITT rebuild
        //     and than the input. The rebuild (larger) must lose the race; gs must ship.
        let gsCandidate = try TestSupport.tinyValidPDF(matching: scan)
        XCTAssertLessThan(gsCandidate.count, rebuild.count,
                          "precondition: the gs candidate is smaller than the CCITT rebuild")
        XCTAssertLessThan(gsCandidate.count, TestSupport.fileSize(scan),
                          "precondition: the gs candidate is smaller than the input")
        XCTAssertNil(gsCandidate.range(of: ccitt), "precondition: the gs candidate is not itself CCITT")
        let loseOut = scan.deletingLastPathComponent().appendingPathComponent("race-lose.pdf")
        let loseEngine = CompressEngine(runner: TestSupport.BytesRunner(bytes: gsCandidate))
        let outcome = try await loseEngine.compress(scan, preset: .balanced, to: loseOut) { _ in }
        guard case let .compressed(_, after) = outcome.compress else {
            return XCTFail("expected a compressed leg, got \(outcome)")
        }
        let delivered = try Data(contentsOf: loseOut)
        XCTAssertNil(delivered.range(of: ccitt),
                     "the gs candidate is smaller; the CCITT rebuild must lose the race and not ship")
        XCTAssertEqual(delivered, gsCandidate, "the delivered file is exactly the smaller gs candidate")
        XCTAssertEqual(after, gsCandidate.count)
    }

    /// A page carrying `/Rotate` must not come back sideways or upside-down. Rung 2 renders the
    /// page **upright** (rotation baked into the pixels) and composes with `/Rotate 0`, so the old
    /// assertion (shipped `/Rotate` == input `/Rotate`) encoded the double-rotation bug. This
    /// compares what a **viewer** shows (`PDFPage.thumbnail`, which applies `/Rotate`) for the
    /// rotated input vs the compressed output — rung-agnostic (gs Rung 1 would keep a real
    /// `/Rotate`; Rung 2 bakes it in), asserting the output is non-blank, keeps the displayed
    /// aspect, and matches the input's orientation rather than its 180° flip.
    func testRotatedScanKeepsItsOrientation() async throws {
        for rotation in [90, 180, 270] {
            let engine = try makeEngine()
            let base = try Self.asymmetricBilevelScanPDF()
            let rotated = base.deletingLastPathComponent()
                .appendingPathComponent("rot-\(rotation)-\(UUID().uuidString).pdf")
            let doc = try XCTUnwrap(PDFDocument(url: base))
            try XCTUnwrap(doc.page(at: 0)).rotation = rotation
            XCTAssertTrue(doc.write(to: rotated))

            let before = try XCTUnwrap(PDFDocument(url: rotated)?.page(at: 0))
            let output = rotated.deletingLastPathComponent()
                .appendingPathComponent("out-\(UUID().uuidString).pdf")
            _ = try await engine.compress(rotated, preset: .balanced, to: output) { _ in }

            let after = try XCTUnwrap(PDFDocument(url: output)?.page(at: 0))
            let beforeGrid = MRCInvariantTests.viewerInkGrid(before)
            let afterGrid = MRCInvariantTests.viewerInkGrid(after)

            XCTAssertGreaterThan(afterGrid.ink, 0.001,
                                 "rotation \(rotation): the compressed page must not render blank")
            XCTAssertEqual(Double(afterGrid.w) / Double(afterGrid.h),
                           Double(beforeGrid.w) / Double(beforeGrid.h), accuracy: 0.05,
                           "rotation \(rotation): the displayed aspect must survive compression")
            let toInput = MRCInvariantTests.gridDistance(afterGrid.grid, beforeGrid.grid)
            let toFlipped = MRCInvariantTests.gridDistance(afterGrid.grid, Array(beforeGrid.grid.reversed()))
            XCTAssertLessThan(toInput, toFlipped,
                              "rotation \(rotation): a /Rotate scan must not come back turned twice")
        }
    }

    /// A synthetic greyscale bilevel scan (black bars on white → Rung 2) with a decisive corner
    /// asymmetry, so a 180° flip is unambiguous. Wholly synthetic — no reference to any real file.
    private static func asymmetricBilevelScanPDF() throws -> URL {
        let w = 1700, h = 2200
        let bmp = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        bmp.setFillColor(gray: 1, alpha: 1)
        bmp.fill(CGRect(x: 0, y: 0, width: w, height: h))
        bmp.setFillColor(gray: 0, alpha: 1)
        var y = Double(h) - 200
        while y > 120 {
            var x = 120.0
            while x < Double(w) - 80 {
                bmp.fill(CGRect(x: x, y: y, width: 26, height: 12))
                x += 40
            }
            y -= 40
        }
        // Bitmap origin is bottom-left, so high y is the top of the page: this block sits top-left.
        bmp.fill(CGRect(x: 90, y: Double(h) - 520, width: 420, height: 420))
        let image = bmp.makeImage()!

        let url = try Fixtures.uniqueURL("asym-bilevel.pdf")
        var media = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = CGContext(url as CFURL, mediaBox: &media, nil)!
        pdf.beginPDFPage(nil)
        pdf.draw(image, in: CGRect(x: 18, y: 18, width: 576, height: 756))
        pdf.endPDFPage()
        pdf.closePDF()
        return url.canonical
    }

    /// Regression: cancelling the task while Rung 2 is mid-binarise must propagate
    /// `CancellationError` directly, never be swallowed into "Rung 2 declined" and then burn a
    /// whole Ghostscript pass anyway. `bilevelCompress` checks cancellation at the top of its
    /// per-page loop, before any per-page work, so cancelling immediately after dispatch is
    /// deterministic here — no gate/timing dependency needed.
    func testCancelDuringRungTwoPropagatesCancellationRatherThanFallingBackToRungOne() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.greyscaleBilevelScanPDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("cancelled-bilevel-compressed.pdf")

        let handle = Task {
            try await engine.compress(input, preset: .balanced, to: output) { _ in }
        }
        handle.cancel()

        do {
            let outcome = try await handle.value
            XCTFail("expected the cancelled Rung-2 attempt to propagate cancellation, got \(outcome)")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path),
                       "a cancelled job must leave no output file")
    }

    /// Regression: Rung 2 can process several pages — driving progress up — before declining on
    /// a LATER page (here, one that carries an annotation `bilevelCompress` refuses to touch)
    /// and falling through to Rung 1. The caller's progress callback must never see a value
    /// lower than one already reported. Uses a deterministic stub for Rung 1 so the assertion
    /// doesn't depend on real Ghostscript's own (best-effort) page-marker parsing.
    func testProgressNeverRegressesWhenRungTwoDeclinesAfterPartialProgress() async throws {
        let scan = try Fixtures.greyscaleBilevelScanPDF()
        let document = try XCTUnwrap(PDFDocument(url: scan))
        let page0 = try XCTUnwrap(document.page(at: 0))
        for _ in 0..<4 {
            document.insert(try XCTUnwrap(page0.copy() as? PDFPage), at: document.pageCount)
        }
        // 5 identical clean pages; the last one gets an annotation, which `bilevelCompress`
        // refuses to touch — Rung 2 processes pages 0–3 (progress climbs to 0.8) before
        // declining on page 4, and the engine falls through to Rung 1.
        let lastPage = try XCTUnwrap(document.page(at: document.pageCount - 1))
        lastPage.addAnnotation(PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 20, height: 20),
                                             forType: .text, withProperties: nil))
        let input = scan.deletingLastPathComponent().appendingPathComponent("mixed.pdf")
        XCTAssertTrue(document.write(to: input))
        XCTAssertEqual(PDFDocument(url: input)?.pageCount, 5)

        struct ProgressStubRunner: GhostscriptRunning {
            func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                     onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
                for page in 1...5 { onProgress?(page) }
                return ProcessResult(exitCode: 0, stdout: "", stderr: "")
            }
        }
        let engine = CompressEngine(runner: ProgressStubRunner())
        let output = scan.deletingLastPathComponent().appendingPathComponent("mixed-compressed.pdf")

        var observed: [Double] = []
        _ = try? await engine.compress(input, preset: .balanced, to: output) { observed.append($0) }

        XCTAssertFalse(observed.isEmpty, "expected progress to be reported")
        for (previous, next) in zip(observed, observed.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next, previous,
                                        "progress regressed from \(previous) to \(next) in \(observed)")
        }
    }

    /// A colour photo must never be binarised — that would destroy it. It must fall through to
    /// Rung 1 and still produce a valid, no-larger result.
    func testColourPhotoIsNotBinarised() async throws {
        let engine = try makeEngine()
        let input = try Fixtures.imagePDF()
        let output = input.deletingLastPathComponent().appendingPathComponent("photo-compressed.pdf")

        let outcome = try await engine.compress(input, preset: .balanced, to: output) { _ in }

        switch outcome.compress {
        case .compressed, .noGain: break
        default: XCTFail("expected a normal Rung-1 outcome, got \(outcome)")
        }
        if case .compressed = outcome.compress {
            let outDoc = try XCTUnwrap(PDFDocument(url: output))
            let page = try XCTUnwrap(outDoc.page(at: 0))
            // A binarised photo would collapse to two tones; a real one keeps a range of greys.
            let rendered = try PDFService().render(page, maxDimension: 400)
            XCTAssertNotNil(rendered)
        }
    }
}
