// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class LaunchSweepTests: XCTestCase {

    private var temporary: URL!

    override func setUpWithError() throws {
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporary)
    }

    private func make(_ names: [String]) throws {
        for name in names {
            try FileManager.default.createDirectory(at: temporary.appendingPathComponent(name),
                                                    withIntermediateDirectories: true)
        }
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: temporary.appendingPathComponent(name).path)
    }

    private func app(_ pid: pid_t, _ bundleID: String?) -> (pid: pid_t, bundleID: String?) {
        (pid, bundleID)
    }

    private func sweep(launchedAt launch: Date = Date(timeIntervalSinceNow: 60),
                       running: () -> [(pid: pid_t, bundleID: String?)] = { [] },
                       hdiutil: (([String]) -> Data?)? = nil) {
        LaunchSweep.sweep(temporary, launchedAt: launch, me: 1, running: running,
                          hdiutil: hdiutil ?? FakeImages([]).run)
    }

    /// Stands in for `hdiutil`: lists the given images and records what it is asked to detach.
    private final class FakeImages {
        var detached: [String] = []
        var detachSucceeds = true
        private let images: [(path: String, device: String)]

        init(_ images: [(path: String, device: String)]) { self.images = images }

        func run(_ arguments: [String]) -> Data? {
            if arguments.first == "detach" {
                detached.append(arguments[1])
                return detachSucceeds ? Data() : nil
            }
            let list = images.map { image in
                ["image-path": image.path,
                 "system-entities": [["dev-entry": image.device + "s1"], ["dev-entry": image.device]]]
                    as [String: Any]
            }
            return try? PropertyListSerialization.data(fromPropertyList: ["images": list],
                                                       format: .xml, options: 0)
        }
    }

    /// An update folder holding a disk image, and that image's path as `hdiutil` reports it: with
    /// every link resolved.
    private func makeUpdate() throws -> (folder: String, image: String) {
        let folder = "Toolbox-update-\(UUID().uuidString)"
        try make([folder])
        let image = temporary.appendingPathComponent("\(folder)/Toolbox.dmg")
        try Data().write(to: image)
        return (folder, image.canonicalPath)
    }

    /// Kept alive: the delegate takes over the app's open events as it launches.
    private static var delegates: [AppDelegate] = []

    @MainActor
    func testLaunchingTheAppRemovesWhatEarlierRunsLeft() async throws {
        let saved = WorkFiles.shared
        let records = temporary.appendingPathComponent("hidden-files")
        WorkFiles.shared = WorkFiles(records: records)
        defer { WorkFiles.shared = saved }
        let folder = "toolbox-gs-\(UUID().uuidString)"
        try make([folder])
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -86400)],
            ofItemAtPath: temporary.appendingPathComponent(folder).path)
        let hidden = WorkFiles.hiddenFile(.delivery, beside: temporary.appendingPathComponent("report.pdf"))
        try WorkFiles(records: records).claim(hidden)
        try Data().write(to: hidden)
        let delegate = AppDelegate()
        Self.delegates.append(delegate)
        delegate.launch = LaunchSweep.Launch(environment: [:], temporary: temporary, running: { [] })

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        try await waitUntil(timeout: 5) {
            !self.exists(folder) && !FileManager.default.fileExists(atPath: hidden.path)
        }
    }

    func testOnlyToolboxsOwnLeftoversAreRemoved() throws {
        let id = UUID().uuidString
        let leftovers = ["Toolbox/\(id)", "toolbox-gs-\(id)", "Toolbox-update-\(id)"]
        let others = ["Toolbox/notes", "toolbox-gs-notes", "Toolbox-update-notes", id, "other-\(id)"]
        try make(leftovers + others)

        sweep()

        XCTAssertEqual(leftovers.filter(exists), [])
        XCTAssertEqual(others.filter(exists), others)
    }

    func testAFolderLeftJustBeforeTheLaunchGoesAndOneChangedSinceStays() throws {
        let launch = Date(timeIntervalSince1970: 1_800_000_000)
        let left = "toolbox-gs-\(UUID().uuidString)"
        let since = "toolbox-gs-\(UUID().uuidString)"
        try make([left, since])
        for (name, offset) in [(left, -60.0), (since, 60.0)] {
            // Both created long ago: it is the last change that counts.
            try FileManager.default.setAttributes(
                [.creationDate: launch - 3600, .modificationDate: launch + offset],
                ofItemAtPath: temporary.appendingPathComponent(name).path)
        }

        sweep(launchedAt: launch)

        XCTAssertFalse(exists(left))
        XCTAssertTrue(exists(since))
    }

    func testNothingIsRemovedWhileAnyOtherCopyRuns() throws {
        let name = "toolbox-gs-\(UUID().uuidString)"
        try make([name])

        for other in ["com.toolbox.app", "com.toolbox.app.dev", "com.toolbox.app.devE"] {
            sweep { [app(2, other)] }

            XCTAssertTrue(exists(name), other)
        }
    }

    func testThisProcessAndOtherAppsDoNotStopTheSweep() throws {
        let name = "toolbox-gs-\(UUID().uuidString)"
        try make([name])

        sweep {
            [app(1, "com.toolbox.app"), app(2, "com.toolbox.apple"), app(3, "com.example.other"), app(4, nil)]
        }

        XCTAssertFalse(exists(name))
    }

    func testACopyThatStartsDuringTheSweepStopsIt() throws {
        let names = (0..<2).map { _ in "toolbox-gs-\(UUID().uuidString)" }
        try make(names)
        var looks = 0

        sweep {
            looks += 1
            return looks == 1 ? [] : [app(2, "com.toolbox.app")]
        }

        XCTAssertEqual(names.filter(exists).count, 1)
    }

    func testOurMountedUpdateImageIsDetachedAndAStrangersIsNot() throws {
        let update = try makeUpdate()
        try make(["Toolbox-update-notes"])
        let lookalike = temporary.appendingPathComponent("Toolbox-update-notes/Toolbox.dmg")
        try Data().write(to: lookalike)
        let images = FakeImages([(update.image, "/dev/disk4"), ("/Users/Shared/Toolbox.dmg", "/dev/disk5"),
                                 (lookalike.canonicalPath, "/dev/disk6")])

        sweep(hdiutil: images.run)

        XCTAssertEqual(images.detached, ["/dev/disk4"])
        XCTAssertFalse(exists(update.folder))
    }

    func testNoImageIsDetachedWhileAnotherCopyRuns() throws {
        let update = try makeUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])

        sweep(running: { [app(2, "com.toolbox.app")] }, hdiutil: images.run)

        XCTAssertEqual(images.detached, [])
        XCTAssertTrue(exists(update.folder))
    }

    func testAnImageMountedSinceTheLaunchIsLeft() throws {
        let update = try makeUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])

        sweep(launchedAt: Date(timeIntervalSinceNow: -60), hdiutil: images.run)

        XCTAssertEqual(images.detached, [])
        XCTAssertTrue(exists(update.folder))
    }

    func testAFolderWhoseImageWillNotDetachIsKept() throws {
        let update = try makeUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])
        images.detachSucceeds = false

        sweep(hdiutil: images.run)

        XCTAssertEqual(images.detached, ["/dev/disk4"])
        XCTAssertTrue(exists(update.folder))
    }

    /// An update folder old enough for the start of the next update to take it.
    private func makeOldUpdate() throws -> (folder: String, image: String) {
        let update = try makeUpdate()
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -7200)],
            ofItemAtPath: temporary.appendingPathComponent(update.folder).path)
        return update
    }

    func testStartingAnUpdateDetachesAnImageBeforeRemovingItsFolder() throws {
        let update = try makeOldUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])

        SelfUpdater.sweepStaleWorkDirectories(in: temporary, isOnlyCopy: { true }, hdiutil: images.run)

        XCTAssertEqual(images.detached, ["/dev/disk4"])
        XCTAssertFalse(exists(update.folder))
    }

    func testStartingAnUpdateKeepsAFolderWhoseImageWillNotDetach() throws {
        let update = try makeOldUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])
        images.detachSucceeds = false

        SelfUpdater.sweepStaleWorkDirectories(in: temporary, isOnlyCopy: { true }, hdiutil: images.run)

        XCTAssertTrue(exists(update.folder))
    }

    func testStartingAnUpdateLeavesEveryFolderWhileAnotherCopyRuns() throws {
        let update = try makeOldUpdate()
        let images = FakeImages([(update.image, "/dev/disk4")])

        SelfUpdater.sweepStaleWorkDirectories(in: temporary, isOnlyCopy: { false }, hdiutil: images.run)

        XCTAssertEqual(images.detached, [])
        XCTAssertTrue(exists(update.folder))
    }

    func testAnUpdateFolderIsKeptWhenTheMountedImagesCannotBeListed() throws {
        let update = try makeOldUpdate()

        LaunchSweep.removeUpdateFolder(temporary.appendingPathComponent(update.folder), hdiutil: { _ in nil })

        XCTAssertTrue(exists(update.folder))
    }

    func testUpdateFoldersAreKeptWhenTheMountedImagesCannotBeListed() throws {
        let update = try makeUpdate()
        let other = "toolbox-gs-\(UUID().uuidString)"
        try make([other])

        sweep(hdiutil: { _ in nil })

        XCTAssertTrue(exists(update.folder))
        XCTAssertFalse(exists(other))
    }
}
