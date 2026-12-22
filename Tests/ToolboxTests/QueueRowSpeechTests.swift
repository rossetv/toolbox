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
            for: Descriptor(meta: "", trailing: .problemPair(action("Skip"), action("Remove"))),
            hasResult: false)

        XCTAssertNil(ready.open, "a row with no result has no press")
        XCTAssertNil(locked.open)
        XCTAssertEqual(ready.actions.map(\.title), ["Open", "Settings", "Remove"])
        XCTAssertEqual(locked.actions.map(\.title), ["Skip", "Remove"])
        ready.actions.last?.run()
        XCTAssertTrue(removed, "removing is still offered, by name")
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
        XCTAssertEqual(speech(.problem(primary: action("Find it…"), link: action("Remove"))).actions.map(\.title),
                       ["Open", "Find it…", "Remove"])
        // Mid-run a problem row has no buttons.
        XCTAssertEqual(speech(.problemPair(nil, nil)).actions.map(\.title), ["Open"])
    }

    func testSizesAndStatusAreSpoken() {
        XCTAssertEqual(speech(.sizeColumn(current: "12.3 MB", target: "\u{2248}2.2 MB")).value,
                       "12.3 megabytes, about 2.2 megabytes after, Ready")
        XCTAssertEqual(speech(.sizeColumn(current: "12.3 MB", target: "—")).value,
                       "12.3 megabytes, Ready")
        XCTAssertEqual(speech(.sizeColumn(current: "184 KB", target: "184 KB",
                                          kind: .unchanged, sameSize: true)).value,
                       "184 kilobytes, Unchanged")
        XCTAssertEqual(speech(.status(text: "8s left", kind: .active(0.62))).value,
                       "Working, 62 percent, 8 seconds left")
        XCTAssertEqual(speech(.status(text: "1 GB", kind: .warn)).value, "1 gigabyte, Needs attention")
    }

    func testARowQueuedInARunSaysWaiting() {
        XCTAssertEqual(speech(.status(text: "1 MB", kind: .queued)).value, "1 megabyte, Waiting")
    }

    func testOneSecondLeftIsSingular() {
        XCTAssertEqual(speech(.status(text: "1s left", kind: .active(0.9))).value,
                       "Working, 90 percent, 1 second left")
    }

    func testARowSaysHowManyVersionsItHas() {
        let row = Descriptor(meta: "", trailing: .status(text: "1 MB", kind: .warn), capsuleTitle: "3 versions")
        XCTAssertEqual(QueueRowsView.speech(for: row, hasResult: true).value,
                       "1 megabyte, Needs attention, 3 versions")
    }

    func testSkippedRowNoLongerNeedsAttention() {
        XCTAssertEqual(speech(.skipped(onUndo: nil)).value, "Skipped")
    }
}
