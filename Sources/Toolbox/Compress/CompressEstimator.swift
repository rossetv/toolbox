// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Foundation
import PDFKit

/// Abstracts the PDF analysis calls `CompressEstimator` needs, so tests can inject a
/// slow/misbehaving analyser and exercise the time box without waiting on real
/// (slow) I/O. `PDFService` conforms via the retroactive extension below — no shared-layer
/// file is touched.
protocol PDFAnalysing {
    func pageCount(_ url: URL) throws -> Int
    func classify(_ url: URL) throws -> PDFContentType
}

extension PDFService: PDFAnalysing {}

/// Predicts a compressed file's size **before** the run, so the batch UI can show "~2.1 MB" next
/// to a queued file.
///
/// The prediction is measured, not assumed: the real engine compresses a sample page or two (or the
/// whole of a small file) and the source size is scaled by what that achieved. Time-boxed: a quality
/// not measured in time has no estimate at all rather than a guess.
struct CompressEstimator {
    /// Calls back once a number of seconds have passed, unless what it returns is called first.
    typealias Timer = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> @Sendable () -> Void

    private let analyser: PDFAnalysing
    private let timeBudget: TimeInterval
    private let engine: (any Compressing)?
    private let timer: Timer
    private let samples: Slots
    private let inspections: Slots

    /// How long stopped work may keep its slot. Ghostscript and a page being rebuilt end well
    /// inside this, so only a file that hangs outlasts it.
    static let stoppingGrace: TimeInterval = 60

    /// - Parameters:
    ///   - engine: what compresses the sample; nil means the real engine.
    ///   - timer: what the time limits are measured with; a test passes its own.
    ///   - samples, inspections: where estimates wait their turn. Every estimator shares the
    ///     defaults; a test passes its own so as not to wait for another test's estimates.
    init(analyser: PDFAnalysing = PDFService(), timeBudget: TimeInterval = 30,
         engine: (any Compressing)? = nil, timer: @escaping Timer = CompressEstimator.wallClock,
         samples: Slots = CompressEstimator.sharedSamples,
         inspections: Slots = CompressEstimator.sharedInspections) {
        self.analyser = analyser
        self.timeBudget = timeBudget
        self.engine = engine ?? (try? GhostscriptRunner()).map { CompressEngine(runner: $0) }
        self.timer = timer
        self.samples = samples
        self.inspections = inspections
    }

    static let wallClock: Timer = { seconds, fire in
        let item = DispatchWorkItem(block: fire)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }

    /// What is known about a file so far: its classification, and the predictions of the presets
    /// measured. The classification is nil when it failed or did not arrive within the time box, so
    /// a caller that reasons about the engine path must not assume one. There can be a
    /// classification and no estimates.
    struct Analysis {
        var contentType: PDFContentType?
        /// Locked, or limited in its use: a run adds no text to such a file.
        var isProtected = false
        var estimates: [CompressPreset: SizeEstimate] = [:]
        /// Nothing more is coming: a preset without an estimate will not get one.
        var isFinal = false
    }

    /// The classification as soon as it is known, then again with each preset's prediction as it is
    /// measured, `first` ahead of the others. The stream ends when all are done, or when the time
    /// box, which does not count waiting in line, runs out.
    ///
    /// Cancelling the calling task stops the sample, Ghostscript included.
    ///
    /// - Parameters:
    ///   - mrcEligible: the row's `rebuildScan` override, defaulted to `true` where the user has
    ///     expressed no preference. Deliberately has NO default: the opt-out is only honest if every
    ///     call site states it.
    ///   - keeps: the version of a scan delivered even when the other is smaller; nil for the smaller.
    ///   - onlyFirst: measure `first` and no other.
    ///   - password: what opens the file, when it is locked. What is written to disk is then locked too,
    ///     as it is for a file that only limits what may be done with it.
    func analyse(_ input: URL, mrcEligible: Bool, keeps: EngineVariant?,
                 first: CompressPreset, onlyFirst: Bool = false, password: FilePassword? = nil) -> AsyncStream<Analysis> {
        AsyncStream { continuation in
            let work = Task.detached(priority: .utility) {
                var spent: TimeInterval = 0
                let inspected = await inspections.hold(grace: Self.stoppingGrace, timer: timer) {
                    let start = DispatchTime.now()
                    defer { spent = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9 }
                    return await within(timeBudget, of: continuation) { await inspect(input, password: password) }
                }
                if let (pages, type, isProtected) = inspected ?? nil {
                    continuation.yield(Analysis(contentType: type, isProtected: isProtected))
                    _ = await samples.hold(grace: Self.stoppingGrace, timer: timer) {
                        await within(max(0, timeBudget - spent), of: continuation) {
                            await measure(input, pageCount: pages, type: type, mrcEligible: mrcEligible,
                                          keeps: keeps, first: first, onlyFirst: onlyFirst,
                                          isProtected: isProtected, password: password) { continuation.yield($0) }
                        }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    /// Ends the stream, and so cancels the work, once `seconds` run out. The stream does not wait
    /// for the work to stop: a call into PDFKit cannot be cancelled.
    private func within<T>(_ seconds: TimeInterval, of stream: AsyncStream<Analysis>.Continuation,
                           _ work: () async -> T) async -> T {
        let callOff = timer(seconds) { stream.finish() }
        defer { callOff() }
        return await work()
    }

    private func inspect(_ input: URL, password: FilePassword?) async
        -> (pages: Int, type: PDFContentType, isProtected: Bool)? {
        let analyser = self.analyser
        return await Self.offPool { () -> (pages: Int, type: PDFContentType, isProtected: Bool)? in
            if password != nil || LockedPDF.isProtected(input) {
                guard let document = try? LockedPDF(opening: input, password: password?.text).document else { return nil }
                return (document.pageCount, PDFService().classify(document), true)
            }
            guard Self.fileSize(input) > 0, let pages = try? analyser.pageCount(input),
                  let type = try? analyser.classify(input) else { return nil }
            return (pages, type, false)
        }
    }

    /// Reports after each preset. The engine is never started once the task is cancelled.
    private func measure(_ input: URL, pageCount: Int, type: PDFContentType, mrcEligible: Bool,
                         keeps: EngineVariant?, first: CompressPreset, onlyFirst: Bool, isProtected: Bool,
                         password: FilePassword?, report: (Analysis) -> Void) async {
        guard let engine else { return }
        let inputSize = Self.fileSize(input)
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("Toolbox/\(UUID().uuidString)", isDirectory: true)
        defer { WorkFiles.shared.removeFolder(work) }
        do {
            try WorkFiles.shared.makeFolder(work, attributes: [.posixPermissions: 0o700])
            let compress: (CompressPreset) async throws -> Double
            if isProtected {
                guard let engine = engine as? CompressEngine, let sample = await Self.offPool({
                    Self.lockedSample(of: input, size: inputSize, password: password, in: work)
                }) else { return }
                let before = Double(Self.fileSize(sample.url))
                compress = { preset in
                    let result = try await engine.compress(sample, preset: preset, in: work) { _ in }
                    return Double(Self.fileSize(result)) / before
                }
            } else {
                var sample = input
                if pageCount > 1 {
                    guard let written = await Self.offPool({
                        Self.sample(of: input, size: inputSize, type: type, mrcEligible: mrcEligible, in: work)
                    }) else { return }
                    sample = written
                }
                compress = { [sample] preset in
                    let outcome = try await engine.compress(
                        sample, preset: preset, to: work.appendingPathComponent("\(preset.rawValue).pdf"),
                        alternateOutput: nil, rebuildScan: mrcEligible ? nil : false,
                        mrcReport: nil) { _ in }
                    var delivered = outcome.finalBytes
                    if let keeps, let other = outcome.runnerUp, other.kind == keeps { delivered = other.bytes }
                    return Double(delivered) / Double(outcome.originalBytes)
                }
            }
            var analysis = Analysis(contentType: type, isProtected: isProtected)
            let others = onlyFirst ? [] : CompressPreset.allCases.filter { $0 != first }
            for preset in [first] + others {
                try Task.checkCancellation()
                // Nobody is waiting on an estimate, so it must not crowd out what they are doing.
                let ratio = try await EngineWork.$qos.withValue(.utility) { try await compress(preset) }
                let predicted = max(1, min(inputSize, Int((Double(inputSize) * ratio).rounded())))
                analysis.estimates[preset] = SizeEstimate(predictedBytes: predicted, isFallback: false)
                report(analysis)
            }
        } catch {
            return
        }
    }

    // MARK: sampling

    private static let smallFileBytes = 500_000

    /// The file to compress in place of `input`: a few of its pages written to `folder`, or `input`
    /// itself where that is as cheap. Nil when no sample would tell its size.
    private static func sample(of input: URL, size: Int, type: PDFContentType, mrcEligible: Bool,
                               in folder: URL) -> URL? {
        // It can have been replaced since it was looked at, and a sample written here has no lock.
        guard let document = PDFDocument(url: input), !document.isEncrypted else { return nil }
        let isRebuilt = mayRebuild(document, type: type, mrcEligible: mrcEligible)
        switch sample(of: document, size: size, isRebuilt: isRebuilt) {
        case nil: return nil
        case .whole: return input
        case .pages(let sample):
            let output = folder.appendingPathComponent("sample.pdf")
            return sample.write(to: output) ? output : nil
        }
    }

    /// The same for a protected file. It is locked before it is written.
    ///
    /// - Parameter password: nil for a file that opens for anyone.
    private static func lockedSample(of input: URL, size: Int, password: FilePassword?, in folder: URL) -> LockedPDF? {
        let copy = folder.appendingPathComponent(LockedPDF.copyName)
        guard let document = try? LockedPDF(opening: input, password: password?.text).document else { return nil }
        switch sample(of: document, size: size, isRebuilt: false) {
        case nil: return nil
        case .whole:
            guard (try? FileManager.default.copyItem(at: input.canonical, to: copy)) != nil else { return nil }
            FileManager.default.unlockCopy(at: copy)
        case .pages(let sample):
            var lock: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: UUID().uuidString]
            lock[.userPasswordOption] = password?.text
            guard let data = sample.dataRepresentation(options: lock), let written = PDFDocument(data: data),
                  written.isEncrypted, written.isLocked == (password != nil),
                  (try? data.write(to: copy)) != nil else { return nil }
        }
        return try? LockedPDF(opening: copy, password: password?.text)
    }

    private enum Sample {
        case whole
        case pages(PDFDocument)
    }

    private static func sample(of document: PDFDocument, size: Int, isRebuilt: Bool) -> Sample? {
        // Rebuilding a page takes seconds, and the pages of a scan are much alike.
        let count = isRebuilt ? 1 : 2
        guard document.pageCount > count else { return .whole }
        // A small file is cheap to run whole, and a sample's fixed overhead would skew it.
        if size < smallFileBytes, !isRebuilt { return .whole }

        let pages = (0..<document.pageCount).compactMap { document.page(at: $0) }
        guard pages.count == document.pageCount, !document.holdsUncountedPages else { return nil }
        // Attached files belong to no page, so a sample's ratio says nothing about them.
        if hasAttachments(document, pages: pages) { return size < smallFileBytes ? .whole : nil }

        let sample = PDFDocument()
        for index in sampleIndices(weights: pages.map(weight(of:)), count: count) {
            guard let copy = pages[index].copy() as? PDFPage else { return nil }
            sample.insert(copy, at: sample.pageCount)
        }
        // The engine never rebuilds a bookmarked document, so a bookmark keeps the sample on the
        // Ghostscript path when the whole file would stay on it.
        if !isRebuilt, let first = sample.page(at: 0) {
            let root = PDFOutline()
            let child = PDFOutline()
            child.label = "1"
            child.destination = PDFDestination(page: first, at: .zero)
            root.insertChild(child, at: 0)
            sample.outlineRoot = root
        }
        return .pages(sample)
    }

    /// The pages at the middle of each of `count` equal shares of the document's weight, so that
    /// pages with pictures are sampled wherever they sit.
    private static func sampleIndices(weights: [Int], count: Int) -> [Int] {
        let total = Double(weights.reduce(0, +))
        var chosen: Set<Int> = []
        for share in 0..<count {
            let target = (Double(share) + 0.5) / Double(count) * total
            var sum = 0.0
            if let index = weights.firstIndex(where: { sum += Double($0); return sum >= target }) {
                chosen.insert(index)
            }
        }
        return chosen.sorted()
    }

    /// Whether the engine could rebuild the whole document, which a sample of it cannot tell.
    private static func mayRebuild(_ document: PDFDocument, type: PDFContentType, mrcEligible: Bool) -> Bool {
        switch type {
        case .scanColour: return mrcEligible && (try? CompressEngine.canRebuildMRC(document)) == true
        case .scanBilevel: return (try? CompressEngine.canRebuildBilevel(document)) == true
        case .bornDigital, .mixedColour: return false
        }
    }

    /// Whether files are attached, to the document itself or as a note on a page.
    private static func hasAttachments(_ document: PDFDocument, pages: [PDFPage]) -> Bool {
        if document.attachedFileCount > 0 { return true }
        return pages.contains { page in
            var notes: CGPDFArrayRef?
            guard let dictionary = page.pageRef?.dictionary,
                  CGPDFDictionaryGetArray(dictionary, "Annots", &notes), let notes else { return false }
            return (0..<CGPDFArrayGetCount(notes)).contains { index in
                var note: CGPDFDictionaryRef?
                var subtype: UnsafePointer<Int8>?
                guard CGPDFArrayGetDictionary(notes, index, &note), let note,
                      CGPDFDictionaryGetName(note, "Subtype", &subtype), let subtype else { return false }
                return strcmp(subtype, "FileAttachment") == 0
            }
        }
    }

    /// A rough size for a page: a base for its text, plus its pictures' stored bytes. Nothing is
    /// decoded.
    private static func weight(of page: PDFPage) -> Int {
        let base = 2000
        var node = page.pageRef?.dictionary
        // Resources may be inherited from the page tree; the depth limit guards a cyclic one.
        for _ in 0..<8 {
            guard let dictionary = node else { break }
            var resources: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources {
                return base + imageBytes(in: resources, formDepth: 2)
            }
            var parent: CGPDFDictionaryRef?
            node = CGPDFDictionaryGetDictionary(dictionary, "Parent", &parent) ? parent : nil
        }
        return base
    }

    private static func imageBytes(in resources: CGPDFDictionaryRef, formDepth: Int) -> Int {
        var xobjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects else { return 0 }
        var bytes = 0
        CGPDFDictionaryApplyBlock(xobjects, { _, value, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(value, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
            var subtype: UnsafePointer<Int8>?
            guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype else { return true }
            if strcmp(subtype, "Image") == 0 {
                var length = 0
                if CGPDFDictionaryGetInteger(dictionary, "Length", &length) {
                    bytes += min(max(0, length), 1 << 32)
                }
            } else if formDepth > 0, strcmp(subtype, "Form") == 0 {
                var inner: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(dictionary, "Resources", &inner), let inner {
                    bytes += imageBytes(in: inner, formDepth: formDepth - 1)
                }
            }
            return true
        }, nil)
        return bytes
    }

    // MARK: limits

    /// Most samples that may run at once, process-wide: one estimate is scheduled per dropped
    /// file, and a big drop must not make the Mac busy.
    static let maxConcurrentEstimates = 2

    /// Most files classified at once. Apart from the samples, so that what a file is never waits
    /// for another file's sizes.
    static let maxConcurrentInspections = 4

    /// Static so the bounds hold across estimator instances.
    static let sharedSamples = Slots(count: maxConcurrentEstimates)
    static let sharedInspections = Slots(count: maxConcurrentInspections)

    /// Keeps blocking PDF work off the cooperative pool, at the sample's low priority.
    private static func offPool<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    private static func fileSize(_ url: URL) -> Int {
        // A link reports its own size, not that of the file it points to.
        (try? url.canonical.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}

/// First-come, first-served slots.
final class Slots: @unchecked Sendable {
    private let count: Int
    private let lock = NSLock()
    private var held: Set<UUID> = []
    private var waiting: [CheckedContinuation<UUID, Never>] = []

    init(count: Int) {
        self.count = count
    }

    /// Runs `work` in a slot once one is free; nil, without running it, if the task is cancelled by
    /// then. The slot is given back when the work ends, or `grace` after it was cancelled if it is
    /// still not over, so that work that never ends cannot keep a slot for ever.
    func hold<T>(grace: TimeInterval, timer: CompressEstimator.Timer,
                 _ work: () async -> T) async -> T? {
        let slot = await take()
        defer { giveBack(slot) }
        guard !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            await work()
        } onCancel: {
            _ = timer(grace) { self.giveBack(slot) }
        }
    }

    private func take() async -> UUID {
        await withCheckedContinuation { continuation in
            lock.withLock {
                waiting.append(continuation)
                fill()
            }
        }
    }

    /// Does nothing for a slot already given back.
    private func giveBack(_ slot: UUID) {
        lock.withLock {
            held.remove(slot)
            fill()
        }
    }

    private func fill() {
        while held.count < count, !waiting.isEmpty {
            let slot = UUID()
            held.insert(slot)
            waiting.removeFirst().resume(returning: slot)
        }
    }
}
