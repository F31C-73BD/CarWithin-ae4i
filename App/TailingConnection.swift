// Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingConnection.swift
import Foundation

struct TailingPhoneInfo {
    let package: String
    let versionCode: Int
    let model: String
    let systemVersion: String
    let width: Int
    let height: Int
    let rotation: Int

    func display(mode: Int) -> [String: Any] {
        ["displayRotation": mode == 2 ? 0 : rotation,
         "width": mode == 2 ? min(width, height) : width,
         "height": mode == 2 ? max(width, height) : height,
         "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
    }
}

struct TailingPorts {
    let control: UInt16
    let auxiliary: UInt16
    let video: UInt16
    let announcement: UInt16
    static let ios = TailingPorts(control: 10922, auxiliary: 10711, video: 10710, announcement: 10930)
}

/// 1.6.12：保存仪表在 0x10010 自报的 supportFunction 摘要，供设置页查看。
enum ZeehoCapabilities {
    static let defaultsKey = "zeehoLastCapabilities"

    static func summary(bits: UInt32) -> String {
        let indexes = (0..<32).filter { bits & (1 << UInt32($0)) != 0 }
        let hex = String(bits, radix: 16)
        guard !indexes.isEmpty else { return "0x\(hex)（未置位）" }
        return "0x\(hex)（置位 \(indexes.map(String.init).joined(separator: ","))）"
    }
}

/// 台铃 JPEG 和极核 H.264 共用的 PXC 投屏会话。
final class TailingConnection: @unchecked Sendable {
    private let localIP: String
    private var targetIP: String
    private let profile: TailingDisplayProfile
    private let phone: TailingPhoneInfo
    private let ports: TailingPorts
    private let identityProvider: () throws -> TailingIdentity
    private let onKeyEvent: ((ZeehoKeyEvent) -> Void)?
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var timers: [DispatchSourceTimer] = []
    private var closed = false
    private var closeComplete = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedHUID: Data?
    private var video: TailingSocket?
    private var reverseControl: TailingSocket?
    /// 极核新固件（HUName = ZEEHO-xxxxxx）：按安卓版握手，发 supportFunctionEx，且 0x20000 后只发开始投屏。
    private var zeehoNewFirmware = false
    /// 已发过开始投屏（0x20590）。
    private var zeehoMirrorRequested = false
    /// 仪表已回连辅助通道（10711）。只有这条通道回连才会收到 0x10 媒体配置；
    /// 10922 通了但 10711 不回，是 AE4i 最常见的失败形态。
    private var auxiliaryConnected = false
    /// 收到 0x80000010 后是否已经安排过一次补发开始投屏。
    private var mirrorRetryScheduled = false
    /// 单发开始投屏被「不支持」后，是否已补发完整握手。
    private var zeehoFallbackSent = false
    private var sentH264Prefix = false
    private var mediaStarted = false
    private var mediaSize: InstrumentFrameSize?
    private var isZeeho: Bool { profile.isZeeho }
    private var dashboard: String { profile.isZeeho ? CWL("极核") : CWL("台铃") }

    init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
        self.ports = ports; self.identityProvider = identityProvider; self.onKeyEvent = onKeyEvent; self.log = log
    }

    @discardableResult
    func start() throws -> InstrumentFrameSize {
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()
        if !targetIP.isEmpty, !ReceiverConfiguration.isValidInstrumentTarget(targetIP, local: localIP) {
            if isZeeho {
                log(CWL("[WIFI] 目标 {1} 与当前网段 {2} 不符，改为自动发现", [targetIP, localIP]))
                targetIP = ""
            } else {
                throw TailingError.protocolFailure(CWL("仪表 IP 与本机不在同一网段"))
            }
        }
        var discoveredSocket: TailingSocket?
        if targetIP.isEmpty && isZeeho {
            log("极核正在自动查找仪表 IP，本机 Wi-Fi 地址 \(localIP)")
            let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() },
                verify: { [self] socket in
                    // 协议验真：发 0x70000010，必须回 0x70000011 才算找到仪表。
                    ProtocolTrace.shared.record(direction: "MARK", port: ports.announcement,
                                                 data: Data("10930 发送探测 0x70000010".utf8))
                    guard let body = try? TailingProtocol.json(["phoneType": "iOS", "packageName": phone.package]) else { return false }
                    guard (try? socket.write(TailingProtocol.control(0x70000010, payload: body))) != nil else { return false }
                    guard let reply = try? TailingProtocol.readControl({ try socket.readExactly($0, timeout: 1.5) }) else {
                        ProtocolTrace.shared.record(direction: "MARK", port: ports.announcement,
                                                     data: Data("10930 探测无应答".utf8))
                        return false
                    }
                    let bodyOk: Bool = {
                        guard let dict = try? JSONSerialization.jsonObject(with: reply.payload) as? [String: Any] else { return true }
                        if let status = dict["status"] as? Bool { return status }
                        return true
                    }()
                    let ok = reply.command == 0x70000011 && bodyOk
                    ProtocolTrace.shared.record(direction: "MARK", port: ports.announcement,
                                                 data: Data((ok ? "10930 同意投屏（0x70000011，status 通过）"
                                                               : String(format: "10930 非期望应答 0x%08x（status=%d）", reply.command, bodyOk ? 1 : 0)).utf8))
                    return ok
                })
            targetIP = discovered.address
            discoveredSocket = discovered.socket
            log("极核发现仪表候选地址 \(targetIP)，正在验证 PXC 投屏请求")
        }
        try checkHealth()
        // 先全部监听，再请求仪表反向连接；不使用所有网卡的通配地址。
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.auxiliary, ports.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
        var announcement: TailingSocket
        if let discoveredSocket {
            // 发现阶段已经用 0x70000010/0x70000011 验真过 10930；仪表随后会打开反向端口并关掉 10930。
            // 这里再探测一次会拿到 61，把已经协商成功的会话杀掉，所以直接跳过。
            announcement = discoveredSocket
            log(CWL("极核 10930 已在发现阶段验真，跳过二次探测"))
        } else {
            announcement = try tracked(TailingSocket.create())
            try announcement.connect(localIP: localIP, remoteIP: targetIP, port: ports.announcement)
            var probeAttempt = 0
            while true {
                probeAttempt += 1
                do {
                    try announcement.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
                        "phoneType": "iOS", "packageName": phone.package
                    ])))
                    let reply = try TailingProtocol.readControl { try announcement.readExactly($0, timeout: 4) }
                    guard reply.command == 0x70000011,
                          try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
                        throw TailingError.protocolFailure(CWL("仪表未接受 iOS 投屏请求"))
                    }
                    break
                } catch {
                    // 与春风一致：探测最多试 4 次（仪表刚打开投屏页时可能还没就绪）。
                    guard probeAttempt < 4 else { throw error }
                    log(CWL("投屏探测未成功（第 {1} 次），重试", [String(describing: probeAttempt)]))
                    Thread.sleep(forTimeInterval: 0.5)
                    // 写失败时 10930 已经被仪表关掉，必须在新的 socket 上重试。
                    announcement.close()
                    announcement = try tracked(TailingSocket.create())
                    try announcement.connect(localIP: localIP, remoteIP: targetIP, port: ports.announcement)
                }
            }
        }
        defer { announcement.close() }
        // 正常 20 秒总超时；但极核的失败几乎都是「10922 握手完、10711 一直不回」，
        // 这种情况等 20 秒没有意义：开始投屏发出后 2 秒还没有辅助通道就直接失败，
        // 交给上层重连（1.5.6 实测 10711 成功时都在 0~1 秒内回连）。
        // 极核整段等待也缩到 6 秒：上层会在同一次点击里重连 3 次，不必一次等满 20 秒。
        let deadline = Date().addingTimeInterval(isZeeho ? 6 : 20)
        var mirrorDeadline: Date?
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && !auxiliaryConnected)) {
            var waitUntil = deadline
            if isZeeho, zeehoMirrorRequested, !auxiliaryConnected {
                if mirrorDeadline == nil { mirrorDeadline = Date().addingTimeInterval(2) }
                if let mirrorDeadline, mirrorDeadline < waitUntil { waitUntil = mirrorDeadline }
            }
            if !condition.wait(until: waitUntil) {
                if isZeeho, zeehoMirrorRequested, !auxiliaryConnected {
                    throw TailingError.timeout(CWL("仪表没有回连媒体通道（10711）：请确认仪表已亮屏并停在投屏页，再重新点启动"))
                }
                // 阶段日志：AE8 等仪表在 0x10 之后卡住时，能看出缺哪一步。
                log(CWL("[PXC] 媒体会话未就绪：身份={1} 视频={2} 媒体开始={3} 10711={4} 已请求开始投屏={5}",
                        [signedHUID != nil ? "是" : "否", video != nil ? "是" : "否",
                         mediaStarted ? "是" : "否", auxiliaryConnected ? "是" : "否",
                         zeehoMirrorRequested ? "是" : "否"]))
                throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏"))
            }
        }
        try checkLocked()
        guard let mediaSize else { throw TailingError.protocolFailure("仪表启动了视频但未协商画面尺寸") }
        if isZeeho {
            UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
            log("极核仪表连接地址 \(targetIP)，PXC 握手及媒体协商通过")
        }
        log("\(dashboard) 媒体协商完成，等待仪表逐帧请求")
        return mediaSize
    }

    @discardableResult
    func sendJPEG(_ jpeg: Data) throws -> (pullWait: TimeInterval, writeTime: TimeInterval) {
        let (socket, pullWait) = try readFrameRequest()
        let packet = try TailingProtocol.jpeg(jpeg)
        let writeStarted = ProcessInfo.processInfo.systemUptime
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 JPEG"), error))
        }
        return (pullWait, ProcessInfo.processInfo.systemUptime - writeStarted)
    }

    func waitForH264Request() throws {
        _ = try readFrameRequest()
    }

    // 视频请求与发送由同一个会话任务顺序执行。
    func sendH264(_ accessUnit: Data) throws {
        let socket = try videoSocket()
        let packet = try TailingProtocol.h264(accessUnit, includePrefix: !sentH264Prefix)
        do {
            try socket.write(packet)
            sentH264Prefix = true
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 H.264"), error))
        }
    }

    private func videoSocket() throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard let video else { throw TailingError.closed }
        return video
    }

    private func readFrameRequest() throws -> (TailingSocket, TimeInterval) {
        let socket = try videoSocket()
        let pullStarted = ProcessInfo.processInfo.systemUptime
        let request: TailingProtocol.Auxiliary
        var attempt = 0
        while true {
            do {
                request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: attempt == 0 ? 4 : 2) }
                break
            } catch {
                // 蓝牙放歌会和仪表 Wi-Fi 抢 2.4G，几秒抖动不该让整个投屏消失：
                // 会话仍健康时重试两次，只有确实断了才结束。
                attempt += 1
                try checkHealth()
                if attempt < 3 {
                    log(CWL("仪表拉帧超时，重试 {1}/2（蓝牙放歌或 Wi-Fi 抖动都可能导致）", [String(describing: attempt)]))
                    continue
                }
                throw terminalError(or: TailingError.channel(CWL("等待视频拉帧请求超时（已重试 2 次）"), error))
            }
        }
        let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
        guard request.command == 0x72, request.payload.isEmpty else {
            throw TailingError.protocolFailure(String(format: CWL("视频通道收到 0x%04x（%d 字节），预期空载荷 0x72"),
                                                     Int(request.command), request.payload.count))
        }
        return (socket, pullWait)
    }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    /// 诊断换组/换模式时置 true：close() 不发「停止投屏」通知，仪表停留在上一帧。
    static var suppressStopNotify = false

    func close() {
        condition.lock()
        if closed {
            while !closeComplete { condition.wait() }
            condition.unlock()
            return
        }
        closed = true
        let sockets = resources
        let pendingTimers = timers
        let reverse = failure == nil ? reverseControl : nil
        resources.removeAll(); timers.removeAll()
        condition.broadcast()
        condition.unlock()
        pendingTimers.forEach { $0.cancel() }
        if let reverse, !Self.suppressStopNotify {
            do {
                try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                log(CWL("极核已发送停止投屏通知"))
                // 立即 RST 时仪表可能还没读完这条停止通知，会保留“正在投屏”的旧会话，
                // 下一次就表现为「10922 能连上、10711 不回、没有 0x10」。给仪表 150ms 收尾。
                Thread.sleep(forTimeInterval: 0.15)
            } catch {
                log(CWL("极核停止通知发送失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        sockets.forEach { $0.close() }
        condition.lock()
        closeComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    /// 输入诊断：按字节打印仪表发来的输入帧，用来确认按键/触摸的真实格式。
    private func logInput(_ name: String, _ payload: Data) {
        // 诊断用：完整打印（上限 2KB），JSON 之类还能直接读出内容。
        let limit = 2048
        let head = payload.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
        let text = String(data: payload.prefix(limit), encoding: .utf8)?
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        let extra = (text?.isEmpty == false) ? " | \(text!)" : ""
        StructuredEventLog.shared.record("pxc.rx", [
            "name": name,
            "bytes": payload.count,
            "hex": String(head.prefix(160)),
            "text": String((text ?? "").prefix(200))
        ])
        log("[输入诊断] \(name) \(payload.count) 字节: \(head)\(payload.count > limit ? " …" : "")\(extra)")
    }

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP) { [weak self] rejected in
                    guard let self else { return }
                    self.log(CWL("极核 TCP{1} 收到非目标地址 {2} 的连接，已丢弃（目标 {3}）",
                                 [String(describing: port), rejected, self.targetIP]))
                })
                if isZeeho { log(CWL("极核 TCP{1} 已回连", [String(describing: port)])) }
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        do {
                            if port == ports.auxiliary { try auxiliary(socket) }
                            else { try control(socket) }
                        } catch {
                            let channel = port == ports.auxiliary ? CWL("媒体控制 TCP{1}", [String(describing: port)]) : CWL("会话控制 TCP{1}", [String(describing: port)])
                            fail(TailingError.channel(channel, error))
                        }
                    }
                }
            }
        } catch { fail(error) }
    }

    private func control(_ socket: TailingSocket) throws {
        var reverseStarted = false
        var reportedUnsupported = false
        while true {
            // 连接在两条完整消息之间可以静默，收到半条消息后仍限制读取时间。
            var readingHeader = true
            let request = try TailingProtocol.readControl { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            StructuredEventLog.shared.record("pxc.rx", [
                "opcode": String(format: "0x%08x", request.command),
                "len": request.payload.count
            ])
            switch request.command {
            case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                break
            case 0x10690 where isZeeho, 0x10780 where isZeeho:
                // 极核上报 FTP 速率和运行日志，投屏会话只确认收到。
                break
            case 0x10350 where isZeeho:
                if let event = TailingProtocol.buttonEvent(request.payload) {
                    log("极核把件 code=0x\(String(format: "%04X", event.code)) type=\(event.type)")
                    onKeyEvent?(.pxcButton(code: event.code, type: event.type))
                } else {
                    logInput("极核把件(无法解析)", request.payload)
                }
                break
            case 0x10490 where isZeeho:
                log("极核切回前台 0x10490")
                onKeyEvent?(.switchFront)
                break
            case 0x103a0 where isZeeho:
                // 内容是 FTP 账号密码，事件日志不落原文，只记收到。
                log(CWL("收到 FTP 配置通知 0x103a0（内容已隐藏）"))
                if UserDefaults.standard.bool(forKey: "zeehoExpAckMedia") {
                    try replyControl(socket, request, payload: Data())
                    log(CWL("[EXP] 已显式 ACK 0x103a1"))
                }
                continue
            case 0x10020 where isZeeho:
                logInput(CWL("会话能力 0x00010020"), request.payload)
                if let object = try? TailingProtocol.object(request.payload) {
                    StructuredEventLog.shared.record("pxc.capability", [
                        "keys": object.keys.sorted().joined(separator: ","),
                        "bytes": request.payload.count
                    ])
                }
                if UserDefaults.standard.bool(forKey: "zeehoExpAckMedia") {
                    try replyControl(socket, request, payload: Data())
                    log(CWL("[EXP] 已显式 ACK 0x10021"))
                }
                continue
            case 0x103b0 where isZeeho, 0x10470 where isZeeho, 0x104a0 where isZeeho:
                // AE6 等新表会发这些通知（如 0x10350 {"code":..,"type":..}）：记日志 + 空 ack，不中断会话。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                break
            case 0x103e0 where isZeeho:
                // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                log(CWL("极核收到序列号校验请求，等待仪表继续媒体协商"))
            case 0x10010:
                let object = try TailingProtocol.object(request.payload)
                guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      let huid = object["HUID"] as? String, !huid.isEmpty else {
                    throw TailingError.protocolFailure(CWL("仪表设备资料不完整"))
                }
                if isZeeho && name == "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标报告台铃 TL-DASH-V2，请检查仪表配置"))
                }
                if !isZeeho && name != "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标能力不是已支持的 TL-DASH-V2"))
                }
                if isZeeho, let bits = (object["supportFunction"] as? NSNumber)?.uint32Value {
                    let summary = ZeehoCapabilities.summary(bits: bits)
                    UserDefaults.standard.set(summary, forKey: ZeehoCapabilities.defaultsKey)
                    log(CWL("极核仪表支持功能：{1}", [summary]))
                }
                condition.lock(); let identity = self.identity; condition.unlock()
                guard let identity else { throw TailingError.closed }
                let signature = try identity.sign(huid)
                // 极核新固件（ZEEHO-xxxxxx）用安卓版握手：supportFunctionEx，0x20000 后只发开始投屏。
                let newFirmware = isZeeho && Self.zeehoNewFirmware(name)
                condition.lock(); zeehoNewFirmware = newFirmware; condition.unlock()
                var info: [String: Any] = [
                    "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID,
                    "phoneBrand": "iPhone", "phoneModel": phone.model,
                    "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                    "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                    "pubkey": try identity.publicKey().base64EncodedString(),
                    "encryptedHUID": signature.base64EncodedString(), "bluetoothName": "",
                    "supportH264IFrame": isZeeho, "mirrorRequestReconnect": true
                ]
                if newFirmware, !UserDefaults.standard.bool(forKey: "zeehoExpNoSupportFunctionEx") {
                    info["supportFunctionEx"] = 1_073_741_952
                } else {
                    info["supportFunction"] = 128
                }
                payload = try TailingProtocol.json(info)
                try replyControl(socket, request, payload: payload)
                condition.lock()
                self.huid = huid; signedHUID = signature; condition.broadcast()
                condition.unlock()
                let brand = object["carBrand"] as? String ?? ""
                let model = object["carModel"] as? String ?? ""
                let config = object["carConfig"] as? String ?? ""
                let isTestFixture = [brand, model, config].contains { $0.hasPrefix("test-") }
                log(CWL("仪表报告 HUName={1}，HUID={2}{3}，已回应本机 RSA2048 身份",
                        [String(describing: name.debugDescription),
                         String(describing: huid.debugDescription),
                         isTestFixture ? CWL("（测试仪表）") : ""]))
                continue
            case 0x10450:
                let time = Int64(Date().timeIntervalSince1970 * 1_000)
                payload = try TailingProtocol.json([
                    "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                    "currentTimeZone": TimeZone.current.identifier
                ])
            case 0x80000010:
                // 实测成功/失败都会收到 0x80000010，它本身不代表失败；只在迟迟没有 10711 回连时
                // 补发一次开始投屏（见 scheduleMirrorStartRetry）。
                if !reportedUnsupported {
                    reportedUnsupported = true
                    log(CWL("仪表回了 0x80000010，继续等待媒体协商"))
                }
                scheduleMirrorStartRetry(socket)
                continue
            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                continue // 回应不再回应，避免往返循环。
            default:
                if let acknowledgement = try TailingProtocol.zeehoExtensionReply(to: request, profile: profile) {
                    try socket.write(acknowledgement)
                    log(String(format: "极核扩展通知 0x%08x（%d 字节），已回复 0x%08x 接收确认",
                               request.command, request.payload.count, request.command + 1))
                    continue
                }
                // 车上按键可能从这条通道下来。先记录原始帧，不认识的命令只记日志、不中断会话，
                // 方便确认真实字段格式（诊断用，不改变既有行为）。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                continue
            }
            try replyControl(socket, request, payload: payload)
            if request.command == 0x20000 && !reverseStarted {
                reverseStarted = true
                // 作者参考实现与旧协议一致：先完整握手，再发开始投屏。
                // AE8 MY25 如果在第一步只发 0x20590，会回 0x80000010 并再也不发 0x10。
                try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                if isZeeho { try startZeehoMirror(socket) }
                log(CWL("极核新协议：完整握手后发送开始投屏"))
                startHeartbeat(socket)
            }
        }
    }

    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))
    }

    private func sendControl(_ socket: TailingSocket, command: UInt32, identifier: UInt32,
                             object: [String: Any]) throws {
        try socket.write(TailingProtocol.control(command, identifier: identifier, payload: TailingProtocol.json(object)))
    }

    private func startZeehoMirror(_ socket: TailingSocket) throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard reverseControl == nil else { return }
        try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
        reverseControl = socket
        zeehoMirrorRequested = true
        log(CWL("极核已发送开始投屏通知"))
        condition.broadcast()
    }

    /// 仪表回了 0x80000010（不支持某条控制消息）但 0.9 秒内仍没有回连 10711：
    /// 说明这次“开始投屏”没有被仪表接受，补发一次开始投屏再观察。
    /// 只在未回连辅助通道时触发一次，避免和状态机互相抢。
    private func scheduleMirrorStartRetry(_ socket: TailingSocket) {
        guard isZeeho else { return }
        condition.lock()
        let needed = !auxiliaryConnected && !mirrorRetryScheduled && !closed && failure == nil
        if needed { mirrorRetryScheduled = true }
        condition.unlock()
        guard needed else { return }
        let singleStartExperiment = UserDefaults.standard.bool(forKey: "zeehoExpSingleStart")
        let delay: TimeInterval = singleStartExperiment ? 2.0 : 0.9
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [weak self, weak socket] in
            guard let self, let socket else { return }
            self.condition.lock()
            let stillNeeded = !self.auxiliaryConnected && !self.closed && self.failure == nil
            self.mirrorRetryScheduled = false
            self.condition.unlock()
            guard stillNeeded else { return }
            self.log(singleStartExperiment
                     ? CWL("[EXP] 2 秒内没有媒体回连，只补发一次开始投屏")
                     : CWL("0.9 秒内没有收到媒体通道回连，补发一次开始投屏"))
            do {
                try self.sendMirrorControl(socket, start: true, identifier: 6_001, timeout: 0.25)
            } catch {
                self.log(CWL("补发开始投屏失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
    }

    /// 投屏保持：重发一次「开始投屏」，把仪表从主页/熄屏状态拉回投屏页。
    /// 幂等动作，失败只记日志，不影响当前推流。
    func reassertMirror(reason: String) {
        guard isZeeho else { return }
        condition.lock()
        guard let socket = reverseControl, !closed else { condition.unlock(); return }
        condition.unlock()
        do {
            try sendMirrorControl(socket, start: true, identifier: 6_101, timeout: 0.5)
            let line = CWL("[KEEP] 重发开始投屏（{1}）", [reason])
            log(line)
            ProtocolTrace.shared.record(direction: "MARK", port: 0, data: Data(line.utf8))
        } catch {
            log(CWL("[KEEP] 重发开始投屏失败：{1}", [String(describing: error.localizedDescription)]))
        }
    }

    /// 只读探测：给仪表发几个候选查询命令，回包由控制通道日志记录（不改变投屏状态）。
    func probeControlCommands() {
        guard isZeeho else { return }
        condition.lock()
        guard let socket = reverseControl, !closed else {
            condition.unlock()
            log(CWL("[PXC-PROBE] 控制通道未连接，先启动投屏再探测"))
            return
        }
        condition.unlock()
        for command in [UInt32(0x10020), 0x103a0, 0x10490, 0x20000] {
            do {
                let frame = try TailingProtocol.control(command, identifier: 6_500)
                try socket.write(frame)
                log(String(format: "[PXC-PROBE] 已发送 0x%08x（空载荷）", command))
            } catch {
                log(CWL("[PXC-PROBE] 发送 0x{1} 失败：{2}",
                        [String(command, radix: 16), String(describing: error.localizedDescription)]))
            }
        }
    }

    private func sendMirrorControl(_ socket: TailingSocket, start: Bool, identifier: UInt32,
                                   timeout: TimeInterval) throws {
        let payload = try TailingProtocol.json(["control": start ? 1 : 0])
        try socket.write(TailingProtocol.control(0x20590, identifier: identifier, payload: payload), timeout: timeout)
    }

    private func startHeartbeat(_ socket: TailingSocket) {
        // iOS 成功抓包中同屏状态只在启动时发送，反向连接随后用 0x70000000 保活。
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hanlin.ninebotpro.tailing.status"))
        var identifier: UInt32 = isZeeho ? 7 : 6
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            do {
                try socket.write(TailingProtocol.control(0x70000000, identifier: identifier))
                identifier &+= 1
            } catch { self.fail(TailingError.channel(CWL("发送会话保活"), error)) }
        }
        condition.lock()
        let stopped = closed
        if !stopped { timers.append(timer) }
        // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
        timer.resume()
        if stopped { timer.cancel() }
        condition.unlock()
    }

    private var loggedCommands = Set<UInt32>()

    private func auxiliary(_ socket: TailingSocket) throws {
        condition.lock()
        auxiliaryConnected = true
        condition.broadcast()
        condition.unlock()
        while true {
            // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
            var readingHeader = true
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            let response: UInt16
            // 控制消息时间线：每条命令首次出现记一条，0x103b0（通道注册）每次完整打印，
            // 方便对照“仪表什么时候断开、最后一条消息是什么”。
            if loggedCommands.insert(UInt32(request.command)).inserted {
                log(String(format: "[控制] 0x%08x %d 字节（首次）", UInt32(request.command), request.payload.count))
            }
            if UInt32(request.command) == 0x103b0 {
                logInput(String(format: "通道注册 0x%08x", request.command), request.payload)
            }
            switch request.command {
            case 0x10:
                guard request.payload.count >= 32 else {
                    throw TailingError.protocolFailure(CWL("媒体配置载荷不足 32 字节"))
                }
                // 诊断：打印原始字节（前 64 字节）并解析仪表上报的 fps / 编码字段。
                // 注意：这里的 ≥32 字节是媒体身份回显（签名在 offset 32），不能像春风那样放宽到 4。
                let rawHex = request.payload.prefix(64).map { String(format: "%02x", $0) }.joined()
                let reportedFPS = request.payload.count >= 8 ? request.payload.uint32LE(4) : 0
                let reportedEncoder = request.payload.count >= 12 ? request.payload.uint32LE(8) : 0
                log(CWL("媒体配置 长度={1} 上报fps={2} 编码字段={3} 原始字节={4}",
                        [String(describing: request.payload.count), String(describing: reportedFPS),
                         String(describing: reportedEncoder), rawHex]))
                let reported = InstrumentFrameSize(width: Int(request.payload.uint16LE(0)),
                                                   height: Int(request.payload.uint16LE(2)))
                guard let size = profile.outputSize(for: reported) else {
                    throw TailingError.protocolFailure("仪表媒体尺寸 \(reported) 与 \(dashboard) 配置不符")
                }
                let deadline = Date().addingTimeInterval(5)
                condition.lock()
                while signedHUID == nil && !closed {
                    if !condition.wait(until: deadline) { break }
                }
                let signature = signedHUID, huid = self.huid, identity = self.identity
                condition.unlock()
                guard let signature, let huid, let identity,
                      let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                      echoed == signature else { throw TailingError.protocolFailure(CWL("媒体身份回显不匹配")) }
                try identity.verify(echoed, huid: huid)
                condition.lock()
                if mediaStarted, mediaSize != size {
                    condition.unlock()
                    throw TailingError.protocolFailure("仪表已改为 \(size)，请重新连接以切换编码尺寸")
                }
                mediaSize = size
                condition.unlock()
                // 回退：0x11 保持 8 字节（encoder + width + height）。
                // 之前照抄春风加 ext 字节属于未验证的协议改动，先撤回。
                payload = TailingProtocol.mediaConfiguration(size: size, h264: isZeeho && !ReceiverConfiguration.zeehoJPEGActive)
                response = 0x11
                log("媒体身份回显校验通过，仪表报告 \(reported)，回应 \(isZeeho && !ReceiverConfiguration.zeehoJPEGActive ? "H.264" : "JPEG") / \(size)")
            case 0x70:
                condition.lock(); let ready = mediaSize != nil; condition.unlock()
                guard ready else { throw TailingError.protocolFailure(CWL("仪表在配置完成前请求媒体启动")) }
                try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                continue
            case 0x40: response = 0x41
            case 0x30:
                response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
            case 0x60:
                response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
            case 0x20:
                // 仪表屏按键（0x0412 主页 / 0x0414 返回）：解析后注入 CarPlay HID。
                if let key = TailingProtocol.screenKeyValue(request.payload) {
                    onKeyEvent?(.systemKey(keyValue: key))
                }
                logInput("媒体按键 0x20", request.payload)
                continue
            default:
                response = 0x7f02
                logInput(String(format: "媒体控制 0x%04x", request.command), request.payload)
            }
            try socket.write(TailingProtocol.auxiliary(response, token: request.token, payload: payload))
        }
    }

    /// 极核新固件：HUName 形如 `ZEEHO-` + 6 位十六进制（安卓版支持的那类表）。
    static func zeehoNewFirmware(_ name: String) -> Bool {
        name.range(of: "^(ZEEHO-[A-Fa-f0-9]{6}|CFDL[0-9]{2}-[A-Fa-f0-9]{4})$", options: .regularExpression) != nil
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail {
            log(CWL("仪表连接失败：{1}", [String(describing: error.localizedDescription)]))
            close()
        }
    }
}
