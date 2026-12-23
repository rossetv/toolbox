// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit

/// Removes the working folders a quit or a crash left in the temporary folder. They can hold copies
/// of a person's PDFs, and the `defer` that removes them never ran. An update's disk image can also
/// be left mounted, and a hidden file beside a person's own.
enum LaunchSweep {
    /// What the sweep at launch looks at. A test puts its own in place.
    struct Launch {
        var environment = ProcessInfo.processInfo.environment
        var temporary = FileManager.default.temporaryDirectory
        var running: @Sendable () -> [(pid: pid_t, bundleID: String?)] = { LaunchSweep.runningApps() }
    }

    static func run(_ launch: Launch = Launch()) {
        // A test run is not the app: nothing of the person's is swept from it.
        guard !launch.environment.keys.contains(where: { $0.hasPrefix("XCTest") }) else { return }
        // Anything newer than the launch may be this run's own.
        let launched = NSRunningApplication.current.launchDate ?? Date()
        let me = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async {
            sweep(launch.temporary, launchedAt: launched, me: me,
                  running: launch.running, hdiutil: hdiutil)
            // Last: a person's folder may be on a disk that is slow to answer.
            WorkFiles.shared.sweepRecorded { isAlone(me, among: launch.running()) }
        }
    }

    /// Whether no other copy of Toolbox is running, whatever its bundle id. Every copy shares the
    /// temporary folder, the cache and the support folder.
    static var isOnlyCopy: Bool {
        isAlone(ProcessInfo.processInfo.processIdentifier, among: runningApps())
    }

    static func isAlone(_ me: pid_t, among running: [(pid: pid_t, bundleID: String?)]) -> Bool {
        !running.contains { $0.pid != me && isToolbox($0.bundleID) }
    }

    static func runningApps() -> [(pid: pid_t, bundleID: String?)] {
        NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleIdentifier) }
    }

    static func hdiutil(_ arguments: [String]) -> Data? {
        guard let result = try? SystemTool.run("/usr/bin/hdiutil", arguments, timeLimit: 30),
              result.status == 0 else { return nil }
        return result.stdout
    }

    /// The temporary folder is shared with other programs, so only names Toolbox makes are touched:
    /// `Toolbox/<UUID>` (compression), `toolbox-gs-<UUID>` (Ghostscript) and
    /// `Toolbox-update-<UUID>` (updates). Every copy of Toolbox shares these, so nothing is removed
    /// while another one runs, whatever its bundle id. `hdiutil` returns what the tool printed, or
    /// nil when it failed.
    static func sweep(_ temporary: URL, launchedAt launch: Date, me: pid_t,
                      running: () -> [(pid: pid_t, bundleID: String?)],
                      hdiutil: ([String]) -> Data?) {
        let fm = FileManager.default
        func entries(_ folder: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: folder,
                                         includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        }
        func isUUID(_ name: String, after prefix: String) -> Bool {
            name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
        let mine = entries(temporary).filter {
            isUUID($0.lastPathComponent, after: "toolbox-gs-")
                || isUUID($0.lastPathComponent, after: "Toolbox-update-")
        } + entries(temporary.appendingPathComponent("Toolbox", isDirectory: true)).filter {
            isUUID($0.lastPathComponent, after: "")
        }
        let stale = mine.filter {
            guard let changed = try? $0.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { return false }
            return changed < launch
        }
        // Asked before each removal: a copy can start while the sweep is under way.
        func alone() -> Bool { isAlone(me, among: running()) }
        let updates = stale.filter { $0.lastPathComponent.hasPrefix("Toolbox-update-") }
        // First, so that a slow `hdiutil` cannot hold up the removal of anyone's PDFs.
        for url in stale where !updates.contains(url) {
            guard alone() else { return }
            WorkFiles.delete(url)
        }
        guard !updates.isEmpty, alone(), let images = attachedImages(hdiutil) else { return }
        for folder in updates {
            removeUpdateFolder(folder, detaching: images, hdiutil: hdiutil, while: alone)
        }
    }

    /// Removes an update's folder, detaching first any image of it still mounted. It is left for a
    /// later launch when one will not detach, or they cannot be listed.
    static func removeUpdateFolder(_ folder: URL, hdiutil: ([String]) -> Data? = LaunchSweep.hdiutil) {
        guard FileManager.default.fileExists(atPath: folder.path),
              let images = attachedImages(hdiutil) else { return }
        removeUpdateFolder(folder, detaching: images, hdiutil: hdiutil, while: { true })
    }

    private static func removeUpdateFolder(_ folder: URL, detaching images: [(path: String, device: String?)],
                                           hdiutil: ([String]) -> Data?, while mayGoOn: () -> Bool) {
        let inside = folder.canonicalPath + "/"
        var stillMounted = false
        // By where the image file is, never by volume name: anyone's volume can be "Toolbox".
        for image in images where URL(fileURLWithPath: image.path).canonicalPath.hasPrefix(inside) {
            guard mayGoOn() else { return }
            if let device = image.device, hdiutil(["detach", device, "-quiet"]) != nil { continue }
            stillMounted = true
        }
        guard mayGoOn() else { return }
        if !stillMounted { try? FileManager.default.removeItem(at: folder) }
    }

    /// Every attached disk image and its whole-disk device, or nil when they cannot be listed.
    private static func attachedImages(
        _ hdiutil: ([String]) -> Data?
    ) -> [(path: String, device: String?)]? {
        guard let data = hdiutil(["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]]
        else { return nil }
        return images.compactMap { image in
            guard let path = image["image-path"] as? String else { return nil }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            // The shortest name is the disk itself (disk4, not disk4s1): detaching it frees all.
            let device = entities.compactMap { $0["dev-entry"] as? String }
                .min { ($0.count, $0) < ($1.count, $1) }
            return (path, device)
        }
    }

    private static func isToolbox(_ bundleID: String?) -> Bool {
        bundleID == "com.toolbox.app" || bundleID?.hasPrefix("com.toolbox.app.") == true
    }
}
