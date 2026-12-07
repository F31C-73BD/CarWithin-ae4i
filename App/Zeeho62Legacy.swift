// SPDX-License-Identifier: GPL-3.0-or-later
import CoreImage
import Foundation
import VideoToolbox

// Original CarWithin v1.0.3 6.2-inch stack, isolated from SE+ adaptations.
// Explicit adapters: IP discovery and AE6 1024×484 media/encoder negotiation.
enum Zeeho62Legacy {
    /// 诊断换组/换模式时置 true：close() 不发「停止投屏」通知，仪表停留在上一帧。
    static var suppressStopNotify = false
    // BEGIN ORIGINAL62 output
    /// Runs codecs and UDP writes off the CarPlay receive queue.
    final class ZeehoOutput {
        static let width = 1024
        static let height = 480
        static let fps = 25

        private let queue = DispatchQueue(label: "CarWithin.zeeho", qos: .userInitiated)
        private var session: Session?
        private var bmsImage: CGImage?
        private var bmsConfiguration = ANTBMSCardConfiguration()
        private var diagnosticPage: ZeehoDiagnosticPage?

        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            bmsImage = image; bmsConfiguration = configuration
            let current = session
            queue.async { current?.setBMSOverlay(image, configuration: configuration) }
        }

        deinit { stop() }

        func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, testPattern: Bool = false,
                   testLabel: String? = nil, intro: Bool = false, diagnosticPage: ZeehoDiagnosticPage? = nil,
                   onState: @escaping (String) -> Void,
                   onLog: @escaping (String) -> Void, onFrameSent: (() -> Void)? = nil,
                   requestKeyframe: @escaping () -> Void) {
            stop()
            self.diagnosticPage = diagnosticPage
            let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress, phone: phone,
                               testPattern: testPattern, testLabel: testLabel, intro: intro,
                               diagnosticPage: diagnosticPage,
                               onState: onState, onLog: onLog, onFrameSent: onFrameSent,
                               requestKeyframe: requestKeyframe)
            session = next
            queue.sync { next.setBMSOverlay(bmsImage, configuration: bmsConfiguration) }
            next.start()
        }

        func setDiagnosticPage(_ page: ZeehoDiagnosticPage?) {
            diagnosticPage = page
            queue.async { [weak self] in self?.session?.setDiagnosticPage(page) }
        }

        func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
            guard codec == .h264 else { return }
            session?.append(data, keyframe: keyframe)
        }

        func stop() {
            guard let previous = session else { return }
            session = nil
            previous.cancel()
            queue.async { previous.close() }
        }

        private final class Session: @unchecked Sendable {
            let queue: DispatchQueue
            let onState: (String) -> Void
            let onLog: (String) -> Void
            let requestKeyframe: () -> Void
            private let lock = NSLock()
            private var cancelled = false
            private var acceptingFrames = true
            private var queued = 0
            private var skipping = false
            private var decoded: CVPixelBuffer?
            private var decodeError: Error?
            private var encoded: Result<H264EncodedFrame, Error>?

            private let connection: TailingConnection
            private var decoder: TailingH264Decoder?
            private var encoder: H264Encoder?
            private var parameters = VideoParameterSets(codec: .h264)
            private var waitingForIDR = true
            private var latest: CVPixelBuffer?
            /// 测试投屏：不依赖 CarPlay 画面，直接用生成的测试画面。
            private let testPattern: Bool
            private let testLabel: String?
            private let intro: Bool
            private var introSource: ZeehoIntroSource?
            private var introStartedAt = ProcessInfo.processInfo.systemUptime
            private let testCanvas = TestPatternCanvas()
            /// 诊断页：优先级高于测试图，旧协议也走同一套 9 宫格/黑底页。
            private var diagnosticPage: ZeehoDiagnosticPage?
            private let diagnosticCanvas = ZeehoDiagnosticCanvas()
            private let onFrameSent: (() -> Void)?
            private var bmsOverlay: CIImage?
            private var bmsConfiguration = ANTBMSCardConfiguration()

            func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
                bmsOverlay = image.map { CIImage(cgImage: $0) }
                bmsConfiguration = configuration
            }

            private lazy var compositor = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
            private var fresh = false
            private let origin = ProcessInfo.processInfo.systemUptime
            private var lastFrame = -Double.infinity
            private var lastKeyframe = -Double.infinity
            private var lastCodecFailure = -Double.infinity
            private var nextHeartbeat = 0.0
            private var counter: UInt32 = 0
            private var lastReply: Double?
            private var sentPicture = false
            private var status = ""

            init(queue: DispatchQueue, localAddress: String, targetAddress: String, phone: TailingPhoneInfo,
                 testPattern: Bool = false, testLabel: String? = nil, intro: Bool = false,
                 diagnosticPage: ZeehoDiagnosticPage? = nil,
                 onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
                 onFrameSent: (() -> Void)? = nil,
                 requestKeyframe: @escaping () -> Void) {
                self.queue = queue
                self.testPattern = testPattern
                self.testLabel = testLabel
                self.intro = intro
                self.diagnosticPage = diagnosticPage
                self.onFrameSent = onFrameSent
                self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                    profile: .zeeho62, phone: phone, log: onLog)
                self.onState = onState
                self.onLog = onLog
                self.requestKeyframe = requestKeyframe
            }

            func setDiagnosticPage(_ page: ZeehoDiagnosticPage?) {
                diagnosticPage = page
            }

            func start() {
                report("正在连接极核仪表…")
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    do {
                        try connection.start()
                        guard active else { return }
                        if intro {
                            introStartedAt = ProcessInfo.processInfo.systemUptime
                            introSource = ZeehoIntroSource(size: InstrumentFrameSize(
                                width: connection.outputDimensions.width,
                                height: connection.outputDimensions.height))
                            introSource?.startAudio()
                            report("仪表已连接，播放开场动画…")
                        } else {
                            report("仪表已连接，等待 CarPlay 画面…")
                        }
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        while active {
                            try connection.checkHealth()
                            let elapsed = ProcessInfo.processInfo.systemUptime - introStartedAt
                            let state = queue.sync { () -> (Bool, Bool, Bool) in
                                let carPlayReady = latest != nil
                                let introActive = introSource.map {
                                    !$0.canUseCarPlay(hasCarPlay: carPlayReady, elapsed: elapsed)
                                } ?? false
                                return (carPlayReady, introActive, diagnosticPage != nil)
                            }
                            let ready = testPattern || state.2 || state.0 || state.1
                            if !ready { Thread.sleep(forTimeInterval: 0.05); continue }
                            let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                            if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); continue }
                            try connection.waitForH264Request()
                            nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(max(1, state.1 ? 20 : ZeehoOutput.fps))
                            guard active else { break }
                            let result = queue.sync { () -> H264EncodedFrame? in
                                guard active else { return nil }
                                if let page = diagnosticPage {
                                    guard let frame = diagnosticCanvas.render(page,
                                        width: connection.outputDimensions.width,
                                        height: connection.outputDimensions.height) else { return nil }
                                    return encode(frame, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                }
                                if testPattern {
                                    guard let frame = testCanvas.render(width: connection.outputDimensions.width,
                                                                        height: connection.outputDimensions.height,
                                                                        fps: ZeehoOutput.fps,
                                                                        label: testLabel) else { return nil }
                                    return encode(frame, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                }
                                if state.1, let introSource,
                                   let frame = introSource.frame(elapsed: elapsed) {
                                    return encode(frame, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                }
                                guard let image = latest else { return nil }
                                return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                            }
                            guard let result else {
                                // Preserve the pending pull request until an encodable frame is available.
                                var recovered: H264EncodedFrame?
                                // 与春风一致：最多等 3 秒（60 × 0.05s）以容忍锁屏重建期间的编码恢复与关键帧到达。
                            for _ in 0..<60 where active && recovered == nil {
                                    Thread.sleep(forTimeInterval: 0.05)
                                    recovered = queue.sync {
                                        guard let image = latest else { return nil }
                                        return encode(image, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                    }
                                }
                                guard let recovered else { throw TailingError.timeout("等待 H.264 编码画面") }
                                try connection.sendH264(recovered.data)
                                first = false
                                report("正在投屏 · \(connection.outputDimensions.width)×\(connection.outputDimensions.height) · H.264")
                                onFrameSent?()
                                continue
                            }
                            try connection.sendH264(result.data)
                            first = false
                            report("正在投屏 · \(connection.outputDimensions.width)×\(connection.outputDimensions.height) · H.264")
                            onFrameSent?()
                        }
                    } catch {
                        if active {
                            onLog("极核输出失败：\(error.localizedDescription)")
                            onLog("极核连接失败（原始）：\(error.localizedDescription)")
            report("极核连接失败：" + InstrumentErrorText.friendly(error.localizedDescription))
                        }
                    }
                    connection.close()
                    queue.async { [self] in close() }
                }
            }

            private var active: Bool { lock.withLock { !cancelled } }

            func cancel() { lock.withLock { cancelled = true }; connection.close() }

            func append(_ data: Data, keyframe: Bool) {
                let (accepted, needsKeyframe) = lock.withLock {
                    guard !cancelled, acceptingFrames else { return (false, false) }
                    if queued >= 6 {
                        let request = !skipping
                        skipping = true
                        return (false, request)
                    }
                    guard !skipping || keyframe else { return (false, false) }
                    skipping = false
                    queued += 1
                    return (true, false)
                }
                if needsKeyframe { requestKeyframe() }
                guard accepted else { return }
                queue.async { [self] in
                    // 与春风一致：每帧解码包一层 autoreleasepool，避免 CoreVideo/CG 临时对象累积。
                    autoreleasepool {
                        defer { lock.withLock { queued -= 1 } }
                        guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                        decode(data, keyframe: keyframe)
                    }
                }
            }

            private func decode(_ data: Data, keyframe: Bool) {
                do {
                    var picture: [Data] = []
                    for unit in try AnnexB.units(in: data) {
                        if VideoCodec.h264.parameterSet(unit) != nil {
                            if parameters.absorb(unit) { waitingForIDR = true }
                        } else { picture.append(unit) }
                    }
                    if waitingForIDR {
                        // Throttle rebuilds while VideoToolbox is unavailable during a lock transition.
                        guard parameters.isComplete, keyframe, !picture.isEmpty else { return }
                        guard ProcessInfo.processInfo.systemUptime - lastCodecFailure >= 0.5 else {
                            requestKeyframe()
                            return
                        }
                        decoder?.invalidate()
                        decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                            output: { [weak self] image in
                                guard let self else { return }
                                self.lock.withLock { self.decoded = image }
                            }, failure: { [weak self] error in
                                guard let self else { return }
                                self.lock.withLock { self.decodeError = error }
                            })
                        waitingForIDR = false
                    }
                    guard let decoder, !picture.isEmpty else { return }
                    try decoder.decode(AnnexB.lengthPrefixed(picture),
                        presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                    decoder.waitForFrames()
                    let (image, error) = lock.withLock {
                        defer { decoded = nil; decodeError = nil }
                        return (decoded, decodeError)
                    }
                    if let error { throw error }
                    if let image { latest = image; fresh = true }
                } catch {
                    decoder?.invalidate()
                    decoder = nil
                    lock.withLock { decoded = nil; decodeError = nil }
                    waitingForIDR = true
                    logCodecFailure("解码", error)
                    requestKeyframe()
                }
            }

            private func encode(_ image: CVPixelBuffer, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
                do {
                    if encoder == nil {
                        guard now - lastCodecFailure >= 0.5 else { return nil }
                        encoder = try H264Encoder(width: connection.outputDimensions.width, height: connection.outputDimensions.height,
                                                  fps: ZeehoOutput.fps, bitrate: 2_500_000) { [weak self] result in
                            guard let self else { return }
                            self.lock.withLock { self.encoded = result }
                        }
                        lastKeyframe = -.infinity
                    }
                    guard let encoder else { return nil }
                    try encoder.encode(try fittedImage(image), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                       forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                    encoder.complete()
                    let result = lock.withLock {
                        defer { encoded = nil }
                        return encoded
                    }
                    let frame = try result?.get()
                    if frame?.isKeyframe == true { lastKeyframe = now }
                    return frame
                } catch H264EncoderError.frameDropped {
                    return nil
                } catch {
                    if introSource != nil {
                        introSource?.stopAudio()
                        introSource = nil
                        onLog("开场动画编码失败，提前切 CarPlay")
                    }
                    encoder?.invalidate()
                    encoder = nil
                    lastKeyframe = -.infinity
                    lock.withLock { encoded = nil }
                    logCodecFailure("编码", error)
                    return nil
                }
            }

            private func fittedImage(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
                let width = connection.outputDimensions.width, height = connection.outputDimensions.height
                if bmsOverlay == nil, CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height { return image }
                var buffer: CVPixelBuffer?
                let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                                 [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                guard status == kCVReturnSuccess, let buffer else { throw ConfigurationError("无法分配极核缩放画面（\(status)）") }
                let source = CIImage(cvPixelBuffer: image)
                let scale = min(CGFloat(width) / source.extent.width, CGFloat(height) / source.extent.height)
                let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let positioned = scaled.transformed(by: CGAffineTransform(
                    translationX: (CGFloat(width) - scaled.extent.width) / 2,
                    y: (CGFloat(height) - scaled.extent.height) / 2))
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                compositor.render(BMSVideoCompositor.composite(bmsOverlay, configuration: bmsConfiguration,
                              over: positioned.composited(over: CIImage(color: .black)).cropped(to: bounds), in: bounds),
                                  to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
                return buffer
            }

            private func logCodecFailure(_ stage: String, _ error: Error) {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastCodecFailure > 4 { onLog("极核\(stage)恢复：\(error.localizedDescription)") }
                lastCodecFailure = now
            }

            private func report(_ message: String) {
                guard active, message != status else { return }
                status = message
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active else { return }
                    self.onState(message)
                }
            }

            private func fail(_ error: Error) {
                let message = "极核输出失败：\(error.localizedDescription)"
                onLog(message)
                report(message)
                close()
            }

            func close() {
                lock.withLock { acceptingFrames = false }
                connection.close()
                decoder?.invalidate()
                decoder = nil
                encoder?.invalidate()
                encoder = nil
                latest = nil
                introSource?.stopAudio()
                introSource = nil
            }
        }
    }
    // END ORIGINAL62 output

    // BEGIN ORIGINAL62 connection
    // Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingConnection.swift
    struct TailingDisplayProfile {
        let width: Int
        let height: Int
        let isZeeho: Bool
        static let tailing43 = TailingDisplayProfile(width: 480, height: 272, isZeeho: false)
        static let zeeho62 = TailingDisplayProfile(width: 1024, height: 480, isZeeho: true)
    }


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

    /// 台铃 JPEG 和极核 H.264 共用的 PXC 投屏会话。
    final class TailingConnection: @unchecked Sendable {
        private let localIP: String
        private var targetIP: String
        private let profile: TailingDisplayProfile
        private let phone: TailingPhoneInfo
        private let ports: TailingPorts
        private let identityProvider: () throws -> TailingIdentity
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
        private var sentH264Prefix = false
        private var mediaStarted = false
        private var configured = false
        private var negotiatedDimensions = Zeeho62MediaSize.standard
        var outputDimensions: Zeeho62MediaSize {
            condition.lock(); defer { condition.unlock() }
            return negotiatedDimensions
        }
        private var isZeeho: Bool { profile.isZeeho }
        private var dashboard: String { profile.isZeeho ? "极核" : "台铃" }

        init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
             ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
             log: @escaping (String) -> Void) {
            self.localIP = localIP; self.targetIP = targetIP; self.profile = profile; self.phone = phone
            self.ports = ports; self.identityProvider = identityProvider; self.log = log
        }

        func start() throws {
            let loaded = try identityProvider()
            condition.lock(); identity = loaded; condition.unlock()
            var discoveredSocket: TailingSocket?
            if targetIP.isEmpty {
                log("极核 6.2 寸正在自动查找仪表 IP，本机 Wi-Fi 地址 \(localIP)")
                let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                    track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() })
                targetIP = discovered.address
                discoveredSocket = discovered.socket
                log("极核 6.2 寸发现候选地址 \(targetIP)，继续使用原版协商")
            }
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
                            throw TailingError.protocolFailure("仪表未接受 iOS 投屏请求")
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
            let deadline = Date().addingTimeInterval(20)
            condition.lock()
            defer { condition.unlock() }
            while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && reverseControl == nil)) {
                if !condition.wait(until: deadline) { throw TailingError.timeout("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏") }
            }
            try checkLocked()
            UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
            log("\(dashboard) 媒体协商完成，等待仪表逐帧请求")
        }

        @discardableResult
        func sendJPEG(_ jpeg: Data) throws -> (pullWait: TimeInterval, writeTime: TimeInterval) {
            let (socket, pullWait) = try readFrameRequest()
            let packet = try TailingProtocol.jpeg(jpeg)
            let writeStarted = ProcessInfo.processInfo.systemUptime
            do {
                try socket.write(packet)
            } catch {
                throw terminalError(or: TailingError.channel("发送 JPEG", error))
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
                throw terminalError(or: TailingError.channel("发送 H.264", error))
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
                    // 与春风一致：首次等 10 秒，之后每次 3 秒。
                    // 蓝牙放歌会和仪表 Wi-Fi 抢 2.4G，几秒抖动不该让整个投屏消失。
                    request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: attempt == 0 ? 10 : 3) }
                    break
                } catch {
                    attempt += 1
                    guard attempt <= 2, (try? checkHealth()) != nil else {
                        throw terminalError(or: TailingError.channel("等待视频拉帧请求", error))
                    }
                    log(CWL("视频拉帧等待超时，会话仍健康，重试（第 {1} 次）", [String(describing: attempt)]))
                }
            }
            let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
            guard request.command == 0x72, request.payload.isEmpty else {
                throw TailingError.protocolFailure(String(format: "视频通道收到 0x%04x（%d 字节），预期空载荷 0x72",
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
            if let reverse, !Zeeho62Legacy.suppressStopNotify {
                do {
                    try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                    log("极核已发送停止投屏通知")
                } catch {
                    log("极核停止通知发送失败：\(error.localizedDescription)")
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

        private func accept(_ server: TailingSocket, port: UInt16) {
            do {
                while true {
                    let socket = try tracked(server.accept(remoteIP: targetIP))
                    if isZeeho { log("极核 TCP\(port) 已回连") }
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
                                let channel = port == ports.auxiliary ? "媒体控制 TCP\(port)" : "会话控制 TCP\(port)"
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
                switch request.command {
                case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                    break
                case 0x10690 where isZeeho, 0x10780 where isZeeho:
                    // 极核上报 FTP 速率和运行日志，投屏会话只确认收到。
                    break
                case 0x10350 where isZeeho, 0x103b0 where isZeeho, 0x103a0 where isZeeho,
                     0x10470 where isZeeho, 0x104a0 where isZeeho:
                    // AE6 等新表会发这些通知：记日志 + 空 ack，不再当作「未支持」而断连。
                    log(String(format: "极核通知 0x%08x（%d 字节），已空 ack 继续", request.command, request.payload.count))
                    break
                case 0x103e0 where isZeeho:
                    // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                    log("极核收到序列号校验请求，等待仪表继续媒体协商")
                case 0x10010:
                    let object = try TailingProtocol.object(request.payload)
                    guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                          let huid = object["HUID"] as? String, !huid.isEmpty else {
                        throw TailingError.protocolFailure("仪表设备资料不完整")
                    }
                    if isZeeho && name == "TL-DASH-V2" {
                        throw TailingError.protocolFailure("目标报告台铃 TL-DASH-V2，请检查仪表配置")
                    }
                    if !isZeeho && name != "TL-DASH-V2" {
                        throw TailingError.protocolFailure("目标能力不是已支持的 TL-DASH-V2")
                    }
                    condition.lock(); let identity = self.identity; condition.unlock()
                    guard let identity else { throw TailingError.closed }
                    let signature = try identity.sign(huid)
                    // 极核新固件（ZEEHO-xxxxxx）用安卓版握手：supportFunctionEx，0x20000 后只发开始投屏。
                    let newFirmware = isZeeho && TailingConnection.zeehoNewFirmware(name)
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
                    if newFirmware {
                        info["supportFunctionEx"] = 1_073_741_952
                    } else {
                        info["supportFunction"] = 128
                    }
                    payload = try TailingProtocol.json(info)
                    try replyControl(socket, request, payload: payload)
                    condition.lock()
                    self.huid = huid; signedHUID = signature; condition.broadcast()
                    condition.unlock()
                    log("仪表报告 HUName=\(name.debugDescription)，已回应本机 RSA2048 身份")
                    continue
                case 0x10450:
                    let time = Int64(Date().timeIntervalSince1970 * 1_000)
                    payload = try TailingProtocol.json([
                        "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                        "currentTimeZone": TimeZone.current.identifier
                    ])
                case 0x80000010:
                    // 与安卓修正一致：这是“不支持”回应，不是请求。可选状态不被支持时，
                    // 仍等待身份、媒体配置与启动三个必要条件，不触发额外状态发送。
                    if !reportedUnsupported {
                        reportedUnsupported = true
                        log("仪表报告不支持某项控制消息，继续核对必要媒体协商")
                    }
                    continue
                case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                    continue // 回应不再回应，避免往返循环。
                default:
                    log(String(format: "未支持的协商命令 0x%08x（%d 字节，已忽略继续）", request.command, request.payload.count))
            continue
                }
                try replyControl(socket, request, payload: payload)
                if request.command == 0x20000 && !reverseStarted {
                    reverseStarted = true
                    condition.lock(); let newFirmware = zeehoNewFirmware; condition.unlock()
                    if newFirmware {
                        // 安卓版握手：只发开始投屏，不报手机屏幕尺寸/遮罩。
                        try startZeehoMirror(socket)
                        log("极核新固件：只发送开始投屏通知（省略屏幕尺寸/遮罩）")
                    } else {
                        try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                        try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                        try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                        try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                        try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                        if isZeeho { try startZeehoMirror(socket) }
                    }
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
            log("极核已发送开始投屏通知")
            condition.broadcast()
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
                } catch { self.fail(TailingError.channel("发送会话保活", error)) }
            }
            condition.lock()
            let stopped = closed
            if !stopped { timers.append(timer) }
            // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
            timer.resume()
            if stopped { timer.cancel() }
            condition.unlock()
        }

        private func auxiliary(_ socket: TailingSocket) throws {
            while true {
                // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
                var readingHeader = true
                let request = try TailingProtocol.readAuxiliary { count in
                    defer { readingHeader = false }
                    return try socket.readExactly(count, waitForFirstByte: readingHeader)
                }
                var payload = Data()
                let response: UInt16
                switch request.command {
                case 0x10:
                    guard request.payload.count >= 32 else {
                        throw TailingError.protocolFailure("媒体配置载荷不足 32 字节")
                    }
                    // 诊断：打印原始字节（前 64 字节）并解析仪表上报的 fps / 编码字段。
                    // 注意：这里的 ≥32 字节是媒体身份回显（签名在 offset 32），不能像春风那样放宽到 4。
                    let rawHex = request.payload.prefix(64).map { String(format: "%02x", $0) }.joined()
                    let reportedFPS = request.payload.count >= 8 ? request.payload.uint32LE(4) : 0
                    let reportedEncoder = request.payload.count >= 12 ? request.payload.uint32LE(8) : 0
                    log(CWL("媒体配置 长度={1} 上报fps={2} 编码字段={3} 原始字节={4}",
                            [String(describing: request.payload.count), String(describing: reportedFPS),
                             String(describing: reportedEncoder), rawHex]))
                    let width = request.payload.uint16LE(0)
                    let height = request.payload.uint16LE(2)
                    let dimensions = try Zeeho62MediaSize.negotiate(width: Int(width), height: Int(height))
                    condition.lock()
                    let changed = configured && negotiatedDimensions != dimensions
                    condition.unlock()
                    guard !changed else { throw TailingError.protocolFailure("极核 6.2 寸会话内尺寸改变，请重新连接") }
                    let deadline = Date().addingTimeInterval(5)
                    condition.lock()
                    while signedHUID == nil && !closed {
                        if !condition.wait(until: deadline) { break }
                    }
                    let signature = signedHUID, huid = self.huid, identity = self.identity
                    condition.unlock()
                    guard let signature, let huid, let identity,
                          let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                          echoed == signature else { throw TailingError.protocolFailure("媒体身份回显不匹配") }
                    try identity.verify(echoed, huid: huid)
                    payload.appendLE(UInt32(isZeeho ? 2 : 1))
                    payload.appendLE(UInt16(dimensions.width))
                    payload.appendLE(UInt16(dimensions.height))
                    // 回退：0x11 保持 8 字节，不再追加 ext（未验证的协议改动）。
                    response = 0x11
                    condition.lock(); negotiatedDimensions = dimensions; configured = true; condition.unlock()
                    log("媒体身份回显校验通过，仪表报告 \(width)×\(height)，回应 \(isZeeho ? "H.264" : "JPEG") / \(dimensions.width)×\(dimensions.height)")
                case 0x70:
                    condition.lock(); let ready = configured; condition.unlock()
                    guard ready else { throw TailingError.protocolFailure("仪表在配置完成前请求媒体启动") }
                    try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                    condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                    continue
                case 0x40: response = 0x41
                case 0x30:
                    response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
                case 0x60:
                    response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
                case 0x20: continue // 不执行反控触摸。
                default:
                    response = 0x7f02
                    log(String(format: "媒体控制通道暂不支持 0x%04x", request.command))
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
            if shouldFail { close() }
        }
    }
    // END ORIGINAL62 connection

    // BEGIN ORIGINAL62 protocol
    enum TailingProtocol {
        struct Control: Equatable {
            let command: UInt32
            let identifier: UInt32
            let payload: Data
        }

        struct Auxiliary: Equatable {
            let command: UInt16
            let token: UInt32
            let payload: Data
        }

        static func control(_ command: UInt32, identifier: UInt32 = 0, payload: Data = Data()) throws -> Data {
            guard payload.count <= 65_536 - 16 else { throw TailingError.protocolFailure("控制帧过长") }
            let size = UInt32(16 + payload.count)
            var data = Data()
            for value in [command, size, command ^ size, identifier] { data.appendLE(value) }
            data.append(payload)
            return data
        }

        static func readControl(_ read: (Int) throws -> Data) throws -> Control {
            let head = try read(16)
            guard head.count == 16 else { throw TailingError.protocolFailure("控制头截断") }
            let command = head.uint32LE(0), length = Int(head.uint32LE(4))
            guard (16...65_536).contains(length), head.uint32LE(8) == command ^ UInt32(length) else {
                throw TailingError.protocolFailure("控制帧长度或异或校验错误")
            }
            // iOS 样本第 4 字段存在非零值；保存并在回复时回显，不将其强制视为零。
            let payload = try read(length - 16)
            guard payload.count == length - 16 else { throw TailingError.protocolFailure("控制载荷截断") }
            return Control(command: command, identifier: head.uint32LE(12), payload: payload)
        }

        static func auxiliary(_ command: UInt16, token: UInt32 = 0, payload: Data = Data()) throws -> Data {
            guard payload.count <= 8_192 else { throw TailingError.protocolFailure("媒体控制帧过长") }
            var data = Data()
            data.appendLE(command); data.appendLE(UInt16(payload.count)); data.appendLE(token)
            data.append(payload)
            return data
        }

        static func readAuxiliary(_ read: (Int) throws -> Data) throws -> Auxiliary {
            let head = try read(8)
            guard head.count == 8 else { throw TailingError.protocolFailure("媒体控制头截断") }
            let length = Int(head.uint16LE(2))
            guard length <= 8_192 else { throw TailingError.protocolFailure("媒体控制载荷过长") }
            let payload = try read(length)
            guard payload.count == length else { throw TailingError.protocolFailure("媒体控制载荷截断") }
            return Auxiliary(command: head.uint16LE(0), token: head.uint32LE(4), payload: payload)
        }

        static func jpeg(_ jpeg: Data) throws -> Data {
            guard jpeg.count >= 4, jpeg.count <= 8 * 1_024 * 1_024,
                  jpeg.starts(with: [0xff, 0xd8]), jpeg.suffix(2) == Data([0xff, 0xd9]) else {
                throw TailingError.protocolFailure("JPEG 不完整或过长")
            }
            var data = Data()
            data.appendLE(UInt32(jpeg.count)); data.append(jpeg)
            return data
        }

        static func h264(_ accessUnit: Data, includePrefix: Bool) throws -> Data {
            guard accessUnit.count > 4, accessUnit.count <= 8 * 1_024 * 1_024,
                  accessUnit.starts(with: [0, 0, 0, 1]) else {
                throw TailingError.protocolFailure("H.264 Annex B 帧无效或过长")
            }
            var data = Data(count: includePrefix ? 8 : 0)
            data.appendLE(UInt32(accessUnit.count))
            data.append(accessUnit)
            return data
        }

        static func json(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }

        static func object(_ data: Data) throws -> [String: Any] {
            // 官方 iOS 的部分 JSON 以 NUL 结尾。
            var payload = data
            while payload.last == 0 { payload.removeLast() }
            guard let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                throw TailingError.protocolFailure("控制 JSON 无效")
            }
            return object
        }
    }
    // END ORIGINAL62 protocol

    // BEGIN ORIGINAL62 errors
    enum TailingError: LocalizedError {
        case protocolFailure(String)
        case timeout(String)
        case closed
        case system(String, Int32)
        case channel(String, Error)

        var errorDescription: String? {
            switch self {
            case .protocolFailure(let text): return CWL("仪表协议错误：{1}", [text])
            case .timeout(let text): return CWL("仪表连接超时：{1}", [text])
            case .closed: return CWL("仪表会话已关闭")
            case .channel(let name, let error): return "\(name)：\(error.localizedDescription)"
            case .system(let text, let code): return CWL("仪表{1}失败（{2}）", [text, String(code)])
            }
        }
    }
    // END ORIGINAL62 errors

}
