// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What Toolbox has on disk only while it works: its private folders in the temporary folder, and
/// the hidden files it makes beside a person's own. A quit removes those still there. A hidden file
/// is also written down in Toolbox's support folder before it is made, so that the next launch can
/// remove what a crash left.
final class WorkFiles: @unchecked Sendable {

    /// A test puts its own in place of it.
    static var shared = WorkFiles(records: HistoryStore.productionDirectory
        .appendingPathComponent("hidden-files", isDirectory: true))

    /// The hidden files Toolbox makes, by what each is for.
    enum Hidden: String, CaseIterable {
        case delivery = ""
        case pass = "pass-"
        case recompress = "recompress-"
        case ocr = "ocr-"
        case original = "original-"
        case switching = "switch-"
    }

    /// One small file for each hidden file, holding its path and nothing else. No two copies of
    /// Toolbox write the same one.
    private let records: URL
    private let lock = NSLock()
    private var folders: Set<String> = []
    /// The path of each hidden file in use, by its name, which no two share.
    private var hidden: [String: String] = [:]
    private var children: [Process] = []
    private var isClosed = false

    init(records: URL) {
        self.records = records
    }

    // MARK: private folders

    /// Throws once a quit has removed what there was.
    func makeFolder(_ folder: URL, attributes: [FileAttributeKey: Any]? = nil) throws {
        try lock.withLock {
            guard !isClosed else { throw CancellationError() }
            folders.insert(folder.path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: attributes)
        }
    }

    func removeFolder(_ folder: URL) {
        guard Self.delete(folder) else { return }
        lock.withLock { _ = folders.remove(folder.path) }
    }

    /// Removes a folder that is Toolbox's own, with all it holds. True when nothing is left.
    @discardableResult
    static func delete(_ folder: URL) -> Bool {
        let fm = FileManager.default
        for _ in 0..<3 {
            do {
                try fm.removeItem(at: folder)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch {
                // A file's lock in Finder comes with a copy of it, and keeps the folder from removal.
                let held = fm.enumerator(at: folder, includingPropertiesForKeys: nil)
                while let file = held?.nextObject() as? URL { fm.unlockCopy(at: file) }
                // And a process just killed may still be writing.
                usleep(20_000)
            }
        }
        return false
    }

    // MARK: hidden files

    /// A name for a hidden file beside `url`. Nothing is made: `claim` it first.
    static func hiddenFile(_ kind: Hidden, beside url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".toolbox-\(kind.rawValue)\(UUID().uuidString).pdf")
    }

    static func isHiddenName(_ name: String) -> Bool {
        Hidden.allCases.contains { kind in
            let prefix = ".toolbox-" + kind.rawValue
            guard name.hasPrefix(prefix), name.hasSuffix(".pdf") else { return false }
            let id = String(name.dropFirst(prefix.count).dropLast(4))
            return UUID(uuidString: id)?.uuidString == id
        }
    }

    /// Writes `file` down. Call before making it. Throws once a quit has removed what there was.
    func claim(_ file: URL) throws {
        let name = file.lastPathComponent
        let path = file.deletingLastPathComponent().canonical.appendingPathComponent(name).path
        try lock.withLock {
            guard !isClosed else { throw CancellationError() }
            hidden[name] = path
            // Best effort: a support folder that cannot be written to must not stop a save.
            try? FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
            try? Data(path.utf8).write(to: record(of: name), options: .atomic)
        }
    }

    /// Forgets `file` once it has gone. It stays written down while its folder cannot be reached.
    func release(_ file: URL) {
        let name = file.lastPathComponent
        guard let path = lock.withLock({ hidden[name] }) else { return }
        var info = stat()
        guard lstat(path, &info) != 0, errno == ENOENT,
              stat((path as NSString).deletingLastPathComponent, &info) == 0 else { return }
        lock.withLock {
            hidden[name] = nil
            _ = unlink(record(of: name).path)
        }
    }

    // MARK: child processes

    func started(_ child: Process) {
        lock.withLock {
            if isClosed { kill(child.processIdentifier, SIGKILL) } else { children.append(child) }
        }
    }

    func ended(_ child: Process) {
        lock.withLock { children.removeAll { $0 === child } }
    }

    // MARK: quit and launch

    /// For a quit: ends the child processes still running and removes all that is listed. Nothing
    /// is made after this. The hidden files stay written down for the next launch to settle, as work
    /// still on its way can make one again.
    func removeAll(waitingAtMost limit: TimeInterval = 2) {
        let (folders, files, children) = lock.withLock {
            isClosed = true
            return (self.folders, Array(hidden.values), self.children)
        }
        for child in children where child.isRunning { kill(child.processIdentifier, SIGKILL) }
        let done = DispatchSemaphore(value: 0)
        // Off this thread, with a limit: a disk that has stopped answering must not hold a quit.
        DispatchQueue.global(qos: .userInitiated).async {
            for path in files { _ = Self.removePlainFile(path) }
            done.signal()
        }
        for folder in folders { Self.delete(URL(fileURLWithPath: folder)) }
        _ = done.wait(timeout: .now() + limit)
    }

    /// Removes the hidden files written down and never released: what a crash or a forced quit left
    /// beside a person's files. Only those, and none while another copy of Toolbox runs.
    func sweepRecorded(isAlone: () -> Bool) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: records.path)) ?? []
        // Not the hidden ones: a record being written is one until it is whole.
        for name in names where !name.hasPrefix(".") {
            // Asked each time: a copy can start while the sweep is under way.
            guard isAlone() else { return }
            let file = "." + name
            guard lock.withLock({ hidden[file] == nil }) else { continue }
            let record = records.appendingPathComponent(name)
            guard let path = Self.recordedPath(in: record, naming: file) else {
                unlink(record.path)
                continue
            }
            // Left for next time when the folder is not there, as on a disk not mounted now, or is
            // reached through a link put in its way.
            let folder = (path as NSString).deletingLastPathComponent
            guard FileManager.default.fileExists(atPath: folder),
                  URL(fileURLWithPath: folder).canonicalPath == folder else { continue }
            if Self.removePlainFile(path) { unlink(record.path) }
        }
    }

    private func record(of name: String) -> URL {
        records.appendingPathComponent(String(name.dropFirst()))
    }

    /// What `record` says, when it is a path Toolbox can have written for a file of this name.
    private static func recordedPath(in record: URL, naming name: String) -> String? {
        guard isHiddenName(name), let data = try? Data(contentsOf: record),
              let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else { return nil }
        let parts = path.components(separatedBy: "/").dropFirst()
        guard parts.last == name, !parts.contains(where: { ["", ".", ".."].contains($0) }) else { return nil }
        return path
    }

    /// Removes the plain file at `path`. A link or a folder standing there is not Toolbox's, and is
    /// left alone. True when no file of Toolbox's is left there.
    private static func removePlainFile(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFREG else { return true }
        if info.st_flags & UInt32(UF_IMMUTABLE) != 0 {
            _ = lchflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE))
        }
        // Not `removeItem`, which would empty a folder put there since the look.
        return unlink(path) == 0
    }
}
