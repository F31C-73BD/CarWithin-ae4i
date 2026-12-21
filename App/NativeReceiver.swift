import Foundation
import UIKit
import Network
import CoreGraphics

/// All listener/session state is confined to queue. UI callbacks are always main-thread.
final class NativeReceiver {
    private let queue = DispatchQueue(label: "TDSCarKit.receiver")
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessions: [UUID: SessionState] = [:]
    /// Access units handed to the main thread but not yet consumed. Over the limit, the local
    /// display skips to the next keyframe instead of dropping arbitrary (dependent) P-frames.
    private var localInFlight = 0
    private var localSkipping = false
    private let maximumLocalInFlight = 12
    private var localVideoEnabled = true
    private var backgroundVideoTimer: DispatchSourceTimer?

    func setLocalVideoEnabled(_ enabled: Bool) {
        queue.async { [weak self] in
            self?.localVideoEnabled = enabled
            if !enabled { self?.localSkipping = false }
        }
    }

    /// 1.6.23：后台只对真正投出的主屏/地图看有没有新帧，最多补要 3 次关键画面，不重启会话。
    func monitorBackgroundVideo(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopBackgroundVideoMonitor()
            guard enabled else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
            weak var observed: CarPlayMediaSession?
            func begin(_ media: CarPlayMediaSession) {
                observed = media
                media.projectedVideo.begin(now: ProcessInfo.processInfo.systemUptime)
            }
            if let media = self.activeMedia { begin(media) }
            timer.setEventHandler { [weak self] in
                guard let self, let media = self.activeMedia else { return }
                guard observed === media else { begin(media); return }
                let map = media.browserScreens?.showingMap == true
                let now = ProcessInfo.processInfo.systemUptime
                guard media.hasEventChannel, media.hasProjectedVideoConnection,
                      media.projectedVideo.needsKeyFrame(map: map, now: now) else { return }
                let sent = map ? media.requestMapKeyFrame() : media.requestKeyFrame()
                let gap = Int(now - (media.projectedVideo.lastFrame ?? now))
                self.log(CWL("后台外接视频源 {1} 已 {2} 秒无新帧，关键帧请求 {3}/3，发送{4}",
                             [map ? "111" : "110", String(gap), String(media.projectedVideo.attempts), sent ? CWL("成功") : CWL("未完成")]))
                if media.projectedVideo.attempts >= 3 { self.backgroundVideoTimer?.cancel(); self.backgroundVideoTimer = nil }
            }
            self.backgroundVideoTimer = timer
            timer.resume()
        }
    }

    private func stopBackgroundVideoMonitor() {
        guard let timer = backgroundVideoTimer else { return }
        timer.cancel()
        backgroundVideoTimer = nil
        if let media = activeMedia {
            let progress = media.projectedVideo
            if let last = progress.lastFrame {
                let gap = Int(ProcessInfo.processInfo.systemUptime - last)
                log(CWL("结束后台监测，外接视频源 {1}，距上帧 {2} 秒，后台补帧请求 {3} 次，事件通道{4}",
                         [progress.map ? "111" : "110", String(gap), String(progress.attempts), media.hasEventChannel ? CWL("可用") : CWL("不可用")]))
            }
            media.projectedVideo.end()
        }
    }
    #if DEBUG
    private var diagnosticStarted = ProcessInfo.processInfo.systemUptime
    private var diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
    private var diagnosticFrames = 0, diagnosticBytes = 0
    private var diagnosticPreviousArrival: Double?
    private var diagnosticGap = 0.0, diagnosticWork = 0.0, diagnosticMainDelay = 0.0, diagnosticMainWork = 0.0
    private func recordPerformance(arrival: Double, bytes: Int, work: Double) {
        diagnosticFrames += 1; diagnosticBytes += bytes
        if let previous = diagnosticPreviousArrival { diagnosticGap = max(diagnosticGap, arrival - previous) }
        diagnosticPreviousArrival = arrival; diagnosticWork = max(diagnosticWork, work)
        let elapsed = arrival - diagnosticStarted
        guard elapsed >= 5 else { return }
        let cpu = TailingPerformanceDiagnostics.cpuTime()
        log(String(format: CWL("接收性能：输入 %.1f FPS / %.0f KiB/s，最大帧间隔 %.0f ms，转发最大 %.1f ms，本机队列 %d，主线程排队/处理最大 %.1f/%.1f ms，CPU %.0f%%（单核100%%），热状态 %d，低电量模式 %d"),
            Double(diagnosticFrames) / elapsed, Double(diagnosticBytes) / elapsed / 1024,
            diagnosticGap * 1000, diagnosticWork * 1000, localInFlight,
            diagnosticMainDelay * 1000, diagnosticMainWork * 1000,
            (cpu - diagnosticCPU) / elapsed * 100, ProcessInfo.processInfo.thermalState.rawValue,
            ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0))
        diagnosticStarted = arrival; diagnosticCPU = cpu; diagnosticFrames = 0; diagnosticBytes = 0
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
    }
    #endif
    // forceKeyFrame state: throttled sends, resent every second until a keyframe arrives.
    private var keyframeWantedSince: DispatchTime?
    private var keyframeLastSent: DispatchTime?
    private var keyframeAttempts = 0
    private var keyframeReason = ""
    private var touchSlots = TouchSlots(count: CarPlayInfo.touchContacts)
    private var displaySize: (width: Int, height: Int)?
    private var nightMode: Bool?
    private let firstFrameLock = NSLock()
    private var loggedFirstCarPlayFrame = false
    private var generation = UUID()
    private var airPlayIdentity: AirPlayCredentials?
    private let videoOutput = VideoOutputServer()
    private let carLife = CarLifeOutput()
    private let zeeho = ZeehoOutput()
    private let zeeho62 = Zeeho62Legacy.ZeehoOutput()
    private var keyTranslator: ZeehoKeyTranslator?
    var onZeehoState: ((String) -> Void)?
    /// Main thread: 极核投屏的实测帧率与生效码率（约每 5 秒一次）。
    var onZeehoStats: ((Double, Int) -> Void)?
    /// Main thread: CarPlay 源画面连续全黑（每会话最多一次），用于保底处理。
    var onZeehoBlackFrames: (() -> Void)?
    /// Main thread: 连接 30 秒仍没有 CarPlay 源画面，用于提示用户。
    var onZeehoCarPlayMissing: (() -> Void)?
    /// Main thread: 测试投屏每发出一帧（只有测试会话会回调，用来实测 FPS）。
    var onZeehoFrameSent: (() -> Void)?
    /// Main thread: 车机诊断页显示/恢复（true=正在显示诊断页，false=已回到 CarPlay）。
    var onZeehoDiagnosticState: ((Bool) -> Void)?
    private let ninebot = NinebotOutput()
    var onNinebotState: ((String) -> Void)?
    var onMotorcycleState: ((String) -> Void)?
    private let motorcycle = MotorcycleOutput(name: "motorcycle")
    private let motorcyclePXC = CfmotoOutput(name: "motorcycle-pxc")
    private let cfmoto5 = CfmotoOutput(name: "cfmoto5")
    private let cfmoto62 = CfmotoOutput(name: "cfmoto62")
    var onCfmotoState: ((String) -> Void)?
    private let tailing = TailingOutput()
    var onTailingState: ((String) -> Void)?
    private lazy var carLink = CarLinkRelay(queue: queue)
    var onCarLifeState: ((String) -> Void)?
    var onCarLinkState: ((String) -> Void)?
    /// Main thread: the primary browser's screen changed.
    var onBrowserDisplay: ((BrowserDisplay?, UUID?) -> Void)?
    /// Main thread: a browser keeps hitching.
    var onBrowserStruggling: ((String, String) -> Void)?
    /// Main thread: the CarPlay car button was tapped (requestUI).
    var onCarUIRequested: (() -> Void)?
    // NetService must be published/stopped on a thread with a run loop (main).
    private var discoveryService: NetService?
    var onLog: ((String) -> Void)?
    var onListening: ((UInt16) -> Void)?
    var onControlConnected: (() -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    var onAirPlayReady: ((UUID) -> Void)?
    var onVideoOutputState: ((String) -> Void)?
    /// 201：诊断断点——这次会话走到哪一步（1 控制连接 / 2 配对通过 / 3 开始播放），只记录不改流程。
    var onCarPlayStage: ((Int) -> Void)?
    /// 1.6.11：只读诊断标记——手机是否真的发来了视频画面请求（类型 110），不改任何发送或等待动作。
    var onCarPlayVideoStreamRequested: (() -> Void)?
    enum Failure { case defunctListener, other }
    var onFailure: ((Failure) -> Void)?

    /// BMS updates are serialized with output startup; CoreGraphics images are
    /// immutable and reused by the instrument encoder until the next update.
    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        queue.async { [weak self] in
            guard let self else { return }
            self.videoOutput.updateMapCard(image, configuration: configuration)
            self.ninebot.setBMSOverlay(image, configuration: configuration)
            self.zeeho.setBMSOverlay(image, configuration: configuration)
            self.zeeho62.setBMSOverlay(image, configuration: configuration)
        }
    }

    /// 主线程：运行中切换车机诊断页（传 nil 恢复 CarPlay）。
    /// 1.5.70 实验开关：0x20020/0x20030 的 display 改用手机屏幕像素（参考实现同款）。
    private static func tailingPhoneInfo(_ configuration: ReceiverConfiguration) -> TailingPhoneInfo {
        var width = configuration.width
        var height = configuration.height
        if UserDefaults.standard.bool(forKey: "zeehoExpPhoneScreenDisplay") {
            let bounds = UIScreen.main.bounds
            width = Int(bounds.width * UIScreen.main.scale)
            height = Int(bounds.height * UIScreen.main.scale)
        }
        return TailingPhoneInfo(
            package: Bundle.main.bundleIdentifier ?? "CarWithin",
            versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
            model: "iPhone",
            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            width: width, height: height, rotation: 1)
    }

    func setDiagnosticPage(_ page: ZeehoDiagnosticPage?) {
        queue.async { [weak self] in
            self?.zeeho.setDiagnosticPage(page)
            self?.zeeho62.setDiagnosticPage(page)
        }
    }

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, advertise: Bool = true,
               preferredViewer: UUID? = nil) {
        let listening = onListening
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.resetFirstFrameLog()
            self.videoOutput.onLog = { [weak self] in self?.log($0) }
            self.videoOutput.onAirPlayReady = { [weak self] id in
                DispatchQueue.main.async { [weak self] in self?.onAirPlayReady?(id) }
            }
            self.videoOutput.onState = { [weak self] in self?.onVideoOutputState?($0) }
            self.videoOutput.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
            self.displaySize = (configuration.width, configuration.height)
            self.videoOutput.onTouches = { [weak self] source, points in
                if !configuration.externalMapEnabled { self?.touches(source: source, points) }
            }
            self.videoOutput.onControl = { [weak self] in self?.press($0) }
            self.videoOutput.onDisplay = { [weak self] display, viewerID in
                DispatchQueue.main.async { self?.onBrowserDisplay?(display, viewerID) }
            }
            self.videoOutput.onStruggling = { [weak self] peer, reason in DispatchQueue.main.async { self?.onBrowserStruggling?(peer, reason) } }
            if let target = configuration.zeehoAddress {
                // 测试投屏才需要逐帧回调（实测 FPS），正常投屏不产生主线程开销。
                let testFrame: (() -> Void)?
                if configuration.zeehoTestPattern {
                    testFrame = { [weak self] in DispatchQueue.main.async { self?.onZeehoFrameSent?() } }
                } else {
                    testFrame = nil
                }
                let phone = configuration.tailingPhoneInfo ?? Self.tailingPhoneInfo(configuration)
                let translator = ZeehoKeyTranslator(
                    onControl: { [weak self] control in self?.press(control) },
                    onLog: { [weak self] message in self?.log(message) })
                self.keyTranslator = translator
                self.zeeho.onDiagnosticPageShown = { [weak self] shown in
                    DispatchQueue.main.async { self?.onZeehoDiagnosticState?(shown) }
                }
                if configuration.zeehoProfile == .zeeho62 {
                    let legacyPhone = Zeeho62Legacy.TailingPhoneInfo(package: phone.package, versionCode: phone.versionCode,
                        model: phone.model, systemVersion: phone.systemVersion, width: phone.width, height: phone.height, rotation: phone.rotation)
                    self.zeeho62.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target, phone: legacyPhone,
                        testPattern: configuration.zeehoTestPattern, testLabel: configuration.zeehoTestLabel,
                        intro: configuration.zeehoIntro,
                        diagnosticPage: configuration.zeehoDiagnosticPage,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        onFrameSent: testFrame,
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "极核 6.2 寸解码恢复") })
                } else {
                    self.zeeho.start(localAddress: configuration.address,
                        targetAddress: configuration.zeehoAutomaticAddress ? "" : target,
                        profile: configuration.zeehoProfile, frameRate: configuration.zeehoFrameRate,
                        bitrateOverride: configuration.zeehoBitrate.bitsPerSecond,
                        encodeProfile: configuration.zeehoEncodeProfile,
                        videoMode: configuration.zeehoVideoMode,
                        sourceSize: InstrumentFrameSize(width: configuration.width, height: configuration.height),
                        testPattern: configuration.zeehoTestPattern, testLabel: configuration.zeehoTestLabel,
                        intro: configuration.zeehoIntro, introStatic: configuration.zeehoIntroStatic,
                        diagnosticPage: configuration.zeehoDiagnosticPage,
                        phone: phone,
                        onState: { [weak self] in self?.onZeehoState?($0) },
                        onLog: { [weak self] in self?.log($0) },
                        onStats: { [weak self] fps, bps in
                            DispatchQueue.main.async { self?.onZeehoStats?(fps, bps) }
                        },
                        onFrameSent: testFrame,
                        onKeyEvent: { [weak translator] event in translator?.handle(event) },
                        onBlackFrames: { [weak self] in DispatchQueue.main.async { self?.onZeehoBlackFrames?() } },
                        onCarPlayMissing: { [weak self] in DispatchQueue.main.async { self?.onZeehoCarPlayMissing?() } },
                        requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) })
                }
            }
            if configuration.zeehoTestPattern {
                // 测试投屏：只建立极核连接、推测试画面，不启动 CarPlay（避免抢走会话）。
                log(CWL("测试投屏：只连接极核仪表，不启动 CarPlay"))
                return
            }
            if let profile = configuration.cfmotoProfile,
               let target = configuration.cfmotoAddress.flatMap({ $0.isEmpty ? nil : $0 })
                   ?? PxcConnection.gateway(for: configuration.address) {
                let output = profile == .sixInch ? self.cfmoto62 : self.cfmoto5
                let phone = configuration.tailingPhoneInfo ?? Self.tailingPhoneInfo(configuration)
                output.start(localAddress: configuration.address, targetAddress: target, phone: phone, profile: profile,
                    bitrateOverride: configuration.cfmotoBitrate.bitsPerSecond,
                    encodeProfile: configuration.cfmotoEncodeProfile,
                             onState: { [weak self] in self?.onCfmotoState?($0) },
                             onLog: { [weak self] in self?.log($0) },
                             requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: "春风解码恢复") },
                             onGiveUp: { [weak self] in
                                 self?.queue.async { [weak self] in self?.fail("春风仪表持续连接失败超过 3 分钟，已停止 CarPlay") }
                             })
            }
            if let profile = configuration.motorcycleProfile {
                let address = configuration.motorcycleAddress ?? ""
                let state: (String) -> Void = { [weak self] in self?.onMotorcycleState?($0) }
                let log: (String) -> Void = { [weak self] in self?.log($0) }
                let keyframe: () -> Void = { [weak self] in self?.requestKeyFrame(reason: "摩托车仪表解码恢复") }
                if profile.transport == .easyConn {
                    let phone = configuration.tailingPhoneInfo ?? TailingPhoneInfo(package: Bundle.main.bundleIdentifier ?? "CarWithin",
                        versionCode: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0,
                        model: "iPhone", systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                        width: configuration.width, height: configuration.height, rotation: 1)
                    self.motorcyclePXC.start(localAddress: configuration.address, targetAddress: address, phone: phone,
                        profile: profile.pxcProfile, onState: state, onLog: log, requestKeyframe: keyframe)
                } else {
                    let target = address.isEmpty ? (PxcConnection.gateway(for: configuration.address) ?? profile.defaultAddress) : address
                    self.motorcycle.start(localAddress: configuration.address, targetAddress: target,
                        device: configuration.motorcycleBluetoothID, profile: profile,
                        eryaVideoPort: configuration.eryaVideoPort, eryaControlPort: configuration.eryaControlPort,
                        onState: state, onLog: log, requestKeyframe: keyframe)
                }
            }
            if let target = configuration.ninebotAddress {
                self.ninebot.start(localAddress: configuration.address, targetAddress: target, mode: configuration.ninebotMode,
                    onState: { [weak self] in self?.onNinebotState?($0) },
                    onLog: { [weak self] in self?.log($0) },
                    requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("九号解码恢复")) })
            }
            if let target = configuration.tailingAddress {
                self.tailing.onLog = { [weak self] in self?.log($0) }
                self.tailing.onState = { [weak self] in self?.onTailingState?($0) }
                self.tailing.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: CWL("台铃解码恢复")) }
                let phone = configuration.tailingPhoneInfo ?? Self.tailingPhoneInfo(configuration)
                self.tailing.start(localAddress: configuration.address, targetAddress: target, phone: phone)
            }
            if configuration.carLifeEnabled {
                self.carLife.onLog = { [weak self] in self?.log($0) }
                self.carLife.onState = { [weak self] in self?.onCarLifeState?($0) }
                self.carLife.onTouches = { [weak self] in self?.touches(source: "carlife", $0) }
                self.carLife.onControl = { [weak self] in self?.press($0) }
                self.carLife.onKeyframeRequest = { [weak self] in self?.requestKeyFrame(reason: $0) }
                self.carLife.start(targetAddress: configuration.carLifeAddress, width: configuration.width,
                                   height: configuration.height, fps: configuration.maxFPS)
            }
            if let address = configuration.carLinkRelayAddress {
                self.carLink.onState = { [weak self] status in
                    self?.log(status)
                    DispatchQueue.main.async { [weak self] in self?.onCarLinkState?(status) }
                }
                self.carLink.onTouches = { [weak self] in self?.touches(source: "carlink-relay", $0) }
                self.carLink.onControl = { [weak self] in self?.press($0) }
                self.carLink.onKeyframe = { [weak self] in self?.requestKeyFrame(reason: CWL("CarLink 中继")) }
                self.carLink.start(host: address, port: ReceiverConfiguration.carLinkRelayPort, fps: configuration.maxFPS)
            }
            if let port = configuration.videoOutputPort {
                self.videoOutput.start(port: port, securePort: configuration.secureVideoOutputPort,
                                       width: configuration.width, height: configuration.height, fps: configuration.maxFPS,
                                       performance: configuration.browserPerformance, showTouches: configuration.showTouches,
                                       preferredViewer: preferredViewer, browserAudio: configuration.browserAudio,
                                       mapEnabled: configuration.externalMapEnabled,
                                       airPlayStreamID: configuration.airPlayStreamID, airPlayAddress: configuration.address)
            }
            do { self.airPlayIdentity = advertise ? try AirPlayCredentials() : nil }
            catch { self.fail(CWL("AirPlay 身份创建失败：{1}", [String(describing: error.localizedDescription)])); return }
            if configuration.audioEnabled {
                do {
                    for bits: UInt64 in [0x10000000, 0x20000000, 0x40000000] {
                        let format = try ReceiverAudioFormat(bits: bits)
                        _ = try NativeAudioDecoder(format: format)
                        _ = try NativeOpusEncoder(rate: format.sampleRate)
                    }
                    self.log(CWL("原生 Opus 语音编解码器可用（16/24/48 kHz）"))
                } catch { self.fail(CWL("无线音频编解码器不可用：{1}", [String(describing: error.localizedDescription)])); return }
            }
            self.log(CWL("请求 {1}×{2} @ {3} FPS，{4}；音频{5}", [String(describing: configuration.width), String(describing: configuration.height), String(describing: configuration.maxFPS), String(describing: configuration.videoCodec.displayName), String(describing: configuration.audioEnabled ? CWL("已启用（PCM/AAC/Opus）") : CWL("已关闭"))]))
            self.listen(configuration: configuration, identity: identity, port: configuration.port, onReady: listening)
        }
    }
    private func listen(configuration: ReceiverConfiguration, identity: AccessoryIdentity, port: UInt16?, onReady: ((UInt16) -> Void)?) {
        let generation = self.generation
        do {
            let candidate = try NWListener(using: .tcp, on: port.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
            if let airPlayIdentity {
                let features = CarPlayInfo.features(audio: configuration.audioEnabled)
                let txt: [String: String] = ["deviceid": configuration.deviceID,
                    "features": String(format: "0x%x,0x%x", UInt32(truncatingIfNeeded: features), UInt32(truncatingIfNeeded: features >> 32)),
                    "flags": "0x4", "model": "TDSCarKit1,1", "srcvers": "509.11", "protovers": "1.1",
                    "pi": airPlayIdentity.identifier, "pk": airPlayIdentity.signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()]
                candidate.service = NWListener.Service(name: configuration.name, type: "_airplay._tcp", txtRecord: NWTXTRecord(txt))
                candidate.serviceRegistrationUpdateHandler = { [weak self] change in self?.log(CWL("Bonjour 注册状态：{1}", [String(describing: change)])) }
            }
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.generation == generation, self.listener === candidate else { return }
                switch state {
                case .ready:
                    guard let actualPort = candidate.port?.rawValue else { self.fail(CWL("监听器未获得端口")); return }
                    self.log(CWL("原生 RTSP 监听器已在端口 {1} 就绪", [String(describing: actualPort)]))
                    let isIOS16 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 16
                    // iOS 16 上 _airplay._tcp 和 _tds-carkit._tcp 共用 7000 时，系统可能把控制连接
                    // 当成浏览器/AirPlay 而不是 CarPlay（上游 issue #11）。浏览器模式用直连 IP 兜底，
                    // CarPlay 优先：iOS 16 只广告 _airplay。
                    let advertiseDiscovery = self.airPlayIdentity != nil && !isIOS16
                    if isIOS16 && self.airPlayIdentity != nil {
                        self.log(CWL("iOS 16：跳过 _tds-carkit 广告，避免与 _airplay 共用 7000 端口影响 CarPlay"))
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if advertiseDiscovery {
                            let service = NetService(domain: "local.", type: ReceiverConfiguration.discoveryType,
                                name: configuration.name, port: Int32(actualPort))
                            service.setTXTRecord(NetService.data(fromTXTRecord: [
                                "app": Data("TDSCarKit".utf8), "deviceid": Data(configuration.deviceID.utf8)]))
                            self.discoveryService?.stop(); self.discoveryService = service; service.publish()
                            self.onLog?(CWL("正在通过 {1} 发布 {2}", [String(describing: ReceiverConfiguration.discoveryType), String(describing: configuration.name)]))
                        }
                        onReady?(actualPort)
                    }
                case .failed(let error):
                    if port != nil, case .posix(.EADDRINUSE) = error {
                        self.log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                        candidate.cancel(); self.listener = nil
                        self.listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
                    } else {
                        let reason: Failure
                        if case .dns(-65569) = error { reason = .defunctListener }
                        else { reason = .other }
                        self.fail(CWL("监听器失败：{1}", [String(describing: error.localizedDescription)]), reason: reason)
                    }
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, self.generation == generation, self.listener === candidate,
                      self.connections.count < 8 else { connection.cancel(); return }
                let id = UUID(); self.connections[id] = connection
                let state = SessionState(credentials: self.airPlayIdentity)
                self.sessions[id] = state
                if case .hostPort(let host, _) = connection.endpoint { state.peerAddress = "\(host)" }
                connection.stateUpdateHandler = { [weak self, weak connection] update in
                    guard let self, let connection else { return }
                    switch update {
                    case .ready:
                        self.log(CWL("收到控制连接"))
                        if configuration.usesLocalIOS16OpeningRecovery {
                            self.log(CWL("[EXP] iOS 16 启动：控制连接已建立"))
                        }
                        ProtocolTrace.shared.record(direction: "MARK", port: 7000, data: Data("CarPlay 控制连接就绪".utf8))
                        DispatchQueue.main.async { [weak self] in
                            self?.onControlConnected?()
                            self?.onCarPlayStage?(1)
                        }
                        self.receive(connection, id: id, state: state, configuration: configuration, identity: identity)
                    case .failed, .cancelled:
                        ProtocolTrace.shared.record(direction: "MARK", port: 7000, data: Data("CarPlay 控制连接关闭".utf8))
                        state.media?.stop(); self.sessions.removeValue(forKey: id); self.connections.removeValue(forKey: id)
                    default: break
                    }
                }
                connection.start(queue: self.queue)
            }
            candidate.start(queue: queue)
        } catch let error as NWError {
            if port != nil, case .posix(.EADDRINUSE) = error {
                log(CWL("端口 {1} 已被占用，正在申请可用端口", [String(describing: port!)]))
                listen(configuration: configuration, identity: identity, port: nil, onReady: onReady)
            } else { fail(CWL("无法创建监听器：{1}", [String(describing: error.localizedDescription)])) }
        } catch { fail(CWL("无法创建监听器：{1}", [String(describing: error)])) }
    }
    private func fail(_ message: String, reason: Failure = .other) {
        log(message); stopOnQueue()
        DispatchQueue.main.async { [weak self] in self?.onFailure?(reason) }
    }
    func stop() { queue.async { [weak self] in self?.stopOnQueue() } }

    /// 回前台/解锁等时机：极核投屏若已很久没有拉帧，只重连 PXC（不重启 CarPlay）。
    func nudgeZeehoIfStale(threshold: TimeInterval = 2.5) {
        zeeho.reconnectIfStale(threshold: threshold)
    }

    /// 投屏保持：补发一次「开始投屏」，把仪表拉回投屏页。
    func reassertZeeho(reason: String) {
        zeeho.reassertMirror(reason: reason)
    }

    /// 只读探测：发候选 PXC 查询命令，回包写日志。
    func probeZeehoControl() {
        zeeho.probeControlCommands()
    }

    /// 1.6.13：只清理当前极核输出里可重建的画面缓存。
    func discardZeehoRenderCaches() {
        zeeho.discardRenderCaches()
    }
    private var activeMedia: CarPlayMediaSession? { sessions.values.first(where: { $0.media != nil })?.media }
    /// All fingers currently held by `source` (normalized 0…1); an empty list releases them.
    func touches(source: String, _ points: [TouchPoint]) {
        queue.async { [weak self] in
            guard let self, let size = self.displaySize else { return }
            let report = self.touchSlots.update(source: source, points: points)
            guard !report.isEmpty else { return }
            let contacts = report.map { entry in
                CarPlayInfo.TouchContact(slot: entry.slot,
                    x: UInt16(clamping: Int((min(max(entry.x, 0), 1) * Double(max(size.width - 1, 0))).rounded())),
                    y: UInt16(clamping: Int((min(max(entry.y, 0), 1) * Double(max(size.height - 1, 0))).rounded())),
                    down: entry.down)
            }
            self.activeMedia?.touch(contacts)
        }
    }
    func press(_ control: CarPlayControl) {
        queue.async { [weak self] in
            guard let self, let media = self.activeMedia else { self?.log(CWL("CarPlay 尚未连接，无法发送「{1}」", [String(describing: control.title)])); return }
            let knobUp = CarPlayInfo.knobReport()
            switch control {
            case .home: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(home: true), release: knobUp)
            case .back: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(back: true), release: knobUp)
            case .select: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(select: true), release: knobUp)
            case .knobPrevious: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: -1), release: knobUp)
            case .knobNext: media.pressHID(CarPlayInfo.HID.knob, CarPlayInfo.knobReport(wheel: 1), release: knobUp)
            case .previous: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
            case .playPause: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
            case .next: media.pressHID(CarPlayInfo.HID.media, Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
            case .siri: media.requestSiri()
            case .hookSwitch: media.pressHID(CarPlayInfo.HID.telephony, Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
            }
        }
    }
    /// Day/night appearance for CarPlay. Remembered across sessions and sent once the event channel is up.
    func setNightMode(_ night: Bool) {
        queue.async { [weak self] in
            guard let self, self.nightMode != night else { return }
            self.nightMode = night
            self.sessions.values.forEach { $0.media?.setNightMode(night) }
        }
    }
    /// Thread-safe entry for decoders (local display, browser viewers) that need a fresh keyframe.
    func requestKeyFrame(reason: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let media = self.activeMedia, media.browserScreens?.showingMap == true {
                media.requestMapKeyFrame()
            }
            self.requestKeyFrameOnQueue(reason: reason)
        }
    }
    private func requestKeyFrameOnQueue(reason: String) {
        let now = DispatchTime.now()
        if keyframeWantedSince == nil { keyframeWantedSince = now; keyframeAttempts = 0; keyframeReason = reason }
        // 250 ms throttle: several viewers recovering together share one request.
        if let last = keyframeLastSent, now.uptimeNanoseconds - last.uptimeNanoseconds < 250_000_000 { return }
        sendKeyFrameRequest()
    }
    private func sendKeyFrameRequest() {
        guard keyframeWantedSince != nil else { return }
        guard let media = sessions.values.first(where: { $0.media?.hasEventChannel == true })?.media else { return }
        keyframeAttempts += 1
        keyframeLastSent = .now()
        guard media.requestKeyFrame() else { return }
        if keyframeAttempts == 1 { log(CWL("已请求关键帧（{1}）", [String(describing: keyframeReason)])) }
        guard keyframeAttempts < 8 else {
            log(CWL("iPhone 未响应关键帧请求（已重试 {1} 次），等待自然关键帧", [String(describing: keyframeAttempts)]))
            keyframeWantedSince = nil; return
        }
        let run = generation
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.generation == run, self.keyframeWantedSince != nil else { return }
            self.sendKeyFrameRequest()
        }
    }
    private func keyframeArrived() {
        guard let since = keyframeWantedSince else { return }
        keyframeWantedSince = nil
        let ms = (DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000
        log(CWL("关键帧已到达（{1} ms，{2} 次请求）", [String(describing: ms), String(describing: keyframeAttempts)]))
    }
    private static func containsRandomAccess(_ accessUnit: Data, codec: VideoCodec) -> Bool {
        (try? AnnexB.units(in: accessUnit))?.contains { codec.isRandomAccess($0) } ?? false
    }
    private func stopOnQueue() {
        stopBackgroundVideoMonitor()
        DispatchQueue.main.async { [weak self] in self?.discoveryService?.stop(); self?.discoveryService = nil }
        generation = UUID(); listener?.cancel(); listener = nil
        videoOutput.stop()
        carLife.stop()
        zeeho.stop()
        zeeho62.stop()
        keyTranslator?.reset()
        keyTranslator = nil
        resetFirstFrameLog()
        ninebot.stop()
        motorcycle.stop()
        motorcyclePXC.stop()
        cfmoto5.stop()
        cfmoto62.stop()
        tailing.stop()
        carLink.stop()
        #if DEBUG
        diagnosticStarted = ProcessInfo.processInfo.systemUptime
        diagnosticCPU = TailingPerformanceDiagnostics.cpuTime()
        diagnosticFrames = 0; diagnosticBytes = 0; diagnosticPreviousArrival = nil
        diagnosticGap = 0; diagnosticWork = 0; diagnosticMainDelay = 0; diagnosticMainWork = 0
        #endif
        localSkipping = false; keyframeWantedSince = nil; keyframeLastSent = nil; keyframeAttempts = 0
        touchSlots.reset()
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        sessions.values.forEach { $0.media?.stop() }; sessions.removeAll()
    }
    private final class SessionState {
        var parser = RTSPParser()
        var authenticated = false
        var setup: PairSetup?
        var verify: PairVerify?
        var cipher: ControlCipher?
        var media: CarPlayMediaSession?
        var peerAddress = ""
        init(credentials: AirPlayCredentials?) {
            if let credentials {
                setup = PairSetup(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try credentials.saveController($0, key: $1)
                }
                verify = PairVerify(identifier: credentials.identifier, signingKey: credentials.signingKey) {
                    try? credentials.controller($0)
                }
            }
        }
    }
    private func receive(_ connection: NWConnection, id: UUID, state: SessionState,
                         configuration: ReceiverConfiguration, identity: AccessoryIdentity) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            do {
                if let data, !data.isEmpty {
                    // 1.5.72：CarPlay 控制通道字节级抓包（读方向）。
                    ProtocolTrace.shared.record(direction: "← CarPlay", port: 7000, data: data)
                    var input = data
                    while true {
                        let plaintext = try state.cipher?.receive(input) ?? input
                        guard let request = try state.parser.append(plaintext, maximumRequests: 1).first else { break }
                        let isFeedback = request.method == "POST" && request.target.hasPrefix("/feedback")
                        if isFeedback {
                            // 1.5.68：/feedback 每秒一次，合并日志，每 30 次提示一条。
                            self.feedbackTicks &+= 1
                            if self.feedbackTicks % 30 == 0 {
                                self.log(CWL("反馈心跳已合并 ×{1}", [String(self.feedbackTicks)]))
                            }
                        } else {
                            self.log(CWL("{1} {2} [{3} 字节]", [String(describing: request.method), String(describing: request.target.prefix(100)), String(describing: request.body.count)]))
                        }
                        let response = try self.respond(request, state: state, configuration: configuration, identity: identity)
                        let encoded = response.encoded(for: request)
                        let wire = try state.cipher?.encrypt(encoded) ?? encoded
                        // 1.5.72：CarPlay 控制通道字节级抓包（写方向）。
                        ProtocolTrace.shared.record(direction: "→ CarPlay", port: 7000, data: wire)
                        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                            if let error { self?.log(CWL("控制通道写入失败：{1}", [String(describing: error.localizedDescription)])); connection.cancel() }
                        })
                        input = Data()
                        if state.cipher == nil, let keys = state.verify?.keys {
                            // M4 is plaintext. Only subsequent bytes use the negotiated record keys.
                            state.cipher = ControlCipher(readKey: keys.read, writeKey: keys.write)
                            input = state.parser.takeBufferedData()
                            self.log(CWL("Pair-Verify 已通过，已启用加密控制"))
                            DispatchQueue.main.async { [weak self] in self?.onCarPlayStage?(2) }
                        }
                    }
                }
                if complete || error != nil { connection.cancel(); self.connections.removeValue(forKey: id) }
                else { self.receive(connection, id: id, state: state, configuration: configuration, identity: identity) }
            } catch {
                self.log(CWL("控制连接被拒绝：{1}", [String(describing: error)])); connection.cancel(); self.connections.removeValue(forKey: id)
            }
        }
    }
    /// 1.6.15：把当前选定的一路画面送到所有外部输出；默认关闭副屏地图时仍由主屏直接调用。
    private func appendToOutputs(_ data: Data, codec: VideoCodec, keyframe: Bool,
                                 configuration: ReceiverConfiguration) {
        videoOutput.append(data, codec: codec)
        if configuration.zeehoAddress != nil {
            if configuration.zeehoProfile == .zeeho62 { zeeho62.append(data, codec: codec, keyframe: keyframe) }
            else { zeeho.append(data, codec: codec, keyframe: keyframe) }
        }
        if configuration.ninebotAddress != nil { ninebot.append(data, codec: codec, keyframe: keyframe) }
        if let profile = configuration.motorcycleProfile {
            if profile.transport == .easyConn { motorcyclePXC.append(data, codec: codec, keyframe: keyframe) }
            else { motorcycle.append(data, codec: codec, keyframe: keyframe) }
        }
        if let cfmoto = configuration.cfmotoProfile {
            let output = cfmoto == .sixInch ? cfmoto62 : cfmoto5
            output.append(data, codec: codec, keyframe: keyframe)
        }
        if configuration.tailingAddress != nil { tailing.append(data, codec: codec) }
        if configuration.carLifeEnabled { carLife.append(data, codec: codec) }
        if configuration.carLinkRelayAddress != nil { carLink.append(data, codec: codec) }
    }

    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,
                         identity: AccessoryIdentity) throws -> RTSPResponse {
        switch (request.method, request.target.components(separatedBy: "?")[0]) {
        case ("OPTIONS", _): return RTSPResponse()
        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if state.media == nil {
                let media = CarPlayMediaSession(queue: queue, secret: secret, peerAddress: state.peerAddress,
                                                audioEnabled: configuration.audioEnabled, hevc: configuration.videoCodec == .h265,
                                                useUptimeClock: configuration.usesLocalIOS16UptimeClock,
                                                tracksOpeningPicture: configuration.usesLocalIOS16OpeningRecovery)
                media.onLog = { [weak self] in self?.log($0) }
                media.onVideoStreamRequested = { [weak self] in
                    if configuration.usesLocalIOS16OpeningRecovery {
                        self?.log(CWL("[EXP] iOS 16 启动：收到视频画面请求"))
                    }
                    DispatchQueue.main.async { self?.onCarPlayVideoStreamRequested?() }
                }
                if configuration.browserAudio {
                    media.onBrowserAudio = { [weak self] stream, buffer, stamp in
                        self?.videoOutput.appendAudio(buffer, stream: stream, stamp: stamp)
                    }
                }
                if let nightMode { media.setNightMode(nightMode) }
                if configuration.externalMapEnabled {
                    media.onResumeBrowserMain = { [weak self, weak media, weak state] in
                        guard let self, let media, let state, state.media === media else { return }
                        self.log(CWL("副屏地图已断开，请求主屏新画面"))
                        self.requestKeyFrameOnQueue(reason: CWL("副屏切回主屏"))
                    }
                    media.browserScreens = BrowserScreenRouter { [weak self, weak media, weak state] data, codec, map, changed in
                        guard let self, let media, let state, state.media === media else { return }
                        if changed {
                            self.log(map ? CWL("外接画面切换到副屏地图") : CWL("外接画面切换到主屏"))
                            if configuration.videoOutputPort != nil {
                                self.videoOutput.switchBrowserScreen(codec: codec, map: map)
                            }
                        }
                        let keyframe = changed || Self.containsRandomAccess(data, codec: codec)
                        if keyframe { self.keyframeArrived() }
                        self.noteFirstCarPlayFrame(bytes: data.count, codec: codec, keyframe: keyframe)
                        if media.projectedVideo.received(map: map, now: ProcessInfo.processInfo.systemUptime) {
                            self.log(CWL("后台外接视频源 {1} 再次收到画面", [map ? "111" : "110"]))
                        }
                        self.appendToOutputs(data, codec: codec, keyframe: keyframe, configuration: configuration)
                    }
                }
                media.onVideo = { [weak self, weak media, weak state] data, codec in
                    guard let self, let media, let state, state.media === media else { return }
                    #if DEBUG
                    let diagnosticArrival = ProcessInfo.processInfo.systemUptime
                    defer { self.recordPerformance(arrival: diagnosticArrival, bytes: data.count,
                        work: ProcessInfo.processInfo.systemUptime - diagnosticArrival) }
                    #endif
                    let keyframe = Self.containsRandomAccess(data, codec: codec)
                    if let router = media.browserScreens {
                        router.receive(data, codec: codec, map: false)
                    } else {
                        if keyframe { self.keyframeArrived() }
                        self.noteFirstCarPlayFrame(bytes: data.count, codec: codec, keyframe: keyframe)
                        if media.projectedVideo.received(map: false, now: ProcessInfo.processInfo.systemUptime) {
                            self.log(CWL("后台外接视频源 110 再次收到画面"))
                        }
                        self.appendToOutputs(data, codec: codec, keyframe: keyframe, configuration: configuration)
                    }
                    guard self.localVideoEnabled else { return }
                    if self.localSkipping {
                        guard keyframe, self.localInFlight < self.maximumLocalInFlight / 2 else { return }
                        self.localSkipping = false
                    } else if self.localInFlight >= self.maximumLocalInFlight, !keyframe {
                        self.localSkipping = true
                        self.requestKeyFrameOnQueue(reason: CWL("本机显示积压"))
                        return
                    }
                    self.localInFlight += 1
                    DispatchQueue.main.async { [weak self] in
                        #if DEBUG
                        let mainStarted = ProcessInfo.processInfo.systemUptime
                        #endif
                        self?.onVideo?(data, codec)
                        #if DEBUG
                        let mainElapsed = ProcessInfo.processInfo.systemUptime - mainStarted
                        #endif
                        self?.queue.async { [weak self] in
                            if let self {
                                self.localInFlight = max(0, self.localInFlight - 1)
                                #if DEBUG
                                self.diagnosticMainDelay = max(self.diagnosticMainDelay, mainStarted - diagnosticArrival)
                                self.diagnosticMainWork = max(self.diagnosticMainWork, mainElapsed)
                                #endif
                            }
                        }
                    }
                }
                state.media = media
            }
            return RTSPResponse(body: try state.media!.setup(request.body), contentType: "application/x-apple-binary-plist")
        case ("RECORD", _):
            guard state.media != nil else { throw ProtocolError.malformed(CWL("在 SETUP 前收到 RECORD")) }
            log(CWL("已接受 CarPlay RECORD，正在等待视频"))
            if configuration.usesLocalIOS16OpeningRecovery {
                log(CWL("[EXP] iOS 16 启动：播放开始已接受"))
            }
            DispatchQueue.main.async { [weak self] in self?.onCarPlayStage?(3) }
            return RTSPResponse()
        case ("POST", "/pair-setup"):
            guard state.cipher == nil, let setup = state.setup else { throw ProtocolError.malformed(CWL("pair-setup 不可用")) }
            let fields = try TLV8.decode(request.body)
            log(CWL("Pair-Setup 状态 {1}，方法 {2}", [String(describing: fields[6]?.first ?? 0), String(describing: fields[0]?.first.map(String.init) ?? CWL("缺失"))]))
            let body = try setup.handle(request.body)
            if setup.complete { log(CWL("Pair-Setup 已完成，已保存通过验证的控制端")) }
            return RTSPResponse(body: body, contentType: "application/pairing+tlv8")
        case ("POST", "/pair-verify"):
            guard state.cipher == nil, let verify = state.verify else { throw ProtocolError.malformed(CWL("pair-verify 不可用")) }
            return RTSPResponse(body: try verify.handle(request.body), contentType: "application/pairing+tlv8")
        case ("GET", "/info"), ("POST", "/info"):
            let info = CarPlayInfo.build(configuration)
            return RTSPResponse(body: try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0),
                                contentType: "application/x-apple-binary-plist")
        case ("POST", "/auth-setup"):
            let body = try MFiSAP.respond(to: request.body, identity: identity)
            state.authenticated = true
            log(CWL("已生成 MFiSAP 响应，正在等待 iPhone 接受"))
            return RTSPResponse(body: body)
        case ("POST", "/feedback"):
            if let feedback = try state.media?.feedback() {
                return RTSPResponse(body: feedback, contentType: "application/x-apple-binary-plist")
            }
            return RTSPResponse()
        case ("POST", "/command"):
            guard state.cipher != nil else { throw ProtocolError.malformed(CWL("验证完成前收到 command")) }
            if let command = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let type = command["type"] as? String ?? CWL("未知")
                log(CWL("CarPlay 命令：{1}；字段：{2}", [String(describing: type), String(describing: command.keys.sorted().joined(separator: ", "))]))
                if type == "requestUI" {
                    let url = (command["params"] as? [String: Any])?["url"] as? String
                    // "videoplayback:" is the parked-video player, which CarWithin does not offer.
                    if url == nil || url?.hasPrefix("videoplayback") == false {
                        DispatchQueue.main.async { [weak self] in self?.onCarUIRequested?() }
                    }
                }
                if type == "modesChanged", let params = command["params"] as? [String: Any] {
                    for resource in params["resources"] as? [[String: Any]] ?? [] {
                        let fields = ["resourceID", "entity", "permanentEntity"].compactMap { key -> String? in
                            guard let value = resource[key] as? NSNumber else { return nil }
                            return "\(key)=\(value)"
                        }
                        log(CWL("CarPlay 资源：{1}", [String(describing: fields.joined(separator: ", "))]))
                    }
                }

            }
            return RTSPResponse()
        case ("TEARDOWN", _):
            // Log only protocol structure, never arbitrary values or credentials.
            if let values = try? PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any] {
                let types = (values["streams"] as? [[String: Any]])?.compactMap { ($0["type"] as? NSNumber)?.intValue }
                log("CarPlay TEARDOWN details: keys=\(values.keys.sorted().joined(separator: ",")); streams=\(types.map { String(describing: $0) } ?? "absent (entire media session)")")
            } else {
                log("CarPlay TEARDOWN details: no property-list dictionary; bytes=\(request.body.count)")
            }
            if try state.media?.teardown(request.body) == true {
                state.media = nil
                log("CarPlay TEARDOWN: all media stopped; control connection may remain open")
            }
            return RTSPResponse()
        default:
            log(CWL("尚未实现：{1} {2}；未占用会话", [String(describing: request.method), String(describing: request.target.prefix(80))]))
            return RTSPResponse(status: 501, reason: "Not Implemented")
        }
    }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }

    private func resetFirstFrameLog() {
        firstFrameLock.lock()
        loggedFirstCarPlayFrame = false
        firstFrameLock.unlock()
        feedbackTicks = 0
    }
    private var feedbackTicks: UInt32 = 0

    /// 通用诊断：CarPlay 视频链路到底有没有出首帧。只记一次，不改流程。
    private func noteFirstCarPlayFrame(bytes: Int, codec: VideoCodec, keyframe: Bool) {
        firstFrameLock.lock()
        if loggedFirstCarPlayFrame {
            firstFrameLock.unlock()
            return
        }
        loggedFirstCarPlayFrame = true
        firstFrameLock.unlock()
        log(CWL("收到 CarPlay 首帧：{1} 字节 · {2}{3}", [
            String(bytes),
            String(describing: codec.displayName),
            keyframe ? CWL(" · 关键帧") : ""
        ]))
    }
}
