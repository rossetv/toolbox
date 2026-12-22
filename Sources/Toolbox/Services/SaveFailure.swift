// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Why a result could not be written where it was meant to go, in words for the row. Names only
/// the destination folder: the underlying error usually names a temporary file.
struct SaveFailure: LocalizedError, Equatable {
    enum Reason: Equatable {
        case noPermission, folderGone, diskFull, startupDiskFull, nameTaken, other
    }

    let reason: Reason
    let folder: String

    init(_ error: Error, saving destination: URL) {
        let directory = destination.deletingLastPathComponent()
        folder = directory.lastPathComponent
        reason = Self.reason(for: error as NSError, in: directory)
    }

    private init() {
        reason = .startupDiskFull
        folder = ""
    }

    /// A full disk met while working in the temporary folder, where the destination is not at
    /// fault.
    static let startupDiskFull = SaveFailure()

    static func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return [error, underlying].compactMap { $0 }.contains { cause in
            switch (cause.domain, cause.code) {
            case (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError),
                 (NSPOSIXErrorDomain, Int(ENOSPC)), (NSPOSIXErrorDomain, Int(EDQUOT)):
                return true
            default:
                return false
            }
        }
    }

    private static func reason(for error: NSError, in directory: URL) -> Reason {
        if isOutOfSpace(error) { return .diskFull }
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        for cause in [error, underlying].compactMap({ $0 }) {
            switch (cause.domain, cause.code) {
            case (NSCocoaErrorDomain, NSFileWriteFileExistsError), (NSPOSIXErrorDomain, Int(EEXIST)):
                return .nameTaken
            default:
                continue
            }
        }
        // The folder itself is the surest witness: a failed write is often reported only as a
        // missing file or an unknown error.
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) { return .folderGone }
        // A folder can look writable and still refuse, as privacy protection does.
        for cause in [error, underlying].compactMap({ $0 }) {
            switch (cause.domain, cause.code) {
            case (NSCocoaErrorDomain, NSFileWriteNoPermissionError),
                 (NSPOSIXErrorDomain, Int(EACCES)), (NSPOSIXErrorDomain, Int(EPERM)):
                return .noPermission
            default:
                continue
            }
        }
        if !fm.isWritableFile(atPath: directory.path) { return .noPermission }
        return .other
    }

    /// What went wrong, alone, for a row that has its own next step to offer.
    var summary: String {
        switch reason {
        case .noPermission: return "Can’t save to “\(folder)”: no permission."
        case .folderGone: return "The folder “\(folder)” no longer exists."
        case .diskFull: return "Not enough space on “\(folder)”."
        case .startupDiskFull: return "Your Mac’s startup disk is full."
        case .nameTaken: return "A file with this name is now in “\(folder)”."
        case .other: return "Couldn’t save to “\(folder)”."
        }
    }

    var errorDescription: String? {
        let next: String
        switch reason {
        case .noPermission: next = "Choose another folder, then add the file again."
        case .folderGone: next = "Choose another, then add the file again."
        case .diskFull: next = "Free some space, then add the file again."
        case .startupDiskFull: next = "Free up some space, then add the file again."
        case .nameTaken: next = "Add the file again to save under a new name."
        case .other: next = "Check the folder, then add the file again."
        }
        return "\(summary) \(next)"
    }
}

extension FileManager {
    /// Whether Finder shows the file as locked. Such a file can be neither renamed nor removed.
    func isLocked(_ url: URL) -> Bool {
        (try? attributesOfItem(atPath: url.path))?[.immutable] as? Bool == true
    }

    /// Only for files Toolbox made, never the person's own: `copyItem` carries a lock over to the
    /// copy.
    func unlockCopy(at url: URL) {
        if isLocked(url) { try? setAttributes([.immutable: false], ofItemAtPath: url.path) }
    }

    /// `moveItem` that cannot replace a file which appears between its check of the name and its
    /// rename.
    func moveItemExclusively(at source: URL, to destination: URL) throws {
        if renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        switch code {
        // The volume has no exclusive rename, as on exFAT and FAT.
        case ENOTSUP, EINVAL: try renameOverClaimedName(at: source, to: destination)
        // A rename cannot cross volumes; `moveItem` copies, and refuses a name it finds taken.
        case EXDEV: try moveItem(at: source, to: destination)
        default: throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// The exclusive move in two steps: takes the name with an empty file, which fails if anything
    /// holds it, then renames over that file.
    func renameOverClaimedName(at source: URL, to destination: URL) throws {
        let claim = open(destination.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard claim >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(claim)
        guard rename(source.path, destination.path) == 0 else {
            let code = errno
            unlink(destination.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
