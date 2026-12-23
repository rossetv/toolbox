// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What giving finished files another quality would do, before anything is touched: the rows, the
/// three cards, the footer and its button. Made from plain values.
struct QualityChange: Equatable, Sendable {
    /// A version kept from earlier, still on disk.
    struct Held: Equatable, Sendable {
        let quality: CompressPreset
        let bytes: Int
    }

    /// One finished file, as facts.
    struct File: Equatable, Sendable {
        let id: ToolJob.ID
        let name: String
        var pageCount: Int?
        /// The size of the file the row delivers now.
        var currentBytes: Int
        /// The quality that file was made at; nil when the row was switched back to its original.
        var quality: CompressPreset?
        /// The quality set for this file alone, whether or not it has been made at it.
        var ownQuality: CompressPreset?
        var held: Held?
        /// Qualities already tried that made it no smaller.
        var tried: Set<CompressPreset> = []
        var isOriginalMissing = false
        /// Qualities predicted to make it no smaller than the original, which leaves it as it is.
        var notSmaller: Set<CompressPreset> = []
        /// Qualities whose outcome cannot be told, however long it is priced.
        var unclear: Set<CompressPreset> = []
        /// The predicted size at each quality that has one.
        var estimates: [CompressPreset: Int] = [:]
        /// More estimates are still coming.
        var isPricing = false
        /// How long making it took, when that was timed.
        var seconds: Double?
    }

    enum Outcome: Equatable, Sendable {
        /// No quality picked yet.
        case idle
        case unticked, same, swap, tried, missing, redo

        var changes: Bool { self == .swap || self == .redo }
    }

    struct Row: Equatable, Sendable {
        let id: ToolJob.ID
        let name: String
        let line: String
        let currentBytes: Int
        let currentSize: String
        /// Nil for a file that stays as it is.
        var newSize: String?
        /// `newSize` is a figure, not words standing in for one.
        var hasNewFigure = false
        let outcome: Outcome
        let isTicked: Bool
    }

    struct Card: Equatable, Sendable {
        let quality: CompressPreset
        /// "Now", or how many of the files are at this quality.
        let now: String?
        let total: String
        let difference: String
    }

    struct Footer: Equatable, Sendable {
        let title: String
        let detail: String
    }

    let summary: String
    /// Nil for a single file, which has no ticks.
    let tickSummary: String?
    let rows: [Row]
    let cards: [Card]
    let footer: Footer
    let buttonTitle: String
    /// Why the button is off; nil when it can be pressed.
    let disabledReason: String?
    /// The files a press would change, in list order.
    let changingIDs: [ToolJob.ID]

    /// `lanes` is how many files are made at once, for the time the whole change would take.
    init(files: [File], picked: CompressPreset?, ticked: Set<ToolJob.ID>, lanes: Int,
         isUpdating: Bool = false) {
        let now = files.reduce(0) { $0 + $1.currentBytes }
        summary = "\(QueueByteFormat.count(files.count, "file")), \(QueueByteFormat.string(now)) now"
        let tickedCount = files.filter { ticked.contains($0.id) }.count
        tickSummary = files.count == 1 ? nil
            : tickedCount == files.count ? "All \(files.count) files"
            : "\(tickedCount) of \(files.count) files ticked"
        rows = files.map { Self.row($0, at: picked, isTicked: ticked.contains($0.id)) }
        cards = CompressPreset.allCases.map { Self.card($0, files, ticked: ticked, now: now) }
        changingIDs = rows.filter(\.outcome.changes).map(\.id)
        footer = Self.footer(files, rows: rows, picked: picked, ticked: ticked, now: now,
                             lanes: lanes, isUpdating: isUpdating)
        let count = changingIDs.count
        buttonTitle = count > 0 ? "Change \(QueueByteFormat.count(count, "file"))"
            : files.count == 1 ? "Change file" : "Change files"
        disabledReason = count > 0 && !isUpdating ? nil : footer.detail
    }

    /// The words beside the tick for all, when only `shownIDs` are listed; nil for a single file.
    func tickSummary(showing shownIDs: [ToolJob.ID]) -> String? {
        guard let tickSummary, shownIDs.count < rows.count else { return tickSummary }
        let ticked = Set(rows.filter(\.isTicked).map(\.id))
        return "\(ticked.intersection(shownIDs).count) of \(shownIDs.count) shown ticked, "
            + "\(ticked.count) of \(rows.count) in all"
    }

    // MARK: one file

    private static func outcome(_ file: File, at picked: CompressPreset?, isTicked: Bool) -> Outcome {
        guard let picked else { return .idle }
        if !isTicked { return .unticked }
        if file.quality == picked { return .same }
        // Ahead of the two below: a kept version needs neither the original nor another attempt.
        if file.held?.quality == picked { return .swap }
        if file.tried.contains(picked) { return .tried }
        if file.isOriginalMissing { return .missing }
        return .redo
    }

    private static func row(_ file: File, at picked: CompressPreset?, isTicked: Bool) -> Row {
        let outcome = outcome(file, at: picked, isTicked: isTicked)
        let pages = file.pageCount.map { QueueByteFormat.count($0, "page") }
        let quality = file.quality?.title ?? "Original"
        let replaced = file.ownQuality.flatMap { $0 == picked ? nil : "replaces its own \($0.title)" }
        let line: String
        switch outcome {
        case .idle:
            let own = file.ownQuality != nil && file.ownQuality == file.quality ? ", set just for this file" : ""
            line = [pages, quality + own].compactMap { $0 }.joined(separator: " · ")
        case .unticked: line = "Not ticked, stays \(quality)"
        case .same: line = "Already \(quality)"
        case .tried: line = "Tried before, can't get any smaller"
        case .missing: line = "The original was moved or deleted, so this stays as it is"
        case .swap: line = ["Ready at once, kept from earlier", replaced].compactMap { $0 }.joined(separator: " · ")
        case .redo:
            let time = file.seconds.map { "about \(duration($0))" }
            // It would keep its own setting too, which is cleared only once a file is made.
            let parts = picked.map(file.notSmaller.contains) == true
                ? [pages, "likely stays as it is, no smaller than the original"].compactMap { $0 }
                : [pages, time, replaced].compactMap { $0 }
            line = parts.isEmpty ? "Made again from your original" : parts.joined(separator: " · ")
        }
        var row = Row(id: file.id, name: file.name, line: line, currentBytes: file.currentBytes,
                      currentSize: QueueByteFormat.string(file.currentBytes),
                      outcome: outcome, isTicked: isTicked)
        if outcome == .swap, let held = file.held {
            row.newSize = QueueByteFormat.string(held.bytes)
            row.hasNewFigure = true
        } else if outcome == .redo, let picked {
            if let estimate = file.notSmaller.contains(picked) ? file.currentBytes : file.estimates[picked] {
                row.newSize = "≈" + QueueByteFormat.string(estimate)
                row.hasNewFigure = true
            } else {
                row.newSize = file.isPricing && !file.unclear.contains(picked) ? "Estimating…" : "Not known"
            }
        }
        return row
    }

    private static func duration(_ seconds: Double) -> String {
        DurationText.spoken(max(1, Int(seconds.rounded())))
    }

    // MARK: the totals at one quality

    private struct Totals {
        /// Every file as it would end up, without those whose new size is not known.
        var bytes = 0
        var ticked = 0
        var changing = 0
        var remade: [File] = []
        var unknown = 0
        var pending = 0
        /// The size now of the files whose new size is not known, to leave them out of "now" too.
        var unknownNow = 0
        var notSmaller = 0

        init(_ files: [File], at quality: CompressPreset, ticked ids: Set<ToolJob.ID>) {
            for file in files {
                let isTicked = ids.contains(file.id)
                if isTicked { ticked += 1 }
                switch QualityChange.outcome(file, at: quality, isTicked: isTicked) {
                case .swap:
                    changing += 1
                    bytes += file.held?.bytes ?? file.currentBytes
                case .redo:
                    changing += 1
                    remade.append(file)
                    if file.notSmaller.contains(quality) {
                        notSmaller += 1
                        bytes += file.currentBytes
                    } else if let estimate = file.estimates[quality] {
                        bytes += estimate
                    } else if file.isPricing && !file.unclear.contains(quality) {
                        pending += 1
                    } else {
                        unknown += 1
                        unknownNow += file.currentBytes
                    }
                case .idle, .unticked, .same, .tried, .missing:
                    bytes += file.currentBytes
                }
            }
        }

        var isExact: Bool { remade.isEmpty }
    }

    private static func card(_ quality: CompressPreset, _ files: [File], ticked: Set<ToolJob.ID>,
                             now: Int) -> Card {
        let totals = Totals(files, at: quality, ticked: ticked)
        let atIt = files.filter { $0.quality == quality }.count
        let tag = atIt == 0 ? nil : atIt == files.count ? "Now" : "\(atIt) now"
        let total: String
        let difference: String
        if totals.pending > 0 {
            (total, difference) = ("Estimating…", "")
        } else if totals.unknown > 0, totals.unknown == totals.changing {
            (total, difference) = ("Size not known", "")
        } else if totals.unknown > 0 {
            total = "≈" + QueueByteFormat.string(totals.bytes)
            difference = "plus \(QueueByteFormat.count(totals.unknown, "file")) of unknown size"
        } else if totals.changing == 0 {
            (total, difference) = (QueueByteFormat.string(now), "no change")
        } else {
            total = (totals.isExact ? "" : "≈") + QueueByteFormat.string(totals.bytes)
            let gap = abs(totals.bytes - now)
            difference = gap * 100 < now ? "about the same size"
                : "\(QueueByteFormat.string(gap)) \(totals.bytes < now ? "smaller" : "larger")"
        }
        return Card(quality: quality, now: tag, total: total, difference: difference)
    }

    // MARK: the sentence at the bottom

    private static func footer(_ files: [File], rows: [Row], picked: CompressPreset?,
                               ticked: Set<ToolJob.ID>, now: Int, lanes: Int,
                               isUpdating: Bool) -> Footer {
        let nowSize = QueueByteFormat.string(now)
        guard let picked else {
            let what = files.count == 1 ? "the file" : "each file"
            return Footer(title: "\(nowSize) now",
                          detail: "Pick a quality to see what \(what) becomes.")
        }
        let totals = Totals(files, at: picked, ticked: ticked)
        guard totals.ticked > 0 else {
            return Footer(title: "No files ticked",
                          detail: "Tick the files you want in \(picked.title).")
        }
        guard totals.changing > 0 else {
            return Footer(title: "Nothing would change",
                          detail: whyNothing(rows.filter(\.isTicked), of: files.count, at: picked))
        }

        let size: String
        if totals.pending > 0 {
            size = "\(nowSize) \u{2192} still estimating"
        } else if totals.unknown == totals.changing {
            size = "\(nowSize) \u{2192} size not known until it's made"
        } else {
            let more = totals.unknown > 0
                ? ", plus \(QueueByteFormat.count(totals.unknown, "file")) of unknown size" : ""
            let about = totals.isExact ? "" : "about "
            let known = QueueByteFormat.string(now - totals.unknownNow)
            size = "\(known) \u{2192} \(about)\(QueueByteFormat.string(totals.bytes))\(more)"
        }
        if isUpdating {
            return Footer(title: size, detail:
                "Toolbox is updating itself. You can change files once that's finished.")
        }

        let stay = files.count - totals.changing
        let split = stay == 0 ? "" : "\(QueueByteFormat.count(totals.changing, "file")) "
            + "\(totals.changing == 1 ? "changes" : "change"), "
            + "\(stay) \(stay == 1 ? "stays as it is" : "stay as they are"). "
        let how: String
        if totals.isExact {
            how = "Ready at once, kept from earlier."
        } else {
            let originals = totals.remade.count == 1 ? "original" : "originals"
            let times = totals.remade.compactMap(\.seconds)
            var time = ""
            // A total that left a file out would promise too little.
            if times.count == totals.remade.count, let longest = times.max() {
                time = ", in about \(duration(max(times.reduce(0, +) / Double(max(1, lanes)), longest)))"
            }
            let remade = totals.remade.count
            let kept = totals.changing - remade
            how = kept == 0 ? "Made again from your \(originals)\(time)."
                : "\(kept) \(kept == 1 ? "is" : "are") kept from earlier, \(remade) "
                    + "\(remade == 1 ? "is" : "are") made again from your \(originals)\(time)."
        }
        let held = totals.notSmaller == 0 ? "" : " \(totals.notSmaller) may stay as "
            + "\(totals.notSmaller == 1 ? "it is" : "they are")."
        return Footer(title: size, detail: split + how + held)
    }

    /// `rows` are the ticked ones, none of which would change.
    private static func whyNothing(_ rows: [Row], of total: Int, at picked: CompressPreset) -> String {
        let count = rows.count
        let who = count == 1 ? (total == 1 ? "This file" : "The ticked file")
            : count == total ? "All \(count) files" : "The \(count) ticked files"
        let shared = rows.allSatisfy { $0.outcome == rows[0].outcome } ? rows[0].outcome : nil
        switch shared {
        case .same:
            return "\(who) \(count == 1 ? "is" : "are") already \(picked.title)."
        case .tried:
            return "\(who) can't get any smaller. \(picked.title) was tried before."
        case .missing:
            return count == 1
                ? "The original has moved or been deleted. Your finished file is safe."
                : "The originals have moved or been deleted. Your finished files are safe."
        default:
            return "Each file says why in the list."
        }
    }
}
