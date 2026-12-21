import AVFoundation
import CoreLocation
import UIKit

/// Keeps CarWithin running after the user leaves the app or locks the phone.
///
/// iOS suspends a backgrounded app about 10 seconds after it stops doing declared background
/// work, which kills the CarPlay session, the browser receiver and every socket. Looping silent
/// audio counts as playback for the `audio` background mode.
///
/// All AVAudioSession / AVAudioPlayer work runs on a dedicated serial queue so synchronous
/// CoreAudio IPC cannot block the main thread. A one-second watchdog, an interruption bridge and
/// a generation token keep the silent player alive across calls, Siri, route changes and media
/// service resets.
final class BackgroundKeepAlive: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CarWithin.keepalive", qos: .userInitiated)
    private let stateLock = NSLock()
    private var runningFlag = false
    private var generation = UUID()

    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private var restarts = 0
    private var isInterrupted = false
    private var interruptedSince: TimeInterval?
    private var lastFailureLogAt: TimeInterval = 0
    private var interruptionTask: UIBackgroundTaskIdentifier = .invalid

    var isRunning: Bool { stateLock.withLock { runningFlag } }
    /// 1.6.23：静音播放是否真的还在响；必须串行队列读取，不能只看 runningFlag。
    var isPlaying: Bool { queue.sync { player?.isPlaying == true } }
    var onLog: ((String) -> Void)?

    private static let lock = NSLock()
    private static var holding = false
    /// True while the keep-alive needs the shared audio session active. Read from any queue.
    static var holdsAudioSession: Bool {
        lock.lock(); defer { lock.unlock() }
        return holding
    }
    private static func setHolding(_ value: Bool) { lock.lock(); holding = value; lock.unlock() }

    @discardableResult
    func start() -> Bool {
        if stateLock.withLock({ runningFlag }) {
            // 切路由可能刚把静音播放停掉，不能等下一次 1 秒看门狗或挂起后才处理。
            return queue.sync {
                guard isRunning else { return false }
                if player?.isPlaying != true { revive(reason: CWL("检测到静音播放已停止")) }
                return player?.isPlaying == true
            }
        }
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !runningFlag else { return false }
            runningFlag = true
            return true
        }
        guard shouldStart else { return true }
        Self.setHolding(true)
        var ok = false
        queue.sync { ok = startOnQueue() }
        if !ok {
            stateLock.withLock { runningFlag = false }
            Self.setHolding(false)
        }
        return ok
    }

    func stop() {
        let shouldStop = stateLock.withLock { () -> Bool in
            guard runningFlag else { return false }
            runningFlag = false
            return true
        }
        guard shouldStop else { return }
        Self.setHolding(false)
        endInterruptionBridge()
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    private func startOnQueue() -> Bool {
        guard isRunning else { return false }
        generation = UUID()
        isInterrupted = false
        interruptedSince = nil
        restarts = 0
        if !play(reason: nil) {
            // 首次从默认类别（SoloAmbient）起会报 -50；短暂等待后重试一次。
            Thread.sleep(forTimeInterval: 0.3)
            guard play(reason: nil) else { return false }
        }

        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        let run = generation
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run,
                          let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                    switch type {
                    case .began:
                        self.isInterrupted = true
                        self.interruptedSince = ProcessInfo.processInfo.systemUptime
                        self.beginInterruptionBridge(reason: CWL("音频中断"))
                        self.log(CWL("后台保持暂停：系统音频中断开始（已申请后台过渡保护）"))
                    case .ended:
                        self.isInterrupted = false
                        self.interruptedSince = nil
                        // Resume whether or not iOS sets shouldResume: staying silent means being suspended.
                        self.revive(reason: CWL("音频中断结束"))
                        if self.player?.isPlaying != true {
                            for delay in [0.25, 0.6, 1.2] {
                                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                                    guard let self, self.isRunning, self.generation == run,
                                          !self.isInterrupted, self.player?.isPlaying != true else { return }
                                    self.revive(reason: CWL("音频中断结束重试"))
                                }
                            }
                        }
                    @unknown default:
                        break
                    }
                }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run else { return }
                    self.player = nil
                    self.isInterrupted = false
                    self.interruptedSince = nil
                    self.revive(reason: CWL("系统媒体服务重置"))
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async {
                    guard let self, self.isRunning, self.generation == run,
                          !self.isInterrupted, self.player?.isPlaying != true else { return }
                    self.revive(reason: CWL("音频路由变化"))
                }
            }
        ]

        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.generation == run,
                  self.player?.isPlaying != true else { return }
            self.beginInterruptionBridge(reason: CWL("静音恢复"))
            if self.isInterrupted {
                guard let since = self.interruptedSince,
                      ProcessInfo.processInfo.systemUptime - since > 15 else { return }
                self.revive(reason: CWL("音频中断超时尝试恢复"))
                return
            }
            self.revive(reason: CWL("检测到静音播放已停止"))
        }
        watchdog = timer
        timer.resume()
        log(CWL("后台保持已开启"))
        return true
    }

    private func stopOnQueue() {
        generation = UUID()
        isInterrupted = false
        interruptedSince = nil
        watchdog?.cancel(); watchdog = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        player?.stop()
        player = nil
        endMediaSession()
        log(CWL("后台保持已关闭"))
    }

    private func endMediaSession() {
        if Thread.isMainThread {
            CarPlayAudio.endMediaSession()
        } else {
            DispatchQueue.main.async { CarPlayAudio.endMediaSession() }
        }
    }

    private func beginInterruptionBridge(reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, self.interruptionTask == .invalid else { return }
            var task: UIBackgroundTaskIdentifier = .invalid
            task = UIApplication.shared.beginBackgroundTask(withName: "CarWithin.KeepAliveBridge") { [weak self] in
                guard let self else { return }
                if self.interruptionTask == task { self.interruptionTask = .invalid }
                UIApplication.shared.endBackgroundTask(task)
                self.queue.async { [weak self] in
                    guard let self, self.isRunning, self.player?.isPlaying != true else { return }
                    self.revive(reason: CWL("后台过渡到期（{1}）", [reason]))
                }
            }
            self.interruptionTask = task
        }
    }

    private func endInterruptionBridge() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.interruptionTask != .invalid else { return }
            let task = self.interruptionTask
            self.interruptionTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func revive(reason: String) {
        guard isRunning else { return }
        restarts += 1
        let ok = play(reason: reason)
        if restarts <= 3 || restarts % 10 == 0 {
            log(ok ? CWL("后台保持已恢复（{1}，第 {2} 次）", [reason, String(restarts)])
                   : CWL("后台保持恢复失败（{1}）", [reason]))
        }
    }

    private func play(reason: String?) -> Bool {
        do {
            let session = AVAudioSession.sharedInstance()
            if reason == nil {
                log(CWL("后台保持准备：类别 {1}，模式 {2}，选项 {3}，路由 {4}", [
                    String(describing: session.category.rawValue),
                    String(describing: session.mode.rawValue),
                    String(describing: session.categoryOptions.rawValue),
                    session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
                ]))
            }
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.allowBluetoothA2DP, .mixWithOthers])
            } else if session.category == .playback && !session.categoryOptions.contains(.mixWithOthers) {
                try session.setCategory(.playback, mode: session.mode,
                                        options: session.categoryOptions.union(.mixWithOthers))
            }
            try session.setActive(true)
            let player = try player ?? AVAudioPlayer(data: Self.silentWAV)
            player.numberOfLoops = -1
            player.volume = 0
            self.player = player
            guard player.play() else {
                self.player = nil
                if reason == nil {
                    log(CWL("后台保持开启失败：系统拒绝播放（类别 {1}，模式 {2}，选项 {3}，路由 {4}）", [
                        String(describing: session.category.rawValue),
                        String(describing: session.mode.rawValue),
                        String(describing: session.categoryOptions.rawValue),
                        session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
                    ]))
                }
                return false
            }
            isInterrupted = false
            interruptedSince = nil
            endInterruptionBridge()
            return true
        } catch {
            if reason == nil { log(CWL("后台保持开启失败：{1}", [error.localizedDescription])) }
            return false
        }
    }

    private func log(_ message: String) {
        if message.contains(CWL("后台保持开启失败")) {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastFailureLogAt >= 60 else { return }
            lastFailureLogAt = now
        }
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }

    /// One second of 8 kHz mono 16-bit silence.
    private static let silentWAV: Data = {
        let rate: UInt32 = 8_000, samples = rate
        let dataBytes = samples * 2
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes); wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        wav.append(Data(count: Int(dataBytes)))
        return wav
    }()

    deinit {
        stateLock.withLock { runningFlag = false }
        Self.setHolding(false)
        watchdog?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        player?.stop()
    }
}

/// 后台保活的第三种方式：投屏期间开启低精度持续定位。
/// iOS 里「持续定位」是最硬的后台模式，配合音频/BLE 几乎不会被系统挂起。
/// 只用于保活，不记录、不上传位置。
final class LocationKeepAlive: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isRunning = false
    var onLog: ((String) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 100
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = false
    }

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        switch manager.authorizationStatus {
        case .authorizedAlways:
            break
        case .authorizedWhenInUse, .notDetermined:
            manager.requestAlwaysAuthorization()
            onLog?(CWL("定位保活：需要「始终允许」定位；已发出授权请求"))
            return false
        default:
            onLog?(CWL("定位保活：定位权限未开启，无法使用"))
            return false
        }
        manager.startUpdatingLocation()
        isRunning = true
        onLog?(CWL("定位保活已开启（低精度持续定位，不记录不上传位置）"))
        return true
    }

    func stop() {
        guard isRunning else { return }
        manager.stopUpdatingLocation()
        isRunning = false
        onLog?(CWL("定位保活已关闭"))
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 仅用于保活，不记录、不上传。
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard isRunning, manager.authorizationStatus == .authorizedAlways else { return }
        manager.startUpdatingLocation()
    }
}
