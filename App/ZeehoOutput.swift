import CoreImage
import Foundation
import VideoToolbox
import AVFoundation
import UIKit

/// Keeps encoding and the instrument's TCP frame requests off the CarPlay receive queue.
final class ZeehoOutput {
    private let queue = DispatchQueue(label: "CarWithin.zeeho", qos: .userInitiated)
    private var session: Session?
    private var bmsImage: CGImage?
    private var bmsConfiguration = ANTBMSCardConfiguration()

    func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
        bmsImage = image; bmsConfiguration = configuration
        let current = session
        queue.async { current?.setBMSOverlay(image, configuration: configuration) }
    }

    /// 1.6.13：只清当前极核输出会话的可重建画面缓存；不清连接、编码器或当前一帧。
    func discardRenderCaches() {
        guard let current = session else { return }
        queue.async { [weak self, weak current] in
            guard let self, let current, self.session === current else { return }
            current.discardRenderCaches()
        }
    }

    /// 黑屏检测：CarPlay 源画面连续全黑时回调一次（主线程由接收端处理）。
    var onBlackFrames: (() -> Void)?
    /// 诊断页状态变化：true=车机正在显示诊断页，false=已切回 CarPlay 画面。
    /// 由输出队列回调，接收方自行切主线程。
    var onDiagnosticPageShown: ((Bool) -> Void)?

    /// 运行中切换车机诊断页（传 nil 恢复 CarPlay）：会话内切换，不重连 PXC。
    func setDiagnosticPage(_ page: ZeehoDiagnosticPage?) {
        let current = session
        queue.async { current?.setDiagnosticPage(page) }
    }

    deinit { stop() }

    func start(localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
               frameRate: ZeehoFrameRate = .fps25,
               bitrateOverride: Int? = nil, encodeProfile: ZeehoEncodeProfile = .baseline,
               videoMode: ZeehoVideoMode = .transcode, sourceSize: InstrumentFrameSize? = nil,
               testPattern: Bool = false, testLabel: String? = nil, intro: Bool = false, introStatic: Bool = false,
               diagnosticPage: ZeehoDiagnosticPage? = nil,
               phone: TailingPhoneInfo, onState: @escaping (String) -> Void,
               onLog: @escaping (String) -> Void, onStats: ((Double, Int) -> Void)? = nil,
               onFrameSent: (() -> Void)? = nil,
               onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
               onBlackFrames: (() -> Void)? = nil,
               onCarPlayMissing: (() -> Void)? = nil,
               requestKeyframe: @escaping () -> Void) {
        stop()
        // 自动档按像素数放大码率（2048×968 是旧款 1024×480 的 4 倍，再留余量给文字边缘），
        // 手动档直接采用用户选的 Mbit/s；上限 24 Mbit/s 是为了压住帧率抖动。
        let automatic = min(24_000_000, Int((Double(frameRate.bitrate) * profile.bitrateScale).rounded()))
        let bitrate = bitrateOverride ?? automatic
        let level: CFString = encodeProfile == .main
            ? kVTProfileLevel_H264_Main_AutoLevel
            : kVTProfileLevel_H264_Baseline_AutoLevel
        let next = Session(queue: queue, localAddress: localAddress, targetAddress: targetAddress,
                           profile: profile, frameRate: frameRate, videoMode: videoMode,
                           sourceSize: sourceSize ?? profile.preferredSize, bitrate: bitrate,
                           prioritizeQuality: profile.prioritizesEncodingQuality,
                           profileLevel: level, encodeProfileName: encodeProfile.title, phone: phone,
                           testPattern: testPattern, testLabel: testLabel, intro: intro, introStatic: introStatic,
                           diagnosticPage: diagnosticPage, onDiagnosticPageShown: onDiagnosticPageShown,
                           onState: onState, onLog: onLog, onStats: onStats,
                           onFrameSent: onFrameSent, onKeyEvent: onKeyEvent,
                           onBlackFrames: onBlackFrames, onCarPlayMissing: onCarPlayMissing,
                           requestKeyframe: requestKeyframe)
        session = next
        let overlay = bmsImage, configuration = bmsConfiguration
        queue.async {
            next.setBMSOverlay(overlay, configuration: configuration)
            next.start()
        }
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

    /// 回前台/解锁等时机：如果已经很久没有拉帧，主动让会话断开重连（不重启 CarPlay）。
    func reconnectIfStale(threshold: TimeInterval) {
        session?.reconnectIfStale(threshold: threshold)
    }

    /// 投屏保持：重发一次「开始投屏」，把仪表拉回投屏页。
    func reassertMirror(reason: String) {
        session?.reassertMirror(reason: reason)
    }

    /// 只读探测：发候选查询命令，回包写日志。
    func probeControlCommands() {
        session?.probeControlCommands()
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

        // 1.5.7：PXC 连接可替换——第一次没回 10711 时只重连 PXC，不重启 CarPlay。
        private let localAddress: String
        private let targetAddress: String
        private let displayProfile: TailingDisplayProfile
        private let phone: TailingPhoneInfo
        private let connectionLock = NSLock()
        private var _connection: TailingConnection
        private var connection: TailingConnection {
            get { connectionLock.withLock { _connection } }
            set { connectionLock.withLock { _connection = newValue } }
        }
        private var frameRate: ZeehoFrameRate
        private let onBlackFrames: (() -> Void)?
        private var blackFrameRun = 0
        private var blackReported = false
        private var carPlayMissingLogged = false
        private var carPlayMissingAlerted = false
        private let onCarPlayMissing: (() -> Void)?
        private let sourceSize: InstrumentFrameSize
        private var bitrate: Int
        private var codecFailureCount = 0
        private var didCodecFallback = false
        private let prioritizeQuality: Bool
        private let profileLevel: CFString
        private let encodeProfileName: String
        /// 测试投屏：不依赖 CarPlay，直接用生成的测试画面推流。
        private let testPattern: Bool
        private let testLabel: String?
        /// 启动开场动画/说明图：先推 boot.mp4 和说明画布，CarPlay 就绪后在同一会话切过去。
        private let intro: Bool
        private let introStatic: Bool
        private var wasIntroActive = false
        private var introSource: ZeehoIntroSource?
        private var introStartedAt = ProcessInfo.processInfo.systemUptime
        /// 本次会话已经播过开场动画：断开重连后不再重播。
        private var introAttempted = false
        private let diagnosticCanvas = ZeehoDiagnosticCanvas()
        /// 诊断页：非 nil 时车机画面改用黑底诊断页，CarPlay 帧继续解码但不发送。
        private var diagnosticPage: ZeehoDiagnosticPage?
        private let onDiagnosticPageShown: ((Bool) -> Void)?
        private var diagnosticLastActive = false
        private var diagnosticPendingShown: Bool?
        /// 上一次连上的媒体尺寸：变化时重建编码器。
        private var lastStreamSize: InstrumentFrameSize?
        private let testCanvas = TestPatternCanvas()
        private let onStats: ((Double, Int) -> Void)?
        private let onFrameSent: (() -> Void)?
        private let onKeyEvent: ((ZeehoKeyEvent) -> Void)?
        private var usesRelay: Bool
        private var isRelaying: Bool { lock.withLock { usesRelay } }
        private let relayCondition = NSCondition()
        private var relayBuffer = ZeehoRelayBuffer()
        private var relayParameters = VideoParameterSets(codec: .h264)
        private var relayValidated = false
        private var relayError: Error?
        private var relayInputFrames = 0
        private var relayKeyframeRequestedAt = -Double.infinity
        private var relayPullTime = 0.0
        private var relayWriteTime = 0.0
        private var decoder: TailingH264Decoder?
        /// 1.5.74：连续解码失败计数（成功即清零），用于持续黑屏提示。
        private var decodeFailureCount = 0
        private var encoder: H264Encoder?
        private var parameters = VideoParameterSets(codec: .h264)
        private var waitingForIDR = true
        private var latest: CVPixelBuffer?
        private let canvas = InstrumentVideoCanvas()
        private var fresh = false
        private let origin = ProcessInfo.processInfo.systemUptime
        private var lastFrame = -Double.infinity
        private var lastKeyframe = -Double.infinity
        private var lastCodecFailure = -Double.infinity
        private var nextHeartbeat = 0.0
        private var counter: UInt32 = 0
        private var loggedSource = false
        private var lastReply: Double?
        private var sentPicture = false
        private var status = ""

        init(queue: DispatchQueue, localAddress: String, targetAddress: String, profile: TailingDisplayProfile,
             frameRate: ZeehoFrameRate,
             videoMode: ZeehoVideoMode, sourceSize: InstrumentFrameSize, bitrate: Int,
             prioritizeQuality: Bool, profileLevel: CFString, encodeProfileName: String,
             phone: TailingPhoneInfo, testPattern: Bool = false,
             testLabel: String? = nil, intro: Bool = false, introStatic: Bool = false,
             diagnosticPage: ZeehoDiagnosticPage? = nil,
             onDiagnosticPageShown: ((Bool) -> Void)? = nil,
             onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
             onStats: ((Double, Int) -> Void)?, onFrameSent: (() -> Void)?,
             onKeyEvent: ((ZeehoKeyEvent) -> Void)? = nil,
             onBlackFrames: (() -> Void)? = nil,
             onCarPlayMissing: (() -> Void)? = nil,
             requestKeyframe: @escaping () -> Void) {
            self.queue = queue
            self.frameRate = frameRate
            self.onBlackFrames = onBlackFrames
            self.onCarPlayMissing = onCarPlayMissing
            self.sourceSize = sourceSize
            self.bitrate = bitrate
            self.prioritizeQuality = prioritizeQuality
            self.profileLevel = profileLevel
            self.encodeProfileName = encodeProfileName
            self.onStats = onStats
            self.onFrameSent = onFrameSent
            self.onKeyEvent = onKeyEvent
            self.testPattern = testPattern
            self.testLabel = testLabel
            self.intro = intro
            self.introStatic = introStatic
            self.diagnosticPage = diagnosticPage
            self.onDiagnosticPageShown = onDiagnosticPageShown
            self.localAddress = localAddress
            self.targetAddress = targetAddress
            self.displayProfile = profile
            self.phone = phone
            self.usesRelay = profile == .zeehoSEPlus && videoMode.effective(for: frameRate) == .relay && !testPattern && !intro
            self._connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, onKeyEvent: onKeyEvent, log: onLog)
            self.onState = onState
            self.onLog = onLog
            self.requestKeyframe = requestKeyframe
        }

        // Output-queue only. Once compositing is needed, remain in transcode
        // until the next session to avoid switching codecs on a dependent P-frame.
        func setBMSOverlay(_ image: CGImage?, configuration: ANTBMSCardConfiguration) {
            canvas.setBMSOverlay(image, configuration: configuration)
            guard image != nil else { return }
            let switched = lock.withLock {
                guard usesRelay else { return false }
                usesRelay = false
                return true
            }
            if switched {
                relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
                onLog(CWL("BMS 电池卡片已启用，本次极核输出自动改用兼容转码"))
                requestKeyframe()
            }
        }

        /// 输出队列：清掉画面底板里可重新生成的缓冲池和静态图缓存，并记录前后物理内存。
        func discardRenderCaches() {
            let before = ProjectionMemory.footprintMiB().map(String.init) ?? "-"
            canvas.discardRenderCaches()
            let after = ProjectionMemory.footprintMiB().map(String.init) ?? "-"
            onLog(CWL("极核画面缓存已清理 · 程序物理内存 {1} → {2} MB", [before, after]))
        }

        /// 输出队列：切换诊断页帧源（传 nil 恢复 CarPlay）。进入/退出后下一帧强制关键帧。
        func setDiagnosticPage(_ page: ZeehoDiagnosticPage?) {
            var relaySwitched = false
            lock.withLock {
                let wasActive = diagnosticPage != nil
                diagnosticPage = page
                if !wasActive, page != nil, usesRelay {
                    usesRelay = false
                    relaySwitched = true
                }
            }
            if relaySwitched {
                relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
                onLog(CWL("诊断页需要转码，已关闭 H.264 原码流直传"))
                requestKeyframe()
            }
        }

        /// 第一帧真正发出去之后再通知页面切换成功，避免「切了但没出画」被误判。
        private func flushDiagnosticTransition() {
            guard let shown = diagnosticPendingShown else { return }
            diagnosticPendingShown = nil
            onDiagnosticPageShown?(shown)
        }

        func start() {
            report(CWL("正在连接极核仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                // 1.5.7：第一次没回 10711 时只重连 PXC（保留 CarPlay 与编码器）。
                // 1.5.8：已在投屏阶段断开（仪表熄屏/关机）时，进入最长 3 分钟的等待恢复循环。
                var attempt = 0
                var connected = false
                var recoveryUntil: Date?
                while active {
                    attempt += 1
                    connected = false
                    do {
                        let size = try connection.start()
                        connected = true
                        if let last = lastStreamSize, last != size {
                            encoder?.invalidate(); encoder = nil
                            lock.withLock { encoded = nil }
                            onLog(CWL("媒体尺寸由 {1} 变为 {2}，重建编码器", [String(describing: last), String(describing: size)]))
                        }
                        lastStreamSize = size
                        // 重连后清掉上一段的帧率统计，避免第一帧报出一个巨大的时间差。
                        lastReply = nil
                        counter = 0
                        sentPicture = false
                        if attempt > 1 { onLog(CWL("极核第 {1} 次尝试连上仪表", [String(attempt)])) }
                        if intro && !testPattern && !introAttempted {
                            introAttempted = true
                            introStartedAt = ProcessInfo.processInfo.systemUptime
                        queue.sync { introSource = ZeehoIntroSource(size: size, staticOnly: introStatic) }
                        introSource?.startAudio()
                        report(introStatic ? "仪表已连接 · \(size)，显示等待提示…" : "仪表已连接 · \(size)，播放开场动画…")
                    } else {
                        report("仪表已连接 · \(size)，等待 CarPlay 画面…")
                    }
                    if isRelaying, sourceSize != size {
                        lock.withLock { usesRelay = false }
                        onLog("直传尺寸 \(sourceSize) 与仪表 \(size) 不同，本次改用兼容转码")
                        requestKeyframe()
                    }
                    if isRelaying {
                        onLog("极核使用 H.264 原码流直传，不执行手机端解码、缩放或编码；仪表兼容性需实测")
                        try runRelay(size: size)
                    }
                    if active {
                        onLog("极核使用兼容转码，CarPlay 源画面 \(sourceSize)，仪表输出 \(size)")
                        var first = true
                        var nextFrame = ProcessInfo.processInfo.systemUptime
                        let keepMirror: Bool = {
                            if let value = UserDefaults.standard.object(forKey: "autoWakeEnabled") as? Bool { return value }
                            return (UserDefaults.standard.object(forKey: "zeehoKeepMirror") as? Bool) ?? true
                        }()
                        var nextReassert = ProcessInfo.processInfo.systemUptime + 30
                        while active {
                            // 上游 1.0.8：每帧一层 autoreleasepool，避免 IOSurface/CIImage 滞留
                            // 导致的 VideoToolbox -12912、媒体服务重置和闪退。
                            let shouldStop = try autoreleasepool { () throws -> Bool in
                                try connection.checkHealth()
                                let elapsed = ProcessInfo.processInfo.systemUptime - introStartedAt
                                let state = queue.sync { () -> (Bool, Bool, ZeehoDiagnosticPage?) in
                                    let carPlayReady = latest != nil
                                    // 没出画就一直显示欢迎动画，不切黑。
                                    let introActive = introSource.map { source -> Bool in
                                        if !carPlayReady { return true }
                                        return !source.canUseCarPlay(hasCarPlay: true, elapsed: elapsed)
                                    } ?? false
                                    return (carPlayReady, introActive, lock.withLock { diagnosticPage })
                                }
                                let pageActive = state.2 != nil
                                if pageActive != diagnosticLastActive {
                                    diagnosticLastActive = pageActive
                                    diagnosticPendingShown = pageActive
                                    first = true
                                    onLog(pageActive ? CWL("车机切到黑底诊断页") : CWL("车机切回 CarPlay 画面"))
                                }
                                if wasIntroActive && !state.1 {
                                    wasIntroActive = false
                                    queue.sync {
                                        introSource?.stopAudio()
                                        introSource = nil
                                        encoder?.invalidate()
                                        encoder = nil
                                    }
                                    first = true
                                    requestKeyframe()
                                    onLog(CWL("开场动画结束，切换到 CarPlay 画面并重建编码器"))
                                } else if state.1 {
                                    wasIntroActive = true
                                }
                                if !state.0, !pageActive {
                                    if elapsed > 10, !carPlayMissingLogged {
                                        carPlayMissingLogged = true
                                        onLog(CWL("[CARPLAY] 10 秒没有源画面，继续显示欢迎动画"))
                                    }
                                    if elapsed > 30, !carPlayMissingAlerted {
                                        carPlayMissingAlerted = true
                                        onLog(CWL("[CARPLAY] 30 秒仍没有源画面，CarPlay 可能没有出画"))
                                        onCarPlayMissing?()
                                    }
                                }
                                let ready = testPattern || state.0 || state.1 || pageActive
                                if !ready { Thread.sleep(forTimeInterval: 0.05); return false }
                                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                                if remaining > 0 { Thread.sleep(forTimeInterval: min(remaining, 0.04)); return false }
                                let pullBegan = ProcessInfo.processInfo.systemUptime
                                try connection.waitForH264Request()
                                // 投屏保持：拉帧停顿后恢复，说明仪表可能刚亮屏，立即重发开始投屏；
                                // 平时每 30 秒补发一次，把停在主页的仪表拉回投屏页。
                                if keepMirror {
                                    let now = ProcessInfo.processInfo.systemUptime
                                    let pullWait = now - pullBegan
                                    if pullWait > 3 {
                                        onLog(CWL("[KEEP] 拉帧停顿 {1}s 后恢复，立即重发开始投屏",
                                                  [String(format: "%.1f", pullWait)]))
                                        connection.reassertMirror(reason: CWL("拉帧恢复"))
                                        nextReassert = now + 30
                                    } else if now >= nextReassert {
                                        connection.reassertMirror(reason: CWL("周期保持"))
                                        nextReassert = now + 30
                                    }
                                }
                                // 开场动画限 15 FPS（1.5.7），降编码负载、少触发 -12905。
                                nextFrame = ProcessInfo.processInfo.systemUptime + 1.0 / Double(max(1, state.1 ? min(15, frameRate.rawValue) : frameRate.rawValue))
                                guard active else { return true }
                                let result = queue.sync { () -> H264EncodedFrame? in
                                    guard active else { return nil }
                                    if let page = lock.withLock({ diagnosticPage }) {
                                        guard let frame = diagnosticCanvas.render(page, width: size.width, height: size.height) else { return nil }
                                        return encode(frame, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                    }
                                    if testPattern {
                                        guard let frame = testCanvas.render(width: size.width, height: size.height,
                                                                            fps: frameRate.rawValue,
                                                                            label: testLabel) else { return nil }
                                        return encode(frame, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                    }
                                    if state.1, let introSource,
                                       let frame = introSource.frame(elapsed: elapsed) {
                                        return encode(frame, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                    }
                                    guard let image = latest else { return nil }
                                    return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: first)
                                }
                                guard let result else {
                                    // Preserve the pending pull request until an encodable frame is available.
                                    var recovered: H264EncodedFrame?
                                    // 与春风一致：最多等 3 秒（60 × 0.05s）以容忍锁屏重建期间的编码恢复与关键帧到达。
                                    for _ in 0..<60 where active && recovered == nil {
                                        Thread.sleep(forTimeInterval: 0.05)
                                        recovered = autoreleasepool {
                                            queue.sync {
                                                guard let image = latest else { return nil }
                                                return encode(image, size: size, at: ProcessInfo.processInfo.systemUptime, forceKeyframe: true)
                                            }
                                        }
                                    }
                                    guard let recovered else { throw TailingError.timeout(CWL("等待 H.264 编码画面")) }
                                    try connection.sendH264(recovered.data)
                                    noteSentFrame(recovered.data.count, size: size)
                                    first = false
                                    reportFrameSent(size: size)
                                    onFrameSent?()
                                    flushDiagnosticTransition()
                                    return false
                                }
                                try connection.sendH264(result.data)
                                noteSentFrame(result.data.count, size: size)
                                first = false
                                reportFrameSent(size: size)
                                onFrameSent?()
                                flushDiagnosticTransition()
                                return false
                            }
                            if shouldStop { break }
                        }
                    }
                    break
                } catch {
                    let raw = error.localizedDescription
                    connection.close()
                    guard active else { break }
                    // 连接阶段失败：最多 3 次只重连 PXC。
                    if !connected, attempt < 3, Self.retryablePXC(raw) {
                        onLog(CWL("极核连接失败（原始）：{1}；0.6 秒后只重连 PXC（第 {2}/{3} 次）",
                                  [raw, String(attempt + 1), String(3)]))
                        report(CWL("正在重连极核仪表（第 {1}/{2} 次）…",
                                   [String(attempt + 1), String(3)]))
                        connection = makeConnection()
                        Thread.sleep(forTimeInterval: 0.6)
                        continue
                    }
                    // 已在投屏阶段断开（仪表熄屏/关机、Wi-Fi 抖动）：进入 3 分钟等待恢复循环。
                    if connected, Self.retryablePXC(raw) {
                        if recoveryUntil == nil { recoveryUntil = Date().addingTimeInterval(180) }
                        if Date() < recoveryUntil!, attempt < 60 {
                            onLog(CWL("极核仪表暂时离线（{1}）；2 秒后重连 PXC（第 {2} 次）",
                                      [raw, String(attempt + 1)]))
                            report(CWL("仪表暂时离线，正在等待恢复…（第 {1} 次）",
                                       [String(attempt + 1)]))
                            connection = makeConnection()
                            Thread.sleep(forTimeInterval: 2)
                            continue
                        }
                    }
                    let tried = attempt > 1
                        ? CWL("（已自动重连 {1} 次）", [String(attempt)])
                        : ""
                    onLog(CWL("极核连接失败（原始）：{1}{2}", [raw, tried]))
                    report(CWL("极核连接失败：{1}{2}",
                               [String(describing: Self.friendly(raw)), tried]))
                    break
                }
                }
                connection.close()
                queue.async { [self] in close() }
            }
        }

        private var active: Bool { lock.withLock { !cancelled } }

        /// 很久没有拉帧时主动断开当前 PXC，交给 start() 里的恢复循环重连。
        func reconnectIfStale(threshold: TimeInterval) {
            guard active, let last = lastReply else { return }
            let idle = ProcessInfo.processInfo.systemUptime - last
            guard idle > threshold else { return }
            onLog(CWL("回前台时已 {1} 秒没有拉帧，主动重连 PXC", [String(format: "%.0f", idle)]))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.connection.close()
            }
        }

        func reassertMirror(reason: String) {
            connection.reassertMirror(reason: reason)
        }

        func probeControlCommands() {
            connection.probeControlCommands()
        }

        /// 只重建 PXC 连接，不动 CarPlay/编码器。
        private func makeConnection() -> TailingConnection {
            TailingConnection(localIP: localAddress, targetIP: targetAddress,
                              profile: displayProfile, phone: phone,
                              onKeyEvent: onKeyEvent, log: onLog)
        }

        /// 尺寸/身份类错误重连也不会变好；其余（10711 不回、超时、连接被重置）都值得只重连 PXC。
        private static func retryablePXC(_ raw: String) -> Bool {
            for text in ["配置不符", "媒体尺寸", "不支持尺寸", "身份回显", "MFI"] where raw.contains(text) {
                return false
            }
            return true
        }

        func cancel() {
            lock.withLock { cancelled = true }
            relayCondition.lock(); relayCondition.broadcast(); relayCondition.unlock()
            connection.close()
        }

        func append(_ data: Data, keyframe: Bool) {
            if isRelaying {
                guard lock.withLock({ !cancelled && acceptingFrames }) else { return }
                appendRelay(data)
                return
            }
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

        private func appendRelay(_ data: Data) {
            var needsKeyframe = false
            relayCondition.lock()
            defer {
                relayCondition.signal(); relayCondition.unlock()
                if needsKeyframe { requestRelayKeyframe() }
            }
            do {
                var picture: [Data] = []
                for unit in try AnnexB.units(in: data) {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if relayParameters.absorb(unit) {
                            relayBuffer.reset(); relayValidated = false
                        }
                    } else { picture.append(unit) }
                }
                guard relayParameters.isComplete else { needsKeyframe = true; return }
                if !relayValidated {
                    let units = relayParameters.ordered.map { $0 as NSData }
                    let pointers = units.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
                    var description: CMVideoFormatDescription?
                    let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: pointers.count, parameterSetPointers: pointers,
                        parameterSetSizes: units.map(\.length), nalUnitHeaderLength: 4, formatDescriptionOut: &description)
                    guard status == noErr, let description else { throw ConfigurationError("H.264 直传参数无效（\(status)），请改用兼容转码") }
                    let dimensions = CMVideoFormatDescriptionGetPresentationDimensions(description,
                        usePixelAspectRatio: false, useCleanAperture: true)
                    let actual = InstrumentFrameSize(width: Int(dimensions.width.rounded()), height: Int(dimensions.height.rounded()))
                    guard actual == sourceSize else { throw ConfigurationError("H.264 源尺寸 \(actual) 与直传尺寸 \(sourceSize) 不同，请改用兼容转码") }
                    relayValidated = true
                    onLog("极核直传源规格：\(try relayParameters.codecString()) · \(actual)")
                }
                guard picture.contains(where: { [1, 5].contains(Int(VideoCodec.h264.nalType($0) ?? 0)) }) else { return }
                relayInputFrames += 1
                let keyframe = picture.contains { VideoCodec.h264.isRandomAccess($0) }
                var frame = Data()
                for unit in (keyframe ? relayParameters.ordered : []) + picture {
                    frame.append(contentsOf: [0, 0, 0, 1]); frame.append(unit)
                }
                needsKeyframe = relayBuffer.append(frame, keyframe: keyframe)
            } catch {
                relayError = error
            }
        }

        private func requestRelayKeyframe() {
            let now = ProcessInfo.processInfo.systemUptime
            relayCondition.lock()
            let needed = now - relayKeyframeRequestedAt >= 1
            if needed { relayKeyframeRequestedAt = now }
            relayCondition.unlock()
            if needed, active { requestKeyframe() }
        }

        private func nextRelayFrame() throws -> Data? {
            relayCondition.lock(); defer { relayCondition.unlock() }
            if let error = relayError { throw error }
            if let frame = relayBuffer.pop() { return frame }
            _ = relayCondition.wait(until: Date(timeIntervalSinceNow: 0.5))
            if let error = relayError { throw error }
            return relayBuffer.pop()
        }

        private func runRelay(size: InstrumentFrameSize) throws {
            var lastPicture = ProcessInfo.processInfo.systemUptime
            while active && isRelaying {
                try connection.checkHealth()
                guard let frame = try nextRelayFrame() else {
                    guard active, isRelaying else { break }
                    requestRelayKeyframe()
                    if ProcessInfo.processInfo.systemUptime - lastPicture >= 10 {
                        throw ConfigurationError("H.264 直传连续 10 秒未收到完整源画面，请查看锁屏前后日志或改用兼容转码")
                    }
                    continue
                }
                guard active else { break }
                let pullStarted = ProcessInfo.processInfo.systemUptime
                try connection.waitForH264Request()
                let writeStarted = ProcessInfo.processInfo.systemUptime
                try connection.sendH264(frame)
                let now = ProcessInfo.processInfo.systemUptime
                relayPullTime += writeStarted - pullStarted
                relayWriteTime += now - writeStarted
                lastPicture = now
                reportFrameSent(size: size)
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
                if let image { latest = image; fresh = true; decodeFailureCount = 0 }
            } catch {
                decoder?.invalidate()
                decoder = nil
                lock.withLock { decoded = nil; decodeError = nil }
                waitingForIDR = true
                decodeFailureCount += 1
                if decodeFailureCount == 3 {
                    onLog(CWL("解码连续失败 ×3：若持续黑屏，可试 JPEG 会话（实验）"))
                }
                logCodecFailure(CWL("解码"), error)
                requestKeyframe()
            }
        }

        private func encode(_ image: CVPixelBuffer, size: InstrumentFrameSize, at now: Double, forceKeyframe: Bool) -> H264EncodedFrame? {
            // 上游 1.0.8：编码每帧也包 autoreleasepool，避免 CIImage/IOSurface 滞留。
            autoreleasepool { () -> H264EncodedFrame? in
                do {
                if !loggedSource {
                    loggedSource = true
                    let source = InstrumentFrameSize(width: CVPixelBufferGetWidth(image),
                                                     height: CVPixelBufferGetHeight(image))
                    onLog("极核源画面 \(source) → 输出 \(size)\(source == size ? "（一比一）" : "（\(source) 已缩放）")")
                }
                if encoder == nil {
                    guard now - lastCodecFailure >= 0.5 else { return nil }
                    encoder = try H264Encoder(width: size.width, height: size.height,
                                              fps: frameRate.rawValue, bitrate: bitrate,
                                              prioritizeQuality: prioritizeQuality,
                                              profileLevel: profileLevel) { [weak self] result in
                        guard let self else { return }
                        self.lock.withLock { self.encoded = result }
                    }
                    lastKeyframe = -.infinity
                }
                guard let encoder else { return nil }
                try encoder.encode(try fittedImage(image, to: size), presentationTime: CMTime(seconds: now, preferredTimescale: 1_000_000),
                                   forceKeyframe: forceKeyframe || lastKeyframe == -.infinity)
                encoder.complete()
                let result = lock.withLock {
                    defer { encoded = nil }
                    return encoded
                }
                let frame = try result?.get()
                if frame != nil { codecFailureCount = 0 }
                if frame?.isKeyframe == true { lastKeyframe = now }
                return frame
            } catch H264EncoderError.frameDropped {
                return nil
            } catch {
                // -12903 = VideoToolbox 会话失效（多在切前后台时出现）：
                // 立刻丢掉旧会话，下一次编码即重建，并马上向上游请求关键帧，恢复通常 <300ms。
                if introSource != nil {
                    introSource?.stopAudio()
                    introSource = nil
                    // 本次运行后面再启动时直接跳过开场动画（见 OpeningAnimationSettings.failedThisLaunch）。
                    OpeningAnimationSettings.markFailed()
                    onLog(CWL("开场动画编码失败，提前切 CarPlay"))
                }
                let nsError = error as NSError
                encoder?.invalidate()
                encoder = nil
                lastKeyframe = -.infinity
                lock.withLock { encoded = nil }
                if nsError.code == -12903 {
                    codecFailureCount += 1
                    let fallbackEnabled = UserDefaults.standard.object(forKey: "codecAutoFallback") as? Bool ?? true
                    if fallbackEnabled, !didCodecFallback, codecFailureCount >= 2, frameRate.rawValue > 30 {
                        didCodecFallback = true
                        codecFailureCount = 0
                        let fromRate = frameRate.rawValue
                        let fromBitrate = bitrate
                        frameRate = .fps30
                        bitrate = max(6_000_000, bitrate / 2)
                        encoder?.invalidate()
                        encoder = nil
                        lastKeyframe = -.infinity
                        onLog(String(format: "编码器连续失效，降档 %d→30 FPS / %.0f→%.0f Mbit/s 重试（本次会话只降一次）",
                                     fromRate, Double(fromBitrate) / 1_000_000, Double(bitrate) / 1_000_000))
                    }
                    logCodecFailure(CWL("编码器会话失效，已重建并请求关键帧"), error)
                    requestKeyframe()
                } else {
                    logCodecFailure(CWL("编码"), error)
                }
                return nil
                }
            }
        }

        private func fittedImage(_ image: CVPixelBuffer, to size: InstrumentFrameSize) throws -> CVPixelBuffer {
            try canvas.fittedImage(image, width: size.width, height: size.height)
        }

        private func noteSentFrame(_ bytes: Int, size: InstrumentFrameSize) {
            // 诊断页本身就是黑底，不能按 CarPlay 全黑去报警。
            guard lock.withLock({ diagnosticPage == nil }) else {
                blackFrameRun = 0
                blackReported = false
                return
            }
            // 全黑帧在 H.264 下只有 200~400 字节；正常画面至少几 KB。
            let threshold = max(800, size.width * size.height / 400)
            if bytes < threshold {
                blackFrameRun += 1
            } else {
                blackFrameRun = 0
                blackReported = false
            }
            guard blackFrameRun >= 45, !blackReported else { return }
            blackReported = true
            onLog(CWL("[BLACK] CarPlay 源画面疑似全黑（连续 {1} 帧，约 {2} 字节）",
                      [String(blackFrameRun), String(bytes)]))
            onBlackFrames?()
        }

        private func reportFrameSent(size: InstrumentFrameSize) {
            let now = ProcessInfo.processInfo.systemUptime
            if !sentPicture {
                sentPicture = true
                if isRelaying {
                    onLog("极核首帧已发送 · \(size) · H.264 直传 · 源目标 \(frameRate.rawValue) FPS · 码率由 CarPlay 决定")
                } else {
                    let actual = String(format: "%.1f", Double(bitrate) / 1_000_000)
                    onLog("极核首帧已发送 · \(size) · 兼容转码 · 目标 \(frameRate.rawValue) FPS · 码率 \(actual) Mbit/s")
                }
            }
            if let started = lastReply {
                counter &+= 1
                let duration = now - started
                if duration >= 5 {
                    let rate = Double(counter) / duration
                    onLog(String(format: "极核实际发送 %.1f FPS，目标 %d FPS（%.1f 秒 / %u 帧）",
                                 rate, frameRate.rawValue, duration, counter))
                    onStats?(rate, bitrate)
                    // 目标帧率明显跑不动时自动降一档（50→30，30→25），避免一直高负载黑屏/卡顿。
                    if rate < Double(frameRate.rawValue) * 0.5, frameRate.rawValue > 25,
                       !testPattern, introSource == nil,
                       lock.withLock({ diagnosticPage == nil }) {
                        let next: ZeehoFrameRate = frameRate.rawValue >= 45 ? .fps30 : .fps25
                        onLog(String(format: "极核实测 %.1f FPS，低于目标 %d 的一半，降到 %d FPS 重试",
                                     rate, frameRate.rawValue, next.rawValue))
                        frameRate = next
                        encoder?.invalidate()
                        encoder = nil
                        lastKeyframe = -.infinity
                    }
                    if isRelaying {
                        relayCondition.lock()
                        let inputs = relayInputFrames
                        let discarded = relayBuffer.discardedGroups
                        relayInputFrames = 0
                        relayCondition.unlock()
                        onLog(String(format: "极核直传输入 %.1f FPS，拉帧等待 %.1f ms/帧，写入 %.1f ms/帧，累计丢弃积压帧组 %d",
                            Double(inputs) / duration, relayPullTime * 1000 / Double(counter), relayWriteTime * 1000 / Double(counter), discarded))
                        relayPullTime = 0; relayWriteTime = 0
                    }
                    counter = 0
                    lastReply = now
                }
            } else {
                lastReply = now
                relayCondition.lock(); relayInputFrames = 0; relayCondition.unlock()
                relayPullTime = 0; relayWriteTime = 0
            }
            report("正在投屏 · \(size) · H.264 · 目标 \(frameRate.rawValue) FPS")
        }

        /// 把协议层错误翻译成用户看得懂的原因（原始错误仍写日志）。
        static func friendly(_ raw: String) -> String {
            if raw.contains("自动查找未发现仪表") || raw.contains("未发现仪表") {
                return "手机没连上仪表 Wi-Fi，或仪表还没打开投屏（MotoPlay）。可关掉「自动查找仪表 IP」后手动填仪表地址再试。"
            }
            return InstrumentErrorText.friendly(raw)
        }

        private func logCodecFailure(_ stage: String, _ error: Error) {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastCodecFailure > 4 { onLog(CWL("极核{1}恢复：{2}", [String(describing: stage), String(describing: error.localizedDescription)])) }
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
            let message = CWL("极核输出失败：{1}", [String(describing: error.localizedDescription)])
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
            relayCondition.lock(); relayBuffer.reset(); relayCondition.broadcast(); relayCondition.unlock()
        }
    }
}

/// 仪表端开场动画（dsh-video-skin boot.mp4）+ 说明画布。
/// 只在 PXC 连接建立后播放；动画 8 秒，然后停说明图，CarPlay 首帧就绪后再切走。
final class ZeehoIntroSource {
    private let size: InstrumentFrameSize
    private let duration: Double
    private let reader: AVAssetReader?
    private let output: AVAssetReaderTrackOutput?
    private let url: URL
    private let staticOnly: Bool
    private var audioPlayer: AVAudioPlayer?
    private var current: CVPixelBuffer?
    private var currentPTS: Double = -1
    private var ended = false
    private let instruction: CVPixelBuffer?

    init?(size: InstrumentFrameSize, staticOnly: Bool = false) {
        self.size = size
        self.staticOnly = staticOnly
        self.instruction = Self.makeInstruction(size: size)
        if staticOnly {
            self.duration = 0
            self.reader = nil
            self.output = nil
            self.url = URL(fileURLWithPath: "/dev/null")
            return
        }
        guard let data = NSDataAsset(name: "ZeehoBoot")?.data else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("carwithin-zeeho-boot-\(UUID().uuidString).mp4")
        do { try data.write(to: url) } catch { return nil }
        self.url = url
        let asset = AVAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let reader = try? AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard let reader, reader.canAdd(output) else { return nil }
        do { try reader.add(output) } catch { return nil }
        reader.startReading()
        self.duration = CMTimeGetSeconds(asset.duration)
        self.reader = reader
        self.output = output
    }

    deinit {
        stopAudio()
        reader?.cancelReading()
    }

    /// 开场动画的声音：8 秒 AAC 音轨，走手机/当前音频路由；结束或切 CarPlay 时停止。
    func startAudio() {
        guard !staticOnly else { return }
        stopAudio()
        OpeningAnimationSettings.markStarted()
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            // 音频路由失败不阻断动画；画面继续。
        }
        let player = try? AVAudioPlayer(contentsOf: url)
        player?.volume = 1
        player?.play()
        audioPlayer = player
    }

    func stopAudio() {
        audioPlayer?.pause()
        audioPlayer = nil
    }

    /// 静态等待页：CarPlay 一有帧就切；动画页：至少显示 2 秒，避免切过去就冻住。
    func canUseCarPlay(hasCarPlay: Bool, elapsed: Double) -> Bool {
        guard hasCarPlay else { return false }
        if staticOnly { return true }
        return elapsed >= duration
    }

    func frame(elapsed: Double) -> CVPixelBuffer? {
        if staticOnly { return instruction }
        guard elapsed < duration else { return instruction }
        advance(to: elapsed)
        return current ?? instruction
    }

    private func advance(to elapsed: Double) {
        guard !ended, let reader, reader.status == .reading, let output else { return }
        while currentPTS < elapsed {
            guard let sample = output.copyNextSampleBuffer() else {
                ended = true
                return
            }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            if let buffer = CMSampleBufferGetImageBuffer(sample) {
                current = unsafeBitCast(buffer, to: CVPixelBuffer.self)
                currentPTS = pts
            }
            if pts >= elapsed { return }
        }
    }

    private static func makeInstruction(size: InstrumentFrameSize) -> CVPixelBuffer? {
        let width = CGFloat(size.width), height = CGFloat(size.height)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        let image = renderer.image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor(red: 0.035, green: 0.055, blue: 0.10, alpha: 1).cgColor)
            cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let titleSize = max(22, height * 0.085)
            let bodySize = max(15, height * 0.047)
            let smallSize = max(12, height * 0.032)
            let title: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: titleSize, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let body: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: bodySize, weight: .medium),
                .foregroundColor: UIColor(white: 0.92, alpha: 1)
            ]
            let small: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: smallSize),
                .foregroundColor: UIColor(white: 0.62, alpha: 1)
            ]
            let left = width * 0.07
            var y = height * 0.12
            ("CarPlay 正在启动" as NSString).draw(at: CGPoint(x: left, y: y), withAttributes: title)
            y += titleSize * 1.8
            ("如果一直停在这里：" as NSString).draw(at: CGPoint(x: left, y: y), withAttributes: body)
            y += bodySize * 1.8
            let steps = [
                "① 官方 App 打开仪表「投屏导航」",
                "② 把官方 App 从后台划掉",
                "③ 回 CarWithin，重新启动投屏"
            ]
            for step in steps {
                (step as NSString).draw(at: CGPoint(x: left, y: y), withAttributes: body)
                y += bodySize * 1.75
            }
            y += bodySize * 0.4
            ("仪表没打开过「投屏导航」时，不会开放连接端口。" as NSString)
                .draw(at: CGPoint(x: left, y: y), withAttributes: small)
        }
        guard let cgImage = image.cgImage else { return nil }
        return pixelBuffer(from: cgImage, width: size.width, height: size.height)
    }

    private static func pixelBuffer(from image: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        let attributes: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
