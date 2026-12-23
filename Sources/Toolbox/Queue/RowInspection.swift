// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
import PDFKit

/// One row's overrides of the batch settings (spec §6.1, design screen 04c). Sparse on purpose —
/// an absent field means "match the batch", and clearing every field is what the popover's
/// "Reset override" link does.
///
/// There is deliberately **no `compress` field**: screen 04c offers exactly three controls
/// (Quality, Sharp text, Read the text), so the Compress verb is batch-level only. That is
/// also why `QueueViewModel.effectiveVerbs(for:)` needs a floor on one side only — `ocr` is the
/// single verb a row can turn off, and it may not turn off the row's last one.
struct RowOverride: Equatable {
    var preset: CompressPreset?
    /// The MRC rebuild opt-out/in. `false` also releases the row's runner-up reservation: a row
    /// that will not be rebuilt can never retain a second variant.
    var rebuildScan: Bool?
    var ocr: Bool?

    init(preset: CompressPreset? = nil, rebuildScan: Bool? = nil, ocr: Bool? = nil) {
        self.preset = preset
        self.rebuildScan = rebuildScan
        self.ocr = ocr
    }

    /// True when the row overrides nothing — the state "Reset override" restores, and the one
    /// this type stores as an absent entry rather than an empty one.
    var isEmpty: Bool { self == RowOverride() }
}

/// What add-time inspection learned about one file (spec §6.6): enough to render the Ready
/// screen's meta line, and to keep a file nothing can be done with out of the run.
///
/// Filled in two passes, because its inputs arrive at different times: `OpenGuard.inspect` and the
/// text-layer sample resolve promptly off the main actor, while `contentType` comes from the
/// time-boxed estimator analysis and can legitimately never arrive (spec §6.7). `metaLine` is
/// computed rather than stored so it can never disagree with the facts it is derived from.
struct RowInspection: Equatable {
    var pageCount: Int?
    var hasTextLayer: Bool?
    var contentType: PDFContentType?
    /// Why this file cannot be worked on. `nil` for a healthy row; never a compress failure, which
    /// is a RUN outcome (spec §6.5's rescue), not something an unopened file can exhibit.
    var problem: RowProblem?
    /// The kinds of scan the engine could rebuild this file as: attached files, bookmarks and more
    /// rule a rebuild out whatever the pages hold. Nil when that is not known.
    var rebuildable: Set<PDFContentType>?
    /// The lock on a file that was opened with its password; nil for any other file.
    var lock: LockedPDF.Lock?
    /// The file opens for anyone and still limits what may be done with it.
    var keepsLimits = false
    /// The password typed was the owner's, so another the file opens with will not open a new one.
    var isOpenedByOwner = false

    /// What a file is, or what keeps it from being opened. It blocks while it reads the file.
    static func of(_ url: URL, password: FilePassword?) -> RowInspection {
        if let password, let file = try? LockedPDF(opening: url, password: password.text) {
            return RowInspection(of: file)
        }
        do {
            switch try OpenGuard.inspect(url) {
            case .ok(let count):
                // A SAMPLE, per spec §6.6: the first page answers "does this file read yet?"
                // without re-parsing the document once per page.
                var found = RowInspection(pageCount: count,
                                          hasTextLayer: try? PDFService().pageHasText(url, index: 0),
                                          rebuildable: rebuildableKinds(of: url))
                if case .limited = LockedPDF.protection(of: url) { found.keepsLimits = true }
                return found
            case .encrypted: return RowInspection(problem: .locked)
            case .corrupt: return RowInspection(problem: .unreadable)
            }
        } catch OpenGuardError.notAllowed {
            return RowInspection(problem: .notAllowed)
        } catch {
            // Otherwise `OpenGuard` throws for a file that is not there and for one with no pages at
            // all; only the first is a "moved or renamed" story.
            return RowInspection(problem: FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing)
        }
    }

    func canRebuild(_ type: PDFContentType) -> Bool? { rebuildable?.contains(type) }

    static func rebuildableKinds(of url: URL) -> Set<PDFContentType>? {
        guard let document = PDFDocument(url: url) else { return nil }
        var kinds: Set<PDFContentType> = []
        if (try? CompressEngine.canRebuildMRC(document)) == true { kinds.insert(.scanColour) }
        if (try? CompressEngine.canRebuildBilevel(document)) == true { kinds.insert(.scanBilevel) }
        return kinds
    }

    /// The Ready screen's one-line description of the file — or, on a problem row, the condition
    /// itself (design screen 10 puts the condition in the same slot).
    ///
    /// Copy is the handoff's except where it has none: `.unreadable` has no handoff string (screen
    /// 10 names only the password and moved-file conditions) and neither does the page-count-only
    /// degradation, so both are recorded divergences owned by this task.
    var metaLine: String {
        switch problem {
        case .locked, .missing, .unreadable, .notAllowed:
            if let copy = problem?.problemCopy { return copy }
        // Unreachable from inspection — a compress failure is a run outcome. Naming it here would
        // poach the rescue's own copy, so this degrades to the file's plain description instead.
        case .compressFailed, .compressTimedOut, .none: break
        }
        guard let pageCount else { return "" }
        let pages = QueueByteFormat.count(pageCount, "page")
        guard let descriptor = contentDescriptor else { return pages }
        return "\(pages), \(descriptor)"
    }

    /// The three descriptions the handoff's Ready screen shows, mapped onto the facts that
    /// distinguish them. Searchability wins over composition on a scan: "no text layer yet" is the
    /// actionable half (it is what the OCR verb is for), while "mostly photographs" describes a
    /// scan that already reads.
    private var contentDescriptor: String? {
        if contentType == .bornDigital { return "text and vectors" }
        if hasTextLayer == false { return "no text layer yet" }
        switch contentType {
        case .scanColour, .scanBilevel, .mixedColour: return "mostly photographs"
        case .bornDigital, nil: return nil
        }
    }
}

extension RowInspection {
    /// - Parameter file: opened with its password.
    init(of file: LockedPDF) {
        pageCount = file.document.pageCount
        hasTextLayer = file.document.page(at: 0).map(PDFService().pageHasText)
        // The rebuilds write plain files, so a locked one is never rebuilt.
        rebuildable = []
        isOpenedByOwner = file.isOpenedByOwner
        if case .needsPassword(let lock) = LockedPDF.protection(of: file.url) { self.lock = lock }
    }
}
