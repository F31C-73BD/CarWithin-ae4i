import XCTest
@testable import TDSCarKitCore

final class CastFlowStateTests: XCTestCase {
    func testStartFromIdle() {
        let flow = CastFlowState()
        let transition = flow.start(reason: "启动")
        XCTAssertEqual(transition?.from, .idle)
        XCTAssertEqual(flow.phase, .preflight)
        XCTAssertEqual(flow.attempt, 1)
    }

    func testStartIgnoredWhileStreaming() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightPassed(reason: "预检通过")
        _ = flow.connected(reason: "已出画")
        XCTAssertNil(flow.start(reason: "重复启动"))
        XCTAssertEqual(flow.phase, .streaming)
    }

    func testNormalLifecycle() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightPassed(reason: "预检通过")
        XCTAssertEqual(flow.phase, .starting)
        _ = flow.connected(reason: "已出画")
        XCTAssertEqual(flow.phase, .streaming)
        _ = flow.linkLost(reason: "断开")
        XCTAssertEqual(flow.phase, .recovering)
    }

    func testRetryBumpsAttemptAndInvalidatesOldToken() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        let first = flow.token
        _ = flow.preflightPassed(reason: "预检通过")
        _ = flow.connected(reason: "已出画")
        _ = flow.linkLost(reason: "断开")
        _ = flow.retry(maxAttempts: 3, reason: "重连")
        XCTAssertEqual(flow.attempt, 2)
        XCTAssertEqual(flow.phase, .preflight)
        XCTAssertFalse(flow.isCurrent(first))
        XCTAssertTrue(flow.isCurrent(flow.token))
    }

    func testRetryExhaustedGoesFailed() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightPassed(reason: "预检通过")
        _ = flow.connected(reason: "已出画")
        _ = flow.linkLost(reason: "断开")
        _ = flow.retry(maxAttempts: 1, reason: "重连")
        XCTAssertEqual(flow.phase, .failed)
        XCTAssertEqual(flow.attempt, 1)
    }

    func testStopResetsEverything() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightPassed(reason: "预检通过")
        _ = flow.connected(reason: "已出画")
        _ = flow.stop(reason: "手动停止")
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertEqual(flow.attempt, 0)
        XCTAssertNil(flow.stop(reason: "重复停止"))
    }

    func testPreflightFailureKeepsPhaseWhenRetryLeft() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightFailed(reason: "探测失败", retryLeft: true)
        XCTAssertEqual(flow.phase, .preflight)
        _ = flow.preflightFailed(reason: "探测失败", retryLeft: false)
        XCTAssertEqual(flow.phase, .failed)
    }

    func testRestartAfterFailedResetsAttempt() {
        let flow = CastFlowState()
        _ = flow.start(reason: "启动")
        _ = flow.preflightFailed(reason: "探测失败", retryLeft: false)
        XCTAssertEqual(flow.phase, .failed)
        _ = flow.start(reason: "重新启动")
        XCTAssertEqual(flow.phase, .preflight)
        XCTAssertEqual(flow.attempt, 1)
    }
}
