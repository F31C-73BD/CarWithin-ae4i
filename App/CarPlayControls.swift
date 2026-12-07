import Foundation
import UIKit
import AVFoundation
import MediaPlayer

/// Buttons CarWithin can press on the iPhone's behalf. Raw values are the browser message names.
enum CarPlayControl: String, CaseIterable {
    case home, back, select, knobPrevious, knobNext
    case previous, playPause, next
    case siri, hookSwitch

    var title: String {
        switch self {
        case .home: CWL("主页")
        case .back: CWL("返回")
        case .select: CWL("选择")
        case .knobPrevious: CWL("上一项")
        case .knobNext: CWL("下一项")
        case .previous: CWL("上一曲")
        case .playPause: CWL("播放/暂停")
        case .next: CWL("下一曲")
        case .siri: "Siri"
        case .hookSwitch: CWL("接听/挂断")
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .back: "chevron.backward"
        case .select: "smallcircle.filled.circle"
        case .knobPrevious: "chevron.up"
        case .knobNext: "chevron.down"
        case .previous: "backward.fill"
        case .playPause: "playpause.fill"
        case .next: "forward.fill"
        case .siri: "mic.fill"
        case .hookSwitch: "phone.fill"
        }
    }
}

/// A finger in normalized display coordinates (0…1). `id` is unique per source while held.
struct TouchPoint: Equatable { let id: Int; let x: Double; let y: Double }

/// Keeps each finger in one HID slot from press to release. Several sources (this iPhone,
/// browser viewers) share the two CarPlay slots; a finger beyond the free slots is ignored.
/// A released finger is reported up at its last position, never at (0,0), which would first
/// drag it into the corner.
struct TouchSlots {
    private struct Held { let source: String; let id: Int; var x: Double; var y: Double }
    private var slots: [Held?]
    init(count: Int) { slots = Array(repeating: nil, count: count) }

    /// Replaces every finger of `source` with `points` and returns the report contents:
    /// (slot, x, y, down) for each slot that is or just was in use.
    mutating func update(source: String, points: [TouchPoint]) -> [(slot: Int, x: Double, y: Double, down: Bool)] {
        var released: [(Int, Held)] = []
        for (slot, held) in slots.enumerated() {
            guard let held, held.source == source, !points.contains(where: { $0.id == held.id }) else { continue }
            released.append((slot, held)); slots[slot] = nil
        }
        for point in points {
            if let slot = slots.firstIndex(where: { $0?.source == source && $0?.id == point.id }) {
                slots[slot]?.x = point.x; slots[slot]?.y = point.y
            } else if let free = slots.firstIndex(where: { $0 == nil }) {
                slots[free] = Held(source: source, id: point.id, x: point.x, y: point.y)
            }
        }
        var report = slots.enumerated().compactMap { slot, held in held.map { (slot, $0.x, $0.y, true) } }
        report += released.map { ($0.0, $0.1.x, $0.1.y, false) }
        return report
    }

    var isEmpty: Bool { slots.allSatisfy { $0 == nil } }
    mutating func reset() { slots = Array(repeating: nil, count: slots.count) }
}

// MARK: - 极核把件按键

enum ZeehoKeyEvent: Equatable {
    case pxcButton(code: Int, type: Int)
    case systemKey(keyValue: Int16)
    case switchFront
}

enum ZeehoButtonAction: String, CaseIterable, Codable, Sendable {
    case none, home, back, select, knobPrevious, knobNext
    case previous, next, playPause, siri, hookSwitch

    var title: String {
        switch self {
        case .none: CWL("无动作")
        case .home: CWL("CarPlay 主页")
        case .back: CWL("返回")
        case .select: CWL("确认")
        case .knobPrevious: CWL("上一项")
        case .knobNext: CWL("下一项")
        case .previous: CWL("上一曲")
        case .next: CWL("下一曲")
        case .playPause: CWL("播放/暂停")
        case .siri: "Siri"
        case .hookSwitch: CWL("接听/挂断")
        }
    }

    var control: CarPlayControl? {
        switch self {
        case .none: nil
        case .home: .home
        case .back: .back
        case .select: .select
        case .knobPrevious: .knobPrevious
        case .knobNext: .knobNext
        case .previous: .previous
        case .next: .next
        case .playPause: .playPause
        case .siri: .siri
        case .hookSwitch: .hookSwitch
        }
    }

    var shortLabel: String {
        switch self {
        case .none: "无"
        case .home: "主页"
        case .back: "返回"
        case .select: "确认"
        case .knobPrevious: "上移"
        case .knobNext: "下移"
        case .previous: "上一曲"
        case .next: "下一曲"
        case .playPause: "播/停"
        case .siri: "Siri"
        case .hookSwitch: "通话"
        }
    }
}

struct ZeehoKeyMapConfig: Codable, Equatable, Sendable {
    private static let storageKey = "zeehoKeyMapConfig.v1"

    var up = ZeehoButtonAction.knobPrevious
    var down = ZeehoButtonAction.knobNext
    var set = ZeehoButtonAction.select
    var back = ZeehoButtonAction.back
    var starShort = ZeehoButtonAction.playPause
    var starDouble = ZeehoButtonAction.hookSwitch
    var starLong = ZeehoButtonAction.siri

    static let defaults = ZeehoKeyMapConfig()

    static func load() -> ZeehoKeyMapConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ZeehoKeyMapConfig.self, from: data) else {
            return .defaults
        }
        return config
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

/// 极核把件（0x10350）手势状态机：上下长按连发、SET/BACK 单击、
/// `*` 短按/双击/长按，以及系统键/切回前台的松开回声抑制。
final class ZeehoKeyTranslator: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CarWithin.zeeho-key")
    private var keyMap: ZeehoKeyMapConfig
    private let echoWindow: TimeInterval
    private let onControl: (CarPlayControl) -> Void
    private let onLog: (String) -> Void

    private var pendingSystemKey: (key: Int16, at: TimeInterval)?
    private var pendingSwitchFrontAt: TimeInterval?
    private var pendingBackEcho: TimeInterval?
    /// 1.5.77：按键去重——每个 code 最近一次动作时间。
    private var lastButtonFireAt: [Int: TimeInterval] = [:]
    private var heldCode: Int?
    private var repeatTimer: DispatchSourceTimer?
    private var repeatCount = 0

    private var starDown = false
    private var starLongFired = false
    private var starLongWork: DispatchWorkItem?
    private var starSingleWork: DispatchWorkItem?

    private static let repeatDelay: TimeInterval = 0.40
    private static let repeatInterval: TimeInterval = 0.15
    /// 1.5.74：连发最多 8 次（约 1.6 秒）强制停，兜底“收不到松开帧”的车型。
    private static let maximumRepeats = 8
    private static let starLongDelay: TimeInterval = 0.45
    private static let doubleTapWindow: TimeInterval = 0.28

    init(keyMap: ZeehoKeyMapConfig = .load(), echoWindow: TimeInterval = 0.55,
         onControl: @escaping (CarPlayControl) -> Void,
         onLog: @escaping (String) -> Void) {
        self.keyMap = keyMap
        self.echoWindow = echoWindow
        self.onControl = onControl
        self.onLog = onLog
    }

    deinit {
        repeatTimer?.cancel()
        starLongWork?.cancel()
        starSingleWork?.cancel()
    }

    func updateKeyMap(_ map: ZeehoKeyMapConfig) {
        queue.async { [weak self] in self?.keyMap = map }
    }

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopRepeat()
            self.starDown = false
            self.starLongFired = false
            self.starLongWork?.cancel(); self.starLongWork = nil
            self.starSingleWork?.cancel(); self.starSingleWork = nil
            self.pendingSystemKey = nil
            self.pendingSwitchFrontAt = nil
        }
    }

    func handle(_ event: ZeehoKeyEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        queue.async { [weak self] in self?.process(event, now: now) }
    }

    private func process(_ event: ZeehoKeyEvent, now: TimeInterval) {
        switch event {
        case let .pxcButton(code, type):
            handleButton(code: code, type: type)
        case let .systemKey(keyValue):
            let hex = String(format: "0x%04X", UInt16(bitPattern: keyValue))
            if let pendingSystemKey, pendingSystemKey.key == keyValue,
               now - pendingSystemKey.at <= echoWindow {
                self.pendingSystemKey = nil
                onLog(CWL("极核系统键 {1} 已抑制松开回声", [hex]))
                return
            }
            pendingSystemKey = (keyValue, now)
            if let control = mapSystemKey(keyValue) {
                onLog(CWL("极核系统键 {1} → {2}", [hex, control.title]))
                onControl(control)
            } else {
                onLog(CWL("极核未知系统键 {1}", [hex]))
            }
        case .switchFront:
            if let pendingSwitchFrontAt, now - pendingSwitchFrontAt <= echoWindow {
                self.pendingSwitchFrontAt = nil
                onLog(CWL("极核切回前台 0x10490 已抑制回声"))
                return
            }
            pendingSwitchFrontAt = now
            onLog(CWL("极核切回前台 0x10490 → 主页"))
            onControl(.home)
        }
    }

    private func handleButton(code: Int, type: Int) {
        if code == 0x1030 {
            handleStar(type: type)
            return
        }
        // 1.5.71：BACK 松开回声抑制 0.55s，防仪表回环把一次返回触发两次。
        if code == 0x0414 {
            let now = ProcessInfo.processInfo.systemUptime
            if let pendingBackEcho, now - pendingBackEcho <= 0.55 {
                self.pendingBackEcho = nil
                onLog(CWL("极核 BACK 已抑制回声"))
                return
            }
            pendingBackEcho = now
        }
        let hex = String(format: "0x%04X", code)
        if type == 0 {
            if heldCode == code { stopRepeat() }
            onLog(CWL("极核按键松开 {1}（type=0）", [hex]))
            return
        }
        if type == 4 {
            if code == 0x1107 {
                onLog(CWL("极核长按确认 → Siri"))
                onControl(.siri)
            } else {
                onLog(CWL("极核长按 {1} 无映射", [hex]))
            }
            return
        }
        guard type == 1 || type == 2 else {
            onLog(CWL("极核按键 {1} type={2} 未触发", [hex, String(type)]))
            return
        }
        guard let mapped = mapButton(code) else {
            onLog(CWL("极核按键 {1}（type={2}）无映射", [hex, String(type)]))
            return
        }
        // 1.5.77：同一按键 0.3 秒内只动作一次（治“按一次动两次”；连发由自家定时器负责）。
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastButtonFireAt[code], now - last <= 0.3 {
            onLog(CWL("极核按键 {1} 0.3 秒内重复，已跳过", [hex]))
            return
        }
        if lastButtonFireAt.count > 32 { lastButtonFireAt.removeAll(keepingCapacity: true) }
        lastButtonFireAt[code] = now
        onLog(CWL("极核按键 {1}（type={2}）→ {3}", [hex, String(type), mapped.title]))
        onControl(mapped)
        // 1.5.74：只有“按下”（type=1）才启动连发；AE6 Ultra 不发松开帧，type=2 再连发会停不下来。
        if type == 1, mapped == .knobPrevious || mapped == .knobNext {
            startRepeat(code: code, control: mapped)
        }
    }

    private func handleStar(type: Int) {
        if type == 0 {
            starLongWork?.cancel(); starLongWork = nil
            guard starDown else { return }
            starDown = false
            if starLongFired {
                starLongFired = false
                return
            }
            guard keyMap.starDouble.control != nil else {
                fireStar(keyMap.starShort, label: CWL("短按"))
                return
            }
            starSingleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.starSingleWork = nil
                self.fireStar(self.keyMap.starShort, label: CWL("短按"))
            }
            starSingleWork = work
            queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: work)
            return
        }
        guard type == 1 || type == 2, !starDown else { return }
        starDown = true
        if let pending = starSingleWork, keyMap.starDouble.control != nil {
            pending.cancel(); starSingleWork = nil
            starLongFired = true
            fireStar(keyMap.starDouble, label: CWL("双击"))
            return
        }
        starLongFired = false
        starLongWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.starDown else { return }
            self.starLongFired = true
            self.starLongWork = nil
            self.fireStar(self.keyMap.starLong, label: CWL("长按"))
        }
        starLongWork = work
        queue.asyncAfter(deadline: .now() + Self.starLongDelay, execute: work)
    }

    private func fireStar(_ action: ZeehoButtonAction, label: String) {
        guard let control = action.control else {
            onLog(CWL("极核 * 键{1} → 无动作", [label]))
            return
        }
        onLog(CWL("极核 * 键{1} → {2}", [label, control.title]))
        onControl(control)
    }

    private func startRepeat(code: Int, control: CarPlayControl) {
        stopRepeat()
        heldCode = code
        repeatCount = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.repeatDelay, repeating: Self.repeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.heldCode == code else { return }
            self.repeatCount += 1
            guard self.repeatCount <= Self.maximumRepeats else {
                self.stopRepeat()
                return
            }
            self.onControl(control)
        }
        repeatTimer = timer
        timer.resume()
    }

    private func stopRepeat() {
        repeatTimer?.cancel(); repeatTimer = nil
        heldCode = nil; repeatCount = 0
    }

    private func mapButton(_ code: Int) -> CarPlayControl? {
        switch code {
        // AE6 Pro / 上游 1.0.10 码表
        case 0x1105: .knobPrevious
        case 0x1106: .knobNext
        case 0x1103: .back
        case 0x1104, 0x1107: .select
        case 0x1030, 0x1010: .siri
        case 0x1020, 0x2010: .home
        case 0x1040: .playPause
        case 0x1041: .next
        case 0x1042: .previous
        case 0x1300: .hookSwitch
        // 0x2012 在 AE6 Pro 上是整车倒车挡，绝不能映射。
        case 0x1050: keyMap.up.control
        case 0x1051: keyMap.down.control
        case 0x1070, 0x1060: keyMap.set.control
        case 0x0414: keyMap.back.control
        case 0x0412, 0x1080: .home
        case 0x1090: .knobPrevious
        case 0x1091: .knobNext
        case 0x1043, 0x1047: .playPause
        case 0x1092, 0x10A2: .hookSwitch
        default: nil
        }
    }

    private func mapSystemKey(_ keyValue: Int16) -> CarPlayControl? {
        switch keyValue {
        case 0x0412: .home
        case 0x0414: keyMap.back.control
        default: nil
        }
    }
}

/// 开场动画三态：
/// - every：每次启动投屏都播；
/// - never：不播动画，只显示静态等待提示页；
/// - once：每次重开 App 后只播第一次（默认）。
enum OpeningAnimationMode: String, CaseIterable {
    case every
    case never
    case once

    var title: String {
        switch self {
        case .every: return CWL("开启")
        case .never: return CWL("关闭")
        case .once: return CWL("仅首次")
        }
    }

    var detail: String {
        switch self {
        case .every: return CWL("每次点「启动本机 CarPlay」都播放动画和声音")
        case .never: return CWL("不播动画，只显示「正在连接 CarPlay」等待页")
        case .once: return CWL("每次重开 App 后，第一次投屏播放；后续启动不播")
        }
    }
}

enum OpeningAnimationSettings {
    private static let key = "zeehoOpeningAnimationMode"
    private static let legacyKey = "zeehoOpeningAnimationEveryStart"
    private(set) static var hasStartedThisLaunch = false
    /// 本次运行里开场动画编码失败过：后续启动直接跳过动画，改走静态等待页。
    private(set) static var failedThisLaunch = false

    static var mode: OpeningAnimationMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: key),
               let value = OpeningAnimationMode(rawValue: raw) {
                return value
            }
            // 迁移旧设置：旧「开启」= every，旧「关闭」实际是仅首次 = once。
            if let old = UserDefaults.standard.object(forKey: legacyKey) as? Bool {
                return old ? .every : .once
            }
            return .once
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// 本次启动是否播动画。
    static var shouldAnimate: Bool {
        guard !failedThisLaunch else { return false }
        switch mode {
        case .every: return true
        case .never: return false
        case .once: return !hasStartedThisLaunch
        }
    }

    /// 本次启动是否显示静态等待页（关闭动画或动画失败时）。
    static var showsWaitingPage: Bool {
        mode == .never || failedThisLaunch
    }

    static func markStarted() {
        hasStartedThisLaunch = true
    }

    static func markFailed() {
        failedThisLaunch = true
    }
}

/// 开场动画菜单：开启 / 关闭 / 仅首次。
final class OpeningAnimationSettingsController: UITableViewController {
    private let options = OpeningAnimationMode.allCases

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("开场动画")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { options.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        CWL("动画在仪表上播放，声音从 iPhone / 当前音频路由输出；CarPlay 首帧就绪后会尽快切过去。")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "option")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "option")
        let option = options[indexPath.row]
        cell.textLabel?.text = option.title
        cell.detailTextLabel?.text = option.detail
        cell.detailTextLabel?.numberOfLines = 0
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.accessoryType = OpeningAnimationSettings.mode == option ? .checkmark : .none
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        OpeningAnimationSettings.mode = options[indexPath.row]
        tableView.reloadData()
    }
}
final class ZeehoKeySettingsController: UITableViewController {
    private struct Row {
        let title: String
        let detail: String
        let keyPath: WritableKeyPath<ZeehoKeyMapConfig, ZeehoButtonAction>
    }

    private var config = ZeehoKeyMapConfig.load()
    private var rows: [Row] {
        [
            Row(title: CWL("上键（0x1050）"), detail: CWL("按下立即，长按连发"), keyPath: \.up),
            Row(title: CWL("下键（0x1051）"), detail: CWL("按下立即，长按连发"), keyPath: \.down),
            Row(title: CWL("SET（0x1070）"), detail: CWL("确认"), keyPath: \.set),
            Row(title: CWL("BACK（0x0414）"), detail: CWL("返回上一级"), keyPath: \.back),
            Row(title: CWL("* 短按（0x1030）"), detail: CWL("松开后触发；有双击时等 0.28 秒"), keyPath: \.starShort),
            Row(title: CWL("* 双击（0x1030）"), detail: CWL("0.28 秒内按两次"), keyPath: \.starDouble),
            Row(title: CWL("* 长按（0x1030）"), detail: CWL("按住 0.45 秒"), keyPath: \.starLong)
        ]
    }

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("把件按键")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: CWL("恢复默认"), style: .plain, target: self, action: #selector(resetDefaults))
    }

    @objc private func resetDefaults() {
        config = .defaults
        config.save()
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        CWL("点一行循环切换动作，修改后下一次启动投屏生效。")
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "key")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "key")
        let row = rows[indexPath.row]
        cell.textLabel?.text = row.title
        cell.detailTextLabel?.text = "\(config[keyPath: row.keyPath].title) · \(row.detail)"
        cell.detailTextLabel?.numberOfLines = 0
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = rows[indexPath.row]
        let all = ZeehoButtonAction.allCases
        let current = config[keyPath: row.keyPath]
        let index = all.firstIndex(of: current) ?? 0
        config[keyPath: row.keyPath] = all[(index + 1) % all.count]
        config.save()
        tableView.reloadData()
    }
}

// MARK: - 车把音量键兼容模式（搬自上游 1.0.10，AGPL-3.0）

final class HandlebarBluetoothControl {
    enum Mapping: Int, CaseIterable {
        case navigation = 0
        case siriHome = 2
        case custom = 3

        var title: String {
            switch self {
            case .navigation: CWL("经典")
            case .siriHome: CWL("Siri＋主页")
            case .custom: CWL("自定义")
            }
        }
    }

    enum Gesture: String, CaseIterable {
        case up, down, doubleUp, doubleDown

        var title: String {
            switch self {
            case .up: CWL("音量＋")
            case .down: CWL("音量－")
            case .doubleUp: CWL("双击音量＋")
            case .doubleDown: CWL("双击音量－")
            }
        }
    }

    struct Actions: Equatable {
        var values: [Gesture: CarPlayControl]
        static let navigation = Self(values: [.up: .knobPrevious, .down: .knobNext, .doubleUp: .select, .doubleDown: .back])
        static let siriHome = Self(values: [.up: .siri, .down: .home])
        static let confirmBack = Self(values: [.up: .select, .down: .back])
    }

    var onControl: ((CarPlayControl) -> Void)?
    var onLog: ((String) -> Void)?

    private struct VolumeWrite {
        let id = UUID()
        let from: Float
        let target: Float

        func matches(from old: Float, to new: Float) -> Bool {
            (target > from) == (new > old) && abs(new - target) < 0.022
        }
    }

    private let audio = AVAudioSession.sharedInstance()
    private var routeID: String?
    private var observationID = UUID()
    private var volumeView: MPVolumeView?
    private var anchor: Float?
    private var volumeWrite: VolumeWrite?
    private let boundaryStep: Float = 0.125
    private var volumeObservation: NSKeyValueObservation?
    private var siriProbe: Timer?
    private var siriProbeDeadline: TimeInterval = 0
    private var lastVolumeSample: Float?
    private var lastAudioState: String?
    private var actions: Actions = .navigation
    private var pendingVolumeTap: (id: UUID, up: Bool, work: DispatchWorkItem)?

    func update(volume: Bool, actions: Actions, restoreVolume: Bool, host: UIView) {
        if self.actions != actions {
            pendingVolumeTap?.work.cancel()
            pendingVolumeTap = nil
            self.actions = actions
        }
        guard volume else { stop(); return }
        let outputs = audio.currentRoute.outputs
        let route = outputs.first { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }
        if route == nil, siriProbe != nil {
            clearVolumeRestore()
            logSiriAudioState()
            return
        }
        if routeID != route?.uid {
            if siriProbe != nil {
                clearVolumeRestore()
                pendingVolumeTap?.work.cancel()
                pendingVolumeTap = nil
                lastVolumeSample = audio.outputVolume
            } else {
                stop()
            }
            routeID = route?.uid
        }
        guard routeID != nil else { return }

        if volumeObservation == nil {
            let observationID = UUID()
            self.observationID = observationID
            volumeObservation = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, abs(new - old) > 0.004 else { return }
                DispatchQueue.main.async {
                    guard let self, self.observationID == observationID,
                          self.hasCurrentRoute || self.siriProbe != nil else { return }
                    if self.siriProbe != nil {
                        // Polling and KVO can report the same change. Sample the live value once.
                        self.logSiriAudioState()
                        self.sampleSiriVolume(source: "KVO")
                    } else {
                        self.volumeChanged(from: old, to: new)
                    }
                }
            }
        }
        guard restoreVolume else {
            clearVolumeRestore()
            return
        }
        if volumeView == nil {
            let view = MPVolumeView(frame: CGRect(x: -300, y: -300, width: 120, height: 30))
            view.showsRouteButton = false
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            host.addSubview(view)
            volumeView = view
        }
        if anchor == nil {
            let current = audio.outputVolume
            anchor = interiorVolume(current)
            if let anchor, anchor != current { restore(to: anchor) }
        }
    }

    /// Retain the already-enabled Bluetooth listener through Siri's temporary audio changes.
    func siriRequested() {
        guard volumeObservation != nil, hasCurrentRoute else { return }
        siriProbeDeadline = ProcessInfo.processInfo.systemUptime + 15
        lastVolumeSample = audio.outputVolume
        lastAudioState = nil
        logSiriAudioState()
        guard siriProbe == nil else { return }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.pollSiriVolume()
        }
        siriProbe = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func pollSiriVolume() {
        guard ProcessInfo.processInfo.systemUptime < siriProbeDeadline else {
            endSiriProbe()
            if !hasCurrentRoute { stop() }
            return
        }
        logSiriAudioState()
        sampleSiriVolume(source: "采样")
    }

    private func endSiriProbe() {
        siriProbe?.invalidate()
        siriProbe = nil
        lastAudioState = nil
        lastVolumeSample = nil
    }

    private func logSiriAudioState() {
        let route = audio.currentRoute
        let output = route.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let input = route.inputs.map { $0.portType.rawValue }.joined(separator: ",")
        let state = "输出=\(output) 输入=\(input) 类别=\(audio.category.rawValue) 模式=\(audio.mode.rawValue)"
        guard state != lastAudioState else { return }
        lastAudioState = state
        let volume = audio.outputVolume
        lastVolumeSample = volume
        onLog?("Siri 车把音频：\(state)，音量 \(volumePercent(volume))%")
    }

    private func sampleSiriVolume(source: String) {
        let current = audio.outputVolume
        guard let old = lastVolumeSample else { lastVolumeSample = current; return }
        guard abs(current - old) > 0.004 else { return }
        lastVolumeSample = current
        // On the transient route, don't rewrite Siri's volume or dispatch unrelated controls.
        if !hasCurrentRoute {
            onLog?("Siri 车把音量变化（\(source)）：\(volumePercent(old))% → \(volumePercent(current))%，临时路由")
            let control = actions.values[current > old ? .up : .down]
            if control == .home || control == .back, let control { onControl?(control) }
            return
        }
        if volumeWrite?.matches(from: old, to: current) != true {
            onLog?("Siri 车把音量变化（\(source)）：\(volumePercent(old))% → \(volumePercent(current))%")
        }
        volumeChanged(from: old, to: current)
    }

    private func volumePercent(_ value: Float) -> Int {
        Int((100 * value).rounded())
    }

    func stop() {
        endSiriProbe()
        routeID = nil
        observationID = UUID()
        clearVolumeRestore()
        volumeObservation?.invalidate()
        volumeObservation = nil
        pendingVolumeTap?.work.cancel()
        pendingVolumeTap = nil
    }

    private var hasCurrentRoute: Bool {
        guard let routeID else { return false }
        return audio.currentRoute.outputs.contains { $0.uid == routeID }
    }

    private func clearVolumeRestore() {
        anchor = nil
        volumeWrite = nil
        volumeView?.removeFromSuperview()
        volumeView = nil
    }

    private func interiorVolume(_ value: Float) -> Float {
        if value <= 0.004 { return boundaryStep }
        if value >= 0.996 { return 1 - boundaryStep }
        return value
    }

    private func volumeChanged(from old: Float, to new: Float) {
        if let write = volumeWrite, write.matches(from: old, to: new) {
            anchor = new
            volumeWrite = nil
            return
        }
        if let anchor { restore(to: anchor) }
        handleVolumeTap(up: new > old)
    }

    private func restore(to target: Float) {
        let current = audio.outputVolume
        guard abs(current - target) > 0.004 else { return }
        let write = VolumeWrite(from: current, target: target)
        volumeWrite = write
        writeThroughVolumeView(target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.hasCurrentRoute, self.volumeWrite?.id == write.id else { return }
            if abs(self.audio.outputVolume - target) >= 0.022 {
                self.writeThroughVolumeView(target)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self, self.volumeWrite?.id == write.id else { return }
                self.volumeWrite = nil
                if abs(self.audio.outputVolume - target) >= 0.022 {
                    self.onLog?("车把音量键：系统未应用音量拨回")
                }
            }
        }
    }

    private func writeThroughVolumeView(_ target: Float) {
        guard let volumeView, let slider = findSlider(in: volumeView) else { return }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    private func findSlider(in view: UIView) -> UISlider? {
        (view as? UISlider) ?? view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }

    private func handleVolumeTap(up: Bool) {
        let single = actions.values[up ? .up : .down]
        let double = actions.values[up ? .doubleUp : .doubleDown]
        if let previous = pendingVolumeTap {
            previous.work.cancel()
            pendingVolumeTap = nil
            if previous.up == up, let double {
                onControl?(double)
                return
            }
            if let previousSingle = actions.values[previous.up ? .up : .down] { onControl?(previousSingle) }
        }
        guard double != nil else {
            if let single { onControl?(single) }
            return
        }
        let id = UUID()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.pendingVolumeTap?.id == id else { return }
            self.pendingVolumeTap = nil
            if self.hasCurrentRoute, let single { self.onControl?(single) }
        }
        pendingVolumeTap = (id, up, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }
}

