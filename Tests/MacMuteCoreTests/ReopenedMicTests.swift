import XCTest
@testable import MacMuteCore

final class ReopenedMicTests: XCTestCase {

    /// 13 December, 16:42:42: the K30 in use for most of an hour, unmuted inside Teams.
    func testUnmuteClickedInsideTeamsIsAskedAbout() {
        XCTAssertTrue(ReopenedMic.mayBeTheUser(sinceInput: 0.1, callAge: 2962, isSwitching: false))
    }

    /// 20 November: Teams cleared the mute by itself with nobody at the keyboard.
    func testMuteClearedWithNobodyTouchingAnythingIsPutBackAtOnce() {
        XCTAssertFalse(ReopenedMic.mayBeTheUser(sinceInput: 45, callAge: 1305, isSwitching: false))
        XCTAssertFalse(ReopenedMic.mayBeTheUser(sinceInput: .infinity, callAge: 1305, isSwitching: false))
    }

    /// 26 November: the K30 came open 2.1 s after the shortcut muted it. The keypress
    /// that muted must not pass for one that unmutes.
    func testTheShortcutThatMutedIsNotTakenForAnUnmute() {
        XCTAssertFalse(ReopenedMic.mayBeTheUser(sinceInput: 2.13, callAge: 490, isSwitching: false))
    }

    /// Both of these follow a click too: on Join, and on another microphone in Teams' menu.
    func testJoiningOrChangingMicrophoneIsNotAnUnmute() {
        XCTAssertFalse(ReopenedMic.mayBeTheUser(sinceInput: 0.2, callAge: 1.5, isSwitching: false))
        XCTAssertFalse(ReopenedMic.mayBeTheUser(sinceInput: 0.2, callAge: 600, isSwitching: true))
    }
}
