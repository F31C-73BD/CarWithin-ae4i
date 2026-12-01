import AVFoundation
import CoreBluetooth
import UIKit
import UserNotifications

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        AutoStartCoordinator.shared.bootstrapOnLaunch()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let navigation = UINavigationController(rootViewController: ReceiverViewController())
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        handleIncomingURLs(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        handleIncomingURLs(URLContexts)
    }

    private func handleIncomingURLs(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            let url = context.url
            guard url.scheme?.lowercased() == "carwithin" else { continue }
            let action = (url.host ?? url.path)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .lowercased()
            switch action {
            case "start", "":
                AutoStartCoordinator.shared.requestStart(reason: "URL 快捷启动", bypassCooldown: true)
            case "stop":
                AutoStartCoordinator.shared.requestStop(reason: "URL 快捷停止")
            default:
                break
            }
        }
    }
}

/// 车机蓝牙自动唤醒：绑定 BLE 外设后挂一个待连接请求，iOS 会在车机开机时
/// 把 App 拉起来；经典蓝牙只暴露音频时，用音频路由变化兜底。
final class VehicleAutoStartManager: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    struct DiscoveredDevice {
        let id: UUID
        let name: String
        let rssi: Int
    }

    struct ClassicDevice {
        let uid: String
        let name: String
        let portType: String
    }

    struct Snapshot {
        var enabled = false
        var bluetoothState: CBManagerState = .unknown
        var isScanning = false
        var boundBLEUUID: UUID?
        var boundBLEName: String?
        var bleConnected = false
        var discovered: [DiscoveredDevice] = []
        var classicDevices: [ClassicDevice] = []
        var boundClassicUID: String?
        var boundClassicName: String?
        var classicConnected = false
        var lastTrigger: String?
    }

    static let shared = VehicleAutoStartManager()
    private static let enabledKey = "vehicleAutoStartEnabled"
    private static let boundBLEKey = "vehicleAutoStartBLEUUID"
    private static let boundBLENameKey = "vehicleAutoStartBLEName"
    private static let boundClassicKey = "vehicleAutoStartClassicUID"
    private static let boundClassicNameKey = "vehicleAutoStartClassicName"
    private static let restoreIdentifier = "CarWithin.vehicle-autostart"

    private let queue = DispatchQueue(label: "CarWithin.vehicle-autostart", qos: .userInitiated)
    private let lock = NSLock()
    private var central: CBCentralManager?
    private var pendingPeripheral: CBPeripheral?
    private var connectedPeripheral: CBPeripheral?
    private var routeObserver: NSObjectProtocol?
    private var manualScan = false
    private var userDisconnecting = false
    private var state = Snapshot()

    var onTrigger: ((String) -> Void)?
    var onSnapshot: ((Snapshot) -> Void)?
    var onLog: ((String) -> Void)?

    private override init() {
        let defaults = UserDefaults.standard
        state.enabled = defaults.bool(forKey: Self.enabledKey)
        state.boundBLEUUID = defaults.string(forKey: Self.boundBLEKey).flatMap(UUID.init(uuidString:))
        state.boundBLEName = defaults.string(forKey: Self.boundBLENameKey)
        state.boundClassicUID = defaults.string(forKey: Self.boundClassicKey)
        state.boundClassicName = defaults.string(forKey: Self.boundClassicNameKey)
        super.init()
        state.classicDevices = Self.currentClassicDevices()
    }

    var snapshot: Snapshot { lock.withLock { state } }

    func bootstrap() {
        installClassicObserver()
        queue.async { [weak self] in
            guard let self, self.enabledAndBoundBLE else { return }
            self.ensureCentral()
        }
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        lock.withLock { state.enabled = enabled }
        if enabled { requestNotificationAuthorization() }
        queue.async { [weak self] in
            guard let self else { return }
            if enabled {
                if self.state.boundBLEUUID != nil { self.ensureCentral(); self.armBLE() }
                self.refreshClassicOnQueue()
            } else {
                self.manualScan = false
                self.central?.stopScan()
                self.lock.withLock { self.state.isScanning = false }
                self.disarmBLE()
            }
            self.emit()
        }
    }

    func startScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.manualScan = true
            self.ensureCentral()
            guard let central = self.central, central.state == .poweredOn else { return }
            self.central?.stopScan()
            self.lock.withLock {
                self.state.discovered.removeAll()
                self.state.isScanning = true
            }
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            self.emit()
        }
    }

    func stopScan() {
        queue.async { [weak self] in
            guard let self else { return }
            self.manualScan = false
            self.central?.stopScan()
            self.lock.withLock { self.state.isScanning = false }
            self.emit()
        }
    }

    func bindBLE(id: UUID, name: String) {
        let defaults = UserDefaults.standard
        defaults.set(id.uuidString, forKey: Self.boundBLEKey)
        defaults.set(name, forKey: Self.boundBLENameKey)
        defaults.set(true, forKey: Self.enabledKey)
        lock.withLock {
            state.boundBLEUUID = id
            state.boundBLEName = name
            state.enabled = true
        }
        requestNotificationAuthorization()
        queue.async { [weak self] in
            guard let self else { return }
            self.manualScan = false
            self.central?.stopScan()
            self.lock.withLock { self.state.isScanning = false }
            self.disarmBLE()
            self.ensureCentral()
            self.armBLE()
            self.emit()
        }
        log(CWL("已绑定 BLE 车机：{1}", [name]))
    }

    func unbindBLE() {
        UserDefaults.standard.removeObject(forKey: Self.boundBLEKey)
        UserDefaults.standard.removeObject(forKey: Self.boundBLENameKey)
        lock.withLock {
            state.boundBLEUUID = nil
            state.boundBLEName = nil
            state.bleConnected = false
        }
        queue.async { [weak self] in
            self?.disarmBLE()
            self?.emit()
        }
    }

    func bindClassic(uid: String, name: String) {
        UserDefaults.standard.set(uid, forKey: Self.boundClassicKey)
        UserDefaults.standard.set(name, forKey: Self.boundClassicNameKey)
        UserDefaults.standard.set(true, forKey: Self.enabledKey)
        lock.withLock {
            state.boundClassicUID = uid
            state.boundClassicName = name
            state.classicConnected = false
            state.enabled = true
        }
        requestNotificationAuthorization()
        installClassicObserver()
        queue.async { [weak self] in
            self?.refreshClassicOnQueue()
            self?.emit()
        }
        log(CWL("已绑定经典蓝牙：{1}", [name]))
    }

    func unbindClassic() {
        UserDefaults.standard.removeObject(forKey: Self.boundClassicKey)
        UserDefaults.standard.removeObject(forKey: Self.boundClassicNameKey)
        lock.withLock {
            state.boundClassicUID = nil
            state.boundClassicName = nil
            state.classicConnected = false
        }
        emit()
    }

    func refreshClassic() {
        queue.async { [weak self] in
            self?.refreshClassicOnQueue()
            self?.emit()
        }
    }

    private var enabledAndBoundBLE: Bool {
        lock.withLock { state.enabled && state.boundBLEUUID != nil }
    }

    private func ensureCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionShowPowerAlertKey: false,
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier
        ])
    }

    private func armBLE() {
        guard enabledAndBoundBLE, let id = lock.withLock({ state.boundBLEUUID }) else { return }
        guard let central, central.state == .poweredOn else { return }
        if let connectedPeripheral, connectedPeripheral.identifier == id,
           connectedPeripheral.state == .connected {
            lock.withLock { state.bleConnected = true }
            return
        }
        guard let target = central.retrievePeripherals(withIdentifiers: [id]).first else {
            log(CWL("等待系统恢复 BLE 连接（绑定设备暂时不可见）"))
            return
        }
        pendingPeripheral = target
        userDisconnecting = false
        central.connect(target, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    private func disarmBLE() {
        if let p = connectedPeripheral ?? pendingPeripheral {
            userDisconnecting = true
            central?.cancelPeripheralConnection(p)
        }
        connectedPeripheral = nil
        pendingPeripheral = nil
        lock.withLock { state.bleConnected = false }
    }

    private func handleClassicRoute() {
        queue.async { [weak self] in
            self?.refreshClassicOnQueue()
            guard let self else { return }
            let matched = self.lock.withLock { () -> Bool in
                guard self.state.enabled, let bound = self.state.boundClassicUID else { return false }
                return self.state.classicDevices.contains { $0.uid == bound || $0.name == self.state.boundClassicName }
            }
            let wasConnected = self.lock.withLock { self.state.classicConnected }
            self.lock.withLock { self.state.classicConnected = matched }
            if matched, !wasConnected {
                self.fire(CWL("经典蓝牙已连接"))
            }
            self.emit()
        }
    }

    private func refreshClassicOnQueue() {
        let devices = Self.currentClassicDevices()
        lock.withLock { state.classicDevices = devices }
    }

    private func installClassicObserver() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.handleClassicRoute()
        }
    }

    private static func currentClassicDevices() -> [ClassicDevice] {
        var result: [ClassicDevice] = []
        for output in AVAudioSession.sharedInstance().currentRoute.outputs {
            switch output.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .carAudio:
                result.append(ClassicDevice(uid: output.uid, name: output.portName,
                                            portType: output.portType.rawValue))
            default:
                continue
            }
        }
        return result
    }

    private func fire(_ reason: String) {
        let desc = "\(DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)) · \(reason)"
        lock.withLock { state.lastTrigger = desc }
        log(CWL("自动唤醒：{1}", [reason]))
        let callback = onTrigger
        DispatchQueue.main.async { callback?(reason) }
        emit()
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func emit() {
        let snap = snapshot
        DispatchQueue.main.async { [weak self] in self?.onSnapshot?(snap) }
    }

    private func log(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog?(message) }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let bound = lock.withLock({ state.boundBLEUUID }),
              let peripheral = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?
                .first(where: { $0.identifier == bound }) else { return }
        if peripheral.state == .connected {
            connectedPeripheral = peripheral
            lock.withLock { state.bleConnected = true }
            if enabledAndBoundBLE { fire(CWL("BLE 后台恢复连接")) }
        } else {
            pendingPeripheral = peripheral
            armBLE()
        }
        emit()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        lock.withLock { state.bluetoothState = central.state }
        switch central.state {
        case .poweredOn:
            if manualScan { startScan() } else { armBLE() }
        case .poweredOff, .unauthorized, .unsupported:
            connectedPeripheral = nil
            pendingPeripheral = nil
            lock.withLock {
                state.isScanning = false
                state.bleConnected = false
            }
        default:
            break
        }
        emit()
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard manualScan else { return }
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (peripheral.name?.isEmpty == false ? peripheral.name : advName) ?? ""
        guard !name.isEmpty else { return }
        let rssi = RSSI.intValue == 127 ? -99 : RSSI.intValue
        lock.withLock {
            if let index = state.discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
                state.discovered[index] = DiscoveredDevice(id: peripheral.identifier, name: name, rssi: rssi)
            } else {
                state.discovered.append(DiscoveredDevice(id: peripheral.identifier, name: name, rssi: rssi))
            }
            state.discovered.sort { $0.rssi > $1.rssi }
        }
        emit()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let bound = lock.withLock({ state.boundBLEUUID }), peripheral.identifier == bound else { return }
        connectedPeripheral = peripheral
        pendingPeripheral = nil
        manualScan = false
        central.stopScan()
        let name = peripheral.name ?? lock.withLock { state.boundBLEName } ?? "车机 BLE"
        UserDefaults.standard.set(name, forKey: Self.boundBLENameKey)
        lock.withLock {
            state.boundBLEName = name
            state.bleConnected = true
            state.isScanning = false
        }
        fire(CWL("BLE 已连接：{1}", [name]))
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        pendingPeripheral = nil
        lock.withLock { state.bleConnected = false }
        emit()
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.armBLE() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if connectedPeripheral?.identifier == peripheral.identifier { connectedPeripheral = nil }
        if pendingPeripheral?.identifier == peripheral.identifier { pendingPeripheral = nil }
        lock.withLock { state.bleConnected = false }
        emit()
        if userDisconnecting { userDisconnecting = false; return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.armBLE() }
    }
}

/// 统一处理 BLE / 经典蓝牙 / URL 三种触发：冷却、手动停止抑制、UI 未就绪时挂起。
final class AutoStartCoordinator: @unchecked Sendable {
    static let shared = AutoStartCoordinator()
    private static let cooldown: TimeInterval = 15
    private static let manualStopSuppression: TimeInterval = 20

    private let lock = NSLock()
    private var attached = false
    private var onStart: ((String) -> Void)?
    private var onStop: ((String) -> Void)?
    private var pendingStart: String?
    private var pendingStop: String?
    private var lastTrigger = -Double.infinity
    private var lastManualStop = -Double.infinity
    private var bootstrapped = false

    private init() {}

    func bootstrapOnLaunch() {
        let should = lock.withLock { () -> Bool in
            guard !bootstrapped else { return false }
            bootstrapped = true
            return true
        }
        guard should else { return }
        VehicleAutoStartManager.shared.onTrigger = { [weak self] reason in
            self?.requestStart(reason: reason)
        }
        VehicleAutoStartManager.shared.bootstrap()
    }

    func attach(onStart: @escaping (String) -> Void, onStop: @escaping (String) -> Void) {
        let (start, stop) = lock.withLock { () -> (String?, String?) in
            attached = true
            self.onStart = onStart
            self.onStop = onStop
            let s = pendingStart; let t = pendingStop
            pendingStart = nil; pendingStop = nil
            return (s, t)
        }
        if let start { DispatchQueue.main.async { onStart(start) } }
        else if let stop { DispatchQueue.main.async { onStop(stop) } }
    }

    func recordManualStop() {
        lock.withLock {
            lastManualStop = ProcessInfo.processInfo.systemUptime
            pendingStart = nil
        }
    }

    func requestStart(reason: String, bypassCooldown: Bool = false) {
        enum Outcome { case dispatch((String) -> Void), pending, suppressed }
        let now = ProcessInfo.processInfo.systemUptime
        let outcome: Outcome = lock.withLock {
            if !bypassCooldown {
                if now - lastManualStop < Self.manualStopSuppression { return .suppressed }
                if now - lastTrigger < Self.cooldown { return .suppressed }
            }
            lastTrigger = now
            if attached, let onStart { return .dispatch(onStart) }
            pendingStart = reason
            pendingStop = nil
            return .pending
        }
        switch outcome {
        case .dispatch(let handler):
            DispatchQueue.main.async { handler(reason) }
        case .pending:
            postNotification(title: CWL("已检测到车机蓝牙"), body: CWL("{1} · 轻点打开 CarWithin 启动 CarPlay", [reason]))
        case .suppressed:
            break
        }
    }

    func requestStop(reason: String) {
        let handler = lock.withLock { () -> ((String) -> Void)? in
            pendingStart = nil
            guard attached, let onStop else {
                pendingStop = reason
                return nil
            }
            return onStop
        }
        if let handler { DispatchQueue.main.async { handler(reason) } }
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// 自动启动绑定页：BLE 扫描/绑定 + 经典蓝牙路由绑定。
final class VehicleAutoStartSettingsController: UITableViewController {
    private var snapshot = VehicleAutoStartManager.shared.snapshot

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("自动启动")
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: CWL("关闭"), style: .plain, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: CWL("扫描 BLE"), style: .plain, target: self, action: #selector(scan))
        VehicleAutoStartManager.shared.onSnapshot = { [weak self] snap in
            self?.snapshot = snap
            self?.navigationItem.rightBarButtonItem?.title = snap.isScanning
                ? CWL("停止扫描") : CWL("扫描 BLE")
            self?.tableView.reloadData()
        }
        VehicleAutoStartManager.shared.onLog = { [weak self] message in
            self?.navigationItem.prompt = message
        }
        VehicleAutoStartManager.shared.refreshClassic()
    }

    deinit {
        VehicleAutoStartManager.shared.stopScan()
        VehicleAutoStartManager.shared.onSnapshot = nil
        VehicleAutoStartManager.shared.onLog = nil
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func toggleChanged(_ sender: UISwitch) {
        VehicleAutoStartManager.shared.setEnabled(sender.isOn)
        tableView.reloadData()
    }

    @objc private func scan() {
        if VehicleAutoStartManager.shared.snapshot.isScanning {
            VehicleAutoStartManager.shared.stopScan()
        } else {
            VehicleAutoStartManager.shared.startScan()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 4 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 1
        case 1: return 2 + snapshot.discovered.count
        case 2: return 1 + snapshot.classicDevices.count
        default: return 0
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 0: return CWL("车机蓝牙自动启动")
        case 1: return CWL("BLE 车机")
        case 2: return CWL("经典蓝牙（音频路由）")
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return CWL("绑定后，车机蓝牙连上时自动启动 CarPlay。手动停止后 20 秒内不会自动重启。")
        case 1:
            return CWL("适用于极核/春风等 BLE 车机。绑定后由系统在后台恢复连接；无需保持 App 前台。")
        case 2:
            return CWL("仅当车机只暴露 A2DP/HFP/CarAudio 时使用；绑定当前音频设备即可。")
        default:
            return snapshot.lastTrigger.map { CWL("最近触发：{1}", [$0]) }
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "cell")
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.detailTextLabel?.textColor = .secondaryLabel
        switch indexPath.section {
        case 0:
            cell.textLabel?.text = CWL("启用自动启动")
            cell.detailTextLabel?.text = snapshot.enabled ? CWL("已开启") : CWL("已关闭")
            let toggle = UISwitch()
            toggle.isOn = snapshot.enabled
            toggle.addTarget(self, action: #selector(toggleChanged(_:)), for: .valueChanged)
            cell.accessoryView = toggle
        case 1:
            if indexPath.row == 0 {
                cell.textLabel?.text = snapshot.boundBLEName.map { CWL("已绑定：{1}", [$0]) } ?? CWL("未绑定 BLE 车机")
                cell.detailTextLabel?.text = snapshot.bleConnected ? CWL("已连接") : CWL("等待连接")
                cell.accessoryType = snapshot.boundBLEUUID == nil ? .none : .disclosureIndicator
            } else if indexPath.row == 1 {
                cell.textLabel?.text = snapshot.isScanning ? CWL("正在扫描…（点右上角停止）") : CWL("扫描附近 BLE 设备")
                cell.detailTextLabel?.text = CWL("绑定后由系统后台自动连接")
            } else {
                let device = snapshot.discovered[indexPath.row - 2]
                cell.textLabel?.text = device.name
                cell.detailTextLabel?.text = "\(device.id.uuidString.prefix(8)) · \(device.rssi) dBm"
                if snapshot.boundBLEUUID == device.id { cell.accessoryType = .checkmark }
            }
        case 2:
            if indexPath.row == 0 {
                cell.textLabel?.text = snapshot.boundClassicName.map { CWL("已绑定：{1}", [$0]) } ?? CWL("绑定当前经典蓝牙")
                cell.detailTextLabel?.text = snapshot.classicConnected ? CWL("已连接") : CWL("等待音频路由")
                cell.accessoryType = snapshot.boundClassicUID == nil ? .none : .disclosureIndicator
            } else {
                let device = snapshot.classicDevices[indexPath.row - 1]
                cell.textLabel?.text = device.name
                cell.detailTextLabel?.text = device.portType
                if snapshot.boundClassicUID == device.uid { cell.accessoryType = .checkmark }
            }
        default:
            break
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch indexPath.section {
        case 1:
            if indexPath.row == 0 {
                if snapshot.boundBLEUUID != nil {
                    VehicleAutoStartManager.shared.unbindBLE()
                } else {
                    VehicleAutoStartManager.shared.startScan()
                }
            } else if indexPath.row == 1 {
                if snapshot.isScanning { VehicleAutoStartManager.shared.stopScan() }
                else { VehicleAutoStartManager.shared.startScan() }
            } else {
                let device = snapshot.discovered[indexPath.row - 2]
                VehicleAutoStartManager.shared.bindBLE(id: device.id, name: device.name)
            }
        case 2:
            if indexPath.row == 0 {
                if snapshot.boundClassicUID != nil {
                    VehicleAutoStartManager.shared.unbindClassic()
                } else if let first = snapshot.classicDevices.first {
                    VehicleAutoStartManager.shared.bindClassic(uid: first.uid, name: first.name)
                }
            } else {
                let device = snapshot.classicDevices[indexPath.row - 1]
                VehicleAutoStartManager.shared.bindClassic(uid: device.uid, name: device.name)
            }
        default:
            break
        }
    }
}
