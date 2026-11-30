//
//  RemoteClickTests.swift
//  RemoteProbeUITests
//
//  XCUIRemote sends real Siri Remote button presses into the app, through the same event path a
//  click on the remote's ring takes on the device. It cannot send a touch-surface swipe; swipes
//  are touches, never UIPress events, so RemoteGestures cannot see them by construction.
//

import XCTest

final class RemoteClickTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ mode: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [mode]
        app.launch()
        XCTAssertTrue(app.staticTexts["mode"].waitForExistence(timeout: 10))
        // Let VLC open the clip and draw, so its view is in the hierarchy when the presses arrive.
        sleep(3)
        return app
    }

    private func press(_ buttons: XCUIRemote.Button...) {
        for b in buttons { XCUIRemote.shared.press(b) }
        sleep(1)
    }

    private func label(_ app: XCUIApplication, _ id: String) -> String { app.staticTexts[id].label }

    func testTakenClicksReachTheHandlerAndNeverBecomeMoves() {
        let app = launch("take")
        press(.right, .right, .left)
        XCTAssertEqual(label(app, "clicks"), "clicks right,right,left")
        XCTAssertEqual(label(app, "moves"), "moves ")
    }

    func testDeclinedClicksStillBecomeMoves() {
        let app = launch("decline")
        press(.right, .left)
        XCTAssertEqual(label(app, "clicks"), "clicks right,left")
        XCTAssertEqual(label(app, "moves"), "moves right,left")
    }

    func testOtherButtonsAreUntouched() {
        let app = launch("take")
        press(.up, .down, .playPause)
        XCTAssertEqual(label(app, "clicks"), "clicks ")
        XCTAssertEqual(label(app, "moves"), "moves up,down")
        XCTAssertEqual(label(app, "commands"), "commands playpause")
        press(.menu)
        XCTAssertEqual(label(app, "commands"), "commands playpause,menu")
    }

    func testClicksReturnToMovesWhenTheScreenLetsGo() {
        let app = launch("take")
        press(.right)
        XCTAssertEqual(label(app, "moves"), "moves ")
        press(.select)   // removes RemoteGestures from the screen
        XCTAssertEqual(label(app, "installed"), "installed false")
        press(.right)
        XCTAssertEqual(label(app, "clicks"), "clicks right")
        XCTAssertEqual(label(app, "moves"), "moves right")
    }

    func testControlSiblingRecognisersNeverSeeAClick() {
        // October's design. If this ever passes clicks through, the tests above no longer prove
        // anything about where the clicks have to be caught.
        let app = launch("sibling")
        press(.right, .left)
        XCTAssertEqual(label(app, "clicks"), "clicks ")
        XCTAssertEqual(label(app, "moves"), "moves right,left")
    }

    func testControlWithoutSwiftUIAFocusedViewSeesArrows() {
        // Shows the simulator delivers arrow presses to views normally; what swallows them in the
        // other tests is SwiftUI's hosting, not XCUIRemote.
        let app = launch("purekit")
        press(.right, .left)
        XCTAssertEqual(label(app, "pureclicks"), "clicks right,left,")
    }
}
