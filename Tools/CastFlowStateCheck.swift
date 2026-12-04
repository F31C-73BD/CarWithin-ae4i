import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
        exit(1)
    }
}

@main
struct CastFlowStateCheck {
    static func main() {
        // 正常生命周期
        let normal = CastFlowState()
        expect(normal.start(reason: "start") != nil, "start from idle")
        expect(normal.phase == .preflight && normal.attempt == 1, "preflight/attempt")
        expect(normal.preflightPassed(reason: "ok") != nil, "preflight passed")
        expect(normal.connected(reason: "stream") != nil, "connected")
        expect(normal.phase == .streaming, "streaming")
        expect(normal.linkLost(reason: "lost") != nil, "link lost")
        expect(normal.phase == .recovering, "recovering")

        // 重复启动被忽略
        expect(normal.start(reason: "dup") == nil, "duplicate start ignored")

        // 重试 token 失效与次数
        let firstToken = normal.token
        expect(normal.retry(maxAttempts: 3, reason: "retry") != nil, "retry")
        expect(normal.attempt == 2 && normal.phase == .preflight, "retry attempt")
        expect(!normal.isCurrent(firstToken), "old token invalid")
        expect(normal.isCurrent(normal.token), "new token valid")

        // 重试上限
        let exhausted = CastFlowState()
        _ = exhausted.start(reason: "s")
        _ = exhausted.preflightPassed(reason: "p")
        _ = exhausted.connected(reason: "c")
        _ = exhausted.linkLost(reason: "l")
        _ = exhausted.retry(maxAttempts: 1, reason: "r")
        expect(exhausted.phase == .failed, "retry exhausted")

        // 停止归零
        let stopped = CastFlowState()
        _ = stopped.start(reason: "s")
        _ = stopped.preflightPassed(reason: "p")
        _ = stopped.connected(reason: "c")
        _ = stopped.stop(reason: "stop")
        expect(stopped.phase == .idle && stopped.attempt == 0, "stop resets")

        // 预检失败与重试
        let probe = CastFlowState()
        _ = probe.start(reason: "s")
        _ = probe.preflightFailed(reason: "fail", retryLeft: true)
        expect(probe.phase == .preflight, "probe retry stays")
        _ = probe.preflightFailed(reason: "fail", retryLeft: false)
        expect(probe.phase == .failed, "probe failed")

        // 失败后重新开始
        _ = probe.start(reason: "again")
        expect(probe.phase == .preflight && probe.attempt == 1, "restart resets")

        print("CastFlowStateCheck passed")
    }
}
