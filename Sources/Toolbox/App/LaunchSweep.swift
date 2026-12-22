// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit

/// Removes the working folders a quit or a crash left in the temporary folder. They can hold copies
/// of a person's PDFs, and the `defer` that removes them never ran.
enum LaunchSweep {
    static func run() {
        let environment = ProcessInfo.processInfo.environment
        guard !environment.keys.contains(where: { $0.hasPrefix("XCTest") }) else { return }
        // A folder changed just before the launch may belong to a copy that is starting too.
        let cutoff = Date(timeIntervalSinceNow: -5 * 60)
        let me = ProcessInfo.processInfo.processIdentifier
        DispatchQueue.global(qos: .utility).async {
            sweep(FileManager.default.temporaryDirectory, changedBefore: cutoff, me: me) {
                NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleIdentifier) }
            }
        }
    }

    /// The temporary folder is shared with other programs, so only names Toolbox makes are touched:
    /// `Toolbox/<UUID>` (compression), `toolbox-gs-<UUID>` (Ghostscript) and
    /// `Toolbox-update-<UUID>` (updates). Every copy of Toolbox shares these, so nothing is removed
    /// while another one runs, whatever its bundle id.
    static func sweep(_ temporary: URL, changedBefore cutoff: Date, me: pid_t,
                      running: () -> [(pid: pid_t, bundleID: String?)]) {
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
        for url in mine {
            guard let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate, changed < cutoff else { continue }
            // Asked before each removal: a copy can start while the sweep is under way.
            guard !running().contains(where: { $0.pid != me && isToolbox($0.bundleID) }) else { return }
            try? fm.removeItem(at: url)
        }
    }

    private static func isToolbox(_ bundleID: String?) -> Bool {
        bundleID == "com.toolbox.app" || bundleID?.hasPrefix("com.toolbox.app.") == true
    }
}
