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

        let noPrinting = LockedFixtures.everything
            .subtracting([.allowsLowQualityPrinting, .allowsHighQualityPrinting])
        guard case .limited(let limits) = LockedPDF.protection(
            of: try LockedFixtures.pdf(user: nil, allowed: noPrinting)) else { return XCTFail("not limited") }
        XCTAssertEqual(limits.allowed, noPrinting)

        guard case .needsPassword(let lock) = LockedPDF.protection(
            of: try LockedFixtures.pdf(allowed: noPrinting)) else { return XCTFail("not locked") }
        XCTAssertEqual(lock.allowed, noPrinting, "the limits can be read without the password")

        XCTAssertEqual(LockedPDF.protection(of: try Fixtures.corruptPDF()), .unknown)
    }

    func testReadsTheStrengthOfTheLock() throws {
        func filter(_ method: String, strings: String = "StdCF") -> String {
            "/CF << /StdCF << /CFM /\(method) /Length 16 >> >> /StmF /StdCF /StrF /\(strings)"
        }
        let locks: [(entries: String, cipher: LockedPDF.Lock.Cipher?, isWeaker: Bool?)] = try [
            ("/Filter /Standard /V 1 /R 2", .rc4(bits: 40), false),
            ("/Filter /Standard /V 2 /R 3", .rc4(bits: 40), false),
            ("/Filter /Standard /V 2 /R 3 /Length 128", .rc4(bits: 128), false),
            ("/Filter /Standard /V 4 /R 4 /Length 128 \(filter("V2"))", .rc4(bits: 128), false),
            ("/Filter /Standard /V 4 /R 4 /Length 128 \(filter("AESV2"))", .aes(bits: 128), !sealsWithAES()),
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
                XCTAssertEqual(found.sealIsWeaker, lock.isWeaker, lock.entries)
            }
        }
    }

    func testALockThatCannotBeReadIsNeverCalledFine() throws {
        var data = try Data(contentsOf: LockedFixtures.pdf(user: nil, allowed: []))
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
        let file = try appending("%\(object) 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -4 >>", to: whole)
        XCTAssertEqual(LockedPDF.protection(of: file), .needsPassword(LockedPDF.Lock()))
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
        for file in [try LockedFixtures.pdf(keyLength: 40), try LockedFixtures.pdf(), try LockedFixtures.aes256PDF()] {
            let opened = try LockedPDF(opening: file, password: password)
            XCTAssertEqual(opened.document.page(at: 1)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), "Page two")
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
        for file in [try Fixtures.bornDigitalPDF(pages: 1), try LockedFixtures.pdf(user: nil, allowed: [])] {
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

    /// PDFKit refuses it although it is right, so "wrong password" would be untrue.
    func testAPasswordOutsideASCIIIsNotCalledWrong() throws {
        for unusable in ["madeup-pässwörd", "κωδικός", "madeup🔑"] {
            let file = try LockedFixtures.aes256PDF(user: unusable)
            XCTAssertThrowsError(try LockedPDF(opening: file, password: unusable)) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .unusablePassword)
            }
        }
    }

    // MARK: - Working copies

    func testTheOpenedCopyOpensForAnyoneAndKeepsTheWholeDocument() throws {
        let source = try LockedFixtures.aes256PDF(hasParts: true)
        let before = try Data(contentsOf: source)
        let locked = try LockedPDF(opening: source, password: password)
        guard systemKeepsEverything else { return assertRefusesToLoseParts { try locked.openedCopy(in: self.folder) } }
        let copy = try locked.openedCopy(in: folder)

        let document = try XCTUnwrap(PDFDocument(url: copy))
        XCTAssertFalse(document.isLocked)
        XCTAssertEqual(texts(of: document), ["Page one", "Page two"])
        assertHasParts(document, at: copy)
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func testThePlainCopyOfAnAES256FileKeepsTheWholeDocument() throws {
        let source = try LockedFixtures.aes256PDF(hasParts: true)
        let locked = try LockedPDF(opening: source, password: password)
        guard systemKeepsEverything else { return assertRefusesToLoseParts { try locked.plainCopy(in: self.folder) } }
        let copy = try locked.plainCopy(in: folder)

        XCTAssertEqual(LockedPDF.protection(of: copy), .open)
        assertHasParts(try XCTUnwrap(PDFDocument(url: copy)), at: copy)
    }

    func testAnOlderLockComesOffAPlainFileOfPagesOnly() throws {
        let sources = [
            try LockedPDF(opening: LockedFixtures.pdf(keyLength: 40), password: password),
            try LockedPDF(opening: LockedFixtures.pdf(), password: password),
            try LockedPDF(opening: LockedFixtures.pdf(user: nil, allowed: [])),
        ]
        for source in sources {
            let copy = try source.plainCopy(in: folder)
            XCTAssertEqual(LockedPDF.protection(of: copy), .open)
            XCTAssertEqual(texts(of: PDFDocument(url: copy)), ["Page one", "Page two", "Page three"])
        }
    }

    func testSaysWhatAPlainCopyWouldLose() throws {
        // After the owner password the lock only comes off page by page.
        let source = try LockedPDF(opening: LockedFixtures.aes256PDF(hasParts: true),
                                   password: LockedFixtures.ownerPassword)
        XCTAssertThrowsError(try source.plainCopy(in: folder)) {
            XCTAssertEqual($0 as? LockedPDF.Failure,
                           .wouldLose([.form, .attachments, .bookmarks, .links, .pageNumbers, .tags]))
        }
        XCTAssertEqual(try files(), [])
    }

    /// Copied page by page, such a link leads to the wrong page.
    func testALinkBetweenPagesCountsAsLost() throws {
        let document = try XCTUnwrap(PDFDocument(url: Fixtures.bornDigitalPDF(pages: 3)))
        let link = PDFAnnotation(bounds: CGRect(x: 40, y: 40, width: 80, height: 20), forType: .link,
                                 withProperties: nil)
        link.destination = PDFDestination(page: try XCTUnwrap(document.page(at: 2)), at: .zero)
        document.page(at: 0)?.addAnnotation(link)
        let file = try Fixtures.uniqueURL("linked.pdf")
        XCTAssertTrue(document.write(to: file, withOptions: [
            .ownerPasswordOption: LockedFixtures.ownerPassword, .userPasswordOption: password,
        ]))

        XCTAssertThrowsError(try LockedPDF(opening: file, password: password).plainCopy(in: folder)) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .wouldLose([.links]))
        }
    }

    func testWhatPDFKitDropsFromAPageIsNamed() throws {
        func note(_ entries: String) -> String { "/Annots [<< /Type /Annot /Rect [10 10 60 60] \(entries) >>]" }
        let script = "<< /S /JavaScript /JS (1) >>"
        let web = "/S /URI /URI (https://example.invalid)"
        let losses: [(page: String, catalog: String, part: LockedPDF.Part)] = [
            ("/UserUnit 2", "", .other),
            ("/Trans << /S /Wipe >>", "", .other),
            ("/AA << /O \(script) >>", "", .other),
            ("", "/Lang (en-GB)", .other),
            ("", "/MarkInfo << /Marked false >>", .other),
            ("", "/PieceInfo << /Made << /LastModified (D:20200101) >> >>", .other),
            ("", "/OpenAction \(script)", .other),
            (note("/Subtype /Widget /FT /Sig /T (s) /V << /Type /Sig /Contents <00> >>"), "", .form),
            (note("/Subtype /RichMedia"), "", .notes),
            (note("/Subtype /3D"), "", .notes),
            (note("/Subtype /Screen"), "", .notes),
            (note("/Subtype /Ink /InkList [[10 10 60 60]] /CA 0.5"), "", .notes),
            (note("/Subtype /Redact /OverlayText (gone)"), "", .notes),
            (note("/Subtype /Link /A \(script)"), "", .links),
            (note("/Subtype /Link /A << /S /Launch /F (a.pdf) >>"), "", .links),
            (note("/Subtype /Link /A << /S /GoToR /F (a.pdf) /D [0 /Fit] >>"), "", .links),
            (note("/Subtype /Link /A << \(web) /Next \(script) >>"), "", .links),
            (note("/Subtype /Link /A << \(web) >> /AA << /E \(script) >>"), "", .links),
        ]
        for loss in losses {
            // The owner password, as PDFKit can write the whole file without its lock after the other.
            let file = try document(page: loss.page, catalog: loss.catalog, isLocked: true)
            let source = try LockedPDF(opening: file, password: LockedFixtures.ownerPassword)
            XCTAssertThrowsError(try source.plainCopy(in: folder),
                                 loss.page + loss.catalog) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .wouldLose([loss.part]), loss.page + loss.catalog)
            }
        }

        let file = try document(page: note("/Subtype /Link /A << \(web) >>"), catalog: "/OpenAction [3 0 R /Fit]",
                                isLocked: true)
        let copy = try LockedPDF(opening: file, password: LockedFixtures.ownerPassword).plainCopy(in: folder)
        XCTAssertEqual(PDFDocument(url: copy)?.page(at: 2)?.annotations.map(\.type), ["Link"])
    }

    // MARK: - Locking again

    func testAFinishedFileIsLockedWithTheSamePassword() throws {
        let sources = [try LockedFixtures.pdf(keyLength: 40), try LockedFixtures.pdf(),
                       try LockedFixtures.aes256PDF(), try LockedFixtures.aes256PDF(crossReferenceStream: true)]
        for source in sources {
            let locked = try LockedPDF(opening: source, password: password)
            let sealed = try locked.seal(locked.openedCopy(in: folder), in: folder)

            let document = try XCTUnwrap(PDFDocument(url: sealed))
            XCTAssertTrue(document.isLocked)
            XCTAssertFalse(document.unlock(withPassword: ""))
            XCTAssertFalse(document.unlock(withPassword: "madeup-pass-2"))
            XCTAssertTrue(document.unlock(withPassword: password))
            XCTAssertEqual(texts(of: document), texts(of: locked.document))
            guard case .needsPassword(let lock) = LockedPDF.protection(of: sealed) else { return XCTFail("open") }
            switch lock.cipher {
            case .rc4(let bits), .aes(let bits): XCTAssertGreaterThanOrEqual(bits, 128)
            case nil: XCTFail("unknown strength")
            }
        }
    }

    func testLockingKeepsWhatLiesBesideThePages() throws {
        let locked = try LockedPDF(opening: LockedFixtures.aes256PDF(hasParts: true), password: password)
        guard systemKeepsEverything else {
            let finished = try document(catalog: "/PageLabels << /Nums [0 << /S /r >>] >>")
            XCTAssertThrowsError(try locked.seal(finished, in: folder)) {
                XCTAssertEqual($0 as? LockedPDF.Failure, .wouldLose([.pageNumbers]))
            }
            return XCTAssertEqual(try files(), [])
        }
        let sealed = try locked.seal(locked.openedCopy(in: folder), in: folder)
        let copy = try LockedPDF(opening: sealed, password: password).openedCopy(in: folder)
        assertHasParts(try XCTUnwrap(PDFDocument(url: copy)), at: copy)
    }

    func testPasswordsWithSpacesAndLongOnesGoBackOn() throws {
        for password in [" madeup pass ", "madeup-" + String(repeating: "abcdefgh", count: 5)] {
            let locked = try LockedPDF(opening: LockedFixtures.aes256PDF(user: password), password: password)
            let sealed = try locked.seal(locked.openedCopy(in: folder), in: folder)
            XCTAssertNoThrow(try LockedPDF(opening: sealed, password: password))
        }
    }

    func testTheLimitsOfTheSourceAreKept() throws {
        let all = LockedFixtures.everything
        let limits: [CGPDFAccessPermissions] = [
            [], all.subtracting([.allowsLowQualityPrinting, .allowsHighQualityPrinting]),
            all.subtracting(.allowsHighQualityPrinting),
            all.subtracting([.allowsContentCopying, .allowsContentAccessibility]),
            all.subtracting(.allowsDocumentAssembly),
            all.subtracting(.allowsDocumentChanges),   // PDFKit reads this one as no limit at all
        ]
        for allowed in limits {
            let open = try LockedPDF(opening: LockedFixtures.pdf(user: nil, allowed: allowed))
            let limited = LockedPDF.protection(of: try open.seal(open.openedCopy(in: folder), in: folder))
            guard case .limited(let lock) = limited else { return XCTFail("\(limited)") }
            XCTAssertEqual(lock.allowed, allowed)

            let closed = try LockedPDF(opening: LockedFixtures.pdf(allowed: allowed), password: password)
            let locked = LockedPDF.protection(of: try closed.seal(closed.openedCopy(in: folder), in: folder))
            guard case .needsPassword(let lock) = locked else { return XCTFail("\(locked)") }
            XCTAssertEqual(lock.allowed, allowed)
        }
    }

    /// Core Graphics cannot write all of them, and adds a right to some. This reads the bits
    /// themselves, so that it does not share a mistake with the code.
    func testNoCombinationOfLimitsGainsARight() throws {
        let bits: [Int32] = [3, 4, 5, 6, 9, 10, 11, 12].map { 1 << ($0 - 1) }
        let finished = try Fixtures.blankPDF()
        for combination in 0..<(1 << bits.count) {
            let allowed = bits.indices.reduce(Int32(0)) { $0 | (combination & (1 << $1) != 0 ? bits[$1] : 0) }
            let source = try LockedFixtures.aes256PDF(flags: ~bits.reduce(0, |) & -4 | allowed)
            let sealed = try LockedPDF(opening: source, password: password).seal(finished, in: folder)

            let text = String(decoding: try Data(contentsOf: sealed), as: Unicode.ASCII.self)
            let entry = try XCTUnwrap(text.range(of: #"/P -?\d+"#, options: .regularExpression))
            let flags = try XCTUnwrap(Int32(text[entry].dropFirst(3)))
            XCTAssertEqual(flags & bits.reduce(0, |) & ~allowed, 0, "\(allowed) became \(flags)")
        }
    }

    /// PDFKit opens each of them, and says it has no limits.
    func testLimitsThatCannotBeReadAreNotDropped() throws {
        let noChanges = LockedFixtures.everything.subtracting(.allowsDocumentChanges)
        let finished = try Fixtures.bornDigitalPDF(pages: 1)
        for user in [nil, password] {
            let whole = try LockedFixtures.pdf(user: user, allowed: noChanges)
            let files = [
                "junk before the header": try altered(whole) { Data("junk\n".utf8) + $0 },
                "a wrong startxref": try altered(whole) { data in
                    let end = data.range(of: Data("startxref".utf8), options: .backwards)?.lowerBound
                    return data.prefix(end ?? 0) + Data("startxref\n7\n%%EOF\n".utf8)
                },
                "two versions of the lock": try appending(
                    "%\(encryptionObject(of: whole)) 0 obj << /Filter /Standard /V 2 /R 3 /Length 128 /P -4 >>",
                    to: whole),
            ]
            for (damage, file) in files {
                let source = try LockedPDF(opening: file, password: user)
                XCTAssertThrowsError(try source.seal(finished, in: folder), damage) {
                    XCTAssertEqual($0 as? LockedPDF.Failure, .cannotLock, damage)
                }
                // The owner password lifts the limits, so there is nothing to keep.
                if user != nil {
                    let owned = try LockedPDF(opening: file, password: LockedFixtures.ownerPassword)
                    XCTAssertNoThrow(try owned.seal(finished, in: folder), damage)
                }
            }
        }
    }

    func testTheOwnerPasswordLocksTheResultWithoutLimits() throws {
        let owner = LockedFixtures.ownerPassword
        let locked = try LockedPDF(opening: LockedFixtures.pdf(allowed: []), password: owner)
        let sealed = try locked.seal(locked.openedCopy(in: folder), in: folder)
        guard case .needsPassword(let lock) = LockedPDF.protection(of: sealed) else { return XCTFail("open") }
        XCTAssertEqual(lock.allowed, LockedFixtures.everything)
        XCTAssertNoThrow(try LockedPDF(opening: sealed, password: owner))
    }

    func testAFileWithAWrongHintTableIsLockedInItsTrueOrder() throws {
        let locked = try LockedPDF(opening: LockedFixtures.pdf(), password: password)
        let sealed = try locked.seal(Fixtures.wrongPageOrderPDF(), in: folder)
        let document = try LockedPDF(opening: sealed, password: password).document
        XCTAssertEqual((0..<document.pageCount).map { document.page(at: $0)?.bounds(for: .mediaBox).width },
                       [510, 520, 530, 540, 550, 560])
    }

    func testAResultThatCannotBeProvenLeavesNoFile() throws {
        let locked = try LockedPDF(opening: LockedFixtures.pdf(), password: password)
        // PDFKit writes it, but never sees one of its pages.
        XCTAssertThrowsError(try locked.seal(Fixtures.miscountedGroupPDF(), in: folder)) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .cannotLock)
        }
        XCTAssertEqual(try files(), [])
    }

    func testAFileThatWasNeverProtectedIsNotSealed() throws {
        let file = try Fixtures.bornDigitalPDF(pages: 1)
        XCTAssertThrowsError(try LockedPDF(opening: file).seal(file, in: folder)) {
            XCTAssertEqual($0 as? LockedPDF.Failure, .cannotLock)
        }
    }

    // MARK: - Comparing

    /// Each pair differs in one thing, on a page that is not drawn unless that is the point.
    func testACopyThatDiffersInOneThingIsNotTheSame() throws {
        let text = "BT /F 24 Tf 10 60 Td (one) Tj ET"
        let link = "/Annots [<< /Type /Annot /Subtype /Link /Rect [10 10 60 60] >>]"
        let script = "/Annots [<< /Type /Annot /Subtype /Link /Rect [10 10 60 60] /A << /S /JavaScript /JS (1) >> >>]"
        func inside(_ page: Int) -> String {
            "/Annots [<< /Type /Annot /Subtype /Link /Rect [10 10 60 60] /Dest [\(page) 0 R /Fit] >>]"
        }
        func bookmark(_ page: Int) -> String {
            "/Outlines << /First << /Title (One) /Dest [\(page) 0 R /Fit] >> /Count 1 >>"
        }
        let form = "/AcroForm << /Fields [] /XFA (made up) >>"
        let pairs: [(what: String, original: URL, copy: URL)] = [
            ("text", try document(inner: text), try document(inner: text.replacingOccurrences(of: "one", with: "two"))),
            ("drawing", try document(), try document(content: "10 10 90 30 re f")),
            ("image", try document(), try document(imageRows: 3)),
            ("shade of the image", try document(), try document(shade: 0xC0)),
            ("rotation", try document(), try document(page: "/Rotate 90")),
            ("crop", try document(), try document(page: "/CropBox [0 0 100 100]")),
            ("a link", try document(page: link), try document()),
            ("a form", try document(catalog: form), try document()),
            ("where a link leads", try document(page: inside(4)), try document(page: inside(5))),
            ("what a link does", try document(page: script), try document(page: link)),
            ("a bookmark", try document(catalog: bookmark(4)), try document(catalog: bookmark(5))),
            ("an attached file", try Fixtures.attaching("kept", to: Fixtures.blankPDF()),
             try Fixtures.attaching("lost", to: Fixtures.blankPDF())),
            ("page count", try Fixtures.blankPDF(pages: 5), try Fixtures.blankPDF(pages: 6)),
        ]
        for pair in pairs {
            let original = try XCTUnwrap(PDFDocument(url: pair.original))
            let copy = try XCTUnwrap(PDFDocument(url: pair.copy))
            let again = try XCTUnwrap(PDFDocument(url: pair.original))
            XCTAssertNoThrow(try LockedPDF.compare(again, with: original), pair.what)
            XCTAssertThrowsError(try LockedPDF.compare(copy, with: original), pair.what)
        }
    }

    /// The pages name the same things and are drawn by the same instructions; only what is drawn
    /// inside them differs.
    func testAPageThatLooksDifferentIsNotTheSame() throws {
        let original = try XCTUnwrap(PDFDocument(url: document(index: 0)))
        let copy = try XCTUnwrap(PDFDocument(url: document(index: 0, inner: "10 60 150 90 re f")))
        XCTAssertThrowsError(try LockedPDF.compare(copy, with: original))
    }

    func testPagesThatPDFKitMisplacesAreNotTheSame() throws {
        let misplaced = try XCTUnwrap(PDFDocument(url: Fixtures.wrongPageOrderPDF()))
        // Some systems read this file right.
        if misplaced.hasMisplacedPages() {
            XCTAssertThrowsError(try LockedPDF.compare(misplaced, with: misplaced))
        }
        let short = try XCTUnwrap(PDFDocument(url: Fixtures.miscountedGroupPDF()))
        XCTAssertThrowsError(try LockedPDF.compare(short, with: short))
    }

    /// AES pads what it encrypts, so the same image is stored longer than under another lock.
    func testImagesUnderAnotherLockAreTheSame() throws {
        let locked = try LockedPDF(opening: document(isLocked: true), password: password)
        XCTAssertNoThrow(try locked.openedCopy(in: folder))
    }

    // MARK: - The password stays inside

    func testThePasswordIsInNoErrorOrDescription() throws {
        let secret = "madeup-secret"
        let locked = try LockedPDF(opening: LockedFixtures.aes256PDF(user: secret), password: secret)
        var said = [String(describing: locked), String(reflecting: locked)]
        dump(locked, to: &said[0])
        let attempts: [() throws -> Any] = [
            { try LockedPDF(opening: LockedFixtures.pdf(), password: secret) },
            { try LockedPDF(opening: LockedFixtures.pdf(), password: secret + "é") },
            { try locked.seal(Fixtures.miscountedGroupPDF(), in: self.folder) },
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) {
                said += [String(reflecting: $0), $0.localizedDescription, "\(($0 as NSError).userInfo)"]
            }
        }
        for text in said { XCTAssertFalse(text.contains(secret), text) }
    }

    // MARK: - Helpers

    private func texts(of document: PDFDocument?) -> [String] {
        guard let document else { return [] }
        return (0..<document.pageCount).map {
            (document.page(at: $0)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Whether this system's result is locked with AES, told by its bytes.
    private func sealsWithAES() throws -> Bool {
        let sealed = try LockedPDF(opening: LockedFixtures.pdf(), password: password)
            .seal(Fixtures.blankPDF(), in: folder)
        return try Data(contentsOf: sealed).range(of: Data("/AESV2".utf8)) != nil
    }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func altered(_ file: URL, _ change: (Data) throws -> Data) throws -> URL {
        let url = try Fixtures.uniqueURL("altered.pdf")
        try change(Data(contentsOf: file)).write(to: url)
        return url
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

    /// Five pages, of which the one at `index` can differ from the others. The first, the second and
    /// the last are those a comparison always draws.
    private func document(index: Int = 2, page: String = "", content: String = "10 10 30 30 re f",
                          inner: String = "10 60 30 30 re f", imageRows: Int = 2, shade: UInt8 = 0x40,
                          catalog: String = "", isLocked: Bool = false) throws -> URL {
        let pages = (0..<5).map { number in
            LockedFixtures.Object.plain("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] "
                + (number == index ? "/Contents 11 0 R /Resources << /XObject << /X 12 0 R /I 13 0 R >> >> \(page) >>"
                    : "/Contents 8 0 R /Resources << /XObject << /X 9 0 R /I 10 0 R >> >> >>"))
        }
        func drawing(_ inner: String) -> LockedFixtures.Object {
            .stream(Data(inner.utf8), entries: "/Type /XObject /Subtype /Form /BBox [0 0 200 200] "
                + "/Resources << /Font << /F << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >>")
        }
        func image(rows: Int, shade: UInt8) -> LockedFixtures.Object {
            .stream(Data(repeating: shade, count: 2 * rows), entries: "/Type /XObject /Subtype /Image "
                + "/Width 2 /Height \(rows) /ColorSpace /DeviceGray /BitsPerComponent 8")
        }
        let rest = " /X Do q 40 0 0 40 100 100 cm /I Do Q"
        let objects: [LockedFixtures.Object] = [
            .plain("<< /Type /Catalog /Pages 2 0 R \(catalog) >>"),
            .plain("<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R 7 0 R] /Count 5 >>"),
        ] + pages + [
            .stream(Data("10 10 30 30 re f\(rest)".utf8), entries: ""),
            drawing("10 60 30 30 re f"),
            image(rows: 2, shade: 0x40),
            .stream(Data((content + rest).utf8), entries: ""),
            drawing(inner),
            image(rows: imageRows, shade: shade),
        ]
        guard !isLocked else { return try LockedFixtures.aes256PDF(objects) }
        return try Fixtures.rawPDF(objects.enumerated().map { index, object in
            switch object {
            case .plain(let text): return Fixtures.rawObject(index + 1, text)
            case .stream(let body, let entries): return Fixtures.rawStream(index + 1, body: body, extraKeys: entries)
            }
        }, root: 1, name: "five.pdf")
    }

    /// Up to macOS 26, PDFKit draws the pages of a copy anew and drops most of what lies beside them.
    private var systemKeepsEverything: Bool {
        if #available(macOS 27, *) { return true }
        return false
    }

    private func assertRefusesToLoseParts(line: UInt = #line, _ copy: () throws -> URL) {
        XCTAssertThrowsError(try copy(), line: line) {
            guard case .wouldLose(let parts)? = $0 as? LockedPDF.Failure else { return XCTFail("\($0)", line: line) }
            XCTAssertTrue(Set(parts).isSuperset(of: [.attachments, .pageNumbers, .tags]), "\(parts)", line: line)
        }
        XCTAssertEqual(try files(), [], line: line)
    }

    /// The parts `LockedFixtures.aes256PDF` can carry. `file` must open for anyone.
    private func assertHasParts(_ document: PDFDocument, at file: URL, line: UInt = #line) {
        XCTAssertEqual(Fixtures.attachedText(in: file), "made-up attachment", line: line)
        XCTAssertEqual(document.outlineRoot?.child(at: 0)?.label, "One", line: line)
        let notes = document.page(at: 0)?.annotations ?? []
        XCTAssertEqual(notes.first { $0.fieldName == "field" }?.widgetStringValue, "typed", line: line)
        XCTAssertEqual(notes.compactMap { $0.destination?.page }.map(document.index(for:)), [1], line: line)
        XCTAssertEqual(document.page(at: 1)?.label, "ii", line: line)
        var keys: Set<String> = []
        if let catalog = document.documentRef?.catalog {
            CGPDFDictionaryApplyBlock(catalog, { key, _, _ in
                keys.insert(String(cString: key))
                return true
            }, nil)
        }
        XCTAssertTrue(keys.isSuperset(of: ["AcroForm", "Names", "PageLabels", "StructTreeRoot"]), line: line)
    }
}
