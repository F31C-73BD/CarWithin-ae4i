import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// 极核仪表在仪表 Wi-Fi 上通过 Bonjour 公告的 `_EasyConn._tcp` 服务。
struct ZeehoDiscoveredDash: Equatable {
    let serviceName: String
    let host: String
    let port: Int
    let md5HUID: String?
    let pxcVersion: String?
    let model: String?

    var summary: String {
        var parts: [String] = [host]
        if port > 0 { parts[0] += ":\(port)" }
        if let md5HUID, !md5HUID.isEmpty { parts.append("HUID \(md5HUID.prefix(8))…") }
        if let pxcVersion, !pxcVersion.isEmpty { parts.append("PXC \(pxcVersion)") }
        if let model, !model.isEmpty { parts.append(model) }
        return parts.joined(separator: " · ")
    }
}

/// 1.6.12：只用于手动扫描展示；不改变自动查找、连接或重连流程。
final class ZeehoDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    static let shared = ZeehoDiscovery()

    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var resolved: [ZeehoDiscoveredDash] = []
    private var completion: (([ZeehoDiscoveredDash]) -> Void)?
    private var timeoutTimer: Timer?

    private(set) var isRunning = false

    func start(timeout: TimeInterval = 4,
               completion: @escaping ([ZeehoDiscoveredDash]) -> Void) {
        stop()
        self.completion = completion
        resolved = []
        services = []
        isRunning = true
        browser.delegate = self
        browser.schedule(in: .current, forMode: .common)
        browser.searchForServices(ofType: "_EasyConn._tcp.", inDomain: "local.")
        timeoutTimer = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            self?.finish()
        }
        if let timeoutTimer { RunLoop.current.add(timeoutTimer, forMode: .common) }
    }

    func stop() {
        browser.delegate = nil
        if isRunning { browser.stop() }
        services.forEach { $0.delegate = nil; $0.stop() }
        services = []
        timeoutTimer?.invalidate()
        timeoutTimer = nil
        isRunning = false
        completion = nil
    }

    private func finish() {
        guard isRunning else { return }
        let result = resolved
        let callback = completion
        stop()
        callback?(result)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard isRunning, services.count < 64 else { return }
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 2)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        resolved.removeAll { $0.serviceName == service.name }
        services.removeAll { $0 === service }
    }

    func netServiceBrowserDidStopSearch(_ browser: NetServiceBrowser) {
        finish()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        finish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard isRunning, services.contains(where: { $0 === sender }),
              let host = Self.ipv4Address(of: sender) else { return }
        let txt = Self.txt(of: sender)
        let item = ZeehoDiscoveredDash(
            serviceName: sender.name,
            host: host,
            port: sender.port,
            md5HUID: txt["md5HUID"] ?? txt["huid"] ?? txt["md5huid"],
            pxcVersion: txt["pxcVersion"] ?? txt["pxcversion"],
            model: txt["model"] ?? txt["carType"] ?? txt["name"]
        )
        if let index = resolved.firstIndex(where: { $0.host == item.host && $0.port == item.port }) {
            resolved[index] = item
        } else {
            resolved.append(item)
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {}

    private static func ipv4Address(of service: NetService) -> String? {
        guard let addresses = service.addresses else { return nil }
        for data in addresses {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = data.withUnsafeBytes { buffer -> Int32 in
                guard buffer.count >= MemoryLayout<sockaddr_in>.size,
                      let base = buffer.baseAddress else { return -1 }
                let address = base.assumingMemoryBound(to: sockaddr.self)
                guard address.pointee.sa_family == sa_family_t(AF_INET) else { return -1 }
                return getnameinfo(address, socklen_t(buffer.count),
                                   &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
            guard ok == 0 else { continue }
            let text = String(cString: host)
            if !text.isEmpty, !text.hasPrefix("127.") { return text }
        }
        return nil
    }

    private static func txt(of service: NetService) -> [String: String] {
        guard let data = service.txtRecordData() else { return [:] }
        let raw = NetService.dictionary(fromTXTRecord: data)
        var result: [String: String] = [:]
        for (key, value) in raw {
            result[key] = String(data: value, encoding: .utf8)
        }
        return result
    }
}

enum TailingDiscovery {
    static let savedAddressKey = "zeehoLastDiscoveredAddress"

    static func candidates(localIP: String, netmask: String, previousIP: String?) -> [String] {
        guard let ip = number(localIP), let mask = number(netmask), mask > 0,
              mask != UInt32.max else { return [] }
        let hostMask = ~mask
        guard hostMask & (hostMask + 1) == 0 else { return [] }
        let network = ip & mask, broadcast = network | hostMask
        let scanMask = max(mask, 0xffff_ff00)
        let scanNetwork = ip & scanMask, scanBroadcast = scanNetwork | ~scanMask
        let first = hostMask == 1 ? network : network + 1
        let last = hostMask == 1 ? broadcast : broadcast - 1
        var addresses: [UInt32] = []
        var seen = Set<UInt32>()
        func add(_ candidate: UInt32) {
            guard candidate >= first, candidate <= last, candidate != ip,
                  seen.insert(candidate).inserted else { return }
            addresses.append(candidate)
        }
        if let previousIP, let previous = number(previousIP) { add(previous) }
        add(first)
        add(scanNetwork + 1)
        if scanBroadcast > scanNetwork { add(scanBroadcast - 1) }
        add(last)
        let scanFirst = hostMask == 1 ? scanNetwork : scanNetwork + 1
        let scanLast = hostMask == 1 ? scanBroadcast : scanBroadcast - 1
        if scanFirst <= scanLast {
            for candidate in scanFirst...scanLast { add(candidate) }
        }
        return addresses.map(text)
    }

    private static func number(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private static func text(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)"
    }

    #if canImport(Darwin)
    private static func netmask(localIP: String) -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let mask = entry.pointee.ifa_netmask,
                  entry.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard text(ip) == localIP else { continue }
            return mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                text(UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
            }
        }
        return nil
    }

    /// 只让同一网段、同一公告端口且带极核身份线索的服务进入手动列表。
    static func matchingDashes(_ dashes: [ZeehoDiscoveredDash], localIP: String,
                               mask: String, port: UInt16) -> [ZeehoDiscoveredDash] {
        dashes.filter { dash in
            guard dash.port == Int(port), dash.host != localIP,
                  (dash.md5HUID?.isEmpty == false && dash.pxcVersion?.isEmpty == false) ||
                  dash.model?.uppercased().contains("ZEEHO") == true ||
                  dash.serviceName.uppercased().contains("ZEEHO") else { return false }
            return candidates(localIP: localIP, netmask: mask, previousIP: dash.host).first == dash.host
        }
    }

    static func localDashes(_ dashes: [ZeehoDiscoveredDash], localIP: String,
                            port: UInt16) -> [ZeehoDiscoveredDash] {
        guard let mask = netmask(localIP: localIP) else { return [] }
        return matchingDashes(dashes, localIP: localIP, mask: mask, port: port)
    }

    static func connect(localIP: String, port: UInt16,
                        track: @escaping (TailingSocket) throws -> TailingSocket,
                        check: @escaping () throws -> Void,
                        verify: ((TailingSocket) -> Bool)? = nil) throws -> (address: String, socket: TailingSocket) {
        guard let mask = netmask(localIP: localIP) else {
            throw TailingError.protocolFailure("无法读取当前 Wi-Fi 子网，请连接仪表 Wi-Fi，或关闭自动查找并填写仪表 IP")
        }
        let addresses = candidates(localIP: localIP, netmask: mask,
                                   previousIP: UserDefaults.standard.string(forKey: savedAddressKey))
        // 快路径：上次地址 / 网关 .1 先单独试，命中就不做整段扫描。
        // （AE4 Pro 日志里整段扫描要 28 秒，仪表明明就在 .1。）
        for address in addresses.prefix(3) {
            try check()
            var socket: TailingSocket?
            do {
                let next = try track(TailingSocket.create())
                socket = next
                try next.connect(localIP: localIP, remoteIP: address, port: port, timeout: 0.5)
                if let verify, !verify(next) { next.close(); continue }
                UserDefaults.standard.set(address, forKey: savedAddressKey)
                return (address, next)
            } catch { socket?.close() }
        }
        // Unicast TCP avoids relying on a multicast entitlement for discovery.
        // 仪表刚打开投屏、或热点刚连上时可能还没开始应答，多扫几轮（每轮约 0.5-1 秒，合计约 3 秒）。
        for round in 1...4 {
        for start in stride(from: 0, to: addresses.count, by: 16) {
            try check()
            let results = Connections()
            let group = DispatchGroup()
            for address in addresses[start..<min(start + 16, addresses.count)] {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    var socket: TailingSocket?
                    do {
                        try check()
                        let next = try track(TailingSocket.create())
                        socket = next
                        try next.connect(localIP: localIP, remoteIP: address, port: port, timeout: 0.4)
                        try check()
                        // 协议验真：开着的端口不代表是 PXC 仪表，必须回 0x70000011 才算。
                        if let verify, !verify(next) {
                            next.close()
                            return
                        }
                        results.add(address: address, socket: next)
                    } catch { socket?.close() }
                }
            }
            group.wait()
            let connected = results.take()
            do { try check() }
            catch { connected.forEach { $0.socket.close() }; throw error }
            for address in addresses[start..<min(start + 16, addresses.count)] {
                if let selected = connected.first(where: { $0.address == address }) {
                    connected.filter { $0.address != address }.forEach { $0.socket.close() }
                    return selected
                }
            }
        }
        if round < 4 { try check(); Thread.sleep(forTimeInterval: 0.7) }
        }
        throw TailingError.timeout("自动查找未发现仪表，请确认已连接仪表 Wi-Fi 并开启 MotoPlay 投屏，或关闭自动查找后填写仪表 IP")
    }

    private final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(address: String, socket: TailingSocket)] = []

        func add(address: String, socket: TailingSocket) {
            lock.lock(); defer { lock.unlock() }
            values.append((address, socket))
        }

        func take() -> [(address: String, socket: TailingSocket)] {
            lock.lock(); defer { lock.unlock() }
            let result = values
            values.removeAll()
            return result
        }
    }
    #endif
}
