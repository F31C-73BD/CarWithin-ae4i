// SPDX-License-Identifier: GPL-3.0-or-later
// Native event/video session adapted from PlayPort's AirPlaySession and media engine.
import Foundation
import CryptoKit
import AVFoundation

/// 1.6.23：后台只统计真正送往外接输出的当前主屏/地图；停帧请求有上限，不在这里重启会话。
struct BackgroundVideoProgress {
    private(set) var lastFrame: TimeInterval?
    private(set) var map = false
    private(set) var attempts = 0
    private var nextCheck: TimeInterval = .infinity
    private var awaitingFrame = false

    mutating func begin(now: TimeInterval) {
        attempts = 0
        nextCheck = now + 5
        awaitingFrame = false
    }

    mutating func end() {
        nextCheck = .infinity
        awaitingFrame = false
    }

    mutating func received(map: Bool, now: TimeInterval) -> Bool {
        let resumed = awaitingFrame && self.map == map
        self.map = map
        lastFrame = now
        awaitingFrame = false
        return resumed
    }

    mutating func needsKeyFrame(map: Bool, now: TimeInterval) -> Bool {
        guard attempts < 3, now >= nextCheck, let lastFrame, now - lastFrame >= 5,
              self.map == map else { return false }
        attempts += 1
        nextCheck = now + (attempts == 1 ? 10 : 20)
        awaitingFrame = true
        return true
    }
}

final class CarPlayMediaSession {
    var projectedVideo = BackgroundVideoProgress()
    // 1.6.15：第二块显示只承载导航地图，触控仍只走主屏。
    static let mapUUID = "b7e6c5a0-2222-4000-8000-000000000002"
    private let queue: DispatchQueue
    private let secret: SymmetricKey
    private let peerAddress: String
    private let useUptimeClock: Bool
    private let tracksOpeningPicture: Bool
    private var openingPictureLogged = false
    private var eventListener: MediaTCPListener?
    private var mapListener: MediaTCPListener?
    private var mapConnection: MediaTCPConnection?
    private var mapID: UInt64?
    private var lastMapRequest = -Double.infinity
    private var videoListener: MediaTCPListener?
    private var event: MediaTCPConnection?
    private var video: MediaTCPConnection?
    private var timing: MediaTiming?
    private var audio: [Int: CarPlayAudio] = [:]
    private let audioEnabled: Bool
    private let hevc: Bool
    private var eventCipher: ControlCipher?
    private var eventParser = RTSPParser(allowResponses: true)
    private var screen: ScreenStream?
    private var cseq = 0
    private var videoPackets = 0
    private var videoBytes = 0
    private var videoStreamRequestNotified = false
    var browserScreens: BrowserScreenRouter?
    var onResumeBrowserMain: (() -> Void)?
    var onLog: ((String) -> Void)?
    var onBrowserAudio: ((Int, AVAudioPCMBuffer, UInt64) -> Void)?
    var onVideo: ((Data, VideoCodec) -> Void)?
    /// 1.6.11：只读诊断标记，收到手机真正的视频画面请求时通知一次。
    var onVideoStreamRequested: (() -> Void)?
    init(queue: DispatchQueue, secret: SymmetricKey, peerAddress: String, audioEnabled: Bool, hevc: Bool,
         useUptimeClock: Bool = false, tracksOpeningPicture: Bool = false) {
        self.queue = queue; self.secret = secret; self.peerAddress = peerAddress
        self.audioEnabled = audioEnabled; self.hevc = hevc
        self.useUptimeClock = useUptimeClock
        self.tracksOpeningPicture = tracksOpeningPicture
    }
    func setup(_ data: Data) throws -> Data {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw ProtocolError.malformed(CWL("SETUP 属性列表"))
        }
        onLog?(CWL("SETUP 字段：{1}", [String(describing: values.keys.sorted().joined(separator: ", "))]))
        var response: [String: Any] = [:]
        if let streams = values["streams"] as? [[String: Any]] {
            var replies: [[String: Any]] = []
            for stream in streams {
                guard let type = stream["type"] as? NSNumber else { throw ProtocolError.malformed(CWL("媒体流类型")) }
                onLog?(CWL("已请求媒体流 {1}，音频格式 {2}", [String(describing: type), String(describing: (stream["audioFormat"] as? NSNumber)?.stringValue ?? CWL("无"))]))
                if [100, 101, 102].contains(type.intValue), audioEnabled {
                    guard eventListener != nil, let connectionID = stream["streamConnectionID"] as? NSNumber,
                          let bits = stream["audioFormat"] as? NSNumber else { throw ProtocolError.malformed(CWL("音频 SETUP 字段")) }
                    let format = try ReceiverAudioFormat(bits: bits.uint64Value)
                    let audioType = (stream["audioType"] as? String ?? "").lowercased()
                    let requestsMicrophone = type.intValue == 100 && ["telephony", "speechrecognition", "default"].contains(audioType)
                        && ((stream["input"] as? Bool) == true || (stream["dataPort"] as? NSNumber)?.intValue ?? 0 > 0)
                    let microphonePort = requestsMicrophone ? (stream["dataPort"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 > 0 ? $0 : nil } : nil
                    audio.removeValue(forKey: type.intValue)?.stop()
                    let output = try CarPlayAudio(secret: secret, peerAddress: peerAddress,
                        connectionID: connectionID.uint64Value, format: format, microphonePort: microphonePort)
                    output.onLog = { [weak self] in self?.onLog?($0) }
                    // Keep calls and Siri on the iPhone; only intended playback goes to LAN viewers.
                    if let onBrowserAudio, !requestsMicrophone, !["telephony", "speechrecognition"].contains(audioType) {
                        let streamType = type.intValue
                        output.onBrowserAudio = { buffer, stamp in onBrowserAudio(streamType, buffer, stamp) }
                    }
                    audio[type.intValue] = output
                    replies.append(["type": type, "dataPort": output.dataPort, "controlPort": output.controlPort,
                                    "streamConnectionID": connectionID])
                    onLog?(CWL("音频流 {1} 已就绪：{2} {3} Hz / {4} 声道", [String(describing: type), String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                    continue
                }
                guard type.intValue == 110 || (type.intValue == 111 && browserScreens != nil),
                      let connectionID = stream["streamConnectionID"] as? NSNumber else {
                    throw ProtocolError.malformed(CWL("不支持的媒体流类型 {1}", [String(describing: type)]))
                }
                guard eventListener != nil else { throw ProtocolError.malformed(CWL("初始 SETUP 前请求了屏幕流")) }
                if type.intValue == 111 {
                    replies.append(["type": 111, "dataPort": try setupMap(connectionID.uint64Value)])
                    continue
                }
                if !videoStreamRequestNotified {
                    videoStreamRequestNotified = true
                    onLog?(CWL("本机 CarPlay 已收到视频画面请求（类型 110）"))
                    onVideoStreamRequested?()
                }
                video?.stop(); video = nil; videoListener?.stop()
                screen = ScreenStream(secret: secret, connectionID: connectionID.uint64Value,
                                      tracksOpeningPicture: tracksOpeningPicture)
                openingPictureLogged = false
                videoPackets = 0
                videoBytes = 0
                let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); videoListener = listener
                listener.onConnection = { [weak self] connection in
                    guard let self, self.video == nil else { connection.stop(); return }
                    // 新视频连接必须清零统计，否则重连后会被误判“已有帧”而不再请求关键帧。
                    self.videoPackets = 0
                    self.videoBytes = 0
                    self.video = connection; self.onLog?(CWL("视频 TCP 通道已连接"))
                    connection.onBytes = { [weak self] bytes in
                        guard let self, let screen = self.screen else { return }
                        self.videoBytes += bytes.count
                        do {
                            for unit in try screen.append(bytes) {
                                self.videoPackets += 1
                                if self.videoPackets <= 2 {
                                    self.onLog?(CWL("已解码 {1} 访问单元 {2}（{3} 字节）", [String(describing: screen.codec.displayName), String(describing: self.videoPackets), String(describing: unit.count)]))
                                }
                                self.onVideo?(unit, screen.codec)
                            }
                            if self.tracksOpeningPicture, screen.hasOpeningPicture, !self.openingPictureLogged {
                                self.openingPictureLogged = true
                                self.onLog?(CWL("[EXP] iOS 16 启动：第一张完整画面已到"))
                            }
                        } catch { self.onLog?(CWL("视频数据被拒绝：{1}", [String(describing: error)])); throw error }
                    }
                    connection.onClose = { [weak self, weak connection] in
                        guard let self, let connection, self.video === connection else { return }
                        self.video = nil
                        self.browserScreens?.endMain()
                        self.onLog?(CWL("视频通道已关闭"))
                    }
                    connection.start()
                    self.armFirstVideoRecovery()
                }
                replies.append(["type": 110, "dataPort": listener.port])
                onLog?(CWL("视频监听器已在端口 {1} 就绪", [String(describing: listener.port)]))
            }
            response["streams"] = replies
        } else {
            guard eventListener == nil else { throw ProtocolError.malformed(CWL("重复的初始 SETUP")) }
            let timingPort = (values["timingPort"] as? NSNumber)?.intValue ?? 0
            guard (0...65535).contains(timingPort) else { throw ProtocolError.malformed(CWL("时钟同步端口")) }
            timing = try MediaTiming(queue: queue, peerAddress: peerAddress, peerPort: UInt16(timingPort),
                                     useUptimeClock: useUptimeClock)
            onLog?(useUptimeClock ? CWL("本机对时方式：开机计时（iOS 16 实验）") : CWL("本机对时方式：系统时间"))
            if useUptimeClock {
                timing?.onClockMapped = { [weak self] in
                    self?.onLog?(CWL("本机 iOS 16 已完成首次对时（开机计时）"))
                }
            }
            let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress); eventListener = listener
            listener.onConnection = { [weak self] connection in self?.acceptEvent(connection) }
            if let proposed = values["features"] as? [String] {
                onLog?(CWL("iPhone 提议的会话功能：{1}", [String(describing: proposed.joined(separator: ", "))]))
            }
            var features = hevc ? ["hevc", "viewAreas"] : ["viewAreas"]
            if browserScreens != nil { features.append("altScreen") }
            response = ["eventPort": listener.port, "timingPort": timing!.port, "enabledFeatures": features]
            onLog?(CWL("事件/时钟同步监听器已就绪：{1}/{2}", [String(describing: listener.port), String(describing: timing!.port)]))
        }
        return try PropertyListSerialization.data(fromPropertyList: response, format: .binary, options: 0)
    }

    /// 1.6.15：接收手机发来的导航地图流；它与主屏各自维护画面开头，不能混用。
    private func setupMap(_ id: UInt64) throws -> UInt16 {
        guard browserScreens != nil else { throw ProtocolError.malformed("altScreen") }
        if mapID == id, let mapListener { return mapListener.port }
        stopMap()
        let listener = try MediaTCPListener(queue: queue, peerAddress: peerAddress)
        mapID = id
        mapListener = listener
        listener.onConnection = { [weak self, weak listener] connection in
            guard let self, let listener, self.mapListener === listener, self.mapConnection == nil else {
                connection.stop(); return
            }
            let screen = ScreenStream(secret: self.secret, connectionID: id)
            self.mapConnection = connection
            connection.onBytes = { [weak self, weak connection] bytes in
                guard let self, let connection, self.mapConnection === connection else { return }
                do {
                    for unit in try screen.append(bytes) {
                        self.browserScreens?.receive(unit, codec: screen.codec, map: true)
                    }
                } catch {
                    self.onLog?(CWL("副屏地图数据被拒绝：{1}", [String(describing: error)]))
                    throw error
                }
            }
            connection.onClose = { [weak self, weak connection] in
                guard let self, let connection, self.mapConnection === connection else { return }
                self.stopMap()
            }
            connection.start()
            self.onLog?(CWL("副屏地图通道已连接，等待完整地图画面"))
            for delay in [1, 3, 6] {
                self.queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self, weak connection] in
                    guard let self, let connection, self.mapConnection === connection,
                          self.browserScreens?.showingMap == false else { return }
                    self.requestMapKeyFrame()
                }
            }
        }
        return listener.port
    }

    @discardableResult
    func requestMapKeyFrame() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard mapConnection != nil, now - lastMapRequest >= 0.5 else { return false }
        if sendCommand(["type": "forceKeyFrame", "params": ["uuid": Self.mapUUID]], label: CWL("副屏地图关键帧")) {
            lastMapRequest = now
            return true
        }
        return false
    }

    private func stopMap(resume: Bool = true) {
        let connection = mapConnection, listener = mapListener
        mapConnection = nil; mapListener = nil; mapID = nil; lastMapRequest = -.infinity
        connection?.stop(); listener?.stop()
        if browserScreens?.endMap() == true, resume {
            onLog?(CWL("副屏地图已断开，等待主屏画面"))
            onResumeBrowserMain?()
        }
    }

    private func armFirstVideoRecovery() {
        guard let video, videoPackets == 0 || (tracksOpeningPicture && screen?.hasOpeningPicture == false) else { return }
        recoverFirstVideoUnit(on: video, attempt: 1)
    }

    private func recoverFirstVideoUnit(on connection: MediaTCPConnection, attempt: Int) {
        queue.asyncAfter(deadline: .now() + (attempt == 1 ? 2 : 3)) { [weak self, weak connection] in
            guard let self, let connection, self.video === connection,
                  self.videoPackets == 0 || (self.tracksOpeningPicture && self.screen?.hasOpeningPicture == false) else { return }
            let sent = self.requestKeyFrame()
            self.onLog?(CWL("等待首帧：视频 TCP 已读 {1} 字节，第 {2} 次关键帧请求{3}", [String(describing: self.videoBytes), String(describing: attempt), String(describing: sent ? CWL("已发送") : CWL("未发送"))]))
            if attempt < 2 { self.recoverFirstVideoUnit(on: connection, attempt: attempt + 1) }
        }
    }
    private func acceptEvent(_ connection: MediaTCPConnection) {
        guard event == nil else { connection.stop(); return }
        event = connection
        eventCipher = ControlCipher(readKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Read-Encryption-Key"),
            writeKey: PairVerify.derive(secret, salt: "Events-Salt", info: "Events-Write-Encryption-Key"))
        onLog?(CWL("加密事件通道已连接"))
        connection.onBytes = { [weak self, weak connection] bytes in
            guard let self, let connection, let cipher = self.eventCipher else { return }
            for request in try self.eventParser.append(cipher.receive(bytes)) {
                if request.method.hasPrefix("RTSP/") || request.method.hasPrefix("HTTP/") {
                    // Answer to one of our commands; only failures are worth a log line.
                    if request.target != "200" { self.onLog?(CWL("iPhone 拒绝了事件命令（状态 {1}，CSeq {2}）", [String(describing: request.target), String(describing: request.headers["cseq"] ?? "?")])) }
                    continue
                }
                try connection.send(cipher.encrypt(RTSPResponse().encoded(for: request)))
            }
        }
        connection.onClose = { [weak self] in self?.event = nil; self?.eventCipher = nil; self?.onLog?(CWL("事件通道已关闭")) }
        connection.start()
        flushNightMode()
        // 事件通道后到：首帧恢复要补一次，否则只按视频连接时启动的那次会错过。
        armFirstVideoRecovery()
    }
    var hasEventChannel: Bool { event != nil && eventCipher != nil }
    var hasProjectedVideoConnection: Bool { browserScreens?.showingMap == true ? mapConnection != nil : video != nil }
    /// Full multitouch state: every slot is reported each time; missing slots report up.
    func touch(_ contacts: [CarPlayInfo.TouchContact]) {
        _ = sendHID(CarPlayInfo.HID.touch, CarPlayInfo.touchReport(contacts), label: CWL("触控"))
    }
    /// Momentary HID key: the press report followed by the all-released report.
    func pressHID(_ uuid: String, _ report: Data, release: Data) {
        guard sendHID(uuid, report, label: CWL("按键")) else { onLog?(CWL("按键未发送：事件通道尚未连接")); return }
        _ = sendHID(uuid, release, label: CWL("按键"))
    }
    func requestSiri() {
        guard sendCommand(["type": "requestSiri", "params": ["siriAction": 2]], label: "Siri") else {
            onLog?(CWL("Siri 未发送：事件通道尚未连接")); return
        }
        _ = sendCommand(["type": "requestSiri", "params": ["siriAction": 3]], label: "Siri")
    }
    /// Latest wanted day/night state; kept until the event channel can carry it.
    private var pendingNightMode: Bool?
    func setNightMode(_ night: Bool) {
        pendingNightMode = night
        flushNightMode()
    }
    private func flushNightMode() {
        guard let night = pendingNightMode, hasEventChannel else { return }
        if sendCommand(["type": "setNightMode", "params": ["nightMode": night]], label: CWL("夜间模式")) {
            pendingNightMode = nil
            onLog?(CWL("已通知 iPhone 切换为{1}外观", [String(describing: night ? CWL("夜间") : CWL("白天"))]))
        }
    }
    private func sendHID(_ uuid: String, _ report: Data, label: String) -> Bool {
        sendCommand(["type": "hidSendReport", "uuid": uuid, "hidReport": report], label: label)
    }
    /// Asks the iPhone to encode an IDR/IRAP picture now. CarPlay only sends one keyframe at stream
    /// start, so every decoder recovery and every late browser viewer depends on this command.
    func requestKeyFrame() -> Bool { sendCommand(["type": "forceKeyFrame"], label: CWL("关键帧请求")) }
    /// Car-initiated command on the encrypted event channel (same framing as HID reports).
    private func sendCommand(_ command: [String: Any], label: String) -> Bool {
        guard let event, let eventCipher else { return false }
        do {
            let body = try PropertyListSerialization.data(fromPropertyList: command, format: .binary, options: 0)
            cseq += 1
            let header = "POST /command RTSP/1.0\r\nContent-Type: application/x-apple-binary-plist\r\nContent-Length: \(body.count)\r\nCSeq: \(cseq)\r\n\r\n"
            try event.send(eventCipher.encrypt(Data(header.utf8) + body))
            return true
        } catch { onLog?(CWL("{1}写入失败：{2}", [String(describing: label), String(describing: error)])); event.stop(); return false }
    }
    func stop() {
        stopMap(resume: false)
        browserScreens?.endMain()
        audio.values.forEach { $0.stop() }; audio.removeAll()
        CarPlayAudio.endMediaSession()
        eventListener?.stop(); mapListener?.stop(); videoListener?.stop(); event?.stop(); mapConnection?.stop(); video?.stop(); timing?.stop()
        eventListener = nil; videoListener = nil; event = nil; video = nil; timing = nil; screen = nil; eventCipher = nil
        mapListener = nil; mapConnection = nil; mapID = nil
    }
    func feedback() throws -> Data? {
        guard !audio.isEmpty, let timing else { return nil }
        let streams = audio.map { $0.value.feedback(type: $0.key, ntp: timing.timestamp()) }
        return try PropertyListSerialization.data(fromPropertyList: ["streams": streams], format: .binary, options: 0)
    }
    /// A stream-specific teardown must not terminate the other live streams.
    func teardown(_ body: Data) throws -> Bool {
        guard !body.isEmpty, let values = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
              let streams = values["streams"] as? [[String: Any]] else { stop(); return true }
        for stream in streams {
            guard let type = stream["type"] as? NSNumber else { continue }
            if type.intValue == 110 {
                video?.stop(); video = nil; videoListener?.stop(); videoListener = nil; screen = nil
                browserScreens?.endMain()
            }
            if type.intValue == 111 { stopMap() }
            audio.removeValue(forKey: type.intValue)?.stop()
        }
        return false
    }
    deinit { stop() }
}

/// 1.6.15：两路画面各自保存开头数据，完整地图画面到了才切换；不把主屏和地图拼成一路。
final class BrowserScreenRouter {
    typealias Output = (Data, VideoCodec, Bool, Bool) -> Void
    private let output: Output
    private var main = VideoParameterSets(codec: .h264)
    private var secondary = VideoParameterSets(codec: .h264)
    private var source: Bool?
    var showingMap: Bool { source == true }
    init(output: @escaping Output) { self.output = output }

    func endMain() {
        main = VideoParameterSets(codec: .h264)
        if !showingMap { source = nil }
    }

    @discardableResult func endMap() -> Bool {
        secondary = VideoParameterSets(codec: .h264)
        guard showingMap else { return false }
        source = nil
        return true
    }

    func receive(_ unit: Data, codec: VideoCodec, map: Bool) {
        guard let units = try? AnnexB.units(in: unit) else { return }
        var sets = map ? secondary : main
        if sets.codec != codec { sets = VideoParameterSets(codec: codec) }
        var keyframe = false
        for nal in units {
            if codec.parameterSet(nal) != nil { sets.absorb(nal) }
            if codec.isRandomAccess(nal) { keyframe = true }
        }
        if map { secondary = sets } else { main = sets }
        guard map || !showingMap else { return }
        if source == map { output(unit, codec, map, false); return }
        guard sets.isComplete, keyframe else { return }
        var opening = Data()
        for parameter in sets.ordered {
            opening.append(contentsOf: [0, 0, 0, 1])
            opening.append(parameter)
        }
        opening.append(unit)
        source = map
        output(opening, codec, map, true)
    }
}
