// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

/// Protected files through the bundled Ghostscript, in its sandbox.
final class LockedCompressTests: XCTestCase {
    private let password = LockedFixtures.password
    private let ownerPassword = LockedFixtures.ownerPassword
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try Fixtures.uniqueURL("work").canonical
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    func testEveryLockOpensWithEitherPasswordAndGoesBackOnWithTheOneTyped() async throws {
        for cipher in LockedFixtures.ciphers {
            let file = try LockedFixtures.pdf(cipher, flags: -1028)
            for (typed, other) in [(password, ownerPassword), (ownerPassword, password)] {
                let what = "\(cipher), \(typed)"
                let result = try await compressed(LockedPDF(opening: file, password: typed))

                let document = try XCTUnwrap(PDFDocument(url: result))
                XCTAssertTrue(document.isLocked, what)
                for wrong in ["", "madeup-pass-2", other] { XCTAssertFalse(document.unlock(withPassword: wrong), what) }
                XCTAssertTrue(document.unlock(withPassword: typed), what)
                XCTAssertEqual(document.permissionsStatus, typed == ownerPassword ? .owner : .user, what)
                XCTAssertEqual(texts(of: document), ["Page 1", "Page 2"], what)
                // The oldest lock ties moving pages to changes, which this one allows.
                XCTAssertEqual(try flags(in: result), [cipher == .rc4(bits: 40) ? "/P -4" : "/P -1028"], what)
            }
        }
    }

    func testTheLimitsComeOutToTheLastFlag() async throws {
        for flags: Int32 in [-1, -4, -2056, -3904, 4, 0] {
            let file = try LockedFixtures.pdf(.aes(bits: 256), flags: flags)
            let result = try await compressed(LockedPDF(opening: file, password: password))
            XCTAssertEqual(try self.flags(in: result), ["/P \(flags)"])
        }
    }

    func testAFileWithLimitsOnlyStillOpensForAnyoneWithTheSameLimits() async throws {
        for cipher in LockedFixtures.ciphers {
            let result = try await compressed(LockedPDF(opening: LockedFixtures.pdf(cipher, user: "", flags: -3904)))

            let document = try XCTUnwrap(PDFDocument(url: result))
            XCTAssertTrue(document.isEncrypted)
            XCTAssertFalse(document.isLocked)
            XCTAssertEqual(texts(of: document), ["Page 1", "Page 2"])
            for guess in ["", ownerPassword] { _ = document.unlock(withPassword: guess) }
            XCTAssertEqual(document.permissionsStatus, .user, "\(cipher): the limits can be lifted")
            XCTAssertEqual(try flags(in: result), ["/P -3904"])
        }
    }

    /// What the ordinary way makes has no lock, and a rebuild starts a new file.
    func testAFileWithLimitsOnlyIsRefusedByWhatWouldLoseThem() async throws {
        let output = folder.appendingPathComponent("out.pdf")
        do {
            _ = try await CompressEngine(runner: GhostscriptRunner()).compress(
                LockedFixtures.pdf(user: "", hasImage: true), preset: .balanced, to: output) { _ in }
            XCTFail("compressed")
        } catch CompressError.encrypted {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))

        let scan = try XCTUnwrap(PDFDocument(url: Fixtures.imagePDF()))
        let limited = folder.appendingPathComponent("limited.pdf")
        XCTAssertTrue(scan.write(to: limited, withOptions: [.ownerPasswordOption: ownerPassword]))
        XCTAssertTrue(try CompressEngine.canRebuildMRC(scan))
        XCTAssertFalse(try CompressEngine.canRebuildMRC(XCTUnwrap(PDFDocument(url: limited))))
    }

    func testPasswordsThatPostScriptCouldMisreadGoBackOnWhole() async throws {
        let long = "madeup-" + String(repeating: "abcdefgh", count: 4)
        let cases: [(LockedPDF.Lock.Cipher, String)] = [
            (.aes(bits: 256), #" made (up) \ %% <41> /x "#), (.aes(bits: 256), "madeup)"), (.aes(bits: 256), "madeup\\"),
            (.aes(bits: 256), String(long.prefix(31))), (.rc4(bits: 40), long), (.rc4(bits: 128), long), (.aes(bits: 128), long),
        ]
        for (cipher, password) in cases {
            let source = try LockedFixtures.pdf(cipher, user: password)
            let result = try await compressed(LockedPDF(opening: source, password: password))
            for tried in [password, String(password.dropLast()), String(password.prefix(32)), String(password.prefix(31))] {
                XCTAssertEqual(PDFDocument(url: result)?.unlock(withPassword: tried),
                               PDFDocument(url: source)?.unlock(withPassword: tried), "\(cipher), \(password), \(tried)")
            }
        }
    }

    func testAProtectedFileIsCompressedLikeAnyOther() async throws {
        let file = try LockedFixtures.pdf(.aes(bits: 128), hasImage: true)
        let runner = try AlteringRunner()
        var progress: [Double] = []
        let result = try await CompressEngine(runner: runner).compress(
            LockedPDF(opening: file, password: password), preset: .smallestSize, in: folder) { progress.append($0) }

        XCTAssertEqual(progress, [0.5, 1])
        let preset = CompressPreset.smallestSize
        XCTAssertEqual(runner.arguments, preset.gsArguments()
            + ["-sOutputFile=\(result.path)", "-c", preset.gsDistillerParams(), "-f", "-"])
        XCTAssertLessThan(TestSupport.fileSize(result) * 4, TestSupport.fileSize(file), "the image is as large as before")
    }

    func testAResultCanBeCompressedAgainAlsoOnceUpdated() async throws {
        let result = try await compressed(LockedPDF(opening: LockedFixtures.pdf(), password: password))
        for file in [result, try LockedFixtures.adding([(60, "(more)")], to: result)] {
            XCTAssertNoThrow(try LockedPDF(opening: file, password: password).script())
        }
    }

    func testALockedFileKeepsItsLanguageAndHowItIsShown() async throws {
        // Written unencrypted into a locked file, the language reads as other bytes: those must come out.
        let file = try LockedFixtures.adding(
            [(1, "<< /Type /Catalog /Pages 2 0 R /Lang (en-GB) /ViewerPreferences "
                + "<< /DisplayDocTitle true /Direction /R2L /NumCopies 9 >> /Own true >>")],
            to: LockedFixtures.pdf())
        let source = try LockedPDF(opening: file, password: password)
        let language = try XCTUnwrap(source.document.declaredLanguage)
        XCTAssertEqual(language.count, 5, "precondition")

        let result = try await compressed(source)

        XCTAssertNoThrow(try source.check(result))
        let document = try LockedPDF(opening: result, password: password).document
        XCTAssertEqual(document.declaredLanguage, language)
        XCTAssertEqual(document.declaredPreferences, ["DisplayDocTitle": "true", "Direction": "R2L"])
        XCTAssertEqual(texts(of: document), ["Page 1", "Page 2"])
    }

    /// Ghostscript would put an attached file in the portfolio's place, and count the pages anew.
    func testAFileThatWouldLoseAPartIsRefusedBeforeGhostscriptRuns() async throws {
        let undercounted = try LockedFixtures.adding([(2, "<< /Type /Pages /Kids [5 0 R 7 0 R] /Count 1 >>")],
                                                     to: LockedFixtures.pdf())
        XCTAssertEqual(try LockedPDF(opening: undercounted, password: password).document.pageCount, 1, "precondition")
        try await assertRefused(undercounted) { $0 is DamagedPagesError }
        try await assertRefused(LockedFixtures.attaching("kept", to: LockedFixtures.pdf(), portfolio: true)) {
            $0 is AttachedFilesError
        }
    }

    /// Ghostscript takes a colon for the end of a path.
    func testOnlyACopyWithItsFixedNameIsTaken() async throws {
        let named = folder.appendingPathComponent("a:b.pdf")
        try FileManager.default.copyItem(at: LockedFixtures.pdf(), to: named)
        try await assertRefused(named) { $0 is CompressError }
    }

    // MARK: - The password stays inside

    func testOthersOnThisMacCannotSeeThePassword() async throws {
        let (ticks, tick) = AsyncStream<Void>.makeStream()
        // The whole pass, and then no end.
        let runner = try AlteringRunner(onPage: { if $0 == 99 { tick.yield() } }) { $0 + "(Page 99) = flush {} loop\n" }
        let source = try LockedPDF(opening: LockedFixtures.pdf(), password: password)
        let folder = try XCTUnwrap(folder)
        let run = Task {
            defer { tick.finish() }
            return try await CompressEngine(runner: runner).compress(source, preset: .balanced, in: folder) { _ in }
        }
        var commandLines: [String] = []
        var written: [Data] = []
        for await _ in ticks {
            commandLines = childCommandLines()
            let temporary = FileManager.default.temporaryDirectory
            for name in try FileManager.default.contentsOfDirectory(atPath: temporary.path) where name.hasPrefix("toolbox-gs-") {
                written += files(in: temporary.appendingPathComponent(name))
            }
            written += files(in: folder)
            run.cancel()
            break
        }

        let gs = try XCTUnwrap(commandLines.first { $0.contains("-sDEVICE=pdfwrite") }, "gs was not seen running")
        XCTAssertTrue(gs.contains("TMPDIR="), "its environment was not seen")
        XCTAssertFalse(written.isEmpty)
        for secret in secrets {
            for line in commandLines { XCTAssertFalse(line.contains(secret), line) }
            for data in written { XCTAssertNil(data.range(of: Data(secret.utf8))) }
        }
        do {
            _ = try await run.value
            XCTFail("not cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// The first makes Ghostscript fail, and repeat both passwords. After the second it reports success,
    /// with a file of no pages.
    func testAFailedPassSaysNothingOfThePasswordAndLeavesNoFile() async throws {
        let failures: [(what: String, reportsSuccess: Bool, script: (String) -> String)] = [
            ("a lock it cannot write", false, { $0.replacingOccurrences(of: "/EncryptionR 3", with: "/EncryptionR 4") }),
            ("a wrong password", true, { $0.replacingOccurrences(of: "/PDFPassword <", with: "/PDFPassword <41") }),
        ]
        for (what, reportsSuccess, script) in failures {
            let runner = try AlteringRunner(script: script)
            do {
                _ = try await CompressEngine(runner: runner).compress(
                    LockedPDF(opening: LockedFixtures.pdf(), password: password), preset: .balanced, in: folder) { _ in }
                XCTFail("\(what) went unnoticed")
            } catch {
                let result = try XCTUnwrap(runner.result, what)
                XCTAssertEqual(result.exitCode == 0, reportsSuccess, what)
                let said = [String(reflecting: error), error.localizedDescription, "\((error as NSError).userInfo)",
                            result.stdout, result.stderr]
                for text in said { for secret in secrets { XCTAssertFalse(text.contains(secret), "\(what): \(text)") } }
                XCTAssertEqual(error.localizedDescription, CompressError.validationFailed.localizedDescription, what)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], what)
        }
    }

    // MARK: - Later additions

    /// So that something can be appended without decrypting an object stream to find the pages.
    func testPagesCanBeLeftWhereTheyAreFoundWithoutThePassword() async throws {
        let source = try LockedPDF(opening: LockedFixtures.pdf(), password: password)
        let output = folder.appendingPathComponent("flat.pdf")
        _ = try await GhostscriptRunner().run(
            arguments: CompressPreset.balanced.gsArguments()
                + ["-dWriteObjStms=false", "-dWriteXRefStm=false", "-sOutputFile=\(output.path)", "-f", "-"],
            script: source.script(), readPaths: [source.url, output], writePaths: [folder])

        XCTAssertNoThrow(try source.check(output))
        XCTAssertEqual(try matches(#"/Type ?/Page\b"#, in: output).count, 2)
        XCTAssertEqual(try matches("/ObjStm", in: output), [])
        XCTAssertEqual(try matches("\ntrailer", in: output).count, 1)
    }

    // MARK: - Helpers

    /// The bundled Ghostscript, given another script than it was meant to have.
    private final class AlteringRunner: GhostscriptRunning, @unchecked Sendable {
        private let runner: GhostscriptRunner
        private let onPage: (Int) -> Void
        private let alter: (String) -> String
        private(set) var arguments: [String] = []
        private(set) var result: ProcessResult?

        init(onPage: @escaping (Int) -> Void = { _ in }, script: @escaping (String) -> String = { $0 }) throws {
            runner = try GhostscriptRunner()
            self.onPage = onPage
            alter = script
        }

        func run(arguments: [String], readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            throw GhostscriptError.launchFailed("no script")
        }

        func run(arguments: [String], script: Data, readPaths: [URL], writePaths: [URL],
                 onProgress: ((Int) -> Void)?) async throws -> ProcessResult {
            self.arguments = arguments
            let before = String(decoding: script, as: UTF8.self)
            let onPage = onPage
            let result = try await runner.run(arguments: arguments, script: Data(alter(before).utf8),
                                              readPaths: readPaths, writePaths: writePaths) { page in
                onPage(page)
                onProgress?(page)
            }
            self.result = result
            return result
        }
    }

    private func assertRefused(_ file: URL, line: UInt = #line, as expected: (Error) -> Bool) async throws {
        let runner = try AlteringRunner()
        do {
            _ = try await CompressEngine(runner: runner).compress(
                LockedPDF(opening: file, password: password), preset: .balanced, in: folder) { _ in }
            XCTFail("not refused", line: line)
        } catch {
            XCTAssertTrue(expected(error), "\(error)", line: line)
        }
        XCTAssertEqual(runner.arguments, [], "Ghostscript ran", line: line)
    }

    private func compressed(_ source: LockedPDF) async throws -> URL {
        try await CompressEngine(runner: GhostscriptRunner()).compress(source, preset: .balanced, in: folder) { _ in }
    }

    private var secrets: [String] {
        let hex = password.utf8.map { String(format: "%02x", $0) }.joined()
        return [password, hex, hex.uppercased()]
    }

    private func texts(of document: PDFDocument) -> [String] {
        (0..<document.pageCount).map {
            (document.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// The limits as the bytes of the file give them.
    private func flags(in file: URL) throws -> [String] { try matches(#"/P -?\d+"#, in: file) }

    private func matches(_ pattern: String, in file: URL) throws -> [String] {
        let text = String(decoding: try Data(contentsOf: file), as: Unicode.ASCII.self)
        return try NSRegularExpression(pattern: pattern)
            .matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    private func files(in folder: URL) -> [Data] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        return files?.compactMap { ($0 as? URL).flatMap { try? Data(contentsOf: $0) } } ?? []
    }

    /// The arguments and the environment of each process this one started, as any process of the same
    /// person can read them.
    private func childCommandLines() -> [String] {
        var children = [pid_t](repeating: 0, count: 1024)
        proc_listchildpids(getpid(), &children, Int32(children.count * MemoryLayout<pid_t>.size))
        return children.filter { $0 > 0 }.compactMap { child -> String? in
            var name = [CTL_KERN, KERN_PROCARGS2, child]
            var bytes = [UInt8](repeating: 0, count: 1 << 20)
            var size = bytes.count
            guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0 else { return nil }
            return String(decoding: bytes.prefix(size), as: UTF8.self)
        }
    }
}
