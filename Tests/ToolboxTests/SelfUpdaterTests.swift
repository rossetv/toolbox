// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import Combine
import CryptoKit
import Network
import XCTest
@testable import Toolbox

/// Self-updater coverage (spec §6.10). Everything here is served from local fixtures —
/// a DMG built by `hdiutil create` in `setUp`, and a loopback HTTP server. **Never live
/// GitHub**: a test that reaches the real release channel is a test that fails when the
/// network does, and a download the CI machine pays for.
final class SelfUpdaterTests: XCTestCase {

    // MARK: - Release asset parsing

    private func payload(tag: String, url: String, assets: [String]? = []) -> Data {
        let assetsJSON = assets.map { list in
            "[" + list.map { #"{"browser_download_url": "\#($0)"}"# }.joined(separator: ",") + "]"
        }
        let assetsField = assetsJSON.map { #", "assets": \#($0)"# } ?? ""
        return Data(#"{"tag_name": "\#(tag)", "html_url": "\#(url)"\#(assetsField)}"#.utf8)
    }

    private let pageURL = "https://github.com/rossetv/toolbox/releases/tag/v0.2.0"
    private let dmgURL = "https://github.com/rossetv/toolbox/releases/download/v0.2.0/Toolbox.dmg"

    func testParsesTheDmgAssetURL() throws {
        let release = try XCTUnwrap(UpdateChecker.parseRelease(
            payload(tag: "v0.2.0", url: pageURL, assets: [dmgURL])))
        XCTAssertEqual(release.dmgURL?.absoluteString, dmgURL)
    }

    func testFirstDmgAssetWins() throws {
        let second = "https://github.com/rossetv/toolbox/releases/download/v0.2.0/Toolbox-alt.dmg"
        let release = try XCTUnwrap(UpdateChecker.parseRelease(payload(
            tag: "v0.2.0", url: pageURL,
            assets: ["https://github.com/rossetv/toolbox/releases/download/v0.2.0/notes.txt",
                     dmgURL, second])))
        XCTAssertEqual(release.dmgURL?.absoluteString, dmgURL, "install.sh takes the first .dmg asset")
    }

    func testReleaseWithoutADmgAssetStillParses() throws {
        // The banner must still show — the button simply degrades to the release page.
        let release = try XCTUnwrap(UpdateChecker.parseRelease(payload(
            tag: "v0.2.0", url: pageURL,
            assets: ["https://github.com/rossetv/toolbox/releases/download/v0.2.0/Toolbox.zip"])))
        XCTAssertEqual(release.version, "0.2.0")
        XCTAssertNil(release.dmgURL)
    }

    func testReleaseWithNoAssetsKeyStillParses() throws {
        let release = try XCTUnwrap(UpdateChecker.parseRelease(
            payload(tag: "v0.2.0", url: pageURL, assets: nil)))
        XCTAssertEqual(release.version, "0.2.0")
        XCTAssertNil(release.dmgURL)
    }

    func testDmgURLIsNilForANonGitHubHost() throws {
        // A compromised API response must not point the downloader at an arbitrary host;
        // dropping the asset degrades to the release page rather than failing the parse.
        let release = try XCTUnwrap(UpdateChecker.parseRelease(payload(
            tag: "v0.2.0", url: pageURL, assets: ["https://evil.example/Toolbox.dmg"])))
        XCTAssertEqual(release.version, "0.2.0")
        XCTAssertNil(release.dmgURL)
    }

    func testDmgURLIsNilForALookalikeHost() throws {
        let release = try XCTUnwrap(UpdateChecker.parseRelease(payload(
            tag: "v0.2.0", url: pageURL, assets: ["https://github.com.evil.example/Toolbox.dmg"])))
        XCTAssertNil(release.dmgURL, "the host is pinned to github.com exactly, not by suffix")
    }

    func testDmgURLIsNilForANonHTTPSAsset() throws {
        let release = try XCTUnwrap(UpdateChecker.parseRelease(payload(
            tag: "v0.2.0", url: pageURL,
            assets: ["http://github.com/rossetv/toolbox/releases/download/v0.2.0/Toolbox.dmg"])))
        XCTAssertNil(release.dmgURL)
    }

    // MARK: - DEBUG fixture carve-out for the dmg host pin (spec §11)

    /// `pinnedDMGURL` is exercised directly with an explicit `feedOverrideActive` boolean —
    /// never by mutating `TOOLBOX_UPDATE_FEED` on the process, which would be shared,
    /// order-dependent state across a suite that runs `-parallel-testing-enabled`.
    func testLoopbackDmgURLIsRejectedWithoutTheFeedOverride() {
        let candidate = URL(string: "http://127.0.0.1:9999/Toolbox.dmg")!
        XCTAssertNil(UpdateChecker.pinnedDMGURL(candidate, feedOverrideActive: false),
                     "the production pin must reject loopback even in a DEBUG build when the override isn't active")
    }

    func testLoopbackDmgURLIsAcceptedOnlyUnderTheFeedOverride() {
        let http = URL(string: "http://127.0.0.1:9999/Toolbox.dmg")!
        let https = URL(string: "https://127.0.0.1:9999/Toolbox.dmg")!
        XCTAssertEqual(UpdateChecker.pinnedDMGURL(http, feedOverrideActive: true), http,
                       "the fixture carve-out must accept plain http — the loopback server has no TLS")
        XCTAssertEqual(UpdateChecker.pinnedDMGURL(https, feedOverrideActive: true), https)
    }

    func testNonLoopbackHostIsStillRejectedEvenUnderTheFeedOverride() {
        let candidate = URL(string: "https://evil.example/Toolbox.dmg")!
        XCTAssertNil(UpdateChecker.pinnedDMGURL(candidate, feedOverrideActive: true),
                     "the override widens the pin to loopback only — it must not become a general bypass")
    }

    func testGitHubDmgURLIsAcceptedRegardlessOfTheFeedOverride() {
        let candidate = URL(string: "https://github.com/rossetv/toolbox/releases/download/v0.2.0/Toolbox.dmg")!
        XCTAssertEqual(UpdateChecker.pinnedDMGURL(candidate, feedOverrideActive: true), candidate)
        XCTAssertEqual(UpdateChecker.pinnedDMGURL(candidate, feedOverrideActive: false), candidate)
    }

    /// The one test that DOES touch the real environment variable, to prove the production
    /// seam (not just the pure `pinnedDMGURL` helper) actually reads it. Scoped tightly:
    /// `setenv`/`unsetenv` bracket a single synchronous-per-test-method XCTest run (workers
    /// under `-parallel-testing-enabled` are separate processes; within one worker, test
    /// methods run one at a time), and the value is always removed before the test returns.
    @MainActor
    func testUpdateCheckerDefaultFetchUsesTheFeedOverrideWhenSet() async throws {
        let server = try startServer()
        server.route("/feed.json", .init(status: 200, body: payload(
            tag: "v9.9.9", url: pageURL, assets: [dmgURL])))
        setenv("TOOLBOX_UPDATE_FEED", server.url("/feed.json").absoluteString, 1)
        defer { unsetenv("TOOLBOX_UPDATE_FEED") }

        let checker = UpdateChecker()
        await checker.check(currentVersion: "0.1.0")

        XCTAssertEqual(server.servedPaths, ["/feed.json"], "the default fetch must hit the override, not api.github.com")
        XCTAssertEqual(checker.available?.version, "9.9.9")
    }

    // MARK: - Fixture DMGs (built once — `hdiutil create` is not cheap)

    private static let newVersion = "9.9.9"
    private static let installedVersion = "0.1.0"
    private static var fixtureRoot: URL!
    private static var goodDMG: URL!
    private static var wrongVersionDMG: URL!
    private static var noAppDMG: URL!
    private static var corruptDMG: URL!
    private static var goodDMGBytes: Data!
    private static var goodDMGChecksumFile: Data!

    override class func setUp() {
        super.setUp()
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("SelfUpdaterTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            fixtureRoot = root
            goodDMG = try makeDMG(named: "good", in: root) { payload in
                try writeApp(at: payload.appendingPathComponent("Toolbox.app"), version: newVersion,
                             minimumSystem: "14.0")
            }
            wrongVersionDMG = try makeDMG(named: "wrong-version", in: root) { payload in
                try writeApp(at: payload.appendingPathComponent("Toolbox.app"), version: "1.2.3")
            }
            noAppDMG = try makeDMG(named: "no-app", in: root) { payload in
                try Data("no app here".utf8).write(to: payload.appendingPathComponent("README.txt"))
            }
            corruptDMG = root.appendingPathComponent("corrupt.dmg")
            try Data(repeating: 0x41, count: 8192).write(to: corruptDMG)
            goodDMGBytes = try Data(contentsOf: goodDMG)
            // The published checksum file, produced exactly as the release workflow produces it.
            goodDMGChecksumFile = try shasumOutput(for: goodDMG)
        } catch {
            fatalError("could not build the fixture DMGs: \(error)")
        }
    }

    override class func tearDown() {
        if let fixtureRoot { try? FileManager.default.removeItem(at: fixtureRoot) }
        super.tearDown()
    }

    private static func writeApp(at bundle: URL, version: String, minimumSystem: String? = nil) throws {
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"),
                                                withIntermediateDirectories: true)
        var info: [String: Any] = ["CFBundleShortVersionString": version,
                                   "CFBundleIdentifier": "com.toolbox.app.fixture",
                                   "CFBundleExecutable": "Toolbox"]
        info["LSMinimumSystemVersion"] = minimumSystem
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        // A real executable, so the ad-hoc signature is embedded in it as the app's own is.
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true"))
            .write(to: contents.appendingPathComponent("MacOS/Toolbox"))
        try sign(bundle)
    }

    private static func sign(_ bundle: URL) throws {
        struct CodesignFailed: Error {}
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", bundle.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CodesignFailed() }
    }

    /// Every file in the bundle, by relative path.
    private func files(in bundle: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: bundle.path) {
            let file = bundle.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { found[path] = try Data(contentsOf: file) }
        }
        return found
    }

    private static func makeDMG(named name: String, in root: URL,
                                payload: (URL) throws -> Void) throws -> URL {
        struct HdiutilFailed: Error { let name: String }
        let source = root.appendingPathComponent("payload-\(name)")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try payload(source)
        let dmg = root.appendingPathComponent("\(name).dmg")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["create", "-volname", "Toolbox", "-srcfolder", source.path,
                             "-ov", "-format", "UDZO", "-quiet", dmg.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw HdiutilFailed(name: name) }
        return dmg
    }

    /// Hex digest for fixture checksum routes built in-process — beside `shasumOutput(for:)`,
    /// which does the same for on-disk fixtures via the real `shasum` tool.
    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func shasumOutput(for file: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return data
    }

    // MARK: - Scene helpers

    /// An install to update: `<temp>/<folder>/Toolbox.app` at `installedVersion`.
    private func makeInstalledApp(in folder: String = "Applications",
                                  version: String = SelfUpdaterTests.installedVersion) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SelfUpdaterScene-\(UUID().uuidString)")
        let parent = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let bundle = parent.appendingPathComponent("Toolbox.app")
        try Self.writeApp(at: bundle, version: version)
        addTeardownBlock {
            // Restore write permission first: a chmod 0500 parent defeats removal.
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? FileManager.default.removeItem(at: root)
        }
        return bundle
    }

    private func contents(of directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func release(dmgURL: URL?, version: String = SelfUpdaterTests.newVersion)
        -> UpdateChecker.Release {
        UpdateChecker.Release(
            version: version,
            pageURL: URL(string: "https://github.com/rossetv/toolbox/releases/tag/v\(version)")!,
            dmgURL: dmgURL)
    }

    private func startServer() throws -> FixtureHTTPServer {
        let server = try FixtureHTTPServer()
        addTeardownBlock { server.stop() }
        return server
    }

    /// A server serving the good DMG and its published checksum at the usual paths.
    private func startDMGServer() throws -> FixtureHTTPServer {
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: Self.goodDMGBytes))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: Self.goodDMGChecksumFile))
        return server
    }

    private func fixtureSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // Prepended, never replacing: http fixtures still go through the system stack, so the
        // redirect under test is a real 302 off a real socket.
        configuration.protocolClasses = [FixtureHTTPSProtocol.self] + (configuration.protocolClasses ?? [])
        return configuration
    }

    @MainActor
    private func makeUpdater(bundle: URL, isBusy: @escaping () -> Bool = { false },
                             allowedApplicationsRoots: [URL]? = nil,
                             relaunches: RelaunchLog,
                             rename: @escaping @Sendable (URL, URL) throws -> Void = {
                                 try SelfUpdater.moveItem($0, $1)
                             },
                             systemVersion: String = "15.0.0",
                             hdiutil: @escaping @Sendable ([String]) -> Data? = { LaunchSweep.hdiutil($0) })
        throws -> SelfUpdater {
        // The fixtures install into a scratch temp dir, never the real /Applications or
        // ~/Applications — so tests exercising the accepted-destination path must declare the
        // bundle's own parent as an allowed root explicitly, exactly as production would for a
        // real Applications install. Tests exercising the rejected path (e.g. Downloads) pass
        // their own (empty) override so the fixture parent is never accidentally allow-listed.
        let updater = SelfUpdater(isBusy: isBusy,
                    sessionConfiguration: fixtureSessionConfiguration(),
                    bundleURL: bundle,
                    allowedApplicationsRoots: allowedApplicationsRoots ?? [bundle.deletingLastPathComponent()],
                    relaunch: { url, _ in relaunches.record(url) },
                    rename: rename,
                    systemVersion: systemVersion,
                    defaults: try makeStore(),
                    hdiutil: hdiutil,
                    // Another test run's app must not decide what an update's start sweeps.
                    isOnlyCopy: { true })
        // Throws away a download left waiting for a restart.
        addTeardownBlock { @MainActor in updater.cancel() }
        return updater
    }

    // MARK: - The flow, end to end against local fixtures

    @MainActor
    func testSuccessPathInstallsTheNewVersionAndRelaunches() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches)

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        XCTAssertEqual(updater.phase, .readyToRestart)
        XCTAssertEqual(updater.version, Self.newVersion)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion,
                       "nothing is swapped until the second, explicit action")
        XCTAssertTrue(relaunches.recorded.isEmpty)

        await updater.restartToUpdate()

        XCTAssertEqual(updater.phase, .relaunching)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.newVersion)
        XCTAssertEqual(relaunches.recorded, [bundle], "the relaunch helper gets the installed bundle")
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"],
                       "no staged copy and no aside survive a successful swap")
    }

    @MainActor
    func testPhaseReportsEveryStageTheBannerShows() async throws {
        // Downloading… / Verifying… / Installing… are the banner's stages (spec §6.10): the
        // flow must actually pass through them, in order. The downloading prefix is asserted
        // by shape rather than pinned exactly — how many fractions land between 0 and 1
        // depends on the fixture DMG's size, but the envelope (starts at 0, never decreases,
        // ends at 1) and the tail's order are invariant.
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        var seen: [SelfUpdater.Phase] = []
        let observation = updater.$phase.sink { seen.append($0) }
        defer { observation.cancel() }

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        await updater.restartToUpdate()

        XCTAssertEqual(seen.first, .idle)
        let fractions: [Double] = seen.dropFirst().compactMap {
            if case .downloading(let fraction) = $0 { return fraction } else { return nil }
        }
        XCTAssertEqual(seen.dropFirst().prefix(fractions.count),
                       fractions.map { SelfUpdater.Phase.downloading($0) }[...],
                       "every downloading phase precedes the first non-downloading one")
        XCTAssertEqual(fractions.first, 0)
        XCTAssertEqual(fractions.last, 1, "the bar must land on 100% before verification")
        XCTAssertEqual(fractions, fractions.sorted(), "progress never goes backwards")
        XCTAssertEqual(seen.dropFirst(1 + fractions.count), [.verifying, .readyToRestart, .installing, .relaunching])
    }

    /// The regression the stuck-looking banner shipped with: the download loop consumed the
    /// body but only ever published `.downloading(0)`, so a real 16 MB download sat on a
    /// static "Downloading…" for its whole (then main-actor-throttled) life. A body large
    /// enough to span several progress steps must surface intermediate fractions.
    @MainActor
    func testDownloadPublishesIncreasingProgressFractions() async throws {
        let bundle = try makeInstalledApp()
        // 2 MiB spans 32 of the downloader's 64 KiB flush boundaries at 3.125% steps, all
        // above the 1% publish throttle. Content is irrelevant (nothing compresses on the
        // loopback fixture path) and not a mountable DMG — the flow is allowed to fail at
        // the mount step; the phases under test all precede it.
        let body = Data(repeating: 0x41, count: 2 * 1024 * 1024)
        let digest = Self.sha256Hex(of: body) + "  Toolbox.dmg\n"
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: body))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: Data(digest.utf8)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        var seen: [SelfUpdater.Phase] = []
        let observation = updater.$phase.sink { seen.append($0) }
        defer { observation.cancel() }

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        let intermediate = seen.compactMap { phase -> Double? in
            guard case .downloading(let fraction) = phase, fraction > 0, fraction < 1 else { return nil }
            return fraction
        }
        XCTAssertGreaterThanOrEqual(Set(intermediate).count, 3,
                                    "a 2 MB body must publish real intermediate progress, got \(seen)")
        XCTAssertEqual(intermediate, intermediate.sorted(), "progress never goes backwards")
        XCTAssertTrue(seen.contains(.verifying), "the download itself must still complete")
    }

    /// `download`'s contract: no Content-Length, no progress — a fraction computed against a
    /// guess would be fabricated progress (v1 §8). The download itself must still complete
    /// (the body's end is the connection close), so the only fraction ever published is the
    /// `.downloading(0)` the flow enters with.
    @MainActor
    func testDownloadWithoutContentLengthPublishesNoFractions() async throws {
        let bundle = try makeInstalledApp()
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: Self.goodDMGBytes, omitsContentLength: true))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: Self.goodDMGChecksumFile))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        var seen: [SelfUpdater.Phase] = []
        let observation = updater.$phase.sink { seen.append($0) }
        defer { observation.cancel() }

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        let fractions = seen.compactMap { phase -> Double? in
            if case .downloading(let fraction) = phase { return fraction } else { return nil }
        }
        XCTAssertEqual(fractions, [0], "no honest fraction exists without a length — none may be published")
        XCTAssertTrue(seen.contains(.verifying), "the download itself must still complete")
    }

    /// A force-quit mid-download leaks the run's work directory (its `defer` never runs) —
    /// the next update sweeps abandoned siblings rather than letting partial DMGs pile up.
    /// The sweep only takes entries older than an hour (a fresh one could be a live sibling
    /// instance's in-flight download), so the abandoned fixture is backdated and the fresh
    /// one asserted untouched.
    @MainActor
    func testUpdateSweepsAbandonedWorkDirectoriesFromEarlierRuns() async throws {
        func makeWorkDirectory(named name: String) throws -> URL {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: 1024).write(to: directory.appendingPathComponent("Toolbox.dmg"))
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            return directory
        }
        let abandoned = try makeWorkDirectory(named: "Toolbox-update-STALE-\(UUID().uuidString)")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: abandoned.path)
        let fresh = try makeWorkDirectory(named: "Toolbox-update-FRESH-\(UUID().uuidString)")
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path),
                       "the abandoned work directory from a force-quit run must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path),
                      "a fresh directory could be a live sibling's in-flight download — never swept")
    }

    @MainActor
    func testASecondUpdateWhileOneIsRunningIsIgnored() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches)
        let available = release(dmgURL: server.url("/Toolbox.dmg"))

        async let first: Void = updater.update(release: available)
        async let second: Void = updater.update(release: available)
        _ = await (first, second)
        async let third: Void = updater.restartToUpdate()
        async let fourth: Void = updater.restartToUpdate()
        _ = await (third, fourth)

        XCTAssertEqual(server.servedPaths.filter { $0 == "/Toolbox.dmg" }.count, 1,
                       "one download, not two — a double press must not race the swap")
        XCTAssertEqual(relaunches.recorded.count, 1)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.newVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    /// Pins the exact mapping `QueueViewModel.canStart`'s `isUpdating` term relies on (spec §6.10's
    /// other mutual-exclusion direction): only the phases with an actual swap in flight refuse a
    /// batch from starting — the resting phases (including `.blockedByRun`, which means no swap
    /// began at all) leave Start alone.
    func testIsActiveUpdateMatchesOnlyPhasesWithASwapInFlight() {
        let saved = URL(fileURLWithPath: "/Applications/x.app")
        let active: [SelfUpdater.Phase] = [.downloading(0), .verifying, .installing, .relaunching]
        let resting: [SelfUpdater.Phase] = [
            .idle, .blockedByRun, .readyToRestart,
            .degradedToReleasePage(reason: "x"),
            .failed(message: "x", canRetry: true),
            .restoreFailed(message: "x", savedCopy: saved),
        ]
        for phase in active {
            XCTAssertTrue(phase.isActiveUpdate, "\(phase) must block a new batch from starting")
        }
        for phase in resting {
            XCTAssertFalse(phase.isActiveUpdate, "\(phase) must leave Start alone")
        }
    }

    @MainActor
    func testUpdateRefusedWhileBusy() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, isBusy: { true }, relaunches: relaunches)

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        XCTAssertEqual(updater.phase, .blockedByRun)
        XCTAssertTrue(server.servedPaths.isEmpty, "nothing is downloaded while a batch runs")
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"],
                       "the filesystem is untouched")
        XCTAssertTrue(relaunches.recorded.isEmpty)
    }

    @MainActor
    func testTheRefusalLiftsWhenTheWorkEnds() async throws {
        let bundle = try makeInstalledApp()
        var busy = true
        let updater = try makeUpdater(bundle: bundle, isBusy: { busy }, relaunches: RelaunchLog())
        await updater.update(release: release(dmgURL: URL(string: "https://github.com/x.dmg")))
        XCTAssertEqual(updater.phase, .blockedByRun)

        busy = false
        updater.workFinished()

        XCTAssertEqual(updater.phase, .idle)
    }

    @MainActor
    func testANewerReleaseThrowsAwayTheDownloadWaitingToBeInstalled() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        let download = try XCTUnwrap(updater.preparedDownload)

        updater.releaseChanged()

        XCTAssertEqual(updater.phase, .idle)
        try await waitUntil(timeout: 10) { !FileManager.default.fileExists(atPath: download.path) }
    }

    /// Listing the disk images can take seconds, which the window must not wait for.
    @MainActor
    func testTheDiskImagesAreLookedForOffTheMainThread() async throws {
        for isRefused in [false, true] {
            let server = try startDMGServer()
            if isRefused {
                server.route("/Toolbox.dmg.sha256",
                             .init(status: 200, body: Data((String(repeating: "a", count: 64) + "\n").utf8)))
            }
            let looks = ThreadLog()
            let updater = try makeUpdater(bundle: makeInstalledApp(), relaunches: RelaunchLog(), hdiutil: {
                looks.note()
                return LaunchSweep.hdiutil($0)
            })
            await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
            // A refused download is removed after the update ends, a checked one on Cancel.
            if let download = updater.preparedDownload {
                updater.cancel()
                try await waitUntil(timeout: 10) { !FileManager.default.fileExists(atPath: download.path) }
            }
            try await waitUntil(timeout: 10) { !looks.wasOnMain.isEmpty }

            XCTAssertFalse(looks.wasOnMain.isEmpty, "refused: \(isRefused)")
            XCTAssertFalse(looks.wasOnMain.contains(true), "refused: \(isRefused)")
        }
    }

    /// Listing or detaching a disk image can take a long time.
    @MainActor
    func testAFailedDownloadCanBeTriedAgainWhileItsFolderIsStillBeingRemoved() async throws {
        let server = try startDMGServer()
        server.route("/Toolbox.dmg", .init(status: 500, body: Data()))
        let held = DispatchSemaphore(value: 0)
        let looked = ThreadLog()
        let updater = try makeUpdater(bundle: makeInstalledApp(), relaunches: RelaunchLog(), hdiutil: {
            _ = held.wait(timeout: .now() + 5)
            looked.note()
            return LaunchSweep.hdiutil($0)
        })
        let available = release(dmgURL: server.url("/Toolbox.dmg"))

        await updater.update(release: available)

        XCTAssertTrue(looked.wasOnMain.isEmpty, "the button waited for the tidy-up")
        await updater.update(release: available)
        XCTAssertEqual(server.servedPaths.filter { $0 == "/Toolbox.dmg" }.count, 2)
        for _ in 0..<20 { held.signal() }
    }

    @MainActor
    func testChecksumMismatchFailsWithoutSwapping() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        server.route("/Toolbox.dmg.sha256",
                     .init(status: 200, body: Data((String(repeating: "a", count: 64) + "  Toolbox.dmg\n").utf8)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    @MainActor
    func testOversizedChecksumResponseFailsWithoutMaterialisingIt() async throws {
        // A malicious or misbehaving redirect target could serve an unbounded body at this
        // URL (spec §6.10 — the redirect host is deliberately unconstrained); the fetch must
        // reject it by its declared/observed length rather than buffering the whole thing.
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: Data(repeating: 0x61, count: 10 * 1024 * 1024)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    @MainActor
    func testOversizedDMGResponseFailsWithoutMaterialisingIt() async throws {
        // Sibling of the checksum-fetch cap above: the DMG fetch's redirect host is equally
        // unconstrained (spec §6.10), so a declared length past the bound must be rejected
        // before the body is spooled to disk. `declaredContentLength` lets the fixture claim an
        // oversized body without actually sending 200MB+ of bytes.
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: Data(repeating: 0x61, count: 1024),
                                            declaredContentLength: 200_000_001))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    @MainActor
    func testMissingChecksumFileFails() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        server.route("/Toolbox.dmg.sha256", .init(status: 404))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testNonHTTPSRedirectCancelled() async throws {
        let bundle = try makeInstalledApp()
        let insecure = try startServer()      // the second local port the hop points at
        insecure.route("/Toolbox.dmg", .init(status: 200, body: Self.goodDMGBytes))
        let server = try startDMGServer()
        server.route("/Toolbox.dmg", .init(
            status: 302, headers: ["Location": insecure.url("/Toolbox.dmg").absoluteString]))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed(let message, _, _) = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertTrue(message.contains("isn't secure"), "the message names the reason: \(message)")
        XCTAssertTrue(insecure.servedPaths.isEmpty, "the insecure hop must never be fetched")
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testHTTPSRedirectFollowed() async throws {
        // GitHub redirects release downloads to release-assets.githubusercontent.com and has
        // changed that host before, so the hop's HOST is deliberately unconstrained (spec §6.10)
        // — this fixture host is not github.com on purpose.
        let bundle = try makeInstalledApp()
        FixtureHTTPSProtocol.reset()
        addTeardownBlock { FixtureHTTPSProtocol.reset() }
        let asset = FixtureHTTPSProtocol.serve(Self.goodDMGBytes, at: "/assets/Toolbox.dmg")
        let server = try startDMGServer()
        server.route("/Toolbox.dmg", .init(status: 302, headers: ["Location": asset.absoluteString]))
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches)

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        await updater.restartToUpdate()

        XCTAssertEqual(FixtureHTTPSProtocol.servedPaths, ["/assets/Toolbox.dmg"],
                       "the https hop was followed")
        XCTAssertEqual(updater.phase, .relaunching)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.newVersion)
        XCTAssertEqual(relaunches.recorded, [bundle])
    }

    @MainActor
    func testMountFailureFails() async throws {
        let bundle = try makeInstalledApp()
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: try Data(contentsOf: Self.corruptDMG)))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: try Self.shasumOutput(for: Self.corruptDMG)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testPayloadMissingAppFails() async throws {
        let bundle = try makeInstalledApp()
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: try Data(contentsOf: Self.noAppDMG)))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: try Self.shasumOutput(for: Self.noAppDMG)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed(let message, _, _) = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertTrue(message.contains("wasn't built properly"), message)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    @MainActor
    func testPayloadVersionMismatchFails() async throws {
        let bundle = try makeInstalledApp()
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: try Data(contentsOf: Self.wrongVersionDMG)))
        server.route("/Toolbox.dmg.sha256",
                     .init(status: 200, body: try Self.shasumOutput(for: Self.wrongVersionDMG)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        // The release says 9.9.9; the DMG carries 1.2.3.
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed(let message, _, _) = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertTrue(message.contains("wasn't built properly"), message)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testInstallOutsideApplicationsDegradesToTheReleasePage() async throws {
        let bundle = try makeInstalledApp(in: "Downloads")
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, allowedApplicationsRoots: [], relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .degradedToReleasePage(let reason) = updater.phase else {
            return XCTFail("expected a degrade, got \(updater.phase)")
        }
        XCTAssertTrue(reason.contains("move it to your Applications folder"), reason)
        XCTAssertTrue(server.servedPaths.isEmpty, "nothing is downloaded that could not be installed")
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testReleaseWithoutADmgDegradesWithoutTouchingTheNetwork() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: nil))

        guard case .failed(_, _, let offersDownload) = updater.phase else {
            return XCTFail("expected a failure, got \(updater.phase)")
        }
        XCTAssertFalse(offersDownload, "the release page has nothing to download either")
        XCTAssertTrue(server.servedPaths.isEmpty)
    }

    @MainActor
    func testAnAppThisAccountCannotReplaceIsRefusedBeforeDownloading() async throws {
        // The Applications folder itself, then a folder inside the app, as a `sudo` install leaves it.
        for locked in ["..", "Contents/MacOS"] {
            let bundle = try makeInstalledApp()
            let folder = bundle.appendingPathComponent(locked).standardizedFileURL
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            addTeardownBlock {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            }
            let server = try startDMGServer()
            let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

            await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

            guard case .degradedToReleasePage(let reason) = updater.phase else {
                return XCTFail("\(locked): expected a degrade, got \(updater.phase)")
            }
            XCTAssertTrue(reason.contains("account can't replace"), reason)
            XCTAssertTrue(server.servedPaths.isEmpty, locked)
        }
    }

    @MainActor
    func testAReleaseWithABrokenSignatureNeverReachesReady() async throws {
        let bundle = try makeInstalledApp()
        let tampered = try Self.makeDMG(named: "tampered-\(UUID().uuidString)", in: Self.fixtureRoot) { payload in
            let app = payload.appendingPathComponent("Toolbox.app")
            try Self.writeApp(at: app, version: Self.newVersion)
            try Data("changed".utf8).write(to: app.appendingPathComponent("Contents/added-after-signing"))
        }
        let server = try startServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: try Data(contentsOf: tampered)))
        server.route("/Toolbox.dmg.sha256", .init(status: 200, body: try Self.shasumOutput(for: tampered)))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed(_, _, let offersDownload) = updater.phase else { return XCTFail("got \(updater.phase)") }
        XCTAssertFalse(offersDownload)
        XCTAssertNil(updater.preparedDownload)
    }

    // MARK: - Relaunch helper

    /// The helper must WAIT for this process to disappear before opening the new bundle: an
    /// `open` fired while the old instance still lives just activates it and then quits it —
    /// the classic self-update no-op (spec §6.10).
    func testRelaunchHelperWaitsForTheProcessToExitBeforeActing() throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("relaunch-marker-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: marker) }

        // A stand-in for the app being replaced.
        let standIn = Process()
        standIn.executableURL = URL(fileURLWithPath: "/bin/sleep")
        standIn.arguments = ["30"]
        try standIn.run()

        // The production argv, with the final `open` swapped for a `touch` so the test never
        // launches an application. Everything under test — the wait loop, the `$1`/`$2` offsets,
        // the quoting — is the shipped script.
        var arguments = SelfUpdater.relaunchArguments(pid: standIn.processIdentifier, bundle: marker)
        arguments[1] = arguments[1].replacingOccurrences(of: "exec /usr/bin/open", with: "exec /usr/bin/touch")
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = arguments
        try helper.run()
        addTeardownBlock { if helper.isRunning { helper.terminate() } }

        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "the helper acted while the old process was still alive")

        standIn.terminate()
        standIn.waitUntilExit()   // reaped, so `kill -0` stops succeeding

        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "the helper never acted after the old process exited")
    }

    func testRelaunchArgumentsPassThePathAsAnArgumentNotAsShellText() {
        let awkward = URL(fileURLWithPath: "/Applications/Tool \"box\"; rm -rf x.app")
        let arguments = SelfUpdater.relaunchArguments(pid: 1234, bundle: awkward)
        XCTAssertEqual(arguments.last, awkward.path)
        XCTAssertFalse(arguments[1].contains(awkward.path),
                       "the path must never be interpolated into the script text")
    }

    func testRelaunchArgumentsUseAbsoluteToolPathsNotTheInheritedPath() {
        // Every OTHER tool in this file is an absolute literal (SystemTool's own header states
        // it as an invariant) — `sleep`/`open` must not be the bare-name exception that resolves
        // through whatever PATH the launching environment happens to hand the child process.
        let arguments = SelfUpdater.relaunchArguments(pid: 1234, bundle: URL(fileURLWithPath: "/Applications/Toolbox.app"))
        let script = arguments[1]
        XCTAssertTrue(script.contains("/bin/sleep"), script)
        XCTAssertTrue(script.contains("/usr/bin/open"), script)
        XCTAssertFalse(script.contains(" sleep "), "sleep must not be a bare, PATH-resolved name: \(script)")
    }

    // MARK: - Install destination

    func testInstallDestinationAcceptsAWritableApplicationsParent() throws {
        let bundle = try makeInstalledApp()
        let parent = bundle.deletingLastPathComponent()
        XCTAssertEqual(SelfUpdater.installDestination(for: bundle, allowedRoots: [parent]), parent)
    }

    func testInstallDestinationRejectsAnythingElse() throws {
        let bundle = try makeInstalledApp(in: "Downloads")
        XCTAssertNil(SelfUpdater.installDestination(for: bundle))
    }

    func testInstallDestinationRejectsAReadOnlyApplicationsFolder() throws {
        let bundle = try makeInstalledApp()
        let parent = bundle.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        XCTAssertNil(SelfUpdater.installDestination(for: bundle, allowedRoots: [parent]))
    }

    func testInstallDestinationRejectsAnywhereNamedApplicationsThatIsNotTheRealOne() throws {
        // Spec §6.10 pins the two literal destinations; any OTHER writable dir merely named
        // "Applications" (e.g. inside an unzipped download tree) must degrade, not swap.
        let bundle = try makeInstalledApp()
        XCTAssertNil(SelfUpdater.installDestination(for: bundle),
                     "a writable dir named Applications that isn't /Applications or ~/Applications must be rejected")
    }

    func testDefaultApplicationsRootsIncludesSlashApplicationsAndHomeApplications() {
        let roots = SelfUpdater.defaultApplicationsRoots().map { $0.standardizedFileURL.path }
        XCTAssertTrue(roots.contains("/Applications"))
        XCTAssertTrue(roots.contains(where: { $0.hasSuffix("/Applications") && $0 != "/Applications" }),
                      "expected the user-domain ~/Applications entry among \(roots)")
    }

    // MARK: - Quarantine strip

    func testQuarantineStripFailureAbortsPreSwap() throws {
        struct StripFailed: Error {}
        let bundle = try makeInstalledApp()

        XCTAssertThrowsError(try SelfUpdater.install(
            dmg: Self.goodDMG, expectedVersion: Self.newVersion, bundleURL: bundle,
            allowedApplicationsRoots: [bundle.deletingLastPathComponent()],
            clearQuarantine: { _ in throw StripFailed() })) { error in
            guard case SelfUpdater.InstallFailure.failed(let message, _, _) = error else {
                return XCTFail("expected an install failure, got \(error)")
            }
            XCTAssertTrue(message.contains("prepare"), message)
        }

        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion,
                       "the current install is untouched — the abort happens before any swap")
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"],
                       "the staged copy is cleaned up")
    }

    // MARK: - Tool time limit

    func testAToolPastItsTimeLimitIsEnded() {
        let started = Date()
        XCTAssertThrowsError(try SystemTool.run("/bin/sleep", ["30"], timeLimit: 0.2)) { error in
            XCTAssertTrue(error is SystemTool.TimedOut, "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAToolThatTakesTooLongFailsTheUpdateAndLeavesTheOldApp() throws {
        let bundle = try makeInstalledApp()

        XCTAssertThrowsError(try SelfUpdater.install(
            dmg: Self.goodDMG, expectedVersion: Self.newVersion, bundleURL: bundle,
            allowedApplicationsRoots: [bundle.deletingLastPathComponent()],
            clearQuarantine: { _ in throw SystemTool.TimedOut() })) { error in
            guard case SelfUpdater.InstallFailure.failed(let message, _, _) = error else {
                return XCTFail("expected an install failure, got \(error)")
            }
            XCTAssertTrue(message.contains("too long"), message)
        }

        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
    }

    // MARK: - Signature check

    func testAStagedCopyChangedAfterSigningIsNotInstalled() throws {
        let bundle = try makeInstalledApp()
        let before = try files(in: bundle)

        XCTAssertThrowsError(try SelfUpdater.install(
            dmg: Self.goodDMG, expectedVersion: Self.newVersion, bundleURL: bundle,
            allowedApplicationsRoots: [bundle.deletingLastPathComponent()],
            clearQuarantine: { staged in
                try Data("changed".utf8).write(to: staged.appendingPathComponent("Contents/Info.plist"))
            })) { error in
            guard case SelfUpdater.InstallFailure.failed = error else {
                return XCTFail("expected an install failure, got \(error)")
            }
        }

        XCTAssertEqual(try files(in: bundle), before, "the installed app is byte for byte the same")
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"],
                       "the staged copy is cleaned up")
    }

    // MARK: - Aside-swap failure legs (every leg ends with a working install)

    /// The install to replace and a staged replacement beside it, as `install` prepares them.
    private func makeSwapScene() throws -> (installed: URL, staged: URL) {
        let installed = try makeInstalledApp()
        let staged = installed.deletingLastPathComponent().appendingPathComponent(".staged.app")
        try Self.writeApp(at: staged, version: Self.newVersion)
        return (installed, staged)
    }

    func testAsideSwapReplacesTheInstall() throws {
        let (installed, staged) = try makeSwapScene()

        try SelfUpdater.asideSwap(installed: installed, staged: staged)

        XCTAssertEqual(SelfUpdater.bundleVersion(of: installed), Self.newVersion)
        XCTAssertEqual(try contents(of: installed.deletingLastPathComponent()), ["Toolbox.app"],
                       "the aside is deleted only after the second rename succeeds")
    }

    func testAsideSwapLeavesTheInstallWorkingWhenTheFirstRenameFails() throws {
        let (installed, staged) = try makeSwapScene()
        let rename = RenameStub(failingCalls: [1])

        XCTAssertThrowsError(try SelfUpdater.asideSwap(
            installed: installed, staged: staged, rename: rename.rename)) { error in
            guard case SelfUpdater.InstallFailure.failed = error else {
                return XCTFail("expected an install failure, got \(error)")
            }
        }

        XCTAssertEqual(SelfUpdater.bundleVersion(of: installed), Self.installedVersion)
        XCTAssertEqual(try contents(of: installed.deletingLastPathComponent()), ["Toolbox.app"])
    }

    func testAsideSwapRestoresTheOldVersionWhenTheSecondRenameFails() throws {
        let (installed, staged) = try makeSwapScene()
        let rename = RenameStub(failingCalls: [2])

        XCTAssertThrowsError(try SelfUpdater.asideSwap(
            installed: installed, staged: staged, rename: rename.rename)) { error in
            guard case SelfUpdater.InstallFailure.failed = error else {
                return XCTFail("expected an install failure, got \(error)")
            }
        }

        XCTAssertEqual(SelfUpdater.bundleVersion(of: installed), Self.installedVersion,
                       "the old version is back at the install path")
        XCTAssertEqual(try contents(of: installed.deletingLastPathComponent()), ["Toolbox.app"])
    }

    func testAsideSwapPreservesAndNamesTheOldVersionWhenTheRestoreFails() throws {
        // Out of the hidden name when it will move; still safe and named when it will not.
        for (failing, hidden): (Set<Int>, Bool) in [([2, 3], false), ([2, 3, 4], true)] {
            let (installed, staged) = try makeSwapScene()
            var named: URL?

            XCTAssertThrowsError(try SelfUpdater.asideSwap(
                installed: installed, staged: staged, rename: RenameStub(failingCalls: failing).rename)) { error in
                guard case SelfUpdater.InstallFailure.restoreFailed(let message, let savedCopy) = error else {
                    return XCTFail("expected a failed restore, got \(error)")
                }
                named = savedCopy
                XCTAssertTrue(message.contains(savedCopy.path), "the message names the copy: \(message)")
                XCTAssertTrue(message.contains("Quit Toolbox first"), message)
            }

            let saved = try XCTUnwrap(named)
            XCTAssertEqual(saved.lastPathComponent.hasPrefix("."), hidden, saved.path)
            XCTAssertEqual(SelfUpdater.bundleVersion(of: saved), Self.installedVersion,
                           "a working install survives, at the named path")
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path),
                           "the staged copy is swept on this leg too")
        }
    }

    @MainActor
    func testAFailedRestoreOffersNoSecondTry() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog(),
                                      rename: RenameStub(failingCalls: [2, 3]).rename)
        let available = release(dmgURL: server.url("/Toolbox.dmg"))
        await updater.update(release: available)
        await updater.restartToUpdate()
        let stranded = updater.phase
        guard case .restoreFailed = stranded else { return XCTFail("got \(stranded)") }

        await updater.update(release: available)
        updater.cancel()

        XCTAssertEqual(updater.phase, stranded, "the only mention of the saved copy stays")
        XCTAssertEqual(server.servedPaths.filter { $0 == "/Toolbox.dmg" }.count, 1)
    }

    // MARK: - Restart, cancel, macOS version

    @MainActor
    func testRestartWaitsForTheBatchToEnd() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        var busy = false
        let updater = try makeUpdater(bundle: bundle, isBusy: { busy }, relaunches: RelaunchLog())
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        busy = true
        await updater.restartToUpdate()

        XCTAssertEqual(updater.phase, .readyToRestart)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testADownloadChangedWhileWaitingIsNotInstalled() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        try Data(contentsOf: Self.wrongVersionDMG).write(to: XCTUnwrap(updater.preparedDownload))
        await updater.restartToUpdate()

        guard case .failed(let message, let canRetry, _) = updater.phase else { return XCTFail("got \(updater.phase)") }
        XCTAssertTrue(message.contains("damaged or changed"), message)
        XCTAssertFalse(canRetry, "the same release must not be offered again")
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
    }

    @MainActor
    func testCancelStopsAStalledDownload() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        server.route("/Toolbox.dmg", .init(status: 200, body: Data(repeating: 0x41, count: 1024),
                                           declaredContentLength: 1_000_000, stalls: true))
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        let available = release(dmgURL: server.url("/Toolbox.dmg"))
        let update = Task { await updater.update(release: available) }
        while server.servedPaths.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }

        updater.cancel()
        await update.value

        XCTAssertEqual(updater.phase, .idle, "cancelled is not failed")
        XCTAssertEqual(server.servedPaths, ["/Toolbox.dmg"])
    }

    @MainActor
    func testCancelWhileCheckingLeavesNothingWaiting() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        let observation = updater.$phase.sink { if $0 == .verifying { MainActor.assumeIsolated { updater.cancel() } } }
        defer { observation.cancel() }

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        XCTAssertEqual(updater.phase, .idle)
        XCTAssertNil(updater.preparedDownload)
    }

    @MainActor
    func testCancelWhenReadyDeletesTheDownload() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog())
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        let download = try XCTUnwrap(updater.preparedDownload)

        updater.cancel()

        XCTAssertEqual(updater.phase, .idle)
        try await waitUntil(timeout: 10) { !FileManager.default.fileExists(atPath: download.path) }
    }

    @MainActor
    func testCancelDuringTheSwapChangesNothing() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let box = UpdaterBox()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches, rename: { from, to in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    box.updater?.cancel()
                    if let phase = box.updater?.phase { box.phasesAfterCancel.append(phase) }
                }
            }
            try SelfUpdater.moveItem(from, to)
        })
        box.updater = updater
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        await updater.restartToUpdate()

        XCTAssertEqual(box.phasesAfterCancel, [.installing, .installing], "cancel is ignored mid-swap")
        XCTAssertEqual(updater.phase, .relaunching)
        XCTAssertEqual(relaunches.recorded, [bundle])
    }

    @MainActor
    func testAQuitDuringTheSwapInstallsAndStaysQuit() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let guardian = QuitGuard()
        var reply: Bool?
        guardian.finishQuit = { reply = $0 }
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches, rename: { from, to in
            DispatchQueue.main.sync { MainActor.assumeIsolated { _ = guardian.shouldTerminate() } }
            try SelfUpdater.moveItem(from, to)
        })
        guardian.watch(updater)
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        await updater.restartToUpdate()
        try await waitUntil(timeout: 2) { reply != nil }

        XCTAssertEqual(reply, true)
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.newVersion)
        XCTAssertEqual(relaunches.recorded, [], "the person asked to quit, so nothing opens the app again")
        XCTAssertTrue(updater.quitIsWaiting(), "an install still returning must not relaunch after the reply")
    }

    /// Not `async`: the question has to be able to run the main loop while it waits for an
    /// answer, as the real alert does.
    @MainActor
    func testKeepWorkingAfterTheInstallEndedBehindTheQuestionOffersRestart() throws {
        let scene = try quitDuringInstall { updater in
            self.spinMainLoop { updater.phase != .installing }
        }

        XCTAssertEqual(scene.updater.phase, .installed, "a finished install must not stay at Restarting")
        XCTAssertEqual(scene.relaunches.recorded, [])
    }

    @MainActor
    func testKeepWorkingDuringTheInstallLetsItFinishAndRestart() throws {
        let scene = try quitDuringInstall { _ in }

        XCTAssertEqual(scene.updater.phase, .installing)
        spinMainLoop { scene.updater.phase != .installing }
        XCTAssertEqual(scene.updater.phase, .relaunching)
        XCTAssertEqual(scene.relaunches.recorded, [scene.bundle])
    }

    /// Restart to update, then a quit while it installs, answered Keep Working after
    /// `whileAsking`.
    @MainActor
    private func quitDuringInstall(whileAsking: @escaping @MainActor (SelfUpdater) -> Void) throws
        -> (updater: SelfUpdater, relaunches: RelaunchLog, bundle: URL) {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches)
        let guardian = QuitGuard()
        guardian.filesInProgress = { 1 }
        guardian.comeForward = {}
        guardian.confirmStop = { _ in
            MainActor.assumeIsolated { whileAsking(updater) }
            return false
        }
        guardian.watch(updater)
        let available = release(dmgURL: server.url("/Toolbox.dmg"))
        Task { await updater.update(release: available) }
        spinMainLoop { updater.phase == .readyToRestart }
        Task { await updater.restartToUpdate() }
        spinMainLoop { updater.phase == .installing }

        XCTAssertEqual(guardian.shouldTerminate(), .terminateCancel)
        return (updater, relaunches, bundle)
    }

    @MainActor
    private func spinMainLoop(until isDone: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !isDone(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(isDone(), "timed out")
    }

    @MainActor
    func testSwappingIsReportedForExactlyTheRenames() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let box = UpdaterBox()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog(), rename: { from, to in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { box.swapping.append(box.updater?.isSwapping ?? false) }
            }
            try SelfUpdater.moveItem(from, to)
        })
        box.updater = updater
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        let observation = updater.$phase.sink { phase in
            if phase == .installing { MainActor.assumeIsolated { box.swapping.append(updater.isSwapping) } }
        }
        defer { observation.cancel() }

        await updater.restartToUpdate()

        XCTAssertEqual(box.swapping, [false, true, true])
        XCTAssertFalse(updater.isSwapping)
    }

    @MainActor
    func testAQuitBeforeTheFirstRenameAbandonsTheInstallAndCleansUp() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = try makeUpdater(bundle: bundle, relaunches: relaunches)
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))
        let download = try XCTUnwrap(updater.preparedDownload)
        let restart = Task { await updater.restartToUpdate() }
        while updater.phase != .installing { await Task.yield() }

        updater.abandonInstall()

        // Read before the restart finishes: a quit ends the process right here.
        XCTAssertEqual(try contents(of: bundle.deletingLastPathComponent()), ["Toolbox.app"])
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.installedVersion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.path))
        await restart.value
        XCTAssertEqual(updater.phase, .idle)
        XCTAssertTrue(relaunches.recorded.isEmpty)
    }

    @MainActor
    func testARefusedRelaunchOffersRestartAgainWithoutInstallingTwice() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let relaunches = RelaunchLog()
        let updater = SelfUpdater(isBusy: { false }, sessionConfiguration: fixtureSessionConfiguration(),
                                  bundleURL: bundle,
                                  allowedApplicationsRoots: [bundle.deletingLastPathComponent()],
                                  relaunch: { url, refused in
                                      relaunches.record(url)
                                      MainActor.assumeIsolated { refused() }
                                  },
                                  systemVersion: "15.0.0", defaults: try makeStore())
        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        await updater.restartToUpdate()
        XCTAssertEqual(updater.phase, .installed)
        await updater.restartToUpdate()

        XCTAssertEqual(relaunches.recorded, [bundle, bundle])
        XCTAssertEqual(SelfUpdater.bundleVersion(of: bundle), Self.newVersion)
    }

    @MainActor
    func testARefusedQuitEndsTheWaitingHelper() async throws {
        let refused = expectation(description: "the refusal is reported")
        let helper = SelfUpdater.relaunchAndTerminate(
            URL(fileURLWithPath: "/nonexistent/Toolbox.app"), quit: {}, refused: { refused.fulfill() })
        let process = try XCTUnwrap(helper)
        addTeardownBlock { if process.isRunning { process.terminate() } }
        await fulfillment(of: [refused], timeout: 5)

        // Bounded: a helper left alive waits for this process, which would wait for it.
        try await waitUntil(timeout: 5) { !process.isRunning }
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
    }

    @MainActor
    func testAnUpdateNeedingANewerMacOSIsRefusedBeforeAnyRestart() async throws {
        let bundle = try makeInstalledApp()
        let server = try startDMGServer()
        let updater = try makeUpdater(bundle: bundle, relaunches: RelaunchLog(), systemVersion: "13.6.0")

        await updater.update(release: release(dmgURL: server.url("/Toolbox.dmg")))

        guard case .failed(let message, _, let offersDownload) = updater.phase else { return XCTFail("got \(updater.phase)") }
        XCTAssertTrue(message.contains("macOS 14.0"), message)
        XCTAssertFalse(offersDownload, "the download would not run here either")
        XCTAssertNil(updater.preparedDownload)
    }

    // MARK: - Leftover app copies

    func testSweepRemovesOnlyOurOldHiddenCopiesAndNeverTheSavedOne() throws {
        let bundle = try makeInstalledApp()
        let folder = bundle.deletingLastPathComponent()
        let staged = ".Toolbox-\(UUID().uuidString).staged.app"
        let aside = ".Toolbox-\(UUID().uuidString).aside.app"
        let saved = ".Toolbox-\(UUID().uuidString).aside.app"
        let others = [".Toolbox-notes.aside.app", "Toolbox (previous version).app"]
        for name in [staged, aside, saved] + others {
            try Self.writeApp(at: folder.appendingPathComponent(name), version: "0.0.1")
        }
        func sweep(app: URL, later: TimeInterval) {
            SelfUpdater.sweepLeftoverCopies(
                bundleURL: app, allowedRoots: [folder], savedCopy: folder.appendingPathComponent(saved).path,
                now: Date(timeIntervalSinceNow: later))
        }
        let all = try contents(of: folder)

        sweep(app: bundle, later: 0)
        XCTAssertEqual(try contents(of: folder), all, "a fresh copy could be an install in flight")
        sweep(app: folder.appendingPathComponent(aside), later: 7200)
        XCTAssertEqual(try contents(of: folder), all, "running from a copy: the app isn't in place")

        sweep(app: bundle, later: 7200)
        XCTAssertEqual(try contents(of: folder), (others + [saved, "Toolbox.app"]).sorted())
    }

    func testSweepLeavesCopiesBesideABrokenApp() throws {
        let bundle = try makeInstalledApp()
        let folder = bundle.deletingLastPathComponent()
        let aside = folder.appendingPathComponent(".Toolbox-\(UUID().uuidString).aside.app")
        try Self.writeApp(at: aside, version: "0.0.1")
        try FileManager.default.removeItem(at: bundle.appendingPathComponent("Contents/MacOS/Toolbox"))

        SelfUpdater.sweepLeftoverCopies(bundleURL: bundle, allowedRoots: [folder], savedCopy: nil,
                                        now: Date(timeIntervalSinceNow: 7200))

        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))
    }

    // MARK: - Isolated defaults

    /// A UserDefaults suite of this test's own — the app's real domain must never carry test
    /// state, and each run starts clean.
    private func makeStore() throws -> UserDefaults {
        let suite = "toolbox.tests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return store
    }
}

// MARK: - Fixtures: a loopback HTTP server, an in-process https hop, small recorders

/// A minimal loopback HTTP server. Tests are served entirely from here — a test that reached
/// the real release channel would fail whenever GitHub or the network did, and would download
/// tens of megabytes to prove nothing.
final class FixtureHTTPServer {
    struct Route {
        var status: Int
        var headers: [String: String] = [:]
        var body: Data = Data()
        /// Overrides the `Content-Length` header sent to the client without changing how many
        /// bytes are actually written — lets a test declare an oversized body cheaply, without
        /// materialising it, to exercise a length-based rejection.
        var declaredContentLength: Int?
        /// Sends no `Content-Length` header at all (the body's end is the connection close) —
        /// the downloader's no-honest-fraction branch is unreachable without this.
        var omitsContentLength = false
        /// Sends the head and body, then holds the connection open for the rest that never comes.
        var stalls = false
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "toolbox.tests.fixture-http")
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var served: [String] = []

    init() throws {
        struct ListenerNotReady: Error {}
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // Loopback only: without this the fixture server listens on every interface, and each
        // `gate: tests` run stands up an unauthenticated HTTP listener reachable from the LAN.
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, listener.port != nil else {
            listener.cancel()
            throw ListenerNotReady()
        }
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func route(_ path: String, _ route: Route) {
        lock.lock(); defer { lock.unlock() }
        routes[path] = route
    }

    var servedPaths: [String] {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    func stop() { listener.cancel() }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self),
                             on: connection)
            } else if error == nil, !isComplete {
                self.receive(connection, buffer: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let requestLine = head.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let path = String(requestLine.split(separator: " ").dropFirst().first ?? "/")
        lock.lock()
        served.append(path)
        let route = routes[path]
        lock.unlock()

        let response = route ?? Route(status: 404)
        var header = "HTTP/1.1 \(response.status) \(response.status == 200 ? "OK" : "Found")\r\n"
        if !response.omitsContentLength {
            header += "Content-Length: \(response.declaredContentLength ?? response.body.count)\r\n"
        }
        header += "Connection: close\r\n"
        for (name, value) in response.headers { header += "\(name): \(value)\r\n" }
        header += "\r\n"
        var data = Data(header.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in
            if !response.stalls { connection.cancel() }
        })
    }
}

/// Serves the https hop of `testHTTPSRedirectFollowed`, in-process, through the updater's
/// injectable session configuration.
///
/// Why not a second local TLS port: a self-signed loopback certificate would have to be trusted
/// by the updater's own session, and teaching production code to accept an untrusted certificate
/// would destroy the exact anchor these tests exist to protect (spec §6.10 — HTTPS to GitHub is
/// the whole trust model). The 302 that lands here still comes off a real socket, so the
/// redirect decision under test runs through the real URL loading system.
final class FixtureHTTPSProtocol: URLProtocol {
    static let host = "fixture-assets.toolbox.invalid"

    private static let lock = NSLock()
    private static var bodies: [String: Data] = [:]
    private static var served: [String] = []

    static func serve(_ body: Data, at path: String) -> URL {
        lock.lock(); defer { lock.unlock() }
        bodies[path] = body
        return URL(string: "https://\(host)\(path)")!
    }

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        bodies = [:]
        served = []
    }

    static var servedPaths: [String] {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        let body = Self.bodies[url.path]
        if body != nil { Self.served.append(url.path) }
        Self.lock.unlock()

        guard let body, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": String(body.count)]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Lets a rename stub reach the updater that is calling it.
final class UpdaterBox: @unchecked Sendable {
    weak var updater: SelfUpdater?
    var phasesAfterCancel: [SelfUpdater.Phase] = []
    var swapping: [Bool] = []
}

private final class ThreadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Bool] = []
    var wasOnMain: [Bool] { lock.withLock { seen } }
    func note() { lock.withLock { seen.append(Thread.isMainThread) } }
}

/// Records the relaunch the real updater would perform (which terminates the process).
final class RelaunchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func record(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        urls.append(url)
    }

    var recorded: [URL] {
        lock.lock(); defer { lock.unlock() }
        return urls
    }
}

/// A rename that fails on chosen calls — the only way to drive the swap's failure legs
/// deterministically (a read-only destination fails the staging copy, long before the swap).
final class RenameStub: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let failingCalls: Set<Int>

    init(failingCalls: Set<Int>) { self.failingCalls = failingCalls }

    var rename: @Sendable (URL, URL) throws -> Void {
        { [self] from, to in
            struct RenameFailed: Error {}
            lock.lock()
            calls += 1
            let shouldFail = failingCalls.contains(calls)
            lock.unlock()
            if shouldFail { throw RenameFailed() }
            try FileManager.default.moveItem(at: from, to: to)
        }
    }
}
