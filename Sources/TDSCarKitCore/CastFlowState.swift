import Foundation

/// 投屏生命周期状态机：把「预检 / 启动 / 投屏中 / 恢复 / 等待」收成单一 owner。
/// 目的：不再用散落的布尔标志互相打架；异步回调带 token，过期回调直接丢弃。
public enum CastPhase: String, Equatable, Sendable {
    case idle
    case preflight
    case starting
    case streaming
    case recovering
    case waiting
    case failed
}

public struct CastAttemptToken: Equatable, Sendable {
    public let raw: UUID
}

public struct CastTransition: Equatable, Sendable {
    public let from: CastPhase
    public let to: CastPhase
    public let reason: String
}

public final class CastFlowState {
    public private(set) var phase: CastPhase = .idle
    public private(set) var attempt: Int = 0
    private var currentToken = UUID()

    public init() {}

    public var token: CastAttemptToken { CastAttemptToken(raw: currentToken) }

    /// 开始一次启动；只有在 idle / failed / waiting 接受。
    @discardableResult
    public func start(reason: String) -> CastTransition? {
        guard phase == .idle || phase == .failed || phase == .waiting else { return nil }
        attempt = 1
        currentToken = UUID()
        return move(to: .preflight, reason: reason)
    }

    /// 预检通过，进入启动阶段。
    @discardableResult
    public func preflightPassed(reason: String) -> CastTransition? {
        guard phase == .preflight else { return nil }
        return move(to: .starting, reason: reason)
    }

    /// 预检失败：还有重试机会留在 preflight，否则 failed。
    @discardableResult
    public func preflightFailed(reason: String, retryLeft: Bool) -> CastTransition? {
        guard phase == .preflight else { return nil }
        if retryLeft { return move(to: .preflight, reason: reason + "（重试）") }
        return move(to: .failed, reason: reason)
    }

    /// 输出链路建立，进入投屏中。
    @discardableResult
    public func connected(reason: String) -> CastTransition? {
        guard phase == .starting else { return nil }
        return move(to: .streaming, reason: reason)
    }

    /// 投屏中断，进入恢复。
    @discardableResult
    public func linkLost(reason: String) -> CastTransition? {
        guard phase == .streaming else { return nil }
        return move(to: .recovering, reason: reason)
    }

    /// 进入等待（例如蓝牙断开、用户离开仪表网络）。
    @discardableResult
    public func wait(reason: String) -> CastTransition? {
        guard phase == .streaming || phase == .starting else { return nil }
        return move(to: .waiting, reason: reason)
    }

    /// 重连一次：token 更换，旧回调作废；超过上限直接 failed。
    @discardableResult
    public func retry(maxAttempts: Int, reason: String) -> CastTransition? {
        guard phase == .recovering || phase == .waiting else { return nil }
        guard attempt < maxAttempts else {
            return move(to: .failed, reason: reason + "（重试用尽）")
        }
        attempt += 1
        currentToken = UUID()
        return move(to: .preflight, reason: reason)
    }

    /// 停止：任何状态都回到 idle，并让旧 token 失效。
    @discardableResult
    public func stop(reason: String) -> CastTransition? {
        guard phase != .idle else { return nil }
        attempt = 0
        currentToken = UUID()
        return move(to: .idle, reason: reason)
    }

    /// 异步回调先验 token，过期直接忽略。
    public func isCurrent(_ token: CastAttemptToken) -> Bool {
        token.raw == currentToken
    }

    private func move(to next: CastPhase, reason: String) -> CastTransition {
        let transition = CastTransition(from: phase, to: next, reason: reason)
        phase = next
        return transition
    }
}
