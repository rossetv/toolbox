import SwiftUI
import XCTest
@testable import Toolbox

/// What VoiceOver says on a queue row, and what pressing it can do.
@MainActor
final class QueueRowSpeechTests: XCTestCase {

    private typealias Descriptor = QueueRowsView.RowDescriptor

    private func action(_ title: String) -> Descriptor.RowAction {
        Descriptor.RowAction(title: title, action: {})
    }

    private func speech(_ trailing: Descriptor.Trailing, hasResult: Bool = false,
                        configurable: Bool = false) -> RowSpeech {
        QueueRowsView.speech(for: Descriptor(meta: "", trailing: trailing), hasResult: hasResult,
                             open: {}, settings: configurable ? {} : nil,
                             remove: configurable ? {} : nil)
    }

    func testPressingARowNeverSkipsOrRemovesIt() {
        var removed = false
        let ready = QueueRowsView.speech(
            for: Descriptor(meta: "", trailing: .sizeColumn(current: "4 MB", target: "1 MB")),
            hasResult: false, open: {}, settings: {}, remove: { removed = true })
        // A problem row cannot be opened.
        let locked = QueueRowsView.speech(
            for: Descriptor(meta: "", trailing: .problem(button: nil, link: action("Skip"))),
            hasResult: false, remove: {})

        XCTAssertNil(ready.open, "a row with no result has no press")
        XCTAssertNil(locked.open)
        XCTAssertEqual(ready.actions.map(\.title), ["Open", "Settings", "Remove"])
        XCTAssertEqual(locked.actions.map(\.title), ["Skip", "Remove"])
        ready.actions.last?.run()
        XCTAssertTrue(removed, "removing is still offered, by name")
    }

    func testALockedRowOffersItsPasswordFieldAndSaysWhyOneWasRefused() {
        var entered = false
        var descriptor = Descriptor(meta: "", trailing: .problem(button: nil, link: action("Skip")))
        descriptor.password = .init(refusal: "That password didn’t open this file.")

        let speech = QueueRowsView.speech(for: descriptor, hasResult: false, remove: {},
                                          enterPassword: { entered = true })

        XCTAssertNil(speech.open)
        XCTAssertEqual(speech.actions.map(\.title), ["Enter password", "Skip", "Remove"])
        XCTAssertTrue(speech.value.contains("didn’t open this file"), speech.value)
        speech.actions.first?.run()
        XCTAssertTrue(entered)
    }

    func testARowWaitingForItsPasswordIsNotSaidToNeedAttention() {
        XCTAssertEqual(speech(.locked(link: action("Skip"))).value, "Waiting for a password")
        XCTAssertEqual(speech(.locked(link: action("Skip"))).actions.map(\.title), ["Open", "Skip"])
    }

    func testPressingAFinishedRowOpensItsResult() {
        var opened = false
        let done = QueueRowsView.speech(
            for: Descriptor(meta: "", trailing: .sizeColumn(current: "4 MB", target: "1 MB", kind: .finished)),
            hasResult: true, open: { opened = true }, versions: {})

        done.open?()

        XCTAssertTrue(opened)
        XCTAssertEqual(done.actions.map(\.title), ["Versions"])
    }

    func testActionsFollowTheControlsOnTheRow() {
        XCTAssertEqual(speech(.skipped(onUndo: action("Undo"))).actions.map(\.title), ["Open", "Undo"])
        XCTAssertEqual(speech(.problem(button: action("Locate…"), link: action("Skip"))).actions.map(\.title),
                       ["Open", "Locate…", "Skip"])
        // Mid-run a problem row has no buttons.
        XCTAssertEqual(speech(.problem(button: nil, link: nil)).actions.map(\.title), ["Open"])
    }

    func testSizesAndStatusAreSpoken() {
        XCTAssertEqual(speech(.sizeColumn(current: "12.3 MB", target: "\u{2248}2.2 MB")).value,
                       "12.3 megabytes, about 2.2 megabytes after, Ready")
        XCTAssertEqual(speech(.sizeColumn(current: "12.3 MB", target: "—")).value,
                       "12.3 megabytes, Ready")
        XCTAssertEqual(speech(.sizeColumn(current: "184 KB", target: "184 KB",
                                          kind: .unchanged, sameSize: true)).value,
                       "184 kilobytes, Unchanged")
        XCTAssertEqual(speech(.working(0.62, secondsLeft: 8)).value,
                       "Working, 62 percent, 8 seconds left")
        XCTAssertEqual(speech(.working(0.62, secondsLeft: 250)).value, "Working, 62 percent, 4 minutes left")
        XCTAssertEqual(speech(.status(text: "1 GB", kind: .warn)).value, "1 gigabyte, Needs attention")
    }

    func testARowQueuedInARunSaysWaiting() {
        XCTAssertEqual(speech(.status(text: "1 MB", kind: .queued)).value, "1 megabyte, Waiting")
    }

    func testOneSecondLeftIsSingular() {
        XCTAssertEqual(speech(.working(0.9, secondsLeft: 1)).value,
                       "Working, 90 percent, 1 second left")
    }

    func testARowSaysWhichVersionIsInUse() {
        let row = Descriptor(meta: "", trailing: .status(text: "1 MB", kind: .warn), capsuleTitle: "Sharp text")
        XCTAssertEqual(QueueRowsView.speech(for: row, hasResult: true).value,
                       "1 megabyte, Needs attention, Sharp text")
    }

    func testRowsWithoutAMarkSayTheirOwnState() {
        var stopped = Descriptor(meta: "", trailing: .sizeColumn(current: "4 MB", target: "—"))
        stopped.spokenState = "Not started"

        XCTAssertEqual(QueueRowsView.speech(for: stopped, hasResult: false).value, "4 megabytes, Not started")
    }

    func testAScanToChooseForSaysBothSizesAndThatItNeedsAChoice() {
        let asking = speech(.question(action("Compare…"), current: "4 MB", target: "1 MB"), hasResult: true)

        XCTAssertEqual(asking.value, "4 megabytes, 1 megabyte after, Needs a choice")
        XCTAssertEqual(asking.actions.map(\.title), ["Compare…"])
    }

    /// A row with nothing to press is no button, and must still say its state.
    func testARowWithNothingToOpenStillHasItsValueInTheTree() async throws {
        ViewProbe.listen(true)
        let window = offScreenWindow(QueueRow(
            name: "Lease.pdf", meta: "Needs a password to open",
            speech: RowSpeech(value: "Waiting for a password")) { EmptyView() })
        defer { ViewProbe.close(window) }
        window.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)

        let row = ViewProbe.elements(window).first {
            ViewProbe.text($0, "accessibilityLabel") == "Lease.pdf, Needs a password to open"
        }

        XCTAssertEqual(row.map { ViewProbe.text($0, "accessibilityValue") }, "Waiting for a password",
                       ViewProbe.dump(window))
    }

    func testSkippedRowNoLongerNeedsAttention() {
        XCTAssertEqual(speech(.skipped(onUndo: nil)).value, "Skipped")
    }
}
