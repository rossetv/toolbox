// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit

/// Opens versions of a file for a person to look at. A parked version lives in a hidden cache that
/// is emptied later, so anything saved into it would be lost: what opens is a read-only copy.
enum VersionPreview {

    /// Opens all of `versions` or, when a copy cannot be made, none, and returns false.
    @MainActor
    static func open(_ versions: [(key: VersionCardKey, version: FileVersion)], of original: URL) async -> Bool {
        var urls: [URL] = []
        for (key, version) in versions {
            guard let url = try? await url(for: key, version: version, of: original) else { return false }
            urls.append(url)
        }
        urls.forEach { NSWorkspace.shared.open($0) }
        return true
    }

    /// Not on the main actor: copying a large file must not stall the window.
    static func url(for key: VersionCardKey, version: FileVersion, of original: URL) async throws -> URL {
        guard key == .runnerUp || key == .previous else { return version.url }
        let fm = FileManager.default
        // The folder shape the launch sweep removes.
        let folder = fm.temporaryDirectory
            .appendingPathComponent("Toolbox", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var stem = original.deletingPathExtension().lastPathComponent
        // A file name holds 255 bytes, and the label and extension need their share.
        while stem.utf8.count > 200 { stem.removeLast() }
        let copy = folder.appendingPathComponent("\(stem) (\(label(version.variant))).pdf")
        try fm.copyItem(at: version.url, to: copy)
        fm.unlockCopy(at: copy)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: copy.path)
        return copy
    }

    private static func label(_ variant: EngineVariant) -> String {
        switch variant {
        case .mrc: return "Rebuilt"
        case .plain: return "Photographs"
        case .original: return "Original"
        }
    }
}
