// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import PDFKit
import XCTest
@testable import Toolbox

final class LockedPDFTests: XCTestCase {
    private let password = LockedFixtures.password
    private var folder: URL!

    override func setUpWithError() throws {
        folder = try Fixtures.uniqueURL("work")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    // MARK: - What protects a file

    func testSaysWhatAFileAsksOfWhoeverOpensIt() throws {
        XCTAssertEqual(LockedPDF.protection(of: try Fixtures.bornDigitalPDF(pages: 1)), .open)
        XCTAssertEqual(LockedPDF.protection(of: try Fixtures.corruptPDF()), .unknown)

        let noPrinting: Int32 = -2056
        for cipher in LockedFixtures.ciphers {
            let lock = LockedPDF.Lock(cipher: cipher, limits: noPrinting)
            XCTAssertEqual(LockedPDF.protection(of: try LockedFixtures.pdf(cipher, user: "", flags: noPrinting)),
                           .limited(lock))
            XCTAssertEqual(LockedPDF.protection(of: try LockedFixtures.pdf(cipher, flags: noPrinting)),
                           .needsPassword(lock), "the limits can be read without the password")
        }
    }

    /// The oldest lock has no word on four of the rights. Copied as they are, its flags would grant
    /// them in the newer one.
    func testTheOldestLockGainsNoRightInTheNewerOne() throws {
        let cases: [(flags: String, revision: Int, limits: Int32)] = [
            ("-12", 2, -12 & ~(1 << 10)),       // no changes, so no moving of pages
            ("-8", 2, -8 & ~(1 << 11)),         // no printing, so no sharp printing
            ("-20", 2, -20 & ~(1 << 9)),        // no copying, so no reading aloud
            ("-36", 2, -36 & ~(1 << 8)),        // no notes, so no filling in
            ("60", 2, 0xF3C),                   // everything, though the later flags are off
            ("-12", 3, -12),
            ("4294966268", 3, -1028),           // written without its sign
        ]
        for (flags, revision, limits) in cases {
            let zeroes = "<" + String(repeating: "00", count: 32) + ">"
            let file = try LockedFixtures.shell(encryption: "<< /Filter /Standard /V \(revision - 1) /R \(revision) "
                + "/O \(zeroes) /U \(zeroes) /P \(flags) >>")
            XCTAssertEqual(LockedPDF.protection(of: file),
                           .needsPassword(LockedPDF.Lock(cipher: .rc4(bits: 40), limits: limits)), flags)
        }
    }

    func testReadsTheStrengthOfTheLock() throws {
        func filter(_ method: String, strings: String = "StdCF") -> String {
            "/CF << /StdCF << /CFM /\(method) /Length 16 >> >> /StmF /StdCF /StrF /\(strings)"
        }
        let locks: [(entries: String, cipher: LockedPDF.Lock.Cipher?, isWeaker: Bool?)] = [
            ("/Filter /Standard /V 1 /R 2", .rc4(bits: 40), false),
            ("/Filter /Standard /V 2 /R 3", .rc4(bits: 40), false),
            ("/Filter /Standard /V 2 /R 3 /Length 128", .rc4(bits: 128), false),
            ("/Filter /Standard /V 4 /R 4 /Length 128 \(filter("V2"))", .rc4(bits: 128), false),
            ("/Filter /Standard /V 4 /R 4 /Length 128 \(filter("AESV2"))", .aes(bits: 128), true),
            ("/Filter /Standard /V 5 /R 6 /Length 256 \(filter("AESV3"))", .aes(bits: 256), true),
            // Text kept in the clear beside encrypted pages, a method not known, and a lock that
            // takes a certificate.
            ("/Filter /Standard /V 4 /R 4 /Length 128 \(filter("AESV2", strings: "Identity"))", nil, nil),
            ("/Filter /Standard /V 5 /R 6 /Length 256 \(filter("AESV4"))", nil, nil),
            ("/Filter /Adobe.PubSec /V 2 /R 3 /Length 128", nil, nil),
        ]
        for lock in locks {
            for crossReferenceStream in [false, true] {
                func zeroes(_ count: Int) -> String { "<" + String(repeating: "00", count: count) + ">" }
                let keys = lock.entries.contains("/V 5")
                    ? "/O \(zeroes(48)) /U \(zeroes(48)) /OE \(zeroes(32)) /UE \(zeroes(32)) /Perms \(zeroes(16))"
                    : "/O \(zeroes(32)) /U \(zeroes(32))"
                let file = try LockedFixtures.shell(
                    encryption: "<< \(lock.entries) \(keys) /P -4 >>",
                    crossReferenceStream: crossReferenceStream)
                let found: LockedPDF.Lock
                switch LockedPDF.protection(of: file) {
                case .needsPassword(let lock), .limited(let lock): found = lock
                case .unknown where lock.cipher == nil: continue
                case let other: XCTFail("\(other) for \(lock.entries)"); continue
                }
                XCTAssertEqual(found.cipher, lock.cipher, lock.entries)
                XCTAssertEqual(found.resultIsWeaker, lock.isWeaker, lock.entries)
            }
        }
    }

    func testALockThatCannotBeReadIsNeverCalledFine() throws {
        var data = try Data(contentsOf: LockedFixtures.pdf(user: ""))
        let pointer = try XCTUnwrap(data.range(of: Data("startxref".utf8), options: .backwards))
        data.replaceSubrange(pointer.upperBound..., with: Data("\n7\n%%EOF\n".utf8))
        let file = folder.appendingPathComponent("damaged.pdf")
        try data.write(to: file)

        switch LockedPDF.protection(of: file) {
        case .unknown: break
        case .limited(let lock), .needsPassword(let lock): XCTAssertEqual(lock, LockedPDF.Lock())
        case .open: XCTFail("called open")
        }
    }

    /// PDFKit opens the file and says nothing of the lock, which takes a certificate.
    func testAnUnreadableTrailerBesideALockIsNotCalledOpen() throws {
        let whole = try LockedFixtures.shell(encryption: "<< /Filter /Adobe.PubSec /V 2 /R 3 /Length 128 >>")
        let file = try altered(whole) { data in
            let end = try XCTUnwrap(data.range(of: Data("startxref".utf8), options: .backwards)).lowerBound
            return data.prefix(end) + Data("startxref\n7\n%%EOF\n".utf8)
        }
        XCTAssertEqual(LockedPDF.protection(of: file), .unknown)
    }

    func testVersionsOfALockThatDisagreeMakeItUnknown() throws {
        let whole = try LockedFixtures.pdf()
        let object = try encryptionObject(of: whole)
        let file = try appending("%\(object) 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -8 >>", to: whole)
        XCTAssertEqual(LockedPDF.protection(of: file), .needsPassword(LockedPDF.Lock()))
    }

    func testOrdinaryLockedFilesAreReadWithTheirUpdates() throws {
        for cipher in LockedFixtures.ciphers {
            // The oldest lock ties moving pages to changes.
            let limits: Int32 = cipher == .rc4(bits: 40) ? -1036 : -12
            for stream in [false, true] {
                var file = try LockedFixtures.pdf(cipher, flags: -12, crossReferenceStream: stream)
                for update in ["none", "a table", "a stream"] {
                    if update != "none" {
                        file = try LockedFixtures.adding([(60, "(more)")], to: file, asStream: update == "a stream" ? 61 : nil)
                    }
                    XCTAssertEqual(LockedPDF.protection(of: file), .needsPassword(.init(cipher: cipher, limits: limits)),
                                   "\(cipher), stream: \(stream), update: \(update)")
                }
            }
        }
        let system = folder.appendingPathComponent("system.pdf")
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: Fixtures.bornDigitalPDF(pages: 2))).write(to: system, withOptions: [
            .userPasswordOption: password, .ownerPasswordOption: LockedFixtures.ownerPassword]))
        for file in [system, try LockedFixtures.adding([(60, "(more)")], to: system)] {
            XCTAssertNoThrow(try LockedPDF(opening: file, password: password).script())
        }
    }

    func testALockIsFoundWhateverWhiteSpaceItsHeaderHas() throws {
        let file = try LockedFixtures.pdf(flags: -3904)
        let number = try encryptionObject(of: file)
        for header in ["\(number) 0\tobj", "\(number)\r\n0\u{0}obj", "\(number)\u{C}0 obj", "\(number) 0" + String(repeating: " ", count: 300) + "obj"] {
            XCTAssertEqual(LockedPDF.protection(of: try movingLock(of: file, header: header, leaving: nil)),
                           .needsPassword(.init(cipher: .rc4(bits: 128), limits: -3904)), header.debugDescription)
        }
    }

    /// macOS says of both limits that there are none, so nothing later could tell them apart.
    func testAnotherLockIsNeverTakenForTheOneMacOSUses() throws {
        let file = try LockedFixtures.pdf(flags: -12)
        let number = try encryptionObject(of: file)
        let gap = "\(number)" + String(repeating: " ", count: 300) + "0 obj"
        let decoy = "\(number) 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -4 >>"
        func breaking(_ old: String, _ new: String) throws -> URL {
            // Where a part of the table is wrong, macOS searches the file and takes the last lock.
            try altered(movingLock(of: file, header: gap, leaving: "-4 ", pointed: false)) { data in
                var data = data
                data.replaceSubrange(try XCTUnwrap(data.range(of: Data(old.utf8), options: .backwards)), with: Data(new.utf8))
                return data
            }
        }
        let files = [
            "a gap in the header": try movingLock(of: file, header: gap, leaving: "-4 "),
            "a sign in the header": try movingLock(of: file, header: "\(number) +0 obj", leaving: "-4 "),
            "a comment in the header": try movingLock(of: file, header: "\(number) %-\n0 obj", leaving: "-4 "),
            "a decoy in a comment": try appending("%" + decoy, to: file),
            "the limits twice": try movingLock(of: file, header: "\(number) 0 obj", leaving: nil, limits: "/P -4 /P -12"),
            "a broken row": try breaking(" 00000 n \ntrailer", " 000x0 n \ntrailer"),
            "a broken link": try breaking("<< /Size", "<</Prev 3/Size"),
            "a trailer in a comment": try altered(file) { data in
                let trailer = try XCTUnwrap(data.range(of: Data("trailer".utf8)))
                return data[..<trailer.lowerBound] + Data("%trailer << /Encrypt 90 0 R >>\n".utf8) + data[trailer.lowerBound...]
                    + Data("%90 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -4 >>\n".utf8)
            },
        ]
        for (what, file) in files {
            XCTAssertThrowsError(try LockedPDF(opening: file, password: password).script(), what) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .uncertainProtection, "\(what): \($0)")
            }
        }
    }

    /// Each has a second lock with no limit on changes, where one reader may look and another not.
    func testASecondLockNamedAnywhereIsRefused() throws {
        // As the real one but for the limits, so that macOS takes it for a lock it can use.
        let original = try LockedFixtures.pdf(flags: -12)
        let text = String(decoding: try Data(contentsOf: original), as: Unicode.ASCII.self)
        let real = try XCTUnwrap(text.range(of: #"<< /Filter /Standard .* /P -12 >>"#, options: .regularExpression))
        let rival = "90 0 obj\n\(text[real].replacingOccurrences(of: "/P -12", with: "/P -4"))\nendobj\n"
        func withARivalTable(_ pointer: (_ first: Int, _ second: Int) -> String) throws -> URL {
            try altered(LockedFixtures.pdf(flags: -12)) { data in
                let first = try XCTUnwrap(data.range(of: Data("xref".utf8))).lowerBound
                let second = data.count + rival.utf8.count
                return data + Data((rival + String(format: "xref\n90 1\n%010d 00000 n \n", data.count)
                    + "trailer\n<< /Size 91 /Root 1 0 R /Encrypt 90 0 R /Prev \(first) >>\n"
                    + pointer(first, second) + "\n%%EOF\n").utf8)
            }
        }
        let front = "xref\n0 0\ntrailer\n<< /Size 1 /Root 1 0 R /Encrypt 90 0 R >>\n"
        let files = [
            "a comment after the keyword": try withARivalTable { "startxref %\($0)\n\($1)" },
            "a pointer in a comment": try withARivalTable { "%startxref \($1)" },
            "a longer keyword": try withARivalTable { "xstartxref \($1)" },
            "a front that disagrees": try appending(rival, to: LockedFixtures.pdf(flags: -12, preamble: front)),
            "an escaped name": try appending("%trailer << /Encr#79pt 90 0 R >>\n" + rival,
                                             to: LockedFixtures.pdf(flags: -12)),
            "a dictionary in place": try appending("%trailer << /Encrypt << /Filter /Standard /V 2 /R 3 /P -4 >> >>",
                                                   to: LockedFixtures.pdf(flags: -12)),
            "a dictionary far after the name": try appending(
                "%trailer << /Encrypt" + String(repeating: " ", count: 255)
                    + "<< /Filter /Standard /V 2 /R 3 /P -4 >> >>",
                to: LockedFixtures.pdf(flags: -12)),
        ]
        for (what, file) in files {
            // Where macOS cannot open such a file at all, nothing is said of it.
            let found = LockedPDF.protection(of: file)
            XCTAssertTrue([.needsPassword(LockedPDF.Lock()), .unknown].contains(found), "\(what): \(found)")
        }
    }

    func testOnlyAPlainPointerToTheTableIsFollowed() throws {
        let whole = try LockedFixtures.pdf(flags: -12)
        func pointing(_ pointer: (Int) -> String) throws -> URL {
            try altered(whole) { data in
                let table = try XCTUnwrap(data.range(of: Data("xref".utf8))).lowerBound
                let end = try XCTUnwrap(data.range(of: Data("startxref".utf8), options: .backwards)).lowerBound
                return data.prefix(end) + Data(pointer(table).utf8)
            }
        }
        let limits = LockedPDF.Lock(cipher: .rc4(bits: 128), limits: -12)
        XCTAssertEqual(LockedPDF.protection(of: try pointing { "startxref \r\n\($0) \r\n%%EOF" }), .needsPassword(limits))
        let others: [(Int) -> String] = [
            { "startxref %x\n\($0)\n%%EOF\n" }, { "%startxref\n\($0)\n%%EOF\n" }, { "xstartxref\n\($0)\n%%EOF\n" },
            { "startxref \($0)\n%%EOF\n" }, { "startxref\n+\($0)\n%%EOF\n" }, { "startxref\n\($0) x\n%%EOF\n" },
        ]
        for pointer in others {
            XCTAssertEqual(LockedPDF.protection(of: try pointing(pointer)), .needsPassword(LockedPDF.Lock()), pointer(0))
        }
    }

    func testReadsCompressedTablesHoweverTheyAreWritten() throws {
        var kinds = (0...4).map { LockedFixtures.StreamRows(filter: $0) }
        kinds += [.init(filter: 4, widths: [8, 8, 8]), .init(parametersInArray: true)]
        for rows in kinds {
            let file = try LockedFixtures.pdf(flags: -12, crossReferenceStream: true, rows: rows)
            XCTAssertEqual(LockedPDF.protection(of: file),
                           .needsPassword(.init(cipher: .rc4(bits: 128), limits: -12)), "\(rows)")
        }
        let beyond = try LockedFixtures.pdf(flags: -12, crossReferenceStream: true,
                                            rows: .init(widths: [1, 8, 0], lockOffset: .max))
        // macOS may not open it, so the table is read on its own.
        try Data(contentsOf: beyond).withUnsafeBytes {
            XCTAssertNil(PDFCrossReference($0, lookingFor: "Encrypt")?.offset(generation: 0))
        }
    }

    func testReadsATableWhoseRowsAreAByteShort() throws {
        let whole = try LockedFixtures.pdf(flags: -12)
        func shortened(_ end: String, rows: Int = .max) throws -> URL {
            try altered(whole) { data in
                var data = data
                for _ in 0..<rows {
                    guard let row = data.range(of: Data(" n \n".utf8)) ?? data.range(of: Data(" f \n".utf8)) else { break }
                    data.replaceSubrange(row.dropFirst(2), with: Data(end.utf8))
                }
                return data
            }
        }
        let limits = LockedPDF.Lock(cipher: .rc4(bits: 128), limits: -12)
        for end in ["\n", "\r"] {
            XCTAssertEqual(LockedPDF.protection(of: try shortened(end)), .needsPassword(limits), end.debugDescription)
        }
        XCTAssertEqual(LockedPDF.protection(of: try shortened("\n", rows: 2)), .needsPassword(LockedPDF.Lock()),
                       "rows of both lengths")
    }

    func testCountsFromTheHeaderWhenBytesStandBeforeIt() throws {
        let limits = LockedPDF.Lock(cipher: .rc4(bits: 128), limits: -12)
        for stream in [false, true] {
            let file = try altered(LockedFixtures.pdf(flags: -12, crossReferenceStream: stream)) {
                Data("made-up wrapper\r\n".utf8) + $0
            }
            XCTAssertEqual(LockedPDF.protection(of: file), .needsPassword(limits), "stream: \(stream)")
        }
    }

    /// Two tables of one length, and that many bytes before the header: either count finds one.
    func testATableFoundFromBothCountsIsRefused() throws {
        let file = try altered(LockedFixtures.pdf(flags: -12)) { data in
            let table = try XCTUnwrap(data.range(of: Data("xref".utf8))).lowerBound
            let end = try XCTUnwrap(data.range(of: Data("startxref".utf8), options: .backwards)).lowerBound
            let section = data[table..<end]
            return Data(repeating: 0x20, count: section.count) + data.prefix(table) + section + section
                + Data("startxref\n\(table + section.count)\n%%EOF\n".utf8)
        }
        XCTAssertEqual(LockedPDF.protection(of: file), .needsPassword(LockedPDF.Lock()))
    }

    /// Most of these would take minutes, or for ever, if each part were read again for every other.
    func testAHostileFileIsAnsweredAtOnce() throws {
        let file = try LockedFixtures.pdf()
        let number = try encryptionObject(of: file)
        let zeros = String(repeating: "0", count: 200_000)
        func replacing(_ old: String, _ new: String, in file: URL) throws -> URL {
            try altered(file) { data in
                var data = data
                data.replaceSubrange(try XCTUnwrap(data.range(of: Data(old.utf8), options: .backwards)), with: Data(new.utf8))
                return data
            }
        }
        let table = try XCTUnwrap(try Data(contentsOf: file).range(of: Data("xref".utf8))?.lowerBound)
        let files = [
            "object 0": try replacing("/Encrypt \(number) 0 R", "/Encrypt 0 0 R", in: appending(zeros, to: file)),
            "zeros": try appending(zeros + "\(number)", to: file),
            "numbers": try appending(String(repeating: "\(number) ", count: 100_000), to: file),
            "a section before itself": try replacing("<< /Size", "<< /Prev \(table) /Size", in: file),
            "comments after the key": try appending(String(repeating: "/Encrypt%", count: 100_000), to: file),
            "dictionaries after the key": try appending(String(repeating: "/Encrypt<<", count: 100_000), to: file),
        ]
        let start = Date()
        for (what, file) in files { XCTAssertNotEqual(LockedPDF.protection(of: file), .open, what) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// Read to its end from every repeat, a file of this size would take many minutes.
    func testAFileThatRepeatsItsLockIsAnsweredAtOnce() throws {
        let file = try LockedFixtures.pdf()
        let object = try encryptionObject(of: file)
        for ending in ["%", "<</A("] {
            let header = "\(object) 0 obj\(ending)"
            let hostile = try appending(String(repeating: header, count: 1_000_000 / header.utf8.count), to: file)
            XCTAssertEqual(LockedPDF.protection(of: hostile), .needsPassword(LockedPDF.Lock()))
        }
    }

    // MARK: - Opening

    func testTellsARightPasswordFromAWrongOne() throws {
        for cipher in LockedFixtures.ciphers {
            let file = try LockedFixtures.pdf(cipher)
            for (right, isOwner) in [(password, false), (LockedFixtures.ownerPassword, true)] {
                let opened = try LockedPDF(opening: file, password: right)
                XCTAssertEqual(opened.document.page(at: 1)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), "Page 2")
                XCTAssertEqual(opened.isOpenedByOwner, isOwner)
            }
            for wrong in ["madeup-pass-2", ""] {
                XCTAssertThrowsError(try LockedPDF(opening: file, password: wrong)) {
                    XCTAssertEqual($0 as? LockedPDF.Failure, .wrongPassword)
                }
            }
            XCTAssertThrowsError(try LockedPDF(opening: file)) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .needsPassword)
            }
        }
    }

    /// Nothing could tell whether it is right, and locking with it would shut the person out.
    func testAPasswordNobodyAskedForIsNotTaken() throws {
        for file in [try Fixtures.bornDigitalPDF(pages: 1), try LockedFixtures.pdf(user: "")] {
            XCTAssertThrowsError(try LockedPDF(opening: file, password: "madeup-typo")) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .needsNoPassword)
            }
        }
    }

    func testNoPasswordIsNotTakenForOne() throws {
        let file = try Fixtures.bornDigitalPDF(pages: 1)
        XCTAssertThrowsError(try LockedPDF(opening: file, password: "")) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .wrongPassword)
        }
    }

    /// PDFKit refuses some of these although they are right, so "wrong password" would be untrue.
    func testAPasswordThatLocksWriteInDifferentWaysIsNotCalledWrong() throws {
        for unusable in ["madeup-pässwörd", "κωδικός", "madeup🔑", "madeup\u{0}pass", "madeup\tpass"] {
            let file = try LockedFixtures.pdf(.aes(bits: 256), user: unusable)
            XCTAssertThrowsError(try LockedPDF(opening: file, password: unusable)) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .unusablePassword)
            }
        }
    }

    /// The new lock takes 32 characters and ignores the rest, as the older ones do and AES-256 does not.
    func testALongPasswordIsOnlyRefusedWhereTheRestOfItMatters() throws {
        let long = "madeup-" + String(repeating: "abcdefgh", count: 4)
        for cipher in LockedFixtures.ciphers where cipher != .aes(bits: 256) {
            XCTAssertNoThrow(try LockedPDF(opening: LockedFixtures.pdf(cipher, user: long), password: long))
        }
        let strict = try LockedFixtures.pdf(.aes(bits: 256), user: long)
        XCTAssertThrowsError(try LockedPDF(opening: strict, password: long)) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .passwordTooLong)
        }
        for wrong in [String(long.prefix(32)), long + "x"] {
            XCTAssertThrowsError(try LockedPDF(opening: strict, password: wrong)) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .wrongPassword)
            }
        }
        // The new lock would open with 32 characters and anything after them.
        let full = String(long.prefix(32)), shorter = String(long.prefix(31))
        XCTAssertThrowsError(try LockedPDF(opening: LockedFixtures.pdf(.aes(bits: 256), user: full), password: full)) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .passwordTooLong)
        }
        XCTAssertNoThrow(try LockedPDF(opening: LockedFixtures.pdf(.aes(bits: 256), user: shorter), password: shorter))
    }

    // MARK: - Locking the result

    func testOnlyAResultLockedLikeTheSourceIsAccepted() throws {
        let owner = LockedFixtures.ownerPassword
        let flags: Int32 = -1028
        let source = try LockedPDF(opening: LockedFixtures.pdf(.aes(bits: 256), flags: flags), password: password)
        XCTAssertNoThrow(try source.check(LockedFixtures.pdf(flags: flags)))
        let wrong = [
            "no lock": try Fixtures.bornDigitalPDF(pages: 2),
            "no password": try LockedFixtures.pdf(user: "", flags: flags),
            "another password": try LockedFixtures.pdf(user: "madeup-pass-2", flags: flags),
            "the rights of the owner": try LockedFixtures.pdf(owner: password, flags: flags),
            "fewer limits": try LockedFixtures.pdf(flags: -4),
            "more limits": try LockedFixtures.pdf(flags: -3904),
            "another lock": try LockedFixtures.pdf(.aes(bits: 128), flags: flags),
            "a page missing": try LockedFixtures.pdf(flags: flags, pages: 1),
            "no file": folder.appendingPathComponent("none.pdf"),
        ]
        for (what, result) in wrong { XCTAssertThrowsError(try source.check(result), what) }

        let owned = try LockedPDF(opening: source.url, password: owner)
        XCTAssertNoThrow(try owned.check(LockedFixtures.pdf(user: owner, owner: owner, flags: flags)))
        XCTAssertThrowsError(try owned.check(LockedFixtures.pdf(user: owner, owner: "madeup-other", flags: flags)),
                             "the owner lost rights")

        let limited = try LockedPDF(opening: LockedFixtures.pdf(user: "", flags: flags))
        XCTAssertNoThrow(try limited.check(LockedFixtures.pdf(user: "", flags: flags)))
        XCTAssertThrowsError(try limited.check(LockedFixtures.pdf(flags: flags)), "asks for a password")
        XCTAssertThrowsError(try limited.check(Fixtures.bornDigitalPDF(pages: 2)), "limits gone")
    }

    func testARightThatMacOSDeniesOnTheSourceIsNoticedOnTheResult() throws {
        func opened(_ flags: Int32, _ cipher: LockedPDF.Lock.Cipher = .rc4(bits: 128)) throws -> PDFDocument {
            try LockedPDF(opening: LockedFixtures.pdf(cipher, flags: flags), password: password).document
        }
        let noCopying: Int32 = -532, noPrinting: Int32 = -2056
        XCTAssertTrue(LockedPDF.grants(try opened(-4), moreThan: try opened(noCopying)))
        XCTAssertTrue(LockedPDF.grants(try opened(noPrinting), moreThan: try opened(noCopying)), "one right for another")
        XCTAssertFalse(LockedPDF.grants(try opened(noCopying), moreThan: try opened(-4)))
        XCTAssertFalse(LockedPDF.grants(try opened(noCopying), moreThan: try opened(noCopying, .aes(bits: 256))))
    }

    /// It is not the password that is wrong with it.
    func testALongPasswordIsNotBlamedForALockThatCannotBeRead() throws {
        let long = String(repeating: "madeup-", count: 6)
        let whole = try LockedFixtures.pdf(.aes(bits: 256), user: long)
        let file = try appending("%\(encryptionObject(of: whole)) 0 obj << /Filter /Standard /V 5 /R 6 /P -4 >>", to: whole)
        XCTAssertThrowsError(try LockedPDF(opening: file, password: long).script()) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .uncertainProtection)
        }
    }

    /// PDFKit opens each of them, and says it has no limits.
    func testLimitsThatCannotBeReadAreNotDropped() throws {
        for user in ["", password] {
            let whole = try LockedFixtures.pdf(user: user, flags: -12)
            let files = [
                "a wrong startxref": try altered(whole) { data in
                    let end = data.range(of: Data("startxref".utf8), options: .backwards)?.lowerBound
                    return data.prefix(end ?? 0) + Data("startxref\n7\n%%EOF\n".utf8)
                },
                "two versions of the lock": try appending(
                    "%\(encryptionObject(of: whole)) 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -4 >>",
                    to: whole),
            ]
            for (damage, file) in files {
                let source = try LockedPDF(opening: file, password: user.isEmpty ? nil : user)
                XCTAssertThrowsError(try source.script(), damage) {
                    XCTAssertEqual($0 as? LockedPDF.Failure, .uncertainProtection, damage)
                }
            }
        }
    }

    func testAFileThatWasNeverProtectedIsNotLocked() throws {
        XCTAssertThrowsError(try LockedPDF(opening: Fixtures.bornDigitalPDF(pages: 1)).script()) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .cannotLock)
        }
    }

    // MARK: - The password stays inside

    func testThePasswordIsInNoErrorOrDescription() throws {
        let secret = "madeup-secret"
        let locked = try LockedPDF(opening: LockedFixtures.pdf(user: secret), password: secret)
        var said = [String(describing: locked), String(reflecting: locked)]
        dump(locked, to: &said[0])
        let attempts: [() throws -> Any] = [
            { try LockedPDF(opening: LockedFixtures.pdf(), password: secret) },
            { try LockedPDF(opening: LockedFixtures.pdf(), password: secret + "é") },
            { try locked.check(LockedFixtures.pdf()) },
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) {
                said += [String(reflecting: $0), $0.localizedDescription, "\(($0 as NSError).userInfo)"]
            }
        }
        for text in said { XCTAssertFalse(text.contains(secret), text) }
    }

    // MARK: - Helpers

    private func altered(_ file: URL, _ change: (Data) throws -> Data) throws -> URL {
        let url = try Fixtures.uniqueURL("altered.pdf")
        try change(Data(contentsOf: file)).write(to: url)
        return url
    }

    /// `file` with its lock written again at the end, under `header`, and the table leading there unless
    /// it is not `pointed`. The lock in the old place then says `leaving`, or is blanked out when nil.
    private func movingLock(of file: URL, header: String, leaving: String?, pointed: Bool = true,
                            limits: String? = nil) throws -> URL {
        try altered(file) { data in
            let object = try XCTUnwrap(data.range(of: Data("\(encryptionObject(of: file)) 0 obj\n".utf8)))
            let table = try XCTUnwrap(data.range(of: Data("xref".utf8), in: object.upperBound..<data.count)).lowerBound
            let old = try XCTUnwrap(String(data: data[object.upperBound..<table], encoding: .ascii))
            let flags = try XCTUnwrap(old.range(of: #"/P -\d+"#, options: .regularExpression))
            var data = data
            let moved = header + "\n" + old.replacingCharacters(in: flags, with: limits ?? String(old[flags]))
            if pointed {
                let entry = try XCTUnwrap(data.range(of: Data(String(format: "%010d 00000 n", object.lowerBound).utf8)))
                data.replaceSubrange(entry, with: Data(String(format: "%010d 00000 n", data.count).utf8))
            }
            let left = leaving.map { "\(old.replacingCharacters(in: flags, with: "/P " + $0))" }
                ?? String(repeating: " ", count: old.count)
            let start = leaving == nil ? object.lowerBound : object.upperBound
            let blank = leaving == nil ? String(repeating: " ", count: object.count) + left : left
            // As long as before, so that the table is where it was.
            data.replaceSubrange(start..<table, with: Data(blank.padding(toLength: table - start, withPad: " ", startingAt: 0).utf8))
            return data + Data("\(moved)startxref\n\(table)\n%%EOF\n".utf8)
        }
    }

    /// `file` with `text` after its end, still leading to the same trailer.
    private func appending(_ text: String, to file: URL) throws -> URL {
        try altered(file) { data in
            let pointer = try XCTUnwrap(data.range(of: Data("startxref".utf8), options: .backwards))
            return data + Data("\n\(text)\n".utf8) + data[pointer.lowerBound...]
        }
    }

    private func encryptionObject(of file: URL) throws -> Int {
        let text = String(decoding: try Data(contentsOf: file), as: Unicode.ASCII.self)
        let match = try XCTUnwrap(text.range(of: #"/Encrypt \d+ 0 R"#, options: .regularExpression))
        return try XCTUnwrap(Int(text[match].split(separator: " ")[1]))
    }
}
