import XCTest
@testable import TDSCarKitCore

final class BMSLinkWatchdogTests: XCTestCase {
    func testBackgroundConnectCanWaitForDeviceButDiscoveryStillTimesOut() {
        var link = BMSLinkWatchdog()
        link.beginConnect(background: true)
        XCTAssertFalse(link.connectionTimedOut(now: 300, started: 0, connecting: true))
        XCTAssertTrue(link.connectionTimedOut(now: 300, started: 0, connecting: false))
        link.connected(now: 300)
        XCTAssertFalse(link.pendingBackgroundConnect)
        XCTAssertTrue(link.connectionTimedOut(now: 316, started: 300, connecting: false))
        link.beginConnect(background: true)
        link.foregrounded()
        XCTAssertTrue(link.connectionTimedOut(now: 316, started: 300, connecting: true))
    }

    func testMainLoopPauseAllowsOnlyOneRecoveryWindowUntilNextSample() {
        var link = BMSLinkWatchdog()
        link.connected(now: 1)
        XCTAssertFalse(link.tick(now: 1.25, lastValid: 1))
        XCTAssertTrue(link.tick(now: 24, lastValid: 1))
        XCTAssertTrue(link.waitingForResponse(now: 27.9))
        XCTAssertFalse(link.tick(now: 28, lastValid: 1))
        XCTAssertFalse(link.waitingForResponse(now: 28))
        XCTAssertFalse(link.tick(now: 40, lastValid: 1))
        link.connected(now: 41)
        XCTAssertFalse(link.waitingForResponse(now: 41))
        XCTAssertTrue(link.tick(now: 56, lastValid: 41))
        link.beginConnect(background: false)
        XCTAssertFalse(link.waitingForResponse(now: 57))
    }

    func testNoGraceForSilentBoardWithRegularTicksOrUnconfirmedData() {
        var link = BMSLinkWatchdog()
        link.connected(now: 0)
        XCTAssertFalse(link.tick(now: 30, lastValid: nil))
        link.connected(now: 30)
        for n in 1...60 {
            XCTAssertFalse(link.tick(now: 30 + Double(n) / 4, lastValid: 30))
        }
        XCTAssertFalse(link.waitingForResponse(now: 45))
    }
}
