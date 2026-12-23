// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import XCTest
@testable import Toolbox

final class UpdateBannerTests: XCTestCase {

    private typealias Banner = UpdateBannerView

    private func content(_ phase: SelfUpdater.Phase, isBusy: Bool = false, hasList: Bool = false,
                         isCancelling: Bool = false) -> Banner.Content {
        Banner.content(for: phase, version: "2.0", isBusy: isBusy, hasList: hasList,
                       isCancelling: isCancelling)
    }

    func testEachStateOffersItsButtonAndWayOut() {
        let saved = URL(fileURLWithPath: "/tmp/Toolbox.app")
        let cases: [(SelfUpdater.Phase, Banner.Action?, Banner.Close)] = [
            (.idle, .update, .dismissVersion),
            (.blockedByRun, .update, .dismissVersion),
            (.downloading(0.5), nil, .cancel),
            (.verifying, nil, .cancel),
            (.readyToRestart, .restart, .cancel),
            (.installing, nil, .none),
            (.relaunching, nil, .none),
            (.installed, .restartInstalled, .hideForNow),
            (.degradedToReleasePage(reason: "r"), .downloadPage, .hideForNow),
            (.failed(message: "m", canRetry: true), .tryAgain, .hideForNow),
            (.failed(message: "m", canRetry: false), .downloadPage, .hideForNow),
            (.failed(message: "m", canRetry: false, offersDownload: false), nil, .hideForNow),
            (.restoreFailed(message: "m", savedCopy: saved), .showSavedCopy(saved), .none),
        ]
        for (phase, button, close) in cases {
            XCTAssertEqual(content(phase).button, button, "\(phase)")
            XCTAssertEqual(content(phase).close, close, "\(phase)")
        }
    }

    func testHeadlineFollowsTheState() {
        XCTAssertEqual(content(.idle).headline, "A newer version 2.0 is available")
        XCTAssertEqual(content(.verifying).headline, "Updating to 2.0…")
        XCTAssertEqual(content(.readyToRestart).headline, "Version 2.0 is ready to install")
        XCTAssertEqual(content(.failed(message: "m", canRetry: true)).headline,
                       "Version 2.0 wasn't installed")
    }

    func testAnUpdateUnderWayKeepsItsOwnVersion() {
        XCTAssertEqual(Banner.shownVersion(phase: .installing, working: "2.0", latest: "3.0"), "2.0")
        XCTAssertEqual(Banner.shownVersion(phase: .failed(message: "m", canRetry: true),
                                           working: "2.0", latest: "3.0"), "2.0")
        XCTAssertEqual(Banner.shownVersion(phase: .idle, working: "2.0", latest: "3.0"), "3.0")
    }

    func testBusyDisablesUpdatingAndSaysWhy() {
        let idle = content(.idle, isBusy: true)
        XCTAssertFalse(idle.isButtonEnabled)
        XCTAssertEqual(idle.message, "You can update when this batch finishes.")

        let ready = content(.readyToRestart, isBusy: true, hasList: true)
        XCTAssertFalse(ready.isButtonEnabled)
        XCTAssertEqual(ready.message, "You can restart to update when this batch finishes.")

        let failed = content(.failed(message: "No network.", canRetry: true), isBusy: true)
        XCTAssertFalse(failed.isButtonEnabled)
        XCTAssertEqual(failed.message, "No network. You can try again when this batch finishes.")

        XCTAssertTrue(content(.failed(message: "m", canRetry: false), isBusy: true).isButtonEnabled,
                      "opening the release page interrupts nothing")
    }

    func testRestartWarnsOnlyWhenThereIsAListToLose() {
        XCTAssertEqual(content(.readyToRestart, hasList: true).message, "Restarting clears your list.")
        XCTAssertNil(content(.readyToRestart).message)
    }

    func testProgressDrawsOnlyWhatItKnows() {
        XCTAssertNil(content(.downloading(0)).progress?.fraction)
        XCTAssertEqual(content(.downloading(0)).progress?.isIndeterminate, false)
        XCTAssertEqual(content(.downloading(0.426)).progress?.percent, 43)
        XCTAssertNil(content(.installing).progress?.fraction)
        XCTAssertEqual(content(.installing).progress?.isIndeterminate, true)
    }

    func testCancellingSaysSoAndCannotBePressedAgain() {
        let cancelling = content(.verifying, isCancelling: true)
        XCTAssertEqual(cancelling.progress?.label, "Cancelling…")
        XCTAssertEqual(cancelling.close, .none)
    }

    func testADownloadIsSaidOnceAndEachStepAfterItOnce() {
        let phases: [SelfUpdater.Phase] = [.idle, .blockedByRun, .downloading(0), .downloading(0.2),
                                           .downloading(0.9), .verifying, .installing, .relaunching]
        // The banner speaks when its words change.
        let said = phases.map { Banner.announcement(for: $0, version: "2.0") }
            .reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }

        XCTAssertEqual(said, ["A newer version 2.0 is available", "Downloading…", "Verifying…",
                              "Installing…", "Restarting…"])
    }

    func testAWarningIsSaidWithItsReason() {
        XCTAssertEqual(Banner.announcement(for: .degradedToReleasePage(reason: "No room."), version: "2.0"),
                       "A newer version 2.0 is available. No room.")
        XCTAssertEqual(Banner.announcement(for: .failed(message: "No network.", canRetry: true), version: "2.0"),
                       "Version 2.0 wasn't installed. No network.")
    }

    func testDismissalIsPerVersion() {
        XCTAssertTrue(Banner.isHidden("2.0", dismissed: "2.0", hiddenForNow: nil))
        XCTAssertTrue(Banner.isHidden("2.0", dismissed: "", hiddenForNow: "2.0"))
        XCTAssertFalse(Banner.isHidden("2.1", dismissed: "2.0", hiddenForNow: "2.0"))
    }

    @MainActor
    func testCheckingByHandBringsBackABannerHiddenForNow() async {
        let suite = "UpdateBannerTests.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let feed = #"{"tag_name":"v2.0.0","html_url":"https://github.com/rossetv/toolbox/releases/tag/v2.0.0"}"#
        let checker = UpdateChecker(fetchLatest: { Data(feed.utf8) })
        checker.hiddenForNow = "2.0.0"

        _ = await checker.checkNow(currentVersion: "1.0.0", store: store)

        XCTAssertNil(checker.hiddenForNow)
    }
}
