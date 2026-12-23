// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation

/// What the comparison screen says about the version on each side of the line, and what it offers,
/// from facts already looked up.
@MainActor
struct CompareSides: Equatable {
    struct Situation: Equatable {
        /// A scan's first question, between its two ways; otherwise the version in use against any
        /// other.
        var isAsking: Bool
        var facts: [VersionFact]
        var originalBytes: Int
        /// The size of the original as it is on disk now.
        var originalBytesNow: Int? = nil
        var searchable: [VersionCardKey: Bool] = [:]
        /// The version picked to compare with the one in use.
        var compareWith: VersionCardKey?
        var isFinishedFileThere = true
        var isRunning = false
        /// Something else holds the file, which a change of version has to wait out.
        var isSwitching = false
        var isUpdating = false
        /// How far a version being made again has got.
        var remaking: Double?
    }

    struct Side: Equatable {
        let key: VersionCardKey
        /// The name on the page itself.
        let tag: String
        let heading: String
        let size: String
        let change: String
        let detail: String
        let buttonTitle: String?
        let isButtonEnabled: Bool
        /// Why there is no page to draw; nil when there is.
        let pageProblem: String?
        let progress: Double?
    }

    struct Choice: Equatable {
        let key: VersionCardKey
        let title: String
        let isSelected: Bool
    }

    let left: Side
    let right: Side
    /// What the version in use can be compared with; empty for a first question.
    let choices: [Choice]

    var lineLabel: String { "Line between \(left.tag) and \(right.tag)" }

    /// Nil when there are no two versions to put side by side.
    init?(_ situation: Situation) {
        let facts = situation.facts
        let pair: (VersionFact, VersionFact)
        var others: [VersionFact] = []
        if situation.isAsking {
            let kept = facts.filter { $0.key == .shipped || $0.key == .runnerUp }
            guard let sharp = kept.first(where: { $0.version.variant == .mrc }),
                  let paper = kept.first(where: { $0.version.variant == .plain }) else { return nil }
            pair = (sharp, paper)
        } else {
            others = facts.filter { $0.key != .shipped }
            // A version being made again is the one in the second slot.
            let picked = situation.remaking == nil ? situation.compareWith : .runnerUp
            guard let inUse = facts.first(where: { $0.key == .shipped }),
                  let other = others.first(where: { $0.key == picked })
                    ?? others.first(where: { $0.state == .held }) ?? others.first else { return nil }
            pair = (inUse, other)
        }
        let labels = others.map(Self.label)
        choices = zip(others, labels).map { fact, label in
            let isAmbiguous = labels.filter { $0 == label }.count > 1
            return Choice(key: fact.key,
                          title: isAmbiguous ? "\(label) · \(QueueByteFormat.string(fact.version.bytes))" : label,
                          isSelected: fact.key == pair.1.key)
        }
        let isSameName = pair.0.name == pair.1.name
        let search = Self.searchLines(pair, situation.searchable)
        left = Self.side(pair.0, search: search?.0, isSameName: isSameName,
                         isInUse: !situation.isAsking, in: situation)
        right = Self.side(pair.1, search: search?.1, isSameName: isSameName, isInUse: false, in: situation)
    }

    private static func side(_ fact: VersionFact, search: String?, isSameName: Bool, isInUse: Bool,
                             in situation: Situation) -> Side {
        let isScan = situation.facts.contains { $0.version.variant == .mrc }
        // The one being made again is the one not in use.
        let progress = isInUse || fact.key == .shipped ? nil : situation.remaking
        // The original's own side shows the file as it is now, not what was added.
        let isEdited = fact.key == .originalReference && fact.isFromAnotherOriginal
        let outdated = fact.isFromAnotherOriginal ? "Made from the original before it changed." : nil
        let bytes = (isEdited ? situation.originalBytesNow : nil) ?? fact.version.bytes

        let words: [String?]
        if isInUse {
            words = ["In use now.", outdated, search]
        } else if situation.isFinishedFileThere, let reason = blockedReason(fact, progress: progress, in: situation) {
            words = [reason]
        } else if isEdited {
            words = ["The \(isScan ? "scan" : "file") as it is now. It was changed after this version was made.",
                     search]
        } else {
            words = [description(of: fact, isScan: isScan), outdated, search]
        }

        let title: String?
        if situation.isAsking {
            title = "Keep \(fact.name.lowercased())"
        } else {
            title = isInUse ? nil : "Use this one"
        }
        // Keeping the version in use changes nothing on disk, so only a missing file stops it.
        let isOffered = situation.isFinishedFileThere && !situation.isUpdating && situation.remaking == nil
            && (situation.isAsking && fact.key == .shipped || canSwitch(to: fact, in: situation))

        return Side(key: fact.key,
                    tag: isSameName ? label(fact) : fact.name,
                    heading: situation.isAsking ? fact.name : label(fact),
                    size: QueueByteFormat.string(bytes),
                    change: fact.version.variant == .original
                        ? "full size" : change(from: situation.originalBytes, to: fact.version.bytes),
                    detail: words.compactMap { $0 }.joined(separator: " "),
                    buttonTitle: title,
                    isButtonEnabled: title != nil && isOffered,
                    pageProblem: pageProblem(fact, progress: progress, in: situation),
                    progress: progress)
    }

    private static func canSwitch(to fact: VersionFact, in situation: Situation) -> Bool {
        // A first answer waits for whatever holds the file; a later change of mind cannot.
        let isFree = !situation.isRunning && !situation.isSwitching
        switch fact.state {
        case .held: return situation.isAsking || isFree
        case .remake: return isFree
        case .lost, .originalGone, .originalChanged: return false
        }
    }

    private static func blockedReason(_ fact: VersionFact, progress: Double?,
                                      in situation: Situation) -> String? {
        if situation.isRunning, !situation.isAsking { return "You can switch when this run finishes." }
        if situation.isUpdating { return "You can switch once Toolbox has updated." }
        if progress != nil { return "Making it again…" }
        switch fact.state {
        case .lost(let preset?):
            return "No longer kept. Set the quality to \(preset.title) to make it again."
        case .lost(nil): return fact.key == .shipped ? nil : "No longer kept."
        case .originalGone: return "The original was moved or deleted."
        case .originalChanged: return "The original has changed, so this version can't be made again."
        case .remake, .held: break
        }
        if situation.isSwitching, !situation.isAsking { return "This file is switching version." }
        guard fact.state == .remake else { return nil }
        if situation.isRunning { return "Has to be made again, which waits until this run finishes." }
        return fact.version.variant == .original
            ? "Has to be copied from your original again." : "Has to be made again."
    }

    private static func pageProblem(_ fact: VersionFact, progress: Double?,
                                    in situation: Situation) -> String? {
        if fact.key == .shipped, !situation.isFinishedFileThere { return "Not where Toolbox saved it" }
        switch fact.state {
        case .held: return nil
        case .remake: return progress != nil ? "Making it again" : "This version has to be made again"
        case .lost: return "No longer kept"
        case .originalGone: return "Original not found"
        case .originalChanged: return "The original has changed"
        }
    }

    private static func label(_ fact: VersionFact) -> String {
        fact.quality.map { "\(fact.name) · \($0)" } ?? fact.name
    }

    private static func description(of fact: VersionFact, isScan: Bool) -> String {
        switch fact.version.variant {
        case .mrc: return "Letters stay crisp. The paper turns plain: no grain, stains or shadows."
        case .plain:
            return isScan ? "A picture of the sheet itself. Best for stamps and signatures."
                          : QualityPopover.subtitle(for: fact.version.preset)
        case .original: return "The \(isScan ? "scan" : "file") as you gave it to Toolbox."
        }
    }

    /// Said only where it tells the two apart.
    private static func searchLines(_ pair: (VersionFact, VersionFact),
                                    _ searchable: [VersionCardKey: Bool]) -> (String, String)? {
        guard let first = searchable[pair.0.key], let second = searchable[pair.1.key], first != second
        else { return nil }
        let line = { (can: Bool) in "You \(can ? "can" : "can’t") search its text." }
        return (line(first), line(second))
    }

    static func change(from original: Int, to bytes: Int) -> String {
        guard original > 0 else { return "" }
        let percent = Int(((1 - Double(bytes) / Double(original)) * 100).rounded())
        if percent > 0 { return "\(percent)% smaller" }
        return percent < 0 ? "\(-percent)% bigger" : "same size"
    }

    // MARK: words around the page

    static let movedNotice = "This file isn’t where Toolbox saved it. Put it back to change versions, "
        + "or run the original again."

    /// What follows the file's name: the questions still to come and a run going on behind.
    static func status(more: Int, progress: Double?) -> String {
        var parts: [String] = []
        if more > 0 { parts.append("· \(more) more after this") }
        if let progress { parts.append("· still working, \(Int((progress * 100).rounded()))%") }
        return parts.joined(separator: " ")
    }

    static func bannerTitle(_ count: Int) -> String {
        count == 1 ? "One scan came out two ways" : "\(count) scans came out two ways"
    }
}
