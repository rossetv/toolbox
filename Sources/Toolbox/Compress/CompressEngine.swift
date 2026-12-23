// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
import PDFKit

enum CompressError: Error, LocalizedError {
    case encrypted
    case corrupt
    case sameInputOutput
    /// The first value is gs's own diagnosis; `summary`, when given, is shown in its place.
    case ghostscriptFailed(String, summary: String? = nil)
    case validationFailed

    private static let unsafeMessage = "Couldn’t compress this PDF safely. Your file is unchanged."

    var errorDescription: String? {
        switch self {
        case .encrypted: return RowProblem.lockedMessage
        case .corrupt: return RowProblem.unreadableMessage
        case .sameInputOutput: return "The output path must differ from the input."
        case .ghostscriptFailed(let message, let summary): return summary ?? "Compression failed: \(message)"
        case .validationFailed: return Self.unsafeMessage
        }
    }
}

/// Compressing would lose the files attached to the PDF. Not a `CompressError`: the queue shows
/// those as "Couldn't be compressed", and here the user needs the reason.
struct AttachedFilesError: LocalizedError {
    var errorDescription: String? { "Has files attached that compressing would lose. Left unchanged." }
}

/// PDFKit does not count every page the file holds, so a result missing some would pass as whole.
/// Shown to the user the way `AttachedFilesError` is.
struct DamagedPagesError: LocalizedError {
    var errorDescription: String? { "Damaged: some of its pages would be lost. Left unchanged." }
}

/// A page attempt that cannot even fall back — the full-page render itself failed, so there is
/// no JPEG to ship. Thrown by `mrcPage` and caught in `mrcCompress`, where it becomes a
/// whole-document decline (D10): a hybrid missing one page is never composed.
private struct MRCDecline: Error {}

/// Rung-1 compression: tuned Ghostscript `pdfwrite`, wholly inside the seatbelt sandbox.
///
/// Safety contract (spec §5.4): inspects the input first (encrypted/corrupt rejected); **stages
/// all gs I/O through a private working dir under the system temp dir** so the seatbelt-sandboxed
/// gs child — which cannot inherit the app's TCC file-access grant — never touches a TCC-protected
/// path (~/Documents, ~/Downloads, ~/Desktop); the result is copied onto the destination volume
/// then **atomically renamed** into place (never overwrites the input; a failure/cancel leaves no
/// partial output); **never emits a larger file** — on no gain it returns `.noGain` and writes
/// nothing; re-validates every delivered output before success. A gs exit 0 that produces no /
/// invalid output is a failure, never "already optimised".
///
/// Content routing is live: a document classified `.scanBilevel` is attempted through Rung 2
/// (binarise + CCITT G4, composed natively) and falls back to Rung 1 on any doubt; a
/// `.scanColour` document on balanced/smallest runs the gs pass then attempts Rung 3 (per-page
/// MRC, `mrcCompress`) behind the D7 document gate; everything else goes straight to Rung 1.
struct CompressEngine {
    /// Longest side, in pixels, any Rung-2 page render may reach — the memory guard against a
    /// hostile `/MediaBox`.
    static let maxBilevelPixels: CGFloat = 5000
    /// Effective resolution below which Rung 2 declines rather than shipping a degraded rebuild.
    static let minBilevelDPI: CGFloat = 150
    /// Most pages Rung 2 will attempt in one document.
    ///
    /// Unlike Rung 1, which streams through Ghostscript, Rung 2 holds every page's encoded payload
    /// until the whole document can be composed, and the composer builds the output in a single
    /// in-memory `Data`. Peak is therefore about twice the encoded document, multiplied by the
    /// queue's concurrency. `maxBilevelPixels` bounds one page's raster and nothing bounds the
    /// count, so a very long scan is the one shape that can still exhaust memory here. Beyond this
    /// the document goes to Rung 1, which has no such ceiling.
    static let maxBilevelPages = 1200
    /// Most pages Rung 3 will attempt in one document (≈ `maxBilevelPages` / 3, R13). MRC holds
    /// three encoded layers per page until the whole document composes and recomposes each page to
    /// verify it, so its per-page peak is several times Rung 2's — hence the tighter ceiling.
    /// Beyond this the document declines to the gs path, which streams and has no such limit.
    static let maxMRCPages = 400
    /// Where the gs pass's progress ceiling sits on a row attempting the Rung-2/3 rebuild — the
    /// gs pass maps into `0...rungProgressCeiling`, the rebuild leg into `rungProgressCeiling...1`
    /// (see `compress`'s `gsProgressCeiling`). Named so `QueueViewModel`'s "Compressing…" /
    /// "Rebuilding scan…" active-meta label (spec §6.8) reads the SAME threshold this engine
    /// composes progress against, rather than an independently-chosen number that could drift.
    static let rungProgressCeiling = 0.45

    private static func timedOut(after seconds: TimeInterval) -> CompressError {
        .ghostscriptFailed("timed out after \(Int(seconds)) seconds",
                           summary: "Took too long to compress. Left unchanged.")
    }

    let runner: any GhostscriptRunning
    let service: PDFService
    let validator: OutputValidator
    /// Test-only seams for the Rung-3 leg *through `compress`*, both default off and neither with a
    /// production caller — the same pair `mrcCompress` already exposes as parameters, and for the
    /// same reason: `forceEligible` pushes a page past the classifier envelope, `verifierOverride`
    /// rewrites a page's verifier score. They live on the initialiser rather than on `compress`
    /// because `compress` is the `Compressing` protocol requirement (spec §6.3) — its signature is
    /// the seam every caller shares and must not grow test arguments.
    let forceEligible: Bool
    let verifierOverride: (@Sendable (MRCVerifier.Score) -> MRCVerifier.Score)?
    /// Bytes free on the volume holding a folder, nil when it cannot be read. Passed in so that
    /// a test needs no full disk.
    let freeSpace: @Sendable (URL) -> Int?
    /// Copies a version into its slot. Passed in so that a test can make a short copy.
    let copyVersion: @Sendable (URL, URL) throws -> Void

    init(runner: any GhostscriptRunning,
         service: PDFService = PDFService(),
         validator: OutputValidator = OutputValidator(),
         forceEligible: Bool = false,
         verifierOverride: (@Sendable (MRCVerifier.Score) -> MRCVerifier.Score)? = nil,
         freeSpace: @escaping @Sendable (URL) -> Int? = { folder in
             (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
         },
         copyVersion: @escaping @Sendable (URL, URL) throws -> Void = {
             try FileManager.default.copyItem(at: $0, to: $1)
         }) {
        self.freeSpace = freeSpace
        self.copyVersion = copyVersion
        self.runner = runner
        self.service = service
        self.validator = validator
        self.forceEligible = forceEligible
        self.verifierOverride = verifierOverride
    }

    /// - Parameter rebuildScan: the per-file "Sharp text" override (spec §7). `nil` derives
    ///   the MRC decision exactly as before; `false` forces the hybrid leg off; `true` opts in —
    ///   but only ever *within* the eligibility the classifier and the preset allow. Opting in
    ///   never overrides classification (MRC R2's complex-page safety rule stands) and never
    ///   reaches `.maximumQuality` (MRC D3).
    func compress(_ input: URL,
                  preset: CompressPreset,
                  to output: URL,
                  alternateOutput: URL? = nil,
                  rebuildScan: Bool? = nil,
                  mrcReport: ((MRCDocumentReport) -> Void)? = nil,
                  progress: @escaping (Double) -> Void) async throws -> RowOutcome {
        let fm = FileManager.default
        let input = input.canonical
        let output = output.canonical
        // Compared the way the filesystem compares, not the way `String` does (§5.2): APFS is
        // case- and normalisation-insensitive by default, and `canonical` can only case-correct a
        // path that already exists — the output does not yet, so `Report.pdf` and `report.pdf`
        // would otherwise pass this guard and the delivery would overwrite the input.
        guard input.path.precomposedStringWithCanonicalMapping.lowercased()
                != output.path.precomposedStringWithCanonicalMapping.lowercased() else {
            throw CompressError.sameInputOutput
        }

        // 1. Up-front open guard (on the original input — the parent app holds the TCC grant).
        let pageCount: Int
        switch try OpenGuard.inspect(input) {
        case .ok(let count): pageCount = count
        case .encrypted: throw CompressError.encrypted
        case .corrupt: throw CompressError.corrupt
        }
        if let source = PDFDocument(url: input) { try Self.refuseWhatWouldBeLost(of: source) }

        let inputSize = Self.fileSize(input)

        // Content routing decided once, up front, and reused below (never classify twice). A
        // `.scanColour` document at any preset but maximumQuality (D3) is a Rung-3 (MRC hybrid)
        // candidate: its gs pass still runs first and unchanged — the baseline the D7 gate weighs
        // the hybrid against — but its progress is mapped into 0…0.45 to leave 0.45…0.95 for the
        // MRC leg (delivery finishes at 1.0).
        let classification = try? service.classify(input)
        // The per-file override only ever narrows the derived decision or leaves it alone: opting
        // in (`true`) still has to clear the classification and preset gates below, so a
        // born-digital document or a `.maximumQuality` run never rebuilds however the toggle is set.
        let wantsMRC = (rebuildScan ?? true) && classification == .scanColour
            && preset != .maximumQuality
        // A `.scanBilevel` document now runs the gs pass too, so Rung 2's CCITT rebuild can be
        // *raced* against it (D7) rather than shipped merely for beating the input — see step 4b.
        let wantsBilevel = classification == .scanBilevel
        let gsProgressCeiling = (wantsMRC || wantsBilevel) ? Self.rungProgressCeiling : 1.0

        // gs runs first (0…0.45) and the Rung-2/Rung-3 leg maps into 0.45…0.95, so a decline that
        // falls back to the gs delivery must never let a late progress callback move the bar
        // backwards. Every progress call in this function therefore goes through a monotonic
        // (never-decreasing) filter rather than the raw callback.
        var progressHighWaterMark = 0.0
        func reportProgress(_ value: Double) {
            guard value > progressHighWaterMark else { return }
            progressHighWaterMark = value
            progress(value)
        }

        // 2. Stage all gs I/O through a private working dir under the system temp dir
        //    (`NSTemporaryDirectory`, under ~/Library — TCC-exempt). A seatbelt-sandboxed gs
        //    child cannot inherit the app's TCC grant, so it must never be handed a path in a
        //    TCC-protected folder (~/Documents, ~/Downloads, ~/Desktop) — that hangs on a TCC
        //    decision the non-interactive child can't answer. The parent app (which HAS the
        //    grant) copies the input in and, on success, the result back out. Always removed.
        let work = fm.temporaryDirectory
            .appendingPathComponent("Toolbox/\(UUID().uuidString)", isDirectory: true).canonical
        defer { WorkFiles.shared.removeFolder(work) }

        let workIn = work.appendingPathComponent("in.pdf")
        let workOut = work.appendingPathComponent("out.pdf")
        try Self.namingAFullStartupDisk {
            try WorkFiles.shared.makeFolder(work)
            // The rebuilds read the staged copy page by page, and it can be parked as the "original".
            if PDFDocument.isLinearised(input), PDFDocument(url: input)?.hasMisplacedPages() == true {
                try PDFDocument.dataWithoutHints(input).write(to: workIn)
            } else {
                try fm.copyItem(at: input, to: workIn)
                // A locked file's lock comes with the copy, and would keep the folder from removal.
                fm.unlockCopy(at: workIn)
            }
        }

        // Nothing made here has a lock. Asked of the copy, as the input can be replaced meanwhile.
        guard !LockedPDF.isProtected(workIn) else { throw CompressError.encrypted }

        // 4. Run gs sandboxed, scoped to the work dir only (Rung 1). For a `.scanBilevel`
        //    document this is the baseline Rung 2 is raced against (step 4b) rather than the sole
        //    result — Ghostscript's mono settings only apply to images that are ALREADY 1-bit, so
        //    a greyscale scan that merely looks black-and-white can come out LARGER here, and
        //    binarising + CCITT G4 usually wins; but on a noisy or already-OCR'd scan gs's mono
        //    downsampling can beat CCITT, and racing the two is what keeps the smaller of them.
        let details = PDFDocument(url: workIn).flatMap(SourceDetails.postScript)
        let result = try await Self.inPlainWords {
            try await runner.allowing(pages: pageCount).run(
                arguments: Self.arguments(preset, output: workOut, input: workIn.path, details: details),
                readPaths: [workIn],
                writePaths: [work],
                onProgress: { page in
                    if pageCount > 0 {
                        reportProgress(min(1.0, Double(page) / Double(pageCount)) * gsProgressCeiling)
                    }
                })
        }
        // A cancel that landed while gs was running (or just as it finished) must produce nothing:
        // the work dir's `defer` discards the staged output and the job returns to `.queued`.
        try Task.checkCancellation()
        guard result.exitCode == 0 else {
            throw namingAFullDisk(.ghostscriptFailed(Self.failureMessage(result)), in: work,
                                  inputSize: inputSize, stderr: result.stderr)
        }

        // 4. A gs exit 0 that produced no output is a SILENT FAILURE, never "already optimised".
        let outputSize = Self.fileSize(workOut)
        guard outputSize > 0 else {
            throw namingAFullDisk(.ghostscriptFailed("Ghostscript exited successfully but produced no output."),
                                  in: work, inputSize: inputSize, stderr: result.stderr)
        }

        // 4b. Rung 2 (CCITT G4) for a bilevel scan, raced against the gs output above exactly as
        //     Rung 3 is (D7): the rebuild ships only if it beats BOTH the gs output AND the input
        //     and validates, else gs ships. Racing gs (not just the input) is the load-bearing
        //     guard: an OCR'd or noisy scan on which gs's mono downsampling wins simply loses the
        //     race, so opening Rung 2 to more scans can never regress a document. Same catch shape
        //     as Rung 3 — only a cancellation escapes; every other failure declines to gs. Mutually
        //     exclusive with `wantsMRC` (`.scanBilevel` vs `.scanColour`).
        if wantsBilevel {
            var bilevelBytes: Int?
            do {
                bilevelBytes = try await bilevelCompress(workIn, preset: preset, to: work,
                                                         progress: { reportProgress(0.45 + $0 * 0.5) })
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                bilevelBytes = nil   // D10-style: any Rung-2 failure ships the gs output below
            }
            let staged = work.appendingPathComponent("bilevel.pdf")
            if let bytes = bilevelBytes, bytes < outputSize, bytes < inputSize,
               await validatesOffPool(input: workIn, output: staged) {
                try Self.deliver(staged, to: output)
                reportProgress(1.0)
                // The CCITT rebuild is this row's ordinary compressed variant — Rung 2 never races
                // a hybrid and never parks a runner-up, so `.plain` is the whole of its version
                // story (`.mrc` would advertise a pair that was never written).
                return RowOutcome(originalBytes: inputSize, finalBytes: bytes,
                                  compress: .compressed(before: inputSize, after: bytes),
                                  shippedVariant: .plain)
            }
            // Rung 2 lost the race or declined — fall through to the gs delivery below.
        }

        // 4c. Rung 3 (MRC hybrid) for a colour scan. The gs output above is the baseline the D7
        //     gate weighs the hybrid against; the hybrid ships only if it is smaller than BOTH the
        //     gs output AND the input, and it validates. This runs BEFORE the never-larger/no-gain
        //     check on purpose: a document where gs bloats can still be beaten by MRC against the
        //     input, and pushing this below would silently `.noGain` it. `mrcCompress`'s
        //     composition/write failures propagate out of it, so this catch has the exact Rung-2
        //     call-site shape — only a `CancellationError` may escape; every other failure declines
        //     to the gs output (D10), never a throw, so the document is never worse off than gs.
        //     A hybrid that loses the gate but is legitimate lands here, to be parked beside the gs
        //     winner once that has shipped (see the delivery at step 7).
        var retainedHybrid: (url: URL, bytes: Int)?
        if wantsMRC {
            var mrcResult: (url: URL, bytes: Int, report: MRCDocumentReport)?
            do {
                mrcResult = try await mrcCompress(workIn, preset: preset, to: work,
                                                  forceEligible: forceEligible,
                                                  verifierOverride: verifierOverride,
                                                  progress: { reportProgress(0.45 + $0 * 0.5) })
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                mrcResult = nil   // D10: any MRC failure ships the gs output below, never a throw
            }
            if let (mrcURL, mrcBytes, report) = mrcResult {
                // Two questions decide the hybrid's fate, in this order and once each. First: is it
                // a legitimate compress artefact at all? A variant ≥ the input can neither ship (R6)
                // nor be offered as a version to switch to (spec §6.3's withhold rule) — and asking
                // it first is what keeps the validation below off every document whose hybrid is out
                // of the running anyway. Second: does it validate? Only then does the D7 size gate
                // decide which of the two legitimate variants SHIPS — the loser is retained either
                // way (spec §5's R7-asymmetry reversal). Validating here rather than above the size
                // gate is deliberate: hoisted, it would add a page-render pass to EVERY MRC document.
                if mrcBytes < inputSize, await validatesOffPool(input: workIn, output: mrcURL) {
                    if mrcBytes < outputSize {
                        // The gs output is about to be parked as a version to switch to, so it
                        // passes the same check as one that ships.
                        var gsIsLegitimate = outputSize < inputSize
                        if gsIsLegitimate {
                            gsIsLegitimate = await validatesOffPool(input: workIn, output: workOut)
                        }
                        // The hybrid wins.
                        try Self.deliver(mrcURL, to: output)
                        // The losing version becomes the runner-up: a plain copy into the caller's
                        // cache slot, so an MRC-shipped document ALWAYS offers the switch (R7).
                        // Normally that is the gs output; when gs itself bloated (≥ input) or is
                        // damaged, it is a variant that must not be offered — so the UNTOUCHED
                        // ORIGINAL is parked instead (`runnerUpBytes == before` is the marker the UI
                        // reads to label that card "Original"; it is not a compress artefact, so the
                        // withhold rule does not reach it — spec §6.4, DECISIONS 2026-07-24).
                        // Best-effort — the user's output has already shipped, so a cache-write
                        // failure must never fail the job: the version is then not offered.
                        reportProgress(1.0)
                        mrcReport?(report)
                        // The descriptor names the PARKED loser, never the winner: `.mrc` shipped, so
                        // the retained variant is the gs output, or the untouched original when gs
                        // bloated. Its presence — not which variant won — is what the UI keys the
                        // switch on.
                        var parked: RetainedVariant? = RetainedVariant(
                            kind: gsIsLegitimate ? .plain : .original,
                            bytes: gsIsLegitimate ? outputSize : inputSize, searchable: false)
                        if let alternateOutput,
                           !park(gsIsLegitimate ? workOut : workIn, at: alternateOutput) {
                            parked = nil
                        }
                        return RowOutcome(originalBytes: inputSize, finalBytes: mrcBytes,
                                          compress: .compressed(before: inputSize, after: mrcBytes),
                                          shippedVariant: .mrc, runnerUp: parked)
                    }
                    // The hybrid lost the size gate but is a legitimate, validated variant, so it is
                    // RETAINED and offered as the runner-up beside the gs winner (spec §5's R7
                    // reversal: the consent sheet is about the LOOK of the page, not only bytes).
                    // The copy itself waits until the gs delivery has actually landed — a job that
                    // throws on its way there must leave no parked remnant behind, exactly as the
                    // winner branch above copies only after its own rename.
                    retainedHybrid = (url: mrcURL, bytes: mrcBytes)
                }
                // The attempt's report is the spec §6 debugging record regardless of the gate
                // outcome, so it ships even though the attempt lost. Reached only on the loss path —
                // the winner branch fired it and returned.
                mrcReport?(report)
            }
        }

        // 5. Never emit a larger file — on no gain keep the original and write nothing. The
        //    ≥-input output must still be a valid PDF (opens, page count preserved): otherwise a
        //    silent gs corruption that happens to be ≥ the input would masquerade as `.noGain`.
        //    A retained hybrid cannot reach this branch: retention means `gs ≤ hybrid < input`, so
        //    the gs output is itself smaller than the input and the guard below passes.
        guard outputSize < inputSize else {
            guard let outDoc = PDFDocument(url: workOut), outDoc.pageCount == pageCount else {
                throw namingAFullDisk(.ghostscriptFailed("Ghostscript produced an invalid output."),
                                      in: work, inputSize: inputSize, stderr: result.stderr)
            }
            return RowOutcome(originalBytes: inputSize, finalBytes: inputSize,
                              compress: .noGain(bytes: inputSize))
        }

        // 6. Re-validate the smaller output before it is delivered. Validation renders pages —
        //    blocking work — so it hops off the cooperative pool (§6.1).
        guard try await offloadBlocking({ [validator] in
            try validator.validate(input: workIn, output: workOut, samplePages: 3)
        }) else {
            let failure = namingAFullDisk(.validationFailed, in: work, inputSize: inputSize, stderr: result.stderr)
            // A full disk cuts the output short, which can also lose the attached files.
            if failure is CompressError,
               let before = PDFDocument(url: workIn), let after = PDFDocument(url: workOut),
               !after.keepsAttachedFiles(of: before) {
                throw AttachedFilesError()
            }
            throw failure
        }

        // 7. Deliver.
        try Self.deliver(workOut, to: output)

        reportProgress(1.0)
        // The gs output has shipped; only now is the retained hybrid copied into the caller's cache
        // slot — best-effort for the same reason as the winner branch's park, and after the delivery
        // for the same reason the winner's is: nothing is left behind by a job that failed.
        var parkedHybrid: RetainedVariant?
        if let retainedHybrid {
            if alternateOutput.map({ park(retainedHybrid.url, at: $0) }) ?? true {
                parkedHybrid = RetainedVariant(kind: .mrc, bytes: retainedHybrid.bytes,
                                               searchable: false)
            }
        }
        return RowOutcome(originalBytes: inputSize, finalBytes: outputSize,
                          compress: .compressed(before: inputSize, after: outputSize),
                          shippedVariant: .plain, runnerUp: parkedHybrid)
    }

    /// Throws for a document that Ghostscript would lose a part of and still report success.
    private static func refuseWhatWouldBeLost(of source: PDFDocument) throws {
        // Ghostscript turns a portfolio into one of its attached files, without the cover.
        if source.isPortfolio, source.attachedFileCount > 0 { throw AttachedFilesError() }
        if source.holdsUncountedPages { throw DamagedPagesError() }
    }

    /// Compresses a protected file into a new one in `folder`, locked the way the source is, and
    /// returns it once the lock and the page count are proven. Its size and its content are not
    /// compared with the source's. When this throws, it leaves no file.
    ///
    /// One Ghostscript pass opens, compresses and locks. While it runs, Ghostscript keeps unlocked page
    /// data in its own private scratch folder, which goes when it ends. The rebuilds of scans, which
    /// write plain files, are not tried.
    ///
    /// - Parameters:
    ///   - source: opened from a private copy, as gs cannot be given a path in the user's folders. The
    ///     copy must be named `LockedPDF.copyName`: gs reads some characters of a path as its own.
    ///   - folder: private to the app.
    func compress(_ source: LockedPDF,
                  preset: CompressPreset,
                  in folder: URL,
                  progress: @escaping (Double) -> Void) async throws -> URL {
        guard source.url.lastPathComponent == LockedPDF.copyName else {
            throw CompressError.ghostscriptFailed("the copy is not named \(LockedPDF.copyName)",
                                                  summary: CompressError.validationFailed.errorDescription)
        }
        try await offloadBlocking { try Self.refuseWhatWouldBeLost(of: source.document) }
        // Sent with the password, as the arguments of a process are there for others to read.
        let details = SourceDetails.postScript(for: source.document) ?? ""
        let script = try source.script() + Data(details.utf8)
        let folder = folder.canonical
        let output = folder.appendingPathComponent("\(UUID().uuidString).pdf")
        // Ghostscript encrypts a language set from outside twice when it packs it into an object stream.
        let unpacked = details.contains("/Lang ") ? ["-dWriteObjStms=false"] : []
        let pageCount = source.document.pageCount
        do {
            let result = try await Self.inPlainWords {
                try await runner.allowing(pages: pageCount).run(
                    arguments: unpacked + Self.arguments(preset, output: output, input: "-"),
                    script: script,
                    // gs opens its output again to set the lock, which takes reading it.
                    readPaths: [source.url, output],
                    writePaths: [folder],
                    onProgress: { progress(min(1.0, Double($0) / Double(max(pageCount, 1)))) })
            }
            try Task.checkCancellation()
            func namingAFullDisk(_ failure: CompressError) -> any Error {
                self.namingAFullDisk(failure, in: folder, inputSize: Self.fileSize(source.url), stderr: result.stderr)
            }
            guard result.exitCode == 0 else {
                throw namingAFullDisk(.ghostscriptFailed("exit \(result.exitCode)",
                                                         summary: CompressError.validationFailed.errorDescription))
            }
            do {
                try await offloadBlocking { try source.check(output) }
            } catch {
                // A full disk cuts the output short, which also loses its lock.
                let failure = namingAFullDisk(.validationFailed)
                throw failure is SaveFailure ? failure : error
            }
            try Task.checkCancellation()
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    private static func arguments(_ preset: CompressPreset, output: URL, input: String,
                                  details: String? = nil) -> [String] {
        let setup = [preset.gsDistillerParams(), details].compactMap { $0 }.joined(separator: " ")
        return preset.gsArguments() + ["-sOutputFile=\(output.path)", "-c", setup, "-f", input]
    }

    private static func inPlainWords(_ run: () async throws -> ProcessResult) async throws -> ProcessResult {
        do {
            return try await run()
        } catch GhostscriptError.timedOut(let seconds) {
            throw timedOut(after: seconds)
        } catch GhostscriptError.launchFailed(let reason) {
            throw CompressError.ghostscriptFailed(reason, summary: CompressError.validationFailed.errorDescription)
        }
    }

    /// Copies a version to switch to into its slot. False when the copy is not as long as its source,
    /// or when the slot is taken: a file already there is never touched.
    func park(_ version: URL, at slot: URL) -> Bool {
        let fm = FileManager.default
        let part = slot.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).part")
        defer { try? fm.removeItem(at: part) }
        RunnerUpStore.makeFolder(slot.deletingLastPathComponent())
        try? copyVersion(version, part)
        // A locked original's lock comes with the copy, and a slot must stay removable.
        fm.unlockCopy(at: part)
        guard Self.fileSize(part) == Self.fileSize(version) else { return false }
        return (try? fm.moveItemExclusively(at: part, to: slot)) != nil
    }

    /// Copy the result onto the DESTINATION volume, then rename into place (same volume, so the
    /// rename cannot fail across devices). The rename refuses a taken name rather than replacing it.
    static func deliver(_ staged: URL, to output: URL) throws {
        let fm = FileManager.default
        let destTemp = WorkFiles.hiddenFile(
            .delivery, beside: output.deletingLastPathComponent().canonical
                .appendingPathComponent(output.lastPathComponent))
        try WorkFiles.shared.claim(destTemp)
        defer { WorkFiles.shared.release(destTemp) }
        var placed = false
        defer { if !placed { try? fm.removeItem(at: destTemp) } }
        // Checked on both sides of the copy, the slow part: a cancel during it must ship nothing.
        try Task.checkCancellation()
        do {
            try fm.copyItem(at: staged, to: destTemp)
            try Task.checkCancellation()
            try fm.moveItemExclusively(at: destTemp, to: output)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            throw SaveFailure(error, saving: output)
        }
        placed = true
    }

    /// Staging happens in the temporary folder, so only a full disk is worth rewording: its own
    /// error would name a file the user has never seen.
    static func namingAFullStartupDisk(_ work: () throws -> Void) throws {
        do {
            try work()
        } catch {
            guard SaveFailure.isOutOfSpace(error) else { throw error }
            throw SaveFailure.startupDiskFull
        }
    }

    /// Ghostscript reports a full disk as any other failure, or as success with an empty or
    /// cut-off file, and then says it could not close its output. Its working files and that output
    /// can take several times the input. With almost nothing free it can fail without a word.
    static func isDiskFull(free: Int, inputSize: Int, stderr: String) -> Bool {
        free < 50_000_000
            || (free < inputSize * 4 && stderr.contains(GhostscriptRunner.cutShortMessage))
    }

    private func namingAFullDisk(_ failure: CompressError, in work: URL, inputSize: Int,
                                 stderr: String) -> any Error {
        if let free = freeSpace(work), Self.isDiskFull(free: free, inputSize: inputSize, stderr: stderr) {
            return SaveFailure.startupDiskFull
        }
        return failure
    }

    /// What the user is shown — and what the job list retains — when gs fails.
    ///
    /// Both gs's stdout AND stderr are attacker-influenced text (gs quotes fragments of the
    /// input in its messages on either stream — measured: a bogus `-sDEVICE` puts its whole
    /// diagnosis on stdout with nothing on stderr at all), so the message combines the tail of
    /// both: the earlier lines of a long gs failure are repetition, the diagnosis is at the end.
    /// The runner already caps what it captures on each stream; this caps what is displayed.
    private static func failureMessage(_ result: ProcessResult) -> String {
        func tail(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .suffix(2)
                .joined(separator: " ")
        }
        let combined = [tail(result.stderr), tail(result.stdout)]
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        guard !combined.isEmpty else { return "exit \(result.exitCode)" }
        return combined.count > 300 ? String(combined.prefix(300)) + "…" : combined
    }

    /// Whether nothing about the document as a whole rules out rebuilding it as a black-and-white
    /// scan. A page can still decline once it is rendered.
    static func canRebuildBilevel(_ document: PDFDocument) throws -> Bool {
        // The rebuild is a fresh document of bitmaps: annotations and form fields cannot be
        // carried over.
        guard carriesOver(document, maxPages: maxBilevelPages) else { return false }
        return try (0..<document.pageCount).allSatisfy {
            try Task.checkCancellation()
            return document.page(at: $0)?.annotations.isEmpty == true
        }
    }

    /// The same question for the MRC hybrid rebuild of a colour scan.
    static func canRebuildMRC(_ document: PDFDocument) throws -> Bool {
        guard carriesOver(document, maxPages: maxMRCPages) else { return false }
        // One complex page rules out the whole document before any rasterising, because the
        // fallback path rasterises and rasterising text is destruction.
        return try (0..<document.pageCount).allSatisfy {
            try Task.checkCancellation()
            guard let page = document.page(at: $0) else { return false }
            return MRCClassifier.structure(of: page) == .simpleSingleImage
        }
    }

    /// How many points one unit of the page's own space measures, from its `/UserUnit`.
    private static func userUnit(of page: PDFPage) -> CGFloat {
        var unit: CGPDFReal = 1
        guard let dictionary = page.pageRef?.dictionary,
              CGPDFDictionaryGetNumber(dictionary, "UserUnit", &unit), unit >= 0.0001, unit.isFinite else { return 1 }
        return unit
    }

    /// The page's longest side in points, which its resolution is judged by. A unit below one point
    /// does not count, so that it never makes the picture coarser.
    private static func longestSide(of page: PDFPage, box: CGRect) -> CGFloat {
        max(box.width, box.height) * max(1, userUnit(of: page))
    }

    /// Whether a rebuild, which writes a fresh document, would keep what belongs to the document
    /// as a whole: every page, the bookmarks, the attached files and the lock.
    private static func carriesOver(_ document: PDFDocument, maxPages: Int) -> Bool {
        hasEveryPage(document, maxPages: maxPages)
            && document.outlineRoot == nil && document.attachedFileCount == 0 && !document.isEncrypted
    }

    /// Rung 2: binarise every page and re-encode it as CCITT G4. Returns the output size, or nil
    /// when the document is not a good fit — in which case the caller falls back to Rung 1.
    ///
    /// Binarisation is irreversible in appearance terms, so a page that is not genuinely
    /// near-two-tone aborts the whole attempt: a wrongly-binarised photograph is a far worse
    /// outcome than a missed saving.
    /// The D7 gates' validation, off the cooperative pool (§6.1) — rendering sample pages is
    /// blocking work. Validation is bounded (`OutputValidator.maxWidenedPages` sampled renders)
    /// and has no cancellation points of its own — inside the hop there is no current task, so a
    /// check there would be a silent no-op. Callers keep their post-await
    /// `Task.checkCancellation()`; any validator error reads as "invalid".
    private func validatesOffPool(input: URL, output: URL) async -> Bool {
        (try? await offloadBlocking { [validator] in
            try validator.validate(input: input, output: output, samplePages: 3)
        }) ?? false
    }

    /// The document a rebuild reads page by page, or nil when it is too long or PDFKit may not
    /// return all of its pages: the rebuild would lose those, and nothing after it could tell.
    private static func rebuildSource(_ input: URL, maxPages: Int) -> PDFDocument? {
        guard let document = PDFDocument(url: input),
              hasEveryPage(document, maxPages: maxPages) else { return nil }
        return PDFDocument.inPageOrder(input)
    }

    /// Short enough to rebuild, and PDFKit returns all of its pages. Asked before the slow check
    /// of the page order.
    private static func hasEveryPage(_ document: PDFDocument, maxPages: Int) -> Bool {
        (1...maxPages).contains(document.pageCount) && document.hasSoundPageTree
    }

    /// The page's crop box where a rebuilt page, upright and starting at 0,0, needs it; nil when the
    /// page has none. The box is taken as the file has it, even where it reaches outside the page or
    /// is empty: viewers differ on those, and each then shows what it showed of the source.
    private static func displayedCrop(of page: PDFPage, mediaBox: CGRect) -> CGRect? {
        guard let crop = page.pageRef?.getBoxRect(.cropBox), crop != mediaBox,
              [crop.minX, crop.minY, crop.maxX, crop.maxY].allSatisfy(\.isFinite) else { return nil }
        return turned(crop, on: mediaBox, by: page.rotation)
    }

    /// Where `box` lies once the page is turned clockwise by `rotation` and starts at 0,0.
    static func turned(_ box: CGRect, on mediaBox: CGRect, by rotation: Int) -> CGRect {
        // Turning a point is the inverse of `userPoint`, which is `userPoint` with the opposite
        // rotation on the page as displayed.
        let upright = CGRect(origin: .zero, size: PDFWriter.displayedSize(mediaBox: mediaBox, rotation: rotation))
        func turned(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            PDFWriter.userPoint(displayed: CGPoint(x: x - mediaBox.minX, y: y - mediaBox.minY),
                                mediaBox: upright, rotation: -rotation)
        }
        let a = turned(box.minX, box.minY), b = turned(box.maxX, box.maxY)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    private func bilevelCompress(_ input: URL,
                                 preset: CompressPreset,
                                 to work: URL,
                                 progress: @escaping (Double) -> Void) async throws -> Int? {
        guard let document = Self.rebuildSource(input, maxPages: Self.maxBilevelPages),
              try Self.canRebuildBilevel(document) else { return nil }

        // A searchable OCR text layer is carried over — extracted per page and re-embedded on the
        // rebuilt page (below) — because the common way a scan reaches Rung 2 with text is this
        // app's own OCR having added it, and silently stripping that would be a regression.
        var pages: [BilevelPDFComposer.Page] = []
        pages.reserveCapacity(document.pageCount)
        var textPageIndices: [Int] = []

        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { return nil }
            let box = page.bounds(for: .mediaBox)
            guard box.width > 0, box.height > 0 else { return nil }

            // Read before the text, which widens the page's crop box.
            let crop = Self.displayedCrop(of: page, mediaBox: box)

            // Preserve an OCR text layer if the page carries one. Text that cannot be faithfully
            // re-embedded declines the whole document to gs, which keeps it.
            guard let ocrText = ScanTextLayer.text(on: page) else { return nil }
            if !ocrText.isEmpty { textPageIndices.append(index) }

            // Render at the preset's bilevel DPI, bounded so a hostile /MediaBox cannot blow memory.
            let scale = CGFloat(preset.bilevelDPI) / 72.0
            let longestSide = Self.longestSide(of: page, box: box)
            let maxDimension = min(longestSide * scale, Self.maxBilevelPixels)

            // That cap is a memory guard and must never double as a silent quality decision. On a
            // large-format page it becomes one: an A0 sheet at the highest preset clamps to about
            // 107 dpi, losing hairlines and small print — and the result is still smaller, so it
            // would ship as a success. Below the floor, decline and let Rung 1 handle it.
            guard maxDimension / longestSide * 72.0 >= Self.minBilevelDPI else { return nil }

            let rendered = try service.render(page, maxDimension: maxDimension)

            // `binarise` applies the near-bilevel gate itself and returns nil when the page fails
            // it, so calling `isNearBilevel` first would only repeat the same full-bitmap scan.
            guard let bitmap = BilevelScan.binarise(rendered, dpi: maxDimension / longestSide * 72),
                  let binarised = bitmap.cgImage,
                  let encoded = CCITTEncoder.encode(binarised) else { return nil }

            // The render is upright (rotation baked into the pixels), so the composed page uses the
            // displayed size (swapped at 90°/270°) and carries no `/Rotate` — see `BilevelPDFComposer.Page`.
            pages.append(.init(image: encoded,
                               size: PDFWriter.displayedSize(mediaBox: box, rotation: page.rotation),
                               crop: crop,
                               userUnit: Self.userUnit(of: page),
                               text: ocrText))
            progress(Double(index + 1) / Double(document.pageCount))
        }

        let data = try BilevelPDFComposer.compose(pages: pages, details: SourceDetails(of: document))
        let staged = work.appendingPathComponent("bilevel.pdf")
        try data.write(to: staged, options: .atomic)

        // Fail-safe: an OCR layer that did not survive the rebuild would ship a smaller file that
        // silently lost the user's searchable text — the size race cannot catch that, so verify it
        // here and decline to gs if it did not. Mirrors `OCREngine.validateOCROutput`'s text check
        // (a fresh document, so its verbatim-prefix invariant does not apply). Skipped entirely for
        // the text-free scans that are Rung 2's common case.
        if !textPageIndices.isEmpty {
            guard let rebuilt = PDFDocument(url: staged) else { return nil }
            for index in textPageIndices {
                guard let page = rebuilt.page(at: index), ScanTextLayer.text(on: page)?.isEmpty == false
                else { return nil }
            }
        }
        return data.count
    }

    /// Rung 3: per-page MRC with own-render JPEG fallback (spec §5). Returns the composed hybrid's
    /// byte count and per-page report, or nil to decline the whole document. Per-page failures decline
    /// to fallback content internally; a composition or write failure DOES propagate out of this method —
    /// the routing gate converts it to a whole-document decline at the call site (same catch shape as
    /// Rung 2's `bilevelCompress` caller). Only `CancellationError` may pass through that call-site catch.
    ///
    /// `internal` rather than `private` so `CompressEngineMRCTests` can reach it directly,
    /// isolated from the gs race and the routing/D7 gate (Task 15, wired) that `compress` calls
    /// it behind in production (`CompressEngineRoutingTests` exercises that wired path).
    /// `forceEligible` and
    /// `verifierOverride` are test-only seams (both default off): the former pushes a page past the
    /// classifier envelope, the latter rewrites a page's verifier score so the verify→fallback swap
    /// (spec §9) can be exercised deterministically. `compress` forwards the engine's own
    /// same-named properties here, which are themselves test-only and default off — no production
    /// caller ever sets either.
    func mrcCompress(_ input: URL,
                     preset: CompressPreset,
                     to work: URL,
                     forceEligible: Bool = false,
                     verifierOverride: ((MRCVerifier.Score) -> MRCVerifier.Score)? = nil,
                     progress: @escaping (Double) -> Void) async throws
                     -> (url: URL, bytes: Int, report: MRCDocumentReport)? {
        guard let document = Self.rebuildSource(input, maxPages: Self.maxMRCPages),
              try Self.canRebuildMRC(document) else { return nil }

        var pages: [MRCComposer.Page] = []
        var verdicts: [MRCPageVerdict] = []
        var anyMRC = false
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { return nil }
            let box = page.bounds(for: .mediaBox)
            guard box.width > 0, box.height > 0 else { return nil }

            // Render at the preset's bilevel DPI, bounded so a hostile /MediaBox cannot blow memory,
            // and — for MRC — never ABOVE the scan's own resolution: rendering a 200-dpi scan at 300
            // only upsamples, inflating every layer (mask most of all) for no real detail, which is
            // exactly what pushed sharp-text MRC past the size budget. `sourceImageLongEdge` is the
            // scan's native long edge; capping the render there keeps text as crisp as the source
            // while paying only the honest byte count. Absent (non-single-image page — never on this
            // path) it does not constrain.
            let scale = CGFloat(preset.bilevelDPI) / 72.0
            let longestSide = Self.longestSide(of: page, box: box)
            let sourceCap = MRCClassifier.sourceImageLongEdge(of: page).map(CGFloat.init)
                ?? .greatestFiniteMagnitude
            let maxDimension = min(longestSide * scale, Self.maxBilevelPixels, sourceCap)

            // That cap is a memory guard and must never double as a silent quality decision. On a
            // large-format page it becomes one: an A0 sheet at the highest preset clamps to about
            // 107 dpi, losing hairlines and small print — and the result is still smaller, so it
            // would ship as a success. Below the floor, decline and let Rung 1 handle it. (The
            // source-resolution cap can also trip this floor — a sub-150-dpi colour scan declines to
            // gs rather than shipping a blocky rebuild, which is the right call.)
            guard maxDimension / longestSide * 72.0 >= Self.minBilevelDPI else { return nil }

            let content: MRCComposer.PageContent
            let verdict: MRCPageVerdict
            do {
                (content, verdict) = try mrcPage(page, box: box, maxDimension: maxDimension,
                                                 preset: preset, forceEligible: forceEligible,
                                                 verifierOverride: verifierOverride)
            } catch is MRCDecline {
                return nil                              // a page with no fallback → decline the document
            }
            // The layers are rendered upright (rotation baked into the pixels), so the composed page
            // uses the displayed size (swapped at 90°/270°) and carries no `/Rotate` — see `MRCComposer.Page`.
            pages.append(MRCComposer.Page(content: content,
                                          size: PDFWriter.displayedSize(mediaBox: box, rotation: page.rotation),
                                          crop: Self.displayedCrop(of: page, mediaBox: box),
                                          userUnit: Self.userUnit(of: page)))
            verdicts.append(verdict)
            if case .mrcEncoded = verdict { anyMRC = true }
            progress(Double(index + 1) / Double(document.pageCount))
        }   // per-page rasters go out of scope here — only the encoded payloads are retained (R13)

        guard anyMRC else { return nil }                // R7: no MRC page → nothing to gain over gs
        let data = try MRCComposer.compose(pages: pages, details: SourceDetails(of: document))
        let out = work.appendingPathComponent("mrc.pdf")
        try data.write(to: out, options: .atomic)
        return (out, data.count, MRCDocumentReport(verdicts: verdicts))
    }

    /// One page: classify → segment → encode → verify (D6), else the fallback JPEG (R5). Returns
    /// the composed content and the verdict recorded for it. Throws only `MRCDecline`, and only when
    /// even the full-page render fails so no fallback is possible.
    private func mrcPage(_ page: PDFPage, box: CGRect, maxDimension: CGFloat,
                         preset: CompressPreset, forceEligible: Bool,
                         verifierOverride: ((MRCVerifier.Score) -> MRCVerifier.Score)?) throws
                         -> (MRCComposer.PageContent, MRCPageVerdict) {
        // The full render feeds both the MRC split and the fallback; if it fails there is nothing
        // to ship for this page, so the whole document declines.
        guard let full = try? service.render(page, maxDimension: maxDimension) else { throw MRCDecline() }

        // One tiny classifier render (R14) yields the eligibility signals — also recorded on an
        // MRC verdict as the debugging trail (spec §6).
        let classifierDimension = MRCClassifier.renderDimension(for: page)
        let features = (try? service.render(page, maxDimension: classifierDimension))
            .flatMap(MRCClassifier.features(of:))

        if !forceEligible {
            guard let features else {
                return (try fallbackJPEG(page, box: box, preset: preset), .fallback(.renderFailed))
            }
            if let reason = MRCClassifier.verdict(features: features) {
                return (try fallbackJPEG(page, box: box, preset: preset), .fallback(reason))
            }
        }

        // Eligible (or forced). A missing feature record only arises on the forced path, where the
        // classifier render was skipped or failed; the verdict still needs one, so default to zeros.
        let recorded = features ?? MRCPageFeatures(inkCoverage: 0, meanComponentSize: 0,
                                                   componentCount: 0, colourCoverage: 0,
                                                   moderateChromaCoverage: 0)

        guard let segmented = MRCSegmenter.segment(full) else {
            return (try fallbackJPEG(page, box: box, preset: preset), .fallback(.segmentationFailed))
        }
        guard let encoded = MRCPageEncoder.encode(segmented, preset: preset),
              let candidate = MRCPageEncoder.recompose(encoded) else {
            return (try fallbackJPEG(page, box: box, preset: preset), .fallback(.encodeFailed))
        }

        // Verify the recomposed hybrid against the original over the ink region (D6) — the smear
        // gate. A dimension mismatch (never expected: candidate, input and mask share the render
        // size) has no meaningful score, so it is treated as a rejection, not a silent pass.
        var score = MRCVerifier.score(candidate: candidate, input: full, mask: segmented.mask)
            ?? MRCVerifier.Score(normalisedError: .infinity, pass: false)
        if let verifierOverride { score = verifierOverride(score) }
        guard score.pass else {
            return (try fallbackJPEG(page, box: box, preset: preset),
                    .fallback(.verifierRejected(score: score.normalisedError)))
        }

        let content = MRCComposer.PageContent.mrc(background: encoded.background,
                                                  foreground: encoded.foreground, mask: encoded.mask)
        return (content, .mrcEncoded(recorded))
    }

    /// The R5 fallback: re-render the page at the preset's contone DPI (below the MRC render's mono
    /// DPI, so genuinely smaller) and JPEG it at the background layer's quality. A render failure
    /// here leaves the page with nothing to ship, so it declines the whole document.
    private func fallbackJPEG(_ page: PDFPage, box: CGRect,
                              preset: CompressPreset) throws -> MRCComposer.PageContent {
        let scale = CGFloat(preset.imageDPI) / 72.0
        let sourceCap = MRCClassifier.sourceImageLongEdge(of: page).map(CGFloat.init)
            ?? .greatestFiniteMagnitude
        let maxDimension = min(Self.longestSide(of: page, box: box) * scale, Self.maxBilevelPixels, sourceCap)
        guard let image = try? service.render(page, maxDimension: maxDimension),
              let jpeg = MRCPageEncoder.encodeJPEG(image, quality: MRCPageEncoder.fallbackQuality(for: preset))
        else { throw MRCDecline() }
        return .jpeg(jpeg)
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}
