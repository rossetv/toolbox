// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// Where one row of the list stands, which decides its group and its words.
enum RowStanding: Equatable {
    case done, note, same, question, blocked, skipped, ready, notStarted, notRead, switching, notRedone
}

/// What the window says about the list while nothing is running: the headline and detail line,
/// the groups, where the new files are and the next step. Made from plain values.
struct SettledList: Equatable {
    /// One row, as facts.
    struct File: Equatable {
        let id: ToolJob.ID
        var standing: RowStanding
        let source: URL
        var originalBytes: Int?
        /// The new file, when there is one.
        var delivered: URL?
        var deliveredBytes: Int?
        /// Nil when the row will not be compressed, or has no estimate.
        var claim: SizeClaim?
        /// Its estimate is in, with nothing for the chosen quality.
        var isSizeNotKnown = false
        var compressed = false
        var madeSearchable = false
        var alreadySearchable = false
        var problem: RowProblem?
        /// Not tried yet: it runs once its password is typed.
        var awaitsPassword = false
        /// A note about a switch or redo sits beside the row's result.
        var hasNote = false
        /// A failed switch left the row with no new file it can point at.
        var lost = false
        /// The row offers to try again, although its failure has a known cause.
        var offersRetry = false
        /// Not read yet because Start has not been pressed since it was asked for again.
        var readQueued = false
        /// A scan's question is unanswered, whatever group the row is in.
        var hasQuestion = false
        /// The last change of quality, as it concerns this file.
        var change: Change?
    }

    struct Change: Equatable {
        let target: CompressPreset
        let standing: QualityRun.Standing
        /// The size before the change; nil for a file it left out.
        var bytesBefore: Int?
    }

    enum Kind: Equatable { case needsLook, ready, finished, notRedone, notStarted, skipped }

    struct Group: Equatable {
        let kind: Kind
        /// Nil when this is the only group.
        let title: String?
        let ids: [ToolJob.ID]
        var offersSkipAll = false
    }

    struct Detail: Equatable {
        let text: String
        var isStrong = false
    }

    struct DeliveredFolder: Equatable {
        let url: URL
        let files: [URL]
    }

    enum Mark: Equatable { case done, note, blocked, same, stopped }

    enum NextStep: Equatable {
        case start(title: String)
        case showInFinder
        case addFiles
        /// The only file has its own way forward on its row.
        case rowHasIt
    }

    let groups: [Group]
    let mark: Mark
    let headline: String
    let details: [Detail]
    let place: String
    let placeDetail: String
    let folders: [DeliveredFolder]
    let nextStep: NextStep
    let offersFinder: Bool
    let offersChangeQuality: Bool
    let offersAdd: Bool
    /// Nothing has been tried, and nothing can be until a password is typed.
    let waitsForPassword: Bool

    /// `armed` counts finished rows waiting to be redone; `startTitle` and `readyNote` are what
    /// the footer says when a run is waiting to be started.
    init(files: [File], seconds: Double? = nil, canStart: Bool = true, armed: Int = 0,
         startTitle: String = "Start",
         readyNote: String = "Your originals stay exactly where they are.") {
        let rows = Rows(files)
        let made = rows.made
        (mark, headline, details) = Self.title(rows, seconds: seconds)
        groups = Self.groups(rows)
        folders = Self.folders(made.compactMap(\.delivered))
        (place, placeDetail) = Self.place(rows, folders: folders, armed: armed, readyNote: readyNote)
        nextStep = Self.nextStep(rows, canStart: canStart, armed: armed, startTitle: startTitle)
        offersFinder = !made.isEmpty
        // Also while a changed quality waits to be applied, or it could not be changed back. With
        // files ready the header's own choice of quality is there instead.
        offersChangeQuality = (nextStep == .showInFinder || (armed > 0 && rows.ready.isEmpty))
            && made.contains(where: \.compressed) && !files.contains { $0.standing == .switching }
        offersAdd = nextStep != .addFiles && nextStep != .rowHasIt
        waitsForPassword = rows.waitsForPassword
    }

    /// The bytes saved, as the two sizes on screen show them; nil when that is under 1 KB or 0.1%,
    /// which is not worth calling a saving.
    static func saving(before: Int, after: Int) -> Int? {
        let saved = shown(before) - shown(after)
        return saved >= 1_000 && saved * 1_000 >= before ? saved : nil
    }

    /// Rounded as `QueueByteFormat.string` writes it, so a total never disagrees with its sizes.
    private static func shown(_ bytes: Int) -> Int {
        let step = bytes >= 1_000_000_000 ? 10_000_000 : bytes >= 1_000_000 ? 100_000 : 1_000
        return (bytes + step / 2) / step * step
    }

    // MARK: the rows, sorted once

    private struct Rows {
        let files: [File]
        let ready: [File]
        let notStarted: [File]
        /// Finished before, and still waiting for a redo that a stop kept from running.
        let notRedone: [File]
        let finished: [File]
        let blocked: [File]
        let skipped: [File]
        let questions: [File]
        let same: [File]
        let notes: [File]
        let notRead: [File]
        let made: [File]
        let stoppedBeforeAnything: Bool
        let awaitingPassword: [File]
        var waitsForPassword: Bool {
            !awaitingPassword.isEmpty && awaitingPassword.count + skipped.count == files.count
        }

        init(_ input: [File]) {
            let finishedStandings: [RowStanding] = [.done, .note, .same, .question, .notRead, .switching,
                                                    .notRedone]
            let anyFinished = input.contains { finishedStandings.contains($0.standing) }
            stoppedBeforeAnything = !anyFinished && input.contains { $0.standing == .notStarted }
            var files = input
            // With nothing finished there is nothing to go on from: the rows are simply ready again.
            if stoppedBeforeAnything {
                for index in files.indices where files[index].standing == .notStarted {
                    files[index].standing = .ready
                }
            }
            func standing(_ wanted: RowStanding...) -> [File] { files.filter { wanted.contains($0.standing) } }
            self.files = files
            ready = standing(.ready)
            notStarted = standing(.notStarted)
            notRedone = standing(.notRedone)
            finished = files.filter { finishedStandings.contains($0.standing) }
            blocked = standing(.blocked)
            skipped = standing(.skipped)
            questions = standing(.question)
            same = standing(.same)
            notes = standing(.note)
            notRead = standing(.notRead)
            made = files.filter { $0.delivered != nil }
            awaitingPassword = blocked.filter(\.awaitsPassword)
        }
    }

    // MARK: headline and detail line

    private static func title(_ rows: Rows, seconds: Double?) -> (Mark, String, [Detail]) {
        guard !rows.files.isEmpty else { return (.same, "", []) }
        if !rows.ready.isEmpty || rows.waitsForPassword { return readyTitle(rows) }

        let total = rows.files.count
        let made = rows.made
        let before = made.compactMap(\.originalBytes).reduce(0, +)
        let after = made.compactMap(\.deliveredBytes).reduce(0, +)
        let saved = saving(before: before, after: after)
        let lighter = saved.map { "\(QueueByteFormat.string($0)) lighter" }
        let look = rows.blocked.isEmpty ? nil : Detail(
            text: rows.blocked.count == 1 ? "1 file needs a look" : "\(rows.blocked.count) files need a look",
            isStrong: true)
        let asks = rows.files.contains { $0.standing == .question || $0.hasQuestion }
        let change = changeLine(rows)

        // The button counts these too, so the line has to say so.
        let left = rows.notStarted.count + rows.notRedone.count
        let toRead = left == 0 || rows.notRead.isEmpty ? nil
            : "\(rows.notRead.count) still to be read"
        if left > 0 {
            var untouched = rows.notStarted.isEmpty ? nil
                : rows.notStarted.count == 1 ? "the other file hasn't been touched"
                : "the other \(rows.notStarted.count) haven't been touched"
            if lighter == nil { untouched = untouched.map { "T" + $0.dropFirst() } }
            // A change of quality counts only its own files, and says itself what it did not reach.
            let counted = change != nil && rows.notStarted.isEmpty
                ? rows.files.filter { $0.change?.bytesBefore != nil }.count : total
            return (.stopped, "Stopped after \(counted - left) of \(QueueByteFormat.count(counted, "file"))",
                    lines(change ?? lighter.map { "\($0) so far" }, untouched,
                          change == nil ? notRedone(rows) : nil, toRead)
                        + [look].compactMap { $0 })
        }

        let missed = rows.blocked.count + rows.skipped.count
        // Rows the run finished with a note and no new file.
        let fruitless = rows.notes.filter { $0.delivered == nil }
        let mark: Mark
        let headline: String
        var line: [Detail]

        if made.isEmpty, missed > 0 || !fruitless.isEmpty {
            mark = rows.blocked.allSatisfy(\.awaitsPassword) ? .note : .blocked
            // A file with a note was worked on, and may hold text already: "couldn't be done"
            // would not be true of it.
            headline = !fruitless.isEmpty ? (look?.text ?? "Nothing new was made")
                : rows.skipped.count == total ? "\(QueueByteFormat.count(total, "file")) skipped"
                : total == 1 ? "This file couldn't be done"
                // A file skipped, or still waiting for its password, has not been tried.
                : !rows.same.isEmpty || !rows.awaitingPassword.isEmpty || !rows.skipped.isEmpty
                ? (look?.text ?? "Finished")
                : "None of the \(total) files could be done"
            line = total == 1 ? lines("Your original hasn't been changed")
                : rows.blocked.isEmpty ? lines("Your originals haven't been changed")
                : reasons(rows)
        } else if made.isEmpty {
            mark = .same
            headline = "Nothing needed doing"
            line = nothingNeeded(rows.same)
        } else if missed > 0 {
            mark = rows.blocked.isEmpty ? .done : .note
            headline = "\(total - missed) of \(QueueByteFormat.count(total, "file")) done"
            line = lines(lighter) + [look].compactMap { $0 }
                + lines(rows.skipped.isEmpty ? nil : "\(rows.skipped.count) skipped")
        } else if made.allSatisfy({ $0.madeSearchable && !$0.compressed }) {
            mark = asks ? .note : .done
            headline = total == 1 ? "Your file is now searchable"
                : made.count == 1 ? "1 file is now searchable"
                : "\(made.count) files are now searchable"
            line = lines("You can search, select and copy \(made.count == 1 ? "its" : "their") text")
                + lines(alreadyFine(rows.same)) + unfinished(rows)
                + [took(seconds)].compactMap { $0 }
        } else {
            mark = asks ? .note : .done
            headline = lighter ?? "\(QueueByteFormat.count(total, "file")) done"
            let searchable = made.filter(\.madeSearchable).count
            line = lines(
                saved.map { _ in "\(QueueByteFormat.string(before)) \u{2192} \(QueueByteFormat.string(after))" },
                searchable == 0 ? nil : total == 1 ? "now searchable" : "\(searchable) made searchable")
                + lines(alreadyFine(rows.same)) + unfinished(rows)
                + [took(seconds)].compactMap { $0 }
        }
        // What the change did takes the place of the totals and the time.
        if let change, !made.isEmpty {
            line = lines(change) + [look].compactMap { $0 }
                + lines(rows.skipped.isEmpty ? nil : "\(rows.skipped.count) skipped")
        }
        // Cancelled with only reading left: nothing is waiting to start, but it was stopped.
        let unread = rows.notRead.filter { !$0.readQueued }.count
        if unread > 0 {
            line.append(Detail(text: "Stopped before the text of \(QueueByteFormat.count(unread, "file")) was read"))
            return (.stopped, headline, line)
        }
        // A switch or redo the person asked for did not happen, so no green tick.
        let noted = mark == .done && rows.files.contains(where: \.hasNote)
        return (noted ? .note : mark, headline, line)
    }

    private static func readyTitle(_ rows: Rows) -> (Mark, String, [Detail]) {
        let headline = rows.finished.isEmpty ? QueueByteFormat.count(rows.files.count, "file")
            : QueueByteFormat.count(rows.ready.count, "new file")
        // The size of the files the headline counts.
        let counted = rows.finished.isEmpty ? rows.files : rows.ready
        let bytes = counted.compactMap(\.originalBytes).reduce(0, +)
        let toRead = rows.notStarted.isEmpty || rows.notRead.isEmpty ? nil
            : "\(rows.notRead.count) still to be read"
        let locked = rows.awaitingPassword.count
        let password = !rows.waitsForPassword ? nil
            : rows.files.count == 1 ? "needs a password" : "\(locked) \(locked == 1 ? "needs" : "need") a password"
        let line = lines(bytes > 0 ? QueueByteFormat.string(bytes) : nil, password,
                           password == nil || rows.skipped.isEmpty ? nil : "\(rows.skipped.count) skipped",
                           rows.stoppedBeforeAnything ? "Stopped. Nothing was changed." : nil,
                           rows.notStarted.isEmpty ? nil : "\(rows.notStarted.count) not started",
                           notRedone(rows), toRead)
        return (rows.stoppedBeforeAnything ? .stopped : .same, headline, line)
    }

    /// What the last change of quality did; nil with none, or while it is still at work.
    private static func changeLine(_ rows: Rows) -> String? {
        let files = rows.files.filter { $0.change != nil }
        guard let target = files.first?.change?.target,
              files.contains(where: { $0.change?.bytesBefore != nil }),
              !files.contains(where: { $0.change?.standing == .waiting || $0.change?.standing == .remaking })
        else { return nil }
        func standing(_ wanted: QualityRun.Standing) -> [File] { files.filter { $0.change?.standing == wanted } }
        let changed = standing(.changed)
        let notReached = standing(.notReached).count, failed = standing(.failed).count
        let stayed = standing(.noSmaller).count + standing(.stayed).filter { $0.delivered != nil }.count

        var parts: [String] = []
        if !changed.isEmpty {
            let before = changed.compactMap { $0.change?.bytesBefore }.reduce(0, +)
            let after = changed.compactMap(\.deliveredBytes).reduce(0, +)
            let gap = abs(after - before)
            let difference = gap * 100 < before ? "about the same size as before"
                : "\(QueueByteFormat.string(gap)) \(after < before ? "smaller" : "larger") than before"
            parts.append("\(QueueByteFormat.count(changed.count, "file")) changed to \(target.title), \(difference).")
        } else if notReached > 0 {
            parts.append("Nothing changed yet.")
        }
        if notReached > 0 {
            let what = notReached == 1 ? "wasn't reached and keeps the version it had"
                : "weren't reached and keep the version they had"
            parts.append("\(QueueByteFormat.count(notReached, "file")) \(what).")
        } else if stayed > 0 {
            parts.append("\(stayed) stayed as \(stayed == 1 ? "it was" : "they were").")
        }
        if failed > 0 { parts.append("\(QueueByteFormat.count(failed, "file")) couldn't be changed.") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func notRedone(_ rows: Rows) -> String? {
        rows.notRedone.isEmpty ? nil : "\(rows.notRedone.count) not redone"
    }

    private static func lines(_ texts: String?...) -> [Detail] {
        texts.compactMap { $0.map { Detail(text: $0) } }
    }

    private static func reasons(_ rows: Rows) -> [Detail] {
        func line(_ problem: RowProblem?, _ one: String, _ many: String) -> String? {
            let n = rows.blocked.filter { $0.problem == problem }.count
            return n == 0 ? nil : "\(n) \(n == 1 ? one : many)"
        }
        return lines(line(.locked, "needs a password", "need a password"),
                       line(.missing, "moved or renamed", "moved or renamed"),
                       line(.unreadable, "isn't a readable PDF", "aren't readable PDFs"),
                       line(.notAllowed, "can't be opened", "can't be opened"),
                       line(nil, "couldn't be done", "couldn't be done"),
                       rows.skipped.isEmpty ? nil : "\(rows.skipped.count) skipped")
    }

    private static func nothingNeeded(_ same: [File]) -> [Detail] {
        let searchable = same.filter(\.alreadySearchable).count
        let one = same.count == 1
        if searchable == 0 {
            return lines(one ? "This file is already as small as it can be"
                : "All \(same.count) files are already as small as they can be")
        }
        if searchable == same.count {
            return lines(one ? "This file is already searchable" : "All \(same.count) files are already searchable")
        }
        return lines(alreadyFine(same))
    }

    /// "2 already small enough", for rows that needed nothing beside rows that got a new file.
    private static func alreadyFine(_ same: [File]) -> String? {
        let searchable = same.filter(\.alreadySearchable).count
        let small = same.count - searchable
        let parts = [small == 0 ? nil : "\(small) already small enough",
                     searchable == 0 ? nil : "\(searchable) already searchable"].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private static func unfinished(_ rows: Rows) -> [Detail] {
        let notes = rows.notes.count
        return lines(notes == 0 ? nil : notes == 1 ? "1 has a note" : "\(notes) have a note")
    }

    private static func took(_ seconds: Double?) -> Detail? {
        guard let seconds else { return nil }
        let whole = Int(seconds.rounded())
        return Detail(text: "took \(whole < 1 ? "under a second" : DurationText.spoken(whole))")
    }

    // MARK: groups

    private static func groups(_ rows: Rows) -> [Group] {
        let needs = rows.blocked
        // Rows with something to ask or to say lead the finished ones.
        let finished = rows.questions + rows.files.filter { [.note, .notRead].contains($0.standing) }
            + rows.files.filter { [.done, .same, .switching].contains($0.standing) }
        let needsTitle = "\(needs.count) \(needs.count == 1 ? "needs" : "need") a look"
        let sections: [(Kind, String, [File])] = [
            (.needsLook, needsTitle, needs),
            (.ready, "\(rows.ready.count) ready to start", rows.ready),
            (.finished, "\(finished.count) finished", finished),
            (.notRedone, "\(rows.notRedone.count) not redone", rows.notRedone),
            (.notStarted, "\(rows.notStarted.count) not started", rows.notStarted),
            (.skipped, "\(rows.skipped.count) skipped", rows.skipped),
        ].filter { !$0.2.isEmpty }
        return sections.map { kind, title, files in
            Group(kind: kind, title: sections.count > 1 ? title : nil, ids: files.map(\.id),
                  offersSkipAll: kind == .needsLook && rows.blocked.count > 1)
        }
    }

    // MARK: where the new files are

    private static func folders(_ delivered: [URL]) -> [DeliveredFolder] {
        var order: [String] = []
        var inside: [String: [URL]] = [:]
        for url in delivered {
            let folder = url.deletingLastPathComponent().path
            if inside[folder] == nil { order.append(folder) }
            inside[folder, default: []].append(url)
        }
        return order.map { DeliveredFolder(url: URL(fileURLWithPath: $0, isDirectory: true), files: inside[$0] ?? []) }
    }

    private static func place(_ rows: Rows, folders: [DeliveredFolder], armed: Int,
                              readyNote: String) -> (String, String) {
        guard !rows.files.isEmpty else { return ("", "") }
        let made = rows.made
        if rows.waitsForPassword {
            let locked = rows.awaitingPassword.count
            return locked == 1 ? ("1 file needs a password", "Type its password to start.")
                : ("\(locked) files need a password", "Type a password to start.")
        }
        if !rows.ready.isEmpty {
            // "Stay as they are" would be untrue of rows about to be redone.
            // Start reads these as well, so they do not stay as they are.
            let unread = rows.notRead.count
            let stays = unread > 0
                ? "Text will also be added to " + (made.count == 1 ? "the file you already did."
                    : unread == made.count ? "the \(made.count) files you already did."
                    : "\(unread) of the \(made.count) files you already did.")
                : made.isEmpty || armed > 0 ? nil
                : made.count == 1 ? "The file you already did stays as it is."
                : "The \(made.count) files you already did stay as they are."
            return (estimate(rows.ready + rows.notStarted), stays ?? readyNote)
        }
        guard !made.isEmpty else {
            // A lost file is on the Mac somewhere, so nothing can be claimed; its row says where.
            if rows.files.contains(where: \.lost) { return ("", "") }
            return (rows.files.count == 1 ? "No new file was made" : "No new files were made",
                    "Nothing on your Mac has changed.")
        }
        let allBeside = made.allSatisfy {
            $0.delivered?.deletingLastPathComponent().path == $0.source.deletingLastPathComponent().path
        }
        if made.count == 1, let file = made[0].delivered {
            let folder = file.deletingLastPathComponent().lastPathComponent
            return ("Saved as \(file.lastPathComponent)",
                    "In \(folder), \(allBeside ? "beside the original" : "the folder you chose").")
        }
        let count = "\(made.count) new files in"
        guard folders.count == 1 else {
            return ("\(count) \(folders.count) folders",
                    allBeside ? "Each one is beside its original." : "Your originals haven't moved.")
        }
        let place = "\(count) \(folders[0].url.lastPathComponent)"
        guard allBeside else { return (place, "The folder you chose. Your originals haven't moved.") }
        guard let tail = commonSuffix(made) else { return (place, "Beside the originals, which haven't moved.") }
        let isNumbered = made.contains {
            $0.delivered?.deletingPathExtension().lastPathComponent
                != $0.source.deletingPathExtension().lastPathComponent + tail
        }
        let number = isNumbered ? ", and a number where that name was taken" : ""
        return (place, "Beside the originals, with \u{201C}\(tail)\u{201D} added to the name\(number).")
    }

    /// What was added to every name, or nil when the new files do not all share it.
    private static func commonSuffix(_ made: [File]) -> String? {
        let tails = made.map { file -> String? in
            let original = file.source.deletingPathExtension().lastPathComponent
            let name = file.delivered?.deletingPathExtension().lastPathComponent ?? ""
            return ["-compressed", "-ocr"].first { name.hasPrefix(original + $0) }
        }
        return tails.allSatisfy { $0 == tails[0] } ? tails[0] : nil
    }

    private static func estimate(_ ready: [File]) -> String {
        let before = ready.compactMap(\.originalBytes).reduce(0, +)
        guard before > 0 else { return "Ready to start" }
        let claims = ready.compactMap(\.claim)
        var after = SizeTotal()
        for claim in claims { after.add(claim) }
        let total = "\(QueueByteFormat.string(before)) total"
        let unknown = ready.filter(\.isSizeNotKnown).count
        guard !claims.isEmpty, claims.count + unknown == ready.count else { return total }
        if unknown > 0 {
            let known = ready.filter { $0.claim != nil }.compactMap(\.originalBytes).reduce(0, +)
            return "\(QueueByteFormat.string(known)) \u{2192} \(after.text), \(SizeTotal.leftOut(unknown))"
        }
        if saving(before: before, after: after.bytes) != nil {
            return "\(QueueByteFormat.string(before)) \u{2192} \(after.text)"
        }
        // Text goes on top, so a plain total would promise no growth.
        return after.mayGrow ? after.text : total
    }

    // MARK: the next step

    private static func nextStep(_ rows: Rows, canStart: Bool, armed: Int, startTitle: String) -> NextStep {
        // The footer's own title says more (redoing, updating) whenever it is not the plain one.
        func run(_ title: String) -> NextStep { .start(title: startTitle == "Start" ? title : startTitle) }
        if !rows.ready.isEmpty {
            // Beside files a stopped run left, the button counts all that Start will work on.
            guard !rows.notStarted.isEmpty else { return run("Start") }
            return run("Start \(rows.ready.count + rows.notStarted.count + rows.notRead.count)")
        }
        // Files still to be read go with them, and are counted: the run works on those too.
        if !rows.notStarted.isEmpty { return run("Start the Other \(rows.notStarted.count + rows.notRead.count)") }
        if armed > 0 || rows.waitsForPassword { return run("Start") }
        if canStart, !rows.notRead.isEmpty { return run("Finish Reading") }
        if !rows.made.isEmpty { return .showInFinder }
        if rows.files.count == 1, let only = rows.blocked.first,
           only.offersRetry || only.problem == .missing || (only.problem == nil && !only.lost) {
            return .rowHasIt
        }
        return .addFiles
    }
}
