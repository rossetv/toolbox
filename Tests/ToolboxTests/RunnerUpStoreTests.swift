// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

/// `RunnerUpStore` owns the app's one exception to "no persisted state" (spec R15): a cache
/// directory holding losing compression versions, swept at launch and on row/batch/quit
/// lifecycle events (Tasks 18-19). Exercised here against a temp `rootOverride` so the suite
/// never touches the real caches directory.
@MainActor
final class RunnerUpStoreTests: XCTestCase {

    private func tempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-up-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        TemporaryFolders.shared.removeAfterTheTest(dir)
        return dir
    }

    /// Same basename from two different source folders must not collide in the shared cache
    /// folder — the same serial-reservation guarantee `FileNaming` gives every batch output (C4).
    func testReserveAllocatesDistinctNamesForSameBasename() throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let folderA = root.appendingPathComponent("A", isDirectory: true)
        let folderB = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        let inputA = folderA.appendingPathComponent("scan.pdf")
        let inputB = folderB.appendingPathComponent("scan.pdf")

        var reserved = Set<String>()
        let urlA = store.reserveURL(for: inputA, reserving: &reserved)
        let urlB = store.reserveURL(for: inputB, reserving: &reserved)

        XCTAssertNotEqual(urlA, urlB)
        XCTAssertEqual(urlA.deletingLastPathComponent().path, urlB.deletingLastPathComponent().path)
        XCTAssertEqual(urlA.lastPathComponent, "scan-runner-up.pdf")
        XCTAssertEqual(urlB.lastPathComponent, "scan-runner-up-1.pdf")
    }

    func testSwitchExchangesContents() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let shipped = root.appendingPathComponent("shipped.pdf")
        let runnerUp = root.appendingPathComponent("runner-up.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        try Data("runner-up-content".utf8).write(to: runnerUp)

        _ = try await store.switchVersions(
            shipped: shipped, runnerUp: runnerUp, expecting: try XCTUnwrap(FileStamp(shipped)))

        XCTAssertEqual(try Data(contentsOf: shipped), Data("runner-up-content".utf8))
        XCTAssertEqual(try Data(contentsOf: runnerUp), Data("shipped-content".utf8))
    }

    /// If promoting the runner-up fails, the parked shipped file must be restored — the user's
    /// output must survive every failure path.
    func testSwitchRestoresOnFailure() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let shipped = root.appendingPathComponent("shipped.pdf")
        let runnerUp = root.appendingPathComponent("runner-up.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        // No runner-up file written — the promote move must fail.

        do {
            _ = try await store.switchVersions(
            shipped: shipped, runnerUp: runnerUp, expecting: try XCTUnwrap(FileStamp(shipped)))
            XCTFail("an absent runner-up must fail the switch")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: shipped.path))
        XCTAssertEqual(try Data(contentsOf: shipped), Data("shipped-content".utf8))
    }

    /// A switch whose shipped file has gone (deleted in Finder — the app has no file watcher) must
    /// throw with the runner-up untouched. Promoting it into the vacant path would leave the cache
    /// slot empty while the row still claims two versions, which is how the caller ends up shipping
    /// one version under the other's label and byte count.
    func testSwitchWithAbsentShippedThrowsAndLeavesTheRunnerUpInPlace() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let shipped = root.appendingPathComponent("shipped.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        let stamp = try XCTUnwrap(FileStamp(shipped))
        try FileManager.default.removeItem(at: shipped)
        let runnerUp = root.appendingPathComponent("runner-up.pdf")
        try Data("runner-up-content".utf8).write(to: runnerUp)

        do {
            _ = try await store.switchVersions(shipped: shipped, runnerUp: runnerUp, expecting: stamp)
            XCTFail("an absent shipped file must fail the switch")
        } catch {}

        XCTAssertFalse(FileManager.default.fileExists(atPath: shipped.path),
                       "a failed switch must not conjure the deleted file back")
        XCTAssertEqual(try Data(contentsOf: runnerUp), Data("runner-up-content".utf8),
                       "the runner-up must survive a switch that did not happen")
        let leftoverSwapFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftoverSwapFiles.isEmpty)
    }

    /// A switch that cannot bring the runner-up in must leave the user's file as it was, with
    /// nothing hidden beside it.
    func testFailedPromoteRestoresTheShippedFile() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let shipped = root.appendingPathComponent("shipped.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        let runnerUp = root.appendingPathComponent("runner-up.pdf")   // never written

        do {
            _ = try await store.switchVersions(
            shipped: shipped, runnerUp: runnerUp, expecting: try XCTUnwrap(FileStamp(shipped)))
            XCTFail("an absent runner-up must fail the promote")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: shipped), Data("shipped-content".utf8),
                       "a failed promote must put the user's shipped file back untouched")
        let leftoverSwapFiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftoverSwapFiles.isEmpty, "no hidden file may be left behind")
    }

    /// A switch must keep the version it takes away. Denying new entries in the runner-up's
    /// directory leaves it readable while no copy of the shipped file can be made beside it.
    func testASwitchThatCannotKeepTheOldVersionChangesNothing() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let runDir = root.appendingPathComponent("rundir", isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)

        let shipped = root.appendingPathComponent("shipped.pdf")
        let runnerUp = runDir.appendingPathComponent("runner-up.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        try Data("runner-up-content".utf8).write(to: runnerUp)

        try Fixtures.denyingNewEntries(true, at: runDir)
        defer { try? Fixtures.denyingNewEntries(false, at: runDir) }

        do {
            _ = try await store.switchVersions(
            shipped: shipped, runnerUp: runnerUp, expecting: try XCTUnwrap(FileStamp(shipped)))
            XCTFail("a switch with nowhere to keep the shipped version must be refused")
        } catch {
            XCTAssertEqual(error as? RunnerUpStore.ReplaceError, .notParked(diskFull: false), "\(error)")
            XCTAssertFalse(error.localizedDescription.contains("disk"), "no disk is full here")
        }

        XCTAssertEqual(try Data(contentsOf: shipped), Data("shipped-content".utf8))
        XCTAssertEqual(try Data(contentsOf: runnerUp), Data("runner-up-content".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
    }

    /// The part-file must not be named after the slot: a slot's name can be as long as a name may
    /// be, and the switch would then be refused for ever.
    func testASwitchWorksWithTheLongestSlotName() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let shipped = root.appendingPathComponent("shipped.pdf")
        let runnerUp = root.appendingPathComponent(String(repeating: "a", count: 251) + ".pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        try Data("runner-up-content".utf8).write(to: runnerUp)

        _ = try await store.switchVersions(
            shipped: shipped, runnerUp: runnerUp, expecting: try XCTUnwrap(FileStamp(shipped)))

        XCTAssertEqual(try Data(contentsOf: runnerUp), Data("shipped-content".utf8))
    }

    func testSweepStaleEmptiesDirectory() throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        try Data("a".utf8).write(to: root.appendingPathComponent("one.pdf"))
        try Data("b".utf8).write(to: root.appendingPathComponent(".swap-leftover.pdf"))

        store.sweepStale(isOnlyCopy: true)

        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(contents.isEmpty)
    }

    func testASecondCopyLeavesTheVersionsARunningCopyKeeps() throws {
        let shared = try tempRoot()
        let theirs = shared.appendingPathComponent("running/kept.pdf")
        try FileManager.default.createDirectory(at: theirs.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: theirs)
        let second = RunnerUpStore(rootOverride: shared.appendingPathComponent("second"), sharedOverride: shared)

        second.sweepStale(isOnlyCopy: false)

        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
    }

    func testTheOnlyCopyClearsWhatEarlierRunsLeftAndKeepsItsOwnFolder() throws {
        let shared = try tempRoot()
        let fm = FileManager.default
        let crashed = shared.appendingPathComponent("crashed/kept.pdf")
        try fm.createDirectory(at: crashed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: crashed)
        try fm.setAttributes([.immutable: true], ofItemAtPath: crashed.path)
        try Data("old".utf8).write(to: shared.appendingPathComponent("flat.pdf"))
        let store = RunnerUpStore(rootOverride: shared.appendingPathComponent("own"), sharedOverride: shared)

        store.sweepStale(isOnlyCopy: true)

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), ["own"])
    }

    /// A quit of one copy must not empty the cache of another.
    func testEmptyingThisCopysCacheLeavesAnothers() throws {
        let fm = FileManager.default
        let theirs = RunnerUpStore.sharedRoot.appendingPathComponent("other-\(UUID().uuidString)")
        try fm.createDirectory(at: theirs, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: theirs) }
        let mine = RunnerUpStore.ownRoot.appendingPathComponent("\(UUID().uuidString).pdf")
        try fm.createDirectory(at: RunnerUpStore.ownRoot, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: mine)

        RunnerUpStore.removeAllOnDisk()

        XCTAssertFalse(fm.fileExists(atPath: mine.path))
        XCTAssertTrue(fm.fileExists(atPath: theirs.path))
    }

    /// The quit-time hook (Task 19): a static that empties the cache directory without needing
    /// an instance, exercised here against a temp root override.
    func testRemoveAllOnDiskEmptiesCacheDirectory() throws {
        let root = try tempRoot()

        try Data("a".utf8).write(to: root.appendingPathComponent("one.pdf"))
        try Data("b".utf8).write(to: root.appendingPathComponent(".swap-leftover.pdf"))

        RunnerUpStore.removeAllOnDisk(root: root)

        let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(contents.isEmpty)
    }

    func testDiscardRemovesFile() throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)

        let file = root.appendingPathComponent("gone.pdf")
        try Data("x".utf8).write(to: file)

        store.discard(file)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: R12 commit protocol (recompress)

    /// The commit: the previously shipped file ends up in the cache slot `parking` names and the
    /// fresh result takes its place. Every move lands, and neither the temp path nor the
    /// beside-the-shipped-file dot-temp is left behind.
    func testReplacingParksTheShippedFileAndLandsTheFreshOne() async throws {
        let root = try tempRoot()
        let delivery = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: true)
        let store = RunnerUpStore(rootOverride: root)

        // The shipped file lives where the user's output lives, not in the cache root.
        let shipped = delivery.appendingPathComponent("shipped.pdf")
        let fresh = delivery.appendingPathComponent(".toolbox-recompress.pdf")
        let parked = root.appendingPathComponent("shipped-previous.pdf")
        try Data("old-version".utf8).write(to: shipped)
        try Data("new-version".utf8).write(to: fresh)

        _ = try await store.replace(
            shipped, with: fresh, expecting: try XCTUnwrap(FileStamp(shipped)),
            parking: parked, parkingRequired: false)

        XCTAssertEqual(try Data(contentsOf: shipped), Data("new-version".utf8))
        XCTAssertEqual(try Data(contentsOf: parked), Data("old-version".utf8),
                       "the version the user had must reach the cache slot it was reserved, not "
                     + "merely survive somewhere")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: delivery.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftovers.isEmpty, "no hidden file may outlive the commit: \(leftovers)")
    }

    /// Keeping the old version is best-effort for a re-run: if it cannot reach its cache slot the
    /// commit still succeeds, and the user has their new file.
    func testReplacingGoesOnWithoutTheOldVersionWhenTheParkSlotIsUnreachable() async throws {
        let root = try tempRoot()
        let delivery = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: true)
        let store = RunnerUpStore(rootOverride: root)

        let shipped = delivery.appendingPathComponent("shipped.pdf")
        let fresh = delivery.appendingPathComponent(".toolbox-recompress.pdf")
        // A park path inside a folder that cannot be made, a file holding its name: the copy to the
        // cache slot cannot succeed, deterministically.
        try Data().write(to: root.appendingPathComponent("not-a-folder"))
        let parked = root.appendingPathComponent("not-a-folder/shipped-previous.pdf")
        try Data("old-version".utf8).write(to: shipped)
        try Data("new-version".utf8).write(to: fresh)

        // A throw out of this line is itself the failure the test is looking for.
        _ = try await store.replace(
            shipped, with: fresh, expecting: try XCTUnwrap(FileStamp(shipped)),
            parking: parked, parkingRequired: false)

        XCTAssertEqual(try Data(contentsOf: shipped), Data("new-version".utf8),
                       "the promotion is what the user pressed the button for; it stands")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parked.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: delivery.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftovers.isEmpty, "no hidden file may be left behind")
    }

    /// The old version survives any failure. An absent `fresh` makes the final rename fail, after
    /// the shipped file has already been copied.
    func testAFailedReplacementLeavesTheShippedFile() async throws {
        let root = try tempRoot()
        let delivery = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: true)
        let store = RunnerUpStore(rootOverride: root)

        let shipped = delivery.appendingPathComponent("shipped.pdf")
        let fresh = delivery.appendingPathComponent(".toolbox-recompress.pdf")   // never written
        let parked = root.appendingPathComponent("shipped-previous.pdf")
        try Data("old-version".utf8).write(to: shipped)

        do {
            _ = try await store.replace(
            shipped, with: fresh, expecting: try XCTUnwrap(FileStamp(shipped)),
            parking: parked, parkingRequired: false)
            XCTFail("an absent fresh file must fail the promotion")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: shipped), Data("old-version".utf8),
                       "a failed commit must put the user's file back untouched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parked.path),
                       "the slot must not keep a copy of a version still delivered")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: delivery.path)
            .filter { $0.hasPrefix(".toolbox-") }
        XCTAssertTrue(leftovers.isEmpty, "no hidden file may be left behind: \(leftovers)")
    }

    /// Parked previous versions and runner-ups share the cache root, so they must not collide: the
    /// suffix is what keeps a row's two parked files apart under the same serial allocator.
    func testReserveURLHonoursTheRequestedSuffix() throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)
        let input = root.appendingPathComponent("scan.pdf")

        var reserved = Set<String>()
        let runnerUp = store.reserveURL(for: input, reserving: &reserved)
        let previous = store.reserveURL(for: input, suffix: "previous", reserving: &reserved)

        XCTAssertEqual(runnerUp.lastPathComponent, "scan-runner-up.pdf")
        XCTAssertEqual(previous.lastPathComponent, "scan-previous.pdf")
    }

    // MARK: landing and replacing

    private final class Seen: @unchecked Sendable {
        var contents: [Data?] = []
    }

    /// A delivered file, its replacement beside it and a free slot.
    private func replacement() throws -> (delivered: URL, temp: URL, slot: URL, stamp: FileStamp) {
        let root = try tempRoot()
        let delivered = root.appendingPathComponent("delivered.pdf")
        let temp = root.appendingPathComponent(".toolbox-new.pdf")
        try Data("old-version".utf8).write(to: delivered)
        try Data("new-version".utf8).write(to: temp)
        return (delivered, temp, root.appendingPathComponent("previous.pdf"),
                try XCTUnwrap(FileStamp(delivered)))
    }

    func testLandingOnATakenNameUsesTheNextOneAndLeavesTheOtherFile() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)
        let temp = root.appendingPathComponent(".toolbox-new.pdf")
        let taken = root.appendingPathComponent("report-compressed.pdf")
        let free = root.appendingPathComponent("report-compressed-1.pdf")
        try Data("ours".utf8).write(to: temp)
        try Data("theirs".utf8).write(to: taken)

        let landed = try await store.land(temp, as: taken) { free }

        XCTAssertEqual(landed.url, free)
        XCTAssertEqual(try Data(contentsOf: free), Data("ours".utf8))
        XCTAssertEqual(try Data(contentsOf: taken), Data("theirs".utf8))
        XCTAssertEqual(landed.stamp, FileStamp(free))
    }

    func testLandingGivesUpOnASupplierThatOnlyOffersTakenNames() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)
        let temp = root.appendingPathComponent(".toolbox-new.pdf")
        let taken = root.appendingPathComponent("report-compressed.pdf")
        try Data("ours".utf8).write(to: temp)
        try Data("theirs".utf8).write(to: taken)

        do {
            _ = try await store.land(temp, as: taken) { taken }
            XCTFail("a name that stays taken must end the attempts")
        } catch {
            XCTAssertEqual((error as? SaveFailure)?.reason, .nameTaken, "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: taken), Data("theirs".utf8))
    }

    func testReplacingAChangedFileChangesNothing() async throws {
        let files = try replacement()
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent())
        try Data("the person's own notes".utf8).write(to: files.delivered)

        do {
            _ = try await store.replace(files.delivered, with: files.temp, expecting: files.stamp,
                                        parking: files.slot, parkingRequired: false)
            XCTFail("a changed file must not be replaced")
        } catch {
            XCTAssertEqual(error as? RunnerUpStore.ReplaceError, .changed, "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: files.delivered), Data("the person's own notes".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.slot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.temp.path))
    }

    func testAnEditSavedWhileTheOldVersionIsCopiedIsKept() async throws {
        let files = try replacement()
        let delivered = files.delivered
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent()) { step in
            if step == .copied { try? Data("the person's own notes".utf8).write(to: delivered) }
        }

        _ = try? await store.replace(delivered, with: files.temp, expecting: files.stamp,
                                     parking: files.slot, parkingRequired: false)

        XCTAssertEqual(try Data(contentsOf: delivered), Data("the person's own notes".utf8))
    }

    /// Flushing can take long on a slow disk, so the file is compared after it.
    func testAnEditSavedWhileTheNewFileIsFlushedIsKept() async throws {
        let files = try replacement()
        let delivered = files.delivered
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent()) { step in
            if step == .flushed { try? Data("the person's own notes".utf8).write(to: delivered) }
        }

        _ = try? await store.replace(delivered, with: files.temp, expecting: files.stamp,
                                     parking: files.slot, parkingRequired: false)

        XCTAssertEqual(try Data(contentsOf: delivered), Data("the person's own notes".utf8))
    }

    func testAnEditSavedRightAfterTheRenameIsNotStampedAsOurs() async throws {
        let files = try replacement()
        let delivered = files.delivered
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent()) { step in
            if step == .renamed { try? Data("the person's own notes".utf8).write(to: delivered) }
        }

        let replaced = try await store.replace(delivered, with: files.temp, expecting: files.stamp,
                                               parking: files.slot, parkingRequired: false)

        XCTAssertNil(replaced.stamp)
    }

    func testAnEditSavedAsAFileLandsIsNotStampedAsOurs() async throws {
        let root = try tempRoot()
        let temp = root.appendingPathComponent(".toolbox-new.pdf")
        let name = root.appendingPathComponent("report-compressed.pdf")
        try Data("ours".utf8).write(to: temp)
        let store = RunnerUpStore(rootOverride: root) { _ in
            try? Data("the person's own notes".utf8).write(to: name)
        }

        let landed = try await store.land(temp, as: name) { name }

        XCTAssertNil(landed.stamp)
    }

    /// Quitting at any step must find the old version or the new one under the delivered name.
    func testTheDeliveredNameHoldsAWholeFileAtEveryStep() async throws {
        let files = try replacement()
        let delivered = files.delivered
        let seen = Seen()
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent()) { _ in
            seen.contents.append(try? Data(contentsOf: delivered))
        }

        _ = try await store.replace(delivered, with: files.temp, expecting: files.stamp,
                                    parking: files.slot, parkingRequired: true)

        // Copied, flushed, renamed.
        XCTAssertEqual(seen.contents, ["old-version", "old-version", "new-version"].map { Data($0.utf8) })
        XCTAssertEqual(try Data(contentsOf: files.slot), Data("old-version".utf8))
    }

    // MARK: locked files and the slot

    private func setLocked(_ locked: Bool, _ url: URL) throws {
        try FileManager.default.setAttributes([.immutable: locked], ofItemAtPath: url.path)
    }

    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A delivered file and a parked version, in folders of their own.
    private func switchable() throws -> (shipped: URL, runnerUp: URL, cache: URL, store: RunnerUpStore) {
        let root = try tempRoot()
        let delivery = root.appendingPathComponent("delivery", isDirectory: true)
        try FileManager.default.createDirectory(at: delivery, withIntermediateDirectories: true)
        let cache = root.appendingPathComponent("cache", isDirectory: true)
        let store = RunnerUpStore(rootOverride: cache)
        let shipped = delivery.appendingPathComponent("shipped.pdf")
        let runnerUp = cache.appendingPathComponent("runner-up.pdf")
        try Data("shipped-content".utf8).write(to: shipped)
        try Data("runner-up-content".utf8).write(to: runnerUp)
        return (shipped, runnerUp, cache, store)
    }

    func testALockedDeliveredFileIsRefusedAndNothingIsLeftBehind() async throws {
        let files = try switchable()
        try setLocked(true, files.shipped)
        defer { try? setLocked(false, files.shipped) }

        do {
            _ = try await files.store.switchVersions(
            shipped: files.shipped, runnerUp: files.runnerUp,
            expecting: try XCTUnwrap(FileStamp(files.shipped)))
            XCTFail("a locked file must not be replaced")
        } catch {
            XCTAssertEqual(error as? RunnerUpStore.ReplaceError, .locked, "\(error)")
        }

        XCTAssertTrue(FileManager.default.isLocked(files.shipped), "their lock is theirs to lift")
        XCTAssertEqual(try Data(contentsOf: files.shipped), Data("shipped-content".utf8))
        XCTAssertEqual(try Data(contentsOf: files.runnerUp), Data("runner-up-content".utf8))
        XCTAssertEqual(try names(in: files.shipped.deletingLastPathComponent()), ["shipped.pdf"])
        XCTAssertEqual(try names(in: files.cache), ["runner-up.pdf"])
    }

    func testALockedParkedVersionCanBeSwitchedTo() async throws {
        let files = try switchable()
        try setLocked(true, files.runnerUp)
        defer {
            try? setLocked(false, files.runnerUp)
            try? setLocked(false, files.shipped)
        }

        _ = try await files.store.switchVersions(
            shipped: files.shipped, runnerUp: files.runnerUp,
            expecting: try XCTUnwrap(FileStamp(files.shipped)))

        XCTAssertEqual(try Data(contentsOf: files.shipped), Data("runner-up-content".utf8))
        XCTAssertEqual(try Data(contentsOf: files.runnerUp), Data("shipped-content".utf8))
        XCTAssertFalse(FileManager.default.isLocked(files.shipped))
        XCTAssertEqual(try names(in: files.shipped.deletingLastPathComponent()), ["shipped.pdf"])
        XCTAssertEqual(try names(in: files.cache), ["runner-up.pdf"])
    }

    func testALockedHiddenFileCanStillLand() async throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)
        let temp = root.appendingPathComponent(".toolbox-new.pdf")
        let name = root.appendingPathComponent("report.pdf")
        try Data("ours".utf8).write(to: temp)
        try setLocked(true, temp)
        defer {
            try? setLocked(false, temp)
            try? setLocked(false, name)
        }

        _ = try await store.land(temp, as: name) { name }

        XCTAssertEqual(try Data(contentsOf: name), Data("ours".utf8))
        XCTAssertFalse(FileManager.default.isLocked(name))
    }

    /// An older version quitting beside this one empties the cache both share, this copy's folder
    /// with it.
    func testAVersionIsStillKeptAfterTheCacheFolderWasRemoved() async throws {
        let files = try replacement()
        let cache = files.slot.deletingLastPathComponent().appendingPathComponent("cache", isDirectory: true)
        let store = RunnerUpStore(rootOverride: cache)
        try FileManager.default.removeItem(at: cache)

        let written = try await store.replace(files.delivered, with: files.temp, expecting: files.stamp,
                                              parking: cache.appendingPathComponent("previous.pdf"),
                                              parkingRequired: true)

        XCTAssertTrue(written.parked)
        XCTAssertEqual(try Data(contentsOf: cache.appendingPathComponent("previous.pdf")), Data("old-version".utf8))
    }

    func testANameIsReservedInACacheFolderThatIsThere() throws {
        let cache = try tempRoot().appendingPathComponent("cache", isDirectory: true)
        let store = RunnerUpStore(rootOverride: cache)
        try FileManager.default.removeItem(at: cache)
        var reserved: Set<String> = []

        _ = store.reserveURL(for: URL(fileURLWithPath: "/tmp/report.pdf"), reserving: &reserved)

        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
    }

    func testSweepRemovesALockedLeftover() throws {
        let root = try tempRoot()
        let store = RunnerUpStore(rootOverride: root)
        let leftover = root.appendingPathComponent("old.pdf")
        try Data("a".utf8).write(to: leftover)
        try setLocked(true, leftover)
        defer { try? setLocked(false, leftover) }

        store.sweepStale(isOnlyCopy: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A folder where the slot should be would stop the copy only after the file was replaced.
    func testASlotThatCannotTakeTheCopyIsFoundBeforeAnythingChanges() async throws {
        let files = try replacement()
        let store = RunnerUpStore(rootOverride: files.slot.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: files.slot, withIntermediateDirectories: false)

        do {
            _ = try await store.replace(files.delivered, with: files.temp, expecting: files.stamp,
                                        parking: files.slot, parkingRequired: true)
            XCTFail("the old version could not have been kept")
        } catch {
            XCTAssertEqual(error as? RunnerUpStore.ReplaceError, .notParked(diskFull: false), "\(error)")
        }

        XCTAssertEqual(try Data(contentsOf: files.delivered), Data("old-version".utf8))
    }

    func testTheCopyIsTriedAgainOnceTheSlotIsCleared() async throws {
        let files = try replacement()
        let slot = files.slot
        let store = RunnerUpStore(rootOverride: slot.deletingLastPathComponent()) { step in
            if step == .renamed {
                try? FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
            }
        }

        let replaced = try await store.replace(files.delivered, with: files.temp, expecting: files.stamp,
                                               parking: slot, parkingRequired: true)

        XCTAssertTrue(replaced.parked)
        XCTAssertEqual(try Data(contentsOf: slot), Data("old-version".utf8))
    }

    func testACopyThatNeverReachesTheSlotIsReportedAsNotParked() async throws {
        let files = try replacement()
        let cache = files.slot.deletingLastPathComponent()
        try Data("stale".utf8).write(to: files.slot)
        let store = RunnerUpStore(rootOverride: cache) { step in
            guard step == .renamed else { return }
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: cache.path)) ?? [] where name.hasSuffix(".part") {
                try? fm.removeItem(at: cache.appendingPathComponent(name))
            }
        }

        let replaced = try await store.replace(files.delivered, with: files.temp, expecting: files.stamp,
                                               parking: files.slot, parkingRequired: true)

        XCTAssertFalse(replaced.parked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.slot.path))
        XCTAssertEqual(try Data(contentsOf: files.delivered), Data("new-version".utf8))
    }
}
