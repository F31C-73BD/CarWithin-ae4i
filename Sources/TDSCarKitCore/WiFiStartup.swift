// SPDX-License-Identifier: GPL-3.0-or-later
// 1.6.21：本机 CarPlay 启动、恢复时的 Wi-Fi 地址状态机。主线程串行使用。
import Foundation

/// One instance belongs to one wait or one post-start address-monitor attempt.
/// A cancelled, completed or expired attempt cannot signal startup again.
final class WiFiStartup {
    enum Step: Equatable { case wait, ready, expired, finished }
    private var candidate: String?
    private var samples = 0
    private var remaining: Int
    private let started: Double
    private let initialAddress: String?
    private var lostAddress = false
    private var finished = false

    init(now: Double, vehicle: Bool, monitoring initialAddress: String? = nil) {
        started = now
        self.initialAddress = initialAddress
        // 调用方每 0.5 秒采样一次；按确认单换算成实际等待 60/120 秒，启动后监视 90 秒。
        remaining = initialAddress == nil ? (vehicle ? 240 : 120) : 180
    }

    func cancel() { finished = true }

    /// The app may be suspended before the next polling tick.
    func pause() {
        candidate = nil
        samples = 0
    }

    func sample(now: Double, active: Bool, address: String?) -> Step {
        guard !finished else { return .finished }
        guard now - started < 300 else { finished = true; return .expired }
        if !Self.usable(address) { lostAddress = true }
        guard active else { pause(); return .wait }
        if let address, Self.usable(address), address != initialAddress || lostAddress {
            if candidate != address { pause(); candidate = address }
            samples += 1
            if samples >= (initialAddress == nil ? 2 : 3) {
                finished = true
                return .ready
            }
        } else {
            pause()
        }
        remaining -= 1
        if remaining == 0 { finished = true; return .expired }
        return .wait
    }

    private static func usable(_ address: String?) -> Bool {
        guard let address else { return false }
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let first = UInt8(parts[0]), first > 0, first < 224, first != 127,
              parts.allSatisfy({ part in UInt8(part).map { String($0) == part } == true }) else { return false }
        return first != 169 || UInt8(parts[1]) != 254
    }
}

//// On cancellation DHCP may not yet have assigned an endpoint to suppress.
//// Transfer the stop to the first endpoint on this output, then let normal
//// per-endpoint suppression handle future ticks.
struct WiFiPendingStop {
    private var output: Int?

    mutating func cancelWait(on output: Int) { self.output = output }
    mutating func reset() { output = nil }
    mutating func consume(on current: Int, hasEndpoint: Bool) -> Bool {
        guard let output else { return false }
        guard output == current else { reset(); return false }
        guard hasEndpoint else { return false }
        reset()
        return true
    }
}

// Track the usable address separately from the startup attempt. A first DHCP
// address can be followed by a different address on the same subnet.
struct WiFiStartupStability {
    private var address: String?
    private var since: Double?
    private(set) var lastChange: Double?

    mutating func invalidate() {
        address = nil
        since = nil
    }

    mutating func stableAddress(_ address: String?, now: Double) -> String? {
        if self.address != address || since == nil {
            self.address = address
            since = now
            lastChange = now
        }
        guard let address, let since, now - since >= 3 else { return nil }
        return address
    }
}
