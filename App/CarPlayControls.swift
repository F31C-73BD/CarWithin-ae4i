import Foundation
import UIKit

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
    private var heldCode: Int?
    private var repeatTimer: DispatchSourceTimer?
    private var repeatCount = 0

    private var starDown = false
    private var starLongFired = false
    private var starLongWork: DispatchWorkItem?
    private var starSingleWork: DispatchWorkItem?

    private static let repeatDelay: TimeInterval = 0.40
    private static let repeatInterval: TimeInterval = 0.15
    private static let maximumRepeats = 30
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
        let hex = String(format: "0x%04X", code)
        if type == 0 {
            if heldCode == code { stopRepeat() }
            onLog(CWL("极核按键松开 {1}（type=0）", [hex]))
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
        onLog(CWL("极核按键 {1}（type={2}）→ {3}", [hex, String(type), mapped.title]))
        onControl(mapped)
        if mapped == .knobPrevious || mapped == .knobNext {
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
        case 0x1050: keyMap.up.control
        case 0x1051: keyMap.down.control
        case 0x1070, 0x1060: keyMap.set.control
        case 0x0414, 0x1020: keyMap.back.control
        case 0x0412, 0x1010, 0x1040, 0x1080: .home
        case 0x1090: .knobPrevious
        case 0x1091: .knobNext
        case 0x1041: .next
        case 0x1042: .previous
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
