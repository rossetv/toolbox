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
/// The prediction is measured, not assumed: the real engine compresses two sample pages (or the
/// whole of a small file) and the source size is scaled by what that achieved. Time-boxed: on
/// overrun, cancellation or any failure there is no estimate at all rather than a guess.
struct CompressEstimator {
    private let analyser: PDFAnalysing
    private let timeBudget: TimeInterval
    private let engine: (any Compressing)?

    /// - Parameter engine: what compresses the sample; nil means the real engine.
    init(analyser: PDFAnalysing = PDFService(), timeBudget: TimeInterval = 10,
         engine: (any Compressing)? = nil) {
        self.analyser = analyser
        self.timeBudget = timeBudget
        self.engine = engine ?? (try? GhostscriptRunner()).map { CompressEngine(runner: $0) }
    }

    /// A single analysis pass's result: the per-preset predictions, and the document's
    /// classification. The classification is nil when it failed or did not arrive within the time
    /// box, so a caller that reasons about the engine path must not assume one. There can be a
    /// classification and no estimates.
    struct Analysis {
        let contentType: PDFContentType?
        let estimates: [CompressPreset: SizeEstimate]
    }

    /// Predictions for EVERY preset, from a single analysis pass, so that switching preset is a
    /// dictionary lookup rather than a fresh analysis.
    ///
    /// Cancelling the calling task stops the sample, Ghostscript included.
    ///
    /// - Parameter mrcEligible: the row's `rebuildScan` override, defaulted to `true` where the
    ///   user has expressed no preference. Deliberately has NO default: the opt-out is only honest
    ///   if every call site states it.
    func analyse(_ input: URL, mrcEligible: Bool) async -> Analysis {
        // A stream rather than the task's value: awaiting the value would raise the sample's
        // priority to the caller's.
        let results = AsyncStream<Analysis> { continuation in
            let work = Task.detached(priority: .utility) {
                await Self.slots.acquire()
                if !Task.isCancelled {
                    await timeBoxed { await measure(input, mrcEligible: mrcEligible) { continuation.yield($0) } }
                }
                await Self.slots.release()
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
        var latest = Analysis(contentType: nil, estimates: [:])
        for await result in results { latest = result }
        return latest
    }

    /// Cancels `work` once the time box, counted from now, runs out.
    private func timeBoxed(_ work: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeBudget * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Reports the classification as soon as it is known, then again with the estimates. Nothing
    /// is reported once the task is cancelled.
    private func measure(_ input: URL, mrcEligible: Bool,
                         report: (Analysis) -> Void) async {
        let inputSize = Self.fileSize(input)
        let analyser = self.analyser
        let inspected = await Self.offPool {
            () -> (pages: Int, type: PDFContentType)? in
            guard inputSize > 0, let pages = try? analyser.pageCount(input),
                  let type = try? analyser.classify(input) else { return nil }
            return (pages, type)
        }
        guard let (pageCount, contentType) = inspected, !Task.isCancelled else { return }
        report(Analysis(contentType: contentType, estimates: [:]))
        guard let engine else { return }

        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("Toolbox/\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            var sample = input
            // A small file is cheap to run whole, and a sample's fixed overhead would skew it.
            if pageCount > Self.samplePageCount, inputSize >= Self.smallFileBytes {
                sample = work.appendingPathComponent("sample.pdf")
                let target = sample
                guard await Self.offPool({ Self.writeSample(of: input, type: contentType, to: target) })
                else { return }
            }
            var estimates: [CompressPreset: SizeEstimate] = [:]
            for preset in CompressPreset.allCases {
                try Task.checkCancellation()
                // Nobody is waiting on an estimate, so it must not crowd out what they are doing.
                let outcome = try await EngineWork.$qos.withValue(.utility) {
                    try await engine.compress(
                        sample, preset: preset, to: work.appendingPathComponent("\(preset.rawValue).pdf"),
                        alternateOutput: nil, rebuildScan: mrcEligible ? nil : false,
                        mrcReport: nil) { _ in }
                }
                let ratio = Double(outcome.finalBytes) / Double(outcome.originalBytes)
                let predicted = max(1, min(inputSize, Int((Double(inputSize) * ratio).rounded())))
                estimates[preset] = SizeEstimate(predictedBytes: predicted, isFallback: false)
            }
            try Task.checkCancellation()
            report(Analysis(contentType: contentType, estimates: estimates))
        } catch {
            return
        }
    }

    // MARK: sampling

    private static let samplePageCount = 2
    private static let smallFileBytes = 500_000

    /// Writes the sample pages of `input` to `output`; false when it cannot.
    private static func writeSample(of input: URL, type: PDFContentType, to output: URL) -> Bool {
        guard let document = PDFDocument(url: input), !document.isLocked else { return false }
        let pages = (0..<document.pageCount).compactMap { document.page(at: $0) }
        guard pages.count == document.pageCount, !pages.isEmpty else { return false }

        let sample = PDFDocument()
        for index in sampleIndices(weights: pages.map(weight(of:))) {
            guard let copy = pages[index].copy() as? PDFPage else { return false }
            sample.insert(copy, at: sample.pageCount)
        }
        // The engine never rebuilds a bookmarked document, so a bookmark keeps the sample on the
        // Ghostscript path when the whole file would stay on it.
        if !mayRebuild(document, pages: pages, type: type), let first = sample.page(at: 0) {
            let root = PDFOutline()
            let child = PDFOutline()
            child.label = "1"
            child.destination = PDFDestination(page: first, at: .zero)
            root.insertChild(child, at: 0)
            sample.outlineRoot = root
        }
        return sample.write(to: output)
    }

    /// The pages at the middle of each equal share of the document's weight, so that pages with
    /// pictures are sampled wherever they sit.
    private static func sampleIndices(weights: [Int]) -> [Int] {
        let total = Double(weights.reduce(0, +))
        var chosen: Set<Int> = []
        for share in 0..<samplePageCount {
            let target = (Double(share) + 0.5) / Double(samplePageCount) * total
            var sum = 0.0
            if let index = weights.firstIndex(where: { sum += Double($0); return sum >= target }) {
                chosen.insert(index)
            }
        }
        return chosen.sorted()
    }

    /// Whether the engine could rebuild the whole document, which a sample of it cannot tell.
    private static func mayRebuild(_ document: PDFDocument, pages: [PDFPage],
                                   type: PDFContentType) -> Bool {
        guard document.outlineRoot == nil else { return false }
        switch type {
        case .scanColour:
            return pages.count <= CompressEngine.maxMRCPages
                && pages.allSatisfy { MRCClassifier.structure(of: $0) == .simpleSingleImage }
        case .scanBilevel:
            return pages.count <= CompressEngine.maxBilevelPages
                && pages.allSatisfy { $0.annotations.isEmpty }
        case .bornDigital, .mixedColour:
            return false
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

    /// Static so the bound holds across estimator instances.
    private static let slots = SampleSlots(free: maxConcurrentEstimates)

    /// Keeps blocking PDF work off the cooperative pool, at the sample's low priority.
    private static func offPool<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}

/// A first-come, first-served count of free sample slots. A cancelled waiter still takes its turn
/// and hands the slot straight back.
private actor SampleSlots {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(free: Int) {
        self.free = free
    }

    func acquire() async {
        if free > 0 {
            free -= 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            free += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
