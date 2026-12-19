import XCTest
@testable import TDSCarKitCore

final class BMSReconnectPolicyTests: XCTestCase {
    func testLuXingWaitsThenRescansOnceAndFallsBackToConnect() {
        let id = UUID()
        var policy = BMSReconnectPolicy()
        policy.disconnected(id: id, family: .luxing)
        XCTAssertEqual(policy.action(id: id, family: .luxing, disconnectAge: 1), .waitForDisconnect)
        XCTAssertEqual(policy.action(id: id, family: .luxing, disconnectAge: 3), .rescan)
        XCTAssertTrue(policy.finishScan(id: id, family: .luxing))
        XCTAssertFalse(policy.finishScan(id: id, family: .luxing))
        XCTAssertEqual(policy.action(id: id, family: .luxing, disconnectAge: 15), .connect)
    }

    func testOtherFamiliesNeverEnterLuXingRescan() {
        let id = UUID()
        var policy = BMSReconnectPolicy()
        policy.disconnected(id: id, family: .luxing)
        XCTAssertEqual(policy.action(id: id, family: .jbd, disconnectAge: 8), .waitForDisconnect)
        XCTAssertEqual(policy.action(id: id, family: .ant, disconnectAge: 8), .connect)
        policy.disconnected(id: id, family: .jbd)
        XCTAssertFalse(policy.finishScan(id: id, family: .luxing))
    }

    func testAnotherDeviceClearsPendingRescan() {
        let id = UUID(), other = UUID()
        var policy = BMSReconnectPolicy()
        policy.disconnected(id: id, family: .luxing)
        XCTAssertEqual(policy.action(id: other, family: .luxing, disconnectAge: 8), .connect)
        XCTAssertFalse(policy.finishScan(id: id, family: .luxing))
    }
}
