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
        guard !environment.keys.contains(where: { $0.hasPrefix("XCTest") }),
              let bundleID = Bundle.main.bundleIdentifier else { return }
        let launched = Date()
        let me = ProcessInfo.processInfo.processIdentifier
        // Another copy's working folders are in use, not left over.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains(where: { $0.processIdentifier != me }) else { return }
        DispatchQueue.global(qos: .utility).async {
            sweep(FileManager.default.temporaryDirectory, createdBefore: launched)
        }
    }

    /// The temporary folder is shared with other programs, so only names Toolbox makes are touched:
    /// `Toolbox/<UUID>` (compression), `toolbox-gs-<UUID>` (Ghostscript) and
    /// `Toolbox-update-<UUID>` (updates). Anything newer than the launch belongs to this run.
    static func sweep(_ temporary: URL, createdBefore cutoff: Date) {
        let fm = FileManager.default
        func entries(_ folder: URL) -> [URL] {
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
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
            guard let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  created < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
