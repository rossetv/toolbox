// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import CoreGraphics
import XCTest
@testable import Toolbox

/// What the change screen says a quality will give, held against what the real engine then does.
@MainActor
final class ForecastAccuracyTests: XCTestCase {

    func testHighQualityForNoisyScansWithASmallestVersionPromisesOnlyWhatARunGives() async throws {
        let root = try Fixtures.uniqueURL("cache").deletingLastPathComponent()
        let model = QueueViewModel(
            engine: CompressEngine(runner: try GhostscriptRunner()),
            estimator: CompressEstimator(samples: Slots(count: 2), inspections: Slots(count: 4)),
            store: RunnerUpStore(rootOverride: root.appendingPathComponent("cache", isDirectory: true)),
            history: HistoryStore(directory: root),
            defaults: try XCTUnwrap(UserDefaults(suiteName: "forecast-\(UUID().uuidString)")))
        model.outputFolder = root
        model.preset = .smallestSize
        model.add([try scan([0.6]), try scan([0.75, 0.75, 0.75, 0.75])])
        func finish() async throws { try await waitUntil(timeout: 60) { !model.isRunning } }
        model.compress()
        try await finish()
        model.priceFinishedRows()
        try await waitUntil(timeout: 60) { model.jobs.allSatisfy { !model.isPricing($0.id) } }
        let promised = model.jobs.map { model.forecast(for: $0, at: .maximumQuality) }

        await model.changeQuality(to: .maximumQuality, ids: Set(model.jobs.map(\.id)))
        try await finish()

        for (job, forecast) in zip(model.jobs, promised) {
            let now = try XCTUnwrap(model.versions(for: job)?.shipped).bytes
            switch try XCTUnwrap(forecast) {
            case .bytes(let bytes):
                XCTAssertEqual(Double(bytes), Double(now), accuracy: Double(now) * 0.15)
            case .unclear:
                break
            case .notSmaller:
                XCTAssertEqual(model.versions(for: job)?.shipped?.preset, .smallestSize, "it stayed")
            }
        }
    }

    private func scan(_ qualities: [Double]) throws -> URL {
        let noise = 60.0, side = 1200
        let url = try Fixtures.uniqueURL("noisy-scan.pdf")
        var media = Fixtures.letter
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
        for (page, jpegQuality) in qualities.enumerated() {
            var rng = Fixtures.RNG(seed: UInt64(page) + 7)
            var pixels = [UInt8](repeating: 255, count: side * side * 4)
            for y in 0..<side {
                for x in 0..<side {
                    let grain = rng.next() * noise
                    let i = (y * side + x) * 4
                    pixels[i] = UInt8(min(255, Double(x * 190 / side) * (noise > 100 ? 0 : 1) + grain))
                    pixels[i + 1] = UInt8(min(255, Double(y * 190 / side) * (noise > 100 ? 0 : 1) + rng.next() * noise))
                    pixels[i + 2] = UInt8(min(255, 5 + rng.next() * noise))
                }
            }
            let bitmap = try XCTUnwrap(pixels.withUnsafeMutableBytes {
                CGContext(data: $0.baseAddress, width: side, height: side, bitsPerComponent: 8,
                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
            })
            let jpeg = try XCTUnwrap(MRCPageEncoder.encodeJPEG(bitmap, quality: jpegQuality))
            let provider = try XCTUnwrap(CGDataProvider(data: jpeg.data as CFData))
            let image = try XCTUnwrap(CGImage(jpegDataProviderSource: provider, decode: nil,
                                              shouldInterpolate: false, intent: .defaultIntent))
            context.beginPDFPage(nil)
            context.draw(image, in: media)
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }
}
